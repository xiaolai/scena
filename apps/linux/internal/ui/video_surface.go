package ui

import (
	"fmt"
	"os"
	"strings"
	"sync/atomic"
	"time"

	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
)

type videoRenderState int

const (
	videoStateGLPending videoRenderState = iota
	videoStateGLActive
	videoStateSWFallback
)

// videoSurfaceSM holds the pure, toolkit-free render backend state machine for VideoSurface.
type videoSurfaceSM struct {
	state             videoRenderState
	forceSW           bool
	glRealized        bool
	needsInitial      bool
	needsVideoRestore bool
	hasPendingLoad    bool
	pendingURI        string
	pendingStartSec   float64
	swReason          string
}

func newVideoSurfaceSM(forceSW bool) videoSurfaceSM {
	if forceSW {
		return videoSurfaceSM{state: videoStateSWFallback, forceSW: true, swReason: "SCENA_FORCE_SW_RENDER=1"}
	}
	return videoSurfaceSM{state: videoStateGLPending}
}

func (sm *videoSurfaceSM) backendLabel() string {
	switch sm.state {
	case videoStateGLActive:
		return "opengl"
	case videoStateSWFallback:
		return "sw"
	default:
		return "pending"
	}
}

func (sm *videoSurfaceSM) queueLoad(uri string, startSec float64) {
	sm.hasPendingLoad = uri != ""
	sm.pendingURI = uri
	sm.pendingStartSec = startSec
	// A fresh pending load supersedes restoring any previously unloaded stream.
	sm.needsVideoRestore = false
}

func (sm *videoSurfaceSM) takePendingLoad() (uri string, startSec float64, ok bool) {
	if !sm.hasPendingLoad || sm.pendingURI == "" {
		return "", 0, false
	}
	uri, startSec = sm.pendingURI, sm.pendingStartSec
	sm.hasPendingLoad = false
	sm.pendingURI = ""
	sm.pendingStartSec = 0
	return uri, startSec, true
}

func (sm *videoSurfaceSM) clearPendingLoad() {
	sm.hasPendingLoad = false
	sm.pendingURI = ""
	sm.pendingStartSec = 0
	sm.needsVideoRestore = false
}

// shouldFallbackOnPresent returns false while glPending so early timer ticks NEVER destroy the GL path
// before GtkGLArea emits realize.
func (sm *videoSurfaceSM) onPresent(force bool) (queueGL bool, renderSW bool) {
	switch sm.state {
	case videoStateGLActive:
		return true, false
	case videoStateSWFallback:
		return false, true
	default:
		if force {
			sm.needsInitial = true
		}
		return false, false
	}
}

func (sm *videoSurfaceSM) onRealizeStart() bool {
	sm.glRealized = true
	return !sm.forceSW && sm.state != videoStateSWFallback
}

func (sm *videoSurfaceSM) onGLReady() (queueNow bool) {
	sm.state = videoStateGLActive
	sm.swReason = ""
	queueNow = sm.needsInitial
	sm.needsInitial = false
	return queueNow
}

func (sm *videoSurfaceSM) onGLFailed(reason string) {
	sm.state = videoStateSWFallback
	sm.swReason = reason
	sm.needsInitial = false
}

func (sm *videoSurfaceSM) onUnrealize() (hadGL bool) {
	hadGL = sm.state == videoStateGLActive
	sm.glRealized = false
	if !sm.forceSW && sm.state == videoStateGLActive {
		// Return to glPending so a temporary unmap/remap or reparent can re-realize GL cleanly.
		sm.state = videoStateGLPending
	}
	return hadGL
}

func (sm *videoSurfaceSM) onUnrealizeWithMedia(hasLoadedMedia bool) (hadGL bool) {
	hadGL = sm.onUnrealize()
	if hadGL && hasLoadedMedia && !sm.hasPendingLoad {
		sm.needsVideoRestore = true
	}
	return hadGL
}

func (sm *videoSurfaceSM) takeVideoRestore() bool {
	if !sm.needsVideoRestore {
		return false
	}
	sm.needsVideoRestore = false
	return true
}

func (sm *videoSurfaceSM) onDetachPlayer() (hadGL bool) {
	hadGL = sm.state == videoStateGLActive
	sm.clearPendingLoad()
	if !sm.forceSW && sm.state == videoStateGLActive {
		sm.state = videoStateGLPending
	}
	return hadGL
}

