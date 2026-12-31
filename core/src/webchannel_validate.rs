use std::collections::{BTreeMap, HashSet};

use regex::Regex;
use serde_json::Value;

use crate::webchannel::{
    normalize_host_pattern, WebChannelCoverStrategy, WebChannelCoverURLTemplate,
    WebChannelDOMSelectors, WebChannelDarkThemeConfig, WebChannelDarkThemeCookieHint,
    WebChannelDescriptor, WebChannelRecentlyEnjoyedConfig, WebChannelRegionPreset,
    DEFAULT_SYSTEM_IMAGE, MAX_DARK_THEME_COOKIES, MAX_DARK_THEME_LOCAL_STORAGE_ENTRIES,
    MAX_DARK_THEME_VALUE_LENGTH, MAX_HISTORY_PATTERNS, MAX_HISTORY_PATTERN_LENGTH,
    MAX_HISTORY_REGEX_LENGTH, MAX_SELECTORS_PER_LIST, MAX_SELECTOR_LENGTH, MAX_STRATEGIES,
    MAX_URL_TEMPLATES,
};
use crate::{validated_https_url, CoreError};

pub fn validate_manifest_value(value: &Value) -> Result<WebChannelDescriptor, CoreError> {
    let (raw_desc, fallback_id, fallback_name) = if let Some(wc) = value.get("webChannel") {
        let fid = value.get("id").and_then(Value::as_str).unwrap_or("");
        let fname = value.get("name").and_then(Value::as_str).unwrap_or("");
        (wc, fid, fname)
    } else {
        (value, "", "")
    };

    let mut desc: WebChannelDescriptor = serde_json::from_value(raw_desc.clone())
        .map_err(|e| CoreError::new("invalidManifest", format!("Invalid webChannel JSON: {e}")))?;

    desc.id = desc.id.trim().to_string();
    desc.name = desc.name.trim().to_string();
    if desc.id.is_empty() && !fallback_id.trim().is_empty() {
        desc.id = fallback_id.trim().to_string();
    }
    if desc.name.is_empty() && !fallback_name.trim().is_empty() {
        desc.name = fallback_name.trim().to_string();
    }
    desc.system_image = desc.system_image.trim().to_string();
    if desc.system_image.is_empty() {
        desc.system_image = DEFAULT_SYSTEM_IMAGE.to_string();
    }
    desc.home_url = desc.home_url.trim().to_string();
    validate_descriptor(desc)
}

