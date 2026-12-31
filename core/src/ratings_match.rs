use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::{current_utc_epoch, days_from_civil, extract_imdb_id, validated_https_url, CoreError};

const WEEKLY_REFRESH_SECONDS: i64 = 7 * 24 * 3600;
const LATIN_LEADING_ARTICLES: [&str; 3] = ["the ", "a ", "an "];
const SITE_SUFFIXES: [&str; 10] = [
    " - Netflix Official Site",
    " - Netflix",
    " | Netflix",
    " - Prime Video",
    " | Prime Video",
    " - IMDb",
    " | IMDb",
    " - 爱奇艺",
    " - 哔哩哔哩",
    " - bilibili",
];

#[derive(Debug, Clone, Copy)]
struct ProviderSpec {
    canonical_id: &'static str,
    display_name: &'static str,
    plugin_id: &'static str,
    symbol_key: &'static str,
    host_suffixes: &'static [&'static str],
    search_host: &'static str,
    search_path: &'static str,
    search_query_key: Option<&'static str>,
    path_query_append: bool,
}

const KNOWN_PROVIDERS: [ProviderSpec; 14] = [
    ProviderSpec {
        canonical_id: "netflix",
        display_name: "Netflix",
        plugin_id: "com.scenaplayer.plugin.netflix",
        symbol_key: "netflix",
        host_suffixes: &["netflix.com"],
        search_host: "www.netflix.com",
        search_path: "/search",
        search_query_key: Some("q"),
        path_query_append: false,
    },
    ProviderSpec {
        canonical_id: "appletv",
        display_name: "Apple TV+",
        plugin_id: "com.scenaplayer.plugin.appletv",
        symbol_key: "appletv",
        host_suffixes: &["tv.apple.com"],
        search_host: "tv.apple.com",
        search_path: "/search",
        search_query_key: Some("term"),
        path_query_append: false,
    },
    ProviderSpec {
        canonical_id: "disneyplus",
        display_name: "Disney+",
        plugin_id: "com.scenaplayer.plugin.disneyplus",
        symbol_key: "disneyplus",
        host_suffixes: &["disneyplus.com"],
        search_host: "www.disneyplus.com",
        search_path: "/search",
        search_query_key: None,
        path_query_append: false,
    },
    ProviderSpec {
        canonical_id: "paramountplus",
        display_name: "Paramount+",
        plugin_id: "com.scenaplayer.plugin.paramountplus",
        symbol_key: "paramountplus",
        host_suffixes: &["paramountplus.com"],
        search_host: "www.paramountplus.com",
        search_path: "/search/",
        search_query_key: None,
        path_query_append: false,
    },
    ProviderSpec {
        canonical_id: "crunchyroll",
        display_name: "Crunchyroll",
        plugin_id: "com.scenaplayer.plugin.crunchyroll",
        symbol_key: "crunchyroll",
        host_suffixes: &["crunchyroll.com"],
        search_host: "www.crunchyroll.com",
        search_path: "/search",
        search_query_key: Some("q"),
        path_query_append: false,
    },
    ProviderSpec {
        canonical_id: "hulu",
        display_name: "Hulu",
        plugin_id: "com.scenaplayer.plugin.hulu",
        symbol_key: "hulu",
        host_suffixes: &["hulu.com"],
        search_host: "www.hulu.com",
        search_path: "/search",
        search_query_key: Some("q"),
        path_query_append: false,
    },
    ProviderSpec {
        canonical_id: "max",
        display_name: "Max",
        plugin_id: "com.scenaplayer.plugin.max",
        symbol_key: "max",
        host_suffixes: &["max.com", "hbomax.com"],
        search_host: "play.max.com",
        search_path: "/search",
        search_query_key: None,
        path_query_append: false,
    },
    ProviderSpec {
        canonical_id: "primevideo",
        display_name: "Prime Video",
        plugin_id: "com.scenaplayer.plugin.primevideo",
        symbol_key: "primevideo",
        host_suffixes: &["primevideo.com", "amazonvideo.com", "amazon.com"],
        search_host: "www.primevideo.com",
        search_path: "/search/ref=atv_nb_sr",
        search_query_key: Some("phrase"),
        path_query_append: false,
    },
    ProviderSpec {
        canonical_id: "youtube",
        display_name: "YouTube",
        plugin_id: "com.scenaplayer.plugin.youtube",
        symbol_key: "youtube",
        host_suffixes: &["youtube.com", "youtu.be"],
        search_host: "www.youtube.com",
        search_path: "/results",
        search_query_key: Some("search_query"),
        path_query_append: false,
    },
    ProviderSpec {
        canonical_id: "bilibili",
        display_name: "Bilibili",
        plugin_id: "com.scenaplayer.plugin.bilibili",
        symbol_key: "bilibili",
        host_suffixes: &["bilibili.com"],
        search_host: "search.bilibili.com",
        search_path: "/all",
        search_query_key: Some("keyword"),
        path_query_append: false,
    },
    ProviderSpec {
        canonical_id: "iqiyi",
        display_name: "iQIYI",
        plugin_id: "com.scenaplayer.plugin.iqiyi",
        symbol_key: "iqiyi",
        host_suffixes: &["iqiyi.com"],
        search_host: "so.iqiyi.com",
        search_path: "/so/q_",
        search_query_key: None,
        path_query_append: true,
    },
    ProviderSpec {
        canonical_id: "tencent-video",
        display_name: "Tencent Video",
        plugin_id: "com.scenaplayer.plugin.tencentvideo",
        symbol_key: "tencent-video",
        host_suffixes: &["v.qq.com", "wetv.vip"],
        search_host: "v.qq.com",
        search_path: "/x/search/",
        search_query_key: Some("q"),
        path_query_append: false,
    },
    ProviderSpec {
        canonical_id: "youku",
        display_name: "Youku",
        plugin_id: "com.scenaplayer.plugin.youku",
        symbol_key: "youku",
        host_suffixes: &["youku.com"],
        search_host: "so.youku.com",
        search_path: "/search_video/q_",
        search_query_key: None,
        path_query_append: true,
    },
    ProviderSpec {
        canonical_id: "mgtv",
        display_name: "Mango TV",
        plugin_id: "com.scenaplayer.plugin.mgtv",
        symbol_key: "mgtv",
        host_suffixes: &["mgtv.com"],
        search_host: "so.mgtv.com",
        search_path: "/so",
        search_query_key: Some("k"),
        path_query_append: false,
    },
];

