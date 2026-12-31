use std::sync::{Arc, Mutex};

use rusqlite::{params, OptionalExtension};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::ffi::KernelResources;
use crate::ratings_cache::CacheEntry;
use crate::ratings_cache_maintenance as maint;
use crate::{current_utc_epoch, validated_https_url, CoreError};

pub fn dispatch(
    op: &str,
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    match op {
        "ratings_cache.open" => maint::handle_open(payload, resources),
        "ratings_cache.close" => maint::handle_close(payload, resources),
        "ratings_cache.get_id_map" => handle_get_id_map(payload, resources),
        "ratings_cache.put_id_map" => handle_put_id_map(payload, resources),
        "ratings_cache.get_tmdb" => handle_get_tmdb(payload, resources),
        "ratings_cache.put_tmdb" => handle_put_tmdb(payload, resources),
        "ratings_cache.get_douban" => handle_get_douban(payload, resources),
        "ratings_cache.put_douban" => handle_put_douban(payload, resources),
        "ratings_cache.get_pin" => handle_get_pin(payload, resources),
        "ratings_cache.put_pin" => handle_put_pin(payload, resources),
        "ratings_cache.delete_pin" => handle_delete_pin(payload, resources),
        "ratings_cache.list_pins" => handle_list_pins(payload, resources),
        "ratings_cache.clear_expired" => maint::handle_clear_expired(payload, resources),
        "ratings_cache.clear_caches_preserving_pins" => {
            maint::handle_clear_caches_preserving_pins(payload, resources)
        }
        "ratings_cache.backup_corrupt_files" => maint::handle_backup_corrupt_files(payload),
        "ratings_cache.user_version" => maint::handle_user_version(payload),
        "ratings_cache.seed_v1_schema" => maint::handle_seed_v1_schema(payload),
        "ratings_cache.hold_exclusive_lock" => {
            maint::handle_hold_exclusive_lock(payload, resources)
        }
        "ratings_cache.release_lock" => maint::handle_release_lock(payload, resources),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported op: {other}"),
        )),
    }
}

pub(crate) fn with_cache<T, F>(
    resources: &Mutex<KernelResources>,
    handle_id: &str,
    f: F,
) -> Result<T, CoreError>
where
    F: FnOnce(&CacheEntry) -> Result<T, CoreError>,
{
    let arc: Arc<Mutex<CacheEntry>> = {
        let guard = resources
            .lock()
            .map_err(|_| CoreError::new("lockPoisoned", "kernel resources mutex poisoned"))?;
        guard
            .ratings_caches
            .get(handle_id)
            .cloned()
            .ok_or_else(|| {
                CoreError::new(
                    "invalidHandle",
                    format!("Unknown cache handle: {handle_id}"),
                )
            })?
    };
    let guard = arc
        .lock()
        .map_err(|_| CoreError::new("lockPoisoned", "ratings cache mutex poisoned"))?;
    f(&guard)
}

pub(crate) fn with_cache_mut<T, F>(
    resources: &Mutex<KernelResources>,
    handle_id: &str,
    f: F,
) -> Result<T, CoreError>
where
    F: FnOnce(&mut CacheEntry) -> Result<T, CoreError>,
{
    let arc: Arc<Mutex<CacheEntry>> = {
        let guard = resources
            .lock()
            .map_err(|_| CoreError::new("lockPoisoned", "kernel resources mutex poisoned"))?;
        guard
            .ratings_caches
            .get(handle_id)
            .cloned()
            .ok_or_else(|| {
                CoreError::new(
                    "invalidHandle",
                    format!("Unknown cache handle: {handle_id}"),
                )
            })?
    };
    let mut guard = arc
        .lock()
        .map_err(|_| CoreError::new("lockPoisoned", "ratings cache mutex poisoned"))?;
    f(&mut guard)
}

