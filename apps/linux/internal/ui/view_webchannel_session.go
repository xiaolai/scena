package ui

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/cefclient"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func (v *WebChannelView) OpenChannel(ch models.ChannelInfo, overrideURL string) {
	v.ensurePumpTimer()
	prevChannel := v.activeChannel
	prevChannelID := v.activeChannelID
	prevMuted := v.backgroundMuted
	prevPaused := v.backgroundPaused
	allowBgVideo := v.app != nil && v.app.Prefs != nil && v.app.Prefs.Snapshot().AllowBackgroundVideoAudio
	prevAllowBg := ShouldAllowBackgroundPlayback(prevChannel, allowBgVideo)
	if v.mw != nil && prevChannelID != "" && (prevChannelID != ch.PluginID() || overrideURL != "") {
		v.mw.exitWebChannelFullscreen(v.client != nil)
	}
	if prevChannelID != "" && prevChannelID != ch.PluginID() {
		v.savePoolSnapshot(prevChannelID)
		prevPinned := v.app.ChannelsState != nil && slices.Contains(v.app.ChannelsState.Snapshot().PinnedIDs, prevChannelID)
		prevAudioAlive := prevAllowBg && !prevMuted && !prevPaused
		v.touchPoolSession(prevChannelID, prevAudioAlive, prevPinned)
	}
	isPinned := v.app.ChannelsState != nil && slices.Contains(v.app.ChannelsState.Snapshot().PinnedIDs, ch.PluginID())
	evicted := v.touchPoolSession(ch.PluginID(), v.channelPlaying[ch.PluginID()] && !v.isChannelMuted(ch.PluginID()), isPinned)
	// Reset stale blocked/cross-plugin state on every channel navigation.
	v.pendingBlockHst = ""
	v.pendingBlockURL = ""
	v.lastCrossURL = ""
	v.activeChannel = &ch
	v.updateRegionPicker(ch)
	targetURL := v.effectiveHomeURL(ch)
	if overrideURL != "" {
		targetURL = overrideURL
	} else if v.app.Opts.ChannelURL != "" {
		targetURL = v.app.Opts.ChannelURL
	} else if restored := v.restorePoolSnapshot(ch.PluginID()); restored != "" {
		targetURL = restored
	}
	v.currentURL = targetURL
	v.addressLbl.SetText(targetURL)

	if v.app.Kernel != nil && targetURL != "" {
		selRegion := v.app.Prefs.GetSelectedRegion(ch.PluginID(), ch.Descriptor.DefaultRegionID)
		if nav, nErr := v.app.Kernel.DecideNavigation(targetURL, ch.Descriptor, selRegion, v.app.GetExtraAllowedHosts(ch.PluginID())); nErr == nil && !nav.IsAllowed() {
			if nav.WantsExternal() {
				v.pendingBlockURL = targetURL
				if parsed, pErr := url.Parse(targetURL); pErr == nil {
					v.pendingBlockHst = parsed.Hostname()
				}
				v.blockedBanner.SetTitle(fmt.Sprintf(state.Tr("webChannel.blockedHostFormat", "Blocked host '%s' outside channel allowlist."), v.pendingBlockHst))
				v.blockedBanner.SetButtonLabel(state.Tr("a11y.allowBlockedHost", "Allow Host"))
			} else {
				reason := nav.Reason
				if reason == "" {
					reason = state.Tr("webChannel.blockedNavigation", "Blocked navigation URL.")
				}
				v.pendingBlockURL = ""
				v.pendingBlockHst = ""
				v.blockedBanner.SetButtonLabel("")
				v.blockedBanner.SetTitle(reason)
			}
			v.blockedBanner.SetRevealed(true)
			return
		}
	}

	// Unified Shared Profile (§6): normal channels share Default, secret channels share Secret,
	// opt-in per-channel isolated toggle uses ch.DataStoreUUID.
	isSecret := v.app.IsChannelSecret(ch.PluginID())
	v.backgroundMuted = slices.Contains(v.app.Prefs.Snapshot().MutedChannelIDs, ch.PluginID())
	useIsolated := v.app.Prefs.IsChannelIsolated(ch.PluginID())
	profileUUID, mode, badgeLabel := state.EffectiveProfileUUID(
		ch, isSecret, useIsolated,
		v.app.Catalog.DefaultProfileUUID,
		v.app.Catalog.SecretProfileUUID,
	)
	if ch.DrmProtected {
		v.isoBadge.SetText("DRM · " + badgeLabel)
		v.isoBadge.RemoveCssClass("scena-chip-badge")
		v.isoBadge.AddCssClass("scena-drm-badge")
	} else if mode == "isolated" || mode == "secret" {
		v.isoBadge.SetText(badgeLabel)
		v.isoBadge.RemoveCssClass("scena-chip-badge")
		v.isoBadge.AddCssClass("scena-drm-badge")
	} else {
		v.isoBadge.SetText(badgeLabel)
		v.isoBadge.RemoveCssClass("scena-drm-badge")
		v.isoBadge.AddCssClass("scena-chip-badge")
	}

	v.blockedBanner.SetRevealed(false)
	v.crashBanner.SetRevealed(false)
	v.restartBtn.SetVisible(false)
	v.popupCloseBtn.SetVisible(false)
	v.RefreshWidevineBanner()

	wv := v.app.WidevineStatus()
	darkMode := v.app.Prefs.PreferDarkThemeOnWebsites() && v.app.IsDarkMode()
	// Reuse running helper via switch_channel when profileUUID and Widevine setting match;
	// only restart subprocess when profile isolation or Widevine CDM path changes.
	reuseMode, err := v.ensureClientForChannel(ch.PluginID(), profileUUID, wv.Path, darkMode)
	if err != nil {
		v.fallbackStatus.SetTitle(state.Tr("webChannel.cefUnavailable", "CEF Helper Unavailable"))
		v.fallbackStatus.SetDescription(err.Error())
		v.restartBtn.SetVisible(true)
		v.contentStack.SetVisibleChildName("fallback")
		return
	}
	if reuseMode == "switch" {
		v.closeEvictedPoolChannels(evicted)
		if prevChannelID != "" && prevChannelID != ch.PluginID() {
			if v.mw != nil {
				v.mw.ensureAudioSessionState()
				if derefString(v.mw.audioSession.ActiveSource) == audioSessionSourceWebChannel(prevChannelID) {
					prevAudio := v.mw.recordChannelAudioClassification(prevChannel)
					v.mw.TransitionAudioSession(channelDeactivatedEvent(prevChannelID, prevAudio))
				}
			} else if !prevAllowBg {
				v.pauseChannelForSession(prevChannelID)
				v.muteChannelForSession(prevChannelID, true)
			}
		}
	}

	var cmd cefclient.Command
	explicitNav := overrideURL != "" || v.app.Opts.ChannelURL != ""
	if reuseMode == "navigate" {
		cmd = cefclient.Command{Type: "navigate", URL: targetURL}
	} else {
		vw, vh := v.currentViewportSize()
		sf := v.currentScaleFactor()
		v.lastSentW, v.lastSentH, v.lastSentScale = vw, vh, sf
		cachePath := filepath.Join(v.app.Prefs.WebChannelsRoot(), profileUUID)
		var titleSel, subSel, coverSel []string
		var coverTplJSON string
		if ch.Descriptor.RecentlyEnjoyed != nil {
			if ch.Descriptor.RecentlyEnjoyed.DomSelectors != nil {
				titleSel = ch.Descriptor.RecentlyEnjoyed.DomSelectors.Title
				subSel = ch.Descriptor.RecentlyEnjoyed.DomSelectors.Subtitle
				coverSel = ch.Descriptor.RecentlyEnjoyed.DomSelectors.CoverImage
			}
			if len(ch.Descriptor.RecentlyEnjoyed.CoverURLTemplates) > 0 {
				if b, err := json.Marshal(ch.Descriptor.RecentlyEnjoyed.CoverURLTemplates); err == nil {
					coverTplJSON = string(b)
				}
			}
		}
		selRegion := v.app.Prefs.GetSelectedRegion(ch.PluginID(), ch.Descriptor.DefaultRegionID)
		darkScheme, darkStorageJS := buildDarkThemeHints(ch.Descriptor.DarkTheme, state.OwnedNonSharedHosts(ch, selRegion))
		userScript, customCSS := loadChannelUserAssets(ch)
		ua := ch.Descriptor.UserAgent
		if customUA := v.app.Prefs.GetCustomUserAgent(ch.PluginID()); customUA != "" {
			ua = customUA
		}
		cmdType := "open"
		if reuseMode == "switch" {
			cmdType = "switch_channel"
			v.lastIdentityKey = ""
			v.mw.UpdateHeaderRatings(nil)
		}
		cmd = cefclient.Command{
			Type:               cmdType,
			ChannelID:          ch.PluginID(),
			StoreUUID:          profileUUID,
			CachePath:          cachePath,
			WidevinePath:       wv.Path,
			URL:                targetURL,
			AllowedHosts:       v.effectiveAllowedHosts(ch),
			AuthHosts:          ch.Descriptor.AuthHosts,
			ExtraAllowedHosts:  v.app.GetExtraAllowedHosts(ch.PluginID()),
			DarkMode:           cefclient.BoolPtr(darkMode),
			Width:              vw,
			Height:             vh,
			ScaleFactor:        sf,
			TitleSelectors:     titleSel,
			SubSelectors:       subSel,
			CoverSelectors:     coverSel,
			UserAgent:          ua,
			DarkThemeScheme:    darkScheme,
			DarkThemeStorageJS: darkStorageJS,
			CoverTemplatesJSON: coverTplJSON,
			UserScript:         userScript,
			CustomCSS:          customCSS,
			Navigate:           explicitNav,
		}
	}
	if err := v.client.Send(cmd); err != nil {
		v.mw.ShowToast(state.Tr("webChannel.cefCommandFailed", "CEF command failed: ") + err.Error())
		v.restartBtn.SetVisible(true)
		v.contentStack.SetVisibleChildName("fallback")
		return
	}
	// Do NOT report MPRIS "Playing" until an actual media playback event arrives from CEF.
	v.syncOpenChannelAudioState(&ch, reuseMode, explicitNav)
	v.contentStack.SetVisibleChildName("osr")
	v.syncMPRIS()
	v.app.SyncSNIPlayback()
}

