using System.Globalization;
using System.Net.Http.Headers;
using System.Text.Json;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

/// <summary>
/// Optional user-key TMDb v3/v4 client (zero logging of credentials, 7-day SQLite caching via Rust core).
/// </summary>
public sealed class TMDbClient
{
    public const string ApiBase = "https://api.themoviedb.org";
    public const string ImageBase = "https://image.tmdb.org/t/p/w342";
    public static readonly long WatchProvidersTtlSec = 7 * 24 * 3600;
    public static readonly long MetadataTtlSec = 7 * 24 * 3600;

    private readonly ISecretStore _secrets;
    private readonly HttpClient _http;
    private readonly Func<string, string?> _cacheGet;
    private readonly Action<string, string, long, long> _cachePut;

    public bool IsConfigured => _secrets.Has(LocalSecretStore.TmdbApiKeyAccount);

    public TMDbClient(
        ISecretStore secrets,
        HttpClient http,
        Func<string, string?>? cacheGet = null,
        Action<string, string, long, long>? cachePut = null)
    {
        _secrets = secrets;
        _http = http;
        _cacheGet = cacheGet ?? (_ => null);
        _cachePut = cachePut ?? ((_, _, _, _) => { });
    }

    public async Task<IReadOnlyList<RatingsSearchCandidate>> SearchAsync(
        string query,
        string mediaType = "movie",
        int? year = null,
        string? language = null,
        CancellationToken ct = default)
    {
        string trimmed = query?.Trim() ?? string.Empty;
        string? secret = _secrets.Get(LocalSecretStore.TmdbApiKeyAccount);
        if (string.IsNullOrEmpty(trimmed) || string.IsNullOrEmpty(secret)) return [];

        string type = string.Equals(mediaType, "tv", StringComparison.OrdinalIgnoreCase) ? "tv" : "movie";
        string lang = ResolveLanguage(language);
        string cacheKey = $"search:{type}:{lang}:{year ?? 0}:{trimmed.ToLowerInvariant()}";
        string? json = await FetchCachedJsonAsync(
            provider: "tmdb_search",
            query: trimmed,
            tmdbId: null,
            mediaType: type,
            year: year is > 1888 ? year : null,
            language: lang,
            secret: secret,
            cacheKey: cacheKey,
            ttlSec: MetadataTtlSec,
            ct: ct);
        if (string.IsNullOrWhiteSpace(json)) return [];
        return ParseSearchJson(json, type);
    }

    public async Task<(string? ImdbId, string? PosterUrl, double? VoteAverage)> FetchExternalInfoAsync(
        long tmdbId,
        string mediaType,
        string? language = null,
        CancellationToken ct = default)
    {
        string? secret = _secrets.Get(LocalSecretStore.TmdbApiKeyAccount);
        if (tmdbId <= 0 || string.IsNullOrEmpty(secret)) return (null, null, null);
        string type = string.Equals(mediaType, "tv", StringComparison.OrdinalIgnoreCase) ? "tv" : "movie";
        string lang = ResolveLanguage(language);
        string? json = await FetchCachedJsonAsync(
            provider: "tmdb_details",
            query: null,
            tmdbId: tmdbId,
            mediaType: type,
            year: null,
            language: lang,
            secret: secret,
            cacheKey: $"detail:{type}:{tmdbId}:{lang}",
            ttlSec: MetadataTtlSec,
            ct: ct);
        if (string.IsNullOrWhiteSpace(json)) return (null, null, null);
        try
        {
            var kernel = CoreKernelService.Shared;
            if (kernel.IsAvailable)
            {
                var parsed = kernel.DispatchData("ratings_http.parse_response", new
                {
                    provider = "tmdb_details",
                    body = json,
                    mediaType = type,
                });
                var detail = parsed.GetProperty("detail");
                string? imdb = detail.TryGetProperty("imdbId", out var iid) && iid.ValueKind == JsonValueKind.String ? iid.GetString() : null;
                string? poster = detail.TryGetProperty("posterPath", out var pp) && pp.ValueKind == JsonValueKind.String ? ImageBase + pp.GetString() : null;
                double? rating = detail.TryGetProperty("voteAverage", out var va) && va.ValueKind == JsonValueKind.Number && va.GetDouble() > 0 ? va.GetDouble() : null;
                return (imdb, poster, rating);
            }
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            string? imdbFb = root.TryGetProperty("external_ids", out var ext) && ext.TryGetProperty("imdb_id", out var iidFb)
                ? RatingsUrlHelper.ExtractImdbId(iidFb.GetString())
                : null;
            string? posterFb = root.TryGetProperty("poster_path", out var ppFb) && ppFb.GetString() is { Length: > 0 } p
                && p.StartsWith('/') && !p.Contains("..")
                ? ImageBase + p
                : null;
            double? ratingFb = root.TryGetProperty("vote_average", out var vaFb) && vaFb.TryGetDouble(out double dv) && dv > 0 ? dv : null;
            return (imdbFb, posterFb, ratingFb);
        }
        catch
        {
            return (null, null, null);
        }
    }

