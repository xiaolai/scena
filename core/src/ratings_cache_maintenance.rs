use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use rusqlite::{params, Connection, OpenFlags, TransactionBehavior};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::ffi::KernelResources;
use crate::ratings_cache::{
    backup_corrupt_files, open_and_migrate, read_user_version, BUSY_TIMEOUT_MS,
};
use crate::ratings_cache_ops::{with_cache, with_cache_mut};
use crate::{current_utc_epoch, unique_id_hex, CoreError};

pub fn handle_open(payload: Value, resources: &Mutex<KernelResources>) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        db_path: String,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_cache.open: {e}")))?;
    let res = open_and_migrate(Path::new(&req.db_path));
    let handle_id = if let Some(entry) = res.entry {
        let id = unique_id_hex();
        let mut guard = resources
            .lock()
            .map_err(|_| CoreError::new("lockPoisoned", "kernel resources mutex poisoned"))?;
        guard
            .ratings_caches
            .insert(id.clone(), Arc::new(Mutex::new(entry)));
        Some(id)
    } else {
        None
    };
    Ok(json!({
        "handleId": handle_id,
        "readOnlyNewerSchema": res.read_only_newer_schema,
        "userVersion": res.user_version,
        "lastError": res.last_error,
        "recoveredFromCorrupt": res.recovered_from_corrupt
    }))
}

pub fn handle_close(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_cache.close: {e}")))?;
    let removed = {
        let mut guard = resources
            .lock()
            .map_err(|_| CoreError::new("lockPoisoned", "kernel resources mutex poisoned"))?;
        guard.ratings_caches.remove(&req.handle_id)
    };
    drop(removed);
    Ok(json!({ "closed": true }))
}

pub fn handle_clear_expired(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
        now_epoch: Option<i64>,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("ratings_cache.clear_expired: {e}"),
        )
    })?;
    let now = req.now_epoch.unwrap_or_else(current_utc_epoch);
    with_cache(resources, &req.handle_id, |entry| {
        if entry.read_only_newer_schema {
            return Err(CoreError::new(
                "readOnlySchema",
                "Cache opened read-only for newer schema",
            ));
        }
        let d_id = entry
            .conn
            .execute("DELETE FROM id_map WHERE expires_at <= ?1;", params![now])
            .map_err(|e| {
                CoreError::new("sqliteError", format!("clear_expired id_map failed: {e}"))
            })?;
        let d_db = entry
            .conn
            .execute(
                "DELETE FROM douban_cache WHERE expires_at <= ?1;",
                params![now],
            )
            .map_err(|e| {
                CoreError::new(
                    "sqliteError",
                    format!("clear_expired douban_cache failed: {e}"),
                )
            })?;
        let d_tm = entry
            .conn
            .execute(
                "DELETE FROM tmdb_cache WHERE expires_at <= ?1;",
                params![now],
            )
            .map_err(|e| {
                CoreError::new(
                    "sqliteError",
                    format!("clear_expired tmdb_cache failed: {e}"),
                )
            })?;
        Ok(json!({ "deleted": { "idMap": d_id, "doubanCache": d_db, "tmdbCache": d_tm } }))
    })
}

pub fn handle_clear_caches_preserving_pins(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("ratings_cache.clear_caches_preserving_pins: {e}"),
        )
    })?;
    with_cache_mut(resources, &req.handle_id, |entry| {
        if entry.read_only_newer_schema {
            return Err(CoreError::new(
                "readOnlySchema",
                "Cache opened read-only for newer schema",
            ));
        }
        let tx = entry
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|e| {
                CoreError::new("sqliteError", format!("clear_caches begin failed: {e}"))
            })?;
        tx.execute("DELETE FROM id_map;", []).map_err(|e| {
            CoreError::new("sqliteError", format!("clear_caches id_map failed: {e}"))
        })?;
        tx.execute("DELETE FROM douban_cache;", []).map_err(|e| {
            CoreError::new(
                "sqliteError",
                format!("clear_caches douban_cache failed: {e}"),
            )
        })?;
        tx.execute("DELETE FROM tmdb_cache;", []).map_err(|e| {
            CoreError::new(
                "sqliteError",
                format!("clear_caches tmdb_cache failed: {e}"),
            )
        })?;
        tx.commit().map_err(|e| {
            CoreError::new("sqliteError", format!("clear_caches commit failed: {e}"))
        })?;
        Ok(json!({ "cleared": true }))
    })
}

pub fn handle_backup_corrupt_files(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        db_path: String,
        backup_base: String,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("ratings_cache.backup_corrupt_files: {e}"),
        )
    })?;
    let copied = backup_corrupt_files(Path::new(&req.db_path), Path::new(&req.backup_base))?;
    let paths: Vec<String> = copied
        .into_iter()
        .map(|p| p.to_string_lossy().into_owned())
        .collect();
    Ok(json!({ "copiedPaths": paths }))
}

