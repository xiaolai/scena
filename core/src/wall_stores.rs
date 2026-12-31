use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::{current_utc_iso8601, unique_id_hex, CoreError};

fn preserve_corrupt_file(file_path: &Path) -> Option<PathBuf> {
    if !file_path.exists() {
        return None;
    }
    let stamp = current_utc_iso8601().replace(':', "-");
    let parent = file_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let stem = file_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("wall-store");
    let ext = file_path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("json");
    let mut candidate = parent.join(format!("{stem}.corrupt.{stamp}.{ext}"));
    let mut counter = 2u32;
    while candidate.exists() {
        candidate = parent.join(format!("{stem}.corrupt.{stamp}-{counter}.{ext}"));
        counter += 1;
    }
    fs::copy(file_path, &candidate).ok().map(|_| candidate)
}

fn write_json_atomic(file_path: &str, bytes: &[u8]) -> Result<(), CoreError> {
    let target = Path::new(file_path);
    let parent = target
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)
        .map_err(|e| CoreError::new("ioError", format!("Failed creating parent dir: {e}")))?;

    let tmp_path = parent.join(format!(
        ".{}.{}.tmp",
        target
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("wall-store"),
        unique_id_hex()
    ));
    let res: std::io::Result<()> = (|| {
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut f = opts.open(&tmp_path)?;
        f.write_all(bytes)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            f.set_permissions(fs::Permissions::from_mode(0o600))?;
        }
        f.sync_all()?;
        drop(f);
        fs::rename(&tmp_path, target)?;
        Ok(())
    })();
    if let Err(err) = res {
        let _ = fs::remove_file(&tmp_path);
        return Err(CoreError::new(
            "ioError",
            format!("Atomic save failed: {err}"),
        ));
    }
    Ok(())
}

// --- Taste Profile (macOS: version/tagScores/channelScores, Windows: PascalCase, Linux: schemaVersion/tagWeights/channelBoosts) ---

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TasteProfileDoc {
    #[serde(default = "default_one", alias = "schemaVersion", alias = "Version")]
    pub version: i32,
    #[serde(default, alias = "TagScores", alias = "tagWeights")]
    pub tag_scores: BTreeMap<String, f64>,
    #[serde(default, alias = "ChannelScores", alias = "channelBoosts")]
    pub channel_scores: BTreeMap<String, f64>,
    #[serde(default, alias = "KeepCount")]
    pub keep_count: i64,
    #[serde(default, alias = "SkipCount")]
    pub skip_count: i64,
    #[serde(default, skip_serializing_if = "Option::is_none", alias = "UpdatedAt")]
    pub updated_at: Option<String>,
}

fn default_one() -> i32 {
    1
}

fn normalize_taste_key(raw: &str) -> Option<String> {
    let trimmed = raw.trim().to_ascii_lowercase();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed)
    }
}

fn encode_taste_dialect(doc: &TasteProfileDoc, dialect: &str) -> Result<Vec<u8>, CoreError> {
    let ver = if doc.version <= 0 { 1 } else { doc.version };
    let val = match dialect {
        "windows" => json!({
            "Version": ver,
            "TagScores": doc.tag_scores,
            "ChannelScores": doc.channel_scores
        }),
        "linux" => {
            let mut obj = Map::new();
            obj.insert("schemaVersion".to_string(), json!(ver));
            obj.insert("tagWeights".to_string(), json!(doc.tag_scores));
            obj.insert("channelBoosts".to_string(), json!(doc.channel_scores));
            obj.insert("keepCount".to_string(), json!(doc.keep_count));
            obj.insert("skipCount".to_string(), json!(doc.skip_count));
            if let Some(updated) = &doc.updated_at {
                if !updated.is_empty() {
                    obj.insert("updatedAt".to_string(), json!(updated));
                }
            }
            Value::Object(obj)
        }
        _ => json!({
            "version": ver,
            "tagScores": doc.tag_scores,
            "channelScores": doc.channel_scores
        }),
    };
    serde_json::to_vec_pretty(&val)
        .map_err(|e| CoreError::new("serializeError", format!("taste serialize failed: {e}")))
}

