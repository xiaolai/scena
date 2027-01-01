use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

use rusqlite::{ffi, Connection, OpenFlags};

use crate::{current_utc_iso8601, unique_id_hex, CoreError};

pub const SCHEMA_VERSION: i32 = 2;
pub const BUSY_TIMEOUT_MS: u64 = 2000;

pub const SCHEMA_SQL: &str = "
CREATE TABLE IF NOT EXISTS user_pins (
    subject_key TEXT PRIMARY KEY,
    imdb_id TEXT,
    tmdb_id INTEGER,
    tmdb_type TEXT,
    douban_id TEXT,
    douban_score REAL,
    douban_votes INTEGER,
    locked_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS id_map (
    norm_key TEXT PRIMARY KEY,
    imdb_id TEXT,
    tmdb_id INTEGER,
    source TEXT NOT NULL,
    confidence REAL NOT NULL,
    fetched_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL,
    poster_url TEXT
);
CREATE TABLE IF NOT EXISTS douban_cache (
    norm_key TEXT PRIMARY KEY,
    douban_id TEXT,
    title TEXT,
    rating REAL,
    votes INTEGER,
    source TEXT NOT NULL,
    status TEXT NOT NULL,
    fetched_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS tmdb_cache (
    cache_key TEXT PRIMARY KEY,
    payload_json TEXT NOT NULL,
    fetched_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
";

#[derive(Debug)]
pub struct CacheEntry {
    pub conn: Connection,
    pub db_path: PathBuf,
    pub read_only_newer_schema: bool,
}

#[derive(Debug)]
pub struct OpenResult {
    pub entry: Option<CacheEntry>,
    pub read_only_newer_schema: bool,
    pub user_version: i32,
    pub last_error: Option<String>,
    pub recovered_from_corrupt: bool,
}

enum QuickCheckOutcome {
    Ok,
    Corrupt(String),
    NonCorruptError(i32),
}

fn sqlite_primary_code(err: &rusqlite::Error) -> Option<i32> {
    match err {
        rusqlite::Error::SqliteFailure(e, _) => Some(e.extended_code.get() & 0xFF),
        _ => None,
    }
}

pub fn is_corruption_primary_code(primary: i32) -> bool {
    primary == ffi::SQLITE_CORRUPT || primary == ffi::SQLITE_NOTADB
}

pub fn open_and_migrate(db_path: &Path) -> OpenResult {
    if let Some(parent) = db_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        let _ = fs::create_dir_all(parent);
    }
    let flags = OpenFlags::SQLITE_OPEN_READ_WRITE
        | OpenFlags::SQLITE_OPEN_CREATE
        | OpenFlags::SQLITE_OPEN_FULL_MUTEX;
    let conn = match Connection::open_with_flags(db_path, flags) {
        Ok(c) => c,
        Err(err) => {
            let code = sqlite_primary_code(&err).unwrap_or(-1);
            if is_corruption_primary_code(code) {
                return preserve_corrupt_and_recreate(
                    db_path,
                    &format!("SQLite open failed ({code})"),
                    None,
                );
            }
            return OpenResult {
                entry: None,
                read_only_newer_schema: false,
                user_version: 0,
                last_error: Some(format!(
                    "SQLite open failed ({code}); left database untouched."
                )),
                recovered_from_corrupt: false,
            };
        }
    };
    let _ = conn.busy_timeout(Duration::from_millis(BUSY_TIMEOUT_MS));

    match quick_check(&conn) {
        QuickCheckOutcome::Ok => {}
        QuickCheckOutcome::Corrupt(detail) => {
            return preserve_corrupt_and_recreate(db_path, &detail, Some(conn));
        }
        QuickCheckOutcome::NonCorruptError(code) => {
            drop(conn);
            return OpenResult {
                entry: None,
                read_only_newer_schema: false,
                user_version: 0,
                last_error: Some(format!(
                    "SQLite integrity check deferred due to non-corruption error ({code}); left database untouched."
                )),
                recovered_from_corrupt: false,
            };
        }
    }

    let current_version = match read_user_version(&conn) {
        Ok(v) => v,
        Err(err) => {
            let code = sqlite_primary_code(&err).unwrap_or(-1);
            if is_corruption_primary_code(code) {
                return preserve_corrupt_and_recreate(
                    db_path,
                    &format!("Failed reading user_version ({code})"),
                    Some(conn),
                );
            }
            drop(conn);
            return OpenResult {
                entry: None,
                read_only_newer_schema: false,
                user_version: 0,
                last_error: Some(format!(
                    "Failed reading user_version ({code}); left database untouched."
                )),
                recovered_from_corrupt: false,
            };
        }
    };
    if current_version > SCHEMA_VERSION {
        drop(conn);
        let ro_flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let ro_entry = Connection::open_with_flags(db_path, ro_flags)
            .ok()
            .map(|c| {
                let _ = c.busy_timeout(Duration::from_millis(BUSY_TIMEOUT_MS));
                CacheEntry {
                    conn: c,
                    db_path: db_path.to_path_buf(),
                    read_only_newer_schema: true,
                }
            });
        return OpenResult {
            entry: ro_entry,
            read_only_newer_schema: true,
            user_version: current_version,
            last_error: Some(format!(
                "Ratings cache schema v{current_version} is newer than supported v{SCHEMA_VERSION}; opened read-only."
            )),
            recovered_from_corrupt: false,
        };
    }

    if let Err(err) = conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;") {
        let code = sqlite_primary_code(&err).unwrap_or(-1);
        if is_corruption_primary_code(code) {
            return preserve_corrupt_and_recreate(
                db_path,
                &format!("Failed setting WAL mode ({code})"),
                Some(conn),
            );
        }
        drop(conn);
        return OpenResult {
            entry: None,
            read_only_newer_schema: false,
            user_version: current_version,
            last_error: Some(format!(
                "Failed setting WAL mode ({code}); left database untouched."
            )),
            recovered_from_corrupt: false,
        };
    }

    if let Err(err) = conn
        .execute_batch(SCHEMA_SQL)
        .and_then(|_| migrate_schema(&conn))
    {
        let code = sqlite_primary_code(&err).unwrap_or(-1);
        if is_corruption_primary_code(code) {
            return preserve_corrupt_and_recreate(
                db_path,
                &format!("Failed creating ratings_cache schema ({code})"),
                Some(conn),
            );
        }
        drop(conn);
        return OpenResult {
            entry: None,
            read_only_newer_schema: false,
            user_version: current_version,
            last_error: Some(format!(
                "Failed creating ratings_cache schema ({code}); left database untouched."
            )),
            recovered_from_corrupt: false,
        };
    }

    OpenResult {
        entry: Some(CacheEntry {
            conn,
            db_path: db_path.to_path_buf(),
            read_only_newer_schema: false,
        }),
        read_only_newer_schema: false,
        user_version: SCHEMA_VERSION,
        last_error: None,
        recovered_from_corrupt: false,
    }
}

fn quick_check(conn: &Connection) -> QuickCheckOutcome {
    let mut stmt = match conn.prepare("PRAGMA quick_check;") {
        Ok(s) => s,
        Err(err) => {
            let code = sqlite_primary_code(&err).unwrap_or(-1);
            return if is_corruption_primary_code(code) {
                QuickCheckOutcome::Corrupt(format!("SQLite quick_check prepare failed ({code})"))
            } else {
                QuickCheckOutcome::NonCorruptError(code)
            };
        }
    };
    let mut rows = match stmt.query([]) {
        Ok(r) => r,
        Err(err) => {
            let code = sqlite_primary_code(&err).unwrap_or(-1);
            return if is_corruption_primary_code(code) {
                QuickCheckOutcome::Corrupt(format!("SQLite quick_check query failed ({code})"))
            } else {
                QuickCheckOutcome::NonCorruptError(code)
            };
        }
    };
    match rows.next() {
        Ok(Some(row)) => {
            let result: Option<String> = row.get(0).ok();
            if result.as_deref() == Some("ok") {
                QuickCheckOutcome::Ok
            } else {
                QuickCheckOutcome::Corrupt(
                    result.unwrap_or_else(|| "ratings_cache.sqlite failed integrity check".into()),
                )
            }
        }
        Ok(None) => {
            QuickCheckOutcome::Corrupt("ratings_cache.sqlite quick_check returned no row".into())
        }
        Err(err) => {
            let code = sqlite_primary_code(&err).unwrap_or(-1);
            if is_corruption_primary_code(code) {
                QuickCheckOutcome::Corrupt(format!("SQLite quick_check step failed ({code})"))
            } else {
                QuickCheckOutcome::NonCorruptError(code)
            }
        }
    }
}

pub fn read_user_version(conn: &Connection) -> rusqlite::Result<i32> {
    conn.query_row("PRAGMA user_version;", [], |row| row.get(0))
}

fn migrate_schema(conn: &Connection) -> rusqlite::Result<()> {
    let cols = table_columns(conn, "id_map")?;
    if !cols.contains("poster_url") {
        conn.execute_batch("ALTER TABLE id_map ADD COLUMN poster_url TEXT;")?;
    }
    conn.execute_batch(&format!("PRAGMA user_version = {SCHEMA_VERSION};"))?;
    Ok(())
}

fn table_columns(conn: &Connection, table: &str) -> rusqlite::Result<HashSet<String>> {
    let mut stmt = conn.prepare(&format!("PRAGMA table_info({table});"))?;
    let mut cols = HashSet::new();
    let rows = stmt.query_map([], |row| row.get::<_, String>(1))?;
    for name in rows {
        cols.insert(name?);
    }
    Ok(cols)
}

pub fn backup_corrupt_files(db_path: &Path, backup_base: &Path) -> Result<Vec<PathBuf>, CoreError> {
    let mut copied: Vec<PathBuf> = Vec::new();
    let db_str = db_path.to_string_lossy();
    let dst_str = backup_base.to_string_lossy();

    let copy_result: io::Result<()> = (|| {
        for suffix in ["", "-wal", "-shm"] {
            let src = PathBuf::from(format!("{db_str}{suffix}"));
            if !src.exists() {
                continue;
            }
            let dst = PathBuf::from(format!("{dst_str}{suffix}"));
            let mut reader = File::open(&src)?;
            let mut writer = OpenOptions::new().write(true).create_new(true).open(&dst)?;
            copied.push(dst);
            io::copy(&mut reader, &mut writer)?;
            writer.sync_all()?;
        }
        Ok(())
    })();

    if let Err(err) = copy_result {
        for partial in copied {
            let _ = fs::remove_file(partial);
        }
        return Err(CoreError::new(
            "backupFailed",
            format!("Failed copying corrupt DB backup: {err}"),
        ));
    }
    Ok(copied)
}

fn recreate_fresh_db(db_path: &Path, schema_sql: &str) -> Result<CacheEntry, String> {
    let flags = OpenFlags::SQLITE_OPEN_READ_WRITE
        | OpenFlags::SQLITE_OPEN_CREATE
        | OpenFlags::SQLITE_OPEN_FULL_MUTEX;
    let conn =
        Connection::open_with_flags(db_path, flags).map_err(|e| format!("open failed: {e}"))?;
    conn.busy_timeout(Duration::from_millis(BUSY_TIMEOUT_MS))
        .map_err(|e| format!("busy_timeout failed: {e}"))?;
    conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")
        .map_err(|e| format!("WAL pragma failed: {e}"))?;
    conn.execute_batch(schema_sql)
        .map_err(|e| format!("schema creation failed: {e}"))?;
    conn.execute_batch(&format!("PRAGMA user_version = {SCHEMA_VERSION};"))
        .map_err(|e| format!("user_version update failed: {e}"))?;
    Ok(CacheEntry {
        conn,
        db_path: db_path.to_path_buf(),
        read_only_newer_schema: false,
    })
}

fn preserve_corrupt_and_recreate(
    db_path: &Path,
    reason: &str,
    open_conn: Option<Connection>,
) -> OpenResult {
    preserve_corrupt_and_recreate_with_sql(db_path, reason, open_conn, SCHEMA_SQL)
}

fn remove_stale_cache_files(db_path: &Path) -> Result<(), (String, io::Error, Vec<String>)> {
    let db_str = db_path.to_string_lossy();
    let mut removed = Vec::new();
    // Remove WAL/SHM sidecars BEFORE the main DB so a sidecar unlink failure
    // leaves the main database file intact.
    for suffix in ["-wal", "-shm", ""] {
        let target = format!("{db_str}{suffix}");
        match fs::remove_file(&target) {
            Ok(()) => removed.push(target),
            Err(err) if err.kind() == io::ErrorKind::NotFound => {}
            Err(err) => return Err((target, err, removed)),
        }
    }
    Ok(())
}

fn preserve_corrupt_and_recreate_with_sql(
    db_path: &Path,
    reason: &str,
    open_conn: Option<Connection>,
    schema_sql: &str,
) -> OpenResult {
    let stamp = current_utc_iso8601().replace(':', "-");
    let dir = db_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let mut backup_base = dir.join(format!("ratings_cache.corrupt.{stamp}.sqlite"));
    let has_collision = ["", "-wal", "-shm"]
        .iter()
        .any(|s| PathBuf::from(format!("{}{s}", backup_base.to_string_lossy())).exists());
    if has_collision {
        let short = &unique_id_hex()[..8];
        backup_base = dir.join(format!("ratings_cache.corrupt.{stamp}-{short}.sqlite"));
    }

    // Back up DB + WAL + SHM BEFORE closing the SQLite connection because SQLite
    // unlinks sidecar -wal/-shm files during close() after NOTADB/CORRUPT errors.
    let backup_res = backup_corrupt_files(db_path, &backup_base);
    drop(open_conn);
    if let Err(err) = backup_res {
        return OpenResult {
            entry: None,
            read_only_newer_schema: false,
            user_version: 0,
            last_error: Some(format!(
                "{reason}. Failed to back up corrupt file ({}); left original database untouched.",
                err.message
            )),
            recovered_from_corrupt: false,
        };
    }

    if let Err((target, err, removed)) = remove_stale_cache_files(db_path) {
        let detail = if removed.is_empty() {
            "left database untouched".to_string()
        } else {
            format!(
                "partial cleanup completed (removed: {}); main DB {}",
                removed.join(", "),
                if target == db_path.to_string_lossy() {
                    "still present"
                } else {
                    "left untouched"
                }
            )
        };
        return OpenResult {
            entry: None,
            read_only_newer_schema: false,
            user_version: 0,
            last_error: Some(format!(
                "{reason}. Backed up corrupt file, but failed removing stale file '{target}' ({err}); {detail}."
            )),
            recovered_from_corrupt: false,
        };
    }

    match recreate_fresh_db(db_path, schema_sql) {
        Ok(entry) => OpenResult {
            entry: Some(entry),
            read_only_newer_schema: false,
            user_version: SCHEMA_VERSION,
            last_error: Some(format!(
                "{reason}. Backed up corrupt file and recreated cache."
            )),
            recovered_from_corrupt: true,
        },
        Err(err) => OpenResult {
            entry: None,
            read_only_newer_schema: false,
            user_version: 0,
            last_error: Some(format!(
                "{reason}. Backed up corrupt file, but recreating cache failed ({err})."
            )),
            recovered_from_corrupt: false,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn corrupt_recovery_propagates_schema_failure_without_returning_handle() {
        let dir = std::env::temp_dir().join(format!("scena-rc-schema-fail-{}", unique_id_hex()));
        fs::create_dir_all(&dir).unwrap();
        let db = dir.join("ratings_cache.sqlite");
        fs::write(&db, b"NOT SQLITE").unwrap();

        let res = preserve_corrupt_and_recreate_with_sql(
            &db,
            "file is not a database",
            None,
            "CREATE TABLE (INVALID SYNTAX;",
        );
        assert!(res.entry.is_none());
        assert_eq!(res.user_version, 0);
        let msg = res.last_error.expect("expected error message");
        assert!(
            msg.contains("recreating cache failed"),
            "unexpected error: {msg}"
        );
        assert!(
            msg.contains("schema creation failed"),
            "unexpected error: {msg}"
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn read_user_version_returns_result_instead_of_swallowing_errors() {
        let dir = std::env::temp_dir().join(format!("scena-rc-uv-err-{}", unique_id_hex()));
        fs::create_dir_all(&dir).unwrap();
        let db = dir.join("not_a_db.sqlite");
        fs::write(&db, b"CORRUPT BYTES").unwrap();
        let conn = Connection::open(&db).unwrap();
        assert!(read_user_version(&conn).is_err());
        drop(conn);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn remove_stale_cache_files_leaves_main_db_when_sidecar_unlink_fails() {
        let dir = std::env::temp_dir().join(format!("scena-rc-sidecar-{}", unique_id_hex()));
        fs::create_dir_all(&dir).unwrap();
        let db = dir.join("ratings_cache.sqlite");
        let wal_dir = dir.join("ratings_cache.sqlite-wal");
        fs::write(&db, b"MAIN DB").unwrap();
        fs::create_dir_all(&wal_dir).unwrap();

        let (failed_target, _err, removed) = remove_stale_cache_files(&db).unwrap_err();
        assert!(failed_target.ends_with("-wal"));
        assert!(removed.is_empty());
        assert!(
            db.exists(),
            "main DB must stay intact if sidecar removal fails"
        );
        let _ = fs::remove_dir_all(&dir);
    }
}
