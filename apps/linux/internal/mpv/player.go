package mpv

import (
	"errors"
	"fmt"
	"runtime"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

// Track describes a single audio or subtitle track reported by libmpv.
type Track struct {
	ID       int64
	Type     string
	Title    string
	Lang     string
	Selected bool
}

// StateSnapshot captures live playback telemetry without locking GTK widgets.
type StateSnapshot struct {
	Loaded           bool
	Paused           bool
	Position         float64
	Duration         float64
	Volume           float64
	Speed            float64
	Loop             bool
	Mute             bool
	MediaURI         string
	LastErr          string
	EOF              bool
	Buffering        bool
	BufferPercent    int
	CacheSpeedBps    float64
	HasRenderedFrame bool
}

// EventOutcome reports end-of-file, load errors, or audio route/disconnect decisions observed from mpv_wait_event.
type EventOutcome struct {
	EOF             bool
	ErrorMsg        string
	AudioDeviceLost string
	AudioDeviceNew  string
	RouteChange     *coreabi.AudioRouteChangeResponse
	RouteRequest    *coreabi.AudioRouteChangeRequest
}

// Player wraps libmpv.so.2 with OpenGL (MPV_RENDER_API_TYPE_OPENGL) and automatic SW fallback (CGO_ENABLED=0).
type Player struct {
	mu                   sync.Mutex
	fn                   *apiFuncs
	lib                  uintptr
	ctx                  uintptr
	renderCtx            uintptr
	updateToken          uint64
	updateSlot           *renderUpdateSlot
	onRenderUpdate       func()
	useGL                bool
	glVendor             string
	glRenderer           string
	glVersion            string
	framesRendered       atomic.Uint64
	framesAtLoad         uint64
	width                int
	height               int
	frameBuf             []byte
	closed               bool
	mediaURI             string
	lastErr              string
	eof                  eofEdgeTracker
	bandwidth            *BandwidthMemoryStore
	privateSession       bool
	lastSpeedBps         float64
	loadGen              uint64
	startupWaitReleased  bool
	startupTimer         *time.Timer
	videoRestoreGuard    videoTrackRecoveryGuard
	selectedAudioDevice     string
	lastResolvedAudioDevice string
	lastAudioDevices        []AudioDevice
	audioDisconnectFired    bool
	lastAudioDevCheck       time.Time
	baseVideoFilter         string
	autoCropEnabled         bool
	applyCropAttached       bool
	cropFilter              *CropDetectStabilityFilter
	reparentURI             string
	reparentPos             float64
	reparentPaused          bool
	suppressVOErrorUntil    time.Time
}

type eofEdgeTracker struct {
	hit              bool
	awaitingFileLoad bool
}

func (t *eofEdgeTracker) reset(awaitingLoad bool) {
	t.hit = false
	t.awaitingFileLoad = awaitingLoad
}

func (t *eofEdgeTracker) onFileLoaded() {
	t.hit = false
	t.awaitingFileLoad = false
}

func (t *eofEdgeTracker) onEndFileEOF() bool {
	if t.hit {
		return false
	}
	t.hit = true
	t.awaitingFileLoad = false
	return true
}

func (t *eofEdgeTracker) onEOFReachedFlag(eofReached bool) bool {
	if !eofReached {
		t.hit = false
		t.awaitingFileLoad = false
		return false
	}
	if t.awaitingFileLoad || t.hit {
		return false
	}
	t.hit = true
	return true
}

// NewCore initializes libmpv without creating a render context yet (caller invokes InitGL or EnsureSW).
func NewCore(width, height int) (*Player, error) {
	if width <= 0 {
		width = 640
	}
	if height <= 0 {
		height = 360
	}
	fn, lib, err := openLibMPV()
	if err != nil {
		return nil, err
	}
	ctx := fn.create()
	if ctx == 0 {
		return nil, errors.New("mpv_create returned null")
	}

	// Safe defaults: vo=libmpv, non-Vulkan hwdec (avoids libvulkan loader SIGSEGV on concurrent multi-tile
	// GL contexts with hybrid Intel/NVIDIA ICDs) with automatic SW decode fallback, quiet terminal, PipeWire/Pulse audio.
	opts := [][2]string{
		{"vo", "libmpv"},
		{"hwdec", defaultLinuxHWDec},
		{"tone-mapping", "bt.2446a"},
		{"target-colorspace-hint", "yes"},
		{"hdr-compute-peak", "yes"},
		{"icc-profile-auto", "yes"},
		{"keep-open", "yes"},
		{"sid", "no"}, // Scena renders Rust-parsed subtitle overlay cleanly above video.
		{"osd-level", "0"},
		{"input-default-bindings", "no"},
		{"input-vo-keyboard", "no"},
		{"volume-max", "200"},
		{"audio-display", "no"},
		{"terminal", "no"},
		{"msg-level", "all=error"},
	}
	for _, opt := range opts {
		_ = fn.setOptionString(ctx, opt[0], opt[1])
	}
	if rc := fn.initialize(ctx); rc < 0 {
		fn.terminateDestroy(ctx)
		return nil, fmt.Errorf("mpv_initialize: %s (%d)", fn.errorString(rc), rc)
	}

	return &Player{
		fn:                fn,
		lib:               lib,
		ctx:               ctx,
		width:             width,
		height:            height,
		frameBuf:          make([]byte, width*height*4),
		bandwidth:         NewBandwidthMemoryStore(""),
		videoRestoreGuard: newVideoTrackRecoveryGuard(maxVideoTrackRestoreRetries),
		cropFilter:        NewCropDetectStabilityFilter(),
	}, nil
}

// SetBandwidthStore replaces the throughput memory store (nil disables recording).
func (p *Player) SetBandwidthStore(store *BandwidthMemoryStore) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.bandwidth = store
}