const PROVIDER_ALIASES: [(&str, &str, bool); 29] = [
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

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "ratings_match.normalize_identity" => handle_normalize_identity(payload),
        "ratings_match.score_candidates" => handle_score_candidates(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported ratings_match op: {other}"),
        )),
    }
}

pub fn is_cjk_char(ch: char) -> bool {
    let cp = ch as u32;
    matches!(cp, 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF | 0x20000..=0x2A6DF)
}

pub fn contains_cjk(text: &str) -> bool {
    text.chars().any(is_cjk_char)
}

fn fold_char(ch: char) -> char {
    let cp = ch as u32;
    // Fullwidth ASCII compatibility mapping + ideographic space.
    if cp == 0x3000 {
        return ' ';
    }
    let ch = if (0xFF01..=0xFF5E).contains(&cp) {
        char::from_u32(cp - 0xFEE0).unwrap_or(ch)
    } else {
        ch
    };
    match ch {
        'à' | 'á' | 'â' | 'ã' | 'ä' | 'å' | 'À' | 'Á' | 'Â' | 'Ã' | 'Ä' | 'Å' => 'a',
        'ç' | 'Ç' => 'c',
        'è' | 'é' | 'ê' | 'ë' | 'È' | 'É' | 'Ê' | 'Ë' => 'e',
        'ì' | 'í' | 'î' | 'ï' | 'Ì' | 'Í' | 'Î' | 'Ï' => 'i',
        'ñ' | 'Ñ' => 'n',
        'ò' | 'ó' | 'ô' | 'õ' | 'ö' | 'ø' | 'Ò' | 'Ó' | 'Ô' | 'Õ' | 'Ö' | 'Ø' => 'o',
        'ù' | 'ú' | 'û' | 'ü' | 'Ù' | 'Ú' | 'Û' | 'Ü' => 'u',
        'ý' | 'ÿ' | 'Ý' => 'y',
        other => other,
    }
}

