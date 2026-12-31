using System.Text.RegularExpressions;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

public sealed record LibraryCardProgress(
    double? PositionSeconds,
    double? DurationSeconds,
    bool IsCompleted,
    bool IsPinned)
{
    public double ProgressFraction =>
        !IsCompleted && DurationSeconds is > 0 && PositionSeconds is > 0
            ? Math.Clamp(PositionSeconds.Value / DurationSeconds.Value, 0.0, 1.0)
            : 0.0;

    public bool HasProgressBar => ProgressFraction > 0.01 && ProgressFraction < 0.99 && !IsCompleted;
}

public sealed class LibraryCardEntry
{
    public bool IsShowGroup { get; init; }
    public string GroupKey { get; init; } = string.Empty;
    public string DisplayTitle { get; init; } = string.Empty;
    public string? PosterPath { get; init; }
    public string TopRightBadge { get; init; } = string.Empty;
    public string ImdbBadge { get; init; } = string.Empty;
    public string DurationBadge { get; init; } = string.Empty;
    public string UnwatchedPill { get; init; } = string.Empty;
    public bool HasUnwatchedPill => !string.IsNullOrEmpty(UnwatchedPill);
    public bool HasDurationBadge => !string.IsNullOrEmpty(DurationBadge);
    public bool IsWatched { get; init; }
    public bool IsPinned { get; init; }
    public double ProgressFraction { get; init; }
    public bool HasProgressBar => ProgressFraction > 0.01 && !IsWatched;
    public double ProgressTrackWidth { get; init; } = 168;
    public double ProgressFillWidth => Math.Round(ProgressTrackWidth * Math.Clamp(ProgressFraction, 0, 1));
    public int EpisodeCount { get; init; }
    public int UnwatchedCount { get; init; }
    public int SeasonCount { get; init; }
    public bool IsAllWatched => IsShowGroup && EpisodeCount > 0 && UnwatchedCount == 0;
    public LocalMediaItem? PrimaryItem { get; init; }
    public IReadOnlyList<LocalMediaItem> ShowEpisodes { get; init; } = [];
    public string? FilePath => PrimaryItem?.FilePath;
}

/// <summary>
/// Pure WinUI-free TV show grouping, watched-state aggregation, progress/pin lookup, and relative-time
/// localization helpers shared across LibraryViewModel, RecentlyEnjoyedViewModel, and headless xUnit tests.
/// </summary>
public static class LibraryGroupingHelper
{
    private static readonly Regex SeasonFolderRegex = new(
        @"^(?:season\s*\d+|s\d{1,3}|specials|第\s*\d+\s*季)$",
        RegexOptions.Compiled | RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

    public static string NormalizeMediaKey(string? path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return string.Empty;
        }
        try
        {
            return Path.GetFullPath(path.Trim()).ToLowerInvariant();
        }
        catch
        {
            return path.Trim().ToLowerInvariant();
        }
    }