pub fn handle_user_version(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        db_path: String,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new("invalidPayload", format!("ratings_cache.user_version: {e}"))
    })?;
    let conn = Connection::open_with_flags(
        Path::new(&req.db_path),
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| CoreError::new("sqliteError", format!("user_version open failed: {e}")))?;
    let version = read_user_version(&conn)
        .map_err(|e| CoreError::new("sqliteError", format!("user_version query failed: {e}")))?;
    Ok(json!({ "userVersion": version }))
}

pub fn handle_seed_v1_schema(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct SeedPin {
        subject_key: String,
        imdb_id: Option<String>,
        tmdb_id: Option<i64>,
        tmdb_type: Option<String>,
        douban_id: Option<String>,
        douban_score: Option<f64>,
        douban_votes: Option<i64>,
        locked_at_epoch: i64,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct SeedIdMap {
        norm_key: String,
        imdb_id: Option<String>,
        tmdb_id: Option<i64>,
        source: String,
        confidence: f64,
        fetched_at_epoch: i64,
        expires_at_epoch: i64,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct SeedDouban {
        norm_key: String,
        douban_id: Option<String>,
        title: Option<String>,
        rating: Option<f64>,
        votes: Option<i64>,
        source: String,
        status: String,
        fetched_at_epoch: i64,
        expires_at_epoch: i64,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct SeedTmdb {
        cache_key: String,
        payload_json: String,
        fetched_at_epoch: i64,
        expires_at_epoch: i64,
    }
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        db_path: String,
        #[serde(default = "default_v1")]
        user_version: i32,
        #[serde(default)]
        pins: Vec<SeedPin>,
        #[serde(default)]
        id_maps: Vec<SeedIdMap>,
        #[serde(default)]
        douban: Vec<SeedDouban>,
        #[serde(default)]
        tmdb: Vec<SeedTmdb>,
    }
    fn default_v1() -> i32 {
        1
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("ratings_cache.seed_v1_schema: {e}"),
        )
    })?;
    let path = Path::new(&req.db_path);
    if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
        std::fs::create_dir_all(parent)
            .map_err(|e| CoreError::new("sqliteError", format!("seed mkdir failed: {e}")))?;
    }
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_CREATE
            | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| CoreError::new("sqliteError", format!("seed open failed: {e}")))?;
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS user_pins (subject_key TEXT PRIMARY KEY, imdb_id TEXT, tmdb_id INTEGER, tmdb_type TEXT, douban_id TEXT, douban_score REAL, douban_votes INTEGER, locked_at INTEGER NOT NULL);
         CREATE TABLE IF NOT EXISTS id_map (norm_key TEXT PRIMARY KEY, imdb_id TEXT, tmdb_id INTEGER, source TEXT NOT NULL, confidence REAL NOT NULL, fetched_at INTEGER NOT NULL, expires_at INTEGER NOT NULL);
         CREATE TABLE IF NOT EXISTS douban_cache (norm_key TEXT PRIMARY KEY, douban_id TEXT, title TEXT, rating REAL, votes INTEGER, source TEXT NOT NULL, status TEXT NOT NULL, fetched_at INTEGER NOT NULL, expires_at INTEGER NOT NULL);
         CREATE TABLE IF NOT EXISTS tmdb_cache (cache_key TEXT PRIMARY KEY, payload_json TEXT NOT NULL, fetched_at INTEGER NOT NULL, expires_at INTEGER NOT NULL);",
    )
    .map_err(|e| CoreError::new("sqliteError", format!("seed schema failed: {e}")))?;
    for p in req.pins {
        conn.execute(
            "INSERT OR REPLACE INTO user_pins VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);",
            params![
                p.subject_key,
                p.imdb_id,
                p.tmdb_id,
                p.tmdb_type,
                p.douban_id,
                p.douban_score,
                p.douban_votes,
                p.locked_at_epoch
            ],
        )
        .map_err(|e| CoreError::new("sqliteError", format!("seed pin failed: {e}")))?;
    }
    for m in req.id_maps {
        conn.execute(
            "INSERT OR REPLACE INTO id_map VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);",
            params![
                m.norm_key,
                m.imdb_id,
                m.tmdb_id,
                m.source,
                m.confidence,
                m.fetched_at_epoch,
                m.expires_at_epoch
            ],
        )
        .map_err(|e| CoreError::new("sqliteError", format!("seed id_map failed: {e}")))?;
    }
    for d in req.douban {
        conn.execute(
            "INSERT OR REPLACE INTO douban_cache VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);",
            params![
                d.norm_key,
                d.douban_id,
                d.title,
                d.rating,
                d.votes,
                d.source,
                d.status,
                d.fetched_at_epoch,
                d.expires_at_epoch
            ],
        )
        .map_err(|e| CoreError::new("sqliteError", format!("seed douban failed: {e}")))?;
    }
    for t in req.tmdb {
        conn.execute(
            "INSERT OR REPLACE INTO tmdb_cache VALUES (?1, ?2, ?3, ?4);",
            params![
                t.cache_key,
                t.payload_json,
                t.fetched_at_epoch,
                t.expires_at_epoch
            ],
        )
        .map_err(|e| CoreError::new("sqliteError", format!("seed tmdb failed: {e}")))?;
    }
    conn.execute_batch(&format!("PRAGMA user_version = {};", req.user_version))
        .map_err(|e| CoreError::new("sqliteError", format!("seed user_version failed: {e}")))?;
    conn.close()
        .map_err(|(_, e)| CoreError::new("sqliteError", format!("seed close failed: {e}")))?;
    Ok(json!({ "seeded": true, "userVersion": req.user_version }))
}

