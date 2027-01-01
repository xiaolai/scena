package ui

import (
	"math"
	"testing"

	"codeberg.org/puregotk/puregotk/v4/gdk"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

func TestWindowFitMinSizeAndChromeInsets(t *testing.T) {
	ctrl := newWindowFitController(1240, 760)
	if w, h := ctrl.TargetMinSize("cinema", true, true); w != CinemaStageMinWidth || h != CinemaStageMinHeight {
		t.Fatalf("expected relaxed Cinema min %dx%d, got %dx%d", CinemaStageMinWidth, CinemaStageMinHeight, w, h)
	}
	if w, h := ctrl.TargetMinSize("cinema", true, false); w != WindowMinWidth || h != WindowMinHeight {
		t.Fatalf("expected normal min with open sidebar %dx%d, got %dx%d", WindowMinWidth, WindowMinHeight, w, h)
	}
	if w, h := ctrl.TargetMinSize("cinema", false, true); w != WindowMinWidth || h != WindowMinHeight {
		t.Fatalf("expected normal min with audio/empty %dx%d, got %dx%d", WindowMinWidth, WindowMinHeight, w, h)
	}
	if w, h := ctrl.TargetMinSize("local-media", true, true); w != WindowMinWidth || h != WindowMinHeight {
		t.Fatalf("expected normal min on browse route %dx%d, got %dx%d", WindowMinWidth, WindowMinHeight, w, h)
	}

	insets := computeWindowChromeInsets(true, 248, true, 44, false, 0)
	if insets.Left != 248 || insets.Top != 44 || insets.Right != 0 || insets.Bottom != 0 {
		t.Fatalf("unexpected chrome insets: %+v", insets)
	}
	withInspector := computeWindowChromeInsets(true, 248, true, 44, true, 330)
	if withInspector.Left != 248 || withInspector.Top != 44 || withInspector.Right != 330 || withInspector.Bottom != 0 {
		t.Fatalf("unexpected chrome insets with inspector: %+v", withInspector)
	}
	collapsedInsets := computeWindowChromeInsets(false, 248, false, 44, false, 330)
	if collapsedInsets != (coreabi.WindowInsets{}) {
		t.Fatalf("expected zero insets when sidebar, inspector & header hidden, got %+v", collapsedInsets)
	}
}

func TestWindowFitSuppressionRules(t *testing.T) {
	ctrl := newWindowFitController(1240, 760)
	base := windowFitInput{
		Mode:          windowFitModeOnVideoStart,
		RouteKind:     "cinema",
		HasVideo:      true,
		VideoDW:       1920,
		VideoDH:       1080,
		CurrentWidth:  1240,
		CurrentHeight: 760,
	}
	cases := []struct {
		name   string
		mutate func(*windowFitInput)
		want   string
	}{
		{"fullscreen", func(in *windowFitInput) { in.IsFullscreen = true }, "fullscreen"},
		{"maximized", func(in *windowFitInput) { in.IsMaximized = true }, "maximized"},
		{"audio_only", func(in *windowFitInput) { in.HasVideo = false }, "no_video"},
		{"podcast", func(in *windowFitInput) { in.IsPodcast = true }, "podcast"},
		{"library_route", func(in *windowFitInput) { in.RouteKind = "local-media" }, "not_cinema"},
		{"wall_route", func(in *windowFitInput) { in.RouteKind = "videowall" }, "not_cinema"},
		{"channel_route", func(in *windowFitInput) { in.RouteKind = "channel" }, "not_cinema"},
		{"fill_aspect", func(in *windowFitInput) { in.AspectOverride = "fill" }, "fill_mode"},
		{"mode_off", func(in *windowFitInput) { in.Mode = windowFitModeOff }, "mode_off"},
	}
	for _, tc := range cases {
		in := base
		tc.mutate(&in)
		skip, reason := ctrl.ShouldSkipFit(in)
		if !skip || reason != tc.want {
			t.Errorf("%s: got (skip=%v, reason=%q), want (true, %q)", tc.name, skip, reason, tc.want)
		}
	}
	// Forced fit overrides mode=off and aspectOverride=fill (matching macOS).
	forced := base
	forced.Mode = windowFitModeOff
	forced.Force = true
	if skip, reason := ctrl.ShouldSkipFit(forced); skip {
		t.Fatalf("forced fit should bypass mode=off, got skip reason %q", reason)
	}
	forcedFill := base
	forcedFill.AspectOverride = "fill"
	forcedFill.Force = true
	if skip, reason := ctrl.ShouldSkipFit(forcedFill); skip {
		t.Fatalf("forced fit should bypass fill_mode, got skip reason %q", reason)
	}
}

func TestWindowFitBrowseFrameSaveRestoreAndABI(t *testing.T) {
	libPath := coreabi.ResolveLibraryPath()
	if libPath == "" {
		t.Skip("libscena_core.so not built yet")
	}
	k, err := coreabi.Open(libPath, `{"platform":"linux"}`)
	if err != nil {
		t.Fatalf("Open(%s): %v", libPath, err)
	}
	defer k.Close()

	ctrl := newWindowFitController(1240, 760)
	resp, ok, err := ctrl.Evaluate(k, windowFitInput{
		Mode:           windowFitModeOnVideoStart,
		RouteKind:      "cinema",
		HasVideo:       true,
		VideoDW:        2560,
		VideoDH:        1080,
		CurrentWidth:   1240,
		CurrentHeight:  760,
		ChromeInsets:   computeWindowChromeInsets(false, 0, true, 44, false, 0),
		WorkArea:       coreabi.WindowRect{X: 0, Y: 0, Width: 1920, Height: 1080},
		MinStageWidth:  CinemaStageMinWidth,
		MinStageHeight: CinemaStageMinHeight,
		Policy:         coreabi.SizingPolicyPreserveArea,
	})
	if err != nil || !ok || !resp.ShouldResize {
		t.Fatalf("Evaluate failed: ok=%v resp=%+v err=%v", ok, resp, err)
	}
	// Persisted geometry must stay the browse frame while videoFittedSize is active.
	pw, ph, valid := ctrl.PersistableWindowSize(int(resp.TargetWindowRect.Width), int(resp.TargetWindowRect.Height))
	if !valid || pw != 1240 || ph != 760 {
		t.Fatalf("expected browse size 1240x760 persisted, got %dx%d (valid=%v)", pw, ph, valid)
	}
	// Recording a new size while fitted must not overwrite browse size.
	ctrl.RecordBrowseSize(900, 380, false, false)
	if rw, rh, restore := ctrl.PrepareLeaveVideo(false); restore || rw != 0 || rh != 0 {
		t.Fatalf("restore=false must not restore size, got (%d,%d,%v)", rw, rh, restore)
	}
	// Fit again, then leave with restore=true.
	if _, ok2, err2 := ctrl.Evaluate(k, windowFitInput{
		Mode:           windowFitModeOnVideoStart,
		RouteKind:      "cinema",
		HasVideo:       true,
		VideoDW:        1080,
		VideoDH:        1920,
		CurrentWidth:   1240,
		CurrentHeight:  760,
		WorkArea:       coreabi.WindowRect{X: 0, Y: 0, Width: 1920, Height: 1080},
		MinStageWidth:  CinemaStageMinWidth,
		MinStageHeight: CinemaStageMinHeight,
		Policy:         coreabi.SizingPolicyPreserveArea,
		Force:          true,
	}); err2 != nil || !ok2 {
		t.Fatalf("second Evaluate failed: ok=%v err=%v", ok2, err2)
	}
	rw, rh, restore := ctrl.PrepareLeaveVideo(true)
	if !restore || rw != 1240 || rh != 760 {
		t.Fatalf("expected restore 1240x760, got (%d,%d,%v)", rw, rh, restore)
	}
}

func TestWindowFitShortcutsAndMiniPlayerSizing(t *testing.T) {
	if got := resolveWindowFitShortcut('m', gdk.ControlMaskValue|gdk.ShiftMaskValue, "recently-enjoyed"); got != shortcutToggleMiniWin {
		t.Fatalf("Ctrl+Shift+M got %q, want %q", got, shortcutToggleMiniWin)
	}
	if got := resolveWindowFitShortcut('m', 0, "cinema"); got != shortcutNone {
		t.Fatalf("plain M must remain mute, got %q", got)
	}
	if got := resolveWindowFitShortcut('f', gdk.ShiftMaskValue, "cinema"); got != shortcutFitWindow {
		t.Fatalf("Shift+F got %q, want %q", got, shortcutFitWindow)
	}
	if got := resolveWindowFitShortcut('f', 0, "cinema"); got != shortcutNone {
		t.Fatalf("plain F must remain fullscreen, got %q", got)
	}
	if got := resolveWindowFitShortcut('c', gdk.ShiftMaskValue, "cinema"); got != shortcutToggleCrop {
		t.Fatalf("Shift+C got %q, want %q", got, shortcutToggleCrop)
	}
	if got := resolveWindowFitShortcut(uint32(gdk.KEY_1), gdk.ControlMaskValue|gdk.AltMaskValue, "cinema"); got != shortcutActualSize1x {
		t.Fatalf("Ctrl+Alt+1 got %q, want %q", got, shortcutActualSize1x)
	}
	if got := resolveWindowFitShortcut(uint32(gdk.KEY_2), gdk.ControlMaskValue|gdk.AltMaskValue, "cinema"); got != shortcutDoubleSize2x {
		t.Fatalf("Ctrl+Alt+2 got %q, want %q", got, shortcutDoubleSize2x)
	}
	if got := resolveWindowFitShortcut(uint32(gdk.KEY_1), gdk.ControlMaskValue|gdk.AltMaskValue, "local-media"); got != shortcutNone {
		t.Fatalf("Ctrl+Alt+1 outside cinema should be none, got %q", got)
	}

	audioW, audioH := miniPlayerWindowSize(false, 16.0/9.0)
	videoW, videoH := miniPlayerWindowSize(true, 16.0/9.0)
	portW, portH := miniPlayerWindowSize(true, 9.0/16.0)
	if audioH >= videoH {
		t.Fatalf("audio mini-player (%dx%d) should collapse shorter than video (%dx%d)", audioW, audioH, videoW, videoH)
	}
	if portH <= videoH || portW > videoW {
		t.Fatalf("portrait mini-player (%dx%d) should be taller/narrower than 16:9 (%dx%d)", portW, portH, videoW, videoH)
	}
	if math.IsNaN(float64(videoW)) || videoW < int32(SpinaSpacePx("miniMinWidth", 280)) {
		t.Fatalf("invalid mini-player video width: %d", videoW)
	}
}

func TestShouldUseCompactCinemaHUD(t *testing.T) {
	if !shouldUseCompactCinemaHUD(420, false) {
		t.Fatal("expected compact HUD for narrow 420px portrait stage")
	}
	if !shouldUseCompactCinemaHUD(900, true) {
		t.Fatal("expected compact HUD when narrowMode breakpoint is active")
	}
	if shouldUseCompactCinemaHUD(900, false) {
		t.Fatal("expected full HUD for wide 900px stage")
	}
	if shouldUseCompactCinemaHUD(0, false) {
		t.Fatal("expected full HUD when stage width is unknown and not narrowMode")
	}
}

func TestIsEffectivelyMaximized(t *testing.T) {
	work := coreabi.WindowRect{X: 0, Y: 0, Width: 1600, Height: 900}
	if isEffectivelyMaximized(false, 1600, 900, work) {
		t.Fatal("expected false when GTK reports not maximized")
	}
	if isEffectivelyMaximized(true, 1356, 683, work) {
		t.Fatal("expected floating 1356x683 window inside 1600x900 not treated as maximized")
	}
	if !isEffectivelyMaximized(true, 1600, 900, work) {
		t.Fatal("expected full 1600x900 window treated as maximized")
	}
	if !isEffectivelyMaximized(true, 1540, 860, work) {
		t.Fatal("expected >=95% work-area window treated as maximized")
	}
}

func TestShouldHideHeaderNavButtons(t *testing.T) {
	if !shouldHideHeaderNavButtons("cinema", 419, false) {
		t.Fatal("expected cinema portrait 419px to hide header nav buttons")
	}
	if !shouldHideHeaderNavButtons("cinema", 900, true) {
		t.Fatal("expected cinema narrowMode to hide header nav buttons")
	}
	if shouldHideHeaderNavButtons("cinema", 900, false) {
		t.Fatal("expected wide cinema to keep header nav buttons visible")
	}
	if shouldHideHeaderNavButtons("local-media", 419, true) {
		t.Fatal("expected non-cinema route to keep header nav buttons visible even when narrow")
	}
}