    public async Task<IReadOnlyList<WatchAvailabilityProvider>> FetchWatchProvidersAsync(
        long tmdbId,
        string mediaType,
        string title,
        string? regionCode = null,
        CancellationToken ct = default)
    {
        string? secret = _secrets.Get(LocalSecretStore.TmdbApiKeyAccount);
        if (tmdbId <= 0 || string.IsNullOrEmpty(secret)) return [];
        string type = string.Equals(mediaType, "tv", StringComparison.OrdinalIgnoreCase) ? "tv" : "movie";
        string region = StreamingProviderMapper.SanitizeRegionCode(regionCode ?? StreamingProviderMapper.DefaultRegionCode());
        string? json = await FetchCachedJsonAsync(
            provider: "tmdb_watch_providers",
            query: null,
            tmdbId: tmdbId,
            mediaType: type,
            year: null,
            language: null,
            secret: secret,
            cacheKey: $"providers:{type}:{tmdbId}:{region}",
            ttlSec: WatchProvidersTtlSec,
            ct: ct);
        if (string.IsNullOrWhiteSpace(json)) return [];
        return ParseWatchProvidersJson(json, region, title);
    }

    public static IReadOnlyList<RatingsSearchCandidate> ParseSearchJson(string json, string mediaType)
    {
        var list = new List<RatingsSearchCandidate>();
        try
        {
            var kernel = CoreKernelService.Shared;
            if (kernel.IsAvailable)
            {
                var parsed = kernel.DispatchData("ratings_http.parse_response", new
                {
                    provider = "tmdb_search",
                    body = json,
                    mediaType,
                });
                foreach (var row in parsed.GetProperty("items").EnumerateArray().Take(12))
                {
                    long tmdbId = row.GetProperty("id").GetInt64();
                    string title = row.GetProperty("title").GetString() ?? string.Empty;
                    if (string.IsNullOrWhiteSpace(title)) continue;
                    int? year = row.TryGetProperty("year", out var yEl) && yEl.ValueKind == JsonValueKind.Number ? yEl.GetInt32() : null;
                    string? posterPath = row.TryGetProperty("posterPath", out var pp) && pp.ValueKind == JsonValueKind.String ? pp.GetString() : null;
                    double? rating = row.TryGetProperty("voteAverage", out var va) && va.ValueKind == JsonValueKind.Number && va.GetDouble() > 0 ? va.GetDouble() : null;
                    list.Add(new RatingsSearchCandidate(title.Trim(), year, mediaType, null, tmdbId, posterPath is not null ? ImageBase + posterPath : null, rating, "tmdb"));
                }
                return list;
            }
            using var doc = JsonDocument.Parse(json);
            if (!doc.RootElement.TryGetProperty("results", out var results) || results.ValueKind != JsonValueKind.Array)
                return list;
            foreach (var row in results.EnumerateArray().Take(12))
            {
                if (!row.TryGetProperty("id", out var idEl) || !idEl.TryGetInt64(out long tmdbId)) continue;
                string title = (row.TryGetProperty("title", out var t) ? t.GetString() : null)
                    ?? (row.TryGetProperty("name", out var n) ? n.GetString() : null)
                    ?? string.Empty;
                if (string.IsNullOrWhiteSpace(title)) continue;
                string? dateStr = (row.TryGetProperty("release_date", out var rd) ? rd.GetString() : null)
                    ?? (row.TryGetProperty("first_air_date", out var fad) ? fad.GetString() : null);
                int? year = dateStr is { Length: >= 4 } && int.TryParse(dateStr[..4], NumberStyles.None, CultureInfo.InvariantCulture, out int y) ? y : null;
                string? posterPath = row.TryGetProperty("poster_path", out var pp) ? pp.GetString() : null;
                string? posterUrl = posterPath is { Length: > 0 } && posterPath.StartsWith('/') && !posterPath.Contains("..")
                    ? ImageBase + posterPath
                    : null;
                double? rating = row.TryGetProperty("vote_average", out var va) && va.TryGetDouble(out double dv) && dv > 0 ? dv : null;
                list.Add(new RatingsSearchCandidate(title.Trim(), year, mediaType, null, tmdbId, posterUrl, rating, "tmdb"));
            }
        }
        catch { }
        return list;
    }