// SetPrivateSession prevents throughput samples from being recorded/persisted while private.
func (p *Player) SetPrivateSession(isPrivate bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.privateSession = isPrivate
}

// New creates a libmpv player with hwdec=auto-safe (automatic SW fallback), vo=libmpv, and SW render context.
func New(width, height int) (*Player, error) {
	p, err := NewCore(width, height)
	if err != nil {
		return nil, err
	}
	if err := p.EnsureSW(); err != nil {
		p.Close()
		return nil, err
	}
	return p, nil
}

// SetRenderUpdateCallback installs a thread-safe notification callback invoked when libmpv has a new frame.
// Callbacks fire from a libmpv thread and must only schedule work (never lock Player or call mpv APIs).
func (p *Player) SetRenderUpdateCallback(fn func()) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.onRenderUpdate = fn
	if p.updateSlot != nil {
		if fn == nil {
			p.updateSlot.fn.Store(nil)
		} else {
			cb := fn
			p.updateSlot.fn.Store(&cb)
		}
	}
}

func (p *Player) attachUpdateCallbackLocked(rctx uintptr) {
	p.detachUpdateCallbackLocked(0)
	slot := &renderUpdateSlot{}
	slot.active.Store(true)
	if p.onRenderUpdate != nil {
		cb := p.onRenderUpdate
		slot.fn.Store(&cb)
	}
	token := renderUpdateNextID.Add(1)
	renderUpdateRegistry.Store(token, slot)
	p.updateToken = token
	p.updateSlot = slot
	if p.fn != nil && p.fn.renderSetUpdateCB != nil && rctx != 0 {
		cbPtr := initRenderUpdateTrampoline()
		p.fn.renderSetUpdateCB(rctx, cbPtr, uintptr(token))
	}
}

func (p *Player) detachUpdateCallbackLocked(rctx uintptr) {
	if p.updateSlot != nil {
		p.updateSlot.active.Store(false)
		p.updateSlot.fn.Store(nil)
		p.updateSlot = nil
	}
	if p.updateToken != 0 {
		renderUpdateRegistry.Delete(p.updateToken)
		p.updateToken = 0
	}
	if p.fn != nil && p.fn.renderSetUpdateCB != nil && rctx != 0 {
		p.fn.renderSetUpdateCB(rctx, 0, 0)
	}
}

