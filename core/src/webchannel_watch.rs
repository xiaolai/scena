use std::collections::{HashMap, VecDeque};
use std::sync::{Mutex, OnceLock};

use regex::Regex;
use serde::{Deserialize, Serialize};

use crate::validated_https_url;
use crate::webchannel::{
    has_catastrophic_quantifier, host_matches, is_known_drm_host_str, WebChannelCoverRefererPolicy,
    WebChannelCoverStrategy, WebChannelCoverURLTemplate, WebChannelDescriptor,
    MAX_HISTORY_PATTERN_LENGTH, MAX_HISTORY_REGEX_LENGTH,
};

const MAX_REGEX_CACHE_ENTRIES: usize = 128;

#[derive(Default)]
struct RegexCache {
    map: HashMap<String, Option<Regex>>,
    order: VecDeque<String>,
}

impl RegexCache {
    fn get_or_compile(&mut self, key: &str) -> Option<Regex> {
        if let Some(entry) = self.map.get(key) {
            if let Some(pos) = self.order.iter().position(|k| k == key) {
                let moved = self.order.remove(pos).expect("pos in bounds");
                self.order.push_back(moved);
            }
            return entry.clone();
        }
        let compiled = Regex::new(key).ok();
        if self.map.len() >= MAX_REGEX_CACHE_ENTRIES {
            if let Some(oldest) = self.order.pop_front() {
                self.map.remove(&oldest);
            }
        }
        let k = key.to_string();
        self.order.push_back(k.clone());
        self.map.insert(k, compiled.clone());
        compiled
    }
}

fn cached_regex(pattern: &str) -> Option<Regex> {
    static CACHE: OnceLock<Mutex<RegexCache>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(RegexCache::default()));
    match cache.lock() {
        Ok(mut guard) => guard.get_or_compile(pattern),
        Err(_) => Regex::new(pattern).ok(),
    }
}

fn is_valid_cover_template(entry: &WebChannelCoverURLTemplate) -> bool {
    let pattern = entry.url_regex.trim();
    let template = entry.template.trim();
    if pattern.is_empty()
        || pattern.chars().count() > MAX_HISTORY_REGEX_LENGTH
        || has_catastrophic_quantifier(pattern)
        || !template.starts_with("https://")
    {
        return false;
    }
    let after_scheme = &template["https://".len()..];
    let authority = after_scheme.split('/').next().unwrap_or("");
    !authority.is_empty() && !authority.contains('$')
}

pub struct CompiledWebChannel {
    pub descriptor: WebChannelDescriptor,
    pub(crate) compiled_history: Vec<Option<Regex>>,
    pub(crate) compiled_templates: Vec<(WebChannelCoverURLTemplate, Regex)>,
}

impl CompiledWebChannel {
    pub fn new(descriptor: WebChannelDescriptor) -> Self {
        let compiled_history = descriptor
            .history_patterns
            .iter()
            .map(|raw| {
                let pat = raw.trim();
                if pat.is_empty()
                    || pat.starts_with('/')
                    || pat.chars().count() > MAX_HISTORY_REGEX_LENGTH
                    || has_catastrophic_quantifier(pat)
                {
                    None
                } else {
                    Regex::new(&format!("(?i){pat}")).ok()
                }
            })
            .collect();
        let compiled_templates = descriptor
            .recently_enjoyed
            .as_ref()
            .map(|cfg| {
                cfg.cover_url_templates
                    .iter()
                    .filter(|entry| is_valid_cover_template(entry))
                    .filter_map(|entry| {
                        let re = Regex::new(entry.url_regex.trim()).ok()?;
                        Some((entry.clone(), re))
                    })
                    .collect()
            })
            .unwrap_or_default();
        Self {
            descriptor,
            compiled_history,
            compiled_templates,
        }
    }
}

const NETFLIX_ID: &str = "com.scenaplayer.plugin.netflix";
const PRIME_VIDEO_ID: &str = "com.scenaplayer.plugin.primevideo";
const MAX_PATH_LENGTH: usize = 1024;

const TWITCH_NON_CHANNEL_SEGMENTS: &[&str] = &[
    "directory",
    "downloads",
    "jobs",
    "products",
    "search",
    "settings",
    "subscriptions",
    "inventory",
    "drops",
    "wallet",
    "turbo",
    "videos",
    "popout",
    "friends",
    "messages",
    "following",
    "browse",
    "login",
    "signup",
    "terms",
    "privacy",
    "security",
    "store",
    "teams",
    "moderator",
    "dashboard",
    "creatorcamp",
    "clip",
    "clips",
    "about",
    "press",
    "blog",
    "help",
    "support",
    "safety",
    "cookies",
    "payments",
    "prime",
];

const SOUNDCLOUD_NON_CONTENT_FIRST_SEGMENTS: &[&str] = &[
    "discover",
    "you",
    "search",
    "settings",
    "pages",
    "charts",
    "stations",
    "upload",
    "stream",
    "feed",
    "messages",
    "notifications",
    "pro",
    "people",
    "tags",
    "popular",
    "jobs",
    "mobile",
    "apps",
    "terms-of-use",
    "imprint",
];

fn is_non_content_route(host: &str, lower_id: &str, trimmed_path: &str) -> bool {
    let lower_path = trimmed_path.to_ascii_lowercase();
    let parts: Vec<&str> = lower_path.split('/').filter(|s| !s.is_empty()).collect();
    let Some(&first) = parts.first() else {
        return false;
    };

    let is_twitch = lower_id == "com.scenaplayer.plugin.twitch" || host_matches(host, "twitch.tv");
    if is_twitch && host != "clips.twitch.tv" && parts.len() == 1 {
        return TWITCH_NON_CHANNEL_SEGMENTS.contains(&first);
    }

    let is_soundcloud =
        lower_id == "com.scenaplayer.plugin.soundcloud" || host_matches(host, "soundcloud.com");
    is_soundcloud && SOUNDCLOUD_NON_CONTENT_FIRST_SEGMENTS.contains(&first)
}

