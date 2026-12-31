use serde_json::{json, Map, Value};

use crate::CoreError;

pub const BAND_FREQUENCIES: [f64; 10] = [
    31.25, 62.5, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0,
];
pub const BAND_LABELS: [&str; 10] = [
    "31", "63", "125", "250", "500", "1k", "2k", "4k", "8k", "16k",
];
pub const BAND_Q: f64 = 1.414;
pub const MIN_GAIN_DB: f64 = -12.0;
pub const MAX_GAIN_DB: f64 = 12.0;

pub const CANONICAL_PRESETS: [(&str, [f64; 10]); 8] = [
    ("flat", [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]),
    (
        "dialogue",
        [-2.0, -2.0, -1.0, 1.0, 3.0, 4.5, 4.0, 2.0, 0.0, -1.0],
    ),
    (
        "cinema",
        [3.5, 3.0, 1.5, 0.0, -0.5, 1.0, 2.0, 2.5, 3.0, 2.0],
    ),
    (
        "lateNight",
        [-8.0, -6.0, -3.0, 0.0, 2.0, 3.5, 2.5, 0.0, -1.0, -2.0],
    ),
    (
        "bassBoost",
        [6.0, 5.5, 4.0, 2.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
    ),
    (
        "trebleLift",
        [0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 2.5, 4.0, 5.5, 6.0],
    ),
    ("music", [3.0, 2.5, 1.0, 0.0, -1.0, 0.0, 1.5, 2.5, 3.0, 2.0]),
    (
        "voiceClarity",
        [-4.0, -3.0, -1.0, 1.0, 3.0, 5.0, 4.0, 2.0, 0.0, -1.0],
    ),
];

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "dsp.presets" => handle_presets(payload),
        "dsp.build_lavfi" => handle_build_lavfi(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported dsp op: {other}"),
        )),
    }
}

pub fn preset_bands(preset: &str) -> [f64; 10] {
    let key = preset.trim();
    for (name, gains) in CANONICAL_PRESETS {
        if name.eq_ignore_ascii_case(key) {
            return gains;
        }
    }
    [0.0; 10]
}

pub fn clamp_gain(db: f64) -> f64 {
    if !db.is_finite() {
        return 0.0;
    }
    db.clamp(MIN_GAIN_DB, MAX_GAIN_DB)
}

pub fn is_valid_preset_name(name: &str) -> bool {
    let key = name.trim();
    key.eq_ignore_ascii_case("custom")
        || CANONICAL_PRESETS
            .iter()
            .any(|(n, _)| n.eq_ignore_ascii_case(key))
}

fn fmt_freq(f: f64) -> String {
    if f.fract() == 0.0 {
        format!("{f:.0}")
    } else {
        format!("{f}")
    }
}

pub fn build_lavfi(
    bands: [f64; 10],
    enabled: bool,
    mode: &str,
    boost_pct: Option<f64>,
    late_night_compressor: bool,
    voice_clarity: bool,
) -> (String, Vec<String>, [f64; 10]) {
    let clamped: [f64; 10] = std::array::from_fn(|i| clamp_gain(bands[i]));
    let mut parts: Vec<String> = Vec::new();
    if enabled {
        for (i, &g) in clamped.iter().enumerate() {
            if g.abs() >= 0.05 {
                parts.push(format!(
                    "equalizer=f={}:t=q:w={BAND_Q:.3}:g={g:.1}",
                    fmt_freq(BAND_FREQUENCIES[i])
                ));
            }
        }
    }
    if let Some(pct) = boost_pct {
        if pct.is_finite() && pct > 0.0 && !(99.5..=100.5).contains(&pct) {
            let clamped_pct = pct.min(200.0);
            parts.push(format!("volume={:.2}", clamped_pct / 100.0));
        }
    }
    if late_night_compressor {
        parts.push("acompressor=threshold=-20dB:ratio=4:attack=5:release=100".to_string());
    }
    if voice_clarity {
        parts.push("highpass=f=90".to_string());
        parts.push("equalizer=f=1800:t=q:w=1.2:g=4.0".to_string());
        parts.push("acompressor=threshold=-20dB:ratio=3:attack=10:release=120".to_string());
    }
    if parts.is_empty() {
        return (String::new(), parts, clamped);
    }
    let filter = if mode.eq_ignore_ascii_case("chained") {
        parts
            .iter()
            .map(|p| format!("lavfi=[{p}]"))
            .collect::<Vec<_>>()
            .join(",")
    } else {
        format!("lavfi=[{}]", parts.join(","))
    };
    (filter, parts, clamped)
}

