use std::collections::HashSet;

use quick_xml::events::{BytesStart, Event};
use quick_xml::Reader;
use serde::{Deserialize, Serialize};

pub use crate::podcast_opml::{parse_opml, OPMLSubscription, MAX_OPML_BYTES};
use crate::podcast_text::allowed_media_url_with_http;
pub use crate::podcast_text::{
    decode_html_entities, parse_date, parse_duration, strip_html, strip_html_preserving_paragraphs,
};
pub(crate) use crate::podcast_xiaoyuzhou::parse_xiaoyuzhou_html_bytes;
pub use crate::podcast_xiaoyuzhou::{
    parse_xiaoyuzhou_html, XiaoyuzhouMeta, MAX_XIAOYUZHOU_HTML_BYTES,
};
use crate::{reject_forbidden_xml_directives, validated_https_url, CoreError};

pub const MAX_FEED_BYTES: usize = 5 * 1024 * 1024;
const MAX_CHAPTERS_PER_EPISODE: usize = 500;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PodcastChapter {
    pub start: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_seconds: Option<f64>,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub href: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub image: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PodcastEpisode {
    pub id: String,
    #[serde(rename = "showID")]
    pub show_id: String,
    pub guid: String,
    pub title: String,
    pub summary: String,
    #[serde(rename = "pubDateISO")]
    pub pub_date_iso: Option<String>,
    pub pub_date_epoch: Option<i64>,
    pub duration: Option<f64>,
    #[serde(rename = "audioURL")]
    pub audio_url: String,
    #[serde(rename = "artworkURL")]
    pub artwork_url: Option<String>,
    pub show_notes: Option<String>,
    #[serde(rename = "linkURL")]
    pub link_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chapters: Option<Vec<PodcastChapter>>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        rename = "chaptersURL"
    )]
    pub chapters_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chapters_type: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PodcastShow {
    pub id: String,
    #[serde(rename = "feedURL")]
    pub feed_url: String,
    pub title: String,
    pub author: String,
    pub summary: String,
    #[serde(rename = "artworkURL")]
    pub artwork_url: Option<String>,
    #[serde(rename = "websiteURL")]
    pub website_url: Option<String>,
    pub episodes: Vec<PodcastEpisode>,
}

pub fn make_show_id(feed_url: &str) -> String {
    let lowered = feed_url.trim().to_lowercase();
    let mut hash: u64 = 14695981039346656037;
    for byte in lowered.as_bytes() {
        hash ^= *byte as u64;
        hash = hash.wrapping_mul(1099511628211);
    }
    format!("pod-{hash:016x}")
}

#[derive(Default)]
struct DraftEpisode {
    guid: String,
    title: String,
    summary: String,
    content_encoded: String,
    pub_date_raw: String,
    duration_raw: String,
    audio_url: String,
    artwork_url: Option<String>,
    link_url: Option<String>,
    chapters: Vec<PodcastChapter>,
    chapters_url: Option<String>,
    chapters_type: Option<String>,
}

#[derive(Default)]
struct FeedState {
    allow_local_file_urls: bool,
    allow_http_feeds: bool,
    saw_channel: bool,
    saw_atom_feed: bool,
    in_channel: bool,
    in_atom_feed: bool,
    in_item: bool,
    in_psc_chapters: bool,
    item_depth: usize,
    in_image: bool,
    in_author: bool,
    show_title: String,
    show_author: String,
    show_summary: String,
    show_artwork: Option<String>,
    show_website: Option<String>,
    episodes: Vec<DraftEpisode>,
    cur_item: DraftEpisode,
    cur_text: String,
    open_stack: Vec<String>,
}