fn detect_taste_dialect(raw: &Value) -> &'static str {
    if let Some(obj) = raw.as_object() {
        if obj.contains_key("tagWeights")
            || obj.contains_key("channelBoosts")
            || obj.contains_key("schemaVersion")
        {
            return "linux";
        }
        if obj.contains_key("TagScores")
            || obj.contains_key("ChannelScores")
            || obj.contains_key("Version")
        {
            return "windows";
        }
    }
    "macos"
}

pub fn handle_taste_load(payload: Value) -> Result<Value, CoreError> {
    let file_path = payload
        .get("filePath")
        .and_then(Value::as_str)
        .ok_or_else(|| CoreError::new("invalidPayload", "wall.taste_load: missing filePath"))?;
    let path = Path::new(file_path);
    let raw_bytes = match fs::read(path) {
        Ok(b) => b,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok(json!({
                "exists": false,
                "corrupt": false,
                "dialect": "macos",
                "document": TasteProfileDoc { version: 1, ..Default::default() }
            }));
        }
        Err(err) => {
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "error": format!("Failed reading taste profile: {err}"),
                "document": TasteProfileDoc { version: 1, ..Default::default() }
            }));
        }
    };
    let parsed_val: Value = match serde_json::from_slice(&raw_bytes) {
        Ok(v) => v,
        Err(err) => {
            let backup = preserve_corrupt_file(path);
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "backupPath": backup.map(|p| p.to_string_lossy().into_owned()),
                "error": format!("Invalid taste profile JSON: {err}"),
                "document": TasteProfileDoc { version: 1, ..Default::default() }
            }));
        }
    };
    let dialect = detect_taste_dialect(&parsed_val);
    let mut doc: TasteProfileDoc = match serde_json::from_value(parsed_val) {
        Ok(d) => d,
        Err(err) => {
            let backup = preserve_corrupt_file(path);
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "backupPath": backup.map(|p| p.to_string_lossy().into_owned()),
                "error": format!("Invalid taste profile structure: {err}"),
                "document": TasteProfileDoc { version: 1, ..Default::default() }
            }));
        }
    };
    if doc.version <= 0 {
        doc.version = 1;
    }
    Ok(json!({
        "exists": true,
        "corrupt": false,
        "dialect": dialect,
        "document": doc
    }))
}

pub fn handle_taste_record_signal(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        #[serde(default)]
        document: TasteProfileDoc,
        #[serde(default)]
        tags: Vec<String>,
        channel: Option<String>,
        #[serde(default)]
        delta: f64,
        is_keep: Option<bool>,
        clamp_min: Option<f64>,
        clamp_max: Option<f64>,
        #[serde(default)]
        score_only: bool,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("wall.taste_record_signal: {e}")))?;
    let mut doc = req.document;
    if doc.version <= 0 {
        doc.version = 1;
    }
    let clamp_val = |v: f64| -> f64 {
        let lo = req.clamp_min.unwrap_or(f64::NEG_INFINITY);
        let hi = req.clamp_max.unwrap_or(f64::INFINITY);
        v.clamp(lo, hi)
    };
    let mut seen = BTreeSet::new();
    let norm_tags: Vec<String> = req
        .tags
        .iter()
        .filter_map(|t| normalize_taste_key(t))
        .filter(|t| seen.insert(t.clone()))
        .collect();
    let norm_channel = req.channel.as_deref().and_then(normalize_taste_key);

    if !req.score_only && req.delta.is_finite() {
        if let Some(ch) = &norm_channel {
            let entry = doc.channel_scores.entry(ch.clone()).or_insert(0.0);
            *entry = clamp_val(*entry + req.delta);
        }
        for tag in &norm_tags {
            let entry = doc.tag_scores.entry(tag.clone()).or_insert(0.0);
            *entry = clamp_val(*entry + req.delta);
        }
        if let Some(is_keep) = req.is_keep {
            if is_keep {
                doc.keep_count += 1;
            } else {
                doc.skip_count += 1;
            }
        }
        doc.updated_at = Some(current_utc_iso8601());
    }

    let mut score = 0.0;
    if let Some(ch) = &norm_channel {
        score += doc.channel_scores.get(ch).copied().unwrap_or(0.0);
    }
    for tag in &norm_tags {
        score += doc.tag_scores.get(tag).copied().unwrap_or(0.0);
    }
    Ok(json!({ "document": doc, "score": score }))
}