func (p *Player) destroyRenderContextLocked() {
	if p.renderCtx == 0 {
		p.detachUpdateCallbackLocked(0)
		p.useGL = false
		return
	}
	rctx := p.renderCtx
	p.detachUpdateCallbackLocked(rctx)
	p.fn.renderDestroy(rctx)
	p.renderCtx = 0
	p.useGL = false
}

// InitGL creates an MPV_RENDER_API_TYPE_OPENGL render context on the caller's current OpenGL context.
func (p *Player) InitGL() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.ctx == 0 {
		return errors.New("player closed")
	}
	if p.renderCtx != 0 && p.useGL {
		return nil
	}
	if err := loadGLLoader(); err != nil {
		return err
	}
	if p.renderCtx != 0 {
		p.destroyRenderContextLocked()
	}
	apiType := cStringBytes("opengl")
	initParams := mpvOpenGLInitParams{
		GetProcAddress:    glProcCB,
		GetProcAddressCtx: 0,
	}
	params := []renderParam{
		{Type: mpvRenderParamAPIType, Data: uintptr(unsafe.Pointer(&apiType[0]))},
		{Type: mpvRenderParamOpenGLInitParams, Data: uintptr(unsafe.Pointer(&initParams))},
		{Type: mpvRenderParamInvalid, Data: 0},
	}
	var rctx uintptr
	rc := p.fn.renderCreate(&rctx, p.ctx, &params[0])
	runtime.KeepAlive(apiType)
	runtime.KeepAlive(initParams)
	runtime.KeepAlive(params)
	if rc < 0 || rctx == 0 {
		return fmt.Errorf("mpv_render_context_create(opengl): %s (%d)", p.fn.errorString(rc), rc)
	}
	p.renderCtx = rctx
	p.useGL = true
	p.glVendor, p.glRenderer, p.glVersion = CurrentGLInfo()
	p.attachUpdateCallbackLocked(rctx)
	return nil
}

// EnsureSW initializes MPV_RENDER_API_TYPE_SW as a fallback when no GL context is available.
func (p *Player) EnsureSW() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.ctx == 0 {
		return errors.New("player closed")
	}
	if p.renderCtx != 0 && !p.useGL {
		return nil
	}
	if p.renderCtx != 0 {
		p.destroyRenderContextLocked()
	}
	apiType := cStringBytes("sw")
	params := []renderParam{
		{Type: mpvRenderParamAPIType, Data: uintptr(unsafe.Pointer(&apiType[0]))},
		{Type: mpvRenderParamInvalid, Data: 0},
	}
	var rctx uintptr
	rc := p.fn.renderCreate(&rctx, p.ctx, &params[0])
	runtime.KeepAlive(apiType)
	runtime.KeepAlive(params)
	if rc < 0 || rctx == 0 {
		return fmt.Errorf("mpv_render_context_create(sw): %s (%d)", p.fn.errorString(rc), rc)
	}
	p.renderCtx = rctx
	p.useGL = false
	p.glVendor, p.glRenderer, p.glVersion = "", "", ""
	p.attachUpdateCallbackLocked(rctx)
	return nil
}

// DestroyRenderContext releases the render context (e.g. during GtkGLArea unrealize) without closing mpv.
// Caller must make the OpenGL context current before calling when HasGL() is true.
func (p *Player) DestroyRenderContext() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed && p.ctx != 0 && p.mediaURI != "" {
		p.reparentURI = p.mediaURI
		p.reparentPos = p.getDoubleLocked("time-pos")
		p.reparentPaused = p.getFlagLocked("pause")
		p.suppressVOErrorUntil = time.Now().Add(3 * time.Second)
		p.setFlagLocked("pause", true)
	}
	p.destroyRenderContextLocked()
}

func (p *Player) HasGL() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.useGL && p.renderCtx != 0
}

// HasRenderContext reports whether an OpenGL or SW render context is currently active.
func (p *Player) HasRenderContext() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return !p.closed && p.renderCtx != 0
}