pub fn matches_watch_url(raw_url: &str, descriptor: &WebChannelDescriptor) -> bool {
    parse_watch_url(raw_url, &descriptor.name, None, descriptor, None, None).is_some()
}

const COMMON_SITE_SUFFIXES: &[&str] = &[
    "YouTube Music",
    "YouTube",
    "bilibili",
    "哔哩哔哩",
    "iQIYI",
    "爱奇艺",
    "Tencent Video",
    "腾讯视频",
    "Youku",
    "优酷",
    "MangoTV",
    "芒果TV",
    "Twitch",
    "Spotify",
    "Apple TV+",
    "Apple TV",
    "Apple Music",
    "Disney+",
    "Hulu",
    "Max",
    "Crunchyroll",
    "Paramount+",
    "SoundCloud",
    "Douyin",
    "抖音",
    "Ximalaya",
    "喜马拉雅",
    "QQ Music",
    "QQ音乐",
    "NetEase Cloud Music",
    "网易云音乐",
];

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ParsedWebChannelWatchItem {
    #[serde(rename = "pluginID")]
    pub plugin_id: String,
    #[serde(rename = "contentID")]
    pub content_id: String,
    #[serde(rename = "canonicalURL")]
    pub canonical_url: String,
    pub title: String,
    pub subtitle: Option<String>,
    pub channel_name: String,
    #[serde(rename = "artworkURL")]
    pub artwork_url: Option<String>,
    pub artwork_strategy: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResolvedCover {
    #[serde(rename = "isKnownDRMHost")]
    pub is_known_drm_host: bool,
    pub allows_web_view_snapshot: bool,
    #[serde(rename = "refererURL")]
    pub referer_url: Option<String>,
    #[serde(rename = "templateCoverURL")]
    pub template_cover_url: Option<String>,
}

pub fn parse_watch_url(
    raw_url: &str,
    page_title: &str,
    og_image_url: Option<&str>,
    descriptor: &WebChannelDescriptor,
    subtitle: Option<&str>,
    artwork_strategy: Option<&str>,
) -> Option<ParsedWebChannelWatchItem> {
    parse_watch_url_inner(
        raw_url,
        page_title,
        og_image_url,
        descriptor,
        subtitle,
        artwork_strategy,
        None,
    )
}

pub fn parse_watch_url_compiled(
    raw_url: &str,
    page_title: &str,
    og_image_url: Option<&str>,
    compiled: &CompiledWebChannel,
    subtitle: Option<&str>,
    artwork_strategy: Option<&str>,
) -> Option<ParsedWebChannelWatchItem> {
    parse_watch_url_inner(
        raw_url,
        page_title,
        og_image_url,
        &compiled.descriptor,
        subtitle,
        artwork_strategy,
        Some(&compiled.compiled_history),
    )
}

fn parse_watch_url_inner(
    raw_url: &str,
    page_title: &str,
    og_image_url: Option<&str>,
    descriptor: &WebChannelDescriptor,
    subtitle: Option<&str>,
    artwork_strategy: Option<&str>,
    compiled_history: Option<&[Option<Regex>]>,
) -> Option<ParsedWebChannelWatchItem> {
    let parsed = validated_https_url(raw_url)?;
    let host = parsed.host_str()?.to_ascii_lowercase();
    let path = parsed.path();
    let lower_id = descriptor.id.to_ascii_lowercase();

    // Built-in Netflix canonical parser: /watch/<id>
    if lower_id == NETFLIX_ID || host_matches(&host, "netflix.com") {
        let parts: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
        if let Some(idx) = parts.iter().position(|s| s.eq_ignore_ascii_case("watch")) {
            if let Some(&raw_id) = parts.get(idx + 1) {
                if !raw_id.is_empty()
                    && raw_id
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
                {
                    let canonical = format!("https://{host}/watch/{raw_id}");
                    let title = clean_title(page_title, &descriptor.name, &["Netflix"]);
                    let cleaned_sub = clean_subtitle(subtitle, &descriptor.name, &title);
                    return Some(ParsedWebChannelWatchItem {
                        plugin_id: descriptor.id.clone(),
                        content_id: raw_id.to_string(),
                        canonical_url: canonical,
                        title,
                        subtitle: cleaned_sub,
                        channel_name: descriptor.name.clone(),
                        artwork_url: validated_https_image_url(og_image_url),
                        artwork_strategy: artwork_strategy.map(str::to_string),
                    });
                }
            }
        }
        if lower_id == NETFLIX_ID {
            return None;
        }
    }

    // Built-in Prime Video canonical parser: /detail/<id> or /gp/video/detail/<id>
    if lower_id == PRIME_VIDEO_ID || host_matches(&host, "primevideo.com") {
        let parts: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
        if let Some(idx) = parts.iter().position(|s| s.eq_ignore_ascii_case("detail")) {
            if let Some(&raw_id) = parts.get(idx + 1) {
                let lower_raw = raw_id.to_ascii_lowercase();
                if !raw_id.is_empty()
                    && lower_raw != "ref"
                    && !lower_raw.starts_with("ref=")
                    && raw_id
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-' || b == b'.')
                {
                    let is_gp_video = idx >= 2
                        && parts[idx - 2].eq_ignore_ascii_case("gp")
                        && parts[idx - 1].eq_ignore_ascii_case("video");
                    let canonical = if is_gp_video {
                        format!("https://{host}/gp/video/detail/{raw_id}")
                    } else {
                        format!("https://{host}/detail/{raw_id}")
                    };
                    let title = clean_title(
                        page_title,
                        &descriptor.name,
                        &["Prime Video", "Amazon Prime Video", "Amazon.com", "Amazon"],
                    );
                    let cleaned_sub = clean_subtitle(subtitle, &descriptor.name, &title);
                    return Some(ParsedWebChannelWatchItem {
                        plugin_id: descriptor.id.clone(),
                        content_id: raw_id.to_string(),
                        canonical_url: canonical,
                        title,
                        subtitle: cleaned_sub,
                        channel_name: descriptor.name.clone(),
                        artwork_url: validated_https_image_url(og_image_url),
                        artwork_strategy: artwork_strategy.map(str::to_string),
                    });
                }
            }
        }
        if lower_id == PRIME_VIDEO_ID {
            return None;
        }
    }

    // Generic declarative historyPatterns matcher
    if descriptor.history_patterns.is_empty() {
        return None;
    }

    // Support SPA hash-fragment routing (e.g., NetEase music.163.com/#/song?id=186016).
    let hash_route = if path.is_empty() || path == "/" {
        extract_hash_route(&parsed)
    } else {
        None
    };
    let (effective_path, effective_query, used_hash_route) = match &hash_route {
        Some((fp, fq)) => (fp.as_str(), fq.as_deref(), true),
        None => (path, parsed.query(), false),
    };
    let match_target = match effective_query {
        Some(q) if !q.is_empty() => format!("{effective_path}?{q}"),
        _ => effective_path.to_string(),
    };
    let query_param = |key: &str| -> Option<String> {
        let q = effective_query?;
        url::form_urlencoded::parse(q.as_bytes())
            .find(|(k, _)| k.eq_ignore_ascii_case(key))
            .map(|(_, v)| v.into_owned())
    };
    let is_kindle = lower_id == "com.scenaplayer.plugin.kindle" || host.contains("read.amazon.");
    let kindle_asin = if is_kindle {
        query_param("asin")
            .map(|v| v.trim().to_ascii_uppercase())
            .filter(|v| {
                v.len() == 10
                    && v.bytes()
                        .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit())
            })
    } else {
        None
    };

    if !path_matches_any_pattern_inner(
        effective_path,
        &descriptor.history_patterns,
        compiled_history,
        false,
    ) && !path_matches_any_pattern_inner(
        &match_target,
        &descriptor.history_patterns,
        compiled_history,
        true,
    ) {
        return None;
    }

    let decoded_path = percent_decode_utf8(effective_path);
    let trimmed_path = decoded_path.trim_matches('/');
    if trimmed_path.is_empty() && kindle_asin.is_none() {
        return None;
    }
    if is_non_content_route(&host, &lower_id, trimmed_path) {
        return None;
    }
    let trimmed_canonical_path = if effective_path.is_empty() || effective_path == "/" {
        "/"
    } else {
        let stripped = effective_path.trim_end_matches('/');
        if stripped.is_empty() {
            "/"
        } else {
            stripped
        }
    };
    let mut canonical = if used_hash_route {
        let mut u = url::Url::parse(&format!("https://{host}/")).ok()?;
        u.set_fragment(Some(trimmed_canonical_path));
        u
    } else {
        url::Url::parse(&format!("https://{host}{trimmed_canonical_path}")).ok()?
    };
    let mut raw_content_id = trimmed_path.replace('/', "_");
    let is_audible =
        lower_id == "com.scenaplayer.plugin.audible" || host.split('.').any(|seg| seg == "audible");
    let is_netease = lower_id == "com.scenaplayer.plugin.neteasemusic"
        || lower_id == "com.scenaplayer.plugin.netease-music"
        || host_matches(&host, "music.163.com");
    let is_apple_music_or_podcasts = lower_id == "com.scenaplayer.plugin.applemusic"
        || lower_id == "com.scenaplayer.plugin.apple-music"
        || lower_id == "com.scenaplayer.plugin.applepodcasts"
        || lower_id == "com.scenaplayer.plugin.apple-podcasts"
        || host_matches(&host, "music.apple.com")
        || host_matches(&host, "podcasts.apple.com");

    if trimmed_path.eq_ignore_ascii_case("watch") && host_matches(&host, "youtube.com") {
        if let Some(video_id) = query_param("v") {
            if !video_id.is_empty()
                && video_id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            {
                canonical.query_pairs_mut().append_pair("v", &video_id);
                raw_content_id = format!("watch_{video_id}");
            }
        }
    } else if trimmed_path.eq_ignore_ascii_case("playlist") && host_matches(&host, "youtube.com") {
        if let Some(list_id) = query_param("list") {
            if !list_id.is_empty()
                && list_id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            {
                canonical.query_pairs_mut().append_pair("list", &list_id);
                raw_content_id = format!("playlist_{list_id}");
            }
        }
    } else if is_audible
        && (trimmed_path.eq_ignore_ascii_case("webplayer")
            || trimmed_path.to_ascii_lowercase().ends_with("/webplayer"))
    {
        if let Some(asin) = query_param("asin")
            .map(|v| v.trim().to_ascii_uppercase())
            .filter(|v| {
                !v.is_empty() && v.len() <= 32 && v.bytes().all(|b| b.is_ascii_alphanumeric())
            })
        {
            canonical.query_pairs_mut().append_pair("asin", &asin);
            raw_content_id = format!("{raw_content_id}_{asin}");
        }
    } else if is_netease {
        if let Some(item_id) = query_param("id").filter(|v| {
            !v.is_empty()
                && v.len() <= 64
                && v.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        }) {
            if used_hash_route {
                canonical.set_fragment(Some(&format!("{trimmed_canonical_path}?id={item_id}")));
            } else {
                canonical.query_pairs_mut().append_pair("id", &item_id);
            }
            raw_content_id = format!("{raw_content_id}_{item_id}");
        }
    } else if is_apple_music_or_podcasts {
        if let Some(item_id) = query_param("i").filter(|v| {
            !v.is_empty()
                && v.len() <= 64
                && v.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        }) {
            canonical.query_pairs_mut().append_pair("i", &item_id);
            raw_content_id = format!("{raw_content_id}_{item_id}");
        }
    } else if let Some(asin) = kindle_asin {
        canonical.query_pairs_mut().append_pair("asin", &asin);
        raw_content_id = if trimmed_path.is_empty() {
            format!("asin_{asin}")
        } else {
            format!("{raw_content_id}_{asin}")
        };
    }

    let content_id: String = raw_content_id.chars().take(128).collect();
    let title = clean_title(page_title, &descriptor.name, COMMON_SITE_SUFFIXES);
    let cleaned_sub = clean_subtitle(subtitle, &descriptor.name, &title);
    Some(ParsedWebChannelWatchItem {
        plugin_id: descriptor.id.clone(),
        content_id,
        canonical_url: canonical.to_string(),
        title,
        subtitle: cleaned_sub,
        channel_name: descriptor.name.clone(),
        artwork_url: validated_https_image_url(og_image_url),
        artwork_strategy: artwork_strategy.map(str::to_string),
    })
}