    public static IReadOnlyList<WatchAvailabilityProvider> ParseWatchProvidersJson(string json, string regionCode, string title)
    {
        var providers = new List<WatchAvailabilityProvider>();
        try
        {
            var kernel = CoreKernelService.Shared;
            if (kernel.IsAvailable)
            {
                var parsed = kernel.DispatchData("ratings_http.parse_response", new
                {
                    provider = "tmdb_watch_providers",
                    body = json,
                    region = regionCode,
                });
                string? link = parsed.TryGetProperty("link", out var lEl) && lEl.ValueKind == JsonValueKind.String ? lEl.GetString() : null;
                foreach (var (bucket, offer) in new[] { ("flatrate", "subscription"), ("free", "free"), ("ads", "free"), ("rent", "rent"), ("buy", "buy") })
                {
                    if (!parsed.TryGetProperty(bucket, out var arr) || arr.ValueKind != JsonValueKind.Array) continue;
                    foreach (var p in arr.EnumerateArray())
                    {
                        string? name = p.TryGetProperty("providerName", out var pn) ? pn.GetString() : null;
                        if (!string.IsNullOrWhiteSpace(name))
                            providers.Add(StreamingProviderMapper.MapRawProvider(name!, offer, title, link));
                    }
                }
                return StreamingProviderMapper.DeduplicateAndSort(providers);
            }
            using var doc = JsonDocument.Parse(json);
            if (!doc.RootElement.TryGetProperty("results", out var results) || !results.TryGetProperty(regionCode, out var reg))
                return providers;
            string? linkFb = reg.TryGetProperty("link", out var l) ? l.GetString() : null;
            foreach (var (bucket, offer) in new[] { ("flatrate", "subscription"), ("free", "free"), ("ads", "free"), ("rent", "rent"), ("buy", "buy") })
            {
                if (!reg.TryGetProperty(bucket, out var arr) || arr.ValueKind != JsonValueKind.Array) continue;
                foreach (var p in arr.EnumerateArray())
                {
                    string? name = p.TryGetProperty("provider_name", out var pn) ? pn.GetString() : null;
                    if (!string.IsNullOrWhiteSpace(name))
                    {
                        providers.Add(StreamingProviderMapper.MapRawProvider(name!, offer, title, linkFb));
                    }
                }
            }
        }
        catch { }
        return StreamingProviderMapper.DeduplicateAndSort(providers);
    }

