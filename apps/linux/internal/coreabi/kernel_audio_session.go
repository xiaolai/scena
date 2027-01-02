package coreabi

// AudioChannelKind mirrors Rust core audio_session::ChannelKind.
type AudioChannelKind string

const (
	AudioChannelKindAudio AudioChannelKind = "audio"
	AudioChannelKindVideo AudioChannelKind = "video"
)

// AudioChannelClassifyRequest mirrors Rust core audio_session::ClassifyChannelRequest.
type AudioChannelClassifyRequest struct {
	ChannelID   *string `json:"channelId,omitempty"`
	Slug        *string `json:"slug,omitempty"`
	Title       *string `json:"title,omitempty"`
	MediaKind   *string `json:"mediaKind,omitempty"`
	Category    *string `json:"category,omitempty"`
	IsAudioOnly *bool   `json:"isAudioOnly,omitempty"`
}

// AudioChannelClassifyResponse mirrors Rust core audio_session::ClassifyChannelResponse.
type AudioChannelClassifyResponse struct {
	Kind                     AudioChannelKind `json:"kind"`
	IsAudioChannel           bool             `json:"isAudioChannel"`
	AllowsBackgroundPlayback bool             `json:"allowsBackgroundPlayback"`
	Reason                   string           `json:"reason"`
}

// AudioSessionState mirrors Rust core audio_session::AudioSessionState.
type AudioSessionState struct {
	ActiveSource              *string  `json:"activeSource"`
	PlayingSources            []string `json:"playingSources"`
	MutedChannelIDs           []string `json:"mutedChannelIds"`
	PipOrExternalChannelIDs   []string `json:"pipOrExternalChannelIds"`
	AudioChannelIDs           []string `json:"audioChannelIds"`
	AllowBackgroundVideoAudio bool     `json:"allowBackgroundVideoAudio"`
	AutoPauseAudioFocus       bool     `json:"autoPauseAudioFocus"`
}

// DefaultAudioSessionState returns an initialized AudioSessionState matching Rust defaults.
func DefaultAudioSessionState() AudioSessionState {
	return AudioSessionState{
		PlayingSources:          []string{},
		MutedChannelIDs:         []string{},
		PipOrExternalChannelIDs: []string{},
		AudioChannelIDs:         []string{},
		AutoPauseAudioFocus:     true,
	}
}

// AudioSessionEventType mirrors the tagged Rust core audio_session::AudioSessionEvent enum.
type AudioSessionEventType string

const (
	AudioSessionEventChannelActivated     AudioSessionEventType = "channelActivated"
	AudioSessionEventChannelDeactivated   AudioSessionEventType = "channelDeactivated"
	AudioSessionEventSourceStartedPlaying AudioSessionEventType = "sourceStartedPlaying"
	AudioSessionEventSourceStopped        AudioSessionEventType = "sourceStopped"
	AudioSessionEventUserMuteToggled      AudioSessionEventType = "userMuteToggled"
	AudioSessionEventPageVolumeEvent      AudioSessionEventType = "pageVolumeEvent"
)

// AudioSessionEvent mirrors Rust core audio_session::AudioSessionEvent.
type AudioSessionEvent struct {
	Type           AudioSessionEventType `json:"type"`
	ChannelID      *string               `json:"channelId,omitempty"`
	Source         *string               `json:"source,omitempty"`
	IsAudioChannel *bool                 `json:"isAudioChannel,omitempty"`
	IsAudible      *bool                 `json:"isAudible,omitempty"`
	Muted          *bool                 `json:"muted,omitempty"`
	Volume         *float64              `json:"volume,omitempty"`
}

// AudioSessionCommandType mirrors the tagged Rust core audio_session::AudioSessionCommand enum.
type AudioSessionCommandType string

const (
	AudioSessionCmdPauseSource          AudioSessionCommandType = "pauseSource"
	AudioSessionCmdSuspendWebMedia      AudioSessionCommandType = "suspendWebMedia"
	AudioSessionCmdEnforceMute          AudioSessionCommandType = "enforceMute"
	AudioSessionCmdEnsureNonZeroVolume  AudioSessionCommandType = "ensureNonZeroVolume"
	AudioSessionCmdResyncVolume         AudioSessionCommandType = "resyncVolume"
	AudioSessionCmdResumeAudioContext   AudioSessionCommandType = "resumeAudioContext"
	AudioSessionCmdSetAudioTrackEnabled AudioSessionCommandType = "setAudioTrackEnabled"
)

