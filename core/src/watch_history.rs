use std::fs;
use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::watch_history_io;
use crate::{validated_https_url, CoreError};

pub const CURRENT_SCHEMA_VERSION: i32 = 1;
pub const DEFAULT_MAX_ENTRIES: usize = 200;

const TRACKING_QUERY_KEYS: &[&str] = &[
    "utm_source",
    "utm_medium",
    "utm_campaign",
    "utm_term",
    "utm_content",
    "fbclid",
    "gclid",
    "mc_cid",
    "mc_eid",
    "ref",
    "ref_",
];

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct WatchHistoryEntry {
    pub id: String,
    #[serde(rename = "sourcePluginID")]
    pub source_plugin_id: String,
    pub source_kind: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subtitle: Option<String>,
    pub resume_target: String,
    #[serde(
        default,
        rename = "artworkPathOrURL",
        alias = "artworkPathOrUrl",
        skip_serializing_if = "Option::is_none"
    )]
    pub artwork_path_or_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover_aspect: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover_provenance: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub position_seconds: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_seconds: Option<f64>,
    pub last_watched_at: String,
    #[serde(default = "default_play_count")]
    pub play_count: i64,
    #[serde(default)]
    pub is_completed: bool,
}

fn default_play_count() -> i64 {
    1
}

impl WatchHistoryEntry {
    pub(crate) fn is_local_file(&self) -> bool {
        if self.id.starts_with("file:") {
            return true;
        }
        match self.source_kind.as_str() {
            "local" => true,
            "tubeWall" => is_absolute_local_path(&self.resume_target),
            _ => false,
        }
    }

    pub(crate) fn local_thumbnail_filename(&self) -> Option<&str> {
        local_thumbnail_filename_str(self.artwork_path_or_url.as_deref()?)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct WatchHistoryDocument {
    pub schema_version: i32,
    pub is_history_paused: bool,
    pub hidden_folder_paths: Vec<String>,
    pub entries: Vec<WatchHistoryEntry>,
}

impl Default for WatchHistoryDocument {
    fn default() -> Self {
        Self {
            schema_version: CURRENT_SCHEMA_VERSION,
            is_history_paused: false,
            hidden_folder_paths: Vec::new(),
            entries: Vec::new(),
        }
    }
}

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "watch_history.canonical_entry_id" => handle_canonical_entry_id(payload),
        "watch_history.is_path_hidden" => handle_is_path_hidden(payload),
        "watch_history.provenance_rank" => handle_provenance_rank(payload),
        "watch_history.merge_cover" => handle_merge_cover(payload),
        "watch_history.load" => watch_history_io::handle_load(payload),
        "watch_history.save_atomic" => watch_history_io::handle_save_atomic(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported op: {other}"),
        )),
    }
}

pub fn canonicalize_path(raw: &str) -> String {
    let trimmed = raw.trim();
    let expanded = expand_tilde(trimmed);
    let normalized = lexically_normalize(Path::new(&expanded));
    if let Ok(resolved) = fs::canonicalize(&normalized) {
        return strip_windows_verbatim_prefix(&resolved.to_string_lossy());
    }
    let mut cur = normalized.as_path();
    let mut tail = Vec::new();
    while let Some(parent) = cur.parent() {
        if let Ok(resolved) = fs::canonicalize(cur) {
            let mut base = resolved;
            for seg in tail.into_iter().rev() {
                base.push(seg);
            }
            return strip_windows_verbatim_prefix(&lexically_normalize(&base).to_string_lossy());
        }
        if let Some(name) = cur.file_name() {
            tail.push(name.to_os_string());
        } else {
            break;
        }
        cur = parent;
    }
    strip_windows_verbatim_prefix(&normalized.to_string_lossy())
}

fn strip_windows_verbatim_prefix(path: &str) -> String {
    if let Some(rest) = path.strip_prefix(r"\\?\UNC\") {
        return format!(r"\\{rest}");
    }
    if let Some(rest) = path.strip_prefix(r"\\?\") {
        return rest.to_string();
    }
    path.to_string()
}

