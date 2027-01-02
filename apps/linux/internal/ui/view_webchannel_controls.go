package ui

import (
	"fmt"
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