func (v *WebChannelView) syncOpenChannelAudioState(ch *models.ChannelInfo, reuseMode string, explicitNav bool) {
	if v == nil || ch == nil {
		return
	}
	if reuseMode == "open" {
		v.clearAllChannelPlaying()
	} else if explicitNav {
		v.setChannelPlaying(ch.PluginID(), false)
	}
	v.backgroundPaused = false
	if v.mw != nil {
		nextAudio := v.mw.recordChannelAudioClassification(ch)
		v.mw.ensureAudioSessionState()
		if derefString(v.mw.audioSession.ActiveSource) != audioSessionSourceWebChannel(ch.PluginID()) {
			v.mw.TransitionAudioSession(channelActivatedEvent(ch.PluginID(), nextAudio))
		}
	}
	_ = v.sendCommand(cefclient.Command{Type: "mute", ChannelID: ch.PluginID(), Muted: cefclient.BoolPtr(v.backgroundMuted)})
}

// cefReuseAction decides whether an existing CEF helper can navigate directly, switch channels
// warmly in place, or must be restarted due to a profile mode or Widevine setting change.
func cefReuseAction(hasClient bool, curChannelID, curProfileID, curWidevineDir, nextChannelID, nextProfileID, nextWidevineDir string) string {
	if !hasClient || curProfileID == "" || curProfileID != nextProfileID || curWidevineDir != nextWidevineDir {
		return "restart"
	}
	if curChannelID == nextChannelID {
		return "navigate"
	}
	return "switch"
}