// AudioSessionCommand mirrors Rust core audio_session::AudioSessionCommand.
type AudioSessionCommand struct {
	Type           AudioSessionCommandType `json:"type"`
	Source         string                  `json:"source,omitempty"`
	ChannelID      string                  `json:"channelId,omitempty"`
	Suspended      *bool                   `json:"suspended,omitempty"`
	Muted          *bool                   `json:"muted,omitempty"`
	FallbackVolume *float64                `json:"fallbackVolume,omitempty"`
	Enabled        *bool                   `json:"enabled,omitempty"`
}

// AudioSessionTransitionRequest mirrors Rust core audio_session::TransitionRequest.
type AudioSessionTransitionRequest struct {
	State AudioSessionState `json:"state"`
	Event AudioSessionEvent `json:"event"`
}

// AudioSessionTransitionResponse mirrors Rust core audio_session::TransitionResponse.
type AudioSessionTransitionResponse struct {
	State    AudioSessionState     `json:"state"`
	Commands []AudioSessionCommand `json:"commands"`
}

// AudioTransport mirrors Rust core audio_session::AudioTransport.
type AudioTransport string

const (
	AudioTransportBluetooth AudioTransport = "bluetooth"
	AudioTransportUSB       AudioTransport = "usb"
	AudioTransportDisplay   AudioTransport = "display"
	AudioTransportAirPlay   AudioTransport = "airPlay"
	AudioTransportBuiltIn   AudioTransport = "builtIn"
	AudioTransportVirtual   AudioTransport = "virtual"
	AudioTransportUnknown   AudioTransport = "unknown"
)

// AudioRouteEventKind mirrors Rust core audio_session::RouteEventKind.
type AudioRouteEventKind string

const (
	AudioRouteEventDefaultChanged   AudioRouteEventKind = "defaultChanged"
	AudioRouteEventDeviceRemoved    AudioRouteEventKind = "deviceRemoved"
	AudioRouteEventServiceRestarted AudioRouteEventKind = "serviceRestarted"
)

// AudioRouteChangeCommandType mirrors Rust core audio_session::RouteChangeCommand.
type AudioRouteChangeCommandType string

const (
	AudioRouteCmdAutoPauseAll             AudioRouteChangeCommandType = "autoPauseAll"
	AudioRouteCmdReloadMpvAo              AudioRouteChangeCommandType = "reloadMpvAo"
	AudioRouteCmdResyncWebAudio           AudioRouteChangeCommandType = "resyncWebAudio"
	AudioRouteCmdClearStaleDeviceOverride AudioRouteChangeCommandType = "clearStaleDeviceOverride"
	AudioRouteCmdReregisterListeners      AudioRouteChangeCommandType = "reregisterListeners"
	AudioRouteCmdNoop                     AudioRouteChangeCommandType = "noop"
)

// AudioRouteChangeCommand mirrors Rust core audio_session::RouteChangeCommand.
type AudioRouteChangeCommand struct {
	Type AudioRouteChangeCommandType `json:"type"`
}

// AudioRouteChangeRequest mirrors Rust core audio_session::EvaluateRouteChangeRequest.
type AudioRouteChangeRequest struct {
	PrevDeviceUID           *string             `json:"prevDeviceUid,omitempty"`
	PrevTransport           AudioTransport      `json:"prevTransport,omitempty"`
	NewDeviceUID            *string             `json:"newDeviceUid,omitempty"`
	NewTransport            AudioTransport      `json:"newTransport,omitempty"`
	SelectedDeviceUID          *string             `json:"selectedDeviceUid,omitempty"`
	SelectedDeviceStillPresent *bool               `json:"selectedDeviceStillPresent,omitempty"`
	AffectedDeviceUID          *string             `json:"affectedDeviceUid,omitempty"`
	EventKind               AudioRouteEventKind `json:"eventKind"`
	IsAnyMediaPlaying       bool                `json:"isAnyMediaPlaying"`
	ActiveWebChannelPlaying bool                `json:"activeWebChannelPlaying"`
	UsingLibmpv             bool                `json:"usingLibmpv"`
}

