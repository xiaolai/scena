use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::CoreError;

const WEB_CHANNEL_PREFIX: &str = "webChannel:";
const DEFAULT_FALLBACK_VOLUME: f64 = 1.0;

const KNOWN_AUDIO_SLUGS: &[&str] = &[
    "spotify",
    "apple-music",
    "applemusic",
    "apple-podcasts",
    "podcasts",
    "youtube-music",
    "youtubemusic",
    "tidal",
    "deezer",
    "soundcloud",
    "amazon-music",
    "qq-music",
    "netease",
    "netease-music",
    "pocket-casts",
    "overcast",
    "audible",
    "bandcamp",
    "qobuz",
    "xiaoyuzhou",
    "ximalaya",
    "music",
];

fn default_true() -> bool {
    true
}

fn normalize_opt(raw: Option<&str>) -> Option<&str> {
    raw.map(str::trim).filter(|s| !s.is_empty())
}

fn normalize_slug(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut prev_dash = false;
    for ch in raw.trim().chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
            prev_dash = false;
        } else if (ch == '-' || ch == '_' || ch.is_whitespace()) && !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        } else if !ch.is_ascii() {
            out.push(ch);
            prev_dash = false;
        }
    }
    while out.ends_with('-') {
        out.pop();
    }
    out
}

fn compact_slug(normalized: &str) -> String {
    normalized.chars().filter(|&c| c != '-').collect()
}

fn matches_known_audio_slug(raw: &str) -> bool {
    let norm = normalize_slug(raw);
    if norm.is_empty() {
        return false;
    }
    let compact = compact_slug(&norm);
    KNOWN_AUDIO_SLUGS
        .iter()
        .any(|known| norm == *known || compact == known.replace('-', ""))
}

fn matches_known_audio_channel_id(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return false;
    }
    if matches_known_audio_slug(trimmed) {
        return true;
    }
    if let Some(last_segment) = trimmed.split('.').map(str::trim).rfind(|s| !s.is_empty()) {
        return matches_known_audio_slug(last_segment);
    }
    false
}

fn dedup_preserve_order(items: Vec<String>) -> Vec<String> {
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let trimmed = item.trim();
        if trimmed.is_empty() {
            continue;
        }
        if !out.iter().any(|existing: &String| existing == trimmed) {
            out.push(trimmed.to_string());
        }
    }
    out
}

fn web_channel_source(channel_id: &str) -> String {
    format!("{WEB_CHANNEL_PREFIX}{channel_id}")
}

