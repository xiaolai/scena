use std::fs::{self, File};
use std::io::{BufReader, Read};
use std::path::{Path, PathBuf};

use flate2::read::MultiGzDecoder;
use rusqlite::{params, Connection, OpenFlags};

use crate::{current_utc_iso8601, extract_exact_imdb_id, unique_id_hex, CoreError};

pub const EXPECTED_HEADER: &str = "tconst\taverageRating\tnumVotes";
pub const MAX_COMPRESSED_BYTES: u64 = 50 * 1024 * 1024;
pub const MAX_INFLATED_BYTES: u64 = 256 * 1024 * 1024;
pub const MAX_LINE_BYTES: usize = 4096;
pub const MAX_ROWS: usize = 5_000_000;
pub const DEFAULT_MIN_ROWS: usize = 500_000;

struct CountingReader<R> {
    inner: R,
    bytes_read: u64,
}

impl<R: Read> Read for CountingReader<R> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.bytes_read = self.bytes_read.saturating_add(n as u64);
        if self.bytes_read > MAX_COMPRESSED_BYTES {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("compressedTooLarge:{}", self.bytes_read),
            ));
        }
        Ok(n)
    }
}

struct TempSqliteCleanup {
    base: PathBuf,
    armed: bool,
}

impl TempSqliteCleanup {
    fn new(base: PathBuf) -> Self {
        Self { base, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for TempSqliteCleanup {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        let s = self.base.to_string_lossy();
        for suffix in ["", "-wal", "-shm"] {
            let _ = fs::remove_file(format!("{s}{suffix}"));
        }
    }
}

#[derive(Debug, Default)]
pub struct ImportMetadata {
    pub run_date: Option<String>,
    pub etag: Option<String>,
    pub last_modified: Option<String>,
    pub imported_at: Option<String>,
}

#[derive(Debug)]
pub struct ImportOutcome {
    pub row_count: usize,
    pub bytes_compressed: u64,
    pub bytes_inflated: u64,
}

pub fn import_gzip_with_hook<F>(
    gz_path: &Path,
    output_path: &Path,
    metadata: &ImportMetadata,
    min_rows: usize,
    before_rename: F,
) -> Result<ImportOutcome, CoreError>
where
    F: FnOnce() -> Result<(), CoreError>,
{
    let gz_meta = fs::metadata(gz_path)
        .map_err(|e| CoreError::new("corruptData", format!("Unable to open gzip stream: {e}")))?;
    if gz_meta.len() > MAX_COMPRESSED_BYTES {
        return Err(CoreError::new(
            "compressedTooLarge",
            gz_meta.len().to_string(),
        ));
    }

    let parent = output_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)
        .map_err(|e| CoreError::new("sqliteError", format!("Cannot create output dir: {e}")))?;

    let tmp_name = format!(
        ".{}.{}.tmp.sqlite",
        output_path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("imdb_ratings"),
        unique_id_hex()
    );
    let tmp_path = parent.join(tmp_name);
    let mut cleanup = TempSqliteCleanup::new(tmp_path.clone());

    let conn = Connection::open_with_flags(
        &tmp_path,
        OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_CREATE
            | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| CoreError::new("sqliteError", format!("Cannot open build database: {e}")))?;

    conn.execute_batch(
        "PRAGMA journal_mode=OFF;
         PRAGMA synchronous=OFF;
         CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
         CREATE TABLE imdb_ratings (tconst TEXT PRIMARY KEY, rating REAL NOT NULL, votes INTEGER NOT NULL);
         BEGIN TRANSACTION;",
    )
    .map_err(|e| CoreError::new("sqliteError", format!("Failed initializing build schema: {e}")))?;

    let (valid_rows, bytes_compressed, bytes_inflated) = {
        let mut insert_stmt = conn
            .prepare(
                "INSERT OR REPLACE INTO imdb_ratings (tconst, rating, votes) VALUES (?1, ?2, ?3);",
            )
            .map_err(|e| CoreError::new("sqliteError", format!("Failed preparing insert: {e}")))?;

        let file = File::open(gz_path).map_err(|e| {
            CoreError::new("corruptData", format!("Unable to open gzip stream: {e}"))
        })?;
        let counting = CountingReader {
            inner: file,
            bytes_read: 0,
        };
        let mut decoder = MultiGzDecoder::new(BufReader::new(counting));
        let mut chunk = vec![0u8; 64 * 1024];
        let mut line_buf: Vec<u8> = Vec::with_capacity(256);
        let mut inflated_bytes: u64 = 0;
        let mut saw_header = false;
        let mut valid_rows: usize = 0;
        let mut malformed_rows: usize = 0;

        loop {
            let n = match decoder.read(&mut chunk) {
                Ok(n) => n,
                Err(err) => {
                    let msg = err.to_string();
                    if let Some(rest) = msg.strip_prefix("compressedTooLarge:") {
                        return Err(CoreError::new("compressedTooLarge", rest.to_string()));
                    }
                    return Err(CoreError::new(
                        "corruptData",
                        format!("gzip decompression failed: {msg}"),
                    ));
                }
            };
            if n == 0 {
                break;
            }
            inflated_bytes = inflated_bytes.saturating_add(n as u64);
            if inflated_bytes > MAX_INFLATED_BYTES {
                return Err(CoreError::new(
                    "inflatedTooLarge",
                    inflated_bytes.to_string(),
                ));
            }
            for &byte in &chunk[..n] {
                if byte == b'\n' {
                    process_line(
                        &line_buf,
                        &mut saw_header,
                        &mut valid_rows,
                        &mut malformed_rows,
                        &mut insert_stmt,
                    )?;
                    line_buf.clear();
                } else {
                    line_buf.push(byte);
                    if line_buf.len() > MAX_LINE_BYTES {
                        return Err(CoreError::new("lineTooLong", line_buf.len().to_string()));
                    }
                }
            }
        }
        if !line_buf.is_empty() {
            process_line(
                &line_buf,
                &mut saw_header,
                &mut valid_rows,
                &mut malformed_rows,
                &mut insert_stmt,
            )?;
        }
        if !saw_header {
            return Err(CoreError::new("invalidHeader", "<missing>"));
        }
        if malformed_rows > 0
            && (valid_rows == 0 || (malformed_rows as u128) * 10_000 > (valid_rows as u128))
        {
            return Err(CoreError::new(
                "corruptData",
                format!("Too many malformed rows ({malformed_rows} bad / {valid_rows} good)."),
            ));
        }
        if valid_rows < min_rows {
            return Err(CoreError::new(
                "rowFloorNotMet",
                format!("{valid_rows}:{min_rows}"),
            ));
        }
        let compressed = decoder.into_inner().into_inner().bytes_read;
        (valid_rows, compressed, inflated_bytes)
    };

    conn.execute_batch("COMMIT;")
        .map_err(|e| CoreError::new("sqliteError", format!("Commit failed: {e}")))?;

    write_metadata(&conn, metadata, valid_rows)?;
    verify_integrity(&conn)?;

    conn.close()
        .map_err(|(_, e)| CoreError::new("sqliteError", format!("Failed closing build DB: {e}")))?;

    before_rename()?;

    fs::rename(&tmp_path, output_path)
        .map_err(|e| CoreError::new("sqliteError", format!("Atomic rename failed: {e}")))?;
    cleanup.disarm();

    Ok(ImportOutcome {
        row_count: valid_rows,
        bytes_compressed,
        bytes_inflated,
    })
}

fn process_line(
    raw: &[u8],
    saw_header: &mut bool,
    valid_rows: &mut usize,
    malformed_rows: &mut usize,
    insert_stmt: &mut rusqlite::Statement<'_>,
) -> Result<(), CoreError> {
    let slice = raw.strip_suffix(b"\r").unwrap_or(raw);
    if slice.is_empty() {
        if !*saw_header {
            return Err(CoreError::new("invalidHeader", "<empty>"));
        }
        return Ok(());
    }
    let line = std::str::from_utf8(slice)
        .map_err(|_| CoreError::new("corruptData", "Non-UTF8 line in dataset."))?;
    if !*saw_header {
        if line != EXPECTED_HEADER {
            let prefix: String = line.chars().take(64).collect();
            return Err(CoreError::new("invalidHeader", prefix));
        }
        *saw_header = true;
        return Ok(());
    }
    let Some((tconst, rating, votes)) = parse_row(line) else {
        *malformed_rows += 1;
        return Ok(());
    };
    *valid_rows += 1;
    if *valid_rows > MAX_ROWS {
        return Err(CoreError::new("tooManyRows", valid_rows.to_string()));
    }
    insert_stmt
        .execute(params![tconst, rating, votes])
        .map_err(|e| {
            CoreError::new(
                "sqliteError",
                format!("Insert failed for row {}: {e}", *valid_rows),
            )
        })?;
    Ok(())
}

fn parse_row(line: &str) -> Option<(String, f64, i64)> {
    let mut cols = line.split('\t');
    let raw_id = cols.next()?;
    let rating_str = cols.next()?;
    let votes_str = cols.next()?;
    if cols.next().is_some() {
        return None;
    }
    let tconst = extract_exact_imdb_id(raw_id, true)?;
    let rating: f64 = rating_str.parse().ok()?;
    if !rating.is_finite() || !(0.0..=10.0).contains(&rating) {
        return None;
    }
    if votes_str.is_empty() || !votes_str.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let votes: i64 = votes_str.parse().ok()?;
    if votes < 0 {
        return None;
    }
    Some((tconst, rating, votes))
}

fn write_metadata(
    conn: &Connection,
    metadata: &ImportMetadata,
    row_count: usize,
) -> Result<(), CoreError> {
    let stamp = metadata
        .imported_at
        .clone()
        .unwrap_or_else(current_utc_iso8601);
    let mut pairs: Vec<(&str, String)> = vec![
        ("schema_version", "1".to_string()),
        ("row_count", row_count.to_string()),
        ("imported_at", stamp.clone()),
        ("last_checked_at", stamp),
    ];
    if let Some(ref v) = metadata.run_date {
        pairs.push(("run_date", v.clone()));
    }
    if let Some(ref v) = metadata.etag {
        pairs.push(("etag", v.clone()));
    }
    if let Some(ref v) = metadata.last_modified {
        pairs.push(("last_modified", v.clone()));
    }
    let mut stmt = conn
        .prepare("INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2);")
        .map_err(|e| CoreError::new("sqliteError", format!("Meta insert prepare failed: {e}")))?;
    for (k, v) in pairs {
        stmt.execute(params![k, v]).map_err(|e| {
            CoreError::new("sqliteError", format!("Meta insert failed for {k}: {e}"))
        })?;
    }
    Ok(())
}

fn verify_integrity(conn: &Connection) -> Result<(), CoreError> {
    let result: String = conn
        .query_row("PRAGMA integrity_check;", [], |row| row.get(0))
        .map_err(|e| CoreError::new("integrityCheckFailed", format!("query failed: {e}")))?;
    if result != "ok" {
        return Err(CoreError::new("integrityCheckFailed", result));
    }
    Ok(())
}
