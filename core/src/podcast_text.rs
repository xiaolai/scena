use std::sync::OnceLock;

use regex::Regex;

use crate::{civil_from_days, days_from_civil, validated_https_url};

pub(crate) fn allowed_media_url(raw: &str, allow_local_file_urls: bool) -> Option<String> {
    allowed_media_url_with_http(raw, allow_local_file_urls, false)
}

pub(crate) fn allowed_media_url_with_http(
    raw: &str,
    allow_local_file_urls: bool,
    allow_http_feeds: bool,
) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(https) = validated_https_url(trimmed) {
        return Some(https.to_string());
    }
    if let Ok(u) = url::Url::parse(trimmed) {
        if allow_http_feeds && u.scheme() == "http" && u.host_str().is_some() {
            return Some(u.to_string());
        }
        if allow_local_file_urls && u.scheme() == "file" {
            return Some(u.to_string());
        }
    }
    None
}

pub fn parse_duration(raw: &str) -> Option<f64> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(direct) = trimmed.parse::<f64>() {
        return if direct.is_finite() && direct >= 0.0 {
            Some(direct)
        } else {
            None
        };
    }
    let raw_parts: Vec<&str> = trimmed.split(':').collect();
    if raw_parts.is_empty() || raw_parts.len() > 3 {
        return None;
    }
    let mut parts = Vec::with_capacity(raw_parts.len());
    for part in raw_parts {
        let val = part.trim().parse::<f64>().ok()?;
        if !val.is_finite() || val < 0.0 {
            return None;
        }
        parts.push(val);
    }
    match parts.len() {
        1 => Some(parts[0]),
        2 => Some(parts[0] * 60.0 + parts[1]),
        3 => Some(parts[0] * 3600.0 + parts[1] * 60.0 + parts[2]),
        _ => None,
    }
}

pub fn strip_html(raw: &str) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let removed = remove_scripts_and_tags(raw, false);
    let decoded = decode_html_entities(&removed);
    static WS_RE: OnceLock<Regex> = OnceLock::new();
    let ws = WS_RE.get_or_init(|| Regex::new(r"\s+").unwrap());
    ws.replace_all(&decoded, " ").trim().to_string()
}

pub fn strip_html_preserving_paragraphs(raw: &str) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let removed = remove_scripts_and_tags(raw, true);
    let decoded = decode_html_entities(&removed)
        .replace("\r\n", "\n")
        .replace('\r', "\n");
    static HWS_RE: OnceLock<Regex> = OnceLock::new();
    let hws = HWS_RE.get_or_init(|| Regex::new(r"[ \t]+").unwrap());
    let mut result = Vec::new();
    let mut empty_streak = 0usize;
    for line in decoded.split('\n') {
        let collapsed = hws.replace_all(line, " ");
        let trimmed = collapsed.trim();
        if trimmed.is_empty() {
            empty_streak += 1;
            if !result.is_empty() && empty_streak <= 1 {
                result.push(String::new());
            }
        } else {
            empty_streak = 0;
            result.push(trimmed.to_string());
        }
    }
    result.join("\n").trim().to_string()
}

fn remove_scripts_and_tags(raw: &str, preserve_breaks: bool) -> String {
    static SCRIPT_RE: OnceLock<Regex> = OnceLock::new();
    static STYLE_RE: OnceLock<Regex> = OnceLock::new();
    static LI_RE: OnceLock<Regex> = OnceLock::new();
    static BR_RE: OnceLock<Regex> = OnceLock::new();
    static TAG_RE: OnceLock<Regex> = OnceLock::new();
    let s1 = SCRIPT_RE
        .get_or_init(|| Regex::new(r"(?is)<script\b[^>]*>.*?</script>").unwrap())
        .replace_all(raw, "");
    let s2 = STYLE_RE
        .get_or_init(|| Regex::new(r"(?is)<style\b[^>]*>.*?</style>").unwrap())
        .replace_all(&s1, "");
    let s3 = if preserve_breaks {
        let a = LI_RE
            .get_or_init(|| Regex::new(r"(?i)<li\b[^>]*>").unwrap())
            .replace_all(&s2, "• ");
        BR_RE
            .get_or_init(|| Regex::new(r"(?i)<br\s*/?>|</(?:p|div|li|h[1-6]|tr)>").unwrap())
            .replace_all(&a, "\n")
            .into_owned()
    } else {
        s2.into_owned()
    };
    TAG_RE
        .get_or_init(|| Regex::new(r"<[^>]+>").unwrap())
        .replace_all(&s3, if preserve_breaks { "" } else { " " })
        .into_owned()
}

pub fn decode_html_entities(raw: &str) -> String {
    static NUM_RE: OnceLock<Regex> = OnceLock::new();
    let step = raw
        .replace("&nbsp;", " ")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&apos;", "'");
    let num_re = NUM_RE.get_or_init(|| Regex::new(r"&#(x?[0-9A-Fa-f]+);").unwrap());
    let decoded = num_re.replace_all(&step, |caps: &regex::Captures<'_>| {
        let token = &caps[1];
        let val = if let Some(hex) = token.strip_prefix('x').or_else(|| token.strip_prefix('X')) {
            u32::from_str_radix(hex, 16).ok()
        } else {
            token.parse::<u32>().ok()
        };
        val.and_then(char::from_u32)
            .map(|c| c.to_string())
            .unwrap_or_else(|| caps[0].to_string())
    });
    decoded.replace("&amp;", "&")
}

