using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

public sealed class AppPreferencesStore
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
    };

    private readonly string _mutexName;
    private readonly TimeSpan _mutexTimeout;

    public string SupportDirectory { get; }
    public string PreferencesPath { get; }
    public string WatchHistoryPath { get; }
    public string PodcastSubscriptionsPath { get; }
    public string VideoWallLayoutPath { get; }
    public string ImdbDatabasePath { get; }
    public string RatingsCachePath { get; }
    public string WebChannelsRootPath { get; }
    public AppPreferences Current { get; private set; } = new();
    public string MutexName => _mutexName;

    public AppPreferencesStore(string? supportDirOverride = null, TimeSpan? mutexTimeout = null)
    {
        string defaultBase = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Scena");
        SupportDirectory = string.IsNullOrWhiteSpace(supportDirOverride)
            ? defaultBase
            : supportDirOverride;
        Directory.CreateDirectory(SupportDirectory);

        PreferencesPath = Path.Combine(SupportDirectory, "preferences.json");
        WatchHistoryPath = Path.Combine(SupportDirectory, "watch-history.json");
        PodcastSubscriptionsPath = Path.Combine(SupportDirectory, "podcasts.json");
        VideoWallLayoutPath = Path.Combine(SupportDirectory, "video-wall.json");
        ImdbDatabasePath = Path.Combine(SupportDirectory, "imdb_ratings.sqlite");
        RatingsCachePath = Path.Combine(SupportDirectory, "ratings_cache.sqlite");
        WebChannelsRootPath = Path.Combine(SupportDirectory, "WebChannels");
        Directory.CreateDirectory(WebChannelsRootPath);

        _mutexTimeout = mutexTimeout ?? TimeSpan.FromSeconds(5);
        _mutexName = BuildScopedMutexName("Scena.Preferences", PreferencesPath);
    }

    internal static string BuildScopedMutexName(string prefixName, string filePath)
    {
        string normalized = Path.GetFullPath(filePath)
            .TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
            .ToLowerInvariant();
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(normalized));
        string shortHash = Convert.ToHexString(hash)[..16];
        return OperatingSystem.IsWindows()
            ? $"Local\\{prefixName}.{shortHash}"
            : $"{prefixName}.{shortHash}";
    }

    private bool WithPreferencesMutex(Func<bool> action)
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

    private bool TryReadFromDiskUnlocked(out AppPreferences preferences)
    {
        preferences = new AppPreferences();
        try
        {
            string raw = File.ReadAllText(PreferencesPath);
            var parsed = JsonSerializer.Deserialize<AppPreferences>(raw, JsonOptions);
            if (parsed is null)
            {
                return false;
            }
            var kernel = CoreKernelService.Shared;
            if (kernel.IsAvailable)
            {
                var validated = kernel.DispatchData("preferences.validate", new
                {
                    preferences = new
                    {
                        playbackSpeed = parsed.PlaybackSpeed,
                        volume = parsed.Volume,
                        audioDelayMs = parsed.AudioDelayMs,
                        audioEQPreset = parsed.AudioEQPreset,
                        theme = parsed.Theme,
                    },
                });
                if (validated.TryGetProperty("normalized", out var norm))
                {
                    if (norm.TryGetProperty("playbackSpeed", out var ps)) parsed.PlaybackSpeed = ps.GetDouble();
                    if (norm.TryGetProperty("volume", out var vol)) parsed.Volume = vol.GetDouble();
                    if (norm.TryGetProperty("audioDelayMs", out var ad)) parsed.AudioDelayMs = ad.GetInt64();
                    if (norm.TryGetProperty("audioEQPreset", out var eq) && eq.GetString() is { } eqStr) parsed.AudioEQPreset = eqStr;
                    if (norm.TryGetProperty("theme", out var th) && th.GetString() is { } thStr) parsed.Theme = thStr;
                }
            }
            preferences = parsed;
            return true;
        }
        catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
        {
            preferences = new AppPreferences();
            return true;
        }
        catch
        {
            return false;
        }
    }

    private bool WriteToDiskUnlocked(AppPreferences value)
    {
        Directory.CreateDirectory(SupportDirectory);
        string temp = $"{PreferencesPath}.{Guid.NewGuid():N}.tmp";
        try
        {
            string json = JsonSerializer.Serialize(value, JsonOptions);
            File.WriteAllText(temp, json);
            File.Move(temp, PreferencesPath, overwrite: true);
            return true;
        }
        catch
        {
            try
            {
                if (File.Exists(temp))
                {
                    File.Delete(temp);
                }
            }
            catch
            {
                // Ignore temp cleanup failure.
            }
            return false;
        }
    }

    public void Load(string? themeOverride = null)
    {
        AppPreferences loaded = new();
        bool ok = WithPreferencesMutex(() => TryReadFromDiskUnlocked(out loaded));
        if (ok)
        {
            loaded.TrayAnimationStyle = loaded.ResolveTrayAnimationStyle();
            loaded.DockAnimationEnabled = !string.Equals(loaded.TrayAnimationStyle, "off", StringComparison.OrdinalIgnoreCase);
            Current = loaded;
        }
        if (themeOverride is "dark" or "light" or "system")
        {
            Current.Theme = themeOverride;
        }
    }

    public bool Update(Action<AppPreferences> mutate)
    {
        return WithPreferencesMutex(() =>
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
            Current = latest;
            return true;
        });
    }

    public bool IsChannelEnabled(string pluginId) =>
        !Current.DisabledPluginIds.Contains(pluginId, StringComparer.OrdinalIgnoreCase);

    public bool SetChannelEnabled(string pluginId, bool enabled)
    {
        return Update(p =>
        {
            p.DisabledPluginIds.RemoveAll(id => string.Equals(id, pluginId, StringComparison.OrdinalIgnoreCase));
            if (!enabled)
            {
                p.DisabledPluginIds.Add(pluginId);
            }
        });
    }

    public string? GetSelectedRegion(string pluginId, string? fallback) =>
        Current.SelectedChannelRegions.TryGetValue(pluginId, out var r) && !string.IsNullOrWhiteSpace(r)
            ? r
            : fallback;

    public bool SetSelectedRegion(string pluginId, string regionId)
    {
        return Update(p => p.SelectedChannelRegions[pluginId] = regionId);
    }

    public IReadOnlyList<string> GetExtraAllowedHosts(string pluginId) =>
        Current.ExtraAllowedHosts.TryGetValue(pluginId, out var list) ? list : [];

    public bool IsChannelIsolated(string pluginId) =>
        Current.IsolatedProfilePluginIds.Contains(pluginId, StringComparer.OrdinalIgnoreCase);

    public bool SetChannelIsolated(string pluginId, bool isolated)
    {
        return Update(p =>
        {
            p.IsolatedProfilePluginIds.RemoveAll(id => string.Equals(id, pluginId, StringComparison.OrdinalIgnoreCase));
            if (isolated)
            {
                p.IsolatedProfilePluginIds.Add(pluginId);
            }
        });
    }

    public bool IsChannelSecret(string pluginId) =>
        Current.SecretPluginIds.Contains(pluginId, StringComparer.OrdinalIgnoreCase);

    public bool SetChannelSecret(string pluginId, bool secret)
    {
        return Update(p =>
        {
            p.SecretPluginIds.RemoveAll(id => string.Equals(id, pluginId, StringComparison.OrdinalIgnoreCase));
            if (secret)
            {
                p.SecretPluginIds.Add(pluginId);
            }
        });
    }

    public bool RemoveExtraAllowedHost(string pluginId, string host)
    {
        string normalized = host.Trim().ToLowerInvariant();
        if (string.IsNullOrEmpty(normalized))
        {
            return false;
        }
        return Update(p =>
        {
            if (p.ExtraAllowedHosts.TryGetValue(pluginId, out var list))
            {
                list.RemoveAll(h => string.Equals(h, normalized, StringComparison.OrdinalIgnoreCase));
                if (list.Count == 0)
                {
                    p.ExtraAllowedHosts.Remove(pluginId);
                }
            }
        });
    }

    public bool AddExtraAllowedHost(string pluginId, string host)
    {
        string normalized = host.Trim().ToLowerInvariant();
        if (string.IsNullOrEmpty(normalized))
        {
            return false;
        }
        return Update(p =>
        {
            if (!p.ExtraAllowedHosts.TryGetValue(pluginId, out var list))
            {
                list = [];
                p.ExtraAllowedHosts[pluginId] = list;
            }
            if (!list.Contains(normalized, StringComparer.OrdinalIgnoreCase))
            {
                list.Add(normalized);
            }
        });
    }
}

public sealed class WatchHistoryService
{
    private readonly CoreKernelService _kernel;
    private readonly AppPreferencesStore _prefs;
    private readonly string _mutexName;
    private readonly TimeSpan _mutexTimeout;
    private readonly HashSet<string> _countedNavKeys = new(StringComparer.OrdinalIgnoreCase);
    private (DateTime LastWriteUtc, long Length)? _corruptFileStamp;

    public WatchHistoryDocument Document { get; private set; } = new();
    public string? StatusMessage { get; private set; }
    public bool IsCorruptRecovery { get; private set; }
    public string MutexName => _mutexName;

    public WatchHistoryService(CoreKernelService kernel, AppPreferencesStore prefs, TimeSpan? mutexTimeout = null)
    {
        _kernel = kernel;
        _prefs = prefs;
        _mutexTimeout = mutexTimeout ?? TimeSpan.FromSeconds(5);
        _mutexName = BuildMutexName(prefs.SupportDirectory);
    }

