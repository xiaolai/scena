use std::sync::OnceLock;

use regex::Regex;

const MIN_VALID_YEAR: i32 = 1888;

pub(crate) fn leading_bracket_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^(?:\s*(?:\[[^\]]{1,40}\]|【[^】]{1,40}】))+\s*").unwrap())
}

pub(crate) fn trailing_bracket_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?:\s*(?:\[[^\]]{1,40}\]|【[^】]{1,40}】))+\s*$").unwrap())
}

pub(crate) fn paren_year_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\((\d{4})\)").unwrap())
}

pub(crate) fn year_token_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?:^|[\s._\-])(\d{4})(?:$|[\s._\-\)])").unwrap())
}

pub(crate) fn release_tag_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"(?i)(?:^|[\s._\-\(\[])(2160p|4k|uhd|1080p|1080i|720p|480p|576p|bluray|blu-ray|bdrip|brrip|remux|web-?dl|webrip|hdtv|dvdrip|dvdscr|cam|tc|ts|hdcam|x264|x265|h\.?264|h\.?265|hevc|avc|av1|vp9|xvid|10bit|8bit|hdr10\+?|hdr|dolby[\s._\-]?vision|dovi|hlg|dts-?hd|dts|truehd|atmos|eac3|ddp\s*5\.1|dd5\.1|ac3|aac|flac|opus|mp3|proper|repack|extended|uncut|unrated|directors?\.cut|chs|cht|gb|big5|dual[\s._\-]?audio|multi|国语|粤语|中字|双语)(?:$|[\s._\-\]\)])",
        )
        .unwrap()
    })
}

pub(crate) fn trailing_group_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\s*-[A-Za-z0-9]{2,20}$").unwrap())
}

pub(crate) fn season_folder_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"(?i)^(?:season[\s._\-]*(\d{1,2})|s(\d{1,2})|第\s*([0-9零〇一二三四五六七八九十百]{1,4})\s*季)$")
            .unwrap()
    })
}

pub(crate) fn extract_title_and_year(raw: &str, max_year: i32) -> (String, Option<i32>) {
    let head = strip_release_tail(raw);
    if let Some(last_paren) = paren_year_re().captures_iter(&head).last() {
        if let (Some(full), Some(yg)) = (last_paren.get(0), last_paren.get(1)) {
            if let Ok(y) = yg.as_str().parse::<i32>() {
                if (MIN_VALID_YEAR..=max_year).contains(&y) {
                    let mut without_year = head.clone();
                    without_year.replace_range(full.start()..full.end(), " ");
                    let title = normalize_separators(&without_year);
                    if !title.is_empty() {
                        return (title, Some(y));
                    }
                }
            }
        }
    }

    let mut matches = Vec::new();
    let mut offset = 0usize;
    while let Some(caps) = year_token_re().captures_at(&head, offset) {
        let g = caps.get(1).unwrap();
        matches.push((g.start(), g.as_str()));
        offset = g.end();
    }
    for (start, y_str) in matches.into_iter().rev() {
        if let Ok(y) = y_str.parse::<i32>() {
            if (MIN_VALID_YEAR..=max_year).contains(&y) {
                let prefix = normalize_separators(&head[..start]);
                if !prefix.is_empty() {
                    return (prefix, Some(y));
                }
            }
        }
    }
    (normalize_separators(&head), None)
}

pub(crate) fn extract_standalone_year(raw: &str, max_year: i32) -> Option<i32> {
    let mut offset = 0usize;
    while let Some(caps) = year_token_re().captures_at(raw, offset) {
        let g = caps.get(1)?;
        offset = g.end();
        if let Ok(y) = g.as_str().parse::<i32>() {
            if (MIN_VALID_YEAR..=max_year).contains(&y) {
                return Some(y);
            }
        }
    }
    None
}

pub(crate) fn is_only_year(text: &str, max_year: i32) -> bool {
    text.len() == 4
        && text
            .parse::<i32>()
            .map(|y| (MIN_VALID_YEAR..=max_year).contains(&y))
            .unwrap_or(false)
}

pub(crate) fn strip_release_tail(text: &str) -> String {
    if let Some(m) = release_tag_re().find(text) {
        text[..m.start()].to_string()
    } else {
        text.to_string()
    }
}

pub(crate) fn strip_outer_brackets(text: &str) -> String {
    let s1 = leading_bracket_re().replace(text, "");
    let s2 = trailing_bracket_re().replace(&s1, "");
    let s3 = if release_tag_re().is_match(&s2) {
        trailing_group_re().replace(&s2, "").into_owned()
    } else {
        s2.into_owned()
    };
    s3.trim().to_string()
}