impl FeedState {
    fn handle_start(&mut self, e: &BytesStart<'_>, is_empty: bool) -> Result<(), CoreError> {
        let name = e.name().as_ref().to_ascii_lowercase();
        if !is_empty {
            self.open_stack.push(name.clone());
            self.cur_text.clear();
        }
        if name == "channel" {
            self.saw_channel = true;
            self.in_channel = true;
            return Ok(());
        }
        if name == "feed" && !self.saw_channel {
            self.saw_atom_feed = true;
            self.in_atom_feed = true;
            return Ok(());
        }
        if !(self.in_channel || self.in_atom_feed) {
            return Ok(());
        }
        if !self.in_item
            && ((self.in_channel && name == "item") || (self.in_atom_feed && name == "entry"))
        {
            if !is_empty {
                self.in_item = true;
                self.item_depth = 0;
                self.cur_item = DraftEpisode::default();
            }
            return Ok(());
        }
        if self.in_item {
            if self.item_depth == 0 {
                if name == "enclosure" {
                    if let Some(u) = attr_value(e, "url")? {
                        if let Some(valid) = allowed_media_url_with_http(
                            &u,
                            self.allow_local_file_urls,
                            self.allow_http_feeds,
                        ) {
                            self.cur_item.audio_url = valid;
                        }
                    }
                } else if name == "itunes:image" {
                    if let Some(href) = attr_value(e, "href")? {
                        if let Some(valid) = allowed_media_url_with_http(
                            &href,
                            self.allow_local_file_urls,
                            self.allow_http_feeds,
                        ) {
                            self.cur_item.artwork_url = Some(valid);
                        }
                    }
                } else if name == "psc:chapters" {
                    if !is_empty {
                        self.in_psc_chapters = true;
                    }
                } else if name == "podcast:chapters" {
                    if let Some(raw_url) = attr_value(e, "url")? {
                        if let Some(valid) = allowed_media_url_with_http(
                            &raw_url,
                            self.allow_local_file_urls,
                            self.allow_http_feeds,
                        ) {
                            self.cur_item.chapters_url = Some(valid);
                            self.cur_item.chapters_type = attr_value(e, "type")?
                                .map(|s| s.trim().to_string())
                                .filter(|s| !s.is_empty());
                        }
                    }
                } else if self.in_atom_feed && name == "link" {
                    let rel = attr_value(e, "rel")?.unwrap_or_else(|| "alternate".to_string());
                    if let Some(href) = attr_value(e, "href")? {
                        if rel.eq_ignore_ascii_case("enclosure") {
                            if let Some(valid) = allowed_media_url_with_http(
                                &href,
                                self.allow_local_file_urls,
                                self.allow_http_feeds,
                            ) {
                                self.cur_item.audio_url = valid;
                            }
                        } else if rel.eq_ignore_ascii_case("alternate")
                            && self.cur_item.link_url.is_none()
                        {
                            self.cur_item.link_url = allowed_media_url_with_http(
                                &href,
                                self.allow_local_file_urls,
                                self.allow_http_feeds,
                            );
                        }
                    }
                }
            } else if self.item_depth == 1
                && self.in_psc_chapters
                && name == "psc:chapter"
                && self.cur_item.chapters.len() < MAX_CHAPTERS_PER_EPISODE
            {
                if let Some(raw_start) = attr_value(e, "start")? {
                    let start = raw_start.trim().to_string();
                    if !start.is_empty() {
                        let start_seconds = parse_duration(&start);
                        let title = attr_value(e, "title")?
                            .map(|s| s.trim().to_string())
                            .unwrap_or_default();
                        let href = attr_value(e, "href")?.and_then(|u| {
                            allowed_media_url_with_http(
                                &u,
                                self.allow_local_file_urls,
                                self.allow_http_feeds,
                            )
                        });
                        let image = attr_value(e, "image")?.and_then(|u| {
                            allowed_media_url_with_http(
                                &u,
                                self.allow_local_file_urls,
                                self.allow_http_feeds,
                            )
                        });
                        self.cur_item.chapters.push(PodcastChapter {
                            start,
                            start_seconds,
                            title,
                            href,
                            image,
                        });
                    }
                }
            }
            if !is_empty {
                self.item_depth += 1;
            }
        } else if name == "image" {
            if !is_empty {
                self.in_image = true;
            }
        } else if name == "author" && self.in_atom_feed {
            if !is_empty {
                self.in_author = true;
            }
        } else if name == "itunes:image" {
            if let Some(href) = attr_value(e, "href")? {
                if let Some(valid) = allowed_media_url_with_http(
                    &href,
                    self.allow_local_file_urls,
                    self.allow_http_feeds,
                ) {
                    self.show_artwork = Some(valid);
                }
            }
        } else if self.in_atom_feed && name == "link" {
            let rel = attr_value(e, "rel")?.unwrap_or_else(|| "alternate".to_string());
            if rel.eq_ignore_ascii_case("alternate") && self.show_website.is_none() {
                if let Some(href) = attr_value(e, "href")? {
                    self.show_website = validated_https_url(&href).map(|u| u.to_string());
                }
            }
        }
        Ok(())
    }

