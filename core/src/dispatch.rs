use std::sync::{Arc, Mutex};

use serde::Deserialize;
use serde_json::value::RawValue;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use crate::ffi::KernelResources;
use crate::{
    audio_dsp, audio_session, bandwidth, channels_state, cli, current_utc_year,
    decode_base64_or_text, deeplink, library, media, playback_policy, plugins, podcast,
    podcast_store, preferences, ratings_cache_ops, ratings_db, ratings_http, ratings_match,
    subtitle, update_policy, wall, watch_history, webchannel, webchannel_pool, window_fit,
    CoreError,
};

const STATUS_OK: i32 = 0;
const STATUS_BAD_REQUEST: i32 = 2;
const STATUS_DOMAIN_ERROR: i32 = 3;

#[derive(Deserialize)]
struct CommandEnvelope<'a> {
    op: String,
    #[serde(borrow, default)]
    payload: Option<&'a RawValue>,
}

#[derive(Deserialize)]
struct PeekInnerId {
    #[serde(default)]
    id: String,
}

#[derive(Deserialize)]
struct PeekDescriptorId {
    #[serde(default)]
    id: String,
    #[serde(default, rename = "webChannel")]
    web_channel: Option<PeekInnerId>,
}

fn peek_channel_id(raw_json: &str) -> String {
    let Ok(peek) = serde_json::from_str::<PeekDescriptorId>(raw_json) else {
        return String::new();
    };
    if let Some(inner) = peek.web_channel {
        let trimmed = inner.id.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    peek.id.trim().to_string()
}

fn get_or_compile_webchannel(
    raw_desc: &RawValue,
    resources: &Mutex<KernelResources>,
) -> Result<Arc<webchannel::CompiledWebChannel>, CoreError> {
    let raw_str = raw_desc.get();
    let hash: [u8; 32] = Sha256::digest(raw_str.as_bytes()).into();
    let channel_id = peek_channel_id(raw_str);
    let key = (channel_id, hash);
    if !key.0.is_empty() {
        if let Ok(mut guard) = resources.lock() {
            if let Some(cached) = guard.webchannel_cache.get(&key) {
                return Ok(cached);
            }
        }
    }
    let val: Value = serde_json::from_str(raw_str).map_err(|e| {
        CoreError::new("invalidPayload", format!("webchannel descriptor JSON: {e}"))
    })?;
    let desc = webchannel::validate_manifest_value(&val)?;
    let compiled = Arc::new(webchannel::CompiledWebChannel::new(desc));
    let insert_key = (compiled.descriptor.id.clone(), hash);
    if let Ok(mut guard) = resources.lock() {
        guard.webchannel_cache.insert(insert_key, compiled.clone());
    }
    Ok(compiled)
}

pub fn envelope_ok(data: Value) -> Vec<u8> {
    serde_json::to_vec(&json!({ "ok": true, "data": data }))
        .unwrap_or_else(|_| b"{\"ok\":true,\"data\":null}".to_vec())
}

pub fn envelope_err(code: &str, message: &str) -> Vec<u8> {
    serde_json::to_vec(&json!({ "ok": false, "code": code, "message": message })).unwrap_or_else(
        |_| b"{\"ok\":false,\"code\":\"serializeError\",\"message\":\"failed\"}".to_vec(),
    )
}

pub fn dispatch_bytes(cmd_bytes: &[u8]) -> (i32, Option<String>, Vec<u8>) {
    let resources = Mutex::new(KernelResources::default());
    dispatch_bytes_with_resources(cmd_bytes, &resources)
}

pub fn dispatch_bytes_with_resources(
    cmd_bytes: &[u8],
    resources: &Mutex<KernelResources>,
) -> (i32, Option<String>, Vec<u8>) {
    let env: CommandEnvelope<'_> = match serde_json::from_slice(cmd_bytes) {
        Ok(e) => e,
        Err(err) => {
            return (
                STATUS_BAD_REQUEST,
                None,
                envelope_err("invalidEnvelope", &format!("Invalid command JSON: {err}")),
            );
        }
    };
    let op = env.op.clone();
    let raw_payload = env.payload.map(RawValue::get).unwrap_or("null");
    match handle_op(&env.op, raw_payload, resources) {
        Ok(data) => (STATUS_OK, Some(op), envelope_ok(data)),
        Err(err) => (
            STATUS_DOMAIN_ERROR,
            Some(op),
            envelope_err(err.code, &err.message),
        ),
    }
}