fn extract_hash_route(parsed: &url::Url) -> Option<(String, Option<String>)> {
    let frag = parsed.fragment()?.trim();
    if !frag.starts_with('/') || frag.contains("..") || frag.chars().any(char::is_control) {
        return None;
    }
    let (frag_path, frag_query) = match frag.split_once('?') {
        Some((p, q)) => (
            p.to_string(),
            if q.is_empty() {
                None
            } else {
                Some(q.to_string())
            },
        ),
        None => (frag.to_string(), None),
    };
    if frag_path.len() > MAX_PATH_LENGTH {
        return None;
    }
    Some((frag_path, frag_query))
}

fn segment_pattern_matches(lower_path: &str, lower_pat: &str) -> bool {
    if lower_pat.is_empty() || lower_pat.contains("..") {
        return false;
    }
    let pat_ends_with_delim =
        lower_pat.ends_with('/') || lower_pat.ends_with('_') || lower_pat.ends_with('-');
    let mut offset = 0usize;
    while let Some(rel) = lower_path[offset..].find(lower_pat) {
        let start = offset + rel;
        let end = start + lower_pat.len();
        // Leading '/' in lower_pat guarantees a segment boundary on the left.
        if pat_ends_with_delim {
            return true;
        }
        match lower_path[end..].chars().next() {
            None | Some('/' | '?' | '#' | '&') => return true,
            Some(ch) if lower_pat == "/title/tt" && ch.is_ascii_digit() => return true,
            _ => {}
        }
        offset = start + 1;
        if offset >= lower_path.len() {
            break;
        }
    }
    false
}