func cinemaStageSubtitle(backend, hwdec string) string {
	return cinemaStageSubtitleWithColor(backend, hwdec, mpv.VideoColorParams{})
}

func cinemaStageSubtitleWithColor(backend, hwdec string, color mpv.VideoColorParams) string {
	switch backend {
	case "opengl", "sw":
	default:
		backend = "pending"
	}
	if hwdec == "" || hwdec == "no" {
		hwdec = "none"
	}
	base := fmt.Sprintf("libmpv · %s · hwdec=%s", backend, hwdec)
	if !color.IsHDR {
		return base
	}
	g := strings.ToLower(strings.TrimSpace(color.Gamma))
	p := strings.ToLower(strings.TrimSpace(color.Primaries))
	switch {
	case g != "" && p != "":
		return fmt.Sprintf("%s · HDR (%s/%s)", base, g, p)
	case g != "":
		return fmt.Sprintf("%s · HDR (%s)", base, g)
	case p != "":
		return fmt.Sprintf("%s · HDR (%s)", base, p)
	default:
		return base + " · HDR"
	}
}

// VideoSurface provides a GPU-accelerated GtkGLArea path for libmpv (MPV_RENDER_API_TYPE_OPENGL)
// with automatic fallback to MPV_RENDER_API_TYPE_SW (GtkPicture + GdkMemoryTexture) when GL is unavailable.
type VideoSurface struct {
	Stack          *gtk.Stack
	GLArea         *gtk.GLArea
	Picture        *gtk.Picture
	Label          string
	OnStateChanged func(backend string)
	// OnPreviewFrame receives a live GdkMemoryTexture on the GTK main thread (valid for the call;
	// receivers must SetPaintable/Ref it before return) while SetPreviewActive(true) is set.
	OnPreviewFrame func(tex *gdk.MemoryTexture)

	player            *mpv.Player
	sm                videoSurfaceSM
	glAPI             string
	lastLoggedFrm     uint64
	glActiveAtomic    atomic.Bool
	previewActive     atomic.Bool
	lastPreviewReadNs atomic.Int64
	renderQueued      atomic.Bool
	closed            atomic.Bool
	enqueueIdle    func()
	onIdleRender   glib.SourceFunc
	onRealize      func(gtk.Widget)
	onUnreal       func(gtk.Widget)
	onRender       func(gtk.GLArea, uintptr) bool
}

// NewVideoSurface binds a libmpv player (or nil for lazy slot attachment) to GtkGLArea + fallback GtkPicture.
func NewVideoSurface(p *mpv.Player) *VideoSurface {
	return NewLabeledVideoSurface("video", p)
}

