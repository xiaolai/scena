use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::fs_atomic::{file_modified_epoch, path_is_inside};
use crate::wall_stores::{handle_feeds_load, handle_feeds_save, WallFeedsDoc};
use crate::watch_history::{canonicalize_path, is_path_inside_folder};
use crate::{current_utc_epoch, current_utc_iso8601, CoreError};

pub const DEFAULT_VIDEO_EXTENSIONS: &[&str] = &[
    "mp4", "mkv", "mov", "m4v", "webm", "avi", "ts", "m2ts", "wmv", "flv", "mpg", "mpeg", "ogv",
];

static SHUFFLE_COUNTER: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScannedWallFile {
    pub path: String,
    pub file_name: String,
    pub extension: String,
    pub size_bytes: u64,
    pub modified_epoch: i64,
}

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "wall.paginate" => handle_paginate(payload),
        "wall.shuffle_tiles" => handle_shuffle_tiles(payload),
        "wall.scan_folder" => handle_scan_folder(payload),
        "wall.feed_build_args" => handle_feed_build_args(payload),
        "wall.feed_prune_old" => handle_feed_prune_old(payload),
        "wall.feed_record_run" => handle_feed_record_run(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported wall feed op: {other}"),
        )),
    }
}

fn handle_paginate(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        #[serde(default)]
        items: Vec<Value>,
        #[serde(default)]
        page: usize,
        #[serde(default = "default_page_size")]
        page_size: usize,
    }
    fn default_page_size() -> usize {
        crate::wall::DEFAULT_MAX_TILES_PER_PAGE
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("wall.paginate: {e}")))?;

    let page_size = req.page_size.max(1);
    let total_items = req.items.len();
    if total_items == 0 {
        return Ok(json!({
            "items": [],
            "page": 0,
            "pageSize": page_size,
            "totalItems": 0,
            "totalPages": 0,
            "hasPrev": false,
            "hasNext": false
        }));
    }
    let total_pages = total_items.div_ceil(page_size);
    let page = req.page.min(total_pages - 1);
    let start = page * page_size;
    let end = (start + page_size).min(total_items);
    let slice = req.items[start..end].to_vec();

    Ok(json!({
        "items": slice,
        "page": page,
        "pageSize": page_size,
        "totalItems": total_items,
        "totalPages": total_pages,
        "hasPrev": page > 0,
        "hasNext": page + 1 < total_pages
    }))
}

fn splitmix64(state: &mut u64) -> u64 {
    *state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
    let mut z = *state;
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    z ^ (z >> 31)
}

fn handle_shuffle_tiles(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        #[serde(default)]
        items: Vec<Value>,
        #[serde(default)]
        seed: Option<Value>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("wall.shuffle_tiles: {e}")))?;

    let seed: u64 = match req.seed.as_ref() {
        Some(v) if v.is_u64() => v.as_u64().unwrap_or(0),
        Some(v) if v.is_i64() => v.as_i64().unwrap_or(0) as u64,
        _ => {
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos() as u64)
                .unwrap_or(0);
            let seq = SHUFFLE_COUNTER.fetch_add(1, Ordering::Relaxed);
            nanos ^ seq.rotate_left(19)
        }
    };

    let n = req.items.len();
    let mut order: Vec<usize> = (0..n).collect();
    if n > 1 {
        let mut rng = seed;
        for i in (1..n).rev() {
            let j = (splitmix64(&mut rng) as usize) % (i + 1);
            order.swap(i, j);
        }
        if order.iter().enumerate().all(|(idx, &orig)| idx == orig) {
            order.rotate_left(1);
        }
    }
    let shuffled: Vec<Value> = order.into_iter().map(|i| req.items[i].clone()).collect();
    Ok(json!({ "items": shuffled, "seed": seed }))
}

fn is_hidden_name(path: &Path) -> bool {
    path.file_name()
        .and_then(|n| n.to_str())
        .map(|s| s.starts_with('.'))
        .unwrap_or(true)
}