func (v *WebChannelView) ensureClientForChannel(channelID, profileUUID, widevineDir string, darkMode bool) (string, error) {
	curWV := ""
	if v.client != nil {
		curWV = v.client.WidevineDir()
	}
	action := cefReuseAction(v.client != nil, v.activeChannelID, v.activeProfileID, curWV, channelID, profileUUID, widevineDir)
	if action == "navigate" {
		return "navigate", nil
	}
	if action == "switch" {
		v.activeChannelID = channelID
		return "switch", nil
	}
	if v.client != nil {
		if v.mw != nil {
			v.mw.exitWebChannelFullscreen(false)
		}
		v.client.Close()
		v.client = nil
		v.evMu.Lock()
		v.pendingFrame = nil
		v.pendingEvs = nil
		v.evMu.Unlock()
	}
	c, err := cefclient.Start("", widevineDir, profileUUID, darkMode, func(cli *cefclient.Client, ev cefclient.Event) {
		v.enqueueEvent(cli, ev)
	})
	if err != nil {
		return "", err
	}
	v.client = c
	v.activeChannelID = channelID
	v.activeProfileID = profileUUID
	return "open", nil
}

// Runs on IPC reader goroutine: zero GTK/GLib callback allocation.
func (v *WebChannelView) enqueueEvent(c *cefclient.Client, ev cefclient.Event) {
	if ev.Type == "frame" {
		if c == nil {
			return
		}
		bgra, err := c.ReadFrameBGRA(ev.ShmPath, ev.Width, ev.Height, ev.Stride, ev.BufferIndex)
		if err != nil || len(bgra) == 0 {
			return
		}
		v.evMu.Lock()
		v.pendingFrame = &pendingCEFFrame{bgra: bgra, width: ev.Width, height: ev.Height, stride: ev.Stride}
		v.evMu.Unlock()
		return
	}
	v.evMu.Lock()
	v.pendingEvs = append(v.pendingEvs, ev)
	v.evMu.Unlock()
}

