using System.Text;
using System.Text.Json;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

/// <summary>
/// Persists Video Wall feed buckets inside <c>video-wall.json</c> via <see cref="VideoWallService"/>
/// so layout, tiles, bookmarks, collections, and feeds share a single atomic, mutex-guarded store.
/// </summary>
public sealed class FeedConfigStore
{
    private readonly VideoWallService _videoWall;

    public string FilePath => _videoWall.StorePath;
    public IReadOnlyList<VideoWallFeedEntry> Feeds => _videoWall.Document.Feeds;

    public FeedConfigStore(VideoWallService videoWall)
    {
        _videoWall = videoWall;
    }

    public bool Load()
    {
        bool ok = _videoWall.Load();
        var kernel = CoreKernelService.Shared;
        if (ok && kernel.IsAvailable)
        {
            string feedsSidecar = Path.Combine(Path.GetDirectoryName(FilePath) ?? string.Empty, "wall-feeds.json");
            if (File.Exists(feedsSidecar))
            {
                _ = kernel.DispatchData("wall.feeds_load", new { filePath = feedsSidecar });
            }
        }
        return ok;
    }

    public VideoWallFeedEntry? AddOrUpdateFeed(
        string name,
        string queryOrUrl,
        IReadOnlyList<string>? tags = null,
        int dailyCount = 9,
        int maxHeight = 1080,
        string deliveryMode = "offlineNightly",
        int keepDays = 7,
        bool enabled = true,
        string? existingId = null)
    {
        if (string.IsNullOrWhiteSpace(name) || string.IsNullOrWhiteSpace(queryOrUrl))
        {
            return null;
        }
        var entry = new VideoWallFeedEntry
        {
            Id = string.IsNullOrWhiteSpace(existingId) ? Guid.NewGuid().ToString("N")[..12] : existingId.Trim(),
            Name = name.Trim(),
            QueryOrUrl = queryOrUrl.Trim(),
            Tags = (tags ?? [])
                .Where(t => !string.IsNullOrWhiteSpace(t))
                .Select(t => t.Trim())
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToList(),
            DailyCount = dailyCount >= 16 ? 16 : 9,
            MaxHeight = maxHeight <= 720 ? 720 : 1080,
            DeliveryMode = string.Equals(deliveryMode, "streamLive", StringComparison.OrdinalIgnoreCase)
                ? "streamLive"
                : "offlineNightly",
            KeepDays = Math.Max(1, keepDays),
            Enabled = enabled,
            LastFetchedAt = _videoWall.Document.Feeds
                .FirstOrDefault(f => !string.IsNullOrWhiteSpace(existingId) && string.Equals(f.Id, existingId.Trim(), StringComparison.OrdinalIgnoreCase))
                ?.LastFetchedAt,
        };
        bool ok = _videoWall.Update(doc =>
        {
            doc.Feeds.RemoveAll(f => string.Equals(f.Id, entry.Id, StringComparison.OrdinalIgnoreCase));
            doc.Feeds.Add(entry);
        });
        var kernel = CoreKernelService.Shared;
        if (ok && kernel.IsAvailable)
        {
            string feedsSidecar = Path.Combine(Path.GetDirectoryName(FilePath) ?? string.Empty, "wall-feeds.json");
            _ = kernel.DispatchData("wall.feeds_save", new
            {
                filePath = feedsSidecar,
                dialect = "windows",
                document = new { SchemaVersion = 1, Feeds = _videoWall.Document.Feeds },
            });
        }
        return ok ? entry : null;
    }

    public bool RemoveFeed(string id) =>
        _videoWall.Update(doc => doc.Feeds.RemoveAll(f => string.Equals(f.Id, id, StringComparison.OrdinalIgnoreCase)));

    public bool SetFeedEnabled(string id, bool enabled) =>
        _videoWall.Update(doc =>
        {
            var found = doc.Feeds.FirstOrDefault(f => string.Equals(f.Id, id, StringComparison.OrdinalIgnoreCase));
            if (found is not null)
            {
                found.Enabled = enabled;
            }
        });

