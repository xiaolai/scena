package ui

import (
	"slices"
	"strings"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

const webChannelSourcePrefix = "webChannel:"

func audioSessionSourceWebChannel(channelID string) string {
	return webChannelSourcePrefix + strings.TrimSpace(channelID)
}

func webChannelIDFromSource(source string) string {
	if !strings.HasPrefix(source, webChannelSourcePrefix) {
		return ""
	}
	return strings.TrimSpace(strings.TrimPrefix(source, webChannelSourcePrefix))
}

func derefString(p *string) string {
	if p == nil {
		return ""
	}
	return *p
}

func strPtr(s string) *string {
	v := s
	return &v
}

func boolPtr(b bool) *bool {
	v := b
	return &v
}

func channelActivatedEvent(channelID string, isAudio bool) coreabi.AudioSessionEvent {
	return coreabi.AudioSessionEvent{
		Type:           coreabi.AudioSessionEventChannelActivated,
		ChannelID:      strPtr(channelID),
		IsAudioChannel: boolPtr(isAudio),
	}
}

func channelDeactivatedEvent(channelID string, isAudio bool) coreabi.AudioSessionEvent {
	return coreabi.AudioSessionEvent{
		Type:           coreabi.AudioSessionEventChannelDeactivated,
		ChannelID:      strPtr(channelID),
		IsAudioChannel: boolPtr(isAudio),
	}
}

func sourceStartedPlayingEvent(source string, isAudible bool) coreabi.AudioSessionEvent {
	return coreabi.AudioSessionEvent{
		Type:      coreabi.AudioSessionEventSourceStartedPlaying,
		Source:    strPtr(source),
		IsAudible: boolPtr(isAudible),
	}
}

func sourceStoppedEvent(source string) coreabi.AudioSessionEvent {
	return coreabi.AudioSessionEvent{
		Type:   coreabi.AudioSessionEventSourceStopped,
		Source: strPtr(source),
	}
}

func userMuteToggledEvent(channelID string, muted bool) coreabi.AudioSessionEvent {
	return coreabi.AudioSessionEvent{
		Type:      coreabi.AudioSessionEventUserMuteToggled,
		ChannelID: strPtr(channelID),
		Muted:     boolPtr(muted),
	}
}

func ensureSessionStateSlices(st *coreabi.AudioSessionState) {
	if st.PlayingSources == nil {
		st.PlayingSources = []string{}
	}
	if st.MutedChannelIDs == nil {
		st.MutedChannelIDs = []string{}
	}
	if st.PipOrExternalChannelIDs == nil {
		st.PipOrExternalChannelIDs = []string{}
	}
	if st.AudioChannelIDs == nil {
		st.AudioChannelIDs = []string{}
	}
	if !st.AutoPauseAudioFocus {
		st.AutoPauseAudioFocus = true
	}
}

func syncSessionStateFromPrefs(st *coreabi.AudioSessionState, prefs *models.Preferences) {
	ensureSessionStateSlices(st)
	if prefs == nil {
		return
	}
	st.AllowBackgroundVideoAudio = prefs.AllowBackgroundVideoAudio
	if prefs.MutedChannelIDs == nil {
		st.MutedChannelIDs = []string{}
	} else {
		st.MutedChannelIDs = slices.Clone(prefs.MutedChannelIDs)
	}
}

func (mw *MainWindow) audioSessionKernel() *coreabi.Kernel {
	if mw != nil && mw.App != nil && mw.App.Kernel != nil {
		return mw.App.Kernel
	}
	return coreabi.Shared()
}

func (mw *MainWindow) ensureAudioSessionState() {
	if mw == nil {
		return
	}
	if mw.audioSession.PlayingSources == nil &&
		mw.audioSession.MutedChannelIDs == nil &&
		mw.audioSession.PipOrExternalChannelIDs == nil &&
		mw.audioSession.AudioChannelIDs == nil &&
		!mw.audioSession.AutoPauseAudioFocus {
		mw.audioSession = coreabi.DefaultAudioSessionState()
		return
	}
	ensureSessionStateSlices(&mw.audioSession)
}

func (mw *MainWindow) lookupChannelByID(pluginID string) *models.ChannelInfo {
	if mw == nil || pluginID == "" {
		return nil
	}
	if mw.WebChannel != nil && mw.WebChannel.activeChannel != nil && mw.WebChannel.activeChannel.PluginID() == pluginID {
		return mw.WebChannel.activeChannel
	}
	if mw.App != nil && mw.App.Catalog != nil {
		return mw.App.Catalog.FindByPluginID(pluginID)
	}
	return nil
}

func (mw *MainWindow) recordChannelAudioClassification(ch *models.ChannelInfo) bool {
	if mw == nil || ch == nil {
		return false
	}
	mw.ensureAudioSessionState()
	isAudio := ClassifyAudioChannelWithKernel(mw.audioSessionKernel(), ch)
	if isAudio {
		if id := strings.TrimSpace(ch.PluginID()); id != "" && !slices.Contains(mw.audioSession.AudioChannelIDs, id) {
			mw.audioSession.AudioChannelIDs = append(mw.audioSession.AudioChannelIDs, id)
		}
	}
	return isAudio
}

// TransitionAudioSession routes a session event through Rust core audio_session.transition
// and executes the returned declarative command list against Cinema, VideoWall, and CEF WebChannels.
func (mw *MainWindow) TransitionAudioSession(ev coreabi.AudioSessionEvent) []coreabi.AudioSessionCommand {
	if mw == nil {
		return nil
	}
	k := mw.audioSessionKernel()
	if k == nil {
		return nil
	}
	mw.ensureAudioSessionState()
	if mw.App != nil && mw.App.Prefs != nil {
		snap := mw.App.Prefs.Snapshot()
		syncSessionStateFromPrefs(&mw.audioSession, &snap)
	}
	resp, err := k.TransitionAudioSession(coreabi.AudioSessionTransitionRequest{
		State: mw.audioSession,
		Event: ev,
	})
	if err != nil {
		return nil
	}
	mw.audioSession = resp.State
	mw.applyAudioSessionCommands(resp.Commands)
	return resp.Commands
}

func (mw *MainWindow) applyAudioSessionCommands(cmds []coreabi.AudioSessionCommand) {
	if mw == nil || len(cmds) == 0 {
		return
	}
	pausedWeb := map[string]bool{}
	for _, cmd := range cmds {
		switch cmd.Type {
		case coreabi.AudioSessionCmdPauseSource:
			switch {
			case cmd.Source == "cinema":
				if mw.Cinema != nil {
					mw.Cinema.PauseForOtherStage()
				}
			case cmd.Source == "wall":
				if mw.VideoWall != nil {
					mw.VideoWall.SetPaused(true)
				}
			default:
				if chID := webChannelIDFromSource(cmd.Source); chID != "" && mw.WebChannel != nil && !pausedWeb[chID] {
					pausedWeb[chID] = true
					mw.WebChannel.pauseChannelForSession(chID)
				}
			}
		case coreabi.AudioSessionCmdSuspendWebMedia:
			if mw.WebChannel == nil || cmd.ChannelID == "" || cmd.Suspended == nil {
				continue
			}
			if *cmd.Suspended {
				if !pausedWeb[cmd.ChannelID] {
					pausedWeb[cmd.ChannelID] = true
					mw.WebChannel.pauseChannelForSession(cmd.ChannelID)
				}
				mw.WebChannel.muteChannelForSession(cmd.ChannelID, true)
			} else {
				muted := mw.isChannelMuted(cmd.ChannelID)
				if mw.hiddenMutedWeb && mw.WebChannel.activeChannelID == cmd.ChannelID {
					muted = true
				}
				mw.WebChannel.muteChannelForSession(cmd.ChannelID, muted)
				if !(mw.hiddenMutedWeb && mw.WebChannel.activeChannelID == cmd.ChannelID) {
					mw.WebChannel.resumeAudioContextForSession(cmd.ChannelID)
				}
			}
		case coreabi.AudioSessionCmdEnforceMute:
			if mw.WebChannel != nil && cmd.ChannelID != "" && cmd.Muted != nil {
				muted := *cmd.Muted
				if mw.hiddenMutedWeb && mw.WebChannel.activeChannelID == cmd.ChannelID {
					muted = true
				}
				mw.WebChannel.muteChannelForSession(cmd.ChannelID, muted)
			}
		case coreabi.AudioSessionCmdEnsureNonZeroVolume:
			if mw.WebChannel != nil && cmd.ChannelID != "" && !mw.isChannelMuted(cmd.ChannelID) &&
				!(mw.hiddenMutedWeb && mw.WebChannel.activeChannelID == cmd.ChannelID) {
				fallback := 1.0
				if cmd.FallbackVolume != nil && *cmd.FallbackVolume > 0 {
					fallback = *cmd.FallbackVolume
				}
				mw.WebChannel.ensureNonZeroVolumeForSession(cmd.ChannelID, fallback)
			}
		case coreabi.AudioSessionCmdResyncVolume:
			if mw.WebChannel != nil && cmd.ChannelID != "" && !mw.isChannelMuted(cmd.ChannelID) &&
				!(mw.hiddenMutedWeb && mw.WebChannel.activeChannelID == cmd.ChannelID) {
				mw.WebChannel.resyncVolumeForSession(cmd.ChannelID)
			}
		case coreabi.AudioSessionCmdResumeAudioContext:
			if mw.WebChannel != nil && cmd.ChannelID != "" &&
				!(mw.hiddenMutedWeb && mw.WebChannel.activeChannelID == cmd.ChannelID) {
				mw.WebChannel.resumeAudioContextForSession(cmd.ChannelID)
			}
		}
	}
}

func (mw *MainWindow) mprisWorkspaceMode() string {
	if mw == nil {
		return "library"
	}
	switch mw.activeRoute.Kind {
	case "channel":
		return "webChannel"
	case "videowall":
		return "wall"
	case "cinema":
		return "cinema"
	default:
		return "library"
	}
}

func mprisStatusString(st coreabi.NowPlayingPlaybackState) string {
	switch st {
	case coreabi.NowPlayingStatePlaying:
		return "Playing"
	case coreabi.NowPlayingStatePaused:
		return "Paused"
	default:
		return "Stopped"
	}
}

// resolvedTransportOwner returns the arbitrated MPRIS/Now Playing owner (including a background
// audible WebChannel) so transport commands always target the advertised owner.
func (mw *MainWindow) resolvedTransportOwner() (coreabi.NowPlayingOwner, string) {
	if mw == nil {
		return coreabi.NowPlayingOwnerNone, ""
	}
	if resp, ok := mw.arbitrateNowPlaying(); ok {
		if resp.Owner == coreabi.NowPlayingOwnerWebChannel {
			chID := derefString(resp.OwnerChannelID)
			if chID == "" && mw.WebChannel != nil {
				chID = mw.WebChannel.audiblePlayingChannelID()
			}
			return resp.Owner, chID
		}
		if resp.Owner != coreabi.NowPlayingOwnerNone {
			return resp.Owner, ""
		}
	}
	switch mw.activeMediaStage {
	case "videowall":
		return coreabi.NowPlayingOwnerWall, ""
	case "webchannel":
		chID := ""
		if mw.WebChannel != nil {
			chID = mw.WebChannel.activeChannelID
		}
		return coreabi.NowPlayingOwnerWebChannel, chID
	default:
		return coreabi.NowPlayingOwnerCinema, ""
	}
}

// resolvedTrayMuteOwner keeps tray mute/unmute targeted at a tray-muted playing WebChannel
// so a second toggle unmutes Spotify instead of falling through to Cinema.
func (mw *MainWindow) resolvedTrayMuteOwner() (coreabi.NowPlayingOwner, string) {
	if mw == nil {
		return coreabi.NowPlayingOwnerNone, ""
	}
	if resp, ok := mw.arbitrateNowPlaying(); ok {
		if resp.Owner == coreabi.NowPlayingOwnerWebChannel {
			if chID := derefString(resp.OwnerChannelID); chID != "" {
				return resp.Owner, chID
			}
		} else if (resp.Owner == coreabi.NowPlayingOwnerCinema && mw.Cinema != nil && mw.Cinema.isPlaying) ||
			(resp.Owner == coreabi.NowPlayingOwnerWall && mw.VideoWall != nil && mw.VideoWall.IsActivelyPlaying()) {
			return resp.Owner, ""
		}
	}
	if mw.WebChannel != nil && mw.lastTrayMutedWebChannelID != "" {
		id := mw.lastTrayMutedWebChannelID
		if mw.WebChannel.channelPlaying[id] && mw.WebChannel.isChannelMuted(id) {
			return coreabi.NowPlayingOwnerWebChannel, id
		}
		mw.lastTrayMutedWebChannelID = ""
	}
	if mw.WebChannel != nil {
		cinemaPlaying := mw.Cinema != nil && mw.Cinema.isPlaying
		wallPlaying := mw.VideoWall != nil && mw.VideoWall.IsActivelyPlaying()
		if !cinemaPlaying && !wallPlaying {
			if id := mw.WebChannel.mutedPlayingChannelID(); id != "" {
				return coreabi.NowPlayingOwnerWebChannel, id
			}
		}
	}
	return mw.resolvedTransportOwner()
}

// ActiveStagePlayPause routes MPRIS2 / SNI tray PlayPause to the arbitrated owner (or active stage).
func (mw *MainWindow) ActiveStagePlayPause() {
	if mw == nil {
		return
	}
	owner, chID := mw.resolvedTransportOwner()
	switch owner {
	case coreabi.NowPlayingOwnerWall:
		if mw.VideoWall != nil {
			mw.VideoWall.TogglePlayPause()
		}
	case coreabi.NowPlayingOwnerWebChannel:
		if mw.WebChannel != nil {
			mw.WebChannel.ToggleChannelPlayPause(chID)
		}
	default:
		if mw.Cinema != nil {
			mw.Cinema.TogglePlayPause()
		}
	}
}

func (mw *MainWindow) ActiveStageSetPaused(paused bool) {
	if mw == nil {
		return
	}
	owner, chID := mw.resolvedTransportOwner()
	switch owner {
	case coreabi.NowPlayingOwnerWall:
		if mw.VideoWall != nil {
			mw.VideoWall.SetPaused(paused)
		}
	case coreabi.NowPlayingOwnerWebChannel:
		if mw.WebChannel != nil {
			muted := paused || mw.isChannelMuted(chID) || (mw.hiddenMutedWeb && mw.WebChannel.activeChannelID == chID)
			mw.WebChannel.SetChannelPaused(chID, paused, muted)
		}
	default:
		if mw.Cinema != nil {
			mw.Cinema.SetPaused(paused)
		}
	}
}

func (mw *MainWindow) ActiveStageStop() {
	if mw == nil {
		return
	}
	owner, chID := mw.resolvedTransportOwner()
	switch owner {
	case coreabi.NowPlayingOwnerWall:
		if mw.VideoWall != nil {
			mw.VideoWall.Stop()
		}
	case coreabi.NowPlayingOwnerWebChannel:
		if mw.WebChannel != nil {
			mw.WebChannel.SetChannelPaused(chID, true, true)
		}
	default:
		if mw.Cinema != nil {
			mw.Cinema.Stop()
		}
	}
}

func (mw *MainWindow) toggleWebChannelMuteByID(pluginID string) {
	if mw == nil || pluginID == "" {
		return
	}
	nextMuted := !mw.isChannelMuted(pluginID)
	if nextMuted {
		mw.lastTrayMutedWebChannelID = pluginID
	} else if mw.lastTrayMutedWebChannelID == pluginID {
		mw.lastTrayMutedWebChannelID = ""
	}
	if mw.App != nil && mw.App.Prefs != nil {
		_ = mw.App.Prefs.Update(func(p *models.Preferences) {
			p.MutedChannelIDs = slices.DeleteFunc(p.MutedChannelIDs, func(id string) bool { return id == pluginID })
			if nextMuted {
				p.MutedChannelIDs = append(p.MutedChannelIDs, pluginID)
			}
		})
	}
	if mw.WebChannel != nil {
		mw.WebChannel.muteChannelForSession(pluginID, nextMuted)
	}
	mw.TransitionAudioSession(userMuteToggledEvent(pluginID, nextMuted))
	if !nextMuted && mw.WebChannel != nil && mw.WebChannel.channelPlaying[pluginID] &&
		!(mw.hiddenMutedWeb && mw.WebChannel.activeChannelID == pluginID) {
		mw.TransitionAudioSession(sourceStartedPlayingEvent(audioSessionSourceWebChannel(pluginID), true))
	}
	mw.syncMPRIS()
	if mw.App != nil {
		mw.App.SyncSNIPlayback()
	}
	mw.UpdateSidebarStatus()
}

// arbitrateNowPlaying computes OS MPRIS2 ownership via Rust core audio_session.arbitrate_now_playing.
func (mw *MainWindow) arbitrateNowPlaying() (coreabi.NowPlayingArbitrateResponse, bool) {
	if mw == nil {
		return coreabi.NowPlayingArbitrateResponse{}, false
	}
	k := mw.audioSessionKernel()
	if k == nil {
		return coreabi.NowPlayingArbitrateResponse{}, false
	}
	cinemaHasItem := mw.Cinema != nil && mw.Cinema.activeURI != ""
	cinemaIsPlaying := mw.Cinema != nil && mw.Cinema.isPlaying
	webPlayingID := ""
	if mw.WebChannel != nil {
		webPlayingID = mw.WebChannel.audiblePlayingChannelID()
	}
	wallPlaying := mw.VideoWall != nil && mw.VideoWall.IsActivelyPlaying() && mw.VideoWall.activeTileID != ""

	var activeWebPtr *string
	if webPlayingID != "" {
		activeWebPtr = strPtr(webPlayingID)
	}
	resp, err := k.ArbitrateNowPlaying(coreabi.NowPlayingArbitrateRequest{
		WorkspaceMode:            mw.mprisWorkspaceMode(),
		CinemaHasItem:            cinemaHasItem,
		CinemaIsPlaying:          cinemaIsPlaying,
		WebChannelAudiblePlaying: webPlayingID != "",
		ActiveWebChannelID:       activeWebPtr,
		WallAudiblePlaying:       wallPlaying,
	})
	if err != nil {
		return coreabi.NowPlayingArbitrateResponse{}, false
	}
	return resp, true
}

// syncMPRIS arbitrates OS MPRIS2 ownership via Rust core audio_session.arbitrate_now_playing.
func (mw *MainWindow) syncMPRIS() {
	if mw == nil || mw.App == nil || mw.App.MPRIS == nil {
		return
	}
	if resp, ok := mw.arbitrateNowPlaying(); ok {
		mw.applyNowPlayingDecision(resp)
	}
}

func (mw *MainWindow) applyNowPlayingDecision(resp coreabi.NowPlayingArbitrateResponse) {
	if mw == nil || mw.App == nil || mw.App.MPRIS == nil {
		return
	}
	status := mprisStatusString(resp.PlaybackState)
	switch resp.Owner {
	case coreabi.NowPlayingOwnerCinema:
		if mw.Cinema != nil {
			mw.Cinema.emitCinemaMPRIS(status)
		}
	case coreabi.NowPlayingOwnerWebChannel:
		chID := derefString(resp.OwnerChannelID)
		if chID == "" && mw.WebChannel != nil {
			chID = mw.WebChannel.audiblePlayingChannelID()
		}
		if mw.WebChannel != nil {
			mw.WebChannel.emitWebChannelMPRIS(chID, status)
		}
	case coreabi.NowPlayingOwnerWall:
		title := ""
		if mw.VideoWall != nil {
			title = mw.VideoWall.ActiveTileTitle()
		}
		mw.App.MPRIS.UpdateStateWithArt(status, title, "Scena Wall", "", 0, 0, 1.0)
	default:
		mw.App.MPRIS.UpdateStateWithArt("Stopped", "", "", "", 0, 0, 1.0)
		mw.App.MPRIS.SetQueueCapabilities(false, false)
	}
}

// HandleAudioRouteChange executes Rust core audio_session.evaluate_route_change commands
// across Cinema mpv, VideoWall mpv slots, and all pooled CEF WebChannels.
func (mw *MainWindow) HandleAudioRouteChange(ev mpv.EventOutcome, originPlayer *mpv.Player) {
	if mw == nil {
		return
	}
	resp := ev.RouteChange
	webPlaying := mw.WebChannel != nil && mw.WebChannel.hasAudiblePlayingChannel()
	cinemaPlaying := mw.Cinema != nil && mw.Cinema.isPlaying
	wallPlaying := mw.VideoWall != nil && mw.VideoWall.IsActivelyPlaying()
	if ev.RouteRequest != nil {
		if k := mw.audioSessionKernel(); k != nil {
			req := *ev.RouteRequest
			req.IsAnyMediaPlaying = req.IsAnyMediaPlaying || cinemaPlaying || wallPlaying || webPlaying
			req.ActiveWebChannelPlaying = webPlaying
			if enriched, err := k.EvaluateAudioRouteChange(req); err == nil {
				resp = &enriched
			}
		}
	}
	if resp == nil {
		return
	}

	didAutoPause := false
	for _, cmd := range resp.Commands {
		switch cmd.Type {
		case coreabi.AudioRouteCmdAutoPauseAll:
			didAutoPause = true
			if mw.Cinema != nil {
				if mw.Cinema.player != nil && mw.Cinema.isPlaying {
					mw.Cinema.SetPaused(true)
				} else {
					mw.Cinema.isPlaying = false
					mw.TransitionAudioSession(sourceStoppedEvent("cinema"))
				}
			}
			if mw.VideoWall != nil {
				if mw.VideoWall.IsActivelyPlaying() {
					mw.VideoWall.SetPaused(true)
				} else {
					mw.VideoWall.wallPaused = true
					mw.TransitionAudioSession(sourceStoppedEvent("wall"))
				}
			}
			if mw.WebChannel != nil {
				mw.WebChannel.PauseAllForRouteChange()
			}
		case coreabi.AudioRouteCmdReloadMpvAo:
			if mw.Cinema != nil && mw.Cinema.player != nil && mw.Cinema.player != originPlayer {
				mw.Cinema.player.ReloadAudioOutput()
			}
			if mw.VideoWall != nil {
				mw.VideoWall.ReloadAudioOutputs(originPlayer)
			}
		case coreabi.AudioRouteCmdResyncWebAudio:
			if mw.WebChannel != nil {
				mw.WebChannel.ResyncWebAudio()
			}
		case coreabi.AudioRouteCmdClearStaleDeviceOverride:
			if mw.App != nil && mw.App.Prefs != nil {
				_ = mw.App.Prefs.Update(func(p *models.Preferences) { p.AudioDevice = "auto" })
			}
			if mw.Cinema != nil && mw.Cinema.player != nil {
				mw.Cinema.player.SetAudioDevice("auto")
			}
		}
	}

	if didAutoPause {
		mw.syncMPRIS()
		if mw.App != nil {
			mw.App.SyncSNIPlayback()
		}
		if mw.ToastOverlay != nil {
			mw.ShowToast(state.Tr("audio.deviceRemovedToast", "Audio device disconnected") + " · " + state.Tr("status.paused", "Paused"))
		}
	}
}