func (v *WebChannelView) drainPendingOnUI() {
	// Dynamic "resize" IPC when widget allocation or HiDPI scale changes (replaces hardcoded 980x620, P1-9).
	if v.client != nil && time.Since(v.lastResizeCheck) > 120*time.Millisecond {
		v.lastResizeCheck = time.Now()
		w := int(v.picture.GetWidth())
		h := int(v.picture.GetHeight())
		sf := v.currentScaleFactor()
		if w >= 320 && h >= 240 && (math.Abs(float64(w-v.lastSentW)) >= 2 || math.Abs(float64(h-v.lastSentH)) >= 2 || sf != v.lastSentScale) {
			v.lastSentW, v.lastSentH, v.lastSentScale = w, h, sf
			_ = v.client.Send(cefclient.Command{Type: "resize", Width: w, Height: h, ScaleFactor: sf})
		}
	}

	v.evMu.Lock()
	frame := v.pendingFrame
	v.pendingFrame = nil
	evs := v.pendingEvs
	v.pendingEvs = nil
	v.evMu.Unlock()

	if frame != nil {
		v.frameW = frame.width
		v.frameH = frame.height
		bytes := glib.NewBytes(frame.bgra, uint(len(frame.bgra)))
		tex := gdk.NewMemoryTexture(int32(frame.width), int32(frame.height), gdk.MemoryB8g8r8a8PremultipliedValue, bytes, uint(frame.stride))
		v.picture.SetPaintable(tex)
		tex.Unref()
		bytes.Unref()
		v.contentStack.SetVisibleChildName("osr")
	}

	for _, ev := range evs {
		switch ev.Type {
		case "ready":
			if v.client != nil {
				_ = v.client.Send(cefclient.Command{Type: "mute", Muted: cefclient.BoolPtr(v.backgroundMuted)})
			}
		case "nav":
			if ev.ChannelID != "" && ev.ChannelID != v.activeChannelID {
				continue
			}
			if ev.URL != "" {
				v.currentURL = ev.URL
				v.addressLbl.SetText(ev.URL)
			}
			v.backBtn.SetSensitive(ev.CanGoBack)
			v.fwdBtn.SetSensitive(ev.CanGoForward)
		case "channel_switched":
			if ev.ChannelID == "" || ev.ChannelID == v.activeChannelID {
				v.contentStack.SetVisibleChildName("osr")
			}
		case "channel_evicted", "channel_closed":
			if ev.ChannelID != "" {
				v.handlePoolChannelRemoved(ev.ChannelID)
			}
		case "popup_open":
			v.popupCloseBtn.SetVisible(true)
			v.mw.ShowToast(state.Tr("webChannel.popupOpened", "Sign-in popup opened"))
		case "popup_closed":
			v.popupCloseBtn.SetVisible(false)
		case "fullscreen":
			if v.mw != nil {
				v.mw.handleWebChannelFullscreenEvent(ev.Fullscreen, ev.ChannelID, v.activeChannelID)
			}
		case "load_progress":
			if v.loadProgress != nil {
				if ev.Progress <= 0 || ev.Progress >= 0.99 {
					v.loadProgress.SetVisible(false)
					v.loadProgress.SetFraction(0)
				} else {
					v.loadProgress.SetFraction(ev.Progress)
					v.loadProgress.SetVisible(true)
				}
			}
		case "media_identity":
			if ev.ChannelID != "" && ev.ChannelID != v.activeChannelID {
				continue
			}
			v.handleMediaIdentityEvent(ev)
		case "blocked":
			// Cross-plugin routing (respecting Master toggle AND Secret visibility!).
			if v.activeChannel != nil && ev.URL != "" && ev.URL != v.lastCrossURL {
				if target := v.app.Catalog.FindChannelForURL(ev.URL, v.activeChannel.PluginID(), v.app.IsChannelVisible); target != nil {
					v.lastCrossURL = ev.URL
					v.mw.OpenChannelAtURL(target.Slug, ev.URL)
					v.mw.ShowToast(state.Tr("webChannel.openedInPrefix", "Opened in ") + target.Name())
					return
				}
			}
			v.pendingBlockURL = ev.URL
			v.pendingBlockHst = ev.BlockedHost
			v.blockedBanner.SetTitle(fmt.Sprintf(state.Tr("webChannel.blockedHostFormat", "Blocked host '%s' outside channel allowlist."), ev.BlockedHost))
			v.blockedBanner.SetButtonLabel(state.Tr("a11y.allowBlockedHost", "Allow Host"))
			v.blockedBanner.SetRevealed(true)
		case "error":
			// Hide Allow Host action and clear pending blocked state on load errors.
			v.pendingBlockURL = ""
			v.pendingBlockHst = ""
			v.blockedBanner.SetButtonLabel("")
			v.blockedBanner.SetTitle(fmt.Sprintf(state.Tr("webChannel.loadFailedFormat", "Channel load failed (%s). Use Open in Browser if network-restricted."), ev.ErrorText))
			v.blockedBanner.SetRevealed(true)
		case "media":
			v.recordMediaEvent(ev)
		case "session_cleared":
			name := "channel"
			if v.activeChannel != nil {
				name = v.activeChannel.Name()
			}
			if ev.Reason == "cookies_and_storage" {
				v.mw.ShowToast(state.Tr("webChannel.sessionClearedAllPrefix", "Session cleared (cookies & storage) for ") + name)
			} else {
				v.mw.ShowToast(fmt.Sprintf(state.Tr("webChannel.cookiesClearedFormat", "Cookies cleared for %s (other origin storage preserved)"), name))
			}
		case "disconnected":
			// Clear crash/disconnect recovery UI instead of frozen black frame (P1-8).
			if v.mw != nil {
				v.mw.exitWebChannelFullscreen(false)
			}
			v.client = nil
			v.activeChannelID = ""
			v.backgroundPaused = true
			stopped := v.clearAllChannelPlaying()
			if v.mw != nil {
				for _, id := range stopped {
					v.mw.TransitionAudioSession(sourceStoppedEvent(audioSessionSourceWebChannel(id)))
				}
			}
			v.backBtn.SetSensitive(false)
			v.fwdBtn.SetSensitive(false)
			v.popupCloseBtn.SetVisible(false)
			v.syncMPRIS()
			v.app.SyncSNIPlayback()
			detail := ev.ErrorText
			if detail == "" {
				detail = state.Tr("webChannel.ipcConnectionClosed", "IPC connection closed")
			}
			v.crashBanner.SetTitle(state.Tr("webChannel.cefProcessStopped", "WebChannel Process Stopped") + " (" + detail + ")")
			v.crashBanner.SetRevealed(true)
			v.fallbackStatus.SetTitle(state.Tr("webChannel.cefProcessStopped", "WebChannel Process Stopped"))
			v.fallbackStatus.SetDescription(detail)
			v.restartBtn.SetVisible(true)
			v.contentStack.SetVisibleChildName("fallback")
		}
	}
}

