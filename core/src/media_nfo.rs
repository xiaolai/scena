use quick_xml::events::Event;
use quick_xml::Reader;
use serde::{Deserialize, Serialize};

use crate::{reject_forbidden_xml_directives, validated_https_url, CoreError};

pub const MAX_NFO_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_NFO_CAST_COUNT: usize = 30;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum NFORootKind {
    Movie,
    Tvshow,
    Episodedetails,
}

impl NFORootKind {
    fn from_tag(tag: &str) -> Option<Self> {
        match tag {
            "movie" => Some(Self::Movie),
            "tvshow" => Some(Self::Tvshow),
            "episodedetails" => Some(Self::Episodedetails),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NFORatingEntry {
    pub source: String,
    pub value: f64,
    pub votes: Option<i64>,
    pub is_default: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NFOCastMember {
    pub name: String,
    pub role: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NFOMetadata {
    pub root_kind: NFORootKind,
    pub title: Option<String>,
    pub original_title: Option<String>,
    pub year: Option<i32>,
    pub plot: Option<String>,
    pub legacy_rating: Option<f64>,
    pub ratings: Vec<NFORatingEntry>,
    #[serde(rename = "imdbID")]
    pub imdb_id: Option<String>,
    #[serde(rename = "tmdbID")]
    pub tmdb_id: Option<i64>,
    #[serde(rename = "doubanID")]
    pub douban_id: Option<String>,
    pub genres: Vec<String>,
    pub cast: Vec<NFOCastMember>,
    pub season: Option<i32>,
    pub episode: Option<i32>,
    pub runtime_minutes: Option<i32>,
    #[serde(rename = "thumbURLs")]
    pub thumb_urls: Vec<String>,
    #[serde(rename = "fanartURLs")]
    pub fanart_urls: Vec<String>,
}

#[derive(Default)]
struct NfoState {
    stack: Vec<String>,
    root_name: Option<String>,
    text_buf: String,
    title: Option<String>,
    original_title: Option<String>,
    year: Option<i32>,
    fallback_date_year: Option<i32>,
    plot: Option<String>,
    outline: Option<String>,
    legacy_rating: Option<f64>,
    ratings: Vec<NFORatingEntry>,
    imdb_id: Option<String>,
    tmdb_id: Option<i64>,
    douban_id: Option<String>,
    genres: Vec<String>,
    cast: Vec<NFOCastMember>,
    season: Option<i32>,
    episode: Option<i32>,
    runtime_minutes: Option<i32>,
    thumb_urls: Vec<String>,
    fanart_urls: Vec<String>,
    cur_rating_name: Option<String>,
    cur_rating_default: bool,
    cur_rating_value: Option<f64>,
    cur_rating_votes: Option<i64>,
    cur_unique_id_type: Option<String>,
    cur_actor_name: Option<String>,
    cur_actor_role: Option<String>,
}

impl NfoState {
    fn close_tag(&mut self, tag: &str) {
        let lower = tag.to_ascii_lowercase();
        let trimmed = self.text_buf.trim().to_string();
        let depth = self.stack.len();
        let parent = if depth >= 2 {
            Some(self.stack[depth - 2].as_str())
        } else {
            None
        };

        if depth == 2 {
            if !trimmed.is_empty() {
                match lower.as_str() {
                    "title" if self.title.is_none() => self.title = Some(trimmed),
                    "originaltitle" if self.original_title.is_none() => {
                        self.original_title = Some(trimmed)
                    }
                    "year" => {
                        if let Ok(y) = trimmed.parse::<i32>() {
                            if (1888..=2200).contains(&y) {
                                self.year = Some(y);
                            }
                        }
                    }
                    "premiered" | "aired" | "releasedate" if self.fallback_date_year.is_none() => {
                        if trimmed.len() >= 4 && trimmed.is_char_boundary(4) {
                            if let Ok(y) = trimmed[..4].parse::<i32>() {
                                if (1888..=2200).contains(&y) {
                                    self.fallback_date_year = Some(y);
                                }
                            }
                        }
                    }
                    "plot" if self.plot.is_none() => self.plot = Some(trimmed),
                    "outline" if self.outline.is_none() => self.outline = Some(trimmed),
                    "rating" => {
                        if let Ok(val) = trimmed.parse::<f64>() {
                            if val.is_finite() && (0.0..=10.0).contains(&val) {
                                self.legacy_rating = Some(val);
                            }
                        }
                    }
                    "uniqueid" => match self.cur_unique_id_type.as_deref() {
                        Some("imdb") if self.imdb_id.is_none() => {
                            self.imdb_id = extract_imdb_id(&trimmed);
                        }
                        Some("tmdb") if self.tmdb_id.is_none() => {
                            self.tmdb_id = trimmed.parse::<i64>().ok();
                        }
                        Some("douban") if self.douban_id.is_none() => {
                            self.douban_id = extract_douban_id(&trimmed);
                        }
                        _ => {}
                    },
                    "id" if self.imdb_id.is_none() => {
                        self.imdb_id = extract_imdb_id(&trimmed);
                    }
                    "genre" => {
                        if !self.genres.contains(&trimmed) {
                            self.genres.push(trimmed);
                        }
                    }
                    "season" => {
                        if let Ok(s) = trimmed.parse::<i32>() {
                            if (0..=99).contains(&s) {
                                self.season = Some(s);
                            }
                        }
                    }
                    "episode" => {
                        if let Ok(e) = trimmed.parse::<i32>() {
                            if (0..=9999).contains(&e) {
                                self.episode = Some(e);
                            }
                        }
                    }
                    "runtime" => {
                        let digits: String =
                            trimmed.chars().take_while(|c| c.is_ascii_digit()).collect();
                        if let Ok(r) = digits.parse::<i32>() {
                            if r > 0 && r < 2000 {
                                self.runtime_minutes = Some(r);
                            }
                        }
                    }
                    "thumb" => {
                        if let Some(u) = validated_https_url(&trimmed) {
                            self.thumb_urls.push(u.to_string());
                        }
                    }
                    _ => {}
                }
            }
            if lower == "uniqueid" {
                self.cur_unique_id_type = None;
            }
            if lower == "actor" && self.cast.len() < MAX_NFO_CAST_COUNT {
                if let Some(name) = self.cur_actor_name.take().filter(|s| !s.is_empty()) {
                    self.cast.push(NFOCastMember {
                        name,
                        role: self.cur_actor_role.take(),
                    });
                }
            }
        } else if depth == 3 && parent == Some("actor") {
            if lower == "name" && !trimmed.is_empty() {
                self.cur_actor_name = Some(trimmed);
            } else if lower == "role" && !trimmed.is_empty() {
                self.cur_actor_role = Some(trimmed);
            }
        } else if depth == 3 && parent == Some("fanart") && lower == "thumb" {
            if let Some(u) = validated_https_url(&trimmed) {
                self.fanart_urls.push(u.to_string());
            }
        } else if depth == 3 && parent == Some("ratings") && lower == "rating" {
            if let (Some(name), Some(val)) =
                (self.cur_rating_name.take(), self.cur_rating_value.take())
            {
                if !name.is_empty() && (0.0..=10.0).contains(&val) {
                    self.ratings.push(NFORatingEntry {
                        source: name,
                        value: val,
                        votes: self.cur_rating_votes.take(),
                        is_default: self.cur_rating_default,
                    });
                }
            }
            self.cur_rating_votes = None;
            self.cur_rating_default = false;
        } else if depth == 4 && parent == Some("rating") {
            if lower == "value" {
                if let Ok(val) = trimmed.parse::<f64>() {
                    if val.is_finite() {
                        self.cur_rating_value = Some(val);
                    }
                }
            } else if lower == "votes" {
                let cleaned = trimmed.replace([',', ' '], "");
                if let Ok(v) = cleaned.parse::<i64>() {
                    if v >= 0 {
                        self.cur_rating_votes = Some(v);
                    }
                }
            }
        }

        if !self.stack.is_empty() {
            self.stack.pop();
        }
        self.text_buf.clear();
    }
}

pub fn parse_nfo(data: &[u8]) -> Result<NFOMetadata, CoreError> {
    if data.len() > MAX_NFO_BYTES {
        return Err(CoreError::new(
            "payloadTooLarge",
            format!(
                "NFO file exceeds the 2 MB safety limit ({} bytes).",
                data.len()
            ),
        ));
    }
    reject_forbidden_xml_directives(data).map_err(|code| {
        CoreError::new(
            code,
            "NFO XML contains forbidden DOCTYPE or ENTITY declarations.",
        )
    })?;

    let xml = crate::decode_xml_to_utf8(data)?;
    let mut reader = Reader::from_str(&xml);
    reader.config_mut().trim_text(false);
    let mut st = NfoState::default();

    loop {
        match reader.read_event() {
            Ok(Event::Start(e)) => {
                let lower = e.name().as_ref().to_ascii_lowercase();
                if st.stack.is_empty() {
                    if st.root_name.is_some() {
                        return Err(CoreError::new(
                            "malformedXML",
                            format!("Multiple root elements in NFO XML: unexpected <{lower}>."),
                        ));
                    }
                    st.root_name = Some(lower.clone());
                }
                st.stack.push(lower.clone());
                st.text_buf.clear();
                let parent = if st.stack.len() >= 2 {
                    Some(st.stack[st.stack.len() - 2].as_str())
                } else {
                    None
                };
                if lower == "rating" && parent == Some("ratings") {
                    st.cur_rating_name =
                        attr_value(&e, "name").map(|s| s.trim().to_ascii_lowercase());
                    st.cur_rating_default = attr_value(&e, "default")
                        .map(|s| s.eq_ignore_ascii_case("true"))
                        .unwrap_or(false);
                    st.cur_rating_value = None;
                    st.cur_rating_votes = None;
                } else if lower == "uniqueid" && st.stack.len() == 2 {
                    st.cur_unique_id_type =
                        attr_value(&e, "type").map(|s| s.trim().to_ascii_lowercase());
                } else if lower == "actor" && st.stack.len() == 2 {
                    st.cur_actor_name = None;
                    st.cur_actor_role = None;
                }
            }
            Ok(Event::Empty(e)) => {
                let lower = e.name().as_ref().to_ascii_lowercase();
                if st.stack.is_empty() {
                    if st.root_name.is_some() {
                        return Err(CoreError::new(
                            "malformedXML",
                            format!("Multiple root elements in NFO XML: unexpected <{lower}>."),
                        ));
                    }
                    st.root_name = Some(lower.clone());
                }
                st.stack.push(lower.clone());
                st.text_buf.clear();
                st.close_tag(&lower);
            }
            Ok(Event::Text(t)) => {
                st.text_buf
                    .push_str(&t.xml_content(quick_xml::XmlVersion::Implicit1_0));
            }
            Ok(Event::GeneralRef(r)) => {
                crate::append_xml_general_ref(&mut st.text_buf, &r);
            }
            Ok(Event::CData(c)) => {
                st.text_buf.push_str(c.as_ref());
            }
            Ok(Event::End(e)) => {
                let lower = e.name().as_ref().to_ascii_lowercase();
                st.close_tag(&lower);
            }
            Ok(Event::DocType(_)) => {
                return Err(CoreError::new(
                    "forbiddenXMLDirective",
                    "NFO XML contains forbidden DOCTYPE or ENTITY declarations.",
                ));
            }
            Ok(Event::Eof) => break,
            Err(e) => {
                return Err(CoreError::new(
                    "malformedXML",
                    format!("Failed to parse NFO XML: {e}."),
                ));
            }
            _ => {}
        }
    }

    if !st.stack.is_empty() {
        return Err(CoreError::new(
            "malformedXML",
            format!(
                "Truncated NFO XML: unclosed element <{}>.",
                st.stack.last().unwrap()
            ),
        ));
    }

    let root_str = st.root_name.unwrap_or_else(|| "none".to_string());
    let root_kind = NFORootKind::from_tag(&root_str).ok_or_else(|| {
        CoreError::new(
            "unsupportedRoot",
            format!("Unsupported NFO root element: <{root_str}>."),
        )
    })?;

    Ok(NFOMetadata {
        root_kind,
        title: st.title,
        original_title: st.original_title,
        year: st.year.or(st.fallback_date_year),
        plot: st.plot.or(st.outline),
        legacy_rating: st.legacy_rating,
        ratings: st.ratings,
        imdb_id: st.imdb_id,
        tmdb_id: st.tmdb_id,
        douban_id: st.douban_id,
        genres: st.genres,
        cast: st.cast,
        season: st.season,
        episode: st.episode,
        runtime_minutes: st.runtime_minutes,
        thumb_urls: st.thumb_urls,
        fanart_urls: st.fanart_urls,
    })
}

fn attr_value(e: &quick_xml::events::BytesStart<'_>, key: &str) -> Option<String> {
    for attr in e.attributes().flatten() {
        if attr.key.as_ref().eq_ignore_ascii_case(key) {
            return attr
                .normalized_value(quick_xml::XmlVersion::Implicit1_0)
                .ok()
                .map(|s| s.into_owned());
        }
    }
    None
}

fn extract_imdb_id(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if let Some(exact) = exact_imdb_id(trimmed) {
        return Some(exact);
    }
    let parsed = url::Url::parse(trimmed).ok()?;
    let host = parsed.host_str()?.to_ascii_lowercase();
    if !matches!(host.as_str(), "imdb.com" | "www.imdb.com" | "m.imdb.com") {
        return None;
    }
    parsed.path_segments()?.find_map(exact_imdb_id)
}

fn exact_imdb_id(token: &str) -> Option<String> {
    let lower = token.to_ascii_lowercase();
    let digits = lower.strip_prefix("tt")?;
    if (5..=12).contains(&digits.len()) && digits.bytes().all(|b| b.is_ascii_digit()) {
        Some(lower)
    } else {
        None
    }
}

fn extract_douban_id(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if is_douban_digits(trimmed) {
        return Some(trimmed.to_string());
    }
    let parsed = url::Url::parse(trimmed).ok()?;
    if !parsed.host_str()?.eq_ignore_ascii_case("movie.douban.com") {
        return None;
    }
    let segs: Vec<&str> = parsed.path_segments()?.collect();
    let idx = segs.iter().position(|&s| s == "subject")?;
    let candidate = *segs.get(idx + 1)?;
    if is_douban_digits(candidate) {
        Some(candidate.to_string())
    } else {
        None
    }
}

fn is_douban_digits(token: &str) -> bool {
    (5..=12).contains(&token.len()) && token.bytes().all(|b| b.is_ascii_digit())
}
