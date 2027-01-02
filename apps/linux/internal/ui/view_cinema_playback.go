package ui

import (
	"fmt"
	"math"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func (v *CinemaView) OpenMedia(uriOrPath, title, subtitlePath string, seekSec float64) {
	v.OpenMediaWithMeta(uriOrPath, title, "", subtitlePath, "", seekSec)
}

func (v *CinemaView) OpenMediaWithArtwork(uriOrPath, title, subtitlePath, artworkPath string, seekSec float64) {
	v.OpenMediaWithMeta(uriOrPath, title, "", subtitlePath, artworkPath, seekSec)
}

func (v *CinemaView) OpenMediaWithMeta(uriOrPath, title, subtitle, subtitlePath, artworkPath string, seekSec float64) {
	if v.player == nil {
		v.mw.ShowToast(state.Tr("cinema.libmpvUnavailablePrefix", "libmpv unavailable: ") + v.playerErr)
		return
	}
	if title == "" {
		title = filepath.Base(uriOrPath)
	}
	v.activeTitle = title
	v.activeSubtitle = strings.TrimSpace(subtitle)
	v.activeURI = uriOrPath
	v.activeArtwork = artworkPath
	audioOnly := isAudioOnlyURI(uriOrPath)
	v.activePodcastEpID = ""
	v.lastHistorySec = -1
	v.trackCountSeen = -1
	v.titleLabel.SetText(title)
	if v.sourcePill != nil {
		if _, isLocal := canonicalLocalPath(uriOrPath); isLocal {
			v.sourcePill.SetText(state.Tr("history.localSource", "Local"))
		} else {
			v.sourcePill.SetText(state.Tr("history.urlSource", "Stream"))
		}
	}
	v.lastScrubKey = ""
	v.wakeHUD()
	v.cues = nil
	v.cues2 = nil
	v.subLabel.SetVisible(false)
	v.sub2Label.SetVisible(false)
	v.abLoopA, v.abLoopB = -1, -1
	v.player.SetABLoop(-1, -1)
	v.resetBufferingIndicator()
	v.lastPreconnectKey = ""
	v.hasShownFirstFrame = false
	v.SetAutoCropBlackBars(v.app.Prefs.Snapshot().AutoCropBlackBars)
	if v.mw != nil && v.mw.windowFit != nil {
		v.mw.windowFit.ResetForNewMedia()
		v.mw.updateCinemaMinSize()
	}
	if v.posterRev != nil && v.posterPic != nil {
		if !audioOnly && artworkPath != "" && !mpv.IsRemoteHTTPURI(artworkPath) {
			localArt := artworkPath
			if strings.HasPrefix(strings.ToLower(localArt), "file://") {
				if u, err := url.Parse(localArt); err == nil && u.Path != "" {
					localArt = u.Path
				}
			}
			if tex, err := gdk.NewTextureFromFilename(localArt); err == nil && tex != nil {
				v.posterPic.SetPaintable(tex)
				tex.Unref()
				v.posterRev.SetRevealChild(true)
			} else {
				v.posterRev.SetRevealChild(false)
			}
		} else {
			v.posterRev.SetRevealChild(false)
		}
	}

	var loadErr error
	if v.surface != nil {
		// Queue media until GtkGLArea/SW render context exists (libmpv render.h lifecycle contract).
		loadErr = v.surface.LoadWhenReady(uriOrPath, seekSec)
	} else {
		loadErr = v.player.LoadAt(uriOrPath, seekSec)
	}
	if loadErr != nil {
		v.activeURI = ""
		v.activeTitle = ""
		v.activeSubtitle = ""
		v.activeArtwork = ""
		v.activePodcastEpID = ""
		v.activeEntryID = ""
		v.isPlaying = false
		v.playBtn.SetIconName("media-playback-start-symbolic")
		if v.audioStage != nil {
			v.audioStage.SetPlaying(false)
		}
		v.stageStack.SetVisibleChildName("empty")
		v.mw.ShowToast(state.Tr("cinema.loadFailed", "Failed to load media: ") + loadErr.Error())
		if v.mw != nil {
			v.mw.TransitionAudioSession(sourceStoppedEvent("cinema"))
			v.mw.syncMPRIS()
		}
		v.app.SyncSNIPlayback()
		v.syncMiniPlayer()
		if v.mw != nil {
			v.mw.UpdateSidebarStatus()
		}
		return
	}
	v.player.SetPaused(false)
	v.isPlaying = true
	v.playBtn.SetIconName("media-playback-pause-symbolic")
	if audioOnly {
		v.stageStack.SetVisibleChildName("audio")
		if v.audioStage != nil {
			v.audioStage.Update(v.app, v.activeTitle, v.activeSubtitle, v.activeArtwork, true)
			v.audioStage.UpdateMetadata(v.player.AudioMetadata())
		}
	} else {
		v.stageStack.SetVisibleChildName("video")
	}
	v.syncMiniPlayer()
	v.updateQueueNavState()
	if v.mw != nil {
		v.mw.updateCinemaMinSize()
	}

	if subtitlePath != "" {
		v.LoadSubtitleFile(subtitlePath, false, false)
	} else if localPath, isLocal := canonicalLocalPath(uriOrPath); isLocal {
		// Fix P2 bug: NEVER call os.ReadDir on HTTP/HTTPS URLs!
		dir := filepath.Dir(localPath)
		stem := strings.TrimSuffix(filepath.Base(localPath), filepath.Ext(localPath))
		if entries, err := os.ReadDir(dir); err == nil {
			for _, e := range entries {
				if e.IsDir() || strings.HasPrefix(e.Name(), ".") {
					continue
				}
				if state.MatchesSubtitleStem(stem, e.Name()) {
					v.LoadSubtitleFile(filepath.Join(dir, e.Name()), false, false)
					break
				}
			}
		}
	}

	v.recordInitialHistory(seekSec)
	v.renderOnce(true)
	if v.mw != nil {
		v.mw.TransitionAudioSession(sourceStartedPlayingEvent("cinema", !v.IsMuted()))
	}
	v.publishMPRIS("Playing", seekSec, 0)
	v.app.SNI.SetStatusText(state.Tr("status.playing", "Playing") + " · " + title)
	v.app.SyncSNIPlayback()
	if v.mw != nil {
		v.mw.UpdateSidebarStatus()
	}
}

func (v *CinemaView) emitCinemaMPRIS(status string) {
	if v == nil || v.app == nil || v.app.MPRIS == nil {
		return
	}
	var posSec, durSec float64
	if v.player != nil && v.activeURI != "" {
		snap := v.player.Snapshot()
		posSec, durSec = snap.Position, snap.Duration
	}
	v.emitCinemaMPRISWithPos(status, posSec, durSec)
}

func (v *CinemaView) emitCinemaMPRISWithPos(status string, posSec, durSec float64) {
	if v == nil || v.app == nil || v.app.MPRIS == nil {
		return
	}
	artURL := ""
	if v.activeArtwork != "" {
		if strings.HasPrefix(strings.ToLower(v.activeArtwork), "https://") || strings.HasPrefix(strings.ToLower(v.activeArtwork), "file://") {
			artURL = v.activeArtwork
		} else {
			artURL = "file://" + v.activeArtwork
		}
	}
	artist := strings.TrimSpace(v.activeSubtitle)
	if artist == "" {
		artist = "Scena Cinema"
	}
	vol := 1.0
	if v.volScale != nil {
		vol = v.volScale.GetValue() / 100.0
	}
	v.app.MPRIS.UpdateStateWithArt(status, v.activeTitle, artist, artURL, posSec, durSec, vol)
	canNext, canPrev := v.queueCapabilities()
	v.app.MPRIS.SetQueueCapabilities(canNext, canPrev)
}

func (v *CinemaView) publishMPRIS(status string, posSec, durSec float64) {
	if v.mw != nil {
		v.mw.syncMPRIS()
		return
	}
	v.emitCinemaMPRISWithPos(status, posSec, durSec)
}

func canonicalLocalPath(raw string) (localPath string, isLocal bool) {
	if strings.HasPrefix(strings.ToLower(raw), "file://") {
		if u, err := url.Parse(raw); err == nil && u.Path != "" {
			return u.Path, true
		}
	}
	if strings.HasPrefix(strings.ToLower(raw), "http://") || strings.HasPrefix(strings.ToLower(raw), "https://") {
		return "", false
	}
	return raw, true
}

func (v *CinemaView) recordInitialHistory(posSec float64) {
	if v.activeURI == "" || v.app.History == nil {
		return
	}
	sub := state.Tr("history.localSource", "Local")
	kind := "local"
	var entryID string
	resumeTarget := v.activeURI
	if localPath, ok := canonicalLocalPath(v.activeURI); ok {
		resumeTarget = localPath
		entryID = v.app.History.CanonicalID("local", localPath, "", "", "")
	} else {
		sub = state.Tr("history.urlSource", "Stream")
		kind = "url"
		entryID = v.app.History.CanonicalID("url", "", v.activeURI, "", "")
	}
	v.activeEntryID = entryID
	var posPtr *float64
	if posSec > 0 {
		p := posSec
		posPtr = &p
	}
	var artPtr *string
	var provPtr *string
	if v.activeArtwork != "" {
		ap := v.activeArtwork
		artPtr = &ap
		pr := "sidecar_poster"
		provPtr = &pr
	}
	_ = v.app.History.Record(coreabi.WatchHistoryEntry{
		ID:               entryID,
		SourcePluginID:   "com.scenaplayer.plugin.library",
		SourceKind:       kind,
		Title:            v.activeTitle,
		Subtitle:         &sub,
		ResumeTarget:     resumeTarget,
		ArtworkPathOrURL: artPtr,
		CoverProvenance:  provPtr,
		PositionSeconds:  posPtr,
	})
	v.app.SyncSNIRecents()
}

func (v *CinemaView) LoadSubtitleFile(path string, secondary, notify bool) {
	if v.app.Kernel == nil {
		v.mw.ShowToast(state.Tr("subtitle.coreUnavailable", "Rust core unavailable — cannot parse subtitle"))
		return
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		v.mw.ShowToast(state.Tr("subtitle.readFailedPrefix", "Subtitle read failed: ") + err.Error())
		return
	}
	ext := strings.TrimPrefix(strings.ToLower(filepath.Ext(path)), ".")
	cues, err := v.app.Kernel.ParseSubtitleBytes(raw, ext)
	if err != nil {
		v.mw.ShowToast(state.Tr("subtitle.parseErrorPrefix", "Subtitle parse error: ") + err.Error())
		return
	}
	if secondary {
		v.cues2 = cues
	} else {
		v.cues = cues
	}
	if notify {
		v.mw.ShowToast(fmt.Sprintf(state.Tr("subtitle.loadedCuesFormat", "Loaded %d subtitle cue(s)"), len(cues)))
	}
}

func (v *CinemaView) PromptSubtitleFile(secondary bool) {
	dlg := gtk.NewFileDialog()
	dlg.SetTitle(state.Tr("cinema.selectSubtitleFile", "Select Subtitle File"))
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		f, err := dlg.OpenFinish(wrapAsyncResult(resPtr))
		if err != nil || f == nil {
			return
		}
		if p := f.GetPath(); p != "" {
			v.LoadSubtitleFile(p, secondary, true)
		}
	})
	dlg.Open(&v.mw.Win.Window, nil, cb, token)
}

