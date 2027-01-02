using System.Text.Json;

namespace Scena.Windows.Services;

public readonly record struct WallRect(double X, double Y, double Width, double Height);

public readonly record struct WallTileFrame(
    int Index,
    WallRect Rect,
    int ZIndex,
    double CornerRadius,
    bool IsHero);

public readonly record struct HeatmapPoint(double StartSeconds, double EndSeconds, double Value);

public sealed record WallPageResult<T>(
    IReadOnlyList<T> Items,
    int Page,
    int PageSize,
    int TotalItems,
    int TotalPages,
    bool HasPrev,
    bool HasNext);

public sealed record ScannedWallMediaFile(
    string Path,
    string FileName,
    string Extension,
    long SizeBytes,
    long ModifiedEpoch);

public enum WallDirectorDecision
{
    Hold,
    MarkUpNext,
    SwitchNow,
}

public static class WallDirectorPacing
{
    public static (double MinHoldSec, double MaxHoldSec, double CooldownSec) GetTimings(string? preset)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("wall.director_decide", new { action = "timings", preset });
            return (
                data.GetProperty("minHoldSec").GetDouble(),
                data.GetProperty("maxHoldSec").GetDouble(),
                data.GetProperty("cooldownSec").GetDouble());
        }
        return preset?.Trim().ToLowerInvariant() switch
        {
            "calm" => (25.0, 60.0, 60.0),
            "energetic" => (6.0, 18.0, 15.0),
            _ => (12.0, 35.0, 35.0),
        };
    }

    public static string? InferPreset(double minHoldSec, double maxHoldSec, double cooldownSec)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("wall.director_decide", new
            {
                action = "infer_preset",
                minHoldSec,
                maxHoldSec,
                cooldownSec,
            });
            return data.TryGetProperty("preset", out var p) && p.ValueKind == JsonValueKind.String
                ? p.GetString()
                : null;
        }
        if (Math.Abs(minHoldSec - 25.0) < 0.5 && Math.Abs(maxHoldSec - 60.0) < 0.5 && Math.Abs(cooldownSec - 60.0) < 0.5)
            return "calm";
        if (Math.Abs(minHoldSec - 12.0) < 0.5 && Math.Abs(maxHoldSec - 35.0) < 0.5 && Math.Abs(cooldownSec - 35.0) < 0.5)
            return "balanced";
        if (Math.Abs(minHoldSec - 6.0) < 0.5 && Math.Abs(maxHoldSec - 18.0) < 0.5 && Math.Abs(cooldownSec - 15.0) < 0.5)
            return "energetic";
        return null;
    }
}

/// <summary>
/// Pure WinUI-free geometry, heatmap sampling, pre-cue selection, and 400ms audio crossfade math
/// ported from macOS <c>WallGeometry.swift</c> for unit-tested Broadcast Video Wall parity.
/// </summary>
public static class WallLayoutHelper
{
    public const double DefaultHeroWidthRatio = 0.74;
    public const double TargetAspect = 16.0 / 9.0;
    public const int DefaultCrossfadeDurationMs = 400;
    public const int CrossfadeStepMs = 25;

