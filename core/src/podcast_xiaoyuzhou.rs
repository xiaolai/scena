use std::collections::HashMap;
use std::sync::OnceLock;

use regex::Regex;
use serde::{Deserialize, Serialize};

use crate::{validated_https_url, CoreError};

pub const MAX_XIAOYUZHOU_HTML_BYTES: usize = 1_048_576;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XiaoyuzhouMeta {
    pub audio_url: String,
    pub title: Option<String>,
    pub image_url: Option<String>,
}

pub fn parse_xiaoyuzhou_html(html: &str) -> Result<XiaoyuzhouMeta, CoreError> {
    parse_xiaoyuzhou_html_bytes(html.as_bytes())
}

pub(crate) fn parse_xiaoyuzhou_html_bytes(data: &[u8]) -> Result<XiaoyuzhouMeta, CoreError> {
    if data.len() > MAX_XIAOYUZHOU_HTML_BYTES {
        return Err(CoreError::new(
            "payloadTooLarge",
            format!("Xiaoyuzhou page exceeds 1 MB limit ({} bytes).", data.len()),
        ));
    }
    let html = String::from_utf8_lossy(data);
    let mut meta: HashMap<String, String> = HashMap::new();

    static META_RE: OnceLock<Regex> = OnceLock::new();
    static ATTR_RE: OnceLock<Regex> = OnceLock::new();
    let meta_re =
        META_RE.get_or_init(|| Regex::new(r#"(?i)<meta\b((?:"[^"]*"|'[^']*'|[^'">])*)>"#).unwrap());
    let attr_re = ATTR_RE.get_or_init(|| {
        Regex::new(r#"(?i)\b(property|content)\s*=\s*(?:"([^"]*)"|'([^']*)')"#).unwrap()
    });

    for tag_caps in meta_re.captures_iter(&html) {
        let attrs = &tag_caps[1];
        let mut prop: Option<String> = None;
        let mut content: Option<&str> = None;
        for attr_caps in attr_re.captures_iter(attrs) {
            let key = attr_caps[1].to_ascii_lowercase();
            let val = attr_caps
                .get(2)
                .or_else(|| attr_caps.get(3))
                .map(|m| m.as_str())
                .unwrap_or("");
            if key == "property" {
                prop = Some(val.to_ascii_lowercase());
            } else {
                content = Some(val);
            }
        }
        if let (Some(p), Some(c)) = (prop, content) {
            meta.entry(p)
                .or_insert_with(|| decode_entities(c).trim().to_string());
        }
    }

    let raw_audio = meta
        .get("og:audio")
        .map(String::as_str)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            CoreError::new(
                "missingAudioURL",
                "No audio stream URL found on Xiaoyuzhou episode page.",
            )
        })?;
    let audio_url = validated_https_url(raw_audio).ok_or_else(|| {
        CoreError::new(
            "insecureAudioURL",
            format!("Refused non-HTTPS Xiaoyuzhou audio URL ('{raw_audio}')."),
        )
    })?;
    let title = meta.get("og:title").filter(|s| !s.is_empty()).cloned();
    let image_url = meta
        .get("og:image")
        .and_then(|s| validated_https_url(s))
        .map(|u| u.to_string());

    Ok(XiaoyuzhouMeta {
        audio_url: audio_url.to_string(),
        title,
        image_url,
    })
}

fn decode_entities(input: &str) -> String {
    if !input.contains('&') {
        return input.to_string();
    }
    static ENTITY_RE: OnceLock<Regex> = OnceLock::new();
    let entity_re = ENTITY_RE.get_or_init(|| {
        Regex::new(r"&(#x[0-9A-Fa-f]+|#[0-9]+|amp|lt|gt|quot|apos|nbsp);").unwrap()
    });
    entity_re
        .replace_all(input, |caps: &regex::Captures<'_>| {
            let token = &caps[1];
            let replacement = if let Some(hex) = token
                .strip_prefix("#x")
                .or_else(|| token.strip_prefix("#X"))
            {
                u32::from_str_radix(hex, 16)
                    .ok()
                    .and_then(char::from_u32)
                    .map(|c| c.to_string())
            } else if let Some(dec) = token.strip_prefix('#') {
                dec.parse::<u32>()
                    .ok()
                    .and_then(char::from_u32)
                    .map(|c| c.to_string())
            } else {
                match token {
                    "amp" => Some("&".to_string()),
                    "lt" => Some("<".to_string()),
                    "gt" => Some(">".to_string()),
                    "quot" => Some("\"".to_string()),
                    "apos" => Some("'".to_string()),
                    "nbsp" => Some("\u{00A0}".to_string()),
                    _ => None,
                }
            };
            replacement.unwrap_or_else(|| caps[0].to_string())
        })
        .into_owned()
}