func (v *CinemaView) refreshTracksIfChanged() {
	if v.player == nil {
		return
	}
	tc := v.player.TrackCount()
	if tc == v.trackCountSeen {
		return
	}
	v.trackCountSeen = tc
	tracks := v.player.Tracks()
	v.suppressTracks = true
	defer func() { v.suppressTracks = false }()

	audioLabels := []string{}
	audioIDs := []int64{}
	var selAudio uint32
	subLabels := []string{state.Tr("subtitle.off", "Subs: Off")}
	subIDs := []int64{0}
	var selSub uint32

	for _, tr := range tracks {
		label := tr.Title
		if label == "" {
			label = tr.Lang
		}
		if label == "" {
			label = fmt.Sprintf(state.Tr("cinema.trackNumberFormat", "Track %d"), tr.ID)
		}
		switch tr.Type {
		case "audio":
			if tr.Selected {
				selAudio = uint32(len(audioIDs))
			}
			audioLabels = append(audioLabels, "A: "+label)
			audioIDs = append(audioIDs, tr.ID)
		case "sub":
			if tr.Selected {
				selSub = uint32(len(subIDs))
			}
			subLabels = append(subLabels, "S: "+label)
			subIDs = append(subIDs, tr.ID)
		}
	}
	if len(audioLabels) == 0 {
		audioLabels = []string{state.Tr("audio.none", "Audio: Auto")}
		audioIDs = []int64{0}
	}
	v.audioTrackIDs = audioIDs
	v.subTrackIDs = subIDs
	v.audioDrop.SetModel(gtk.NewStringList(audioLabels))
	v.audioDrop.SetSelected(selAudio)
	v.subDrop.SetModel(gtk.NewStringList(subLabels))
	v.subDrop.SetSelected(selSub)
	if v.inspector != nil && v.inspector.sub2Drop != nil {
		secLabels := make([]string, len(subLabels))
		copy(secLabels, subLabels)
		secLabels[0] = state.Tr("subtitle.secondaryOff", "Sub 2: Off")
		curSec := v.player.SecondarySubtitleTrack()
		var selSec uint32
		for i, id := range subIDs {
			if id == curSec && curSec > 0 {
				selSec = uint32(i)
				break
			}
		}
		v.inspector.suppress = true
		v.inspector.sub2Drop.SetModel(gtk.NewStringList(secLabels))
		v.inspector.sub2Drop.SetSelected(selSec)
		v.inspector.suppress = false
	}
}