pub fn validate_descriptor(
    mut desc: WebChannelDescriptor,
) -> Result<WebChannelDescriptor, CoreError> {
    if desc.id.is_empty() {
        return Err(CoreError::new(
            "emptyChannelID",
            "Web channel descriptor requires a non-empty id.",
        ));
    }
    if desc.name.is_empty() {
        return Err(CoreError::new(
            "emptyChannelName",
            "Web channel descriptor requires a non-empty name.",
        ));
    }
    if validated_https_url(&desc.home_url).is_none() {
        return Err(CoreError::new(
            "invalidHomeURL",
            format!(
                "Web channel homeURL '{}' must be a valid https:// URL with a host.",
                desc.home_url
            ),
        ));
    }
    let cleaned_allowed = validate_host_patterns(&desc.allowed_hosts, true)?;
    let cleaned_auth = validate_host_patterns(&desc.auth_hosts, false)?;

    let mut seen_regions = HashSet::new();
    let mut cleaned_presets = Vec::new();
    for preset in &desc.region_presets {
        let pid = preset.id.trim();
        let plabel = preset.label.trim();
        if pid.is_empty() || plabel.is_empty() {
            return Err(CoreError::new(
                "invalidRegionPreset",
                "Preset id and label must be non-empty.",
            ));
        }
        if !seen_regions.insert(pid.to_string()) {
            return Err(CoreError::new(
                "invalidRegionPreset",
                format!("Duplicate preset id '{pid}'."),
            ));
        }
        if validated_https_url(&preset.home_url).is_none() {
            return Err(CoreError::new(
                "invalidRegionPreset",
                format!("Preset '{pid}' homeURL must be https://."),
            ));
        }
        let phosts = validate_host_patterns(&preset.allowed_hosts, true)?;
        cleaned_presets.push(WebChannelRegionPreset {
            id: pid.to_string(),
            label: plabel.to_string(),
            home_url: preset.home_url.trim().to_string(),
            allowed_hosts: phosts,
        });
    }

    if let Some(script) = &desc.user_script_path {
        validate_relative_asset_path(script)?;
    }
    if let Some(css) = &desc.custom_css_path {
        validate_relative_asset_path(css)?;
    }
    let cleaned_history = validate_history_patterns(&desc.history_patterns)?;
    let cleaned_re = match desc.recently_enjoyed.take() {
        Some(cfg) => Some(validate_recently_enjoyed(cfg)?),
        None => None,
    };
    let cleaned_dark = match desc.dark_theme.take() {
        Some(cfg) => Some(validate_dark_theme(cfg)?),
        None => None,
    };

    desc.default_region_id = match desc.default_region_id.as_deref() {
        Some(rid) if cleaned_presets.iter().any(|p| p.id == rid) => Some(rid.to_string()),
        _ => cleaned_presets.first().map(|p| p.id.clone()),
    };
    desc.allowed_hosts = cleaned_allowed;
    desc.auth_hosts = cleaned_auth;
    desc.region_presets = cleaned_presets;
    desc.history_patterns = cleaned_history;
    desc.recently_enjoyed = cleaned_re;
    desc.dark_theme = cleaned_dark;
    desc.user_agent = desc.user_agent.and_then(|s| {
        let t = s.trim();
        if t.is_empty() {
            None
        } else {
            Some(t.to_string())
        }
    });
    desc.category = desc.category.and_then(|s| {
        let t = s.trim();
        if t.is_empty() {
            None
        } else {
            Some(t.to_string())
        }
    });
    match desc.isolated_data_store_id.as_deref().map(str::trim) {
        None | Some("") => {
            desc.isolated_data_store_id =
                Some(crate::webchannel::deterministic_store_uuid(&desc.id));
        }
        Some(raw_uuid) => {
            if !is_canonical_uuid(raw_uuid) {
                return Err(CoreError::new(
                    "invalidManifest",
                    format!("Invalid isolatedDataStoreID UUID '{raw_uuid}'."),
                ));
            }
            desc.isolated_data_store_id = Some(raw_uuid.to_ascii_uppercase());
        }
    }
    Ok(desc)
}

fn is_canonical_uuid(s: &str) -> bool {
    let b = s.as_bytes();
    if b.len() != 36 {
        return false;
    }
    for (i, &ch) in b.iter().enumerate() {
        if matches!(i, 8 | 13 | 18 | 23) {
            if ch != b'-' {
                return false;
            }
        } else if !ch.is_ascii_hexdigit() {
            return false;
        }
    }
    true
}