    private static string BuildMutexName(string supportDir)
    {
        string normalized = Path.GetFullPath(supportDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar).ToLowerInvariant();
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(normalized));
        string prefix = Convert.ToHexString(hash)[..16];
        return OperatingSystem.IsWindows()
            ? $"Local\\Scena.WatchHistory.{prefix}"
            : $"Scena.WatchHistory.{prefix}";
    }

    private bool WithHistoryMutex(Func<bool> action)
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
                StatusMessage = "Watch history is locked by another Scena window; skipped update to prevent data loss.";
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

    public void Load()
    {
        if (!_kernel.IsAvailable)
        {
            StatusMessage = _kernel.UnavailableReason ?? "Native core unavailable; watch history cannot load.";
            return;
        }

        if (IsCorruptRecovery && IsUnchangedCorruptFile())
        {
            return;
        }

        _ = WithHistoryMutex(() =>
        {
            if (IsCorruptRecovery && IsUnchangedCorruptFile())
            {
                return true;
            }
            LoadLocked();
            return true;
        });
    }

    private (DateTime LastWriteUtc, long Length)? TryGetHistoryFileStamp()
    {
        try
        {
            var info = new FileInfo(_prefs.WatchHistoryPath);
            if (!info.Exists)
            {
                return null;
            }
            return (info.LastWriteTimeUtc, info.Length);
        }
        catch
        {
            return null;
        }
    }

    private bool IsUnchangedCorruptFile()
    {
        if (_corruptFileStamp is null)
        {
            return false;
        }
        var current = TryGetHistoryFileStamp();
        return current is not null && current.Value == _corruptFileStamp.Value;
    }

    private void LoadLocked()
    {
        var result = _kernel.LoadWatchHistory(_prefs.WatchHistoryPath);
        Document = result.Document;
        if (result.Corrupt)
        {
            IsCorruptRecovery = true;
            _corruptFileStamp = TryGetHistoryFileStamp();
            StatusMessage = result.BackupSucceeded == true && !string.IsNullOrWhiteSpace(result.BackupPath)
                ? $"Recovered from corrupt watch history. Backup saved to {result.BackupPath}. Recording paused."
                : $"Watch history could not be parsed: {result.Error}. Recording paused.";
        }
        else
        {
            IsCorruptRecovery = false;
            _corruptFileStamp = null;
            StatusMessage = null;
        }
    }

    public bool RecordWebChannelVisit(
        ChannelInfo channel,
        ParsedWatchItem item,
        string? incomingArtworkUrl,
        string? incomingProvenance,
        string? navigationKey = null)
    {
        if (!_kernel.IsAvailable || Document.IsHistoryPaused || IsCorruptRecovery)
        {
            return false;
        }

        return WithHistoryMutex(() =>
        {
            if (Document.IsHistoryPaused || IsCorruptRecovery)
            {
                return false;
            }

            // Reload latest on-disk state so concurrent instances never clobber each other's entries.
            LoadLocked();
            if (Document.IsHistoryPaused || IsCorruptRecovery)
            {
                return false;
            }

            string navDedupeKey = string.IsNullOrWhiteSpace(navigationKey)
                ? $"{channel.PluginId}|{item.CanonicalURL}"
                : $"{channel.PluginId}|{item.CanonicalURL}|{navigationKey}";
            bool shouldBumpPlayCount = navigationKey is null || !_countedNavKeys.Contains(navDedupeKey);

            var canonical = _kernel.CanonicalEntryId("channel", pluginId: channel.PluginId, contentId: item.ContentID);
            var existing = Document.Entries.FirstOrDefault(e => e.Id == canonical.EntryId);

            string? artwork = incomingArtworkUrl ?? item.ArtworkURL;
            string? prov = incomingProvenance ?? item.ArtworkStrategy;
            string aspect = channel.CoverAspect;

            if (existing is not null)
            {
                int existingRank = _kernel.ProvenanceRank(existing.CoverProvenance, existing.ArtworkPathOrURL, isIncoming: false);
                int incomingRank = _kernel.ProvenanceRank(prov, artwork, isIncoming: true);
                existing.Title = item.Title;
                existing.Subtitle = item.Subtitle ?? channel.Name;
                existing.ResumeTarget = item.CanonicalURL;
                if (string.IsNullOrWhiteSpace(existing.ArtworkPathOrURL) || existingRank == 0 || incomingRank >= existingRank)
                {
                    var merged = _kernel.MergeCover(
                        existing.ArtworkPathOrURL,
                        existing.CoverProvenance,
                        existing.CoverAspect,
                        artwork,
                        prov,
                        aspect);
                    existing.ArtworkPathOrURL = merged.ArtworkPathOrUrl;
                    existing.CoverProvenance = merged.CoverProvenance;
                    existing.CoverAspect = merged.CoverAspect ?? aspect;
                }
                existing.LastWatchedAt = DateTimeOffset.UtcNow.ToString("O");
                if (shouldBumpPlayCount)
                {
                    existing.PlayCount++;
                }
            }
            else
            {
                Document.Entries.Insert(0, new WatchHistoryEntry
                {
                    Id = canonical.EntryId,
                    SourcePluginID = channel.PluginId,
                    SourceKind = "webChannel",
                    Title = item.Title,
                    Subtitle = item.Subtitle ?? channel.Name,
                    ResumeTarget = item.CanonicalURL,
                    ArtworkPathOrURL = artwork,
                    CoverAspect = aspect,
                    CoverProvenance = prov,
                    LastWatchedAt = DateTimeOffset.UtcNow.ToString("O"),
                    PlayCount = 1,
                });
            }

            Document.Entries = Document.Entries
                .OrderByDescending(e => e.LastWatchedAt, StringComparer.Ordinal)
                .Take(200)
                .ToList();
            bool saved;
            try
            {
                saved = _kernel.SaveWatchHistory(_prefs.WatchHistoryPath, Document);
            }
            catch
            {
                saved = false;
            }
            if (saved && navigationKey is not null)
            {
                _countedNavKeys.Add(navDedupeKey);
            }
            return saved;
        });
    }

    public static double? ResolveResumePosition(double? positionSeconds, bool isCompleted) =>
        isCompleted ? 0 : positionSeconds;

    public bool RecordLocalMediaVisit(
        string filePathOrUrl,
        string title,
        string? subtitle,
        string? artworkUrl = null,
        double? positionSeconds = null,
        double? durationSeconds = null,
        string? navigationKey = null,
        bool isCompletedOverride = false)
    {
        if (!_kernel.IsAvailable || string.IsNullOrWhiteSpace(filePathOrUrl) || Document.IsHistoryPaused || IsCorruptRecovery)
        {
            return false;
        }

        string trimmed = filePathOrUrl.Trim();
        bool isStreamUrl = Uri.TryCreate(trimmed, UriKind.Absolute, out var streamUri)
            && (string.Equals(streamUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
                || string.Equals(streamUri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase));

        if (isStreamUrl)
        {
            return RecordStreamVisit(streamUri!.AbsoluteUri, title, subtitle, artworkUrl, positionSeconds, durationSeconds, navigationKey, isCompletedOverride);
        }

        string fullPath;
        try
        {
            fullPath = Path.GetFullPath(trimmed);
        }
        catch
        {
            return false;
        }

        if (IsPathHiddenCombined(fullPath))
        {
            return false;
        }

        return WithHistoryMutex(() =>
        {
            if (Document.IsHistoryPaused || IsCorruptRecovery)
            {
                return false;
            }

            LoadLocked();
            if (Document.IsHistoryPaused || IsCorruptRecovery || IsPathHiddenCombined(fullPath))
            {
                return false;
            }

            var canonical = _kernel.CanonicalEntryId("local", path: fullPath);
            string resumeTarget = canonical.CanonicalPath ?? fullPath;
            string navDedupeKey = string.IsNullOrWhiteSpace(navigationKey)
                ? $"local|{resumeTarget}"
                : $"local|{resumeTarget}|{navigationKey}";
            bool shouldBumpPlayCount = navigationKey is null || !_countedNavKeys.Contains(navDedupeKey);
            bool isCompleted = isCompletedOverride || (durationSeconds is > 0 && positionSeconds is > 0
                && positionSeconds.Value >= durationSeconds.Value * 0.95);

            var existing = Document.Entries.FirstOrDefault(e => e.Id == canonical.EntryId);
            if (existing is not null)
            {
                existing.Title = string.IsNullOrWhiteSpace(title) ? existing.Title : title;
                if (!string.IsNullOrWhiteSpace(subtitle))
                {
                    existing.Subtitle = subtitle;
                }
                existing.ResumeTarget = resumeTarget;
                if (positionSeconds.HasValue && double.IsFinite(positionSeconds.Value))
                {
                    existing.PositionSeconds = Math.Max(0, positionSeconds.Value);
                }
                if (durationSeconds is > 0 && double.IsFinite(durationSeconds.Value))
                {
                    existing.DurationSeconds = durationSeconds.Value;
                }
                existing.IsCompleted = isCompleted;
                if (!string.IsNullOrWhiteSpace(artworkUrl))
                {
                    var merged = _kernel.MergeCover(
                        existing.ArtworkPathOrURL,
                        existing.CoverProvenance,
                        existing.CoverAspect,
                        artworkUrl,
                        "official_poster",
                        "poster");
                    existing.ArtworkPathOrURL = merged.ArtworkPathOrUrl;
                    existing.CoverProvenance = merged.CoverProvenance;
                    existing.CoverAspect = merged.CoverAspect ?? "poster";
                }
                existing.LastWatchedAt = DateTimeOffset.UtcNow.ToString("O");
                if (shouldBumpPlayCount)
                {
                    existing.PlayCount++;
                }
            }
            else
            {
                string ext = Path.GetExtension(fullPath);
                bool isAudio = LocalLibraryService.SupportedAudioExtensions.Contains(ext, StringComparer.OrdinalIgnoreCase);
                Document.Entries.Insert(0, new WatchHistoryEntry
                {
                    Id = canonical.EntryId,
                    SourcePluginID = "com.scenaplayer.plugin.library",
                    SourceKind = "localFile",
                    Title = string.IsNullOrWhiteSpace(title) ? Path.GetFileNameWithoutExtension(fullPath) : title,
                    Subtitle = subtitle ?? (isAudio ? "Local Audio" : "Local Video"),
                    ResumeTarget = resumeTarget,
                    ArtworkPathOrURL = artworkUrl,
                    CoverAspect = isAudio ? "square" : "poster",
                    CoverProvenance = string.IsNullOrWhiteSpace(artworkUrl) ? null : "official_poster",
                    PositionSeconds = positionSeconds is > 0 && double.IsFinite(positionSeconds.Value) ? positionSeconds.Value : 0,
                    DurationSeconds = durationSeconds is > 0 && double.IsFinite(durationSeconds.Value) ? durationSeconds.Value : null,
                    IsCompleted = isCompleted,
                    LastWatchedAt = DateTimeOffset.UtcNow.ToString("O"),
                    PlayCount = 1,
                });
            }

            return SaveTrimmedLocked(shouldBumpPlayCount ? navDedupeKey : null);
        });
    }

    public bool RecordStreamVisit(
        string streamUrl,
        string title,
        string? subtitle,
        string? artworkUrl = null,
        double? positionSeconds = null,
        double? durationSeconds = null,
        string? navigationKey = null,
        bool isCompletedOverride = false)
    {
        if (!_kernel.IsAvailable || string.IsNullOrWhiteSpace(streamUrl) || Document.IsHistoryPaused || IsCorruptRecovery)
        {
            return false;
        }
        if (!Uri.TryCreate(streamUrl.Trim(), UriKind.Absolute, out var uri)
            || !(string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
                 || string.Equals(uri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)))
        {
            return false;
        }

        return WithHistoryMutex(() =>
        {
            if (Document.IsHistoryPaused || IsCorruptRecovery)
            {
                return false;
            }
            LoadLocked();
            if (Document.IsHistoryPaused || IsCorruptRecovery)
            {
                return false;
            }

            var canonical = _kernel.CanonicalEntryId("url", url: uri.AbsoluteUri);
            string navDedupeKey = string.IsNullOrWhiteSpace(navigationKey)
                ? $"url|{uri.AbsoluteUri}"
                : $"url|{uri.AbsoluteUri}|{navigationKey}";
            bool shouldBumpPlayCount = navigationKey is null || !_countedNavKeys.Contains(navDedupeKey);
            bool isCompleted = isCompletedOverride || (durationSeconds is > 0 && positionSeconds is > 0
                && positionSeconds.Value >= durationSeconds.Value * 0.95);

            var existing = Document.Entries.FirstOrDefault(e => e.Id == canonical.EntryId);
            if (existing is not null)
            {
                existing.Title = string.IsNullOrWhiteSpace(title) ? existing.Title : title;
                if (!string.IsNullOrWhiteSpace(subtitle))
                {
                    existing.Subtitle = subtitle;
                }
                existing.ResumeTarget = uri.AbsoluteUri;
                if (positionSeconds.HasValue && double.IsFinite(positionSeconds.Value))
                {
                    existing.PositionSeconds = Math.Max(0, positionSeconds.Value);
                }
                if (durationSeconds is > 0 && double.IsFinite(durationSeconds.Value))
                {
                    existing.DurationSeconds = durationSeconds.Value;
                }
                existing.IsCompleted = isCompleted;
                existing.LastWatchedAt = DateTimeOffset.UtcNow.ToString("O");
                if (shouldBumpPlayCount)
                {
                    existing.PlayCount++;
                }
            }
            else
            {
                Document.Entries.Insert(0, new WatchHistoryEntry
                {
                    Id = canonical.EntryId,
                    SourcePluginID = "com.scenaplayer.plugin.tubewall",
                    SourceKind = "stream",
                    Title = string.IsNullOrWhiteSpace(title) ? uri.Host : title,
                    Subtitle = subtitle ?? uri.Host,
                    ResumeTarget = uri.AbsoluteUri,
                    ArtworkPathOrURL = artworkUrl,
                    CoverAspect = "landscape",
                    PositionSeconds = positionSeconds is > 0 && double.IsFinite(positionSeconds.Value) ? positionSeconds.Value : 0,
                    DurationSeconds = durationSeconds is > 0 && double.IsFinite(durationSeconds.Value) ? durationSeconds.Value : null,
                    IsCompleted = isCompleted,
                    LastWatchedAt = DateTimeOffset.UtcNow.ToString("O"),
                    PlayCount = 1,
                });
            }

            return SaveTrimmedLocked(shouldBumpPlayCount ? navDedupeKey : null);
        });
    }

    public bool RecordPodcastVisit(
        PodcastEpisode episode,
        string showTitle,
        double? positionSeconds = null,
        double? durationSeconds = null,
        string? navigationKey = null,
        bool isCompletedOverride = false)
    {
        if (!_kernel.IsAvailable || Document.IsHistoryPaused || IsCorruptRecovery)
        {
            return false;
        }

        string rawContentId = !string.IsNullOrWhiteSpace(episode.Id)
            ? episode.Id
            : (!string.IsNullOrWhiteSpace(episode.Guid) ? episode.Guid : episode.AudioUrl);
        if (string.IsNullOrWhiteSpace(rawContentId))
        {
            return false;
        }

        return WithHistoryMutex(() =>
        {
            if (Document.IsHistoryPaused || IsCorruptRecovery)
            {
                return false;
            }

            LoadLocked();
            if (Document.IsHistoryPaused || IsCorruptRecovery)
            {
                return false;
            }

            const string podcastPluginId = "com.scenaplayer.plugin.podcasts";
            var canonical = _kernel.CanonicalEntryId("channel", pluginId: podcastPluginId, contentId: rawContentId);
            string navDedupeKey = string.IsNullOrWhiteSpace(navigationKey)
                ? $"{podcastPluginId}|{rawContentId}"
                : $"{podcastPluginId}|{rawContentId}|{navigationKey}";
            bool shouldBumpPlayCount = navigationKey is null || !_countedNavKeys.Contains(navDedupeKey);
            bool isCompleted = isCompletedOverride || (durationSeconds is > 0 && positionSeconds is > 0
                && positionSeconds.Value >= durationSeconds.Value * 0.95);

            string? httpsArtwork = !string.IsNullOrWhiteSpace(episode.ArtworkUrl)
                && Uri.TryCreate(episode.ArtworkUrl, UriKind.Absolute, out var artUri)
                && string.Equals(artUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
                ? artUri.AbsoluteUri
                : null;

            var existing = Document.Entries.FirstOrDefault(e => e.Id == canonical.EntryId);
            if (existing is not null)
            {
                existing.Title = string.IsNullOrWhiteSpace(episode.Title) ? existing.Title : episode.Title;
                existing.Subtitle = string.IsNullOrWhiteSpace(showTitle) ? "Podcast" : showTitle;
                existing.ResumeTarget = episode.AudioUrl;
                if (positionSeconds.HasValue && double.IsFinite(positionSeconds.Value))
                {
                    existing.PositionSeconds = Math.Max(0, positionSeconds.Value);
                }
                if (durationSeconds is > 0 && double.IsFinite(durationSeconds.Value))
                {
                    existing.DurationSeconds = durationSeconds.Value;
                }
                existing.IsCompleted = isCompleted;
                if (httpsArtwork is not null)
                {
                    var merged = _kernel.MergeCover(
                        existing.ArtworkPathOrURL,
                        existing.CoverProvenance,
                        existing.CoverAspect,
                        httpsArtwork,
                        "rss_artwork",
                        "square");
                    existing.ArtworkPathOrURL = merged.ArtworkPathOrUrl;
                    existing.CoverProvenance = merged.CoverProvenance;
                    existing.CoverAspect = merged.CoverAspect ?? "square";
                }
                existing.LastWatchedAt = DateTimeOffset.UtcNow.ToString("O");
                if (shouldBumpPlayCount)
                {
                    existing.PlayCount++;
                }
            }
            else
            {
                Document.Entries.Insert(0, new WatchHistoryEntry
                {
                    Id = canonical.EntryId,
                    SourcePluginID = podcastPluginId,
                    SourceKind = "podcast",
                    Title = episode.Title,
                    Subtitle = string.IsNullOrWhiteSpace(showTitle) ? "Podcast" : showTitle,
                    ResumeTarget = episode.AudioUrl,
                    ArtworkPathOrURL = httpsArtwork,
                    CoverAspect = "square",
                    CoverProvenance = httpsArtwork is not null ? "rss_artwork" : null,
                    PositionSeconds = positionSeconds is > 0 && double.IsFinite(positionSeconds.Value) ? positionSeconds.Value : 0,
                    DurationSeconds = durationSeconds is > 0 && double.IsFinite(durationSeconds.Value) ? durationSeconds.Value : episode.Duration,
                    IsCompleted = isCompleted,
                    LastWatchedAt = DateTimeOffset.UtcNow.ToString("O"),
                    PlayCount = 1,
                });
            }

            return SaveTrimmedLocked(shouldBumpPlayCount ? navDedupeKey : null);
        });
    }

    private bool IsPathHiddenCombined(string fullPath)
    {
        var combined = _prefs.Current.HiddenFolders
            .Concat(Document.HiddenFolderPaths)
            .Where(p => !string.IsNullOrWhiteSpace(p))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .ToList();
        return combined.Count > 0 && _kernel.IsPathHidden(fullPath, combined).Hidden;
    }

    private bool SaveTrimmedLocked(string? navDedupeKeyToMark)
    {
        Document.Entries = Document.Entries
            .OrderByDescending(e => e.LastWatchedAt, StringComparer.Ordinal)
            .Take(200)
            .ToList();
        bool saved;
        try
        {
            saved = _kernel.SaveWatchHistory(_prefs.WatchHistoryPath, Document);
        }
        catch
        {
            saved = false;
        }
        if (saved && navDedupeKeyToMark is not null)
        {
            _countedNavKeys.Add(navDedupeKeyToMark);
        }
        return saved;
    }

    public bool RemoveEntry(string entryId)
    {
        if (!_kernel.IsAvailable)
        {
            Document.Entries.RemoveAll(e => e.Id == entryId);
            return false;
        }

        return WithHistoryMutex(() =>
        {
            LoadLocked();
            Document.Entries.RemoveAll(e => e.Id == entryId);
            // Always persist explicit user removals even while history recording is paused.
            try
            {
                return _kernel.SaveWatchHistory(_prefs.WatchHistoryPath, Document);
            }
            catch (Exception ex)
            {
                StatusMessage = $"Failed to save watch history removal: {ex.Message}";
                return false;
            }
        });
    }

    public bool SetLocalMediaCompleted(string filePath, bool isCompleted, string? title = null, string? artworkUrl = null, double? durationSeconds = null)
    {
        if (!_kernel.IsAvailable || string.IsNullOrWhiteSpace(filePath))
        {
            return false;
        }

        string fullPath;
        try
        {
            fullPath = Path.GetFullPath(filePath.Trim());
        }
        catch
        {
            return false;
        }

        return WithHistoryMutex(() =>
        {
            LoadLocked();
            var canonical = _kernel.CanonicalEntryId("local", path: fullPath);
            string resumeTarget = canonical.CanonicalPath ?? fullPath;
            var existing = Document.Entries.FirstOrDefault(e => e.Id == canonical.EntryId);
            if (existing is not null)
            {
                existing.IsCompleted = isCompleted;
                if (isCompleted && existing.DurationSeconds is > 0)
                {
                    existing.PositionSeconds = existing.DurationSeconds;
                }
                else if (!isCompleted)
                {
                    existing.PositionSeconds = 0;
                }
                existing.LastWatchedAt = DateTimeOffset.UtcNow.ToString("O");
            }
            else if (isCompleted)
            {
                Document.Entries.Insert(0, new WatchHistoryEntry
                {
                    Id = canonical.EntryId,
                    SourcePluginID = "com.scenaplayer.plugin.library",
                    SourceKind = "localFile",
                    Title = string.IsNullOrWhiteSpace(title) ? Path.GetFileNameWithoutExtension(fullPath) : title!,
                    Subtitle = LocalizedStrings.Get("history_localSource", "Local"),
                    ResumeTarget = resumeTarget,
                    ArtworkPathOrURL = artworkUrl,
                    CoverAspect = "poster",
                    PositionSeconds = durationSeconds is > 0 ? durationSeconds : 0,
                    DurationSeconds = durationSeconds,
                    IsCompleted = true,
                    LastWatchedAt = DateTimeOffset.UtcNow.ToString("O"),
                    PlayCount = 1,
                });
            }
            return SaveTrimmedLocked(navDedupeKeyToMark: null);
        });
    }

    public bool ClearHistory()
    {
        if (!_kernel.IsAvailable)
        {
            return false;
        }

        return WithHistoryMutex(() =>
        {
            if (!IsCorruptRecovery)
            {
                LoadLocked();
            }
            Document.Entries.Clear();
            _countedNavKeys.Clear();
            if (IsCorruptRecovery)
            {
                Document.IsHistoryPaused = false;
                IsCorruptRecovery = false;
                _corruptFileStamp = null;
            }
            try
            {
                bool saved = _kernel.SaveWatchHistory(_prefs.WatchHistoryPath, Document);
                if (saved)
                {
                    StatusMessage = null;
                }
                return saved;
            }
            catch (Exception ex)
            {
                StatusMessage = $"Failed to clear watch history: {ex.Message}";
                return false;
            }
        });
    }

    public bool SetPaused(bool paused)
    {
        if (!_kernel.IsAvailable)
        {
            return false;
        }

        return WithHistoryMutex(() =>
        {
            LoadLocked();
            if (IsCorruptRecovery)
            {
                return false;
            }
            bool previousPaused = Document.IsHistoryPaused;
            Document.IsHistoryPaused = paused;
            try
            {
                bool saved = _kernel.SaveWatchHistory(_prefs.WatchHistoryPath, Document);
                if (!saved)
                {
                    Document.IsHistoryPaused = previousPaused;
                }
                return saved;
            }
            catch (Exception ex)
            {
                Document.IsHistoryPaused = previousPaused;
                StatusMessage = $"Failed to update watch history pause state: {ex.Message}";
                return false;
            }
        });
    }

    public bool AddHiddenFolder(string folderPath)
    {
        if (string.IsNullOrWhiteSpace(folderPath))
        {
            return false;
        }
        string normalized;
        try
        {
            normalized = Path.GetFullPath(folderPath.Trim());
        }
        catch
        {
            return false;
        }

        bool prefOk = _prefs.Update(p =>
        {
            if (!p.HiddenFolders.Contains(normalized, StringComparer.OrdinalIgnoreCase))
            {
                p.HiddenFolders.Add(normalized);
            }
        });
        if (!prefOk)
        {
            StatusMessage = "Failed to save hidden folder in preferences.";
            return false;
        }

        if (!_kernel.IsAvailable)
        {
            return true;
        }

        return WithHistoryMutex(() =>
        {
            LoadLocked();
            if (!Document.HiddenFolderPaths.Contains(normalized, StringComparer.OrdinalIgnoreCase))
            {
                Document.HiddenFolderPaths.Add(normalized);
            }
            try
            {
                return _kernel.SaveWatchHistory(_prefs.WatchHistoryPath, Document);
            }
            catch (Exception ex)
            {
                StatusMessage = $"Failed to persist hidden folder in watch history: {ex.Message}";
                return false;
            }
        });
    }

    public bool RemoveHiddenFolder(string folderPath)
    {
        if (string.IsNullOrWhiteSpace(folderPath))
        {
            return false;
        }

        bool prefOk = _prefs.Update(p =>
            p.HiddenFolders.RemoveAll(f => string.Equals(f, folderPath, StringComparison.OrdinalIgnoreCase)));
        if (!prefOk)
        {
            StatusMessage = "Failed to update hidden folders in preferences.";
            return false;
        }

        if (!_kernel.IsAvailable)
        {
            return true;
        }

        return WithHistoryMutex(() =>
        {
            LoadLocked();
            Document.HiddenFolderPaths.RemoveAll(f => string.Equals(f, folderPath, StringComparison.OrdinalIgnoreCase));
            try
            {
                return _kernel.SaveWatchHistory(_prefs.WatchHistoryPath, Document);
            }
            catch (Exception ex)
            {
                StatusMessage = $"Failed to update hidden folders in watch history: {ex.Message}";
                return false;
            }
        });
    }
}

public sealed class LocalLibraryService
{
    public const int MaxRecursionDepth = 64;

    public static readonly string[] SupportedVideoExtensions =
    [
        ".mp4", ".mkv", ".mov", ".m4v", ".avi", ".webm", ".ts", ".m2ts",
    ];

    public static readonly string[] SupportedAudioExtensions =
    [
        ".mp3", ".m4a", ".flac", ".wav", ".aiff", ".m4b", ".aac", ".ogg", ".opus",
    ];

    public static readonly string[] AllSupportedMediaExtensions =
    [
        .. SupportedVideoExtensions,
        .. SupportedAudioExtensions,
    ];

    private static readonly HashSet<string> SupportedExtensions = new(AllSupportedMediaExtensions, StringComparer.OrdinalIgnoreCase);

    private static readonly string[] PosterCandidates = ["poster.jpg", "poster.png", "folder.jpg", "cover.jpg", "cover.png"];

    private readonly CoreKernelService _kernel;
    private readonly AppPreferencesStore _prefs;

    public LocalLibraryService(CoreKernelService kernel, AppPreferencesStore prefs)
    {
        _kernel = kernel;
        _prefs = prefs;
    }

    public static IEnumerable<string> EnumerateMediaFilesCycleSafe(string rootFolder, int maxDepth = MaxRecursionDepth)
    {
        if (string.IsNullOrWhiteSpace(rootFolder) || !Directory.Exists(rootFolder))
        {
            yield break;
        }

        string normalizedRoot;
        try
        {
            normalizedRoot = Path.GetFullPath(rootFolder);
        }
        catch
        {
            yield break;
        }

        var enumOptions = new EnumerationOptions
        {
            RecurseSubdirectories = false,
            IgnoreInaccessible = true,
            AttributesToSkip = FileAttributes.Hidden | FileAttributes.System,
        };

        var visitedDirs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var stack = new Stack<(string Dir, int Depth)>();
        visitedDirs.Add(normalizedRoot);
        stack.Push((normalizedRoot, 0));

        while (stack.Count > 0)
        {
            var (currentDir, depth) = stack.Pop();
            IEnumerator<string>? fileEnum = null;
            try
            {
                try
                {
                    fileEnum = Directory.EnumerateFiles(currentDir, "*", enumOptions).GetEnumerator();
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or DirectoryNotFoundException or ArgumentException)
                {
                    fileEnum = null;
                }

                while (fileEnum is not null)
                {
                    string file;
                    try
                    {
                        if (!fileEnum.MoveNext())
                        {
                            break;
                        }
                        file = fileEnum.Current;
                    }
                    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or DirectoryNotFoundException or ArgumentException)
                    {
                        break;
                    }

                    string ext;
                    try
                    {
                        ext = Path.GetExtension(file);
                    }
                    catch
                    {
                        continue;
                    }
                    if (SupportedExtensions.Contains(ext))
                    {
                        yield return file;
                    }
                }
            }
            finally
            {
                fileEnum?.Dispose();
            }

            if (depth >= maxDepth)
            {
                continue;
            }

            IEnumerator<string>? dirEnum = null;
            try
            {
                try
                {
                    dirEnum = Directory.EnumerateDirectories(currentDir, "*", enumOptions).GetEnumerator();
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or DirectoryNotFoundException or ArgumentException)
                {
                    dirEnum = null;
                }

                while (dirEnum is not null)
                {
                    string subDir;
                    try
                    {
                        if (!dirEnum.MoveNext())
                        {
                            break;
                        }
                        subDir = dirEnum.Current;
                    }
                    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or DirectoryNotFoundException or ArgumentException)
                    {
                        break;
                    }

                    try
                    {
                        var dirInfo = new DirectoryInfo(subDir);
                        if ((dirInfo.Attributes & FileAttributes.ReparsePoint) != 0)
                        {
                            continue;
                        }
                        string normalizedSub = Path.GetFullPath(subDir);
                        if (visitedDirs.Add(normalizedSub))
                        {
                            stack.Push((normalizedSub, depth + 1));
                        }
                    }
                    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or DirectoryNotFoundException or ArgumentException)
                    {
                        continue;
                    }
                }
            }
            finally
            {
                dirEnum?.Dispose();
            }
        }
    }

    public static string BuildPinSubjectKey(string filePath)
    {
        try
        {
            return $"file:{Path.GetFullPath(filePath).ToLowerInvariant()}";
        }
        catch
        {
            return $"file:{filePath.Trim().ToLowerInvariant()}";
        }
    }

    public static LocalMediaItem? ResolveSelectionByFilePath(IReadOnlyList<LocalMediaItem> items, string? previousFilePath)
    {
        if (items.Count == 0)
        {
            return null;
        }
        if (!string.IsNullOrWhiteSpace(previousFilePath))
        {
            for (int i = 0; i < items.Count; i++)
            {
                if (string.Equals(items[i].FilePath, previousFilePath, StringComparison.OrdinalIgnoreCase))
                {
                    return items[i];
                }
            }
        }
        return items[0];
    }

    public List<LocalMediaItem> ScanFolders(IReadOnlyList<string>? extraHiddenFolders = null) =>
        ScanFolderList(_prefs.Current.LibraryFolders.ToList(), extraHiddenFolders);

    public List<LocalMediaItem> ScanDirectory(string directory, IReadOnlyList<string>? extraHiddenFolders = null) =>
        string.IsNullOrWhiteSpace(directory) ? [] : ScanFolderList([directory], extraHiddenFolders);

    private List<LocalMediaItem> ScanFolderList(IReadOnlyList<string> folders, IReadOnlyList<string>? extraHiddenFolders = null)
    {
        var items = new List<LocalMediaItem>();
        if (!_kernel.IsAvailable)
        {
            return items;
        }

        var combinedHiddenFolders = _prefs.Current.HiddenFolders
            .Concat(extraHiddenFolders ?? [])
            .Where(p => !string.IsNullOrWhiteSpace(p))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .ToList();

        bool hasImdbDb = File.Exists(_prefs.ImdbDatabasePath);
        string? ratingsCacheHandle = null;
        if (File.Exists(_prefs.RatingsCachePath))
        {
            try
            {
                var opened = _kernel.OpenRatingsCache(_prefs.RatingsCachePath);
                if (!string.IsNullOrWhiteSpace(opened.HandleId))
                {
                    ratingsCacheHandle = opened.HandleId;
                }
            }
            catch
            {
                ratingsCacheHandle = null;
            }
        }

        try
        {
            var seenPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            foreach (string folder in folders)
            {
                if (!Directory.Exists(folder))
                {
                    continue;
                }

                foreach (string file in EnumerateMediaFilesCycleSafe(folder, MaxRecursionDepth))
                {
                    string normalizedFile;
                    try
                    {
                        normalizedFile = Path.GetFullPath(file);
                    }
                    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
                    {
                        continue;
                    }

                    if (!seenPaths.Add(normalizedFile))
                    {
                        continue;
                    }

                    if (combinedHiddenFolders.Count > 0
                        && _kernel.IsPathHidden(normalizedFile, combinedHiddenFolders).Hidden)
                    {
                        continue;
                    }

                    var parsed = _kernel.ParseMediaFilename(normalizedFile);
                    string? dir = Path.GetDirectoryName(normalizedFile);
                    string stem = Path.GetFileNameWithoutExtension(normalizedFile);
                    string? nfoPath = FindSidecarNfo(dir, stem);
                    NFOMetadata? nfo = null;
                    if (nfoPath is not null)
                    {
                        try
                        {
                            nfo = _kernel.ParseNFO(File.ReadAllText(nfoPath));
                        }
                        catch
                        {
                            nfo = null;
                        }
                    }

                    string? showDir = null;
                    string? showTitle = null;
                    if (parsed.Kind == "episode")
                    {
                        showDir = LibraryGroupingHelper.ResolveShowDirectory(normalizedFile);
                        string? tvShowNfoTitle = null;
                        if (!string.IsNullOrEmpty(showDir))
                        {
                            string tvShowNfoPath = Path.Combine(showDir, "tvshow.nfo");
                            if (File.Exists(tvShowNfoPath))
                            {
                                try
                                {
                                    tvShowNfoTitle = _kernel.ParseNFO(File.ReadAllText(tvShowNfoPath)).Title?.Trim();
                                }
                                catch
                                {
                                    tvShowNfoTitle = null;
                                }
                            }
                        }
                        string? nfoShowTitle = string.Equals(nfo?.RootKind, "tvshow", StringComparison.OrdinalIgnoreCase)
                            ? nfo?.Title?.Trim()
                            : null;
                        showTitle = !string.IsNullOrWhiteSpace(tvShowNfoTitle)
                            ? tvShowNfoTitle
                            : (!string.IsNullOrWhiteSpace(nfoShowTitle)
                                ? nfoShowTitle
                                : (!string.IsNullOrWhiteSpace(parsed.Title)
                                    ? parsed.Title.Trim()
                                    : Path.GetFileName(showDir ?? dir ?? string.Empty)));
                    }

                    UserPinRecord? pin = null;
                    if (ratingsCacheHandle is not null)
                    {
                        try
                        {
                            pin = _kernel.GetPin(ratingsCacheHandle, BuildPinSubjectKey(normalizedFile));
                        }
                        catch
                        {
                            pin = null;
                        }
                    }

                    string? effectiveImdbId = !string.IsNullOrWhiteSpace(pin?.ImdbId) ? pin!.ImdbId : nfo?.ImdbID;
                    long? effectiveTmdbId = pin?.TmdbId ?? nfo?.TmdbID;

                    double? imdbRating = null;
                    long? imdbVotes = null;
                    if (hasImdbDb && !string.IsNullOrWhiteSpace(effectiveImdbId))
                    {
                        try
                        {
                            var lookup = _kernel.LookupIMDbRating(_prefs.ImdbDatabasePath, effectiveImdbId);
                            if (lookup.Found && lookup.Record is not null)
                            {
                                imdbRating = lookup.Record.Rating;
                                imdbVotes = lookup.Record.Votes;
                            }
                        }
                        catch
                        {
                            // Leave rating null if DB read fails.
                        }
                    }

                    var info = new FileInfo(normalizedFile);
                    string? epTitle = parsed.EpisodeTitle;
                    if (parsed.Kind == "episode"
                        && string.Equals(nfo?.RootKind, "episodedetails", StringComparison.OrdinalIgnoreCase)
                        && !string.IsNullOrWhiteSpace(nfo?.Title))
                    {
                        epTitle = nfo.Title!.Trim();
                    }
                    items.Add(new LocalMediaItem
                    {
                        FilePath = normalizedFile,
                        FileName = info.Name,
                        DisplayTitle = parsed.Kind == "episode" && !string.IsNullOrWhiteSpace(showTitle)
                            ? showTitle!
                            : (!string.IsNullOrWhiteSpace(nfo?.Title) ? nfo.Title! : parsed.Title),
                        ShowTitle = showTitle,
                        ShowDirectory = showDir,
                        Kind = parsed.Kind,
                        Year = nfo?.Year ?? parsed.Year,
                        Season = nfo?.Season ?? parsed.Season,
                        Episode = nfo?.Episode ?? parsed.Episode,
                        EpisodeTitle = epTitle,
                        Plot = nfo?.Plot,
                        ImdbId = effectiveImdbId,
                        TmdbId = effectiveTmdbId,
                        ImdbRating = imdbRating,
                        ImdbVotes = imdbVotes,
                        PosterPath = FindSidecarPoster(dir, stem),
                        NfoPath = nfoPath,
                        Genres = nfo?.Genres ?? [],
                        SourceTags = parsed.SourceTags,
                        Cast = nfo?.Cast ?? [],
                        FileSizeBytes = info.Exists ? info.Length : 0,
                        ModifiedAt = info.Exists ? info.LastWriteTimeUtc : DateTimeOffset.UtcNow,
                    });
                }
            }
        }
        finally
        {
            if (ratingsCacheHandle is not null)
            {
                try { _kernel.CloseRatingsCache(ratingsCacheHandle); } catch { }
            }
        }

        return items
            .OrderByDescending(i => i.ModifiedAt)
            .ThenBy(i => i.DisplayTitle, StringComparer.OrdinalIgnoreCase)
            .ToList();
    }

    private static string? FindSidecarNfo(string? dir, string stem)
    {
        if (string.IsNullOrEmpty(dir))
        {
            return null;
        }
        string[] candidates =
        [
            Path.Combine(dir, stem + ".nfo"),
            Path.Combine(dir, "movie.nfo"),
            Path.Combine(dir, "tvshow.nfo"),
        ];
        return candidates.FirstOrDefault(File.Exists);
    }

    public static string? FindSidecarPosterForMedia(string? mediaPath)
    {
        if (string.IsNullOrWhiteSpace(mediaPath))
        {
            return null;
        }
        try
        {
            string full = Path.GetFullPath(mediaPath.Trim());
            return FindSidecarPoster(Path.GetDirectoryName(full), Path.GetFileNameWithoutExtension(full));
        }
        catch
        {
            return null;
        }
    }

    private static string? FindSidecarPoster(string? dir, string stem)
    {
        if (string.IsNullOrEmpty(dir))
        {
            return null;
        }
        string stemPoster = Path.Combine(dir, stem + "-poster.jpg");
        if (File.Exists(stemPoster))
        {
            return stemPoster;
        }
        foreach (string name in PosterCandidates)
        {
            string candidate = Path.Combine(dir, name);
            if (File.Exists(candidate))
            {
                return candidate;
            }
        }
        return null;
    }
}