func (v *CinemaView) TogglePlayPause() {
	if v.player == nil || strings.TrimSpace(v.activeURI) == "" {
		return
	}
	paused := v.player.TogglePause()
	v.SetPaused(paused)
}

func (v *CinemaView) SetPaused(paused bool) {
	if v.player == nil {
		return
	}
	if !paused && strings.TrimSpace(v.activeURI) == "" {
		return
	}
	v.player.SetPaused(paused)
	v.isPlaying = !paused
	snap := v.player.Snapshot()
	if paused {
		v.persistPodcastResume(snap.Position, snap.Duration, false)
		v.playBtn.SetIconName("media-playback-start-symbolic")
		if v.audioStage != nil {
			v.audioStage.SetPlaying(false)
		}
		if v.mw != nil {
			v.mw.TransitionAudioSession(sourceStoppedEvent("cinema"))
		}
		v.publishMPRIS("Paused", snap.Position, snap.Duration)
		v.app.SNI.SetStatusText(state.Tr("status.paused", "Paused") + " · " + v.activeTitle)
		v.app.SyncSNIPlayback()
	} else {
		v.playBtn.SetIconName("media-playback-pause-symbolic")
		if v.audioStage != nil {
			v.audioStage.SetPlaying(true)
		}
		if v.mw != nil {
			v.mw.TransitionAudioSession(sourceStartedPlayingEvent("cinema", !v.IsMuted()))
		}
		v.publishMPRIS("Playing", snap.Position, snap.Duration)
		v.app.SNI.SetStatusText(state.Tr("status.playing", "Playing") + " · " + v.activeTitle)
		v.app.SyncSNIPlayback()
	}
	v.syncMiniPlayer()
}