    public bool MarkFeedFetched(string id, string? fetchedAtIsoUtc = null, string status = "ok", int downloadedCount = 0)
    {
        string stamp = string.IsNullOrWhiteSpace(fetchedAtIsoUtc)
            ? DateTimeOffset.UtcNow.ToString("O")
            : fetchedAtIsoUtc;
        bool ok = _videoWall.Update(doc =>
        {
            var found = doc.Feeds.FirstOrDefault(f => string.Equals(f.Id, id, StringComparison.OrdinalIgnoreCase));
            if (found is not null)
            {
                found.LastFetchedAt = stamp;
            }
        });
        if (ok)
        {
            _ = WallFeedScheduler.RecordFeedRun(
                WallFeedScheduler.GetSidecarPath(FilePath),
                _videoWall.Document.Feeds,
                id,
                status,
                downloadedCount,
                stamp);
        }
        return ok;
    }

    public static int CountMetadataItems(JsonDocument? doc)
    {
        if (doc is null) return 0;
        var root = doc.RootElement;
        return root.ValueKind switch
        {
            JsonValueKind.Array => root.GetArrayLength(),
            JsonValueKind.Object => root.TryGetProperty("entries", out var entries) && entries.ValueKind == JsonValueKind.Array
                ? entries.GetArrayLength()
                : root.TryGetProperty("items", out var items) && items.ValueKind == JsonValueKind.Array
                    ? items.GetArrayLength()
                    : root.TryGetProperty("playlist_count", out var playlistCount) && playlistCount.TryGetInt32(out int count) && count >= 0
                        ? count
                        : 1,
            _ => 0,
        };
    }
}

public sealed class TasteProfileDocument
{
    public int Version { get; set; } = 1;
    public Dictionary<string, double> TagScores { get; set; } = new(StringComparer.OrdinalIgnoreCase);
    public Dictionary<string, double> ChannelScores { get; set; } = new(StringComparer.OrdinalIgnoreCase);
}

