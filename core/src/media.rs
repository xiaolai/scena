use std::path::Path;
use std::sync::OnceLock;

use regex::Regex;
use serde::{Deserialize, Serialize};

pub use crate::media_nfo::{
    parse_nfo, NFOCastMember, NFOMetadata, NFORatingEntry, NFORootKind, MAX_NFO_BYTES,
    MAX_NFO_CAST_COUNT,
};

const AUDIO_EXTENSIONS: &[&str] = &[
    "mp3", "m4a", "flac", "wav", "aiff", "m4b", "caf", "alac", "aac", "ogg", "opus",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MediaItemKind {
    Movie,
    Episode,
    Audio,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ParsedMediaFilename {
    pub kind: MediaItemKind,
    pub title: String,
    pub year: Option<i32>,
    pub season: Option<i32>,
    pub episode: Option<i32>,
    pub episode_end: Option<i32>,
    pub episode_title: Option<String>,
    pub source_tags: Vec<String>,
}

fn sxx_eyy_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"(?i)(?:^|[\s._\-\[\(【\p{Han}])(S(\d{1,2})[\s._\-]?E(\d{1,3})(?:[\s._\-]?E(\d{1,3}))?)(?:$|[\s._\-\]\)】\p{Han}])",
        )
        .unwrap()
    })
}

fn nxnn_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"(?i)(?:^|[\s._\-\[\(【])((\d{1,2})x(\d{1,3})(?:[\s._\-]?x?(\d{1,3}))?)(?:$|[\s._\-\]\)】])",
        )
        .unwrap()
    })
}

fn cjk_season_ep_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"第\s*([0-9零〇一二三四五六七八九十百]{1,4})\s*季[\s._\-]*第\s*([0-9零〇一二三四五六七八九十百]{1,4})\s*[集话期]",
        )
        .unwrap()
    })
}

fn cjk_ep_only_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"第\s*([0-9零〇一二三四五六七八九十百]{1,4})\s*[集话期]").unwrap()
    })
}

fn ep_token_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"(?i)(?:^|[\s._\-\[\(【\p{Han}])((?:EP\.?|E)(\d{1,3})(?:[\s._\-]?(?:EP\.?|E)(\d{1,3}))?)(?:$|[\s._\-\]\)】\p{Han}])",
        )
        .unwrap()
    })
}

fn leading_ep_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^(\d{1,3})(?:[\s._\-]+(.*))?$").unwrap())
}

use crate::media_cleanup::{
    extract_source_tags, extract_standalone_year, extract_title_and_year, is_only_year,
    normalize_separators, parse_arabic_or_chinese_number, parse_season_folder,
    strip_outer_brackets, strip_release_tail, trim_title_edges,
};