// SetActivePodcastEpisode binds the currently loaded Cinema track to a podcast episode ID for resume persistence.
func (v *CinemaView) SetActivePodcastEpisode(epID string) {
	v.activePodcastEpID = epID
}

func (v *CinemaView) persistPodcastResume(posSec, durSec float64, completed bool) {
	epID := v.activePodcastEpID
	if epID == "" || v.app == nil || v.app.Prefs == nil {
		return
	}
	if !completed && durSec > 0 && posSec >= durSec*0.95 {
		completed = true
	}
	_ = v.app.Prefs.Update(func(p *models.Preferences) {
		if p.PodcastResumeByEpisode == nil {
			p.PodcastResumeByEpisode = map[string]float64{}
		}
		if completed || posSec <= 5 {
			delete(p.PodcastResumeByEpisode, epID)
		} else {
			p.PodcastResumeByEpisode[epID] = posSec
		}
	})
	if v.app.Podcasts != nil {
		var durPtr *float64
		if durSec > 0 {
			d := durSec
			durPtr = &d
		}
		var playedPtr *bool
		if completed {
			t := true
			playedPtr = &t
		}
		_, _ = v.app.Podcasts.UpdateEpisodeProgress("", epID, posSec, durPtr, playedPtr, false)
	}
}

func (v *CinemaView) PauseForOtherStage() {
	if v.player != nil && v.isPlaying {
		v.SetPaused(true)
	}
}