pub fn normalize_title(title: &str) -> String {
    let mut buf = String::with_capacity(title.len());
    for raw in title.chars() {
        let ch = fold_char(raw);
        if is_cjk_char(ch) {
            buf.push(ch);
        } else if ch.is_alphanumeric() {
            for low in ch.to_lowercase() {
                buf.push(low);
            }
        } else {
            buf.push(' ');
        }
    }
    let mut collapsed = buf.split_whitespace().collect::<Vec<_>>().join(" ");
    if !contains_cjk(&collapsed) {
        for article in LATIN_LEADING_ARTICLES {
            if let Some(rest) = collapsed.strip_prefix(article) {
                if !rest.is_empty() {
                    collapsed = rest.to_string();
                    break;
                }
            }
        }
    }
    collapsed
}

pub fn normalized_key(kind: &str, title: &str, year: Option<i32>) -> String {
    let safe_kind = kind.trim().to_ascii_lowercase();
    let safe_year = year.filter(|y| (1888..=2200).contains(y)).unwrap_or(0);
    format!("{safe_kind}|{}|{safe_year}", normalize_title(title))
}

pub fn strip_site_suffixes(text: &str, channel_name: Option<&str>) -> String {
    let mut out = text.trim().to_string();
    for sfx in SITE_SUFFIXES {
        if out.len() >= sfx.len() && out.to_lowercase().ends_with(&sfx.to_lowercase()) {
            let cut = out.len() - sfx.len();
            if out.is_char_boundary(cut) {
                out = out[..cut].trim().to_string();
            }
        }
    }
    if let Some(ch_name) = channel_name.map(str::trim).filter(|s| !s.is_empty()) {
        for sep in [" - ", " | ", " — "] {
            let suf = format!("{sep}{ch_name}");
            if out.to_lowercase().ends_with(&suf.to_lowercase()) {
                let cut = out.len() - suf.len();
                if out.is_char_boundary(cut) {
                    out = out[..cut].trim().to_string();
                }
            }
        }
    }
    if out.len() > 6 && out[..6].eq_ignore_ascii_case("watch ") {
        let rest = out[6..].trim();
        if !rest.is_empty() {
            out = rest.to_string();
        }
    }
    out
}

pub fn strip_trailing_year(text: &str) -> (String, Option<i32>) {
    let trimmed = text.trim();
    if let Some(open) = trimmed.rfind('(') {
        if trimmed.ends_with(')') && trimmed.len() - open == 6 {
            let digits = &trimmed[open + 1..trimmed.len() - 1];
            if digits.len() == 4 && digits.bytes().all(|b| b.is_ascii_digit()) {
                if let Ok(year) = digits.parse::<i32>() {
                    if (1888..=2200).contains(&year) {
                        return (trimmed[..open].trim().to_string(), Some(year));
                    }
                }
            }
        }
    }
    (trimmed.to_string(), None)
}

fn is_douban_digits(token: &str) -> bool {
    (5..=12).contains(&token.len()) && token.bytes().all(|b| b.is_ascii_digit())
}

pub fn extract_douban_id(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if is_douban_digits(trimmed) {
        return Some(trimmed.to_string());
    }
    let parsed = url::Url::parse(trimmed).ok()?;
    let host = parsed.host_str()?.to_ascii_lowercase();
    if host != "movie.douban.com" {
        return None;
    }
    let segs: Vec<&str> = parsed.path_segments()?.collect();
    for pair in segs.windows(2) {
        if pair[0] == "subject" && is_douban_digits(pair[1]) {
            return Some(pair[1].to_string());
        }
    }
    None
}

