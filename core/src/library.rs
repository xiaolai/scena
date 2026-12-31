use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::fs_atomic::{file_modified_epoch, path_is_inside};
use crate::media::{self, ParsedMediaFilename};
use crate::ratings_match::normalized_key;
use crate::watch_history::{canonicalize_path, is_path_inside_folder};
use crate::{current_utc_year, CoreError};

const VIDEO_EXTENSIONS: &[&str] = &[
    "mp4", "mkv", "mov", "m4v", "webm", "avi", "ts", "m2ts", "wmv", "flv", "mpg", "mpeg", "ogv",
];
const AUDIO_EXTENSIONS: &[&str] = &[
    "mp3", "m4a", "flac", "wav", "aiff", "m4b", "caf", "alac", "aac", "ogg", "opus",
];
const UNSUPPORTED_VIDEO_EXTENSIONS: &[&str] = &["rmvb", "rm", "iso", "vob", "asf", "divx"];
const EXTENDED_IMAGE_EXTS: &[&str] = &["jpg", "jpeg", "png", "webp"];
const STEM_IMAGE_EXTS: &[&str] = &["jpg", "jpeg", "png"];

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScannedLibraryItem {
    pub path: String,
    pub file_name: String,
    pub extension: String,
    pub media_kind: String,
    pub size_bytes: u64,
    pub modified_epoch: i64,
    pub parsed: ParsedMediaFilename,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GroupableLibraryItem {
    #[serde(default)]
    pub id: String,
    pub path: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub media_kind: Option<String>,
    #[serde(default)]
    pub parsed_kind: Option<String>,
    #[serde(default)]
    pub show_title: Option<String>,
    #[serde(default)]
    pub show_key: Option<String>,
    #[serde(default)]
    pub year: Option<i32>,
    #[serde(default)]
    pub season: Option<i32>,
    #[serde(default)]
    pub episode: Option<i32>,
    #[serde(default)]
    pub tmdb_id: Option<i64>,
    #[serde(default)]
    pub imdb_id: Option<String>,
    #[serde(default)]
    pub is_completed: bool,
    #[serde(default)]
    pub is_in_progress: bool,
    #[serde(default)]
    pub last_watched_at: Option<String>,
    #[serde(default)]
    pub modified_at: Option<String>,
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "library.scan_folder" => handle_scan_folder(payload),
        "library.group_items" => handle_group_items(payload),
        "library.resolve_sidecar_artwork" => handle_resolve_sidecar_artwork(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported library op: {other}"),
        )),
    }
}

fn is_hidden_name(path: &Path) -> bool {
    path.file_name()
        .and_then(|n| n.to_str())
        .map(|s| s.starts_with('.'))
        .unwrap_or(true)
}