func (v *CinemaView) Stop() {
	if v.player != nil {
		snap := v.player.Snapshot()
		v.persistPodcastResume(snap.Position, snap.Duration, false)
		v.player.Stop()
	}
	v.isPlaying = false
	v.activeURI = ""
	v.activeTitle = ""
	v.activeSubtitle = ""
	v.activeArtwork = ""
	v.activePodcastEpID = ""
	v.activeEntryID = ""
	v.lastPreconnectKey = ""
	v.hasShownFirstFrame = false
	v.lastFitDims = [2]float64{}
	v.lastCropPollAt = time.Time{}
	if v.posterRev != nil {
		v.posterRev.SetRevealChild(false)
	}
	if v.audioStage != nil {
		v.audioStage.SetPlaying(false)
	}
	if v.scrub != nil {
		v.scrub.Hide()
	}
	v.resetBufferingIndicator()
	v.playBtn.SetIconName("media-playback-start-symbolic")
	v.subLabel.SetVisible(false)
	v.sub2Label.SetVisible(false)
	v.stageStack.SetVisibleChildName("empty")
	v.wakeHUD()
	if v.mw != nil {
		v.mw.TransitionAudioSession(sourceStoppedEvent("cinema"))
	}
	v.publishMPRIS("Stopped", 0, 0)
	v.app.SNI.SetStatusText(state.Tr("app.tagline", "Media Theater"))
	v.app.SyncSNIPlayback()
	v.syncMiniPlayer()
	if v.mw != nil {
		v.mw.onLeaveCinemaForWindowFit()
		v.mw.UpdateSidebarStatus()
	}
}

func (v *CinemaView) SeekRelative(delta float64) {
	if v.player != nil {
		v.player.SeekRelative(delta)
	}
}

func (v *CinemaView) SetSpeed(speed float64) {
	if math.IsNaN(speed) || math.IsInf(speed, 0) {
		speed = 1.0
	}
	if speed < 0.25 {
		speed = 0.25
	}
	if speed > 4.0 {
		speed = 4.0
	}
	v.activeSpeed = speed
	if v.player != nil {
		v.player.SetSpeed(speed)
	}
	if v.speedDrop != nil {
		vals := []float64{0.75, 1.0, 1.25, 1.5, 2.0}
		if idx, ok := matchPresetSpeedIndex(speed, vals); ok {
			v.suppressSpeedSync = true
			v.speedDrop.SetSelected(idx)
			v.suppressSpeedSync = false
		}
	}
	if v.app.MPRIS != nil {
		v.app.MPRIS.SetRate(speed)
	}
	if !v.suppressPersist {
		_ = v.app.Prefs.Update(func(p *models.Preferences) { p.PlaybackSpeed = speed })
	}
}

func (v *CinemaView) SetLoop(loop bool) {
	if loop {
		v.SetLoopStatus("Track")
		return
	}
	v.SetLoopStatus("None")
}

func (v *CinemaView) SetLoopStatus(status string) {
	if status != "None" && status != "Track" && status != "Playlist" {
		status = "None"
	}
	v.loopStatus = status
	if v.player != nil {
		v.player.SetLoop(status == "Track")
	}
	if v.loopBtn != nil {
		want := status != "None"
		if v.loopBtn.GetActive() != want {
			v.suppressLoopSync = true
			v.loopBtn.SetActive(want)
			v.suppressLoopSync = false
		}
	}
	if v.app.MPRIS != nil {
		v.app.MPRIS.SetLoopStatus(status)
	}
	if !v.suppressPersist {
		_ = v.app.Prefs.Update(func(p *models.Preferences) { p.LoopEnabled = (status == "Track") })
	}
	v.updateQueueNavState()
}

func (v *CinemaView) SetShuffle(on bool) {
	v.shuffle = on
	if v.app.MPRIS != nil {
		v.app.MPRIS.SetShuffle(on)
	}
	v.updateQueueNavState()
}

