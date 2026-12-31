using Scena.Windows.Models;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed partial class VideoWallViewModel
{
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
        RefreshPagination();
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

    public bool ShuffleTiles(ulong? seed = null)
    {
        if (Tiles.Count <= 1) return false;
        var shuffled = WallLayoutHelper.ShuffleTiles(Tiles.ToList(), seed);
        var entries = shuffled.Select(t => t.Entry).ToList();
        _ = _services.VideoWall.Update(doc =>
        {
            doc.Tiles = entries;
        });
        Tiles.Clear();
        foreach (var t in shuffled) Tiles.Add(t);
        _currentPage = 0;
        UpdateHeroFlags();
        RefreshPagination();
        LayoutInvalidated?.Invoke(this, EventArgs.Empty);
        StatusMessage = LocalizedStrings.Get("wall_shuffledTiles", "Shuffled tile order.");
        IsStatusOpen = true;
        return true;
    }

    public int AddFolderRecursive(string folderPath)
    {
        var scanned = WallLayoutHelper.ScanWallFolder(folderPath, _services.Preferences.Current.HiddenFolders);
        if (scanned.Count == 0)
        {
            StatusMessage = "No supported video files found in folder.";
            IsStatusOpen = true;
            return 0;
        }
        var existing = new HashSet<string>(
            Tiles.Select(t => t.SourceUri),
            StringComparer.OrdinalIgnoreCase);
        int added = 0;
        foreach (var file in scanned)
        {
            if (existing.Contains(file.Path)) continue;
            string title = Path.GetFileNameWithoutExtension(file.FileName);
            AddTile(title, file.Path, "local");
            existing.Add(file.Path);
            added++;
        }
        StatusMessage = added > 0
            ? $"Added {added} video tile(s) from folder."
            : "All videos in that folder are already on the Wall.";
        IsStatusOpen = true;
        return added;
    }
}
