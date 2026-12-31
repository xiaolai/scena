use std::collections::HashMap;
use std::fs;
use std::path::Path;

use serde::Deserialize;
use serde_json::{json, Map, Value};

use crate::fs_atomic::{preserve_corrupt_file, write_bytes_atomic};
use crate::CoreError;

const CURRENT_SCHEMA_VERSION: i32 = 1;
const CLIENT_OWNED_FIELDS: &[&str] = &[
    "isPlayed",
    "playbackPosition",
    "playbackPositionSeconds",
    "lastPlayedAt",
    "localFilePath",
    "isDownloaded",
    "downloadedAt",
    "fileSizeBytes",
];

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "podcast_store.load" => handle_load(payload),
        "podcast_store.save" => handle_save(payload),
        "podcast_store.merge_episodes" => handle_merge_episodes(payload),
        "podcast_store.update_progress" => handle_update_progress(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported podcast_store op: {other}"),
        )),
    }
}

fn empty_document() -> Value {
    json!({
        "schemaVersion": CURRENT_SCHEMA_VERSION,
        "shows": []
    })
}

fn handle_load(payload: Value) -> Result<Value, CoreError> {
    let file_path = payload
        .get("filePath")
        .and_then(Value::as_str)
        .ok_or_else(|| CoreError::new("invalidPayload", "podcast_store.load: missing filePath"))?;
    let path = Path::new(file_path);
    let raw = match fs::read(path) {
        Ok(b) => b,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok(json!({
                "exists": false,
                "corrupt": false,
                "document": empty_document()
            }));
        }
        Err(err) => {
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "backupPath": Value::Null,
                "error": format!("Failed reading podcast store: {err}"),
                "document": empty_document()
            }));
        }
    };

    let parsed: Value = match serde_json::from_slice(&raw) {
        Ok(v) => v,
        Err(err) => {
            let backup = preserve_corrupt_file(path, "subscriptions");
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "backupPath": backup.map(|p| p.to_string_lossy().into_owned()),
                "error": format!("Invalid podcast store JSON: {err}"),
                "document": empty_document()
            }));
        }
    };

    let doc = if parsed.is_array() {
        json!({
            "schemaVersion": CURRENT_SCHEMA_VERSION,
            "shows": parsed
        })
    } else if let Some(mut obj) = parsed.as_object().cloned() {
        if !obj.contains_key("schemaVersion") {
            if let Some(legacy_ver) = obj.remove("SchemaVersion") {
                obj.insert("schemaVersion".into(), legacy_ver);
            }
        }
        if !obj.contains_key("shows") {
            if let Some(legacy_shows) = obj.remove("Shows") {
                obj.insert("shows".into(), legacy_shows);
            }
        }
        let ver = obj
            .get("schemaVersion")
            .and_then(Value::as_i64)
            .unwrap_or(i64::from(CURRENT_SCHEMA_VERSION))
            .max(1);
        obj.insert("schemaVersion".into(), json!(ver));
        obj.entry("shows".to_string()).or_insert_with(|| json!([]));
        Value::Object(obj)
    } else {
        let backup = preserve_corrupt_file(path, "subscriptions");
        return Ok(json!({
            "exists": true,
            "corrupt": true,
            "backupPath": backup.map(|p| p.to_string_lossy().into_owned()),
            "error": "Podcast store must be a JSON object or array",
            "document": empty_document()
        }));
    };

    Ok(json!({
        "exists": true,
        "corrupt": false,
        "document": doc
    }))
}

fn handle_save(payload: Value) -> Result<Value, CoreError> {
    let file_path = payload
        .get("filePath")
        .and_then(Value::as_str)
        .ok_or_else(|| CoreError::new("invalidPayload", "podcast_store.save: missing filePath"))?;

    let mut doc = if let Some(d) = payload.get("document") {
        if d.is_array() {
            json!({ "schemaVersion": CURRENT_SCHEMA_VERSION, "shows": d })
        } else if d.is_object() {
            d.clone()
        } else {
            return Err(CoreError::new(
                "invalidPayload",
                "podcast_store.save: document must be an object or array",
            ));
        }
    } else if let Some(shows) = payload.get("shows").and_then(Value::as_array) {
        json!({ "schemaVersion": CURRENT_SCHEMA_VERSION, "shows": shows })
    } else {
        return Err(CoreError::new(
            "invalidPayload",
            "podcast_store.save: missing document or shows",
        ));
    };

    if let Some(obj) = doc.as_object_mut() {
        if !obj.contains_key("schemaVersion") {
            if let Some(legacy_ver) = obj.remove("SchemaVersion") {
                obj.insert("schemaVersion".into(), legacy_ver);
            }
        }
        if !obj.contains_key("shows") {
            if let Some(legacy_shows) = obj.remove("Shows") {
                obj.insert("shows".into(), legacy_shows);
            }
        }
        obj.insert("schemaVersion".into(), json!(CURRENT_SCHEMA_VERSION));
        obj.entry("shows".to_string()).or_insert_with(|| json!([]));
    }
    let show_count = doc["shows"].as_array().map(Vec::len).unwrap_or(0);
    let bytes = serde_json::to_vec_pretty(&doc).map_err(|e| {
        CoreError::new(
            "serializeError",
            format!("podcast save serialize failed: {e}"),
        )
    })?;
    write_bytes_atomic(Path::new(file_path), &bytes)?;

    Ok(json!({
        "saved": true,
        "filePath": file_path,
        "showCount": show_count
    }))
}

