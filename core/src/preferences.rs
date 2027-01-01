use std::fs;
use std::path::Path;

use serde_json::{json, Map, Value};

use crate::audio_dsp::is_valid_preset_name;
use crate::fs_atomic::{preserve_corrupt_file, write_bytes_atomic};
use crate::spina_defaults;
use crate::CoreError;

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "preferences.validate" => handle_validate(payload),
        "preferences.load" => handle_load(payload),
        "preferences.save" => handle_save(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported preferences op: {other}"),
        )),
    }
}

fn clamp_f64_key(
    obj: &mut Map<String, Value>,
    key: &str,
    min: f64,
    max: f64,
    default: f64,
    clamped: &mut Vec<String>,
) {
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

fn clamp_i64_key(
    obj: &mut Map<String, Value>,
    key: &str,
    min: i64,
    max: i64,
    default: i64,
    clamped: &mut Vec<String>,
) {
    if let Some(val) = obj.get(key) {
        let next = match val.as_i64().or_else(|| {
            val.as_f64()
                .filter(|v| v.is_finite())
                .map(|v| v.round() as i64)
        }) {
            Some(v) => v.clamp(min, max),
            None => default,
        };
        if val.as_i64() != Some(next) {
            clamped.push(key.to_string());
        }
        obj.insert(key.to_string(), json!(next));
    }
}

fn enum_key(
    obj: &mut Map<String, Value>,
    key: &str,
    allowed: &[&str],
    default: &str,
    clamped: &mut Vec<String>,
) {
    if let Some(val) = obj.get(key) {
        let raw = val.as_str().unwrap_or("").trim();
        let matched = allowed
            .iter()
            .find(|a| a.eq_ignore_ascii_case(raw))
            .copied();
        let next = matched.unwrap_or(default);
        if raw != next {
            clamped.push(key.to_string());
        }
        obj.insert(key.to_string(), json!(next));
    }
}

fn bool_key(
    obj: &mut Map<String, Value>,
    key: &str,
    default: bool,
    clamped: &mut Vec<String>,
) {
    if let Some(val) = obj.get(key) {
        let next = val.as_bool().unwrap_or(default);
        if val.as_bool() != Some(next) {
            clamped.push(key.to_string());
        }
        obj.insert(key.to_string(), json!(next));
    }
}

pub fn validate_preferences(input: &Map<String, Value>) -> (Map<String, Value>, Vec<String>) {
    let mut out = input.clone();
    let mut clamped = Vec::new();

    clamp_f64_key(
        &mut out,
        "playbackSpeed",
        0.25,
        4.0,
        spina_defaults::DEFAULT_PLAYBACK_SPEED,
        &mut clamped,
    );
    clamp_f64_key(
        &mut out,
        "volume",
        0.0,
        2.0,
        spina_defaults::DEFAULT_VOLUME,
        &mut clamped,
    );
    clamp_i64_key(
        &mut out,
        "audioDelayMs",
        -5000,
        5000,
        spina_defaults::DEFAULT_AUDIO_DELAY_MS,
        &mut clamped,
    );

    if let Some(val) = out.get("audioEQPreset") {
        let raw = val.as_str().unwrap_or("").trim();
        if raw.is_empty() || !is_valid_preset_name(raw) {
            clamped.push("audioEQPreset".to_string());
            out.insert(
                "audioEQPreset".to_string(),
                json!(spina_defaults::DEFAULT_AUDIO_EQPRESET),
            );
        }
    }

    enum_key(
        &mut out,
        "appearanceMode",
        &["light", "dark", "system"],
        spina_defaults::DEFAULT_APPEARANCE_MODE,
        &mut clamped,
    );
    enum_key(
        &mut out,
        "theme",
        &["light", "dark", "system"],
        spina_defaults::DEFAULT_APPEARANCE_MODE,
        &mut clamped,
    );
    enum_key(
        &mut out,
        "tubeWallLayoutStyle",
        &[
            "grid",
            "stageRail",
            "dualHero",
            "spotlight",
            "1x2",
            "2x2",
            "2x3",
        ],
        spina_defaults::DEFAULT_TUBE_WALL_LAYOUT_STYLE,
        &mut clamped,
    );
    enum_key(
        &mut out,
        "wallLayout",
        &[
            "grid",
            "stageRail",
            "dualHero",
            "spotlight",
            "1x2",
            "2x2",
            "2x3",
        ],
        spina_defaults::DEFAULT_TUBE_WALL_LAYOUT_STYLE,
        &mut clamped,
    );
    enum_key(
        &mut out,
        "tubeWallDirectorMode",
        &["off", "smartHeat", "randomCruise"],
        spina_defaults::DEFAULT_TUBE_WALL_DIRECTOR_MODE,
        &mut clamped,
    );
    enum_key(
        &mut out,
        "trayAnimationStyle",
        &["build_echo", "depth_shimmer", "off"],
        "build_echo",
        &mut clamped,
    );

    clamp_f64_key(
        &mut out,
        "tubeWallMinHoldSec",
        5.0,
        120.0,
        spina_defaults::DEFAULT_TUBE_WALL_MIN_HOLD_SEC,
        &mut clamped,
    );
    clamp_f64_key(
        &mut out,
        "tubeWallMaxHoldSec",
        10.0,
        300.0,
        spina_defaults::DEFAULT_TUBE_WALL_MAX_HOLD_SEC,
        &mut clamped,
    );
    if let (Some(min_h), Some(max_h)) = (
        out.get("tubeWallMinHoldSec").and_then(Value::as_f64),
        out.get("tubeWallMaxHoldSec").and_then(Value::as_f64),
    ) {
        if max_h < min_h {
            out.insert("tubeWallMaxHoldSec".to_string(), json!(min_h));
            clamped.push("tubeWallMaxHoldSec".to_string());
        }
    }
    clamp_f64_key(
        &mut out,
        "tubeWallCooldownSec",
        0.0,
        180.0,
        spina_defaults::DEFAULT_TUBE_WALL_COOLDOWN_SEC,
        &mut clamped,
    );
    clamp_f64_key(
        &mut out,
        "subtitleFontSize",
        18.0,
        64.0,
        spina_defaults::DEFAULT_SUBTITLE_FONT_SIZE,
        &mut clamped,
    );
    clamp_f64_key(
        &mut out,
        "subtitleVerticalMarginPercent",
        2.0,
        20.0,
        spina_defaults::DEFAULT_SUBTITLE_VERTICAL_MARGIN_PERCENT,
        &mut clamped,
    );

    enum_key(
        &mut out,
        "subtitleFontFamily",
        &["system", "serif", "mono", "rounded"],
        spina_defaults::DEFAULT_SUBTITLE_FONT_FAMILY,
        &mut clamped,
    );
    enum_key(
        &mut out,
        "subtitleFontWeight",
        &["regular", "medium", "semibold", "bold"],
        spina_defaults::DEFAULT_SUBTITLE_FONT_WEIGHT,
        &mut clamped,
    );
    enum_key(
        &mut out,
        "subtitleTextColor",
        &["white", "yellow", "cyan", "green"],
        spina_defaults::DEFAULT_SUBTITLE_TEXT_COLOR,
        &mut clamped,
    );
    enum_key(
        &mut out,
        "subtitleBackdropStyle",
        &["none", "cinemaShadow", "translucentBox", "solidBox"],
        spina_defaults::DEFAULT_SUBTITLE_BACKDROP_STYLE,
        &mut clamped,
    );
    enum_key(
        &mut out,
        "subtitleVerticalPosition",
        &["bottom", "top"],
        spina_defaults::DEFAULT_SUBTITLE_VERTICAL_POSITION,
        &mut clamped,
    );
    enum_key(
        &mut out,
        "windowAspectFitMode",
        &["off", "onVideoStart", "fitAndLock"],
        spina_defaults::DEFAULT_WINDOW_ASPECT_FIT_MODE,
        &mut clamped,
    );
    bool_key(
        &mut out,
        "restoreWindowOnLeaveVideo",
        spina_defaults::DEFAULT_RESTORE_WINDOW_ON_LEAVE_VIDEO,
        &mut clamped,
    );
    bool_key(
        &mut out,
        "autoCropBlackBars",
        spina_defaults::DEFAULT_AUTO_CROP_BLACK_BARS,
        &mut clamped,
    );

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

fn handle_load(payload: Value) -> Result<Value, CoreError> {
    let file_path = payload
        .get("filePath")
        .and_then(Value::as_str)
        .ok_or_else(|| CoreError::new("invalidPayload", "preferences.load: missing filePath"))?;
    let path = Path::new(file_path);
    let raw = match fs::read(path) {
        Ok(b) => b,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok(json!({
                "exists": false,
                "corrupt": false,
                "preferences": {},
                "clampedKeys": []
            }));
        }
        Err(err) => {
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "backupPath": Value::Null,
                "error": format!("Failed reading preferences: {err}"),
                "preferences": {},
                "clampedKeys": []
            }));
        }
    };
    let parsed: Value = match serde_json::from_slice::<Value>(&raw) {
        Ok(v) if v.is_object() => v,
        Ok(_) => {
            let backup = preserve_corrupt_file(path, "preferences");
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "backupPath": backup.map(|p| p.to_string_lossy().into_owned()),
                "error": "Preferences JSON must be an object",
                "preferences": {},
                "clampedKeys": []
            }));
        }
        Err(err) => {
            let backup = preserve_corrupt_file(path, "preferences");
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "backupPath": backup.map(|p| p.to_string_lossy().into_owned()),
                "error": format!("Invalid preferences JSON: {err}"),
                "preferences": {},
                "clampedKeys": []
            }));
        }
    };
    let (normalized, clamped_keys) =
        validate_preferences(parsed.as_object().expect("checked object"));
    Ok(json!({
        "exists": true,
        "corrupt": false,
        "preferences": normalized,
        "clampedKeys": clamped_keys
    }))
}

