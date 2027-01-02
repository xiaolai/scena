package ui

import (
	"sync"
	"sync/atomic"
	"testing"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
)

func TestVideoSurfaceSMPendingNeverFallsBackEarly(t *testing.T) {
	sm := newVideoSurfaceSM(false)
	if sm.state != videoStateGLPending || sm.backendLabel() != "pending" {
		t.Fatalf("expected initial glPending/pending, got state=%d label=%q", sm.state, sm.backendLabel())
	}
	// Repeated Present ticks before GtkGLArea realize MUST NOT fall back to SW!
	if qGL, rSW := sm.onPresent(false); qGL || rSW {
		t.Fatalf("expected (false,false) on Present(false) while glPending, got (%v,%v)", qGL, rSW)
	}
	if qGL, rSW := sm.onPresent(true); qGL || rSW {
		t.Fatalf("expected (false,false) on Present(true) while glPending, got (%v,%v)", qGL, rSW)
	}
	if sm.state != videoStateGLPending || !sm.needsInitial {
		t.Fatalf("expected glPending with needsInitial=true, got state=%d needsInitial=%v", sm.state, sm.needsInitial)
	}

	// Realize succeeds -> transitions cleanly to glActive and signals immediate initial render.
	if !sm.onRealizeStart() {
		t.Fatal("expected onRealizeStart=true when not forceSW")
	}
	if !sm.onGLReady() {
		t.Fatal("expected onGLReady to report queued initial render")
	}
	if sm.state != videoStateGLActive || sm.backendLabel() != "opengl" {
		t.Fatalf("expected glActive/opengl, got state=%d label=%q", sm.state, sm.backendLabel())
	}
	if qGL, rSW := sm.onPresent(false); !qGL || rSW {
		t.Fatalf("expected (true,false) on Present while glActive, got (%v,%v)", qGL, rSW)
	}

	// Unrealize resets back to glPending so remap can re-realize GL cleanly.
	if !sm.onUnrealize() {
		t.Fatal("expected onUnrealize to report hadGL=true")
	}
	if sm.state != videoStateGLPending || sm.glRealized {
		t.Fatalf("expected glPending with glRealized=false after unrealize, got state=%d realized=%v", sm.state, sm.glRealized)
	}
}

func TestVideoSurfaceSMForceSWAndFailureFallback(t *testing.T) {
	// Explicit SCENA_FORCE_SW_RENDER=1 starts in swFallback immediately.
	forced := newVideoSurfaceSM(true)
	if forced.state != videoStateSWFallback || forced.backendLabel() != "sw" {
		t.Fatalf("expected initial swFallback/sw, got state=%d label=%q", forced.state, forced.backendLabel())
	}
	if forced.onRealizeStart() {
		t.Fatal("forceSW must never attempt GL realization")
	}
	if qGL, rSW := forced.onPresent(false); qGL || !rSW {
		t.Fatalf("expected (false,true) on Present in swFallback, got (%v,%v)", qGL, rSW)
	}

	// GL realization error transitions glPending -> swFallback honestly.
	sm := newVideoSurfaceSM(false)
	sm.onRealizeStart()
	sm.onGLFailed("init_gl_error=no context")
	if sm.state != videoStateSWFallback || sm.backendLabel() != "sw" || sm.swReason != "init_gl_error=no context" {
		t.Fatalf("unexpected fallback state: %+v", sm)
	}
	if qGL, rSW := sm.onPresent(false); qGL || !rSW {
		t.Fatalf("expected (false,true) after GL failure fallback, got (%v,%v)", qGL, rSW)
	}
}

func TestVideoSurfaceSMDetachPlayerAndCinemaSubtitle(t *testing.T) {
	sm := newVideoSurfaceSM(false)
	sm.onRealizeStart()
	sm.onGLReady()
	if !sm.onDetachPlayer() {
		t.Fatal("expected hadGL=true when detaching active player")
	}
	if sm.state != videoStateGLPending || !sm.glRealized {
		t.Fatalf("expected glPending while remaining realized after player detach, got %+v", sm)
	}
	if got := cinemaStageSubtitle("opengl", "vaapi"); got != "libmpv · opengl · hwdec=vaapi" {
		t.Fatalf("unexpected opengl subtitle: %q", got)
	}
	if got := cinemaStageSubtitle("sw", "nvdec"); got != "libmpv · sw · hwdec=nvdec" {
		t.Fatalf("unexpected sw subtitle: %q", got)
	}
	if got := cinemaStageSubtitle("pending", ""); got != "libmpv · pending · hwdec=none" {
		t.Fatalf("unexpected pending subtitle: %q", got)
	}
	if got := cinemaStageSubtitle("opengl", "no"); got != "libmpv · opengl · hwdec=none" {
		t.Fatalf("unexpected no-hwdec subtitle: %q", got)
	}
}