pub fn validate_dark_theme(
    cfg: WebChannelDarkThemeConfig,
) -> Result<WebChannelDarkThemeConfig, CoreError> {
    let color_scheme = match cfg.color_scheme.as_deref() {
        Some(raw) => {
            let norm = raw.trim().to_ascii_lowercase();
            if norm.is_empty() {
                None
            } else if norm == "dark" || norm == "auto" {
                Some(norm)
            } else {
                return Err(CoreError::new(
                    "invalidDarkTheme",
                    "colorScheme must be 'dark' or 'auto'.",
                ));
            }
        }
        None => None,
    };

    if cfg.cookies.len() > MAX_DARK_THEME_COOKIES {
        return Err(CoreError::new(
            "invalidDarkTheme",
            format!("At most {MAX_DARK_THEME_COOKIES} cookie hints are allowed."),
        ));
    }

    let mut cleaned_cookies = Vec::with_capacity(cfg.cookies.len());
    for cookie in cfg.cookies {
        let name = cookie.name.trim().to_string();
        let value = cookie.value.trim().to_string();
        let valid_name = !name.is_empty()
            && name.len() <= 64
            && name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'));
        if !valid_name {
            return Err(CoreError::new(
                "invalidDarkTheme",
                format!("Invalid cookie name '{name}'."),
            ));
        }
        let valid_value = !value.is_empty()
            && value.len() <= MAX_DARK_THEME_VALUE_LENGTH
            && value.bytes().all(|b| {
                b.is_ascii_alphanumeric() || matches!(b, b'_' | b'=' | b'&' | b':' | b'.' | b'-')
            });
        if !valid_value {
            return Err(CoreError::new(
                "invalidDarkTheme",
                format!("Invalid cookie value for '{name}'."),
            ));
        }
        let merge_separator = match cookie.merge_separator {
            Some(sep) if !sep.is_empty() => {
                if sep.chars().count() > 2 || sep.contains(';') || sep.chars().any(char::is_control)
                {
                    return Err(CoreError::new(
                        "invalidDarkTheme",
                        format!("Invalid cookie mergeSeparator for '{name}'."),
                    ));
                }
                Some(sep)
            }
            _ => None,
        };
        let mut skip_if_contains = Vec::with_capacity(cookie.skip_if_contains.len());
        for token in cookie.skip_if_contains {
            let trimmed = token.trim().to_string();
            if trimmed.is_empty()
                || trimmed.chars().count() > 64
                || trimmed.chars().any(char::is_control)
            {
                return Err(CoreError::new(
                    "invalidDarkTheme",
                    format!("Invalid cookie skipIfContains entry for '{name}'."),
                ));
            }
            skip_if_contains.push(trimmed);
        }
        cleaned_cookies.push(WebChannelDarkThemeCookieHint {
            name,
            value,
            merge_separator,
            skip_if_contains,
        });
    }

    if cfg.local_storage.len() > MAX_DARK_THEME_LOCAL_STORAGE_ENTRIES {
        return Err(CoreError::new(
            "invalidDarkTheme",
            format!(
                "At most {MAX_DARK_THEME_LOCAL_STORAGE_ENTRIES} localStorage entries are allowed."
            ),
        ));
    }

    let mut local_storage = BTreeMap::new();
    for (raw_key, raw_val) in cfg.local_storage {
        let key = raw_key.trim().to_string();
        let val = raw_val.trim().to_string();
        if key.is_empty()
            || key.chars().count() > MAX_DARK_THEME_VALUE_LENGTH
            || val.chars().count() > MAX_DARK_THEME_VALUE_LENGTH
            || key.chars().any(char::is_control)
            || val.chars().any(char::is_control)
        {
            return Err(CoreError::new(
                "invalidDarkTheme",
                format!("Invalid localStorage entry '{raw_key}'."),
            ));
        }
        local_storage.insert(key, val);
    }

    Ok(WebChannelDarkThemeConfig {
        color_scheme,
        cookies: cleaned_cookies,
        local_storage,
    })
}