// RenderBackend returns the active render backend: "opengl", "sw", or "none".
func (p *Player) RenderBackend() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.renderCtx == 0 {
		return "none"
	}
	if p.useGL {
		return "opengl"
	}
	return "sw"
}

// GLInfo returns the captured GL vendor, renderer, and version strings from the realized context.
func (p *Player) GLInfo() (vendor, renderer, version string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.glVendor, p.glRenderer, p.glVersion
}

// FramesRendered returns the total number of frames successfully drawn via RenderGL or RenderFrame.
func (p *Player) FramesRendered() uint64 {
	return p.framesRendered.Load()
}

// HasPendingFrame reports whether libmpv's update callback signaled a pending frame without touching GL.
func (p *Player) HasPendingFrame() bool {
	p.mu.Lock()
	slot := p.updateSlot
	p.mu.Unlock()
	if slot == nil {
		return false
	}
	return slot.dirty.Load()
}

// NeedsRender calls mpv_render_context_update on the render thread (caller must have GL context current for OpenGL).
func (p *Player) NeedsRender() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.renderCtx == 0 {
		return false
	}
	if p.updateSlot != nil {
		p.updateSlot.dirty.Store(false)
	}
	return (p.fn.renderUpdate(p.renderCtx) & mpvRenderUpdateFrame) != 0
}

// RenderGL draws the current video frame directly into the specified OpenGL FBO.
// Must be invoked with the matching OpenGL/EGL context current on the calling thread.
func (p *Player) RenderGL(fbo int32, width, height int) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.renderCtx == 0 || !p.useGL || width <= 0 || height <= 0 {
		return false
	}
	if p.updateSlot != nil {
		p.updateSlot.dirty.Store(false)
	}
	flags := p.fn.renderUpdate(p.renderCtx)
	hasNewFrame := (flags & mpvRenderUpdateFrame) != 0
	target := mpvOpenGLFBO{FBO: fbo, W: int32(width), H: int32(height), InternalFormat: 0}
	flipY := int32(1)
	blockForTarget := int32(0)
	params := []renderParam{
		{Type: mpvRenderParamOpenGLFBO, Data: uintptr(unsafe.Pointer(&target))},
		{Type: mpvRenderParamFlipY, Data: uintptr(unsafe.Pointer(&flipY))},
		{Type: mpvRenderParamBlockForTargetTime, Data: uintptr(unsafe.Pointer(&blockForTarget))},
		{Type: mpvRenderParamInvalid, Data: 0},
	}
	rc := p.fn.renderRender(p.renderCtx, &params[0])
	// libmpv does not guarantee preserving GL_FRAMEBUFFER_BINDING (observed resetting 1 -> 0 on GLES 3.2).
	activeGLBindFramebuffer(fbo)
	runtime.KeepAlive(target)
	runtime.KeepAlive(flipY)
	runtime.KeepAlive(blockForTarget)
	runtime.KeepAlive(params)
	if rc < 0 {
		p.lastErr = fmt.Sprintf("mpv_render_context_render(opengl): %s (%d)", p.fn.errorString(rc), rc)
		return false
	}
	if p.fn.renderReportSwap != nil {
		p.fn.renderReportSwap(p.renderCtx)
	}
	if hasNewFrame {
		p.framesRendered.Add(1)
	}
	return true
}

// SetAudioFilter configures mpv's lavfi audio filter chain (used for 10-band EQ / Voice Clarity).
func (p *Player) SetAudioFilter(af string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed {
		p.setStringLocked("af", af)
	}
}

// SetABLoop configures A/B loop timestamps (pass -1 to clear either point).
func (p *Player) SetABLoop(aSec, bSec float64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	if aSec < 0 {
		p.setStringLocked("ab-loop-a", "no")
	} else {
		p.setDoubleLocked("ab-loop-a", aSec)
	}
	if bSec < 0 {
		p.setStringLocked("ab-loop-b", "no")
	} else {
		p.setDoubleLocked("ab-loop-b", bSec)
	}
}

func (p *Player) APIVersion() uint64 {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.fn == nil {
		return 0
	}
	return p.fn.clientAPIVersion()
}