    public static WallPageResult<T> Paginate<T>(IReadOnlyList<T> items, int page, int pageSize)
    {
        int safeSize = Math.Max(1, pageSize);
        if (items.Count == 0)
        {
            return new WallPageResult<T>([], 0, safeSize, 0, 0, false, false);
        }
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("wall.paginate", new
            {
                items = Enumerable.Range(0, items.Count).ToArray(),
                page = Math.Max(0, page),
                pageSize = safeSize,
            });
            var sliced = data.GetProperty("items").EnumerateArray()
                .Select(el => el.GetInt32())
                .Where(idx => idx >= 0 && idx < items.Count)
                .Select(idx => items[idx])
                .ToList();
            return new WallPageResult<T>(
                sliced,
                data.GetProperty("page").GetInt32(),
                data.GetProperty("pageSize").GetInt32(),
                data.GetProperty("totalItems").GetInt32(),
                data.GetProperty("totalPages").GetInt32(),
                data.GetProperty("hasPrev").GetBoolean(),
                data.GetProperty("hasNext").GetBoolean());
        }
        int totalPages = (items.Count + safeSize - 1) / safeSize;
        int clampedPage = Math.Clamp(page, 0, totalPages - 1);
        int start = clampedPage * safeSize;
        var slice = items.Skip(start).Take(safeSize).ToList();
        return new WallPageResult<T>(slice, clampedPage, safeSize, items.Count, totalPages, clampedPage > 0, clampedPage + 1 < totalPages);
    }

    public static IReadOnlyList<T> ShuffleTiles<T>(IReadOnlyList<T> items, ulong? seed = null)
    {
        if (items.Count <= 1) return items.ToList();
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("wall.shuffle_tiles", new
            {
                items = Enumerable.Range(0, items.Count).ToArray(),
                seed,
            });
            return data.GetProperty("items").EnumerateArray()
                .Select(el => el.GetInt32())
                .Where(idx => idx >= 0 && idx < items.Count)
                .Select(idx => items[idx])
                .ToList();
        }
        var order = Enumerable.Range(0, items.Count).ToList();
        var rng = seed.HasValue ? new Random(unchecked((int)seed.Value)) : Random.Shared;
        for (int i = order.Count - 1; i > 0; i--)
        {
            int j = rng.Next(i + 1);
            (order[i], order[j]) = (order[j], order[i]);
        }
        if (order.Select((v, i) => v == i).All(b => b))
        {
            int first = order[0];
            order.RemoveAt(0);
            order.Add(first);
        }
        return order.Select(i => items[i]).ToList();
    }

    public static IReadOnlyList<ScannedWallMediaFile> ScanWallFolder(
        string folderPath,
        IReadOnlyList<string>? hiddenFolders = null,
        IReadOnlyList<string>? extensions = null,
        int maxDepth = 8)
    {
        if (string.IsNullOrWhiteSpace(folderPath) || !Directory.Exists(folderPath)) return [];
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("wall.scan_folder", new
            {
                folderPath,
                hiddenFolders = hiddenFolders ?? [],
                extensions,
                maxDepth = Math.Clamp(maxDepth, 1, 32),
            });
            if (!data.TryGetProperty("files", out var files) || files.ValueKind != JsonValueKind.Array) return [];
            return files.EnumerateArray().Select(f => new ScannedWallMediaFile(
                f.GetProperty("path").GetString() ?? string.Empty,
                f.GetProperty("fileName").GetString() ?? string.Empty,
                f.GetProperty("extension").GetString() ?? string.Empty,
                f.GetProperty("sizeBytes").GetInt64(),
                f.GetProperty("modifiedEpoch").GetInt64())).ToList();
        }
        var extSet = new HashSet<string>(
            (extensions is { Count: > 0 } ? extensions : LocalLibraryService.SupportedVideoExtensions)
                .Select(e => e.StartsWith('.') ? e.ToLowerInvariant() : "." + e.ToLowerInvariant()),
            StringComparer.OrdinalIgnoreCase);
        var hidden = (hiddenFolders ?? []).Where(h => !string.IsNullOrWhiteSpace(h)).Select(Path.GetFullPath).ToList();
        var results = new List<ScannedWallMediaFile>();
        foreach (string path in LocalLibraryService.EnumerateMediaFilesCycleSafe(folderPath, Math.Clamp(maxDepth, 1, 32)))
        {
            string ext = Path.GetExtension(path);
            if (!extSet.Contains(ext)) continue;
            string full = Path.GetFullPath(path);
            if (hidden.Any(h => full.StartsWith(h, StringComparison.OrdinalIgnoreCase))) continue;
            var fi = new FileInfo(full);
            results.Add(new ScannedWallMediaFile(full, fi.Name, ext.TrimStart('.').ToLowerInvariant(), fi.Exists ? fi.Length : 0, fi.Exists ? new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeSeconds() : 0));
        }
        return results.OrderBy(f => f.Path, StringComparer.Ordinal).ToList();
    }

    public static WallDirectorDecision EvaluateDirectorDecision(
        string mode,
        double elapsedSeconds,
        double minHoldSeconds,
        double maxHoldSeconds,
        double currentHeat,
        double pickHeat)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("wall.director_decide", new
            {
                action = "evaluate_switch",
                mode,
                elapsedSeconds,
                minHoldSeconds,
                maxHoldSeconds,
                currentHeat,
                pickHeat,
            });
            return data.GetProperty("decision").GetString() switch
            {
                "switchNow" => WallDirectorDecision.SwitchNow,
                "markUpNext" => WallDirectorDecision.MarkUpNext,
                _ => WallDirectorDecision.Hold,
            };
        }
        if (string.Equals(mode, "off", StringComparison.OrdinalIgnoreCase) || elapsedSeconds < minHoldSeconds)
        {
            return WallDirectorDecision.Hold;
        }
        bool isRandom = string.Equals(mode, "randomCruise", StringComparison.OrdinalIgnoreCase);
        if (isRandom)
        {
            if (elapsedSeconds >= maxHoldSeconds) return WallDirectorDecision.SwitchNow;
            return elapsedSeconds >= maxHoldSeconds - 4.0 ? WallDirectorDecision.MarkUpNext : WallDirectorDecision.Hold;
        }
        if (pickHeat > currentHeat + 0.05 || elapsedSeconds >= maxHoldSeconds)
        {
            return WallDirectorDecision.SwitchNow;
        }
        return elapsedSeconds >= maxHoldSeconds - 4.0 ? WallDirectorDecision.MarkUpNext : WallDirectorDecision.Hold;
    }

    public static IReadOnlyList<WallTileFrame> ComputeFrames(
        int count,
        string layout,
        double canvasWidth,
        double canvasHeight,
        int heroIndex = 0,
        double gutter = 10.0,
        double tileRadius = 12.0,
        double heroRadius = 14.0,
        double heroWidthRatio = DefaultHeroWidthRatio)
    {
        if (count <= 0 || canvasWidth <= 0 || canvasHeight <= 0)
        {
            return [];
        }
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("wall.compute_frames", new
            {
                count,
                style = layout ?? "2x2",
                canvasWidth,
                canvasHeight,
                heroIndex,
                gutter,
                tileRadius,
                heroRadius,
                heroWidthRatio,
                fullBleedSpotlight = false,
            });
            var outFrames = new List<WallTileFrame>();
            foreach (var el in data.GetProperty("frames").EnumerateArray())
            {
                var r = el.GetProperty("rect");
                outFrames.Add(new WallTileFrame(
                    el.GetProperty("index").GetInt32(),
                    new WallRect(
                        r.GetProperty("x").GetDouble(),
                        r.GetProperty("y").GetDouble(),
                        r.GetProperty("width").GetDouble(),
                        r.GetProperty("height").GetDouble()),
                    (int)Math.Round(el.GetProperty("zIndex").GetDouble()),
                    el.GetProperty("cornerRadius").GetDouble(),
                    el.GetProperty("isHero").GetBoolean()));
            }
            return outFrames;
        }

        int safeHero = Math.Clamp(heroIndex, 0, count - 1);
        double safeGutter = Math.Clamp(gutter, 0, Math.Min(canvasWidth, canvasHeight) * 0.08);
        string style = (layout ?? "2x2").Trim().ToLowerInvariant();

        if (style == "stagerail")
        {
            return ComputeStageRailFrames(count, canvasWidth, canvasHeight, safeHero, safeGutter, tileRadius, heroRadius, heroWidthRatio);
        }

        if (style == "spotlight")
        {
            return ComputeSpotlightFrames(count, canvasWidth, canvasHeight, safeHero, safeGutter, tileRadius, heroRadius);
        }

        int cols = style switch
        {
            "1x2" => 2,
            "2x3" => 3,
            _ => count == 1 ? 1 : 2,
        };
        int rows = Math.Max(1, (int)Math.Ceiling(count / (double)cols));
        double cellW = Math.Max(1, (canvasWidth - safeGutter * (cols + 1)) / cols);
        double cellH = Math.Max(1, (canvasHeight - safeGutter * (rows + 1)) / rows);

        var frames = new List<WallTileFrame>(count);
        for (int i = 0; i < count; i++)
        {
            int col = i % cols;
            int row = i / cols;
            double x = safeGutter + col * (cellW + safeGutter);
            double y = safeGutter + row * (cellH + safeGutter);
            bool isHero = i == safeHero;
            frames.Add(new WallTileFrame(i, new WallRect(x, y, cellW, cellH), isHero ? 2 : 1, tileRadius, isHero));
        }
        return frames;
    }

    private static List<WallTileFrame> ComputeStageRailFrames(
        int count,
        double canvasWidth,
        double canvasHeight,
        int heroIndex,
        double gutter,
        double tileRadius,
        double heroRadius,
        double heroWidthRatio)
    {
        double innerW = Math.Max(1, canvasWidth - gutter * 2);
        double innerH = Math.Max(1, canvasHeight - gutter * 2);

        if (count == 1)
        {
            return [new WallTileFrame(0, new WallRect(gutter, gutter, innerW, innerH), 5, heroRadius, true)];
        }

        double clampedRatio = Math.Clamp(heroWidthRatio, 0.50, 0.85);
        double usableW = Math.Max(2, canvasWidth - gutter * 3);
        double heroW = usableW * clampedRatio;
        double railW = Math.Max(1, usableW - heroW);
        double railX = gutter * 2 + heroW;

        var railIndices = Enumerable.Range(0, count).Where(i => i != heroIndex).ToList();
        int railCount = railIndices.Count;
        double totalRailGap = gutter * Math.Max(0, railCount - 1);
        double railTileH = Math.Max(1, (innerH - totalRailGap) / Math.Max(1, railCount));

        var railPositions = new Dictionary<int, int>();
        for (int pos = 0; pos < railIndices.Count; pos++)
        {
            railPositions[railIndices[pos]] = pos;
        }

        var frames = new List<WallTileFrame>(count);
        for (int idx = 0; idx < count; idx++)
        {
            if (idx == heroIndex)
            {
                frames.Add(new WallTileFrame(idx, new WallRect(gutter, gutter, heroW, innerH), 5, heroRadius, true));
            }
            else
            {
                int pos = railPositions[idx];
                double y = gutter + pos * (railTileH + gutter);
                frames.Add(new WallTileFrame(idx, new WallRect(railX, y, railW, railTileH), 1, tileRadius, false));
            }
        }
        return frames;
    }

    private static List<WallTileFrame> ComputeSpotlightFrames(
        int count,
        double canvasWidth,
        double canvasHeight,
        int heroIndex,
        double gutter,
        double tileRadius,
        double heroRadius)
    {
        double innerW = Math.Max(1, canvasWidth - gutter * 2);
        double innerH = Math.Max(1, canvasHeight - gutter * 2);
        var frames = new List<WallTileFrame>(count);
        for (int idx = 0; idx < count; idx++)
        {
            bool isHero = idx == heroIndex;
            frames.Add(new WallTileFrame(
                idx,
                new WallRect(gutter, gutter, innerW, innerH),
                isHero ? 5 : 0,
                isHero ? heroRadius : tileRadius,
                isHero));
        }
        return frames;
    }

    /// <summary>
    /// Equal-power audio crossfade curve for smooth 400ms transitions (<c>t</c> in <c>[0,1]</c>).
    /// </summary>
    public static (double FadeOutVolume, double FadeInVolume) ComputeCrossfadeVolumes(double t, double targetVolumePercent = 100.0)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("wall.compute_crossfade", new
            {
                t,
                targetVolumePercent,
            });
            return (
                data.GetProperty("fadeOutVolume").GetDouble(),
                data.GetProperty("fadeInVolume").GetDouble());
        }
        double clampedT = Math.Clamp(double.IsFinite(t) ? t : 1.0, 0.0, 1.0);
        double target = Math.Clamp(double.IsFinite(targetVolumePercent) ? targetVolumePercent : 100.0, 0.0, 150.0);
        double angle = clampedT * (Math.PI * 0.5);
        double fadeOut = Math.Cos(angle) * target;
        double fadeIn = Math.Sin(angle) * target;
        return (Math.Round(fadeOut, 2), Math.Round(fadeIn, 2));
    }

    public static IReadOnlyList<HeatmapPoint> LoadHeatmap(string? sourceUri, double fallbackDurationSeconds = 120.0)
    {
        if (!string.IsNullOrWhiteSpace(sourceUri) && File.Exists(sourceUri))
        {
            try
            {
                string stem = Path.Combine(
                    Path.GetDirectoryName(sourceUri) ?? string.Empty,
                    Path.GetFileNameWithoutExtension(sourceUri));
                string infoJson = stem + ".info.json";
                if (File.Exists(infoJson))
                {
                    var loaded = ParseHeatmapJson(File.ReadAllText(infoJson));
                    if (loaded.Count > 0) return loaded;
                }
            }
            catch { }
        }
        return BuildFlatOrFallbackCurve(fallbackDurationSeconds);
    }

    public static IReadOnlyList<HeatmapPoint> ParseHeatmapJson(string json)
    {
        var points = new List<HeatmapPoint>();
        try
        {
            using var doc = JsonDocument.Parse(json);
            if (!doc.RootElement.TryGetProperty("heatmap", out var arr) || arr.ValueKind != JsonValueKind.Array)
            {
                return points;
            }
            foreach (var el in arr.EnumerateArray())
            {
                double start = el.TryGetProperty("start_time", out var s) && s.TryGetDouble(out double sv) ? sv : 0;
                double end = el.TryGetProperty("end_time", out var e) && e.TryGetDouble(out double ev) ? ev : start + 1;
                double val = el.TryGetProperty("value", out var v) && v.TryGetDouble(out double vv) ? vv : 0;
                points.Add(new HeatmapPoint(Math.Max(0, start), Math.Max(start, end), Math.Clamp(val, 0.0, 1.0)));
            }
        }
        catch { }
        return points;
    }

    public static IReadOnlyList<HeatmapPoint> BuildFlatOrFallbackCurve(double durationSeconds)
    {
        double dur = double.IsFinite(durationSeconds) && durationSeconds > 1 ? durationSeconds : 120.0;
        const int buckets = 24;
        var list = new List<HeatmapPoint>(buckets);
        for (int i = 0; i < buckets; i++)
        {
            double s = dur * i / buckets;
            double e = dur * (i + 1) / buckets;
            list.Add(new HeatmapPoint(s, e, 0.25));
        }
        return list;
    }

    public static double? FindFirstPeakSeconds(IReadOnlyList<HeatmapPoint> points, double threshold = 0.7)
    {
        if (points.Count == 0) return null;
        var hit = points.FirstOrDefault(p => p.Value >= threshold);
        if (hit.EndSeconds > hit.StartSeconds) return hit.StartSeconds;
        var max = points.MaxBy(p => p.Value);
        return max.Value > 0.3 ? max.StartSeconds : null;
    }

    public static double? PickRandomHeatPointSeconds(IReadOnlyList<HeatmapPoint> points, int? seed = null)
    {
        var hot = points.Where(p => p.Value >= 0.55).ToList();
        var pool = hot.Count > 0 ? hot : points.ToList();
        if (pool.Count == 0) return null;
        var rng = seed.HasValue ? new Random(seed.Value) : Random.Shared;
        var pick = pool[rng.Next(pool.Count)];
        return pick.StartSeconds;
    }

    /// <summary>
    /// Converts heatmap buckets into normalized <c>(x, y)</c> polyline points inside <c>(width, height)</c>.
    /// </summary>
    public static IReadOnlyList<(double X, double Y)> BuildCurveCoordinates(
        IReadOnlyList<HeatmapPoint> points,
        double width,
        double height)
    {
        if (points.Count == 0 || width <= 0 || height <= 0) return [];
        double totalDur = Math.Max(1.0, points[^1].EndSeconds);
        var coords = new List<(double, double)>(points.Count + 1);
        for (int i = 0; i < points.Count; i++)
        {
            var pt = points[i];
            double mid = (pt.StartSeconds + pt.EndSeconds) * 0.5;
            double x = Math.Clamp((mid / totalDur) * width, 0, width);
            double y = Math.Clamp(height - (pt.Value * (height - 4.0)) - 2.0, 1.0, height - 1.0);
            coords.Add((x, y));
        }
        return coords;
    }
}