/// <summary>
/// Local-only Video Wall preference scorer persisted atomically in <c>taste-profile.json</c>.
/// Weights match Apple parity: +2 Favorite, +1 Bookmark, -1 Trash.
/// </summary>
public sealed class TasteProfileStore
{
    public const double FavoriteWeight = 2.0;
    public const double BookmarkWeight = 1.0;
    public const double TrashWeight = -1.0;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
    };

    private readonly string _mutexName;
    private readonly TimeSpan _mutexTimeout;

    public string FilePath { get; }
    public TasteProfileDocument Document { get; private set; } = new();
    public int SignalCount => Document.TagScores.Count + Document.ChannelScores.Count;

    public TasteProfileStore(AppPreferencesStore prefs, TimeSpan? mutexTimeout = null)
        : this(Path.Combine(prefs.SupportDirectory, "taste-profile.json"), mutexTimeout)
    {
    }

    public TasteProfileStore(string filePath, TimeSpan? mutexTimeout = null)
    {
        FilePath = filePath;
        _mutexTimeout = mutexTimeout ?? TimeSpan.FromSeconds(5);
        _mutexName = AppPreferencesStore.BuildScopedMutexName("Scena.TasteProfile", FilePath);
    }

    public bool Load() => WithMutex(() =>
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("wall.taste_load", new { filePath = FilePath });
            if (data.TryGetProperty("corrupt", out var c) && c.GetBoolean())
            {
                return false;
            }
            if (!data.TryGetProperty("exists", out var ex) || !ex.GetBoolean())
            {
                Document = new TasteProfileDocument();
                return true;
            }
            var docEl = data.GetProperty("document");
            var loaded = new TasteProfileDocument
            {
                Version = docEl.TryGetProperty("version", out var v) ? v.GetInt32() : 1,
                TagScores = new Dictionary<string, double>(StringComparer.OrdinalIgnoreCase),
                ChannelScores = new Dictionary<string, double>(StringComparer.OrdinalIgnoreCase),
            };
            if (docEl.TryGetProperty("tagScores", out var ts) && ts.ValueKind == JsonValueKind.Object)
            {
                foreach (var p in ts.EnumerateObject()) loaded.TagScores[p.Name] = p.Value.GetDouble();
            }
            if (docEl.TryGetProperty("channelScores", out var cs) && cs.ValueKind == JsonValueKind.Object)
            {
                foreach (var p in cs.EnumerateObject()) loaded.ChannelScores[p.Name] = p.Value.GetDouble();
            }
            Document = loaded;
            return true;
        }
        if (!File.Exists(FilePath))
        {
            Document = new TasteProfileDocument();
            return true;
        }
        try
        {
            var parsed = JsonSerializer.Deserialize<TasteProfileDocument>(File.ReadAllText(FilePath), JsonOptions);
            if (parsed is null)
            {
                return false;
            }
            Document = new TasteProfileDocument
            {
                Version = parsed.Version,
                TagScores = new Dictionary<string, double>(parsed.TagScores ?? [], StringComparer.OrdinalIgnoreCase),
                ChannelScores = new Dictionary<string, double>(parsed.ChannelScores ?? [], StringComparer.OrdinalIgnoreCase),
            };
            return true;
        }
        catch
        {
            return false;
        }
    });

    public bool RecordFavorite(IReadOnlyList<string>? tags, string? channel) => Apply(FavoriteWeight, tags, channel);
    public bool RecordBookmark(IReadOnlyList<string>? tags, string? channel) => Apply(BookmarkWeight, tags, channel);
    public bool RecordTrash(IReadOnlyList<string>? tags, string? channel) => Apply(TrashWeight, tags, channel);

    public double ScoreCandidate(IReadOnlyList<string>? tags, string? channel)
    {
        double score = 0;
        string? ch = Normalize(channel);
        if (ch is not null && Document.ChannelScores.TryGetValue(ch, out double chScore))
        {
            score += chScore;
        }
        if (tags is not null)
        {
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (string raw in tags)
            {
                string? key = Normalize(raw);
                if (key is not null && seen.Add(key) && Document.TagScores.TryGetValue(key, out double tScore))
                {
                    score += tScore;
                }
            }
        }
        return score;
    }

    public bool Reset() => WithMutex(() =>
    {
        var empty = new TasteProfileDocument();
        if (!WriteUnlocked(empty))
        {
            return false;
        }
        Document = empty;
        return true;
    });

    private bool Apply(double delta, IReadOnlyList<string>? tags, string? channel) => WithMutex(() =>
    {
        var kernel = CoreKernelService.Shared;
        TasteProfileDocument next;
        if (kernel.IsAvailable)
        {
            var res = kernel.DispatchData("wall.taste_record_signal", new
            {
                document = new
                {
                    version = 1,
                    tagScores = Document.TagScores,
                    channelScores = Document.ChannelScores,
                },
                tags = tags ?? [],
                channel,
                delta,
            });
            var docEl = res.GetProperty("document");
            next = new TasteProfileDocument
            {
                Version = 1,
                TagScores = new Dictionary<string, double>(StringComparer.OrdinalIgnoreCase),
                ChannelScores = new Dictionary<string, double>(StringComparer.OrdinalIgnoreCase),
            };
            if (docEl.TryGetProperty("tagScores", out var ts) && ts.ValueKind == JsonValueKind.Object)
            {
                foreach (var p in ts.EnumerateObject()) next.TagScores[p.Name] = p.Value.GetDouble();
            }
            if (docEl.TryGetProperty("channelScores", out var cs) && cs.ValueKind == JsonValueKind.Object)
            {
                foreach (var p in cs.EnumerateObject()) next.ChannelScores[p.Name] = p.Value.GetDouble();
            }
        }
        else
        {
            next = new TasteProfileDocument
            {
                Version = 1,
                TagScores = new Dictionary<string, double>(Document.TagScores, StringComparer.OrdinalIgnoreCase),
                ChannelScores = new Dictionary<string, double>(Document.ChannelScores, StringComparer.OrdinalIgnoreCase),
            };
            string? ch = Normalize(channel);
            if (ch is not null)
            {
                next.ChannelScores[ch] = next.ChannelScores.GetValueOrDefault(ch) + delta;
            }
            if (tags is not null)
            {
                var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                foreach (string raw in tags)
                {
                    string? key = Normalize(raw);
                    if (key is not null && seen.Add(key))
                    {
                        next.TagScores[key] = next.TagScores.GetValueOrDefault(key) + delta;
                    }
                }
            }
        }
        if (!WriteUnlocked(next))
        {
            return false;
        }
        Document = next;
        return true;
    });

    private bool WriteUnlocked(TasteProfileDocument doc)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            try
            {
                _ = kernel.DispatchData("wall.taste_save", new
                {
                    filePath = FilePath,
                    dialect = "windows",
                    document = doc,
                });
                return true;
            }
            catch
            {
                return false;
            }
        }
        string? dir = Path.GetDirectoryName(FilePath);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }
        string temp = $"{FilePath}.{Guid.NewGuid():N}.tmp";
        try
        {
            File.WriteAllText(temp, JsonSerializer.Serialize(doc, JsonOptions), Encoding.UTF8);
            File.Move(temp, FilePath, overwrite: true);
            return true;
        }
        catch
        {
            try { if (File.Exists(temp)) File.Delete(temp); } catch { }
            return false;
        }
    }

    private bool WithMutex(Func<bool> action)
    {
        using var mutex = new Mutex(false, _mutexName);
        bool acquired = false;
        try
        {
            try { acquired = mutex.WaitOne(_mutexTimeout); }
            catch (AbandonedMutexException) { acquired = true; }
            return acquired && action();
        }
        finally
        {
            if (acquired) mutex.ReleaseMutex();
        }
    }

    private static string? Normalize(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        string trimmed = raw.Trim().ToLowerInvariant();
        return trimmed.Length == 0 ? null : trimmed;
    }
}