fn handle_get_id_map(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
        norm_key: String,
        now_epoch: Option<i64>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_cache.get_id_map: {e}")))?;
    let now = req.now_epoch.unwrap_or_else(current_utc_epoch);
    with_cache(resources, &req.handle_id, |entry| {
        let row = entry
            .conn
            .query_row(
                "SELECT norm_key, imdb_id, tmdb_id, source, confidence, fetched_at, expires_at, poster_url
                 FROM id_map WHERE norm_key = ?1 LIMIT 1;",
                params![req.norm_key],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, Option<String>>(1)?,
                        r.get::<_, Option<i64>>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, f64>(4)?,
                        r.get::<_, i64>(5)?,
                        r.get::<_, i64>(6)?,
                        r.get::<_, Option<String>>(7).unwrap_or(None),
                    ))
                },
            )
            .optional()
            .map_err(|e| CoreError::new("sqliteError", format!("get_id_map failed: {e}")))?;
        match row {
            Some((
                norm_key,
                imdb_id,
                tmdb_id,
                source,
                confidence,
                fetched_at,
                expires_at,
                poster_url,
            )) if expires_at > now => Ok(json!({
                "entry": {
                    "normKey": norm_key, "imdbId": imdb_id, "tmdbId": tmdb_id,
                    "source": source, "confidence": confidence,
                    "fetchedAtEpoch": fetched_at, "expiresAtEpoch": expires_at, "posterUrl": poster_url
                }
            })),
            _ => Ok(json!({ "entry": Value::Null })),
        }
    })
}

fn handle_put_id_map(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
        norm_key: String,
        imdb_id: Option<String>,
        tmdb_id: Option<i64>,
        source: String,
        confidence: f64,
        fetched_at_epoch: i64,
        expires_at_epoch: i64,
        poster_url: Option<String>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_cache.put_id_map: {e}")))?;
    let safe_poster = req
        .poster_url
        .as_deref()
        .and_then(validated_https_url)
        .map(|u| u.to_string());
    with_cache(resources, &req.handle_id, |entry| {
        if entry.read_only_newer_schema {
            return Err(CoreError::new(
                "readOnlySchema",
                "Cache opened read-only for newer schema",
            ));
        }
        entry
            .conn
            .execute(
                "INSERT INTO id_map (norm_key, imdb_id, tmdb_id, source, confidence, fetched_at, expires_at, poster_url)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                 ON CONFLICT(norm_key) DO UPDATE SET
                     imdb_id = excluded.imdb_id, tmdb_id = excluded.tmdb_id, source = excluded.source,
                     confidence = excluded.confidence, fetched_at = excluded.fetched_at,
                     expires_at = excluded.expires_at,
                     poster_url = COALESCE(excluded.poster_url, id_map.poster_url);",
                params![req.norm_key, req.imdb_id, req.tmdb_id, req.source, req.confidence, req.fetched_at_epoch, req.expires_at_epoch, safe_poster],
            )
            .map_err(|e| CoreError::new("sqliteError", format!("put_id_map failed: {e}")))?;
        Ok(json!({ "saved": true }))
    })
}

fn handle_get_tmdb(payload: Value, resources: &Mutex<KernelResources>) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
        cache_key: String,
        now_epoch: Option<i64>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_cache.get_tmdb: {e}")))?;
    let now = req.now_epoch.unwrap_or_else(current_utc_epoch);
    with_cache(resources, &req.handle_id, |entry| {
        let row = entry
            .conn
            .query_row(
                "SELECT payload_json, expires_at FROM tmdb_cache WHERE cache_key = ?1 LIMIT 1;",
                params![req.cache_key],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)),
            )
            .optional()
            .map_err(|e| CoreError::new("sqliteError", format!("get_tmdb failed: {e}")))?;
        match row {
            Some((payload_json, expires_at)) if expires_at > now => {
                Ok(json!({ "payloadJson": payload_json }))
            }
            _ => Ok(json!({ "payloadJson": Value::Null })),
        }
    })
}