    private async Task<string?> FetchCachedJsonAsync(
        string provider,
        string? query,
        long? tmdbId,
        string mediaType,
        int? year,
        string? language,
        string secret,
        string cacheKey,
        long ttlSec,
        CancellationToken ct)
    {
        string? cached = _cacheGet(cacheKey);
        if (!string.IsNullOrWhiteSpace(cached)) return cached;

        HttpRequestMessage req;
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var built = kernel.DispatchData("ratings_http.build_request", new
            {
                provider,
                query,
                tmdbId,
                mediaType,
                year,
                language,
                apiKeyOrToken = secret,
            });
            req = new HttpRequestMessage(HttpMethod.Get, built.GetProperty("url").GetString()!);
            if (built.TryGetProperty("headers", out var hdrs) && hdrs.ValueKind == JsonValueKind.Object)
            {
                foreach (var h in hdrs.EnumerateObject())
                {
                    req.Headers.TryAddWithoutValidation(h.Name, h.Value.GetString());
                }
            }
        }
        else
        {
            bool isBearer = secret.Contains('.') && secret.Length > 40;
            string path = provider switch
            {
                "tmdb_search" => $"/3/search/{mediaType}",
                "tmdb_details" => $"/3/{mediaType}/{tmdbId}",
                _ => $"/3/{mediaType}/{tmdbId}/watch/providers",
            };
            string q = provider switch
            {
                "tmdb_search" => $"query={Uri.EscapeDataString(query ?? "")}&language={Uri.EscapeDataString(language ?? "en-US")}&include_adult=false"
                    + (year.HasValue ? $"&{(mediaType == "movie" ? "year" : "first_air_date_year")}={year.Value}" : ""),
                "tmdb_details" => $"language={Uri.EscapeDataString(language ?? "en-US")}&append_to_response=external_ids",
                _ => string.Empty,
            };
            string url = isBearer
                ? $"{ApiBase}{path}{(string.IsNullOrEmpty(q) ? "" : "?" + q)}"
                : $"{ApiBase}{path}?api_key={Uri.EscapeDataString(secret)}{(string.IsNullOrEmpty(q) ? "" : "&" + q)}";
            req = new HttpRequestMessage(HttpMethod.Get, url);
            req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            if (isBearer) req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", secret);
        }

        using (req)
        {
            try
            {
                using var resp = await _http.SendAsync(req, ct);
                if (!resp.IsSuccessStatusCode) return null;
                string body = await resp.Content.ReadAsStringAsync(ct);
                if (body.Length > 2 * 1024 * 1024) return null;
                long now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                _cachePut(cacheKey, body, now, now + ttlSec);
                return body;
            }
            catch
            {
                return null;
            }
        }
    }

    public static string ResolveLanguage(string? configured)
    {
        if (!string.IsNullOrWhiteSpace(configured) && !string.Equals(configured, "auto", StringComparison.OrdinalIgnoreCase))
            return configured.Trim();
        if (LocalizedStrings.IsChinese)
        {
            return "zh-CN";
        }
        return "en-US";
    }
}