#[cfg(test)]
mod tests {
    use base64::Engine;
    use serde_json::{json, Value};

    use super::*;
    use crate::dispatch::dispatch_bytes;

    fn run_op(payload: Value) -> (i32, Value) {
        let cmd = serde_json::to_vec(&json!({
            "op": "podcast.parse_xiaoyuzhou_html",
            "payload": payload,
        }))
        .unwrap();
        let (status, _, body) = dispatch_bytes(&cmd);
        (status, serde_json::from_slice(&body).unwrap())
    }

    #[test]
    fn parses_normal_and_reversed_meta_tags_with_entity_decoding() {
        let normal_html = r#"
        <html><head>
          <meta property="og:title" content="Ep. 12 &amp; &quot;Deep&quot; Dive &#39;Live&#39; &#x2022; Studio" />
          <meta property="og:audio" content="https://media.xyzcdn.net/ep12.m4a?a=1&amp;b=2" />
          <meta property="og:image" content="https://image.xyzcdn.net/cover.jpg?x=1&amp;y=2" />
        </head></html>
        "#;
        let normal = parse_xiaoyuzhou_html(normal_html).unwrap();
        assert_eq!(
            normal,
            XiaoyuzhouMeta {
                audio_url: "https://media.xyzcdn.net/ep12.m4a?a=1&b=2".to_string(),
                title: Some("Ep. 12 & \"Deep\" Dive 'Live' \u{2022} Studio".to_string()),
                image_url: Some("https://image.xyzcdn.net/cover.jpg?x=1&y=2".to_string()),
            }
        );

        let reversed_html = r#"
        <html><head>
          <meta content='https://media.xyzcdn.net/ep13.mp3' data-rh='true' property='og:audio'>
          <meta content='Reversed &lt;Title&gt; &apos;One&apos;&#65;' property='og:title'>
          <meta content='http://insecure.example/cover.jpg' property='og:image'>
        </head></html>
        "#;
        let reversed = parse_xiaoyuzhou_html(reversed_html).unwrap();
        assert_eq!(
            reversed,
            XiaoyuzhouMeta {
                audio_url: "https://media.xyzcdn.net/ep13.mp3".to_string(),
                title: Some("Reversed <Title> 'One'A".to_string()),
                image_url: None,
            }
        );
    }

    #[test]
    fn first_tag_wins_single_pass_entities_and_optional_fields() {
        let html = r#"
        <META PROPERTY="OG:TITLE" CONTENT=" &amp;lt;First&amp;#39; &nbsp; " />
        <meta property="og:title" content="Second" />
        <meta property="og:audio" content="https://media.xyzcdn.net/first.m4a" />
        <meta property="og:audio" content="https://media.xyzcdn.net/second.m4a" />
        <meta property="og:image" content="https://image.xyzcdn.net/first.jpg" />
        "#;
        let parsed = parse_xiaoyuzhou_html(html).unwrap();
        assert_eq!(parsed.title.as_deref(), Some("&lt;First&#39;"));
        assert_eq!(parsed.audio_url, "https://media.xyzcdn.net/first.m4a");
        assert_eq!(
            parsed.image_url.as_deref(),
            Some("https://image.xyzcdn.net/first.jpg")
        );

        let minimal = r#"
        <meta property="og:title" content="   " />
        <meta property="og:audio" content="https://media.xyzcdn.net/min.m4a" />
        "#;
        let min_parsed = parse_xiaoyuzhou_html(minimal).unwrap();
        assert_eq!(min_parsed.title, None);
        assert_eq!(min_parsed.image_url, None);

        assert_eq!(decode_entities("&#99999999;"), "&#99999999;");
        assert_eq!(decode_entities("&#xD800;"), "&#xD800;");
    }

