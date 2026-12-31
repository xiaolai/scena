use std::fs::{self, File};
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};

use flate2::write::GzEncoder;
use flate2::Compression;
use scena_core::ffi::{
    spina_buf_free, spina_kernel_abi_version, spina_kernel_close, spina_kernel_dispatch,
    spina_kernel_open, SpinaBuf, SpinaKernelHandle,
};
use serde_json::{json, Value};

fn temp_dir(prefix: &str) -> PathBuf {
    static SEQ: AtomicU64 = AtomicU64::new(1);
    let id = SEQ.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "scena-core-p1b-{prefix}-{}-{id}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("mkdir temp dir");
    dir
}

struct Kernel {
    handle: *mut SpinaKernelHandle,
}

impl Kernel {
    fn new() -> Self {
        assert_eq!(spina_kernel_abi_version(), 1);
        let mut handle: *mut SpinaKernelHandle = std::ptr::null_mut();
        let mut out = SpinaBuf {
            ptr: std::ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        let rc = unsafe { spina_kernel_open(std::ptr::null(), 0, &mut handle, &mut out) };
        assert_eq!(rc, 0);
        unsafe { spina_buf_free(out) };
        Self { handle }
    }

    fn call(&self, op: &str, payload: Value) -> (i32, Value) {
        let cmd = serde_json::to_vec(&json!({ "op": op, "payload": payload })).unwrap();
        let mut out = SpinaBuf {
            ptr: std::ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        let rc = unsafe { spina_kernel_dispatch(self.handle, cmd.as_ptr(), cmd.len(), &mut out) };
        let slice = unsafe { std::slice::from_raw_parts(out.ptr, out.len) };
        let parsed: Value = serde_json::from_slice(slice).expect("valid JSON envelope");
        unsafe { spina_buf_free(out) };
        (rc, parsed)
    }

    fn ok(&self, op: &str, payload: Value) -> Value {
        let (rc, v) = self.call(op, payload);
        assert_eq!(rc, 0, "op {op} failed: {v}");
        assert_eq!(v["ok"], true, "op {op} not ok: {v}");
        v["data"].clone()
    }
}

impl Drop for Kernel {
    fn drop(&mut self) {
        unsafe { spina_kernel_close(self.handle) };
    }
}

fn write_gz(path: &PathBuf, content: &[u8]) {
    let f = File::create(path).unwrap();
    let mut enc = GzEncoder::new(f, Compression::default());
    enc.write_all(content).unwrap();
    enc.finish().unwrap();
}

#[test]
fn imdb_import_multi_member_lookup_status_and_update() {
    let dir = temp_dir("imdb-ok");
    let gz = dir.join("ratings.tsv.gz");
    let db = dir.join("imdb_ratings.sqlite");
    let mut member1 = Vec::new();
    {
        let mut enc = GzEncoder::new(&mut member1, Compression::default());
        enc.write_all(b"tconst\taverageRating\tnumVotes\ntt1375666\t8.8\t2600000\n")
            .unwrap();
        enc.finish().unwrap();
    }
    let mut member2 = Vec::new();
    {
        let mut enc = GzEncoder::new(&mut member2, Compression::default());
        enc.write_all(b"tt0118694\t8.1\t175000\ntt7605074\t5.9\t38000\n")
            .unwrap();
        enc.finish().unwrap();
    }
    member1.extend_from_slice(&member2);
    fs::write(&gz, &member1).unwrap();

    let k = Kernel::new();
    let imported = k.ok(
        "ratings_imdb.import_gzip",
        json!({
            "gzPath": gz.to_string_lossy(), "outputPath": db.to_string_lossy(),
            "runDate": "2026-12-29", "etag": "\"v1\"",
            "importedAt": "2026-12-29T01:00:00Z", "minRows": 3
        }),
    );
    assert_eq!(imported["rowCount"], 3);
    assert_eq!(
        k.ok(
            "ratings_imdb.lookup",
            json!({ "dbPath": db.to_string_lossy(), "tconst": "tt1375666" })
        )["record"]["rating"],
        8.8
    );
    assert_eq!(k.ok("ratings_imdb.lookup", json!({ "dbPath": db.to_string_lossy(), "tconst": "https://www.imdb.com/title/tt0118694/" }))["record"]["tconst"], "tt0118694");
    assert_eq!(
        k.ok(
            "ratings_imdb.lookup",
            json!({ "dbPath": db.to_string_lossy(), "tconst": "tt9999999" })
        )["found"],
        false
    );
    assert_eq!(
        k.ok(
            "ratings_imdb.status",
            json!({ "dbPath": db.to_string_lossy() })
        )["etag"],
        "\"v1\""
    );
    k.ok(
        "ratings_imdb.update_last_checked",
        json!({ "dbPath": db.to_string_lossy(), "timestamp": "2026-12-29T12:34:56Z" }),
    );
    assert_eq!(
        k.ok(
            "ratings_imdb.status",
            json!({ "dbPath": db.to_string_lossy() })
        )["lastCheckedAt"],
        "2026-12-29T12:34:56Z"
    );
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn imdb_import_rejects_bad_header_bad_ratio_and_row_floor() {
    let dir = temp_dir("imdb-err");
    let k = Kernel::new();
    let bad_header = dir.join("bad_header.gz");
    write_gz(&bad_header, b"wrong\theader\there\ntt1375666\t8.8\t100\n");
    let (rc, res) = k.call("ratings_imdb.import_gzip", json!({ "gzPath": bad_header.to_string_lossy(), "outputPath": dir.join("o1.sqlite").to_string_lossy(), "minRows": 1 }));
    assert_ne!(rc, 0);
    assert_eq!(res["code"], "invalidHeader");
    assert_eq!(res["message"], "wrong\theader\there");

    let bad_ratio = dir.join("bad_ratio.gz");
    write_gz(
        &bad_ratio,
        b"tconst\taverageRating\tnumVotes\ntt1375666\t8.8\t100\nbadrow\t99\t-1\n",
    );
    let (rc, res) = k.call("ratings_imdb.import_gzip", json!({ "gzPath": bad_ratio.to_string_lossy(), "outputPath": dir.join("o2.sqlite").to_string_lossy(), "minRows": 1 }));
    assert_ne!(rc, 0);
    assert_eq!(res["code"], "corruptData");
    assert!(!dir.join("o2.sqlite").exists());

    let floor_gz = dir.join("floor.gz");
    write_gz(
        &floor_gz,
        b"tconst\taverageRating\tnumVotes\ntt1375666\t8.8\t100\n",
    );
    let (rc, res) = k.call("ratings_imdb.import_gzip", json!({ "gzPath": floor_gz.to_string_lossy(), "outputPath": dir.join("o3.sqlite").to_string_lossy(), "minRows": 5 }));
    assert_ne!(rc, 0);
    assert_eq!(res["code"], "rowFloorNotMet");
    assert_eq!(res["message"], "1:5");
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn ratings_cache_migration_crud_and_pin_preservation() {
    let dir = temp_dir("cache-v1-v2");
    let db = dir.join("ratings_cache.sqlite");
    let k = Kernel::new();
    k.ok(
        "ratings_cache.seed_v1_schema",
        json!({
            "dbPath": db.to_string_lossy(), "userVersion": 1,
            "pins": [{ "subjectKey": "file:/movies/ray.mkv", "imdbId": "tt18270542", "doubanId": "123456", "doubanScore": 7.8, "doubanVotes": 1000, "lockedAtEpoch": 1000 }],
            "idMaps": [{ "normKey": "movie|ray gunn|0", "imdbId": "tt18270542", "source": "imdb_suggest", "confidence": 0.9, "fetchedAtEpoch": 1000, "expiresAtEpoch": 9_999_999_999i64 }],
            "douban": [{ "normKey": "movie|ray gunn|0", "doubanId": "123456", "title": "Ray Gunn", "rating": 7.8, "votes": 1000, "source": "api", "status": "hit", "fetchedAtEpoch": 1000, "expiresAtEpoch": 9_999_999_999i64 }],
            "tmdb": [{ "cacheKey": "tmdb:1", "payloadJson": "{\"ok\":true}", "fetchedAtEpoch": 1000, "expiresAtEpoch": 9_999_999_999i64 }]
        }),
    );
    let opened = k.ok(
        "ratings_cache.open",
        json!({ "dbPath": db.to_string_lossy() }),
    );
    assert!(opened["lastError"].is_null());
    assert_eq!(opened["userVersion"], 2);
    let hid = opened["handleId"].as_str().unwrap().to_string();
    assert_eq!(
        k.ok(
            "ratings_cache.get_pin",
            json!({ "handleId": hid, "subjectKey": "file:/movies/ray.mkv" })
        )["pin"]["imdbId"],
        "tt18270542"
    );

    k.ok("ratings_cache.put_id_map", json!({ "handleId": hid, "normKey": "movie|ray gunn|0", "imdbId": "tt18270542", "tmdbId": 99, "source": "imdb_suggest", "confidence": 0.9, "fetchedAtEpoch": 1000, "expiresAtEpoch": 5000, "posterUrl": "https://m.media-amazon.com/images/M/ray.jpg" }));
    k.ok("ratings_cache.put_id_map", json!({ "handleId": hid, "normKey": "movie|ray gunn|0", "imdbId": "tt18270542", "tmdbId": 100, "source": "tmdb", "confidence": 0.95, "fetchedAtEpoch": 1000, "expiresAtEpoch": 5000, "posterUrl": "http://insecure.example.com/bad.jpg" }));
    let m = k.ok(
        "ratings_cache.get_id_map",
        json!({ "handleId": hid, "normKey": "movie|ray gunn|0", "nowEpoch": 2000 }),
    );
    assert_eq!(
        m["entry"]["posterUrl"],
        "https://m.media-amazon.com/images/M/ray.jpg"
    );
    assert_eq!(m["entry"]["tmdbId"], 100);

    k.ok("ratings_cache.put_tmdb", json!({ "handleId": hid, "cacheKey": "tmdb:old", "payloadJson": "{}", "fetchedAtEpoch": 10, "expiresAtEpoch": 50 }));
    assert_eq!(
        k.ok(
            "ratings_cache.clear_expired",
            json!({ "handleId": hid, "nowEpoch": 2000 })
        )["deleted"]["tmdbCache"],
        1
    );
    assert_eq!(
        k.ok(
            "ratings_cache.get_tmdb",
            json!({ "handleId": hid, "cacheKey": "tmdb:1", "nowEpoch": 2000 })
        )["payloadJson"],
        "{\"ok\":true}"
    );

    k.ok(
        "ratings_cache.clear_caches_preserving_pins",
        json!({ "handleId": hid }),
    );
    assert!(k.ok(
        "ratings_cache.get_tmdb",
        json!({ "handleId": hid, "cacheKey": "tmdb:1", "nowEpoch": 2000 })
    )["payloadJson"]
        .is_null());
    assert_eq!(
        k.ok("ratings_cache.list_pins", json!({ "handleId": hid }))["pins"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    k.ok(
        "ratings_cache.delete_pin",
        json!({ "handleId": hid, "subjectKey": "file:/movies/ray.mkv" }),
    );
    assert!(
        k.ok("ratings_cache.list_pins", json!({ "handleId": hid }))["pins"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    k.ok("ratings_cache.close", json!({ "handleId": hid }));
    assert_eq!(
        k.ok(
            "ratings_cache.user_version",
            json!({ "dbPath": db.to_string_lossy() })
        )["userVersion"],
        2
    );
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn ratings_cache_busy_lock_never_wipes_and_corrupt_backup_is_atomic() {
    let dir = temp_dir("cache-lock");
    let db = dir.join("ratings_cache.sqlite");
    let k = Kernel::new();
    let h1 = k.ok(
        "ratings_cache.open",
        json!({ "dbPath": db.to_string_lossy() }),
    )["handleId"]
        .as_str()
        .unwrap()
        .to_string();
    k.ok("ratings_cache.put_pin", json!({ "handleId": h1, "subjectKey": "file:/keep.mp4", "imdbId": "tt1375666", "lockedAtEpoch": 1234 }));
    k.ok("ratings_cache.close", json!({ "handleId": h1 }));

    let lock_id = k.ok(
        "ratings_cache.hold_exclusive_lock",
        json!({ "dbPath": db.to_string_lossy() }),
    )["lockId"]
        .as_str()
        .unwrap()
        .to_string();
    let busy = k.ok(
        "ratings_cache.open",
        json!({ "dbPath": db.to_string_lossy() }),
    );
    assert!(busy["handleId"].is_null());
    assert!(busy["lastError"]
        .as_str()
        .unwrap()
        .contains("non-corruption error (5)"));
    assert!(!fs::read_dir(&dir)
        .unwrap()
        .filter_map(|e| e.ok())
        .any(|e| e.file_name().to_string_lossy().contains("corrupt.")));

    k.ok("ratings_cache.release_lock", json!({ "lockId": lock_id }));
    let h2 = k.ok(
        "ratings_cache.open",
        json!({ "dbPath": db.to_string_lossy() }),
    )["handleId"]
        .as_str()
        .unwrap()
        .to_string();
    assert_eq!(
        k.ok(
            "ratings_cache.get_pin",
            json!({ "handleId": h2, "subjectKey": "file:/keep.mp4" })
        )["pin"]["imdbId"],
        "tt1375666"
    );
    k.ok("ratings_cache.close", json!({ "handleId": h2 }));

    let cdir = temp_dir("cache-corrupt");
    let cdb = cdir.join("ratings_cache.sqlite");
    fs::write(&cdb, b"NOT SQLITE").unwrap();
    fs::write(format!("{}-wal", cdb.to_string_lossy()), b"WAL").unwrap();
    fs::write(format!("{}-shm", cdb.to_string_lossy()), b"SHM").unwrap();
    let rec = k.ok(
        "ratings_cache.open",
        json!({ "dbPath": cdb.to_string_lossy() }),
    );
    let names: Vec<String> = fs::read_dir(&cdir)
        .unwrap()
        .filter_map(|e| e.ok().map(|x| x.file_name().to_string_lossy().into_owned()))
        .collect();
    assert!(names
        .iter()
        .any(|n| n.contains("corrupt.") && n.ends_with(".sqlite")));
    assert!(names
        .iter()
        .any(|n| n.contains("corrupt.") && n.ends_with(".sqlite-wal")));
    assert!(names
        .iter()
        .any(|n| n.contains("corrupt.") && n.ends_with(".sqlite-shm")));
    k.ok(
        "ratings_cache.close",
        json!({ "handleId": rec["handleId"] }),
    );

    let fdir = temp_dir("cache-backup-fail");
    let fdb = fdir.join("ratings_cache.sqlite");
    let fwal = PathBuf::from(format!("{}-wal", fdb.to_string_lossy()));
    fs::write(&fdb, b"ORIG_DB").unwrap();
    fs::write(&fwal, b"ORIG_WAL").unwrap();
    let base = fdir.join("ratings_cache.corrupt.collision.sqlite");
    fs::write(format!("{}-wal", base.to_string_lossy()), b"BLOCKER").unwrap();
    let (rc, _) = k.call(
        "ratings_cache.backup_corrupt_files",
        json!({ "dbPath": fdb.to_string_lossy(), "backupBase": base.to_string_lossy() }),
    );
    assert_ne!(rc, 0);
    assert!(!base.exists());
    assert_eq!(fs::read(&fdb).unwrap(), b"ORIG_DB");
    assert_eq!(fs::read(&fwal).unwrap(), b"ORIG_WAL");

    let _ = fs::remove_dir_all(&dir);
    let _ = fs::remove_dir_all(&cdir);
    let _ = fs::remove_dir_all(&fdir);
}

#[test]
fn watch_history_domain_provenance_hidden_and_atomic_persistence() {
    let dir = temp_dir("watch-history");
    let k = Kernel::new();
    let url_id = k.ok(
        "watch_history.canonical_entry_id",
        json!({ "kind": "url", "url": "HTTPS://Example.COM/watch?utm_source=x&b=2&a=1#frag" }),
    );
    assert_eq!(url_id["entryId"], "url:https://example.com/watch?a=1&b=2");

    let hidden_dir = dir.join("private");
    fs::create_dir_all(&hidden_dir).unwrap();
    assert_eq!(k.ok("watch_history.is_path_hidden", json!({ "path": hidden_dir.join("secret/movie.mp4").to_string_lossy(), "hiddenFolders": [hidden_dir.to_string_lossy()] }))["hidden"], true);
    assert_eq!(
        k.ok(
            "watch_history.provenance_rank",
            json!({ "artworkPathOrURL": "poster_abc.png", "isIncoming": false })
        )["rank"],
        60
    );
    let rejected = k.ok("watch_history.merge_cover", json!({ "existingArtwork": "poster_abc.png", "incomingArtwork": "snap_123.png", "incomingProvenance": "snapshot" }));
    assert_eq!(rejected["accepted"], false);
    assert_eq!(rejected["artworkPathOrUrl"], "poster_abc.png");

    let doc_path = dir.join("watch-history.json");
    k.ok(
        "watch_history.save_atomic",
        json!({
            "filePath": doc_path.to_string_lossy(),
            "document": {
                "schemaVersion": 1, "isHistoryPaused": false, "hiddenFolderPaths": [hidden_dir.to_string_lossy()],
                "entries": [
                    { "id": format!("file:{}", hidden_dir.join("bad.mp4").to_string_lossy()), "sourcePluginID": "com.scenaplayer.plugin.library", "sourceKind": "local", "title": "Hidden", "resumeTarget": hidden_dir.join("bad.mp4").to_string_lossy(), "artworkPathOrURL": "secret.png", "lastWatchedAt": "2026-12-29T01:00:00Z", "playCount": 1, "isCompleted": false },
                    { "id": "channel:com.scenaplayer.plugin.netflix:1", "sourcePluginID": "com.scenaplayer.plugin.netflix", "sourceKind": "webChannel", "title": "Ray Gunn", "resumeTarget": "https://www.netflix.com/watch/1", "artworkPathOrURL": "poster_ray.png", "coverProvenance": "official_poster", "lastWatchedAt": "2026-12-29T02:00:00Z", "playCount": 2, "isCompleted": false }
                ]
            }
        }),
    );
    let loaded = k.ok(
        "watch_history.load",
        json!({ "filePath": doc_path.to_string_lossy() }),
    );
    assert_eq!(loaded["corrupt"], false);
    assert_eq!(loaded["didMutate"], true);
    assert_eq!(loaded["purgedArtwork"], json!(["secret.png"]));
    assert_eq!(loaded["document"]["entries"].as_array().unwrap().len(), 1);
    assert_eq!(
        loaded["document"]["entries"][0]["artworkPathOrURL"],
        "poster_ray.png"
    );

    fs::write(&doc_path, b"{not json").unwrap();
    let corrupt = k.ok(
        "watch_history.load",
        json!({ "filePath": doc_path.to_string_lossy() }),
    );
    assert_eq!(corrupt["corrupt"], true);
    assert_eq!(corrupt["backupSucceeded"], true);
    assert_eq!(corrupt["document"]["isHistoryPaused"], true);

    // Incomplete JSON documents ({} or missing hiddenFolderPaths) must also fail closed.
    for incomplete in [
        b"{}".as_slice(),
        b"{\"schemaVersion\":1,\"isHistoryPaused\":false,\"entries\":[]}".as_slice(),
    ] {
        fs::write(&doc_path, incomplete).unwrap();
        let res = k.ok(
            "watch_history.load",
            json!({ "filePath": doc_path.to_string_lossy() }),
        );
        assert_eq!(res["corrupt"], true);
        assert_eq!(res["backupSucceeded"], true);
        assert_eq!(res["document"]["isHistoryPaused"], true);
    }

    // Missing file still initializes a healthy empty default document.
    let missing_path = dir.join("fresh-missing.json");
    let fresh = k.ok(
        "watch_history.load",
        json!({ "filePath": missing_path.to_string_lossy() }),
    );
    assert_eq!(fresh["exists"], false);
    assert_eq!(fresh["corrupt"], false);
    assert_eq!(fresh["document"]["isHistoryPaused"], false);

    // Non-NotFound read errors (e.g. ENOTDIR / PermissionDenied) must fail closed without backup.
    let blocker_file = dir.join("not-a-dir");
    fs::write(&blocker_file, b"x").unwrap();
    let unreadable = k.ok(
        "watch_history.load",
        json!({ "filePath": blocker_file.join("watch-history.json").to_string_lossy() }),
    );
    assert_eq!(unreadable["exists"], true);
    assert_eq!(unreadable["corrupt"], true);
    assert_eq!(unreadable["backupSucceeded"], false);
    assert_eq!(unreadable["document"]["isHistoryPaused"], true);
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn extra_edge_cases_future_schema_trailing_garbage_and_overlong_line() {
    let dir = temp_dir("edge");
    let k = Kernel::new();

    // Future schema v99 opens read-only and rejects writes.
    let fdb = dir.join("future.sqlite");
    k.ok(
        "ratings_cache.seed_v1_schema",
        json!({
            "dbPath": fdb.to_string_lossy(),
            "userVersion": 99,
            "pins": [{ "subjectKey": "keep", "imdbId": "tt1375666", "lockedAtEpoch": 100 }]
        }),
    );
    let ro = k.ok(
        "ratings_cache.open",
        json!({ "dbPath": fdb.to_string_lossy() }),
    );
    assert_eq!(ro["readOnlyNewerSchema"], true);
    let rh = ro["handleId"].as_str().unwrap().to_string();
    assert_eq!(
        k.ok(
            "ratings_cache.get_pin",
            json!({ "handleId": rh, "subjectKey": "keep" })
        )["pin"]["imdbId"],
        "tt1375666"
    );
    let (rc, err) = k.call(
        "ratings_cache.put_pin",
        json!({ "handleId": rh, "subjectKey": "x", "imdbId": "tt0000001", "lockedAtEpoch": 1 }),
    );
    assert_ne!(rc, 0);
    assert_eq!(err["code"], "readOnlySchema");
    k.ok("ratings_cache.close", json!({ "handleId": rh }));

    // Trailing garbage after valid gzip member fails cleanly.
    let trail_gz = dir.join("trailing.gz");
    let mut buf = Vec::new();
    {
        let mut enc = GzEncoder::new(&mut buf, Compression::default());
        enc.write_all(b"tconst\taverageRating\tnumVotes\ntt1375666\t8.8\t100\n")
            .unwrap();
        enc.finish().unwrap();
    }
    buf.extend_from_slice(b"NOT_GZIP_TRAILING_GARBAGE");
    fs::write(&trail_gz, &buf).unwrap();
    let (rc, err) = k.call("ratings_imdb.import_gzip", json!({ "gzPath": trail_gz.to_string_lossy(), "outputPath": dir.join("trail.sqlite").to_string_lossy(), "minRows": 1 }));
    assert_ne!(rc, 0);
    assert_eq!(err["code"], "corruptData");
    assert!(!dir.join("trail.sqlite").exists());

    // Overlong line (> 4096 bytes) fails with lineTooLong.
    let long_gz = dir.join("long.gz");
    let long_line = format!("tconst\taverageRating\tnumVotes\n{}\n", "a".repeat(4100));
    write_gz(&long_gz, long_line.as_bytes());
    let (rc, err) = k.call("ratings_imdb.import_gzip", json!({ "gzPath": long_gz.to_string_lossy(), "outputPath": dir.join("long.sqlite").to_string_lossy(), "minRows": 1 }));
    assert_ne!(rc, 0);
    assert_eq!(err["code"], "lineTooLong");

    // Atomic replacement refreshes cached reader inode immediately.
    let g1 = dir.join("g1.gz");
    let g2 = dir.join("g2.gz");
    let live = dir.join("live.sqlite");
    write_gz(
        &g1,
        b"tconst\taverageRating\tnumVotes\ntt1375666\t8.8\t100\n",
    );
    write_gz(
        &g2,
        b"tconst\taverageRating\tnumVotes\ntt1375666\t9.1\t200\n",
    );
    k.ok("ratings_imdb.import_gzip", json!({ "gzPath": g1.to_string_lossy(), "outputPath": live.to_string_lossy(), "minRows": 1 }));
    assert_eq!(
        k.ok(
            "ratings_imdb.lookup",
            json!({ "dbPath": live.to_string_lossy(), "tconst": "tt1375666" })
        )["record"]["rating"],
        8.8
    );
    k.ok("ratings_imdb.import_gzip", json!({ "gzPath": g2.to_string_lossy(), "outputPath": live.to_string_lossy(), "minRows": 1 }));
    assert_eq!(
        k.ok(
            "ratings_imdb.lookup",
            json!({ "dbPath": live.to_string_lossy(), "tconst": "tt1375666" })
        )["record"]["rating"],
        9.1
    );
    k.ok(
        "ratings_imdb.close",
        json!({ "dbPath": live.to_string_lossy() }),
    );

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn watch_history_windows_hidden_folder_matching() {
    let k = Kernel::new();

    let hidden_exact = k.ok(
        "watch_history.is_path_hidden",
        json!({
            "path": r"C:\Media\Private\movie.mp4",
            "hiddenFolders": [r"C:\Media\Private"]
        }),
    );
    assert_eq!(hidden_exact["hidden"], true);

    let hidden_drive_case = k.ok(
        "watch_history.is_path_hidden",
        json!({
            "path": r"C:\Media\Private\Sub\clip.mkv",
            "hiddenFolders": ["c:/Media/Private/"]
        }),
    );
    assert_eq!(hidden_drive_case["hidden"], true);

    let sibling = k.ok(
        "watch_history.is_path_hidden",
        json!({
            "path": r"C:\Media\Private2\movie.mp4",
            "hiddenFolders": [r"C:\Media\Private"]
        }),
    );
    assert_eq!(sibling["hidden"], false);

    let drive_root = k.ok(
        "watch_history.is_path_hidden",
        json!({
            "path": r"D:\Archive\film.mp4",
            "hiddenFolders": [r"d:\"]
        }),
    );
    assert_eq!(drive_root["hidden"], true);

    let full_case_insensitive = k.ok(
        "watch_history.is_path_hidden",
        json!({
            "path": r"D:\Media\Private\movie.mp4",
            "hiddenFolders": [r"d:\media\private"]
        }),
    );
    assert_eq!(full_case_insensitive["hidden"], true);

    let unc_case_insensitive = k.ok(
        "watch_history.is_path_hidden",
        json!({
            "path": r"\\NAS\Media\Private\show.mkv",
            "hiddenFolders": [r"\\nas\media\private"]
        }),
    );
    assert_eq!(unc_case_insensitive["hidden"], true);
}

#[test]
fn imdb_status_surfaces_corrupt_and_missing_honestly() {
    let dir = temp_dir("imdb-status-err");
    let k = Kernel::new();

    let missing = dir.join("does_not_exist.sqlite");
    let missing_res = k.ok(
        "ratings_imdb.status",
        json!({ "dbPath": missing.to_string_lossy() }),
    );
    assert_eq!(missing_res["exists"], false);
    assert_eq!(missing_res["fileSizeBytes"], 0);

    let corrupt = dir.join("corrupt.sqlite");
    fs::write(&corrupt, b"NOT A SQLITE DATABASE").unwrap();
    let (rc, corrupt_res) = k.call(
        "ratings_imdb.status",
        json!({ "dbPath": corrupt.to_string_lossy() }),
    );
    assert_ne!(rc, 0, "corrupt DB status must error, got {corrupt_res}");
    assert_eq!(corrupt_res["ok"], false);
    assert_eq!(corrupt_res["code"], "sqliteError");

    let as_dir = dir.join("subdir");
    fs::create_dir_all(&as_dir).unwrap();
    let (rc, dir_res) = k.call(
        "ratings_imdb.status",
        json!({ "dbPath": as_dir.to_string_lossy() }),
    );
    assert_ne!(rc, 0, "directory path status must error, got {dir_res}");
    assert_eq!(dir_res["ok"], false);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn watch_history_refuses_to_downgrade_future_schema() {
    let dir = temp_dir("watch-history-future");
    let k = Kernel::new();
    let doc_path = dir.join("watch-history.json");
    let future_payload = json!({
        "schemaVersion": 99,
        "isHistoryPaused": false,
        "hiddenFolderPaths": [],
        "entries": [
            {
                "id": "url:https://example.com/future",
                "sourcePluginID": "com.example.plugin",
                "sourceKind": "url",
                "title": "Future Entry",
                "resumeTarget": "https://example.com/future",
                "lastWatchedAt": "2027-01-01T00:00:00Z",
                "playCount": 1,
                "isCompleted": false
            }
        ]
    });
    fs::write(
        &doc_path,
        serde_json::to_vec_pretty(&future_payload).unwrap(),
    )
    .unwrap();

    let loaded = k.ok(
        "watch_history.load",
        json!({ "filePath": doc_path.to_string_lossy() }),
    );
    assert_eq!(loaded["exists"], true);
    assert_eq!(loaded["corrupt"], false);
    assert_eq!(loaded["unsupportedFutureSchema"], true);
    assert_eq!(loaded["didMutate"], false);
    assert_eq!(loaded["document"]["isHistoryPaused"], true);
    assert_eq!(loaded["document"]["schemaVersion"], 99);

    let (rc, err) = k.call(
        "watch_history.save_atomic",
        json!({
            "filePath": doc_path.to_string_lossy(),
            "document": {
                "schemaVersion": 1,
                "isHistoryPaused": false,
                "hiddenFolderPaths": [],
                "entries": []
            }
        }),
    );
    assert_ne!(rc, 0);
    assert_eq!(err["code"], "unsupportedSchemaVersion");
    let on_disk: Value = serde_json::from_slice(&fs::read(&doc_path).unwrap()).unwrap();
    assert_eq!(on_disk["schemaVersion"], 99);

    let (rc2, err2) = k.call(
        "watch_history.save_atomic",
        json!({
            "filePath": dir.join("new-future.json").to_string_lossy(),
            "document": future_payload
        }),
    );
    assert_ne!(rc2, 0);
    assert_eq!(err2["code"], "unsupportedSchemaVersion");

    // Existing corrupt/invalid JSON must fail closed rather than being silently overwritten.
    let corrupt_path = dir.join("corrupt-existing.json");
    fs::write(&corrupt_path, b"{broken").unwrap();
    let (rc3, err3) = k.call(
        "watch_history.save_atomic",
        json!({
            "filePath": corrupt_path.to_string_lossy(),
            "document": {
                "schemaVersion": 1,
                "isHistoryPaused": false,
                "hiddenFolderPaths": [],
                "entries": []
            }
        }),
    );
    assert_ne!(rc3, 0);
    assert_eq!(err3["code"], "corruptExistingHistory");
    assert_eq!(fs::read(&corrupt_path).unwrap(), b"{broken");

    let future_min_path = dir.join("watch-history-v99-min.json");
    let future_min_payload = json!({
        "schemaVersion": 99,
        "futureField": "keep"
    });
    fs::write(
        &future_min_path,
        serde_json::to_vec_pretty(&future_min_payload).unwrap(),
    )
    .unwrap();
    let loaded_min = k.ok(
        "watch_history.load",
        json!({ "filePath": future_min_path.to_string_lossy() }),
    );
    assert_eq!(loaded_min["exists"], true);
    assert_eq!(loaded_min["corrupt"], false);
    assert_eq!(loaded_min["unsupportedFutureSchema"], true);
    assert_eq!(loaded_min["document"]["schemaVersion"], 99);
    assert!(
        !fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .any(|e| e.file_name().to_string_lossy().contains("corrupt.")),
        "future schema must never trigger corrupt backup"
    );

    // Existing structurally corrupt JSON (missing hiddenFolderPaths) must fail closed.
    let structural_corrupt = dir.join("structural-corrupt.json");
    let structural_bytes = br#"{"schemaVersion":1,"isHistoryPaused":false,"entries":[]}"#;
    fs::write(&structural_corrupt, structural_bytes).unwrap();
    let (rc_struct, err_struct) = k.call(
        "watch_history.save_atomic",
        json!({
            "filePath": structural_corrupt.to_string_lossy(),
            "document": {
                "schemaVersion": 1,
                "isHistoryPaused": false,
                "hiddenFolderPaths": [],
                "entries": []
            }
        }),
    );
    assert_ne!(rc_struct, 0);
    assert_eq!(err_struct["code"], "corruptExistingHistory");
    assert_eq!(fs::read(&structural_corrupt).unwrap(), structural_bytes);

    // Existing unreadable target (e.g. directory) must fail closed with ioError.
    let dir_target = dir.join("existing-dir");
    fs::create_dir_all(&dir_target).unwrap();
    let (rc4, err4) = k.call(
        "watch_history.save_atomic",
        json!({
            "filePath": dir_target.to_string_lossy(),
            "document": {
                "schemaVersion": 1,
                "isHistoryPaused": false,
                "hiddenFolderPaths": [],
                "entries": []
            }
        }),
    );
    assert_ne!(rc4, 0);
    assert_eq!(err4["code"], "ioError");

    let _ = fs::remove_dir_all(&dir);
}