pub fn validate_recently_enjoyed(
    cfg: WebChannelRecentlyEnjoyedConfig,
) -> Result<WebChannelRecentlyEnjoyedConfig, CoreError> {
    if cfg.cover_strategies.is_empty() {
        return Err(CoreError::new(
            "invalidRecentlyEnjoyed",
            "coverStrategies must not be empty.",
        ));
    }
    if cfg.cover_strategies.len() > MAX_STRATEGIES {
        return Err(CoreError::new(
            "invalidRecentlyEnjoyed",
            format!("At most {MAX_STRATEGIES} coverStrategies are allowed."),
        ));
    }
    let mut seen = HashSet::new();
    for s in &cfg.cover_strategies {
        if !seen.insert(*s) {
            return Err(CoreError::new(
                "invalidRecentlyEnjoyed",
                format!("Duplicate cover strategy '{s:?}'."),
            ));
        }
    }
    if cfg.drm_protected
        && cfg
            .cover_strategies
            .contains(&WebChannelCoverStrategy::Snapshot)
    {
        return Err(CoreError::new(
            "invalidRecentlyEnjoyed",
            "DRM-protected channels cannot include the 'snapshot' cover strategy.",
        ));
    }
    if cfg.cover_url_templates.len() > MAX_URL_TEMPLATES {
        return Err(CoreError::new(
            "invalidRecentlyEnjoyed",
            format!("At most {MAX_URL_TEMPLATES} coverURLTemplates are allowed."),
        ));
    }
    let mut cleaned_templates = Vec::with_capacity(cfg.cover_url_templates.len());
    for entry in &cfg.cover_url_templates {
        let regex_raw = entry.url_regex.trim();
        if regex_raw.is_empty() {
            return Err(CoreError::new(
                "invalidRecentlyEnjoyed",
                "coverURLTemplates.urlRegex must be non-empty.",
            ));
        }
        if regex_raw.chars().count() > MAX_HISTORY_REGEX_LENGTH {
            return Err(CoreError::new(
                "invalidRecentlyEnjoyed",
                format!(
                    "coverURLTemplates.urlRegex exceeds {MAX_HISTORY_REGEX_LENGTH} characters."
                ),
            ));
        }
        if has_catastrophic_quantifier(regex_raw) {
            return Err(CoreError::new(
                "invalidRecentlyEnjoyed",
                format!(
                    "coverURLTemplates.urlRegex '{regex_raw}' contains unsafe nested quantifiers."
                ),
            ));
        }
        Regex::new(regex_raw).map_err(|e| {
            CoreError::new(
                "invalidRecentlyEnjoyed",
                format!("Invalid coverURLTemplates.urlRegex '{regex_raw}': {e}"),
            )
        })?;
        let template_raw = entry.template.trim();
        if !template_raw.starts_with("https://") {
            return Err(CoreError::new(
                "invalidRecentlyEnjoyed",
                format!("coverURLTemplates.template '{template_raw}' must start with https://."),
            ));
        }
        if template_raw.chars().any(|c| c.is_control()) {
            return Err(CoreError::new(
                "invalidRecentlyEnjoyed",
                "coverURLTemplates.template cannot contain control characters or newlines.",
            ));
        }
        validate_template_placeholders(template_raw)?;
        let after_scheme = &template_raw["https://".len()..];
        let authority = after_scheme.split('/').next().unwrap_or("");
        if authority.is_empty() || authority.contains('$') {
            return Err(CoreError::new(
                "invalidRecentlyEnjoyed",
                "coverURLTemplates.template host must be static and non-empty.",
            ));
        }
        let mut dummy = template_raw.to_string();
        for idx in 1..=9 {
            dummy = dummy.replace(&format!("${idx}"), &format!("TOKEN{idx}"));
        }
        if validated_https_url(&dummy).is_none() {
            return Err(CoreError::new(
                "invalidRecentlyEnjoyed",
                format!("coverURLTemplates.template '{template_raw}' is not a valid https:// URL."),
            ));
        }
        cleaned_templates.push(WebChannelCoverURLTemplate {
            url_regex: regex_raw.to_string(),
            template: template_raw.to_string(),
        });
    }

    let cleaned_selectors = WebChannelDOMSelectors {
        title: validate_selector_list(&cfg.dom_selectors.title, "domSelectors.title")?,
        subtitle: validate_selector_list(&cfg.dom_selectors.subtitle, "domSelectors.subtitle")?,
        cover_image: validate_selector_list(
            &cfg.dom_selectors.cover_image,
            "domSelectors.coverImage",
        )?,
    };
    if cfg
        .cover_strategies
        .contains(&WebChannelCoverStrategy::DomSelector)
        && cleaned_selectors.cover_image.is_empty()
    {
        return Err(CoreError::new(
            "invalidRecentlyEnjoyed",
            "coverStrategies includes 'domSelector' but domSelectors.coverImage is empty.",
        ));
    }
    Ok(WebChannelRecentlyEnjoyedConfig {
        cover_url_templates: cleaned_templates,
        dom_selectors: cleaned_selectors,
        ..cfg
    })
}

fn validate_template_placeholders(template: &str) -> Result<(), CoreError> {
    let chars: Vec<char> = template.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == '$' {
            if i + 1 >= chars.len() {
                return Err(CoreError::new(
                    "invalidRecentlyEnjoyed",
                    "coverURLTemplates.template ends with a bare '$'.",
                ));
            }
            let next = chars[i + 1];
            if !('1'..='9').contains(&next) {
                return Err(CoreError::new(
                    "invalidRecentlyEnjoyed",
                    format!("coverURLTemplates.template only supports $1..$9 placeholders (found '${next}')."),
                ));
            }
            if i + 2 < chars.len() && chars[i + 2].is_ascii_digit() {
                return Err(CoreError::new(
                    "invalidRecentlyEnjoyed",
                    "coverURLTemplates.template only supports $1..$9 placeholders (multi-digit capture rejected).",
                ));
            }
            i += 2;
            continue;
        }
        i += 1;
    }
    Ok(())
}