/// Parses RFC 2822 and ISO-8601 timestamps into `(iso_utc_string, epoch_seconds)`.
pub fn parse_date(raw: &str) -> Option<(String, i64)> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(res) = parse_iso8601(trimmed) {
        return Some(res);
    }
    parse_rfc2822(trimmed)
}

fn parse_iso8601(s: &str) -> Option<(String, i64)> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| {
        Regex::new(
            r"^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d+)?(Z|[+-]\d{2}:?\d{2})$",
        )
        .unwrap()
    });
    let caps = re.captures(s)?;
    let y: i32 = caps[1].parse().ok()?;
    let m: u32 = caps[2].parse().ok()?;
    let d: u32 = caps[3].parse().ok()?;
    let hh: i64 = caps[4].parse().ok()?;
    let mm: i64 = caps[5].parse().ok()?;
    let ss: i64 = caps[6].parse().ok()?;
    let offset = parse_tz_offset(&caps[7])?;
    build_epoch_and_iso(y, m, d, hh, mm, ss, offset)
}

fn parse_rfc2822(s: &str) -> Option<(String, i64)> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| {
        Regex::new(
            r"^(?:[A-Za-z]{3},\s+)?(\d{1,2})\s+([A-Za-z]{3})\s+(\d{4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s+([+-]\d{4}|[A-Za-z]{1,5})(?:\s*\([^)]*\))?$",
        )
        .unwrap()
    });
    let caps = re.captures(s)?;
    let d: u32 = caps[1].parse().ok()?;
    let m = month_number(&caps[2])?;
    let y: i32 = caps[3].parse().ok()?;
    let hh: i64 = caps[4].parse().ok()?;
    let mm: i64 = caps[5].parse().ok()?;
    let ss: i64 = match caps.get(6) {
        Some(sec) => sec.as_str().parse().ok()?,
        None => 0,
    };
    let offset = parse_tz_offset(&caps[7])?;
    build_epoch_and_iso(y, m, d, hh, mm, ss, offset)
}

fn month_number(abbr: &str) -> Option<u32> {
    match abbr.to_ascii_lowercase().as_str() {
        "jan" => Some(1),
        "feb" => Some(2),
        "mar" => Some(3),
        "apr" => Some(4),
        "may" => Some(5),
        "jun" => Some(6),
        "jul" => Some(7),
        "aug" => Some(8),
        "sep" => Some(9),
        "oct" => Some(10),
        "nov" => Some(11),
        "dec" => Some(12),
        _ => None,
    }
}

fn parse_tz_offset(tz: &str) -> Option<i64> {
    let upper = tz.to_ascii_uppercase();
    let named_hours: Option<i64> = match upper.as_str() {
        "Z" | "GMT" | "UTC" | "UT" => Some(0),
        "BST" | "CET" => Some(1),
        "CEST" => Some(2),
        "EDT" => Some(-4),
        "EST" | "CDT" => Some(-5),
        "CST" | "MDT" => Some(-6),
        "MST" | "PDT" => Some(-7),
        "PST" => Some(-8),
        "HKT" | "SGT" => Some(8),
        "JST" | "KST" => Some(9),
        _ => None,
    };
    if let Some(hours) = named_hours {
        return Some(hours * 3600);
    }
    if !(tz.starts_with('+') || tz.starts_with('-')) {
        return None;
    }
    let sign = if tz.starts_with('-') { -1i64 } else { 1i64 };
    let clean: String = tz[1..].chars().filter(|c| c.is_ascii_digit()).collect();
    if clean.len() != 4 {
        return None;
    }
    let oh: i64 = clean[..2].parse().ok()?;
    let om: i64 = clean[2..].parse().ok()?;
    Some(sign * (oh * 3600 + om * 60))
}

fn build_epoch_and_iso(
    y: i32,
    m: u32,
    d: u32,
    hh: i64,
    mm: i64,
    ss: i64,
    tz_offset: i64,
) -> Option<(String, i64)> {
    if !(1..=12).contains(&m) || !(1..=31).contains(&d) || hh >= 24 || mm >= 60 || ss >= 60 {
        return None;
    }
    let days = days_from_civil(y, m, d);
    if civil_from_days(days) != (y, m, d) {
        return None;
    }
    let epoch = days * 86_400 + hh * 3600 + mm * 60 + ss - tz_offset;
    let utc_days = epoch.div_euclid(86_400);
    let sod = epoch.rem_euclid(86_400);
    let (uy, um, ud) = civil_from_days(utc_days);
    let uh = sod / 3600;
    let umin = (sod % 3600) / 60;
    let us = sod % 60;
    Some((
        format!("{uy:04}-{um:02}-{ud:02}T{uh:02}:{umin:02}:{us:02}Z"),
        epoch,
    ))
}
