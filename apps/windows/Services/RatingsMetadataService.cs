using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

public sealed record WatchProviderMapping(
    string CanonicalId,
    string DisplayName,
    string ScenaChannelPluginId,
    string SymbolKey,
    string[] HostSuffixes,
    string SearchHost,
    string SearchPath,
    string? SearchQueryKey,
    bool PathQueryAppend);

public sealed record WatchAvailabilityProvider(
    string Id,
    string Name,
    string OfferKind, // local | subscription | free | rent | buy
    string? ScenaChannelPluginId,
    string? SymbolKey,
    string? WebUrl)
{
    public string OfferLabel => OfferKind switch
    {
        "local" => LocalizedStrings.Get("history_localSource", "Local"),
        "free" => LocalizedStrings.Get("availability_offerFree", "Free"),
        "rent" => LocalizedStrings.Get("ratings_winRatingsmetadataserviceRent", "Rent"),
        "buy" => LocalizedStrings.Get("availability_offerBuy", "Buy"),
        _ => LocalizedStrings.Get("ratings_winRatingsmetadataserviceStream", "Stream"),
    };

    public string IconSlug => string.IsNullOrWhiteSpace(SymbolKey) ? string.Empty : SymbolKey!;
    public string DisplayChipText => $"{Name} · {OfferLabel}";
    public string A11yName => $"{Name} ({OfferLabel})";
}

public sealed record RatingsSearchCandidate(
    string Title,
    int? Year,
    string MediaType, // movie | tv
    string? ImdbId,
    long? TmdbId,
    string? PosterUrl,
    double? Rating,
    string Source) // imdb | tmdb
{
    public string DisplayLine
    {
        get
        {
            var parts = new List<string> { Title };
            if (Year is > 0) parts.Add($"({Year.Value})");
            parts.Add(MediaType == "tv" ? "TV" : "Movie");
            if (!string.IsNullOrWhiteSpace(ImdbId)) parts.Add(ImdbId!);
            if (TmdbId is > 0) parts.Add($"TMDb #{TmdbId.Value}");
            if (Rating is > 0) parts.Add($"★ {Rating.Value:0.0}");
            return string.Join(" · ", parts);
        }
    }
}

public sealed record DoubanLookupResult(
    string Status, // disabled | hit | miss | blocked
    string? DoubanId,
    string? Title,
    double? Rating,
    long? Votes,
    DateTimeOffset? BlockedUntil,
    string SearchUrl);

public sealed record ContextualRatingState(
    string Title,
    int? Year,
    string? ImdbId,
    double? ImdbRating,
    long? ImdbVotes,
    string? DoubanId,
    double? DoubanRating,
    long? DoubanVotes,
    string? DoubanSearchUrl,
    IReadOnlyList<WatchAvailabilityProvider> Providers)
{
    public bool HasImdb => !string.IsNullOrWhiteSpace(ImdbId) || ImdbRating is > 0;
    public bool HasDoubanScore => DoubanRating is > 0;

    public string ImdbPillLabel => ImdbRating is > 0
        ? ImdbRating.Value.ToString("0.0", CultureInfo.InvariantCulture)
        : "IMDb";

    public string ImdbTooltip
    {
        get
        {
            var parts = new List<string>();
            if (ImdbRating is > 0)
            {
                parts.Add($"IMDb {ImdbRating.Value:0.0}/10");
            }
            if (ImdbVotes is > 0)
            {
                parts.Add(LocalizedStrings.Format("ratings_winRatingsmetadataservice0Votes", "{0} votes", FormatVoteCount(ImdbVotes.Value)));
            }
            if (!string.IsNullOrWhiteSpace(ImdbId))
            {
                parts.Add(ImdbId!);
            }
            parts.Add(LocalizedStrings.Get("ratings_winRatingsmetadataserviceClickToOpenIn", "Click to open in IMDb channel"));
            return string.Join(" · ", parts);
        }
    }

    public string DoubanPillLabel => DoubanRating is > 0
        ? DoubanRating.Value.ToString("0.0", CultureInfo.InvariantCulture)
        : (LocalizedStrings.Get("ratings_doubanShort", "Douban"));

    public string DoubanTooltip
    {
        get
        {
            if (DoubanRating is > 0)
            {
                string votes = DoubanVotes is > 0 ? $" · {FormatVoteCount(DoubanVotes.Value)}" : string.Empty;
                return $"{LocalizedStrings.Get("inspector_ratingDouban", "Douban")} {DoubanRating.Value:0.0}/10{votes}";
            }
            return LocalizedStrings.Get("ratings_winRatingsmetadataserviceSearchThisTitleOn", "Search this title on Douban");
        }
    }

    public string ImdbTargetUrl => !string.IsNullOrWhiteSpace(ImdbId)
        ? $"https://www.imdb.com/title/{ImdbId!.Trim().ToLowerInvariant()}/"
        : $"https://www.imdb.com/find/?q={Uri.EscapeDataString(Title)}";

    public string DoubanTargetUrl => !string.IsNullOrWhiteSpace(DoubanId)
        ? $"https://movie.douban.com/subject/{DoubanId!.Trim()}/"
        : (!string.IsNullOrWhiteSpace(DoubanSearchUrl)
            ? DoubanSearchUrl!
            : RatingsUrlHelper.BuildDoubanSearchUrl(Title, null));

    public static string FormatVoteCount(long votes)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("ratings_match.score_candidates", new { action = "format_votes", votes });
            return data.GetProperty("formatted").GetString() ?? "0";
        }
        if (votes >= 1_000_000) return $"{votes / 1_000_000.0:0.0}M";
        if (votes >= 1_000) return $"{votes / 1_000.0:0.#}K";
        return votes.ToString("N0", CultureInfo.InvariantCulture);
    }
}