pub fn handle_taste_save(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        file_path: String,
        document: TasteProfileDoc,
        dialect: Option<String>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("wall.taste_save: {e}")))?;
    let dialect = req
        .dialect
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_else(|| "macos".to_string());
    let bytes = encode_taste_dialect(&req.document, &dialect)?;
    write_json_atomic(&req.file_path, &bytes)?;
    Ok(json!({ "saved": true, "filePath": req.file_path, "dialect": dialect }))
}

// --- Feeds (macOS: tubewall-feeds.json, Linux: wall-feeds.json, Windows: VideoWallFeedEntry) ---

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WallFeedEntry {
    #[serde(default, alias = "Id")]
    pub id: String,
    #[serde(default, alias = "Name")]
    pub name: String,
    #[serde(
        default,
        rename = "queryOrURL",
        alias = "QueryOrUrl",
        alias = "queryOrUrl"
    )]
    pub query_or_url: String,
    #[serde(default, alias = "Tags")]
    pub tags: Vec<String>,
    #[serde(default = "default_daily_count", alias = "DailyCount")]
    pub daily_count: i32,
    #[serde(default = "default_max_height", alias = "MaxHeight")]
    pub max_height: i32,
    #[serde(
        default = "default_delivery_mode",
        alias = "DeliveryMode",
        alias = "mode"
    )]
    pub delivery_mode: String,
    #[serde(default = "default_keep_days", alias = "KeepDays")]
    pub keep_days: i32,
    #[serde(default = "default_true", alias = "Enabled")]
    pub enabled: bool,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        alias = "ScheduleTime"
    )]
    pub schedule_time: Option<String>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        alias = "LastFetchedAt"
    )]
    pub last_fetched_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none", alias = "LastStatus")]
    pub last_status: Option<String>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        alias = "DownloadedCount"
    )]
    pub downloaded_count: Option<i64>,
}

fn default_daily_count() -> i32 {
    9
}
fn default_max_height() -> i32 {
    1080
}
fn default_delivery_mode() -> String {
    "offlineNightly".to_string()
}
fn default_keep_days() -> i32 {
    7
}
fn default_true() -> bool {
    true
}
fn default_schedule_hour() -> i32 {
    3
}
fn default_trim_window() -> i32 {
    30
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WallFeedsDoc {
    #[serde(default = "default_one", alias = "schemaVersion", alias = "Version")]
    pub version: i32,
    #[serde(default, alias = "Feeds")]
    pub feeds: Vec<WallFeedEntry>,
    #[serde(default = "default_schedule_hour", alias = "ScheduleHour")]
    pub schedule_hour: i32,
    #[serde(default, alias = "ScheduleMinute")]
    pub schedule_minute: i32,
    #[serde(default, alias = "ScheduleEnabled")]
    pub schedule_enabled: bool,
    #[serde(default = "default_true", alias = "BoostSimilarToFavorites")]
    pub boost_similar_to_favorites: bool,
    #[serde(default = "default_trim_window", alias = "TrimWindowSeconds")]
    pub trim_window_seconds: i32,
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}

fn detect_feeds_dialect(raw: &Value) -> &'static str {
    if let Some(obj) = raw.as_object() {
        if obj.contains_key("Feeds") || obj.contains_key("Version") {
            return "windows";
        }
        if obj.contains_key("schemaVersion") {
            return "linux";
        }
    }
    "macos"
}

