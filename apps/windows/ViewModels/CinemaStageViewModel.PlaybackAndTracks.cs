using Scena.Windows.Models;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed partial class CinemaStageViewModel
{
    public double[] GetActiveEqBands()
    {
        var prefs = _services.Preferences.Current;
        if (string.Equals(prefs.AudioEQPreset, "custom", StringComparison.OrdinalIgnoreCase)
            && prefs.AudioEQCustomBands is { Length: >= 10 })
        {
            return [.. prefs.AudioEQCustomBands.Take(10)];
        }
        return AudioDspPresets.GetBandsForPreset(prefs.AudioEQPreset);
    }

    public void SetEqEnabled(bool enabled)
    {
        _services.Preferences.Update(p => p.AudioEQEnabled = enabled);
        _services.CinemaPlayer.SetAudioFilterChain(AudioDspPresets.BuildCustomBandsFilterString(GetActiveEqBands(), enabled));
    }

    public void ApplyEqPreset(string preset)
    {
        var bands = AudioDspPresets.GetBandsForPreset(preset);
        _services.Preferences.Update(p =>
        {
            p.AudioEQEnabled = true;
            p.AudioEQPreset = preset;
            p.AudioEQCustomBands = bands;
        });
        _services.CinemaPlayer.SetAudioFilterChain(AudioDspPresets.BuildCustomBandsFilterString(bands, enabled: true));
    }

    public void SetEqBandGain(int index, double gain)
    {
        if (index is < 0 or >= 10 || !double.IsFinite(gain)) return;
        var bands = GetActiveEqBands();
        bands[index] = Math.Clamp(gain, -12.0, 12.0);
        _services.Preferences.Update(p =>
        {
            p.AudioEQEnabled = true;
            p.AudioEQPreset = "custom";
            p.AudioEQCustomBands = bands;
        });
        _services.CinemaPlayer.SetAudioFilterChain(AudioDspPresets.BuildCustomBandsFilterString(bands, enabled: true));
    }

    public void AdjustAudioDelayMs(int deltaMs)
    {
        long next = MpvPlayerService.ClampAudioDelayMs(_audioDelayMs + deltaMs);
        _audioDelayMs = next;
        _services.Preferences.Update(p => p.AudioDelayMs = next);
        _services.CinemaPlayer.SetAudioDelay(next / 1000.0);
        OnPropertyChanged(nameof(AudioDelayMs));
    }

    public void SetVideoAspect(string aspect)
    {
        _videoAspect = string.IsNullOrWhiteSpace(aspect) ? "auto" : aspect;
        _services.CinemaPlayer.SetVideoAspectOverride(_videoAspect);
        OnPropertyChanged(nameof(VideoAspect));
    }

    public void SetVideoZoom(double zoom)
    {
        _videoZoom = double.IsFinite(zoom) ? Math.Clamp(zoom, -0.5, 1.0) : 0;
        _services.CinemaPlayer.SetVideoZoom(_videoZoom);
        OnPropertyChanged(nameof(VideoZoom));
    }

    public void RotateVideo90()
    {
        _videoRotateDeg = (_videoRotateDeg + 90) % 360;
        _services.CinemaPlayer.SetVideoTransform(_videoRotateDeg, _videoFlipH, _videoFlipV);
        OnPropertyChanged(nameof(VideoRotateDeg));
    }

    public void SetVideoFlip(bool flipH, bool flipV)
    {
        _videoFlipH = flipH;
        _videoFlipV = flipV;
        _services.CinemaPlayer.SetVideoTransform(_videoRotateDeg, _videoFlipH, _videoFlipV);
        OnPropertyChanged(nameof(VideoFlipH));
        OnPropertyChanged(nameof(VideoFlipV));
    }

    public void RefreshChapters()
    {
        Chapters.Clear();
        foreach (var (title, time) in _services.CinemaPlayer.GetChapters())
        {
            Chapters.Add(new CinemaChapterItem(title, time));
        }
    }

    public void RebuildQueueItems()
    {
        QueueItems.Clear();
        for (int i = 0; i < _playlist.Count; i++)
        {
            QueueItems.Add(new CinemaQueueItem(i, _playlist[i], Path.GetFileNameWithoutExtension(_playlist[i]), i == _playlistIndex));
        }
    }

    public void MoveQueueItem(int index, int delta)
    {
        int target = index + delta;
        if (index < 0 || index >= _playlist.Count || target < 0 || target >= _playlist.Count) return;
        string item = _playlist[index];
        _playlist.RemoveAt(index);
        _playlist.Insert(target, item);
        if (_playlistIndex == index) _playlistIndex = target;
        else if (_playlistIndex == target) _playlistIndex = index;
        RebuildQueueItems();
        OnPropertyChanged(nameof(CanPlayNext));
        OnPropertyChanged(nameof(CanPlayPrevious));
    }

    public void PlayQueueIndex(int index)
    {
        if (index < 0 || index >= _playlist.Count) return;
        _playlistIndex = index;
        LoadMedia(_playlist[index], playlist: null);
    }

    public bool LoadMedia(
        string mediaPath,
        IReadOnlyList<string>? playlist = null,
        string? primarySubtitlePath = null,
        string? secondarySubtitlePath = null,
        double? resumePositionSeconds = null)
    {
        if (!_services.CinemaPlayer.IsAvailable)
        {
            ShowStatus(
                _services.CinemaPlayer.UnavailableReason
                ?? "libmpv-2.dll is unavailable. Stage libmpv-2.dll next to Scena.Windows.exe or set SCENA_LIBMPV_DLL.",
                "Error");
            return false;
        }

        _playlistIndex = PlaylistHelper.ApplySelection(_playlist, mediaPath, playlist);

        _currentMediaPath = mediaPath;
        _currentNavKey = $"cinema-{Guid.NewGuid():N}";
        _visitRecorded = false;
        _lastRecordedPosition = -1;
        _lastKnownDuration = 0;
        double? resumePos = resumePositionSeconds is > 0.5 && double.IsFinite(resumePositionSeconds.Value)
            ? resumePositionSeconds.Value
            : null;
        _pendingResumePositionSeconds = resumePos;
        _services.ActiveCinemaMediaPath = mediaPath;
        _services.ActiveCinemaNavKey = _currentNavKey;
        _services.ActiveCinemaTitle = Path.GetFileNameWithoutExtension(mediaPath);
        _services.ActiveCinemaSubtitle = Path.GetFileName(mediaPath);
        _services.ActiveCinemaRecorded = false;
        _services.CinemaAwaitingFileLoaded = true;
        _services.PendingCinemaResumePositionSeconds = resumePos;
        _services.ActiveCinemaLastRecordedPos = -1;
        _services.ActiveCinemaLastKnownDuration = 0;

        Title = Path.GetFileNameWithoutExtension(mediaPath);
        HasMediaLoaded = true;
        _lastPreconnectedKey = null;
        HasRenderedFirstFrame = false;
        StartupPosterUri = StreamStartupPolicy.IsRemoteHttpUri(mediaPath)
            ? null
            : LocalLibraryService.FindSidecarPosterForMedia(mediaPath);
        PrimarySubtitleText = string.Empty;
        SecondarySubtitleText = string.Empty;
        _primaryCues = [];
        _secondaryCues = [];
        ResetSubtitleOptions();

        // Clear any previous status banner strictly BEFORE loading media or subtitles
        // so subtitle parse/load warnings stay visible.
        StatusMessage = string.Empty;
        IsStatusOpen = false;

        if (!_services.Playback.ActivateSource(
                PlaybackSourceKind.Cinema,
                Title,
                Path.GetFileName(mediaPath),
                isPlaying: true,
                volumePercent: _volumePercent,
                speed: _playbackSpeed))
        {
            ShowStatus("Playback activation was superseded by another source.", "Warning");
            return false;
        }

        bool loaded = _services.CinemaPlayer.Load(mediaPath, autoPlay: true);
        if (!loaded)
        {
            _services.CinemaAwaitingFileLoaded = false;
            _services.PendingCinemaResumePositionSeconds = null;
            _pendingResumePositionSeconds = null;
            ShowStatus($"Failed to open media: {mediaPath}", "Error");
            return false;
        }

        // Apply preferences AFTER loadfile replaces the previous source so stale snapshots cannot attach to the new navKey.
        SyncFromPreferences();

        // Auto-discover sidecar subtitles matching media stem without duplicating explicit tracks.
        var discovered = SubtitleOverlayHelper.DiscoverSidecarSubtitles(mediaPath);
        string? explicitPrimaryFull = !string.IsNullOrWhiteSpace(primarySubtitlePath)
            ? Path.GetFullPath(primarySubtitlePath)
            : null;
        string? explicitSecondaryFull = !string.IsNullOrWhiteSpace(secondarySubtitlePath)
            ? Path.GetFullPath(secondarySubtitlePath)
            : null;

        string? chosenPrimaryFull = explicitPrimaryFull;
        if (!string.IsNullOrWhiteSpace(primarySubtitlePath))
        {
            LoadSubtitleFile(primarySubtitlePath, isSecondary: false, notifyOnSuccess: false);
        }
        else
        {
            var autoPrimary = discovered.FirstOrDefault(
                p => explicitSecondaryFull is null || !string.Equals(p, explicitSecondaryFull, StringComparison.OrdinalIgnoreCase));
            if (autoPrimary is not null)
            {
                chosenPrimaryFull = autoPrimary;
                LoadSubtitleFile(autoPrimary, isSecondary: false, notifyOnSuccess: false);
            }
        }

        if (!string.IsNullOrWhiteSpace(secondarySubtitlePath))
        {
            LoadSubtitleFile(secondarySubtitlePath, isSecondary: true, notifyOnSuccess: false);
        }
        else
        {
            var autoSecondary = discovered.FirstOrDefault(
                p => chosenPrimaryFull is null || !string.Equals(p, chosenPrimaryFull, StringComparison.OrdinalIgnoreCase));
            if (autoSecondary is not null)
            {
                LoadSubtitleFile(autoSecondary, isSecondary: true, notifyOnSuccess: false);
            }
        }

        OnPropertyChanged(nameof(CanPlayNext));
        OnPropertyChanged(nameof(CanPlayPrevious));
        RebuildQueueItems();
        _ = PushContextualRatingsForMediaAsync(mediaPath, Title);
        return true;
    }

    private async Task PushContextualRatingsForMediaAsync(string mediaPath, string title)
    {
        try
        {
            string? imdbId = null;
            int? year = null;
            if (_services.Kernel.IsAvailable)
            {
                var parsed = _services.Kernel.ParseMediaFilename(mediaPath);
                year = parsed.Year;
                if (!string.IsNullOrWhiteSpace(parsed.Title)) title = parsed.Title;
            }
            var resolved = await _services.Ratings.ResolveMediaRatingsAsync(
                title: title,
                year: year,
                knownImdbId: imdbId,
                subjectPinKey: LocalLibraryService.BuildPinSubjectKey(mediaPath));
            ContextualRatingsChanged?.Invoke(resolved);
        }
        catch { }
    }

    public bool LoadSubtitleFile(string path, bool isSecondary, bool notifyOnSuccess = true)
    {
        if (!_services.Kernel.IsAvailable)
        {
            ShowStatus("Rust spina_kernel.dll is unavailable; subtitle parsing requires the native core.", "Warning");
            return false;
        }

        string? format = SubtitleOverlayHelper.DetectFormat(path);
        if (format is null || !File.Exists(path))
        {
            ShowStatus($"Unsupported or missing subtitle file: {path}", "Warning");
            return false;
        }

        try
        {
            byte[] bytes = File.ReadAllBytes(path);
            var cues = _services.Kernel.ParseSubtitles(bytes, format);
            string id = $"{(isSecondary ? "sec" : "pri")}:{Path.GetFullPath(path)}";
            string label = SubtitleOverlayHelper.InferLabel(path);

            var existing = SubtitleOptions.FirstOrDefault(o => string.Equals(o.Id, id, StringComparison.OrdinalIgnoreCase));
            if (existing is null)
            {
                SubtitleOptions.Add(new SubtitleTrackOption(id, label, cues));
            }

            if (isSecondary)
            {
                _secondaryCues = cues;
                _secondaryEmbeddedTrackId = null;
            }
            else
            {
                _primaryCues = cues;
                _primaryEmbeddedTrackId = null;
            }
            SyncNativeEmbeddedSubtitleTrack();
            UpdateActiveSubtitles(PositionSeconds);
            if (notifyOnSuccess)
            {
                ShowStatus($"Loaded {(isSecondary ? "secondary" : "primary")} subtitle: {Path.GetFileName(path)} ({cues.Count} cues)", "Informational");
            }
            return true;
        }
        catch (Exception ex)
        {
            ShowStatus($"Subtitle parse error: {ex.Message}", "Warning");
            return false;
        }
    }

    public void SelectPrimarySubtitle(SubtitleTrackOption? option)
    {
        if (option?.EmbeddedTrackId is { } sid)
        {
            _primaryCues = [];
            _primaryEmbeddedTrackId = sid;
        }
        else
        {
            _primaryCues = option?.Cues ?? [];
            _primaryEmbeddedTrackId = null;
        }
        SyncNativeEmbeddedSubtitleTrack();
        UpdateActiveSubtitles(PositionSeconds);
    }

    public void SelectSecondarySubtitle(SubtitleTrackOption? option)
    {
        if (option?.EmbeddedTrackId is { } sid)
        {
            _secondaryCues = [];
            _secondaryEmbeddedTrackId = sid;
        }
        else
        {
            _secondaryCues = option?.Cues ?? [];
            _secondaryEmbeddedTrackId = null;
        }
        SyncNativeEmbeddedSubtitleTrack();
        UpdateActiveSubtitles(PositionSeconds);
    }

    private void SyncNativeEmbeddedSubtitleTrack()
    {
        int priSid = _primaryEmbeddedTrackId is > 0 ? _primaryEmbeddedTrackId.Value : 0;
        int secSid = _secondaryEmbeddedTrackId is > 0 ? _secondaryEmbeddedTrackId.Value : 0;
        if (priSid > 0 && secSid == priSid) secSid = 0;
        bool anyEmbedded = priSid > 0 || secSid > 0;
        _services.CinemaPlayer.SetSubtitleTrack(priSid, renderNative: anyEmbedded);
        _services.CinemaPlayer.SetSecondarySubtitleTrack(secSid, renderNative: secSid > 0);
        if (anyEmbedded)
        {
            _services.CinemaPlayer.ApplyEmbeddedSubtitleStyle(SubtitleStyle);
            if (priSid > 0) _services.CinemaPlayer.SetSubtitleDelay(PrimarySubOffsetSeconds);
            if (secSid > 0) _services.CinemaPlayer.SetSecondarySubtitleDelay(SecondarySubOffsetSeconds);
        }
    }

    public void RefreshTracks()
    {
        AudioTracks.Clear();
        var tracks = _services.CinemaPlayer.GetTracks();
        foreach (var track in tracks.Where(t => string.Equals(t.Type, "audio", StringComparison.OrdinalIgnoreCase)))
        {
            AudioTracks.Add(track);
        }

        string embeddedPrefix = LocalizedStrings.Get("subtitle_embeddedLabel", "Embedded");
        var seenSubIds = new HashSet<string>(SubtitleOptions.Select(o => o.Id), StringComparer.OrdinalIgnoreCase);
        foreach (var sub in tracks.Where(t => string.Equals(t.Type, "sub", StringComparison.OrdinalIgnoreCase)))
        {
            string id = $"emb:{sub.Id}";
            if (seenSubIds.Add(id))
            {
                string label = $"{embeddedPrefix} · {sub.DisplayLabel}";
                SubtitleOptions.Add(new SubtitleTrackOption(id, label, [], EmbeddedTrackId: sub.Id));
            }
        }
    }

    private static bool SourcesMatch(string? a, string? b)
    {
        if (string.IsNullOrWhiteSpace(a) || string.IsNullOrWhiteSpace(b))
        {
            return false;
        }
        return string.Equals(a.Trim(), b.Trim(), StringComparison.OrdinalIgnoreCase);
    }

    public void OnFileLoaded(string loadedSource)
    {
        if (string.IsNullOrWhiteSpace(_currentMediaPath) || (!string.IsNullOrWhiteSpace(loadedSource) && !SourcesMatch(loadedSource, _currentMediaPath)))
        {
            return;
        }

        // AppServices.OnCinemaFileLoaded owns the authoritative resume seek + initial record even if this page navigated away.
        _visitRecorded = _services.ActiveCinemaRecorded;
        _lastRecordedPosition = _services.ActiveCinemaLastRecordedPos;
        _pendingResumePositionSeconds = _services.PendingCinemaResumePositionSeconds;
        if (_lastRecordedPosition > 0)
        {
            PositionSeconds = _lastRecordedPosition;
        }
        RefreshChapters();
        RebuildQueueItems();
    }

    public void OnEndOfFile(string finishedSource)
    {
        if (SleepAtEndOfItem || _services.CinemaSleepTriggeredPending)
        {
            _services.CinemaSleepTriggeredPending = false;
            SleepAtEndOfItem = false;
            SleepTimerLabel = LocalizedStrings.Get("sleepTimer_off", "Off");
            _services.CinemaPlayer.Pause();
            ShowStatus(LocalizedStrings.Get("sleepTimer_cancelled", "Sleep timer stopped playback at end of item."), "Informational");
            return;
        }
        // Authoritative EOF completion recording now executes in AppServices.OnCinemaEof BEFORE PlayNext runs.
        if (string.IsNullOrWhiteSpace(_currentMediaPath) || (!string.IsNullOrWhiteSpace(finishedSource) && !SourcesMatch(finishedSource, _currentMediaPath)))
        {
            return;
        }
        _lastRecordedPosition = _services.ActiveCinemaLastRecordedPos;
    }

    public void ApplyPlayerState(MpvStateSnapshot snapshot)
    {
        // Guard against stale snapshots from a previously loaded source during rapid track transitions.
        if (!string.IsNullOrWhiteSpace(_currentMediaPath)
            && !string.IsNullOrWhiteSpace(snapshot.CurrentSource)
            && !SourcesMatch(snapshot.CurrentSource, _currentMediaPath))
        {
            return;
        }

        if (snapshot.IsLoaded || !string.IsNullOrWhiteSpace(snapshot.CurrentSource))
        {
            HasMediaLoaded = true;
            if (!string.IsNullOrWhiteSpace(snapshot.CurrentSource))
            {
                if (string.IsNullOrWhiteSpace(_currentMediaPath)
                    && SourcesMatch(snapshot.CurrentSource, _services.ActiveCinemaMediaPath))
                {
                    _currentNavKey = _services.ActiveCinemaNavKey ?? string.Empty;
                    _visitRecorded = _services.ActiveCinemaRecorded;
                    _lastRecordedPosition = _services.ActiveCinemaLastRecordedPos;
                    _lastKnownDuration = _services.ActiveCinemaLastKnownDuration;
                }
                _currentMediaPath = snapshot.CurrentSource!;
                Title = !string.IsNullOrWhiteSpace(snapshot.MediaTitle)
                    ? snapshot.MediaTitle!
                    : Path.GetFileNameWithoutExtension(snapshot.CurrentSource!);
            }
        }
        IsPlaying = snapshot.IsPlaying;
        IsMuted = snapshot.IsMuted;
        IsBuffering = snapshot.IsBuffering;
        BufferPercent = snapshot.BufferPercent;
        if (!HasRenderedFirstFrame && snapshot.IsPlaying && snapshot.PositionSeconds > 0.15)
        {
            MarkFirstVideoFrameRendered();
        }
        string? nextPreconnect = StreamStartupPolicy.ResolveNextQueuePreconnectUrl(
            _playlist,
            _playlistIndex,
            snapshot.PositionSeconds,
            DurationSeconds,
            _services.CinemaPlayer.IsPrivateSession);
        if (nextPreconnect is not null)
        {
            string key = $"{_currentNavKey}|{nextPreconnect}";
            if (!string.Equals(_lastPreconnectedKey, key, StringComparison.Ordinal))
            {
                _lastPreconnectedKey = key;
                (PreconnectHandler ?? DefaultPreconnectRemoteUrl)(nextPreconnect);
            }
        }
        if (!_isScrubbing && (snapshot.IsLoaded || snapshot.PositionSeconds > 0))
        {
            PositionSeconds = snapshot.PositionSeconds;
        }
        if (snapshot.DurationSeconds > 0)
        {
            DurationSeconds = snapshot.DurationSeconds;
            _lastKnownDuration = snapshot.DurationSeconds;
            _services.ActiveCinemaLastKnownDuration = snapshot.DurationSeconds;
        }

        string res = snapshot.VideoWidth > 0 && snapshot.VideoHeight > 0
            ? $"{snapshot.VideoWidth}×{snapshot.VideoHeight}"
            : string.Empty;
        string hw = string.IsNullOrWhiteSpace(snapshot.HwdecCurrent) ? "sw" : snapshot.HwdecCurrent;
        string codec = string.IsNullOrWhiteSpace(snapshot.VideoCodec) ? string.Empty : snapshot.VideoCodec;
        var badgeParts = new[] { res, codec, $"hwdec:{hw}" }.Where(p => !string.IsNullOrWhiteSpace(p));
        MediaBadge = string.Join(" · ", badgeParts);

        _services.Playback.UpdateState(
            PlaybackSourceKind.Cinema,
            isPlaying: snapshot.IsPlaying,
            title: Title,
            subtitle: MediaBadge,
            positionSeconds: snapshot.PositionSeconds,
            durationSeconds: snapshot.DurationSeconds);

        // Keep app-lifetime subtitle metadata fresh and ignore unloaded EOF resets or pending new opens.
        if (!string.IsNullOrWhiteSpace(MediaBadge)
            && SourcesMatch(_services.ActiveCinemaMediaPath, _currentMediaPath))
        {
            _services.ActiveCinemaSubtitle = MediaBadge;
        }
        if (!string.IsNullOrWhiteSpace(Title)
            && SourcesMatch(_services.ActiveCinemaMediaPath, _currentMediaPath))
        {
            _services.ActiveCinemaTitle = Title;
        }

        if (!snapshot.IsLoaded || _services.CinemaAwaitingFileLoaded || _services.PendingCinemaResumePositionSeconds is > 0.5)
        {
            return;
        }

        _visitRecorded = _services.ActiveCinemaRecorded;
        if (_visitRecorded
            && !string.IsNullOrWhiteSpace(_currentMediaPath)
            && !string.IsNullOrWhiteSpace(_currentNavKey)
            && (Math.Abs(snapshot.PositionSeconds - _lastRecordedPosition) >= 5.0
                || (!snapshot.IsPlaying && snapshot.PositionSeconds > 0 && Math.Abs(snapshot.PositionSeconds - _lastRecordedPosition) >= 1.0)))
        {
            _lastRecordedPosition = snapshot.PositionSeconds;
            _services.ActiveCinemaLastRecordedPos = snapshot.PositionSeconds;
            string? localPoster = LocalLibraryService.FindSidecarPosterForMedia(_currentMediaPath);
            _services.WatchHistory.RecordLocalMediaVisit(
                _currentMediaPath,
                Title,
                subtitle: string.IsNullOrWhiteSpace(MediaBadge) ? Path.GetFileName(_currentMediaPath) : MediaBadge,
                artworkUrl: localPoster,
                positionSeconds: snapshot.PositionSeconds,
                durationSeconds: _lastKnownDuration > 0 ? _lastKnownDuration : snapshot.DurationSeconds,
                navigationKey: _currentNavKey);
        }
    }

    public void TogglePlayPause()
    {
        if (!HasMediaLoaded)
        {
            return;
        }
        var snap = _services.CinemaPlayer.State;
        if (!snap.IsLoaded && !string.IsNullOrWhiteSpace(_currentMediaPath))
        {
            LoadMedia(_currentMediaPath, playlist: null);
            return;
        }
        if (snap.IsPaused)
        {
            if (_services.Playback.ActivateSource(PlaybackSourceKind.Cinema, Title, MediaBadge, isPlaying: true))
            {
                _services.CinemaPlayer.Play();
            }
        }
        else
        {
            _services.CinemaPlayer.Pause();
            _services.Playback.ReportPaused(PlaybackSourceKind.Cinema);
        }
    }

    public void ToggleMute()
    {
        bool next = !IsMuted;
        _services.CinemaPlayer.SetMuted(next);
        IsMuted = next;
    }

    public bool PlayNext()
    {
        if (!CanPlayNext)
        {
            return false;
        }
        _playlistIndex++;
        return LoadMedia(_playlist[_playlistIndex], playlist: null);
    }

    public bool PlayPrevious()
    {
        if (!CanPlayPrevious)
        {
            return false;
        }
        _playlistIndex--;
        return LoadMedia(_playlist[_playlistIndex], playlist: null);
    }

    public Func<string, SubtitleStyleSpec, int, (int Width, int Height, byte[] Rgba)?>? SubtitleOverlayRasterizer { get; set; }

    public void CaptureScreenshot()
    {
        if (!HasMediaLoaded)
        {
            return;
        }
        string picturesDir = Environment.GetFolderPath(Environment.SpecialFolder.MyPictures);
        string folder = Path.Combine(string.IsNullOrWhiteSpace(picturesDir) ? Path.GetTempPath() : picturesDir, "Scena");
        string stamp = DateTime.Now.ToString("yyyyMMdd-HHmmss");
        string target = Path.Combine(folder, $"scena-{stamp}.png");
        bool includeSubs = _services.Preferences.Current.ScreenshotIncludeSubtitles;
        bool hasExternalSubText = includeSubs
            && (!string.IsNullOrWhiteSpace(PrimarySubtitleText) || !string.IsNullOrWhiteSpace(SecondarySubtitleText));
        bool nativeSubs = includeSubs && !hasExternalSubText;

        if (_services.CinemaPlayer.CaptureScreenshot(target, out string? error, includeSubtitles: nativeSubs))
        {
            if (hasExternalSubText
                && !SubtitlePngCompositor.CompositeSubtitlesOntoPngFile(
                    target, PrimarySubtitleText, SecondarySubtitleText, SubtitleStyle, out string? compError, SubtitleOverlayRasterizer))
            {
                ShowStatus($"Screenshot saved without external subtitles: {compError}", "Warning");
                return;
            }
            ShowStatus($"Screenshot saved: {target}", "Success");
        }
        else
        {
            ShowStatus(error ?? "Failed to capture video frame.", "Warning");
        }
    }

    private void ResetSubtitleOptions()
    {
        _primaryEmbeddedTrackId = null;
        _secondaryEmbeddedTrackId = null;
        _services.CinemaPlayer.SetSubtitleTrack(0, renderNative: false);
        _services.CinemaPlayer.SetSecondarySubtitleTrack(0, renderNative: false);
        SubtitleOptions.Clear();
        SubtitleOptions.Add(new SubtitleTrackOption("off", LocalizedStrings.Get("subtitle_off", "Off"), []));
    }

    private void UpdateActiveSubtitles(double timeSeconds)
    {
        PrimarySubtitleText = SubtitleOverlayHelper.ActiveCueText(_primaryCues, timeSeconds - _primarySubOffsetSeconds) ?? string.Empty;
        SecondarySubtitleText = SubtitleOverlayHelper.ActiveCueText(_secondaryCues, timeSeconds - _secondarySubOffsetSeconds) ?? string.Empty;
    }
}