// NewLabeledVideoSurface constructs a VideoSurface tagged with a diagnostic label for telemetry logs.
func NewLabeledVideoSurface(label string, p *mpv.Player) *VideoSurface {
	forceSW := os.Getenv("SCENA_FORCE_SW_RENDER") == "1"
	vs := &VideoSurface{
		Label:  label,
		player: p,
		sm:     newVideoSurfaceSM(forceSW),
	}
	vs.onIdleRender = func(_ uintptr) bool {
		vs.renderQueued.Store(false)
		if vs.closed.Load() || vs.sm.state != videoStateGLActive || vs.GLArea == nil {
			return false
		}
		vs.GLArea.QueueRender()
		return false
	}

	stack := gtk.NewStack()
	stack.SetVexpand(true)
	stack.SetHexpand(true)
	vs.Stack = stack

	pic := gtk.NewPicture()
	pic.SetCanShrink(true)
	pic.SetHexpand(true)
	pic.SetVexpand(true)
	pic.SetContentFit(gtk.ContentFitContainValue)
	vs.Picture = pic

	if !forceSW {
		glArea := gtk.NewGLArea()
		glArea.SetAutoRender(false)
		glArea.SetHasDepthBuffer(false)
		glArea.SetHasStencilBuffer(false)
		glArea.SetHexpand(true)
		glArea.SetVexpand(true)
		vs.GLArea = glArea

		vs.onRealize = func(_ gtk.Widget) {
			if vs.closed.Load() || vs.GLArea == nil {
				return
			}
			if !vs.sm.onRealizeStart() {
				return
			}
			if vs.player == nil {
				// Record GL capability cleanly; SetPlayer will call tryInitGL when media attaches.
				vs.GLArea.MakeCurrent()
				if glErr := vs.GLArea.GetError(); glErr != nil {
					vs.enableSWFallback("glarea_error=" + glErr.MessageGo())
					return
				}
				vs.glAPI = detectGLAPI(vs.GLArea)
				fmt.Fprintf(os.Stderr, "scena video surface ready: slot=%s renderBackend=pending glApi=%s\n", vs.Label, vs.glAPI)
				return
			}
			vs.tryInitGL()
		}
		vs.onUnreal = func(_ gtk.Widget) {
			hasMedia := vs.player != nil && vs.player.Snapshot().Loaded
			// Clear atomic gate BEFORE freeing GL context so libmpv's update thread stops scheduling immediately.
			vs.glActiveAtomic.Store(false)
			hadGL := vs.sm.onUnrealizeWithMedia(hasMedia)
			if hadGL && vs.player != nil {
				if vs.GLArea != nil {
					vs.GLArea.MakeCurrent()
				}
				vs.player.SetRenderUpdateCallback(nil)
				vs.player.DestroyRenderContext()
				fmt.Fprintf(os.Stderr, "scena video surface unrealized: slot=%s restorePending=%v\n", vs.Label, vs.sm.needsVideoRestore)
				vs.notifyStateChanged()
			}
		}
		vs.onRender = func(area gtk.GLArea, _ uintptr) bool {
			if vs.closed.Load() || vs.sm.state != videoStateGLActive || vs.player == nil {
				return false
			}
			scale := int(area.GetScaleFactor())
			if scale < 1 {
				scale = 1
			}
			w := int(area.GetWidth()) * scale
			h := int(area.GetHeight()) * scale
			fbo := mpv.CurrentGLFramebuffer()
			if w <= 0 || h <= 0 {
				return false
			}
			ok := vs.player.RenderGL(fbo, w, h)
			if ok && vs.previewActive.Load() && vs.OnPreviewFrame != nil {
				now := time.Now().UnixNano()
				if now-vs.lastPreviewReadNs.Load() >= 66_000_000 {
					vs.lastPreviewReadNs.Store(now)
					if rgba, stride, readOK := mpv.ReadGLFrameRGBA(w, h); readOK && len(rgba) > 0 {
						pBytes := glib.NewBytes(rgba, uint(len(rgba)))
						pTex := gdk.NewMemoryTexture(int32(w), int32(h), gdk.MemoryR8g8b8a8Value, pBytes, uint(stride))
						vs.OnPreviewFrame(pTex)
						pTex.Unref()
						pBytes.Unref()
					}
				}
			}
			frames := vs.player.FramesRendered()
			if ok && (frames == 1 || frames == 10 || frames == 60 || frames%120 == 0) && frames != vs.lastLoggedFrm {
				vs.lastLoggedFrm = frames
				vendor, renderer, version := vs.player.GLInfo()
				vx, vy, vw, vh := mpv.CurrentGLViewport()
				fmt.Fprintf(os.Stderr,
					"scena video telemetry: slot=%s renderBackend=%s glApi=%s glVendor=%q glRenderer=%q glVersion=%q framesRendered=%d fbo=%d size=%dx%d scale=%d viewport=%d,%d,%dx%d\n",
					vs.Label, vs.RenderBackend(), vs.glAPI, vendor, renderer, version, frames, fbo, w, h, scale, vx, vy, vw, vh,
				)
			}
			return ok
		}

		glArea.ConnectRealize(&vs.onRealize)
		glArea.ConnectUnrealize(&vs.onUnreal)
		glArea.ConnectRender(&vs.onRender)
		stack.AddNamed(&glArea.Widget, "gl")
	}

	stack.AddNamed(&pic.Widget, "sw")
	if forceSW {
		vs.enableSWFallback("SCENA_FORCE_SW_RENDER=1")
	} else {
		stack.SetVisibleChildName("gl")
	}
	return vs
}

func detectGLAPI(area *gtk.GLArea) string {
	if area == nil {
		return "unknown"
	}
	switch area.GetApi() {
	case gdk.GlApiGlesValue:
		mpv.SetGLAPIPreference(true)
		return "gles"
	case gdk.GlApiGlValue:
		mpv.SetGLAPIPreference(false)
		return "gl"
	default:
		if area.GetUseEs() {
			mpv.SetGLAPIPreference(true)
			return "gles"
		}
		return "unknown"
	}
}