func (v *WebChannelView) handleMediaIdentityEvent(ev cefclient.Event) {
	if v.activeChannel == nil || v.app.Ratings == nil {
		return
	}
	// Secret channels must never trigger external TMDb/Douban lookups or shared ratings caching.
	if v.app.IsChannelSecret(v.activeChannel.PluginID()) {
		v.lastIdentityKey = ""
		v.mw.UpdateHeaderRatings(nil)
		return
	}
	id := state.ParseMediaIdentityJSON(ev.PayloadJSON, *v.activeChannel, ev.URL)
	if id == nil {
		v.lastIdentityKey = ""
		v.mw.UpdateHeaderRatings(nil)
		return
	}
	key := id.CanonicalURL + "|" + id.Title + "|" + id.IMDbID
	if key == v.lastIdentityKey {
		return
	}
	v.lastIdentityKey = key
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		// Do not read live Catalog or SecretRevealed off the GTK thread; resolve routes on dispatchUI.
		res := v.app.Ratings.LookupTitle(ctx, id.Title, id.OriginalTitle, id.Kind, id.Year, id.IMDbID, "", id.WatchProviders, nil, nil)
		v.app.dispatchUI(func() {
			if v.lastIdentityKey == key && v.mw != nil {
				if v.activeChannel != nil && v.app.IsChannelSecret(v.activeChannel.PluginID()) {
					v.mw.UpdateHeaderRatings(nil)
					return
				}
				res.Providers = state.ResolveProviderRoutes(res.Providers, v.app.Catalog, v.app.IsChannelVisible)
				v.mw.UpdateHeaderRatings(&res)
			}
		})
	}()
}