fn is_windows_drive_prefix(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() >= 2 && b[0].is_ascii_alphabetic() && b[1] == b':'
}

fn is_absolute_local_path(s: &str) -> bool {
    let trimmed = s.trim();
    trimmed.starts_with('/') || trimmed.starts_with(r"\\") || is_windows_drive_prefix(trimmed)
}

fn normalize_for_prefix_compare(raw: &str) -> String {
    let stripped = strip_windows_verbatim_prefix(raw.trim());
    let slash = stripped.replace('\\', "/");
    // Collapse redundant consecutive slashes except leading UNC `//`.
    let is_unc = slash.starts_with("//");
    let body = if is_unc { &slash[2..] } else { slash.as_str() };
    let mut collapsed = String::with_capacity(slash.len());
    if is_unc {
        collapsed.push_str("//");
    }
    let mut prev_slash = false;
    for ch in body.chars() {
        if ch == '/' {
            if !prev_slash {
                collapsed.push('/');
            }
            prev_slash = true;
        } else {
            collapsed.push(ch);
            prev_slash = false;
        }
    }
    // Lexically resolve `.` and `..` segments cleanly across slash styles.
    // Windows drive-letter and UNC paths are case-insensitive for ASCII segments.
    if is_windows_drive_prefix(&collapsed) {
        let drive = collapsed[..2].to_ascii_lowercase();
        let rest = collapsed[2..].trim_start_matches('/');
        let mut parts: Vec<String> = Vec::new();
        for seg in rest.split('/') {
            match seg {
                "" | "." => {}
                ".." => {
                    parts.pop();
                }
                other => parts.push(other.to_ascii_lowercase()),
            }
        }
        if parts.is_empty() {
            format!("{drive}/")
        } else {
            format!("{drive}/{}", parts.join("/"))
        }
    } else if is_unc {
        while collapsed.len() > 2 && collapsed.ends_with('/') {
            collapsed.pop();
        }
        collapsed.to_ascii_lowercase()
    } else {
        while collapsed.len() > 1 && collapsed.ends_with('/') {
            collapsed.pop();
        }
        collapsed
    }
}

fn expand_tilde_with(path: &str, home_env: Option<&str>, userprofile_env: Option<&str>) -> String {
    let home = home_env
        .filter(|v| !v.is_empty())
        .or_else(|| userprofile_env.filter(|v| !v.is_empty()));
    if path == "~" {
        return home.unwrap_or(path).to_string();
    }
    if let Some(rest) = path.strip_prefix("~/").or_else(|| path.strip_prefix("~\\")) {
        if let Some(h) = home {
            return format!("{}/{rest}", h.trim_end_matches(['/', '\\']));
        }
    }
    path.to_string()
}

fn expand_tilde(path: &str) -> String {
    let home = std::env::var("HOME").ok();
    let userprofile = std::env::var("USERPROFILE").ok();
    expand_tilde_with(path, home.as_deref(), userprofile.as_deref())
}

fn lexically_normalize(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    if out.as_os_str().is_empty() {
        PathBuf::from(".")
    } else {
        out
    }
}

pub fn is_path_inside_folder(candidate_path: &str, folder_path: &str) -> bool {
    let candidate = normalize_for_prefix_compare(&canonicalize_path(candidate_path));
    let folder = normalize_for_prefix_compare(&canonicalize_path(folder_path));
    if folder == "/" {
        return candidate.starts_with('/');
    }
    if is_windows_drive_prefix(&folder) && folder.len() == 3 && folder.ends_with('/') {
        return candidate.starts_with(&folder);
    }
    let norm_folder = folder.trim_end_matches('/');
    if norm_folder.is_empty() {
        return false;
    }
    candidate == norm_folder || candidate.starts_with(&format!("{norm_folder}/"))
}