func (p *Player) SetSize(width, height int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if width < 64 {
		width = 64
	}
	if height < 64 {
		height = 64
	}
	if width == p.width && height == p.height {
		return
	}
	p.width = width
	p.height = height
	p.frameBuf = make([]byte, width*height*4)
}

func (p *Player) Load(uriOrPath string) error {
	return p.LoadAt(uriOrPath, 0)
}

const mpvAPILoadfileIndex uint64 = (2 << 16) | 3 // mpv 0.38.0 (API 2.3) added loadfile index argument.

// loadFileCommandArgs builds version-compatible mpv loadfile command arguments across libmpv 0.37 (2.2) and >=0.38 (2.3+).
func loadFileCommandArgs(apiVersion uint64, uriOrPath string, startSec float64) []string {
	if startSec <= 0.05 {
		return []string{"loadfile", uriOrPath, "replace"}
	}
	startOpt := fmt.Sprintf("start=%.3f", startSec)
	if apiVersion >= mpvAPILoadfileIndex {
		return []string{"loadfile", uriOrPath, "replace", "-1", startOpt}
	}
	return []string{"loadfile", uriOrPath, "replace", startOpt}
}

// LoadAt opens media starting at startSec (when > 0) via libmpv loadfile options.
func (p *Player) LoadAt(uriOrPath string, startSec float64) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return errors.New("player closed")
	}
	p.lastErr = ""
	p.lastSpeedBps = 0
	p.framesAtLoad = p.framesRendered.Load()
	p.loadGen++
	gen := p.loadGen
	p.startupWaitReleased = false
	p.videoRestoreGuard.reset()
	p.clearCropDetectStateLocked()
	if p.autoCropEnabled {
		p.applyVideoFilterLocked()
	}
	p.audioDisconnectFired = false
	p.lastResolvedAudioDevice = ""
	p.lastAudioDevices = nil
	p.lastAudioDevCheck = time.Time{}
	if p.startupTimer != nil {
		p.startupTimer.Stop()
		p.startupTimer = nil
	}
	p.eof.reset(true)
	p.mediaURI = uriOrPath
	var estBps float64
	var hasEst bool
	isRemote := IsRemoteHTTPURI(uriOrPath)
	if p.bandwidth != nil && isRemote {
		estBps, hasEst = p.bandwidth.EstimatedBitrateBps(HostFromURI(uriOrPath), float64(time.Now().UnixNano())/1e9)
	}
	plan := ResolveStreamStartupPlan(uriOrPath, false, estBps, hasEst)
	for _, prop := range StartupMPVProperties(plan) {
		p.setStringLocked(prop[0], prop[1])
	}
	args := loadFileCommandArgs(p.fn.clientAPIVersion(), uriOrPath, startSec)
	if err := p.fn.execCommand(p.ctx, args...); err != nil {
		p.mediaURI = ""
		p.lastErr = err.Error()
		return err
	}
	if isRemote {
		p.startupTimer = time.AfterFunc(time.Duration(StartupWaitCapSeconds*float64(time.Second)), func() {
			p.releaseStartupBufferWait(gen)
		})
	}
	return nil
}

func (p *Player) SeekRelative(deltaSec float64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed {
		_ = p.fn.execCommand(p.ctx, "seek", fmt.Sprintf("%.2f", deltaSec), "relative")
	}
}

func (p *Player) SeekAbsolute(sec float64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed {
		if sec < 0 {
			sec = 0
		}
		_ = p.fn.execCommand(p.ctx, "seek", fmt.Sprintf("%.2f", sec), "absolute")
	}
}

func (p *Player) SetVolume(percent float64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	if percent < 0 {
		percent = 0
	}
	if percent > 200 {
		percent = 200
	}
	p.setDoubleLocked("volume", percent)
}

func (p *Player) SetMute(mute bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed {
		p.setFlagLocked("mute", mute)
	}
}

func (p *Player) SetSpeed(speed float64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	if speed < 0.25 {
		speed = 0.25
	}
	if speed > 4.0 {
		speed = 4.0
	}
	p.setDoubleLocked("speed", speed)
}