    /// <summary>
    /// Extracts the canonical show root directory from an episode path, stripping a trailing
    /// <c>Season N</c> / <c>Sxx</c> / <c>Specials</c> folder when present.
    /// </summary>
    public static string ResolveShowDirectory(string? filePath)
    {
        if (string.IsNullOrWhiteSpace(filePath))
        {
            return string.Empty;
        }
        try
        {
            // Normalize cross-platform Windows backslashes on non-Windows test hosts as well.
            string normalized = filePath.Trim().Replace('\\', Path.DirectorySeparatorChar).Replace('/', Path.DirectorySeparatorChar);
            string? dir = Path.GetDirectoryName(normalized);
            if (string.IsNullOrWhiteSpace(dir))
            {
                return string.Empty;
            }
            string leaf = Path.GetFileName(dir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
            if (SeasonFolderRegex.IsMatch(leaf))
            {
                string? parent = Path.GetDirectoryName(dir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
                if (!string.IsNullOrWhiteSpace(parent))
                {
                    return parent.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                }
            }
            return dir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        }
        catch
        {
            return string.Empty;
        }
    }

    public static string ResolveShowDisplayTitle(LocalMediaItem item)
    {
        if (!string.IsNullOrWhiteSpace(item.ShowTitle))
        {
            return item.ShowTitle!.Trim();
        }
        if (!string.IsNullOrWhiteSpace(item.DisplayTitle))
        {
            return item.DisplayTitle.Trim();
        }
        string showDir = !string.IsNullOrWhiteSpace(item.ShowDirectory)
            ? item.ShowDirectory!
            : ResolveShowDirectory(item.FilePath);
        return string.IsNullOrWhiteSpace(showDir) ? item.FileName : Path.GetFileName(showDir);
    }

    /// <summary>
    /// Stable TV show grouping key combining normalized show directory and canonical show title
    /// (NEVER overwritten episode NFO titles). Keeps multi-episode shows together even when individual
    /// episodes carry distinct &lt;episodedetails&gt;&lt;title&gt; values, and separates distinct shows
    /// that share episode names like "Pilot".
    /// </summary>
    public static string ResolveShowGroupKey(LocalMediaItem item)
    {
        string showDir = !string.IsNullOrWhiteSpace(item.ShowDirectory)
            ? item.ShowDirectory!.Trim().Replace('\\', '/').TrimEnd('/').ToLowerInvariant()
            : ResolveShowDirectory(item.FilePath).Replace('\\', '/').TrimEnd('/').ToLowerInvariant();
        string showTitle = ResolveShowDisplayTitle(item).ToLowerInvariant();
        return $"{showDir}|{showTitle}";
    }

    public static bool ComputeSelectionIsWatched(
        LibraryCardEntry? card,
        IReadOnlyDictionary<string, WatchHistoryEntry> historyLookup)
    {
        if (card is null)
        {
            return false;
        }
        if (card.IsShowGroup)
        {
            return card.ShowEpisodes.Count > 0
                && card.ShowEpisodes.All(ep =>
                    historyLookup.TryGetValue(NormalizeMediaKey(ep.FilePath), out var h) && h.IsCompleted);
        }
        if (card.PrimaryItem is null)
        {
            return false;
        }
        return historyLookup.TryGetValue(NormalizeMediaKey(card.PrimaryItem.FilePath), out var entry)
            && entry.IsCompleted;
    }

    /// <summary>
    /// Selects only the episodes that actually need updating so marking a partially watched show
    /// as watched NEVER resets already-completed episodes or wipes unrelated progress.
    /// </summary>
    public static IReadOnlyList<LocalMediaItem> ResolveEpisodesToMark(
        LibraryCardEntry card,
        bool markCompleted,
        IReadOnlyDictionary<string, WatchHistoryEntry> historyLookup)
    {
        if (!card.IsShowGroup)
        {
            return card.PrimaryItem is not null ? [card.PrimaryItem] : [];
        }
        if (markCompleted)
        {
            return card.ShowEpisodes
                .Where(ep => !(historyLookup.TryGetValue(NormalizeMediaKey(ep.FilePath), out var h) && h.IsCompleted))
                .ToList();
        }
        return card.ShowEpisodes
            .Where(ep => historyLookup.TryGetValue(NormalizeMediaKey(ep.FilePath), out var h) && h.IsCompleted)
            .ToList();
    }

    public static Dictionary<string, WatchHistoryEntry> BuildLocalHistoryLookup(IEnumerable<WatchHistoryEntry> entries)
    {
        var map = new Dictionary<string, WatchHistoryEntry>(StringComparer.OrdinalIgnoreCase);
        foreach (var entry in entries)
        {
            if (string.IsNullOrWhiteSpace(entry.ResumeTarget))
            {
                continue;
            }
            bool isLocal = string.Equals(entry.SourceKind, "localFile", StringComparison.OrdinalIgnoreCase)
                || string.Equals(entry.SourcePluginID, "com.scenaplayer.plugin.library", StringComparison.OrdinalIgnoreCase);
            if (!isLocal)
            {
                continue;
            }
            string key = NormalizeMediaKey(entry.ResumeTarget);
            if (!string.IsNullOrEmpty(key) && !map.ContainsKey(key))
            {
                map[key] = entry;
            }
        }
        return map;
    }

    public static string FormatShortDuration(double? durationSeconds)
    {
        if (durationSeconds is not > 0 || !double.IsFinite(durationSeconds.Value))
        {
            return string.Empty;
        }
        var ts = TimeSpan.FromSeconds(durationSeconds.Value);
        if (ts.TotalHours >= 1)
        {
            return $"{(int)ts.TotalHours}:{ts.Minutes:00}:{ts.Seconds:00}";
        }
        return $"{ts.Minutes}:{ts.Seconds:00}";
    }

    public static string FormatLocalizedRelativeTime(string iso, DateTimeOffset? nowOverride = null, bool? isChineseOverride = null)
    {
        if (!DateTimeOffset.TryParse(iso, out var ts))
        {
            return string.Empty;
        }
        bool useChinese = isChineseOverride ?? LocalizedStrings.IsChinese;
        var now = nowOverride ?? DateTimeOffset.UtcNow;
        var age = now - ts;
        if (age.TotalMinutes < 1)
        {
            return isChineseOverride.HasValue
                ? LocalizedStrings.GetForLanguage(useChinese, "history_justNow", "Just now")
                : LocalizedStrings.Get("history_justNow", "Just now");
        }
        if (age.TotalHours < 1)
        {
            int m = Math.Max(1, (int)age.TotalMinutes);
            return isChineseOverride.HasValue
                ? LocalizedStrings.FormatForLanguage(useChinese, "history_minutesAgo", "{0}m ago", m)
                : LocalizedStrings.Format("history_minutesAgo", "{0}m ago", m);
        }
        if (age.TotalDays < 1)
        {
            int h = Math.Max(1, (int)age.TotalHours);
            return isChineseOverride.HasValue
                ? LocalizedStrings.FormatForLanguage(useChinese, "history_hoursAgo", "{0}h ago", h)
                : LocalizedStrings.Format("history_hoursAgo", "{0}h ago", h);
        }
        if (age.TotalDays < 14)
        {
            int d = Math.Max(1, (int)age.TotalDays);
            return isChineseOverride.HasValue
                ? LocalizedStrings.FormatForLanguage(useChinese, "history_daysAgo", "{0}d ago", d)
                : LocalizedStrings.Format("history_daysAgo", "{0}d ago", d);
        }
        int w = Math.Max(1, (int)(age.TotalDays / 7));
        return isChineseOverride.HasValue
            ? LocalizedStrings.FormatForLanguage(useChinese, "history_weeksAgo", "{0}w ago", w)
            : LocalizedStrings.Format("history_weeksAgo", "{0}w ago", w);
    }

    public static IReadOnlyList<LibraryCardEntry> BuildLibraryCards(
        IEnumerable<LocalMediaItem> items,
        IReadOnlyDictionary<string, WatchHistoryEntry> historyLookup,
        ISet<string>? pinnedPaths,
        string filter,
        string searchQuery,
        string? activeShowKey,
        int? activeSeasonFilter = null,
        bool? isChineseOverride = null)
    {
        bool useChinese = isChineseOverride ?? LocalizedStrings.IsChinese;
        string query = searchQuery.Trim();
        var categoryFiltered = items.Where(item =>
        {
            if (filter == "movies" && item.Kind != "movie") return false;
            if (filter == "tv" && item.Kind != "episode") return false;
            if (filter == "audio" && item.Kind != "audio") return false;
            return true;
        }).ToList();

        static bool MatchesQuery(LocalMediaItem item, string q) =>
            string.IsNullOrEmpty(q)
            || item.DisplayTitle.Contains(q, StringComparison.OrdinalIgnoreCase)
            || (item.ShowTitle?.Contains(q, StringComparison.OrdinalIgnoreCase) ?? false)
            || item.FileName.Contains(q, StringComparison.OrdinalIgnoreCase)
            || (item.EpisodeTitle?.Contains(q, StringComparison.OrdinalIgnoreCase) ?? false);

        // Drill-in mode: match strictly by canonical show GroupKey (with fallback to ShowTitle/DisplayTitle).
        if (!string.IsNullOrWhiteSpace(activeShowKey))
        {
            string target = activeShowKey.Trim();
            var episodes = categoryFiltered
                .Where(i => i.Kind == "episode" && (
                    string.Equals(ResolveShowGroupKey(i), target, StringComparison.OrdinalIgnoreCase)
                    || (!target.Contains('|') && string.Equals(ResolveShowDisplayTitle(i), target, StringComparison.OrdinalIgnoreCase))))
                .Where(i => !activeSeasonFilter.HasValue || (i.Season ?? 0) == activeSeasonFilter.Value)
                .Where(i => MatchesQuery(i, query))
                .OrderBy(i => i.Season ?? int.MaxValue)
                .ThenBy(i => i.Episode ?? int.MaxValue)
                .ThenBy(i => i.FileName, StringComparer.OrdinalIgnoreCase);

            return episodes.Select(ep => BuildItemCard(ep, historyLookup, pinnedPaths)).ToList();
        }

        // Top-level view: group ALL TV episodes first so ShowEpisodes/UnwatchedCount/IsWatched
        // stay canonical even when a search query matches only one episode.
        bool shouldGroupShows = filter is "all" or "tv";
        if (!shouldGroupShows)
        {
            return categoryFiltered
                .Where(item => MatchesQuery(item, query))
                .Select(item => BuildItemCard(item, historyLookup, pinnedPaths))
                .ToList();
        }

        // Top-level view: delegate canonical movie/audio/show grouping to Rust core when available.
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var payloadItems = categoryFiltered.Select(item =>
            {
                string norm = NormalizeMediaKey(item.FilePath);
                historyLookup.TryGetValue(norm, out var h);
                bool completed = h?.IsCompleted == true;
                bool inProgress = !completed && h?.PositionSeconds is > 0;
                return new
                {
                    id = item.FilePath,
                    path = item.FilePath,
                    title = item.DisplayTitle,
                    mediaKind = item.Kind == "audio" ? "audio" : "video",
                    parsedKind = item.Kind,
                    showTitle = item.ShowTitle,
                    showKey = item.Kind == "episode" ? ResolveShowGroupKey(item) : null,
                    year = item.Year,
                    season = item.Season,
                    episode = item.Episode,
                    tmdbId = item.TmdbId,
                    imdbId = item.ImdbId,
                    isCompleted = completed,
                    isInProgress = inProgress,
                    lastWatchedAt = h?.LastWatchedAt,
                };
            }).ToList();
            var grouped = kernel.DispatchData("library.group_items", new { items = payloadItems });
            var byPath = new Dictionary<string, LocalMediaItem>(StringComparer.OrdinalIgnoreCase);
            foreach (var it in categoryFiltered) byPath[it.FilePath] = it;

            var coreCards = new List<LibraryCardEntry>();
            foreach (string bucketName in new[] { "movies", "audio" })
            {
                if (!grouped.TryGetProperty(bucketName, out var arr) || arr.ValueKind != System.Text.Json.JsonValueKind.Array) continue;
                foreach (var el in arr.EnumerateArray())
                {
                    string? p = el.TryGetProperty("path", out var pe) ? pe.GetString() : null;
                    if (p is not null && byPath.TryGetValue(p, out var item) && MatchesQuery(item, query))
                    {
                        coreCards.Add(BuildItemCard(item, historyLookup, pinnedPaths));
                    }
                }
            }
            if (grouped.TryGetProperty("shows", out var showArr) && showArr.ValueKind == System.Text.Json.JsonValueKind.Array)
            {
                foreach (var sh in showArr.EnumerateArray())
                {
                    var eps = new List<LocalMediaItem>();
                    var seasons = new HashSet<int>();
                    if (sh.TryGetProperty("seasons", out var sArr) && sArr.ValueKind == System.Text.Json.JsonValueKind.Array)
                    {
                        foreach (var sea in sArr.EnumerateArray())
                        {
                            if (sea.TryGetProperty("seasonNumber", out var sn)) seasons.Add(sn.GetInt32());
                            if (!sea.TryGetProperty("episodes", out var epArr) || epArr.ValueKind != System.Text.Json.JsonValueKind.Array) continue;
                            foreach (var epEl in epArr.EnumerateArray())
                            {
                                string? epPath = epEl.TryGetProperty("path", out var pe) ? pe.GetString() : null;
                                if (epPath is not null && byPath.TryGetValue(epPath, out var epItem)) eps.Add(epItem);
                            }
                        }
                    }
                    if (eps.Count == 0) continue;
                    string title = sh.TryGetProperty("title", out var tEl) ? tEl.GetString() ?? ResolveShowDisplayTitle(eps[0]) : ResolveShowDisplayTitle(eps[0]);
                    if (!string.IsNullOrEmpty(query)
                        && !title.Contains(query, StringComparison.OrdinalIgnoreCase)
                        && !eps.Any(ep => MatchesQuery(ep, query))) continue;
                    int unwatched = sh.TryGetProperty("unwatchedEpisodes", out var uw) ? uw.GetInt32() : 0;
                    string showId = sh.TryGetProperty("id", out var sid) ? sid.GetString() ?? ResolveShowGroupKey(eps[0]) : ResolveShowGroupKey(eps[0]);
                    string? poster = eps.Select(e => e.EffectiveArtworkPath).FirstOrDefault(p => !string.IsNullOrWhiteSpace(p));
                    double? bestImdb = eps.Where(e => e.ImdbRating is > 0).Select(e => e.ImdbRating).Max();
                    bool anyPinned = pinnedPaths is not null && eps.Any(e => pinnedPaths.Contains(NormalizeMediaKey(e.FilePath)));
                    string unwatchedPill = unwatched > 0
                        ? (isChineseOverride.HasValue
                            ? LocalizedStrings.FormatForLanguage(useChinese, "library_unwatchedCountFormat", "{0} left", unwatched)
                            : LocalizedStrings.Format("library_unwatchedCountFormat", "{0} left", unwatched))
                        : string.Empty;
                    string seasonArg = useChinese
                        ? (seasons.Count > 0 ? seasons.First() : 1).ToString(System.Globalization.CultureInfo.InvariantCulture)
                        : (seasons.Count > 0 ? seasons.First() : 1).ToString("00", System.Globalization.CultureInfo.InvariantCulture);
                    string seasonBadge = seasons.Count > 1
                        ? (isChineseOverride.HasValue
                            ? LocalizedStrings.FormatForLanguage(useChinese, "library_winLibrarySeasonsCountFormat", "{0}S", seasons.Count)
                            : LocalizedStrings.Format("library_winLibrarySeasonsCountFormat", "{0}S", seasons.Count))
                        : (isChineseOverride.HasValue
                            ? LocalizedStrings.FormatForLanguage(useChinese, "library_winLibrarySeasonShortFormat", "S{0}", seasonArg)
                            : LocalizedStrings.Format("library_winLibrarySeasonShortFormat", "S{0}", seasonArg));
                    string epBadge = isChineseOverride.HasValue
                        ? LocalizedStrings.FormatForLanguage(useChinese, "library_winLibraryEpisodeBadgeFormat", "{0} · {1} ep", seasonBadge, eps.Count)
                        : LocalizedStrings.Format("library_winLibraryEpisodeBadgeFormat", "{0} · {1} ep", seasonBadge, eps.Count);
                    coreCards.Add(new LibraryCardEntry
                    {
                        IsShowGroup = true,
                        GroupKey = showId,
                        DisplayTitle = title,
                        PosterPath = poster,
                        TopRightBadge = epBadge,
                        ImdbBadge = bestImdb is > 0 ? $"IMDb {bestImdb.Value:0.0}" : string.Empty,
                        UnwatchedPill = unwatchedPill,
                        IsWatched = unwatched == 0,
                        IsPinned = anyPinned,
                        EpisodeCount = eps.Count,
                        UnwatchedCount = unwatched,
                        SeasonCount = Math.Max(1, seasons.Count),
                        PrimaryItem = eps[0],
                        ShowEpisodes = eps,
                    });
                }
            }
            return filter == "tv"
                ? coreCards.OrderBy(c => c.DisplayTitle, StringComparer.OrdinalIgnoreCase).ToList()
                : coreCards;
        }

        var cards = new List<LibraryCardEntry>();
        var showBuckets = new Dictionary<string, List<LocalMediaItem>>(StringComparer.OrdinalIgnoreCase);
        var showOrder = new List<string>();

        foreach (var item in categoryFiltered)
        {
            if (item.Kind == "episode")
            {
                string key = ResolveShowGroupKey(item);
                if (!showBuckets.TryGetValue(key, out var list))
                {
                    list = [];
                    showBuckets[key] = list;
                    showOrder.Add(key);
                }
                list.Add(item);
            }
            else if (MatchesQuery(item, query))
            {
                cards.Add(BuildItemCard(item, historyLookup, pinnedPaths));
            }
        }

        foreach (string showKey in showOrder.OrderBy(k => ResolveShowDisplayTitle(showBuckets[k][0]), StringComparer.OrdinalIgnoreCase))
        {
            var eps = showBuckets[showKey]
                .OrderBy(e => e.Season ?? int.MaxValue)
                .ThenBy(e => e.Episode ?? int.MaxValue)
                .ToList();
            if (eps.Count == 0)
            {
                continue;
            }

            if (!string.IsNullOrEmpty(query)
                && !ResolveShowDisplayTitle(eps[0]).Contains(query, StringComparison.OrdinalIgnoreCase)
                && !eps.Any(ep => MatchesQuery(ep, query)))
            {
                continue;
            }

            int watchedCount = 0;
            int anyPinned = 0;
            double? bestImdb = null;
            string? poster = null;
            var seasons = new HashSet<int>();
            foreach (var ep in eps)
            {
                if (poster is null && !string.IsNullOrWhiteSpace(ep.EffectiveArtworkPath))
                {
                    poster = ep.EffectiveArtworkPath;
                }
                if (ep.ImdbRating is > 0 && (bestImdb is null || ep.ImdbRating > bestImdb))
                {
                    bestImdb = ep.ImdbRating;
                }
                seasons.Add(ep.Season ?? 1);
                string norm = NormalizeMediaKey(ep.FilePath);
                if (historyLookup.TryGetValue(norm, out var h) && h.IsCompleted)
                {
                    watchedCount++;
                }
                if (pinnedPaths is not null && pinnedPaths.Contains(norm))
                {
                    anyPinned++;
                }
            }

            int unwatched = eps.Count - watchedCount;
            string unwatchedPill = unwatched > 0
                ? (isChineseOverride.HasValue
                    ? LocalizedStrings.FormatForLanguage(useChinese, "library_unwatchedCountFormat", "{0} left", unwatched)
                    : LocalizedStrings.Format("library_unwatchedCountFormat", "{0} left", unwatched))
                : string.Empty;
            string seasonArg = seasons.First().ToString("00", System.Globalization.CultureInfo.InvariantCulture);
            if (useChinese)
            {
                seasonArg = seasons.First().ToString(System.Globalization.CultureInfo.InvariantCulture);
            }
            string seasonBadge = seasons.Count > 1
                ? (isChineseOverride.HasValue
                    ? LocalizedStrings.FormatForLanguage(useChinese, "library_winLibrarySeasonsCountFormat", "{0}S", seasons.Count)
                    : LocalizedStrings.Format("library_winLibrarySeasonsCountFormat", "{0}S", seasons.Count))
                : (isChineseOverride.HasValue
                    ? LocalizedStrings.FormatForLanguage(useChinese, "library_winLibrarySeasonShortFormat", "S{0}", seasonArg)
                    : LocalizedStrings.Format("library_winLibrarySeasonShortFormat", "S{0}", seasonArg));
            string epBadge = isChineseOverride.HasValue
                ? LocalizedStrings.FormatForLanguage(useChinese, "library_winLibraryEpisodeBadgeFormat", "{0} · {1} ep", seasonBadge, eps.Count)
                : LocalizedStrings.Format("library_winLibraryEpisodeBadgeFormat", "{0} · {1} ep", seasonBadge, eps.Count);

            cards.Add(new LibraryCardEntry
            {
                IsShowGroup = true,
                GroupKey = showKey,
                DisplayTitle = ResolveShowDisplayTitle(eps[0]),
                PosterPath = poster,
                TopRightBadge = epBadge,
                ImdbBadge = bestImdb is > 0 ? $"IMDb {bestImdb.Value:0.0}" : string.Empty,
                UnwatchedPill = unwatchedPill,
                IsWatched = unwatched == 0,
                IsPinned = anyPinned > 0,
                EpisodeCount = eps.Count,
                UnwatchedCount = unwatched,
                SeasonCount = seasons.Count,
                PrimaryItem = eps[0],
                ShowEpisodes = eps,
            });
        }

        if (filter == "tv")
        {
            return cards.OrderBy(c => c.DisplayTitle, StringComparer.OrdinalIgnoreCase).ToList();
        }
        return cards;
    }

    public static LibraryCardEntry BuildItemCard(
        LocalMediaItem item,
        IReadOnlyDictionary<string, WatchHistoryEntry> historyLookup,
        ISet<string>? pinnedPaths)
    {
        string norm = NormalizeMediaKey(item.FilePath);
        historyLookup.TryGetValue(norm, out var h);
        bool isCompleted = h?.IsCompleted == true;
        double progress = !isCompleted && h?.DurationSeconds is > 0 && h.PositionSeconds is > 0
            ? Math.Clamp(h.PositionSeconds.Value / h.DurationSeconds.Value, 0.0, 1.0)
            : 0.0;
        bool isPinned = pinnedPaths is not null && pinnedPaths.Contains(norm);

        return new LibraryCardEntry
        {
            IsShowGroup = false,
            GroupKey = item.FilePath,
            DisplayTitle = item.Kind == "episode" && !string.IsNullOrWhiteSpace(item.EpisodeTitle)
                ? $"E{item.Episode ?? 0:00} · {item.EpisodeTitle}"
                : item.DisplayTitle,
            PosterPath = item.EffectiveArtworkPath,
            TopRightBadge = item.BadgeText,
            ImdbBadge = item.FormattedImdbBadge,
            DurationBadge = FormatShortDuration(h?.DurationSeconds ?? item.DurationSeconds),
            IsWatched = isCompleted,
            IsPinned = isPinned,
            ProgressFraction = progress,
            PrimaryItem = item,
        };
    }

    public static IReadOnlyList<int> GetSeasonsForShow(IEnumerable<LocalMediaItem> items, string showKeyOrTitle)
    {
        string target = showKeyOrTitle.Trim();
        return items
            .Where(i => i.Kind == "episode" && (
                string.Equals(ResolveShowGroupKey(i), target, StringComparison.OrdinalIgnoreCase)
                || (!target.Contains('|') && string.Equals(ResolveShowDisplayTitle(i), target, StringComparison.OrdinalIgnoreCase))))
            .Select(i => i.Season ?? 1)
            .Distinct()
            .OrderBy(s => s)
            .ToList();
    }
}
