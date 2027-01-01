using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Scena.Windows.Models;
using Spina.Generated;

namespace Scena.Windows.Services;

public sealed class CoreKernelException : Exception
{
    public string Code { get; }
    public int StatusCode { get; }

    public CoreKernelException(string code, string message, int statusCode = -1)
        : base(message)
    {
        Code = code;
        StatusCode = statusCode;
    }
}

/// <summary>
/// Thread-safe IDisposable wrapper over Spina's generated <see cref="SpinaKernelBridge"/>.
/// Loads <c>spina_kernel.dll</c> / <c>scena_core.dll</c> via <see cref="NativeLibrary.SetDllImportResolver"/>.
/// </summary>
public sealed partial class CoreKernelService : IDisposable
{
    private static readonly object ResolverLock = new();
    private static bool s_resolverInstalled;
    private static string? s_resolvedDllPath;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    private readonly ReaderWriterLockSlim _rwLock = new(LockRecursionPolicy.NoRecursion);
    private IntPtr _handle;
    private bool _disposed;

    private static readonly Lazy<CoreKernelService> SharedLazy = new(() => new CoreKernelService());
    public static CoreKernelService Shared => SharedLazy.Value;

    public bool IsAvailable { get; }
    public uint AbiVersion { get; }
    public string? ResolvedLibraryPath => s_resolvedDllPath;
    public string? UnavailableReason { get; }

    public CoreKernelService(string? configJson = null)
    {
        EnsureResolverInstalled();
        try
        {
            uint abi = SpinaKernelBridge.spina_kernel_abi_version();
            AbiVersion = abi;
            if (abi != SpinaKernelBridge.ExpectedAbiVersion)
            {
                UnavailableReason =
                    $"Native core ABI mismatch: expected {SpinaKernelBridge.ExpectedAbiVersion}, got {abi}.";
                return;
            }

            byte[] cfgBytes = string.IsNullOrEmpty(configJson)
                ? []
                : Encoding.UTF8.GetBytes(configJson);
            IntPtr handle;
            SpinaKernelBridge.SpinaBuf outBuf;
            int rc;
            unsafe
            {
                fixed (byte* cfgPtr = cfgBytes)
                {
                    rc = SpinaKernelBridge.spina_kernel_open(
                        cfgBytes.Length == 0 ? IntPtr.Zero : (IntPtr)cfgPtr,
                        (nuint)cfgBytes.Length,
                        out handle,
                        out outBuf);
                }
            }

            try
            {
                string envelope = CopyUtf8AndValidate(outBuf, rc);
                if (rc != 0 || handle == IntPtr.Zero)
                {
                    UnavailableReason = $"spina_kernel_open failed (rc={rc}): {envelope}";
                    if (handle != IntPtr.Zero)
                    {
                        SpinaKernelBridge.spina_kernel_close(handle);
                    }
                    return;
                }
            }
            finally
            {
                SpinaKernelBridge.spina_buf_free(outBuf);
            }

            _handle = handle;
            IsAvailable = true;
        }
        catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
        {
            UnavailableReason =
                $"Native Rust core DLL (spina_kernel.dll / scena_core.dll) not found or incompatible: {ex.Message}";
        }
    }

    public static void EnsureResolverInstalled()
    {
        lock (ResolverLock)
        {
            if (s_resolverInstalled)
            {
                return;
            }

            NativeLibrary.SetDllImportResolver(typeof(SpinaKernelBridge).Assembly, ResolveKernelLibrary);
            s_resolverInstalled = true;
        }
    }

