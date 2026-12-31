using System.Collections.ObjectModel;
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
    public void SetMutedDirect(bool muted) => _player?.SetMuted(muted);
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
                _player?.SetMuted(!value);
                if (value) _player?.SetVolume(100.0);
            }
            OnPropertyChanged(nameof(AudioGlyph));
            OnPropertyChanged(nameof(AudioBadgeLabel));
            OnPropertyChanged(nameof(BorderThicknessValue));
        }
    }

    public void ForceAudioActiveState(bool value, double activeVolumePercent = 100.0)
    {
        _player?.SetMuted(!value);
        _player?.SetVolume(value ? activeVolumePercent : 0.0);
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
            _player.SetMuted(!_isAudioActive);
            _player.SetVolume(_isAudioActive ? 100.0 : 0.0);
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

public sealed class VideoWallViewModel : ObservableObject, IDisposable
{
    private readonly AppServices _services;
    private readonly DispatcherQueue _dispatcher;
    private string _layout = "2x2";
    private string _streamInput = string.Empty;
    private string _statusMessage = string.Empty;
    private bool _isStatusOpen;

    private CancellationTokenSource? _crossfadeCts;
    private readonly WallCrossfadeTracker<VideoWallTileViewModel> _crossfadeTracker = new();
    public WallTrashUndoStack TrashUndoStack { get; } = new();
    public bool CanUndoTrash => TrashUndoStack.CanUndo;
    public event EventHandler? LayoutInvalidated;
    public ObservableCollection<VideoWallTileViewModel> Tiles { get; } = [];
    public ObservableCollection<VideoWallBookmarkEntry> Bookmarks { get; } = [];
    public ObservableCollection<VideoWallCollectionEntry> Collections { get; } = [];
    public bool HasBookmarks => Bookmarks.Count > 0;
    public bool HasCollections => Collections.Count > 0;
    public bool IsAnyAudioActive => Tiles.Any(t => t.IsAudioActive);
    public string MuteAllGlyph => IsAnyAudioActive ? "\uE767" : "\uE74F";
    private string? _lastActiveTileId;

    public string Layout
    {
        get => _layout;
        set
        {
            string normalized = value is "stageRail" or "spotlight" or "1x2" or "2x2" or "2x3" ? value : "stageRail";
            if (SetProperty(ref _layout, normalized))
            {
                _services.VideoWall.SetLayout(normalized);
                OnPropertyChanged(nameof(DesiredColumns));
                OnPropertyChanged(nameof(DesiredRows));
                OnPropertyChanged(nameof(IsStageRail));
                OnPropertyChanged(nameof(IsSpotlight));
                LayoutInvalidated?.Invoke(this, EventArgs.Empty);
            }
        }
    }

    public bool IsStageRail => string.Equals(Layout, "stageRail", StringComparison.OrdinalIgnoreCase);
    public bool IsSpotlight => string.Equals(Layout, "spotlight", StringComparison.OrdinalIgnoreCase);

    public int DesiredColumns => Layout switch
    {
        "spotlight" => 1,
        "1x2" => 2,
        "2x3" => 3,
        "stageRail" => 3,
        _ => 2,
    };

    public int DesiredRows => Layout switch
    {
        "spotlight" => 1,
        "1x2" => 1,
        _ => 2,
    };

    private DateTimeOffset _lastDirectorSwitch = DateTimeOffset.MinValue;
    private readonly Dictionary<string, DateTimeOffset> _tileCooldownUntil = new(StringComparer.OrdinalIgnoreCase);
    private bool _directorRunning;

    public bool DirectorRunning
    {
        get => _directorRunning;
        set => SetProperty(ref _directorRunning, value);
    }

    public void TickDirector()
    {
        if (!DirectorRunning || Tiles.Count < 2)
        {
            return;
        }
        string mode = _services.Preferences.Current.TubeWallDirectorMode;
        if (string.Equals(mode, "off", StringComparison.OrdinalIgnoreCase))
        {
            return;
        }
        var now = DateTimeOffset.UtcNow;
        double minHold = Math.Max(4.0, _services.Preferences.Current.TubeWallMinHoldSec);
        double maxHold = Math.Max(minHold, _services.Preferences.Current.TubeWallMaxHoldSec);
        double cooldown = Math.Max(0.0, _services.Preferences.Current.TubeWallCooldownSec);
        double elapsed = (now - _lastDirectorSwitch).TotalSeconds;
        if (elapsed < minHold)
        {
            return;
        }
        var current = Tiles.FirstOrDefault(t => t.IsAudioActive);
        var candidates = Tiles
            .Where(t => !t.IsWebTile && (current is null || !string.Equals(t.Id, current.Id, StringComparison.OrdinalIgnoreCase)))
            .Where(t => !_tileCooldownUntil.TryGetValue(t.Id, out var until) || now >= until)
            .ToList();
        if (candidates.Count == 0)
        {
            candidates = Tiles.Where(t => !t.IsWebTile && (current is null || t.Id != current.Id)).ToList();
        }
        if (candidates.Count == 0) return;

        VideoWallTileViewModel? pick;
        double currentHeat = 0;
        double pickHeat = 0;
        if (string.Equals(mode, "randomCruise", StringComparison.OrdinalIgnoreCase))
        {
            pick = elapsed >= maxHold ? candidates[Random.Shared.Next(candidates.Count)] : candidates[0];
        }
        else
        {
            pick = candidates
                .OrderByDescending(t => VideoWallService.SampleHeatAtPosition(t.SourceUri, t.CurrentPositionSeconds))
                .FirstOrDefault();
            currentHeat = current is not null ? VideoWallService.SampleHeatAtPosition(current.SourceUri, current.CurrentPositionSeconds) : 0;
            pickHeat = pick is not null ? VideoWallService.SampleHeatAtPosition(pick.SourceUri, pick.CurrentPositionSeconds) : 0;
        }
        if (pick is null) return;

        var action = WallLayoutHelper.EvaluateDirectorDecision(mode, elapsed, minHold, maxHold, currentHeat, pickHeat);
        if (action == WallDirectorDecision.Hold)
        {
            return;
        }
        foreach (var t in Tiles) t.IsUpNext = false;
        if (action == WallDirectorDecision.MarkUpNext)
        {
            pick.IsUpNext = true;
            return;
        }
        if (current is not null)
        {
            _tileCooldownUntil[current.Id] = now.AddSeconds(cooldown);
        }
        _lastDirectorSwitch = now;
        SelectAudioTile(pick);
    }

    public void ReloadBookmarksAndCollections()
    {
        Bookmarks.Clear();
        foreach (var b in _services.VideoWall.Document.Bookmarks) Bookmarks.Add(b);
        Collections.Clear();
        foreach (var c in _services.VideoWall.Document.Collections) Collections.Add(c);
        OnPropertyChanged(nameof(HasBookmarks));
        OnPropertyChanged(nameof(HasCollections));
    }

    public IReadOnlyList<double> GetBookmarkFractionsForTile(VideoWallTileViewModel tile)
    {
        double dur = Math.Max(1.0, tile.DurationSeconds);
        return Bookmarks
            .Where(b => string.Equals(b.SourceUri, tile.SourceUri, StringComparison.OrdinalIgnoreCase))
            .Select(b => Math.Clamp(b.PositionSeconds / dur, 0.0, 1.0))
            .ToList();
    }

    public void BookmarkActiveTile()
    {
        var active = Tiles.FirstOrDefault(t => t.IsHero) ?? Tiles.FirstOrDefault(t => t.IsAudioActive) ?? Tiles.FirstOrDefault();
        if (active is null) return;
        if (_services.VideoWall.AddBookmark(active.Title, active.SourceUri, active.CurrentPositionSeconds) is not null)
        {
            _services.TasteProfile.RecordBookmark(tags: null, channel: active.Title);
            ReloadBookmarksAndCollections();
            LayoutInvalidated?.Invoke(this, EventArgs.Empty);
            StatusMessage = $"Bookmarked '{active.Title}' at {SubtitleOverlayHelper.FormatTimestamp(active.CurrentPositionSeconds)}.";
            IsStatusOpen = true;
        }
    }

    public int WallFavoritesCount => _services.Favorites.ScanFavorites().Count;
    public int WallFeedsCount => _services.VideoWallFeeds.Feeds.Count;
    public int WallTasteSignalCount => _services.TasteProfile.SignalCount;

    public void RecordTileFavorite(VideoWallTileViewModel tile)
    {
        _services.TasteProfile.RecordFavorite(tags: null, channel: tile.Title);
        OnPropertyChanged(nameof(WallTasteSignalCount));
    }

    public void RecordTileTrash(VideoWallTileViewModel tile)
    {
        _services.TasteProfile.RecordTrash(tags: null, channel: tile.Title);
        OnPropertyChanged(nameof(WallTasteSignalCount));
    }

    public IReadOnlyList<VideoWallTileEntry> RankEntriesByTaste(IEnumerable<VideoWallTileEntry> candidates) =>
        candidates
            .OrderByDescending(c => _services.TasteProfile.ScoreCandidate(tags: null, channel: c.Title))
            .ToList();

    public void RenameBookmark(string id, string newTitle)
    {
        if (_services.VideoWall.RenameBookmark(id, newTitle))
        {
            ReloadBookmarksAndCollections();
        }
    }

    public void RemoveBookmark(string id)
    {
        if (_services.VideoWall.RemoveBookmark(id))
        {
            ReloadBookmarksAndCollections();
            LayoutInvalidated?.Invoke(this, EventArgs.Empty);
        }
    }

    public void SeekToBookmark(VideoWallBookmarkEntry bookmark)
    {
        var tile = Tiles.FirstOrDefault(t => string.Equals(t.SourceUri, bookmark.SourceUri, StringComparison.OrdinalIgnoreCase));
        if (tile is not null)
        {
            SelectAudioTile(tile);
            tile.SeekTo(bookmark.PositionSeconds);
        }
    }

    public void SaveCurrentCollection(string name)
    {
        if (Tiles.Count == 0 || string.IsNullOrWhiteSpace(name)) return;
        if (_services.VideoWall.SaveCollection(name, Tiles.Select(t => t.Id).ToList()) is not null)
        {
            ReloadBookmarksAndCollections();
        }
    }

    public void RenameCollection(string id, string newName)
    {
        if (_services.VideoWall.RenameCollection(id, newName))
        {
            ReloadBookmarksAndCollections();
        }
    }

    public void DeleteCollection(string id)
    {
        if (_services.VideoWall.DeleteCollection(id))
        {
            ReloadBookmarksAndCollections();
        }
    }

    public void LoadCollection(VideoWallCollectionEntry collection)
    {
        if (collection.TileIds.Count == 0) return;
        var first = Tiles.FirstOrDefault(t => collection.TileIds.Contains(t.Id, StringComparer.OrdinalIgnoreCase));
        if (first is not null)
        {
            SelectAudioTile(first);
        }
    }

    public void AdvanceToNextTile()
    {
        if (Tiles.Count < 2) return;
        int cur = Tiles.ToList().FindIndex(t => t.IsHero || t.IsAudioActive);
        int next = cur < 0 ? 0 : (cur + 1) % Tiles.Count;
        SelectAudioTile(Tiles[next]);
    }

    public VideoWallTileViewModel? ActiveHeroTile =>
        Tiles.FirstOrDefault(t => t.IsHero) ?? Tiles.FirstOrDefault(t => t.IsAudioActive) ?? Tiles.FirstOrDefault();

    public string ActiveTileFavoriteGlyph => ActiveHeroTile?.FavoriteGlyph ?? "\uE734";
    public int ActiveTileFavoriteLevel => ActiveHeroTile?.FavoriteLevel ?? 0;
    public string ActiveTileFavoriteTooltip => ActiveHeroTile is { FavoriteLevel: 2 }
        ? LocalizedStrings.Get("tubeWall_superFavorite", "Super Favorite")
        : LocalizedStrings.Get("tubeWall_favorite", "Favorite");

    public void CycleActiveTileFavorite()
    {
        var hero = ActiveHeroTile;
        if (hero is null) return;
        int next = _services.VideoWall.CycleTileFavoriteLevel(hero.Id);
        hero.FavoriteLevel = next;
        if (next > 0)
        {
            _services.TasteProfile.RecordFavorite(tags: null, channel: hero.Title);
            OnPropertyChanged(nameof(WallTasteSignalCount));
        }
        OnPropertyChanged(nameof(ActiveTileFavoriteGlyph));
        OnPropertyChanged(nameof(ActiveTileFavoriteLevel));
        OnPropertyChanged(nameof(ActiveTileFavoriteTooltip));
        StatusMessage = next switch
        {
            2 => $"{LocalizedStrings.Get("tubeWall_superFavorite", "Super Favorite")}: {hero.Title}",
            1 => $"{LocalizedStrings.Get("tubeWall_favorite", "Favorite")}: {hero.Title}",
            _ => $"Removed from favorites: {hero.Title}",
        };
        IsStatusOpen = true;
    }

    public bool SeekActiveTileToFirstPeak()
    {
        var hero = ActiveHeroTile;
        if (hero is null || hero.IsWebTile) return false;
        double? peak = WallLayoutHelper.FindFirstPeakSeconds(hero.HeatmapPoints);
        if (peak is not { } sec)
        {
            StatusMessage = "No heat peak detected for the active tile.";
            IsStatusOpen = true;
            return false;
        }
        hero.SeekTo(sec);
        StatusMessage = $"{LocalizedStrings.Get("wall_startFirstPeak", "Start at First Peak")} · {SubtitleOverlayHelper.FormatTimestamp(sec)}";
        IsStatusOpen = true;
        return true;
    }

    public bool SeekActiveTileToRandomHeatPoint(int? seed = null)
    {
        var hero = ActiveHeroTile;
        if (hero is null || hero.IsWebTile) return false;
        double? target = WallLayoutHelper.PickRandomHeatPointSeconds(hero.HeatmapPoints, seed);
        if (target is not { } sec)
        {
            StatusMessage = "No heat points available for the active tile.";
            IsStatusOpen = true;
            return false;
        }
        hero.SeekTo(sec);
        StatusMessage = $"{LocalizedStrings.Get("wall_randomHeatPoint", "Random Heat Point")} · {SubtitleOverlayHelper.FormatTimestamp(sec)}";
        IsStatusOpen = true;
        return true;
    }

    public void TrashActiveTile()
    {
        var hero = ActiveHeroTile;
        if (hero is null) return;
        int idx = Tiles.IndexOf(hero);
        TrashUndoStack.Push(hero.Entry, idx >= 0 ? idx : 0);
        RecordTileTrash(hero);
        RemoveTile(hero);
        OnPropertyChanged(nameof(CanUndoTrash));
        StatusMessage = $"Trashed '{hero.Title}'. {LocalizedStrings.Get("wall_undoTrash", "Undo Trash")} (Ctrl+Z).";
        IsStatusOpen = true;
    }

    public bool UndoLastTrash()
    {
        if (!TrashUndoStack.TryPop(out var trashed) || trashed is null)
        {
            return false;
        }
        if (!_services.VideoWall.InsertTileAt(trashed.Entry, trashed.Index))
        {
            StatusMessage = _services.VideoWall.StatusMessage ?? "Failed to restore trashed tile.";
            IsStatusOpen = true;
            return false;
        }
        bool isActive = _services.VideoWall.IsTileAudioActive(trashed.Entry.Id);
        var vm = CreateTileVm(trashed.Entry, isActive);
        int clampedIdx = Math.Clamp(trashed.Index, 0, Tiles.Count);
        Tiles.Insert(clampedIdx, vm);
        UpdateHeroFlags();
        OnPropertyChanged(nameof(CanUndoTrash));
        OnPropertyChanged(nameof(HasNoTiles));
        OnPropertyChanged(nameof(HasTiles));
        OnPropertyChanged(nameof(IsAnyAudioActive));
        OnPropertyChanged(nameof(MuteAllGlyph));
        LayoutInvalidated?.Invoke(this, EventArgs.Empty);
        vm.StartPlayback(autoPlay: true);
        return true;
    }

    public async Task TrimActiveTileClipAsync(double halfWindowSeconds = 30.0, CancellationToken ct = default)
    {
        var hero = ActiveHeroTile;
        if (hero is null) return;
        if (hero.IsWebTile)
        {
            StatusMessage = "Highlight clip trimming is available for local video files only.";
            IsStatusOpen = true;
            return;
        }
        string clipsDir = Path.Combine(_services.Favorites.PrimaryDirectory, "Clips");
        var (ok, outputPath, err) = await VideoWallClipHelper.TrimHighlightClipAsync(
            hero.SourceUri,
            hero.CurrentPositionSeconds,
            hero.DurationSeconds,
            halfWindowSeconds,
            clipsDir,
            ct);
        StatusMessage = ok && outputPath is not null
            ? $"Saved highlight clip: {outputPath}"
            : (err ?? "Failed to trim highlight clip.");
        IsStatusOpen = true;
    }

    public void CycleLayout()
    {
        Layout = Layout switch
        {
            "stageRail" => "spotlight",
            "spotlight" => "1x2",
            "1x2" => "2x2",
            "2x2" => "2x3",
            _ => "stageRail",
        };
    }

    public void ToggleMuteAll()
    {
        if (IsAnyAudioActive)
        {
            _lastActiveTileId = Tiles.FirstOrDefault(t => t.IsAudioActive)?.Id ?? _lastActiveTileId;
            MuteAll();
        }
        else
        {
            var restore = Tiles.FirstOrDefault(t => string.Equals(t.Id, _lastActiveTileId, StringComparison.OrdinalIgnoreCase))
                ?? Tiles.FirstOrDefault();
            if (restore is not null) SelectAudioTile(restore);
        }
    }

    public void ToggleHeroPlayPause()
    {
        var hero = Tiles.FirstOrDefault(t => t.IsHero) ?? Tiles.FirstOrDefault(t => t.IsAudioActive) ?? Tiles.FirstOrDefault();
        hero?.TogglePlayPause();
    }

    public string StreamInput
    {
        get => _streamInput;
        set => SetProperty(ref _streamInput, value);
    }

    public string StatusMessage
    {
        get => _statusMessage;
        set => SetProperty(ref _statusMessage, value);
    }

    public bool IsStatusOpen
    {
        get => _isStatusOpen;
        set => SetProperty(ref _isStatusOpen, value);
    }

    public bool HasNoTiles => Tiles.Count == 0;
    public bool HasTiles => Tiles.Count > 0;

    public VideoWallViewModel(AppServices services, DispatcherQueue dispatcher)
    {
        _services = services;
        _dispatcher = dispatcher;
        _layout = _services.VideoWall.Document.Layout;

        _services.Playback.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.VideoWall,
            pauseOrStop: PauseAllTiles,
            play: () => _dispatcher.TryEnqueue(ResumeActiveTile),
            togglePlayPause: () => _dispatcher.TryEnqueue(ToggleActiveTile)));
    }

    public Action<string>? OpenInCinemaHandler { get; set; }

    public void LoadTiles()
    {
        DisposeTiles();
        bool hasActive = false;
        VideoWallTileViewModel? activeVm = null;
        foreach (var entry in _services.VideoWall.Document.Tiles)
        {
            bool active = _services.VideoWall.IsTileAudioActive(entry.Id);
            var vm = CreateTileVm(entry, active);
            Tiles.Add(vm);
            if (active)
            {
                hasActive = true;
                activeVm = vm;
            }
        }
        UpdateHeroFlags();
        ReloadBookmarksAndCollections();
        OnPropertyChanged(nameof(HasNoTiles));
        OnPropertyChanged(nameof(HasTiles));
        OnPropertyChanged(nameof(IsAnyAudioActive));
        OnPropertyChanged(nameof(MuteAllGlyph));
        LayoutInvalidated?.Invoke(this, EventArgs.Empty);

        bool allowedToPlay = true;
        if (hasActive && activeVm is not null)
        {
            allowedToPlay = _services.Playback.ActivateSource(
                PlaybackSourceKind.VideoWall,
                activeVm.Title,
                $"Wall ({Layout})",
                isPlaying: true);
        }
        if (allowedToPlay)
        {
            foreach (var tile in Tiles)
            {
                tile.StartPlayback(autoPlay: true);
            }
        }

        if (_services.VideoWall.IsCorruptStore && !string.IsNullOrWhiteSpace(_services.VideoWall.StatusMessage))
        {
            StatusMessage = _services.VideoWall.StatusMessage!;
            IsStatusOpen = true;
        }
    }

    public void ShowError(string message)
    {
        StatusMessage = message;
        IsStatusOpen = true;
    }

    public bool AddTileFromInput()
    {
        if (!VideoWallService.ValidateSource(StreamInput, out string normalizedUri, out string kind, out string title, out string? error))
        {
            ShowError(error ?? "Enter a valid http:// or https:// stream URL or an existing local video path.");
            return false;
        }
        IsStatusOpen = false;
        AddTile(title, normalizedUri, kind);
        if (!IsStatusOpen)
        {
            StreamInput = string.Empty;
            return true;
        }
        return false;
    }

    public void AddTile(string title, string sourceUri, string kind)
    {
        var entry = _services.VideoWall.AddTile(title, sourceUri, kind);
        if (entry is null)
        {
            StatusMessage = _services.VideoWall.StatusMessage ?? "Enter a valid local file path or HTTPS stream URL.";
            IsStatusOpen = true;
            return;
        }
        bool isActive = _services.VideoWall.IsTileAudioActive(entry.Id);
        if (isActive)
        {
            // Enforce single active-audio invariant even if another window previously muted all tiles.
            foreach (var existing in Tiles)
            {
                existing.IsAudioActive = false;
            }
        }
        var vm = CreateTileVm(entry, isActive);
        Tiles.Add(vm);
        UpdateHeroFlags();
        OnPropertyChanged(nameof(HasNoTiles));
        OnPropertyChanged(nameof(HasTiles));
        OnPropertyChanged(nameof(IsAnyAudioActive));
        OnPropertyChanged(nameof(MuteAllGlyph));
        LayoutInvalidated?.Invoke(this, EventArgs.Empty);
        if (isActive)
        {
            if (_services.Playback.ActivateSource(PlaybackSourceKind.VideoWall, vm.Title, $"Wall ({Layout})", isPlaying: true))
            {
                vm.StartPlayback(autoPlay: true);
            }
        }
        else
        {
            vm.StartPlayback(autoPlay: true);
        }
    }

    private void UpdateHeroFlags()
    {
        var hero = Tiles.FirstOrDefault(t => t.IsAudioActive) ?? Tiles.FirstOrDefault();
        foreach (var t in Tiles)
        {
            t.IsHero = ReferenceEquals(t, hero);
        }
        OnPropertyChanged(nameof(ActiveTileFavoriteGlyph));
        OnPropertyChanged(nameof(ActiveTileFavoriteLevel));
        OnPropertyChanged(nameof(ActiveTileFavoriteTooltip));
    }

    private void CancelActiveCrossfade(VideoWallTileViewModel? keepUnmuted)
    {
        var oldCts = _crossfadeCts;
        _crossfadeCts = null;
        if (oldCts is not null)
        {
            try { oldCts.Cancel(); } catch { }
            try { oldCts.Dispose(); } catch { }
        }
        foreach (var stale in _crossfadeTracker.CancelAndCollectSuperseded(keepUnmuted))
        {
            stale.SetMutedDirect(true);
            stale.SetVolumeDirect(0);
        }
    }

    public void SelectAudioTile(VideoWallTileViewModel target)
    {
        if (!_services.VideoWall.SetActiveAudioTile(target.Id))
        {
            StatusMessage = _services.VideoWall.StatusMessage ?? "Failed to update active audio tile.";
            IsStatusOpen = true;
            return;
        }
        var previous = Tiles.FirstOrDefault(t => t.IsAudioActive && !ReferenceEquals(t, target));
        _lastActiveTileId = target.Id;
        target.IsUpNext = false;

        bool crossfade = _services.Preferences.Current.TubeWallAudioCrossfade
            && previous is not null
            && !previous.IsWebTile
            && !target.IsWebTile;

        CancelActiveCrossfade(keepUnmuted: crossfade ? previous : target);
        double targetVol = Math.Clamp(_services.Preferences.Current.Volume * 100.0, 20.0, 150.0);

        if (crossfade && previous is not null)
        {
            foreach (var tile in Tiles)
            {
                bool isTarget = ReferenceEquals(tile, target);
                bool isPrev = ReferenceEquals(tile, previous);
                if (isTarget || isPrev)
                {
                    tile.SetAudioActiveState(isTarget, applyImmediately: false);
                }
                else
                {
                    tile.ForceAudioActiveState(false);
                }
            }
            var cts = new CancellationTokenSource();
            _crossfadeCts = cts;
            long fadeGen = _crossfadeTracker.Begin(previous, target);
            target.SetMutedDirect(false);
            target.SetVolumeDirect(0);
            _ = RunCrossfadeAsync(previous, target, targetVol, fadeGen, cts.Token);
        }
        else
        {
            foreach (var tile in Tiles)
            {
                tile.ForceAudioActiveState(ReferenceEquals(tile, target), targetVol);
            }
        }

        UpdateHeroFlags();
        OnPropertyChanged(nameof(IsAnyAudioActive));
        OnPropertyChanged(nameof(MuteAllGlyph));
        LayoutInvalidated?.Invoke(this, EventArgs.Empty);
        _services.Playback.ActivateSource(
            PlaybackSourceKind.VideoWall,
            target.Title,
            $"Wall ({Layout})",
            isPlaying: target.IsPlaying);
    }

    private async Task RunCrossfadeAsync(
        VideoWallTileViewModel outgoing,
        VideoWallTileViewModel incoming,
        double targetVol,
        long fadeGen,
        CancellationToken ct)
    {
        int steps = Math.Max(1, WallLayoutHelper.DefaultCrossfadeDurationMs / WallLayoutHelper.CrossfadeStepMs);
        try
        {
            for (int i = 1; i <= steps; i++)
            {
                await Task.Delay(WallLayoutHelper.CrossfadeStepMs, ct);
                double t = (double)i / steps;
                var (fadeOut, fadeIn) = WallLayoutHelper.ComputeCrossfadeVolumes(t, targetVol);
                outgoing.SetVolumeDirect(fadeOut);
                incoming.SetVolumeDirect(fadeIn);
            }
            if (_crossfadeTracker.TryComplete(fadeGen))
            {
                outgoing.SetMutedDirect(true);
                outgoing.SetVolumeDirect(0);
                incoming.SetVolumeDirect(targetVol);
            }
        }
        catch (OperationCanceledException)
        {
            // Physical mute/zero of superseded outgoing/incoming tiles is enforced synchronously in CancelActiveCrossfade.
        }
    }

    public void MuteAll()
    {
        CancelActiveCrossfade(keepUnmuted: null);
        _services.VideoWall.SetActiveAudioTile(null);
        foreach (var tile in Tiles)
        {
            tile.ForceAudioActiveState(false);
        }
        OnPropertyChanged(nameof(IsAnyAudioActive));
        OnPropertyChanged(nameof(MuteAllGlyph));
        _services.Playback.ClearActiveSource(PlaybackSourceKind.VideoWall);
    }

    public void PauseAllTiles()
    {
        foreach (var tile in Tiles.ToList())
        {
            tile.Pause();
        }
    }

    private void ResumeActiveTile()
    {
        var active = Tiles.FirstOrDefault(t => t.IsAudioActive) ?? Tiles.FirstOrDefault();
        active?.Play();
    }

    private void ToggleActiveTile()
    {
        var active = Tiles.FirstOrDefault(t => t.IsAudioActive) ?? Tiles.FirstOrDefault();
        active?.TogglePlayPause();
    }

    private VideoWallTileViewModel CreateTileVm(VideoWallTileEntry entry, bool isActive)
    {
        var vm = new VideoWallTileViewModel(
            entry,
            _dispatcher,
            isActive,
            onAudioRequested: SelectAudioTile,
            onRemoveRequested: RemoveTile,
            onOpenCinemaRequested: t => OpenInCinemaHandler?.Invoke(t.SourceUri),
            isPreCueEnabled: () => _services.Preferences.Current.TubeWallPreCueEnabled,
            getDirectorMode: () => _services.Preferences.Current.TubeWallDirectorMode);
        vm.TileStateChanged += OnTileStateChanged;
        return vm;
    }

    private void OnTileStateChanged(object? sender, VideoWallTileViewModel tile)
    {
        if (tile.IsAudioActive)
        {
            _services.Playback.UpdateState(
                PlaybackSourceKind.VideoWall,
                isPlaying: tile.IsPlaying,
                title: tile.Title,
                subtitle: $"Wall ({Layout})");
        }
    }

    private void RemoveTile(VideoWallTileViewModel tile)
    {
        if (!_services.VideoWall.RemoveTile(tile.Id))
        {
            StatusMessage = _services.VideoWall.StatusMessage ?? "Could not persist wall removal.";
            IsStatusOpen = true;
            return;
        }

        bool wasActive = tile.IsAudioActive;
        CancelActiveCrossfade(keepUnmuted: null);
        tile.TileStateChanged -= OnTileStateChanged;
        Tiles.Remove(tile);
        tile.Dispose();

        string? nextActiveId = _services.VideoWall.Document.ActiveAudioTileId;
        VideoWallTileViewModel? replacement = null;
        double targetVol = Math.Clamp(_services.Preferences.Current.Volume * 100.0, 20.0, 150.0);
        foreach (var t in Tiles)
        {
            bool match = nextActiveId is not null
                && string.Equals(t.Id, nextActiveId, StringComparison.OrdinalIgnoreCase);
            t.ForceAudioActiveState(match, targetVol);
            if (match)
            {
                replacement = t;
            }
        }

        if (wasActive)
        {
            if (replacement is not null)
            {
                _services.Playback.UpdateState(
                    PlaybackSourceKind.VideoWall,
                    isPlaying: replacement.IsPlaying,
                    title: replacement.Title,
                    subtitle: $"Wall ({Layout})");
            }
            else
            {
                _services.Playback.ClearActiveSource(PlaybackSourceKind.VideoWall);
            }
        }

        UpdateHeroFlags();
        OnPropertyChanged(nameof(HasNoTiles));
        OnPropertyChanged(nameof(HasTiles));
        OnPropertyChanged(nameof(IsAnyAudioActive));
        OnPropertyChanged(nameof(MuteAllGlyph));
        LayoutInvalidated?.Invoke(this, EventArgs.Empty);
    }

    private void DisposeTiles()
    {
        CancelActiveCrossfade(keepUnmuted: null);
        foreach (var tile in Tiles)
        {
            tile.TileStateChanged -= OnTileStateChanged;
            tile.Dispose();
        }
        Tiles.Clear();
    }

    public void Dispose()
    {
        _services.Playback.UnregisterSource(PlaybackSourceKind.VideoWall);
        DisposeTiles();
    }
}