fn validate_selector_list(selectors: &[String], field: &str) -> Result<Vec<String>, CoreError> {
    if selectors.len() > MAX_SELECTORS_PER_LIST {
        return Err(CoreError::new(
            "invalidRecentlyEnjoyed",
            format!("{field} allows at most {MAX_SELECTORS_PER_LIST} selectors."),
        ));
    }
    let mut cleaned = Vec::with_capacity(selectors.len());
    for raw in selectors {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(CoreError::new(
                "invalidRecentlyEnjoyed",
                format!("{field} entries must be non-empty."),
            ));
        }
        if trimmed.chars().count() > MAX_SELECTOR_LENGTH {
            return Err(CoreError::new(
                "invalidRecentlyEnjoyed",
                format!("{field} entry exceeds {MAX_SELECTOR_LENGTH} characters."),
            ));
        }
        if trimmed.chars().any(|c| c.is_control()) {
            return Err(CoreError::new(
                "invalidRecentlyEnjoyed",
                format!("{field} entries cannot contain control characters or newlines."),
            ));
        }
        cleaned.push(trimmed.to_string());
    }
    Ok(cleaned)
}

pub fn validate_history_patterns(raw_patterns: &[String]) -> Result<Vec<String>, CoreError> {
    if raw_patterns.len() > MAX_HISTORY_PATTERNS {
        return Err(CoreError::new(
            "invalidHistoryPattern",
            format!("At most {MAX_HISTORY_PATTERNS} patterns are allowed."),
        ));
    }
    let mut cleaned = Vec::new();
    for raw in raw_patterns {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err(CoreError::new(
                "invalidHistoryPattern",
                "Patterns must be non-empty.",
            ));
        }
        if trimmed.chars().count() > MAX_HISTORY_PATTERN_LENGTH {
            return Err(CoreError::new(
                "invalidHistoryPattern",
                format!("Pattern exceeds {MAX_HISTORY_PATTERN_LENGTH} characters."),
            ));
        }
        if trimmed.starts_with('/') {
            if trimmed.contains("..") || trimmed.chars().any(char::is_whitespace) {
                return Err(CoreError::new(
                    "invalidHistoryPattern",
                    format!("Path prefix '{trimmed}' cannot contain '..' or whitespace."),
                ));
            }
        } else {
            if trimmed.chars().count() > MAX_HISTORY_REGEX_LENGTH {
                return Err(CoreError::new(
                    "invalidHistoryPattern",
                    format!("Regex pattern exceeds {MAX_HISTORY_REGEX_LENGTH} characters."),
                ));
            }
            if has_catastrophic_quantifier(trimmed) {
                return Err(CoreError::new(
                    "invalidHistoryPattern",
                    format!("Regex pattern '{trimmed}' contains unsafe nested quantifiers."),
                ));
            }
            Regex::new(&format!("(?i){trimmed}")).map_err(|e| {
                CoreError::new(
                    "invalidHistoryPattern",
                    format!("Invalid regex '{trimmed}': {e}"),
                )
            })?;
        }
        if !cleaned.iter().any(|p| p == trimmed) {
            cleaned.push(trimmed.to_string());
        }
    }
    Ok(cleaned)
}

pub fn has_catastrophic_quantifier(pattern: &str) -> bool {
    let chars: Vec<char> = pattern.chars().collect();
    let parse_quant = |start: usize| -> (bool, usize) {
        if start >= chars.len() {
            return (false, start);
        }
        match chars[start] {
            '+' | '*' => (true, start + 1),
            '{' => {
                let mut j = start + 1;
                let mut min_s = String::new();
                let mut max_s = String::new();
                let mut saw_comma = false;
                while j < chars.len() && chars[j] != '}' {
                    let c = chars[j];
                    if c == ',' && !saw_comma {
                        saw_comma = true;
                    } else if c.is_ascii_digit() {
                        if saw_comma {
                            max_s.push(c);
                        } else {
                            min_s.push(c);
                        }
                    } else {
                        return (false, start);
                    }
                    j += 1;
                }
                if j >= chars.len() || chars[j] != '}' || min_s.is_empty() {
                    return (false, start);
                }
                let min_v: usize = min_s.parse().unwrap_or(0);
                if saw_comma {
                    if max_s.is_empty() {
                        (true, j + 1)
                    } else {
                        (max_s.parse::<usize>().unwrap_or(0) >= 2, j + 1)
                    }
                } else {
                    (min_v >= 2, j + 1)
                }
            }
            _ => (false, start),
        }
    };

    let mut i = 0;
    let mut in_class = false;
    let mut group_has_quant: Vec<bool> = Vec::new();
    while i < chars.len() {
        let ch = chars[i];
        if ch == '\\' {
            i += 2;
            continue;
        }
        if in_class {
            if ch == ']' {
                in_class = false;
            }
            i += 1;
            continue;
        }
        match ch {
            '[' => {
                in_class = true;
                i += 1;
            }
            '(' => {
                group_has_quant.push(false);
                i += 1;
            }
            ')' => {
                let inner = group_has_quant.pop().unwrap_or(false);
                let (rep, next) = parse_quant(i + 1);
                if rep {
                    if inner {
                        return true;
                    }
                    if let Some(top) = group_has_quant.last_mut() {
                        *top = true;
                    }
                    i = next;
                } else {
                    if inner {
                        if let Some(top) = group_has_quant.last_mut() {
                            *top = true;
                        }
                    }
                    i += 1;
                }
            }
            _ => {
                let (rep, next) = parse_quant(i);
                if rep {
                    if let Some(top) = group_has_quant.last_mut() {
                        *top = true;
                    }
                    i = next;
                } else {
                    i += 1;
                }
            }
        }
    }
    false
}