fn encode_feeds_dialect(doc: &WallFeedsDoc, dialect: &str) -> Result<Vec<u8>, CoreError> {
    let ver = if doc.version <= 0 { 1 } else { doc.version };
    let val = match dialect {
        "linux" => {
            let feeds: Vec<Value> = doc
                .feeds
                .iter()
                .map(|f| {
                    let mut m = Map::new();
                    m.insert("id".to_string(), json!(f.id));
                    m.insert("name".to_string(), json!(f.name));
                    m.insert("queryOrURL".to_string(), json!(f.query_or_url));
                    m.insert(
                        "mode".to_string(),
                        json!(if f.delivery_mode == "offlineNightly" {
                            "offlineNightly"
                        } else {
                            "streamLive"
                        }),
                    );
                    if let Some(st) = &f.schedule_time {
                        if !st.is_empty() {
                            m.insert("scheduleTime".to_string(), json!(st));
                        }
                    }
                    m.insert("enabled".to_string(), json!(f.enabled));
                    if let Some(lf) = &f.last_fetched_at {
                        if !lf.is_empty() {
                            m.insert("lastFetchedAt".to_string(), json!(lf));
                        }
                    }
                    if let Some(ls) = &f.last_status {
                        if !ls.is_empty() {
                            m.insert("lastStatus".to_string(), json!(ls));
                        }
                    }
                    if let Some(dc) = f.downloaded_count {
                        m.insert("downloadedCount".to_string(), json!(dc));
                    }
                    Value::Object(m)
                })
                .collect();
            json!({ "schemaVersion": ver, "feeds": feeds })
        }
        "windows" => {
            let feeds: Vec<Value> = doc
                .feeds
                .iter()
                .map(|f| {
                    let mut m = Map::new();
                    m.insert("Id".to_string(), json!(f.id));
                    m.insert("Name".to_string(), json!(f.name));
                    m.insert("QueryOrUrl".to_string(), json!(f.query_or_url));
                    m.insert("Tags".to_string(), json!(f.tags));
                    m.insert(
                        "DailyCount".to_string(),
                        json!(if f.daily_count >= 16 { 16 } else { 9 }),
                    );
                    m.insert(
                        "MaxHeight".to_string(),
                        json!(if f.max_height <= 720 { 720 } else { 1080 }),
                    );
                    m.insert("DeliveryMode".to_string(), json!(f.delivery_mode));
                    m.insert("KeepDays".to_string(), json!(f.keep_days.max(1)));
                    m.insert("Enabled".to_string(), json!(f.enabled));
                    m.insert("LastFetchedAt".to_string(), json!(f.last_fetched_at));
                    if let Some(ls) = &f.last_status {
                        if !ls.is_empty() {
                            m.insert("LastStatus".to_string(), json!(ls));
                        }
                    }
                    if let Some(dc) = f.downloaded_count {
                        m.insert("DownloadedCount".to_string(), json!(dc));
                    }
                    Value::Object(m)
                })
                .collect();
            let mut root = Map::new();
            root.insert("SchemaVersion".to_string(), json!(ver));
            root.insert("Feeds".to_string(), Value::Array(feeds));
            for (k, v) in &doc.extra {
                root.entry(k.clone()).or_insert_with(|| v.clone());
            }
            Value::Object(root)
        }
        _ => {
            let feeds: Vec<Value> = doc
                .feeds
                .iter()
                .map(|f| {
                    let mut m = Map::new();
                    m.insert("id".to_string(), json!(f.id));
                    m.insert("name".to_string(), json!(f.name));
                    m.insert("queryOrURL".to_string(), json!(f.query_or_url));
                    m.insert("tags".to_string(), json!(f.tags));
                    m.insert(
                        "dailyCount".to_string(),
                        json!(if f.daily_count >= 16 { 16 } else { 9 }),
                    );
                    m.insert(
                        "maxHeight".to_string(),
                        json!(if f.max_height <= 720 { 720 } else { 1080 }),
                    );
                    m.insert("deliveryMode".to_string(), json!(f.delivery_mode));
                    m.insert("keepDays".to_string(), json!(f.keep_days.max(1)));
                    m.insert("enabled".to_string(), json!(f.enabled));
                    if let Some(lf) = &f.last_fetched_at {
                        if !lf.is_empty() {
                            m.insert("lastFetchedAt".to_string(), json!(lf));
                        }
                    }
                    if let Some(ls) = &f.last_status {
                        if !ls.is_empty() {
                            m.insert("lastStatus".to_string(), json!(ls));
                        }
                    }
                    if let Some(dc) = f.downloaded_count {
                        m.insert("downloadedCount".to_string(), json!(dc));
                    }
                    Value::Object(m)
                })
                .collect();
            let mut root = Map::new();
            root.insert("version".to_string(), json!(ver));
            root.insert("feeds".to_string(), Value::Array(feeds));
            root.insert(
                "scheduleHour".to_string(),
                json!(doc.schedule_hour.clamp(0, 23)),
            );
            root.insert(
                "scheduleMinute".to_string(),
                json!(doc.schedule_minute.clamp(0, 59)),
            );
            root.insert("scheduleEnabled".to_string(), json!(doc.schedule_enabled));
            root.insert(
                "boostSimilarToFavorites".to_string(),
                json!(doc.boost_similar_to_favorites),
            );
            root.insert(
                "trimWindowSeconds".to_string(),
                json!(if doc.trim_window_seconds >= 60 {
                    60
                } else {
                    30
                }),
            );
            for (k, v) in &doc.extra {
                root.entry(k.clone()).or_insert_with(|| v.clone());
            }
            Value::Object(root)
        }
    };
    serde_json::to_vec_pretty(&val)
        .map_err(|e| CoreError::new("serializeError", format!("feeds serialize failed: {e}")))
}

