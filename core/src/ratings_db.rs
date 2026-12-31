use std::collections::HashMap;
use std::fs;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use rusqlite::{params, Connection, OpenFlags};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::ffi::KernelResources;
use crate::ratings_db_import::{import_gzip_with_hook, ImportMetadata, DEFAULT_MIN_ROWS};
use crate::{current_utc_iso8601, extract_imdb_id, CoreError};

pub const BUSY_TIMEOUT_MS: u64 = 2000;

#[derive(Clone, Debug, PartialEq, Eq)]
struct FileIdentity {
    #[cfg(unix)]
    dev: u64,
    #[cfg(unix)]
    ino: u64,
    #[cfg(not(unix))]
    len: u64,
    #[cfg(not(unix))]
    modified_nanos: u128,
}

impl FileIdentity {
    fn from_path(path: &Path) -> Option<Self> {
        let meta = fs::metadata(path).ok()?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            Some(Self {
                dev: meta.dev(),
                ino: meta.ino(),
            })
        }
        #[cfg(not(unix))]
        {
            let modified_nanos = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            Some(Self {
                len: meta.len(),
                modified_nanos,
            })
        }
    }
}

pub struct CachedReader {
    identity: FileIdentity,
    conn: Connection,
}

pub fn dispatch(
    op: &str,
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    match op {
        "ratings_imdb.import_gzip" => handle_import_gzip(payload, resources),
        "ratings_imdb.lookup" => handle_lookup(payload, resources),
        "ratings_imdb.status" => handle_status(payload, resources),
        "ratings_imdb.update_last_checked" => handle_update_last_checked(payload, resources),
        "ratings_imdb.close" => handle_close(payload, resources),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported op: {other}"),
        )),
    }
}

fn handle_import_gzip(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        gz_path: String,
        output_path: String,
        run_date: Option<String>,
        etag: Option<String>,
        last_modified: Option<String>,
        imported_at: Option<String>,
        min_rows: Option<usize>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_imdb.import_gzip: {e}")))?;
    let meta = ImportMetadata {
        run_date: req.run_date,
        etag: req.etag,
        last_modified: req.last_modified,
        imported_at: req.imported_at,
    };
    let output_path = req.output_path.clone();
    let outcome = import_gzip_with_hook(
        Path::new(&req.gz_path),
        Path::new(&req.output_path),
        &meta,
        req.min_rows.unwrap_or(DEFAULT_MIN_ROWS),
        || drop_reader(resources, &output_path),
    )?;
    Ok(json!({
        "rowCount": outcome.row_count,
        "outputPath": req.output_path,
        "bytesCompressed": outcome.bytes_compressed,
        "bytesInflated": outcome.bytes_inflated
    }))
}

fn handle_lookup(payload: Value, resources: &Mutex<KernelResources>) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        db_path: String,
        tconst: String,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_imdb.lookup: {e}")))?;
    let Some(clean) = extract_imdb_id(&req.tconst) else {
        return Ok(json!({ "found": false, "record": Value::Null }));
    };
    let record = with_reader(resources, &req.db_path, |conn| {
        let mut stmt = conn
            .prepare_cached("SELECT rating, votes FROM imdb_ratings WHERE tconst = ?1 LIMIT 1;")
            .map_err(|e| CoreError::new("sqliteError", format!("Lookup prepare failed: {e}")))?;
        let mut rows = stmt
            .query(params![clean])
            .map_err(|e| CoreError::new("sqliteError", format!("Lookup query failed: {e}")))?;
        if let Some(row) = rows
            .next()
            .map_err(|e| CoreError::new("sqliteError", format!("Lookup step failed: {e}")))?
        {
            Ok(Some((
                row.get::<_, f64>(0).map_err(|e| {
                    CoreError::new("sqliteError", format!("Read rating failed: {e}"))
                })?,
                row.get::<_, i64>(1).map_err(|e| {
                    CoreError::new("sqliteError", format!("Read votes failed: {e}"))
                })?,
            )))
        } else {
            Ok(None)
        }
    })?;
    match record.flatten() {
        Some((rating, votes)) => Ok(json!({
            "found": true,
            "record": { "tconst": clean, "rating": rating, "votes": votes }
        })),
        None => Ok(json!({ "found": false, "record": Value::Null })),
    }
}