#[cfg(test)]
pub fn path_matches_any_pattern(path: &str, patterns: &[String], regex_only: bool) -> bool {
    path_matches_any_pattern_inner(path, patterns, None, regex_only)
}

fn path_matches_any_pattern_inner(
    path: &str,
    patterns: &[String],
    compiled_history: Option<&[Option<Regex>]>,
    regex_only: bool,
) -> bool {
    if path.len() > MAX_PATH_LENGTH {
        return false;
    }
    let lower_path = path.to_ascii_lowercase();
    for (idx, raw) in patterns.iter().enumerate() {
        let pat = raw.trim();
        if pat.is_empty() || pat.chars().count() > MAX_HISTORY_PATTERN_LENGTH {
            continue;
        }
        if pat.starts_with('/') {
            if !regex_only && segment_pattern_matches(&lower_path, &pat.to_ascii_lowercase()) {
                return true;
            }
        } else if pat.chars().count() <= MAX_HISTORY_REGEX_LENGTH
            && !has_catastrophic_quantifier(pat)
        {
            if let Some(Some(re)) = compiled_history.and_then(|slice| slice.get(idx)) {
                if re.is_match(path) {
                    return true;
                }
            } else if let Some(re) = cached_regex(&format!("(?i){pat}")) {
                if re.is_match(path) {
                    return true;
                }
            }
        }
    }
    false
}

pub fn clean_title(raw: &str, channel_name: &str, extra_suffixes: &[&str]) -> String {
    let mut title = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    static NOTIF_RE: OnceLock<Regex> = OnceLock::new();
    let notif = NOTIF_RE.get_or_init(|| Regex::new(r"^\(\d+\)\s+").unwrap());
    if let Some(m) = notif.find(&title) {
        title = title[m.end()..].trim().to_string();
    }

    let mut suffixes: Vec<&str> = Vec::with_capacity(extra_suffixes.len() + 1);
    if !channel_name.is_empty() {
        suffixes.push(channel_name);
    }
    for &s in extra_suffixes {
        if !s.is_empty() {
            suffixes.push(s);
        }
    }

    let mut did_strip = true;
    while did_strip {
        did_strip = false;
        for suffix in &suffixes {
            for sep in [" - ", " | ", " — ", " – ", " : ", " · "] {
                let tail = format!("{sep}{suffix}");
                if let Some(stripped) = strip_suffix_ci(&title, &tail) {
                    title = stripped.trim().to_string();
                    did_strip = true;
                }
            }
        }
        for raw_tail in ["_哔哩哔哩_bilibili", "-哔哩哔哩", "_bilibili"] {
            if let Some(stripped) = strip_suffix_ci(&title, raw_tail) {
                title = stripped.trim().to_string();
                did_strip = true;
            }
        }
        if title.to_lowercase().starts_with("watch ") && title.chars().count() > 6 {
            title = title[6..].trim().to_string();
            did_strip = true;
        }
        if let Some(stripped) = strip_suffix_ci(&title, ": watch online") {
            title = stripped.trim().to_string();
            did_strip = true;
        }
    }

    if title.is_empty() || title.to_lowercase() == channel_name.to_lowercase() {
        channel_name.to_string()
    } else {
        title
    }
}