pub fn handle_feeds_load(payload: Value) -> Result<Value, CoreError> {
    let file_path = payload
        .get("filePath")
        .and_then(Value::as_str)
        .ok_or_else(|| CoreError::new("invalidPayload", "wall.feeds_load: missing filePath"))?;
    let path = Path::new(file_path);
    let raw_bytes = match fs::read(path) {
        Ok(b) => b,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok(json!({
                "exists": false,
                "corrupt": false,
                "dialect": "macos",
                "document": WallFeedsDoc {
                    version: 1,
                    schedule_hour: 3,
                    boost_similar_to_favorites: true,
                    trim_window_seconds: 30,
                    ..Default::default()
                }
            }));
        }
        Err(err) => {
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "error": format!("Failed reading wall feeds: {err}"),
                "document": WallFeedsDoc { version: 1, ..Default::default() }
            }));
        }
    };
    let parsed_val: Value = match serde_json::from_slice(&raw_bytes) {
        Ok(v) => v,
        Err(err) => {
            let backup = preserve_corrupt_file(path);
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "backupPath": backup.map(|p| p.to_string_lossy().into_owned()),
                "error": format!("Invalid wall feeds JSON: {err}"),
                "document": WallFeedsDoc { version: 1, ..Default::default() }
            }));
        }
    };
    let dialect = detect_feeds_dialect(&parsed_val);
    let mut doc: WallFeedsDoc = match serde_json::from_value(parsed_val) {
        Ok(d) => d,
        Err(err) => {
            let backup = preserve_corrupt_file(path);
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "backupPath": backup.map(|p| p.to_string_lossy().into_owned()),
                "error": format!("Invalid wall feeds structure: {err}"),
                "document": WallFeedsDoc { version: 1, ..Default::default() }
            }));
        }
    };
    if doc.version <= 0 {
        doc.version = 1;
    }
    Ok(json!({
        "exists": true,
        "corrupt": false,
        "dialect": dialect,
        "document": doc
    }))
}

