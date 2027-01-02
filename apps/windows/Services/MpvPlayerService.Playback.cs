using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

public sealed unsafe partial class MpvPlayerService
{
    public bool Load(string pathOrUri, bool autoPlay = true)
    {
        if (!IsAvailable || string.IsNullOrWhiteSpace(pathOrUri))
        {
            return false;
        }

        string trimmedSource = pathOrUri.Trim();
        bool isRemote = StreamStartupPolicy.IsRemoteHttpUri(trimmedSource);

        // Publish CurrentSource/IsLoaded BEFORE issuing loadfile so synchronous mpv events
        // and render callbacks immediately associate with the new media source.
        UpdateState(s => new MpvStateSnapshot
        {
            IsLoaded = true,
            IsPlaying = autoPlay,
            IsPaused = !autoPlay,
            PositionSeconds = 0,
            DurationSeconds = 0,
            VolumePercent = s.VolumePercent,
            Speed = s.Speed,
            IsMuted = s.IsMuted,
            IsLooping = s.IsLooping,
            VideoWidth = s.VideoWidth,
            VideoHeight = s.VideoHeight,
            HwdecCurrent = s.HwdecCurrent,
            MediaTitle = Path.GetFileNameWithoutExtension(trimmedSource),
            CurrentSource = trimmedSource,
            IsBuffering = false,
            BufferPercent = 0,
            CacheSpeedBps = 0,
        });

        string? loadError = null;
        bool aborted = false;
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                aborted = true;
            }
            else
            {
                _suppressEofAutoNext = false;
                _hasObservedBufferState = false;
                _startupWaitReleased = false;
                Volatile.Write(ref _hasRenderedFrameForLoad, 0);
                _videoRestoreAttempts = 0;
                _rawVideoWidth = 0;
                _rawVideoHeight = 0;
                _outDisplayWidth = 0;
                _outDisplayHeight = 0;
                _lastEmittedDisplayWidth = 0;
                _lastEmittedDisplayHeight = 0;
                _lastCropSampleTimePos = -1;
                ResetAutoCropLocked(includeCropDetect: _autoCropEnabled);
                CancelStartupDeadline();
                long gen = Interlocked.Increment(ref _loadGeneration);
                double? estBps = isRemote
                    ? BandwidthMemory.GetEstimatedBitrateBps(StreamStartupPolicy.ExtractHost(trimmedSource))
                    : null;
                StreamStartupPlan plan = StreamStartupPolicy.Resolve(trimmedSource, isShortForm: false, estBps);
                foreach (var (propName, propVal) in StreamStartupPolicy.GetMpvProperties(plan))
                {
                    // Ignore unsupported options cleanly on older libmpv builds without failing load.
                    _ = MpvNative.SetPropertyString(_mpv, propName, propVal);
                }
                MpvNative.SetPropertyFlag(_mpv, "pause", !autoPlay);
                int rc = MpvNative.Command(_mpv, "loadfile", trimmedSource, "replace");
                if (rc < 0)
                {
                    loadError = $"loadfile failed: {MpvNative.GetErrorString(rc)}";
                }
                else if (isRemote)
                {
                    ScheduleStartupDeadline(gen);
                }
            }
        }

        if (aborted || loadError is not null)
        {
            UpdateState(s => CloneWith(s, isLoaded: false, isPlaying: false, isPaused: true, position: 0, duration: 0, source: string.Empty, title: string.Empty, isBuffering: false, bufferPercent: 0, cacheSpeedBps: 0));
            if (loadError is not null)
            {
                PlaybackError?.Invoke(this, loadError);
            }
            return false;
        }
        return true;
    }

    public void Play()
    {
        MpvStateSnapshot snap = State;
        if (!snap.IsLoaded && !string.IsNullOrWhiteSpace(snap.CurrentSource))
        {
            _ = Load(snap.CurrentSource!, autoPlay: true);
            return;
        }
        SetPaused(false);
    }

    public void Pause()
    {
        SetPaused(true);
    }

    public void TogglePause()
    {
        SetPaused(!State.IsPaused);
    }

    public void SetPaused(bool paused)
    {
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                return;
            }
            MpvNative.SetPropertyFlag(_mpv, "pause", paused);
        }
        UpdateState(s => CloneWith(s, isPaused: paused, isPlaying: s.IsLoaded && !paused));
        if (!paused)
        {
            RestoreVideoTrackIfNeeded(forceRedrawOnResume: true);
        }
    }

    private void RestoreVideoTrackIfNeeded(bool forceRedrawOnResume = false)
    {
        if (_mode != MpvRenderMode.Video || _disposed)
        {
            return;
        }
        if (forceRedrawOnResume && _renderCtx != IntPtr.Zero)
        {
            Interlocked.Exchange(ref _forceGpuRedraw, 1);
            SafeSetRenderSignal();
        }

        MpvStateSnapshot snap = State;
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed || _renderCtx == IntPtr.Zero || _isRestoringVideoOutput)
            {
                return;
            }
            long currentVid = MpvNative.TryGetPropertyInt64(_mpv, "vid", out long vid) ? vid : 0;
            bool voConfigured = MpvNative.TryGetPropertyFlag(_mpv, "vo-configured", out bool vo) && vo;
            if (!VideoOutputRecoveryPolicy.ShouldRecover(
                isVideoMode: _mode == MpvRenderMode.Video,
                isLoaded: snap.IsLoaded,
                isPaused: snap.IsPaused,
                hasRenderContext: _renderCtx != IntPtr.Zero,
                currentVid: currentVid,
                voConfigured: voConfigured,
                attemptsUsed: _videoRestoreAttempts))
            {
                return;
            }

            _videoRestoreAttempts++;
            _isRestoringVideoOutput = true;
            try
            {
                Interlocked.Exchange(ref _forceGpuRedraw, 1);
                _ = MpvNative.SetPropertyString(_mpv, "vid", "no");
                _ = MpvNative.SetPropertyString(_mpv, "vid", "auto");
                SafeSetRenderSignal();
            }
            finally
            {
                _isRestoringVideoOutput = false;
            }
        }
    }

    public void Stop()
    {
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                return;
            }
            Interlocked.Increment(ref _loadGeneration);
            CancelStartupDeadline();
            _hasObservedBufferState = false;
            _suppressEofAutoNext = true;
            _rawVideoWidth = 0;
            _rawVideoHeight = 0;
            _outDisplayWidth = 0;
            _outDisplayHeight = 0;
            _lastEmittedDisplayWidth = 0;
            _lastEmittedDisplayHeight = 0;
            _lastCropSampleTimePos = -1;
            ResetAutoCropLocked(includeCropDetect: false);
            MpvNative.Command(_mpv, "stop");
        }
        BandwidthMemory.Flush();
        UpdateState(s => CloneWith(s, isLoaded: false, isPlaying: false, isPaused: true, position: 0, isBuffering: false, bufferPercent: 0, cacheSpeedBps: 0));
    }

    private void CancelStartupDeadline()
    {
        CancellationTokenSource? cts;
        lock (_deadlineLock)
        {
            cts = _startupDeadlineCts;
            _startupDeadlineCts = null;
        }
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { }
            cts.Dispose();
        }
    }

    private void ScheduleStartupDeadline(long generation)
    {
        var cts = new CancellationTokenSource();
        CancellationToken token = cts.Token;
        CancellationTokenSource? prev;
        lock (_deadlineLock)
        {
            prev = _startupDeadlineCts;
            _startupDeadlineCts = cts;
        }
        if (prev is not null)
        {
            try { prev.Cancel(); } catch { }
            prev.Dispose();
        }
        _ = Task.Delay(TimeSpan.FromSeconds(StreamStartupPolicy.StartupWaitCapSeconds), token)
            .ContinueWith(
                _ => ReleaseStartupBufferWait(generation),
                token,
                TaskContinuationOptions.OnlyOnRanToCompletion,
                TaskScheduler.Default);
    }

    private void ReleaseStartupBufferWait(long generation)
    {
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed || Volatile.Read(ref _loadGeneration) != generation || _startupWaitReleased)
            {
                return;
            }
            var snap = State;
            if (!StreamStartupPolicy.ShouldReleaseStartupBufferWait(
                StreamStartupPolicy.StartupWaitCapSeconds,
                StreamStartupPolicy.IsRemoteHttpUri(snap.CurrentSource),
                Volatile.Read(ref _hasRenderedFrameForLoad) != 0,
                snap.IsBuffering,
                _startupWaitReleased))
            {
                return;
            }
            _startupWaitReleased = true;
            CancelStartupDeadline();
            foreach (var (propName, propVal) in StreamStartupPolicy.StartupDeadlineReleaseProperties)
            {
                _ = MpvNative.SetPropertyString(_mpv, propName, propVal);
            }
        }
    }

    public bool Seek(double seconds)
    {
        if (!double.IsFinite(seconds) || !State.IsLoaded)
        {
            return false;
        }
        double target = Math.Max(0, seconds);
        int rc;
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                return false;
            }
            rc = MpvNative.Command(_mpv, "seek", target.ToString("0.###", System.Globalization.CultureInfo.InvariantCulture), "absolute");
        }
        if (rc < 0)
        {
            return false;
        }
        UpdateState(s => CloneWith(s, position: target));
        return true;
    }

    public void SeekRelative(double deltaSeconds)
    {
        if (!double.IsFinite(deltaSeconds))
        {
            return;
        }
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                return;
            }
            MpvNative.Command(_mpv, "seek", deltaSeconds.ToString("0.###", System.Globalization.CultureInfo.InvariantCulture), "relative");
        }
    }

    public void SetVolume(double percent)
    {
        double clamped = double.IsFinite(percent) ? Math.Clamp(percent, 0.0, 200.0) : 100.0;
        lock (_handleLock)
        {
            if (_mpv != IntPtr.Zero && !_disposed)
            {
                MpvNative.SetPropertyDouble(_mpv, "volume", clamped);
            }
        }
        UpdateState(s => CloneWith(s, volume: clamped));
    }

    public void SetMuted(bool muted)
    {
        lock (_handleLock)
        {
            if (_mpv != IntPtr.Zero && !_disposed)
            {
                MpvNative.SetPropertyFlag(_mpv, "mute", muted);
            }
        }
        UpdateState(s => CloneWith(s, isMuted: muted));
    }

    public void SetSpeed(double speed)
    {
        double clamped = ClampSpeed(speed);
        lock (_handleLock)
        {
            if (_mpv != IntPtr.Zero && !_disposed)
            {
                MpvNative.SetPropertyDouble(_mpv, "speed", clamped);
            }
        }
        UpdateState(s => CloneWith(s, speed: clamped));
    }

    public void SetLoop(bool loop)
    {
        lock (_handleLock)
        {
            if (_mpv != IntPtr.Zero && !_disposed)
            {
                MpvNative.SetPropertyString(_mpv, "loop-file", loop ? "inf" : "no");
            }
        }
        UpdateState(s => CloneWith(s, isLooping: loop));
    }

    public IReadOnlyList<MediaTrackInfo> GetTracks()
    {
        string? json;
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                return [];
            }
            json = MpvNative.GetPropertyString(_mpv, "track-list");
        }

        if (string.IsNullOrWhiteSpace(json))
        {
            return [];
        }

        try
        {
            return JsonSerializer.Deserialize<List<MediaTrackInfo>>(json, JsonOptions) ?? [];
        }
        catch
        {
            return [];
        }
    }

    public string ActiveAudioTrackSetting { get; private set; } = "auto";

    public void SetAudioTrack(int trackId)
    {
        string value = trackId <= 0 ? "no" : trackId.ToString();
        ActiveAudioTrackSetting = value;
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                return;
            }
            MpvNative.SetPropertyString(_mpv, "aid", value);
        }
    }

    public void SetAudioTrackEnabled(bool enabled)
    {
        string value = enabled ? "auto" : "no";
        ActiveAudioTrackSetting = value;
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                return;
            }
            MpvNative.SetPropertyString(_mpv, "aid", value);
        }
    }

    public void ReloadAudioOutput()
    {
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                return;
            }
            _ = MpvNative.Command(_mpv, "ao-reload");
        }
    }

    public void SetSubtitleTrack(int trackId, bool renderNative = false)
    {
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                return;
            }
            MpvNative.SetPropertyString(_mpv, "sid", trackId <= 0 ? "no" : trackId.ToString());
            MpvNative.SetPropertyString(_mpv, "sub-visibility", renderNative ? "yes" : "no");
        }
    }

    public void SetSecondarySubtitleTrack(int trackId, bool renderNative = false)
    {
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                return;
            }
            MpvNative.SetPropertyString(_mpv, "secondary-sid", trackId <= 0 ? "no" : trackId.ToString());
            MpvNative.SetPropertyString(_mpv, "secondary-sub-visibility", renderNative && trackId > 0 ? "yes" : "no");
        }
    }

    public void ApplyEmbeddedSubtitleStyle(SubtitleStyleSpec spec)
    {
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                return;
            }
            string font = string.IsNullOrWhiteSpace(spec.FontFamily) ? "Segoe UI Variable Text" : spec.FontFamily;
            int fontSize = (int)Math.Round(Math.Clamp(spec.FontSize, 14, 72));
            string color = string.IsNullOrWhiteSpace(spec.TextColorHex) ? "#F8FAFC" : spec.TextColorHex;
            if (color.Length == 9 && color[0] == '#') color = "#" + color[3..];
            int subPos = (spec.VerticalPosition?.ToLowerInvariant()) switch
            {
                "top" => (int)Math.Clamp(Math.Round(spec.VerticalMarginPercent + 4), 2, 40),
                "lower" => 98,
                _ => (int)Math.Clamp(Math.Round(100 - spec.VerticalMarginPercent), 60, 98),
            };
            int secPos = spec.SecondaryTopAnchored ? 5 : Math.Max(50, subPos - 10);
            MpvNative.SetPropertyString(_mpv, "sub-font", font);
            MpvNative.SetPropertyString(_mpv, "sub-font-size", fontSize.ToString(CultureInfo.InvariantCulture));
            MpvNative.SetPropertyString(_mpv, "sub-color", color);
            MpvNative.SetPropertyString(_mpv, "sub-pos", subPos.ToString(CultureInfo.InvariantCulture));
            MpvNative.SetPropertyString(_mpv, "secondary-sub-pos", secPos.ToString(CultureInfo.InvariantCulture));
            MpvNative.SetPropertyString(_mpv, "sub-bold", spec.FontWeight is "bold" or "semibold" ? "yes" : "no");
            if (string.Equals(spec.BackdropStyle, "highContrastBox", StringComparison.OrdinalIgnoreCase))
            {
                MpvNative.SetPropertyString(_mpv, "sub-back-color", "#F2000000");
                MpvNative.SetPropertyString(_mpv, "sub-border-style", "opaque-box");
            }
            else if (string.Equals(spec.BackdropStyle, "translucentPill", StringComparison.OrdinalIgnoreCase))
            {
                MpvNative.SetPropertyString(_mpv, "sub-back-color", "#B0090B10");
                MpvNative.SetPropertyString(_mpv, "sub-border-style", "opaque-box");
            }
            else
            {
                MpvNative.SetPropertyString(_mpv, "sub-back-color", "#00000000");
                MpvNative.SetPropertyString(_mpv, "sub-border-style", "outline-and-shadow");
            }
        }
    }

    public void SetAudioFilterChain(string? af)
    {
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed) return;
            MpvNative.SetPropertyString(_mpv, "af", string.IsNullOrWhiteSpace(af) ? string.Empty : af);
        }
    }

    public void SetAudioDelay(double seconds)
    {
        if (!double.IsFinite(seconds)) return;
        double clamped = Math.Clamp(seconds, MinAudioDelaySeconds, MaxAudioDelaySeconds);
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed) return;
            MpvNative.SetPropertyDouble(_mpv, "audio-delay", clamped);
        }
    }

    public void SetSubtitleDelay(double seconds)
    {
        if (!double.IsFinite(seconds)) return;
        double clamped = Math.Clamp(seconds, -30.0, 30.0);
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed) return;
            MpvNative.SetPropertyDouble(_mpv, "sub-delay", clamped);
        }
    }

    public void SetSecondarySubtitleDelay(double seconds)
    {
        if (!double.IsFinite(seconds)) return;
        double clamped = Math.Clamp(seconds, -30.0, 30.0);
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed) return;
            MpvNative.SetPropertyDouble(_mpv, "secondary-sub-delay", clamped);
        }
    }

    public void SetAbLoop(double? aSeconds, double? bSeconds)
    {
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed) return;
            MpvNative.SetPropertyString(
                _mpv,
                "ab-loop-a",
                aSeconds is >= 0 && double.IsFinite(aSeconds.Value)
                    ? aSeconds.Value.ToString("0.###", System.Globalization.CultureInfo.InvariantCulture)
                    : "no");
            MpvNative.SetPropertyString(
                _mpv,
                "ab-loop-b",
                bSeconds is >= 0 && double.IsFinite(bSeconds.Value)
                    ? bSeconds.Value.ToString("0.###", System.Globalization.CultureInfo.InvariantCulture)
                    : "no");
        }
    }

    public event EventHandler<AudioDeviceChangeEvent>? AudioDevicesChanged;

    public IReadOnlyList<(string Name, string Description)> CachedAudioDevices { get; private set; } = [];

    public IReadOnlyList<(string Name, string Description)> RefreshAudioDevices()
    {
        var devices = GetAudioDevices();
        CachedAudioDevices = devices;
        return devices;
    }

    public void NotifyAudioDevicesChanged(AudioDeviceChangeEvent ev)
    {
        _ = RefreshAudioDevices();
        AudioDevicesChanged?.Invoke(this, ev);
    }

    public IReadOnlyList<(string Name, string Description)> GetAudioDevices()
    {
        string? json;
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed) return [];
            json = MpvNative.GetPropertyString(_mpv, "audio-device-list");
        }
        if (string.IsNullOrWhiteSpace(json)) return [];
        try
        {
            using var doc = JsonDocument.Parse(json);
            var list = new List<(string, string)>();
            foreach (var el in doc.RootElement.EnumerateArray())
            {
                string name = el.TryGetProperty("name", out var n) ? n.GetString() ?? string.Empty : string.Empty;
                string desc = el.TryGetProperty("description", out var d) ? d.GetString() ?? name : name;
                if (!string.IsNullOrWhiteSpace(name))
                {
                    list.Add((name, desc));
                }
            }
            return list;
        }
        catch
        {
            return [];
        }
    }

    public void SetAudioDevice(string deviceName)
    {
        string normalized = string.IsNullOrWhiteSpace(deviceName) ? "auto" : deviceName.Trim();
        _activeAudioDevice = normalized;
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed) return;
            MpvNative.SetPropertyString(_mpv, "audio-device", normalized);
        }
    }

    public void SetVideoAspectOverride(string? aspect)
    {
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed) return;
            string value = string.IsNullOrWhiteSpace(aspect) || aspect == "auto" ? "-1" : aspect;
            MpvNative.SetPropertyString(_mpv, "video-aspect-override", value);
        }
    }

    public void SetVideoZoom(double zoom)
    {
        if (!double.IsFinite(zoom)) return;
        double clamped = Math.Clamp(zoom, -1.0, 2.0);
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed) return;
            MpvNative.SetPropertyDouble(_mpv, "video-zoom", clamped);
        }
    }

    public void SetVideoTransform(int rotateDegrees, bool flipH, bool flipV)
    {
        int rot = ((rotateDegrees % 360) + 360) % 360;
        _videoFlipH = flipH;
        _videoFlipV = flipV;
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed) return;
            MpvNative.SetPropertyString(_mpv, "video-rotate", rot.ToString(System.Globalization.CultureInfo.InvariantCulture));
            SyncVideoFilterLocked(_autoCropEnabled && State.IsLoaded);
        }
    }

    public void SetAutoCropBlackBars(bool enabled)
    {
        bool hadCrop = false;
        _autoCropEnabled = enabled;
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                if (!enabled)
                {
                    _cropFilter.Reset();
                    hadCrop = _activeCropRect is not null;
                    _activeCropRect = null;
                }
            }
            else if (_mode == MpvRenderMode.Video)
            {
                _lastCropSampleTimePos = -1;
                if (enabled)
                {
                    _cropFilter.Reset();
                    SyncVideoFilterLocked(includeCropDetect: State.IsLoaded);
                }
                else
                {
                    hadCrop = _activeCropRect is not null;
                    ResetAutoCropLocked(includeCropDetect: false);
                }
            }
        }
        if (hadCrop)
        {
            AutoCropRectChanged?.Invoke(this, null);
        }
    }

    private void SyncVideoFilterLocked(bool includeCropDetect)
    {
        var vf = new List<string>(3);
        if (_videoFlipH) vf.Add("hflip");
        if (_videoFlipV) vf.Add("vflip");
        if (includeCropDetect && _mode == MpvRenderMode.Video)
        {
            vf.Add(CropDetectStabilityFilter.FilterSpec);
        }
        _ = MpvNative.SetPropertyString(_mpv, "vf", string.Join(",", vf));
    }

    private void ResetAutoCropLocked(bool includeCropDetect)
    {
        _cropFilter.Reset();
        _activeCropRect = null;
        if (_mode == MpvRenderMode.Video && _mpv != IntPtr.Zero)
        {
            _ = MpvNative.SetPropertyString(_mpv, "video-crop", string.Empty);
            SyncVideoFilterLocked(includeCropDetect);
        }
    }

    public IReadOnlyList<(string Title, double TimeSeconds)> GetChapters()
    {
        string? json;
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed) return [];
            json = MpvNative.GetPropertyString(_mpv, "chapter-list");
        }
        if (string.IsNullOrWhiteSpace(json)) return [];
        try
        {
            using var doc = JsonDocument.Parse(json);
            var list = new List<(string, double)>();
            int idx = 1;
            foreach (var el in doc.RootElement.EnumerateArray())
            {
                double t = el.TryGetProperty("time", out var tv) && tv.TryGetDouble(out double d) ? Math.Max(0, d) : 0;
                string title = el.TryGetProperty("title", out var tt) && !string.IsNullOrWhiteSpace(tt.GetString())
                    ? tt.GetString()!
                    : $"Chapter {idx}";
                list.Add((title, t));
                idx++;
            }
            return list;
        }
        catch
        {
            return [];
        }
    }

    public bool CaptureScreenshot(string outputPath, out string? error, bool includeSubtitles = false)
    {
        error = null;
        if (string.IsNullOrWhiteSpace(outputPath))
        {
            error = "Invalid output screenshot path.";
            return false;
        }
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed)
            {
                error = "libmpv is not initialized.";
                return false;
            }
            string? dir = Path.GetDirectoryName(outputPath);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }
            string mode = includeSubtitles ? "subtitles" : "video";
            int rc = MpvNative.Command(_mpv, "screenshot-to-file", Path.GetFullPath(outputPath), mode);
            if (rc < 0)
            {
                error = $"screenshot-to-file failed: {MpvNative.GetErrorString(rc)}";
                return false;
            }
            return true;
        }
    }
}
