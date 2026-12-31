using System.Globalization;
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
