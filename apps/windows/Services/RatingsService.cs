using Scena.Windows.Models;

namespace Scena.Windows.Services;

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