/// <summary>
/// Tracks an in-flight A→B audio crossfade so interrupting it with Mute All or another selection
/// deterministically mutes and zeroes superseded players regardless of logical flag state.
/// </summary>
public sealed class WallCrossfadeTracker<TTile> where TTile : class
{
    private TTile? _outgoing;
    private TTile? _incoming;
    private long _generation;

    public bool IsActive => _outgoing is not null || _incoming is not null;

    public long Begin(TTile outgoing, TTile incoming)
    {
        _outgoing = outgoing;
        _incoming = incoming;
        return Interlocked.Increment(ref _generation);
    }

    public IReadOnlyList<TTile> CancelAndCollectSuperseded(TTile? keepUnmuted)
    {
        Interlocked.Increment(ref _generation);
        var toMute = new List<TTile>(2);
        if (_outgoing is not null && !ReferenceEquals(_outgoing, keepUnmuted))
        {
            toMute.Add(_outgoing);
        }
        if (_incoming is not null && !ReferenceEquals(_incoming, keepUnmuted) && !ReferenceEquals(_incoming, _outgoing))
        {
            toMute.Add(_incoming);
        }
        _outgoing = null;
        _incoming = null;
        return toMute;
    }

    public bool TryComplete(long generation)
    {
        if (Interlocked.Read(ref _generation) != generation)
        {
            return false;
        }
        _outgoing = null;
        _incoming = null;
        return true;
    }
}

