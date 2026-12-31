use serde_json::{json, Value};

use crate::CoreError;

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "deeplink.parse" => handle_parse(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported deeplink op: {other}"),
        )),
    }
}

fn is_safe_slug(slug: &str) -> bool {
    !slug.is_empty()
        && slug
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn normalize_theme(raw: &str) -> Option<&'static str> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "dark" => Some("dark"),
        "light" => Some("light"),
        "system" => Some("system"),
        _ => None,
    }
}

pub fn parse_deeplink(raw: &str, tab_layout: &str) -> Value {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return json!({ "valid": false, "route": Value::Null, "error": "empty" });
    }

    let mut theme: Option<&'static str> = None;
    let route_candidate: String = if trimmed.contains("://") {
        let Ok(parsed) = url::Url::parse(trimmed) else {
            return json!({ "valid": false, "route": Value::Null, "error": "invalidURI" });
        };
        if !parsed.scheme().eq_ignore_ascii_case("scena") {
            return json!({ "valid": false, "route": Value::Null, "error": "unsupportedScheme" });
        }
        for (k, v) in parsed.query_pairs() {
            if k.eq_ignore_ascii_case("theme") {
                theme = normalize_theme(&v);
            }
        }
        let host = parsed.host_str().unwrap_or("").to_ascii_lowercase();
        let path = parsed.path().trim_matches('/');
        match host.as_str() {
            "route" => path.to_string(),
            "channel" => format!("channel/{path}"),
            "" => path.to_string(),
            _ if path.is_empty() => host,
            _ => format!("{host}/{path}"),
        }
    } else {
        trimmed.trim_matches('/').to_string()
    };

    let norm = route_candidate
        .trim()
        .trim_matches('/')
        .to_ascii_lowercase();
    if norm.is_empty() {
        return json!({
            "valid": true,
            "route": "recently-enjoyed",
            "rawRoute": "",
            "channelSlug": Value::Null,
            "settingsTabIndex": Value::Null,
            "settingsTabKey": Value::Null,
            "theme": theme
        });
    }

    if let Some(slug) = norm.strip_prefix("channel/") {
        let clean = slug.trim();
        if is_safe_slug(clean) {
            return json!({
                "valid": true,
                "route": format!("channel/{clean}"),
                "rawRoute": norm,
                "channelSlug": clean,
                "settingsTabIndex": Value::Null,
                "settingsTabKey": Value::Null,
                "theme": theme
            });
        }
        return json!({
            "valid": false,
            "route": Value::Null,
            "rawRoute": norm,
            "theme": theme,
            "error": "invalidChannelSlug"
        });
    }

    let apple_tabs = tab_layout.eq_ignore_ascii_case("apple");
    let settings_tab = |key: &str, idx: i32| {
        json!({
            "valid": true,
            "route": format!("settings/{key}"),
            "rawRoute": norm,
            "channelSlug": Value::Null,
            "settingsTabIndex": idx,
            "settingsTabKey": key,
            "theme": theme
        })
    };

    match norm.as_str() {
        "recently-enjoyed" | "home" | "history" | "main-shell" => json!({
            "valid": true,
            "route": "recently-enjoyed",
            "rawRoute": norm,
            "channelSlug": Value::Null,
            "settingsTabIndex": Value::Null,
            "settingsTabKey": Value::Null,
            "theme": theme
        }),
        "library" | "local-media" => json!({
            "valid": true,
            "route": "library",
            "rawRoute": norm,
            "channelSlug": Value::Null,
            "settingsTabIndex": Value::Null,
            "settingsTabKey": Value::Null,
            "theme": theme
        }),
        "cinema" | "player" => json!({
            "valid": true,
            "route": "cinema",
            "rawRoute": norm,
            "channelSlug": Value::Null,
            "settingsTabIndex": Value::Null,
            "settingsTabKey": Value::Null,
            "theme": theme
        }),
        "podcasts" => json!({
            "valid": true,
            "route": "podcasts",
            "rawRoute": norm,
            "channelSlug": Value::Null,
            "settingsTabIndex": Value::Null,
            "settingsTabKey": Value::Null,
            "theme": theme
        }),
        "wall" | "videowall" | "video-wall" | "tubewall" => json!({
            "valid": true,
            "route": "wall",
            "rawRoute": norm,
            "channelSlug": Value::Null,
            "settingsTabIndex": Value::Null,
            "settingsTabKey": Value::Null,
            "theme": theme
        }),
        "settings"
        | "preferences"
        | "settings/general"
        | "settings-tab-1"
        | "settings-tab-general" => settings_tab("general", 0),
        "settings/playback" | "settings-tab-2" | "settings-tab-playback" => {
            settings_tab("playback", 1)
        }
        "settings/channels" | "settings-tab-3" | "settings-tab-channels" => {
            settings_tab("channels", 2)
        }
        "settings-tab-4" => {
            if apple_tabs {
                settings_tab("videowall", 4)
            } else {
                settings_tab("plugins", 3)
            }
        }
        "settings-tab-5" => {
            if apple_tabs {
                settings_tab("plugins", 3)
            } else {
                settings_tab("videowall", 4)
            }
        }
        "settings/plugins" | "settings-tab-plugins" => settings_tab("plugins", 3),
        "settings/videowall" | "settings/wall" | "settings-tab-videowall" => {
            settings_tab("videowall", 4)
        }
        "settings/ratings" | "settings-tab-6" | "settings-tab-ratings" => {
            settings_tab("ratings", 5)
        }
        "library-detail-sheet"
        | "fix-match-sheet"
        | "add-podcast-feed-sheet"
        | "wall-shortcuts"
        | "wall-stream-url-sheet"
        | "open-url-sheet"
        | "add-web-channel-sheet"
        | "channel-configuration-sheet"
        | "rename-collection-sheet" => json!({
            "valid": true,
            "route": norm,
            "rawRoute": norm,
            "channelSlug": Value::Null,
            "settingsTabIndex": Value::Null,
            "settingsTabKey": Value::Null,
            "theme": theme
        }),
        _ => json!({
            "valid": false,
            "route": Value::Null,
            "rawRoute": norm,
            "channelSlug": Value::Null,
            "settingsTabIndex": Value::Null,
            "settingsTabKey": Value::Null,
            "theme": theme,
            "error": "unknownRoute"
        }),
    }
}