public sealed class RatingsService : IDisposable
{
    private static readonly HttpClient SharedHttp = new()
    {
        Timeout = TimeSpan.FromSeconds(45),
    };

    private readonly CoreKernelService _kernel;
    private readonly AppPreferencesStore _prefs;
    private readonly ISecretStore _secrets;
    private readonly TMDbClient _tmdb;
    private readonly DoubanPoliteClient _douban;

    public ISecretStore Secrets => _secrets;
    public TMDbClient Tmdb => _tmdb;
    public DoubanPoliteClient Douban => _douban;

    public RatingsService(CoreKernelService kernel, AppPreferencesStore prefs, ISecretStore? secretStore = null, HttpClient? httpClient = null)
    {
        _kernel = kernel;
        _prefs = prefs;
        _secrets = secretStore ?? new LocalSecretStore(prefs.SupportDirectory);
        var http = httpClient ?? SharedHttp;
        _tmdb = new TMDbClient(
            _secrets,
            http,
            cacheGet: key => WithCache(h => _kernel.GetTmdbCache(h, key), out _),
            cachePut: (key, json, fetched, expires) => WithCache(h => _kernel.PutTmdbCache(h, key, json, fetched, expires), out _));
        _douban = new DoubanPoliteClient(
            http,
            _secrets,
            getCache: key => WithCache(h => _kernel.GetDoubanCache(h, key), out _),
            putCache: rec => WithCache(h => _kernel.PutDoubanCache(h, rec), out _));
    }