pub fn validate_rating_url(raw: &str) -> Option<String> {
    let parsed = validated_https_url(raw)?;
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return None;
    }
    let host = parsed.host_str()?.to_ascii_lowercase();
    let segs: Vec<&str> = parsed
        .path_segments()
        .map(|s| s.filter(|p| !p.is_empty()).collect())
        .unwrap_or_default();
    match host.as_str() {
        "www.imdb.com" => {
            if segs.len() >= 2
                && segs[0] == "title"
                && crate::extract_exact_imdb_id(segs[1], false).is_some()
            {
                Some(parsed.to_string())
            } else {
                None
            }
        }
        "movie.douban.com" => {
            if segs.len() >= 2 && segs[0] == "subject" && is_douban_digits(segs[1]) {
                Some(parsed.to_string())
            } else {
                None
            }
        }
        "search.douban.com" => {
            if parsed.path() == "/movie/subject_search"
                && parsed
                    .query_pairs()
                    .any(|(k, v)| k == "search_text" && !v.trim().is_empty())
            {
                Some(parsed.to_string())
            } else {
                None
            }
        }
        _ => None,
    }
}

fn handle_normalize_identity(payload: Value) -> Result<Value, CoreError> {
    let title = payload.get("title").and_then(Value::as_str).unwrap_or("");
    let original_title = payload.get("originalTitle").and_then(Value::as_str);
    let channel_name = payload.get("channelName").and_then(Value::as_str);
    let raw_id = payload.get("rawId").and_then(Value::as_str).unwrap_or("");
    let raw_url = payload.get("url").and_then(Value::as_str).unwrap_or("");
    let kind = payload
        .get("kind")
        .and_then(Value::as_str)
        .unwrap_or("movie");
    let year_opt = payload
        .get("year")
        .and_then(Value::as_i64)
        .map(|y| y as i32);
    let is_cn = payload
        .get("isCnChannel")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    let suffix_stripped = strip_site_suffixes(title, channel_name);
    let (stripped_title, extracted_year) = strip_trailing_year(&suffix_stripped);
    let norm_title = normalize_title(&stripped_title);
    let effective_year = year_opt.or(extracted_year);
    let norm_key = normalized_key(kind, &stripped_title, effective_year);
    let has_cjk = contains_cjk(title) || original_title.map(contains_cjk).unwrap_or(false);
    let ordering = if is_cn || has_cjk {
        "doubanFirst"
    } else {
        "imdbFirst"
    };

    let imdb_id = extract_imdb_id(raw_id).or_else(|| extract_imdb_id(raw_url));
    let douban_id = extract_douban_id(raw_id).or_else(|| extract_douban_id(raw_url));
    let valid_https = validated_https_url(raw_url).map(|u| u.to_string());
    let valid_rating = validate_rating_url(raw_url);
    let imdb_url = imdb_id
        .as_ref()
        .map(|id| format!("https://www.imdb.com/title/{id}/"));
    let douban_url = douban_id
        .as_ref()
        .map(|id| format!("https://movie.douban.com/subject/{id}/"));
    let preferred_search = if contains_cjk(title) {
        title.trim()
    } else if let Some(orig) = original_title.filter(|s| contains_cjk(s)) {
        orig.trim()
    } else if !title.trim().is_empty() {
        title.trim()
    } else {
        original_title
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("movie")
    };
    let mut search_u = url::Url::parse("https://search.douban.com/movie/subject_search").unwrap();
    search_u
        .query_pairs_mut()
        .append_pair("search_text", preferred_search);

    Ok(json!({
        "normalizedTitle": norm_title,
        "normalizedKey": norm_key,
        "containsCjk": has_cjk,
        "strippedTitle": stripped_title,
        "extractedYear": extracted_year,
        "imdbId": imdb_id,
        "doubanId": douban_id,
        "ordering": ordering,
        "validatedHttpsUrl": valid_https,
        "validatedRatingUrl": valid_rating,
        "imdbTitleUrl": imdb_url,
        "doubanSubjectUrl": douban_url,
        "doubanSearchUrl": search_u.to_string()
    }))
}

