use std::collections::HashMap;
use std::sync::OnceLock;

use regex::Regex;
use serde::{Deserialize, Serialize};

pub use crate::subtitle_decode::decode_text;
use crate::CoreError;

pub const MAX_SUBTITLE_BYTES: usize = 16 * 1024 * 1024;
const LOOKBACK_WINDOW: usize = 16;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SubtitleFormat {
    Srt,
    Vtt,
    Ass,
    Ssa,
}

impl SubtitleFormat {
    pub fn parse(raw: &str) -> Result<Self, CoreError> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "srt" => Ok(Self::Srt),
            "vtt" => Ok(Self::Vtt),
            "ass" => Ok(Self::Ass),
            "ssa" => Ok(Self::Ssa),
            other => Err(CoreError::new(
                "unsupportedFormat",
                format!("Unsupported subtitle format: .{other}"),
            )),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SubtitleCue {
    pub id: usize,
    pub start_time: f64,
    pub end_time: f64,
    pub text: String,
}

pub fn parse_bytes(data: &[u8], format: SubtitleFormat) -> Result<Vec<SubtitleCue>, CoreError> {
    let text = decode_text(data)?;
    Ok(parse_text(&text, format))
}

pub fn parse_text(raw_text: &str, format: SubtitleFormat) -> Vec<SubtitleCue> {
    let normalized = normalize_line_endings(raw_text);
    let raw_cues = match format {
        SubtitleFormat::Srt => parse_srt(&normalized),
        SubtitleFormat::Vtt => parse_vtt(&normalized),
        SubtitleFormat::Ass | SubtitleFormat::Ssa => parse_ass(&normalized),
    };
    sort_and_reindex(raw_cues)
}

pub fn cue_text(cues: &[SubtitleCue], time: f64) -> Option<String> {
    if !time.is_finite() || time < 0.0 || cues.is_empty() {
        return None;
    }
    let mut low = 0usize;
    let mut high = cues.len() as isize - 1;
    let mut candidate: isize = -1;
    while low as isize <= high {
        let mid = low + ((high as usize - low) / 2);
        if cues[mid].start_time <= time {
            candidate = mid as isize;
            low = mid + 1;
        } else {
            high = mid as isize - 1;
        }
    }
    if candidate < 0 {
        return None;
    }
    let cand = candidate as usize;
    let floor = cand.saturating_sub(LOOKBACK_WINDOW);
    let mut active: Vec<&str> = Vec::new();
    for cue in &cues[floor..=cand] {
        if cue.start_time <= time && time < cue.end_time && !active.contains(&cue.text.as_str()) {
            active.push(&cue.text);
        }
    }
    if active.is_empty() {
        None
    } else {
        Some(active.join("\n"))
    }
}

fn split_blank_line_blocks(text: &str) -> Vec<Vec<&str>> {
    let mut blocks = Vec::new();
    let mut current = Vec::new();
    for raw_line in text.split('\n') {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() {
            if !current.is_empty() {
                blocks.push(std::mem::take(&mut current));
            }
        } else {
            current.push(trimmed);
        }
    }
    if !current.is_empty() {
        blocks.push(current);
    }
    blocks
}

fn parse_srt(text: &str) -> Vec<SubtitleCue> {
    let mut result = Vec::new();
    for lines in split_blank_line_blocks(text) {
        let timing_idx = if lines[0].contains("-->") {
            0
        } else if lines.len() >= 2 && lines[1].contains("-->") {
            1
        } else {
            continue;
        };
        let Some((start, end)) = parse_timing_line(lines[timing_idx]) else {
            continue;
        };
        if !(end > start && start.is_finite() && end.is_finite()) {
            continue;
        }
        let body = lines[timing_idx + 1..].join("\n");
        let cleaned = strip_basic_html_tags(&body).trim().to_string();
        if !cleaned.is_empty() {
            result.push(SubtitleCue {
                id: result.len(),
                start_time: start,
                end_time: end,
                text: cleaned,
            });
        }
    }
    result
}

fn parse_vtt(text: &str) -> Vec<SubtitleCue> {
    let mut result = Vec::new();
    for (block_idx, lines) in split_blank_line_blocks(text).into_iter().enumerate() {
        let first_upper = lines[0].to_uppercase();
        if block_idx == 0 && first_upper.starts_with("WEBVTT") {
            continue;
        }
        if first_upper == "NOTE"
            || first_upper.starts_with("NOTE ")
            || first_upper.starts_with("NOTE\t")
            || first_upper == "STYLE"
            || first_upper.starts_with("STYLE ")
            || first_upper == "REGION"
            || first_upper.starts_with("REGION ")
        {
            continue;
        }
        let timing_idx = if lines[0].contains("-->") {
            0
        } else if lines.len() >= 2 && lines[1].contains("-->") {
            1
        } else {
            continue;
        };
        let Some((start, end)) = parse_timing_line(lines[timing_idx]) else {
            continue;
        };
        if !(end > start && start.is_finite() && end.is_finite()) {
            continue;
        }
        let body = lines[timing_idx + 1..].join("\n");
        let cleaned = strip_vtt_tags(&body).trim().to_string();
        if !cleaned.is_empty() {
            result.push(SubtitleCue {
                id: result.len(),
                start_time: start,
                end_time: end,
                text: cleaned,
            });
        }
    }
    result
}

fn parse_ass(text: &str) -> Vec<SubtitleCue> {
    let mut in_events = false;
    let mut columns: HashMap<String, usize> = HashMap::new();
    let mut column_count = 10usize;
    let mut result = Vec::new();

    for raw_line in text.split('\n') {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with(';') {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            let section = line[1..line.len() - 1].trim().to_ascii_lowercase();
            in_events = section == "events";
            continue;
        }
        if !in_events {
            continue;
        }
        let lower = line.to_ascii_lowercase();
        if lower.starts_with("format:") {
            let payload = &line["format:".len()..];
            let names: Vec<String> = payload
                .split(',')
                .map(|s| s.trim().to_ascii_lowercase())
                .collect();
            if !names.is_empty() {
                column_count = names.len();
                columns.clear();
                for (idx, name) in names.into_iter().enumerate() {
                    columns.insert(name, idx);
                }
            }
            continue;
        }
        if !lower.starts_with("dialogue:") {
            continue;
        }
        let payload = &line["dialogue:".len()..];
        let start_idx = *columns.get("start").unwrap_or(&1);
        let end_idx = *columns.get("end").unwrap_or(&2);
        let text_idx = *columns
            .get("text")
            .unwrap_or(&column_count.saturating_sub(1));
        let max_idx = start_idx.max(end_idx).max(text_idx);
        let effective_cols = column_count.max(max_idx + 1);
        let fields: Vec<&str> = payload.splitn(effective_cols, ',').collect();
        if fields.len() <= max_idx {
            continue;
        }
        let (Some(start), Some(end)) = (
            parse_timestamp(fields[start_idx]),
            parse_timestamp(fields[end_idx]),
        ) else {
            continue;
        };
        if !(end > start && start.is_finite() && end.is_finite()) {
            continue;
        }
        let cleaned = clean_ass_text(fields[text_idx]);
        if !cleaned.is_empty() {
            result.push(SubtitleCue {
                id: result.len(),
                start_time: start,
                end_time: end,
                text: cleaned,
            });
        }
    }
    result
}

fn clean_ass_text(raw: &str) -> String {
    let mut output = String::with_capacity(raw.len());
    let mut drawing_mode = 0i32;
    let mut rest = raw;

    while let Some(ch) = rest.chars().next() {
        let ch_len = ch.len_utf8();
        if ch == '{' {
            if let Some(close_rel) = rest.find('}') {
                let tag_content = &rest[1..close_rel];
                if let Some(new_mode) = parse_ass_drawing_mode(tag_content) {
                    drawing_mode = new_mode;
                }
                rest = &rest[close_rel + 1..];
                continue;
            }
        }
        if drawing_mode == 0 {
            if ch == '\\' {
                let after = &rest[ch_len..];
                if let Some(next) = after.chars().next() {
                    if next == 'N' || next == 'n' {
                        output.push('\n');
                        rest = &after[next.len_utf8()..];
                        continue;
                    } else if next == 'h' {
                        output.push('\u{00A0}');
                        rest = &after[next.len_utf8()..];
                        continue;
                    }
                }
            }
            output.push(ch);
        }
        rest = &rest[ch_len..];
    }

    output
        .split('\n')
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect::<Vec<_>>()
        .join("\n")
}

fn parse_ass_drawing_mode(tag_content: &str) -> Option<i32> {
    let mut latest = None;
    let bytes = tag_content.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'\\' && i + 1 < bytes.len() && bytes[i + 1] == b'p' {
            let start = i + 2;
            let mut end = start;
            while end < bytes.len() && bytes[end].is_ascii_digit() {
                end += 1;
            }
            if end > start {
                if let Ok(val) = tag_content[start..end].parse::<i32>() {
                    latest = Some(val);
                }
                i = end;
                continue;
            }
        }
        i += 1;
    }
    latest
}

