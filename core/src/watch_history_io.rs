use std::collections::{HashMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

use serde::Deserialize;
use serde_json::{json, Value};

use crate::watch_history::{
    canonicalize_path, is_path_inside_folder, WatchHistoryDocument, WatchHistoryEntry,
    CURRENT_SCHEMA_VERSION, DEFAULT_MAX_ENTRIES,
};
use crate::{current_utc_iso8601, unique_id_hex, CoreError};

fn preserve_corrupt_history(file_path: &Path) -> Result<PathBuf, String> {
    let stamp = current_utc_iso8601().replace(':', "-");
    let parent = file_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let mut candidate = parent.join(format!("watch-history.corrupt.{stamp}.json"));
    let mut suffix = 2u32;
    while candidate.exists() {
        candidate = parent.join(format!("watch-history.corrupt.{stamp}-{suffix}.json"));
        suffix += 1;
    }
    fs::copy(file_path, &candidate)
        .map(|_| candidate)
        .map_err(|e| e.to_string())
}

fn corrupt_response(file_path: &Path, message: String) -> Value {
    let backup = preserve_corrupt_history(file_path);
    let paused = WatchHistoryDocument {
        is_history_paused: true,
        ..Default::default()
    };
    json!({
        "exists": true,
        "corrupt": true,
        "backupSucceeded": backup.is_ok(),
        "backupPath": backup.as_ref().ok().map(|p| p.to_string_lossy().into_owned()),
        "error": message,
        "document": paused
    })
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SchemaHeader {
    schema_version: i32,
}

pub fn handle_load(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        file_path: String,
        max_entries: Option<usize>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("watch_history.load: {e}")))?;
    let max_entries = req.max_entries.unwrap_or(DEFAULT_MAX_ENTRIES).max(1);
    let path = Path::new(&req.file_path);
    let raw = match fs::read(path) {
        Ok(b) => b,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok(json!({
                "exists": false,
                "corrupt": false,
                "didMutate": false,
                "purgedArtwork": [],
                "document": WatchHistoryDocument::default()
            }));
        }
        Err(err) => {
            let paused = WatchHistoryDocument {
                is_history_paused: true,
                ..Default::default()
            };
            return Ok(json!({
                "exists": true,
                "corrupt": true,
                "backupSucceeded": false,
                "backupPath": Value::Null,
                "error": format!("Failed reading watch history: {err}"),
                "document": paused
            }));
        }
    };
    // Peek schemaVersion BEFORE full decode so future schemas that drop/rename
    // required fields report unsupportedFutureSchema instead of corrupt_response.
    if let Ok(header) = serde_json::from_slice::<SchemaHeader>(&raw) {
        if header.schema_version > CURRENT_SCHEMA_VERSION {
            let paused = WatchHistoryDocument {
                schema_version: header.schema_version,
                is_history_paused: true,
                ..Default::default()
            };
            return Ok(json!({
                "exists": true,
                "corrupt": false,
                "unsupportedFutureSchema": true,
                "didMutate": false,
                "purgedArtwork": [],
                "error": format!(
                    "Watch history schema v{} is newer than supported v{}; refusing to downgrade or overwrite.",
                    header.schema_version, CURRENT_SCHEMA_VERSION
                ),
                "document": paused
            }));
        }
    }
    let mut doc: WatchHistoryDocument = match serde_json::from_slice(&raw) {
        Ok(d) => d,
        Err(err) => {
            return Ok(corrupt_response(
                path,
                format!("Failed decoding watch history: {err}"),
            ))
        }
    };

    let mut folder_set = HashSet::new();
    let mut canonical_folders = Vec::new();
    for folder in &doc.hidden_folder_paths {
        let c = canonicalize_path(folder);
        if folder_set.insert(c.clone()) {
            canonical_folders.push(c);
        }
    }
    canonical_folders.sort();

    let original_len = doc.entries.len();
    let mut entry_rewritten = false;
    let mut purged_artwork = Vec::new();
    let mut kept_by_id: HashMap<String, WatchHistoryEntry> = HashMap::new();
    for mut item in doc.entries.drain(..) {
        if item.is_local_file() {
            let canonical = canonicalize_path(&item.resume_target);
            if canonical_folders
                .iter()
                .any(|f| is_path_inside_folder(&canonical, f))
            {
                if let Some(thumb) = item.local_thumbnail_filename() {
                    purged_artwork.push(thumb.to_string());
                }
                continue;
            }
            if item.resume_target != canonical {
                item.resume_target = canonical.clone();
                entry_rewritten = true;
            }
            if item.id.starts_with("file:") {
                let canonical_id = format!("file:{canonical}");
                if item.id != canonical_id {
                    item.id = canonical_id;
                    entry_rewritten = true;
                }
            }
        }
        match kept_by_id.get(&item.id) {
            Some(existing) if existing.last_watched_at > item.last_watched_at => {}
            _ => {
                kept_by_id.insert(item.id.clone(), item);
            }
        }
    }

    let mut entries: Vec<WatchHistoryEntry> = kept_by_id.into_values().collect();
    entries.sort_by(|a, b| {
        b.last_watched_at
            .cmp(&a.last_watched_at)
            .then_with(|| a.id.cmp(&b.id))
    });
    if entries.len() > max_entries {
        for evicted in entries.drain(max_entries..) {
            if let Some(thumb) = evicted.local_thumbnail_filename() {
                purged_artwork.push(thumb.to_string());
            }
        }
    }

    let active_thumbs: HashSet<&str> = entries
        .iter()
        .filter_map(|e| e.local_thumbnail_filename())
        .collect();
    purged_artwork.retain(|name| !active_thumbs.contains(name.as_str()));

    let did_mutate = entry_rewritten
        || entries.len() != original_len
        || canonical_folders != doc.hidden_folder_paths;
    doc.hidden_folder_paths = canonical_folders;
    doc.entries = entries;

    Ok(json!({
        "exists": true,
        "corrupt": false,
        "didMutate": did_mutate,
        "purgedArtwork": purged_artwork,
        "document": doc
    }))
}

