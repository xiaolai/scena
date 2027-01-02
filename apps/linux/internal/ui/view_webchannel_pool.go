package ui

import (
	"slices"
	"strings"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
)

const defaultWebChannelPoolCap = 4

// IsAudioChannel reports whether ch is an audio-first channel exempt from background pause/mute.
// Delegates strictly to Rust core audio_session.classify_channel (fail-closed false if core unavailable).
func IsAudioChannel(ch *models.ChannelInfo) bool {
	return ClassifyAudioChannelWithKernel(coreabi.Shared(), ch)
}

// ClassifyAudioChannelWithKernel delegates channel classification to Rust op audio_session.classify_channel.
func ClassifyAudioChannelWithKernel(k *coreabi.Kernel, ch *models.ChannelInfo) bool {
	if ch == nil || k == nil {
		return false
	}
	req := coreabi.AudioChannelClassifyRequest{}
	if id := strings.TrimSpace(ch.PluginID()); id != "" {
		req.ChannelID = &id
	}
	if slug := strings.TrimSpace(ch.Slug); slug != "" {
		req.Slug = &slug
	}
	if title := strings.TrimSpace(ch.Name()); title != "" {
		req.Title = &title
	}
	if mk := strings.TrimSpace(ch.MediaKind); mk != "" {
		req.MediaKind = &mk
	}
	if cat := strings.TrimSpace(ch.Category); cat != "" {
		req.Category = &cat
	} else if ch.Section == models.SectionListening {
		audioCat := "audio"
		req.Category = &audioCat
	}
	resp, err := k.ClassifyAudioChannel(req)
	if err != nil {
		return false
	}
	return resp.IsAudioChannel
}

// ShouldAllowBackgroundPlayback matches macOS/Windows: audio channels always continue in background,
// while video channels only continue when allowBackgroundVideoAudio is explicitly enabled.
func ShouldAllowBackgroundPlayback(ch *models.ChannelInfo, allowBackgroundVideoAudio bool) bool {
	return allowBackgroundVideoAudio || IsAudioChannel(ch)
}

type webChannelSessionSnapshot struct {
	URL          string
	CanGoBack    bool
	CanGoForward bool
	ZoomLevel    float64
	History      []string
}

func (v *WebChannelView) ensurePoolState() {
	if v.poolSnapshots == nil {
		v.poolSnapshots = map[string]*webChannelSessionSnapshot{}
	}
}

func (v *WebChannelView) savePoolSnapshot(channelID string) {
	if channelID == "" {
		return
	}
	v.ensurePoolState()
	snap := v.poolSnapshots[channelID]
	if snap == nil {
		snap = &webChannelSessionSnapshot{}
		v.poolSnapshots[channelID] = snap
	}
	if v.currentURL != "" {
		snap.URL = v.currentURL
		if len(snap.History) == 0 || snap.History[len(snap.History)-1] != v.currentURL {
			snap.History = append(snap.History, v.currentURL)
			if len(snap.History) > 25 {
				snap.History = snap.History[len(snap.History)-25:]
			}
		}
	}
	if v.backBtn != nil {
		snap.CanGoBack = v.backBtn.GetSensitive()
	}
	if v.fwdBtn != nil {
		snap.CanGoForward = v.fwdBtn.GetSensitive()
	}
	snap.ZoomLevel = v.zoomLevel
}

func (v *WebChannelView) restorePoolSnapshot(channelID string) (restoredURL string) {
	if v.poolSnapshots == nil {
		return ""
	}
	snap := v.poolSnapshots[channelID]
	if snap == nil {
		return ""
	}
	v.zoomLevel = snap.ZoomLevel
	if v.backBtn != nil {
		v.backBtn.SetSensitive(snap.CanGoBack)
	}
	if v.fwdBtn != nil {
		v.fwdBtn.SetSensitive(snap.CanGoForward)
	}
	return snap.URL
}

func (v *WebChannelView) touchPoolSession(channelID string, isAudioPlaying, pinned bool) []string {
	if channelID == "" {
		return nil
	}
	v.ensurePoolState()
	nowMS := time.Now().UnixMilli()
	req := coreabi.WebChannelPoolUpdateRequest{
		Action:         "touch",
		Sessions:       slices.Clone(v.poolSessions),
		ChannelID:      channelID,
		MaxSessions:    defaultWebChannelPoolCap,
		TimestampMS:    &nowMS,
		IsAudioPlaying: &isAudioPlaying,
		Pinned:         &pinned,
	}
	var evicted []string
	if v.app != nil && v.app.Kernel != nil {
		if res, err := v.app.Kernel.UpdateWebChannelPool(req); err == nil {
			v.poolSessions = res.Sessions
			evicted = res.EvictedIDs
		}
	}
	if len(v.poolSessions) == 0 {
		v.poolSessions = []coreabi.PoolSessionEntry{{
			ChannelID:      channelID,
			LastUsedMS:     nowMS,
			IsAudioPlaying: isAudioPlaying,
			Pinned:         pinned,
		}}
	}
	for _, eid := range evicted {
		delete(v.poolSnapshots, eid)
	}
	return evicted
}

func (v *WebChannelView) removePoolSession(channelID string) {
	if channelID == "" {
		return
	}
	v.ensurePoolState()
	delete(v.poolSnapshots, channelID)
	if v.app != nil && v.app.Kernel != nil {
		if res, err := v.app.Kernel.UpdateWebChannelPool(coreabi.WebChannelPoolUpdateRequest{
			Action:      "remove",
			Sessions:    slices.Clone(v.poolSessions),
			ChannelID:   channelID,
			MaxSessions: defaultWebChannelPoolCap,
		}); err == nil {
			v.poolSessions = res.Sessions
			return
		}
	}
	v.poolSessions = slices.DeleteFunc(v.poolSessions, func(e coreabi.PoolSessionEntry) bool {
		return e.ChannelID == channelID
	})
}

func (v *WebChannelView) PoolActiveCount() int {
	return len(v.poolSessions)
}

// CloseChannel closes and evicts a single pooled live browser without tearing down the helper.
func (v *WebChannelView) CloseChannel(channelID string) {
	if v == nil || channelID == "" {
		return
	}
	v.handlePoolChannelRemoved(channelID)
	if v.client != nil {
		_ = v.client.CloseChannel(channelID)
	}
	if v.activeChannelID == channelID {
		v.activeChannelID = ""
		v.activeChannel = nil
		v.backgroundPaused = true
		if v.backBtn != nil {
			v.backBtn.SetSensitive(false)
		}
		if v.fwdBtn != nil {
			v.fwdBtn.SetSensitive(false)
		}
	}
}

func (v *WebChannelView) closeEvictedPoolChannels(evicted []string) {
	if v == nil || v.client == nil {
		return
	}
	for _, eid := range evicted {
		if eid != "" && eid != v.activeChannelID {
			_ = v.client.CloseChannel(eid)
		}
	}
}