fn parse_payload_value(raw_payload: &str) -> Result<Value, CoreError> {
    serde_json::from_str(raw_payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("Invalid payload JSON: {e}")))
}

fn handle_op(
    op: &str,
    raw_payload: &str,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    if op.starts_with("update.") {
        return update_policy::dispatch_raw(op, raw_payload);
    }
    if op.starts_with("bandwidth.") {
        return bandwidth::dispatch_raw(op, raw_payload);
    }
    if op.starts_with("window.") {
        return window_fit::dispatch_raw(op, raw_payload);
    }
    if op.starts_with("audio_session.") {
        return audio_session::dispatch_raw(op, raw_payload);
    }
    match op {
        "subtitle.parse" => return handle_subtitle_parse(raw_payload),
        "media.parse_filename" => return handle_media_parse_filename(raw_payload),
        "media.parse_nfo" => return handle_media_parse_nfo(raw_payload),
        "podcast.parse_feed" => return handle_podcast_parse_feed(raw_payload),
        "podcast.parse_opml" => return handle_podcast_parse_opml(raw_payload),
        "podcast.parse_xiaoyuzhou_html" => {
            return handle_podcast_parse_xiaoyuzhou_html(raw_payload)
        }
        "webchannel.validate_manifest" => {
            let payload = parse_payload_value(raw_payload)?;
            return handle_webchannel_validate_manifest(payload);
        }
        "webchannel.deterministic_uuid" => {
            return handle_webchannel_deterministic_uuid(raw_payload)
        }
        "webchannel.decide_navigation" => {
            return handle_webchannel_decide_navigation(raw_payload, resources)
        }
        "webchannel.parse_watch_url" => {
            return handle_webchannel_parse_watch_url(raw_payload, resources)
        }
        "webchannel.resolve_cover" => {
            return handle_webchannel_resolve_cover(raw_payload, resources)
        }
        _ => {}
    }

    let payload = parse_payload_value(raw_payload)?;
    if op.starts_with("ratings_imdb.") {
        return ratings_db::dispatch(op, payload, resources);
    }
    if op.starts_with("ratings_cache.") {
        return ratings_cache_ops::dispatch(op, payload, resources);
    }
    if op.starts_with("channels_state.") {
        return channels_state::dispatch(op, payload);
    }
    if op.starts_with("watch_history.") {
        return watch_history::dispatch(op, payload);
    }
    if op.starts_with("wall.") {
        return wall::dispatch(op, payload);
    }
    if op.starts_with("dsp.") {
        return audio_dsp::dispatch(op, payload);
    }
    if op.starts_with("playback.") {
        return playback_policy::dispatch(op, payload);
    }
    if op.starts_with("ratings_match.") {
        return ratings_match::dispatch(op, payload);
    }
    if op.starts_with("deeplink.") {
        return deeplink::dispatch(op, payload);
    }
    if op.starts_with("preferences.") {
        return preferences::dispatch(op, payload);
    }
    if op.starts_with("plugins.") {
        return plugins::dispatch(op, payload);
    }
    if op.starts_with("webchannel_pool.") {
        return webchannel_pool::dispatch(op, payload);
    }
    if op.starts_with("cli.") {
        return cli::dispatch(op, payload);
    }
    if op.starts_with("library.") {
        return library::dispatch(op, payload);
    }
    if op.starts_with("podcast_store.") {
        return podcast_store::dispatch(op, payload);
    }
    if op.starts_with("ratings_http.") {
        return ratings_http::dispatch(op, payload);
    }
    Err(CoreError::new("unknownOp", format!("Unsupported op: {op}")))
}

fn handle_subtitle_parse(raw_payload: &str) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        text: Option<String>,
        data_base64: Option<String>,
        format: String,
    }
    let req: Req = serde_json::from_str(raw_payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("subtitle.parse: {e}")))?;
    let format = subtitle::SubtitleFormat::parse(&req.format)?;
    let bytes = decode_base64_or_text(
        req.text.as_deref(),
        req.data_base64.as_deref(),
        subtitle::MAX_SUBTITLE_BYTES,
    )
    .map_err(|(code, msg)| {
        let static_code = match code.as_str() {
            "payloadTooLarge" => "fileTooLarge",
            "invalidBase64" => "invalidBase64",
            _ => "missingPayload",
        };
        CoreError::new(static_code, msg)
    })?;
    let cues = subtitle::parse_bytes(&bytes, format)?;
    Ok(json!({ "cues": cues }))
}