func (v *WebChannelView) recordMediaEvent(ev cefclient.Event) {
	ch := v.activeChannel
	if ev.ChannelID != "" && (ch == nil || ch.PluginID() != ev.ChannelID) {
		if v.app == nil || v.app.Catalog == nil {
			return
		}
		found := v.app.Catalog.FindByPluginID(ev.ChannelID)
		if found == nil {
			return
		}
		ch = found
	}
	if ch == nil {
		return
	}
	// Decouple audio-session/MPRIS playback tracking from watch-history URL recognition
	// so home/SPA pages (e.g. https://open.spotify.com/) always register and clear playback state.
	wasPlaying := v.channelPlaying[ch.PluginID()]
	if ev.Playing != nil {
		defer v.applyMediaPlaybackState(ch, *ev.Playing)
	}
	if ev.URL == "" {
		return
	}
	if ev.Subframe || (strings.TrimSpace(ev.Title) == "" && strings.TrimSpace(ev.Subtitle) == "" && strings.TrimSpace(ev.OGImageURL) == "") {
		return
	}
	if v.app != nil && v.app.IsChannelSecret(ch.PluginID()) {
		return
	}
	if v.app == nil || v.app.Kernel == nil {
		return
	}
	item, err := v.app.Kernel.ParseWatchURL(ev.URL, ev.Title, ev.OGImageURL, ch.Descriptor, ev.Subtitle, ev.ArtworkStrat)
	if err != nil || item == nil {
		return
	}
	artURL := item.ArtworkURL
	selRegion := ch.Descriptor.DefaultRegionID
	if v.app.Prefs != nil {
		selRegion = v.app.Prefs.GetSelectedRegion(ch.PluginID(), ch.Descriptor.DefaultRegionID)
	}
	policy := "none"
	if ch.Descriptor.RecentlyEnjoyed != nil && ch.Descriptor.RecentlyEnjoyed.RefererPolicy != "" {
		policy = ch.Descriptor.RecentlyEnjoyed.RefererPolicy
	}
	if cov, cErr := v.app.Kernel.ResolveCover(&ch.Descriptor, item.CanonicalURL, policy, selRegion); cErr == nil {
		if (artURL == nil || *artURL == "") && cov.TemplateCoverURL != nil && *cov.TemplateCoverURL != "" {
			artURL = cov.TemplateCoverURL
		}
		if artURL != nil && *artURL != "" && cov.RefererURL != nil && *cov.RefererURL != "" && v.mw != nil && v.mw.RecentlyEnjoyed != nil {
			v.mw.RecentlyEnjoyed.covers.resolveLocalWithReferer(*artURL, *cov.RefererURL, nil)
		}
	}
	sub := ch.Name()
	if item.Subtitle != nil && *item.Subtitle != "" {
		sub = *item.Subtitle
		if !strings.Contains(sub, ch.Name()) {
			sub = sub + " · " + ch.Name()
		}
	}
	var aspPtr *string
	if ch.CoverAspect != "" {
		as := ch.CoverAspect
		aspPtr = &as
	}
	chID := ch.PluginID()
	if v.lastHistoryURL == nil {
		v.lastHistoryURL = map[string]string{}
	}
	urlChanged := v.lastHistoryURL[chID] != item.CanonicalURL
	startedPlaying := ev.Playing != nil && *ev.Playing && !wasPlaying
	hasTitle := strings.TrimSpace(ev.Title) != ""
	if v.app.History != nil && hasTitle && (startedPlaying || urlChanged) {
		entryID := v.app.History.CanonicalID("channel", "", "", item.PluginID, item.ContentID)
		_ = v.app.History.Record(coreabi.WatchHistoryEntry{
			ID:               entryID,
			SourcePluginID:   item.PluginID,
			SourceKind:       "webChannel",
			Title:            item.Title,
			Subtitle:         &sub,
			ResumeTarget:     item.CanonicalURL,
			ArtworkPathOrURL: artURL,
			CoverAspect:      aspPtr,
			CoverProvenance:  item.ArtworkStrategy,
		})
		v.lastHistoryURL[chID] = item.CanonicalURL
	}
	art := ""
	if artURL != nil {
		art = *artURL
	}
	if v.lastWebMeta == nil {
		v.lastWebMeta = map[string]webMediaMeta{}
	}
	if hasTitle || v.lastWebMeta[chID].title == "" {
		v.lastWebMeta[chID] = webMediaMeta{title: item.Title, subtitle: sub, artURL: art}
	}
}