pub fn normalize_remote_url(raw_url: &str) -> Option<String> {
    let trimmed = raw_url.trim();
    let mut parsed = url::Url::parse(trimmed).ok()?;
    let scheme = parsed.scheme().to_ascii_lowercase();
    if scheme != "http" && scheme != "https" {
        return None;
    }
    let host = parsed.host_str()?.to_ascii_lowercase();
    if host.is_empty() {
        return None;
    }
    parsed.set_fragment(None);
    let mut kept: Vec<(String, String)> = parsed
        .query_pairs()
        .filter(|(k, _)| !TRACKING_QUERY_KEYS.contains(&k.to_ascii_lowercase().as_str()))
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    kept.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    if kept.is_empty() {
        parsed.set_query(None);
    } else {
        let mut ser = url::form_urlencoded::Serializer::new(String::new());
        for (k, v) in kept {
            ser.append_pair(&k, &v);
        }
        parsed.set_query(Some(&ser.finish()));
    }
    let _ = parsed.set_host(Some(&host));
    Some(parsed.to_string())
}

pub fn cover_provenance_rank(provenance: Option<&str>) -> i32 {
    match provenance.map(|s| s.trim().to_ascii_lowercase()).as_deref() {
        Some("official_poster") | Some("sidecar_poster") => 60,
        Some("url_template")
        | Some("media_session")
        | Some("embedded_artwork")
        | Some("rss_artwork") => 50,
        Some("json_ld") | Some("og_image") => 40,
        Some("dom_selector") => 30,
        Some("video_poster") => 25,
        Some("snapshot") => 10,
        _ => 0,
    }
}

pub(crate) fn local_thumbnail_filename_str(raw: &str) -> Option<&str> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.contains('/')
        || trimmed.contains('\\')
        || trimmed.contains("..")
    {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with("http://") || lower.starts_with("https://") {
        return None;
    }
    Some(trimmed)
}

pub fn effective_provenance_rank(provenance: Option<&str>, artwork: Option<&str>) -> i32 {
    if let Some(p) = provenance.map(str::trim).filter(|s| !s.is_empty()) {
        return cover_provenance_rank(Some(p));
    }
    if let Some(file) = artwork.and_then(local_thumbnail_filename_str) {
        if file.starts_with("poster_") {
            return cover_provenance_rank(Some("official_poster"));
        }
    }
    0
}

pub fn incoming_provenance_rank(provenance: Option<&str>) -> i32 {
    match provenance.map(str::trim).filter(|s| !s.is_empty()) {
        Some(p) => cover_provenance_rank(Some(p)),
        None => cover_provenance_rank(Some("snapshot")),
    }
}

pub fn sanitize_artwork(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(u) = validated_https_url(trimmed) {
        return Some(u.to_string());
    }
    let lower = trimmed.to_ascii_lowercase();
    let is_unsafe = ["http://", "file:", "javascript:", "data:"]
        .iter()
        .any(|p| lower.starts_with(p));
    if !trimmed.contains('/') && !trimmed.contains('\\') && !trimmed.contains("..") && !is_unsafe {
        return Some(trimmed.to_string());
    }
    None
}

fn handle_canonical_entry_id(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        kind: String,
        path: Option<String>,
        url: Option<String>,
        plugin_id: Option<String>,
        content_id: Option<String>,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("watch_history.canonical_entry_id: {e}"),
        )
    })?;
    match req.kind.as_str() {
        "local" => {
            let raw = req
                .path
                .ok_or_else(|| CoreError::new("invalidPayload", "missing path for local kind"))?;
            let canonical = canonicalize_path(&raw);
            Ok(json!({ "entryId": format!("file:{canonical}"), "canonicalPath": canonical }))
        }
        "url" => {
            let raw = req
                .url
                .ok_or_else(|| CoreError::new("invalidPayload", "missing url for url kind"))?;
            let norm = normalize_remote_url(&raw).unwrap_or_else(|| raw.trim().to_string());
            Ok(json!({ "entryId": format!("url:{norm}"), "canonicalPath": Value::Null }))
        }
        "channel" => {
            let plugin = req
                .plugin_id
                .ok_or_else(|| CoreError::new("invalidPayload", "missing pluginId"))?;
            let content = req
                .content_id
                .ok_or_else(|| CoreError::new("invalidPayload", "missing contentId"))?;
            Ok(
                json!({ "entryId": format!("channel:{}:{}", plugin.trim(), content.trim()), "canonicalPath": Value::Null }),
            )
        }
        other => Err(CoreError::new(
            "invalidPayload",
            format!("Unsupported entry kind: {other}"),
        )),
    }
}

