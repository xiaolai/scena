use std::collections::HashSet;

use quick_xml::events::{BytesStart, Event};
use quick_xml::Reader;
use serde::{Deserialize, Serialize};

use crate::podcast::attr_value;
use crate::{reject_forbidden_xml_directives, validated_https_url, CoreError};

pub const MAX_OPML_BYTES: usize = 5 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OPMLSubscription {
    pub title: String,
    #[serde(rename = "feedURL")]
    pub feed_url: String,
    #[serde(rename = "websiteURL")]
    pub website_url: Option<String>,
}

pub fn parse_opml(data: &[u8]) -> Result<Vec<OPMLSubscription>, CoreError> {
    if data.len() > MAX_OPML_BYTES {
        return Err(CoreError::new(
            "payloadTooLarge",
            format!("OPML file exceeds the 5 MB limit ({} bytes).", data.len()),
        ));
    }
    reject_forbidden_xml_directives(data).map_err(|code| {
        CoreError::new(
            code,
            "OPML XML contains forbidden DOCTYPE or ENTITY declarations.",
        )
    })?;

    let xml = crate::decode_xml_to_utf8(data)?;
    let mut reader = Reader::from_str(&xml);
    reader.config_mut().trim_text(false);

    let mut subscriptions = Vec::new();
    let mut seen_feeds = HashSet::new();
    let mut open_stack: Vec<String> = Vec::new();

    let mut handle_outline = |e: &BytesStart<'_>| -> Result<(), CoreError> {
        if !e.name().as_ref().eq_ignore_ascii_case(b"outline") {
            return Ok(());
        }
        let raw_xml_url = attr_value(e, b"xmlUrl")?.unwrap_or_default();
        let Some(valid_feed) = validated_https_url(&raw_xml_url) else {
            return Ok(());
        };
        let valid_feed_str = valid_feed.to_string();
        if !seen_feeds.insert(valid_feed_str.to_lowercase()) {
            return Ok(());
        }
        let raw_title = match attr_value(e, b"title")? {
            Some(t) => t,
            None => attr_value(e, b"text")?.unwrap_or_default(),
        };
        let trimmed_title = raw_title.trim();
        let title = if trimmed_title.is_empty() {
            valid_feed
                .host_str()
                .map(str::to_string)
                .unwrap_or_else(|| valid_feed_str.clone())
        } else {
            trimmed_title.to_string()
        };
        let website_url = attr_value(e, b"htmlUrl")?
            .and_then(|s| validated_https_url(&s))
            .map(|u| u.to_string());
        subscriptions.push(OPMLSubscription {
            title,
            feed_url: valid_feed_str,
            website_url,
        });
        Ok(())
    };

    loop {
        match reader.read_event() {
            Ok(Event::Start(e)) => {
                open_stack.push(String::from_utf8_lossy(e.name().as_ref()).to_ascii_lowercase());
                handle_outline(&e)?;
            }
            Ok(Event::Empty(e)) => {
                handle_outline(&e)?;
            }
            Ok(Event::End(e)) => {
                let name = String::from_utf8_lossy(e.name().as_ref()).to_ascii_lowercase();
                if open_stack.last().map(String::as_str) == Some(name.as_str()) {
                    open_stack.pop();
                }
            }
            Ok(Event::DocType(_)) => {
                return Err(CoreError::new(
                    "forbiddenXMLDirective",
                    "OPML XML contains forbidden DOCTYPE or ENTITY declarations.",
                ));
            }
            Ok(Event::Eof) => break,
            Err(e) => {
                return Err(CoreError::new(
                    "malformedXML",
                    format!("Failed to parse OPML XML: {e}."),
                ));
            }
            _ => {}
        }
    }

    if !open_stack.is_empty() {
        return Err(CoreError::new(
            "malformedXML",
            format!(
                "Truncated OPML XML: unclosed element <{}>.",
                open_stack.last().unwrap()
            ),
        ));
    }

    Ok(subscriptions)
}