pub(crate) fn normalize_separators(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let mut out = String::with_capacity(text.len());
    for i in 0..chars.len() {
        let ch = chars[i];
        if ch == '_' {
            out.push(' ');
        } else if ch == '.' {
            let prev_digit = i > 0 && chars[i - 1].is_numeric();
            let next_digit = i + 1 < chars.len() && chars[i + 1].is_numeric();
            out.push(if prev_digit && next_digit { '.' } else { ' ' });
        } else {
            out.push(ch);
        }
    }
    let collapsed = out.split_whitespace().collect::<Vec<_>>().join(" ");
    collapsed
        .trim_matches(|c: char| {
            matches!(
                c,
                '-' | '–' | '—' | '_' | ':' | '·' | '(' | ')' | '[' | ']' | '【' | '】' | ' '
            )
        })
        .to_string()
}

pub(crate) fn trim_title_edges(text: &str) -> &str {
    text.trim_matches(|c: char| matches!(c, '-' | '–' | '—' | '_' | ':' | '·' | ' '))
}

pub(crate) fn extract_source_tags(raw: &str) -> Vec<String> {
    let lower = raw.to_lowercase();
    let rules: &[(&str, &[&str])] = &[
        ("4K", &["2160p", "4k", "uhd"]),
        ("1080p", &["1080p", "1080i"]),
        ("720p", &["720p"]),
        ("480p", &["480p"]),
        ("HDR", &["hdr10+", "hdr10", "hdr", "hlg"]),
        (
            "DV",
            &["dolby.vision", "dolby vision", "dolby_vision", "dovi", "dv"],
        ),
        ("BluRay", &["bluray", "blu-ray", "bdrip", "brrip", "remux"]),
        ("WEB-DL", &["web-dl", "webdl"]),
        ("WEBRip", &["webrip"]),
        ("HDTV", &["hdtv"]),
        ("HEVC", &["hevc", "x265", "h.265", "h265"]),
        ("AVC", &["avc", "x264", "h.264", "h264"]),
        ("AV1", &["av1"]),
        ("Atmos", &["atmos"]),
        ("TrueHD", &["truehd"]),
        ("DTS-HD", &["dts-hd", "dtshd"]),
    ];
    rules
        .iter()
        .filter(|(_, needles)| needles.iter().any(|n| matches_token(n, &lower)))
        .map(|(label, _)| (*label).to_string())
        .collect()
}

pub(crate) fn matches_token(needle: &str, haystack: &str) -> bool {
    let mut start = 0;
    while let Some(rel) = haystack[start..].find(needle) {
        let abs = start + rel;
        let end = abs + needle.len();
        let before_ok = haystack[..abs]
            .chars()
            .next_back()
            .map(|c| !c.is_ascii_alphanumeric())
            .unwrap_or(true);
        let after_ok = haystack[end..]
            .chars()
            .next()
            .map(|c| !c.is_ascii_alphanumeric())
            .unwrap_or(true);
        if before_ok && after_ok {
            return true;
        }
        start = end;
    }
    false
}

pub(crate) fn parse_season_folder(name: &str) -> Option<i32> {
    let caps = season_folder_re().captures(name.trim())?;
    if let Some(m) = caps.get(1) {
        return m.as_str().parse().ok();
    }
    if let Some(m) = caps.get(2) {
        return m.as_str().parse().ok();
    }
    if let Some(m) = caps.get(3) {
        return parse_arabic_or_chinese_number(m.as_str());
    }
    None
}

pub(crate) fn parse_arabic_or_chinese_number(raw: &str) -> Option<i32> {
    if let Ok(direct) = raw.parse::<i32>() {
        return Some(direct);
    }
    let mut total = 0i32;
    let mut current = 0i32;
    for ch in raw.chars() {
        match ch {
            '零' | '〇' => current = 0,
            '一' => current = 1,
            '二' => current = 2,
            '三' => current = 3,
            '四' => current = 4,
            '五' => current = 5,
            '六' => current = 6,
            '七' => current = 7,
            '八' => current = 8,
            '九' => current = 9,
            '十' => {
                total += if current == 0 { 1 } else { current } * 10;
                current = 0;
            }
            '百' => {
                total += if current == 0 { 1 } else { current } * 100;
                current = 0;
            }
            _ => return None,
        }
    }
    let result = total + current;
    if result > 0 {
        Some(result)
    } else {
        None
    }
}