    public bool HasTmdbKey => _secrets.Has(LocalSecretStore.TmdbApiKeyAccount);
    public bool SaveTmdbKey(string key) => _secrets.Set(LocalSecretStore.TmdbApiKeyAccount, key);
    public bool ClearTmdbKey() => _secrets.Delete(LocalSecretStore.TmdbApiKeyAccount);

    public bool HasDoubanToken => _secrets.Has(LocalSecretStore.DoubanTokenAccount);
    public bool SaveDoubanToken(string token) => _secrets.Set(LocalSecretStore.DoubanTokenAccount, token);
    public bool ClearDoubanToken() => _secrets.Delete(LocalSecretStore.DoubanTokenAccount);

    public DateTimeOffset? GetDoubanBreakerUntil() => _douban.GetBreakerUntil();

    public bool ResetDoubanBreaker()
    {
        long pastEpoch = DateTimeOffset.UtcNow.AddSeconds(-60).ToUnixTimeSeconds();
        return WithCache(h => _kernel.PutDoubanCache(h, new RatingsCacheDoubanRecord
        {
            NormKey = DoubanPoliteClient.BreakerCacheKey,
            Source = "breaker",
            Status = "miss",
            FetchedAtEpoch = pastEpoch,
            ExpiresAtEpoch = pastEpoch,
        }), out _);
    }