fn strip_suffix_ci<'a>(s: &'a str, suffix: &str) -> Option<&'a str> {
    let s_chars: Vec<char> = s.chars().collect();
    let suf_chars: Vec<char> = suffix.chars().collect();
    if suf_chars.len() > s_chars.len() {
        return None;
    }
    let tail_start_char = s_chars.len() - suf_chars.len();
    let tail: String = s_chars[tail_start_char..].iter().collect();
    if tail.to_lowercase() == suffix.to_lowercase() {
        let byte_idx: usize = s_chars[..tail_start_char]
            .iter()
            .map(|c| c.len_utf8())
            .sum();
        Some(&s[..byte_idx])
    } else {
        None
    }
}

pub fn clean_subtitle(raw: Option<&str>, channel_name: &str, title: &str) -> Option<String> {
    let collapsed = raw?.split_whitespace().collect::<Vec<_>>().join(" ");
    let clean_channel = channel_name.trim();
    if collapsed.is_empty()
        || collapsed.to_lowercase() == clean_channel.to_lowercase()
        || collapsed.to_lowercase() == title.trim().to_lowercase()
    {
        return None;
    }
    let capped: String = collapsed.chars().take(160).collect();
    if clean_channel.is_empty()
        || capped
            .to_lowercase()
            .contains(&clean_channel.to_lowercase())
    {
        Some(capped)
    } else {
        Some(format!("{capped} · {clean_channel}"))
    }
}

pub fn validated_https_image_url(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    if trimmed.is_empty() {
        return None;
    }
    validated_https_url(trimmed).map(|_| trimmed.to_string())
}

pub fn resolve_cover(
    descriptor: Option<&WebChannelDescriptor>,
    raw_url: &str,
    policy: WebChannelCoverRefererPolicy,
    selected_region_id: Option<&str>,
    templates: &[WebChannelCoverURLTemplate],
) -> ResolvedCover {
    resolve_cover_inner(
        descriptor,
        raw_url,
        policy,
        selected_region_id,
        templates,
        None,
    )
}

pub fn resolve_cover_compiled(
    compiled: Option<&CompiledWebChannel>,
    raw_url: &str,
    policy: WebChannelCoverRefererPolicy,
    selected_region_id: Option<&str>,
    templates: &[WebChannelCoverURLTemplate],
) -> ResolvedCover {
    resolve_cover_inner(
        compiled.map(|c| &c.descriptor),
        raw_url,
        policy,
        selected_region_id,
        templates,
        compiled.map(|c| c.compiled_templates.as_slice()),
    )
}

fn resolve_cover_inner(
    descriptor: Option<&WebChannelDescriptor>,
    raw_url: &str,
    policy: WebChannelCoverRefererPolicy,
    selected_region_id: Option<&str>,
    templates: &[WebChannelCoverURLTemplate],
    precompiled_templates: Option<&[(WebChannelCoverURLTemplate, Regex)]>,
) -> ResolvedCover {
    let is_drm = is_known_drm_host_str(raw_url);
    let allows_snapshot = if is_drm {
        false
    } else if let Some(desc) = descriptor {
        let cfg = desc.resolved_recently_enjoyed();
        !cfg.drm_protected
            && cfg
                .cover_strategies
                .contains(&WebChannelCoverStrategy::Snapshot)
    } else {
        true
    };

    let referer_url = descriptor.and_then(|desc| {
        if policy != WebChannelCoverRefererPolicy::ChannelOrigin {
            return None;
        }
        let home = desc.effective_home_url(selected_region_id)?;
        let host = home.host_str()?;
        let port_part = match home.port() {
            Some(p) if p != 443 => format!(":{p}"),
            _ => String::new(),
        };
        Some(format!("https://{host}{port_part}/"))
    });

    let template_cover_url = if !templates.is_empty() {
        resolve_template_cover_url(raw_url, templates)
    } else if let Some(precompiled) = precompiled_templates {
        resolve_template_cover_url_compiled(raw_url, precompiled)
    } else if let Some(desc) = descriptor {
        let desc_templates = desc
            .recently_enjoyed
            .as_ref()
            .map(|c| c.cover_url_templates.as_slice())
            .unwrap_or(&[]);
        resolve_template_cover_url(raw_url, desc_templates)
    } else {
        None
    };

    ResolvedCover {
        is_known_drm_host: is_drm,
        allows_web_view_snapshot: allows_snapshot,
        referer_url,
        template_cover_url,
    }
}

fn resolve_template_cover_url_compiled(
    raw_url: &str,
    templates: &[(WebChannelCoverURLTemplate, Regex)],
) -> Option<String> {
    let parsed = validated_https_url(raw_url)?;
    if templates.is_empty() {
        return None;
    }
    let source = parsed.as_str();
    for (entry, re) in templates {
        let template = entry.template.trim();
        let Some(caps) = re.captures(source) else {
            continue;
        };
        if let Some(expanded) = expand_template(template, &caps) {
            if let Some(valid) = validated_https_url(&expanded) {
                return Some(valid.to_string());
            }
        }
    }
    None
}

pub fn resolve_template_cover_url(
    raw_url: &str,
    templates: &[WebChannelCoverURLTemplate],
) -> Option<String> {
    let parsed = validated_https_url(raw_url)?;
    if templates.is_empty() {
        return None;
    }
    let source = parsed.as_str();
    for entry in templates {
        if !is_valid_cover_template(entry) {
            continue;
        }
        let pattern = entry.url_regex.trim();
        let template = entry.template.trim();
        let Some(re) = cached_regex(pattern) else {
            continue;
        };
        let Some(caps) = re.captures(source) else {
            continue;
        };
        if let Some(expanded) = expand_template(template, &caps) {
            if let Some(valid) = validated_https_url(&expanded) {
                return Some(valid.to_string());
            }
        }
    }
    None
}