// AudioRouteChangeResponse mirrors Rust core audio_session::EvaluateRouteChangeResponse.
type AudioRouteChangeResponse struct {
	ShouldAutoPause bool                      `json:"shouldAutoPause"`
	Reason          string                    `json:"reason"`
	Commands        []AudioRouteChangeCommand `json:"commands"`
}

// NowPlayingOwner mirrors Rust core audio_session::NowPlayingOwner.
type NowPlayingOwner string

const (
	NowPlayingOwnerCinema     NowPlayingOwner = "cinema"
	NowPlayingOwnerWebChannel NowPlayingOwner = "webChannel"
	NowPlayingOwnerWall       NowPlayingOwner = "wall"
	NowPlayingOwnerNone       NowPlayingOwner = "none"
)

// NowPlayingPlaybackState mirrors Rust core audio_session::NowPlayingPlaybackState.
type NowPlayingPlaybackState string

const (
	NowPlayingStatePlaying NowPlayingPlaybackState = "playing"
	NowPlayingStatePaused  NowPlayingPlaybackState = "paused"
	NowPlayingStateStopped NowPlayingPlaybackState = "stopped"
)

// NowPlayingArbitrateRequest mirrors Rust core audio_session::ArbitrateNowPlayingRequest.
type NowPlayingArbitrateRequest struct {
	WorkspaceMode            string  `json:"workspaceMode"`
	CinemaHasItem            bool    `json:"cinemaHasItem"`
	CinemaIsPlaying          bool    `json:"cinemaIsPlaying"`
	WebChannelAudiblePlaying bool    `json:"webChannelAudiblePlaying"`
	ActiveWebChannelID       *string `json:"activeWebChannelId,omitempty"`
	WallAudiblePlaying       bool    `json:"wallAudiblePlaying"`
}

// NowPlayingArbitrateResponse mirrors Rust core audio_session::ArbitrateNowPlayingResponse.
type NowPlayingArbitrateResponse struct {
	Owner                   NowPlayingOwner         `json:"owner"`
	OwnerChannelID          *string                 `json:"ownerChannelId"`
	PlaybackState           NowPlayingPlaybackState `json:"playbackState"`
	ShouldClearNativeCenter bool                    `json:"shouldClearNativeCenter"`
}

// ClassifyAudioChannel delegates channel audio/video classification to Rust op audio_session.classify_channel.
func (k *Kernel) ClassifyAudioChannel(req AudioChannelClassifyRequest) (AudioChannelClassifyResponse, error) {
	var resp AudioChannelClassifyResponse
	err := k.Dispatch("audio_session.classify_channel", req, &resp)
	return resp, err
}

// TransitionAudioSession delegates audio session transitions to Rust op audio_session.transition.
func (k *Kernel) TransitionAudioSession(req AudioSessionTransitionRequest) (AudioSessionTransitionResponse, error) {
	var resp AudioSessionTransitionResponse
	err := k.Dispatch("audio_session.transition", req, &resp)
	return resp, err
}

// EvaluateAudioRouteChange delegates audio route/daemon recovery decisions to Rust op audio_session.evaluate_route_change.
func (k *Kernel) EvaluateAudioRouteChange(req AudioRouteChangeRequest) (AudioRouteChangeResponse, error) {
	var resp AudioRouteChangeResponse
	err := k.Dispatch("audio_session.evaluate_route_change", req, &resp)
	return resp, err
}

// ArbitrateNowPlaying delegates MPRIS / Now Playing ownership arbitration to Rust op audio_session.arbitrate_now_playing.
func (k *Kernel) ArbitrateNowPlaying(req NowPlayingArbitrateRequest) (NowPlayingArbitrateResponse, error) {
	var resp NowPlayingArbitrateResponse
	err := k.Dispatch("audio_session.arbitrate_now_playing", req, &resp)
	return resp, err
}
