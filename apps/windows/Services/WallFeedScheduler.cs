using System.Diagnostics;
using System.Text.Json;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

public sealed record WallFeedBuildArgsResult(
    IReadOnlyList<string> Args,
    string Target,
    bool IsUrl,
    string OutputTemplate);

public sealed record WallFeedPruneResult(
    string Directory,
    long CutoffEpoch,
    int KeepDays,
    bool DryRun,
    IReadOnlyList<string> PlannedDelete,
    IReadOnlyList<string> Deleted,
    int KeptCount,
    long ReclaimedBytes,
    IReadOnlyList<string> Errors);

public sealed record WallFeedRunSummary(
    int FeedsAttempted,
    int FeedsSucceeded,
    int TotalDownloaded,
    int TotalPruned,
    string? LastFetchedAt,
    IReadOnlyList<string> Errors);

public sealed record TaskSchedulerResult(bool Ok, string TaskName, string Message);

/// <summary>
/// Real scheduled <c>yt-dlp</c> Wall feed downloader, retention pruner, run recorder,
/// and Windows Task Scheduler (<c>schtasks /TN Scena-WallFeeds</c>) registration helper.
/// Delegates planning/pruning/recording to Rust <c>wall.feed_*</c> ops.
/// </summary>
public static class WallFeedScheduler
{
    public const string DefaultTaskName = "Scena-WallFeeds";

    private static readonly HashSet<string> VideoExts = new(
        [".mp4", ".mkv", ".mov", ".m4v", ".webm", ".avi", ".ts", ".m2ts", ".wmv", ".flv", ".mpg", ".mpeg", ".ogv"],
        StringComparer.OrdinalIgnoreCase);

    public static string GetSidecarPath(string videoWallStorePath) =>
        Path.Combine(Path.GetDirectoryName(videoWallStorePath) ?? AppContext.BaseDirectory, "wall-feeds.json");

    public static WallFeedBuildArgsResult? BuildDownloadArgs(
        VideoWallFeedEntry feed,
        string outputDir,
        out string? error)
    {
        error = null;
        string rawQuery = feed.QueryOrUrl?.Trim() ?? string.Empty;
        if (string.IsNullOrEmpty(rawQuery) || string.IsNullOrWhiteSpace(outputDir))
        {
            error = "Feed query/URL and output directory must not be empty.";
            return null;
        }

        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            try
            {
                var data = kernel.DispatchData("wall.feed_build_args", new
                {
                    queryOrURL = rawQuery,
                    outputDir,
                    maxHeight = feed.MaxHeight,
                    dailyCount = feed.DailyCount,
                    feedId = feed.Id,
                });
                var args = data.GetProperty("args").EnumerateArray()
                    .Select(e => e.GetString() ?? string.Empty)
                    .ToList();
                return new WallFeedBuildArgsResult(
                    args,
                    data.GetProperty("target").GetString() ?? rawQuery,
                    data.GetProperty("isUrl").GetBoolean(),
                    data.GetProperty("outputTemplate").GetString() ?? string.Empty);
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return null;
            }
        }

        int maxHeight = Math.Clamp(feed.MaxHeight, 360, 4320);
        int dailyCount = Math.Clamp(feed.DailyCount, 1, 50);
        bool isUrl = rawQuery.Contains("://", StringComparison.Ordinal);
        string target;
        if (isUrl)
        {
            if (!Uri.TryCreate(rawQuery, UriKind.Absolute, out var uri)
                || (!string.Equals(uri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
                    && !string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)))
            {
                error = "Feed URL scheme must be http or https.";
                return null;
            }
            target = uri.AbsoluteUri;
        }
        else
        {
            target = $"ytsearch{dailyCount}:{rawQuery}";
        }

        string prefix = new string((feed.Id ?? string.Empty)
            .Where(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_')
            .ToArray());
        string fileTpl = prefix.Length > 0 ? $"{prefix}_%(id)s.%(ext)s" : "%(id)s.%(ext)s";
        string outputTemplate = Path.Combine(outputDir, fileTpl);
        string[] builtArgs =
        [
            "--playlist-end", dailyCount.ToString(),
            "--format", $"bestvideo[height<={maxHeight}]+bestaudio/best[height<={maxHeight}]",
            "--merge-output-format", "mp4",
            "--no-overwrites",
            "--write-info-json",
            "--write-thumbnail",
            "-o", outputTemplate,
            "--", target,
        ];
        return new WallFeedBuildArgsResult(builtArgs, target, isUrl, outputTemplate);
    }

    public static WallFeedPruneResult PruneOldDownloads(
        string directory,
        int keepDays,
        IReadOnlyList<string>? protectedPaths = null,
        bool dryRun = false,
        long? nowEpoch = null)
    {
        int safeDays = Math.Max(1, keepDays);
        long now = nowEpoch ?? DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("wall.feed_prune_old", new
            {
                directory,
                keepDays = safeDays,
                nowEpoch = now,
                dryRun,
                protectedPaths = protectedPaths ?? [],
            });
            return new WallFeedPruneResult(
                data.GetProperty("directory").GetString() ?? directory,
                data.GetProperty("cutoffEpoch").GetInt64(),
                data.GetProperty("keepDays").GetInt32(),
                data.GetProperty("dryRun").GetBoolean(),
                ReadStringList(data, "plannedDelete"),
                ReadStringList(data, "deleted"),
                data.GetProperty("keptCount").GetInt32(),
                data.GetProperty("reclaimedBytes").GetInt64(),
                ReadStringList(data, "errors"));
        }