/// <summary>
/// Public non-key IMDb suggestion autocomplete endpoint for live Fix Match search.
/// </summary>
public static class IMDbSuggestionClient
{
    public static async Task<IReadOnlyList<RatingsSearchCandidate>> SearchAsync(
        HttpClient http,
        string query,
        CancellationToken ct = default)
    {
        string trimmed = query?.Trim() ?? string.Empty;
        if (trimmed.Length < 2) return [];
        string url;
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var built = kernel.DispatchData("ratings_http.build_request", new
            {
                provider = "imdb_suggestion",
                query = trimmed,
            });
            url = built.GetProperty("url").GetString() ?? string.Empty;
        }
        else
        {
            url = $"https://v3.sg.media-imdb.com/suggestion/x/{Uri.EscapeDataString(trimmed.ToLowerInvariant())}.json";
        }
        try
        {
            using var resp = await http.GetAsync(url, ct);
            if (!resp.IsSuccessStatusCode) return [];
            string json = await resp.Content.ReadAsStringAsync(ct);
            return ParseJson(json);
        }
        catch
        {
            return [];
        }
    }

    public static IReadOnlyList<RatingsSearchCandidate> ParseJson(string json)
    {
        var list = new List<RatingsSearchCandidate>();
        try
        {
            var kernel = CoreKernelService.Shared;
            if (kernel.IsAvailable)
            {
                var parsed = kernel.DispatchData("ratings_http.parse_response", new
                {
                    provider = "imdb_suggestion",
                    body = json,
                });
                foreach (var row in parsed.GetProperty("items").EnumerateArray().Take(12))
                {
                    string? id = row.TryGetProperty("id", out var idEl) ? idEl.GetString() : null;
                    string? title = row.TryGetProperty("title", out var tEl) ? tEl.GetString() : null;
                    if (string.IsNullOrWhiteSpace(id) || string.IsNullOrWhiteSpace(title)) continue;
                    int? year = row.TryGetProperty("year", out var yEl) && yEl.ValueKind == JsonValueKind.Number ? yEl.GetInt32() : null;
                    string? qid = row.TryGetProperty("qid", out var qEl) && qEl.ValueKind == JsonValueKind.String ? qEl.GetString() : null;
                    string mediaType = qid is not null && qid.Contains("tv", StringComparison.OrdinalIgnoreCase) ? "tv" : "movie";
                    string? posterUrl = row.TryGetProperty("imageUrl", out var iu) && iu.ValueKind == JsonValueKind.String
                        ? RatingsUrlHelper.ValidateHttpsUrl(iu.GetString())
                        : null;
                    list.Add(new RatingsSearchCandidate(title.Trim(), year, mediaType, id.ToLowerInvariant(), null, posterUrl, null, "imdb"));
                }
                return list;
            }
            using var doc = JsonDocument.Parse(json);
            if (!doc.RootElement.TryGetProperty("d", out var arr) || arr.ValueKind != JsonValueKind.Array)
                return list;
            foreach (var row in arr.EnumerateArray().Take(12))
            {
                string? id = row.TryGetProperty("id", out var idEl) ? idEl.GetString() : null;
                if (id is null || !id.StartsWith("tt", StringComparison.OrdinalIgnoreCase)) continue;
                string? title = row.TryGetProperty("l", out var lEl) ? lEl.GetString() : null;
                if (string.IsNullOrWhiteSpace(title)) continue;
                int? year = row.TryGetProperty("y", out var yEl) && yEl.TryGetInt32(out int yv) ? yv : null;
                string? qid = row.TryGetProperty("qid", out var qEl) ? qEl.GetString() : null;
                string mediaType = qid is not null && qid.Contains("tv", StringComparison.OrdinalIgnoreCase) ? "tv" : "movie";
                string? posterUrl = null;
                if (row.TryGetProperty("i", out var imgEl) && imgEl.ValueKind == JsonValueKind.Object
                    && imgEl.TryGetProperty("imageUrl", out var iuEl))
                {
                    posterUrl = RatingsUrlHelper.ValidateHttpsUrl(iuEl.GetString());
                }
                list.Add(new RatingsSearchCandidate(title!.Trim(), year, mediaType, id.ToLowerInvariant(), null, posterUrl, null, "imdb"));
            }
        }
        catch { }
        return list;
    }
}

/// <summary>
/// Polite, zero-bypass Douban lookup client matching macOS <c>DoubanRatingsClient.swift</c>:
/// default OFF, 2.5s spacing, zero retries on 403/418/429/CAPTCHA/empty, 6-hour persistent circuit breaker.
/// </summary>
public sealed class DoubanPoliteClient
{
    public const string DefaultSuggestEndpoint = "https://movie.douban.com/j/subject_suggest";
    public static readonly long HitTtlSec = 30 * 24 * 3600;
    public static readonly long MissTtlSec = 24 * 3600;
    public static readonly long BlockedTtlSec = 6 * 3600;
    public static readonly TimeSpan MinSpacing = TimeSpan.FromSeconds(2.5);
    public const string BreakerCacheKey = "__douban_circuit_breaker__";

    private static readonly string[] CaptchaMarkers =
    [
        "sec.douban.com",
        "captcha",
        "异常请求",
        "<title>登录</title>",
    ];

    private readonly HttpClient _http;
    private readonly ISecretStore _secrets;
    private readonly Func<string, RatingsCacheDoubanRecord?> _getCache;
    private readonly Action<RatingsCacheDoubanRecord> _putCache;
    private readonly SemaphoreSlim _rateLock = new(1, 1);
    private DateTimeOffset _lastRequestUtc = DateTimeOffset.MinValue;

