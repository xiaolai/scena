using System.Text;
using System.Text.Json;
using System.Xml.Linq;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

/// <summary>
/// Manages Podcast RSS/Atom subscriptions and OPML import/export backed by Rust core parsing.
/// Persists atomically under a scoped named mutex and fails closed on corrupt JSON (never overwrites).
/// </summary>
public sealed class PodcastService
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
    };

    private static readonly HttpClient SharedHttp = new()
    {
        Timeout = TimeSpan.FromSeconds(20),
    };

    private static readonly HttpClient DownloadHttp = new()
    {
        Timeout = TimeSpan.FromMinutes(10),
    };

    private readonly CoreKernelService _kernel;
    private readonly AppPreferencesStore _prefs;
    private readonly string _mutexName;
    private readonly TimeSpan _mutexTimeout;
    private readonly HashSet<string> _consumedLaunchFeedPaths = new(StringComparer.OrdinalIgnoreCase);

    public string StorePath => _prefs.PodcastSubscriptionsPath;
    public string MutexName => _mutexName;
    public PodcastSubscriptionDocument Document { get; private set; } = new();
    public string? StatusMessage { get; private set; }
    public bool IsCorruptStore { get; private set; }
    public PodcastEpisode? ActiveEpisode { get; private set; }
    public string ActiveShowTitle { get; private set; } = string.Empty;
    public List<PodcastEpisode> EpisodeQueue { get; } = [];
    public int EpisodeQueueIndex { get; private set; } = -1;
    public string EpisodeQueueShowTitle { get; private set; } = string.Empty;
    public string? ActiveNavKey { get; set; }
    public bool ActiveRecorded { get; set; }
    public bool AwaitingFileLoaded { get; set; }
    public double? PendingResumePositionSeconds { get; set; }
    public double ActiveLastRecordedPos { get; set; } = -1;
    public double ActiveLastKnownDuration { get; set; }

    public bool TryConsumeLaunchFeedPath(string path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return false;
        }
        string normalized = Path.GetFullPath(path);
        return _consumedLaunchFeedPaths.Add(normalized);
    }

    public void SetActivePlayback(PodcastEpisode episode, string showTitle)
    {
        ActiveEpisode = episode;
        ActiveShowTitle = showTitle;
    }

    public void SetEpisodeQueue(IReadOnlyList<PodcastEpisode> showEpisodes, PodcastEpisode currentEpisode, string showTitle)
    {
        EpisodeQueue.Clear();
        EpisodeQueueShowTitle = showTitle;
        if (showEpisodes.Count == 0)
        {
            EpisodeQueue.Add(currentEpisode);
            EpisodeQueueIndex = 0;
            return;
        }
        EpisodeQueue.AddRange(showEpisodes);
        int idx = EpisodeQueue.FindIndex(e =>
            (!string.IsNullOrWhiteSpace(e.Id) && string.Equals(e.Id, currentEpisode.Id, StringComparison.OrdinalIgnoreCase))
            || string.Equals(e.AudioUrl, currentEpisode.AudioUrl, StringComparison.OrdinalIgnoreCase));
        if (idx < 0)
        {
            EpisodeQueue.Insert(0, currentEpisode);
            idx = 0;
        }
        EpisodeQueueIndex = idx;
    }

    public bool TryPeekNextEpisode(out PodcastEpisode? nextEpisode)
    {
        if (EpisodeQueueIndex >= 0 && EpisodeQueueIndex + 1 < EpisodeQueue.Count)
        {
            nextEpisode = EpisodeQueue[EpisodeQueueIndex + 1];
            return true;
        }
        nextEpisode = null;
        return false;
    }

    public PodcastEpisode? AdvanceToNextEpisode()
    {
        if (!TryPeekNextEpisode(out var next) || next is null)
        {
            return null;
        }
        EpisodeQueueIndex++;
        ActiveEpisode = next;
        ActiveShowTitle = EpisodeQueueShowTitle;
        ActiveNavKey = $"podcast-{Guid.NewGuid():N}";
        ActiveRecorded = false;
        AwaitingFileLoaded = true;
        PendingResumePositionSeconds = null;
        ActiveLastRecordedPos = -1;
        ActiveLastKnownDuration = next.Duration ?? 0;
        return next;
    }

    public void ClearActivePlayback()
    {
        ActiveEpisode = null;
        ActiveShowTitle = string.Empty;
        EpisodeQueue.Clear();
        EpisodeQueueIndex = -1;
        EpisodeQueueShowTitle = string.Empty;
        ActiveNavKey = null;
        ActiveRecorded = false;
        AwaitingFileLoaded = false;
        PendingResumePositionSeconds = null;
        ActiveLastRecordedPos = -1;
        ActiveLastKnownDuration = 0;
    }

    public string DownloadsDirectory { get; }

    public PodcastService(
        CoreKernelService kernel,
        AppPreferencesStore prefs,
        TimeSpan? mutexTimeout = null)
    {
        _kernel = kernel;
        _prefs = prefs;
        DownloadsDirectory = Path.Combine(prefs.SupportDirectory, "PodcastDownloads");
        _mutexTimeout = mutexTimeout ?? TimeSpan.FromSeconds(5);
        _mutexName = AppPreferencesStore.BuildScopedMutexName("Scena.Podcasts", StorePath);
    }

    public string GetEpisodeDownloadPath(PodcastEpisode episode)
    {
        string key = string.IsNullOrWhiteSpace(episode.Id) ? episode.AudioUrl : episode.Id;
        ulong hash = 14695981039346656037UL;
        foreach (byte b in Encoding.UTF8.GetBytes(key.Trim().ToLowerInvariant()))
        {
            hash ^= b;
            hash *= 1099511628211UL;
        }
        string ext = ".mp3";
        if (Uri.TryCreate(episode.AudioUrl, UriKind.Absolute, out var uri))
        {
            string candidateExt = Path.GetExtension(uri.AbsolutePath);
            if (!string.IsNullOrWhiteSpace(candidateExt) && candidateExt.Length <= 5)
            {
                ext = candidateExt;
            }
        }
        return Path.Combine(DownloadsDirectory, $"{hash:x16}{ext}");
    }

    public static string NormalizeSourceKey(string? value)
    {
        if (string.IsNullOrWhiteSpace(value))
        {
            return string.Empty;
        }
        string trimmed = value.Trim();
        if (Uri.TryCreate(trimmed, UriKind.Absolute, out var uri) && !uri.IsFile)
        {
            return uri.AbsoluteUri;
        }
        if (Uri.TryCreate(trimmed, UriKind.Absolute, out var fileUri) && fileUri.IsFile)
        {
            trimmed = fileUri.LocalPath;
        }
        try
        {
            return Path.GetFullPath(trimmed).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        }
        catch
        {
            return trimmed;
        }
    }

    public static bool MatchesSource(string audioUrl, string downloadPath, string? source)
    {
        if (string.IsNullOrWhiteSpace(source))
        {
            return false;
        }
        string normSource = NormalizeSourceKey(source);
        if (string.IsNullOrEmpty(normSource))
        {
            return false;
        }
        return string.Equals(normSource, NormalizeSourceKey(audioUrl), StringComparison.OrdinalIgnoreCase)
            || (!string.IsNullOrWhiteSpace(downloadPath)
                && string.Equals(normSource, NormalizeSourceKey(downloadPath), StringComparison.OrdinalIgnoreCase));
    }

    public bool MatchesEpisodeSource(PodcastEpisode episode, string? source) =>
        MatchesSource(episode.AudioUrl, GetEpisodeDownloadPath(episode), source);

    public bool IsEpisodeDownloaded(PodcastEpisode episode) =>
        File.Exists(GetEpisodeDownloadPath(episode));

    public bool DeleteEpisodeDownload(PodcastEpisode episode)
    {
        try
        {
            string path = GetEpisodeDownloadPath(episode);
            if (File.Exists(path))
            {
                File.Delete(path);
                return true;
            }
            return false;
        }
        catch
        {
            return false;
        }
    }

    public async Task<(bool Ok, string? LocalPath, string? Error)> DownloadEpisodeAsync(
        PodcastEpisode episode,
        CancellationToken ct = default,
        HttpClient? httpClient = null)
    {
        if (!Uri.TryCreate(episode.AudioUrl, UriKind.Absolute, out var uri)
            || !string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            return (false, null, "Offline downloads require an https:// audio URL.");
        }
        string target = GetEpisodeDownloadPath(episode);
        Directory.CreateDirectory(DownloadsDirectory);
        string temp = $"{target}.{Guid.NewGuid():N}.tmp";
        HttpClient client = httpClient ?? DownloadHttp;
        try
        {
            using var resp = await client.GetAsync(uri, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
            resp.EnsureSuccessStatusCode();
            await using (var src = await resp.Content.ReadAsStreamAsync(ct).ConfigureAwait(false))
            await using (var dst = new FileStream(temp, FileMode.Create, FileAccess.Write, FileShare.None, bufferSize: 81920, useAsync: true))
            {
                await src.CopyToAsync(dst, 81920, ct).ConfigureAwait(false);
            }
            File.Move(temp, target, overwrite: true);
            return (true, target, null);
        }
        catch (Exception ex)
        {
            try { if (File.Exists(temp)) File.Delete(temp); } catch { }
            return (false, null, $"Download failed: {ex.Message}");
        }
    }

    public bool SetShowSpeed(string showId, double speed)
    {
        double clamped = MpvPlayerService.ClampSpeed(speed);
        return Update(doc =>
        {
            var show = doc.Shows.FirstOrDefault(s => string.Equals(s.Id, showId, StringComparison.OrdinalIgnoreCase));
            if (show is not null)
            {
                show.PlaybackSpeedOverride = clamped;
            }
        });
    }

    public async Task<IReadOnlyList<(string Title, string Author, string FeedUrl)>> SearchItunesAsync(string query, CancellationToken ct = default)
    {
        string trimmed = query?.Trim() ?? string.Empty;
        if (string.IsNullOrEmpty(trimmed)) return [];
        string url = $"https://itunes.apple.com/search?media=podcast&limit=15&term={Uri.EscapeDataString(trimmed)}";
        using var resp = await SharedHttp.GetAsync(url, ct);
        resp.EnsureSuccessStatusCode();
        string json = await resp.Content.ReadAsStringAsync(ct);
        using var doc = JsonDocument.Parse(json);
        if (!doc.RootElement.TryGetProperty("results", out var results) || results.ValueKind != JsonValueKind.Array)
        {
            return [];
        }
        var items = new List<(string, string, string)>();
        foreach (var el in results.EnumerateArray())
        {
            string feed = el.TryGetProperty("feedUrl", out var f) ? f.GetString() ?? string.Empty : string.Empty;
            if (!feed.StartsWith("https://", StringComparison.OrdinalIgnoreCase)) continue;
            string title = el.TryGetProperty("collectionName", out var t) ? t.GetString() ?? feed : feed;
            string author = el.TryGetProperty("artistName", out var a) ? a.GetString() ?? string.Empty : string.Empty;
            items.Add((title, author, feed));
        }
        return items;
    }

    private bool WithStoreMutex(Func<bool> action)
    {
        using var mutex = new Mutex(false, _mutexName);
        bool acquired = false;
        try
        {
            try
            {
                acquired = mutex.WaitOne(_mutexTimeout);
            }
            catch (AbandonedMutexException)
            {
                acquired = true;
            }
            if (!acquired)
            {
                StatusMessage = "Podcast library is locked by another Scena window; skipped write.";
                return false;
            }
            return action();
        }
        finally
        {
            if (acquired)
            {
                mutex.ReleaseMutex();
            }
        }
    }

    private bool TryReadFromDiskUnlocked(out PodcastSubscriptionDocument doc)
    {
        doc = new PodcastSubscriptionDocument();
        if (_kernel.IsAvailable)
        {
            try
            {
                var data = _kernel.DispatchData("podcast_store.load", new { filePath = StorePath });
                if (data.TryGetProperty("corrupt", out var corrupt) && corrupt.GetBoolean())
                {
                    StatusMessage = data.TryGetProperty("error", out var err) ? err.GetString() : "Podcast store is corrupt.";
                    IsCorruptStore = true;
                    return false;
                }
                if (!data.TryGetProperty("exists", out var exists) || !exists.GetBoolean())
                {
                    doc = new PodcastSubscriptionDocument();
                    IsCorruptStore = false;
                    return true;
                }
                var parsed = data.GetProperty("document").Deserialize<PodcastSubscriptionDocument>(JsonOptions);
                if (parsed?.Shows is null)
                {
                    StatusMessage = $"Podcast store '{StorePath}' is corrupt.";
                    IsCorruptStore = true;
                    return false;
                }
                doc = parsed;
                IsCorruptStore = false;
                return true;
            }
            catch (Exception ex)
            {
                StatusMessage = $"Podcast store read error: {ex.Message}";
                IsCorruptStore = true;
                return false;
            }
        }
        try
        {
            string raw = File.ReadAllText(StorePath);
            var parsed = JsonSerializer.Deserialize<PodcastSubscriptionDocument>(raw, JsonOptions);
            if (parsed is null || parsed.Shows is null)
            {
                StatusMessage = $"Podcast store '{StorePath}' is corrupt (null payload). Preserving existing file.";
                IsCorruptStore = true;
                return false;
            }
            doc = parsed;
            IsCorruptStore = false;
            return true;
        }
        catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
        {
            doc = new PodcastSubscriptionDocument();
            IsCorruptStore = false;
            return true;
        }
        catch (Exception ex)
        {
            StatusMessage = $"Podcast store could not be read ({ex.Message}). Preserving existing file.";
            IsCorruptStore = true;
            return false;
        }
    }

    private bool WriteToDiskUnlocked(PodcastSubscriptionDocument value)
    {
        if (_kernel.IsAvailable)
        {
            try
            {
                var docNode = JsonSerializer.SerializeToNode(value, JsonOptions);
                var data = _kernel.DispatchData("podcast_store.save", new
                {
                    filePath = StorePath,
                    document = docNode,
                });
                return data.TryGetProperty("saved", out var s) && s.GetBoolean();
            }
            catch (Exception ex)
            {
                StatusMessage = $"Failed to save podcasts.json: {ex.Message}";
                return false;
            }
        }
        string? dir = Path.GetDirectoryName(StorePath);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }
        string temp = $"{StorePath}.{Guid.NewGuid():N}.tmp";
        try
        {
            File.WriteAllText(temp, JsonSerializer.Serialize(value, JsonOptions), Encoding.UTF8);
            File.Move(temp, StorePath, overwrite: true);
            return true;
        }
        catch (Exception ex)
        {
            StatusMessage = $"Failed to save podcasts.json: {ex.Message}";
            try { if (File.Exists(temp)) File.Delete(temp); } catch { }
            return false;
        }
    }

    public bool Load()
    {
        PodcastSubscriptionDocument loaded = new();
        bool ok = WithStoreMutex(() => TryReadFromDiskUnlocked(out loaded));
        if (ok)
        {
            Document = loaded;
        }
        return ok;
    }

    public bool Update(Action<PodcastSubscriptionDocument> mutate)
    {
        return WithStoreMutex(() =>
        {
            if (!TryReadFromDiskUnlocked(out var latest))
            {
                return false;
            }
            mutate(latest);
            if (!WriteToDiskUnlocked(latest))
            {
                return false;
            }
            Document = latest;
            return true;
        });
    }

    public async Task<PodcastShow?> SubscribeFromUrlAsync(string feedUrl, CancellationToken ct = default)
    {
        if (!_kernel.IsAvailable)
        {
            StatusMessage = _kernel.UnavailableReason ?? "Rust core DLL is unavailable; cannot parse podcast feed.";
            return null;
        }

        string trimmed = feedUrl.Trim();
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri))
        {
            StatusMessage = "Enter a valid HTTPS podcast feed URL or local RSS/Atom XML file path.";
            return null;
        }

        if (uri.IsFile)
        {
            return SubscribeFromFile(uri.LocalPath);
        }

        if (!string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            StatusMessage = "Podcast feed URLs must use https:// (or select a local .xml/.rss fixture file).";
            return null;
        }

        if (XiaoyuzhouEpisodeResolver.IsXiaoyuzhouEpisodeUrl(uri.AbsoluteUri))
        {
            var resolved = await XiaoyuzhouEpisodeResolver.ResolveAsync(uri.AbsoluteUri, _kernel.ParseXiaoyuzhouHtml, ct: ct);
            if (!resolved.Ok || string.IsNullOrWhiteSpace(resolved.StreamUrl))
            {
                StatusMessage = resolved.Error ?? "Failed to resolve Xiaoyuzhou episode.";
                return null;
            }
            string epTitle = !string.IsNullOrWhiteSpace(resolved.Title) ? resolved.Title! : "Xiaoyuzhou Episode";
            string showId = MakeFallbackShowId(uri.AbsoluteUri);
            var ep = new PodcastEpisode
            {
                Id = showId,
                ShowId = showId,
                Guid = uri.AbsoluteUri,
                Title = epTitle,
                Summary = uri.AbsoluteUri,
                AudioUrl = resolved.StreamUrl!,
                ArtworkUrl = resolved.ThumbnailUrl,
                LinkUrl = uri.AbsoluteUri,
            };
            var xyzShow = new PodcastShow
            {
                Id = showId,
                FeedUrl = uri.AbsoluteUri,
                Title = epTitle,
                Author = "Xiaoyuzhou",
                Summary = "Resolved Xiaoyuzhou episode.",
                ArtworkUrl = resolved.ThumbnailUrl,
                WebsiteUrl = uri.AbsoluteUri,
                Episodes = [ep],
            };
            if (!UpsertShow(xyzShow))
            {
                return null;
            }
            StatusMessage = $"Added Xiaoyuzhou episode: {epTitle}.";
            return xyzShow;
        }

        try
        {
            byte[] bytes = await SharedHttp.GetByteArrayAsync(uri, ct);
            var show = _kernel.ParsePodcastFeed(bytes, uri.AbsoluteUri, allowLocalFileUrls: false);
            if (!UpsertShow(show))
            {
                return null;
            }
            StatusMessage = $"Subscribed to {show.Title} ({show.Episodes.Count} episodes).";
            return show;
        }
        catch (CoreKernelException ex)
        {
            StatusMessage = $"Feed validation failed: {ex.Message}";
            return null;
        }
        catch (Exception ex)
        {
            StatusMessage = $"Failed to fetch feed: {ex.Message}";
            return null;
        }
    }

    public PodcastShow? SubscribeFromFile(string xmlFilePath)
    {
        if (!_kernel.IsAvailable)
        {
            StatusMessage = _kernel.UnavailableReason ?? "Rust core DLL is unavailable; cannot parse podcast XML.";
            return null;
        }

        if (string.IsNullOrWhiteSpace(xmlFilePath) || !File.Exists(xmlFilePath))
        {
            StatusMessage = $"Feed file not found: {xmlFilePath}";
            return null;
        }

        try
        {
            byte[] bytes = File.ReadAllBytes(xmlFilePath);
            string feedUri = new Uri(Path.GetFullPath(xmlFilePath)).AbsoluteUri;
            var show = _kernel.ParsePodcastFeed(bytes, feedUri, allowLocalFileUrls: true);
            if (!UpsertShow(show))
            {
                return null;
            }
            StatusMessage = LocalizedStrings.Format("podcasts_winPodcastserviceLoadedLocalFeed0", "Loaded local feed '{0}' ({1} episodes).", show.Title, show.Episodes.Count);
            return show;
        }
        catch (CoreKernelException ex)
        {
            StatusMessage = $"Feed parse failed: {ex.Message}";
            return null;
        }
        catch (Exception ex)
        {
            StatusMessage = $"Could not read feed file: {ex.Message}";
            return null;
        }
    }

    private PodcastShow MergeShowPreservingUserState(PodcastShow existing, PodcastShow incoming)
    {
        if (incoming.PlaybackSpeedOverride is null && existing.PlaybackSpeedOverride is > 0)
        {
            incoming.PlaybackSpeedOverride = existing.PlaybackSpeedOverride;
        }
        if (_kernel.IsAvailable)
        {
            var data = _kernel.DispatchData("podcast_store.merge_episodes", new
            {
                existing = existing.Episodes.Select(e => JsonSerializer.SerializeToNode(e, JsonOptions)).ToList(),
                incoming = incoming.Episodes.Select(e => JsonSerializer.SerializeToNode(e, JsonOptions)).ToList(),
                keepOrphaned = true,
            });
            if (data.TryGetProperty("episodes", out var mergedArr) && mergedArr.ValueKind == JsonValueKind.Array)
            {
                incoming.Episodes = mergedArr.Deserialize<List<PodcastEpisode>>(JsonOptions) ?? incoming.Episodes;
                return incoming;
            }
        }
        var incomingIds = new HashSet<string>(
            incoming.Episodes.Where(e => !string.IsNullOrWhiteSpace(e.Id)).Select(e => e.Id),
            StringComparer.OrdinalIgnoreCase);
        var incomingUrls = new HashSet<string>(
            incoming.Episodes.Where(e => !string.IsNullOrWhiteSpace(e.AudioUrl)).Select(e => e.AudioUrl),
            StringComparer.OrdinalIgnoreCase);
        foreach (var oldEp in existing.Episodes)
        {
            bool stillPresent = (!string.IsNullOrWhiteSpace(oldEp.Id) && incomingIds.Contains(oldEp.Id))
                || (!string.IsNullOrWhiteSpace(oldEp.AudioUrl) && incomingUrls.Contains(oldEp.AudioUrl));
            if (!stillPresent && IsEpisodeDownloaded(oldEp))
            {
                incoming.Episodes.Add(oldEp);
            }
        }
        return incoming;
    }

    public (bool IsPlayed, double PositionSeconds, bool CompletedNow) UpdateEpisodeProgress(
        string showId,
        string episodeId,
        double positionSeconds,
        double? durationSeconds = null,
        bool? markPlayed = null,
        bool resetPosition = false)
    {
        bool isPlayed = markPlayed ?? false;
        double outPos = double.IsFinite(positionSeconds) ? Math.Max(0, positionSeconds) : 0;
        bool completedNow = false;
        _ = Update(doc =>
        {
            var show = doc.Shows.FirstOrDefault(s => string.Equals(s.Id, showId, StringComparison.OrdinalIgnoreCase));
            var ep = show?.Episodes.FirstOrDefault(e => string.Equals(e.Id, episodeId, StringComparison.OrdinalIgnoreCase));
            if (ep is null) return;
            if (_kernel.IsAvailable)
            {
                var data = _kernel.DispatchData("podcast_store.update_progress", new
                {
                    episode = JsonSerializer.SerializeToNode(ep, JsonOptions),
                    positionSeconds,
                    durationSeconds,
                    markPlayed,
                    resetPosition,
                });
                isPlayed = data.GetProperty("isPlayed").GetBoolean();
                outPos = data.GetProperty("positionSeconds").GetDouble();
                completedNow = data.GetProperty("completedNow").GetBoolean();
                if (data.TryGetProperty("durationSeconds", out var durEl) && durEl.ValueKind == JsonValueKind.Number)
                {
                    ep.Duration = durEl.GetDouble();
                }
            }
            else
            {
                double? dur = durationSeconds is > 0 && double.IsFinite(durationSeconds.Value) ? durationSeconds : ep.Duration;
                if (dur is > 0) outPos = Math.Min(outPos, dur.Value);
                if (markPlayed == false && resetPosition) outPos = 0;
                isPlayed = markPlayed ?? (dur is > 0 && (outPos >= dur.Value * 0.9 || dur.Value - outPos <= 15.0));
                completedNow = isPlayed;
                if (dur is > 0) ep.Duration = dur;
            }
        });
        return (isPlayed, outPos, completedNow);
    }

    public bool UpsertShow(PodcastShow show)
    {
        return Update(doc =>
        {
            int idx = doc.Shows.FindIndex(
                s => string.Equals(s.Id, show.Id, StringComparison.OrdinalIgnoreCase)
                     || string.Equals(s.FeedUrl, show.FeedUrl, StringComparison.OrdinalIgnoreCase));
            if (idx >= 0)
            {
                doc.Shows[idx] = MergeShowPreservingUserState(doc.Shows[idx], show);
            }
            else
            {
                doc.Shows.Add(show);
            }
            doc.Shows = doc.Shows
                .OrderBy(s => s.Title, StringComparer.OrdinalIgnoreCase)
                .ToList();
        });
    }

    /// <summary>
    /// Updates a show only if it is still subscribed on disk (under mutex), preventing background
    /// refresh calls from resurrecting a show the user unsubscribed while the HTTP request was in flight.
    /// </summary>
    public bool UpsertShowIfSubscribed(PodcastShow show)
    {
        bool updated = false;
        bool ok = WithStoreMutex(() =>
        {
            if (!TryReadFromDiskUnlocked(out var latest))
            {
                return false;
            }
            int idx = latest.Shows.FindIndex(
                s => string.Equals(s.Id, show.Id, StringComparison.OrdinalIgnoreCase)
                     || string.Equals(s.FeedUrl, show.FeedUrl, StringComparison.OrdinalIgnoreCase));
            if (idx < 0)
            {
                return false;
            }
            latest.Shows[idx] = MergeShowPreservingUserState(latest.Shows[idx], show);
            latest.Shows = latest.Shows
                .OrderBy(s => s.Title, StringComparer.OrdinalIgnoreCase)
                .ToList();
            if (!WriteToDiskUnlocked(latest))
            {
                return false;
            }
            Document = latest;
            updated = true;
            return true;
        });
        return ok && updated;
    }

    public bool Unsubscribe(string showId)
    {
        return Update(doc =>
        {
            doc.Shows.RemoveAll(s => string.Equals(s.Id, showId, StringComparison.OrdinalIgnoreCase));
        });
    }

    public int ImportOpml(byte[] opmlBytes)
    {
        if (!_kernel.IsAvailable)
        {
            StatusMessage = _kernel.UnavailableReason ?? "Rust core DLL is unavailable; cannot parse OPML.";
            return 0;
        }

        IReadOnlyList<OpmlSubscription> subs;
        try
        {
            subs = _kernel.ParsePodcastOpml(opmlBytes);
        }
        catch (CoreKernelException ex)
        {
            StatusMessage = $"OPML import failed: {ex.Message}";
            return 0;
        }

        int added = 0;
        bool saved = Update(doc =>
        {
            foreach (var sub in subs)
            {
                bool exists = doc.Shows.Any(
                    s => string.Equals(s.FeedUrl.Trim(), sub.FeedUrl.Trim(), StringComparison.OrdinalIgnoreCase));
                if (exists)
                {
                    continue;
                }
                doc.Shows.Add(new PodcastShow
                {
                    Id = MakeFallbackShowId(sub.FeedUrl),
                    FeedUrl = sub.FeedUrl,
                    Title = sub.Title,
                    WebsiteUrl = sub.WebsiteUrl,
                    Summary = "Imported from OPML — refresh to fetch episodes.",
                    Episodes = [],
                });
                added++;
            }
            doc.Shows = doc.Shows
                .OrderBy(s => s.Title, StringComparer.OrdinalIgnoreCase)
                .ToList();
        });

        if (!saved)
        {
            return 0;
        }

        StatusMessage = added > 0
            ? $"Imported {added} podcast subscription(s) from OPML ({subs.Count} found)."
            : $"OPML parsed ({subs.Count} feeds); all were already subscribed.";
        return added;
    }

    public string ExportOpml()
    {
        var body = new XElement("body",
            Document.Shows.Select(s =>
            {
                var outline = new XElement("outline",
                    new XAttribute("type", "rss"),
                    new XAttribute("text", s.Title),
                    new XAttribute("title", s.Title),
                    new XAttribute("xmlUrl", s.FeedUrl));
                if (!string.IsNullOrWhiteSpace(s.WebsiteUrl))
                {
                    outline.Add(new XAttribute("htmlUrl", s.WebsiteUrl));
                }
                return outline;
            }));

        var doc = new XDocument(
            new XDeclaration("1.0", "utf-8", null),
            new XElement("opml",
                new XAttribute("version", "2.0"),
                new XElement("head", new XElement("title", "Scena Podcast Subscriptions")),
                body));

        return doc.Declaration + Environment.NewLine + doc.ToString();
    }

    public async Task<int> RefreshAllAsync(CancellationToken ct = default)
    {
        if (!_kernel.IsAvailable)
        {
            StatusMessage = _kernel.UnavailableReason ?? "Rust core DLL is unavailable; cannot refresh feeds.";
            return 0;
        }

        var snapshot = Document.Shows.ToList();
        int refreshed = 0;
        var errors = new List<string>();
        foreach (var show in snapshot)
        {
            if (ct.IsCancellationRequested)
            {
                break;
            }
            try
            {
                if (!Uri.TryCreate(show.FeedUrl.Trim(), UriKind.Absolute, out var uri))
                {
                    errors.Add($"{show.Title}: invalid URL");
                    continue;
                }
                PodcastShow parsed;
                if (uri.IsFile)
                {
                    if (!File.Exists(uri.LocalPath))
                    {
                        errors.Add($"{show.Title}: file not found");
                        continue;
                    }
                    parsed = _kernel.ParsePodcastFeed(File.ReadAllBytes(uri.LocalPath), uri.AbsoluteUri, allowLocalFileUrls: true);
                }
                else if (string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
                {
                    byte[] bytes = await SharedHttp.GetByteArrayAsync(uri, ct);
                    parsed = _kernel.ParsePodcastFeed(bytes, uri.AbsoluteUri, allowLocalFileUrls: false);
                }
                else
                {
                    errors.Add($"{show.Title}: unsupported URL scheme");
                    continue;
                }

                if (UpsertShowIfSubscribed(parsed))
                {
                    refreshed++;
                }
            }
            catch (Exception ex)
            {
                errors.Add($"{show.Title}: {ex.Message}");
            }
        }
        StatusMessage = errors.Count > 0
            ? $"Refreshed {refreshed}/{snapshot.Count} feed(s). Issues: {string.Join("; ", errors)}"
            : $"Refreshed {refreshed} podcast feed(s).";
        return refreshed;
    }

    private static string MakeFallbackShowId(string feedUrl)
    {
        string lowered = feedUrl.Trim().ToLowerInvariant();
        ulong hash = 14695981039346656037UL;
        foreach (byte b in Encoding.UTF8.GetBytes(lowered))
        {
            hash ^= b;
            hash *= 1099511628211UL;
        }
        return $"pod-{hash:x16}";
    }
}
