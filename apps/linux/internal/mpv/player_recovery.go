package mpv

import (
	"fmt"
	"strings"
	"time"
	"unsafe"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

func (p *Player) releaseStartupBufferWait(gen uint64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.ctx == 0 || p.loadGen != gen || p.startupWaitReleased {
		return
	}
	hasRendered := p.framesRendered.Load() > p.framesAtLoad
	pausedForCache := p.getFlagLocked("paused-for-cache")
	if !ShouldReleaseStartupBufferWait(StartupWaitCapSeconds, IsRemoteHTTPURI(p.mediaURI), hasRendered, pausedForCache, p.startupWaitReleased) {
		return
	}
	p.startupWaitReleased = true
	p.startupTimer = nil
	for _, prop := range StartupDeadlineReleaseProperties() {
		p.setStringLocked(prop[0], prop[1])
	}
}

// RestoreVideoTrack re-attaches video output after mpv_render_context_free + create (e.g. GtkGLArea reparenting)
// or pause/resume black-frame / lost-VO detection. Bounded to 2 retries per load (matching macOS LibMPVBackend).
func (p *Player) RestoreVideoTrack() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.restoreVideoTrackLocked()
}

func (p *Player) restoreVideoTrackLocked() error {
	if p.closed || p.ctx == 0 {
		return nil
	}
	reparentURI := p.reparentURI
	reparentPos := p.reparentPos
	reparentPaused := p.reparentPaused
	if reparentURI != "" {
		if p.mediaURI == "" {
			p.mediaURI = reparentURI
		}
		p.reparentURI = ""
	}
	vid := p.getInt64Locked("vid")
	voConfigured := p.getFlagLocked("vo-configured")
	if !p.videoRestoreGuard.shouldRestore(p.mediaURI != "", p.renderCtx != 0, vid, voConfigured) {
		if reparentURI != "" {
			p.setFlagLocked("pause", reparentPaused)
		}
		return nil
	}
	p.videoRestoreGuard.recordAttempt()
	paused := p.getFlagLocked("pause")
	pos := p.getDoubleLocked("time-pos")
	if reparentURI != "" {
		paused = reparentPaused
		if reparentPos > pos {
			pos = reparentPos
		}
	}
	// Re-cycle vid track first; if VO stays detached on this libmpv build, reload at saved timestamp.
	p.setStringLocked("vid", "no")
	p.setStringLocked("vid", "auto")
	if p.getInt64Locked("vid") > 0 && p.getFlagLocked("vo-configured") {
		p.setFlagLocked("pause", paused)
		return nil
	}
	args := loadFileCommandArgs(p.fn.clientAPIVersion(), p.mediaURI, pos)
	p.eof.reset(true)
	if err := p.fn.execCommand(p.ctx, args...); err != nil {
		return err
	}
	p.setFlagLocked("pause", paused)
	return nil
}

func shouldSuppressReparentVOError(reparentActive bool, withinWindow bool, errCode int32, msg string) bool {
	if !reparentActive || !withinWindow {
		return false
	}
	if errCode == -15 {
		return true
	}
	lower := strings.ToLower(msg)
	return strings.Contains(lower, "video output") || strings.Contains(lower, "vo init") || strings.Contains(lower, "vo=libmpv")
}

// PollEvents drains non-blocking libmpv events so failed opens clear Loaded/MediaURI and EOF is surfaced.
func (p *Player) PollEvents() EventOutcome {
	p.mu.Lock()
	defer p.mu.Unlock()
	var out EventOutcome
	if p.closed || p.ctx == 0 {
		return out
	}
	for i := 0; i < 32; i++ {
		ptr := p.fn.waitEvent(p.ctx, 0)
		if ptr == 0 {
			break
		}
		ev := (*mpvEvent)(unsafe.Pointer(ptr)) // nolint:unsafeptr // C pointer valid until next mpv_wait_event.
		if ev.EventID == mpvEventNone {
			break
		}
		if ev.EventID == mpvEventIDEndFile && ev.Data != 0 {
			ef := (*mpvEventEndFile)(unsafe.Pointer(ev.Data)) // nolint:unsafeptr // C payload valid until next mpv_wait_event.
			switch ef.Reason {
			case mpvEndFileReasonError:
				msg := p.fn.errorString(ef.Error)
				if msg == "" {
					msg = fmt.Sprintf("mpv error %d", ef.Error)
				}
				if shouldSuppressReparentVOError(!p.suppressVOErrorUntil.IsZero(), time.Now().Before(p.suppressVOErrorUntil), ef.Error, msg) {
					continue
				}
				p.mediaURI = ""
				p.lastErr = msg
				out.ErrorMsg = msg
			case mpvEndFileReasonEOF:
				if p.eof.onEndFileEOF() {
					out.EOF = true
				}
			}
		} else if ev.EventID == mpvEventFileLoad {
			p.eof.onFileLoaded()
		}
	}
	// With keep-open=yes, mpv pauses and flips eof-reached=true instead of emitting END_FILE.
	if out.ErrorMsg == "" && p.mediaURI != "" {
		if p.eof.onEOFReachedFlag(p.getFlagLocked("eof-reached")) {
			out.EOF = true
		}
	}
	// Detect hot-unplug or default-output route changes (~1Hz poll) via Rust audio_session.evaluate_route_change.
	if out.ErrorMsg == "" && p.mediaURI != "" {
		routeOut := p.pollAudioRouteLocked(time.Now(), true, false)
		out.RouteChange = routeOut.RouteChange
		out.RouteRequest = routeOut.RouteRequest
		out.AudioDeviceLost = routeOut.AudioDeviceLost
		out.AudioDeviceNew = routeOut.AudioDeviceNew
	}
	if (out.EOF || out.ErrorMsg != "") && p.startupTimer != nil {
		p.startupTimer.Stop()
		p.startupTimer = nil
	}
	if (out.EOF || out.ErrorMsg != "") && p.bandwidth != nil {
		p.bandwidth.Flush()
	}
	return out
}

