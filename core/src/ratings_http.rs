use std::collections::BTreeMap;

use serde::Deserialize;
use serde_json::{json, Value};

use crate::{extract_imdb_id, validated_https_url, CoreError};

const TMDB_API_HOST: &str = "api.themoviedb.org";
const DOUBAN_DEFAULT_ENDPOINT: &str = "https://movie.douban.com/j/subject_suggest";
const IMDB_SUGGESTION_HOST: &str = "v3.sg.media-imdb.com";
const CAPTCHA_MARKERS: &[&str] = &[
    "sec.douban.com",
    "captcha",
    "异常请求",
    "<title>登录</title>",
];

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "ratings_http.build_request" => handle_build_request(payload),
        "ratings_http.parse_response" => handle_parse_response(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported ratings_http op: {other}"),
        )),
    }
}

fn imdb_bucket(query: &str) -> char {
    let ch = query
        .trim()
        .to_ascii_lowercase()
        .chars()
        .next()
        .unwrap_or('x');
    if ch.is_ascii_lowercase() || ch.is_ascii_digit() {
        ch
    } else {
        'x'
    }
}

fn percent_encode_path_segment(input: &str) -> String {
    let mut out = String::with_capacity(input.len() * 2);
    for b in input.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn is_bearer_token(key: &str) -> bool {
    key.len() > 40 && key.contains('.')
}

fn sanitize_tmdb_image_path(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    if !trimmed.starts_with('/') || trimmed.contains("..") || trimmed.contains('\\') {
        return None;
    }
    Some(trimmed.to_string())
}

fn extract_year(date_str: Option<&str>) -> Option<i32> {
    let s = date_str?.trim();
    if s.len() >= 4 {
        s[..4]
            .parse::<i32>()
            .ok()
            .filter(|y| (1880..=2100).contains(y))
    } else {
        None
    }
}

fn is_forbidden_ipv4(ip: std::net::Ipv4Addr) -> bool {
    ip.is_loopback()
        || ip.is_private()
        || ip.is_link_local()
        || ip.is_unspecified()
        || ip.octets()[0] == 0
}

fn is_forbidden_douban_host(url: &url::Url) -> bool {
    match url.host() {
        Some(url::Host::Ipv4(ip)) => is_forbidden_ipv4(ip),
        Some(url::Host::Ipv6(ip)) => {
            if let Some(mapped) = ip.to_ipv4_mapped() {
                return is_forbidden_ipv4(mapped);
            }
            ip.is_loopback() || ip.is_unspecified() || (ip.segments()[0] & 0xffc0) == 0xfe80
        }
        Some(url::Host::Domain(domain)) => {
            let lower = domain.trim_end_matches('.').to_ascii_lowercase();
            lower == "localhost" || lower.ends_with(".localhost")
        }
        None => true,
    }
}

fn handle_build_request(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        provider: String,
        #[serde(default)]
        query: Option<String>,
        #[serde(default)]
        tmdb_id: Option<i64>,
        #[serde(default)]
        media_type: Option<String>,
        #[serde(default)]
        year: Option<i32>,
        #[serde(default)]
        language: Option<String>,
        #[serde(default)]
        api_key_or_token: Option<String>,
        #[serde(default)]
        douban_endpoint: Option<String>,
        #[serde(default)]
        douban_token: Option<String>,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new("invalidPayload", format!("ratings_http.build_request: {e}"))
    })?;

    let provider = req.provider.trim().to_ascii_lowercase();
    let media_type = match req
        .media_type
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .as_deref()
    {
        Some("tv") => "tv",
        _ => "movie",
    };
    let mut headers = BTreeMap::<String, String>::new();
    headers.insert("Accept".into(), "application/json".into());

    match provider.as_str() {
        "tmdb_search" => {
            let query = req
                .query
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| CoreError::new("invalidPayload", "tmdb_search requires query"))?;
            let mut url =
                url::Url::parse(&format!("https://{TMDB_API_HOST}/3/search/{media_type}"))
                    .map_err(|e| CoreError::new("invalidUrl", format!("{e}")))?;
            {
                let mut qp = url.query_pairs_mut();
                qp.append_pair("query", query);
                qp.append_pair("language", req.language.as_deref().unwrap_or("en-US"));
                qp.append_pair("include_adult", "false");
                if let Some(y) = req.year {
                    qp.append_pair(
                        if media_type == "movie" {
                            "year"
                        } else {
                            "first_air_date_year"
                        },
                        &y.to_string(),
                    );
                }
                if let Some(key) = req
                    .api_key_or_token
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    if is_bearer_token(key) {
                        headers.insert("Authorization".into(), format!("Bearer {key}"));
                    } else {
                        qp.append_pair("api_key", key);
                    }
                }
            }
            Ok(json!({
                "provider": provider,
                "method": "GET",
                "url": url.to_string(),
                "headers": headers,
                "timeoutMs": 12000,
                "maxResponseBytes": 2 * 1024 * 1024
            }))
        }
        "tmdb_details" | "tmdb_watch_providers" => {
            let tmdb_id = req
                .tmdb_id
                .filter(|&id| id > 0)
                .ok_or_else(|| CoreError::new("invalidPayload", "missing positive tmdbId"))?;
            let path = if provider == "tmdb_details" {
                format!("/3/{media_type}/{tmdb_id}")
            } else {
                format!("/3/{media_type}/{tmdb_id}/watch/providers")
            };
            let mut url = url::Url::parse(&format!("https://{TMDB_API_HOST}{path}"))
                .map_err(|e| CoreError::new("invalidUrl", format!("{e}")))?;
            {
                let mut qp = url.query_pairs_mut();
                if provider == "tmdb_details" {
                    qp.append_pair("language", req.language.as_deref().unwrap_or("en-US"));
                    qp.append_pair("append_to_response", "credits,external_ids");
                }
                if let Some(key) = req
                    .api_key_or_token
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    if is_bearer_token(key) {
                        headers.insert("Authorization".into(), format!("Bearer {key}"));
                    } else {
                        qp.append_pair("api_key", key);
                    }
                }
            }
            Ok(json!({
                "provider": provider,
                "method": "GET",
                "url": url.to_string(),
                "headers": headers,
                "timeoutMs": 12000,
                "maxResponseBytes": 2 * 1024 * 1024
            }))
        }
        "douban_suggest" => {
            let query = req
                .query
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| CoreError::new("invalidPayload", "douban_suggest requires query"))?;
            let base = match req
                .douban_endpoint
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(raw) => {
                    let parsed = validated_https_url(raw).ok_or_else(|| {
                        CoreError::new("invalidUrl", "doubanEndpoint must be HTTPS")
                    })?;
                    if is_forbidden_douban_host(&parsed) {
                        return Err(CoreError::new(
                            "invalidUrl",
                            "doubanEndpoint must not target loopback, link-local, unspecified, or private hosts",
                        ));
                    }
                    parsed
                }
                None => url::Url::parse(DOUBAN_DEFAULT_ENDPOINT)
                    .map_err(|e| CoreError::new("invalidUrl", format!("{e}")))?,
            };
            let mut url = base;
            url.query_pairs_mut().append_pair("q", query);
            if let Some(tok) = req
                .douban_token
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                headers.insert("Authorization".into(), format!("Bearer {tok}"));
            }
            Ok(json!({
                "provider": provider,
                "method": "GET",
                "url": url.to_string(),
                "headers": headers,
                "timeoutMs": 6000,
                "maxResponseBytes": 512 * 1024
            }))
        }
        "imdb_suggestion" => {
            let query = req
                .query
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    CoreError::new("invalidPayload", "imdb_suggestion requires query")
                })?;
            let lower = query.to_lowercase();
            let bucket = imdb_bucket(&lower);
            let encoded = percent_encode_path_segment(&lower);
            let url = format!("https://{IMDB_SUGGESTION_HOST}/suggestion/{bucket}/{encoded}.json");
            Ok(json!({
                "provider": provider,
                "method": "GET",
                "url": url,
                "headers": headers,
                "timeoutMs": 6000,
                "maxResponseBytes": 512 * 1024
            }))
        }
        other => Err(CoreError::new(
            "invalidPayload",
            format!("Unsupported ratings_http provider: {other}"),
        )),
    }
}