fn handle_parse(payload: Value) -> Result<Value, CoreError> {
    let raw = payload
        .get("raw")
        .and_then(Value::as_str)
        .ok_or_else(|| CoreError::new("invalidPayload", "deeplink.parse: missing raw"))?;
    let tab_layout = payload
        .get("tabLayout")
        .and_then(Value::as_str)
        .unwrap_or("standard");
    Ok(parse_deeplink(raw, tab_layout))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_aliases_tabs_channels_themes_and_rejects_bad_inputs() {
        assert_eq!(
            parse_deeplink("scena://route/local-media", "standard")["route"],
            "library"
        );
        assert_eq!(
            parse_deeplink("scena://route/tubewall", "standard")["route"],
            "wall"
        );
        assert_eq!(parse_deeplink("video-wall", "standard")["route"], "wall");
        assert_eq!(
            parse_deeplink("scena://route/videowall", "standard")["route"],
            "wall"
        );
        assert_eq!(
            parse_deeplink("scena://route/settings-tab-4", "standard")["settingsTabKey"],
            "plugins"
        );
        assert_eq!(
            parse_deeplink("scena://route/settings-tab-4", "apple")["settingsTabKey"],
            "videowall"
        );
        assert_eq!(
            parse_deeplink("scena://route/settings/ratings", "standard")["settingsTabIndex"],
            5
        );

        let ch = parse_deeplink("scena://route/channel/youtube?theme=LIGHT", "standard");
        assert_eq!(ch["valid"], true);
        assert_eq!(ch["channelSlug"], "youtube");
        assert_eq!(ch["theme"], "light");

        assert_eq!(
            parse_deeplink("scena://route/channel/../../etc/passwd", "standard")["valid"],
            false
        );
        assert_eq!(
            parse_deeplink("https://evil.example/route/cinema", "standard")["valid"],
            false
        );
        assert_eq!(
            parse_deeplink("scena://route/nonexistent", "standard")["valid"],
            false
        );
    }
}