func (v *WebChannelView) applyMediaPlaybackState(ch *models.ChannelInfo, playing bool) {
	if v == nil || ch == nil {
		return
	}
	chID := ch.PluginID()
	src := audioSessionSourceWebChannel(chID)
	if playing {
		v.setChannelPlaying(chID, true)
		if v.activeChannelID == chID {
			v.backgroundPaused = false
		}
		if v.mw != nil {
			v.mw.recordChannelAudioClassification(ch)
			v.mw.TransitionAudioSession(sourceStartedPlayingEvent(src, !v.isChannelMuted(chID)))
		}
	} else {
		v.setChannelPlaying(chID, false)
		if v.mw != nil {
			if v.mw.lastTrayMutedWebChannelID == chID {
				v.mw.lastTrayMutedWebChannelID = ""
			}
			v.mw.TransitionAudioSession(sourceStoppedEvent(src))
		}
	}
	v.syncMPRIS()
	if v.app != nil {
		v.app.SyncSNIPlayback()
	}
}

func (v *WebChannelView) syncMPRIS() {
	if v == nil {
		return
	}
	if v.mw != nil {
		v.mw.syncMPRIS()
		return
	}
	if v.app == nil || v.app.MPRIS == nil {
		return
	}
	k := v.app.Kernel
	if k == nil {
		k = coreabi.Shared()
	}
	if k == nil {
		return
	}
	playingID := v.audiblePlayingChannelID()
	var activePtr *string
	if playingID != "" {
		activePtr = strPtr(playingID)
	}
	resp, err := k.ArbitrateNowPlaying(coreabi.NowPlayingArbitrateRequest{
		WorkspaceMode:            "webChannel",
		WebChannelAudiblePlaying: playingID != "",
		ActiveWebChannelID:       activePtr,
	})
	if err != nil {
		return
	}
	if resp.Owner == coreabi.NowPlayingOwnerWebChannel {
		v.emitWebChannelMPRIS(derefString(resp.OwnerChannelID), mprisStatusString(resp.PlaybackState))
		return
	}
	v.app.MPRIS.UpdateStateWithArt("Stopped", "", "", "", 0, 0, 1.0)
	v.app.MPRIS.SetQueueCapabilities(false, false)
}

func (v *WebChannelView) emitWebChannelMPRIS(chID, status string) {
	if v == nil || v.app == nil || v.app.MPRIS == nil {
		return
	}
	if status == "Stopped" || chID == "" {
		v.app.MPRIS.UpdateStateWithArt("Stopped", "", "", "", 0, 0, 1.0)
		v.app.MPRIS.SetQueueCapabilities(false, false)
		return
	}
	if v.app.IsChannelSecret(chID) {
		v.app.MPRIS.UpdateStateWithArt(status, state.Tr("nav.sectionSecret", "Private Session"), "Scena WebChannel", "", 0, 0, 1.0)
		v.app.MPRIS.SetQueueCapabilities(false, false)
		return
	}
	meta := v.lastWebMeta[chID]
	title := meta.title
	subtitle := meta.subtitle
	if title == "" {
		if v.activeChannel != nil && v.activeChannel.PluginID() == chID {
			title = v.activeChannel.Name()
		} else if v.app.Catalog != nil {
			if ch := v.app.Catalog.FindByPluginID(chID); ch != nil {
				title = ch.Name()
			}
		}
	}
	if subtitle == "" {
		subtitle = "Scena WebChannel"
	}
	v.app.MPRIS.UpdateStateWithArt(status, title, subtitle, meta.artURL, 0, 0, 1.0)
	v.app.MPRIS.SetQueueCapabilities(false, false)
}

func (v *WebChannelView) OpenInSystemBrowser() {
	target := v.currentURL
	if target == "" && v.activeChannel != nil {
		target = v.effectiveHomeURL(*v.activeChannel)
	}
	if target == "" {
		return
	}
	launcher := gtk.NewUriLauncher(target)
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		ok, err := launcher.LaunchFinish(wrapAsyncResult(resPtr))
		if err != nil || !ok {
			msg := state.Tr("webChannel.openBrowserFailed", "Could not open URL in system browser")
			if err != nil {
				msg += ": " + err.Error()
			}
			v.mw.ShowToast(msg)
		}
	})
	launcher.Launch(&v.mw.Win.Window, nil, cb, token)
}