fn handle_presets(payload: Value) -> Result<Value, CoreError> {
    let mut presets_map = Map::new();
    for (name, gains) in CANONICAL_PRESETS {
        presets_map.insert(name.to_string(), json!(gains));
    }
    let selected = payload
        .get("preset")
        .and_then(Value::as_str)
        .map(preset_bands);
    Ok(json!({
        "frequencies": BAND_FREQUENCIES,
        "labels": BAND_LABELS,
        "q": BAND_Q,
        "minGainDb": MIN_GAIN_DB,
        "maxGainDb": MAX_GAIN_DB,
        "presets": presets_map,
        "selectedBands": selected
    }))
}

fn handle_build_lavfi(payload: Value) -> Result<Value, CoreError> {
    let enabled = payload
        .get("enabled")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let mode = payload
        .get("mode")
        .and_then(Value::as_str)
        .unwrap_or("single_graph");
    let boost_pct = payload.get("boostPct").and_then(Value::as_f64);
    let late_night = payload
        .get("lateNightCompressor")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let voice_clarity = payload
        .get("voiceClarity")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let bands: [f64; 10] = if let Some(arr) = payload.get("bands").and_then(Value::as_array) {
        std::array::from_fn(|i| arr.get(i).and_then(Value::as_f64).unwrap_or(0.0))
    } else if let Some(preset) = payload.get("preset").and_then(Value::as_str) {
        preset_bands(preset)
    } else {
        [0.0; 10]
    };
    let (filter, parts, clamped) =
        build_lavfi(bands, enabled, mode, boost_pct, late_night, voice_clarity);
    Ok(json!({
        "filter": filter,
        "parts": parts,
        "clampedBands": clamped
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canonical_presets_and_lavfi_modes_match_contract() {
        assert_eq!(BAND_FREQUENCIES[0], 31.25);
        assert_eq!(BAND_FREQUENCIES[9], 16000.0);
        assert_eq!(preset_bands("dialogue")[5], 4.5);
        assert_eq!(preset_bands("lateNight")[0], -8.0);
        assert_eq!(preset_bands("voiceClarity")[5], 5.0);
        assert_eq!(preset_bands("unknown"), [0.0; 10]);

        let (single, _, clamped) = build_lavfi(
            [18.0, 0.0, 0.0, 0.0, 3.5, 0.0, 0.0, 0.0, 0.0, -20.0],
            true,
            "single_graph",
            Some(125.0),
            true,
            false,
        );
        assert_eq!(clamped[0], 12.0);
        assert_eq!(clamped[9], -12.0);
        assert!(single.starts_with("lavfi=[") && single.ends_with(']'));
        assert!(single.contains("equalizer=f=31.25:t=q:w=1.414:g=12.0"));
        assert!(single.contains("equalizer=f=500:t=q:w=1.414:g=3.5"));
        assert!(single.contains("equalizer=f=16000:t=q:w=1.414:g=-12.0"));
        assert!(single.contains("volume=1.25"));
        assert!(single.contains("acompressor=threshold=-20dB:ratio=4:attack=5:release=100"));

        let (chained, _, _) = build_lavfi([0.0; 10], false, "chained", None, false, true);
        assert_eq!(
            chained,
            "lavfi=[highpass=f=90],lavfi=[equalizer=f=1800:t=q:w=1.2:g=4.0],lavfi=[acompressor=threshold=-20dB:ratio=3:attack=10:release=120]"
        );

        let (empty, _, _) = build_lavfi(
            preset_bands("flat"),
            true,
            "single_graph",
            Some(100.0),
            false,
            false,
        );
        assert_eq!(empty, "");
    }
}