public sealed record FavoriteMediaFile(string FullPath, string FileName, long SizeBytes, bool FromLegacyFolder);

/// <summary>
/// Scans <c>~/Movies/Scena/Favorites</c> (or configured override) with non-destructive fallback and
/// migration from legacy <c>WallTube\Favorites</c> directories.
/// </summary>
public sealed class FavoritesStore
{
    private static readonly HashSet<string> SupportedExts = new(
        [".mp4", ".mov", ".m4v", ".mkv", ".webm", ".avi", ".flv", ".ts", ".m2ts"],
        StringComparer.OrdinalIgnoreCase);

    public string PrimaryDirectory { get; }
    public IReadOnlyList<string> LegacyDirectories { get; }
    public string ActiveDirectory { get; private set; }
    public bool MigratedFromLegacy { get; private set; }
    public int LastMigratedFileCount { get; private set; }

    public static string DefaultPrimaryDirectory()
    {
        string myVideos = Environment.GetFolderPath(Environment.SpecialFolder.MyVideos);
        if (!string.IsNullOrWhiteSpace(myVideos))
        {
            return Path.Combine(myVideos, "Scena", "Favorites");
        }
        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        return Path.Combine(string.IsNullOrWhiteSpace(localAppData) ? AppContext.BaseDirectory : localAppData, "Scena", "Favorites");
    }

    /// <summary>
    /// Shared expansion helper used by both <see cref="FavoritesStore"/> and
    /// <c>SettingsViewModel.ResolveDisplayFavoritesDir</c> so <c>~/</c> paths always resolve identically.
    /// </summary>
    public static string ResolveConfiguredDirectory(string? configuredDirectory)
    {
        if (string.IsNullOrWhiteSpace(configuredDirectory))
        {
            return DefaultPrimaryDirectory();
        }
        string trimmed = configuredDirectory.Trim();
        if (trimmed == "~"
            || trimmed.StartsWith("~/", StringComparison.Ordinal)
            || trimmed.StartsWith("~\\", StringComparison.Ordinal))
        {
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (string.IsNullOrWhiteSpace(home))
            {
                return DefaultPrimaryDirectory();
            }
            if (trimmed == "~")
            {
                return home;
            }
            string relative = trimmed[2..]
                .Replace('/', Path.DirectorySeparatorChar)
                .Replace('\\', Path.DirectorySeparatorChar)
                .TrimStart(Path.DirectorySeparatorChar);
            // Map the cross-OS Spina default "~/Movies/Scena/Favorites" to Windows Videos\Scena\Favorites.
            if (string.Equals(relative, Path.Combine("Movies", "Scena", "Favorites"), StringComparison.OrdinalIgnoreCase))
            {
                return DefaultPrimaryDirectory();
            }
            return Path.Combine(home, relative);
        }
        return trimmed;
    }