        long cutoff = now - (safeDays * 86_400L);
        var protectedSet = new HashSet<string>(
            (protectedPaths ?? []).Where(p => !string.IsNullOrWhiteSpace(p)).Select(Path.GetFullPath),
            StringComparer.OrdinalIgnoreCase);
        var planned = new List<string>();
        var deleted = new List<string>();
        var errors = new List<string>();
        int kept = 0;
        long reclaimed = 0;

        if (Directory.Exists(directory))
        {
            foreach (string entry in Directory.EnumerateFiles(directory, "*", SearchOption.TopDirectoryOnly).OrderBy(p => p, StringComparer.Ordinal))
            {
                string name = Path.GetFileName(entry);
                if (name.StartsWith('.')) continue;
                try
                {
                    var fi = new FileInfo(entry);
                    if ((fi.Attributes & FileAttributes.ReparsePoint) != 0) continue;
                    string full = Path.GetFullPath(entry);
                    if (protectedSet.Contains(full)) { kept++; continue; }
                    long mtime = new DateTimeOffset(fi.LastWriteTimeUtc).ToUnixTimeSeconds();
                    if (mtime < cutoff)
                    {
                        planned.Add(full);
                        if (dryRun) reclaimed += fi.Length;
                        else { File.Delete(full); deleted.Add(full); reclaimed += fi.Length; }
                    }
                    else kept++;
                }
                catch (Exception ex) { errors.Add($"{entry}: {ex.Message}"); }
            }
        }
        return new WallFeedPruneResult(directory, cutoff, safeDays, dryRun, planned, deleted, kept, reclaimed, errors);
    }

    public static bool RecordFeedRun(
        string sidecarPath,
        IReadOnlyList<VideoWallFeedEntry> currentFeeds,
        string feedId,
        string lastStatus,
        int downloadedCount,
        string? lastFetchedAtIso = null)
    {
        var kernel = CoreKernelService.Shared;
        if (!kernel.IsAvailable)
        {
            return false;
        }
        try
        {
            if (!File.Exists(sidecarPath))
            {
                _ = kernel.DispatchData("wall.feeds_save", new
                {
                    filePath = sidecarPath,
                    dialect = "windows",
                    document = new { SchemaVersion = 1, Feeds = currentFeeds },
                });
            }
            var data = kernel.DispatchData("wall.feed_record_run", new
            {
                filePath = sidecarPath,
                feedId,
                lastFetchedAt = lastFetchedAtIso,
                lastStatus,
                downloadedCount = Math.Max(0, downloadedCount),
                dialect = "windows",
            });
            return data.TryGetProperty("updated", out var u) && u.GetBoolean();
        }
        catch (CoreKernelException ex) when (ex.Code == "feedNotFound")
        {
            try
            {
                _ = kernel.DispatchData("wall.feeds_save", new
                {
                    filePath = sidecarPath,
                    dialect = "windows",
                    document = new { SchemaVersion = 1, Feeds = currentFeeds },
                });
                var retry = kernel.DispatchData("wall.feed_record_run", new
                {
                    filePath = sidecarPath,
                    feedId,
                    lastFetchedAt = lastFetchedAtIso,
                    lastStatus,
                    downloadedCount = Math.Max(0, downloadedCount),
                    dialect = "windows",
                });
                return retry.TryGetProperty("updated", out var u) && u.GetBoolean();
            }
            catch { return false; }
        }
        catch
        {
            return false;
        }
    }

    public static async Task<WallFeedRunSummary> RunFeedsAsync(
        FeedConfigStore store,
        string downloadsDir,
        CancellationToken ct = default)
    {
        var enabled = store.Feeds.Where(f => f.Enabled).ToList();
        if (enabled.Count == 0)
        {
            return new WallFeedRunSummary(0, 0, 0, 0, null, ["No enabled Wall feeds configured."]);
        }

        var probe = await ExternalStdioPluginService.ProbeYtDlpAsync(ct).ConfigureAwait(false);
        if (!probe.Available || string.IsNullOrEmpty(probe.BinaryPath))
        {
            return new WallFeedRunSummary(enabled.Count, 0, 0, 0, null, [probe.Error ?? "yt-dlp is not installed on PATH."]);
        }

        Directory.CreateDirectory(downloadsDir);
        string sidecarPath = GetSidecarPath(store.FilePath);
        int succeeded = 0;
        int totalDownloaded = 0;
        int totalPruned = 0;
        string? lastFetchedAt = null;
        var errors = new List<string>();

        foreach (var feed in enabled)
        {
            if (ct.IsCancellationRequested) break;
            var built = BuildDownloadArgs(feed, downloadsDir, out string? buildErr);
            if (built is null)
            {
                errors.Add($"{feed.Name}: {buildErr ?? "invalid feed config"}");
                _ = RecordFeedRun(sidecarPath, store.Feeds, feed.Id, "error", 0);
                continue;
            }

            var before = SnapshotVideoFiles(downloadsDir);
            var res = await ExternalStdioPluginService.RunProcessCaptureAsync(
                probe.BinaryPath, built.Args, TimeSpan.FromMinutes(10), ct).ConfigureAwait(false);
            string fetchedAt = DateTimeOffset.UtcNow.ToString("O");

            if (res.StartError is not null || res.TimedOut || res.ExitCode != 0)
            {
                string errText = res.StartError ?? (res.TimedOut ? "yt-dlp timed out" : (string.IsNullOrWhiteSpace(res.Stderr) ? $"exit {res.ExitCode}" : res.Stderr.Trim()));
                errors.Add($"{feed.Name}: {errText}");
                _ = RecordFeedRun(sidecarPath, store.Feeds, feed.Id, "error", 0, fetchedAt);
                continue;
            }

            var after = SnapshotVideoFiles(downloadsDir);
            int downloaded = after.Count(f => !before.Contains(f));
            var pruned = PruneOldDownloads(downloadsDir, feed.KeepDays, dryRun: false);
            totalDownloaded += downloaded;
            totalPruned += pruned.Deleted.Count;
            lastFetchedAt = fetchedAt;
            succeeded++;

            _ = store.MarkFeedFetched(feed.Id, fetchedAt);
            _ = RecordFeedRun(sidecarPath, store.Feeds, feed.Id, "ok", downloaded, fetchedAt);
        }

        return new WallFeedRunSummary(enabled.Count, succeeded, totalDownloaded, totalPruned, lastFetchedAt, errors);
    }

    public static IReadOnlyList<string> BuildSchtasksCreateArgs(
        string executablePath,
        string dailyTime = "03:00",
        string taskName = DefaultTaskName) =>
    [
        "/Create",
        "/TN", taskName,
        "/TR", $"\"{executablePath}\" --run-wall-feeds",
        "/SC", "DAILY",
        "/ST", string.IsNullOrWhiteSpace(dailyTime) ? "03:00" : dailyTime.Trim(),
        "/F",
    ];

    public static IReadOnlyList<string> BuildSchtasksDeleteArgs(string taskName = DefaultTaskName) =>
        ["/Delete", "/TN", taskName, "/F"];

    public static async Task<TaskSchedulerResult> RegisterScheduledTaskAsync(
        string? executablePath = null,
        string dailyTime = "03:00",
        string taskName = DefaultTaskName,
        CancellationToken ct = default)
    {
        if (!OperatingSystem.IsWindows())
        {
            return new TaskSchedulerResult(false, taskName, "Windows Task Scheduler (schtasks) is only available on Windows.");
        }
        string exe = string.IsNullOrWhiteSpace(executablePath) ? (Environment.ProcessPath ?? "Scena.Windows.exe") : executablePath;
        var args = BuildSchtasksCreateArgs(exe, dailyTime, taskName);
        var res = await ExternalStdioPluginService.RunProcessCaptureAsync("schtasks.exe", args, TimeSpan.FromSeconds(15), ct).ConfigureAwait(false);
        return res.ExitCode == 0 && res.StartError is null && !res.TimedOut
            ? new TaskSchedulerResult(true, taskName, $"Scheduled daily task '{taskName}' at {dailyTime}.")
            : new TaskSchedulerResult(false, taskName, res.StartError ?? res.Stderr.Trim());
    }

    public static async Task<TaskSchedulerResult> UnregisterScheduledTaskAsync(
        string taskName = DefaultTaskName,
        CancellationToken ct = default)
    {
        if (!OperatingSystem.IsWindows())
        {
            return new TaskSchedulerResult(false, taskName, "Windows Task Scheduler (schtasks) is only available on Windows.");
        }
        var res = await ExternalStdioPluginService.RunProcessCaptureAsync(
            "schtasks.exe", BuildSchtasksDeleteArgs(taskName), TimeSpan.FromSeconds(15), ct).ConfigureAwait(false);
        return res.ExitCode == 0 && res.StartError is null && !res.TimedOut
            ? new TaskSchedulerResult(true, taskName, $"Removed scheduled task '{taskName}'.")
            : new TaskSchedulerResult(false, taskName, res.StartError ?? res.Stderr.Trim());
    }

    private static HashSet<string> SnapshotVideoFiles(string directory)
    {
        var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (!Directory.Exists(directory)) return set;
        foreach (string f in Directory.EnumerateFiles(directory, "*", SearchOption.TopDirectoryOnly))
        {
            if (VideoExts.Contains(Path.GetExtension(f))) set.Add(Path.GetFullPath(f));
        }
        return set;
    }

    private static List<string> ReadStringList(JsonElement parent, string prop)
    {
        if (!parent.TryGetProperty(prop, out var arr) || arr.ValueKind != JsonValueKind.Array) return [];
        return arr.EnumerateArray().Select(e => e.GetString() ?? string.Empty).ToList();
    }
}