#[allow(clippy::too_many_arguments)]
fn walk_library_dir(
    dir: &Path,
    depth: usize,
    max_depth: usize,
    current_year: i32,
    hidden_folders: &[String],
    visited: &mut HashSet<PathBuf>,
    out: &mut Vec<ScannedLibraryItem>,
    skipped_hidden: &mut usize,
    skipped_cycles: &mut usize,
    unsupported_video: &mut usize,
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
        let Ok(meta) = fs::metadata(&entry) else {
            continue;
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
            walk_library_dir(
                &entry,
                depth + 1,
                max_depth,
                current_year,
                hidden_folders,
                visited,
                out,
                skipped_hidden,
                skipped_cycles,
                unsupported_video,
            );
        } else if meta.is_file() {
            let ext = entry
                .extension()
                .and_then(|s| s.to_str())
                .map(|s| s.to_ascii_lowercase())
                .unwrap_or_default();
            let media_kind = if VIDEO_EXTENSIONS.contains(&ext.as_str()) {
                Some("video")
            } else if AUDIO_EXTENSIONS.contains(&ext.as_str()) {
                Some("audio")
            } else {
                if UNSUPPORTED_VIDEO_EXTENSIONS.contains(&ext.as_str()) {
                    *unsupported_video += 1;
                }
                None
            };
            if let Some(kind) = media_kind {
                let canonical = canonicalize_path(&entry_str);
                let parsed = media::parse_filename(&canonical, current_year);
                let file_name = entry
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("")
                    .to_string();
                out.push(ScannedLibraryItem {
                    path: canonical,
                    file_name,
                    extension: ext,
                    media_kind: kind.to_string(),
                    size_bytes: meta.len(),
                    modified_epoch: file_modified_epoch(&meta),
                    parsed,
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
        current_year: Option<i32>,
        #[serde(default = "default_max_depth")]
        max_depth: usize,
    }
    fn default_max_depth() -> usize {
        8
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("library.scan_folder: {e}")))?;

    let year = req.current_year.unwrap_or_else(current_utc_year);
    let root = Path::new(&req.folder_path);
    let mut items = Vec::new();
    let mut visited = HashSet::new();
    let mut skipped_hidden = 0usize;
    let mut skipped_cycles = 0usize;
    let mut unsupported_video = 0usize;

    if root.is_dir() {
        walk_library_dir(
            root,
            0,
            req.max_depth.min(32),
            year,
            &req.hidden_folders,
            &mut visited,
            &mut items,
            &mut skipped_hidden,
            &mut skipped_cycles,
            &mut unsupported_video,
        );
    }
    items.sort_by(|a, b| a.path.cmp(&b.path));

    Ok(json!({
        "folderPath": canonicalize_path(&req.folder_path),
        "items": items,
        "skippedHidden": skipped_hidden,
        "skippedCycles": skipped_cycles,
        "unsupportedVideoCount": unsupported_video
    }))
}

fn canonical_show_key(item: &GroupableLibraryItem) -> String {
    if let Some(tmdb_id) = item.tmdb_id {
        return format!("tv:tmdb:{tmdb_id}");
    }
    if let Some(imdb_id) = item.imdb_id.as_deref().filter(|s| !s.trim().is_empty()) {
        return format!("tv:imdb:{}", imdb_id.trim().to_ascii_lowercase());
    }
    if let Some(show_key) = item.show_key.as_deref().filter(|s| !s.trim().is_empty()) {
        return show_key.trim().to_string();
    }
    let name = item
        .show_title
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(&item.title);
    normalized_key("tv", name, item.year)
}

fn effective_media_kind(item: &GroupableLibraryItem) -> &str {
    if let Some(ref k) = item.media_kind {
        let lower = k.trim();
        if lower.eq_ignore_ascii_case("audio") {
            return "audio";
        }
        return "video";
    }
    if item
        .parsed_kind
        .as_deref()
        .map(|s| s.eq_ignore_ascii_case("audio"))
        .unwrap_or(false)
    {
        "audio"
    } else {
        "video"
    }
}

fn episode_cmp(a: &GroupableLibraryItem, b: &GroupableLibraryItem) -> std::cmp::Ordering {
    let sa = a.season.unwrap_or(1);
    let sb = b.season.unwrap_or(1);
    sa.cmp(&sb)
        .then_with(|| {
            a.episode
                .unwrap_or(i32::MAX)
                .cmp(&b.episode.unwrap_or(i32::MAX))
        })
        .then_with(|| {
            a.title
                .to_ascii_lowercase()
                .cmp(&b.title.to_ascii_lowercase())
        })
}

fn handle_group_items(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        #[serde(default)]
        items: Vec<GroupableLibraryItem>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("library.group_items: {e}")))?;

    let mut movies = Vec::new();
    let mut audio = Vec::new();
    let mut show_buckets: BTreeMap<String, Vec<GroupableLibraryItem>> = BTreeMap::new();

    for mut item in req.items {
        if item.id.trim().is_empty() {
            item.id = item.path.clone();
        }
        if item.title.trim().is_empty() {
            item.title = Path::new(&item.path)
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or(&item.path)
                .to_string();
        }
        let mk = effective_media_kind(&item);
        let pk = item
            .parsed_kind
            .as_deref()
            .unwrap_or("movie")
            .to_ascii_lowercase();
        if mk == "audio" {
            audio.push(item);
        } else if pk == "episode" {
            let key = canonical_show_key(&item);
            show_buckets.entry(key).or_default().push(item);
        } else {
            movies.push(item);
        }
    }

    let mut shows = Vec::with_capacity(show_buckets.len());
    for (key, mut eps) in show_buckets {
        eps.sort_by(episode_cmp);
        let mut season_buckets: BTreeMap<i32, Vec<GroupableLibraryItem>> = BTreeMap::new();
        for ep in &eps {
            season_buckets
                .entry(ep.season.unwrap_or(1))
                .or_default()
                .push(ep.clone());
        }
        let seasons: Vec<Value> = season_buckets
            .into_iter()
            .map(|(season_num, season_eps)| {
                let total = season_eps.len();
                let watched = season_eps.iter().filter(|e| e.is_completed).count();
                json!({
                    "id": format!("{key}#S{season_num}"),
                    "seasonNumber": season_num,
                    "totalCount": total,
                    "watchedCount": watched,
                    "unwatchedCount": total.saturating_sub(watched),
                    "episodes": season_eps
                })
            })
            .collect();

        let total_episodes = eps.len();
        let watched_episodes = eps.iter().filter(|e| e.is_completed).count();
        let unwatched_episodes = total_episodes.saturating_sub(watched_episodes);

        let next_up = eps
            .iter()
            .filter(|e| e.is_in_progress)
            .max_by(|a, b| a.last_watched_at.cmp(&b.last_watched_at))
            .or_else(|| eps.iter().find(|e| !e.is_completed));
        let title = eps
            .iter()
            .filter_map(|e| e.show_title.as_deref().filter(|s| !s.trim().is_empty()))
            .next()
            .unwrap_or(&eps[0].title)
            .to_string();
        let years: Vec<i32> = eps.iter().filter_map(|e| e.year).collect();
        let year_range = match (years.iter().min(), years.iter().max()) {
            (Some(first), Some(last)) if first == last => Some(first.to_string()),
            (Some(first), Some(last)) => Some(format!("{first}–{last}")),
            _ => None,
        };
        let last_watched_at = eps.iter().filter_map(|e| e.last_watched_at.clone()).max();

        shows.push(json!({
            "id": key,
            "title": title,
            "yearRange": year_range,
            "totalEpisodes": total_episodes,
            "watchedEpisodes": watched_episodes,
            "unwatchedEpisodes": unwatched_episodes,
            "isAllWatched": total_episodes > 0 && unwatched_episodes == 0,
            "nextUpEpisodeId": next_up.map(|e| e.id.clone()),
            "lastWatchedAt": last_watched_at,
            "seasons": seasons
        }));
    }

    shows.sort_by(|a, b| {
        let ta = a["title"].as_str().unwrap_or("").to_ascii_lowercase();
        let tb = b["title"].as_str().unwrap_or("").to_ascii_lowercase();
        ta.cmp(&tb)
    });

    Ok(json!({
        "movies": movies,
        "audio": audio,
        "shows": shows
    }))
}