fn episode_identity(ep: &Value) -> Option<String> {
    for key in ["guid", "id", "audioURL", "audioUrl"] {
        if let Some(val) = ep
            .get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return Some(format!("{key}:{val}"));
        }
    }
    None
}

fn handle_merge_episodes(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        #[serde(default)]
        existing: Vec<Value>,
        #[serde(default)]
        incoming: Vec<Value>,
        #[serde(default = "default_true")]
        keep_orphaned: bool,
    }
    fn default_true() -> bool {
        true
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("podcast_store.merge_episodes: {e}"),
        )
    })?;

    let mut existing_by_key: HashMap<String, Value> = HashMap::new();
    for ep in req.existing {
        if let Some(key) = episode_identity(&ep) {
            existing_by_key.insert(key, ep);
        }
    }

    let mut merged = Vec::new();
    let mut added_count = 0usize;
    let mut updated_count = 0usize;
    let mut matched_keys = std::collections::HashSet::new();

    for inc in req.incoming {
        let Some(key) = episode_identity(&inc) else {
            continue;
        };
        if !matched_keys.insert(key.clone()) {
            continue;
        }
        if let Some(prev) = existing_by_key.get(&key) {
            let mut next_map: Map<String, Value> = inc.as_object().cloned().unwrap_or_default();
            if let Some(prev_obj) = prev.as_object() {
                for field in CLIENT_OWNED_FIELDS {
                    if let Some(prev_val) = prev_obj.get(*field) {
                        next_map.insert((*field).to_string(), prev_val.clone());
                    }
                }
            }
            merged.push(Value::Object(next_map));
            updated_count += 1;
        } else {
            merged.push(inc);
            added_count += 1;
        }
    }

    let mut preserved_count = 0usize;
    if req.keep_orphaned {
        for (key, prev) in existing_by_key {
            if !matched_keys.contains(&key) {
                merged.push(prev);
                preserved_count += 1;
            }
        }
    }

    merged.sort_by(|a, b| {
        let ea = a.get("pubDateEpoch").and_then(Value::as_i64).unwrap_or(0);
        let eb = b.get("pubDateEpoch").and_then(Value::as_i64).unwrap_or(0);
        eb.cmp(&ea).then_with(|| {
            let ia = a.get("id").and_then(Value::as_str).unwrap_or("");
            let ib = b.get("id").and_then(Value::as_str).unwrap_or("");
            ia.cmp(ib)
        })
    });

    Ok(json!({
        "episodes": merged,
        "addedCount": added_count,
        "updatedCount": updated_count,
        "preservedCount": preserved_count
    }))
}

