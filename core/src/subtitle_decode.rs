use encoding_rs::{BIG5, GB18030};

use crate::subtitle::MAX_SUBTITLE_BYTES;
use crate::{decode_utf16_bytes, decode_utf32_bytes, CoreError};

pub fn decode_text(data: &[u8]) -> Result<String, CoreError> {
    if data.is_empty() {
        return Err(CoreError::new(
            "noCuesFound",
            "No playable subtitle cues found in file.",
        ));
    }
    if data.len() > MAX_SUBTITLE_BYTES {
        return Err(CoreError::new(
            "fileTooLarge",
            format!("Subtitle file exceeds 16 MB ({} bytes).", data.len()),
        ));
    }

    if data.len() >= 4 && data[0] == 0xFF && data[1] == 0xFE && data[2] == 0x00 && data[3] == 0x00 {
        let s = decode_utf32_bytes(&data[4..], true).ok_or_else(|| {
            CoreError::new("binaryOrCorruptData", "Invalid UTF-32 LE subtitle data.")
        })?;
        return validate_decoded_text(s);
    }
    if data.len() >= 4 && data[0] == 0x00 && data[1] == 0x00 && data[2] == 0xFE && data[3] == 0xFF {
        let s = decode_utf32_bytes(&data[4..], false).ok_or_else(|| {
            CoreError::new("binaryOrCorruptData", "Invalid UTF-32 BE subtitle data.")
        })?;
        return validate_decoded_text(s);
    }
    if data.len() >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF {
        let s = std::str::from_utf8(&data[3..]).map_err(|_| {
            CoreError::new("binaryOrCorruptData", "Invalid UTF-8 BOM subtitle data.")
        })?;
        return validate_decoded_text(s.to_string());
    }
    if data.len() >= 2 && data[0] == 0xFF && data[1] == 0xFE {
        let s = decode_utf16_bytes(&data[2..], true).ok_or_else(|| {
            CoreError::new("binaryOrCorruptData", "Invalid UTF-16 LE subtitle data.")
        })?;
        return validate_decoded_text(s);
    }
    if data.len() >= 2 && data[0] == 0xFE && data[1] == 0xFF {
        let s = decode_utf16_bytes(&data[2..], false).ok_or_else(|| {
            CoreError::new("binaryOrCorruptData", "Invalid UTF-16 BE subtitle data.")
        })?;
        return validate_decoded_text(s);
    }
    if let Some(little_endian) = detect_bomless_utf16(data) {
        let s = decode_utf16_bytes(data, little_endian).ok_or_else(|| {
            CoreError::new(
                "binaryOrCorruptData",
                "Invalid BOM-less UTF-16 subtitle data.",
            )
        })?;
        return validate_decoded_text(s);
    }
    if contains_binary_bytes(data) {
        return Err(CoreError::new(
            "binaryOrCorruptData",
            "Subtitle file appears corrupt or binary.",
        ));
    }

    if let Ok(utf8) = std::str::from_utf8(data) {
        return validate_decoded_text(utf8.to_string());
    }

    // Strict GB18030 vs Big5 decoding with CJK integrity tie-breaker matching Swift.
    let gb_candidate = GB18030.decode_without_bom_handling_and_without_replacement(data);
    let big5_candidate = BIG5.decode_without_bom_handling_and_without_replacement(data);
    match (gb_candidate, big5_candidate) {
        (Some(gb), Some(b5)) => {
            let gb_score = score_cjk_candidate(&gb, data, true);
            let b5_score = score_cjk_candidate(&b5, data, false);
            let chosen = if gb_score >= b5_score { gb } else { b5 };
            return validate_decoded_text(chosen.into_owned());
        }
        (Some(gb), None) => return validate_decoded_text(gb.into_owned()),
        (None, Some(b5)) => return validate_decoded_text(b5.into_owned()),
        (None, None) => {}
    }

    // ISO-8859-1 fallback (reject if high-byte C1 control ratio > 0.10).
    let mut high_count = 0usize;
    let mut c1_count = 0usize;
    for &b in data {
        if b >= 0x80 {
            high_count += 1;
            if b <= 0x9F {
                c1_count += 1;
            }
        }
    }
    if high_count > 0 && (c1_count as f64 / high_count as f64) > 0.10 {
        return Err(CoreError::new(
            "binaryOrCorruptData",
            "Subtitle file appears corrupt or binary.",
        ));
    }
    let latin1: String = data.iter().map(|&b| b as char).collect();
    validate_decoded_text(latin1)
}

