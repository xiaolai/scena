use std::sync::Mutex;

use serde::Deserialize;
use serde_json::{json, Value};

use crate::ffi::KernelResources;
use crate::{
    audio_dsp, channels_state, cli, current_utc_year, decode_base64_or_text, deeplink, library,
    media, playback_policy, plugins, podcast, podcast_store, preferences, ratings_cache_ops,
    ratings_db, ratings_http, ratings_match, subtitle, wall, watch_history, webchannel,
    webchannel_pool, CoreError,
};

const STATUS_OK: i32 = 0;
const STATUS_BAD_REQUEST: i32 = 2;
const STATUS_DOMAIN_ERROR: i32 = 3;

#[derive(Deserialize)]
struct CommandEnvelope {
    op: String,
    #[serde(default)]
    payload: Value,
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
    let env: CommandEnvelope = match serde_json::from_slice(cmd_bytes) {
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
    match handle_op(&env.op, env.payload, resources) {
        Ok(data) => (STATUS_OK, Some(op), envelope_ok(data)),
        Err(err) => (
            STATUS_DOMAIN_ERROR,
            Some(op),
            envelope_err(err.code, &err.message),
        ),
    }
}

fn handle_op(
    op: &str,
    payload: Value,
    resources: &Mutex<KernelResources>,
) -> Result<Value, CoreError> {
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
    match op {
        "subtitle.parse" => handle_subtitle_parse(payload),
        "media.parse_filename" => handle_media_parse_filename(payload),
        "media.parse_nfo" => handle_media_parse_nfo(payload),
        "podcast.parse_feed" => handle_podcast_parse_feed(payload),
        "podcast.parse_opml" => handle_podcast_parse_opml(payload),
        "podcast.parse_xiaoyuzhou_html" => handle_podcast_parse_xiaoyuzhou_html(payload),
        "webchannel.validate_manifest" => handle_webchannel_validate_manifest(payload),
        "webchannel.deterministic_uuid" => handle_webchannel_deterministic_uuid(payload),
        "webchannel.decide_navigation" => handle_webchannel_decide_navigation(payload),
        "webchannel.parse_watch_url" => handle_webchannel_parse_watch_url(payload),
        "webchannel.resolve_cover" => handle_webchannel_resolve_cover(payload),
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported op: {other}"),
        )),
    }
}

fn handle_subtitle_parse(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        text: Option<String>,
        data_base64: Option<String>,
        format: String,
    }
    let req: Req = serde_json::from_value(payload)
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

fn handle_media_parse_filename(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        path: String,
        current_year: Option<i32>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("media.parse_filename: {e}")))?;
    let year = req.current_year.unwrap_or_else(current_utc_year);
    let parsed = media::parse_filename(&req.path, year);
    serde_json::to_value(parsed)
        .map_err(|e| CoreError::new("serializeError", format!("serialize failed: {e}")))
}

fn handle_media_parse_nfo(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        xml: Option<String>,
        text: Option<String>,
        data_base64: Option<String>,
    }
    let req: Req = serde_json::from_value(payload)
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

fn handle_podcast_parse_feed(payload: Value) -> Result<Value, CoreError> {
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
    }
    let req: Req = serde_json::from_value(payload)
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
    let show = podcast::parse_feed(&bytes, &req.feed_url, req.allow_local_file_urls)?;
    serde_json::to_value(show)
        .map_err(|e| CoreError::new("serializeError", format!("serialize failed: {e}")))
}

fn handle_podcast_parse_opml(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        xml: Option<String>,
        text: Option<String>,
        data_base64: Option<String>,
    }
    let req: Req = serde_json::from_value(payload)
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

fn handle_podcast_parse_xiaoyuzhou_html(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        html: Option<String>,
        text: Option<String>,
        data_base64: Option<String>,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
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

fn handle_webchannel_deterministic_uuid(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    struct Req {
        #[serde(rename = "channelID")]
        channel_id: String,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("webchannel.deterministic_uuid: {e}"),
        )
    })?;
    Ok(json!({ "uuid": webchannel::deterministic_store_uuid(&req.channel_id) }))
}

fn handle_webchannel_decide_navigation(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        url: String,
        descriptor: Value,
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
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new(
            "invalidPayload",
            format!("webchannel.decide_navigation: {e}"),
        )
    })?;
    let desc = webchannel::validate_manifest_value(&req.descriptor)?;
    let decision = webchannel::decide_navigation(
        &req.url,
        &desc,
        req.active_region_id.as_deref(),
        req.is_main_frame,
        req.allow_common_auth_hosts,
        &req.extra_allowed_hosts,
    );
    Ok(decision.to_json())
}

fn handle_webchannel_parse_watch_url(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        url: String,
        page_title: String,
        #[serde(rename = "ogImageURL")]
        og_image_url: Option<String>,
        descriptor: Value,
        subtitle: Option<String>,
        artwork_strategy: Option<String>,
    }
    let req: Req = serde_json::from_value(payload).map_err(|e| {
        CoreError::new("invalidPayload", format!("webchannel.parse_watch_url: {e}"))
    })?;
    let desc = webchannel::validate_manifest_value(&req.descriptor)?;
    let item = webchannel::parse_watch_url(
        &req.url,
        &req.page_title,
        req.og_image_url.as_deref(),
        &desc,
        req.subtitle.as_deref(),
        req.artwork_strategy.as_deref(),
    );
    Ok(json!({ "item": item }))
}

fn handle_webchannel_resolve_cover(payload: Value) -> Result<Value, CoreError> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Req {
        descriptor: Option<Value>,
        url: String,
        #[serde(default)]
        policy: webchannel::WebChannelCoverRefererPolicy,
        #[serde(rename = "selectedRegionID")]
        selected_region_id: Option<String>,
        #[serde(default)]
        templates: Vec<webchannel::WebChannelCoverURLTemplate>,
    }
    let req: Req = serde_json::from_value(payload)
        .map_err(|e| CoreError::new("invalidPayload", format!("webchannel.resolve_cover: {e}")))?;
    let desc = match req.descriptor {
        Some(v) => Some(webchannel::validate_manifest_value(&v)?),
        None => None,
    };
    let resolved = webchannel::resolve_cover(
        desc.as_ref(),
        &req.url,
        req.policy,
        req.selected_region_id.as_deref(),
        &req.templates,
    );
    serde_json::to_value(resolved)
        .map_err(|e| CoreError::new("serializeError", format!("serialize failed: {e}")))
}