public sealed record WebChannelWatchProviderRaw(string Name, string Offer, string? Href);

public sealed record WebChannelMediaIdentity(
    string Kind, // movie | tv
    string Title,
    string? OriginalTitle,
    string? ShowTitle,
    int? Year,
    string? ImdbId,
    string? DoubanId,
    string CanonicalUrl,
    bool IsCnChannel,
    string Source,
    IReadOnlyList<WebChannelWatchProviderRaw> WatchProviders);

public static class RatingsUrlHelper
{
    private static readonly Regex ImdbIdRegex = new(@"\b(tt\d{5,12})\b", RegexOptions.IgnoreCase | RegexOptions.Compiled);

    public static string? ExtractImdbId(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("ratings_match.normalize_identity", new { rawId = raw, url = raw });
            return data.TryGetProperty("imdbId", out var id) && id.ValueKind == JsonValueKind.String
                ? id.GetString()
                : null;
        }
        var match = ImdbIdRegex.Match(raw);
        return match.Success ? match.Groups[1].Value.ToLowerInvariant() : null;
    }

    public static string? ValidateHttpsUrl(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        if (!Uri.TryCreate(raw.Trim(), UriKind.Absolute, out var uri)) return null;
        if (!string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)) return null;
        return uri.AbsoluteUri;
    }

    public static string BuildDoubanSearchUrl(string title, string? originalTitle)
    {
        string q = !string.IsNullOrWhiteSpace(originalTitle) && HasCjk(originalTitle!)
            ? originalTitle!.Trim()
            : title.Trim();
        return $"https://search.douban.com/subject_search?search_text={Uri.EscapeDataString(q)}";
    }

    public static bool HasCjk(string text)
    {
        foreach (char c in text)
        {
            if (c is >= '\u4E00' and <= '\u9FFF' or >= '\u3400' and <= '\u4DBF')
            {
                return true;
            }
        }
        return false;
    }

    public static string NormalizeSubjectKey(string title, int? year, string kind = "movie")
    {
        var sb = new StringBuilder();
        foreach (char c in title.Trim().ToLowerInvariant())
        {
            if (char.IsLetterOrDigit(c)) sb.Append(c);
            else if (sb.Length > 0 && sb[^1] != ' ') sb.Append(' ');
        }
        string clean = sb.ToString().Trim();
        string y = year is > 1880 and < 2200 ? year.Value.ToString(CultureInfo.InvariantCulture) : "0";
        return $"{kind.ToLowerInvariant()}:{clean}:{y}";
    }
}

/// <summary>
/// Exact C# port of macOS <c>StreamingProviderMapper</c> (<c>WatchAvailability.swift</c>)
/// mapping streaming provider names to Scena built-in/bundled channels and deep-link search URLs.
/// </summary>
public static class StreamingProviderMapper
{
    public static readonly WatchProviderMapping[] KnownMappings =
    [
        new("netflix", "Netflix", "com.scenaplayer.plugin.netflix", "netflix", ["netflix.com"], "www.netflix.com", "/search", "q", false),
        new("appletv", "Apple TV+", "com.scenaplayer.plugin.appletv", "appletv", ["tv.apple.com"], "tv.apple.com", "/search", "term", false),
        new("disneyplus", "Disney+", "com.scenaplayer.plugin.disneyplus", "disneyplus", ["disneyplus.com"], "www.disneyplus.com", "/search", null, false),
        new("paramountplus", "Paramount+", "com.scenaplayer.plugin.paramountplus", "paramountplus", ["paramountplus.com"], "www.paramountplus.com", "/search/", null, false),
        new("crunchyroll", "Crunchyroll", "com.scenaplayer.plugin.crunchyroll", "crunchyroll", ["crunchyroll.com"], "www.crunchyroll.com", "/search", "q", false),
        new("hulu", "Hulu", "com.scenaplayer.plugin.hulu", "hulu", ["hulu.com"], "www.hulu.com", "/search", "q", false),
        new("max", "Max", "com.scenaplayer.plugin.max", "max", ["max.com", "hbomax.com"], "play.max.com", "/search", null, false),
        new("primevideo", "Prime Video", "com.scenaplayer.plugin.primevideo", "primevideo", ["primevideo.com", "amazonvideo.com", "amazon.com"], "www.primevideo.com", "/search/ref=atv_nb_sr", "phrase", false),
        new("youtube", "YouTube", "com.scenaplayer.plugin.youtube", "youtube", ["youtube.com", "youtu.be"], "www.youtube.com", "/results", "search_query", false),
        new("bilibili", "Bilibili", "com.scenaplayer.plugin.bilibili", "bilibili", ["bilibili.com"], "search.bilibili.com", "/all", "keyword", false),
        new("iqiyi", "iQIYI", "com.scenaplayer.plugin.iqiyi", "iqiyi", ["iqiyi.com"], "so.iqiyi.com", "/so/q_", null, true),
        new("tencent-video", "Tencent Video", "com.scenaplayer.plugin.tencentvideo", "tencent-video", ["v.qq.com", "wetv.vip"], "v.qq.com", "/x/search/", "q", false),
        new("youku", "Youku", "com.scenaplayer.plugin.youku", "youku", ["youku.com"], "so.youku.com", "/search_video/q_", null, true),
        new("mgtv", "Mango TV", "com.scenaplayer.plugin.mgtv", "mgtv", ["mgtv.com"], "so.mgtv.com", "/so", "k", false),
    ];

