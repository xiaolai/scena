using System.Security.Cryptography;
using System.Text;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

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