func TestVideoSurfaceSMPendingLoadAndUnrealizeRestore(t *testing.T) {
	sm := newVideoSurfaceSM(false)
	// Queue load before renderer exists -> must stay pending until InitGL/EnsureSW succeeds.
	sm.queueLoad("/tmp/demo.mp4", 12.5)
	if !sm.hasPendingLoad || sm.pendingURI != "/tmp/demo.mp4" || sm.pendingStartSec != 12.5 {
		t.Fatalf("unexpected pending load state: %+v", sm)
	}
	sm.onRealizeStart()
	sm.onGLReady()
	uri, start, ok := sm.takePendingLoad()
	if !ok || uri != "/tmp/demo.mp4" || start != 12.5 {
		t.Fatalf("expected pending load popped on ready, got (%q, %.1f, %v)", uri, start, ok)
	}
	if _, _, ok := sm.takePendingLoad(); ok {
		t.Fatal("pending load must only pop once")
	}

	// Unrealize while media is loaded -> marks needsVideoRestore for re-realize.
	if !sm.onUnrealizeWithMedia(true) {
		t.Fatal("expected hadGL=true on unrealize from glActive")
	}
	if !sm.takeVideoRestore() {
		t.Fatal("expected needsVideoRestore=true after unrealizing active media")
	}
	if sm.takeVideoRestore() {
		t.Fatal("needsVideoRestore must clear after taking")
	}

	// Unrealize without loaded media -> must not trigger spurious restore.
	sm.onRealizeStart()
	sm.onGLReady()
	sm.onUnrealizeWithMedia(false)
	if sm.takeVideoRestore() {
		t.Fatal("must not set needsVideoRestore without loaded media")
	}

	// Fresh queued load supersedes any pending restore; detach clears pending state.
	sm.onRealizeStart()
	sm.onGLReady()
	sm.onUnrealizeWithMedia(true)
	sm.queueLoad("/tmp/next.mp4", 0)
	if sm.takeVideoRestore() {
		t.Fatal("fresh pending load must supersede needsVideoRestore")
	}
	sm.onDetachPlayer()
	if _, _, ok := sm.takePendingLoad(); ok {
		t.Fatal("detach must clear stale pending load")
	}
}

func TestVideoSurfaceScheduleGLRenderAtomicRaceFree(t *testing.T) {
	var enqueued atomic.Int64
	vs := &VideoSurface{}
	vs.enqueueIdle = func() {
		enqueued.Add(1)
		vs.renderQueued.Store(false)
	}
	vs.glActiveAtomic.Store(true)
	// Guarantee at least one active enqueue before concurrent toggle/close begins (zero scheduler flakiness).
	vs.scheduleGLRender()
	if enqueued.Load() != 1 {
		t.Fatalf("expected initial enqueue=1 while active, got %d", enqueued.Load())
	}

	var wg sync.WaitGroup
	// Simulate concurrent libmpv update callbacks while GTK thread toggles glActiveAtomic/closed.
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < 2000; j++ {
				vs.scheduleGLRender()
			}
		}()
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		for j := 0; j < 1000; j++ {
			vs.glActiveAtomic.Store(j%2 == 0)
			vs.sm.onUnrealize()
			vs.sm.onGLReady()
		}
		vs.glActiveAtomic.Store(false)
		vs.closed.Store(true)
	}()
	wg.Wait()
}

func TestCinemaSubtitleHDRAndMiniPlayerVideoMode(t *testing.T) {
	if got := cinemaStageSubtitleWithColor("opengl", "vaapi", mpv.VideoColorParams{Primaries: "bt.2020", Gamma: "pq", IsHDR: true}); got != "libmpv · opengl · hwdec=vaapi · HDR (pq/bt.2020)" {
		t.Fatalf("unexpected HDR PQ subtitle: %q", got)
	}
	if got := cinemaStageSubtitleWithColor("opengl", "nvdec", mpv.VideoColorParams{Gamma: "hlg", IsHDR: true}); got != "libmpv · opengl · hwdec=nvdec · HDR (hlg)" {
		t.Fatalf("unexpected HDR HLG subtitle: %q", got)
	}
	if got := cinemaStageSubtitleWithColor("sw", "none", mpv.VideoColorParams{Primaries: "bt.2020", IsHDR: true}); got != "libmpv · sw · hwdec=none · HDR (bt.2020)" {
		t.Fatalf("unexpected HDR bt.2020 subtitle: %q", got)
	}
	if got := cinemaStageSubtitleWithColor("opengl", "vaapi", mpv.VideoColorParams{Primaries: "bt.709", Gamma: "bt.1886", IsHDR: false}); got != "libmpv · opengl · hwdec=vaapi" {
		t.Fatalf("unexpected SDR subtitle: %q", got)
	}

	if !miniPlayerShowsVideo("/movies/demo.mp4") {
		t.Fatal("expected mp4 to show video preview")
	}
	if !miniPlayerShowsVideo("https://example.com/live.m3u8") {
		t.Fatal("expected m3u8 stream to show video preview")
	}
	if miniPlayerShowsVideo("/music/track.mp3") || miniPlayerShowsVideo("/music/album.flac") || miniPlayerShowsVideo("") {
		t.Fatal("expected audio-only/empty URIs to fall back to compact audio mini-player layout")
	}
}

func TestWebChannelBackgroundAudioAndPoolCap(t *testing.T) {
	k := openTestKernelForUI(t)
	prev := coreabi.Shared()
	coreabi.SetShared(k)
	t.Cleanup(func() { coreabi.SetShared(prev) })

	if defaultWebChannelPoolCap != 4 {
		t.Fatalf("expected defaultWebChannelPoolCap=4 matching CEF pool, got %d", defaultWebChannelPoolCap)
	}
	audioCh := &models.ChannelInfo{Section: models.SectionListening, MediaKind: "audio"}
	videoCh := &models.ChannelInfo{Section: models.SectionWatching, MediaKind: "video"}
	if !IsAudioChannel(audioCh) || IsAudioChannel(videoCh) {
		t.Fatalf("unexpected IsAudioChannel classification")
	}
	if !ShouldAllowBackgroundPlayback(audioCh, false) {
		t.Fatal("audio channel must continue playing in background even when allowBackgroundVideoAudio=false")
	}
	if ShouldAllowBackgroundPlayback(videoCh, false) {
		t.Fatal("video channel must pause in background when allowBackgroundVideoAudio=false")
	}
	if !ShouldAllowBackgroundPlayback(videoCh, true) {
		t.Fatal("video channel must continue playing in background when allowBackgroundVideoAudio=true")
	}
}