    private static readonly (string Pattern, string CanonicalId, bool WordBoundary)[] Aliases =
    [
        ("netflix", "netflix", false),
        ("apple tv+", "appletv", false),
        ("apple tv plus", "appletv", false),
        ("apple tv", "appletv", false),
        ("disney+", "disneyplus", false),
        ("disney plus", "disneyplus", false),
        ("paramount+", "paramountplus", false),
        ("paramount plus", "paramountplus", false),
        ("crunchyroll", "crunchyroll", false),
        ("hulu", "hulu", false),
        ("hbo max", "max", false),
        ("max", "max", true),
        ("amazon prime video", "primevideo", false),
        ("prime video", "primevideo", false),
        ("amazon video", "primevideo", false),
        ("youtube", "youtube", false),
        ("bilibili", "bilibili", false),
        ("哔哩哔哩", "bilibili", false),
        ("iqiyi", "iqiyi", false),
        ("爱奇艺", "iqiyi", false),
        ("tencent video", "tencent-video", false),
        ("wetv", "tencent-video", false),
        ("腾讯视频", "tencent-video", false),
        ("youku", "youku", false),
        ("优酷", "youku", false),
        ("mango tv", "mgtv", false),
        ("mgtv", "mgtv", false),
        ("芒果tv", "mgtv", false),
        ("芒果 tv", "mgtv", false),
    ];

    public static string DefaultRegionCode()
    {
        try
        {
            var ri = new RegionInfo(CultureInfo.CurrentCulture.Name);
            return SanitizeRegionCode(ri.TwoLetterISORegionName);
        }
        catch
        {
            return "US";
        }
    }

    public static string SanitizeRegionCode(string? raw)
    {
        string upper = (raw ?? string.Empty).Trim().ToUpperInvariant();
        return upper.Length == 2 && upper.All(char.IsAsciiLetter) ? upper : "US";
    }