    public async Task<(bool Ok, long RowCount, string? Error)> DownloadIMDbDatasetAsync(
        IProgress<double>? progress = null,
        CancellationToken ct = default)
    {
        if (!_kernel.IsAvailable)
        {
            return (false, 0, _kernel.UnavailableReason ?? "Native Rust core unavailable.");
        }
        string tempDir = Path.Combine(_prefs.SupportDirectory, "tmp");
        var (ok, gzPath, etag, err) = await IMDbDatasetDownloader.DownloadToTempAsync(SharedHttp, tempDir, progress, ct);
        if (!ok || string.IsNullOrEmpty(gzPath))
        {
            return (false, 0, err ?? "Download failed.");
        }
        try
        {
            string runDate = DateTimeOffset.UtcNow.ToString("yyyy-MM-dd");
            string nowIso = DateTimeOffset.UtcNow.ToString("O");
            long rows = _kernel.ImportIMDbGzip(gzPath, _prefs.ImdbDatabasePath, runDate: runDate, etag: etag, minRows: 50_000);
            try { _kernel.UpdateIMDbLastChecked(_prefs.ImdbDatabasePath, nowIso); } catch { }
            _prefs.Update(p => p.ImdbLastAutoRefreshCheckIso = nowIso);
            return (true, rows, null);
        }
        catch (Exception ex)
        {
            return (false, 0, ex.Message);
        }
        finally
        {
            try { if (File.Exists(gzPath)) File.Delete(gzPath); } catch { }
        }
    }

