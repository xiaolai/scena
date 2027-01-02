using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Microsoft.UI.Dispatching;
using Scena.Windows.Models;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed partial class VideoWallViewModel : ObservableObject, IDisposable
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
    public ObservableCollection<VideoWallTileViewModel> VisibleTiles { get; } = [];
    public ObservableCollection<VideoWallBookmarkEntry> Bookmarks { get; } = [];
    public ObservableCollection<VideoWallCollectionEntry> Collections { get; } = [];
    private int _currentPage;
    private int _totalPages = 1;
    private bool _hasPrevPage;
    private bool _hasNextPage;

    public int PageSize => Layout switch
    {
        "spotlight" => 1,
        "1x2" => 2,
        "2x2" => 4,
        "2x3" => 6,
        _ => 6, // stageRail
    };

    public int CurrentPage => _currentPage;
    public int TotalPages => _totalPages;
    public bool HasPrevPage => _hasPrevPage;
    public bool HasNextPage => _hasNextPage;
    public bool ShowPaginationControls => _totalPages > 1;
    public string PageIndicatorText => _totalPages > 0 ? $"{_currentPage + 1} / {_totalPages}" : "0 / 0";

    public void RefreshPagination()
    {
        var paged = WallLayoutHelper.Paginate(Tiles.ToList(), _currentPage, PageSize);
        _currentPage = paged.Page;
        _totalPages = paged.TotalPages;
        _hasPrevPage = paged.HasPrev;
        _hasNextPage = paged.HasNext;
        VisibleTiles.Clear();
        foreach (var tile in paged.Items) VisibleTiles.Add(tile);
        OnPropertyChanged(nameof(CurrentPage));
        OnPropertyChanged(nameof(TotalPages));
        OnPropertyChanged(nameof(HasPrevPage));
        OnPropertyChanged(nameof(HasNextPage));
        OnPropertyChanged(nameof(ShowPaginationControls));
        OnPropertyChanged(nameof(PageIndicatorText));
    }

    public void PrevPage()
    {
        if (!_hasPrevPage) return;
        _currentPage = Math.Max(0, _currentPage - 1);
        RefreshPagination();
        LayoutInvalidated?.Invoke(this, EventArgs.Empty);
    }

    public void NextPage()
    {
        if (!_hasNextPage) return;
        _currentPage++;
        RefreshPagination();
        LayoutInvalidated?.Invoke(this, EventArgs.Empty);
    }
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
                OnPropertyChanged(nameof(PageSize));
                RefreshPagination();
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

        _services.VideoWallAudioReloadRequested += OnVideoWallAudioReloadRequested;
        _services.Playback.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.VideoWall,
            pauseOrStop: () =>
            {
                if (_dispatcher.HasThreadAccess) PauseAllTiles();
                else _dispatcher.TryEnqueue(PauseAllTiles);
            },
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
        RefreshPagination();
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
        RefreshPagination();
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
        RefreshPagination();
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
        VisibleTiles.Clear();
    }

    private void OnVideoWallAudioReloadRequested(object? sender, EventArgs e)
    {
        void Reload()
        {
            foreach (var tile in Tiles)
            {
                if (tile.IsAudioActive)
                {
                    tile.ReloadAudioOutputIfLoaded();
                }
            }
        }
        if (_dispatcher.HasThreadAccess) Reload();
        else _dispatcher.TryEnqueue(Reload);
    }

    public void Dispose()
    {
        _services.VideoWallAudioReloadRequested -= OnVideoWallAudioReloadRequested;
        _services.Playback.UnregisterSource(PlaybackSourceKind.VideoWall);
        DisposeTiles();
    }
}