    private static IntPtr ResolveKernelLibrary(string libraryName, Assembly assembly, DllImportSearchPath? searchPath)
    {
        if (string.Equals(libraryName, MpvNative.LibraryName, StringComparison.OrdinalIgnoreCase)
            || string.Equals(libraryName, "mpv", StringComparison.OrdinalIgnoreCase))
        {
            return MpvNative.TryResolveLibrary(libraryName);
        }

        if (!string.Equals(libraryName, "spina_kernel", StringComparison.OrdinalIgnoreCase))
        {
            return IntPtr.Zero;
        }

#if DEBUG
        string? envPath = Environment.GetEnvironmentVariable("SCENA_CORE_DLL");
        if (!string.IsNullOrWhiteSpace(envPath) && File.Exists(envPath))
        {
            if (NativeLibrary.TryLoad(envPath, out IntPtr envHandle))
            {
                s_resolvedDllPath = envPath;
                return envHandle;
            }
        }
#endif

        string baseDir = AppContext.BaseDirectory;
        string arch = RuntimeInformation.ProcessArchitecture == Architecture.Arm64 ? "win-arm64" : "win-x64";
        string[] candidates =
        [
            Path.Combine(baseDir, "spina_kernel.dll"),
            Path.Combine(baseDir, "scena_core.dll"),
            Path.Combine(baseDir, "Native", arch, "spina_kernel.dll"),
            Path.Combine(baseDir, "Native", arch, "scena_core.dll"),
        ];

        foreach (string candidate in candidates)
        {
            if (File.Exists(candidate) && NativeLibrary.TryLoad(candidate, out IntPtr handle))
            {
                s_resolvedDllPath = candidate;
                return handle;
            }
        }

        return IntPtr.Zero;
    }

    public JsonElement DispatchData(string op, object payload)
    {
        string raw = DispatchEnvelopeJson(op, payload);
        using var doc = JsonDocument.Parse(raw);
        var root = doc.RootElement;
        if (!root.TryGetProperty("ok", out var okProp) || !okProp.GetBoolean())
        {
            string code = root.TryGetProperty("code", out var c) ? c.GetString() ?? "kernelError" : "kernelError";
            string msg = root.TryGetProperty("message", out var m) ? m.GetString() ?? raw : raw;
            throw new CoreKernelException(code, msg);
        }

        return root.TryGetProperty("data", out var dataProp)
            ? dataProp.Clone()
            : default;
    }

    public T Dispatch<T>(string op, object payload)
    {
        var data = DispatchData(op, payload);
        return data.Deserialize<T>(JsonOptions)
            ?? throw new CoreKernelException("deserializeError", $"Null payload returned for '{op}'.");
    }