fn handle_status(payload: Value, resources: &Mutex<KernelResources>) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        db_path: String,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_imdb.status: {e}")))?;
    let file_size = match fs::metadata(&req.db_path) {
        Ok(m) if m.is_file() => m.len(),
        Ok(_) => {
            return Err(CoreError::new(
                "sqliteError",
                format!("IMDb database path is not a regular file: {}", req.db_path),
            ));
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Ok(json!({
                "exists": false,
                "dbPath": req.db_path,
                "rowCount": 0,
                "fileSizeBytes": 0
            }));
        }
        Err(e) => {
            return Err(CoreError::new(
                "ioError",
                format!("Failed inspecting IMDb database '{}': {e}", req.db_path),
            ));
        }
    };
    let meta_opt = with_reader(resources, &req.db_path, |conn| {
        let mut stmt = conn
            .prepare("SELECT key, value FROM meta;")
            .map_err(|e| CoreError::new("sqliteError", format!("Meta prepare failed: {e}")))?;
        let mut map = HashMap::new();
        let rows = stmt
            .query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            })
            .map_err(|e| CoreError::new("sqliteError", format!("Meta query failed: {e}")))?;
        for pair in rows {
            let (k, v) =
                pair.map_err(|e| CoreError::new("sqliteError", format!("Meta row failed: {e}")))?;
            map.insert(k, v);
        }
        Ok(map)
    })?;
    let Some(meta) = meta_opt else {
        return Ok(json!({
            "exists": false,
            "dbPath": req.db_path,
            "rowCount": 0,
            "fileSizeBytes": 0
        }));
    };
    let row_count = meta
        .get("row_count")
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(0);
    Ok(json!({
        "exists": true,
        "dbPath": req.db_path,
        "rowCount": row_count,
        "runDate": meta.get("run_date"),
        "etag": meta.get("etag"),
        "lastModified": meta.get("last_modified"),
        "importedAt": meta.get("imported_at"),
        "lastCheckedAt": meta.get("last_checked_at"),
        "fileSizeBytes": file_size
    }))
}

fn handle_update_last_checked(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        db_path: String,
        timestamp: Option<String>,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("ratings_imdb.update_last_checked: {e}"),
        )
    })?;
    drop_reader(resources, &req.db_path)?;
    let stamp = req.timestamp.unwrap_or_else(current_utc_iso8601);
    update_last_checked(Path::new(&req.db_path), &stamp)?;
    Ok(json!({ "updated": true, "lastCheckedAt": stamp }))
}

fn handle_close(payload: Value, resources: &Mutex<KernelResources>) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        db_path: String,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_imdb.close: {e}")))?;
    drop_reader(resources, &req.db_path)?;
    Ok(json!({ "closed": true }))
}

fn drop_reader(resources: &Mutex<KernelResources>, db_path: &str) -> Result<(), CoreError> {
    let mut guard = resources
        .lock()
        .map_err(|_| CoreError::new("lockPoisoned", "kernel resources mutex poisoned"))?;
    guard.imdb_readers.remove(db_path);
    Ok(())
}

fn open_read_only(path: &Path) -> Result<Connection, CoreError> {
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| CoreError::new("sqliteError", format!("Cannot open read-only DB: {e}")))?;
    conn.busy_timeout(Duration::from_millis(BUSY_TIMEOUT_MS))
        .map_err(|e| CoreError::new("sqliteError", format!("busy_timeout failed: {e}")))?;
    Ok(conn)
}

fn with_reader<T, F>(
    resources: &Mutex<KernelResources>,
    db_path: &str,
    f: F,
) -> Result<Option<T>, CoreError>
where
    F: FnOnce(&Connection) -> Result<T, CoreError>,
{
    let path = Path::new(db_path);
    let Some(ident) = FileIdentity::from_path(path) else {
        drop_reader(resources, db_path)?;
        return Ok(None);
    };
    let existing = {
        let guard = resources
            .lock()
            .map_err(|_| CoreError::new("lockPoisoned", "kernel resources mutex poisoned"))?;
        guard.imdb_readers.get(db_path).cloned()
    };
    if let Some(arc) = existing {
        let guard = arc
            .lock()
            .map_err(|_| CoreError::new("lockPoisoned", "imdb reader mutex poisoned"))?;
        if guard.identity == ident {
            return f(&guard.conn).map(Some);
        }
    }
    let conn = open_read_only(path)?;
    let arc = Arc::new(Mutex::new(CachedReader {
        identity: ident,
        conn,
    }));
    {
        let mut guard = resources
            .lock()
            .map_err(|_| CoreError::new("lockPoisoned", "kernel resources mutex poisoned"))?;
        guard.imdb_readers.insert(db_path.to_string(), arc.clone());
    }
    let reader_guard = arc
        .lock()
        .map_err(|_| CoreError::new("lockPoisoned", "imdb reader mutex poisoned"))?;
    f(&reader_guard.conn).map(Some)
}