#[allow(clippy::too_many_arguments)]
fn walk_wall_dir(
    dir: &Path,
    depth: usize,
    max_depth: usize,
    hidden_folders: &[String],
    ext_set: &HashSet<String>,
    visited: &mut HashSet<PathBuf>,
    out: &mut Vec<ScannedWallFile>,
    skipped_hidden: &mut usize,
    skipped_cycles: &mut usize,
) {
    if depth > max_depth {
        return;
    }
    let dir_str = dir.to_string_lossy();
    if hidden_folders
        .iter()
        .any(|f| is_path_inside_folder(&dir_str, f))
    {
        *skipped_hidden += 1;
        return;
    }
    let Ok(canon_dir) = fs::canonicalize(dir) else {
        return;
    };
    if !visited.insert(canon_dir) {
        *skipped_cycles += 1;
        return;
    }
    let Ok(read_dir) = fs::read_dir(dir) else {
        return;
    };
    let mut entries: Vec<PathBuf> = read_dir.filter_map(Result::ok).map(|e| e.path()).collect();
    entries.sort();

    for entry in entries {
        if is_hidden_name(&entry) {
            continue;
        }
        let Ok(sym_meta) = fs::symlink_metadata(&entry) else {
            continue;
        };
        let entry_str = entry.to_string_lossy();
        if hidden_folders
            .iter()
            .any(|f| is_path_inside_folder(&entry_str, f))
        {
            *skipped_hidden += 1;
            continue;
        }
        let meta = match fs::metadata(&entry) {
            Ok(m) => m,
            Err(_) => continue,
        };
        if meta.is_dir() {
            if sym_meta.file_type().is_symlink() {
                if let Ok(target) = fs::canonicalize(&entry) {
                    if visited.contains(&target) {
                        *skipped_cycles += 1;
                        continue;
                    }
                }
            }
            walk_wall_dir(
                &entry,
                depth + 1,
                max_depth,
                hidden_folders,
                ext_set,
                visited,
                out,
                skipped_hidden,
                skipped_cycles,
            );
        } else if meta.is_file() {
            let ext = entry
                .extension()
                .and_then(|s| s.to_str())
                .map(|s| s.to_ascii_lowercase())
                .unwrap_or_default();
            if ext_set.contains(&ext) {
                let file_name = entry
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("")
                    .to_string();
                let canonical = canonicalize_path(&entry_str);
                out.push(ScannedWallFile {
                    path: canonical,
                    file_name,
                    extension: ext,
                    size_bytes: meta.len(),
                    modified_epoch: file_modified_epoch(&meta),
                });
            }
        }
    }
}

fn handle_scan_folder(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        folder_path: String,
        #[serde(default)]
        hidden_folders: Vec<String>,
        #[serde(default)]
        extensions: Option<Vec<String>>,
        #[serde(default = "default_max_depth")]
        max_depth: usize,
    }
    fn default_max_depth() -> usize {
        8
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("wall.scan_folder: {e}")))?;

    let ext_set: HashSet<String> = match req.extensions {
        Some(list) if !list.is_empty() => list
            .into_iter()
            .map(|e| e.trim().trim_start_matches('.').to_ascii_lowercase())
            .filter(|e| !e.is_empty())
            .collect(),
        _ => DEFAULT_VIDEO_EXTENSIONS
            .iter()
            .map(|s| s.to_string())
            .collect(),
    };

    let root = Path::new(&req.folder_path);
    let mut files = Vec::new();
    let mut visited = HashSet::new();
    let mut skipped_hidden = 0usize;
    let mut skipped_cycles = 0usize;
    if root.is_dir() {
        walk_wall_dir(
            root,
            0,
            req.max_depth.min(32),
            &req.hidden_folders,
            &ext_set,
            &mut visited,
            &mut files,
            &mut skipped_hidden,
            &mut skipped_cycles,
        );
    }
    files.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(json!({
        "folderPath": canonicalize_path(&req.folder_path),
        "files": files,
        "skippedHidden": skipped_hidden,
        "skippedCycles": skipped_cycles
    }))
}