fn handle_update_progress(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        episode: Value,
        position_seconds: f64,
        #[serde(default)]
        duration_seconds: Option<f64>,
        #[serde(default = "default_ratio")]
        played_threshold_ratio: f64,
        #[serde(default = "default_tail")]
        played_tail_seconds: f64,
        #[serde(default)]
        mark_played: Option<bool>,
        #[serde(default)]
        reset_position: bool,
    }
    fn default_ratio() -> f64 {
        0.9
    }
    fn default_tail() -> f64 {
        15.0
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("podcast_store.update_progress: {e}"),
        )
    })?;

    let mut ep = req
        .episode
        .as_object()
        .cloned()
        .ok_or_else(|| CoreError::new("invalidPayload", "episode must be a JSON object"))?;

    let prev_played = ep.get("isPlayed").and_then(Value::as_bool).unwrap_or(false);
    let existing_dur = ep
        .get("duration")
        .and_then(Value::as_f64)
        .filter(|d| d.is_finite() && *d > 0.0);
    let resolved_dur = req
        .duration_seconds
        .filter(|d| d.is_finite() && *d > 0.0)
        .or(existing_dur);

    let mut pos = if req.position_seconds.is_finite() {
        req.position_seconds.max(0.0)
    } else {
        0.0
    };
    if let Some(dur) = resolved_dur {
        pos = pos.min(dur);
    }

    let ratio = req.played_threshold_ratio.clamp(0.1, 1.0);
    let tail = req.played_tail_seconds.max(0.0);
    let is_played = match req.mark_played {
        Some(true) => true,
        Some(false) => {
            if req.reset_position {
                pos = 0.0;
            }
            false
        }
        None => {
            let threshold_hit = resolved_dur
                .map(|dur| pos >= dur * ratio || (dur - pos) <= tail)
                .unwrap_or(false);
            prev_played || threshold_hit
        }
    };

    ep.insert("playbackPosition".into(), json!(pos));
    ep.insert("isPlayed".into(), json!(is_played));
    if let Some(dur) = resolved_dur {
        ep.insert("duration".into(), json!(dur));
    }

    Ok(json!({
        "episode": Value::Object(ep),
        "isPlayed": is_played,
        "positionSeconds": pos,
        "durationSeconds": resolved_dur,
        "completedNow": !prev_played && is_played
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::unique_id_hex;

    #[test]
    fn saves_loads_and_merges_episodes_preserving_client_state() {
        let dir = std::env::temp_dir().join(format!("scena-podstore-{}", unique_id_hex()));
        let file = dir.join("subscriptions.json");
        handle_save(json!({
            "filePath": file,
            "shows": [{ "id": "pod-1", "title": "Tech", "episodes": [] }]
        }))
        .unwrap();
        let loaded = handle_load(json!({ "filePath": file })).unwrap();
        assert_eq!(loaded["exists"], true);
        assert_eq!(loaded["document"]["shows"][0]["id"], "pod-1");

        let merged = handle_merge_episodes(json!({
            "existing": [
                { "id": "e1", "guid": "g1", "title": "Old", "isPlayed": true, "playbackPosition": 120.0, "localFilePath": "/dl/e1.mp3", "pubDateEpoch": 100 },
                { "id": "e0", "guid": "g0", "title": "Archive", "pubDateEpoch": 50 }
            ],
            "incoming": [
                { "id": "e1", "guid": "g1", "title": "New Title", "pubDateEpoch": 100 },
                { "id": "e2", "guid": "g2", "title": "Fresh", "pubDateEpoch": 200 }
            ]
        }))
        .unwrap();
        assert_eq!(merged["addedCount"], 1);
        assert_eq!(merged["updatedCount"], 1);
        assert_eq!(merged["preservedCount"], 1);
        let eps = merged["episodes"].as_array().unwrap();
        assert_eq!(eps[0]["id"], "e2");
        assert_eq!(eps[1]["title"], "New Title");
        assert_eq!(eps[1]["isPlayed"], true);
        assert_eq!(eps[1]["localFilePath"], "/dl/e1.mp3");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn updates_progress_and_triggers_played_threshold() {
        let ep =
            json!({ "id": "e1", "duration": 100.0, "isPlayed": false, "playbackPosition": 10.0 });
        let r1 = handle_update_progress(json!({ "episode": ep, "positionSeconds": 92.0 })).unwrap();
        assert_eq!(r1["isPlayed"], true);
        assert_eq!(r1["completedNow"], true);

        let r2 = handle_update_progress(json!({
            "episode": r1["episode"],
            "positionSeconds": 50.0,
            "markPlayed": false,
            "resetPosition": true
        }))
        .unwrap();
        assert_eq!(r2["isPlayed"], false);
        assert_eq!(r2["positionSeconds"], 0.0);
    }

    #[test]
    fn normalizes_legacy_windows_pascal_case_keys_on_load_and_save() {
        let dir = std::env::temp_dir().join(format!("scena-podstore-legacy-{}", unique_id_hex()));
        fs::create_dir_all(&dir).unwrap();
        let file = dir.join("subscriptions.json");
        fs::write(
            &file,
            r#"{"SchemaVersion":1,"Shows":[{"id":"p1","title":"Legacy"}]}"#,
        )
        .unwrap();

        let loaded = handle_load(json!({ "filePath": file })).unwrap();
        assert_eq!(loaded["exists"], true);
        assert_eq!(loaded["corrupt"], false);
        assert_eq!(loaded["document"]["schemaVersion"], 1);
        assert_eq!(loaded["document"]["shows"][0]["id"], "p1");

        handle_save(json!({
            "filePath": file,
            "document": { "SchemaVersion": 1, "Shows": [{ "id": "p2", "title": "Saved Legacy" }] }
        }))
        .unwrap();
        let reloaded = handle_load(json!({ "filePath": file })).unwrap();
        assert_eq!(reloaded["document"]["shows"][0]["id"], "p2");
        let _ = fs::remove_dir_all(&dir);
    }
}