    fn handle_end(&mut self, name_raw: &str) {
        let name = name_raw.to_ascii_lowercase();
        if self.open_stack.last().map(String::as_str) == Some(name.as_str()) {
            self.open_stack.pop();
        }
        let trimmed = self.cur_text.trim().to_string();

        if self.in_item
            && self.item_depth == 0
            && ((self.in_channel && name == "item") || (self.in_atom_feed && name == "entry"))
        {
            if !self.cur_item.audio_url.is_empty() {
                self.episodes.push(std::mem::take(&mut self.cur_item));
            } else {
                self.cur_item = DraftEpisode::default();
            }
            self.in_item = false;
            self.in_psc_chapters = false;
            self.cur_text.clear();
            return;
        }
        if !self.in_item && name == "channel" {
            self.in_channel = false;
            self.cur_text.clear();
            return;
        }
        if !self.in_item && name == "feed" && self.in_atom_feed {
            self.in_atom_feed = false;
            self.cur_text.clear();
            return;
        }
        if !(self.in_channel || self.in_atom_feed) {
            self.cur_text.clear();
            return;
        }

        if self.in_item {
            if self.item_depth == 1 {
                match name.as_str() {
                    "guid" | "id" if !trimmed.is_empty() && self.cur_item.guid.is_empty() => {
                        self.cur_item.guid = trimmed;
                    }
                    "title" if !trimmed.is_empty() => self.cur_item.title = trimmed,
                    "description" | "itunes:summary" | "summary"
                        if !trimmed.is_empty() && self.cur_item.summary.is_empty() =>
                    {
                        self.cur_item.summary = trimmed;
                    }
                    "content:encoded" | "content" if !trimmed.is_empty() => {
                        self.cur_item.content_encoded = trimmed;
                    }
                    "pubdate" | "published" | "updated"
                        if !trimmed.is_empty() && self.cur_item.pub_date_raw.is_empty() =>
                    {
                        self.cur_item.pub_date_raw = trimmed;
                    }
                    "itunes:duration" if !trimmed.is_empty() => {
                        self.cur_item.duration_raw = trimmed
                    }
                    "link" if self.cur_item.link_url.is_none() && !self.in_atom_feed => {
                        self.cur_item.link_url = allowed_media_url_with_http(
                            &trimmed,
                            self.allow_local_file_urls,
                            self.allow_http_feeds,
                        );
                    }
                    "psc:chapters" => {
                        self.in_psc_chapters = false;
                    }
                    _ => {}
                }
            }
            self.item_depth = self.item_depth.saturating_sub(1);
        } else if self.in_image {
            if name == "url" && self.show_artwork.is_none() {
                self.show_artwork = allowed_media_url_with_http(
                    &trimmed,
                    self.allow_local_file_urls,
                    self.allow_http_feeds,
                );
            } else if name == "image" {
                self.in_image = false;
            }
        } else if self.in_author {
            if name == "name" && self.show_author.is_empty() && !trimmed.is_empty() {
                self.show_author = trimmed;
            } else if name == "author" {
                self.in_author = false;
            }
        } else {
            match name.as_str() {
                "title" if self.show_title.is_empty() && !trimmed.is_empty() => {
                    self.show_title = trimmed;
                }
                "itunes:author" | "author"
                    if self.show_author.is_empty() && !trimmed.is_empty() =>
                {
                    self.show_author = trimmed;
                }
                "description" | "itunes:summary" | "subtitle"
                    if self.show_summary.is_empty() && !trimmed.is_empty() =>
                {
                    self.show_summary = trimmed;
                }
                "link" if self.show_website.is_none() && !self.in_atom_feed => {
                    self.show_website = validated_https_url(&trimmed).map(|u| u.to_string());
                }
                _ => {}
            }
        }
        self.cur_text.clear();
    }
}

pub fn parse_feed(
    data: &[u8],
    feed_url: &str,
    allow_local_file_urls: bool,
) -> Result<PodcastShow, CoreError> {
    parse_feed_with_options(data, feed_url, allow_local_file_urls, false)
}