fn normalize_line_endings(text: &str) -> String {
    text.replace("\r\n", "\n").replace('\r', "\n")
}

fn parse_timing_line(line: &str) -> Option<(f64, f64)> {
    let (left, right) = line.split_once("-->")?;
    let start_raw = left.trim();
    let end_raw = right.split_whitespace().next()?;
    let start = parse_timestamp(start_raw)?;
    let end = parse_timestamp(end_raw)?;
    if !start.is_finite() || !end.is_finite() {
        return None;
    }
    Some((start, end))
}

pub fn parse_timestamp(raw: &str) -> Option<f64> {
    let trimmed = raw.trim();
    let parts: Vec<&str> = trimmed.split(':').collect();
    if parts.len() != 2 && parts.len() != 3 {
        return None;
    }
    let (hours, minutes_part, seconds_part) = if parts.len() == 3 {
        let h = parse_ascii_uint(parts[0])?;
        (h as f64, parts[1], parts[2])
    } else {
        (0.0, parts[0], parts[1])
    };
    let minutes = parse_ascii_uint(minutes_part)?;
    if minutes >= 60 {
        return None;
    }
    let normalized_sec = seconds_part.replace(',', ".");
    let sec_parts: Vec<&str> = normalized_sec.split('.').collect();
    if sec_parts.len() != 1 && sec_parts.len() != 2 {
        return None;
    }
    let whole_sec = parse_ascii_uint(sec_parts[0])?;
    if whole_sec >= 60 {
        return None;
    }
    let fraction = if sec_parts.len() == 2 {
        let frac_str = sec_parts[1];
        if frac_str.is_empty() || !frac_str.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        let val = format!("0.{frac_str}").parse::<f64>().ok()?;
        if !val.is_finite() || val < 0.0 {
            return None;
        }
        val
    } else {
        0.0
    };
    let total = hours * 3600.0 + (minutes as f64) * 60.0 + (whole_sec as f64) + fraction;
    if total.is_finite() && total >= 0.0 {
        Some(total)
    } else {
        None
    }
}

