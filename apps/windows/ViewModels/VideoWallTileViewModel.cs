using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using CommunityToolkit.Mvvm.ComponentModel;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml.Media.Imaging;
using Scena.Windows.Models;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed class VideoWallTileViewModel : ObservableObject, IDisposable
{
    private readonly DispatcherQueue _dispatcher;
    private readonly Action<VideoWallTileViewModel> _onAudioRequested;
    private readonly Action<VideoWallTileViewModel> _onRemoveRequested;
    private readonly Action<VideoWallTileViewModel> _onOpenCinemaRequested;

    private MpvPlayerService? _player;
    private WriteableBitmap? _bitmap;
    private byte[] _uiFrameBuffer = [];
    private int _frameDispatchPending;
    private bool _isAudioActive;
    private bool _isHero;
    private bool _isUpNext;
    private bool _isPlaying;
    private int _favoriteLevel;
    private bool _disposed;
    private bool _gpuSurfaceAttached;
    private bool _isGpuRenderActive;
    private bool _isRenderedInHero;
    private bool _preCueDone;
    private double _positionSeconds;
    private double _durationSeconds = 120.0;
    private IntPtr _inlinePanelNativePtr;
    private double _inlineWidth;
    private double _inlineHeight;
    private double _inlineScale = 1.0;
    private IntPtr _heroPanelNativePtr;
    private string _statusBadge = "Idle";
    private readonly Func<bool> _isPreCueEnabled;
    private readonly Func<string> _getDirectorMode;
    private IReadOnlyList<HeatmapPoint> _heatmapPoints = [];

    public event EventHandler<VideoWallTileViewModel>? TileStateChanged;

    public VideoWallTileEntry Entry { get; }
    public string Id => Entry.Id;
    public string Title => Entry.Title;
    public string SourceUri => Entry.SourceUri;
    public string KindLabel => Entry.Kind.ToUpperInvariant();
    public bool IsWebTile => VideoWallService.IsWebTile(Entry);
    public bool IsVideoTile => !IsWebTile;
    public IReadOnlyList<HeatmapPoint> HeatmapPoints => _heatmapPoints;
    public double PositionSeconds
    {
        get => _positionSeconds;
        private set
        {
            if (SetProperty(ref _positionSeconds, value))
            {
                OnPropertyChanged(nameof(ProgressFraction));
                OnPropertyChanged(nameof(PositionLabel));
            }
        }
    }
    public double DurationSeconds
    {
        get => _durationSeconds;
        private set
        {
            if (SetProperty(ref _durationSeconds, Math.Max(1.0, value)))
            {
                OnPropertyChanged(nameof(ProgressFraction));
                OnPropertyChanged(nameof(DurationLabel));
            }
        }
    }
    public double ProgressFraction => DurationSeconds > 0 ? Math.Clamp(PositionSeconds / DurationSeconds, 0.0, 1.0) : 0.0;
    public string PositionLabel => SubtitleOverlayHelper.FormatTimestamp(PositionSeconds);
    public string DurationLabel => SubtitleOverlayHelper.FormatTimestamp(DurationSeconds);
    public bool IsHero
    {
        get => _isHero;
        set
        {
            if (SetProperty(ref _isHero, value))
            {
                OnPropertyChanged(nameof(ShowOnStageBadge));
            }
        }
    }
    public bool IsUpNext
    {
        get => _isUpNext;
        set => SetProperty(ref _isUpNext, value);
    }
    public int FavoriteLevel
    {
        get => _favoriteLevel;
        set
        {
            int clamped = Math.Clamp(value, 0, 2);
            Entry.FavoriteLevel = clamped;
            if (SetProperty(ref _favoriteLevel, clamped))
            {
                OnPropertyChanged(nameof(FavoriteGlyph));
                OnPropertyChanged(nameof(FavoriteLabel));
            }
        }
    }
    public string FavoriteGlyph => FavoriteLevel switch
    {
        2 => "\uEB52",
        1 => "\uE735",
        _ => "\uE734",
    };
    public string FavoriteLabel => FavoriteLevel switch
    {
        2 => LocalizedStrings.Get("tubeWall_superFavorite", "Super Favorite"),
        1 => LocalizedStrings.Get("tubeWall_favorite", "Favorite"),
        _ => LocalizedStrings.Get("tubeWall_favorite", "Favorite"),
    };
    public bool ShowOnStageBadge => IsHero && !IsUpNext;
    public void SetVolumeDirect(double percent) => _player?.SetVolume(percent);
    public void SetMutedDirect(bool muted) => ApplyTileAudioState(muted, volumePercent: null);

    public void ReloadAudioOutputIfLoaded()
    {
        if (!_disposed && _player is { State.IsLoaded: true } p)
        {
            p.ReloadAudioOutput();
        }
    }

    private void ApplyTileAudioState(bool muted, double? volumePercent)
    {
        if (_player is null) return;
        VideoWallTileAudioHelper.Apply(
            muted: muted,
            volumePercent: volumePercent,
            setMuted: _player.SetMuted,
            setAudioTrackEnabled: _player.SetAudioTrackEnabled,
            setVolume: _player.SetVolume);
    }
    public void SeekTo(double seconds)
    {
        if (IsWebTile || _player is null || !double.IsFinite(seconds)) return;
        double target = Math.Clamp(seconds, 0, Math.Max(1.0, DurationSeconds));
        _player.Seek(target);
        PositionSeconds = target;
    }
    public string WebNoticeText => LocalizedStrings.Get("wall_winVideowallviewmodelWebTileOpenIn", "Web tile — open in channel or browser (not sent to libmpv).");
    public string OpenActionLabel => IsWebTile
        ? (LocalizedStrings.Get("wall_winVideowallviewmodelOpenWeb", "Open Web"))
        : LocalizedStrings.Get("cinema_playInCinema", "Open in Cinema");

    public WriteableBitmap? FrameBitmap
    {
        get => _bitmap;
        private set => SetProperty(ref _bitmap, value);
    }

    public bool HasFrame => FrameBitmap is not null;

    public bool IsGpuRenderActive
    {
        get => _isGpuRenderActive;
        private set
        {
            if (SetProperty(ref _isGpuRenderActive, value))
            {
                OnPropertyChanged(nameof(IsGpuSurfaceVisible));
                OnPropertyChanged(nameof(IsSoftwareImageVisible));
            }
        }
    }

    public bool IsRenderedInHero
    {
        get => _isRenderedInHero;
        private set => SetProperty(ref _isRenderedInHero, value);
    }

    public bool IsGpuSurfaceVisible => IsVideoTile && IsGpuRenderActive;
    public bool IsSoftwareImageVisible => IsVideoTile && !IsGpuRenderActive;
    public string ActiveRenderBackend => _player?.ActiveRenderBackend ?? "none";
    public long RenderedFrameCount => _player?.RenderedFrameCount ?? 0;

    public bool IsAudioActive
    {
        get => _isAudioActive;
        set => SetAudioActiveState(value, applyImmediately: true);
    }

    public void SetAudioActiveState(bool value, bool applyImmediately)
    {
        if (SetProperty(ref _isAudioActive, value))
        {
            if (applyImmediately)
            {
                ApplyTileAudioState(muted: !value, volumePercent: value ? 100.0 : null);
            }
            OnPropertyChanged(nameof(AudioGlyph));
            OnPropertyChanged(nameof(AudioBadgeLabel));
            OnPropertyChanged(nameof(BorderThicknessValue));
        }
    }

    public void ForceAudioActiveState(bool value, double activeVolumePercent = 100.0)
    {
        ApplyTileAudioState(muted: !value, volumePercent: value ? activeVolumePercent : 0.0);
        if (SetProperty(ref _isAudioActive, value, nameof(IsAudioActive)))
        {
            OnPropertyChanged(nameof(AudioGlyph));
            OnPropertyChanged(nameof(AudioBadgeLabel));
            OnPropertyChanged(nameof(BorderThicknessValue));
        }
    }

    public string AudioGlyph => IsAudioActive ? "\uE767" : "\uE74F";
    public string AudioBadgeLabel => IsAudioActive
        ? (LocalizedStrings.Get("wall_winVideowallviewmodelAudioActive", "Audio Active"))
        : (LocalizedStrings.Get("osd_muted", "Muted"));
    public double BorderThicknessValue => IsAudioActive ? 2.0 : 1.0;

    public bool IsPlaying
    {
        get => _isPlaying;
        private set
        {
            if (SetProperty(ref _isPlaying, value))
            {
                OnPropertyChanged(nameof(PlayPauseGlyph));
            }
        }
    }

    public string PlayPauseGlyph => IsPlaying ? "\uE769" : "\uE768";

    public string StatusBadge
    {
        get => _statusBadge;
        private set => SetProperty(ref _statusBadge, value);
    }

    public VideoWallTileViewModel(
        VideoWallTileEntry entry,
        DispatcherQueue dispatcher,
        bool isAudioActive,
        Action<VideoWallTileViewModel> onAudioRequested,
        Action<VideoWallTileViewModel> onRemoveRequested,
        Action<VideoWallTileViewModel> onOpenCinemaRequested,
        Func<bool>? isPreCueEnabled = null,
        Func<string>? getDirectorMode = null)
    {
        Entry = entry;
        _dispatcher = dispatcher;
        _isAudioActive = isAudioActive;
        _favoriteLevel = Math.Clamp(entry.FavoriteLevel, 0, 2);
        _onAudioRequested = onAudioRequested;
        _onRemoveRequested = onRemoveRequested;
        _onOpenCinemaRequested = onOpenCinemaRequested;
        _isPreCueEnabled = isPreCueEnabled ?? (() => true);
        _getDirectorMode = getDirectorMode ?? (() => "smartHeat");
        _heatmapPoints = WallLayoutHelper.LoadHeatmap(entry.SourceUri);
    }

    public void SetRenderSize(int width, int height)
    {
        if (_disposed || IsWebTile || _player is null)
        {
            return;
        }
        _player.SetRenderSize(width, height);
    }

    public void AttachOrResizeGpuSurface(IntPtr swapChainPanelNativePtr, double logicalWidth, double logicalHeight, double rasterizationScale)
    {
        if (_disposed || IsWebTile || _player is null || !_player.IsGpuRenderActive || swapChainPanelNativePtr == IntPtr.Zero)
        {
            return;
        }

        _inlineWidth = logicalWidth;
        _inlineHeight = logicalHeight;
        _inlineScale = rasterizationScale;

        if (_inlinePanelNativePtr != swapChainPanelNativePtr)
        {
            if (_inlinePanelNativePtr != IntPtr.Zero)
            {
                if (_heroPanelNativePtr == IntPtr.Zero && _gpuSurfaceAttached)
                {
                    _player.DetachSwapChainPanel(_inlinePanelNativePtr);
                    _gpuSurfaceAttached = false;
                }
                Marshal.Release(_inlinePanelNativePtr);
            }
            Marshal.AddRef(swapChainPanelNativePtr);
            _inlinePanelNativePtr = swapChainPanelNativePtr;
            _gpuSurfaceAttached = false;
        }

        // Keep Hero Window as active swapchain owner while it is open; inline dims are remembered for restore on close.
        if (_heroPanelNativePtr != IntPtr.Zero)
        {
            return;
        }

        if (!_gpuSurfaceAttached)
        {
            _gpuSurfaceAttached = _player.AttachSwapChainPanel(_inlinePanelNativePtr, logicalWidth, logicalHeight, rasterizationScale);
            return;
        }
        _player.SetSwapChainSize(logicalWidth, logicalHeight, rasterizationScale);
    }

    public void DetachGpuSurface(IntPtr swapChainPanelNativePtr)
    {
        if (_inlinePanelNativePtr == IntPtr.Zero)
        {
            return;
        }
        if (swapChainPanelNativePtr != IntPtr.Zero && swapChainPanelNativePtr != _inlinePanelNativePtr)
        {
            return;
        }

        IntPtr inlinePtr = _inlinePanelNativePtr;
        _inlinePanelNativePtr = IntPtr.Zero;
        if (_heroPanelNativePtr == IntPtr.Zero && _gpuSurfaceAttached)
        {
            _gpuSurfaceAttached = false;
            _player?.DetachSwapChainPanel(inlinePtr);
        }
        Marshal.Release(inlinePtr);
    }

    public bool AttachOrResizeHeroSurface(IntPtr heroPanelNativePtr, double logicalWidth, double logicalHeight, double rasterizationScale)
    {
        if (_disposed || IsWebTile || _player is null || !_player.IsGpuRenderActive
            || heroPanelNativePtr == IntPtr.Zero || logicalWidth <= 0 || logicalHeight <= 0)
        {
            return false;
        }

        if (_heroPanelNativePtr != heroPanelNativePtr)
        {
            if (_heroPanelNativePtr != IntPtr.Zero)
            {
                _player.DetachSwapChainPanel(_heroPanelNativePtr);
                Marshal.Release(_heroPanelNativePtr);
            }
            else if (_inlinePanelNativePtr != IntPtr.Zero && _gpuSurfaceAttached)
            {
                _gpuSurfaceAttached = false;
                _player.DetachSwapChainPanel(_inlinePanelNativePtr);
            }

            Marshal.AddRef(heroPanelNativePtr);
            _heroPanelNativePtr = heroPanelNativePtr;
            bool ok = _player.AttachSwapChainPanel(_heroPanelNativePtr, logicalWidth, logicalHeight, rasterizationScale);
            IsRenderedInHero = ok;
            return ok;
        }

        _player.SetSwapChainSize(logicalWidth, logicalHeight, rasterizationScale);
        return true;
    }

    public void DetachHeroSurface()
    {
        if (_heroPanelNativePtr == IntPtr.Zero)
        {
            return;
        }

        IntPtr heroPtr = _heroPanelNativePtr;
        _heroPanelNativePtr = IntPtr.Zero;
        IsRenderedInHero = false;
        _player?.DetachSwapChainPanel(heroPtr);
        Marshal.Release(heroPtr);

        // Immediately reattach back to the tile's inline SwapChainPanel so video resumes without blank frames.
        if (!_disposed && _player is not null && _player.IsGpuRenderActive
            && _inlinePanelNativePtr != IntPtr.Zero && _inlineWidth > 0 && _inlineHeight > 0)
        {
            _gpuSurfaceAttached = _player.AttachSwapChainPanel(_inlinePanelNativePtr, _inlineWidth, _inlineHeight, _inlineScale);
        }
    }

    public void StartPlayback(bool autoPlay = true)
    {
        if (_disposed)
        {
            return;
        }
        if (IsWebTile)
        {
            // Never pass web page URLs blindly to libmpv; fail closed with an explicit web-tile status.
            StatusBadge = LocalizedStrings.Get("wall_winVideowallviewmodelWebTile", "Web Tile");
            IsPlaying = false;
            return;
        }
        if (_player is null)
        {
            _player = new MpvPlayerService(MpvRenderMode.Video, initialWidth: 640, initialHeight: 360);
            if (!_player.IsAvailable)
            {
                StatusBadge = LocalizedStrings.Get("wall_winVideowallviewmodelLibmpvMissing", "libmpv missing");
                return;
            }
            // Apply mute + aid=no BEFORE Load so muted tiles never open an idle WASAPI audio session.
            ApplyTileAudioState(muted: !_isAudioActive, volumePercent: _isAudioActive ? 100.0 : 0.0);
            _player.SetLoop(true);
            IsGpuRenderActive = _player.IsGpuRenderActive;
            OnPropertyChanged(nameof(IsGpuSurfaceVisible));
            OnPropertyChanged(nameof(IsSoftwareImageVisible));
            _player.FrameAvailable += OnFrameAvailable;
            _player.StateChanged += OnPlayerStateChanged;
            _player.FileLoaded += OnPlayerFileLoaded;
        }

        if (_player.Load(Entry.SourceUri, autoPlay))
        {
            StatusBadge = _isAudioActive
                ? (LocalizedStrings.Get("wall_winVideowallviewmodelLiveAudio", "Live · Audio"))
                : (LocalizedStrings.Get("wall_winVideowallviewmodelLiveMuted", "Live · Muted"));
        }
        else
        {
            StatusBadge = LocalizedStrings.Get("wall_winVideowallviewmodelUnavailable", "Unavailable");
        }
    }

    private void OnPlayerFileLoaded(object? sender, string source)
    {
        if (_disposed || _preCueDone || !_isPreCueEnabled() || _player is null) return;
        _preCueDone = true;
        var mode = _getDirectorMode();
        double? cue = string.Equals(mode, "randomCruise", StringComparison.OrdinalIgnoreCase)
            ? WallLayoutHelper.PickRandomHeatPointSeconds(_heatmapPoints)
            : WallLayoutHelper.FindFirstPeakSeconds(_heatmapPoints);
        if (cue is > 2.0)
        {
            _player.Seek(cue.Value);
        }
    }

    public void RequestAudioFocus() => _onAudioRequested(this);
    public void RequestRemove() => _onRemoveRequested(this);
    public void RequestOpenCinema() => _onOpenCinemaRequested(this);

    public void Play()
    {
        if (IsWebTile)
        {
            StatusBadge = LocalizedStrings.Get("wall_winVideowallviewmodelWebTile", "Web Tile");
            return;
        }
        if (_player is null || !_player.IsAvailable)
        {
            StartPlayback(autoPlay: true);
            return;
        }
        _player.Play();
    }

    public void TogglePlayPause()
    {
        if (IsWebTile)
        {
            _onOpenCinemaRequested(this);
            return;
        }
        if (_player is null || !_player.IsAvailable)
        {
            StartPlayback(autoPlay: true);
            return;
        }
        if (!_player.State.IsLoaded)
        {
            _player.Play();
            return;
        }
        _player.TogglePause();
    }

    public double CurrentPositionSeconds => _player?.State.PositionSeconds ?? _positionSeconds;

    public void Pause()
    {
        _player?.Pause();
    }

    private void OnPlayerStateChanged(object? sender, MpvStateSnapshot snap)
    {
        if (_disposed)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (_disposed)
            {
                return;
            }
            IsPlaying = snap.IsPlaying;
            PositionSeconds = snap.PositionSeconds;
            if (snap.DurationSeconds > 0)
            {
                DurationSeconds = snap.DurationSeconds;
                if (_heatmapPoints.Count == 24 && _heatmapPoints.All(p => Math.Abs(p.Value - 0.25) < 0.001))
                {
                    _heatmapPoints = WallLayoutHelper.BuildFlatOrFallbackCurve(snap.DurationSeconds);
                }
            }
            string stateLabel = snap.IsPlaying
                ? (LocalizedStrings.Get("wall_winVideowallviewmodelPlaying", "Playing"))
                : (LocalizedStrings.Get("status_paused", "Paused"));
            string audioLabel = _isAudioActive
                ? (LocalizedStrings.Get("inspector_audioTrack", "Audio"))
                : (LocalizedStrings.Get("wall_winVideowallviewmodelMuted", "Muted"));
            StatusBadge = $"{stateLabel} · {audioLabel}";
            TileStateChanged?.Invoke(this, this);
        });
    }

    private void OnFrameAvailable(object? sender, EventArgs e)
    {
        if (_disposed || IsGpuRenderActive || Interlocked.Exchange(ref _frameDispatchPending, 1) == 1)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            try
            {
                if (_disposed || _player is null)
                {
                    return;
                }
                if (_player.TryCopyLatestFrame(ref _uiFrameBuffer, out int w, out int h, out _))
                {
                    if (_bitmap is null || _bitmap.PixelWidth != w || _bitmap.PixelHeight != h)
                    {
                        FrameBitmap = new WriteableBitmap(w, h);
                        OnPropertyChanged(nameof(HasFrame));
                    }
                    using var stream = _bitmap!.PixelBuffer.AsStream();
                    stream.Seek(0, SeekOrigin.Begin);
                    stream.Write(_uiFrameBuffer, 0, _uiFrameBuffer.Length);
                    _bitmap.Invalidate();
                }
            }
            catch
            {
                // Ignore transient bitmap copy during tile teardown.
            }
            finally
            {
                Interlocked.Exchange(ref _frameDispatchPending, 0);
            }
        });
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        // Always call SetSwapChain(null) on owned SwapChainPanel(s) BEFORE disposing _player/swapchain/device.
        if (_heroPanelNativePtr != IntPtr.Zero)
        {
            IntPtr heroPtr = _heroPanelNativePtr;
            _heroPanelNativePtr = IntPtr.Zero;
            _player?.DetachSwapChainPanel(heroPtr);
            Marshal.Release(heroPtr);
        }
        if (_inlinePanelNativePtr != IntPtr.Zero)
        {
            IntPtr inlinePtr = _inlinePanelNativePtr;
            _inlinePanelNativePtr = IntPtr.Zero;
            _player?.DetachSwapChainPanel(inlinePtr);
            Marshal.Release(inlinePtr);
        }
        _gpuSurfaceAttached = false;
        IsGpuRenderActive = false;
        IsRenderedInHero = false;
        if (_player is not null)
        {
            _player.FrameAvailable -= OnFrameAvailable;
            _player.StateChanged -= OnPlayerStateChanged;
            _player.FileLoaded -= OnPlayerFileLoaded;
            _player.Dispose();
            _player = null;
        }
    }
}