    public DoubanPoliteClient(
        HttpClient http,
        ISecretStore secrets,
        Func<string, RatingsCacheDoubanRecord?> getCache,
        Action<RatingsCacheDoubanRecord> putCache)
    {
        _http = http;
        _secrets = secrets;
        _getCache = getCache;
        _putCache = putCache;
    }

    public DateTimeOffset? GetBreakerUntil(DateTimeOffset? now = null)
    {
        long nowEpoch = (now ?? DateTimeOffset.UtcNow).ToUnixTimeSeconds();
        var rec = _getCache(BreakerCacheKey);
        if (rec is not null && string.Equals(rec.Status, "blocked", StringComparison.OrdinalIgnoreCase) && rec.ExpiresAtEpoch > nowEpoch)
        {
            return DateTimeOffset.FromUnixTimeSeconds(rec.ExpiresAtEpoch);
        }
        return null;
    }

    public async Task<DoubanLookupResult> LookupAsync(
        string normKey,
        string title,
        string? originalTitle,
        bool optInEnabled,
        string? customEndpointUrl = null,
        CancellationToken ct = default)
    {
        string searchUrl = RatingsUrlHelper.BuildDoubanSearchUrl(title, originalTitle);
        var now = DateTimeOffset.UtcNow;
        long nowEpoch = now.ToUnixTimeSeconds();

        var cached = _getCache(normKey);
        if (cached is not null && cached.ExpiresAtEpoch > nowEpoch)
        {
            return cached.Status switch
            {
                "hit" => new DoubanLookupResult("hit", cached.DoubanId, cached.Title, cached.Rating, cached.Votes, null, searchUrl),
                "blocked" => new DoubanLookupResult("blocked", null, null, null, null, DateTimeOffset.FromUnixTimeSeconds(cached.ExpiresAtEpoch), searchUrl),
                _ => new DoubanLookupResult("miss", null, null, null, null, null, searchUrl),
            };
        }

        if (!optInEnabled)
            return new DoubanLookupResult("disabled", null, null, null, null, null, searchUrl);

        var breakerUntil = GetBreakerUntil(now);
        if (breakerUntil is not null)
            return new DoubanLookupResult("blocked", null, null, null, null, breakerUntil, searchUrl);

        string query = !string.IsNullOrWhiteSpace(originalTitle) && RatingsUrlHelper.HasCjk(originalTitle!)
            ? originalTitle!.Trim()
            : title.Trim();
        string? validatedCustom = RatingsUrlHelper.ValidateHttpsUrl(customEndpointUrl);
        string? token = _secrets.Get(LocalSecretStore.DoubanTokenAccount);
        HttpRequestMessage req;
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var built = kernel.DispatchData("ratings_http.build_request", new
            {
                provider = "douban_suggest",
                query,
                doubanEndpoint = validatedCustom,
                doubanToken = validatedCustom is not null ? token : null,
            });
            req = new HttpRequestMessage(HttpMethod.Get, built.GetProperty("url").GetString()!);
            if (built.TryGetProperty("headers", out var hdrs) && hdrs.ValueKind == JsonValueKind.Object)
            {
                foreach (var h in hdrs.EnumerateObject()) req.Headers.TryAddWithoutValidation(h.Name, h.Value.GetString());
            }
        }
        else
        {
            string endpoint = validatedCustom ?? DefaultSuggestEndpoint;
            string requestUrl = $"{endpoint}{(endpoint.Contains('?') ? "&" : "?")}q={Uri.EscapeDataString(query)}";
            req = new HttpRequestMessage(HttpMethod.Get, requestUrl);
            req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            if (validatedCustom is not null && !string.IsNullOrEmpty(token))
            {
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            }
        }

        await _rateLock.WaitAsync(ct);
        try
        {
            var elapsed = DateTimeOffset.UtcNow - _lastRequestUtc;
            if (elapsed < MinSpacing)
            {
                await Task.Delay(MinSpacing - elapsed, ct);
            }
            _lastRequestUtc = DateTimeOffset.UtcNow;
        }
        finally
        {
            _rateLock.Release();
        }