pub fn handle_hold_exclusive_lock(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        db_path: String,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("ratings_cache.hold_exclusive_lock: {e}"),
        )
    })?;
    let conn = Connection::open_with_flags(
        Path::new(&req.db_path),
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| CoreError::new("sqliteError", format!("lock open failed: {e}")))?;
    conn.busy_timeout(Duration::from_millis(BUSY_TIMEOUT_MS))
        .map_err(|e| CoreError::new("sqliteError", format!("lock busy_timeout failed: {e}")))?;
    conn.execute_batch("PRAGMA journal_mode=DELETE; BEGIN EXCLUSIVE;")
        .map_err(|e| CoreError::new("sqliteError", format!("lock exclusive failed: {e}")))?;
    let lock_id = unique_id_hex();
    let mut guard = resources
        .lock()
        .map_err(|_| CoreError::new("lockPoisoned", "kernel resources mutex poisoned"))?;
    guard.exclusive_locks.insert(lock_id.clone(), conn);
    Ok(json!({ "lockId": lock_id }))
}

pub fn handle_release_lock(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        lock_id: String,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new("invalidPayload", format!("ratings_cache.release_lock: {e}"))
    })?;
    let conn = {
        let mut guard = resources
            .lock()
            .map_err(|_| CoreError::new("lockPoisoned", "kernel resources mutex poisoned"))?;
        guard.exclusive_locks.remove(&req.lock_id)
    };
    if let Some(c) = conn {
        let _ = c.execute_batch("ROLLBACK;");
        drop(c);
    }
    Ok(json!({ "released": true }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clear_caches_rolls_back_transaction_on_error() {
        let dir = std::env::temp_dir().join(format!("scena-rc-tx-{}", unique_id_hex()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("ratings_cache.sqlite");
        let resources = Mutex::new(KernelResources::default());

        let opened = handle_open(json!({ "dbPath": db.to_string_lossy() }), &resources).unwrap();
        let hid = opened["handleId"].as_str().unwrap().to_string();

        with_cache(&resources, &hid, |entry| {
            entry
                .conn
                .execute_batch(
                    "INSERT INTO id_map (norm_key, source, confidence, fetched_at, expires_at) VALUES ('k1', 's', 1.0, 1, 99999);
                     INSERT INTO douban_cache (norm_key, source, status, fetched_at, expires_at) VALUES ('k1', 's', 'hit', 1, 99999);
                     CREATE TRIGGER fail_douban_delete BEFORE DELETE ON douban_cache BEGIN SELECT RAISE(ABORT, 'boom'); END;",
                )
                .unwrap();
            Ok(())
        })
        .unwrap();

        let err = handle_clear_caches_preserving_pins(json!({ "handleId": hid }), &resources)
            .unwrap_err();
        assert_eq!(err.code, "sqliteError");

        with_cache(&resources, &hid, |entry| {
            let count: i64 = entry
                .conn
                .query_row("SELECT COUNT(*) FROM id_map;", [], |r| r.get(0))
                .unwrap();
            assert_eq!(
                count, 1,
                "id_map delete must roll back when douban_cache fails"
            );
            assert!(
                entry.conn.is_autocommit(),
                "connection must return to autocommit after rollback"
            );
            Ok(())
        })
        .unwrap();

        handle_close(json!({ "handleId": hid }), &resources).unwrap();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn handle_open_serializes_user_version_and_recovered_from_corrupt() {
        let dir = std::env::temp_dir().join(format!("scena-rc-open-json-{}", unique_id_hex()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("ratings_cache.sqlite");
        let resources = Mutex::new(KernelResources::default());

        let fresh = handle_open(json!({ "dbPath": db.to_string_lossy() }), &resources).unwrap();
        assert_eq!(fresh["userVersion"], crate::ratings_cache::SCHEMA_VERSION);
        assert_eq!(fresh["recoveredFromCorrupt"], false);
        let fresh_hid = fresh["handleId"].as_str().unwrap().to_string();
        handle_close(json!({ "handleId": fresh_hid }), &resources).unwrap();

        std::fs::write(&db, b"NOT A SQLITE DATABASE").unwrap();
        let recovered = handle_open(json!({ "dbPath": db.to_string_lossy() }), &resources).unwrap();
        assert_eq!(
            recovered["userVersion"],
            crate::ratings_cache::SCHEMA_VERSION
        );
        assert_eq!(recovered["recoveredFromCorrupt"], true);
        let rec_hid = recovered["handleId"].as_str().unwrap().to_string();
        handle_close(json!({ "handleId": rec_hid }), &resources).unwrap();

        let _ = std::fs::remove_dir_all(&dir);
    }
}