fn score_cjk_candidate(text: &str, raw_bytes: &[u8], is_gb18030: bool) -> i32 {
    let mut score = 0i32;
    for ch in text.chars() {
        let v = ch as u32;
        if (0xE000..=0xF8FF).contains(&v) || (0xFFF0..=0xFFFF).contains(&v) {
            score -= 200;
        } else if (0x4E00..=0x9FFF).contains(&v) {
            score += 2;
        } else if matches!(
            v,
            0x3001
                | 0x3002
                | 0xFF0C
                | 0xFF01
                | 0xFF1F
                | 0xFF1A
                | 0xFF1B
                | 0x201C
                | 0x201D
                | 0x2018
                | 0x2019
                | 0xFF08
                | 0xFF09
                | 0x300A
                | 0x300B
        ) {
            score += 4;
        } else if (0x3100..=0x312F).contains(&v) || (0x3040..=0x30FF).contains(&v) {
            score -= 5;
        } else if (0xFE50..=0xFE6F).contains(&v) {
            score -= 6;
        }
    }

    let mut i = 0usize;
    let mut gb_pairs = 0i32;
    let mut big5_ascii_trail_pairs = 0i32;
    let mut big5_common_pairs = 0i32;
    while i < raw_bytes.len() {
        let b0 = raw_bytes[i];
        if b0 >= 0x81 && i + 1 < raw_bytes.len() {
            let b1 = raw_bytes[i + 1];
            if (0xB0..=0xD7).contains(&b0) && (0xA1..=0xFE).contains(&b1) {
                gb_pairs += 1;
            }
            if (0xA1..=0xF9).contains(&b0) && (0x40..=0x7E).contains(&b1) {
                big5_ascii_trail_pairs += 1;
            }
            if (0xA4..=0xC6).contains(&b0)
                && ((0x40..=0x7E).contains(&b1) || (0xA1..=0xFE).contains(&b1))
            {
                big5_common_pairs += 1;
            }
            i += 2;
        } else {
            i += 1;
        }
    }

    if is_gb18030 {
        score + gb_pairs * 2 - big5_ascii_trail_pairs * 2
    } else {
        score + big5_common_pairs + big5_ascii_trail_pairs * 3 - gb_pairs
    }
}

fn detect_bomless_utf16(bytes: &[u8]) -> Option<bool> {
    if bytes.len() < 4 || !bytes.len().is_multiple_of(2) {
        return None;
    }
    let sample_len = bytes.len().min(4096);
    let pairs = sample_len / 2;
    let mut even_zeros = 0usize;
    let mut odd_zeros = 0usize;
    for i in 0..pairs {
        if bytes[i * 2] == 0x00 {
            even_zeros += 1;
        }
        if bytes[i * 2 + 1] == 0x00 {
            odd_zeros += 1;
        }
    }
    let even_ratio = even_zeros as f64 / pairs as f64;
    let odd_ratio = odd_zeros as f64 / pairs as f64;
    if odd_ratio >= 0.25 && even_ratio < 0.05 {
        Some(true)
    } else if even_ratio >= 0.25 && odd_ratio < 0.05 {
        Some(false)
    } else {
        None
    }
}

fn contains_binary_bytes(bytes: &[u8]) -> bool {
    bytes
        .iter()
        .any(|&b| b == 0x00 || (b < 0x20 && b != 0x09 && b != 0x0A && b != 0x0D))
}

fn validate_decoded_text(text: String) -> Result<String, CoreError> {
    if text.is_empty() {
        return Err(CoreError::new(
            "noCuesFound",
            "No playable subtitle cues found in file.",
        ));
    }
    if text.chars().any(|ch| {
        let v = ch as u32;
        v == 0x00 || (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D)
    }) {
        return Err(CoreError::new(
            "binaryOrCorruptData",
            "Subtitle file appears corrupt or binary.",
        ));
    }
    Ok(text)
}