pub fn update_last_checked(db_path: &Path, iso_timestamp: &str) -> Result<(), CoreError> {
    let conn = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| CoreError::new("sqliteError", format!("Cannot open DB read-write: {e}")))?;
    conn.busy_timeout(Duration::from_millis(BUSY_TIMEOUT_MS))
        .map_err(|e| CoreError::new("sqliteError", format!("busy_timeout failed: {e}")))?;
    conn.execute(
        "INSERT OR REPLACE INTO meta (key, value) VALUES ('last_checked_at', ?1);",
        params![iso_timestamp],
    )
    .map_err(|e| {
        CoreError::new(
            "sqliteError",
            format!("Failed updating last_checked_at: {e}"),
        )
    })?;
    conn.close()
        .map_err(|(_, e)| CoreError::new("sqliteError", format!("Failed closing DB: {e}")))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::write::GzEncoder;
    use flate2::Compression;
    use std::io::Write;

    #[test]
    fn import_gzip_drops_cached_reader_before_rename() {
        let dir = std::env::temp_dir().join(format!("scena-imdb-drop-{}", crate::unique_id_hex()));
        fs::create_dir_all(&dir).unwrap();
        let gz = dir.join("r.tsv.gz");
        let db = dir.join("imdb.sqlite");
        {
            let f = fs::File::create(&gz).unwrap();
            let mut enc = GzEncoder::new(f, Compression::default());
            enc.write_all(b"tconst\taverageRating\tnumVotes\ntt1375666\t8.8\t100\n")
                .unwrap();
            enc.finish().unwrap();
        }
        let resources = Mutex::new(KernelResources::default());
        let db_str = db.to_string_lossy().into_owned();
        let gz_str = gz.to_string_lossy().into_owned();

        handle_import_gzip(
            json!({ "gzPath": gz_str, "outputPath": db_str, "minRows": 1 }),
            &resources,
        )
        .unwrap();
        handle_lookup(
            json!({ "dbPath": db_str, "tconst": "tt1375666" }),
            &resources,
        )
        .unwrap();
        assert!(resources.lock().unwrap().imdb_readers.contains_key(&db_str));

        let gz_v2 = dir.join("r2.tsv.gz");
        {
            let f = fs::File::create(&gz_v2).unwrap();
            let mut enc = GzEncoder::new(f, Compression::default());
            enc.write_all(b"tconst\taverageRating\tnumVotes\ntt1375666\t9.2\t200\n")
                .unwrap();
            enc.finish().unwrap();
        }
        let mut saw_evicted_before_rename = false;
        import_gzip_with_hook(
            Path::new(&gz_v2),
            Path::new(&db_str),
            &ImportMetadata::default(),
            1,
            || {
                drop_reader(&resources, &db_str)?;
                assert!(
                    !resources.lock().unwrap().imdb_readers.contains_key(&db_str),
                    "cached reader must be evicted inside before_rename hook"
                );
                let old_conn = open_read_only(Path::new(&db_str))?;
                let old_rating: f64 = old_conn
                    .query_row(
                        "SELECT rating FROM imdb_ratings WHERE tconst = 'tt1375666';",
                        [],
                        |r| r.get(0),
                    )
                    .unwrap();
                assert_eq!(old_rating, 8.8, "rename must not have occurred yet");
                saw_evicted_before_rename = true;
                Ok(())
            },
        )
        .unwrap();
        assert!(saw_evicted_before_rename);
        let after = handle_lookup(
            json!({ "dbPath": db_str, "tconst": "tt1375666" }),
            &resources,
        )
        .unwrap();
        assert_eq!(after["record"]["rating"], 9.2);
        let _ = fs::remove_dir_all(&dir);
    }
}