pub fn parse_filename(raw_path: &str, current_year: i32) -> ParsedMediaFilename {
    let path = Path::new(raw_path);
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();
    let raw_stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or(raw_path);
    let max_year = current_year + 1;

    if AUDIO_EXTENSIONS.contains(&ext.as_str()) {
        let cleaned = normalize_separators(raw_stem);
        return ParsedMediaFilename {
            kind: MediaItemKind::Audio,
            title: if cleaned.is_empty() {
                raw_stem.to_string()
            } else {
                cleaned
            },
            year: None,
            season: None,
            episode: None,
            episode_end: None,
            episode_title: None,
            source_tags: Vec::new(),
        };
    }

    let parent_dir = path.parent();
    let parent_name = parent_dir
        .and_then(|p| p.file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("");
    let grandparent_name = parent_dir
        .and_then(|p| p.parent())
        .and_then(|p| p.file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("");
    let folder_season = parse_season_folder(parent_name);
    let source_tags = extract_source_tags(raw_stem);
    let stripped = strip_outer_brackets(raw_stem);

    if let Some(tv) = match_sxx_eyy(
        &stripped,
        folder_season,
        parent_name,
        grandparent_name,
        max_year,
        &source_tags,
    ) {
        return tv;
    }
    if let Some(tv) = match_nxnn(
        &stripped,
        folder_season,
        parent_name,
        grandparent_name,
        max_year,
        &source_tags,
    ) {
        return tv;
    }
    if let Some(tv) = match_cjk(
        &stripped,
        folder_season,
        parent_name,
        grandparent_name,
        max_year,
        &source_tags,
    ) {
        return tv;
    }
    if let Some(tv) = match_ep(
        &stripped,
        folder_season,
        parent_name,
        grandparent_name,
        max_year,
        &source_tags,
    ) {
        return tv;
    }
    if let Some(season) = folder_season {
        if let Some(tv) =
            match_folder_fallback(&stripped, season, grandparent_name, max_year, &source_tags)
        {
            return tv;
        }
    }

    let (movie_title, movie_year) = extract_title_and_year(&stripped, max_year);
    let final_title = if movie_title.is_empty() {
        normalize_separators(raw_stem)
    } else {
        movie_title
    };
    ParsedMediaFilename {
        kind: MediaItemKind::Movie,
        title: if final_title.is_empty() {
            raw_stem.to_string()
        } else {
            final_title
        },
        year: movie_year,
        season: None,
        episode: None,
        episode_end: None,
        episode_title: None,
        source_tags,
    }
}

fn match_sxx_eyy(
    text: &str,
    parent_season: Option<i32>,
    parent_name: &str,
    grandparent_name: &str,
    max_year: i32,
    tags: &[String],
) -> Option<ParsedMediaFilename> {
    let caps = sxx_eyy_re().captures(text)?;
    let token = caps.get(1)?;
    let s: i32 = caps.get(2)?.as_str().parse().ok()?;
    let e: i32 = caps.get(3)?.as_str().parse().ok()?;
    if !(0..=99).contains(&s) || !(0..=999).contains(&e) {
        return None;
    }
    let e_end = caps
        .get(4)
        .and_then(|m| m.as_str().parse::<i32>().ok())
        .filter(|&v| v > e);
    Some(build_episode(
        text,
        token.start()..token.end(),
        s,
        e,
        e_end,
        parent_season,
        parent_name,
        grandparent_name,
        max_year,
        tags,
    ))
}

fn match_nxnn(
    text: &str,
    parent_season: Option<i32>,
    parent_name: &str,
    grandparent_name: &str,
    max_year: i32,
    tags: &[String],
) -> Option<ParsedMediaFilename> {
    let caps = nxnn_re().captures(text)?;
    let token = caps.get(1)?;
    let s: i32 = caps.get(2)?.as_str().parse().ok()?;
    let e: i32 = caps.get(3)?.as_str().parse().ok()?;
    if !(1..=99).contains(&s) || !(0..=999).contains(&e) {
        return None;
    }
    let e_end = caps
        .get(4)
        .and_then(|m| m.as_str().parse::<i32>().ok())
        .filter(|&v| v > e);
    Some(build_episode(
        text,
        token.start()..token.end(),
        s,
        e,
        e_end,
        parent_season,
        parent_name,
        grandparent_name,
        max_year,
        tags,
    ))
}

fn match_cjk(
    text: &str,
    parent_season: Option<i32>,
    parent_name: &str,
    grandparent_name: &str,
    max_year: i32,
    tags: &[String],
) -> Option<ParsedMediaFilename> {
    if let Some(caps) = cjk_season_ep_re().captures(text) {
        let full = caps.get(0)?;
        let s = parse_arabic_or_chinese_number(caps.get(1)?.as_str())?;
        let e = parse_arabic_or_chinese_number(caps.get(2)?.as_str())?;
        return Some(build_episode(
            text,
            full.start()..full.end(),
            s,
            e,
            None,
            parent_season,
            parent_name,
            grandparent_name,
            max_year,
            tags,
        ));
    }
    if let Some(caps) = cjk_ep_only_re().captures(text) {
        let full = caps.get(0)?;
        let e = parse_arabic_or_chinese_number(caps.get(1)?.as_str())?;
        return Some(build_episode(
            text,
            full.start()..full.end(),
            parent_season.unwrap_or(1),
            e,
            None,
            parent_season,
            parent_name,
            grandparent_name,
            max_year,
            tags,
        ));
    }
    None
}

fn match_ep(
    text: &str,
    parent_season: Option<i32>,
    parent_name: &str,
    grandparent_name: &str,
    max_year: i32,
    tags: &[String],
) -> Option<ParsedMediaFilename> {
    let mut offset = 0usize;
    while let Some(caps) = ep_token_re().captures_at(text, offset) {
        let token = caps.get(1)?;
        let digits = caps.get(2)?;
        offset = token.end();
        let Ok(e) = digits.as_str().parse::<i32>() else {
            continue;
        };
        if !(0..=999).contains(&e) {
            continue;
        }
        if let Some(prev) = text[..token.start()].chars().next_back() {
            if prev.is_ascii_alphanumeric() {
                continue;
            }
        }
        if let Some(next) = text[token.end()..].chars().next() {
            if next.is_ascii_alphanumeric() {
                continue;
            }
        }
        let e_end = caps
            .get(3)
            .and_then(|m| m.as_str().parse::<i32>().ok())
            .filter(|&v| v > e);
        return Some(build_episode(
            text,
            token.start()..token.end(),
            parent_season.unwrap_or(1),
            e,
            e_end,
            parent_season,
            parent_name,
            grandparent_name,
            max_year,
            tags,
        ));
    }
    None
}

fn match_folder_fallback(
    stem: &str,
    season: i32,
    show_folder_name: &str,
    max_year: i32,
    tags: &[String],
) -> Option<ParsedMediaFilename> {
    let caps = leading_ep_re().captures(stem)?;
    let e_str = caps.get(1)?.as_str();
    if e_str.len() > 3 {
        return None;
    }
    let e: i32 = e_str.parse().ok()?;
    if !(0..=999).contains(&e) {
        return None;
    }
    let ep_title = caps
        .get(2)
        .map(|m| normalize_separators(&strip_release_tail(m.as_str())))
        .filter(|s| !s.is_empty());
    let (show_title, show_year) =
        extract_title_and_year(&strip_outer_brackets(show_folder_name), max_year);
    if show_title.is_empty() {
        return None;
    }
    Some(ParsedMediaFilename {
        kind: MediaItemKind::Episode,
        title: show_title,
        year: show_year,
        season: Some(season),
        episode: Some(e),
        episode_end: None,
        episode_title: ep_title,
        source_tags: tags.to_vec(),
    })
}

#[allow(clippy::too_many_arguments)]
fn build_episode(
    text: &str,
    range: std::ops::Range<usize>,
    season: i32,
    episode: i32,
    episode_end: Option<i32>,
    parent_season: Option<i32>,
    parent_name: &str,
    grandparent_name: &str,
    max_year: i32,
    tags: &[String],
) -> ParsedMediaFilename {
    let before = &text[..range.start];
    let after = &text[range.end..];
    let (mut show_title, mut show_year) = extract_title_and_year(before, max_year);
    let folder_candidate = if parent_season.is_some() {
        grandparent_name
    } else {
        parent_name
    };
    if show_title.is_empty() {
        let (ft, fy) = extract_title_and_year(&strip_outer_brackets(folder_candidate), max_year);
        show_title = ft;
        if show_year.is_none() {
            show_year = fy;
        }
    } else if show_year.is_none() {
        let (ft, fy) = extract_title_and_year(&strip_outer_brackets(folder_candidate), max_year);
        if ft.to_lowercase() == show_title.to_lowercase() {
            show_year = fy;
        }
    }
    if show_year.is_none() {
        show_year = extract_standalone_year(after, max_year);
    }
    let tail = normalize_separators(&strip_release_tail(after));
    let tail = trim_title_edges(&tail);
    let episode_title = if tail.is_empty() || is_only_year(tail, max_year) {
        None
    } else {
        Some(tail.to_string())
    };
    ParsedMediaFilename {
        kind: MediaItemKind::Episode,
        title: if show_title.is_empty() {
            "Unknown Show".to_string()
        } else {
            show_title
        },
        year: show_year,
        season: Some(season),
        episode: Some(episode),
        episode_end,
        episode_title,
        source_tags: tags.to_vec(),
    }
}