fn parse_ascii_uint(raw: &str) -> Option<u64> {
    if raw.is_empty() || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    raw.parse::<u64>().ok()
}

fn strip_basic_html_tags(text: &str) -> String {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| {
        Regex::new(r"(?i)</?(?:i|b|u|s|font|span|div|ruby|rt|em|strong)(?:\s[^>]*)?>").unwrap()
    });
    decode_html_entities(&re.replace_all(text, ""))
}

fn strip_vtt_tags(text: &str) -> String {
    static TAG_RE: OnceLock<Regex> = OnceLock::new();
    static TS_RE: OnceLock<Regex> = OnceLock::new();
    let tag_re = TAG_RE.get_or_init(|| {
        Regex::new(r"(?i)</?(?:v|c|i|b|u|s|lang|ruby|rt)(?:[.\s][^>]*)?>").unwrap()
    });
    let ts_re = TS_RE.get_or_init(|| Regex::new(r"<\d{1,2}:\d{2}(?::\d{2})?\.\d{1,3}>").unwrap());
    let s1 = tag_re.replace_all(text, "");
    let s2 = ts_re.replace_all(&s1, "");
    decode_html_entities(&s2)
}

fn decode_html_entities(text: &str) -> String {
    text.replace("&nbsp;", "\u{00A0}")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&apos;", "'")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&amp;", "&")
}

fn sort_and_reindex(cues: Vec<SubtitleCue>) -> Vec<SubtitleCue> {
    let mut indexed: Vec<(usize, SubtitleCue)> = cues.into_iter().enumerate().collect();
    indexed.sort_by(|(li, lc), (ri, rc)| {
        lc.start_time
            .total_cmp(&rc.start_time)
            .then_with(|| lc.end_time.total_cmp(&rc.end_time))
            .then_with(|| li.cmp(ri))
    });
    indexed
        .into_iter()
        .enumerate()
        .map(|(id, (_, mut cue))| {
            cue.id = id;
            cue
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn srt_splits_on_whitespace_only_blank_lines() {
        let raw = "1\r\n00:00:01,000 --> 00:00:02,000\r\nHello\r\n   \t \r\n2\r\n00:00:03,000 --> 00:00:04,000\r\nWorld\r\n \r\n3\r\n00:00:05,000 --> 00:00:06,000\r\nAgain\r\n";
        let cues = parse_text(raw, SubtitleFormat::Srt);
        assert_eq!(cues.len(), 3);
        assert_eq!(cues[0].text, "Hello");
        assert_eq!(cues[1].text, "World");
        assert_eq!(cues[2].text, "Again");
    }

    #[test]
    fn vtt_splits_on_whitespace_only_blank_lines_and_leading_blank() {
        let raw = "  \nWEBVTT\n\t \n00:00:01.000 --> 00:00:02.500\nFirst line\n   \n00:00:03.000 --> 00:00:04.500\nSecond line\n";
        let cues = parse_text(raw, SubtitleFormat::Vtt);
        assert_eq!(cues.len(), 2);
        assert_eq!(cues[0].text, "First line");
        assert_eq!(cues[1].text, "Second line");
    }
}