    public async Task<(bool Refreshed, long RowCount)> MaybeAutoRefreshImdbWeeklyAsync(CancellationToken ct = default)
    {
        if (!_prefs.Current.ImdbAutoRefreshWeekly || !_kernel.IsAvailable)
        {
            return (false, 0);
        }
        var status = GetIMDbStatus();
        if (!status.Exists || !IMDbDatasetDownloader.IsWeeklyRefreshDue(_prefs.Current.ImdbLastAutoRefreshCheckIso, status.Exists))
        {
            return (false, status.RowCount);
        }
        string nowIso = DateTimeOffset.UtcNow.ToString("O");
        try { _kernel.UpdateIMDbLastChecked(_prefs.ImdbDatabasePath, nowIso); } catch { }
        _prefs.Update(p => p.ImdbLastAutoRefreshCheckIso = nowIso);
        var (ok, rows, _) = await DownloadIMDbDatasetAsync(progress: null, ct);
        return (ok, rows);
    }

    public async Task<IReadOnlyList<RatingsSearchCandidate>> SearchMatchesAsync(
        string query,
        string mediaType = "movie",
        int? year = null,
        CancellationToken ct = default)
    {
        var results = new List<RatingsSearchCandidate>();
        var seenImdb = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        if (_tmdb.IsConfigured)
        {
            var tmdbHits = await _tmdb.SearchAsync(query, mediaType, year, _prefs.Current.TmdbLanguage, ct);
            results.AddRange(tmdbHits);
        }

        var imdbHits = await IMDbSuggestionClient.SearchAsync(SharedHttp, query, ct);
        foreach (var hit in imdbHits)
        {
            if (!string.IsNullOrEmpty(hit.ImdbId) && seenImdb.Add(hit.ImdbId!))
            {
                var local = LookupIMDb(hit.ImdbId!);
                results.Add(local.Found && local.Record is not null
                    ? hit with { Rating = local.Record.Rating }
                    : hit);
            }
        }
        return results;
    }

    public async Task<ContextualRatingState> ResolveMediaRatingsAsync(
        string title,
        int? year = null,
        string kind = "movie",
        string? knownImdbId = null,
        long? knownTmdbId = null,
        string? knownDoubanId = null,
        double? pinnedDoubanScore = null,
        long? pinnedDoubanVotes = null,
        string? originalTitle = null,
        string? subjectPinKey = null,
        IReadOnlyList<WebChannelWatchProviderRaw>? domProviders = null,
        CancellationToken ct = default)
    {
        UserPinRecord? pin = !string.IsNullOrWhiteSpace(subjectPinKey) ? GetPin(subjectPinKey!) : null;
        string? imdbId = pin?.ImdbId ?? RatingsUrlHelper.ExtractImdbId(knownImdbId);
        long? tmdbId = pin?.TmdbId ?? knownTmdbId;
        string? doubanId = pin?.DoubanId ?? knownDoubanId;
        double? doubanScore = pin?.DoubanScore ?? pinnedDoubanScore;
        long? doubanVotes = pin?.DoubanVotes ?? pinnedDoubanVotes;

        string normKey = RatingsUrlHelper.NormalizeSubjectKey(title, year, kind);
        var cachedMap = WithCache(h => _kernel.GetIdMap(h, normKey), out _);
        imdbId ??= cachedMap?.ImdbId;
        tmdbId ??= cachedMap?.TmdbId;

        if (_tmdb.IsConfigured)
        {
            if (tmdbId is null && !string.IsNullOrWhiteSpace(title))
            {
                var hits = await _tmdb.SearchAsync(title, kind, year, _prefs.Current.TmdbLanguage, ct);
                tmdbId = hits.FirstOrDefault()?.TmdbId;
            }
            if (tmdbId is > 0 && string.IsNullOrWhiteSpace(imdbId))
            {
                var (extImdb, posterUrl, _) = await _tmdb.FetchExternalInfoAsync(tmdbId.Value, kind, _prefs.Current.TmdbLanguage, ct);
                imdbId = extImdb ?? imdbId;
                long now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                WithCache(h => _kernel.PutIdMap(h, new RatingsCacheIdMapRecord
                {
                    NormKey = normKey,
                    ImdbId = imdbId,
                    TmdbId = tmdbId,
                    Source = "tmdb",
                    Confidence = 0.85,
                    FetchedAtEpoch = now,
                    ExpiresAtEpoch = now + TMDbClient.MetadataTtlSec,
                    PosterUrl = posterUrl,
                }), out _);
            }
        }

        double? imdbRating = null;
        long? imdbVotes = null;
        if (!string.IsNullOrWhiteSpace(imdbId))
        {
            var lookup = LookupIMDb(imdbId!);
            if (lookup.Found && lookup.Record is not null)
            {
                imdbRating = lookup.Record.Rating;
                imdbVotes = lookup.Record.Votes;
            }
        }

        string doubanSearchUrl = RatingsUrlHelper.BuildDoubanSearchUrl(title, originalTitle);
        if (doubanScore is null && _prefs.Current.DoubanLookupEnabled)
        {
            var dRes = await _douban.LookupAsync(
                normKey,
                title,
                originalTitle,
                optInEnabled: true,
                customEndpointUrl: _prefs.Current.DoubanCustomEndpoint,
                ct: ct);
            if (dRes.Status == "hit")
            {
                doubanId ??= dRes.DoubanId;
                doubanScore = dRes.Rating;
                doubanVotes = dRes.Votes;
            }
        }

        var providers = new List<WatchAvailabilityProvider>();
        if (domProviders is { Count: > 0 })
        {
            foreach (var raw in domProviders)
            {
                providers.Add(StreamingProviderMapper.MapRawProvider(raw.Name, raw.Offer, title, raw.Href));
            }
        }
        if (tmdbId is > 0 && _tmdb.IsConfigured)
        {
            var tmdbProviders = await _tmdb.FetchWatchProvidersAsync(tmdbId.Value, kind, title, null, ct);
            providers.AddRange(tmdbProviders);
        }

        return new ContextualRatingState(
            Title: title,
            Year: year,
            ImdbId: imdbId,
            ImdbRating: imdbRating,
            ImdbVotes: imdbVotes,
            DoubanId: doubanId,
            DoubanRating: doubanScore,
            DoubanVotes: doubanVotes,
            DoubanSearchUrl: doubanSearchUrl,
            Providers: StreamingProviderMapper.DeduplicateAndSort(providers));
    }

    public async Task<(string? PosterUrl, double? ImdbRating)> TryEnrichPosterAndRatingAsync(
        string title,
        string? resumeTarget,
        int? year = null,
        CancellationToken ct = default)
    {
        string? imdbId = RatingsUrlHelper.ExtractImdbId(resumeTarget);
        double? rating = null;
        string? posterUrl = null;
        string normKey = RatingsUrlHelper.NormalizeSubjectKey(title, year, "movie");
        var cachedMap = WithCache(h => _kernel.GetIdMap(h, normKey), out _);
        imdbId ??= cachedMap?.ImdbId;
        posterUrl ??= cachedMap?.PosterUrl;

        if (_tmdb.IsConfigured && (string.IsNullOrWhiteSpace(imdbId) || string.IsNullOrWhiteSpace(posterUrl)))
        {
            var hits = await _tmdb.SearchAsync(title, "movie", year, _prefs.Current.TmdbLanguage, ct);
            var first = hits.FirstOrDefault();
            if (first is not null)
            {
                posterUrl ??= first.PosterUrl;
                if (first.TmdbId is > 0)
                {
                    var (extImdb, extPoster, _) = await _tmdb.FetchExternalInfoAsync(first.TmdbId.Value, "movie", _prefs.Current.TmdbLanguage, ct);
                    imdbId ??= extImdb;
                    posterUrl ??= extPoster;
                    long now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                    WithCache(h => _kernel.PutIdMap(h, new RatingsCacheIdMapRecord
                    {
                        NormKey = normKey,
                        ImdbId = imdbId,
                        TmdbId = first.TmdbId,
                        Source = "tmdb",
                        Confidence = 0.8,
                        FetchedAtEpoch = now,
                        ExpiresAtEpoch = now + TMDbClient.MetadataTtlSec,
                        PosterUrl = posterUrl,
                    }), out _);
                }
            }
        }

        if (!string.IsNullOrWhiteSpace(imdbId))
        {
            var lookup = LookupIMDb(imdbId!);
            if (lookup.Found && lookup.Record is not null)
            {
                rating = lookup.Record.Rating;
            }
        }
        return (posterUrl, rating);
    }

    public IMDbStatusResult GetIMDbStatus()
    {
        if (!_kernel.IsAvailable)
        {
            return new IMDbStatusResult { Exists = false, DbPath = _prefs.ImdbDatabasePath };
        }
        try
        {
            return _kernel.GetIMDbStatus(_prefs.ImdbDatabasePath);
        }
        catch
        {
            return new IMDbStatusResult { Exists = false, DbPath = _prefs.ImdbDatabasePath };
        }
    }

    public IMDbLookupResult LookupIMDb(string tconst)
    {
        if (!_kernel.IsAvailable || !File.Exists(_prefs.ImdbDatabasePath))
        {
            return new IMDbLookupResult { Found = false };
        }
        try
        {
            return _kernel.LookupIMDbRating(_prefs.ImdbDatabasePath, tconst);
        }
        catch
        {
            return new IMDbLookupResult { Found = false };
        }
    }

    public (bool Ok, long RowCount, string? Error) ImportIMDbGzip(string gzPath)
    {
        if (!_kernel.IsAvailable)
        {
            return (false, 0, _kernel.UnavailableReason ?? "Native Rust core unavailable.");
        }
        try
        {
            string runDate = DateTimeOffset.UtcNow.ToString("yyyy-MM-dd");
            long rows = _kernel.ImportIMDbGzip(gzPath, _prefs.ImdbDatabasePath, runDate: runDate, minRows: 1);
            return (true, rows, null);
        }
        catch (Exception ex)
        {
            return (false, 0, ex.Message);
        }
    }

    public T? WithCache<T>(Func<string, T> action, out string? error)
    {
        error = null;
        if (!_kernel.IsAvailable)
        {
            error = _kernel.UnavailableReason ?? "Native Rust core unavailable.";
            return default;
        }
        var open = _kernel.OpenRatingsCache(_prefs.RatingsCachePath);
        if (string.IsNullOrWhiteSpace(open.HandleId))
        {
            error = open.LastError ?? "Could not open ratings cache.";
            if (!open.ReadOnlyNewerSchema
                && File.Exists(_prefs.RatingsCachePath)
                && !string.IsNullOrWhiteSpace(open.LastError)
                && open.LastError.Contains("corrupt", StringComparison.OrdinalIgnoreCase))
            {
                string stamp = DateTimeOffset.UtcNow.ToString("yyyyMMddTHHmmssZ");
                string backupBase = Path.Combine(_prefs.SupportDirectory, $"ratings_cache.corrupt.{stamp}.sqlite");
                try { _ = _kernel.BackupCorruptRatingsCache(_prefs.RatingsCachePath, backupBase); } catch { }
            }
            return default;
        }
        try
        {
            return action(open.HandleId!);
        }
        catch (Exception ex)
        {
            error = ex.Message;
            return default;
        }
        finally
        {
            try { _kernel.CloseRatingsCache(open.HandleId!); } catch { }
        }
    }