func (p *Player) SetLoop(loop bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	val := "no"
	if loop {
		val = "inf"
	}
	_ = p.fn.setOptionString(p.ctx, "loop-file", val)
	p.setStringLocked("loop-file", val)
}

func (p *Player) SetAudioTrack(id int64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed {
		p.setInt64Locked("aid", id)
	}
}

func (p *Player) SetSubtitleTrack(id int64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed {
		if id <= 0 {
			p.setStringLocked("sid", "no")
		} else {
			p.setInt64Locked("sid", id)
		}
	}
}

func (p *Player) TrackCount() int64 {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return 0
	}
	return p.getInt64Locked("track-list/count")
}

func (p *Player) Tracks() []Track {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return nil
	}
	count := p.getInt64Locked("track-list/count")
	out := make([]Track, 0, count)
	for i := int64(0); i < count && i < 64; i++ {
		prefix := fmt.Sprintf("track-list/%d", i)
		out = append(out, Track{
			ID:       p.getInt64Locked(prefix + "/id"),
			Type:     p.getStringLocked(prefix + "/type"),
			Title:    p.getStringLocked(prefix + "/title"),
			Lang:     p.getStringLocked(prefix + "/lang"),
			Selected: p.getFlagLocked(prefix + "/selected"),
		})
	}
	return out
}

func (p *Player) Snapshot() StateSnapshot {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return StateSnapshot{}
	}
	loopStr := p.getStringLocked("loop-file")
	buffering := false
	bufPct := 0
	cacheSpeedBps := 0.0
	if IsRemoteHTTPURI(p.mediaURI) {
		buffering = p.getFlagLocked("paused-for-cache")
		rawPct, hasPct := p.getInt64OKLocked("cache-buffering-state")
		if rawPct < 0 {
			rawPct = 0
		} else if rawPct > 100 {
			rawPct = 100
		}
		bufPct = int(rawPct)
		bytesPerSec := p.getInt64Locked("cache-speed")
		if bytesPerSec > 0 {
			cacheSpeedBps = float64(bytesPerSec) * 8.0
			if cacheSpeedBps != p.lastSpeedBps && ShouldRecordCacheSpeedSample(buffering, hasPct, bufPct, cacheSpeedBps) {
				p.lastSpeedBps = cacheSpeedBps
				if p.bandwidth != nil {
					p.bandwidth.RecordSample(
						HostFromURI(p.mediaURI),
						cacheSpeedBps,
						float64(time.Now().UnixNano())/1e9,
						p.privateSession,
					)
				}
			}
		}
	}
	hasRendered := p.framesRendered.Load() > p.framesAtLoad
	if hasRendered && !buffering && p.startupTimer != nil {
		p.startupTimer.Stop()
		p.startupTimer = nil
	}
	return StateSnapshot{
		Loaded:           p.mediaURI != "",
		Paused:           p.getFlagLocked("pause"),
		Position:         p.getDoubleLocked("time-pos"),
		Duration:         p.getDoubleLocked("duration"),
		Volume:           p.getDoubleLocked("volume"),
		Speed:            p.getDoubleLocked("speed"),
		Loop:             loopStr == "inf" || loopStr == "yes",
		Mute:             p.getFlagLocked("mute"),
		MediaURI:         p.mediaURI,
		LastErr:          p.lastErr,
		EOF:              p.eof.hit,
		Buffering:        buffering,
		BufferPercent:    bufPct,
		CacheSpeedBps:    cacheSpeedBps,
		HasRenderedFrame: hasRendered,
	}
}