fn validate_host_patterns(
    raw_list: &[String],
    require_non_empty: bool,
) -> Result<Vec<String>, CoreError> {
    let mut result = Vec::new();
    for raw in raw_list {
        let norm = normalize_host_pattern(raw).ok_or_else(|| {
            CoreError::new(
                "invalidHostPattern",
                format!("Invalid host pattern '{raw}' in web channel descriptor."),
            )
        })?;
        if !result.contains(&norm) {
            result.push(norm);
        }
    }
    if require_non_empty && result.is_empty() {
        return Err(CoreError::new(
            "emptyAllowedHosts",
            "Web channel descriptor must declare at least one allowedHosts entry.",
        ));
    }
    Ok(result)
}

pub fn validate_relative_asset_path(raw_path: &str) -> Result<(), CoreError> {
    let trimmed = raw_path.trim();
    if trimmed.is_empty() || trimmed.contains('\0') {
        return Err(CoreError::new(
            "invalidAssetPath",
            format!("Invalid web channel asset path '{raw_path}'."),
        ));
    }
    if trimmed.starts_with('/') || trimmed.starts_with('\\') {
        return Err(CoreError::new(
            "assetOutsidePluginDirectory",
            format!("Web channel asset path '{raw_path}' escapes the plugin directory."),
        ));
    }
    let mut parts = trimmed.split(['/', '\\']);
    if let Some(first) = parts.next() {
        if first.contains(':') || first == ".." {
            return Err(CoreError::new(
                "assetOutsidePluginDirectory",
                format!("Web channel asset path '{raw_path}' escapes the plugin directory."),
            ));
        }
    }
    if parts.any(|c| {
        c == ".."
            || (c.len() >= 2 && c.as_bytes()[0].is_ascii_alphabetic() && c.as_bytes()[1] == b':')
    }) {
        return Err(CoreError::new(
            "assetOutsidePluginDirectory",
            format!("Web channel asset path '{raw_path}' escapes the plugin directory."),
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validate_relative_asset_path_blocks_traversal_drives_and_unc() {
        for bad in [
            r"..\evil.js",
            r"sub\..\..\evil.js",
            "../evil.js",
            "sub/../../evil.js",
            r"C:\evil.js",
            "C:/evil.js",
            "C:evil.js",
            r".\C:\evil.js",
            "scheme:evil.js",
            "//server/share/a.js",
            r"\\server\share\a.js",
            "/etc/passwd",
            r"\windows\system32\a.js",
        ] {
            let err = validate_relative_asset_path(bad)
                .expect_err(&format!("expected rejection for {bad}"));
            assert_eq!(err.code, "assetOutsidePluginDirectory", "path: {bad}");
        }

        assert_eq!(
            validate_relative_asset_path("").unwrap_err().code,
            "invalidAssetPath"
        );
        assert_eq!(
            validate_relative_asset_path("a\0b.js").unwrap_err().code,
            "invalidAssetPath"
        );

        for ok in [
            "inject.js",
            "./inject.js",
            "scripts/player.js",
            "styles/theme.css",
        ] {
            assert!(
                validate_relative_asset_path(ok).is_ok(),
                "expected ok for {ok}"
            );
        }
    }
}