func buildDarkThemeHints(dt *coreabi.WebChannelDarkThemeConfig, primaryHosts []string) (scheme, storageJS string) {
	if dt == nil {
		return "", ""
	}
	if dt.ColorScheme != nil {
		scheme = *dt.ColorScheme
	}
	normHosts := make([]string, 0, len(primaryHosts))
	for _, h := range primaryHosts {
		n := strings.ToLower(strings.TrimSuffix(strings.TrimSpace(h), "."))
		if n != "" {
			normHosts = append(normHosts, n)
		}
	}
	if len(normHosts) == 0 {
		return scheme, ""
	}
	var parts []string
	for k, val := range dt.LocalStorage {
		kj, _ := json.Marshal(k)
		vj, _ := json.Marshal(val)
		parts = append(parts, fmt.Sprintf("try{localStorage.setItem(%s,%s);}catch(_){}", string(kj), string(vj)))
	}
	for _, ck := range dt.Cookies {
		if ck.Name == "" {
			continue
		}
		nameJ, _ := cefclient.MarshalJSONNoEscape(ck.Name)
		valJ, _ := cefclient.MarshalJSONNoEscape(ck.Value)
		skipJ, _ := cefclient.MarshalJSONNoEscape(ck.SkipIfContains)
		sep := ""
		if ck.MergeSeparator != nil {
			sep = *ck.MergeSeparator
		}
		sepJ, _ := cefclient.MarshalJSONNoEscape(sep)
		parts = append(parts, fmt.Sprintf(
			"try{const _n=%s,_v=%s,_sk=%s,_sp=%s,_m=document.cookie.match(new RegExp('(?:^|;\\\\s*)'+_n.replace(/[.*+?^${}()|[\\\\]\\\\\\\\]/g,'\\\\\\\\$&')+'=([^;]*)')),_cur=_m?_m[1]:'';if(_sk&&_sk.some(t=>t&&_cur.includes(t))){}else{const _nv=(_sp&&_cur)?(_cur.includes(_v)?_cur:_cur+_sp+_v):_v;document.cookie=_n+'='+_nv+'; path=/; SameSite=Lax; Secure';}}catch(_){}",
			string(nameJ), string(valJ), string(skipJ), string(sepJ),
		))
	}
	if len(parts) > 0 {
		hostsJ, _ := cefclient.MarshalJSONNoEscape(normHosts)
		guard := fmt.Sprintf("const _ph=%s,_h=(location.hostname||'').toLowerCase().replace(/\\.+$/,'');if(location.protocol!=='https:'||!_ph.some(p=>_h===p||_h.endsWith('.'+p)))return;", string(hostsJ))
		storageJS = "(() => {" + guard + strings.Join(parts, "") + "})();"
	}
	return scheme, storageJS
}

func loadChannelUserAssets(ch models.ChannelInfo) (userScript, customCSS string) {
	if ch.ManifestPath == "" {
		return "", ""
	}
	dir := filepath.Dir(ch.ManifestPath)
	realDir, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return "", ""
	}
	readCapped := func(relName string) string {
		clean := filepath.Clean(relName)
		if clean == "." || clean == "" || filepath.IsAbs(clean) || strings.HasPrefix(clean, "..") {
			return ""
		}
		p := filepath.Join(dir, clean)
		lst, err := os.Lstat(p)
		if err != nil || lst.Mode()&os.ModeSymlink != 0 || lst.IsDir() || lst.Size() > 256*1024 {
			return ""
		}
		realFile, err := filepath.EvalSymlinks(p)
		if err != nil || !strings.HasPrefix(realFile, realDir+string(filepath.Separator)) {
			return ""
		}
		b, err := os.ReadFile(realFile)
		if err != nil {
			return ""
		}
		return string(b)
	}
	if ch.Descriptor.UserScriptPath != nil {
		if jsName := strings.TrimSpace(*ch.Descriptor.UserScriptPath); jsName != "" {
			userScript = readCapped(jsName)
		}
	}
	if ch.Descriptor.CustomCSSPath != nil {
		if cssName := strings.TrimSpace(*ch.Descriptor.CustomCSSPath); cssName != "" {
			customCSS = readCapped(cssName)
		}
	}
	return userScript, customCSS
}

func (v *WebChannelView) Close() {
	if v.mw != nil {
		v.mw.exitWebChannelFullscreen(false)
	}
	if v.pumpTimerID != 0 {
		glib.SourceRemove(v.pumpTimerID)
		v.pumpTimerID = 0
	}
	if v.activeChannelID != "" {
		v.removePoolSession(v.activeChannelID)
	}
	if v.client != nil {
		v.client.Close()
		v.client = nil
	}
}