fn handle_media_parse_filename(raw_payload: &str) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        path: String,
        current_year: Option<i32>,
    }
    let req: Req = serde_json::from_str(raw_payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("media.parse_filename: {e}")))?;
    let year = req.current_year.unwrap_or_else(current_utc_year);
    let parsed = media::parse_filename(&req.path, year);
    serde_json::to_value(parsed)
        .map_err(|e| CoreError::new("serializeError", format!("serialize failed: {e}")))
}

fn handle_media_parse_nfo(raw_payload: &str) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        xml: Option<String>,
        text: Option<String>,
        data_base64: Option<String>,
    }
    let req: Req = serde_json::from_str(raw_payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("media.parse_nfo: {e}")))?;
    let bytes = decode_base64_or_text(
        req.xml.as_deref().or(req.text.as_deref()),
        req.data_base64.as_deref(),
        media::MAX_NFO_BYTES,
    )
    .map_err(|(code, msg)| {
        let static_code = match code.as_str() {
            "payloadTooLarge" => "payloadTooLarge",
            "invalidBase64" => "invalidBase64",
            _ => "missingPayload",
        };
        CoreError::new(static_code, msg)
    })?;
    let parsed = media::parse_nfo(&bytes)?;
    serde_json::to_value(parsed)
        .map_err(|e| CoreError::new("serializeError", format!("serialize failed: {e}")))
}

fn handle_podcast_parse_feed(raw_payload: &str) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        xml: Option<String>,
        text: Option<String>,
        data_base64: Option<String>,
        #[serde(rename = "feedURL")]
        feed_url: String,
        #[serde(default, rename = "allowLocalFileURLs")]
        allow_local_file_urls: bool,
        #[serde(default, rename = "allowHttpFeeds")]
        allow_http_feeds: bool,
    }
    let req: Req = serde_json::from_str(raw_payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("podcast.parse_feed: {e}")))?;
    let bytes = decode_base64_or_text(
        req.xml.as_deref().or(req.text.as_deref()),
        req.data_base64.as_deref(),
        podcast::MAX_FEED_BYTES,
    )
    .map_err(|(code, msg)| {
        let static_code = match code.as_str() {
            "payloadTooLarge" => "payloadTooLarge",
            "invalidBase64" => "invalidBase64",
            _ => "missingPayload",
        };
        CoreError::new(static_code, msg)
    })?;
    let show = podcast::parse_feed_with_options(
        &bytes,
        &req.feed_url,
        req.allow_local_file_urls,
        req.allow_http_feeds,
    )?;
    serde_json::to_value(show)
        .map_err(|e| CoreError::new("serializeError", format!("serialize failed: {e}")))
}

fn handle_podcast_parse_opml(raw_payload: &str) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        xml: Option<String>,
        text: Option<String>,
        data_base64: Option<String>,
    }
    let req: Req = serde_json::from_str(raw_payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("podcast.parse_opml: {e}")))?;
    let bytes = decode_base64_or_text(
        req.xml.as_deref().or(req.text.as_deref()),
        req.data_base64.as_deref(),
        podcast::MAX_OPML_BYTES,
    )
    .map_err(|(code, msg)| {
        let static_code = match code.as_str() {
            "payloadTooLarge" => "payloadTooLarge",
            "invalidBase64" => "invalidBase64",
            _ => "missingPayload",
        };
        CoreError::new(static_code, msg)
    })?;
    let subscriptions = podcast::parse_opml(&bytes)?;
    Ok(json!({ "subscriptions": subscriptions }))
}