    public (bool Ok, int DeletedTotal, string? Error) ClearExpiredCache()
    {
        var res = WithCache(h => _kernel.ClearExpiredRatingsCache(h), out string? err);
        if (err is not null || res is null)
        {
            return (false, 0, err ?? "Failed to clear expired ratings cache.");
        }
        int total = res.Deleted.IdMap + res.Deleted.DoubanCache + res.Deleted.TmdbCache;
        return (true, total, null);
    }

    public (bool Ok, string? Error) ClearCachesPreservingPins()
    {
        bool ok = WithCache(h => _kernel.ClearRatingsCachesPreservingPins(h), out string? err);
        return (ok && err is null, err);
    }

    public UserPinRecord? GetPin(string subjectKey) =>
        WithCache(h => _kernel.GetPin(h, subjectKey), out _);

    public IReadOnlyList<UserPinRecord> ListPins() =>
        WithCache(h => _kernel.ListPins(h), out _) ?? [];

    public bool PutPin(UserPinRecord pin, out string? error) =>
        WithCache(h => _kernel.PutPin(h, pin), out error) && error is null;

    public bool DeletePin(string subjectKey, out string? error) =>
        WithCache(h => _kernel.DeletePin(h, subjectKey) >= 0, out error) && error is null;

    public void CloseIMDbDatabase()
    {
        if (!_kernel.IsAvailable)
        {
            return;
        }
        try { _kernel.CloseIMDbDatabase(_prefs.ImdbDatabasePath); } catch { }
    }

    public void Dispose()
    {
        CloseIMDbDatabase();
    }
}

public enum QuitProtectionAction
{
    HideToTrayAndArm,
    QuitNow,
}

/// <summary>
/// Pure policy guarding <c>Ctrl+Q</c> against accidental app termination while keeping explicit menu quits immediate.
/// </summary>
public sealed class QuitProtectionPolicy
{
    public static readonly TimeSpan DefaultDoublePressWindow = TimeSpan.FromMilliseconds(1500);
    private readonly TimeSpan _window;
    private readonly Func<TimeSpan> _clock;
    private TimeSpan? _armedUntil;

    public QuitProtectionPolicy(TimeSpan? window = null, Func<TimeSpan>? clock = null)
    {
        _window = window is { } w && w > TimeSpan.Zero ? w : DefaultDoublePressWindow;
        _clock = clock ?? MonotonicNow;
    }

    private static TimeSpan MonotonicNow() =>
        TimeSpan.FromSeconds((double)System.Diagnostics.Stopwatch.GetTimestamp() / System.Diagnostics.Stopwatch.Frequency);

    public bool IsArmed
    {
        get
        {
            if (_armedUntil is not { } until) return false;
            return _clock() <= until;
        }
    }

    public QuitProtectionAction HandleKeyboardQuit()
    {
        var now = _clock();
        if (_armedUntil is { } until && now <= until)
        {
            _armedUntil = null;
            return QuitProtectionAction.QuitNow;
        }
        _armedUntil = now + _window;
        return QuitProtectionAction.HideToTrayAndArm;
    }

    public QuitProtectionAction HandleMenuQuit()
    {
        _armedUntil = null;
        return QuitProtectionAction.QuitNow;
    }

    public void Reset()
    {
        _armedUntil = null;
    }
}

/// <summary>
/// Pure C# PNG decoder and frame renderer for Scena's 24-frame horizontal reel sprite sheet.
/// Uses built-in <see cref="System.IO.Compression.ZLibStream"/> with zero extra NuGet dependencies.
/// </summary>
public static class ReelFrameDecoder
{
    public const int FrameCount = 24;
    private static readonly byte[] PngSignature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

    public static List<byte[]> DecodeMaskFrames(byte[] pngBytes, int targetSize)
    {
        if (pngBytes is null || pngBytes.Length < 33 || targetSize <= 0)
        {
            return [];
        }
        for (int i = 0; i < PngSignature.Length; i++)
        {
            if (pngBytes[i] != PngSignature[i])
            {
                return [];
            }
        }

        int width = 0;
        int height = 0;
        byte bitDepth = 0;
        byte colorType = 0;
        byte interlace = 0;
        using var idat = new MemoryStream();

        int pos = 8;
        while (pos + 8 <= pngBytes.Length)
        {
            int len = System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(pngBytes.AsSpan(pos, 4));
            if (len < 0 || pos + 12L + len > pngBytes.Length)
            {
                break;
            }
            string type = Encoding.ASCII.GetString(pngBytes, pos + 4, 4);
            int dataStart = pos + 8;
            if (type == "IHDR" && len >= 13)
            {
                width = System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(pngBytes.AsSpan(dataStart, 4));
                height = System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(pngBytes.AsSpan(dataStart + 4, 4));
                bitDepth = pngBytes[dataStart + 8];
                colorType = pngBytes[dataStart + 9];
                interlace = pngBytes[dataStart + 12];
            }
            else if (type == "IDAT")
            {
                idat.Write(pngBytes, dataStart, len);
            }
            else if (type == "IEND")
            {
                break;
            }
            pos = dataStart + len + 4;
        }

        int bytesPerPixel = colorType switch
        {
            6 => 4, // RGBA
            4 => 2, // GrayA
            2 => 3, // RGB
            _ => 0,
        };
        if (height <= 0 || width != height * FrameCount || bitDepth != 8 || bytesPerPixel == 0 || interlace != 0 || idat.Length == 0)
        {
            return [];
        }

        idat.Position = 0;
        int stride = width * bytesPerPixel;
        byte[] rawScanlines = new byte[height * (stride + 1)];
        using (var zlib = new System.IO.Compression.ZLibStream(idat, System.IO.Compression.CompressionMode.Decompress))
        {
            int totalRead = 0;
            while (totalRead < rawScanlines.Length)
            {
                int n = zlib.Read(rawScanlines, totalRead, rawScanlines.Length - totalRead);
                if (n <= 0)
                {
                    return [];
                }
                totalRead += n;
            }
        }

        // Reconstruct PNG scanlines across all 5 filter types (0 None, 1 Sub, 2 Up, 3 Average, 4 Paeth).
        byte[] pixels = new byte[height * stride];
        for (int y = 0; y < height; y++)
        {
            int srcRow = y * (stride + 1);
            byte filter = rawScanlines[srcRow];
            int dstRow = y * stride;
            int prevRow = (y - 1) * stride;
            for (int x = 0; x < stride; x++)
            {
                int rawVal = rawScanlines[srcRow + 1 + x];
                int left = x >= bytesPerPixel ? pixels[dstRow + x - bytesPerPixel] : 0;
                int up = y > 0 ? pixels[prevRow + x] : 0;
                int upLeft = (y > 0 && x >= bytesPerPixel) ? pixels[prevRow + x - bytesPerPixel] : 0;
                int recon = filter switch
                {
                    0 => rawVal,
                    1 => rawVal + left,
                    2 => rawVal + up,
                    3 => rawVal + ((left + up) >> 1),
                    4 => rawVal + PaethPredictor(left, up, upLeft),
                    _ => rawVal,
                };
                pixels[dstRow + x] = (byte)(recon & 0xFF);
            }
        }

        var frames = new List<byte[]>(FrameCount);
        double scale = (double)height / targetSize;
        for (int f = 0; f < FrameCount; f++)
        {
            int frameX0 = f * height;
            byte[] mask = new byte[targetSize * targetSize];
            for (int y = 0; y < targetSize; y++)
            {
                int sy0 = (int)Math.Floor(y * scale);
                int sy1 = Math.Min(height, Math.Max(sy0 + 1, (int)Math.Ceiling((y + 1) * scale)));
                for (int x = 0; x < targetSize; x++)
                {
                    int sx0 = (int)Math.Floor(x * scale);
                    int sx1 = Math.Min(height, Math.Max(sx0 + 1, (int)Math.Ceiling((x + 1) * scale)));
                    double sum = 0;
                    int count = 0;
                    for (int sy = sy0; sy < sy1; sy++)
                    {
                        int rowBase = sy * stride;
                        for (int sx = sx0; sx < sx1; sx++)
                        {
                            int off = rowBase + (frameX0 + sx) * bytesPerPixel;
                            byte a = bytesPerPixel switch
                            {
                                4 => pixels[off + 3],
                                2 => pixels[off + 1],
                                _ => (byte)((pixels[off] + pixels[off + 1] + pixels[off + 2]) / 3),
                            };
                            sum += a;
                            count++;
                        }
                    }
                    double avg = count > 0 ? Math.Clamp((sum / count) * 1.15, 0.0, 255.0) : 0.0;
                    mask[y * targetSize + x] = (byte)Math.Round(avg);
                }
            }
            frames.Add(mask);
        }
        return frames;
    }

    public static byte[] RenderTrayBgra(byte[] mask, int size, bool isDarkTheme)
    {
        byte[] bgra = new byte[size * size * 4];
        byte fgR = isDarkTheme ? (byte)245 : (byte)28;
        byte fgG = isDarkTheme ? (byte)245 : (byte)28;
        byte fgB = isDarkTheme ? (byte)248 : (byte)34;
        for (int i = 0; i < mask.Length && i < size * size; i++)
        {
            byte a = mask[i];
            if (a == 0) continue;
            int off = i * 4;
            bgra[off] = fgB;
            bgra[off + 1] = fgG;
            bgra[off + 2] = fgR;
            bgra[off + 3] = a;
        }
        return bgra;
    }

    public static byte[] RenderTaskbarBgra(byte[] mask, int size)
    {
        byte[] bgra = new byte[size * size * 4];
        double half = size / 2.0;
        double innerR = size * 0.44;
        double cornerR = size * 0.22;
        for (int y = 0; y < size; y++)
        {
            double t = size > 1 ? (double)y / (size - 1) : 0.0;
            double bgR = 0x1E + (0x12 - 0x1E) * t;
            double bgG = 0x24 + (0x16 - 0x24) * t;
            double bgB = 0x59 + (0x38 - 0x59) * t;
            for (int x = 0; x < size; x++)
            {
                double dx = Math.Abs(x + 0.5 - half) - (innerR - cornerR);
                double dy = Math.Abs(y + 0.5 - half) - (innerR - cornerR);
                double qx = Math.Max(dx, 0.0);
                double qy = Math.Max(dy, 0.0);
                double dist = Math.Sqrt(qx * qx + qy * qy) + Math.Min(Math.Max(dx, dy), 0.0) - cornerR;
                double plateA = Math.Clamp(0.5 - dist, 0.0, 1.0);
                if (plateA <= 0.004) continue;

                double maskA = mask[y * size + x] / 255.0;
                double r = bgR * (1.0 - maskA) + 250.0 * maskA;
                double g = bgG * (1.0 - maskA) + 251.0 * maskA;
                double b = bgB * (1.0 - maskA) + 255.0 * maskA;
                int off = (y * size + x) * 4;
                bgra[off] = (byte)Math.Round(Math.Clamp(b, 0.0, 255.0));
                bgra[off + 1] = (byte)Math.Round(Math.Clamp(g, 0.0, 255.0));
                bgra[off + 2] = (byte)Math.Round(Math.Clamp(r, 0.0, 255.0));
                bgra[off + 3] = (byte)Math.Round(plateA * 255.0);
            }
        }
        return bgra;
    }