pub fn parse_feed_with_options(
    data: &[u8],
    feed_url: &str,
    allow_local_file_urls: bool,
    allow_http_feeds: bool,
) -> Result<PodcastShow, CoreError> {
    if data.len() > MAX_FEED_BYTES {
        return Err(CoreError::new(
            "payloadTooLarge",
            format!(
                "Podcast feed exceeds the 5 MB limit ({} bytes).",
                data.len()
            ),
        ));
    }
    if allow_local_file_urls {
        let parsed = url::Url::parse(feed_url).map_err(|_| {
            CoreError::new(
                "invalidFeedURL",
                format!("Invalid podcast feed URL: '{feed_url}'."),
            )
        })?;
        if parsed.scheme().is_empty() {
            return Err(CoreError::new(
                "invalidFeedURL",
                format!("Invalid podcast feed URL: '{feed_url}'."),
            ));
        }
    } else if validated_https_url(feed_url).is_none() {
        let http_ok = allow_http_feeds
            && url::Url::parse(feed_url)
                .map(|u| u.scheme() == "http" && u.host_str().is_some())
                .unwrap_or(false);
        if !http_ok {
            return Err(CoreError::new(
                "insecureScheme",
                format!("Podcast feeds and media URLs must use https:// ('{feed_url}')."),
            ));
        }
    }

    reject_forbidden_xml_directives(data).map_err(|code| {
        CoreError::new(
            code,
            "Podcast XML contains forbidden DOCTYPE or ENTITY declarations.",
        )
    })?;

    let xml = crate::decode_xml_to_utf8(data)?;
    let mut reader = Reader::from_str(&xml);
    reader.config_mut().trim_text(false);
    let mut st = FeedState {
        allow_local_file_urls,
        allow_http_feeds,
        ..FeedState::default()
    };

    loop {
        match reader.read_event() {
            Ok(Event::Start(e)) => st.handle_start(&e, false)?,
            Ok(Event::Empty(e)) => st.handle_start(&e, true)?,
            Ok(Event::Text(t)) => {
                st.cur_text
                    .push_str(&t.xml_content(quick_xml::XmlVersion::Implicit1_0));
            }
            Ok(Event::GeneralRef(r)) => {
                crate::append_xml_general_ref(&mut st.cur_text, &r);
            }
            Ok(Event::CData(c)) => {
                st.cur_text.push_str(c.as_ref());
            }
            Ok(Event::End(e)) => st.handle_end(e.name().as_ref()),
            Ok(Event::DocType(_)) => {
                return Err(CoreError::new(
                    "forbiddenXMLDirective",
                    "Podcast XML contains forbidden DOCTYPE or ENTITY declarations.",
                ));
            }
            Ok(Event::Eof) => break,
            Err(e) => {
                return Err(CoreError::new(
                    "malformedXML",
                    format!("Failed to parse podcast XML: {e}."),
                ));
            }
            _ => {}
        }
    }

    if !st.open_stack.is_empty() {
        return Err(CoreError::new(
            "malformedXML",
            format!(
                "Truncated podcast XML: unclosed element <{}>.",
                st.open_stack.last().unwrap()
            ),
        ));
    }

    if !st.saw_channel && !st.saw_atom_feed {
        return Err(CoreError::new(
            "missingChannel",
            "Podcast RSS feed is missing a <channel> element.",
        ));
    }

    let normalized_feed = feed_url.trim().to_string();
    let show_id = make_show_id(&normalized_feed);
    let resolved_title = if st.show_title.is_empty() {
        url::Url::parse(&normalized_feed)
            .ok()
            .and_then(|u| u.host_str().map(str::to_string))
            .unwrap_or_else(|| "Podcast".to_string())
    } else {
        st.show_title
    };

    let mut seen_guids = HashSet::new();
    let mut built_episodes = Vec::with_capacity(st.episodes.len());
    for draft in st.episodes {
        let guid = if draft.guid.is_empty() {
            draft.audio_url.clone()
        } else {
            draft.guid
        };
        if !seen_guids.insert(guid.clone()) {
            continue;
        }
        let compact_summary = strip_html(if draft.summary.is_empty() {
            &draft.content_encoded
        } else {
            &draft.summary
        });
        let cleaned_summary_notes = strip_html_preserving_paragraphs(&draft.summary);
        let cleaned_content_notes = strip_html_preserving_paragraphs(&draft.content_encoded);
        let show_notes = if cleaned_content_notes.chars().count()
            >= cleaned_summary_notes.chars().count()
            && !cleaned_content_notes.is_empty()
        {
            Some(cleaned_content_notes)
        } else if !cleaned_summary_notes.is_empty() {
            Some(cleaned_summary_notes)
        } else {
            None
        };
        let parsed_date = parse_date(&draft.pub_date_raw);
        let ep_id = format!("{show_id}::{guid}");
        built_episodes.push(PodcastEpisode {
            id: ep_id,
            show_id: show_id.clone(),
            guid,
            title: if draft.title.is_empty() {
                "Untitled Episode".to_string()
            } else {
                draft.title
            },
            summary: compact_summary,
            pub_date_iso: parsed_date.as_ref().map(|d| d.0.clone()),
            pub_date_epoch: parsed_date.as_ref().map(|d| d.1),
            duration: parse_duration(&draft.duration_raw),
            audio_url: draft.audio_url,
            artwork_url: draft.artwork_url.or_else(|| st.show_artwork.clone()),
            show_notes,
            link_url: draft.link_url,
            chapters: if draft.chapters.is_empty() {
                None
            } else {
                Some(draft.chapters)
            },
            chapters_url: draft.chapters_url,
            chapters_type: draft.chapters_type,
        });
    }

    built_episodes.sort_by(|lhs, rhs| match (lhs.pub_date_epoch, rhs.pub_date_epoch) {
        (Some(l), Some(r)) => r.cmp(&l),
        (Some(_), None) => std::cmp::Ordering::Less,
        (None, Some(_)) => std::cmp::Ordering::Greater,
        (None, None) => std::cmp::Ordering::Equal,
    });

    Ok(PodcastShow {
        id: show_id,
        feed_url: normalized_feed,
        title: resolved_title,
        author: st.show_author,
        summary: strip_html(&st.show_summary),
        artwork_url: st.show_artwork,
        website_url: st.show_website,
        episodes: built_episodes,
    })
}