fn handle_podcast_parse_xiaoyuzhou_html(raw_payload: &str) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        html: Option<String>,
        text: Option<String>,
        data_base64: Option<String>,
    }
    let req: Req = serde_json::from_str(raw_payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("podcast.parse_xiaoyuzhou_html: {e}"),
        )
    })?;
    let bytes = decode_base64_or_text(
        req.html.as_deref().or(req.text.as_deref()),
        req.data_base64.as_deref(),
        podcast::MAX_XIAOYUZHOU_HTML_BYTES,
    )
    .map_err(|(code, msg)| {
        let static_code = match code.as_str() {
            "payloadTooLarge" => "payloadTooLarge",
            "invalidBase64" => "invalidBase64",
            _ => "missingPayload",
        };
        CoreError::new(static_code, msg)
    })?;
    let meta = podcast::parse_xiaoyuzhou_html_bytes(&bytes)?;
    serde_json::to_value(meta)
        .map_err(|e| CoreError::new("serializeError", format!("serialize failed: {e}")))
}

fn handle_webchannel_validate_manifest(payload: Value) -> Result<Value, CoreError> {
    let descriptor = webchannel::validate_manifest_value(&payload)?;
    Ok(json!({ "descriptor": descriptor }))
}

fn handle_webchannel_deterministic_uuid(raw_payload: &str) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    struct Req {
        #[serde(rename = "channelID")]
        channel_id: String,
    }
    let req: Req = serde_json::from_str(raw_payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("webchannel.deterministic_uuid: {e}"),
        )
    })?;
    Ok(json!({ "uuid": webchannel::deterministic_store_uuid(&req.channel_id) }))
}

fn handle_webchannel_decide_navigation(
    raw_payload: &str,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req<'a> {
        url: String,
        #[serde(borrow)]
        descriptor: &'a RawValue,
        #[serde(rename = "activeRegionID")]
        active_region_id: Option<String>,
        #[serde(default = "default_true")]
        is_main_frame: bool,
        #[serde(default = "default_true")]
        allow_common_auth_hosts: bool,
        #[serde(default)]
        extra_allowed_hosts: Vec<String>,
    }
    fn default_true() -> bool {
        true
    }
    let req: Req<'_> = serde_json::from_str(raw_payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("webchannel.decide_navigation: {e}"),
        )
    })?;
    let compiled = get_or_compile_webchannel(req.descriptor, resources)?;
    let decision = webchannel::decide_navigation(
        &req.url,
        &compiled.descriptor,
        req.active_region_id.as_deref(),
        req.is_main_frame,
        req.allow_common_auth_hosts,
        &req.extra_allowed_hosts,
    );
    Ok(decision.to_json())
}

fn handle_webchannel_parse_watch_url(
    raw_payload: &str,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req<'a> {
        url: String,
        page_title: String,
        #[serde(rename = "ogImageURL")]
        og_image_url: Option<String>,
        #[serde(borrow)]
        descriptor: &'a RawValue,
        subtitle: Option<String>,
        artwork_strategy: Option<String>,
    }
    let req: Req<'_> = serde_json::from_str(raw_payload).map_err(|e| {
        CoreError::new("invalidPayload", format!("webchannel.parse_watch_url: {e}"))
    })?;
    let compiled = get_or_compile_webchannel(req.descriptor, resources)?;
    let item = webchannel::parse_watch_url_compiled(
        &req.url,
        &req.page_title,
        req.og_image_url.as_deref(),
        &compiled,
        req.subtitle.as_deref(),
        req.artwork_strategy.as_deref(),
    );
    Ok(json!({ "item": item }))
}