        using (req)
        try
        {
            using var resp = await _http.SendAsync(req, ct);
            int code = (int)resp.StatusCode;
            if (code is 403 or 418 or 429)
            {
                return TripBreaker(normKey, searchUrl, nowEpoch);
            }
            if (!resp.IsSuccessStatusCode)
            {
                SaveMiss(normKey, nowEpoch);
                return new DoubanLookupResult("miss", null, null, null, null, null, searchUrl);
            }

            string body = await resp.Content.ReadAsStringAsync(ct);
            if (body.Length > 512 * 1024 || ContainsCaptchaMarker(body))
            {
                return TripBreaker(normKey, searchUrl, nowEpoch);
            }

            if (kernel.IsAvailable)
            {
                var pData = kernel.DispatchData("ratings_http.parse_response", new
                {
                    provider = "douban_suggest",
                    body,
                });
                if (pData.TryGetProperty("captchaDetected", out var cd) && cd.GetBoolean())
                {
                    return TripBreaker(normKey, searchUrl, nowEpoch);
                }
            }

            var parsed = ParseSuggestJson(body, query);
            if (parsed is null)
            {
                SaveMiss(normKey, nowEpoch);
                return new DoubanLookupResult("miss", null, null, null, null, null, searchUrl);
            }

            _putCache(new RatingsCacheDoubanRecord
            {
                NormKey = normKey,
                DoubanId = parsed.Value.Id,
                Title = parsed.Value.Title,
                Rating = parsed.Value.Rating,
                Votes = parsed.Value.Votes,
                Source = "api",
                Status = "hit",
                FetchedAtEpoch = nowEpoch,
                ExpiresAtEpoch = nowEpoch + HitTtlSec,
            });
            return new DoubanLookupResult("hit", parsed.Value.Id, parsed.Value.Title, parsed.Value.Rating, parsed.Value.Votes, null, searchUrl);
        }
        catch
        {
            SaveMiss(normKey, nowEpoch);
            return new DoubanLookupResult("miss", null, null, null, null, null, searchUrl);
        }
    }

    public static bool ContainsCaptchaMarker(string body) =>
        CaptchaMarkers.Any(m => body.Contains(m, StringComparison.OrdinalIgnoreCase));

    public static (string Id, string Title, double? Rating, long? Votes)? ParseSuggestJson(string json, string expectedTitle)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            if (doc.RootElement.ValueKind != JsonValueKind.Array || doc.RootElement.GetArrayLength() == 0)
                return null;
            JsonElement? best = null;
            foreach (var el in doc.RootElement.EnumerateArray())
            {
                string? title = el.TryGetProperty("title", out var t) ? t.GetString() : null;
                if (string.IsNullOrWhiteSpace(title)) continue;
                if (string.Equals(title.Trim(), expectedTitle.Trim(), StringComparison.OrdinalIgnoreCase))
                {
                    best = el;
                    break;
                }
                best ??= el;
            }
            if (best is not { } row) return null;
            string? id = row.TryGetProperty("id", out var idEl) ? idEl.GetString() : null;
            string titleOut = row.TryGetProperty("title", out var tEl) ? tEl.GetString() ?? expectedTitle : expectedTitle;
            if (string.IsNullOrWhiteSpace(id)) return null;
            double? rating = null;
            if (row.TryGetProperty("rating", out var rEl))
            {
                if (rEl.ValueKind == JsonValueKind.Number && rEl.TryGetDouble(out double rv) && rv > 0) rating = rv;
                else if (rEl.ValueKind == JsonValueKind.String && double.TryParse(rEl.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out double rsv) && rsv > 0) rating = rsv;
            }
            long? votes = row.TryGetProperty("votes", out var vEl) && vEl.TryGetInt64(out long vv) && vv >= 0 ? vv : null;
            return (id!.Trim(), titleOut.Trim(), rating, votes);
        }
        catch
        {
            return null;
        }
    }

    private DoubanLookupResult TripBreaker(string normKey, string searchUrl, long nowEpoch)
    {
        long untilEpoch = nowEpoch + BlockedTtlSec;
        _putCache(new RatingsCacheDoubanRecord
        {
            NormKey = BreakerCacheKey,
            Source = "breaker",
            Status = "blocked",
            FetchedAtEpoch = nowEpoch,
            ExpiresAtEpoch = untilEpoch,
        });
        _putCache(new RatingsCacheDoubanRecord
        {
            NormKey = normKey,
            Source = "api",
            Status = "blocked",
            FetchedAtEpoch = nowEpoch,
            ExpiresAtEpoch = untilEpoch,
        });
        return new DoubanLookupResult("blocked", null, null, null, null, DateTimeOffset.FromUnixTimeSeconds(untilEpoch), searchUrl);
    }

    private void SaveMiss(string normKey, long nowEpoch)
    {
        _putCache(new RatingsCacheDoubanRecord
        {
            NormKey = normKey,
            Source = "api",
            Status = "miss",
            FetchedAtEpoch = nowEpoch,
            ExpiresAtEpoch = nowEpoch + MissTtlSec,
        });
    }
}