// RenderFrame renders a new video frame via MPV_RENDER_API_TYPE_SW into RGBA bytes if updated (or force==true).
func (p *Player) RenderFrame(force bool) ([]byte, int, int, int, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.renderCtx == 0 {
		return nil, 0, 0, 0, false
	}
	flags := p.fn.renderUpdate(p.renderCtx)
	hasNewFrame := (flags & mpvRenderUpdateFrame) != 0
	if !force && !hasNewFrame {
		return nil, p.width, p.height, p.width * 4, false
	}

	w, h := p.width, p.height
	stride := w * 4
	if len(p.frameBuf) < stride*h {
		p.frameBuf = make([]byte, stride*h)
	}
	size := [2]int32{int32(w), int32(h)}
	swFmt := cStringBytes("rgba")
	cStride := uintptr(stride)
	params := []renderParam{
		{Type: mpvRenderParamSWSize, Data: uintptr(unsafe.Pointer(&size[0]))},
		{Type: mpvRenderParamSWFormat, Data: uintptr(unsafe.Pointer(&swFmt[0]))},
		{Type: mpvRenderParamSWStride, Data: uintptr(unsafe.Pointer(&cStride))},
		{Type: mpvRenderParamSWPointer, Data: uintptr(unsafe.Pointer(&p.frameBuf[0]))},
		{Type: mpvRenderParamInvalid, Data: 0},
	}
	rc := p.fn.renderRender(p.renderCtx, &params[0])
	runtime.KeepAlive(size)
	runtime.KeepAlive(swFmt)
	runtime.KeepAlive(cStride)
	runtime.KeepAlive(params)
	if rc < 0 {
		return nil, w, h, stride, false
	}
	if hasNewFrame {
		p.framesRendered.Add(1)
	}
	out := make([]byte, stride*h)
	copy(out, p.frameBuf)
	return out, w, h, stride, true
}

func (p *Player) HwdecCurrent() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.ctx == 0 {
		return "none"
	}
	hw := p.getStringLocked("hwdec-current")
	if hw == "" || hw == "no" {
		return "none"
	}
	return hw
}

func (p *Player) Close() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	p.closed = true
	p.loadGen++
	if p.startupTimer != nil {
		p.startupTimer.Stop()
		p.startupTimer = nil
	}
	if p.bandwidth != nil {
		p.bandwidth.Flush()
	}
	p.destroyRenderContextLocked()
	if p.ctx != 0 {
		p.fn.terminateDestroy(p.ctx)
		p.ctx = 0
	}
}

func (p *Player) getFlagLocked(name string) bool {
	var v int32
	if p.fn.getProperty(p.ctx, name, mpvFormatFlag, unsafe.Pointer(&v)) < 0 {
		return false
	}
	return v != 0
}

func (p *Player) setFlagLocked(name string, val bool) {
	var v int32
	if val {
		v = 1
	}
	_ = p.fn.setProperty(p.ctx, name, mpvFormatFlag, unsafe.Pointer(&v))
}

func (p *Player) getInt64Locked(name string) int64 {
	v, _ := p.getInt64OKLocked(name)
	return v
}

func (p *Player) getInt64OKLocked(name string) (int64, bool) {
	var v int64
	if p.fn.getProperty(p.ctx, name, mpvFormatInt64, unsafe.Pointer(&v)) < 0 {
		return 0, false
	}
	return v, true
}

func (p *Player) setInt64Locked(name string, val int64) {
	_ = p.fn.setProperty(p.ctx, name, mpvFormatInt64, unsafe.Pointer(&val))
}

func (p *Player) getDoubleLocked(name string) float64 {
	var v float64
	if p.fn.getProperty(p.ctx, name, mpvFormatDouble, unsafe.Pointer(&v)) < 0 {
		return 0
	}
	return v
}

func (p *Player) setDoubleLocked(name string, val float64) {
	_ = p.fn.setProperty(p.ctx, name, mpvFormatDouble, unsafe.Pointer(&val))
}

func (p *Player) getStringLocked(name string) string {
	ptr := p.fn.getPropertyStr(p.ctx, name)
	if ptr == 0 {
		return ""
	}
	defer p.fn.free(ptr)
	return goStringFromCPtr(ptr)
}

func (p *Player) setStringLocked(name, val string) {
	b := cStringBytes(val)
	ptr := uintptr(unsafe.Pointer(&b[0]))
	_ = p.fn.setProperty(p.ctx, name, mpvFormatString, unsafe.Pointer(&ptr))
	runtime.KeepAlive(b)
}