    public string DispatchEnvelopeJson(string op, object payload)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed), this);
        if (!IsAvailable)
        {
            throw new CoreKernelException(
                "kernelUnavailable",
                UnavailableReason ?? "Native Rust core library is unavailable.");
        }

        var envelope = new Dictionary<string, object?>
        {
            ["op"] = op,
            ["payload"] = payload,
        };
        byte[] cmdBytes = JsonSerializer.SerializeToUtf8Bytes(envelope, JsonOptions);

        _rwLock.EnterReadLock();
        try
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            SpinaKernelBridge.SpinaBuf outBuf;
            int rc;
            unsafe
            {
                fixed (byte* cmdPtr = cmdBytes)
                {
                    rc = SpinaKernelBridge.spina_kernel_dispatch(
                        _handle,
                        (IntPtr)cmdPtr,
                        (nuint)cmdBytes.Length,
                        out outBuf);
                }
            }

            try
            {
                string response = CopyUtf8AndValidate(outBuf, rc);
                if (rc != 0)
                {
                    ThrowEnvelopeError(response, rc, op);
                }
                return response;
            }
            finally
            {
                SpinaKernelBridge.spina_buf_free(outBuf);
            }
        }
        finally
        {
            _rwLock.ExitReadLock();
        }
    }

    public WebChannelDescriptor ValidateManifest(string manifestJson)
    {
        var node = JsonNode.Parse(manifestJson)
            ?? throw new CoreKernelException("invalidManifest", "Manifest JSON parsed to null.");
        var data = DispatchData("webchannel.validate_manifest", node);
        if (!data.TryGetProperty("descriptor", out var desc))
        {
            throw new CoreKernelException("invalidManifest", "Missing descriptor field.");
        }
        return desc.Deserialize<WebChannelDescriptor>(JsonOptions)
            ?? throw new CoreKernelException("deserializeError", "Descriptor deserialized to null.");
    }

    public WebChannelDescriptor ValidateDescriptor(WebChannelDescriptor descriptor)
    {
        var data = DispatchData("webchannel.validate_manifest", descriptor);
        return data.GetProperty("descriptor").Deserialize<WebChannelDescriptor>(JsonOptions)
            ?? throw new CoreKernelException("deserializeError", "Descriptor deserialized to null.");
    }

    public string DeterministicUUID(string channelId)
    {
        var data = DispatchData("webchannel.deterministic_uuid", new { channelID = channelId });
        return data.GetProperty("uuid").GetString() ?? string.Empty;
    }

    public NavigationDecisionResult DecideNavigation(
        string url,
        WebChannelDescriptor descriptor,
        string? activeRegionId = null,
        bool isMainFrame = true,
        bool allowCommonAuthHosts = true,
        IReadOnlyList<string>? extraAllowedHosts = null)
    {
        return Dispatch<NavigationDecisionResult>("webchannel.decide_navigation", new
        {
            url,
            descriptor,
            activeRegionID = activeRegionId,
            isMainFrame,
            allowCommonAuthHosts,
            extraAllowedHosts = extraAllowedHosts ?? [],
        });
    }

    public ParsedWatchItem? ParseWatchURL(
        string url,
        string pageTitle,
        string? ogImageUrl,
        WebChannelDescriptor descriptor,
        string? subtitle = null,
        string? artworkStrategy = null)
    {
        var data = DispatchData("webchannel.parse_watch_url", new
        {
            url,
            pageTitle,
            ogImageURL = ogImageUrl,
            descriptor,
            subtitle,
            artworkStrategy,
        });
        if (!data.TryGetProperty("item", out var item) || item.ValueKind == JsonValueKind.Null)
        {
            return null;
        }
        return item.Deserialize<ParsedWatchItem>(JsonOptions);
    }

    public ResolvedCoverResult ResolveCover(
        WebChannelDescriptor? descriptor,
        string url,
        string policy = "none",
        string? selectedRegionId = null,
        IReadOnlyList<WebChannelCoverURLTemplate>? templates = null)
    {
        return Dispatch<ResolvedCoverResult>("webchannel.resolve_cover", new
        {
            descriptor,
            url,
            policy,
            selectedRegionID = selectedRegionId,
            templates = templates ?? [],
        });
    }

    public CanonicalEntryIdResult CanonicalEntryId(
        string kind,
        string? path = null,
        string? url = null,
        string? pluginId = null,
        string? contentId = null)
    {
        return Dispatch<CanonicalEntryIdResult>("watch_history.canonical_entry_id", new
        {
            kind,
            path,
            url,
            pluginId,
            contentId,
        });
    }

    public HiddenPathResult IsPathHidden(string path, IReadOnlyList<string> hiddenFolders)
    {
        return Dispatch<HiddenPathResult>("watch_history.is_path_hidden", new
        {
            path,
            hiddenFolders,
        });
    }

    public int ProvenanceRank(string? provenance, string? artworkPathOrUrl = null, bool isIncoming = false)
    {
        var data = DispatchData("watch_history.provenance_rank", new
        {
            provenance,
            artworkPathOrURL = artworkPathOrUrl,
            isIncoming,
        });
        return data.GetProperty("rank").GetInt32();
    }

    public CoverMergeResult MergeCover(
        string? existingArtwork,
        string? existingProvenance,
        string? existingAspect,
        string? incomingArtwork,
        string? incomingProvenance,
        string? incomingAspect)
    {
        return Dispatch<CoverMergeResult>("watch_history.merge_cover", new
        {
            existingArtwork,
            existingProvenance,
            existingAspect,
            incomingArtwork,
            incomingProvenance,
            incomingAspect,
        });
    }

    public WatchHistoryLoadResult LoadWatchHistory(string filePath, int maxEntries = 200)
    {
        return Dispatch<WatchHistoryLoadResult>("watch_history.load", new
        {
            filePath,
            maxEntries,
        });
    }

    public bool SaveWatchHistory(string filePath, WatchHistoryDocument document)
    {
        var data = DispatchData("watch_history.save_atomic", new
        {
            filePath,
            document,
        });
        return data.TryGetProperty("saved", out var saved) && saved.GetBoolean();
    }

    public ParsedMediaFilename ParseMediaFilename(string path, int? currentYear = null)
    {
        return Dispatch<ParsedMediaFilename>("media.parse_filename", new
        {
            path,
            currentYear,
        });
    }

    public NFOMetadata ParseNFO(string xml)
    {
        return Dispatch<NFOMetadata>("media.parse_nfo", new { xml });
    }

    public IReadOnlyList<SubtitleCue> ParseSubtitlesText(string text, string format)
    {
        var data = DispatchData("subtitle.parse", new
        {
            text,
            format,
        });
        if (!data.TryGetProperty("cues", out var cues) || cues.ValueKind != JsonValueKind.Array)
        {
            return [];
        }
        return cues.Deserialize<List<SubtitleCue>>(JsonOptions) ?? [];
    }

    public IReadOnlyList<SubtitleCue> ParseSubtitles(byte[] bytes, string format)
    {
        var data = DispatchData("subtitle.parse", new
        {
            dataBase64 = Convert.ToBase64String(bytes),
            format,
        });
        if (!data.TryGetProperty("cues", out var cues) || cues.ValueKind != JsonValueKind.Array)
        {
            return [];
        }
        return cues.Deserialize<List<SubtitleCue>>(JsonOptions) ?? [];
    }

    public PodcastShow ParsePodcastFeed(byte[] bytes, string feedUrl, bool allowLocalFileUrls = false)
    {
        return Dispatch<PodcastShow>("podcast.parse_feed", new
        {
            dataBase64 = Convert.ToBase64String(bytes),
            feedURL = feedUrl,
            allowLocalFileURLs = allowLocalFileUrls,
        });
    }

    public IReadOnlyList<OpmlSubscription> ParsePodcastOpml(byte[] bytes)
    {
        var data = DispatchData("podcast.parse_opml", new
        {
            dataBase64 = Convert.ToBase64String(bytes),
        });
        if (!data.TryGetProperty("subscriptions", out var subs) || subs.ValueKind != JsonValueKind.Array)
        {
            return [];
        }
        return subs.Deserialize<List<OpmlSubscription>>(JsonOptions) ?? [];
    }

    public XiaoyuzhouEpisodeMeta ParseXiaoyuzhouHtml(string html)
    {
        return Dispatch<XiaoyuzhouEpisodeMeta>("podcast.parse_xiaoyuzhou_html", new { html });
    }

    public IMDbLookupResult LookupIMDbRating(string dbPath, string tconst)
    {
        return Dispatch<IMDbLookupResult>("ratings_imdb.lookup", new
        {
            dbPath,
            tconst,
        });
    }

    public IMDbStatusResult GetIMDbStatus(string dbPath)
    {
        return Dispatch<IMDbStatusResult>("ratings_imdb.status", new { dbPath });
    }

    public long ImportIMDbGzip(
        string gzPath,
        string outputPath,
        string? runDate = null,
        string? etag = null,
        int? minRows = null)
    {
        var data = DispatchData("ratings_imdb.import_gzip", new
        {
            gzPath,
            outputPath,
            runDate,
            etag,
            minRows,
        });
        return data.GetProperty("rowCount").GetInt64();
    }

    public bool UpdateIMDbLastChecked(string dbPath, string? timestamp = null)
    {
        var data = DispatchData("ratings_imdb.update_last_checked", new
        {
            dbPath,
            timestamp,
        });
        return data.TryGetProperty("updated", out var updated) && updated.GetBoolean();
    }

    public void CloseIMDbDatabase(string dbPath)
    {
        _ = DispatchData("ratings_imdb.close", new { dbPath });
    }

    public RatingsCacheOpenResult OpenRatingsCache(string dbPath)
    {
        return Dispatch<RatingsCacheOpenResult>("ratings_cache.open", new { dbPath });
    }

    public void CloseRatingsCache(string handleId)
    {
        _ = DispatchData("ratings_cache.close", new { handleId });
    }

    public UserPinRecord? GetPin(string handleId, string subjectKey)
    {
        var data = DispatchData("ratings_cache.get_pin", new
        {
            handleId,
            subjectKey,
        });
        if (!data.TryGetProperty("pin", out var pin) || pin.ValueKind == JsonValueKind.Null)
        {
            return null;
        }
        return pin.Deserialize<UserPinRecord>(JsonOptions);
    }

    public bool PutPin(string handleId, UserPinRecord pin)
    {
        var data = DispatchData("ratings_cache.put_pin", new
        {
            handleId,
            subjectKey = pin.SubjectKey,
            imdbId = pin.ImdbId,
            tmdbId = pin.TmdbId,
            tmdbType = pin.TmdbType,
            doubanId = pin.DoubanId,
            doubanScore = pin.DoubanScore,
            doubanVotes = pin.DoubanVotes,
            lockedAtEpoch = pin.LockedAtEpoch,
        });
        return data.TryGetProperty("saved", out var saved) && saved.GetBoolean();
    }

    public int DeletePin(string handleId, string subjectKey)
    {
        var data = DispatchData("ratings_cache.delete_pin", new
        {
            handleId,
            subjectKey,
        });
        return data.GetProperty("deleted").GetInt32();
    }

    public IReadOnlyList<UserPinRecord> ListPins(string handleId)
    {
        var data = DispatchData("ratings_cache.list_pins", new { handleId });
        if (!data.TryGetProperty("pins", out var pins) || pins.ValueKind != JsonValueKind.Array)
        {
            return [];
        }
        return pins.Deserialize<List<UserPinRecord>>(JsonOptions) ?? [];
    }

    public RatingsCacheIdMapRecord? GetIdMap(string handleId, string normKey, long? nowEpoch = null)
    {
        var data = DispatchData("ratings_cache.get_id_map", new { handleId, normKey, nowEpoch });
        if (!data.TryGetProperty("entry", out var entry) || entry.ValueKind == JsonValueKind.Null)
        {
            return null;
        }
        return entry.Deserialize<RatingsCacheIdMapRecord>(JsonOptions);
    }

    public bool PutIdMap(string handleId, RatingsCacheIdMapRecord record)
    {
        var data = DispatchData("ratings_cache.put_id_map", new
        {
            handleId,
            normKey = record.NormKey,
            imdbId = record.ImdbId,
            tmdbId = record.TmdbId,
            source = record.Source,
            confidence = record.Confidence,
            fetchedAtEpoch = record.FetchedAtEpoch,
            expiresAtEpoch = record.ExpiresAtEpoch,
            posterUrl = record.PosterUrl,
        });
        return data.TryGetProperty("saved", out var saved) && saved.GetBoolean();
    }

    public string? GetTmdbCache(string handleId, string cacheKey, long? nowEpoch = null)
    {
        var data = DispatchData("ratings_cache.get_tmdb", new { handleId, cacheKey, nowEpoch });
        if (!data.TryGetProperty("payloadJson", out var payload) || payload.ValueKind == JsonValueKind.Null)
        {
            return null;
        }
        return payload.GetString();
    }

    public bool PutTmdbCache(string handleId, string cacheKey, string payloadJson, long fetchedAtEpoch, long expiresAtEpoch)
    {
        var data = DispatchData("ratings_cache.put_tmdb", new
        {
            handleId,
            cacheKey,
            payloadJson,
            fetchedAtEpoch,
            expiresAtEpoch,
        });
        return data.TryGetProperty("saved", out var saved) && saved.GetBoolean();
    }

    public RatingsCacheDoubanRecord? GetDoubanCache(string handleId, string normKey, long? nowEpoch = null)
    {
        var data = DispatchData("ratings_cache.get_douban", new { handleId, normKey, nowEpoch });
        if (!data.TryGetProperty("entry", out var entry) || entry.ValueKind == JsonValueKind.Null)
        {
            return null;
        }
        return entry.Deserialize<RatingsCacheDoubanRecord>(JsonOptions);
    }

    public bool PutDoubanCache(string handleId, RatingsCacheDoubanRecord record)
    {
        var data = DispatchData("ratings_cache.put_douban", new
        {
            handleId,
            normKey = record.NormKey,
            doubanId = record.DoubanId,
            title = record.Title,
            rating = record.Rating,
            votes = record.Votes,
            source = record.Source,
            status = record.Status,
            fetchedAtEpoch = record.FetchedAtEpoch,
            expiresAtEpoch = record.ExpiresAtEpoch,
        });
        return data.TryGetProperty("saved", out var saved) && saved.GetBoolean();
    }

    public RatingsCacheClearExpiredResult ClearExpiredRatingsCache(string handleId, long? nowEpoch = null) =>
        Dispatch<RatingsCacheClearExpiredResult>("ratings_cache.clear_expired", new { handleId, nowEpoch });

    public bool ClearRatingsCachesPreservingPins(string handleId)
    {
        var data = DispatchData("ratings_cache.clear_caches_preserving_pins", new { handleId });
        return data.TryGetProperty("cleared", out var cleared) && cleared.GetBoolean();
    }

    public IReadOnlyList<string> BackupCorruptRatingsCache(string dbPath, string backupBase)
    {
        var data = DispatchData("ratings_cache.backup_corrupt_files", new { dbPath, backupBase });
        if (!data.TryGetProperty("copiedPaths", out var arr) || arr.ValueKind != JsonValueKind.Array)
        {
            return [];
        }
        return arr.Deserialize<List<string>>(JsonOptions) ?? [];
    }

    public int GetRatingsCacheUserVersion(string dbPath)
    {
        var data = DispatchData("ratings_cache.user_version", new { dbPath });
        return data.GetProperty("userVersion").GetInt32();
    }

    public bool HoldRatingsCacheExclusiveLock(string dbPath)
    {
        var data = DispatchData("ratings_cache.hold_exclusive_lock", new { dbPath });
        return data.TryGetProperty("locked", out var locked) && locked.GetBoolean();
    }

    public bool ReleaseRatingsCacheLock(string dbPath)
    {
        var data = DispatchData("ratings_cache.release_lock", new { dbPath });
        return data.TryGetProperty("released", out var rel) && rel.GetBoolean();
    }

    public ChannelsStateLoadResult LoadChannelsState(
        string filePath,
        string? legacyPluginsStatePath = null,
        IReadOnlyList<string>? knownChannelIds = null,
        bool autoMigrate = true)
    {
        return Dispatch<ChannelsStateLoadResult>("channels_state.load", new
        {
            filePath,
            legacyPluginsStatePath,
            knownChannelIds,
            autoMigrate,
        });
    }

    public bool SaveChannelsStateAtomic(string filePath, ChannelsStateDocument state, bool allowReplaceCorrupt = false)
    {
        var data = DispatchData("channels_state.save_atomic", new
        {
            filePath,
            state,
            allowReplaceCorrupt,
        });
        return data.TryGetProperty("saved", out var saved) && saved.GetBoolean();
    }

    public ChannelsStateMergeResult MergeChannelsStateDelta(ChannelsStateDocument state, ChannelsStateDelta delta)
    {
        return Dispatch<ChannelsStateMergeResult>("channels_state.merge_delta", new
        {
            state,
            delta,
        });
    }

    public WebChannelDescriptor ValidateCustomChannelDescriptor(
        JsonNode descriptorJson,
        IReadOnlyList<string>? existingIds = null,
        IReadOnlyList<string>? existingStoreIds = null,
        IReadOnlyList<string>? reservedPluginIds = null)
    {
        var data = DispatchData("channels_state.validate_descriptor", new
        {
            descriptor = descriptorJson,
            existingIds = existingIds ?? [],
            existingStoreIds = existingStoreIds ?? [],
            reservedPluginIds = reservedPluginIds ?? [],
        });
        return data.GetProperty("descriptor").Deserialize<WebChannelDescriptor>(JsonOptions)
            ?? throw new CoreKernelException("deserializeError", "Validated descriptor was null.");
    }

    public ChannelEffectiveEnabledResult GetChannelEffectiveEnabled(
        ChannelsStateDocument state,
        string channelId,
        bool isSecretRevealed = false,
        IReadOnlyList<string>? knownChannelIds = null)
    {
        return Dispatch<ChannelEffectiveEnabledResult>("channels_state.effective_enabled", new
        {
            state,
            channelId,
            isSecretRevealed,
            knownChannelIds,
        });
    }

    private static string CopyUtf8AndValidate(SpinaKernelBridge.SpinaBuf buf, int rc)
    {
        if (buf.Ptr == IntPtr.Zero || buf.Len == 0)
        {
            return rc == 0 ? "{}" : "{\"ok\":false,\"code\":\"emptyBuffer\",\"message\":\"Empty response buffer.\"}";
        }

        int len = checked((int)buf.Len);
        byte[] managed = new byte[len];
        Marshal.Copy(buf.Ptr, managed, 0, len);
        return Encoding.UTF8.GetString(managed);
    }

    private static void ThrowEnvelopeError(string response, int rc, string op)
    {
        try
        {
            using var doc = JsonDocument.Parse(response);
            var root = doc.RootElement;
            string code = root.TryGetProperty("code", out var c) ? c.GetString() ?? "kernelError" : "kernelError";
            string msg = root.TryGetProperty("message", out var m) ? m.GetString() ?? response : response;
            throw new CoreKernelException(code, $"{op}: {msg}", rc);
        }
        catch (JsonException)
        {
            throw new CoreKernelException("invalidResponse", $"{op}: rc={rc} {response}", rc);
        }
    }

    public int CompareSemver(string lhs, string rhs)
    {
        var data = DispatchData("update.compare_semver", new { lhs, rhs });
        return data.GetProperty("order").GetInt32();
    }

    public ReleaseUrlValidationResult ValidateReleaseUrl(string url)
    {
        var data = DispatchData("update.validate_release_url", new { url });
        bool valid = data.TryGetProperty("valid", out var v) && v.GetBoolean();
        string? normalized = data.TryGetProperty("normalizedUrl", out var n) && n.ValueKind == JsonValueKind.String
            ? n.GetString()
            : null;
        string? reason = data.TryGetProperty("reason", out var r) && r.ValueKind == JsonValueKind.String
            ? r.GetString()
            : null;
        return new ReleaseUrlValidationResult(valid, normalized, reason);
    }

    public BandwidthEstimateResult EstimateBandwidthBps(
        double previousBps,
        double elapsedSeconds,
        double halfLifeSeconds,
        ulong sampleBytes,
        double sampleDurationSeconds)
    {
        return Dispatch<BandwidthEstimateResult>("bandwidth.estimate_bps", new
        {
            previousBps,
            elapsedSeconds,
            halfLifeSeconds,
            sampleBytes,
            sampleDurationSeconds,
        });
    }

    public void Dispose()
    {
        _rwLock.EnterWriteLock();
        try
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;
            if (_handle != IntPtr.Zero && IsAvailable)
            {
                SpinaKernelBridge.spina_kernel_close(_handle);
                _handle = IntPtr.Zero;
            }
        }
        finally
        {
            _rwLock.ExitWriteLock();
        }
    }
}

public sealed record ReleaseUrlValidationResult(bool Valid, string? NormalizedUrl, string? Reason);

public sealed record BandwidthEstimateResult(double EstimatedBps, double SampleBps, double Alpha);