fn extract_json_ld(html: &str) -> Option<Value> {
    let lower = html.to_ascii_lowercase();
    let marker = "application/ld+json";
    let pos = lower.find(marker)?;
    let after_tag = html[pos..].find('>')? + pos + 1;
    let end_rel = lower[after_tag..].find("</script>")?;
    let snippet = html[after_tag..after_tag + end_rel].trim();
    serde_json::from_str::<Value>(snippet).ok()
}

fn parse_provider_rows(rows: Option<&Value>) -> Vec<Value> {
    rows.and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|r| {
                    let name = r.get("provider_name").and_then(Value::as_str)?.trim();
                    if name.is_empty() {
                        return None;
                    }
                    Some(json!({
                        "providerId": r.get("provider_id").and_then(Value::as_i64).unwrap_or(0),
                        "providerName": name,
                        "logoPath": sanitize_tmdb_image_path(r.get("logo_path").and_then(Value::as_str))
                    }))
                })
                .collect()
        })
        .unwrap_or_default()
}

fn handle_parse_response(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        provider: String,
        body: String,
        #[serde(default)]
        region: Option<String>,
        #[serde(default)]
        media_type: Option<String>,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("ratings_http.parse_response: {e}"),
        )
    })?;

    let provider = req.provider.trim().to_ascii_lowercase();
    let media_type = match req
        .media_type
        .as_deref()
        .map(|s| s.trim().to_ascii_lowercase())
        .as_deref()
    {
        Some("tv") => "tv",
        _ => "movie",
    };

    match provider.as_str() {
        "tmdb_search" => {
            let root: Value = serde_json::from_str(&req.body).map_err(|e| {
                CoreError::new("invalidJson", format!("Invalid TMDb search JSON: {e}"))
            })?;
            let items: Vec<Value> = root
                .get("results")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .map(|row| {
                            let title = row
                                .get("title")
                                .or_else(|| row.get("name"))
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .trim();
                            let orig = row
                                .get("original_title")
                                .or_else(|| row.get("original_name"))
                                .and_then(Value::as_str);
                            let date = row
                                .get("release_date")
                                .or_else(|| row.get("first_air_date"))
                                .and_then(Value::as_str);
                            json!({
                                "id": row.get("id").and_then(Value::as_i64).unwrap_or(0),
                                "mediaType": media_type,
                                "title": title,
                                "originalTitle": orig,
                                "year": extract_year(date),
                                "overview": row.get("overview").and_then(Value::as_str).map(str::trim),
                                "posterPath": sanitize_tmdb_image_path(row.get("poster_path").and_then(Value::as_str)),
                                "backdropPath": sanitize_tmdb_image_path(row.get("backdrop_path").and_then(Value::as_str)),
                                "voteAverage": row.get("vote_average").and_then(Value::as_f64)
                            })
                        })
                        .collect()
                })
                .unwrap_or_default();
            Ok(json!({ "provider": provider, "items": items }))
        }
        "tmdb_details" => {
            let row: Value = serde_json::from_str(&req.body).map_err(|e| {
                CoreError::new("invalidJson", format!("Invalid TMDb detail JSON: {e}"))
            })?;
            let runtime = row.get("runtime").and_then(Value::as_i64).or_else(|| {
                row.get("episode_run_time")
                    .and_then(Value::as_array)
                    .and_then(|a| a.first())
                    .and_then(Value::as_i64)
            });
            let genres: Vec<String> = row
                .get("genres")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(|g| g.get("name").and_then(Value::as_str))
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string)
                        .collect()
                })
                .unwrap_or_default();
            let cast: Vec<Value> = row
                .get("credits")
                .and_then(|c| c.get("cast"))
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .take(15)
                        .filter_map(|m| {
                            let name = m.get("name").and_then(Value::as_str)?.trim();
                            if name.is_empty() {
                                return None;
                            }
                            let character = m
                                .get("character")
                                .and_then(Value::as_str)
                                .map(str::trim)
                                .filter(|s| !s.is_empty());
                            Some(json!({ "name": name, "character": character }))
                        })
                        .collect()
                })
                .unwrap_or_default();
            let imdb_id = row
                .get("external_ids")
                .and_then(|e| e.get("imdb_id"))
                .and_then(Value::as_str)
                .and_then(extract_imdb_id);
            let date = row
                .get("release_date")
                .or_else(|| row.get("first_air_date"))
                .and_then(Value::as_str);
            Ok(json!({
                "provider": provider,
                "detail": {
                    "id": row.get("id").and_then(Value::as_i64).unwrap_or(0),
                    "mediaType": media_type,
                    "title": row.get("title").or_else(|| row.get("name")).and_then(Value::as_str).unwrap_or("").trim(),
                    "originalTitle": row.get("original_title").or_else(|| row.get("original_name")).and_then(Value::as_str),
                    "year": extract_year(date),
                    "runtimeMinutes": runtime,
                    "overview": row.get("overview").and_then(Value::as_str).map(str::trim),
                    "genres": genres,
                    "cast": cast,
                    "imdbId": imdb_id,
                    "posterPath": sanitize_tmdb_image_path(row.get("poster_path").and_then(Value::as_str)),
                    "backdropPath": sanitize_tmdb_image_path(row.get("backdrop_path").and_then(Value::as_str)),
                    "voteAverage": row.get("vote_average").and_then(Value::as_f64),
                    "voteCount": row.get("vote_count").and_then(Value::as_i64)
                }
            }))
        }
        "tmdb_watch_providers" => {
            let root: Value = serde_json::from_str(&req.body).map_err(|e| {
                CoreError::new("invalidJson", format!("Invalid watch providers JSON: {e}"))
            })?;
            let results = root.get("results").and_then(Value::as_object);
            let wanted = req
                .region
                .as_deref()
                .map(|s| s.trim().to_ascii_uppercase())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "US".to_string());
            let selected = results.and_then(|map| {
                map.get(&wanted)
                    .map(|v| (wanted.as_str(), v))
                    .or_else(|| map.get("US").map(|v| ("US", v)))
            });
            let Some((code, region_row)) = selected else {
                return Ok(json!({
                    "provider": provider,
                    "regionCode": Value::Null,
                    "link": Value::Null,
                    "flatrate": [],
                    "free": [],
                    "ads": [],
                    "rent": [],
                    "buy": []
                }));
            };
            let link = region_row
                .get("link")
                .and_then(Value::as_str)
                .and_then(validated_https_url)
                .map(|u| u.to_string());
            Ok(json!({
                "provider": provider,
                "regionCode": code,
                "link": link,
                "flatrate": parse_provider_rows(region_row.get("flatrate")),
                "free": parse_provider_rows(region_row.get("free")),
                "ads": parse_provider_rows(region_row.get("ads")),
                "rent": parse_provider_rows(region_row.get("rent")),
                "buy": parse_provider_rows(region_row.get("buy"))
            }))
        }
        "douban_suggest" => {
            let lowered = req.body.to_lowercase();
            if CAPTCHA_MARKERS.iter().any(|m| lowered.contains(m)) {
                return Ok(json!({
                    "provider": provider,
                    "captchaDetected": true,
                    "items": []
                }));
            }
            let parsed_val = if let Ok(v) = serde_json::from_str::<Value>(&req.body) {
                v
            } else if let Some(ld) = extract_json_ld(&req.body) {
                Value::Array(vec![ld])
            } else {
                return Err(CoreError::new(
                    "invalidJson",
                    "Invalid Douban suggest payload",
                ));
            };
            let rows: Vec<Value> = parsed_val
                .as_array()
                .map(|arr| {
                    arr.iter()
                        .map(|item| {
                            let rating_val = item
                                .get("aggregateRating")
                                .and_then(|a| a.get("ratingValue"))
                                .or_else(|| item.get("rating"))
                                .and_then(|v| v.as_f64().or_else(|| v.as_str().and_then(|s| s.parse().ok())));
                            let votes_val = item
                                .get("aggregateRating")
                                .and_then(|a| a.get("ratingCount"))
                                .or_else(|| item.get("votes"))
                                .and_then(|v| v.as_i64().or_else(|| v.as_str().and_then(|s| s.parse().ok())));
                            let douban_id = item
                                .get("id")
                                .and_then(Value::as_str)
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                                .map(str::to_string)
                                .or_else(|| {
                                    item.get("url")
                                        .and_then(Value::as_str)
                                        .and_then(crate::ratings_match::extract_douban_id)
                                });
                            json!({
                                "doubanId": douban_id,
                                "title": item.get("title").or_else(|| item.get("name")).and_then(Value::as_str).unwrap_or("").trim(),
                                "subTitle": item.get("sub_title").and_then(Value::as_str),
                                "year": item.get("year").and_then(|v| v.as_i64().or_else(|| v.as_str().and_then(|s| s.parse().ok()))),
                                "type": item.get("type").or_else(|| item.get("@type")).and_then(Value::as_str),
                                "url": item.get("url").and_then(Value::as_str),
                                "img": item.get("img").and_then(Value::as_str),
                                "rating": rating_val,
                                "votes": votes_val
                            })
                        })
                        .collect()
                })
                .unwrap_or_default();
            Ok(json!({
                "provider": provider,
                "captchaDetected": false,
                "items": rows
            }))
        }
        "imdb_suggestion" => {
            let root: Value = serde_json::from_str(&req.body).map_err(|e| {
                CoreError::new("invalidJson", format!("Invalid IMDb suggestion JSON: {e}"))
            })?;
            let items: Vec<Value> = root
                .get("d")
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(|row| {
                            let id = row.get("id").and_then(Value::as_str)?.trim();
                            let norm_id = extract_imdb_id(id)?;
                            Some(json!({
                                "id": norm_id,
                                "title": row.get("l").and_then(Value::as_str).unwrap_or("").trim(),
                                "year": row.get("y").and_then(Value::as_i64),
                                "qid": row.get("qid").and_then(Value::as_str).map(|s| s.to_ascii_lowercase()),
                                "rank": row.get("rank").and_then(Value::as_i64),
                                "stars": row.get("s").and_then(Value::as_str),
                                "imageUrl": row.get("i").and_then(|i| i.get("imageUrl")).and_then(Value::as_str)
                            }))
                        })
                        .collect()
                })
                .unwrap_or_default();
            Ok(json!({ "provider": provider, "items": items }))
        }
        other => Err(CoreError::new(
            "invalidPayload",
            format!("Unsupported ratings_http provider: {other}"),
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_requests_for_tmdb_douban_and_imdb() {
        let tmdb_v3 = handle_build_request(json!({
            "provider": "tmdb_search",
            "query": "Dune",
            "year": 2021,
            "mediaType": "movie",
            "apiKeyOrToken": "short_v3_key"
        }))
        .unwrap();
        assert!(tmdb_v3["url"]
            .as_str()
            .unwrap()
            .contains("api_key=short_v3_key"));
        assert!(tmdb_v3["headers"].get("Authorization").is_none());

        let tmdb_v4 = handle_build_request(json!({
            "provider": "tmdb_watch_providers",
            "tmdbId": 438631,
            "mediaType": "movie",
            "apiKeyOrToken": "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signature"
        }))
        .unwrap();
        assert!(tmdb_v4["headers"]["Authorization"]
            .as_str()
            .unwrap()
            .starts_with("Bearer "));

        let imdb = handle_build_request(json!({
            "provider": "imdb_suggestion",
            "query": "三体"
        }))
        .unwrap();
        assert!(imdb["url"]
            .as_str()
            .unwrap()
            .starts_with("https://v3.sg.media-imdb.com/suggestion/x/"));
    }

    #[test]
    fn parses_tmdb_douban_jsonld_captcha_and_imdb_responses() {
        let search = handle_parse_response(json!({
            "provider": "tmdb_search",
            "mediaType": "movie",
            "body": r#"{"results":[{"id":1,"title":"Dune","release_date":"2021-10-22","poster_path":"/abc.jpg","vote_average":7.9}]}"#
        }))
        .unwrap();
        assert_eq!(search["items"][0]["year"], 2021);
        assert_eq!(search["items"][0]["posterPath"], "/abc.jpg");

        let wp = handle_parse_response(json!({
            "provider": "tmdb_watch_providers",
            "region": "JP",
            "body": r#"{"results":{"US":{"link":"https://www.themoviedb.org/movie/1","flatrate":[{"provider_id":8,"provider_name":"Netflix","logo_path":"/n.png"}]}}}"#
        }))
        .unwrap();
        assert_eq!(wp["regionCode"], "US");
        assert_eq!(wp["flatrate"][0]["providerName"], "Netflix");

        let cap = handle_parse_response(json!({
            "provider": "douban_suggest",
            "body": "<html><title>登录</title>sec.douban.com</html>"
        }))
        .unwrap();
        assert_eq!(cap["captchaDetected"], true);

        let ld = handle_parse_response(json!({
            "provider": "douban_suggest",
            "body": r#"<html><script type="application/ld+json">{"@type":"Movie","name":"流浪地球","url":"https://movie.douban.com/subject/26266893/","aggregateRating":{"ratingValue":"7.9","ratingCount":"1500000"}}</script></html>"#
        }))
        .unwrap();
        assert_eq!(ld["items"][0]["doubanId"], "26266893");
        assert_eq!(ld["items"][0]["rating"], 7.9);

        let imdb = handle_parse_response(json!({
            "provider": "imdb_suggestion",
            "body": r#"{"d":[{"id":"tt1160419","l":"Dune","y":2021,"qid":"movie","rank":12}]}"#
        }))
        .unwrap();
        assert_eq!(imdb["items"][0]["id"], "tt1160419");
    }

    #[test]
    fn douban_suggest_rejects_local_and_private_custom_endpoints() {
        let bad_endpoints = [
            "https://localhost/j/subject_suggest".to_string(),
            "https://localhost./j/subject_suggest".to_string(),
            "https://api.localhost/j/subject_suggest".to_string(),
            format!("https://{}.{}.{}.{}/j/subject_suggest", 127, 0, 0, 1),
            format!("https://{}.{}.{}.{}:8443/j/subject_suggest", 127, 5, 5, 5),
            "https://[::1]/j/subject_suggest".to_string(),
            format!(
                "https://[::ffff:{}.{}.{}.{}]/j/subject_suggest",
                127, 0, 0, 1
            ),
            format!("https://{}.{}.{}.{}/latest/meta-data", 169, 254, 169, 254),
            "https://[fe80::1]/j/subject_suggest".to_string(),
            format!("https://{}.{}.{}.{}/j/subject_suggest", 0, 0, 0, 0),
            "https://[::]/j/subject_suggest".to_string(),
            format!("https://{}.{}.{}.{}/j/subject_suggest", 10, 0, 0, 5),
            format!("https://{}.{}.{}.{}/j/subject_suggest", 172, 16, 0, 1),
            format!("https://{}.{}.{}.{}/j/subject_suggest", 172, 31, 255, 254),
            format!("https://{}.{}.{}.{}/j/subject_suggest", 192, 168, 1, 10),
            format!(
                "https://[::ffff:{}.{}.{}.{}]/j/subject_suggest",
                10, 0, 0, 1
            ),
        ];
        for bad in &bad_endpoints {
            let err = handle_build_request(json!({
                "provider": "douban_suggest",
                "query": "Dune",
                "doubanEndpoint": bad,
                "doubanToken": "secret-token"
            }))
            .unwrap_err();
            assert_eq!(err.code, "invalidUrl", "endpoint should fail: {bad}");
        }

        let valid = handle_build_request(json!({
            "provider": "douban_suggest",
            "query": "Dune",
            "doubanEndpoint": "https://douban-proxy.example.com/j/subject_suggest",
            "doubanToken": "secret-token"
        }))
        .unwrap();
        assert_eq!(valid["headers"]["Authorization"], "Bearer secret-token");
        assert!(valid["url"]
            .as_str()
            .unwrap()
            .starts_with("https://douban-proxy.example.com/j/subject_suggest?q=Dune"));
    }
}