pub fn handle_feeds_save(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        file_path: String,
        document: WallFeedsDoc,
        dialect: Option<String>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("wall.feeds_save: {e}")))?;
    let dialect = req
        .dialect
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_else(|| "macos".to_string());
    let bytes = encode_feeds_dialect(&req.document, &dialect)?;
    write_json_atomic(&req.file_path, &bytes)?;
    Ok(json!({ "saved": true, "filePath": req.file_path, "dialect": dialect }))
}

// --- Favorites (macOS: favorites-meta.json, Linux: wall-favorites.json) ---

fn detect_favorites_dialect(val: &Value) -> &'static str {
    if let Some(obj) = val.as_object() {
        if obj.contains_key("favorites")
            || obj.contains_key("superFavorites")
            || obj.contains_key("schemaVersion")
        {
            return "linux";
        }
    }
    "macos"
}

pub fn handle_favorites_load(payload: Value) -> Result<Value, CoreError> {
    let file_path = payload
        .get("filePath")
        .and_then(Value::as_str)
        .ok_or_else(|| CoreError::new("invalidPayload", "wall.favorites_load: missing filePath"))?;
    let default_dialect = payload
        .get("dialect")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_else(|| "macos".to_string());
    let path = Path::new(file_path);
    let raw_bytes = match fs::read(path) {
        Ok(b) => b,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            let empty = if default_dialect == "linux" {
                json!({ "schemaVersion": 1, "favorites": [], "superFavorites": [] })
            } else {
                json!({ "version": 1, "records": {} })
            };
            return Ok(json!({
                "exists": false,
                "corrupt": false,
                "dialect": default_dialect,
                "document": empty
            }));
        }
        Err(err) => {
            let empty = if default_dialect == "linux" {
                json!({ "schemaVersion": 1, "favorites": [], "superFavorites": [] })
            } else {
                json!({ "version": 1, "records": {} })
            };
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "dialect": default_dialect,
                "error": format!("Failed reading favorites: {err}"),
                "document": empty
            }));
        }
    };
    let mut parsed: Value = match serde_json::from_slice::<Value>(&raw_bytes) {
        Ok(v) if v.is_object() => v,
        Ok(_) => {
            let backup = preserve_corrupt_file(path);
            let empty = if default_dialect == "linux" {
                json!({ "schemaVersion": 1, "favorites": [], "superFavorites": [] })
            } else {
                json!({ "version": 1, "records": {} })
            };
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "dialect": default_dialect,
                "backupPath": backup.map(|p| p.to_string_lossy().into_owned()),
                "error": "Favorites document must be a JSON object",
                "document": empty
            }));
        }
        Err(err) => {
            let backup = preserve_corrupt_file(path);
            let empty = if default_dialect == "linux" {
                json!({ "schemaVersion": 1, "favorites": [], "superFavorites": [] })
            } else {
                json!({ "version": 1, "records": {} })
            };
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "dialect": default_dialect,
                "backupPath": backup.map(|p| p.to_string_lossy().into_owned()),
                "error": format!("Invalid favorites JSON: {err}"),
                "document": empty
            }));
        }
    };
    let dialect = detect_favorites_dialect(&parsed);
    if let Some(obj) = parsed.as_object_mut() {
        if dialect == "linux" {
            let ver = obj
                .get("schemaVersion")
                .and_then(Value::as_i64)
                .unwrap_or(1)
                .max(1);
            obj.insert("schemaVersion".to_string(), json!(ver));
            obj.entry("favorites".to_string())
                .or_insert_with(|| json!([]));
            obj.entry("superFavorites".to_string())
                .or_insert_with(|| json!([]));
        } else {
            let ver = obj
                .get("version")
                .and_then(Value::as_i64)
                .unwrap_or(1)
                .max(1);
            obj.insert("version".to_string(), json!(ver));
            obj.entry("records".to_string())
                .or_insert_with(|| json!({}));
        }
    }
    Ok(json!({
        "exists": true,
        "corrupt": false,
        "dialect": dialect,
        "document": parsed
    }))
}