pub(crate) fn attr_value(e: &BytesStart<'_>, key: &str) -> Result<Option<String>, CoreError> {
    for attr_res in e.attributes() {
        let attr = attr_res.map_err(|err| {
            CoreError::new("malformedXML", format!("Malformed XML attribute: {err}."))
        })?;
        if attr.key.as_ref().eq_ignore_ascii_case(key) {
            let val = attr
                .normalized_value(quick_xml::XmlVersion::Implicit1_0)
                .map_err(|err| {
                    CoreError::new(
                        "malformedXML",
                        format!("Invalid XML attribute value: {err}."),
                    )
                })?;
            return Ok(Some(val.into_owned()));
        }
    }
    Ok(None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nested_source_title_and_link_do_not_overwrite_item_fields() {
        let xml = r#"<rss version="2.0"><channel>
            <title>My Podcast</title>
            <item>
                <guid>ep-1</guid>
                <source url="https://other.example.com/feed.xml">
                    <title>Nested Source Title</title>
                    <link>https://other.example.com/</link>
                </source>
                <title>Real Episode Title</title>
                <link>https://example.com/episodes/1</link>
                <source url="https://third.example.com/feed.xml">
                    <title>Trailing Nested Source Title</title>
                </source>
                <enclosure url="https://cdn.example.com/ep1.mp3" type="audio/mpeg" />
            </item>
        </channel></rss>"#;
        let show = parse_feed(xml.as_bytes(), "https://example.com/feed.xml", false).unwrap();
        assert_eq!(show.episodes.len(), 1);
        assert_eq!(show.episodes[0].title, "Real Episode Title");
        assert_eq!(
            show.episodes[0].link_url.as_deref(),
            Some("https://example.com/episodes/1")
        );
    }

    #[test]
    fn parse_duration_rejects_malformed_segments() {
        assert_eq!(parse_duration("300"), Some(300.0));
        assert_eq!(parse_duration("12:30"), Some(750.0));
        assert_eq!(parse_duration("1:02:03"), Some(3723.0));
        assert_eq!(parse_duration("1:bad:30"), None);
        assert_eq!(parse_duration("1::30"), None);
        assert_eq!(parse_duration("bad:30"), None);
        assert_eq!(parse_duration("-5"), None);
        assert_eq!(parse_duration("NaN"), None);
    }

    #[test]
    fn parse_date_accepts_rfc2822_variants() {
        assert_eq!(
            parse_date("Mon, 28 Dec 2026 9:05:00 +0000").map(|d| d.0),
            Some("2026-12-28T09:05:00Z".to_string())
        );
        assert_eq!(
            parse_date("Mon, 28 Dec 2026 09:05 +0000").map(|d| d.0),
            Some("2026-12-28T09:05:00Z".to_string())
        );
        assert_eq!(
            parse_date("Mon, 28 Dec 2026 9:05 GMT (UTC)").map(|d| d.0),
            Some("2026-12-28T09:05:00Z".to_string())
        );
        assert_eq!(
            parse_date("28 Dec 2026 14:30:15 +0000 (UTC)").map(|d| d.0),
            Some("2026-12-28T14:30:15Z".to_string())
        );
        assert_eq!(parse_date("Mon, 28 Dec 2026 25:05:00 +0000"), None);
    }

    #[test]
    fn parses_podlove_and_podcasting20_chapters_safely() {
        let xml = r#"<rss version="2.0" xmlns:psc="http://podlove.org/simple-chapters" xmlns:podcast="https://podcastindex.org/namespace/1.0">
            <channel>
                <title>Chapters Show</title>
                <item>
                    <guid>ep-ch</guid>
                    <title>With Chapters</title>
                    <enclosure url="https://cdn.example.com/ep.mp3" type="audio/mpeg" />
                    <podcast:chapters url="https://cdn.example.com/ep.chapters.json" type="application/json+chapters" />
                    <psc:chapters version="1.2">
                        <psc:chapter start="00:00:00.000" title="Intro" href="https://example.com/intro" image="http://insecure.example.com/bad.jpg" />
                        <psc:chapter start="00:02:30" title="Deep Dive" image="https://cdn.example.com/ch2.png"></psc:chapter>
                    </psc:chapters>
                </item>
                <item>
                    <guid>ep-plain</guid>
                    <title>Plain</title>
                    <enclosure url="https://cdn.example.com/plain.mp3" type="audio/mpeg" />
                    <podcast:chapters url="http://insecure.example.com/ch.json" type="application/json+chapters" />
                </item>
            </channel>
        </rss>"#;
        let show = parse_feed(xml.as_bytes(), "https://example.com/feed.xml", false).unwrap();
        assert_eq!(show.episodes.len(), 2);

        let ch_ep = show.episodes.iter().find(|e| e.guid == "ep-ch").unwrap();
        assert_eq!(
            ch_ep.chapters_url.as_deref(),
            Some("https://cdn.example.com/ep.chapters.json")
        );
        assert_eq!(
            ch_ep.chapters_type.as_deref(),
            Some("application/json+chapters")
        );
        let chapters = ch_ep.chapters.as_ref().expect("chapters present");
        assert_eq!(chapters.len(), 2);
        assert_eq!(chapters[0].start, "00:00:00.000");
        assert_eq!(chapters[0].start_seconds, Some(0.0));
        assert_eq!(chapters[0].title, "Intro");
        assert_eq!(
            chapters[0].href.as_deref(),
            Some("https://example.com/intro")
        );
        assert!(chapters[0].image.is_none());
        assert_eq!(chapters[1].start_seconds, Some(150.0));
        assert_eq!(
            chapters[1].image.as_deref(),
            Some("https://cdn.example.com/ch2.png")
        );

        let plain = show.episodes.iter().find(|e| e.guid == "ep-plain").unwrap();
        assert!(plain.chapters.is_none());
        assert!(plain.chapters_url.is_none());
        assert!(plain.chapters_type.is_none());
    }

    #[test]
    fn http_feeds_require_explicit_opt_in() {
        let xml = r#"<rss version="2.0"><channel>
            <title>Indie HTTP Cast</title>
            <item>
                <guid>ep-http</guid>
                <title>Episode 1</title>
                <enclosure url="http://feeds.example.com/ep1.mp3" type="audio/mpeg" />
            </item>
        </channel></rss>"#;
        let err =
            parse_feed(xml.as_bytes(), "http://feeds.example.com/rss.xml", false).unwrap_err();
        assert_eq!(err.code, "insecureScheme");

        let show = parse_feed_with_options(
            xml.as_bytes(),
            "http://feeds.example.com/rss.xml",
            false,
            true,
        )
        .unwrap();
        assert_eq!(show.episodes.len(), 1);
        assert_eq!(
            show.episodes[0].audio_url,
            "http://feeds.example.com/ep1.mp3"
        );
    }
}
