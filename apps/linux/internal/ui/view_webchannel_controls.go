package ui

import (
	"fmt"
	"slices"
	"sort"
	"strings"

	"github.com/xiaolai/scena/apps/linux/internal/cefclient"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

// RebindActiveIfMatches restarts the running helper when Secret, Isolated, or ExtraAllowedHosts changes.
// When crossing a profile boundary (e.g. Secret -> Default), navigates to homeURL rather than replaying a private URL.
func (v *WebChannelView) RebindActiveIfMatches(pluginID string) {
	if v.activeChannel == nil || !strings.EqualFold(v.activeChannel.PluginID(), pluginID) {
		return
	}
	if v.client == nil {
		return
	}
	ch := *v.activeChannel
	prevProfile := v.activeProfileID
	isSecret := v.app.IsChannelSecret(ch.PluginID())
	useIsolated := v.app.Prefs.IsChannelIsolated(ch.PluginID())
	nextProfile, _, _ := state.EffectiveProfileUUID(ch, isSecret, useIsolated, v.app.Catalog.DefaultProfileUUID, v.app.Catalog.SecretProfileUUID)
	targetURL := v.currentURL
	if prevProfile != "" && prevProfile != nextProfile {
		targetURL = v.effectiveHomeURL(ch)
	}
	v.ShutdownClient()
	v.OpenChannel(ch, targetURL)
}

func (v *WebChannelView) RestartActiveChannel() {
	if v.activeChannel == nil {
		return
	}
	ch := *v.activeChannel
	url := v.currentURL
	v.ShutdownClient()
	v.OpenChannel(ch, url)
}

func (v *WebChannelView) ConfirmClearChannelSession() {
	if v.activeChannel == nil {
		return
	}
	ch := *v.activeChannel
	selRegion := v.app.Prefs.GetSelectedRegion(ch.PluginID(), ch.Descriptor.DefaultRegionID)
	owned := state.OwnedNonSharedHosts(ch, selRegion)
	if len(owned) == 0 {
		v.mw.ShowToast(state.Tr("webChannel.noDomainsToClear", "No channel-specific domains available to clear safely."))
		return
	}
	v.mw.ConfirmDestructive(
		state.Tr("settings.clearChannelSession", "Clear Channel Session")+" ("+ch.Name()+")",
		strings.Join(owned, ", "),
		state.Tr("webChannel.signOutShort", "Sign Out"),
		func() {
			if v.client == nil {
				v.mw.ShowToast(fmt.Sprintf(state.Tr("webChannel.cannotClearNotOpenFormat", "Cannot clear session: %s is not currently open."), ch.Name()))
				return
			}
			if err := v.client.Send(cefclient.Command{Type: "clear_host_data", Hosts: owned}); err != nil {
				v.mw.ShowToast(state.Tr("webChannel.clearSessionFailedPrefix", "Failed to clear session: ") + err.Error())
				return
			}
			_ = v.client.Send(cefclient.Command{Type: "reload"})
			v.mw.ShowToast(fmt.Sprintf(state.Tr("webChannel.clearingSessionFormat", "Clearing session for %s (awaiting confirmation)…"), ch.Name()))
		},
	)
}

func (v *WebChannelView) ShowFindBar() {
	if v.findRev == nil || v.findEntry == nil {
		return
	}
	v.findRev.SetRevealChild(true)
	v.findEntry.GrabFocus()
}

func (v *WebChannelView) HideFindBar() {
	if v.findRev != nil {
		v.findRev.SetRevealChild(false)
	}
	if v.client != nil {
		_ = v.client.Send(cefclient.Command{Type: "stop_finding"})
	}
}

func (v *WebChannelView) runFindInPage(query string, forward, findNext bool) {
	if v.client == nil {
		return
	}
	matchCase := v.findMatchCase != nil && v.findMatchCase.GetActive()
	_ = v.client.Send(cefclient.Command{
		Type:      "find_in_page",
		Query:     query,
		Forward:   cefclient.BoolPtr(forward),
		MatchCase: matchCase,
		FindNext:  findNext,
	})
}

func (v *WebChannelView) AdjustZoom(delta float64) {
	v.zoomLevel += delta
	if v.zoomLevel < -4.0 {
		v.zoomLevel = -4.0
	}
	if v.zoomLevel > 6.0 {
		v.zoomLevel = 6.0
	}
	if v.client != nil {
		z := v.zoomLevel
		_ = v.client.Send(cefclient.Command{Type: "set_zoom", ZoomLevel: &z})
	}
	pct := 100 + int(v.zoomLevel*15)
	v.mw.ShowToast(fmt.Sprintf(state.Tr("webChannel.zoomFormat", "Zoom %d%%"), pct))
}

func (v *WebChannelView) ResetZoom() {
	v.zoomLevel = 0
	if v.client != nil {
		z := 0.0
		_ = v.client.Send(cefclient.Command{Type: "set_zoom", ZoomLevel: &z})
	}
	v.mw.ShowToast(fmt.Sprintf(state.Tr("webChannel.zoomFormat", "Zoom %d%%"), 100))
}

func (v *WebChannelView) resumeAudioContextForSession(channelID string) {
	if v == nil || channelID == "" {
		return
	}
	_ = v.sendCommand(cefclient.Command{Type: "resume_audio_context", ChannelID: channelID})
}

func (v *WebChannelView) ensureNonZeroVolumeForSession(channelID string, fallbackVolume float64) {
	if v == nil || channelID == "" {
		return
	}
	fv := fallbackVolume
	_ = v.sendCommand(cefclient.Command{Type: "ensure_nonzero_volume", ChannelID: channelID, FallbackVolume: &fv})
}

func (v *WebChannelView) resyncVolumeForSession(channelID string) {
	if v == nil || channelID == "" {
		return
	}
	_ = v.sendCommand(cefclient.Command{Type: "resync_volume", ChannelID: channelID})
}

// SetChannelPaused routes pause/resume/mute commands to a specific pooled WebChannel (including background owners).
func (v *WebChannelView) SetChannelPaused(channelID string, paused, muted bool) {
	if v == nil {
		return
	}
	if channelID == "" {
		channelID = v.activeChannelID
	}
	if channelID == "" {
		return
	}
	if channelID == v.activeChannelID {
		v.backgroundPaused = paused
	}
	v.setChannelHostMuted(channelID, muted)
	_ = v.sendCommand(cefclient.Command{Type: "mute", ChannelID: channelID, Muted: cefclient.BoolPtr(muted)})
	if paused {
		v.setChannelPlaying(channelID, false)
		_ = v.sendCommand(cefclient.Command{Type: "pause_media", ChannelID: channelID})
		if v.mw != nil {
			v.mw.TransitionAudioSession(sourceStoppedEvent(audioSessionSourceWebChannel(channelID)))
		}
	} else {
		_ = v.sendCommand(cefclient.Command{Type: "resume_media", ChannelID: channelID})
	}
	v.syncMPRIS()
	if v.app != nil {
		v.app.SyncSNIPlayback()
	}
}

// ToggleChannelPlayPause toggles playback on the specified pooled WebChannel (falling back to activeChannelID).
func (v *WebChannelView) ToggleChannelPlayPause(channelID string) {
	if v == nil || (v.client == nil && v.sendCmdFn == nil) {
		return
	}
	if channelID == "" {
		channelID = v.activeChannelID
	}
	if channelID == "" {
		return
	}
	nowPaused := v.channelPlaying[channelID]
	if channelID == v.activeChannelID {
		v.backgroundPaused = !v.backgroundPaused
		nowPaused = v.backgroundPaused
	}
	if !nowPaused {
		hiddenMuted := v.mw != nil && v.mw.hiddenMutedWeb && v.activeChannelID == channelID
		if !v.isUserChannelMuted(channelID) && !hiddenMuted {
			v.muteChannelForSession(channelID, false)
		}
	}
	_ = v.sendCommand(cefclient.Command{Type: "toggle_play_pause", ChannelID: channelID})
	if nowPaused {
		v.setChannelPlaying(channelID, false)
		if v.mw != nil {
			v.mw.TransitionAudioSession(sourceStoppedEvent(audioSessionSourceWebChannel(channelID)))
		}
		v.syncMPRIS()
		if v.app != nil {
			v.app.SyncSNIPlayback()
		}
	}
}

func (v *WebChannelView) handlePoolChannelRemoved(channelID string) {
	if v == nil || channelID == "" {
		return
	}
	wasPlaying := v.channelPlaying[channelID]
	v.removePoolSession(channelID)
	v.setChannelPlaying(channelID, false)
	delete(v.channelHostMuted, channelID)
	delete(v.lastHistoryURL, channelID)
	if v.mw != nil && v.mw.lastTrayMutedWebChannelID == channelID {
		v.mw.lastTrayMutedWebChannelID = ""
	}
	if v.activeChannelID == channelID {
		v.backgroundPaused = true
	}
	if v.mw != nil && wasPlaying {
		v.mw.TransitionAudioSession(sourceStoppedEvent(audioSessionSourceWebChannel(channelID)))
	}
	if wasPlaying {
		v.syncMPRIS()
		if v.app != nil {
			v.app.SyncSNIPlayback()
		}
	}
}

func (v *WebChannelView) isUserChannelMuted(channelID string) bool {
	if v == nil || channelID == "" {
		return false
	}
	if v.app != nil && v.app.Prefs != nil {
		return slices.Contains(v.app.Prefs.Snapshot().MutedChannelIDs, channelID)
	}
	return false
}

func (v *WebChannelView) setChannelHostMuted(channelID string, muted bool) {
	if v == nil || channelID == "" {
		return
	}
	if v.channelHostMuted == nil {
		v.channelHostMuted = map[string]bool{}
	}
	if muted {
		v.channelHostMuted[channelID] = true
	} else {
		delete(v.channelHostMuted, channelID)
	}
	if v.activeChannelID == channelID {
		v.backgroundMuted = muted
	}
}

func (v *WebChannelView) mutedPlayingChannelID() string {
	if v == nil || len(v.channelPlaying) == 0 {
		return ""
	}
	ids := make([]string, 0, len(v.channelPlaying))
	for id := range v.channelPlaying {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	for _, id := range ids {
		if v.isChannelMuted(id) {
			return id
		}
	}
	return ""
}