fn extract_web_channel_id(source: &str) -> Option<&str> {
    source
        .strip_prefix(WEB_CHANNEL_PREFIX)
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn explicit_selected_device(raw: Option<&str>) -> Option<&str> {
    let trimmed = normalize_opt(raw)?;
    if trimmed.eq_ignore_ascii_case("auto") {
        return None;
    }
    Some(trimmed)
}

fn classify_kind_token(raw: Option<&str>) -> Option<ChannelKind> {
    let token = normalize_opt(raw)?.to_ascii_lowercase();
    match token.as_str() {
        "audio" | "music" | "podcast" => Some(ChannelKind::Audio),
        "video" => Some(ChannelKind::Video),
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// 3.1 audio_session.classify_channel
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ChannelKind {
    Audio,
    Video,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClassifyChannelRequest {
    #[serde(default)]
    pub channel_id: Option<String>,
    #[serde(default)]
    pub slug: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub media_kind: Option<String>,
    #[serde(default)]
    pub category: Option<String>,
    #[serde(default)]
    pub is_audio_only: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClassifyChannelResponse {
    pub kind: ChannelKind,
    pub is_audio_channel: bool,
    pub allows_background_playback: bool,
    pub reason: &'static str,
}

impl ClassifyChannelResponse {
    fn audio(reason: &'static str) -> Self {
        Self {
            kind: ChannelKind::Audio,
            is_audio_channel: true,
            allows_background_playback: true,
            reason,
        }
    }

    fn video(reason: &'static str) -> Self {
        Self {
            kind: ChannelKind::Video,
            is_audio_channel: false,
            allows_background_playback: false,
            reason,
        }
    }
}

pub fn classify_channel(req: &ClassifyChannelRequest) -> ClassifyChannelResponse {
    if let Some(is_audio_only) = req.is_audio_only {
        return if is_audio_only {
            ClassifyChannelResponse::audio("explicit_is_audio_only")
        } else {
            ClassifyChannelResponse::video("explicit_is_audio_only")
        };
    }

    if let Some(kind) = classify_kind_token(req.media_kind.as_deref()) {
        return match kind {
            ChannelKind::Audio => ClassifyChannelResponse::audio("media_kind"),
            ChannelKind::Video => ClassifyChannelResponse::video("media_kind"),
        };
    }

    if let Some(kind) = classify_kind_token(req.category.as_deref()) {
        return match kind {
            ChannelKind::Audio => ClassifyChannelResponse::audio("category"),
            ChannelKind::Video => ClassifyChannelResponse::video("category"),
        };
    }

    let id_match = req
        .channel_id
        .as_deref()
        .is_some_and(matches_known_audio_channel_id);
    let slug_match = req.slug.as_deref().is_some_and(matches_known_audio_slug);
    let title_match = req.title.as_deref().is_some_and(matches_known_audio_slug);

    if id_match || slug_match || title_match {
        return ClassifyChannelResponse::audio("known_audio_channel");
    }

    ClassifyChannelResponse::video("default_video")
}

// ---------------------------------------------------------------------------
// 3.2 audio_session.transition
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioSessionState {
    #[serde(default)]
    pub active_source: Option<String>,
    #[serde(default)]
    pub playing_sources: Vec<String>,
    #[serde(default)]
    pub muted_channel_ids: Vec<String>,
    #[serde(default)]
    pub pip_or_external_channel_ids: Vec<String>,
    #[serde(default)]
    pub audio_channel_ids: Vec<String>,
    #[serde(default)]
    pub allow_background_video_audio: bool,
    #[serde(default = "default_true")]
    pub auto_pause_audio_focus: bool,
}

impl Default for AudioSessionState {
    fn default() -> Self {
        Self {
            active_source: None,
            playing_sources: Vec::new(),
            muted_channel_ids: Vec::new(),
            pip_or_external_channel_ids: Vec::new(),
            audio_channel_ids: Vec::new(),
            allow_background_video_audio: false,
            auto_pause_audio_focus: true,
        }
    }
}

impl AudioSessionState {
    fn normalized(self) -> Self {
        Self {
            active_source: self
                .active_source
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string),
            playing_sources: dedup_preserve_order(self.playing_sources),
            muted_channel_ids: dedup_preserve_order(self.muted_channel_ids),
            pip_or_external_channel_ids: dedup_preserve_order(self.pip_or_external_channel_ids),
            audio_channel_ids: dedup_preserve_order(self.audio_channel_ids),
            allow_background_video_audio: self.allow_background_video_audio,
            auto_pause_audio_focus: self.auto_pause_audio_focus,
        }
    }

    fn is_audio_channel(&self, channel_id: &str, override_flag: Option<bool>) -> bool {
        if let Some(flag) = override_flag {
            return flag;
        }
        if self.audio_channel_ids.iter().any(|id| id == channel_id) {
            return true;
        }
        classify_channel(&ClassifyChannelRequest {
            channel_id: Some(channel_id.to_string()),
            ..ClassifyChannelRequest::default()
        })
        .is_audio_channel
    }

    fn is_pip_or_external(&self, channel_id: &str) -> bool {
        self.pip_or_external_channel_ids
            .iter()
            .any(|id| id == channel_id)
    }

    fn is_user_muted(&self, channel_id: &str) -> bool {
        self.muted_channel_ids.iter().any(|id| id == channel_id)
    }
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum AudioSessionEvent {
    #[serde(rename_all = "camelCase")]
    ChannelActivated {
        channel_id: String,
        #[serde(default)]
        is_audio_channel: Option<bool>,
    },
    #[serde(rename_all = "camelCase")]
    ChannelDeactivated {
        channel_id: String,
        #[serde(default)]
        is_audio_channel: Option<bool>,
    },
    #[serde(rename_all = "camelCase")]
    SourceStartedPlaying {
        source: String,
        #[serde(default)]
        is_audio_channel: Option<bool>,
        #[serde(default)]
        is_audible: Option<bool>,
    },
    #[serde(rename_all = "camelCase")]
    SourceStopped { source: String },
    #[serde(rename_all = "camelCase")]
    UserMuteToggled { channel_id: String, muted: bool },
    #[serde(rename_all = "camelCase")]
    PageVolumeEvent {
        channel_id: String,
        muted: bool,
        volume: f64,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum AudioSessionCommand {
    #[serde(rename_all = "camelCase")]
    PauseSource { source: String },
    #[serde(rename_all = "camelCase")]
    SuspendWebMedia { channel_id: String, suspended: bool },
    #[serde(rename_all = "camelCase")]
    EnforceMute { channel_id: String, muted: bool },
    #[serde(rename_all = "camelCase")]
    EnsureNonZeroVolume {
        channel_id: String,
        fallback_volume: f64,
    },
    #[serde(rename_all = "camelCase")]
    ResyncVolume { channel_id: String },
    #[serde(rename_all = "camelCase")]
    ResumeAudioContext { channel_id: String },
    #[serde(rename_all = "camelCase")]
    SetAudioTrackEnabled { source: String, enabled: bool },
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TransitionRequest {
    #[serde(default)]
    pub state: AudioSessionState,
    pub event: AudioSessionEvent,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TransitionResponse {
    pub state: AudioSessionState,
    pub commands: Vec<AudioSessionCommand>,
}

fn pause_other_playing_sources(
    state: &mut AudioSessionState,
    src: &str,
    commands: &mut Vec<AudioSessionCommand>,
) {
    let others: Vec<String> = state
        .playing_sources
        .iter()
        .filter(|s| s.as_str() != src)
        .cloned()
        .collect();
    state.playing_sources.retain(|s| s.as_str() == src);
    for other in others {
        commands.push(AudioSessionCommand::PauseSource {
            source: other.clone(),
        });
        if let Some(other_ch) = extract_web_channel_id(&other) {
            let other_audio = state.is_audio_channel(other_ch, None);
            let other_pip = state.is_pip_or_external(other_ch);
            if !other_audio && !other_pip && !state.allow_background_video_audio {
                commands.push(AudioSessionCommand::SuspendWebMedia {
                    channel_id: other_ch.to_string(),
                    suspended: true,
                });
            }
        }
    }
}

pub fn transition(req: &TransitionRequest) -> TransitionResponse {
    let mut state = req.state.clone().normalized();
    let mut commands = Vec::new();

    match &req.event {
        AudioSessionEvent::ChannelActivated { channel_id, .. } => {
            let Some(ch) = normalize_opt(Some(channel_id.as_str())) else {
                return TransitionResponse { state, commands };
            };
            state.active_source = Some(web_channel_source(ch));
            commands.push(AudioSessionCommand::SuspendWebMedia {
                channel_id: ch.to_string(),
                suspended: false,
            });
            if state.is_user_muted(ch) {
                commands.push(AudioSessionCommand::EnforceMute {
                    channel_id: ch.to_string(),
                    muted: true,
                });
            }
        }
        AudioSessionEvent::ChannelDeactivated {
            channel_id,
            is_audio_channel,
        } => {
            let Some(ch) = normalize_opt(Some(channel_id.as_str())) else {
                return TransitionResponse { state, commands };
            };
            let source = web_channel_source(ch);
            if state.active_source.as_deref() == Some(source.as_str()) {
                state.active_source = None;
            }
            let is_audio = state.is_audio_channel(ch, *is_audio_channel);
            let is_pip = state.is_pip_or_external(ch);
            if !is_audio && !is_pip && !state.allow_background_video_audio {
                state.playing_sources.retain(|s| s != &source);
                commands.push(AudioSessionCommand::PauseSource { source });
                commands.push(AudioSessionCommand::SuspendWebMedia {
                    channel_id: ch.to_string(),
                    suspended: true,
                });
            }
        }
        AudioSessionEvent::SourceStartedPlaying {
            source, is_audible, ..
        } => {
            let Some(src) = normalize_opt(Some(source.as_str())) else {
                return TransitionResponse { state, commands };
            };
            let audible = is_audible.unwrap_or(true);
            if state.auto_pause_audio_focus && audible {
                pause_other_playing_sources(&mut state, src, &mut commands);
            }
            if !state.playing_sources.iter().any(|s| s == src) {
                state.playing_sources.push(src.to_string());
            }
            if let Some(ch) = extract_web_channel_id(src) {
                if state.is_user_muted(ch) {
                    commands.push(AudioSessionCommand::EnforceMute {
                        channel_id: ch.to_string(),
                        muted: true,
                    });
                } else if audible {
                    commands.push(AudioSessionCommand::ResyncVolume {
                        channel_id: ch.to_string(),
                    });
                    commands.push(AudioSessionCommand::ResumeAudioContext {
                        channel_id: ch.to_string(),
                    });
                }
            }
        }
        AudioSessionEvent::SourceStopped { source } => {
            let Some(src) = normalize_opt(Some(source.as_str())) else {
                return TransitionResponse { state, commands };
            };
            state.playing_sources.retain(|s| s != src);
        }
        AudioSessionEvent::UserMuteToggled { channel_id, muted } => {
            let Some(ch) = normalize_opt(Some(channel_id.as_str())) else {
                return TransitionResponse { state, commands };
            };
            if *muted {
                if !state.is_user_muted(ch) {
                    state.muted_channel_ids.push(ch.to_string());
                }
                commands.push(AudioSessionCommand::EnforceMute {
                    channel_id: ch.to_string(),
                    muted: true,
                });
            } else {
                state.muted_channel_ids.retain(|id| id != ch);
                let src = format!("{WEB_CHANNEL_PREFIX}{ch}");
                if state.auto_pause_audio_focus && state.playing_sources.iter().any(|s| s == &src) {
                    pause_other_playing_sources(&mut state, &src, &mut commands);
                }
                commands.push(AudioSessionCommand::EnforceMute {
                    channel_id: ch.to_string(),
                    muted: false,
                });
                commands.push(AudioSessionCommand::EnsureNonZeroVolume {
                    channel_id: ch.to_string(),
                    fallback_volume: DEFAULT_FALLBACK_VOLUME,
                });
                commands.push(AudioSessionCommand::ResyncVolume {
                    channel_id: ch.to_string(),
                });
            }
        }
        AudioSessionEvent::PageVolumeEvent {
            channel_id,
            muted,
            volume,
        } => {
            let Some(ch) = normalize_opt(Some(channel_id.as_str())) else {
                return TransitionResponse { state, commands };
            };
            if state.is_user_muted(ch) && (!*muted || *volume > 0.0) {
                commands.push(AudioSessionCommand::EnforceMute {
                    channel_id: ch.to_string(),
                    muted: true,
                });
            }
        }
    }

    TransitionResponse { state, commands }
}

// ---------------------------------------------------------------------------
// 3.3 audio_session.evaluate_route_change
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AudioTransport {
    Bluetooth,
    Usb,
    Display,
    AirPlay,
    BuiltIn,
    Virtual,
    #[default]
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RouteEventKind {
    DefaultChanged,
    DeviceRemoved,
    ServiceRestarted,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EvaluateRouteChangeRequest {
    #[serde(default)]
    pub prev_device_uid: Option<String>,
    #[serde(default)]
    pub prev_transport: AudioTransport,
    #[serde(default)]
    pub new_device_uid: Option<String>,
    #[serde(default)]
    pub new_transport: AudioTransport,
    #[serde(default)]
    pub selected_device_uid: Option<String>,
    #[serde(default)]
    pub selected_device_still_present: Option<bool>,
    #[serde(default)]
    pub affected_device_uid: Option<String>,
    pub event_kind: RouteEventKind,
    #[serde(default)]
    pub is_any_media_playing: bool,
    #[serde(default)]
    pub active_web_channel_playing: bool,
    #[serde(default)]
    pub using_libmpv: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum RouteChangeCommand {
    AutoPauseAll,
    ReloadMpvAo,
    ResyncWebAudio,
    ClearStaleDeviceOverride,
    ReregisterListeners,
    Noop,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct EvaluateRouteChangeResponse {
    pub should_auto_pause: bool,
    pub reason: &'static str,
    pub commands: Vec<RouteChangeCommand>,
}

pub fn evaluate_route_change(req: &EvaluateRouteChangeRequest) -> EvaluateRouteChangeResponse {
    let mut commands = Vec::new();
    let prev_uid = normalize_opt(req.prev_device_uid.as_deref());
    let new_uid = normalize_opt(req.new_device_uid.as_deref());
    let selected = explicit_selected_device(req.selected_device_uid.as_deref());
    let affected = normalize_opt(req.affected_device_uid.as_deref());

    match req.event_kind {
        RouteEventKind::ServiceRestarted => {
            commands.push(RouteChangeCommand::ReregisterListeners);
            if req.using_libmpv {
                commands.push(RouteChangeCommand::ReloadMpvAo);
            }
            if req.active_web_channel_playing {
                commands.push(RouteChangeCommand::ResyncWebAudio);
            }
            EvaluateRouteChangeResponse {
                should_auto_pause: false,
                reason: "audio_service_restarted",
                commands,
            }
        }
        RouteEventKind::DefaultChanged => {
            let device_changed = match (prev_uid, new_uid) {
                (Some(p), Some(n)) => p != n,
                (None, None) => req.prev_transport != req.new_transport,
                _ => true,
            };
            let stale_override =
                selected.is_some() && req.selected_device_still_present == Some(false);

            if stale_override {
                let should_auto_pause = req.is_any_media_playing;
                if should_auto_pause {
                    commands.push(RouteChangeCommand::AutoPauseAll);
                }
                commands.push(RouteChangeCommand::ClearStaleDeviceOverride);
                if req.active_web_channel_playing && device_changed {
                    commands.push(RouteChangeCommand::ResyncWebAudio);
                }
                return EvaluateRouteChangeResponse {
                    should_auto_pause,
                    reason: "selected_device_unavailable",
                    commands,
                };
            }

            if selected.is_some() && !req.active_web_channel_playing {
                return EvaluateRouteChangeResponse {
                    should_auto_pause: false,
                    reason: "default_device_changed_ignored_explicit_output",
                    commands: vec![RouteChangeCommand::Noop],
                };
            }

            let (should_auto_pause, reason) = if req.prev_transport == AudioTransport::Bluetooth
                && req.new_transport != AudioTransport::Bluetooth
            {
                (req.is_any_media_playing, "bluetooth_disconnected_to_other")
            } else if matches!(
                req.prev_transport,
                AudioTransport::Usb | AudioTransport::Display | AudioTransport::AirPlay
            ) && req.new_transport == AudioTransport::BuiltIn
            {
                (req.is_any_media_playing, "external_disconnected_to_builtin")
            } else if device_changed {
                (false, "default_device_changed")
            } else {
                (false, "no_route_change")
            };

            if should_auto_pause {
                commands.push(RouteChangeCommand::AutoPauseAll);
            }
            if req.using_libmpv && selected.is_none() && device_changed {
                commands.push(RouteChangeCommand::ReloadMpvAo);
            }
            if req.active_web_channel_playing && device_changed {
                commands.push(RouteChangeCommand::ResyncWebAudio);
            }
            if commands.is_empty() {
                commands.push(RouteChangeCommand::Noop);
            }
            EvaluateRouteChangeResponse {
                should_auto_pause,
                reason,
                commands,
            }
        }
        RouteEventKind::DeviceRemoved => {
            if selected.is_some() {
                if affected == selected {
                    commands.push(RouteChangeCommand::ClearStaleDeviceOverride);
                    let should_auto_pause = req.is_any_media_playing;
                    if should_auto_pause {
                        commands.push(RouteChangeCommand::AutoPauseAll);
                    }
                    return EvaluateRouteChangeResponse {
                        should_auto_pause,
                        reason: "selected_device_removed",
                        commands,
                    };
                }
                if req.active_web_channel_playing && affected.is_some() && affected == prev_uid {
                    let should_auto_pause = req.is_any_media_playing;
                    if should_auto_pause {
                        commands.push(RouteChangeCommand::AutoPauseAll);
                    } else {
                        commands.push(RouteChangeCommand::Noop);
                    }
                    return EvaluateRouteChangeResponse {
                        should_auto_pause,
                        reason: "active_device_removed",
                        commands,
                    };
                }
                return EvaluateRouteChangeResponse {
                    should_auto_pause: false,
                    reason: "unrelated_device_removed",
                    commands: vec![RouteChangeCommand::Noop],
                };
            }
            if affected.is_some() && affected != prev_uid {
                return EvaluateRouteChangeResponse {
                    should_auto_pause: false,
                    reason: "unrelated_device_removed",
                    commands: vec![RouteChangeCommand::Noop],
                };
            }
            let active_removed = (affected.is_some() && affected == prev_uid)
                || (affected.is_none()
                    && matches!(
                        req.prev_transport,
                        AudioTransport::Bluetooth | AudioTransport::Usb
                    ));
            if active_removed {
                let should_auto_pause = req.is_any_media_playing;
                if should_auto_pause {
                    commands.push(RouteChangeCommand::AutoPauseAll);
                } else {
                    commands.push(RouteChangeCommand::Noop);
                }
                EvaluateRouteChangeResponse {
                    should_auto_pause,
                    reason: "active_device_removed",
                    commands,
                }
            } else {
                EvaluateRouteChangeResponse {
                    should_auto_pause: false,
                    reason: "unrelated_device_removed",
                    commands: vec![RouteChangeCommand::Noop],
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 3.4 audio_session.arbitrate_now_playing
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum NowPlayingOwner {
    Cinema,
    WebChannel,
    Wall,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum NowPlayingPlaybackState {
    Playing,
    Paused,
    Stopped,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArbitrateNowPlayingRequest {
    #[serde(default)]
    pub workspace_mode: String,
    #[serde(default)]
    pub cinema_has_item: bool,
    #[serde(default)]
    pub cinema_is_playing: bool,
    #[serde(default)]
    pub web_channel_audible_playing: bool,
    #[serde(default)]
    pub active_web_channel_id: Option<String>,
    #[serde(default)]
    pub wall_audible_playing: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ArbitrateNowPlayingResponse {
    pub owner: NowPlayingOwner,
    pub owner_channel_id: Option<String>,
    pub playback_state: NowPlayingPlaybackState,
    pub should_clear_native_center: bool,
}

pub fn arbitrate_now_playing(req: &ArbitrateNowPlayingRequest) -> ArbitrateNowPlayingResponse {
    let mode = req.workspace_mode.trim().to_ascii_lowercase();
    let active_ch = normalize_opt(req.active_web_channel_id.as_deref()).map(str::to_string);

    // 1. Active Cinema playback always wins.
    if req.cinema_is_playing {
        return ArbitrateNowPlayingResponse {
            owner: NowPlayingOwner::Cinema,
            owner_channel_id: None,
            playback_state: NowPlayingPlaybackState::Playing,
            should_clear_native_center: false,
        };
    }

    // 2. WebChannel workspace yields native center; only claims playing ownership when audible.
    if mode == "webchannel" {
        if req.web_channel_audible_playing {
            if let Some(ch) = active_ch {
                return ArbitrateNowPlayingResponse {
                    owner: NowPlayingOwner::WebChannel,
                    owner_channel_id: Some(ch),
                    playback_state: NowPlayingPlaybackState::Playing,
                    should_clear_native_center: true,
                };
            }
        }
        return ArbitrateNowPlayingResponse {
            owner: NowPlayingOwner::None,
            owner_channel_id: None,
            playback_state: NowPlayingPlaybackState::Stopped,
            should_clear_native_center: true,
        };
    }

    // 3. Background audible WebChannel beats paused Cinema.
    if req.web_channel_audible_playing {
        return ArbitrateNowPlayingResponse {
            owner: NowPlayingOwner::WebChannel,
            owner_channel_id: active_ch,
            playback_state: NowPlayingPlaybackState::Playing,
            should_clear_native_center: true,
        };
    }

    // 4. Background audible Wall beats paused Cinema.
    if req.wall_audible_playing {
        return ArbitrateNowPlayingResponse {
            owner: NowPlayingOwner::Wall,
            owner_channel_id: None,
            playback_state: NowPlayingPlaybackState::Playing,
            should_clear_native_center: true,
        };
    }

    // 5. Paused Cinema in Cinema workspace keeps paused ownership.
    if mode == "cinema" && req.cinema_has_item {
        return ArbitrateNowPlayingResponse {
            owner: NowPlayingOwner::Cinema,
            owner_channel_id: None,
            playback_state: NowPlayingPlaybackState::Paused,
            should_clear_native_center: false,
        };
    }

    // 6. Idle Wall workspace clears native center.
    if mode == "wall" {
        return ArbitrateNowPlayingResponse {
            owner: NowPlayingOwner::None,
            owner_channel_id: None,
            playback_state: NowPlayingPlaybackState::Stopped,
            should_clear_native_center: true,
        };
    }

    // 7. Fallback: paused Cinema if loaded, otherwise stopped/none.
    if req.cinema_has_item {
        ArbitrateNowPlayingResponse {
            owner: NowPlayingOwner::Cinema,
            owner_channel_id: None,
            playback_state: NowPlayingPlaybackState::Paused,
            should_clear_native_center: false,
        }
    } else {
        ArbitrateNowPlayingResponse {
            owner: NowPlayingOwner::None,
            owner_channel_id: None,
            playback_state: NowPlayingPlaybackState::Stopped,
            should_clear_native_center: true,
        }
    }
}

// ---------------------------------------------------------------------------
// Dispatch
// ---------------------------------------------------------------------------

pub fn dispatch(op: &str, payload: Value) -> Result<Value, CoreError> {
    match op {
        "audio_session.classify_channel" => {
            let req: ClassifyChannelRequest = serde_json::from_value(payload).map_err(|e| {
                CoreError::new(
                    "invalidPayload",
                    format!("audio_session.classify_channel: {e}"),
                )
            })?;
            to_value(classify_channel(&req))
        }
        "audio_session.transition" => {
            let req: TransitionRequest = serde_json::from_value(payload).map_err(|e| {
                CoreError::new("invalidPayload", format!("audio_session.transition: {e}"))
            })?;
            to_value(transition(&req))
        }
        "audio_session.evaluate_route_change" => {
            let req: EvaluateRouteChangeRequest = serde_json::from_value(payload).map_err(|e| {
                CoreError::new(
                    "invalidPayload",
                    format!("audio_session.evaluate_route_change: {e}"),
                )
            })?;
            to_value(evaluate_route_change(&req))
        }
        "audio_session.arbitrate_now_playing" => {
            let req: ArbitrateNowPlayingRequest = serde_json::from_value(payload).map_err(|e| {
                CoreError::new(
                    "invalidPayload",
                    format!("audio_session.arbitrate_now_playing: {e}"),
                )
            })?;
            to_value(arbitrate_now_playing(&req))
        }
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported audio_session op: {other}"),
        )),
    }
}

pub fn dispatch_raw(op: &str, raw_payload: &str) -> Result<Value, CoreError> {
    match op {
        "audio_session.classify_channel" => {
            let req: ClassifyChannelRequest = serde_json::from_str(raw_payload).map_err(|e| {
                CoreError::new(
                    "invalidPayload",
                    format!("audio_session.classify_channel: {e}"),
                )
            })?;
            to_value(classify_channel(&req))
        }
        "audio_session.transition" => {
            let req: TransitionRequest = serde_json::from_str(raw_payload).map_err(|e| {
                CoreError::new("invalidPayload", format!("audio_session.transition: {e}"))
            })?;
            to_value(transition(&req))
        }
        "audio_session.evaluate_route_change" => {
            let req: EvaluateRouteChangeRequest =
                serde_json::from_str(raw_payload).map_err(|e| {
                    CoreError::new(
                        "invalidPayload",
                        format!("audio_session.evaluate_route_change: {e}"),
                    )
                })?;
            to_value(evaluate_route_change(&req))
        }
        "audio_session.arbitrate_now_playing" => {
            let req: ArbitrateNowPlayingRequest =
                serde_json::from_str(raw_payload).map_err(|e| {
                    CoreError::new(
                        "invalidPayload",
                        format!("audio_session.arbitrate_now_playing: {e}"),
                    )
                })?;
            to_value(arbitrate_now_playing(&req))
        }
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported audio_session op: {other}"),
        )),
    }
}

fn to_value<T: Serialize>(resp: T) -> Result<Value, CoreError> {
    serde_json::to_value(resp)
        .map_err(|e| CoreError::new("serializeError", format!("serialize failed: {e}")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    // -- Golden Vector 1: Fast switch-away before poll --
    #[test]
    fn golden_01_fast_switch_away_before_poll() {
        let out = dispatch(
            "audio_session.transition",
            json!({
                "state": {
                    "activeSource": "webChannel:com.scenaplayer.plugin.netflix",
                    "playingSources": [],
                    "mutedChannelIds": [],
                    "pipOrExternalChannelIds": [],
                    "audioChannelIds": [],
                    "allowBackgroundVideoAudio": false,
                    "autoPauseAudioFocus": true
                },
                "event": {
                    "type": "channelDeactivated",
                    "channelId": "com.scenaplayer.plugin.netflix",
                    "isAudioChannel": false
                }
            }),
        )
        .unwrap();

        assert_eq!(out["state"]["activeSource"], Value::Null);
        assert_eq!(out["state"]["playingSources"], json!([]));
        assert_eq!(
            out["commands"],
            json!([
                { "type": "pauseSource", "source": "webChannel:com.scenaplayer.plugin.netflix" },
                { "type": "suspendWebMedia", "channelId": "com.scenaplayer.plugin.netflix", "suspended": true }
            ])
        );
    }

    // -- Golden Vector 2: Audio channel keeps playing when navigating to Library --
    #[test]
    fn golden_02_audio_channel_survives_deactivate() {
        let out = dispatch(
            "audio_session.transition",
            json!({
                "state": {
                    "activeSource": "webChannel:com.scenaplayer.plugin.spotify",
                    "playingSources": ["webChannel:com.scenaplayer.plugin.spotify"],
                    "audioChannelIds": ["com.scenaplayer.plugin.spotify"]
                },
                "event": {
                    "type": "channelDeactivated",
                    "channelId": "com.scenaplayer.plugin.spotify",
                    "isAudioChannel": true
                }
            }),
        )
        .unwrap();

        assert_eq!(out["state"]["activeSource"], Value::Null);
        assert_eq!(
            out["state"]["playingSources"],
            json!(["webChannel:com.scenaplayer.plugin.spotify"])
        );
        assert_eq!(out["commands"], json!([]));
    }

    // -- Golden Vector 3: New audible source pauses previous --
    #[test]
    fn golden_03_new_audible_source_pauses_previous() {
        let out = dispatch(
            "audio_session.transition",
            json!({
                "state": {
                    "playingSources": ["webChannel:com.scenaplayer.plugin.spotify"],
                    "audioChannelIds": ["com.scenaplayer.plugin.spotify"],
                    "autoPauseAudioFocus": true
                },
                "event": {
                    "type": "sourceStartedPlaying",
                    "source": "cinema",
                    "isAudible": true
                }
            }),
        )
        .unwrap();

        assert_eq!(out["state"]["playingSources"], json!(["cinema"]));
        assert_eq!(
            out["commands"],
            json!([
                { "type": "pauseSource", "source": "webChannel:com.scenaplayer.plugin.spotify" }
            ])
        );
    }

    // -- Golden Vector 4: Site tries to unmute user-muted channel --
    #[test]
    fn golden_04_page_volume_never_clears_user_mute() {
        let out = dispatch(
            "audio_session.transition",
            json!({
                "state": {
                    "mutedChannelIds": ["com.scenaplayer.plugin.netflix"]
                },
                "event": {
                    "type": "pageVolumeEvent",
                    "channelId": "com.scenaplayer.plugin.netflix",
                    "muted": false,
                    "volume": 1.0
                }
            }),
        )
        .unwrap();

        assert_eq!(
            out["state"]["mutedChannelIds"],
            json!(["com.scenaplayer.plugin.netflix"])
        );
        assert_eq!(
            out["commands"],
            json!([
                { "type": "enforceMute", "channelId": "com.scenaplayer.plugin.netflix", "muted": true }
            ])
        );
    }

    // -- Golden Vector 5: User unmutes channel stuck at volume 0 --
    #[test]
    fn golden_05_user_unmute_restores_non_zero_volume() {
        let out = dispatch(
            "audio_session.transition",
            json!({
                "state": {
                    "mutedChannelIds": ["com.scenaplayer.plugin.spotify"]
                },
                "event": {
                    "type": "userMuteToggled",
                    "channelId": "com.scenaplayer.plugin.spotify",
                    "muted": false
                }
            }),
        )
        .unwrap();

        assert_eq!(out["state"]["mutedChannelIds"], json!([]));
        assert_eq!(
            out["commands"],
            json!([
                { "type": "enforceMute", "channelId": "com.scenaplayer.plugin.spotify", "muted": false },
                { "type": "ensureNonZeroVolume", "channelId": "com.scenaplayer.plugin.spotify", "fallbackVolume": 1.0 },
                { "type": "resyncVolume", "channelId": "com.scenaplayer.plugin.spotify" }
            ])
        );
    }

    // -- Golden Vector 6: Mac Studio AirPods drop to Studio Display Speakers --
    #[test]
    fn golden_06_bluetooth_drop_to_studio_display_autopause() {
        let out = dispatch(
            "audio_session.evaluate_route_change",
            json!({
                "prevDeviceUid": "28-2D-7F-C2-D9-FF:output",
                "prevTransport": "bluetooth",
                "newDeviceUid": "AppleUSBAudioEngine:Apple Inc.:Studio Display",
                "newTransport": "display",
                "selectedDeviceUid": null,
                "affectedDeviceUid": null,
                "eventKind": "defaultChanged",
                "isAnyMediaPlaying": true,
                "activeWebChannelPlaying": true,
                "usingLibmpv": false
            }),
        )
        .unwrap();

        assert_eq!(out["shouldAutoPause"], true);
        assert_eq!(out["reason"], "bluetooth_disconnected_to_other");
        assert_eq!(
            out["commands"],
            json!([
                { "type": "autoPauseAll" },
                { "type": "resyncWebAudio" }
            ])
        );
    }

    // -- Golden Vector 7: coreaudiod restart while libmpv + WebChannel playing --
    #[test]
    fn golden_07_service_restarted_with_libmpv_and_webchannel() {
        let out = dispatch(
            "audio_session.evaluate_route_change",
            json!({
                "prevTransport": "builtIn",
                "newTransport": "builtIn",
                "eventKind": "serviceRestarted",
                "isAnyMediaPlaying": true,
                "activeWebChannelPlaying": true,
                "usingLibmpv": true
            }),
        )
        .unwrap();

        assert_eq!(out["shouldAutoPause"], false);
        assert_eq!(out["reason"], "audio_service_restarted");
        assert_eq!(
            out["commands"],
            json!([
                { "type": "reregisterListeners" },
                { "type": "reloadMpvAo" },
                { "type": "resyncWebAudio" }
            ])
        );
    }

    // -- Golden Vector 8: Windows unrelated USB device removed on auto --
    #[test]
    fn golden_08_unrelated_device_removed_is_noop() {
        let out = dispatch(
            "audio_session.evaluate_route_change",
            json!({
                "prevDeviceUid": "speakers",
                "prevTransport": "builtIn",
                "newTransport": "builtIn",
                "selectedDeviceUid": "auto",
                "affectedDeviceUid": "other",
                "eventKind": "deviceRemoved",
                "isAnyMediaPlaying": true,
                "activeWebChannelPlaying": false,
                "usingLibmpv": true
            }),
        )
        .unwrap();

        assert_eq!(out["shouldAutoPause"], false);
        assert_eq!(out["reason"], "unrelated_device_removed");
        assert_eq!(out["commands"], json!([{ "type": "noop" }]));
    }

    // -- Golden Vector 9: Paused Cinema vs playing background Spotify --
    #[test]
    fn golden_09_background_spotify_beats_paused_cinema() {
        let out = dispatch(
            "audio_session.arbitrate_now_playing",
            json!({
                "workspaceMode": "library",
                "cinemaHasItem": true,
                "cinemaIsPlaying": false,
                "webChannelAudiblePlaying": true,
                "activeWebChannelId": "com.scenaplayer.plugin.spotify",
                "wallAudiblePlaying": false
            }),
        )
        .unwrap();

        assert_eq!(
            out,
            json!({
                "owner": "webChannel",
                "ownerChannelId": "com.scenaplayer.plugin.spotify",
                "playbackState": "playing",
                "shouldClearNativeCenter": true
            })
        );
    }

    // -- Golden Vector 10: Linux WebChannel open with no active playback --
    #[test]
    fn golden_10_webchannel_idle_yields_none_stopped() {
        let out = dispatch(
            "audio_session.arbitrate_now_playing",
            json!({
                "workspaceMode": "webChannel",
                "cinemaHasItem": false,
                "cinemaIsPlaying": false,
                "webChannelAudiblePlaying": false,
                "activeWebChannelId": "com.scenaplayer.plugin.netflix",
                "wallAudiblePlaying": false
            }),
        )
        .unwrap();

        assert_eq!(
            out,
            json!({
                "owner": "none",
                "ownerChannelId": null,
                "playbackState": "stopped",
                "shouldClearNativeCenter": true
            })
        );
    }

    // -- Classification tests --
    #[test]
    fn classify_channel_precedence_and_case_insensitivity() {
        // Explicit isAudioOnly overrides known audio slug.
        let override_video = classify_channel(&ClassifyChannelRequest {
            channel_id: Some("com.scenaplayer.plugin.spotify".into()),
            slug: Some("spotify".into()),
            media_kind: Some("music".into()),
            is_audio_only: Some(false),
            ..Default::default()
        });
        assert_eq!(override_video.kind, ChannelKind::Video);
        assert!(!override_video.is_audio_channel);
        assert!(!override_video.allows_background_playback);
        assert_eq!(override_video.reason, "explicit_is_audio_only");

        // Explicit isAudioOnly overrides video channel.
        let override_audio = classify_channel(&ClassifyChannelRequest {
            channel_id: Some("com.scenaplayer.plugin.netflix".into()),
            media_kind: Some("video".into()),
            is_audio_only: Some(true),
            ..Default::default()
        });
        assert_eq!(override_audio.kind, ChannelKind::Audio);
        assert!(override_audio.is_audio_channel);
        assert!(override_audio.allows_background_playback);
        assert_eq!(override_audio.reason, "explicit_is_audio_only");

        // mediaKind beats category and slug.
        let mk_video = classify_channel(&ClassifyChannelRequest {
            channel_id: Some("com.scenaplayer.plugin.spotify".into()),
            media_kind: Some("  VIDEO ".into()),
            category: Some("music".into()),
            ..Default::default()
        });
        assert_eq!(mk_video.kind, ChannelKind::Video);
        assert_eq!(mk_video.reason, "media_kind");

        let mk_podcast = classify_channel(&ClassifyChannelRequest {
            channel_id: Some("com.example.custom".into()),
            media_kind: Some("Podcast".into()),
            ..Default::default()
        });
        assert_eq!(mk_podcast.kind, ChannelKind::Audio);
        assert_eq!(mk_podcast.reason, "media_kind");

        // category beats default and slug.
        let cat_music = classify_channel(&ClassifyChannelRequest {
            channel_id: Some("com.example.radio".into()),
            category: Some(" MUSIC ".into()),
            ..Default::default()
        });
        assert_eq!(cat_music.kind, ChannelKind::Audio);
        assert_eq!(cat_music.reason, "category");

        let cat_video = classify_channel(&ClassifyChannelRequest {
            channel_id: Some("com.scenaplayer.plugin.spotify".into()),
            category: Some("video".into()),
            ..Default::default()
        });
        assert_eq!(cat_video.kind, ChannelKind::Video);
        assert_eq!(cat_video.reason, "category");

        // All canonical slugs & compact variants match case-insensitively.
        for slug in KNOWN_AUDIO_SLUGS {
            let r = classify_channel(&ClassifyChannelRequest {
                slug: Some(slug.to_ascii_uppercase()),
                ..Default::default()
            });
            assert!(r.is_audio_channel, "expected audio for slug {slug}");
            assert_eq!(r.reason, "known_audio_channel");
        }
        for id in [
            "com.scenaplayer.plugin.applepodcasts",
            "com.scenaplayer.plugin.neteasemusic",
            "com.scenaplayer.plugin.qq-music",
            "com.scenaplayer.plugin.youtube-music",
        ] {
            let r = classify_channel(&ClassifyChannelRequest {
                channel_id: Some(id.to_string()),
                ..Default::default()
            });
            assert!(r.is_audio_channel, "expected audio for id {id}");
        }

        // Title match & non-matching video channels.
        let title_match = classify_channel(&ClassifyChannelRequest {
            title: Some("Apple Music".into()),
            ..Default::default()
        });
        assert!(title_match.is_audio_channel);
        assert_eq!(title_match.reason, "known_audio_channel");

        for non_audio in [
            "com.scenaplayer.plugin.netflix",
            "com.scenaplayer.plugin.youtube",
            "com.scenaplayer.plugin.music-video",
            "",
        ] {
            let r = classify_channel(&ClassifyChannelRequest {
                channel_id: Some(non_audio.to_string()),
                ..Default::default()
            });
            assert!(!r.is_audio_channel, "expected video for {non_audio}");
            assert_eq!(r.reason, "default_video");
        }
    }

    // -- Transition edge cases --
    #[test]
    fn transition_edge_cases_empty_ids_duplicates_pip_and_flags() {
        // Empty IDs / sources are no-ops (but normalize state duplicates).
        let empty = transition(&TransitionRequest {
            state: AudioSessionState {
                playing_sources: vec!["cinema".into(), " ".into(), "cinema".into(), "wall".into()],
                muted_channel_ids: vec!["ch1".into(), "ch1".into(), "".into()],
                ..Default::default()
            },
            event: AudioSessionEvent::ChannelActivated {
                channel_id: "   ".into(),
                is_audio_channel: None,
            },
        });
        assert_eq!(empty.commands, vec![]);
        assert_eq!(empty.state.playing_sources, vec!["cinema", "wall"]);
        assert_eq!(empty.state.muted_channel_ids, vec!["ch1"]);

        // Empty sourceStartedPlaying / channelDeactivated / sourceStopped / userMuteToggled / pageVolumeEvent.
        for evt in [
            AudioSessionEvent::ChannelDeactivated {
                channel_id: "".into(),
                is_audio_channel: Some(false),
            },
            AudioSessionEvent::SourceStartedPlaying {
                source: "  ".into(),
                is_audio_channel: None,
                is_audible: Some(true),
            },
            AudioSessionEvent::SourceStopped { source: "".into() },
            AudioSessionEvent::UserMuteToggled {
                channel_id: "".into(),
                muted: true,
            },
            AudioSessionEvent::PageVolumeEvent {
                channel_id: "".into(),
                muted: false,
                volume: 1.0,
            },
        ] {
            let res = transition(&TransitionRequest {
                state: AudioSessionState::default(),
                event: evt,
            });
            assert!(res.commands.is_empty());
        }

        // channelActivated unsuspends and re-enforces mute if channel is user-muted.
        let act_muted = transition(&TransitionRequest {
            state: AudioSessionState {
                muted_channel_ids: vec!["netflix".into()],
                ..Default::default()
            },
            event: AudioSessionEvent::ChannelActivated {
                channel_id: "netflix".into(),
                is_audio_channel: Some(false),
            },
        });
        assert_eq!(
            act_muted.state.active_source.as_deref(),
            Some("webChannel:netflix")
        );
        assert_eq!(
            act_muted.commands,
            vec![
                AudioSessionCommand::SuspendWebMedia {
                    channel_id: "netflix".into(),
                    suspended: false,
                },
                AudioSessionCommand::EnforceMute {
                    channel_id: "netflix".into(),
                    muted: true,
                },
            ]
        );

        // PiP channel stays alive on deactivate and is not suspended when focus switches.
        let pip_deact = transition(&TransitionRequest {
            state: AudioSessionState {
                active_source: Some("webChannel:netflix".into()),
                playing_sources: vec!["webChannel:netflix".into()],
                pip_or_external_channel_ids: vec!["netflix".into()],
                ..Default::default()
            },
            event: AudioSessionEvent::ChannelDeactivated {
                channel_id: "netflix".into(),
                is_audio_channel: Some(false),
            },
        });
        assert!(pip_deact.commands.is_empty());
        assert_eq!(pip_deact.state.playing_sources, vec!["webChannel:netflix"]);

        let pip_focus = transition(&TransitionRequest {
            state: AudioSessionState {
                playing_sources: vec!["webChannel:netflix".into(), "webChannel:hulu".into()],
                pip_or_external_channel_ids: vec!["netflix".into()],
                auto_pause_audio_focus: true,
                allow_background_video_audio: false,
                ..Default::default()
            },
            event: AudioSessionEvent::SourceStartedPlaying {
                source: "cinema".into(),
                is_audio_channel: None,
                is_audible: Some(true),
            },
        });
        assert_eq!(
            pip_focus.commands,
            vec![
                AudioSessionCommand::PauseSource {
                    source: "webChannel:netflix".into(),
                },
                AudioSessionCommand::PauseSource {
                    source: "webChannel:hulu".into(),
                },
                AudioSessionCommand::SuspendWebMedia {
                    channel_id: "hulu".into(),
                    suspended: true,
                },
            ]
        );

        // allowBackgroundVideoAudio: true keeps video channel alive on deactivate and skips suspend on focus steal.
        let bg_allowed = transition(&TransitionRequest {
            state: AudioSessionState {
                active_source: Some("webChannel:youtube".into()),
                playing_sources: vec!["webChannel:youtube".into()],
                allow_background_video_audio: true,
                ..Default::default()
            },
            event: AudioSessionEvent::ChannelDeactivated {
                channel_id: "youtube".into(),
                is_audio_channel: Some(false),
            },
        });
        assert!(bg_allowed.commands.is_empty());

        let bg_focus = transition(&TransitionRequest {
            state: AudioSessionState {
                playing_sources: vec!["webChannel:youtube".into()],
                allow_background_video_audio: true,
                auto_pause_audio_focus: true,
                ..Default::default()
            },
            event: AudioSessionEvent::SourceStartedPlaying {
                source: "cinema".into(),
                is_audio_channel: None,
                is_audible: Some(true),
            },
        });
        assert_eq!(
            bg_focus.commands,
            vec![AudioSessionCommand::PauseSource {
                source: "webChannel:youtube".into(),
            }]
        );

        // autoPauseAudioFocus: false does not pause other playing sources.
        let no_focus = transition(&TransitionRequest {
            state: AudioSessionState {
                playing_sources: vec!["webChannel:spotify".into()],
                audio_channel_ids: vec!["spotify".into()],
                auto_pause_audio_focus: false,
                ..Default::default()
            },
            event: AudioSessionEvent::SourceStartedPlaying {
                source: "webChannel:youtube".into(),
                is_audio_channel: Some(false),
                is_audible: Some(true),
            },
        });
        assert_eq!(
            no_focus.state.playing_sources,
            vec!["webChannel:spotify", "webChannel:youtube"]
        );
        assert_eq!(
            no_focus.commands,
            vec![
                AudioSessionCommand::ResyncVolume {
                    channel_id: "youtube".into(),
                },
                AudioSessionCommand::ResumeAudioContext {
                    channel_id: "youtube".into(),
                },
            ]
        );

        // Inaudible playback does not steal focus and does not resync WebChannel volume.
        let silent = transition(&TransitionRequest {
            state: AudioSessionState {
                playing_sources: vec!["webChannel:spotify".into()],
                auto_pause_audio_focus: true,
                ..Default::default()
            },
            event: AudioSessionEvent::SourceStartedPlaying {
                source: "webChannel:netflix".into(),
                is_audio_channel: Some(false),
                is_audible: Some(false),
            },
        });
        assert!(silent.commands.is_empty());
        assert_eq!(
            silent.state.playing_sources,
            vec!["webChannel:spotify", "webChannel:netflix"]
        );

        // Muted WebChannel starting playback emits enforceMute instead of resyncVolume/resumeAudioContext.
        let muted_start = transition(&TransitionRequest {
            state: AudioSessionState {
                muted_channel_ids: vec!["netflix".into()],
                ..Default::default()
            },
            event: AudioSessionEvent::SourceStartedPlaying {
                source: "webChannel:netflix".into(),
                is_audio_channel: Some(false),
                is_audible: Some(true),
            },
        });
        assert_eq!(
            muted_start.commands,
            vec![AudioSessionCommand::EnforceMute {
                channel_id: "netflix".into(),
                muted: true,
            }]
        );

        // pageVolumeEvent when muted with muted=true, volume=0.5 still enforces mute; volume=0.0 is quiet.
        let page_vol_nonzero = transition(&TransitionRequest {
            state: AudioSessionState {
                muted_channel_ids: vec!["netflix".into()],
                ..Default::default()
            },
            event: AudioSessionEvent::PageVolumeEvent {
                channel_id: "netflix".into(),
                muted: true,
                volume: 0.5,
            },
        });
        assert_eq!(
            page_vol_nonzero.commands,
            vec![AudioSessionCommand::EnforceMute {
                channel_id: "netflix".into(),
                muted: true,
            }]
        );
        let page_vol_quiet = transition(&TransitionRequest {
            state: AudioSessionState {
                muted_channel_ids: vec!["netflix".into()],
                ..Default::default()
            },
            event: AudioSessionEvent::PageVolumeEvent {
                channel_id: "netflix".into(),
                muted: true,
                volume: 0.0,
            },
        });
        assert!(page_vol_quiet.commands.is_empty());

        // userMuteToggled(true) adds once without duplicating, then sourceStopped removes playing source.
        let mute_on = transition(&TransitionRequest {
            state: AudioSessionState {
                muted_channel_ids: vec!["spotify".into()],
                playing_sources: vec!["webChannel:spotify".into()],
                ..Default::default()
            },
            event: AudioSessionEvent::UserMuteToggled {
                channel_id: "spotify".into(),
                muted: true,
            },
        });
        assert_eq!(mute_on.state.muted_channel_ids, vec!["spotify"]);
        assert_eq!(
            mute_on.commands,
            vec![AudioSessionCommand::EnforceMute {
                channel_id: "spotify".into(),
                muted: true,
            }]
        );

        let stopped = transition(&TransitionRequest {
            state: mute_on.state,
            event: AudioSessionEvent::SourceStopped {
                source: "webChannel:spotify".into(),
            },
        });
        assert!(stopped.state.playing_sources.is_empty());
        assert!(stopped.commands.is_empty());

        // Deactivating known audio channel without explicit isAudioChannel or audioChannelIds still preserves it.
        let inferred_audio = transition(&TransitionRequest {
            state: AudioSessionState {
                active_source: Some("webChannel:com.scenaplayer.plugin.spotify".into()),
                playing_sources: vec!["webChannel:com.scenaplayer.plugin.spotify".into()],
                ..Default::default()
            },
            event: AudioSessionEvent::ChannelDeactivated {
                channel_id: "com.scenaplayer.plugin.spotify".into(),
                is_audio_channel: None,
            },
        });
        assert!(inferred_audio.commands.is_empty());
        assert_eq!(inferred_audio.state.playing_sources.len(), 1);
    }

    // -- Route change edge cases --
    #[test]
    fn route_change_covers_transports_overrides_restarts_and_removals() {
        // serviceRestarted without libmpv or WebChannel only reregisters listeners.
        let restart_min = evaluate_route_change(&EvaluateRouteChangeRequest {
            prev_device_uid: None,
            prev_transport: AudioTransport::BuiltIn,
            new_device_uid: None,
            new_transport: AudioTransport::BuiltIn,
            selected_device_uid: None,
            selected_device_still_present: None,
            affected_device_uid: None,
            event_kind: RouteEventKind::ServiceRestarted,
            is_any_media_playing: true,
            active_web_channel_playing: false,
            using_libmpv: false,
        });
        assert!(!restart_min.should_auto_pause);
        assert_eq!(
            restart_min.commands,
            vec![RouteChangeCommand::ReregisterListeners]
        );

        // bluetooth -> every non-bluetooth transport auto-pauses when playing.
        for next in [
            AudioTransport::Display,
            AudioTransport::AirPlay,
            AudioTransport::Usb,
            AudioTransport::BuiltIn,
            AudioTransport::Virtual,
            AudioTransport::Unknown,
        ] {
            let res = evaluate_route_change(&EvaluateRouteChangeRequest {
                prev_device_uid: Some("bt-1".into()),
                prev_transport: AudioTransport::Bluetooth,
                new_device_uid: Some("new-1".into()),
                new_transport: next,
                selected_device_uid: Some("auto".into()),
                selected_device_still_present: None,
                affected_device_uid: None,
                event_kind: RouteEventKind::DefaultChanged,
                is_any_media_playing: true,
                active_web_channel_playing: false,
                using_libmpv: true,
            });
            assert!(res.should_auto_pause, "expected pause for bt -> {next:?}");
            assert_eq!(res.reason, "bluetooth_disconnected_to_other");
            assert_eq!(
                res.commands,
                vec![
                    RouteChangeCommand::AutoPauseAll,
                    RouteChangeCommand::ReloadMpvAo,
                ]
            );
        }

        // bluetooth -> bluetooth is not a disconnect.
        let bt_swap = evaluate_route_change(&EvaluateRouteChangeRequest {
            prev_device_uid: Some("bt-1".into()),
            prev_transport: AudioTransport::Bluetooth,
            new_device_uid: Some("bt-2".into()),
            new_transport: AudioTransport::Bluetooth,
            selected_device_uid: None,
            selected_device_still_present: None,
            affected_device_uid: None,
            event_kind: RouteEventKind::DefaultChanged,
            is_any_media_playing: true,
            active_web_channel_playing: false,
            using_libmpv: false,
        });
        assert!(!bt_swap.should_auto_pause);
        assert_eq!(bt_swap.reason, "default_device_changed");

        // external (usb / display / airPlay) -> builtIn auto-pauses when no explicit override blocks it,
        // and clears stale override when selected_device_still_present == Some(false).
        for prev in [
            AudioTransport::Usb,
            AudioTransport::Display,
            AudioTransport::AirPlay,
        ] {
            let res = evaluate_route_change(&EvaluateRouteChangeRequest {
                prev_device_uid: Some("ext-1".into()),
                prev_transport: prev,
                new_device_uid: Some("builtin".into()),
                new_transport: AudioTransport::BuiltIn,
                selected_device_uid: Some("ext-1".into()),
                selected_device_still_present: Some(false),
                affected_device_uid: None,
                event_kind: RouteEventKind::DefaultChanged,
                is_any_media_playing: true,
                active_web_channel_playing: true,
                using_libmpv: true,
            });
            assert!(res.should_auto_pause);
            assert_eq!(res.reason, "selected_device_unavailable");
            assert_eq!(
                res.commands,
                vec![
                    RouteChangeCommand::AutoPauseAll,
                    RouteChangeCommand::ClearStaleDeviceOverride,
                    RouteChangeCommand::ResyncWebAudio,
                ]
            );

            let sys_default = evaluate_route_change(&EvaluateRouteChangeRequest {
                prev_device_uid: Some("ext-1".into()),
                prev_transport: prev,
                new_device_uid: Some("builtin".into()),
                new_transport: AudioTransport::BuiltIn,
                selected_device_uid: None,
                selected_device_still_present: None,
                affected_device_uid: None,
                event_kind: RouteEventKind::DefaultChanged,
                is_any_media_playing: true,
                active_web_channel_playing: false,
                using_libmpv: true,
            });
            assert!(sys_default.should_auto_pause);
            assert_eq!(sys_default.reason, "external_disconnected_to_builtin");
            assert_eq!(
                sys_default.commands,
                vec![
                    RouteChangeCommand::AutoPauseAll,
                    RouteChangeCommand::ReloadMpvAo,
                ]
            );
        }

        // Changing system default while an explicitly selected DAC stays connected preserves the override.
        let keep_dac = evaluate_route_change(&EvaluateRouteChangeRequest {
            prev_device_uid: Some("usb-dac".into()),
            prev_transport: AudioTransport::Usb,
            new_device_uid: Some("bt-headphones".into()),
            new_transport: AudioTransport::Bluetooth,
            selected_device_uid: Some("usb-dac".into()),
            selected_device_still_present: Some(true),
            affected_device_uid: None,
            event_kind: RouteEventKind::DefaultChanged,
            is_any_media_playing: true,
            active_web_channel_playing: false,
            using_libmpv: true,
        });
        assert!(!keep_dac.should_auto_pause);
        assert_eq!(
            keep_dac.reason,
            "default_device_changed_ignored_explicit_output"
        );
        assert_eq!(keep_dac.commands, vec![RouteChangeCommand::Noop]);

        // deviceRemoved matching explicit selectedDeviceUid clears override and pauses.
        let rem_sel = evaluate_route_change(&EvaluateRouteChangeRequest {
            prev_device_uid: Some("speakers".into()),
            prev_transport: AudioTransport::BuiltIn,
            new_device_uid: None,
            new_transport: AudioTransport::Unknown,
            selected_device_uid: Some("dac-1".into()),
            selected_device_still_present: None,
            affected_device_uid: Some("dac-1".into()),
            event_kind: RouteEventKind::DeviceRemoved,
            is_any_media_playing: true,
            active_web_channel_playing: false,
            using_libmpv: true,
        });
        assert!(rem_sel.should_auto_pause);
        assert_eq!(rem_sel.reason, "selected_device_removed");
        assert_eq!(
            rem_sel.commands,
            vec![
                RouteChangeCommand::ClearStaleDeviceOverride,
                RouteChangeCommand::AutoPauseAll,
            ]
        );

        // Removing an unrelated system-default device does not pause explicitly routed Cinema playback.
        let rem_unrelated_default = evaluate_route_change(&EvaluateRouteChangeRequest {
            prev_device_uid: Some("default-bt".into()),
            prev_transport: AudioTransport::Bluetooth,
            new_device_uid: None,
            new_transport: AudioTransport::Unknown,
            selected_device_uid: Some("dac-1".into()),
            selected_device_still_present: Some(true),
            affected_device_uid: Some("default-bt".into()),
            event_kind: RouteEventKind::DeviceRemoved,
            is_any_media_playing: true,
            active_web_channel_playing: false,
            using_libmpv: true,
        });
        assert!(!rem_unrelated_default.should_auto_pause);
        assert_eq!(rem_unrelated_default.reason, "unrelated_device_removed");
        assert_eq!(
            rem_unrelated_default.commands,
            vec![RouteChangeCommand::Noop]
        );

        // deviceRemoved matching prevDeviceUid pauses; null affectedDeviceUid on bluetooth/usb pauses; on builtIn is noop.
        let rem_prev = evaluate_route_change(&EvaluateRouteChangeRequest {
            prev_device_uid: Some("bt-1".into()),
            prev_transport: AudioTransport::Bluetooth,
            new_device_uid: None,
            new_transport: AudioTransport::Unknown,
            selected_device_uid: None,
            selected_device_still_present: None,
            affected_device_uid: Some("bt-1".into()),
            event_kind: RouteEventKind::DeviceRemoved,
            is_any_media_playing: true,
            active_web_channel_playing: false,
            using_libmpv: false,
        });
        assert!(rem_prev.should_auto_pause);
        assert_eq!(rem_prev.commands, vec![RouteChangeCommand::AutoPauseAll]);

        let rem_null_usb = evaluate_route_change(&EvaluateRouteChangeRequest {
            prev_device_uid: Some("usb-1".into()),
            prev_transport: AudioTransport::Usb,
            new_device_uid: None,
            new_transport: AudioTransport::Unknown,
            selected_device_uid: None,
            selected_device_still_present: None,
            affected_device_uid: None,
            event_kind: RouteEventKind::DeviceRemoved,
            is_any_media_playing: true,
            active_web_channel_playing: false,
            using_libmpv: false,
        });
        assert!(rem_null_usb.should_auto_pause);

        let rem_null_builtin = evaluate_route_change(&EvaluateRouteChangeRequest {
            prev_device_uid: Some("builtin".into()),
            prev_transport: AudioTransport::BuiltIn,
            new_device_uid: None,
            new_transport: AudioTransport::Unknown,
            selected_device_uid: None,
            selected_device_still_present: None,
            affected_device_uid: None,
            event_kind: RouteEventKind::DeviceRemoved,
            is_any_media_playing: true,
            active_web_channel_playing: false,
            using_libmpv: false,
        });
        assert!(!rem_null_builtin.should_auto_pause);
        assert_eq!(rem_null_builtin.commands, vec![RouteChangeCommand::Noop]);
    }

    // -- Now Playing ownership matrix --
    #[test]
    fn now_playing_ownership_matrix_all_workspace_modes() {
        // Cinema playing wins in every workspace mode.
        for mode in ["cinema", "library", "wall", "webChannel", "podcasts"] {
            let r = arbitrate_now_playing(&ArbitrateNowPlayingRequest {
                workspace_mode: mode.into(),
                cinema_has_item: true,
                cinema_is_playing: true,
                web_channel_audible_playing: true,
                active_web_channel_id: Some("spotify".into()),
                wall_audible_playing: true,
            });
            assert_eq!(r.owner, NowPlayingOwner::Cinema);
            assert_eq!(r.playback_state, NowPlayingPlaybackState::Playing);
            assert!(!r.should_clear_native_center);
        }

        // webChannel mode with audible channel claims webChannel + clears native center.
        let wc_playing = arbitrate_now_playing(&ArbitrateNowPlayingRequest {
            workspace_mode: "webChannel".into(),
            cinema_has_item: true,
            cinema_is_playing: false,
            web_channel_audible_playing: true,
            active_web_channel_id: Some("spotify".into()),
            wall_audible_playing: false,
        });
        assert_eq!(wc_playing.owner, NowPlayingOwner::WebChannel);
        assert_eq!(wc_playing.owner_channel_id.as_deref(), Some("spotify"));
        assert_eq!(wc_playing.playback_state, NowPlayingPlaybackState::Playing);
        assert!(wc_playing.should_clear_native_center);

        // webChannel mode with no active channel ID yields none/stopped.
        let wc_empty = arbitrate_now_playing(&ArbitrateNowPlayingRequest {
            workspace_mode: "webChannel".into(),
            web_channel_audible_playing: true,
            active_web_channel_id: None,
            ..Default::default()
        });
        assert_eq!(wc_empty.owner, NowPlayingOwner::None);
        assert_eq!(wc_empty.playback_state, NowPlayingPlaybackState::Stopped);
        assert!(wc_empty.should_clear_native_center);

        // Background Wall audible beats paused Cinema.
        let wall_bg = arbitrate_now_playing(&ArbitrateNowPlayingRequest {
            workspace_mode: "library".into(),
            cinema_has_item: true,
            cinema_is_playing: false,
            web_channel_audible_playing: false,
            active_web_channel_id: None,
            wall_audible_playing: true,
        });
        assert_eq!(wall_bg.owner, NowPlayingOwner::Wall);
        assert_eq!(wall_bg.playback_state, NowPlayingPlaybackState::Playing);
        assert!(wall_bg.should_clear_native_center);

        // Wall mode idle yields none/stopped even if Cinema has a paused item.
        let wall_idle = arbitrate_now_playing(&ArbitrateNowPlayingRequest {
            workspace_mode: "wall".into(),
            cinema_has_item: true,
            cinema_is_playing: false,
            web_channel_audible_playing: false,
            active_web_channel_id: None,
            wall_audible_playing: false,
        });
        assert_eq!(wall_idle.owner, NowPlayingOwner::None);
        assert_eq!(wall_idle.playback_state, NowPlayingPlaybackState::Stopped);
        assert!(wall_idle.should_clear_native_center);

        // Cinema mode paused with item keeps paused ownership.
        let cin_paused = arbitrate_now_playing(&ArbitrateNowPlayingRequest {
            workspace_mode: "cinema".into(),
            cinema_has_item: true,
            cinema_is_playing: false,
            ..Default::default()
        });
        assert_eq!(cin_paused.owner, NowPlayingOwner::Cinema);
        assert_eq!(cin_paused.playback_state, NowPlayingPlaybackState::Paused);
        assert!(!cin_paused.should_clear_native_center);

        // Library mode with paused Cinema keeps paused Cinema; without item yields none/stopped.
        let lib_paused = arbitrate_now_playing(&ArbitrateNowPlayingRequest {
            workspace_mode: "library".into(),
            cinema_has_item: true,
            cinema_is_playing: false,
            ..Default::default()
        });
        assert_eq!(lib_paused.owner, NowPlayingOwner::Cinema);
        assert_eq!(lib_paused.playback_state, NowPlayingPlaybackState::Paused);
        assert!(!lib_paused.should_clear_native_center);

        let lib_empty = arbitrate_now_playing(&ArbitrateNowPlayingRequest {
            workspace_mode: "library".into(),
            cinema_has_item: false,
            cinema_is_playing: false,
            ..Default::default()
        });
        assert_eq!(lib_empty.owner, NowPlayingOwner::None);
        assert_eq!(lib_empty.playback_state, NowPlayingPlaybackState::Stopped);
        assert!(lib_empty.should_clear_native_center);
    }

    #[test]
    fn user_mute_toggled_unmute_enforces_exclusive_focus_when_playing() {
        let focused = transition(&TransitionRequest {
            state: AudioSessionState {
                playing_sources: vec![
                    "webChannel:spotify".into(),
                    "webChannel:netflix".into(),
                    "webChannel:youtube".into(),
                ],
                muted_channel_ids: vec!["youtube".into()],
                audio_channel_ids: vec!["spotify".into()],
                auto_pause_audio_focus: true,
                allow_background_video_audio: false,
                ..Default::default()
            },
            event: AudioSessionEvent::UserMuteToggled {
                channel_id: "youtube".into(),
                muted: false,
            },
        });
        assert_eq!(focused.state.playing_sources, vec!["webChannel:youtube"]);
        assert!(focused.state.muted_channel_ids.is_empty());
        assert_eq!(
            focused.commands,
            vec![
                AudioSessionCommand::PauseSource {
                    source: "webChannel:spotify".into(),
                },
                AudioSessionCommand::PauseSource {
                    source: "webChannel:netflix".into(),
                },
                AudioSessionCommand::SuspendWebMedia {
                    channel_id: "netflix".into(),
                    suspended: true,
                },
                AudioSessionCommand::EnforceMute {
                    channel_id: "youtube".into(),
                    muted: false,
                },
                AudioSessionCommand::EnsureNonZeroVolume {
                    channel_id: "youtube".into(),
                    fallback_volume: DEFAULT_FALLBACK_VOLUME,
                },
                AudioSessionCommand::ResyncVolume {
                    channel_id: "youtube".into(),
                },
            ]
        );

        let unfocused = transition(&TransitionRequest {
            state: AudioSessionState {
                playing_sources: vec!["webChannel:spotify".into(), "webChannel:youtube".into()],
                muted_channel_ids: vec!["youtube".into()],
                auto_pause_audio_focus: false,
                ..Default::default()
            },
            event: AudioSessionEvent::UserMuteToggled {
                channel_id: "youtube".into(),
                muted: false,
            },
        });
        assert_eq!(
            unfocused.state.playing_sources,
            vec!["webChannel:spotify", "webChannel:youtube"]
        );
        assert!(unfocused
            .commands
            .iter()
            .all(|c| !matches!(c, AudioSessionCommand::PauseSource { .. })));
    }

    // -- End-to-end dispatch.rs routing check --
    #[test]
    fn dispatch_bytes_routes_all_four_audio_session_ops() {
        let cases = [
            json!({ "op": "audio_session.classify_channel", "payload": { "slug": "spotify" } }),
            json!({ "op": "audio_session.transition", "payload": { "state": {}, "event": { "type": "sourceStopped", "source": "cinema" } } }),
            json!({ "op": "audio_session.evaluate_route_change", "payload": { "eventKind": "serviceRestarted" } }),
            json!({ "op": "audio_session.arbitrate_now_playing", "payload": { "workspaceMode": "library" } }),
        ];
        for cmd in cases {
            let bytes = serde_json::to_vec(&cmd).unwrap();
            let (rc, op, out) = crate::dispatch::dispatch_bytes(&bytes);
            assert_eq!(
                rc,
                0,
                "failed op {:?}: {}",
                op,
                String::from_utf8_lossy(&out)
            );
            let val: Value = serde_json::from_slice(&out).unwrap();
            assert_eq!(val["ok"], true);
        }
        assert!(dispatch("audio_session.bogus", json!({})).is_err());
        assert!(dispatch_raw("audio_session.bogus", "{}").is_err());
    }
}