func (v *CinemaView) tick() {
	if v.player == nil || v.freezeRender {
		return
	}
	if !v.sleepDeadline.IsZero() && time.Now().After(v.sleepDeadline) {
		if k := coreabi.Shared(); k != nil {
			var fadeResp struct {
				EffectiveFadeSeconds float64 `json:"effectiveFadeSeconds"`
			}
			_ = k.Dispatch("playback.sleep_fade", map[string]any{
				"totalSeconds":        5.0,
				"initialVolume":       1.0,
				"fadeDurationSeconds": 5.0,
				"fadeSteps":           20,
				"shouldFade":          true,
			}, &fadeResp)
		}
		v.sleepDeadline = time.Time{}
		v.sleepDrop.SetSelected(0)
		v.SetPaused(true)
		v.mw.ShowToast(state.Tr("sleepTimer.triggered", "Sleep timer paused playback."))
		return
	}
	ev := v.player.PollEvents()
	if ev.RouteChange == nil && ev.AudioDeviceLost == "" && v.activeURI == "" {
		webPlaying := v.mw != nil && v.mw.WebChannel != nil && v.mw.WebChannel.hasAudiblePlayingChannel()
		ev = v.player.PollAudioRouteChange(webPlaying)
	}
	if ev.RouteChange != nil || ev.AudioDeviceLost != "" {
		if v.mw != nil {
			v.mw.HandleAudioRouteChange(ev, v.player)
		}
		if ev.AudioDeviceLost != "" {
			return
		}
	}
	if ev.ErrorMsg != "" {
		v.isPlaying = false
		v.activeURI = ""
		v.activeTitle = ""
		v.activeArtwork = ""
		v.activePodcastEpID = ""
		v.activeEntryID = ""
		v.resetBufferingIndicator()
		v.playBtn.SetIconName("media-playback-start-symbolic")
		v.stageStack.SetVisibleChildName("empty")
		v.mw.ShowToast(state.Tr("cinema.playbackFailed", "Playback failed: ") + ev.ErrorMsg)
		if v.mw != nil {
			v.mw.TransitionAudioSession(sourceStoppedEvent("cinema"))
		}
		v.publishMPRIS("Stopped", 0, 0)
		v.app.SyncSNIPlayback()
		v.syncMiniPlayer()
		if v.mw != nil {
			v.mw.UpdateSidebarStatus()
		}
		return
	} else if ev.EOF {
		v.resetBufferingIndicator()
		snapEOF := v.player.Snapshot()
		v.persistPodcastResume(snapEOF.Duration, snapEOF.Duration, true)
		if v.activeEntryID != "" {
			_ = v.app.History.UpdateProgress(v.activeEntryID, snapEOF.Duration, snapEOF.Duration, true)
		}
		if k := coreabi.Shared(); k != nil {
			var eofResp struct {
				Action string `json:"action"`
			}
			canAuto := v.app.Prefs.Snapshot().AutoNextEpisode && len(v.queue) > 0 && (v.queueIdx+1 < len(v.queue) || (v.shuffle && len(v.queue) > 1))
			if err := k.Dispatch("playback.handle_eof", map[string]any{
				"sleepAtEndOfItem": v.sleepEndOfTrack,
				"autoNextEpisode":  canAuto,
				"loopEnabled":      v.loopStatus == "Playlist",
				"playlistLength":   max(1, len(v.queue)),
				"currentIndex":     max(0, v.queueIdx),
			}, &eofResp); err == nil {
				switch eofResp.Action {
				case "sleepPause":
					v.sleepEndOfTrack = false
					v.sleepDrop.SetSelected(0)
					v.SetPaused(true)
					v.mw.ShowToast(state.Tr("sleepTimer.triggered", "Sleep timer paused playback."))
					return
				case "repeatCurrent":
					if len(v.queue) > 0 {
						v.NextTrackInQueue()
						return
					}
					if v.activeURI != "" {
						v.OpenMediaWithArtwork(v.activeURI, v.activeTitle, "", v.activeArtwork, 0)
						return
					}
				case "advance":
					if canAuto {
						v.NextTrackInQueue()
						return
					}
				}
			}
		}
		if v.sleepEndOfTrack {
			v.sleepEndOfTrack = false
			v.sleepDrop.SetSelected(0)
			v.SetPaused(true)
			v.mw.ShowToast(state.Tr("sleepTimer.triggered", "Sleep timer paused playback."))
			return
		}
		if v.loopStatus == "Playlist" {
			if len(v.queue) > 0 {
				v.NextTrackInQueue()
				return
			}
			if v.activeURI != "" {
				v.OpenMediaWithArtwork(v.activeURI, v.activeTitle, "", v.activeArtwork, 0)
				return
			}
		}
		if v.app.Prefs.Snapshot().AutoNextEpisode && len(v.queue) > 0 && (v.queueIdx+1 < len(v.queue) || (v.shuffle && len(v.queue) > 1)) {
			v.NextTrackInQueue()
			return
		}
		v.isPlaying = false
		v.playBtn.SetIconName("media-playback-start-symbolic")
		if v.audioStage != nil {
			v.audioStage.SetPlaying(false)
		}
		snap := v.player.Snapshot()
		if v.mw != nil {
			v.mw.TransitionAudioSession(sourceStoppedEvent("cinema"))
		}
		v.publishMPRIS("Stopped", snap.Duration, snap.Duration)
		v.app.SNI.SetStatusText(state.Tr("app.tagline", "Media Theater"))
		v.app.SyncSNIPlayback()
		v.syncMiniPlayer()
	}
	snap := v.player.Snapshot()
	if !snap.Loaded {
		v.resetBufferingIndicator()
		return
	}
	v.updateBufferingIndicator(snap.Buffering, snap.BufferPercent)
	if !v.hasShownFirstFrame && (snap.HasRenderedFrame || (!snap.Paused && snap.Position > 0.15)) {
		v.hasShownFirstFrame = true
		if v.posterRev != nil && !isAudioOnlyURI(v.activeURI) {
			v.posterRev.SetRevealChild(false)
		}
	}
	if nextURL := mpv.NextQueueRemotePreconnectURL(v.queue, v.queueIdx, v.loopStatus, snap.Position, snap.Duration, false); nextURL != "" {
		key := fmt.Sprintf("%s|%s", v.activeURI, nextURL)
		if key != v.lastPreconnectKey {
			v.lastPreconnectKey = key
			if v.onPreconnect != nil {
				v.onPreconnect(nextURL)
			} else {
				mpv.PreconnectRemoteURL(nextURL)
			}
		}
	}
	v.refreshTracksIfChanged()
	v.pollWindowFitAndCrop()
	v.renderOnce(false)
	if v.audioStage != nil && isAudioOnlyURI(v.activeURI) {
		v.audioStage.UpdateMetadata(v.player.AudioMetadata())
	}

	if !v.isSeeking && time.Since(v.lastUserSeekAt) > 400*time.Millisecond {
		v.ignoreSeek = true
		if snap.Duration > 0 {
			v.seekScale.SetRange(0, snap.Duration)
			v.seekScale.SetValue(snap.Position)
			if v.miniSeek != nil {
				v.ignoreMiniSync = true
				v.miniSeek.SetRange(0, snap.Duration)
				v.miniSeek.SetValue(snap.Position)
				v.ignoreMiniSync = false
			}
		}
		v.ignoreSeek = false
	}
	// Update chapter tick & A-B loop overlay lazily (only when duration/loop/track count changes).
	if v.seekOverlayPic != nil && snap.Duration > 0 {
		key := fmt.Sprintf("%.0f|%d|%.1f|%.1f", snap.Duration, v.trackCountSeen, v.abLoopA, v.abLoopB)
		if key != v.lastScrubKey {
			v.lastScrubKey = key
			chaps := v.player.Chapters()
			if rgba := RenderScrubberOverlayRGBA(480, 16, snap.Duration, chaps, v.abLoopA, v.abLoopB); rgba != nil {
				if tex := renderRGBAtoTexture(rgba, 480, 16); tex != nil {
					v.seekOverlayPic.SetPaintable(tex)
					tex.Unref()
				}
			}
		}
	}
	// Auto-hide floating HUD after 3s idle during active playback (stays visible paused/empty/inspector open).
	if !v.hudPinned && v.isPlaying && !snap.Paused && v.stageStack.GetVisibleChildName() == "video" &&
		(v.splitView == nil || !v.splitView.GetShowSidebar()) && time.Since(v.lastHUDWakeAt) > 3*time.Second {
		if v.topHUDRev != nil {
			v.topHUDRev.SetRevealChild(false)
		}
		if v.botHUDRev != nil {
			v.botHUDRev.SetRevealChild(false)
		}
	}
	// Auto-hide OSD feedback pill after 1.1s.
	if v.osdRev != nil && v.osdRev.GetRevealChild() && time.Since(v.lastOSDStepAt) > 1100*time.Millisecond {
		v.osdRev.SetRevealChild(false)
	}
	v.timeLabel.SetText(fmt.Sprintf("%s / %s", formatClock(snap.Position), formatClock(snap.Duration)))

	status := "Playing"
	if snap.Paused {
		status = "Paused"
	}
	if math.Abs(snap.Position-v.lastHistorySec) >= 5 || v.lastHistorySec < 0 {
		v.lastHistorySec = snap.Position
		completed := snap.Duration > 0 && snap.Position >= snap.Duration*0.95
		_ = v.app.History.UpdateProgress(v.activeEntryID, snap.Position, snap.Duration, completed)
		v.persistPodcastResume(snap.Position, snap.Duration, completed)
		v.isPlaying = !snap.Paused
		v.publishMPRIS(status, snap.Position, snap.Duration)
		v.app.SyncSNIPlayback()
	}

	off := v.app.Prefs.Snapshot().SubtitleOffsetSec
	off2 := v.app.Prefs.Snapshot().SecondarySubtitleOffsetSec
	if len(v.cues) > 0 {
		active := ActiveSubtitleText(v.cues, snap.Position-off)
		v.subLabel.SetText(active)
		v.subLabel.SetVisible(active != "")
	}
	if len(v.cues2) > 0 {
		active2 := ActiveSubtitleText(v.cues2, snap.Position-off2)
		v.sub2Label.SetText(active2)
		v.sub2Label.SetVisible(active2 != "")
	}
}