/// <summary>
/// Pure helper determining whether a cached Video Wall tile host can be reused for a tile instance.
/// </summary>
public static class WallTileHostReconciler
{
    public static bool CanReuseHost<TTile>(TTile? existingHostTile, TTile incomingTile) where TTile : class =>
        existingHostTile is not null && ReferenceEquals(existingHostTile, incomingTile);
}

/// <summary>
/// Enforces zero-idle WASAPI I/O on muted Video Wall mpv tiles by setting <c>aid=no</c> when muted
/// and restoring <c>aid=auto</c> when unmuted in click-free order.
/// </summary>
public static class VideoWallTileAudioHelper
{
    public static string ResolveAidProperty(bool muted) => muted ? "no" : "auto";

    public static void Apply(
        bool muted,
        double? volumePercent,
        Action<bool> setMuted,
        Action<bool> setAudioTrackEnabled,
        Action<double> setVolume)
    {
        if (muted)
        {
            setMuted(true);
            setAudioTrackEnabled(false); // aid=no: release WASAPI audio session while muted
            if (volumePercent.HasValue)
            {
                setVolume(volumePercent.Value);
            }
        }
        else
        {
            setAudioTrackEnabled(true); // aid=auto: restore audio track before unmuting
            if (volumePercent.HasValue)
            {
                setVolume(volumePercent.Value);
            }
            setMuted(false);
        }
    }
}