pub fn format_vote_count(votes: i64) -> String {
    if votes < 0 {
        return "0".to_string();
    }
    if votes >= 1_000_000 {
        format!("{:.1}M", votes as f64 / 1_000_000.0)
    } else if votes >= 1_000 {
        format!("{:.1}K", votes as f64 / 1_000.0)
    } else {
        votes.to_string()
    }
}

fn parse_iso8601_utc_epoch(raw: &str) -> Option<i64> {
    let s = raw.trim();
    if s.len() < 19 {
        return None;
    }
    let bytes = s.as_bytes();
    if bytes[4] != b'-'
        || bytes[7] != b'-'
        || (bytes[10] != b'T' && bytes[10] != b' ')
        || bytes[13] != b':'
        || bytes[16] != b':'
    {
        return None;
    }
    let year: i32 = s[0..4].parse().ok()?;
    let month: u32 = s[5..7].parse().ok()?;
    let day: u32 = s[8..10].parse().ok()?;
    let hour: i64 = s[11..13].parse().ok()?;
    let min: i64 = s[14..16].parse().ok()?;
    let sec: i64 = s[17..19].parse().ok()?;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) || hour > 23 || min > 59 || sec > 59 {
        return None;
    }
    let mut rest = &s[19..];
    if rest.starts_with('.') {
        let end = rest[1..]
            .find(|c: char| !c.is_ascii_digit())
            .map(|i| i + 1)
            .unwrap_or(rest.len());
        rest = &rest[end..];
    }
    let tz_offset: i64 = if rest.is_empty() || rest == "Z" || rest == "z" {
        0
    } else if (rest.starts_with('+') || rest.starts_with('-'))
        && rest.len() >= 6
        && rest.as_bytes()[3] == b':'
    {
        let sign = if rest.starts_with('+') { 1 } else { -1 };
        let th: i64 = rest[1..3].parse().ok()?;
        let tm: i64 = rest[4..6].parse().ok()?;
        sign * (th * 3600 + tm * 60)
    } else {
        return None;
    };
    let days = days_from_civil(year, month, day);
    Some(days * 86_400 + hour * 3600 + min * 60 + sec - tz_offset)
}

pub fn is_weekly_refresh_due(
    exists: bool,
    last_checked_iso: Option<&str>,
    imported_at_iso: Option<&str>,
    now_epoch: i64,
) -> bool {
    if !exists {
        return true;
    }
    let anchor = last_checked_iso
        .and_then(parse_iso8601_utc_epoch)
        .or_else(|| imported_at_iso.and_then(parse_iso8601_utc_epoch));
    match anchor {
        Some(ts) => now_epoch - ts >= WEEKLY_REFRESH_SECONDS,
        None => true,
    }
}

fn offer_sort_rank(kind: &str) -> u8 {
    match kind.trim().to_ascii_lowercase().as_str() {
        "local" => 0,
        "subscription" | "flatrate" => 1,
        "free" => 2,
        "rent" => 3,
        "buy" => 4,
        _ => 5,
    }
}

fn matches_word_boundary(text: &str, token: &str) -> bool {
    text.split(|c: char| !c.is_alphanumeric())
        .any(|part| part == token)
}

fn find_provider_spec(raw_name: &str) -> Option<&'static ProviderSpec> {
    let lowered = raw_name
        .chars()
        .map(fold_char)
        .collect::<String>()
        .to_lowercase()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if lowered.is_empty() {
        return None;
    }
    for (pattern, canonical_id, require_wb) in PROVIDER_ALIASES {
        let hit = if require_wb {
            matches_word_boundary(&lowered, pattern)
        } else {
            lowered.contains(pattern)
        };
        if hit {
            return KNOWN_PROVIDERS
                .iter()
                .find(|p| p.canonical_id == canonical_id);
        }
    }
    None
}