fn expand_template(template: &str, caps: &regex::Captures<'_>) -> Option<String> {
    let chars: Vec<char> = template.chars().collect();
    let mut out = String::with_capacity(template.len() + 16);
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == '$' {
            let digit_char = *chars.get(i + 1)?;
            if !('1'..='9').contains(&digit_char) {
                return None;
            }
            if i + 2 < chars.len() && chars[i + 2].is_ascii_digit() {
                return None;
            }
            let group_idx = (digit_char as u8 - b'0') as usize;
            let captured = caps.get(group_idx)?.as_str();
            if captured.is_empty() || captured == "." || captured == ".." || captured.contains("..")
            {
                return None;
            }
            out.push_str(&percent_encode_capture(captured));
            i += 2;
            continue;
        }
        out.push(chars[i]);
        i += 1;
    }
    Some(out)
}

/// Percent-decodes UTF-8 path bytes, falling back to the raw string if invalid UTF-8.
pub(crate) fn percent_decode_utf8(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|_| input.to_string())
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// Percent-encodes bytes outside RFC 3986 path-safe chars minus `/ ? # % &`.
fn percent_encode_capture(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for byte in input.bytes() {
        let safe = byte.is_ascii_alphanumeric()
            || matches!(
                byte,
                b'-' | b'.'
                    | b'_'
                    | b'~'
                    | b'!'
                    | b'$'
                    | b'\''
                    | b'('
                    | b')'
                    | b'*'
                    | b'+'
                    | b','
                    | b';'
                    | b'='
                    | b':'
                    | b'@'
            );
        if safe {
            out.push(byte as char);
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::webchannel::WebChannelDescriptor;

    fn desc(
        id: &str,
        name: &str,
        home: &str,
        hosts: &[&str],
        patterns: &[&str],
    ) -> WebChannelDescriptor {
        serde_json::from_value(serde_json::json!({
            "id": id,
            "name": name,
            "homeURL": home,
            "allowedHosts": hosts,
            "historyPatterns": patterns,
        }))
        .expect("valid descriptor")
    }

    #[test]
    fn locale_and_router_prefixes_match_segment_aware() {
        let apple_music = desc(
            "com.scenaplayer.plugin.apple-music",
            "Apple Music",
            "https://music.apple.com/",
            &["music.apple.com"],
            &["/album/", "/playlist/", "/song/"],
        );
        let item = parse_watch_url(
            "https://music.apple.com/us/album/midnights/1649434004?i=1649434008",
            "Midnights - Apple Music",
            None,
            &apple_music,
            None,
            None,
        )
        .expect("Apple Music locale URL should match");
        let item2 = parse_watch_url(
            "https://music.apple.com/us/album/midnights/1649434004?i=1649434009",
            "Track 2 - Apple Music",
            None,
            &apple_music,
            None,
            None,
        )
        .expect("Apple Music track 2 should match");
        assert_eq!(item.content_id, "us_album_midnights_1649434004_1649434008");
        assert_eq!(
            item.canonical_url,
            "https://music.apple.com/us/album/midnights/1649434004?i=1649434008"
        );
        assert_eq!(item2.content_id, "us_album_midnights_1649434004_1649434009");
        assert_ne!(item.content_id, item2.content_id);

        let apple_podcasts = desc(
            "com.scenaplayer.plugin.apple-podcasts",
            "Apple Podcasts",
            "https://podcasts.apple.com/",
            &["podcasts.apple.com"],
            &["/podcast/"],
        );
        let pod1 = parse_watch_url(
            "https://podcasts.apple.com/us/podcast/acquired/id1050462261?i=100001",
            "Acquired Ep 1",
            None,
            &apple_podcasts,
            None,
            None,
        )
        .expect("Apple Podcasts ep 1 should match");
        let pod2 = parse_watch_url(
            "https://podcasts.apple.com/us/podcast/acquired/id1050462261?i=100002",
            "Acquired Ep 2",
            None,
            &apple_podcasts,
            None,
            None,
        )
        .expect("Apple Podcasts ep 2 should match");
        assert_eq!(pod1.content_id, "us_podcast_acquired_id1050462261_100001");
        assert_eq!(
            pod1.canonical_url,
            "https://podcasts.apple.com/us/podcast/acquired/id1050462261?i=100001"
        );
        assert_eq!(pod2.content_id, "us_podcast_acquired_id1050462261_100002");
        assert_ne!(pod1.content_id, pod2.content_id);

        let apple_tv = desc(
            "com.scenaplayer.plugin.appletv",
            "Apple TV+",
            "https://tv.apple.com/",
            &["tv.apple.com"],
            &["/episode/", "/movie/", "/show/", "/sporting-event/"],
        );
        assert!(parse_watch_url(
            "https://tv.apple.com/us/show/severance/umc.cmc.1srk2goyh2q2zdxcx605w8vtx",
            "Severance - Apple TV+",
            None,
            &apple_tv,
            None,
            None,
        )
        .is_some());

        let qq_music = desc(
            "com.scenaplayer.plugin.qq-music",
            "QQ Music",
            "https://y.qq.com/",
            &["y.qq.com"],
            &["/songDetail/", "/albumDetail/", "/playlist/"],
        );
        let qq_item = parse_watch_url(
            "https://y.qq.com/n/ryqq/songDetail/0039MnYb0qxYhV",
            "晴天 - QQ音乐",
            None,
            &qq_music,
            None,
            None,
        )
        .expect("QQ Music /n/ryqq/songDetail/ should match");
        assert_eq!(qq_item.content_id, "n_ryqq_songDetail_0039MnYb0qxYhV");
        assert_eq!(
            qq_item.canonical_url,
            "https://y.qq.com/n/ryqq/songDetail/0039MnYb0qxYhV"
        );

        let disney = desc(
            "com.scenaplayer.plugin.disneyplus",
            "Disney+",
            "https://www.disneyplus.com/",
            &["disneyplus.com"],
            &["/play/", "/video/"],
        );
        assert!(parse_watch_url(
            "https://www.disneyplus.com/en-gb/play/12345678-abcd",
            "Andor - Disney+",
            None,
            &disney,
            None,
            None,
        )
        .is_some());

        let crunchyroll = desc(
            "com.scenaplayer.plugin.crunchyroll",
            "Crunchyroll",
            "https://www.crunchyroll.com/",
            &["crunchyroll.com"],
            &["/watch/"],
        );
        assert!(parse_watch_url(
            "https://www.crunchyroll.com/es/watch/G6NQ5DWZ6/episode-1",
            "One Piece - Crunchyroll",
            None,
            &crunchyroll,
            None,
            None,
        )
        .is_some());

        let iqiyi = desc(
            "com.scenaplayer.plugin.iqiyi",
            "iQIYI",
            "https://www.iqiyi.com/",
            &["iqiyi.com"],
            &["/v_", "/play/"],
        );
        assert!(parse_watch_url(
            "https://www.iqiyi.com/intl/v_19rr7qhfg0.html",
            "Show - iQIYI",
            None,
            &iqiyi,
            None,
            None,
        )
        .is_some());

        let imdb = desc(
            "com.scenaplayer.plugin.imdb",
            "IMDb",
            "https://www.imdb.com/",
            &["imdb.com"],
            &["/title/tt"],
        );
        assert!(parse_watch_url(
            "https://www.imdb.com/de/title/tt0133093/",
            "The Matrix - IMDb",
            None,
            &imdb,
            None,
            None,
        )
        .is_some());
        assert!(parse_watch_url(
            "https://www.imdb.com/de/title/ttfoo/",
            "Not a title",
            None,
            &imdb,
            None,
            None,
        )
        .is_none());
    }

    #[test]
    fn segment_matching_respects_word_boundaries() {
        assert!(path_matches_any_pattern(
            "/es/watch",
            &["/watch".to_string()],
            false
        ));
        assert!(path_matches_any_pattern(
            "/es/watch/123",
            &["/watch".to_string()],
            false
        ));
        assert!(!path_matches_any_pattern(
            "/es/watching/123",
            &["/watch".to_string()],
            false
        ));
        assert!(!path_matches_any_pattern(
            "/display/123",
            &["/play/".to_string()],
            false
        ));
        assert!(!path_matches_any_pattern(
            "/myalbum/123",
            &["/album/".to_string()],
            false
        ));
    }

    #[test]
    fn netease_hash_fragment_routes_preserve_id() {
        let netease = desc(
            "com.scenaplayer.plugin.netease-music",
            "NetEase Cloud Music",
            "https://music.163.com/",
            &["music.163.com"],
            &["/song", "/playlist", "/album", "/dj"],
        );
        let song = parse_watch_url(
            "https://music.163.com/#/song?id=186016&userid=999",
            "晴天 - 网易云音乐",
            None,
            &netease,
            None,
            None,
        )
        .expect("NetEase #/song?id= should match");
        assert_eq!(song.content_id, "song_186016");
        assert_eq!(song.canonical_url, "https://music.163.com/#/song?id=186016");

        let playlist = parse_watch_url(
            "https://music.163.com/#/playlist?id=3778678",
            "Hot Songs - 网易云音乐",
            None,
            &netease,
            None,
            None,
        )
        .expect("NetEase #/playlist?id= should match");
        assert_eq!(playlist.content_id, "playlist_3778678");
        assert_eq!(
            playlist.canonical_url,
            "https://music.163.com/#/playlist?id=3778678"
        );

        let album = parse_watch_url(
            "https://music.163.com/#/album/?id=32311",
            "Fantasy - 网易云音乐",
            None,
            &netease,
            None,
            None,
        )
        .expect("NetEase #/album/?id= should match");
        assert_eq!(album.content_id, "album_32311");
        assert_eq!(
            album.canonical_url,
            "https://music.163.com/#/album?id=32311"
        );

        let direct = parse_watch_url(
            "https://music.163.com/song?id=55555",
            "Direct - 网易云音乐",
            None,
            &netease,
            None,
            None,
        )
        .expect("NetEase non-hash /song?id= should match");
        assert_eq!(direct.content_id, "song_55555");
        assert_eq!(direct.canonical_url, "https://music.163.com/song?id=55555");
    }

    #[test]
    fn audible_asin_and_ytmusic_playlist_prevent_collisions() {
        let audible = desc(
            "com.scenaplayer.plugin.audible",
            "Audible",
            "https://www.audible.com/library/titles",
            &["audible.com"],
            &["/webplayer", "/pd/", "/ac/"],
        );
        let a1 = parse_watch_url(
            "https://www.audible.com/webplayer?asin=b002v5d7ru&overrideLpio=true",
            "Dune",
            None,
            &audible,
            None,
            None,
        )
        .expect("Audible webplayer should match");
        let a2 = parse_watch_url(
            "https://www.audible.com/webplayer?asin=B08G9PRS1K",
            "Project Hail Mary",
            None,
            &audible,
            None,
            None,
        )
        .expect("Audible webplayer 2 should match");
        assert_eq!(a1.content_id, "webplayer_B002V5D7RU");
        assert_eq!(
            a1.canonical_url,
            "https://www.audible.com/webplayer?asin=B002V5D7RU"
        );
        assert_eq!(a2.content_id, "webplayer_B08G9PRS1K");
        assert_ne!(a1.content_id, a2.content_id);

        let ytm = desc(
            "com.scenaplayer.plugin.youtube-music",
            "YouTube Music",
            "https://music.youtube.com/",
            &["music.youtube.com", "youtube.com"],
            &["/watch", "/playlist", "/browse/"],
        );
        let p1 = parse_watch_url(
            "https://music.youtube.com/playlist?list=PL12345_abc&si=noise",
            "Focus - YouTube Music",
            None,
            &ytm,
            None,
            None,
        )
        .expect("YT Music playlist 1 should match");
        let p2 = parse_watch_url(
            "https://music.youtube.com/playlist?list=PL99999-xyz",
            "Workout - YouTube Music",
            None,
            &ytm,
            None,
            None,
        )
        .expect("YT Music playlist 2 should match");
        assert_eq!(p1.content_id, "playlist_PL12345_abc");
        assert_eq!(
            p1.canonical_url,
            "https://music.youtube.com/playlist?list=PL12345_abc"
        );
        assert_eq!(p2.content_id, "playlist_PL99999-xyz");
        assert_ne!(p1.content_id, p2.content_id);

        let w = parse_watch_url(
            "https://music.youtube.com/watch?v=dQw4w9WgXcQ&list=PL123",
            "Song - YouTube Music",
            None,
            &ytm,
            None,
            None,
        )
        .expect("YT Music watch should match");
        assert_eq!(w.content_id, "watch_dQw4w9WgXcQ");
        assert_eq!(
            w.canonical_url,
            "https://music.youtube.com/watch?v=dQw4w9WgXcQ"
        );
    }

    #[test]
    fn watch_parser_accepts_non_hyphenated_and_hyphenated_manifest_ids() {
        // Test ID matching directly via a non-matching host so the host fallback cannot mask regressions.
        for id in [
            "com.scenaplayer.plugin.applemusic",
            "com.scenaplayer.plugin.apple-music",
        ] {
            let d = desc(
                id,
                "Apple Music",
                "https://proxy.example.com/",
                &["proxy.example.com"],
                &["/album/"],
            );
            let item = parse_watch_url(
                "https://proxy.example.com/us/album/midnights/1649434004?i=1649434008",
                "Midnights - Apple Music",
                None,
                &d,
                None,
                None,
            )
            .expect("Apple Music ID variant should parse");
            assert_eq!(item.plugin_id, id);
            assert_eq!(item.content_id, "us_album_midnights_1649434004_1649434008");
            assert_eq!(
                item.canonical_url,
                "https://proxy.example.com/us/album/midnights/1649434004?i=1649434008"
            );
        }

        for id in [
            "com.scenaplayer.plugin.applepodcasts",
            "com.scenaplayer.plugin.apple-podcasts",
        ] {
            let d = desc(
                id,
                "Apple Podcasts",
                "https://proxy.example.com/",
                &["proxy.example.com"],
                &["/podcast/"],
            );
            let item = parse_watch_url(
                "https://proxy.example.com/us/podcast/acquired/id1050462261?i=100001",
                "Acquired Ep 1",
                None,
                &d,
                None,
                None,
            )
            .expect("Apple Podcasts ID variant should parse");
            assert_eq!(item.plugin_id, id);
            assert_eq!(item.content_id, "us_podcast_acquired_id1050462261_100001");
            assert_eq!(
                item.canonical_url,
                "https://proxy.example.com/us/podcast/acquired/id1050462261?i=100001"
            );
        }

        for id in [
            "com.scenaplayer.plugin.neteasemusic",
            "com.scenaplayer.plugin.netease-music",
        ] {
            let d = desc(
                id,
                "NetEase Cloud Music",
                "https://proxy.example.com/",
                &["proxy.example.com"],
                &["/song"],
            );
            let hash_item = parse_watch_url(
                "https://proxy.example.com/#/song?id=186016&userid=999",
                "晴天 - 网易云音乐",
                None,
                &d,
                None,
                None,
            )
            .expect("NetEase ID variant hash route should parse");
            assert_eq!(hash_item.plugin_id, id);
            assert_eq!(hash_item.content_id, "song_186016");
            assert_eq!(
                hash_item.canonical_url,
                "https://proxy.example.com/#/song?id=186016"
            );
        }
    }

    #[test]
    fn non_content_routes_excluded_for_twitch_and_soundcloud() {
        let twitch = desc(
            "com.scenaplayer.plugin.twitch",
            "Twitch",
            "https://www.twitch.tv/",
            &["twitch.tv"],
            &["/videos/", "/clip/", "/clips/", "^/[A-Za-z0-9_]{3,25}/?$"],
        );
        assert!(matches_watch_url(
            "https://www.twitch.tv/videos/123456789",
            &twitch
        ));
        assert!(matches_watch_url(
            "https://www.twitch.tv/shroud/clip/PrettyClip",
            &twitch
        ));
        assert!(matches_watch_url("https://www.twitch.tv/shroud", &twitch));
        assert!(!matches_watch_url(
            "https://www.twitch.tv/directory",
            &twitch
        ));
        assert!(!matches_watch_url("https://www.twitch.tv/search", &twitch));
        assert!(!matches_watch_url(
            "https://www.twitch.tv/settings",
            &twitch
        ));
        assert!(matches_watch_url(
            "https://clips.twitch.tv/directory",
            &twitch
        ));

        let soundcloud = desc(
            "com.scenaplayer.plugin.soundcloud",
            "SoundCloud",
            "https://soundcloud.com/",
            &["soundcloud.com"],
            &["/sets/", "/tracks/", "^/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+/?$"],
        );
        assert!(matches_watch_url(
            "https://soundcloud.com/artist/sets/album",
            &soundcloud
        ));
        assert!(matches_watch_url(
            "https://soundcloud.com/artist/track-name",
            &soundcloud
        ));
        assert!(matches_watch_url(
            "https://soundcloud.com/tracks/12345",
            &soundcloud
        ));
        assert!(!matches_watch_url(
            "https://soundcloud.com/you/likes",
            &soundcloud
        ));
        assert!(!matches_watch_url(
            "https://soundcloud.com/you/sets",
            &soundcloud
        ));
        assert!(!matches_watch_url(
            "https://soundcloud.com/search/sounds",
            &soundcloud
        ));
        assert!(!matches_watch_url(
            "https://soundcloud.com/discover/sets",
            &soundcloud
        ));
    }
}