    #[test]
    fn rejects_missing_non_https_and_oversized_inputs() {
        for (html, expected_code) in [
            (
                r#"<meta property="og:audio" content="http://media.xyzcdn.net/ep.m4a">"#,
                "insecureAudioURL",
            ),
            (
                r#"<meta property="og:audio" content="file:///etc/passwd">"#,
                "insecureAudioURL",
            ),
            (
                r#"<meta property="og:audio" content="https://">"#,
                "insecureAudioURL",
            ),
            (
                r#"<meta property="og:audio" content="">"#,
                "missingAudioURL",
            ),
            (
                r#"<meta property="og:title" content="No Audio">"#,
                "missingAudioURL",
            ),
        ] {
            let err = parse_xiaoyuzhou_html(html).unwrap_err();
            assert_eq!(err.code, expected_code, "html={html}");
        }

        let mut exact =
            r#"<meta property="og:audio" content="https://media.xyzcdn.net/ok.m4a">"#.to_string();
        exact.push_str(&" ".repeat(MAX_XIAOYUZHOU_HTML_BYTES - exact.len()));
        assert_eq!(exact.len(), MAX_XIAOYUZHOU_HTML_BYTES);
        assert!(parse_xiaoyuzhou_html(&exact).is_ok());

        let oversized = " ".repeat(MAX_XIAOYUZHOU_HTML_BYTES + 1);
        assert_eq!(
            parse_xiaoyuzhou_html(&oversized).unwrap_err().code,
            "payloadTooLarge"
        );
    }

    #[test]
    fn dispatch_round_trip_and_base64_cap() {
        let html = r#"
        <meta property="og:title" content="Native Episode" />
        <meta property="og:audio" content="https://media.xyzcdn.net/ok1.m4a" />
        <meta property="og:image" content="https://image.xyzcdn.net/ok1.jpg" />
        "#;
        let (status, res) = run_op(json!({ "html": html }));
        assert_eq!(status, 0);
        assert_eq!(res["ok"], true);
        assert_eq!(
            res["data"],
            json!({
                "audioUrl": "https://media.xyzcdn.net/ok1.m4a",
                "title": "Native Episode",
                "imageUrl": "https://image.xyzcdn.net/ok1.jpg",
            })
        );

        let no_opt_html =
            r#"<meta property="og:audio" content="https://media.xyzcdn.net/ok2.m4a" />"#;
        let b64 = base64::engine::general_purpose::STANDARD.encode(no_opt_html.as_bytes());
        let (status, res) = run_op(json!({ "dataBase64": b64 }));
        assert_eq!(status, 0);
        assert_eq!(
            res["data"],
            json!({
                "audioUrl": "https://media.xyzcdn.net/ok2.m4a",
                "title": null,
                "imageUrl": null,
            })
        );

        let (status, res) = run_op(json!({ "html": " ".repeat(MAX_XIAOYUZHOU_HTML_BYTES + 1) }));
        assert_eq!(status, 3);
        assert_eq!(res["code"], "payloadTooLarge");

        let (status, res) = run_op(json!({}));
        assert_eq!(status, 3);
        assert_eq!(res["code"], "missingPayload");

        let (status, res) = run_op(json!({ "html": 123 }));
        assert_eq!(status, 3);
        assert_eq!(res["code"], "invalidPayload");

        // Exact 1 MB raw payload containing invalid UTF-8 bytes must not falsely trip payloadTooLarge.
        let prefix = br#"<meta property="og:audio" content="https://media.xyzcdn.net/ok3.m4a">"#;
        let mut raw = Vec::with_capacity(MAX_XIAOYUZHOU_HTML_BYTES);
        raw.extend_from_slice(prefix);
        raw.resize(MAX_XIAOYUZHOU_HTML_BYTES, 0xFF);
        let raw_b64 = base64::engine::general_purpose::STANDARD.encode(&raw);
        let (status, res) = run_op(json!({ "dataBase64": raw_b64 }));
        assert_eq!(status, 0);
        assert_eq!(res["data"]["audioUrl"], "https://media.xyzcdn.net/ok3.m4a");
    }
}