    public FavoritesStore(string? configuredDirectory = null, IReadOnlyList<string>? legacyDirectories = null)
    {
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        string myVideos = Environment.GetFolderPath(Environment.SpecialFolder.MyVideos);

        PrimaryDirectory = ResolveConfiguredDirectory(configuredDirectory);

        if (legacyDirectories is not null)
        {
            LegacyDirectories = legacyDirectories;
        }
        else
        {
            var candidates = new List<string>();
            if (!string.IsNullOrWhiteSpace(home))
            {
                candidates.Add(Path.Combine(home, "Movies", "Scena", "Favorites"));
                candidates.Add(Path.Combine(home, "Movies", "WallTube", "Favorites"));
            }
            if (!string.IsNullOrWhiteSpace(myVideos))
            {
                candidates.Add(Path.Combine(myVideos, "WallTube", "Favorites"));
                candidates.Add(Path.Combine(myVideos, "Scena", "Favorites"));
            }
            LegacyDirectories = candidates
                .Where(p => !string.Equals(p, PrimaryDirectory, StringComparison.OrdinalIgnoreCase))
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToList();
        }

        ActiveDirectory = ResolveActiveDirectory();
    }

    private string ResolveActiveDirectory()
    {
        if (Directory.Exists(PrimaryDirectory))
        {
            return PrimaryDirectory;
        }
        foreach (string legacy in LegacyDirectories)
        {
            if (Directory.Exists(legacy))
            {
                return legacy;
            }
        }
        return PrimaryDirectory;
    }

    /// <summary>
    /// Scans favorite video files from the primary directory, falling back to legacy <c>WallTube\Favorites</c>
    /// folders when the primary directory has not yet been populated.
    /// </summary>
    public IReadOnlyList<FavoriteMediaFile> ScanFavorites()
    {
        var results = new List<FavoriteMediaFile>();
        var seenNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        if (Directory.Exists(PrimaryDirectory))
        {
            ScanInto(PrimaryDirectory, fromLegacy: false, seenNames, results);
            ActiveDirectory = PrimaryDirectory;
        }

        foreach (string legacy in LegacyDirectories)
        {
            if (!Directory.Exists(legacy)) continue;
            if (results.Count == 0 && !Directory.Exists(PrimaryDirectory))
            {
                ActiveDirectory = legacy;
            }
            ScanInto(legacy, fromLegacy: true, seenNames, results);
        }

        return results.OrderBy(f => f.FileName, StringComparer.OrdinalIgnoreCase).ToList();
    }

