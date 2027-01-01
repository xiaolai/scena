use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use crate::validated_https_url;
pub use crate::webchannel_validate::{
    has_catastrophic_quantifier, validate_dark_theme, validate_descriptor,
    validate_history_patterns, validate_manifest_value, validate_recently_enjoyed,
    validate_relative_asset_path,
};
pub use crate::webchannel_watch::{
    matches_watch_url, parse_watch_url, parse_watch_url_compiled, resolve_cover,
    resolve_cover_compiled, CompiledWebChannel, ParsedWebChannelWatchItem, ResolvedCover,
};

pub const DEFAULT_SYSTEM_IMAGE: &str = "play.tv";
pub const MAX_HISTORY_PATTERNS: usize = 16;
pub const MAX_HISTORY_PATTERN_LENGTH: usize = 256;
pub const MAX_HISTORY_REGEX_LENGTH: usize = 200;
pub const MAX_STRATEGIES: usize = 8;
pub const MAX_URL_TEMPLATES: usize = 4;
pub const MAX_SELECTORS_PER_LIST: usize = 8;
pub const MAX_SELECTOR_LENGTH: usize = 160;
pub const MAX_DARK_THEME_COOKIES: usize = 4;
pub const MAX_DARK_THEME_LOCAL_STORAGE_ENTRIES: usize = 4;
pub const MAX_DARK_THEME_VALUE_LENGTH: usize = 128;

pub const COMMON_AUTH_HOSTS: &[&str] = &[
    "accounts.google.com",
    "accounts.youtube.com",
    "apis.google.com",
    "gds.google.com",
    "consent.google.com",
    "myaccount.google.com",
    "oauth2.googleapis.com",
    "ssl.gstatic.com",
    "gstatic.com",
    "appleid.apple.com",
    "idmsa.apple.com",
    "login.microsoftonline.com",
    "login.live.com",
    "graph.qq.com",
    "open.weixin.qq.com",
    "ptlogin2.qq.com",
    "xui.ptlogin2.qq.com",
];

const EXCLUDED_PRIMARY_LINK_HOSTS: &[&str] = &[
    "cloudfront.net",
    "akamaized.net",
    "myqcloud.com",
    "amazon.com",
    "amazon.co.uk",
    "amazon.co.jp",
    "amazon.de",
    "amazon.ca",
    "amazon.com.au",
    "media-amazon.com",
    "ssl-images-amazon.com",
    "google.com",
    "apple.com",
    "qq.com",
    "163.com",
    "microsoft.com",
    "akamaihd.net",
    "fastly.net",
    "googlevideo.com",
    "ytimg.com",
    "ggpht.com",
    "googleusercontent.com",
    "ttvnw.net",
    "jtvnw.net",
    "twitchcdn.net",
    "scdn.co",
    "spotifycdn.com",
    "mzstatic.com",
    "youtube-nocookie.com",
];

const MULTI_TENANT_CDN_HOSTS: &[&str] = &["cloudfront.net", "akamaized.net", "myqcloud.com"];

const AUTH_SUBDOMAIN_PREFIXES: &[&str] = &[
    "signin.",
    "ap.",
    "account.",
    "accounts.",
    "auth.",
    "login.",
    "passport.",
    "id.",
    "oauth.",
    "sso.",
    "ptlogin2.",
    "xui.",
];