pub fn handle_save_atomic(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        file_path: String,
        document: WatchHistoryDocument,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("watch_history.save_atomic: {e}")))?;
    if req.document.schema_version > CURRENT_SCHEMA_VERSION {
        return Err(CoreError::new(
            "unsupportedSchemaVersion",
            format!(
                "Refusing to write unsupported watch history schema v{} (max supported: v{}).",
                req.document.schema_version, CURRENT_SCHEMA_VERSION
            ),
        ));
    }
    let target = Path::new(&req.file_path);
    match fs::read(target) {
        Ok(existing_bytes) => {
            if let Ok(header) = serde_json::from_slice::<SchemaHeader>(&existing_bytes) {
                if header.schema_version > CURRENT_SCHEMA_VERSION {
                    return Err(CoreError::new(
                        "unsupportedSchemaVersion",
                        format!(
                            "Refusing to overwrite watch history with newer schema v{} (max supported: v{}).",
                            header.schema_version, CURRENT_SCHEMA_VERSION
                        ),
                    ));
                }
            }
            serde_json::from_slice::<WatchHistoryDocument>(&existing_bytes).map_err(|e| {
                CoreError::new(
                    "corruptExistingHistory",
                    format!(
                        "Refusing to overwrite unreadable/invalid existing watch history '{}': {e}",
                        req.file_path
                    ),
                )
            })?;
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => {
            return Err(CoreError::new(
                "ioError",
                format!(
                    "Refusing to overwrite watch history because existing file '{}' could not be read: {e}",
                    req.file_path
                ),
            ));
        }
    }
    let parent = target
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)
        .map_err(|e| CoreError::new("ioError", format!("Failed creating parent dir: {e}")))?;

    let val = serde_json::to_value(&req.document)
        .map_err(|e| CoreError::new("serializeError", format!("Serialize failed: {e}")))?;
    let bytes = serde_json::to_vec_pretty(&val)
        .map_err(|e| CoreError::new("serializeError", format!("JSON encode failed: {e}")))?;

    let tmp_path = parent.join(format!(
        ".{}.{}.tmp",
        target
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("watch-history"),
        unique_id_hex()
    ));
    let write_res: std::io::Result<()> = (|| {
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut f = opts.open(&tmp_path)?;
        f.write_all(&bytes)?;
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
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(CoreError::new(
            "ioError",
            format!("Atomic save failed: {err}"),
        ));
    }
    Ok(json!({ "saved": true, "filePath": req.file_path }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn save_atomic_enforces_0600_mode() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!("scena-wh-perm-{}", unique_id_hex()));
        let path = dir.join("watch-history.json");
        let payload = json!({
            "filePath": path.to_string_lossy(),
            "document": WatchHistoryDocument::default()
        });
        let res = handle_save_atomic(payload).unwrap();
        assert_eq!(res["saved"], true);
        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        let _ = fs::remove_dir_all(&dir);
    }
}