    public static WatchProviderMapping? FindMapping(string? rawName)
    {
        if (string.IsNullOrWhiteSpace(rawName)) return null;
        string normalized = string.Join(' ', rawName.Normalize(NormalizationForm.FormKC).ToLowerInvariant()
            .Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        foreach (var (pattern, canonicalId, wordBoundary) in Aliases)
        {
            bool hit = wordBoundary
                ? normalized.Split([' ', '-', '_', '/', ':'], StringSplitOptions.RemoveEmptyEntries).Contains(pattern, StringComparer.Ordinal)
                : normalized.Contains(pattern, StringComparison.Ordinal);
            if (hit)
            {
                return KnownMappings.FirstOrDefault(m => m.CanonicalId == canonicalId);
            }
        }
        return null;
    }

    public static string BuildSearchUrl(WatchProviderMapping mapping, string? title)
    {
        string cleaned = (title ?? string.Empty).Trim();
        string path = mapping.PathQueryAppend && cleaned.Length > 0
            ? mapping.SearchPath + Uri.EscapeDataString(cleaned)
            : mapping.SearchPath;
        if (!string.IsNullOrEmpty(mapping.SearchQueryKey) && cleaned.Length > 0)
        {
            return $"https://{mapping.SearchHost}{path}?{mapping.SearchQueryKey}={Uri.EscapeDataString(cleaned)}";
        }
        return $"https://{mapping.SearchHost}{path}";
    }

    public static WatchAvailabilityProvider MapRawProvider(string rawName, string offerKind, string? title, string? rawUrl = null)
    {
        string cleanedName = rawName.Trim();
        string normalizedOffer = offerKind is "local" or "subscription" or "free" or "rent" or "buy" ? offerKind : "subscription";
        string? safeRaw = RatingsUrlHelper.ValidateHttpsUrl(rawUrl);
        var mapping = FindMapping(cleanedName);
        if (mapping is not null)
        {
            bool directMatches = safeRaw is not null
                && Uri.TryCreate(safeRaw, UriKind.Absolute, out var uri)
                && mapping.HostSuffixes.Any(s => string.Equals(uri.Host, s, StringComparison.OrdinalIgnoreCase)
                    || uri.Host.EndsWith("." + s, StringComparison.OrdinalIgnoreCase));
            string resolved = directMatches ? safeRaw! : BuildSearchUrl(mapping, title);
            return new WatchAvailabilityProvider(
                $"{mapping.CanonicalId}-{normalizedOffer}",
                mapping.DisplayName,
                normalizedOffer,
                mapping.ScenaChannelPluginId,
                mapping.SymbolKey,
                resolved);
        }
        string slug = Regex.Replace(cleanedName.ToLowerInvariant(), @"[^a-z0-9]+", "-").Trim('-');
        return new WatchAvailabilityProvider(
            $"{(slug.Length == 0 ? "provider" : slug)}-{normalizedOffer}",
            cleanedName,
            normalizedOffer,
            null,
            null,
            safeRaw);
    }

    private static int OfferRank(string kind) => kind switch
    {
        "local" => 0,
        "subscription" => 1,
        "free" => 2,
        "rent" => 3,
        "buy" => 4,
        _ => 5,
    };

    public static IReadOnlyList<WatchAvailabilityProvider> DeduplicateAndSort(IEnumerable<WatchAvailabilityProvider> providers)
    {
        var best = new Dictionary<string, WatchAvailabilityProvider>(StringComparer.OrdinalIgnoreCase);
        foreach (var p in providers)
        {
            string key = p.SymbolKey ?? p.Name.ToLowerInvariant();
            if (!best.TryGetValue(key, out var existing) || OfferRank(p.OfferKind) < OfferRank(existing.OfferKind))
            {
                best[key] = p;
            }
        }
        return best.Values
            .OrderBy(p => OfferRank(p.OfferKind))
            .ThenBy(p => p.Name, StringComparer.OrdinalIgnoreCase)
            .ToList();
    }
}

/// <summary>
/// Port of macOS <c>WebChannelMediaIdentityParser</c> + read-only DOM observer script for WebView2.
/// </summary>
public static class WebChannelMediaIdentityParser
{
    public const int MaxPayloadBytes = 64 * 1024;
    public const int MaxJsonLdBlockBytes = 16 * 1024;
    public const int MaxJsonLdBlocks = 8;

    private static readonly string[] DetailMarkers = ["/title/", "/detail/", "/movies/", "/series/", "/show/", "/watch/"];
    private static readonly HashSet<string> GenericTitles = new(StringComparer.OrdinalIgnoreCase)
    {
        "netflix", "home", "browse", "sign in", "prime video", "amazon prime video", "home - netflix", "browse - netflix", "imdb", "youtube", "bilibili"
    };
    private static readonly string[] SiteSuffixes =
    [
        " - Netflix Official Site", " | Netflix", " - Netflix", " - Prime Video", " | Prime Video",
        " - IMDb", " - YouTube", " - bilibili", " - 哔哩哔哩", " - 爱奇艺", " - iQIYI", " - Apple TV+"
    ];
    private static readonly Regex TrailingYearRegex = new(@"\s*[\(（]((?:18|19|20)\d{2})[\)）]\s*$", RegexOptions.Compiled);