    /// <summary>
    /// Non-destructively copies video files (and sibling <c>.info.json</c> sidecars) from legacy
    /// <c>WallTube\Favorites</c> folders into <see cref="PrimaryDirectory"/> without deleting sources.
    /// </summary>
    public int MigrateLegacyFavoritesIfNeeded()
    {
        if (Directory.Exists(PrimaryDirectory) && Directory.EnumerateFileSystemEntries(PrimaryDirectory).Any())
        {
            ActiveDirectory = PrimaryDirectory;
            return 0;
        }

        int copied = 0;
        foreach (string legacy in LegacyDirectories)
        {
            if (!Directory.Exists(legacy)) continue;
            foreach (string file in Directory.EnumerateFiles(legacy, "*", SearchOption.TopDirectoryOnly))
            {
                string ext = Path.GetExtension(file);
                if (!SupportedExts.Contains(ext)) continue;

                try
                {
                    Directory.CreateDirectory(PrimaryDirectory);
                    string name = Path.GetFileName(file);
                    string dest = Path.Combine(PrimaryDirectory, name);
                    if (!File.Exists(dest))
                    {
                        File.Copy(file, dest, overwrite: false);
                        copied++;
                    }
                    string stem = Path.GetFileNameWithoutExtension(file);
                    string sidecar = Path.Combine(legacy, stem + ".info.json");
                    if (File.Exists(sidecar))
                    {
                        string destSidecar = Path.Combine(PrimaryDirectory, stem + ".info.json");
                        if (!File.Exists(destSidecar))
                        {
                            File.Copy(sidecar, destSidecar, overwrite: false);
                        }
                    }
                }
                catch
                {
                    // Continue migrating remaining files without destroying legacy source.
                }
            }
        }

        if (copied > 0)
        {
            MigratedFromLegacy = true;
            LastMigratedFileCount = copied;
            ActiveDirectory = PrimaryDirectory;
            var kernel = CoreKernelService.Shared;
            if (kernel.IsAvailable)
            {
                string metaPath = Path.Combine(Path.GetDirectoryName(PrimaryDirectory) ?? PrimaryDirectory, "favorites-meta.json");
                var loaded = kernel.DispatchData("wall.favorites_load", new { filePath = metaPath, dialect = "macos" });
                if (loaded.TryGetProperty("document", out var docEl))
                {
                    _ = kernel.DispatchData("wall.favorites_save", new { filePath = metaPath, dialect = "macos", document = docEl });
                }
            }
        }
        return copied;
    }

    private static void ScanInto(
        string directory,
        bool fromLegacy,
        HashSet<string> seenNames,
        List<FavoriteMediaFile> output)
    {
        try
        {
            foreach (string file in Directory.EnumerateFiles(directory, "*", SearchOption.TopDirectoryOnly))
            {
                string ext = Path.GetExtension(file);
                if (!SupportedExts.Contains(ext)) continue;
                string name = Path.GetFileName(file);
                if (!seenNames.Add(name)) continue;
                try
                {
                    var fi = new FileInfo(file);
                    output.Add(new FavoriteMediaFile(fi.FullName, name, fi.Length, fromLegacy));
                }
                catch
                {
                    // Skip unreadable entry.
                }
            }
        }
        catch
        {
            // Ignore inaccessible directory.
        }
    }
}

public sealed record TrashedWallTile(VideoWallTileEntry Entry, int Index, DateTimeOffset TrashedAtUtc);

/// <summary>
/// Bounded Undo stack for Video Wall tile trash actions (Ctrl+Z).
/// </summary>
public sealed class WallTrashUndoStack
{
    public const int DefaultMaxDepth = 20;

    private readonly List<TrashedWallTile> _entries = [];
    private readonly int _maxDepth;

    public int Count => _entries.Count;
    public bool CanUndo => _entries.Count > 0;

    public WallTrashUndoStack(int maxDepth = DefaultMaxDepth)
    {
        _maxDepth = Math.Max(1, maxDepth);
    }

    public void Push(VideoWallTileEntry entry, int index)
    {
        var copy = new VideoWallTileEntry
        {
            Id = entry.Id,
            Title = entry.Title,
            SourceUri = entry.SourceUri,
            Kind = entry.Kind,
            FavoriteLevel = entry.FavoriteLevel,
        };
        _entries.Add(new TrashedWallTile(copy, Math.Max(0, index), DateTimeOffset.UtcNow));
        while (_entries.Count > _maxDepth)
        {
            _entries.RemoveAt(0);
        }
    }

    public bool TryPop(out TrashedWallTile? item)
    {
        if (_entries.Count == 0)
        {
            item = null;
            return false;
        }
        int last = _entries.Count - 1;
        item = _entries[last];
        _entries.RemoveAt(last);
        return true;
    }

    public void Clear() => _entries.Clear();
}