// scheduleGLRender runs on libmpv's background thread and MUST only touch atomics (zero vs.sm / vs.GLArea reads).
func (vs *VideoSurface) scheduleGLRender() {
	if vs.closed.Load() || !vs.glActiveAtomic.Load() {
		return
	}
	if vs.renderQueued.CompareAndSwap(false, true) {
		if vs.enqueueIdle != nil {
			vs.enqueueIdle()
		} else {
			glib.IdleAdd(&vs.onIdleRender, 0)
		}
	}
}

func (vs *VideoSurface) flushPendingLoadOrRestore() {
	if vs.player == nil || !vs.player.HasRenderContext() {
		return
	}
	if uri, startSec, ok := vs.sm.takePendingLoad(); ok {
		if err := vs.player.LoadAt(uri, startSec); err != nil {
			fmt.Fprintf(os.Stderr, "scena video pending load failed: slot=%s err=%q\n", vs.Label, err.Error())
		}
		return
	}
	if vs.sm.takeVideoRestore() {
		if err := vs.player.RestoreVideoTrack(); err != nil {
			fmt.Fprintf(os.Stderr, "scena video restore failed: slot=%s err=%q\n", vs.Label, err.Error())
		} else {
			fmt.Fprintf(os.Stderr, "scena video surface restored: slot=%s renderBackend=%s\n", vs.Label, vs.RenderBackend())
		}
	}
}

// LoadWhenReady queues media loading until a render context exists (InitGL or EnsureSW),
// honoring libmpv render.h lifecycle requirements.
func (vs *VideoSurface) LoadWhenReady(uri string, startSec float64) error {
	if vs.closed.Load() {
		return nil
	}
	if vs.player == nil || !vs.player.HasRenderContext() {
		vs.sm.queueLoad(uri, startSec)
		return nil
	}
	vs.sm.clearPendingLoad()
	return vs.player.LoadAt(uri, startSec)
}

func (vs *VideoSurface) tryInitGL() {
	if vs.player == nil || vs.GLArea == nil || vs.sm.state == videoStateGLActive {
		return
	}
	vs.GLArea.MakeCurrent()
	if glErr := vs.GLArea.GetError(); glErr != nil {
		vs.enableSWFallback("glarea_error=" + glErr.MessageGo())
		return
	}
	vs.glAPI = detectGLAPI(vs.GLArea)
	vs.player.SetRenderUpdateCallback(vs.scheduleGLRender)
	if err := vs.player.InitGL(); err != nil {
		vs.player.SetRenderUpdateCallback(nil)
		vs.enableSWFallback("init_gl_error=" + err.Error())
		return
	}
	vs.sm.onGLReady()
	vs.glActiveAtomic.Store(true)
	vs.lastLoggedFrm = 0
	vendor, renderer, version := vs.player.GLInfo()
	fmt.Fprintf(os.Stderr,
		"scena video surface realized: slot=%s renderBackend=opengl glApi=%s glVendor=%q glRenderer=%q glVersion=%q\n",
		vs.Label, vs.glAPI, vendor, renderer, version,
	)
	vs.Stack.SetVisibleChildName("gl")
	vs.flushPendingLoadOrRestore()
	vs.notifyStateChanged()
	vs.GLArea.QueueRender()
}

// SetPlayer attaches or detaches a libmpv player cleanly across lazy Video Wall slots.
func (vs *VideoSurface) SetPlayer(p *mpv.Player) {
	if vs.closed.Load() {
		return
	}
	if vs.player == p {
		return
	}
	old := vs.player
	vs.glActiveAtomic.Store(false)
	hadGL := vs.sm.onDetachPlayer()
	if old != nil {
		old.SetRenderUpdateCallback(nil)
		if hadGL && vs.GLArea != nil {
			vs.GLArea.MakeCurrent()
		}
		if hadGL || old.RenderBackend() == "sw" {
			old.DestroyRenderContext()
		}
	}
	vs.player = p
	vs.lastLoggedFrm = 0
	if p == nil {
		vs.Clear()
		vs.notifyStateChanged()
		return
	}
	// Transferring a player with active loaded media destroyed its prior render context;
	// mark video restore so the destination surface re-enables the video track on init.
	if !vs.sm.hasPendingLoad && p.Snapshot().Loaded {
		vs.sm.needsVideoRestore = true
	}
	if vs.sm.state == videoStateSWFallback {
		_ = p.EnsureSW()
		vs.Stack.SetVisibleChildName("sw")
		vs.flushPendingLoadOrRestore()
		vs.notifyStateChanged()
		return
	}
	if vs.GLArea != nil && (vs.sm.glRealized || vs.GLArea.GetRealized()) {
		vs.tryInitGL()
		return
	}
	vs.Stack.SetVisibleChildName("gl")
	vs.notifyStateChanged()
}

