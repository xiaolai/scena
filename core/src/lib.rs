#![deny(unsafe_code)]

#[allow(dead_code, clippy::redundant_static_lifetimes)]
#[path = "../generated/spina_defaults.rs"]
pub mod spina_defaults;

pub mod audio_dsp;
pub mod audio_session;
pub mod bandwidth;
pub mod channels_state;
pub mod cli;
pub mod deeplink;
pub mod dispatch;
#[allow(unsafe_code)]
pub mod ffi;
mod fs_atomic;
pub mod library;
pub mod media;
mod media_cleanup;
mod media_nfo;
pub mod playback_policy;
pub mod plugins;
pub mod podcast;
mod podcast_opml;
pub mod podcast_store;
mod podcast_text;
mod podcast_xiaoyuzhou;
pub mod preferences;
pub mod ratings_cache;
mod ratings_cache_maintenance;
mod ratings_cache_ops;
pub mod ratings_db;
mod ratings_db_import;
pub mod ratings_http;
pub mod ratings_match;
pub mod subtitle;
mod subtitle_decode;
pub mod update_policy;
pub mod wall;
mod wall_feeds;
mod wall_stores;
pub mod watch_history;
mod watch_history_io;
pub mod webchannel;
pub mod webchannel_pool;
mod webchannel_validate;
mod webchannel_watch;
pub mod window_fit;

pub(crate) fn validated_https_url(raw: &str) -> Option<url::Url> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let parsed = url::Url::parse(trimmed).ok()?;
    if parsed.scheme() != "https" {
        return None;
    }
    let host = parsed.host_str()?;
    if host.is_empty() {
        return None;
    }
    Some(parsed)
}

pub(crate) fn reject_forbidden_xml_directives(data: &[u8]) -> Result<(), &'static str> {
    let mut candidates = Vec::with_capacity(2);
    if data.len() >= 2 && data[0] == 0xFF && data[1] == 0xFE {
        if let Some(s) = decode_utf16_bytes(&data[2..], true) {
            candidates.push(s.to_lowercase());
        }
    } else if data.len() >= 2 && data[0] == 0xFE && data[1] == 0xFF {
        if let Some(s) = decode_utf16_bytes(&data[2..], false) {
            candidates.push(s.to_lowercase());
        }
    } else {
        if data.iter().take(256).any(|&b| b == 0) {
            if let Some(s) = decode_utf16_bytes(data, true) {
                candidates.push(s.to_lowercase());
            }
            if let Some(s) = decode_utf16_bytes(data, false) {
                candidates.push(s.to_lowercase());
            }
        }
        if let Ok(utf8) = std::str::from_utf8(data) {
            candidates.push(utf8.to_lowercase());
        } else {
            let latin1: String = data.iter().map(|&b| b as char).collect();
            candidates.push(latin1.to_lowercase());
        }
    }

    for lowered in candidates {
        if lowered.contains("<!doctype") || lowered.contains("<!entity") {
            return Err("forbiddenXMLDirective");
        }
    }
    Ok(())
}

pub(crate) fn decode_utf16_bytes(bytes: &[u8], little_endian: bool) -> Option<String> {
    if !bytes.len().is_multiple_of(2) {
        return None;
    }
    let units: Vec<u16> = bytes
        .as_chunks::<2>()
        .0
        .iter()
        .map(|chunk| {
            if little_endian {
                u16::from_le_bytes([chunk[0], chunk[1]])
            } else {
                u16::from_be_bytes([chunk[0], chunk[1]])
            }
        })
        .collect();
    String::from_utf16(&units).ok()
}

pub(crate) fn decode_xml_to_utf8(data: &[u8]) -> Result<std::borrow::Cow<'_, str>, CoreError> {
    if data.len() >= 2 && data[0] == 0xFF && data[1] == 0xFE {
        let s = decode_utf16_bytes(&data[2..], true)
            .ok_or_else(|| CoreError::new("malformedXML", "Invalid UTF-16 LE XML data."))?;
        return Ok(std::borrow::Cow::Owned(s));
    }
    if data.len() >= 2 && data[0] == 0xFE && data[1] == 0xFF {
        let s = decode_utf16_bytes(&data[2..], false)
            .ok_or_else(|| CoreError::new("malformedXML", "Invalid UTF-16 BE XML data."))?;
        return Ok(std::borrow::Cow::Owned(s));
    }
    let slice = if data.len() >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF {
        &data[3..]
    } else {
        data
    };
    let s = std::str::from_utf8(slice)
        .map_err(|_| CoreError::new("malformedXML", "XML payload is not valid UTF-8 or UTF-16."))?;
    Ok(std::borrow::Cow::Borrowed(s))
}

pub(crate) fn append_xml_general_ref(out: &mut String, r: &quick_xml::events::BytesRef<'_>) {
    if let Ok(Some(ch)) = r.resolve_char_ref() {
        out.push(ch);
        return;
    }
    match r.as_ref() {
        "amp" => out.push('&'),
        "lt" => out.push('<'),
        "gt" => out.push('>'),
        "quot" => out.push('"'),
        "apos" => out.push('\''),
        _ => {}
    }
}