fn provider_search_url(spec: &ProviderSpec, title: Option<&str>) -> Option<String> {
    let cleaned = title.unwrap_or("").trim();
    let mut u =
        url::Url::parse(&format!("https://{}{}", spec.search_host, spec.search_path)).ok()?;
    if spec.path_query_append && !cleaned.is_empty() {
        let enc: String = url::form_urlencoded::byte_serialize(cleaned.as_bytes()).collect();
        u.set_path(&format!("{}{}", spec.search_path, enc.replace('+', "%20")));
    }
    if let (Some(key), false) = (spec.search_query_key, cleaned.is_empty()) {
        u.query_pairs_mut().append_pair(key, cleaned);
    }
    Some(u.to_string())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawProviderInput {
    name: String,
    #[serde(default = "default_sub_offer")]
    offer_kind: String,
    url: Option<String>,
    local_item_id: Option<String>,
}
fn default_sub_offer() -> String {
    "subscription".to_string()
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct MappedProvider {
    id: String,
    name: String,
    offer_kind: String,
    scena_channel_plugin_id: Option<String>,
    symbol_key: Option<String>,
    web_url: Option<String>,
    local_item_id: Option<String>,
}

fn map_and_dedup_providers(raw: Vec<RawProviderInput>, title: Option<&str>) -> Vec<MappedProvider> {
    let mut best_by_key: BTreeMap<String, MappedProvider> = BTreeMap::new();
    let mut ordered_keys: Vec<String> = Vec::new();
    for item in raw {
        let cleaned_name = item.name.trim();
        if cleaned_name.is_empty() {
            continue;
        }
        let offer = match item.offer_kind.trim().to_ascii_lowercase().as_str() {
            "local" => "local",
            "free" => "free",
            "rent" => "rent",
            "buy" => "buy",
            _ => "subscription",
        };
        let safe_raw = item.url.as_deref().and_then(validated_https_url);
        let mapped = if let Some(spec) = find_provider_spec(cleaned_name) {
            let direct_ok = safe_raw
                .as_ref()
                .and_then(|u| u.host_str())
                .map(|h| {
                    let low = h.to_ascii_lowercase();
                    spec.host_suffixes
                        .iter()
                        .any(|s| low == *s || low.ends_with(&format!(".{s}")))
                })
                .unwrap_or(false);
            let web_url = if direct_ok {
                safe_raw.map(|u| u.to_string())
            } else {
                provider_search_url(spec, title).or_else(|| safe_raw.map(|u| u.to_string()))
            };
            MappedProvider {
                id: format!("{}-{offer}", spec.canonical_id),
                name: spec.display_name.to_string(),
                offer_kind: offer.to_string(),
                scena_channel_plugin_id: Some(spec.plugin_id.to_string()),
                symbol_key: Some(spec.symbol_key.to_string()),
                web_url,
                local_item_id: item.local_item_id,
            }
        } else {
            let slug = normalize_title(cleaned_name).replace(' ', "-");
            let id_base = if slug.is_empty() { "provider" } else { &slug };
            MappedProvider {
                id: format!("{id_base}-{offer}"),
                name: cleaned_name.to_string(),
                offer_kind: offer.to_string(),
                scena_channel_plugin_id: None,
                symbol_key: None,
                web_url: safe_raw.map(|u| u.to_string()),
                local_item_id: item.local_item_id,
            }
        };
        let key = if mapped.offer_kind == "local" {
            format!(
                "local:{}",
                mapped.local_item_id.as_deref().unwrap_or(&mapped.id)
            )
        } else {
            mapped
                .symbol_key
                .clone()
                .unwrap_or_else(|| normalize_title(&mapped.name))
        };
        if let Some(existing) = best_by_key.get(&key) {
            if offer_sort_rank(&mapped.offer_kind) < offer_sort_rank(&existing.offer_kind) {
                best_by_key.insert(key, mapped);
            }
        } else {
            ordered_keys.push(key.clone());
            best_by_key.insert(key, mapped);
        }
    }
    let mut out: Vec<MappedProvider> = ordered_keys
        .into_iter()
        .filter_map(|k| best_by_key.remove(&k))
        .collect();
    out.sort_by(|a, b| {
        offer_sort_rank(&a.offer_kind)
            .cmp(&offer_sort_rank(&b.offer_kind))
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    out
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CandidateInput {
    id: String,
    title: String,
    year: Option<i32>,
    kind: Option<String>,
    rank: Option<i32>,
}

fn score_candidates_list(
    query_title: &str,
    query_year: Option<i32>,
    query_kind: Option<&str>,
    candidates: &[CandidateInput],
) -> Value {
    let norm_q = normalize_title(query_title);
    let mut scored: Vec<Value> = candidates
        .iter()
        .map(|c| {
            let norm_c = normalize_title(&c.title);
            let exact = !norm_q.is_empty() && norm_q == norm_c;
            let mut score = if exact {
                100.0
            } else if !norm_q.is_empty() && (norm_c.contains(&norm_q) || norm_q.contains(&norm_c)) {
                60.0
            } else {
                0.0
            };
            let year_delta = match (query_year, c.year) {
                (Some(qy), Some(cy)) => Some((qy - cy).abs()),
                _ => None,
            };
            if let Some(d) = year_delta {
                score += match d {
                    0 => 30.0,
                    1 => 15.0,
                    _ => -20.0,
                };
            }
            if let (Some(qk), Some(ck)) = (query_kind, c.kind.as_deref()) {
                if qk.eq_ignore_ascii_case(ck) {
                    score += 10.0;
                }
            }
            if let Some(rank) = c.rank {
                if rank > 0 {
                    score += (10.0 - rank as f64).max(0.0) * 0.5;
                }
            }
            json!({
                "id": c.id,
                "score": score,
                "exactTitle": exact,
                "yearDelta": year_delta
            })
        })
        .collect();
    scored.sort_by(|a, b| {
        b["score"]
            .as_f64()
            .unwrap_or(0.0)
            .partial_cmp(&a["score"].as_f64().unwrap_or(0.0))
            .unwrap_or(std::cmp::Ordering::Equal)
    });
    let best_id = scored
        .first()
        .filter(|v| v["score"].as_f64().unwrap_or(0.0) >= 60.0)
        .and_then(|v| v["id"].as_str());
    let ambiguous = scored.len() >= 2
        && (scored[0]["score"].as_f64().unwrap_or(0.0)
            - scored[1]["score"].as_f64().unwrap_or(0.0))
        .abs()
            < 5.0
        && scored[0]["score"].as_f64().unwrap_or(0.0) >= 60.0;
    json!({ "matches": scored, "bestId": best_id, "ambiguous": ambiguous })
}

fn handle_score_candidates(payload: Value) -> Result<Value, CoreError> {
    let action = payload
        .get("action")
        .and_then(Value::as_str)
        .unwrap_or("score");
    match action {
        "format_votes" => {
            let votes = payload.get("votes").and_then(Value::as_i64).unwrap_or(0);
            Ok(json!({ "formatted": format_vote_count(votes) }))
        }
        "weekly_refresh_due" => {
            let exists = payload
                .get("exists")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let last_checked = payload.get("lastCheckedIso").and_then(Value::as_str);
            let imported_at = payload.get("importedAtIso").and_then(Value::as_str);
            let now_epoch = payload
                .get("nowEpoch")
                .and_then(Value::as_i64)
                .unwrap_or_else(current_utc_epoch);
            Ok(
                json!({ "due": is_weekly_refresh_due(exists, last_checked, imported_at, now_epoch) }),
            )
        }
        "map_providers" => {
            let raw: Vec<RawProviderInput> = payload
                .get("providers")
                .cloned()
                .map(serde_json::from_value)
                .transpose()
                .map_err(|e| {
                    CoreError::new(
                        "invalidPayload",
                        format!("ratings_match.score_candidates: {e}"),
                    )
                })?
                .unwrap_or_default();
            let title = payload.get("title").and_then(Value::as_str);
            Ok(json!({ "providers": map_and_dedup_providers(raw, title) }))
        }
        _ => {
            let query_title = payload
                .get("queryTitle")
                .and_then(Value::as_str)
                .unwrap_or("");
            let query_year = payload
                .get("queryYear")
                .and_then(Value::as_i64)
                .map(|y| y as i32);
            let query_kind = payload.get("queryKind").and_then(Value::as_str);
            let candidates: Vec<CandidateInput> = payload
                .get("candidates")
                .cloned()
                .map(serde_json::from_value)
                .transpose()
                .map_err(|e| {
                    CoreError::new(
                        "invalidPayload",
                        format!("ratings_match.score_candidates: {e}"),
                    )
                })?
                .unwrap_or_default();
            Ok(score_candidates_list(
                query_title,
                query_year,
                query_kind,
                &candidates,
            ))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalization_cjk_ordering_and_ids_match_specs() {
        assert_eq!(normalize_title("The Café: Part II"), "cafe part ii");
        assert_eq!(normalize_title("肖申克的救赎 (1994)"), "肖申克的救赎 1994");
        assert_eq!(
            strip_trailing_year("Stranger Things (2016)"),
            ("Stranger Things".into(), Some(2016))
        );
        assert_eq!(
            strip_site_suffixes("Watch Dune - Netflix", Some("Netflix")),
            "Dune"
        );
        assert_eq!(
            normalized_key("Movie", "The Matrix", Some(1999)),
            "movie|matrix|1999"
        );
        assert_eq!(
            extract_douban_id("https://movie.douban.com/subject/1292052/"),
            Some("1292052".into())
        );
        assert!(validate_rating_url("https://www.imdb.com/title/tt1375666/").is_some());
        assert!(validate_rating_url("http://www.imdb.com/title/tt1375666/").is_none());
        assert!(validate_rating_url("https://evil.example/title/tt1375666/").is_none());
    }

    #[test]
    fn votes_providers_scoring_and_weekly_refresh_work() {
        assert_eq!(format_vote_count(1_400_000), "1.4M");
        assert_eq!(format_vote_count(24_500), "24.5K");
        assert_eq!(format_vote_count(420), "420");

        let mapped = map_and_dedup_providers(
            vec![
                RawProviderInput {
                    name: "Netflix".into(),
                    offer_kind: "buy".into(),
                    url: None,
                    local_item_id: None,
                },
                RawProviderInput {
                    name: "Netflix".into(),
                    offer_kind: "subscription".into(),
                    url: None,
                    local_item_id: None,
                },
                RawProviderInput {
                    name: "哔哩哔哩".into(),
                    offer_kind: "free".into(),
                    url: None,
                    local_item_id: None,
                },
                RawProviderInput {
                    name: "Maximilian Stream".into(),
                    offer_kind: "rent".into(),
                    url: None,
                    local_item_id: None,
                },
            ],
            Some("Heat"),
        );
        assert_eq!(mapped.len(), 3);
        assert_eq!(mapped[0].symbol_key.as_deref(), Some("netflix"));
        assert_eq!(mapped[0].offer_kind, "subscription");
        assert_eq!(mapped[1].symbol_key.as_deref(), Some("bilibili"));
        assert_eq!(mapped[2].symbol_key, None);

        let now = parse_iso8601_utc_epoch("2026-12-31T00:00:00Z").unwrap();
        assert!(is_weekly_refresh_due(false, None, None, now));
        assert!(is_weekly_refresh_due(true, None, None, now));
        assert!(!is_weekly_refresh_due(
            true,
            Some("2026-12-29T00:00:00Z"),
            None,
            now
        ));
        assert!(is_weekly_refresh_due(
            true,
            Some("2026-12-20T00:00:00Z"),
            None,
            now
        ));

        let scored = score_candidates_list(
            "Dune",
            Some(2021),
            Some("movie"),
            &[
                CandidateInput {
                    id: "tt1160419".into(),
                    title: "Dune".into(),
                    year: Some(2021),
                    kind: Some("movie".into()),
                    rank: Some(1),
                },
                CandidateInput {
                    id: "tt0087182".into(),
                    title: "Dune".into(),
                    year: Some(1984),
                    kind: Some("movie".into()),
                    rank: Some(2),
                },
            ],
        );
        assert_eq!(scored["bestId"], "tt1160419");
        assert_eq!(scored["ambiguous"], false);
    }
}