fn push_candidates(out: &mut Vec<PathBuf>, dir: &Path, bases: &[String], exts: &[&str]) {
    for base in bases {
        for ext in exts {
            out.push(dir.join(format!("{base}.{ext}")));
        }
    }
}

fn first_existing(candidates: &[PathBuf], library_root: Option<&Path>) -> Option<String> {
    for cand in candidates {
        if !cand.is_file() {
            continue;
        }
        if let Some(root) = library_root {
            if !path_is_inside(cand, root) {
                continue;
            }
        }
        return Some(canonicalize_path(&cand.to_string_lossy()));
    }
    None
}

fn handle_resolve_sidecar_artwork(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        media_path: String,
        #[serde(default)]
        library_root: Option<String>,
        #[serde(default)]
        is_episode: bool,
        #[serde(default = "default_true")]
        check_exists: bool,
    }
    fn default_true() -> bool {
        true
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("library.resolve_sidecar_artwork: {e}"),
        )
    })?;

    let media_path = Path::new(&req.media_path);
    let dir = media_path.parent().unwrap_or_else(|| Path::new("."));
    let stem = media_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_string();
    let root_path = req.library_root.as_deref().map(Path::new);
    let parent_dir = dir.parent();
    let check_parent = req.is_episode
        && match (parent_dir, root_path) {
            (Some(p), Some(root)) => !req.check_exists || path_is_inside(p, root),
            (Some(_), None) => true,
            (None, _) => false,
        };

    let shared_poster_bases: Vec<String> = ["poster", "folder", "cover", "show"]
        .iter()
        .map(|s| s.to_string())
        .collect();
    let shared_backdrop_bases: Vec<String> = ["fanart", "backdrop"]
        .iter()
        .map(|s| s.to_string())
        .collect();
    let shared_thumb_bases: Vec<String> = vec!["thumb".to_string()];

    let mut poster_cands = Vec::new();
    let mut backdrop_cands = Vec::new();
    let mut thumb_cands = Vec::new();
    if !stem.is_empty() {
        push_candidates(
            &mut poster_cands,
            dir,
            &[format!("{stem}-poster")],
            EXTENDED_IMAGE_EXTS,
        );
        push_candidates(
            &mut poster_cands,
            dir,
            std::slice::from_ref(&stem),
            STEM_IMAGE_EXTS,
        );
        push_candidates(
            &mut backdrop_cands,
            dir,
            &[format!("{stem}-fanart"), format!("{stem}-backdrop")],
            EXTENDED_IMAGE_EXTS,
        );
        push_candidates(
            &mut thumb_cands,
            dir,
            &[format!("{stem}-thumb")],
            EXTENDED_IMAGE_EXTS,
        );
    }
    push_candidates(
        &mut poster_cands,
        dir,
        &shared_poster_bases,
        EXTENDED_IMAGE_EXTS,
    );
    push_candidates(
        &mut backdrop_cands,
        dir,
        &shared_backdrop_bases,
        EXTENDED_IMAGE_EXTS,
    );
    push_candidates(
        &mut thumb_cands,
        dir,
        &shared_thumb_bases,
        EXTENDED_IMAGE_EXTS,
    );

    if check_parent {
        if let Some(pdir) = parent_dir {
            push_candidates(
                &mut poster_cands,
                pdir,
                &shared_poster_bases,
                EXTENDED_IMAGE_EXTS,
            );
            push_candidates(
                &mut backdrop_cands,
                pdir,
                &shared_backdrop_bases,
                EXTENDED_IMAGE_EXTS,
            );
            push_candidates(
                &mut thumb_cands,
                pdir,
                &shared_thumb_bases,
                EXTENDED_IMAGE_EXTS,
            );
        }
    }

    let (poster_path, backdrop_path, thumb_path) = if req.check_exists {
        (
            first_existing(&poster_cands, root_path),
            first_existing(&backdrop_cands, root_path),
            first_existing(&thumb_cands, root_path),
        )
    } else {
        (None, None, None)
    };

    let to_strings = |list: &[PathBuf]| -> Vec<String> {
        list.iter()
            .map(|p| p.to_string_lossy().into_owned())
            .collect()
    };

    Ok(json!({
        "posterPath": poster_path,
        "backdropPath": backdrop_path,
        "thumbPath": thumb_path,
        "posterCandidates": to_strings(&poster_cands),
        "backdropCandidates": to_strings(&backdrop_cands),
        "thumbCandidates": to_strings(&thumb_cands)
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::unique_id_hex;

    fn temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("scena-library-{label}-{}", unique_id_hex()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn scans_classifies_and_resolves_sidecars_with_containment() {
        let dir = temp_dir("scan");
        let show_dir = dir.join("Severance");
        let s1 = show_dir.join("Season 1");
        fs::create_dir_all(&s1).unwrap();
        let ep_file = s1.join("Severance.S01E01.mkv");
        fs::write(&ep_file, b"v").unwrap();
        fs::write(dir.join("track.flac"), b"a").unwrap();
        fs::write(dir.join("old.rmvb"), b"x").unwrap();
        fs::write(show_dir.join("poster.jpg"), b"img").unwrap();
        fs::write(s1.join("Severance.S01E01-thumb.png"), b"img").unwrap();

        let scanned = handle_scan_folder(json!({
            "folderPath": dir,
            "currentYear": 2026
        }))
        .unwrap();
        assert_eq!(scanned["items"].as_array().unwrap().len(), 2);
        assert_eq!(scanned["unsupportedVideoCount"], 1);

        let art = handle_resolve_sidecar_artwork(json!({
            "mediaPath": ep_file,
            "libraryRoot": dir,
            "isEpisode": true
        }))
        .unwrap();
        assert!(art["posterPath"].as_str().unwrap().ends_with("poster.jpg"));
        assert!(art["thumbPath"].as_str().unwrap().ends_with("-thumb.png"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn groups_movies_audio_and_tv_shows_with_next_up() {
        let res = handle_group_items(json!({
            "items": [
                { "path": "/m/Dune.2021.mkv", "title": "Dune", "mediaKind": "video", "parsedKind": "movie" },
                { "path": "/a/Song.flac", "title": "Song", "mediaKind": "audio", "parsedKind": "audio" },
                { "path": "/t/S01E02.mkv", "title": "Ep 2", "showTitle": "Show A", "mediaKind": "video", "parsedKind": "episode", "season": 1, "episode": 2, "year": 2024, "isInProgress": true, "lastWatchedAt": "2026-12-30T00:00:00Z" },
                { "path": "/t/S01E01.mkv", "title": "Ep 1", "showTitle": "Show A", "mediaKind": "video", "parsedKind": "episode", "season": 1, "episode": 1, "year": 2024, "isCompleted": true }
            ]
        }))
        .unwrap();
        assert_eq!(res["movies"].as_array().unwrap().len(), 1);
        assert_eq!(res["audio"].as_array().unwrap().len(), 1);
        let shows = res["shows"].as_array().unwrap();
        assert_eq!(shows.len(), 1);
        assert_eq!(shows[0]["watchedEpisodes"], 1);
        assert_eq!(shows[0]["unwatchedEpisodes"], 1);
        assert_eq!(shows[0]["nextUpEpisodeId"], "/t/S01E02.mkv");
    }
}