fn handle_is_path_hidden(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        path: String,
        hidden_folders: Vec<String>,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("watch_history.is_path_hidden: {e}"),
        )
    })?;
    let trimmed = req.path.trim();
    if trimmed.is_empty() || req.hidden_folders.is_empty() {
        return Ok(json!({ "hidden": false, "matchedFolder": Value::Null }));
    }
    let matched = req
        .hidden_folders
        .iter()
        .find(|f| is_path_inside_folder(trimmed, f))
        .map(|f| canonicalize_path(f));
    Ok(json!({ "hidden": matched.is_some(), "matchedFolder": matched }))
}

fn handle_provenance_rank(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        provenance: Option<String>,
        #[serde(rename = "artworkPathOrURL", alias = "artworkPathOrUrl")]
        artwork_path_or_url: Option<String>,
        #[serde(default)]
        is_incoming: bool,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("watch_history.provenance_rank: {e}"),
        )
    })?;
    let rank = if req.is_incoming {
        incoming_provenance_rank(req.provenance.as_deref())
    } else {
        effective_provenance_rank(
            req.provenance.as_deref(),
            req.artwork_path_or_url.as_deref(),
        )
    };
    Ok(json!({ "rank": rank }))
}

fn handle_merge_cover(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        existing_artwork: Option<String>,
        existing_provenance: Option<String>,
        existing_aspect: Option<String>,
        incoming_artwork: Option<String>,
        incoming_provenance: Option<String>,
        incoming_aspect: Option<String>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("watch_history.merge_cover: {e}")))?;
    let norm_aspect = req
        .incoming_aspect
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty());
    let norm_prov = req
        .incoming_provenance
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty());
    let existing_rank = effective_provenance_rank(
        req.existing_provenance.as_deref(),
        req.existing_artwork.as_deref(),
    );
    let incoming_rank = incoming_provenance_rank(norm_prov.as_deref());

    let Some(sanitized) = sanitize_artwork(req.incoming_artwork.as_deref()) else {
        return Ok(json!({
            "accepted": false, "artworkPathOrUrl": req.existing_artwork,
            "coverProvenance": req.existing_provenance, "coverAspect": req.existing_aspect,
            "existingRank": existing_rank, "incomingRank": incoming_rank
        }));
    };
    let existing_local = req
        .existing_artwork
        .as_deref()
        .and_then(local_thumbnail_filename_str)
        .is_some();
    let keeps_local_thumb =
        existing_local && sanitized.to_ascii_lowercase().starts_with("https://");
    let can_replace = !keeps_local_thumb
        && (req.existing_artwork.is_none() || existing_rank == 0 || incoming_rank >= existing_rank);
    if can_replace {
        Ok(json!({
            "accepted": true, "artworkPathOrUrl": sanitized,
            "coverProvenance": norm_prov.or(req.existing_provenance),
            "coverAspect": norm_aspect.or(req.existing_aspect),
            "existingRank": existing_rank, "incomingRank": incoming_rank
        }))
    } else {
        Ok(json!({
            "accepted": false, "artworkPathOrUrl": req.existing_artwork,
            "coverProvenance": req.existing_provenance, "coverAspect": req.existing_aspect,
            "existingRank": existing_rank, "incomingRank": incoming_rank
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expand_tilde_falls_back_to_userprofile() {
        assert_eq!(
            expand_tilde_with("~", None, Some(r"C:\Users\demo")),
            r"C:\Users\demo"
        );
        assert_eq!(
            expand_tilde_with("~/Videos/a.mp4", Some(""), Some(r"C:\Users\demo\")),
            r"C:\Users\demo/Videos/a.mp4"
        );
        assert_eq!(
            expand_tilde_with(r"~\Videos\a.mp4", None, Some(r"C:\Users\demo\")),
            r"C:\Users\demo/Videos\a.mp4"
        );
        assert_eq!(
            expand_tilde_with("~/Videos", Some("/home/alice"), Some(r"C:\Users\demo")),
            "/home/alice/Videos"
        );
    }
}