pub(crate) fn decode_utf32_bytes(bytes: &[u8], little_endian: bool) -> Option<String> {
    if !bytes.len().is_multiple_of(4) {
        return None;
    }
    let mut out = String::with_capacity(bytes.len() / 4);
    for chunk in bytes.as_chunks::<4>().0 {
        let code = if little_endian {
            u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]])
        } else {
            u32::from_be_bytes([chunk[0], chunk[1], chunk[2], chunk[3]])
        };
        let ch = char::from_u32(code)?;
        out.push(ch);
    }
    Some(out)
}

pub(crate) fn decode_base64_or_text(
    text: Option<&str>,
    data_base64: Option<&str>,
    max_bytes: usize,
) -> Result<Vec<u8>, (String, String)> {
    use base64::Engine;
    if let Some(b64) = data_base64 {
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(b64.trim())
            .map_err(|e| {
                (
                    "invalidBase64".to_string(),
                    format!("Invalid base64 payload: {e}"),
                )
            })?;
        if bytes.len() > max_bytes {
            return Err((
                "payloadTooLarge".to_string(),
                format!("Payload exceeds {max_bytes} bytes ({} bytes).", bytes.len()),
            ));
        }
        return Ok(bytes);
    }
    if let Some(t) = text {
        if t.len() > max_bytes {
            return Err((
                "payloadTooLarge".to_string(),
                format!("Payload exceeds {max_bytes} bytes ({} bytes).", t.len()),
            ));
        }
        return Ok(t.as_bytes().to_vec());
    }
    Err((
        "missingPayload".to_string(),
        "Expected either text/xml or dataBase64 field.".to_string(),
    ))
}

#[derive(Debug, Clone)]
pub struct CoreError {
    pub code: &'static str,
    pub message: String,
}

impl CoreError {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

pub(crate) fn current_utc_year() -> i32 {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let days = secs.div_euclid(86_400);
    civil_from_days(days).0
}

/// Howard Hinnant's civil-from-days algorithm (days since 1970-01-01 -> (year, month, day)).
pub(crate) fn civil_from_days(z: i64) -> (i32, u32, u32) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    (year as i32, m as u32, d as u32)
}

/// Howard Hinnant's days-from-civil algorithm ((year, month, day) -> days since 1970-01-01).
pub(crate) fn days_from_civil(y: i32, m: u32, d: u32) -> i64 {
    let y = y as i64 - if m <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let m = m as u64;
    let d = d as u64;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe as i64 - 719_468
}

pub(crate) fn current_utc_epoch() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub(crate) fn iso8601_from_unix(secs: i64) -> String {
    let days = secs.div_euclid(86_400);
    let tod = secs.rem_euclid(86_400);
    let (year, month, day) = civil_from_days(days);
    let hour = tod / 3600;
    let min = (tod % 3600) / 60;
    let sec = tod % 60;
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{min:02}:{sec:02}Z")
}

pub(crate) fn current_utc_iso8601() -> String {
    iso8601_from_unix(current_utc_epoch())
}

pub(crate) fn unique_id_hex() -> String {
    use std::collections::hash_map::RandomState;
    use std::hash::{BuildHasher, Hasher};
    use std::sync::atomic::{AtomicU64, Ordering};
    static COUNTER: AtomicU64 = AtomicU64::new(1);
    let seq = COUNTER.fetch_add(1, Ordering::Relaxed);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    let pid = std::process::id() as u64;
    let mut h1 = RandomState::new().build_hasher();
    h1.write_u64(nanos);
    h1.write_u64(seq);
    let mut h2 = RandomState::new().build_hasher();
    h2.write_u64(pid);
    h2.write_u64(seq ^ nanos.rotate_left(17));
    format!("{:016x}{:016x}", h1.finish(), h2.finish())
}

pub(crate) fn extract_exact_imdb_id(token: &str, require_lowercase_prefix: bool) -> Option<String> {
    if require_lowercase_prefix && !token.starts_with("tt") {
        return None;
    }
    let lower = token.to_ascii_lowercase();
    let digits = lower.strip_prefix("tt")?;
    if (5..=12).contains(&digits.len()) && digits.bytes().all(|b| b.is_ascii_digit()) {
        Some(lower)
    } else {
        None
    }
}

pub(crate) fn extract_imdb_id(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if let Some(exact) = extract_exact_imdb_id(trimmed, false) {
        return Some(exact);
    }
    let parsed = url::Url::parse(trimmed).ok()?;
    let host = parsed.host_str()?.to_ascii_lowercase();
    if host != "imdb.com" && host != "www.imdb.com" && host != "m.imdb.com" {
        return None;
    }
    for seg in parsed.path_segments()? {
        if let Some(id) = extract_exact_imdb_id(seg, false) {
            return Some(id);
        }
    }
    None
}