pub fn handle_favorites_save(payload: Value) -> Result<Value, CoreError> {
    let file_path = payload
        .get("filePath")
        .and_then(Value::as_str)
        .ok_or_else(|| CoreError::new("invalidPayload", "wall.favorites_save: missing filePath"))?;
    let mut doc = payload
        .get("document")
        .cloned()
        .ok_or_else(|| CoreError::new("invalidPayload", "wall.favorites_save: missing document"))?;
    if !doc.is_object() {
        return Err(CoreError::new(
            "invalidPayload",
            "wall.favorites_save: document must be an object",
        ));
    }
    let dialect = payload
        .get("dialect")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_else(|| detect_favorites_dialect(&doc).to_string());
    if let Some(obj) = doc.as_object_mut() {
        if dialect == "linux" {
            let ver = obj
                .get("schemaVersion")
                .or_else(|| obj.get("version"))
                .and_then(Value::as_i64)
                .unwrap_or(1)
                .max(1);
            obj.remove("version");
            obj.insert("schemaVersion".to_string(), json!(ver));
            obj.entry("favorites".to_string())
                .or_insert_with(|| json!([]));
            obj.entry("superFavorites".to_string())
                .or_insert_with(|| json!([]));
        } else {
            let ver = obj
                .get("version")
                .or_else(|| obj.get("schemaVersion"))
                .and_then(Value::as_i64)
                .unwrap_or(1)
                .max(1);
            obj.remove("schemaVersion");
            obj.insert("version".to_string(), json!(ver));
            obj.entry("records".to_string())
                .or_insert_with(|| json!({}));
        }
    }
    let bytes = serde_json::to_vec_pretty(&doc).map_err(|e| {
        CoreError::new("serializeError", format!("favorites serialize failed: {e}"))
    })?;
    write_json_atomic(file_path, &bytes)?;
    Ok(json!({ "saved": true, "filePath": file_path, "dialect": dialect }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(label: &str) -> PathBuf {
        let p = std::env::temp_dir().join(format!("scena-wall-{label}-{}", unique_id_hex()));
        fs::create_dir_all(&p).unwrap();
        p
    }

    #[test]
    fn taste_profile_round_trips_all_three_dialects_losslessly() {
        let dir = temp_dir("taste");
        let mac_path = dir.join("mac.json");
        let win_path = dir.join("win.json");
        let lin_path = dir.join("lin.json");

        let rec = handle_taste_record_signal(json!({
            "document": { "version": 1, "tagScores": {}, "channelScores": {} },
            "tags": ["Sci-Fi", "sci-fi", " Space "],
            "channel": "NASA",
            "delta": 2.0,
            "isKeep": true,
            "clampMin": -10.0,
            "clampMax": 10.0
        }))
        .unwrap();
        assert_eq!(rec["score"], 6.0);
        assert_eq!(rec["document"]["keepCount"], 1);

        handle_taste_save(
            json!({ "filePath": mac_path, "document": rec["document"], "dialect": "macos" }),
        )
        .unwrap();
        handle_taste_save(
            json!({ "filePath": win_path, "document": rec["document"], "dialect": "windows" }),
        )
        .unwrap();
        handle_taste_save(
            json!({ "filePath": lin_path, "document": rec["document"], "dialect": "linux" }),
        )
        .unwrap();

        let mac_raw: Value = serde_json::from_slice(&fs::read(&mac_path).unwrap()).unwrap();
        assert!(mac_raw.get("tagScores").is_some() && mac_raw.get("version").is_some());
        let win_raw: Value = serde_json::from_slice(&fs::read(&win_path).unwrap()).unwrap();
        assert!(win_raw.get("TagScores").is_some() && win_raw.get("Version").is_some());
        let lin_raw: Value = serde_json::from_slice(&fs::read(&lin_path).unwrap()).unwrap();
        assert!(lin_raw.get("tagWeights").is_some() && lin_raw.get("schemaVersion").is_some());

        for (p, expected_dialect) in [
            (&mac_path, "macos"),
            (&win_path, "windows"),
            (&lin_path, "linux"),
        ] {
            let loaded = handle_taste_load(json!({ "filePath": p })).unwrap();
            assert_eq!(loaded["dialect"], expected_dialect);
            assert_eq!(loaded["document"]["tagScores"]["sci-fi"], 2.0);
            assert_eq!(loaded["document"]["channelScores"]["nasa"], 2.0);
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn feeds_and_favorites_preserve_macos_windows_and_linux_dialects() {
        let dir = temp_dir("feeds-favs");
        let mac_feeds = dir.join("tubewall-feeds.json");
        let lin_feeds = dir.join("wall-feeds.json");
        let mac_favs = dir.join("favorites-meta.json");
        let lin_favs = dir.join("wall-favorites.json");

        let feed_doc = json!({
            "version": 1,
            "scheduleHour": 4,
            "trimWindowSeconds": 60,
            "feeds": [{
                "id": "f1",
                "name": "Nature",
                "queryOrURL": "nature 4k",
                "tags": ["nature"],
                "dailyCount": 16,
                "maxHeight": 1080,
                "deliveryMode": "offlineNightly",
                "keepDays": 14,
                "enabled": true,
                "lastFetchedAt": "2026-12-31T00:00:00Z"
            }]
        });
        handle_feeds_save(
            json!({ "filePath": mac_feeds, "document": feed_doc, "dialect": "macos" }),
        )
        .unwrap();
        handle_feeds_save(
            json!({ "filePath": lin_feeds, "document": feed_doc, "dialect": "linux" }),
        )
        .unwrap();

        let mac_l = handle_feeds_load(json!({ "filePath": mac_feeds })).unwrap();
        assert_eq!(mac_l["dialect"], "macos");
        assert_eq!(mac_l["document"]["trimWindowSeconds"], 60);

        let lin_raw: Value = serde_json::from_slice(&fs::read(&lin_feeds).unwrap()).unwrap();
        assert_eq!(lin_raw["schemaVersion"], 1);
        assert_eq!(lin_raw["feeds"][0]["mode"], "offlineNightly");
        let lin_l = handle_feeds_load(json!({ "filePath": lin_feeds })).unwrap();
        assert_eq!(lin_l["dialect"], "linux");
        assert_eq!(lin_l["document"]["feeds"][0]["queryOrURL"], "nature 4k");

        handle_favorites_save(json!({
            "filePath": mac_favs,
            "dialect": "macos",
            "document": { "version": 1, "records": { "/v.mp4": { "filename": "v.mp4", "isSuperFavorite": true } } }
        })).unwrap();
        handle_favorites_save(json!({
            "filePath": lin_favs,
            "dialect": "linux",
            "document": { "schemaVersion": 1, "favorites": ["/v.mp4"], "superFavorites": ["/v.mp4"] }
        })).unwrap();
        assert_eq!(
            handle_favorites_load(json!({ "filePath": mac_favs })).unwrap()["dialect"],
            "macos"
        );
        assert_eq!(
            handle_favorites_load(json!({ "filePath": lin_favs })).unwrap()["dialect"],
            "linux"
        );
        let _ = fs::remove_dir_all(&dir);
    }
}