fn handle_feed_build_args(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        #[serde(rename = "queryOrURL", alias = "queryOrUrl")]
        query_or_url: String,
        output_dir: String,
        #[serde(default = "default_height")]
        max_height: i32,
        #[serde(default = "default_count")]
        daily_count: i32,
        #[serde(default)]
        feed_id: Option<String>,
    }
    fn default_height() -> i32 {
        1080
    }
    fn default_count() -> i32 {
        9
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("wall.feed_build_args: {e}")))?;

    let raw_query = req.query_or_url.trim();
    if raw_query.is_empty() {
        return Err(CoreError::new(
            "invalidPayload",
            "queryOrURL must not be empty",
        ));
    }
    let output_dir = req.output_dir.trim();
    if output_dir.is_empty() {
        return Err(CoreError::new(
            "invalidPayload",
            "outputDir must not be empty",
        ));
    }

    let max_height = req.max_height.clamp(360, 4320);
    let daily_count = req.daily_count.clamp(1, 50);

    let (target, is_url) = if raw_query.contains("://") {
        let parsed = url::Url::parse(raw_query)
            .map_err(|e| CoreError::new("invalidUrl", format!("Invalid feed URL: {e}")))?;
        let scheme = parsed.scheme().to_ascii_lowercase();
        if scheme != "http" && scheme != "https" {
            return Err(CoreError::new(
                "unsupportedScheme",
                format!("Feed URL scheme '{scheme}' is not allowed"),
            ));
        }
        (parsed.to_string(), true)
    } else {
        (format!("ytsearch{daily_count}:{raw_query}"), false)
    };

    let prefix = req
        .feed_id
        .as_deref()
        .map(|s| {
            s.chars()
                .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
                .collect::<String>()
        })
        .filter(|s| !s.is_empty());
    let file_tpl = match prefix {
        Some(p) => format!("{p}_%(id)s.%(ext)s"),
        None => "%(id)s.%(ext)s".to_string(),
    };
    let output_template = Path::new(output_dir)
        .join(file_tpl)
        .to_string_lossy()
        .into_owned();

    let args = vec![
        "--playlist-end".to_string(),
        daily_count.to_string(),
        "--format".to_string(),
        format!("bestvideo[height<={max_height}]+bestaudio/best[height<={max_height}]"),
        "--merge-output-format".to_string(),
        "mp4".to_string(),
        "--no-overwrites".to_string(),
        "--write-info-json".to_string(),
        "--write-thumbnail".to_string(),
        "-o".to_string(),
        output_template.clone(),
        "--".to_string(),
        target.clone(),
    ];

    Ok(json!({
        "args": args,
        "target": target,
        "isUrl": is_url,
        "outputTemplate": output_template
    }))
}

fn handle_feed_prune_old(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        directory: String,
        keep_days: i32,
        #[serde(default)]
        now_epoch: Option<i64>,
        #[serde(default = "default_true")]
        dry_run: bool,
        #[serde(default)]
        protected_paths: Vec<String>,
    }
    fn default_true() -> bool {
        true
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("wall.feed_prune_old: {e}")))?;

    let keep_days = req.keep_days.max(1);
    let now_epoch = req.now_epoch.unwrap_or_else(current_utc_epoch);
    let cutoff = now_epoch.saturating_sub(i64::from(keep_days) * 86_400);
    let dir = Path::new(&req.directory);

    let protected: HashSet<String> = req
        .protected_paths
        .iter()
        .map(|p| canonicalize_path(p))
        .collect();

    let mut planned = Vec::new();
    let mut deleted = Vec::new();
    let mut errors = Vec::new();
    let mut kept_count = 0usize;
    let mut reclaimed_bytes = 0u64;

    if dir.is_dir() {
        let mut entries: Vec<PathBuf> = fs::read_dir(dir)
            .map_err(|e| CoreError::new("ioError", format!("Failed reading feed dir: {e}")))?
            .filter_map(Result::ok)
            .map(|e| e.path())
            .collect();
        entries.sort();

        for entry in entries {
            if is_hidden_name(&entry) {
                continue;
            }
            if !path_is_inside(&entry, dir) {
                continue;
            }
            let Ok(meta) = fs::symlink_metadata(&entry) else {
                continue;
            };
            if meta.file_type().is_symlink() || !meta.is_file() {
                continue;
            }
            let canon = canonicalize_path(&entry.to_string_lossy());
            if protected.contains(&canon) {
                kept_count += 1;
                continue;
            }
            let mtime = file_modified_epoch(&meta);
            if mtime < cutoff {
                let len = meta.len();
                planned.push(canon.clone());
                if req.dry_run {
                    reclaimed_bytes = reclaimed_bytes.saturating_add(len);
                } else {
                    match fs::remove_file(&entry) {
                        Ok(()) => {
                            deleted.push(canon);
                            reclaimed_bytes = reclaimed_bytes.saturating_add(len);
                        }
                        Err(e) => errors.push(format!("{canon}: {e}")),
                    }
                }
            } else {
                kept_count += 1;
            }
        }
    }

    Ok(json!({
        "directory": canonicalize_path(&req.directory),
        "cutoffEpoch": cutoff,
        "keepDays": keep_days,
        "dryRun": req.dry_run,
        "plannedDelete": planned,
        "deleted": deleted,
        "keptCount": kept_count,
        "reclaimedBytes": reclaimed_bytes,
        "errors": errors
    }))
}