fn handle_save(payload: Value) -> Result<Value, CoreError> {
    let file_path = payload
        .get("filePath")
        .and_then(Value::as_str)
        .ok_or_else(|| CoreError::new("invalidPayload", "preferences.save: missing filePath"))?;
    let prefs_obj = payload
        .get("preferences")
        .and_then(Value::as_object)
        .ok_or_else(|| {
            CoreError::new(
                "invalidPayload",
                "preferences.save: missing preferences object",
            )
        })?;
    let (normalized, clamped_keys) = validate_preferences(prefs_obj);
    let bytes = serde_json::to_vec_pretty(&normalized).map_err(|e| {
        CoreError::new(
            "serializeError",
            format!("preferences serialize failed: {e}"),
        )
    })?;
    write_bytes_atomic(Path::new(file_path), &bytes)?;
    Ok(json!({
        "saved": true,
        "filePath": file_path,
        "preferences": normalized,
        "clampedKeys": clamped_keys
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::unique_id_hex;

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

    #[test]
    fn loads_saves_atomically_and_backs_up_corrupt_preferences() {
        let dir = std::env::temp_dir().join(format!("scena-prefs-{}", unique_id_hex()));
        let file = dir.join("preferences.json");
        let saved = handle_save(json!({
            "filePath": file,
            "preferences": { "playbackSpeed": 9.0, "appearanceMode": "light" }
        }))
        .unwrap();
        assert_eq!(saved["saved"], true);
        assert_eq!(saved["preferences"]["playbackSpeed"], 4.0);

        let loaded = handle_load(json!({ "filePath": file })).unwrap();
        assert_eq!(loaded["exists"], true);
        assert_eq!(loaded["corrupt"], false);
        assert_eq!(loaded["preferences"]["appearanceMode"], "light");

        fs::write(&file, "{oops").unwrap();
        let corrupt = handle_load(json!({ "filePath": file })).unwrap();
        assert_eq!(corrupt["corrupt"], true);
        assert!(corrupt["backupPath"].as_str().is_some());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn validates_window_aspect_fit_preferences_and_keeps_old_configs_compatible() {
        let old_cfg = json!({
            "playbackSpeed": 1.25,
            "appearanceMode": "dark"
        });
        let (norm_old, clamped_old) = validate_preferences(old_cfg.as_object().unwrap());
        assert_eq!(norm_old["playbackSpeed"], 1.25);
        assert!(clamped_old.is_empty());

        let valid = json!({
            "windowAspectFitMode": "fitAndLock",
            "restoreWindowOnLeaveVideo": false,
            "autoCropBlackBars": true
        });
        let (norm_valid, clamped_valid) = validate_preferences(valid.as_object().unwrap());
        assert_eq!(norm_valid["windowAspectFitMode"], "fitAndLock");
        assert_eq!(norm_valid["restoreWindowOnLeaveVideo"], false);
        assert_eq!(norm_valid["autoCropBlackBars"], true);
        assert!(clamped_valid.is_empty());

        let invalid = json!({
            "windowAspectFitMode": "stretch",
            "restoreWindowOnLeaveVideo": "yes",
            "autoCropBlackBars": 1
        });
        let (norm_bad, clamped_bad) = validate_preferences(invalid.as_object().unwrap());
        assert_eq!(
            norm_bad["windowAspectFitMode"],
            spina_defaults::DEFAULT_WINDOW_ASPECT_FIT_MODE
        );
        assert_eq!(
            norm_bad["restoreWindowOnLeaveVideo"],
            spina_defaults::DEFAULT_RESTORE_WINDOW_ON_LEAVE_VIDEO
        );
        assert_eq!(
            norm_bad["autoCropBlackBars"],
            spina_defaults::DEFAULT_AUTO_CROP_BLACK_BARS
        );
        assert!(clamped_bad.contains(&"windowAspectFitMode".to_string()));
        assert!(clamped_bad.contains(&"restoreWindowOnLeaveVideo".to_string()));
        assert!(clamped_bad.contains(&"autoCropBlackBars".to_string()));
    }
}