    private static int PaethPredictor(int a, int b, int c)
    {
        int p = a + b - c;
        int pa = Math.Abs(p - a);
        int pb = Math.Abs(p - b);
        int pc = Math.Abs(p - c);
        if (pa <= pb && pa <= pc) return a;
        if (pb <= pc) return b;
        return c;
    }
}

public sealed record ReleaseCheckResult(
    bool Succeeded,
    bool HasUpdate,
    string? TagName,
    string? ReleaseUrl,
    string? ErrorMessage,
    bool NotModified = false,
    string? ETag = null);

/// <summary>
/// Lightweight GitHub Releases update checker matching Linux parity (no auto-install on Windows).
/// </summary>
public static class UpdateCheckerService
{
    public const string LatestReleaseApiUrl = "https://api.github.com/repos/xiaolai/scena/releases/latest";
    public const string ReleasesUrlPrefix = "https://github.com/xiaolai/scena/releases/";

    public static string CurrentVersion
    {
        get
        {
            var v = typeof(UpdateCheckerService).Assembly.GetName().Version;
            return v is null ? "0.2.0" : $"{v.Major}.{v.Minor}.{Math.Max(0, v.Build)}";
        }
    }

    private static bool TryParseSemver(string? raw, out (int Major, int Minor, int Patch, string[] PreRelease) version)
    {
        version = default;
        if (string.IsNullOrWhiteSpace(raw))
        {
            return false;
        }
        string s = raw.Trim();
        if (s.StartsWith('v') || s.StartsWith('V'))
        {
            s = s[1..];
        }
        int buildIdx = s.IndexOf('+');
        if (buildIdx >= 0)
        {
            s = s[..buildIdx];
        }
        string[] preRelease = [];
        int preIdx = s.IndexOf('-');
        if (preIdx >= 0)
        {
            string pre = s[(preIdx + 1)..];
            if (pre.Length == 0)
            {
                return false;
            }
            preRelease = pre.Split('.');
            if (preRelease.Any(id => id.Length == 0))
            {
                return false;
            }
            s = s[..preIdx];
        }
        if (s.Length == 0)
        {
            return false;
        }
        string[] parts = s.Split('.');
        if (parts.Length is < 1 or > 3)
        {
            return false;
        }
        int[] nums = new int[3];
        for (int i = 0; i < parts.Length; i++)
        {
            if (parts[i].Length == 0 || !int.TryParse(parts[i], System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out int n) || n < 0)
            {
                return false;
            }
            nums[i] = n;
        }
        version = (nums[0], nums[1], nums[2], preRelease);
        return true;
    }

    /// <summary>
    /// Returns -1 if <paramref name="current"/> &lt; <paramref name="latest"/>, 0 if equal (or invalid), and 1 if newer.
    /// Honors SemVer 2.0.0 pre-release precedence (e.g. <c>0.1.4-beta &lt; 0.1.4</c>).
    /// </summary>
    public static int CompareSemver(string? current, string? latest)
    {
        if (!TryParseSemver(current, out var a) || !TryParseSemver(latest, out var b))
        {
            return 0;
        }
        int c = a.Major.CompareTo(b.Major);
        if (c != 0) return c;
        c = a.Minor.CompareTo(b.Minor);
        if (c != 0) return c;
        c = a.Patch.CompareTo(b.Patch);
        if (c != 0) return c;

        bool aHasPre = a.PreRelease.Length > 0;
        bool bHasPre = b.PreRelease.Length > 0;
        if (!aHasPre && !bHasPre) return 0;
        if (aHasPre && !bHasPre) return -1;
        if (!aHasPre && bHasPre) return 1;

        int shared = Math.Min(a.PreRelease.Length, b.PreRelease.Length);
        for (int i = 0; i < shared; i++)
        {
            string pa = a.PreRelease[i];
            string pb = b.PreRelease[i];
            if (string.Equals(pa, pb, StringComparison.Ordinal))
            {
                continue;
            }
            bool aNum = long.TryParse(pa, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out long na);
            bool bNum = long.TryParse(pb, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out long nb);
            if (aNum && bNum) return na.CompareTo(nb);
            if (aNum) return -1;
            if (bNum) return 1;
            return string.CompareOrdinal(pa, pb);
        }
        return a.PreRelease.Length.CompareTo(b.PreRelease.Length);
    }

    public static bool IsSafeReleaseUrl(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return false;
        }
        string trimmed = raw.Trim();
        if (!trimmed.StartsWith(ReleasesUrlPrefix, StringComparison.Ordinal))
        {
            return false;
        }
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri))
        {
            return false;
        }
        if (!string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
            || !string.Equals(uri.Host, "github.com", StringComparison.OrdinalIgnoreCase)
            || !string.IsNullOrEmpty(uri.UserInfo))
        {
            return false;
        }
        return uri.AbsolutePath.StartsWith("/xiaolai/scena/releases/", StringComparison.Ordinal)
            && !uri.AbsolutePath.Contains("..", StringComparison.Ordinal);
    }

    public static async Task<ReleaseCheckResult> CheckLatestReleaseAsync(
        string? currentVersion = null,
        string? apiUrl = null,
        HttpClient? httpClient = null,
        CancellationToken cancellationToken = default,
        string? cachedETag = null,
        string? cachedTagName = null,
        string? cachedReleaseUrl = null)
    {
        string activeVersion = string.IsNullOrWhiteSpace(currentVersion) ? CurrentVersion : currentVersion.Trim();
        string endpoint = string.IsNullOrWhiteSpace(apiUrl) ? LatestReleaseApiUrl : apiUrl.Trim();
        bool ownsClient = httpClient is null;
        HttpClient client = httpClient ?? new HttpClient();
        try
        {
            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(10));

            using var req = new HttpRequestMessage(HttpMethod.Get, endpoint);
            req.Headers.Accept.ParseAdd("application/vnd.github+json");
            req.Headers.UserAgent.ParseAdd($"Scena/{activeVersion}");
            if (!string.IsNullOrWhiteSpace(cachedETag))
            {
                req.Headers.TryAddWithoutValidation("If-None-Match", cachedETag.Trim());
            }

            using var resp = await client.SendAsync(req, timeoutCts.Token).ConfigureAwait(false);
            if (resp.StatusCode == System.Net.HttpStatusCode.NotModified)
            {
                bool cachedSafe = IsSafeReleaseUrl(cachedReleaseUrl);
                bool cachedHasUpdate = cachedSafe
                    && !string.IsNullOrWhiteSpace(cachedTagName)
                    && CompareSemver(activeVersion, cachedTagName) < 0;
                return new ReleaseCheckResult(
                    Succeeded: true,
                    HasUpdate: cachedHasUpdate,
                    TagName: cachedTagName,
                    ReleaseUrl: cachedSafe ? cachedReleaseUrl : null,
                    ErrorMessage: null,
                    NotModified: true,
                    ETag: resp.Headers.ETag?.Tag ?? cachedETag);
            }
            if (!resp.IsSuccessStatusCode)
            {
                return new ReleaseCheckResult(false, false, null, null, $"HTTP {(int)resp.StatusCode}");
            }
            string json = await resp.Content.ReadAsStringAsync(timeoutCts.Token).ConfigureAwait(false);
            using var doc = JsonDocument.Parse(json);
            if (!doc.RootElement.TryGetProperty("tag_name", out var tagEl)
                || tagEl.ValueKind != JsonValueKind.String
                || string.IsNullOrWhiteSpace(tagEl.GetString()))
            {
                return new ReleaseCheckResult(false, false, null, null, "Missing tag_name");
            }
            string tag = tagEl.GetString()!.Trim();
            string? htmlUrl = doc.RootElement.TryGetProperty("html_url", out var urlEl) && urlEl.ValueKind == JsonValueKind.String
                ? urlEl.GetString()?.Trim()
                : null;
            if (!IsSafeReleaseUrl(htmlUrl))
            {
                return new ReleaseCheckResult(false, false, null, null, "Unsafe release URL");
            }
            string? etag = resp.Headers.ETag?.Tag;
            bool hasUpdate = CompareSemver(activeVersion, tag) < 0;
            return new ReleaseCheckResult(true, hasUpdate, tag, htmlUrl, null, NotModified: false, ETag: etag);
        }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException or JsonException or InvalidOperationException)
        {
            return new ReleaseCheckResult(false, false, null, null, ex.Message);
        }
        finally
        {
            if (ownsClient)
            {
                client.Dispose();
            }
        }
    }

    public static async Task<ReleaseCheckResult?> CheckInBackgroundIfDueAsync(
        string supportDir,
        TimeSpan? minInterval = null,
        string? currentVersion = null,
        string? apiUrl = null,
        HttpClient? httpClient = null,
        DateTimeOffset? nowUtcOverride = null,
        CancellationToken cancellationToken = default)
    {
        DateTimeOffset now = nowUtcOverride ?? DateTimeOffset.UtcNow;
        TimeSpan interval = minInterval ?? TimeSpan.FromHours(24);
        var cached = UpdateCheckCache.Load(supportDir);
        if (!UpdateCheckCache.IsDue(cached, now, interval))
        {
            return null;
        }

        var result = await CheckLatestReleaseAsync(
            currentVersion: currentVersion,
            apiUrl: apiUrl,
            httpClient: httpClient,
            cancellationToken: cancellationToken,
            cachedETag: cached?.ETag,
            cachedTagName: cached?.LastTagName,
            cachedReleaseUrl: cached?.LastReleaseUrl).ConfigureAwait(false);

        if (result.Succeeded)
        {
            UpdateCheckCache.Save(supportDir, new UpdateCheckCacheEntry
            {
                ETag = result.ETag ?? cached?.ETag,
                LastCheckedIso = now.ToString("O"),
                LastTagName = result.TagName ?? cached?.LastTagName,
                LastReleaseUrl = result.ReleaseUrl ?? cached?.LastReleaseUrl,
            });
        }
        return result;
    }
}