fn handle_feed_record_run(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        file_path: String,
        feed_id: String,
        #[serde(default)]
        last_fetched_at: Option<String>,
        last_status: String,
        #[serde(default)]
        downloaded_count: i64,
        #[serde(default)]
        dialect: Option<String>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("wall.feed_record_run: {e}")))?;

    let loaded = handle_feeds_load(json!({ "filePath": req.file_path }))?;
    if loaded["corrupt"].as_bool() == Some(true) {
        return Err(CoreError::new(
            "corruptStore",
            "Refusing to overwrite corrupt wall feeds file",
        ));
    }
    let dialect = req
        .dialect
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .or_else(|| loaded["dialect"].as_str().map(str::to_string))
        .unwrap_or_else(|| "macos".to_string());

    let mut doc: WallFeedsDoc = serde_json::from_value(loaded["document"].clone())
        .map_err(|e| CoreError::new("invalidStore", format!("Decode feeds doc failed: {e}")))?;

    let fetched_at = req
        .last_fetched_at
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(current_utc_iso8601);
    let count = req.downloaded_count.max(0);

    let Some(feed) = doc.feeds.iter_mut().find(|f| f.id == req.feed_id) else {
        return Err(CoreError::new(
            "feedNotFound",
            format!("Feed '{}' not found in {}", req.feed_id, req.file_path),
        ));
    };
    feed.last_fetched_at = Some(fetched_at.clone());
    feed.last_status = Some(req.last_status.clone());
    feed.downloaded_count = Some(count);

    handle_feeds_save(json!({
        "filePath": req.file_path,
        "document": doc,
        "dialect": dialect
    }))?;

    Ok(json!({
        "updated": true,
        "filePath": req.file_path,
        "dialect": dialect,
        "feedId": req.feed_id,
        "lastFetchedAt": fetched_at,
        "lastStatus": req.last_status,
        "downloadedCount": count
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::unique_id_hex;

    fn temp_dir(label: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("scena-wall-feeds-{label}-{}", unique_id_hex()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn paginate_and_shuffle_behave_deterministically() {
        let p = handle_paginate(json!({
            "items": [1, 2, 3, 4, 5],
            "page": 1,
            "pageSize": 2
        }))
        .unwrap();
        assert_eq!(p["items"], json!([3, 4]));
        assert_eq!(p["totalPages"], 3);
        assert_eq!(p["hasPrev"], true);
        assert_eq!(p["hasNext"], true);

        let empty = handle_paginate(json!({ "items": [], "page": 3, "pageSize": 4 })).unwrap();
        assert_eq!(empty["totalPages"], 0);
        assert_eq!(empty["page"], 0);

        let s1 = handle_shuffle_tiles(json!({ "items": [0, 1, 2, 3, 4], "seed": 42 })).unwrap();
        let s2 = handle_shuffle_tiles(json!({ "items": [0, 1, 2, 3, 4], "seed": 42 })).unwrap();
        assert_eq!(s1["items"], s2["items"]);
        assert_ne!(s1["items"], json!([0, 1, 2, 3, 4]));
        assert_eq!(s1["items"].as_array().unwrap().len(), 5);
    }

    #[test]
    fn scan_folder_skips_hidden_and_symlink_cycles() {
        let dir = temp_dir("scan");
        let hidden = dir.join("private");
        fs::create_dir_all(&hidden).unwrap();
        fs::write(dir.join("clip.mp4"), b"v").unwrap();
        fs::write(dir.join(".secret.mp4"), b"v").unwrap();
        fs::write(dir.join("notes.txt"), b"t").unwrap();
        fs::write(hidden.join("skip.mkv"), b"v").unwrap();
        #[cfg(unix)]
        {
            let _ = std::os::unix::fs::symlink(&dir, dir.join("loop"));
        }

        let res = handle_scan_folder(json!({
            "folderPath": dir,
            "hiddenFolders": [hidden]
        }))
        .unwrap();
        let files = res["files"].as_array().unwrap();
        assert_eq!(files.len(), 1);
        assert_eq!(files[0]["fileName"], "clip.mp4");
        assert!(res["skippedHidden"].as_u64().unwrap() >= 1);
        #[cfg(unix)]
        assert!(res["skippedCycles"].as_u64().unwrap() >= 1);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn feed_args_prune_and_record_run_work_safely() {
        let args_res = handle_feed_build_args(json!({
            "queryOrURL": "nature 4k",
            "outputDir": "/tmp/wall",
            "maxHeight": 720,
            "dailyCount": 12,
            "feedId": "feed-1"
        }))
        .unwrap();
        let args = args_res["args"].as_array().unwrap();
        assert_eq!(args_res["isUrl"], false);
        assert_eq!(args_res["target"], "ytsearch12:nature 4k");
        assert!(args.iter().any(|a| a == "--"));

        assert!(handle_feed_build_args(json!({
            "queryOrURL": "file:///etc/passwd",
            "outputDir": "/tmp/wall"
        }))
        .is_err());

        let dir = temp_dir("prune");
        let old_file = dir.join("old.mp4");
        fs::write(&old_file, b"12345").unwrap();
        let future_now = current_utc_epoch() + 10 * 86_400;
        let dry = handle_feed_prune_old(json!({
            "directory": dir,
            "keepDays": 7,
            "nowEpoch": future_now,
            "dryRun": true
        }))
        .unwrap();
        assert_eq!(dry["plannedDelete"].as_array().unwrap().len(), 1);
        assert!(old_file.exists());

        let live = handle_feed_prune_old(json!({
            "directory": dir,
            "keepDays": 7,
            "nowEpoch": future_now,
            "dryRun": false
        }))
        .unwrap();
        assert_eq!(live["deleted"].as_array().unwrap().len(), 1);
        assert_eq!(live["reclaimedBytes"], 5);
        assert!(!old_file.exists());

        let feeds_file = dir.join("tubewall-feeds.json");
        handle_feeds_save(json!({
            "filePath": feeds_file,
            "dialect": "macos",
            "document": {
                "version": 1,
                "feeds": [{ "id": "f1", "name": "Demo", "queryOrURL": "demo" }]
            }
        }))
        .unwrap();
        let rec = handle_feed_record_run(json!({
            "filePath": feeds_file,
            "feedId": "f1",
            "lastStatus": "ok",
            "downloadedCount": 4,
            "lastFetchedAt": "2026-12-31T12:00:00Z"
        }))
        .unwrap();
        assert_eq!(rec["updated"], true);
        let reloaded = handle_feeds_load(json!({ "filePath": feeds_file })).unwrap();
        assert_eq!(reloaded["document"]["feeds"][0]["lastStatus"], "ok");
        assert_eq!(reloaded["document"]["feeds"][0]["downloadedCount"], 4);
        let _ = fs::remove_dir_all(&dir);
    }
}