// PollAudioRouteChange monitors audio route changes (~1Hz) even when libmpv has no loaded media
// (for example, CEF-only WebChannel playback). When neither libmpv nor an external source is playing,
// the cached snapshot is cleared so the next playback session establishes a fresh baseline.
func (p *Player) PollAudioRouteChange(externalPlaying bool) EventOutcome {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.ctx == 0 {
		return EventOutcome{}
	}
	hasMedia := p.mediaURI != ""
	if !hasMedia && !externalPlaying {
		p.audioDisconnectFired = false
		p.lastResolvedAudioDevice = ""
		p.lastAudioDevices = nil
		p.lastAudioDevCheck = time.Time{}
		return EventOutcome{}
	}
	return p.pollAudioRouteLocked(time.Now(), hasMedia, externalPlaying)
}

func (p *Player) pollAudioRouteLocked(now time.Time, hasMedia, externalPlaying bool) EventOutcome {
	var out EventOutcome
	if now.Sub(p.lastAudioDevCheck) < time.Second {
		return out
	}
	p.lastAudioDevCheck = now
	devs := p.audioDevicesLocked()
	if len(devs) == 0 {
		return out
	}
	paused := hasMedia && p.getFlagLocked("pause")
	isPlaying := (hasMedia && !paused) || externalPlaying
	selectedDev := p.selectedAudioDevice
	if !hasMedia {
		selectedDev = "auto"
	}
	activeDev := strings.TrimSpace(p.getStringLocked("audio-device"))
	lost, newDev, resp, req, nextResolved, nextDevs := evaluateAudioRouteChangeMode(
		coreabi.Shared(),
		selectedDev,
		p.lastResolvedAudioDevice,
		p.lastAudioDevices,
		activeDev,
		devs,
		isPlaying,
		hasMedia,
	)
	if resp != nil {
		out.RouteChange = resp
		out.RouteRequest = req
		out.AudioDeviceNew = newDev
		for _, cmd := range resp.Commands {
			switch cmd.Type {
			case coreabi.AudioRouteCmdAutoPauseAll:
				if !p.audioDisconnectFired {
					p.audioDisconnectFired = true
					if hasMedia {
						p.setFlagLocked("pause", true)
					}
					out.AudioDeviceLost = lost
				}
			case coreabi.AudioRouteCmdReloadMpvAo:
				if hasMedia {
					_ = p.fn.execCommand(p.ctx, "ao-reload")
				}
			case coreabi.AudioRouteCmdClearStaleDeviceOverride:
				p.selectedAudioDevice = "auto"
				p.setStringLocked("audio-device", "auto")
			}
		}
		if !resp.ShouldAutoPause {
			p.audioDisconnectFired = false
		}
	} else if req != nil && coreabi.Shared() == nil {
		shouldPause := isPlaying && lost != "" &&
			(req.EventKind == coreabi.AudioRouteEventDeviceRemoved ||
				(req.EventKind == coreabi.AudioRouteEventDefaultChanged &&
					((req.PrevTransport == coreabi.AudioTransportBluetooth && req.NewTransport != coreabi.AudioTransportBluetooth) ||
						((req.PrevTransport == coreabi.AudioTransportUSB || req.PrevTransport == coreabi.AudioTransportDisplay || req.PrevTransport == coreabi.AudioTransportAirPlay) && req.NewTransport == coreabi.AudioTransportBuiltIn))))
		if shouldPause {
			if !p.audioDisconnectFired {
				p.audioDisconnectFired = true
				if hasMedia {
					p.setFlagLocked("pause", true)
				}
				out.AudioDeviceLost = lost
				out.AudioDeviceNew = newDev
			}
		} else {
			p.audioDisconnectFired = false
		}
	} else {
		p.audioDisconnectFired = false
	}
	p.lastResolvedAudioDevice = nextResolved
	p.lastAudioDevices = nextDevs
	return out
}

func (p *Player) Stop() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	p.loadGen++
	if p.startupTimer != nil {
		p.startupTimer.Stop()
		p.startupTimer = nil
	}
	if p.bandwidth != nil {
		p.bandwidth.Flush()
	}
	p.mediaURI = ""
	p.eof.reset(false)
	p.videoRestoreGuard.reset()
	p.clearCropDetectStateLocked()
	p.audioDisconnectFired = false
	p.lastResolvedAudioDevice = ""
	p.lastAudioDevices = nil
	p.lastAudioDevCheck = time.Time{}
	_ = p.fn.execCommand(p.ctx, "stop")
}

func (p *Player) TogglePause() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return true
	}
	paused := p.getFlagLocked("pause")
	next := !paused
	p.setFlagLocked("pause", next)
	if paused && !next {
		_ = p.restoreVideoTrackLocked()
	}
	return next
}

func (p *Player) SetPaused(paused bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	wasPaused := p.getFlagLocked("pause")
	p.setFlagLocked("pause", paused)
	if wasPaused && !paused {
		_ = p.restoreVideoTrackLocked()
	}
}