fn handle_webchannel_resolve_cover(
    raw_payload: &str,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req<'a> {
        #[serde(borrow, default)]
        descriptor: Option<&'a RawValue>,
        url: String,
        #[serde(default)]
        policy: webchannel::WebChannelCoverRefererPolicy,
        #[serde(rename = "selectedRegionID")]
        selected_region_id: Option<String>,
        #[serde(default)]
        templates: Vec<webchannel::WebChannelCoverURLTemplate>,
    }
    let req: Req<'_> = serde_json::from_str(raw_payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("webchannel.resolve_cover: {e}")))?;
    let compiled = match req.descriptor {
        Some(raw) if raw.get() != "null" => Some(get_or_compile_webchannel(raw, resources)?),
        _ => None,
    };
    let resolved = webchannel::resolve_cover_compiled(
        compiled.as_deref(),
        &req.url,
        req.policy,
        req.selected_region_id.as_deref(),
        &req.templates,
    );
    serde_json::to_value(resolved)
        .map_err(|e| CoreError::new("serializeError", format!("serialize failed: {e}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn caches_validated_webchannel_descriptors_and_routes_new_ops() {
        let resources = Mutex::new(KernelResources::default());
        let desc = json!({
            "id": "com.example.cached",
            "name": "Cached",
            "homeURL": "https://example.com/",
            "allowedHosts": ["example.com"],
            "historyPatterns": [r"^/watch/([0-9]+)$"]
        });
        let nav_cmd = serde_json::to_vec(&json!({
            "op": "webchannel.decide_navigation",
            "payload": { "url": "https://example.com/watch/42", "descriptor": desc }
        }))
        .unwrap();
        let (rc, _, out) = dispatch_bytes_with_resources(&nav_cmd, &resources);
        assert_eq!(rc, STATUS_OK);
        let parsed: Value = serde_json::from_slice(&out).unwrap();
        assert_eq!(parsed["data"]["decision"], "allow");
        assert_eq!(resources.lock().unwrap().webchannel_cache.len(), 1);

        let watch_cmd = serde_json::to_vec(&json!({
            "op": "webchannel.parse_watch_url",
            "payload": { "url": "https://example.com/watch/42", "pageTitle": "Ep 42", "descriptor": desc }
        }))
        .unwrap();
        let (rc2, _, out2) = dispatch_bytes_with_resources(&watch_cmd, &resources);
        assert_eq!(rc2, STATUS_OK);
        let parsed2: Value = serde_json::from_slice(&out2).unwrap();
        assert_eq!(parsed2["data"]["item"]["contentID"], "watch_42");
        assert_eq!(resources.lock().unwrap().webchannel_cache.len(), 1);

        let cmp_cmd = serde_json::to_vec(&json!({
            "op": "update.compare_semver",
            "payload": { "lhs": "v0.2.0-beta.1", "rhs": "0.2.0" }
        }))
        .unwrap();
        let (rc3, _, out3) = dispatch_bytes_with_resources(&cmp_cmd, &resources);
        assert_eq!(rc3, STATUS_OK);
        assert_eq!(
            serde_json::from_slice::<Value>(&out3).unwrap()["data"]["order"],
            -1
        );

        let url_cmd = serde_json::to_vec(&json!({
            "op": "update.validate_release_url",
            "payload": { "url": "https://github.com/xiaolai/scena/releases/tag/v0.2.1" }
        }))
        .unwrap();
        let (rc4, _, out4) = dispatch_bytes_with_resources(&url_cmd, &resources);
        assert_eq!(rc4, STATUS_OK);
        assert_eq!(
            serde_json::from_slice::<Value>(&out4).unwrap()["data"]["valid"],
            true
        );

        let bw_cmd = serde_json::to_vec(&json!({
            "op": "bandwidth.estimate_bps",
            "payload": {
                "previousBps": 1_000_000.0,
                "elapsedSeconds": 10.0,
                "halfLifeSeconds": 10.0,
                "sampleBytes": 375_000,
                "sampleDurationSeconds": 1.0
            }
        }))
        .unwrap();
        let (rc5, _, out5) = dispatch_bytes_with_resources(&bw_cmd, &resources);
        assert_eq!(rc5, STATUS_OK);
        let est = serde_json::from_slice::<Value>(&out5).unwrap()["data"]["estimatedBps"]
            .as_f64()
            .unwrap();
        assert!((est - 2_000_000.0).abs() < 1e-6);

        let rec_cmd = serde_json::to_vec(&json!({
            "op": "bandwidth.record_sample",
            "payload": {
                "samples": [
                    { "bytes": 100_000, "durationSeconds": 1.0, "timestampEpochSeconds": 1000.0 }
                ],
                "newSample": { "bytes": 375_000, "durationSeconds": 1.0, "timestampEpochSeconds": 1010.0 },
                "maxSamples": 32,
                "halfLifeSeconds": 10.0
            }
        }))
        .unwrap();
        let (rc6, _, out6) = dispatch_bytes_with_resources(&rec_cmd, &resources);
        assert_eq!(rc6, STATUS_OK);
        let parsed6 = serde_json::from_slice::<Value>(&out6).unwrap();
        assert_eq!(parsed6["data"]["sampleCount"], 2);
        assert_eq!(parsed6["data"]["sampleBps"], 3_000_000.0);
        assert!((parsed6["data"]["ewmaBps"].as_f64().unwrap() - 1_900_000.0).abs() < 1e-6);
    }
}