/// <summary>
/// Streams <c>title.ratings.tsv.gz</c> from IMDb datasets with a strict 50 MB compressed cap.
/// </summary>
public static class IMDbDatasetDownloader
{
    public const string DefaultDatasetUrl = "https://datasets.imdbws.com/title.ratings.tsv.gz";
    public const long MaxCompressedBytes = 50L * 1024L * 1024L;
    public static readonly TimeSpan WeeklyRefreshInterval = TimeSpan.FromDays(7);

    public static bool IsWeeklyRefreshDue(string? lastCheckedIso, bool exists, DateTimeOffset? now = null)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("ratings_match.score_candidates", new
            {
                action = "weekly_refresh_due",
                exists,
                lastCheckedIso,
                nowEpoch = (now ?? DateTimeOffset.UtcNow).ToUnixTimeSeconds(),
            });
            return data.GetProperty("due").GetBoolean();
        }
        if (!exists) return true;
        if (string.IsNullOrWhiteSpace(lastCheckedIso)) return true;
        if (!DateTimeOffset.TryParse(lastCheckedIso, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var last))
            return true;
        return ((now ?? DateTimeOffset.UtcNow) - last) >= WeeklyRefreshInterval;
    }

    public static async Task<(bool Ok, string? GzPath, string? Etag, string? Error)> DownloadToTempAsync(
        HttpClient http,
        string tempDirectory,
        IProgress<double>? progress = null,
        CancellationToken ct = default)
    {
        Directory.CreateDirectory(tempDirectory);
        string target = Path.Combine(tempDirectory, $"title.ratings.{Guid.NewGuid():N}.tsv.gz");
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, DefaultDatasetUrl);
            using var resp = await http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
            if (!resp.IsSuccessStatusCode)
            {
                return (false, null, null, $"IMDb dataset returned HTTP {(int)resp.StatusCode}.");
            }
            long? expected = resp.Content.Headers.ContentLength;
            if (expected > MaxCompressedBytes)
            {
                return (false, null, null, "IMDb archive exceeded 50 MB safety limit.");
            }
            string? etag = resp.Headers.ETag?.Tag;

            await using var src = await resp.Content.ReadAsStreamAsync(ct);
            await using var dst = new FileStream(target, FileMode.Create, FileAccess.Write, FileShare.None);
            byte[] buffer = new byte[64 * 1024];
            long total = 0;
            int read;
            while ((read = await src.ReadAsync(buffer, ct)) > 0)
            {
                total += read;
                if (total > MaxCompressedBytes)
                {
                    dst.Close();
                    try { File.Delete(target); } catch { }
                    return (false, null, null, "IMDb archive exceeded 50 MB safety limit.");
                }
                await dst.WriteAsync(buffer.AsMemory(0, read), ct);
                if (expected is > 0)
                {
                    progress?.Report(Math.Clamp((double)total / expected.Value, 0.0, 1.0));
                }
            }
            progress?.Report(1.0);
            return (true, target, etag, null);
        }
        catch (Exception ex)
        {
            try { if (File.Exists(target)) File.Delete(target); } catch { }
            return (false, null, null, $"Download failed: {ex.Message}");
        }
    }
}