    public static bool IsEligibleRoute(string url, ChannelInfo channel)
    {
        if (channel.Section is ChannelSection.Listening or ChannelSection.Reading) return false;
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || !string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase))
            return false;
        string lowerPath = uri.AbsolutePath.ToLowerInvariant();
        if (channel.Descriptor.HistoryPatterns.Any(p => lowerPath.Contains(p.ToLowerInvariant(), StringComparison.Ordinal)))
            return true;
        if ((uri.Host.Equals("netflix.com", StringComparison.OrdinalIgnoreCase) || uri.Host.EndsWith(".netflix.com", StringComparison.OrdinalIgnoreCase))
            && uri.Query.Contains("jbv=", StringComparison.OrdinalIgnoreCase))
            return true;
        return DetailMarkers.Any(m => lowerPath.Contains(m, StringComparison.Ordinal));
    }

    public static WebChannelMediaIdentity? Parse(string rawJson, ChannelInfo channel, string currentUrl)
    {
        if (channel.Section is ChannelSection.Listening or ChannelSection.Reading) return null;
        if (string.IsNullOrWhiteSpace(rawJson) || Encoding.UTF8.GetByteCount(rawJson) > MaxPayloadBytes) return null;

        try
        {
            using var doc = JsonDocument.Parse(rawJson);
            var root = doc.RootElement;
            string pageUrl = RatingsUrlHelper.ValidateHttpsUrl(GetString(root, "href")) ?? currentUrl;
            if (!Uri.TryCreate(pageUrl, UriKind.Absolute, out var pageUri) || !string.Equals(pageUri.Scheme, "https", StringComparison.OrdinalIgnoreCase))
                return null;

            bool isCn = string.Equals(channel.Category, "cn", StringComparison.OrdinalIgnoreCase);
            string? urlImdb = ExtractImdbFromHost(pageUri);
            var domProviders = ParseProviders(root, pageUri);

            // 1. JSON-LD blocks (Movie / TVSeries / TVSeason / TVEpisode)
            if (root.TryGetProperty("jsonLDBlocks", out var blocksEl) && blocksEl.ValueKind == JsonValueKind.Array)
            {
                int seen = 0;
                foreach (var block in blocksEl.EnumerateArray())
                {
                    if (seen++ >= MaxJsonLdBlocks) break;
                    string? rawBlock = block.GetString();
                    if (string.IsNullOrWhiteSpace(rawBlock) || Encoding.UTF8.GetByteCount(rawBlock) > MaxJsonLdBlockBytes) continue;
                    try
                    {
                        using var ldDoc = JsonDocument.Parse(rawBlock);
                        var hit = FindJsonLdMediaHit(ldDoc.RootElement, 0);
                        if (hit is not null)
                        {
                            return hit with
                            {
                                ImdbId = hit.ImdbId ?? urlImdb,
                                CanonicalUrl = pageUrl,
                                IsCnChannel = isCn,
                                WatchProviders = domProviders,
                            };
                        }
                    }
                    catch
                    {
                        // Skip malformed JSON-LD script block.
                    }
                }
            }

            // 2. Fallback to DOM / OG / document title strictly on eligible watch/detail routes
            if (!IsEligibleRoute(pageUrl, channel)) return null;

            string? chosen = CleanCandidate(GetString(root, "domTitle"), channel.Name)
                ?? CleanCandidate(GetString(root, "ogTitle"), channel.Name)
                ?? CleanCandidate(GetString(root, "metaTitle"), channel.Name)
                ?? CleanCandidate(GetString(root, "documentTitle"), channel.Name)
                ?? CleanCandidate(GetString(root, "mediaSessionTitle"), channel.Name);
            if (string.IsNullOrWhiteSpace(chosen)) return null;

            var (stripped, yearFromTitle) = ExtractTrailingYear(chosen!);
            if (string.IsNullOrWhiteSpace(stripped) || GenericTitles.Contains(stripped)) return null;

            int? domYear = root.TryGetProperty("domYear", out var dy) && dy.TryGetInt32(out int yv) && yv is >= 1888 and <= 2035 ? yv : null;
            string ogType = (GetString(root, "ogType") ?? string.Empty).ToLowerInvariant();
            string hint = (GetString(root, "domMediaTypeHint") ?? string.Empty).ToLowerInvariant();
            string kind = (hint == "tv" || ogType.Contains("tv") || ogType.Contains("series") || ogType.Contains("episode")) ? "tv" : "movie";
            string source = string.IsNullOrWhiteSpace(GetString(root, "domTitle")) && !string.IsNullOrWhiteSpace(GetString(root, "ogTitle")) ? "og" : "title";

            return new WebChannelMediaIdentity(
                kind,
                stripped,
                null,
                kind == "tv" ? stripped : null,
                domYear ?? yearFromTitle,
                urlImdb,
                null,
                pageUrl,
                isCn,
                source,
                domProviders);
        }
        catch
        {
            return null;
        }
    }

    public static string BuildMediaIdentityScript() =>
        """
        (() => {
          if (window.__scenaIdentityInstalled) return;
          window.__scenaIdentityInstalled = true;
          function collectProviders() {
            const out = [];
            try {
              const seen = new Set();
              const nodes = document.querySelectorAll('a[href*="/title/"], a[data-testid*="watch"], [data-testid*="watch-option"] a, .watch-options a');
              for (const el of nodes) {
                if (out.length >= 16) break;
                const label = (el.getAttribute('aria-label') || el.textContent || '').trim().replace(/\s+/g, ' ');
                if (!label || label.length > 48 || seen.has(label.toLowerCase())) continue;
                const lower = label.toLowerCase();
                if (lower.includes('watchlist') || lower.includes('sign in') || lower.includes('trailer')) continue;
                let offer = 'subscription';
                if (lower.includes('free')) offer = 'free';
                else if (lower.includes('rent')) offer = 'rent';
                else if (lower.includes('buy')) offer = 'buy';
                seen.add(lower);
                out.push({ name: label, offer, href: el.href || null });
              }
            } catch (_) {}
            return out;
          }
          function collect() {
            try {
              const blocks = [];
              const scripts = document.querySelectorAll('script[type="application/ld+json"]');
              for (let i = 0; i < scripts.length && blocks.length < 8; i++) {
                const txt = scripts[i].textContent || '';
                if (txt.length > 0 && txt.length <= 16384) blocks.push(txt);
              }
              const ogTitle = document.querySelector('meta[property="og:title"]')?.content || null;
              const ogType = document.querySelector('meta[property="og:type"]')?.content || null;
              const ogImage = document.querySelector('meta[property="og:image"]')?.content || null;
              const metaTitle = document.querySelector('meta[name="title"]')?.content || null;
              const ms = navigator.mediaSession && navigator.mediaSession.metadata;
              const domTitleEl = document.querySelector('[data-uia="video-title"] h4, [data-uia="video-title"], .atvwebplayersdk-title-text, h1[data-testid="hero__pageTitle"] span, h1.video-title');
              const domTitle = domTitleEl ? (domTitleEl.textContent || '').trim() : null;
              const payload = {
                type: 'mediaIdentity',
                href: location.href,
                jsonLDBlocks: blocks,
                ogTitle, ogType, ogImage, metaTitle,
                documentTitle: document.title || '',
                mediaSessionTitle: ms ? (ms.title || null) : null,
                domTitle,
                domWatchProviders: collectProviders()
              };
              if (window.chrome && window.chrome.webview) {
                window.chrome.webview.postMessage(JSON.stringify(payload));
              }
            } catch (_) {}
          }
          window.__scenaReportIdentity = collect;
          let timer = null;
          function schedule() { clearTimeout(timer); timer = setTimeout(collect, 450); }
          window.addEventListener('load', schedule);
          window.addEventListener('popstate', schedule);
          if (document.documentElement) {
            const obs = new MutationObserver(() => schedule());
            obs.observe(document.documentElement, { childList: true, subtree: true });
          }
          schedule();
        })();
        """;

    private static WebChannelMediaIdentity? FindJsonLdMediaHit(JsonElement node, int depth)
    {
        if (depth > 4) return null;
        if (node.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in node.EnumerateArray())
            {
                var hit = FindJsonLdMediaHit(item, depth + 1);
                if (hit is not null) return hit;
            }
            return null;
        }
        if (node.ValueKind != JsonValueKind.Object) return null;

        var types = ExtractTypes(node);
        string? matched = types.FirstOrDefault(t => t is "movie" or "tvseries" or "tvseason" or "tvepisode");
        if (matched is not null)
        {
            var (imdb, douban) = ExtractSameAsIds(node);
            if (matched == "tvepisode" && node.TryGetProperty("partOfSeries", out var series) && series.ValueKind == JsonValueKind.Object)
            {
                var (sImdb, sDouban) = ExtractSameAsIds(series);
                string? rawSeries = GetString(series, "name") ?? GetString(node, "name");
                if (string.IsNullOrWhiteSpace(rawSeries)) return null;
                var (clean, yearFromTitle) = ExtractTrailingYear(StripSuffixes(rawSeries!, string.Empty));
                return new WebChannelMediaIdentity(
                    "tv", clean, GetString(series, "alternateName"), clean,
                    ExtractYear(series) ?? ExtractYear(node) ?? yearFromTitle,
                    sImdb ?? imdb, sDouban ?? douban, string.Empty, false, "json-ld", []);
            }
            string? rawName = GetString(node, "name");
            if (string.IsNullOrWhiteSpace(rawName)) return null;
            var (title, titleYear) = ExtractTrailingYear(StripSuffixes(rawName!, string.Empty));
            bool isTv = matched is "tvseries" or "tvseason";
            return new WebChannelMediaIdentity(
                isTv ? "tv" : "movie", title, GetString(node, "alternateName"), isTv ? title : null,
                ExtractYear(node) ?? titleYear, imdb, douban, string.Empty, false, "json-ld", []);
        }

        if (node.TryGetProperty("@graph", out var graph))
        {
            return FindJsonLdMediaHit(graph, depth + 1);
        }
        return null;
    }

    private static List<string> ExtractTypes(JsonElement obj)
    {
        var list = new List<string>();
        if (!obj.TryGetProperty("@type", out var t)) return list;
        if (t.ValueKind == JsonValueKind.String && t.GetString() is { } s) list.Add(s.Trim().ToLowerInvariant());
        else if (t.ValueKind == JsonValueKind.Array)
        {
            foreach (var el in t.EnumerateArray())
                if (el.GetString() is { } item) list.Add(item.Trim().ToLowerInvariant());
        }
        return list;
    }

    private static (string? Imdb, string? Douban) ExtractSameAsIds(JsonElement obj)
    {
        string? imdb = null;
        string? douban = null;
        if (!obj.TryGetProperty("sameAs", out var sa)) return (null, null);
        IEnumerable<string?> candidates = sa.ValueKind == JsonValueKind.String
            ? [sa.GetString()]
            : sa.ValueKind == JsonValueKind.Array
                ? sa.EnumerateArray().Select(e => e.ValueKind == JsonValueKind.String ? e.GetString() : null)
                : [];
        foreach (string? raw in candidates)
        {
            string? valid = RatingsUrlHelper.ValidateHttpsUrl(raw);
            if (valid is null || !Uri.TryCreate(valid, UriKind.Absolute, out var uri)) continue;
            imdb ??= ExtractImdbFromHost(uri);
            if (douban is null && uri.Host.Equals("movie.douban.com", StringComparison.OrdinalIgnoreCase))
            {
                var m = Regex.Match(uri.AbsolutePath, @"/subject/(\d{5,12})");
                if (m.Success) douban = m.Groups[1].Value;
            }
        }
        return (imdb, douban);
    }

    private static string? ExtractImdbFromHost(Uri uri)
    {
        string host = uri.Host.ToLowerInvariant();
        if (host is not ("imdb.com" or "www.imdb.com" or "m.imdb.com")) return null;
        var m = Regex.Match(uri.AbsolutePath, @"/title/(tt\d{5,12})", RegexOptions.IgnoreCase);
        return m.Success ? m.Groups[1].Value.ToLowerInvariant() : null;
    }

    private static int? ExtractYear(JsonElement obj)
    {
        foreach (string key in new[] { "datePublished", "startDate", "copyrightYear" })
        {
            if (!obj.TryGetProperty(key, out var val)) continue;
            if (val.ValueKind == JsonValueKind.Number && val.TryGetInt32(out int num) && num is >= 1888 and <= 2200) return num;
            if (val.ValueKind == JsonValueKind.String && val.GetString() is { Length: >= 4 } str
                && int.TryParse(str[..4], NumberStyles.None, CultureInfo.InvariantCulture, out int y) && y is >= 1888 and <= 2200)
                return y;
        }
        return null;
    }

    private static IReadOnlyList<WebChannelWatchProviderRaw> ParseProviders(JsonElement root, Uri pageUri)
    {
        var result = new List<WebChannelWatchProviderRaw>();
        if (!root.TryGetProperty("domWatchProviders", out var arr) || arr.ValueKind != JsonValueKind.Array) return result;
        bool isImdb = pageUri.Host.Contains("imdb.com", StringComparison.OrdinalIgnoreCase);
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var item in arr.EnumerateArray().Take(20))
        {
            string? name = GetString(item, "name")?.Trim();
            if (string.IsNullOrWhiteSpace(name) || name.Length > 48 || name.Contains('\n') || name.Contains('\r')) continue;
            string lower = name.ToLowerInvariant();
            if (lower.Contains("watchlist") || lower.Contains("sign in") || lower.Contains("trailer")) continue;
            string offer = (GetString(item, "offer") ?? "subscription").Trim().ToLowerInvariant();
            if (offer is not ("subscription" or "free" or "rent" or "buy")) offer = "subscription";
            if (!seen.Add($"{name}|{offer}")) continue;
            string? rawHref = GetString(item, "href")?.Trim();
            string? safeHref = null;
            if (!string.IsNullOrWhiteSpace(rawHref))
            {
                if (rawHref.StartsWith('/') && isImdb)
                    safeHref = RatingsUrlHelper.ValidateHttpsUrl(new Uri(pageUri, rawHref).AbsoluteUri);
                else
                    safeHref = RatingsUrlHelper.ValidateHttpsUrl(rawHref);
            }
            result.Add(new WebChannelWatchProviderRaw(name, offer, safeHref));
        }
        return result;
    }

    private static string? CleanCandidate(string? raw, string channelName)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        string collapsed = string.Join(' ', raw.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        if (GenericTitles.Contains(collapsed)) return null;
        string stripped = StripSuffixes(collapsed, channelName);
        if (string.IsNullOrWhiteSpace(stripped) || string.Equals(stripped, channelName, StringComparison.OrdinalIgnoreCase) || GenericTitles.Contains(stripped))
            return null;
        return stripped;
    }

    public static string StripSuffixes(string text, string channelName)
    {
        string result = text.Trim();
        foreach (string suffix in SiteSuffixes)
        {
            if (result.EndsWith(suffix, StringComparison.OrdinalIgnoreCase))
            {
                result = result[..^suffix.Length].Trim();
            }
        }
        if (!string.IsNullOrWhiteSpace(channelName))
        {
            foreach (string sep in new[] { " - ", " | ", " · " })
            {
                string tail = sep + channelName;
                if (result.EndsWith(tail, StringComparison.OrdinalIgnoreCase))
                    result = result[..^tail.Length].Trim();
            }
        }
        if (result.StartsWith("Watch ", StringComparison.OrdinalIgnoreCase) && result.Length > 6)
            result = result[6..].Trim();
        return result;
    }

    public static (string Title, int? Year) ExtractTrailingYear(string raw)
    {
        var m = TrailingYearRegex.Match(raw);
        if (!m.Success) return (raw.Trim(), null);
        int year = int.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture);
        string stripped = raw[..m.Index].Trim();
        return (stripped.Length == 0 ? raw.Trim() : stripped, year);
    }

    private static string? GetString(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out var prop) && prop.ValueKind == JsonValueKind.String ? prop.GetString() : null;
}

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
            $"/3/search/{type}",
            $"query={Uri.EscapeDataString(trimmed)}&language={Uri.EscapeDataString(lang)}&include_adult=false"
                + (year is > 1888 ? $"&{(type == "movie" ? "year" : "first_air_date_year")}={year.Value}" : string.Empty),
            secret,
            cacheKey,
            MetadataTtlSec,
            ct);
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
            $"/3/{type}/{tmdbId}",
            $"language={Uri.EscapeDataString(lang)}&append_to_response=external_ids",
            secret,
            $"detail:{type}:{tmdbId}:{lang}",
            MetadataTtlSec,
            ct);
        if (string.IsNullOrWhiteSpace(json)) return (null, null, null);
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            string? imdb = root.TryGetProperty("external_ids", out var ext) && ext.TryGetProperty("imdb_id", out var iid)
                ? RatingsUrlHelper.ExtractImdbId(iid.GetString())
                : null;
            string? poster = root.TryGetProperty("poster_path", out var pp) && pp.GetString() is { Length: > 0 } p
                && p.StartsWith('/') && !p.Contains("..")
                ? ImageBase + p
                : null;
            double? rating = root.TryGetProperty("vote_average", out var va) && va.TryGetDouble(out double dv) && dv > 0 ? dv : null;
            return (imdb, poster, rating);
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
            $"/3/{type}/{tmdbId}/watch/providers",
            string.Empty,
            secret,
            $"providers:{type}:{tmdbId}:{region}",
            WatchProvidersTtlSec,
            ct);
        if (string.IsNullOrWhiteSpace(json)) return [];
        return ParseWatchProvidersJson(json, region, title);
    }

    public static IReadOnlyList<RatingsSearchCandidate> ParseSearchJson(string json, string mediaType)
    {
        var list = new List<RatingsSearchCandidate>();
        try
        {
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
            using var doc = JsonDocument.Parse(json);
            if (!doc.RootElement.TryGetProperty("results", out var results) || !results.TryGetProperty(regionCode, out var reg))
                return providers;
            string? link = reg.TryGetProperty("link", out var l) ? l.GetString() : null;
            foreach (var (bucket, offer) in new[] { ("flatrate", "subscription"), ("free", "free"), ("ads", "free"), ("rent", "rent"), ("buy", "buy") })
            {
                if (!reg.TryGetProperty(bucket, out var arr) || arr.ValueKind != JsonValueKind.Array) continue;
                foreach (var p in arr.EnumerateArray())
                {
                    string? name = p.TryGetProperty("provider_name", out var pn) ? pn.GetString() : null;
                    if (!string.IsNullOrWhiteSpace(name))
                    {
                        providers.Add(StreamingProviderMapper.MapRawProvider(name!, offer, title, link));
                    }
                }
            }
        }
        catch { }
        return StreamingProviderMapper.DeduplicateAndSort(providers);
    }

    private async Task<string?> FetchCachedJsonAsync(
        string path,
        string queryWithoutKey,
        string secret,
        string cacheKey,
        long ttlSec,
        CancellationToken ct)
    {
        string? cached = _cacheGet(cacheKey);
        if (!string.IsNullOrWhiteSpace(cached)) return cached;

        bool isBearer = secret.Contains('.') && secret.Length > 40;
        string url = isBearer
            ? $"{ApiBase}{path}{(string.IsNullOrEmpty(queryWithoutKey) ? string.Empty : "?" + queryWithoutKey)}"
            : $"{ApiBase}{path}?api_key={Uri.EscapeDataString(secret)}{(string.IsNullOrEmpty(queryWithoutKey) ? string.Empty : "&" + queryWithoutKey)}";

        using var req = new HttpRequestMessage(HttpMethod.Get, url);
        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        if (isBearer)
        {
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", secret);
        }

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
        string safe = Uri.EscapeDataString(trimmed.ToLowerInvariant());
        string url = $"https://v3.sg.media-imdb.com/suggestion/x/{safe}.json";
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
        string endpoint = validatedCustom ?? DefaultSuggestEndpoint;
        string requestUrl = $"{endpoint}{(endpoint.Contains('?') ? "&" : "?")}q={Uri.EscapeDataString(query)}";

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

        using var req = new HttpRequestMessage(HttpMethod.Get, requestUrl);
        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        // Only send the bearer token to an explicitly configured custom HTTPS endpoint, never to movie.douban.com.
        string? token = _secrets.Get(LocalSecretStore.DoubanTokenAccount);
        if (validatedCustom is not null && !string.IsNullOrEmpty(token))
        {
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        }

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
