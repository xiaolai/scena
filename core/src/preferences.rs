use serde_json::{json, Map, Value};

use crate::audio_dsp::is_valid_preset_name;
use crate::spina_defaults;
use crate::CoreError;

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "preferences.validate" => handle_validate(payload),
        other => Err(CoreError::new("unknownOp", format!("Unsupported preferences op: {other}"))),
    }
}

fn clamp_f64_key(obj: &mut Map<String, Value>, key: &str, min: f64, max: f64, default: f64, clamped: &mut Vec<String>) {
    if let Some(val) = obj.get(key) {
        let next = match val.as_f64() {
            Some(v) if v.is_finite() => v.clamp(min, max),
            _ => default,
        };
        if val.as_f64() != Some(next) {
            clamped.push(key.to_string());
        }
        obj.insert(key.to_string(), json!(next));
    }
}

fn clamp_i64_key(obj: &mut Map<String, Value>, key: &str, min: i64, max: i64, default: i64, clamped: &mut Vec<String>) {
    if let Some(val) = obj.get(key) {
        let next = match val.as_i64().or_else(|| val.as_f64().filter(|v| v.is_finite()).map(|v| v.round() as i64)) {
            Some(v) => v.clamp(min, max),
            None => default,
        };
        if val.as_i64() != Some(next) {
            clamped.push(key.to_string());
        }
        obj.insert(key.to_string(), json!(next));
    }
}

fn enum_key(obj: &mut Map<String, Value>, key: &str, allowed: &[&str], default: &str, clamped: &mut Vec<String>) {
    if let Some(val) = obj.get(key) {
        let raw = val.as_str().unwrap_or("").trim();
        let matched = allowed.iter().find(|a| a.eq_ignore_ascii_case(raw)).copied();
        let next = matched.unwrap_or(default);
        if raw != next {
            clamped.push(key.to_string());
        }
        obj.insert(key.to_string(), json!(next));
    }
}