fn handle_put_tmdb(payload: Value, resources: &Mutex<KernelResources>) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
        cache_key: String,
        payload_json: String,
        fetched_at_epoch: i64,
        expires_at_epoch: i64,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_cache.put_tmdb: {e}")))?;
    with_cache(resources, &req.handle_id, |entry| {
        if entry.read_only_newer_schema {
            return Err(CoreError::new(
                "readOnlySchema",
                "Cache opened read-only for newer schema",
            ));
        }
        entry
            .conn
            .execute(
                "INSERT INTO tmdb_cache (cache_key, payload_json, fetched_at, expires_at)
                 VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(cache_key) DO UPDATE SET
                     payload_json = excluded.payload_json, fetched_at = excluded.fetched_at, expires_at = excluded.expires_at;",
                params![req.cache_key, req.payload_json, req.fetched_at_epoch, req.expires_at_epoch],
            )
            .map_err(|e| CoreError::new("sqliteError", format!("put_tmdb failed: {e}")))?;
        Ok(json!({ "saved": true }))
    })
}

fn handle_get_douban(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
        norm_key: String,
        now_epoch: Option<i64>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_cache.get_douban: {e}")))?;
    let now = req.now_epoch.unwrap_or_else(current_utc_epoch);
    with_cache(resources, &req.handle_id, |entry| {
        let row = entry
            .conn
            .query_row(
                "SELECT norm_key, douban_id, title, rating, votes, source, status, fetched_at, expires_at
                 FROM douban_cache WHERE norm_key = ?1 LIMIT 1;",
                params![req.norm_key],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?, r.get::<_, Option<String>>(1)?, r.get::<_, Option<String>>(2)?,
                        r.get::<_, Option<f64>>(3)?, r.get::<_, Option<i64>>(4)?, r.get::<_, String>(5)?,
                        r.get::<_, String>(6)?, r.get::<_, i64>(7)?, r.get::<_, i64>(8)?,
                    ))
                },
            )
            .optional()
            .map_err(|e| CoreError::new("sqliteError", format!("get_douban failed: {e}")))?;
        match row {
            Some((
                norm_key,
                douban_id,
                title,
                rating,
                votes,
                source,
                status,
                fetched_at,
                expires_at,
            )) if expires_at > now => Ok(json!({
                "entry": {
                    "normKey": norm_key, "doubanId": douban_id, "title": title, "rating": rating,
                    "votes": votes, "source": source, "status": status,
                    "fetchedAtEpoch": fetched_at, "expiresAtEpoch": expires_at
                }
            })),
            _ => Ok(json!({ "entry": Value::Null })),
        }
    })
}

fn handle_put_douban(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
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
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_cache.put_douban: {e}")))?;
    with_cache(resources, &req.handle_id, |entry| {
        if entry.read_only_newer_schema {
            return Err(CoreError::new(
                "readOnlySchema",
                "Cache opened read-only for newer schema",
            ));
        }
        entry
            .conn
            .execute(
                "INSERT INTO douban_cache (norm_key, douban_id, title, rating, votes, source, status, fetched_at, expires_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                 ON CONFLICT(norm_key) DO UPDATE SET
                     douban_id = excluded.douban_id, title = excluded.title, rating = excluded.rating,
                     votes = excluded.votes, source = excluded.source, status = excluded.status,
                     fetched_at = excluded.fetched_at, expires_at = excluded.expires_at;",
                params![req.norm_key, req.douban_id, req.title, req.rating, req.votes, req.source, req.status, req.fetched_at_epoch, req.expires_at_epoch],
            )
            .map_err(|e| CoreError::new("sqliteError", format!("put_douban failed: {e}")))?;
        Ok(json!({ "saved": true }))
    })
}

fn pin_to_json(row: &rusqlite::Row<'_>) -> rusqlite::Result<Value> {
    Ok(json!({
        "subjectKey": row.get::<_, String>(0)?, "imdbId": row.get::<_, Option<String>>(1)?,
        "tmdbId": row.get::<_, Option<i64>>(2)?, "tmdbType": row.get::<_, Option<String>>(3)?,
        "doubanId": row.get::<_, Option<String>>(4)?, "doubanScore": row.get::<_, Option<f64>>(5)?,
        "doubanVotes": row.get::<_, Option<i64>>(6)?, "lockedAtEpoch": row.get::<_, i64>(7)?
    }))
}

