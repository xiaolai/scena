using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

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