pub fn validate_preferences(input: &Map<String, Value>) -> (Map<String, Value>, Vec<String>) {
    let mut out = input.clone();
    let mut clamped = Vec::new();

    clamp_f64_key(&mut out, "playbackSpeed", 0.25, 4.0, spina_defaults::DEFAULT_PLAYBACK_SPEED, &mut clamped);
    clamp_f64_key(&mut out, "volume", 0.0, 2.0, spina_defaults::DEFAULT_VOLUME, &mut clamped);
    clamp_i64_key(&mut out, "audioDelayMs", -5000, 5000, spina_defaults::DEFAULT_AUDIO_DELAY_MS, &mut clamped);

    if let Some(val) = out.get("audioEQPreset") {
        let raw = val.as_str().unwrap_or("").trim();
        if raw.is_empty() || !is_valid_preset_name(raw) {
            clamped.push("audioEQPreset".to_string());
            out.insert("audioEQPreset".to_string(), json!(spina_defaults::DEFAULT_AUDIO_EQPRESET));
        }
    }

    enum_key(&mut out, "appearanceMode", &["light", "dark", "system"], spina_defaults::DEFAULT_APPEARANCE_MODE, &mut clamped);
    enum_key(&mut out, "theme", &["light", "dark", "system"], spina_defaults::DEFAULT_APPEARANCE_MODE, &mut clamped);
    enum_key(&mut out, "tubeWallLayoutStyle", &["grid", "stageRail", "dualHero", "spotlight", "1x2", "2x2", "2x3"], spina_defaults::DEFAULT_TUBE_WALL_LAYOUT_STYLE, &mut clamped);
    enum_key(&mut out, "wallLayout", &["grid", "stageRail", "dualHero", "spotlight", "1x2", "2x2", "2x3"], spina_defaults::DEFAULT_TUBE_WALL_LAYOUT_STYLE, &mut clamped);
    enum_key(&mut out, "tubeWallDirectorMode", &["off", "smartHeat", "randomCruise"], spina_defaults::DEFAULT_TUBE_WALL_DIRECTOR_MODE, &mut clamped);
    enum_key(&mut out, "trayAnimationStyle", &["build_echo", "depth_shimmer", "off"], "build_echo", &mut clamped);

    clamp_f64_key(&mut out, "tubeWallMinHoldSec", 5.0, 120.0, spina_defaults::DEFAULT_TUBE_WALL_MIN_HOLD_SEC, &mut clamped);
    clamp_f64_key(&mut out, "tubeWallMaxHoldSec", 10.0, 300.0, spina_defaults::DEFAULT_TUBE_WALL_MAX_HOLD_SEC, &mut clamped);
    if let (Some(min_h), Some(max_h)) = (
        out.get("tubeWallMinHoldSec").and_then(Value::as_f64),
        out.get("tubeWallMaxHoldSec").and_then(Value::as_f64),
    ) {
        if max_h < min_h {
            out.insert("tubeWallMaxHoldSec".to_string(), json!(min_h));
            clamped.push("tubeWallMaxHoldSec".to_string());
        }
    }
    clamp_f64_key(&mut out, "tubeWallCooldownSec", 0.0, 180.0, spina_defaults::DEFAULT_TUBE_WALL_COOLDOWN_SEC, &mut clamped);
    clamp_f64_key(&mut out, "subtitleFontSize", 18.0, 64.0, spina_defaults::DEFAULT_SUBTITLE_FONT_SIZE, &mut clamped);
    clamp_f64_key(&mut out, "subtitleVerticalMarginPercent", 2.0, 20.0, spina_defaults::DEFAULT_SUBTITLE_VERTICAL_MARGIN_PERCENT, &mut clamped);

    enum_key(&mut out, "subtitleFontFamily", &["system", "serif", "mono", "rounded"], spina_defaults::DEFAULT_SUBTITLE_FONT_FAMILY, &mut clamped);
    enum_key(&mut out, "subtitleFontWeight", &["regular", "medium", "semibold", "bold"], spina_defaults::DEFAULT_SUBTITLE_FONT_WEIGHT, &mut clamped);
    enum_key(&mut out, "subtitleTextColor", &["white", "yellow", "cyan", "green"], spina_defaults::DEFAULT_SUBTITLE_TEXT_COLOR, &mut clamped);
    enum_key(&mut out, "subtitleBackdropStyle", &["none", "cinemaShadow", "translucentBox", "solidBox"], spina_defaults::DEFAULT_SUBTITLE_BACKDROP_STYLE, &mut clamped);
    enum_key(&mut out, "subtitleVerticalPosition", &["bottom", "top"], spina_defaults::DEFAULT_SUBTITLE_VERTICAL_POSITION, &mut clamped);

    (out, clamped)
}

fn handle_validate(payload: Value) -> Result<Value, CoreError> {
    let prefs_obj = payload
        .get("preferences")
        .and_then(Value::as_object)
        .or_else(|| payload.as_object())
        .ok_or_else(|| CoreError::new("invalidPayload", "preferences.validate: expected object"))?;
    let (normalized, clamped_keys) = validate_preferences(prefs_obj);
    Ok(json!({
        "valid": true,
        "normalized": normalized,
        "clampedKeys": clamped_keys
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_clamps_and_allows_negative_audio_delay() {
        let input = json!({
            "playbackSpeed": 9.0,
            "volume": -1.0,
            "audioDelayMs": -2500,
            "audioEQPreset": "bogus",
            "theme": "neon",
            "tubeWallMinHoldSec": 60.0,
            "tubeWallMaxHoldSec": 20.0,
            "subtitleFontSize": 99.0
        });
        let (norm, clamped) = validate_preferences(input.as_object().unwrap());
        assert_eq!(norm["playbackSpeed"], 4.0);
        assert_eq!(norm["volume"], 0.0);
        assert_eq!(norm["audioDelayMs"], -2500);
        assert_eq!(norm["audioEQPreset"], "flat");
        assert_eq!(norm["theme"], "dark");
        assert_eq!(norm["tubeWallMaxHoldSec"], 60.0);
        assert_eq!(norm["subtitleFontSize"], 64.0);
        assert!(!clamped.contains(&"audioDelayMs".to_string()));
        assert!(clamped.contains(&"playbackSpeed".to_string()));

        let extreme = json!({ "audioDelayMs": -9999 });
        let (norm2, clamped2) = validate_preferences(extreme.as_object().unwrap());
        assert_eq!(norm2["audioDelayMs"], -5000);
        assert!(clamped2.contains(&"audioDelayMs".to_string()));
    }
}