fn handle_get_pin(payload: Value, resources: &Mutex<KernelResources>) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
        subject_key: String,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_cache.get_pin: {e}")))?;
    with_cache(resources, &req.handle_id, |entry| {
        let pin = entry
            .conn
            .query_row(
                "SELECT subject_key, imdb_id, tmdb_id, tmdb_type, douban_id, douban_score, douban_votes, locked_at
                 FROM user_pins WHERE subject_key = ?1 LIMIT 1;",
                params![req.subject_key],
                pin_to_json,
            )
            .optional()
            .map_err(|e| CoreError::new("sqliteError", format!("get_pin failed: {e}")))?;
        Ok(json!({ "pin": pin }))
    })
}

fn handle_put_pin(payload: Value, resources: &Mutex<KernelResources>) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
        subject_key: String,
        imdb_id: Option<String>,
        tmdb_id: Option<i64>,
        tmdb_type: Option<String>,
        douban_id: Option<String>,
        douban_score: Option<f64>,
        douban_votes: Option<i64>,
        locked_at_epoch: i64,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_cache.put_pin: {e}")))?;
    with_cache(resources, &req.handle_id, |entry| {
        if entry.read_only_newer_schema {
            return Err(CoreError::new(
                "readOnlySchema",
                "Cache opened read-only for newer schema",
            ));
        }
        entry
            .conn
            .execute(
                "INSERT INTO user_pins (subject_key, imdb_id, tmdb_id, tmdb_type, douban_id, douban_score, douban_votes, locked_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                 ON CONFLICT(subject_key) DO UPDATE SET
                     imdb_id = excluded.imdb_id, tmdb_id = excluded.tmdb_id, tmdb_type = excluded.tmdb_type,
                     douban_id = excluded.douban_id, douban_score = excluded.douban_score,
                     douban_votes = excluded.douban_votes, locked_at = excluded.locked_at;",
                params![req.subject_key, req.imdb_id, req.tmdb_id, req.tmdb_type, req.douban_id, req.douban_score, req.douban_votes, req.locked_at_epoch],
            )
            .map_err(|e| CoreError::new("sqliteError", format!("put_pin failed: {e}")))?;
        Ok(json!({ "saved": true }))
    })
}

fn handle_delete_pin(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
        subject_key: String,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_cache.delete_pin: {e}")))?;
    with_cache(resources, &req.handle_id, |entry| {
        if entry.read_only_newer_schema {
            return Err(CoreError::new(
                "readOnlySchema",
                "Cache opened read-only for newer schema",
            ));
        }
        let deleted = entry
            .conn
            .execute(
                "DELETE FROM user_pins WHERE subject_key = ?1;",
                params![req.subject_key],
            )
            .map_err(|e| CoreError::new("sqliteError", format!("delete_pin failed: {e}")))?;
        Ok(json!({ "deleted": deleted }))
    })
}

fn handle_list_pins(
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        handle_id: String,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("ratings_cache.list_pins: {e}")))?;
    with_cache(resources, &req.handle_id, |entry| {
        let mut stmt = entry
            .conn
            .prepare(
                "SELECT subject_key, imdb_id, tmdb_id, tmdb_type, douban_id, douban_score, douban_votes, locked_at
                 FROM user_pins ORDER BY subject_key ASC;",
            )
            .map_err(|e| CoreError::new("sqliteError", format!("list_pins prepare failed: {e}")))?;
        let rows = stmt
            .query_map([], pin_to_json)
            .map_err(|e| CoreError::new("sqliteError", format!("list_pins query failed: {e}")))?;
        let mut pins = Vec::new();
        for item in rows {
            pins.push(item.map_err(|e| {
                CoreError::new("sqliteError", format!("list_pins row failed: {e}"))
            })?);
        }
        Ok(json!({ "pins": pins }))
    })
}