/// <summary>
/// Pure helper and safe ffmpeg runner for Video Wall highlight clip trimming (±30s / ±60s).
/// Uses ArgumentList strictly (zero shell interpolation) and degrades gracefully if ffmpeg is absent.
/// </summary>
public static class VideoWallClipHelper
{
    public static (double StartSeconds, double DurationSeconds) ComputeTrimWindow(
        double currentSeconds,
        double totalDurationSeconds,
        double halfWindowSeconds = 30.0)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("wall.compute_trim_window", new
            {
                currentSeconds,
                totalDurationSeconds,
                halfWindowSeconds,
            });
            return (
                data.GetProperty("startSeconds").GetDouble(),
                data.GetProperty("durationSeconds").GetDouble());
        }
        double safeCurrent = double.IsFinite(currentSeconds) ? Math.Max(0, currentSeconds) : 0;
        double safeHalf = double.IsFinite(halfWindowSeconds) && halfWindowSeconds > 0 ? halfWindowSeconds : 30.0;
        double start = Math.Max(0, safeCurrent - safeHalf);
        double end = double.IsFinite(totalDurationSeconds) && totalDurationSeconds > 0
            ? Math.Min(totalDurationSeconds, safeCurrent + safeHalf)
            : safeCurrent + safeHalf;
        double duration = Math.Max(1.0, end - start);
        return (Math.Round(start, 3), Math.Round(duration, 3));
    }

    public static IReadOnlyList<string> BuildFfmpegTrimArguments(
        string inputPath,
        string outputPath,
        double startSeconds,
        double durationSeconds)
    {
        string startStr = Math.Max(0, startSeconds).ToString("0.###", System.Globalization.CultureInfo.InvariantCulture);
        string durStr = Math.Max(1.0, durationSeconds).ToString("0.###", System.Globalization.CultureInfo.InvariantCulture);
        return ["-y", "-ss", startStr, "-i", inputPath, "-t", durStr, "-c", "copy", outputPath];
    }

    public static async Task<(bool Ok, string? OutputPath, string? Error)> TrimHighlightClipAsync(
        string sourcePath,
        double currentSeconds,
        double totalDurationSeconds,
        double halfWindowSeconds = 30.0,
        string? outputDirectory = null,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(sourcePath) || !File.Exists(sourcePath))
        {
            return (false, null, "Highlight clip trimming requires an existing local video file.");
        }
        string? ffmpeg = ExternalStdioPluginService.LocateBinary("ffmpeg");
        if (ffmpeg is null)
        {
            return (false, null, "ffmpeg is not installed on PATH. Install ffmpeg to trim highlight clips.");
        }

        string targetDir = !string.IsNullOrWhiteSpace(outputDirectory)
            ? outputDirectory
            : Path.Combine(Path.GetDirectoryName(Path.GetFullPath(sourcePath)) ?? AppContext.BaseDirectory, "Clips");
        Directory.CreateDirectory(targetDir);

        string stem = Path.GetFileNameWithoutExtension(sourcePath);
        string ext = Path.GetExtension(sourcePath);
        if (string.IsNullOrWhiteSpace(ext)) ext = ".mp4";
        string stamp = DateTime.Now.ToString("yyyyMMdd-HHmmss", System.Globalization.CultureInfo.InvariantCulture);
        string outputPath = Path.Combine(targetDir, $"{stem}-clip-{stamp}{ext}");

        var (start, dur) = ComputeTrimWindow(currentSeconds, totalDurationSeconds, halfWindowSeconds);
        var args = BuildFfmpegTrimArguments(Path.GetFullPath(sourcePath), outputPath, start, dur);
        var result = await ExternalStdioPluginService.RunProcessCaptureAsync(ffmpeg, args, TimeSpan.FromMinutes(2), ct).ConfigureAwait(false);
        if (result.StartError is not null)
        {
            return (false, null, result.StartError);
        }
        if (result.TimedOut)
        {
            return (false, null, "ffmpeg clip trimming timed out.");
        }
        if (result.ExitCode != 0)
        {
            return (false, null, string.IsNullOrWhiteSpace(result.Stderr)
                ? $"ffmpeg exited with code {result.ExitCode}."
                : result.Stderr.Trim());
        }
        return (true, outputPath, null);
    }
}