func (v *CinemaView) renderOnce(force bool) {
	if v.player == nil || v.surface == nil || (v.freezeRender && !force) {
		return
	}
	v.surface.Present(force)
}

func (v *CinemaView) resetBufferingIndicator() {
	v.isBuffering = false
	v.bufferingSince = time.Time{}
	if v.bufferSpinner != nil {
		v.bufferSpinner.Stop()
	}
	if v.bufferRev != nil {
		v.bufferRev.SetRevealChild(false)
	}
}

func (v *CinemaView) updateBufferingIndicator(buffering bool, percent int) {
	if !buffering {
		v.resetBufferingIndicator()
		return
	}
	if !v.isBuffering {
		v.isBuffering = true
		v.bufferingSince = time.Now()
		return
	}
	if time.Since(v.bufferingSince) < mpv.SpinnerDelayMilliseconds*time.Millisecond {
		return
	}
	if v.bufferLbl != nil {
		base := state.Tr("inspector.channelLoading", "Loading…")
		if percent > 0 && percent < 100 {
			v.bufferLbl.SetText(fmt.Sprintf("%s %d%%", base, percent))
		} else {
			v.bufferLbl.SetText(base)
		}
	}
	if v.bufferSpinner != nil {
		v.bufferSpinner.Start()
	}
	if v.bufferRev != nil && !v.bufferRev.GetRevealChild() {
		v.bufferRev.SetRevealChild(true)
	}
}

func (v *CinemaView) Close() {
	if v.timerID != 0 {
		glib.SourceRemove(v.timerID)
		v.timerID = 0
	}
	if v.scrub != nil {
		v.scrub.Close()
		v.scrub = nil
	}
	if v.miniWin != nil {
		v.miniWin.Destroy()
		v.miniWin = nil
	}
	if v.surface != nil {
		v.surface.Close()
		v.surface = nil
	}
	if v.player != nil {
		v.player.Close()
		v.player = nil
	}
}

func formatClock(sec float64) string {
	if sec < 0 {
		sec = 0
	}
	total := int(sec)
	m := total / 60
	s := total % 60
	h := m / 60
	if h > 0 {
		return fmt.Sprintf("%d:%02d:%02d", h, m%60, s)
	}
	return fmt.Sprintf("%02d:%02d", m, s)
}