pub const FAIRPLAY_DRM_CINEMA_HOSTS: &[&str] = &[
    "netflix.com",
    "primevideo.com",
    "tv.apple.com",
    "disneyplus.com",
    "hulu.com",
    "max.com",
    "hbomax.com",
    "paramountplus.com",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum WebChannelMediaKind {
    #[serde(rename = "movie_or_tv")]
    MovieOrTV,
    #[serde(rename = "video")]
    Video,
    #[serde(rename = "music")]
    Music,
    #[serde(rename = "podcast")]
    Podcast,
    #[serde(rename = "audiobook")]
    Audiobook,
    #[serde(rename = "book")]
    Book,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum WebChannelCoverAspect {
    Landscape,
    Poster,
    Square,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum WebChannelCoverStrategy {
    MediaSession,
    UrlTemplate,
    #[serde(rename = "jsonLD")]
    JsonLD,
    OgImage,
    DomSelector,
    CatalogEnrich,
    Snapshot,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum WebChannelCoverRefererPolicy {
    #[default]
    None,
    ChannelOrigin,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum WebChannelCoverEnrichment {
    Imdb,
    Book,
    #[default]
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum WebChannelCategory {
    International,
    Cn,
    Music,
    Reading,
    Custom,
}

impl WebChannelCategory {
    pub fn infer(id: &str, home_url: &str, explicit: Option<&str>) -> Self {
        if let Some(exp) = explicit.map(|s| s.trim().to_ascii_lowercase()) {
            match exp.as_str() {
                "international" => return Self::International,
                "cn" => return Self::Cn,
                "music" => return Self::Music,
                "reading" => return Self::Reading,
                "custom" => return Self::Custom,
                _ => {}
            }
        }
        let lower_id = id.to_ascii_lowercase();
        let host = url::Url::parse(home_url)
            .ok()
            .and_then(|u| u.host_str().map(|h| h.to_ascii_lowercase()))
            .unwrap_or_default();

        let music_keys = [
            "spotify",
            "music",
            "applemusic",
            "applepodcasts",
            "audible",
            "netease",
            "163.com",
            "qqmusic",
            "y.qq.com",
            "youtubemusic",
            "music.youtube.com",
            "ximalaya",
            "podcast",
            "tidal",
            "soundcloud",
        ];
        if music_keys
            .iter()
            .any(|k| lower_id.contains(k) || host.contains(k))
        {
            return Self::Music;
        }
        let reading_keys = [
            "weread",
            "weread.qq.com",
            "kindle",
            "read.amazon.",
            "readmoo",
            "bookwalker",
            "hyread",
            "kobo",
        ];
        if reading_keys
            .iter()
            .any(|k| lower_id.contains(k) || host.contains(k))
        {
            return Self::Reading;
        }
        let cn_keys = [
            "bilibili", "douyin", "iqiyi", "mgtv", "migu", "mini4k", "tencent", "qq.com", "xigua",
            "youku", "ixigua",
        ];
        if cn_keys
            .iter()
            .any(|k| lower_id.contains(k) || host.contains(k))
        {
            return Self::Cn;
        }
        let intl_keys = [
            "netflix",
            "primevideo",
            "amazon",
            "appletv",
            "tv.apple.com",
            "disneyplus",
            "hulu",
            "max",
            "hbomax",
            "paramountplus",
            "crunchyroll",
            "youtube",
            "twitch",
        ];
        if intl_keys
            .iter()
            .any(|k| lower_id.contains(k) || host.contains(k))
        {
            return Self::International;
        }
        Self::Custom
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebChannelCoverURLTemplate {
    pub url_regex: String,
    pub template: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebChannelDOMSelectors {
    #[serde(default)]
    pub title: Vec<String>,
    #[serde(default)]
    pub subtitle: Vec<String>,
    #[serde(default)]
    pub cover_image: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebChannelRecentlyEnjoyedConfig {
    pub media_kind: WebChannelMediaKind,
    pub cover_aspect: WebChannelCoverAspect,
    pub drm_protected: bool,
    pub cover_strategies: Vec<WebChannelCoverStrategy>,
    #[serde(default, rename = "coverURLTemplates")]
    pub cover_url_templates: Vec<WebChannelCoverURLTemplate>,
    #[serde(default)]
    pub dom_selectors: WebChannelDOMSelectors,
    #[serde(default)]
    pub carry_cover_across_routes: bool,
    #[serde(default)]
    pub referer_policy: WebChannelCoverRefererPolicy,
    #[serde(default)]
    pub enrichment: WebChannelCoverEnrichment,
}

impl WebChannelRecentlyEnjoyedConfig {
    pub fn default_for(category: WebChannelCategory) -> Self {
        match category {
            WebChannelCategory::Music => Self {
                media_kind: WebChannelMediaKind::Music,
                cover_aspect: WebChannelCoverAspect::Square,
                drm_protected: false,
                cover_strategies: vec![
                    WebChannelCoverStrategy::MediaSession,
                    WebChannelCoverStrategy::OgImage,
                ],
                cover_url_templates: Vec::new(),
                dom_selectors: WebChannelDOMSelectors::default(),
                carry_cover_across_routes: false,
                referer_policy: WebChannelCoverRefererPolicy::None,
                enrichment: WebChannelCoverEnrichment::None,
            },
            WebChannelCategory::Reading => Self {
                media_kind: WebChannelMediaKind::Book,
                cover_aspect: WebChannelCoverAspect::Poster,
                drm_protected: false,
                cover_strategies: vec![WebChannelCoverStrategy::OgImage],
                cover_url_templates: Vec::new(),
                dom_selectors: WebChannelDOMSelectors::default(),
                carry_cover_across_routes: true,
                referer_policy: WebChannelCoverRefererPolicy::None,
                enrichment: WebChannelCoverEnrichment::Book,
            },
            WebChannelCategory::International
            | WebChannelCategory::Cn
            | WebChannelCategory::Custom => Self {
                media_kind: WebChannelMediaKind::Video,
                cover_aspect: WebChannelCoverAspect::Landscape,
                drm_protected: false,
                cover_strategies: vec![
                    WebChannelCoverStrategy::MediaSession,
                    WebChannelCoverStrategy::OgImage,
                    WebChannelCoverStrategy::Snapshot,
                ],
                cover_url_templates: Vec::new(),
                dom_selectors: WebChannelDOMSelectors::default(),
                carry_cover_across_routes: false,
                referer_policy: WebChannelCoverRefererPolicy::None,
                enrichment: WebChannelCoverEnrichment::None,
            },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebChannelRegionPreset {
    pub id: String,
    pub label: String,
    #[serde(rename = "homeURL")]
    pub home_url: String,
    pub allowed_hosts: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebChannelDarkThemeCookieHint {
    pub name: String,
    pub value: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub merge_separator: Option<String>,
    #[serde(default)]
    pub skip_if_contains: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebChannelDarkThemeConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color_scheme: Option<String>,
    #[serde(default)]
    pub cookies: Vec<WebChannelDarkThemeCookieHint>,
    #[serde(default)]
    pub local_storage: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WebChannelDescriptor {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default = "default_system_image")]
    pub system_image: String,
    #[serde(rename = "homeURL")]
    pub home_url: String,
    pub allowed_hosts: Vec<String>,
    #[serde(default)]
    pub auth_hosts: Vec<String>,
    #[serde(default)]
    pub region_presets: Vec<WebChannelRegionPreset>,
    #[serde(default, rename = "defaultRegionID")]
    pub default_region_id: Option<String>,
    #[serde(default)]
    pub user_agent: Option<String>,
    #[serde(default, rename = "isolatedDataStoreID")]
    pub isolated_data_store_id: Option<String>,
    #[serde(default)]
    pub user_script_path: Option<String>,
    #[serde(default, rename = "customCSSPath")]
    pub custom_css_path: Option<String>,
    #[serde(default)]
    pub history_patterns: Vec<String>,
    #[serde(default)]
    pub category: Option<String>,
    #[serde(default)]
    pub recently_enjoyed: Option<WebChannelRecentlyEnjoyedConfig>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dark_theme: Option<WebChannelDarkThemeConfig>,
}

fn default_system_image() -> String {
    DEFAULT_SYSTEM_IMAGE.to_string()
}

impl WebChannelDescriptor {
    pub fn resolved_category(&self) -> WebChannelCategory {
        WebChannelCategory::infer(&self.id, &self.home_url, self.category.as_deref())
    }

    pub fn resolved_recently_enjoyed(&self) -> WebChannelRecentlyEnjoyedConfig {
        if let Some(cfg) = &self.recently_enjoyed {
            return cfg.clone();
        }
        if is_known_drm_host_str(&self.home_url) {
            return WebChannelRecentlyEnjoyedConfig {
                media_kind: WebChannelMediaKind::MovieOrTV,
                cover_aspect: WebChannelCoverAspect::Poster,
                drm_protected: true,
                cover_strategies: vec![
                    WebChannelCoverStrategy::JsonLD,
                    WebChannelCoverStrategy::OgImage,
                    WebChannelCoverStrategy::CatalogEnrich,
                ],
                cover_url_templates: Vec::new(),
                dom_selectors: WebChannelDOMSelectors::default(),
                carry_cover_across_routes: false,
                referer_policy: WebChannelCoverRefererPolicy::None,
                enrichment: WebChannelCoverEnrichment::Imdb,
            };
        }
        WebChannelRecentlyEnjoyedConfig::default_for(self.resolved_category())
    }

    pub fn active_region(&self, selected_id: Option<&str>) -> Option<&WebChannelRegionPreset> {
        if self.region_presets.is_empty() {
            return None;
        }
        if let Some(sid) = selected_id {
            if let Some(found) = self.region_presets.iter().find(|r| r.id == sid) {
                return Some(found);
            }
        }
        if let Some(def) = self.default_region_id.as_deref() {
            if let Some(found) = self.region_presets.iter().find(|r| r.id == def) {
                return Some(found);
            }
        }
        self.region_presets.first()
    }

    pub fn effective_home_url(&self, selected_region_id: Option<&str>) -> Option<url::Url> {
        let raw = self
            .active_region(selected_region_id)
            .map(|r| r.home_url.as_str())
            .unwrap_or(&self.home_url);
        validated_https_url(raw)
    }

    pub fn effective_allowed_hosts(&self, selected_region_id: Option<&str>) -> Vec<String> {
        let mut combined = self.allowed_hosts.clone();
        if let Some(region) = self.active_region(selected_region_id) {
            combined.extend(region.allowed_hosts.iter().cloned());
        }
        combined
    }

    /// Hosts eligible for cross-plugin sibling link routing and scoped shared-profile
    /// `clearSession` deletion (`homeURL`, `regionPresets[].homeURL`, and safe `www.`-stripped
    /// apexes).
    /// Excludes `COMMON_AUTH_HOSTS`, multi-tenant CDN apexes/subdomains, shared commerce/platform
    /// parents (including all regional `amazon.*` apexes even for Prime Video), and auth
    /// subdomains so OAuth/SSO sessions are never hijacked or wiped across channels.
    pub fn primary_link_hosts(&self) -> Vec<String> {
        let strip_www = |h: &str| -> String {
            if h.len() > 4 {
                h.strip_prefix("www.").unwrap_or(h).to_string()
            } else {
                h.to_string()
            }
        };

        let mut result: Vec<String> = Vec::new();
        let candidates = std::iter::once(self.home_url.as_str())
            .chain(self.region_presets.iter().map(|r| r.home_url.as_str()));
        for raw in candidates {
            let Some(parsed) = validated_https_url(raw) else {
                continue;
            };
            let Some(raw_host) = parsed.host_str() else {
                continue;
            };
            let host = raw_host
                .to_ascii_lowercase()
                .trim_end_matches('.')
                .to_string();
            if host.is_empty() {
                continue;
            }
            if COMMON_AUTH_HOSTS.iter().any(|p| host_matches(&host, p)) {
                continue;
            }
            if MULTI_TENANT_CDN_HOSTS
                .iter()
                .any(|p| host_matches(&host, p))
            {
                continue;
            }
            let stripped = strip_www(&host);
            if EXCLUDED_PRIMARY_LINK_HOSTS.contains(&host.as_str())
                || EXCLUDED_PRIMARY_LINK_HOSTS.contains(&stripped.as_str())
            {
                continue;
            }
            if AUTH_SUBDOMAIN_PREFIXES.iter().any(|p| host.starts_with(p))
                || host.contains(".account.")
            {
                continue;
            }
            if !result.contains(&host) {
                result.push(host.clone());
            }
            if stripped != host && !result.contains(&stripped) {
                result.push(stripped);
            }
        }
        result
    }
}

/// Deterministic RFC 4122 v5-formatted UUID (uppercase hex matching Swift `UUID.uuidString`).
pub fn deterministic_store_uuid(channel_id: &str) -> String {
    let normalized = format!("scena.webchannel:{}", channel_id.trim().to_lowercase());
    let mut digest = Sha256::digest(normalized.as_bytes());
    digest[6] = (digest[6] & 0x0F) | 0x50;
    digest[8] = (digest[8] & 0x3F) | 0x80;
    format!(
        "{:02X}{:02X}{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}{:02X}{:02X}{:02X}{:02X}",
        digest[0], digest[1], digest[2], digest[3],
        digest[4], digest[5],
        digest[6], digest[7],
        digest[8], digest[9],
        digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]
    )
}

pub fn normalize_host_pattern(raw: &str) -> Option<String> {
    let mut value = raw.trim().to_ascii_lowercase();
    if let Some(rest) = value.strip_prefix("*.") {
        value = rest.to_string();
    } else if let Some(rest) = value.strip_prefix('.') {
        value = rest.to_string();
    }
    while value.ends_with('.') {
        value.pop();
    }
    if value.is_empty()
        || value.contains('/')
        || value.contains(':')
        || value.contains('?')
        || value.contains('#')
        || value.contains('*')
        || value.chars().any(char::is_whitespace)
    {
        return None;
    }
    Some(value)
}

pub fn host_matches(host: &str, pattern: &str) -> bool {
    let Some(norm_pattern) = normalize_host_pattern(pattern) else {
        return false;
    };
    let mut norm_host = host.trim().to_ascii_lowercase();
    while norm_host.ends_with('.') {
        norm_host.pop();
    }
    if norm_host.is_empty() {
        return false;
    }
    norm_host == norm_pattern || norm_host.ends_with(&format!(".{norm_pattern}"))
}

pub fn is_known_drm_host_str(raw_url: &str) -> bool {
    let Ok(parsed) = url::Url::parse(raw_url) else {
        return false;
    };
    let Some(host) = parsed.host_str() else {
        return false;
    };
    let lower = host.to_ascii_lowercase();
    FAIRPLAY_DRM_CINEMA_HOSTS
        .iter()
        .any(|d| lower == *d || lower.ends_with(&format!(".{d}")))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NavigationDecision {
    Allow,
    OpenExternally,
    Block(String),
}

impl NavigationDecision {
    pub fn to_json(&self) -> Value {
        match self {
            Self::Allow => json!({ "decision": "allow" }),
            Self::OpenExternally => json!({ "decision": "openExternally" }),
            Self::Block(reason) => json!({ "decision": "block", "reason": reason }),
        }
    }
}

const AMAZON_AUTH_GATEWAY_HOSTS: &[&str] = &[
    "amazon.com",
    "amazon.co.jp",
    "amazon.co.uk",
    "amazon.de",
    "amazon.ca",
    "amazon.com.au",
];

const PRIME_VIDEO_ID: &str = "com.scenaplayer.plugin.primevideo";

fn has_dot_dot_path_segment(raw_url: &str, parsed: &url::Url) -> bool {
    let raw_path = raw_url
        .trim()
        .split_once("://")
        .map(|(_, rest)| rest)
        .and_then(|rest| rest.find('/').map(|idx| &rest[idx..]))
        .map(|p| p.split(['?', '#']).next().unwrap_or(p))
        .unwrap_or("");
    let decoded_raw = crate::webchannel_watch::percent_decode_utf8(raw_path);
    let decoded_parsed = crate::webchannel_watch::percent_decode_utf8(parsed.path());
    for candidate in [
        raw_path,
        decoded_raw.as_str(),
        parsed.path(),
        decoded_parsed.as_str(),
    ] {
        if candidate
            .split(['/', '\\'])
            .any(|seg| seg == ".." || crate::webchannel_watch::percent_decode_utf8(seg) == "..")
        {
            return true;
        }
    }
    false
}

fn normalized_amazon_gateway_bare_host(parsed: &url::Url) -> Option<String> {
    if !parsed.scheme().eq_ignore_ascii_case("https") {
        return None;
    }
    let mut host = parsed.host_str()?.to_ascii_lowercase();
    while host.ends_with('.') {
        host.pop();
    }
    if host.is_empty() {
        return None;
    }
    let bare = if host.len() > 4 {
        host.strip_prefix("www.").unwrap_or(&host)
    } else {
        &host
    };
    if AMAZON_AUTH_GATEWAY_HOSTS.contains(&bare) {
        Some(bare.to_string())
    } else {
        None
    }
}

/// Allows Amazon's path-scoped auth gateways (`/ap/`, `/ax/`) on regional retail hosts only for
/// channels configured with Amazon SSO auth hosts, without opening retail pages like `/dp/`.
pub fn is_scoped_amazon_auth_url(raw_url: &str, descriptor: &WebChannelDescriptor) -> bool {
    let Ok(parsed) = url::Url::parse(raw_url.trim()) else {
        return false;
    };
    is_scoped_amazon_auth_parsed(raw_url, &parsed, descriptor)
}

fn is_scoped_amazon_auth_parsed(
    raw_url: &str,
    parsed: &url::Url,
    descriptor: &WebChannelDescriptor,
) -> bool {
    if normalized_amazon_gateway_bare_host(parsed).is_none()
        || has_dot_dot_path_segment(raw_url, parsed)
    {
        return false;
    }
    let lower_path = parsed.path().to_ascii_lowercase();
    if !(lower_path.starts_with("/ap/") || lower_path.starts_with("/ax/")) {
        return false;
    }
    descriptor.auth_hosts.iter().any(|entry| {
        let norm = normalize_host_pattern(entry).unwrap_or_else(|| entry.to_ascii_lowercase());
        AMAZON_AUTH_GATEWAY_HOSTS
            .iter()
            .any(|gw| norm == *gw || norm.ends_with(&format!(".{gw}")))
    })
}

/// Allows Prime Video's path-scoped video routes (`/gp/video`, `/detail/`) on regional Amazon hosts
/// without widening `allowedHosts` or `primaryLinkHosts` to retail commerce pages like `/dp/`.
pub fn is_scoped_prime_video_amazon_url(raw_url: &str, descriptor: &WebChannelDescriptor) -> bool {
    let Ok(parsed) = url::Url::parse(raw_url.trim()) else {
        return false;
    };
    is_scoped_prime_video_amazon_parsed(raw_url, &parsed, descriptor)
}

fn is_scoped_prime_video_amazon_parsed(
    raw_url: &str,
    parsed: &url::Url,
    descriptor: &WebChannelDescriptor,
) -> bool {
    if !descriptor.id.eq_ignore_ascii_case(PRIME_VIDEO_ID)
        || normalized_amazon_gateway_bare_host(parsed).is_none()
        || has_dot_dot_path_segment(raw_url, parsed)
    {
        return false;
    }
    let lower_path = parsed.path().to_ascii_lowercase();
    lower_path == "/gp/video"
        || lower_path.starts_with("/gp/video/")
        || lower_path.starts_with("/detail/")
}

pub fn decide_navigation(
    raw_url: &str,
    descriptor: &WebChannelDescriptor,
    active_region_id: Option<&str>,
    is_main_frame: bool,
    allow_common_auth_hosts: bool,
    extra_allowed_hosts: &[String],
) -> NavigationDecision {
    let Ok(parsed) = url::Url::parse(raw_url.trim()) else {
        return NavigationDecision::Block("Blocked invalid navigation URL.".to_string());
    };
    let scheme = parsed.scheme().to_ascii_lowercase();
    if scheme == "about" {
        let lower = raw_url.trim().to_ascii_lowercase();
        if lower == "about:blank" || lower == "about:srcdoc" {
            return NavigationDecision::Allow;
        }
        return NavigationDecision::Block("Blocked unsupported about: navigation.".to_string());
    }
    if !is_main_frame {
        if scheme == "blob" || scheme == "https" {
            return NavigationDecision::Allow;
        }
        return NavigationDecision::Block(format!(
            "Blocked subframe navigation with scheme '{scheme}'."
        ));
    }
    if scheme != "https" {
        let display = if scheme.is_empty() {
            "unknown".to_string()
        } else {
            format!("{scheme}:")
        };
        return NavigationDecision::Block(format!(
            "Blocked top-level navigation to {display} (only https:// is allowed)."
        ));
    }
    let Some(host) = parsed
        .host_str()
        .map(|h| h.to_ascii_lowercase())
        .filter(|h| !h.is_empty())
    else {
        return NavigationDecision::Block("Blocked navigation with missing host.".to_string());
    };
    let mut permitted = descriptor.effective_allowed_hosts(active_region_id);
    permitted.extend(descriptor.auth_hosts.iter().cloned());
    permitted.extend(extra_allowed_hosts.iter().cloned());
    if allow_common_auth_hosts {
        permitted.extend(COMMON_AUTH_HOSTS.iter().map(|s| (*s).to_string()));
    }
    if permitted.iter().any(|p| host_matches(&host, p))
        || is_scoped_amazon_auth_parsed(raw_url, &parsed, descriptor)
        || is_scoped_prime_video_amazon_parsed(raw_url, &parsed, descriptor)
    {
        NavigationDecision::Allow
    } else {
        NavigationDecision::OpenExternally
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn subframe_allows_blob_https_and_blocks_data_and_dangerous_schemes() {
        let desc: WebChannelDescriptor = serde_json::from_value(json!({
            "id": "com.example.video",
            "name": "Video",
            "homeURL": "https://video.example.com/",
            "allowedHosts": ["video.example.com"]
        }))
        .unwrap();
        assert!(matches!(
            decide_navigation("data:text/html,<h1>ok</h1>", &desc, None, false, true, &[]),
            NavigationDecision::Block(_)
        ));
        assert_eq!(
            decide_navigation(
                "blob:https://video.example.com/1234",
                &desc,
                None,
                false,
                true,
                &[]
            ),
            NavigationDecision::Allow
        );
        assert_eq!(
            decide_navigation(
                "https://cdn.example.net/player",
                &desc,
                None,
                false,
                true,
                &[]
            ),
            NavigationDecision::Allow
        );
        assert!(matches!(
            decide_navigation("javascript:alert(1)", &desc, None, false, true, &[]),
            NavigationDecision::Block(_)
        ));
        assert!(matches!(
            decide_navigation("file:///etc/passwd", &desc, None, false, true, &[]),
            NavigationDecision::Block(_)
        ));
        assert!(matches!(
            decide_navigation("data:text/html,<h1>top</h1>", &desc, None, true, true, &[]),
            NavigationDecision::Block(_)
        ));
    }

    #[test]
    fn common_auth_hosts_includes_all_17_expected_hosts() {
        let expected = [
            "accounts.google.com",
            "accounts.youtube.com",
            "apis.google.com",
            "gds.google.com",
            "consent.google.com",
            "myaccount.google.com",
            "oauth2.googleapis.com",
            "ssl.gstatic.com",
            "gstatic.com",
            "appleid.apple.com",
            "idmsa.apple.com",
            "login.microsoftonline.com",
            "login.live.com",
            "graph.qq.com",
            "open.weixin.qq.com",
            "ptlogin2.qq.com",
            "xui.ptlogin2.qq.com",
        ];
        assert_eq!(COMMON_AUTH_HOSTS.len(), 17);
        for host in expected {
            assert!(
                COMMON_AUTH_HOSTS.contains(&host),
                "missing common auth host {host}"
            );
        }
    }

    #[test]
    fn dark_theme_preserved_and_validated() {
        let raw = json!({
            "id": "com.example.dark",
            "name": "Dark Channel",
            "homeURL": "https://video.example.com/",
            "allowedHosts": ["video.example.com"],
            "darkTheme": {
                "colorScheme": "DARK",
                "cookies": [
                    {
                        "name": "PREF",
                        "value": "f6=400",
                        "mergeSeparator": "&",
                        "skipIfContains": ["f6=400"]
                    }
                ],
                "localStorage": {
                    "theme": "dark"
                }
            }
        });
        let desc = validate_manifest_value(&raw).expect("valid darkTheme manifest");
        let dark = desc
            .dark_theme
            .as_ref()
            .expect("darkTheme must be preserved");
        assert_eq!(dark.color_scheme.as_deref(), Some("dark"));
        assert_eq!(dark.cookies.len(), 1);
        assert_eq!(dark.cookies[0].name, "PREF");
        assert_eq!(dark.cookies[0].value, "f6=400");
        assert_eq!(dark.cookies[0].merge_separator.as_deref(), Some("&"));
        assert_eq!(dark.cookies[0].skip_if_contains, vec!["f6=400"]);
        assert_eq!(
            dark.local_storage.get("theme").map(String::as_str),
            Some("dark")
        );

        let serialized = serde_json::to_value(&desc).unwrap();
        assert_eq!(serialized["darkTheme"]["colorScheme"], "dark");
        assert_eq!(serialized["darkTheme"]["cookies"][0]["mergeSeparator"], "&");

        for bad_dark in [
            json!({ "colorScheme": "neon" }),
            json!({ "cookies": [{ "name": "bad;name", "value": "1" }] }),
            json!({ "cookies": [{ "name": "ok", "value": "bad;val" }] }),
            json!({ "cookies": [{ "name": "ok", "value": "1", "mergeSeparator": ";" }] }),
            json!({ "localStorage": { "k1": "v1", "k2": "v2", "k3": "v3", "k4": "v4", "k5": "v5" } }),
        ] {
            let mut bad = raw.clone();
            bad["darkTheme"] = bad_dark;
            let err = validate_manifest_value(&bad).unwrap_err();
            assert_eq!(err.code, "invalidDarkTheme");
        }
    }

    #[test]
    fn primary_link_hosts_excludes_auth_shared_parents_and_multi_tenant_cdns() {
        let imdb: WebChannelDescriptor = serde_json::from_value(json!({
            "id": "com.scenaplayer.plugin.imdb",
            "name": "IMDb",
            "homeURL": "https://www.imdb.com/",
            "allowedHosts": ["imdb.com", "cloudfront.net"],
            "authHosts": ["imdb.com", "www.imdb.com", "amazon.com", "signin.amazon.com"],
            "regionPresets": [
                { "id": "cdn", "label": "CDN", "homeURL": "https://d123.cloudfront.net/", "allowedHosts": ["cloudfront.net"] },
                { "id": "ak", "label": "AK", "homeURL": "https://foo.akamaized.net/", "allowedHosts": ["akamaized.net"] },
                { "id": "qc", "label": "QC", "homeURL": "https://bar.myqcloud.com/", "allowedHosts": ["myqcloud.com"] },
                { "id": "oauth", "label": "OAuth", "homeURL": "https://oauth2.googleapis.com/", "allowedHosts": ["oauth2.googleapis.com"] },
                { "id": "amz", "label": "Amazon", "homeURL": "https://www.amazon.com/", "allowedHosts": ["amazon.com"] },
                { "id": "sso", "label": "SSO", "homeURL": "https://signin.example.org/", "allowedHosts": ["signin.example.org"] }
            ]
        }))
        .unwrap();
        assert_eq!(imdb.primary_link_hosts(), vec!["www.imdb.com", "imdb.com"]);

        let apple_music: WebChannelDescriptor = serde_json::from_value(json!({
            "id": "com.scenaplayer.plugin.apple-music",
            "name": "Apple Music",
            "homeURL": "https://music.apple.com/",
            "allowedHosts": ["music.apple.com"],
            "authHosts": ["appleid.apple.com", "idmsa.apple.com"]
        }))
        .unwrap();
        assert_eq!(apple_music.primary_link_hosts(), vec!["music.apple.com"]);
    }

    #[test]
    fn prime_video_and_siblings_exclude_shared_amazon_sso_hosts() {
        let prime_video: WebChannelDescriptor = serde_json::from_value(json!({
            "id": "com.scenaplayer.plugin.primevideo",
            "name": "Prime Video",
            "homeURL": "https://www.primevideo.com/",
            "allowedHosts": ["primevideo.com", "amazonvideo.com"],
            "authHosts": [
                "amazon.com", "www.amazon.com", "signin.amazon.com",
                "na.account.amazon.com", "eu.account.amazon.com", "fe.account.amazon.com",
                "amazon.co.jp", "www.amazon.co.jp",
                "amazon.co.uk", "www.amazon.co.uk",
                "amazon.de", "www.amazon.de",
                "amazon.ca", "www.amazon.ca",
                "amazon.com.au", "www.amazon.com.au"
            ],
            "regionPresets": [
                { "id": "global", "label": "Global", "homeURL": "https://www.primevideo.com/", "allowedHosts": ["primevideo.com"] },
                { "id": "us", "label": "US", "homeURL": "https://www.amazon.com/gp/video", "allowedHosts": ["amazon.com"] },
                { "id": "jp", "label": "JP", "homeURL": "https://www.amazon.co.jp/gp/video", "allowedHosts": ["amazon.co.jp"] },
                { "id": "uk", "label": "UK", "homeURL": "https://www.amazon.co.uk/gp/video", "allowedHosts": ["amazon.co.uk"] },
                { "id": "de", "label": "DE", "homeURL": "https://www.amazon.de/gp/video", "allowedHosts": ["amazon.de"] },
                { "id": "ca", "label": "CA", "homeURL": "https://www.amazon.ca/gp/video", "allowedHosts": ["amazon.ca"] },
                { "id": "au", "label": "AU", "homeURL": "https://www.amazon.com.au/gp/video", "allowedHosts": ["amazon.com.au"] },
                { "id": "acct", "label": "Acct", "homeURL": "https://na.account.amazon.com/", "allowedHosts": ["amazon.com"] },
                { "id": "signin", "label": "SignIn", "homeURL": "https://signin.amazon.com/", "allowedHosts": ["amazon.com"] }
            ]
        }))
        .unwrap();
        // Never include amazon.* in primary_link_hosts because clearSession wipes matching domains.
        assert_eq!(
            prime_video.primary_link_hosts(),
            vec!["www.primevideo.com", "primevideo.com"]
        );
        assert_eq!(
            decide_navigation(
                "https://www.amazon.com/gp/video/detail/0ABC12345",
                &prime_video,
                Some("us"),
                true,
                true,
                &[]
            ),
            NavigationDecision::Allow
        );

        let audible: WebChannelDescriptor = serde_json::from_value(json!({
            "id": "com.scenaplayer.plugin.audible",
            "name": "Audible",
            "homeURL": "https://www.audible.com/library/titles",
            "allowedHosts": ["audible.com", "audible.co.jp", "audible.co.uk", "audible.de"],
            "authHosts": [
                "amazon.com", "amazon.co.jp", "amazon.co.uk", "amazon.de", "amazon.ca", "amazon.com.au",
                "audible.com", "audible.co.jp", "audible.co.uk", "audible.de"
            ],
            "regionPresets": [
                { "id": "us", "label": "US", "homeURL": "https://www.audible.com/library/titles", "allowedHosts": ["audible.com"] },
                { "id": "jp", "label": "JP", "homeURL": "https://www.audible.co.jp/library/titles", "allowedHosts": ["audible.co.jp"] },
                { "id": "uk", "label": "UK", "homeURL": "https://www.audible.co.uk/library/titles", "allowedHosts": ["audible.co.uk"] },
                { "id": "de", "label": "DE", "homeURL": "https://www.audible.de/library/titles", "allowedHosts": ["audible.de"] },
                { "id": "ca-amz", "label": "CA", "homeURL": "https://www.amazon.ca/", "allowedHosts": ["amazon.ca"] },
                { "id": "au-amz", "label": "AU", "homeURL": "https://www.amazon.com.au/", "allowedHosts": ["amazon.com.au"] }
            ]
        }))
        .unwrap();
        assert_eq!(
            audible.primary_link_hosts(),
            vec![
                "www.audible.com",
                "audible.com",
                "www.audible.co.jp",
                "audible.co.jp",
                "www.audible.co.uk",
                "audible.co.uk",
                "www.audible.de",
                "audible.de",
            ]
        );
        assert_eq!(
            audible.effective_allowed_hosts(Some("jp")),
            vec![
                "audible.com",
                "audible.co.jp",
                "audible.co.uk",
                "audible.de",
                "audible.co.jp"
            ]
        );
        assert_eq!(
            decide_navigation(
                "https://www.amazon.co.jp/ap/signin",
                &audible,
                Some("jp"),
                true,
                true,
                &[]
            ),
            NavigationDecision::Allow
        );

        let kindle: WebChannelDescriptor = serde_json::from_value(json!({
            "id": "com.scenaplayer.plugin.kindle",
            "name": "Kindle",
            "homeURL": "https://read.amazon.com/",
            "allowedHosts": ["read.amazon.com", "read.amazon.co.jp", "read.amazon.co.uk", "read.amazon.de"],
            "authHosts": ["amazon.com", "amazon.co.jp", "amazon.co.uk", "amazon.de", "amazon.ca", "amazon.com.au"],
            "regionPresets": [
                { "id": "us", "label": "US", "homeURL": "https://read.amazon.com/", "allowedHosts": ["read.amazon.com"] },
                { "id": "jp", "label": "JP", "homeURL": "https://read.amazon.co.jp/", "allowedHosts": ["read.amazon.co.jp"] },
                { "id": "uk", "label": "UK", "homeURL": "https://read.amazon.co.uk/", "allowedHosts": ["read.amazon.co.uk"] },
                { "id": "de", "label": "DE", "homeURL": "https://read.amazon.de/", "allowedHosts": ["read.amazon.de"] },
                { "id": "amz", "label": "AMZ", "homeURL": "https://www.amazon.com/", "allowedHosts": ["amazon.com"] }
            ]
        }))
        .unwrap();
        assert_eq!(
            kindle.primary_link_hosts(),
            vec![
                "read.amazon.com",
                "read.amazon.co.jp",
                "read.amazon.co.uk",
                "read.amazon.de",
            ]
        );
        assert_eq!(
            kindle.effective_allowed_hosts(Some("de")),
            vec![
                "read.amazon.com",
                "read.amazon.co.jp",
                "read.amazon.co.uk",
                "read.amazon.de",
                "read.amazon.de",
            ]
        );
        assert_eq!(
            decide_navigation(
                "https://www.amazon.de/ap/signin",
                &kindle,
                Some("de"),
                true,
                true,
                &[]
            ),
            NavigationDecision::Allow
        );

        let imdb_ca_au: WebChannelDescriptor = serde_json::from_value(json!({
            "id": "com.scenaplayer.plugin.imdb",
            "name": "IMDb",
            "homeURL": "https://www.imdb.com/",
            "allowedHosts": ["imdb.com"],
            "authHosts": ["imdb.com", "amazon.ca", "amazon.com.au"],
            "regionPresets": [
                { "id": "ca", "label": "CA", "homeURL": "https://www.amazon.ca/", "allowedHosts": ["amazon.ca"] },
                { "id": "au", "label": "AU", "homeURL": "https://www.amazon.com.au/", "allowedHosts": ["amazon.com.au"] }
            ]
        }))
        .unwrap();
        assert_eq!(
            imdb_ca_au.primary_link_hosts(),
            vec!["www.imdb.com", "imdb.com"]
        );
    }

    #[test]
    fn scoped_amazon_auth_and_prime_video_routes_block_retail_and_traversal() {
        let kindle: WebChannelDescriptor = serde_json::from_value(json!({
            "id": "com.scenaplayer.plugin.kindle",
            "name": "Kindle",
            "homeURL": "https://read.amazon.com/",
            "allowedHosts": ["read.amazon.com", "read.amazon.co.jp"],
            "authHosts": ["signin.amazon.com", "ap.amazon.com", "na.account.amazon.com"]
        }))
        .unwrap();
        let audible: WebChannelDescriptor = serde_json::from_value(json!({
            "id": "com.scenaplayer.plugin.audible",
            "name": "Audible",
            "homeURL": "https://www.audible.com/library/titles",
            "allowedHosts": ["audible.com"],
            "authHosts": ["signin.amazon.com", "ap.amazon.co.jp"]
        }))
        .unwrap();
        let imdb: WebChannelDescriptor = serde_json::from_value(json!({
            "id": "com.scenaplayer.plugin.imdb",
            "name": "IMDb",
            "homeURL": "https://www.imdb.com/",
            "allowedHosts": ["imdb.com"],
            "authHosts": ["imdb.com", "signin.amazon.com"]
        }))
        .unwrap();
        let yt_music: WebChannelDescriptor = serde_json::from_value(json!({
            "id": "com.scenaplayer.plugin.youtubemusic",
            "name": "YouTube Music",
            "homeURL": "https://music.youtube.com/",
            "allowedHosts": ["music.youtube.com"],
            "authHosts": ["accounts.google.com"]
        }))
        .unwrap();
        let prime_video: WebChannelDescriptor = serde_json::from_value(json!({
            "id": "com.scenaplayer.plugin.primevideo",
            "name": "Prime Video",
            "homeURL": "https://www.primevideo.com/",
            "allowedHosts": ["primevideo.com", "amazonvideo.com"],
            "authHosts": ["signin.amazon.com", "ap.amazon.com", "na.account.amazon.com"],
            "regionPresets": [
                { "id": "global", "label": "Global", "homeURL": "https://www.primevideo.com/", "allowedHosts": ["primevideo.com"] }
            ]
        }))
        .unwrap();

        for desc in [&kindle, &audible, &imdb, &prime_video] {
            assert_eq!(
                decide_navigation(
                    "https://www.amazon.com/ap/signin",
                    desc,
                    None,
                    true,
                    true,
                    &[]
                ),
                NavigationDecision::Allow
            );
            assert_eq!(
                decide_navigation(
                    "https://www.amazon.co.jp/ax/claim/web",
                    desc,
                    None,
                    true,
                    true,
                    &[]
                ),
                NavigationDecision::Allow
            );
            assert_eq!(
                decide_navigation(
                    "https://www.amazon.com/dp/B012345678",
                    desc,
                    None,
                    true,
                    true,
                    &[]
                ),
                NavigationDecision::OpenExternally
            );
            assert_eq!(
                decide_navigation(
                    "https://www.amazon.com/ap/../dp/B012345678",
                    desc,
                    None,
                    true,
                    true,
                    &[]
                ),
                NavigationDecision::OpenExternally
            );
            assert_eq!(
                decide_navigation(
                    "https://www.amazon.com/ap/%2e%2e/dp/B012345678",
                    desc,
                    None,
                    true,
                    true,
                    &[]
                ),
                NavigationDecision::OpenExternally
            );
            assert_eq!(
                decide_navigation(
                    "https://www.amazon.com/ap/..%2fdp/B012345678",
                    desc,
                    None,
                    true,
                    true,
                    &[]
                ),
                NavigationDecision::OpenExternally
            );
            assert_eq!(
                decide_navigation(
                    "https://evil.amazon.com/ap/signin",
                    desc,
                    None,
                    true,
                    true,
                    &[]
                ),
                NavigationDecision::OpenExternally
            );
        }

        // Non-Amazon channels must never get scoped Amazon auth bypass.
        assert_eq!(
            decide_navigation(
                "https://www.amazon.com/ap/signin",
                &yt_music,
                None,
                true,
                true,
                &[]
            ),
            NavigationDecision::OpenExternally
        );

        // Prime Video allows /gp/video and /detail/ on regional amazon.* hosts, but never /dp/, evil.*, or traversal.
        assert_eq!(
            decide_navigation(
                "https://www.amazon.com/gp/video",
                &prime_video,
                Some("global"),
                true,
                true,
                &[]
            ),
            NavigationDecision::Allow
        );
        assert_eq!(
            decide_navigation(
                "https://www.amazon.com/gp/video/detail/0ABC12345",
                &prime_video,
                Some("global"),
                true,
                true,
                &[]
            ),
            NavigationDecision::Allow
        );
        assert_eq!(
            decide_navigation(
                "https://www.amazon.co.jp/detail/0ABC12345",
                &prime_video,
                Some("global"),
                true,
                true,
                &[]
            ),
            NavigationDecision::Allow
        );
        assert_eq!(
            decide_navigation(
                "https://www.amazon.com/dp/B012345678",
                &prime_video,
                Some("global"),
                true,
                true,
                &[]
            ),
            NavigationDecision::OpenExternally
        );
        assert_eq!(
            decide_navigation(
                "https://evil.amazon.com/gp/video",
                &prime_video,
                Some("global"),
                true,
                true,
                &[]
            ),
            NavigationDecision::OpenExternally
        );
        assert_eq!(
            decide_navigation(
                "https://www.amazon.com/gp/video/../../dp/B012345678",
                &prime_video,
                Some("global"),
                true,
                true,
                &[]
            ),
            NavigationDecision::OpenExternally
        );
        assert_eq!(
            decide_navigation(
                "https://www.amazon.com/gp/video/%2e%2e/%2e%2e/dp/B012345678",
                &prime_video,
                Some("global"),
                true,
                true,
                &[]
            ),
            NavigationDecision::OpenExternally
        );
        assert_eq!(
            decide_navigation(
                "https://www.amazon.com/gp/video/..%2f..%2fdp/B012345678",
                &prime_video,
                Some("global"),
                true,
                true,
                &[]
            ),
            NavigationDecision::OpenExternally
        );
        // Non-Prime Amazon sibling must not gain /gp/video or /detail/ routing.
        assert_eq!(
            decide_navigation(
                "https://www.amazon.com/gp/video/detail/0ABC12345",
                &kindle,
                None,
                true,
                true,
                &[]
            ),
            NavigationDecision::OpenExternally
        );
    }
}