// ForceSWFallback explicitly transitions to MPV_RENDER_API_TYPE_SW (e.g. headless snapshot tooling).
func (vs *VideoSurface) ForceSWFallback(reason string) {
	if reason == "" {
		reason = "explicit"
	}
	vs.sm.forceSW = true
	vs.enableSWFallback(reason)
}

func (vs *VideoSurface) enableSWFallback(reason string) {
	vs.glActiveAtomic.Store(false)
	vs.sm.onGLFailed(reason)
	if vs.player != nil {
		vs.player.SetRenderUpdateCallback(nil)
		_ = vs.player.EnsureSW()
	}
	if vs.Stack != nil {
		vs.Stack.SetVisibleChildName("sw")
	}
	fmt.Fprintf(os.Stderr, "scena video surface fallback: slot=%s renderBackend=sw reason=%q\n", vs.Label, reason)
	vs.flushPendingLoadOrRestore()
	vs.notifyStateChanged()
}

func (vs *VideoSurface) notifyStateChanged() {
	if vs.OnStateChanged != nil {
		vs.OnStateChanged(vs.RenderBackend())
	}
}

// Present triggers either a GPU QueueRender or software GdkMemoryTexture upload cleanly.
// While glPending, Present returns without falling back to SW.
func (vs *VideoSurface) Present(force bool) {
	if vs.player == nil || vs.closed.Load() {
		return
	}
	queueGL, renderSW := vs.sm.onPresent(force)
	if queueGL {
		if vs.GLArea != nil && (force || vs.player.HasPendingFrame()) {
			vs.GLArea.QueueRender()
		}
		return
	}
	if !renderSW {
		return
	}
	rgba, w, h, stride, ok := vs.player.RenderFrame(force)
	if !ok || len(rgba) == 0 || w <= 0 || h <= 0 {
		return
	}
	bytes := glib.NewBytes(rgba, uint(len(rgba)))
	tex := gdk.NewMemoryTexture(int32(w), int32(h), gdk.MemoryR8g8b8a8Value, bytes, uint(stride))
	vs.Picture.SetPaintable(tex)
	if vs.previewActive.Load() && vs.OnPreviewFrame != nil {
		vs.OnPreviewFrame(tex)
	}
	tex.Unref()
	bytes.Unref()
	frames := vs.player.FramesRendered()
	if frames == 1 || frames == 60 || frames%120 == 0 {
		fmt.Fprintf(os.Stderr,
			"scena video telemetry: slot=%s renderBackend=sw framesRendered=%d size=%dx%d\n",
			vs.Label, frames, w, h,
		)
	}
}

// RenderBackend returns the honest active backend: "opengl", "sw", or "pending".
func (vs *VideoSurface) RenderBackend() string {
	if vs.sm.state == videoStateGLActive && vs.player != nil && vs.player.HasGL() {
		return "opengl"
	}
	if vs.sm.state == videoStateSWFallback {
		return "sw"
	}
	return "pending"
}

func (vs *VideoSurface) IsGLActive() bool {
	return vs.RenderBackend() == "opengl"
}

// SetPreviewActive enables or disables live preview frame forwarding (e.g. for detached mini-player).
func (vs *VideoSurface) SetPreviewActive(active bool) {
	if vs == nil {
		return
	}
	vs.previewActive.Store(active)
	if !active {
		vs.lastPreviewReadNs.Store(0)
	}
}

func (vs *VideoSurface) Clear() {
	if vs.Picture != nil {
		var empty *gdk.MemoryTexture
		vs.Picture.SetPaintable(empty)
	}
}

// Close detaches update callbacks and releases any active GL render context safely before player.Close().
func (vs *VideoSurface) Close() {
	vs.closed.Store(true)
	vs.glActiveAtomic.Store(false)
	if vs.player != nil {
		vs.player.SetRenderUpdateCallback(nil)
		if vs.sm.state == videoStateGLActive && vs.GLArea != nil {
			vs.GLArea.MakeCurrent()
			vs.player.DestroyRenderContext()
		}
		vs.player = nil
	}
	vs.sm.onUnrealize()
}
