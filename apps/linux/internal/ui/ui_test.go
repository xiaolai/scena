package ui

import (
	"os"
	"path/filepath"
	"testing"

	"codeberg.org/puregotk/puregotk/v4/gdk"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func TestNextSidebarStateWideAndNarrow(t *testing.T) {
	// Wide desktop: repeated toggle clicks MUST flip (false,true) <-> (true,true), NEVER (true,false)!
	c, s := NextSidebarState(false, false, true)
	if !c || !s {
		t.Fatalf("wide click 1: expected (true,true), got (%v,%v)", c, s)
	}
	c, s = NextSidebarState(false, c, s)
	if c || !s {
		t.Fatalf("wide click 2 (P0-6 regression!): expected (false,true), got (%v,%v)", c, s)
	}
	c, s = NextSidebarState(false, c, s)
	if !c || !s {
		t.Fatalf("wide click 3: expected (true,true), got (%v,%v)", c, s)
	}
	c, s = NextSidebarState(false, c, s)
	if c || !s {
		t.Fatalf("wide click 4: expected (false,true), got (%v,%v)", c, s)
	}

	// Narrow mode: toggles content vs sidebar cleanly.
	c, s = NextSidebarState(true, true, true)
	if !c || s {
		t.Fatalf("narrow click 1: expected (true,false), got (%v,%v)", c, s)
	}
	c, s = NextSidebarState(true, c, s)
	if !c || !s {
		t.Fatalf("narrow click 2: expected (true,true), got (%v,%v)", c, s)
	}
}

func TestPlanStageAudioExclusionAndUnmute(t *testing.T) {
	cinema := PlanStageAudio("cinema")
	if cinema.PauseCinema || !cinema.PauseVideoWall || !cinema.PauseWebChannel || !cinema.MuteWebChannel {
		t.Fatalf("unexpected cinema plan: %+v", cinema)
	}
	// Returning to WebChannel MUST unmute & unpause (P0-2)!
	ch := PlanStageAudio("channel")
	if !ch.PauseCinema || !ch.PauseVideoWall || ch.PauseWebChannel || ch.MuteWebChannel || ch.ActiveStage != "webchannel" {
		t.Fatalf("P0-2 regression in channel audio plan: %+v", ch)
	}
	wall := PlanStageAudio("videowall")
	if !wall.PauseCinema || wall.PauseVideoWall || !wall.PauseWebChannel || !wall.MuteWebChannel || wall.ActiveStage != "videowall" {
		t.Fatalf("unexpected videowall plan: %+v", wall)
	}
	lib := PlanStageAudio("local-media")
	if !lib.PauseVideoWall || !lib.PauseWebChannel || !lib.MuteWebChannel {
		t.Fatalf("P1-7 regression: navigating to library must pause WebChannel & VideoWall: %+v", lib)
	}
}

func TestTranslateGDKKeyToCEF(t *testing.T) {
	// Letters must map to uppercase Windows VK 0x41..0x5A (NOT ASCII lowercase 0x61..0x7A!).
	vk, txt, mods := TranslateGDKKeyToCEF('a', 'a', 0)
	if vk != 0x41 || txt != "a" || mods != 0 {
		t.Fatalf("lowercase 'a': got vk=%#x txt=%q mods=%d", vk, txt, mods)
	}
	// Ctrl+C sends Control flag and NO printable text.
	vk, txt, mods = TranslateGDKKeyToCEF('c', 'c', uint32(gdk.ControlMaskValue))
	if vk != 0x43 || txt != "" || mods != cefEventFlagControlDown {
		t.Fatalf("Ctrl+C: got vk=%#x txt=%q mods=%d", vk, txt, mods)
	}
	// Special keys.
	if vk, txt, _ := TranslateGDKKeyToCEF(gdkKeyReturn, '\r', 0); vk != 0x0D || txt != "\r" {
		t.Fatalf("Return: got vk=%#x txt=%q", vk, txt)
	}
	if vk, _, _ := TranslateGDKKeyToCEF(gdkKeyBackSpace, 0, 0); vk != 0x08 {
		t.Fatalf("BackSpace: got vk=%#x", vk)
	}
	if vk, _, _ := TranslateGDKKeyToCEF(gdkKeyLeft, 0, 0); vk != 0x25 {
		t.Fatalf("Left: got vk=%#x", vk)
	}
	if vk, _, _ := TranslateGDKKeyToCEF(gdkKeyF1, 0, 0); vk != 0x70 {
		t.Fatalf("F1: got vk=%#x", vk)
	}
	// Non-ASCII / CJK rune must pass through as UTF-8 text.
	_, txt, _ = TranslateGDKKeyToCEF(0x01004E2D, '中', 0)
	if txt != "中" {
		t.Fatalf("CJK rune: expected '中', got %q", txt)
	}
}

func TestActiveSubtitleTextStacksOverlappingBilingualCues(t *testing.T) {
	cues := []coreabi.SubtitleCue{
		{ID: 0, StartTime: 1.0, EndTime: 4.0, Text: "Hello world"},
		{ID: 1, StartTime: 1.5, EndTime: 3.5, Text: "你好，世界"},
		{ID: 2, StartTime: 1.5, EndTime: 3.5, Text: "Hello world"}, // duplicate must dedupe
		{ID: 3, StartTime: 4.0, EndTime: 6.0, Text: "Next"},
	}
	got := ActiveSubtitleText(cues, 2.0)
	want := "Hello world\n你好，世界"
	if got != want {
		t.Fatalf("expected %q, got %q", want, got)
	}
	if got := ActiveSubtitleText(cues, 4.0); got != "Next" {
		t.Fatalf("expected 'Next' at half-open boundary 4.0, got %q", got)
	}
}

func TestShiftTabAndCanonicalFileURI(t *testing.T) {
	vk, _, mods := TranslateGDKKeyToCEF(gdkKeyISOLeftTab, 0, uint32(gdk.ShiftMaskValue))
	if vk != 0x09 || mods != cefEventFlagShiftDown {
		t.Fatalf("expected ISO_Left_Tab -> VK_TAB (0x09) + Shift, got vk=%#x mods=%d", vk, mods)
	}
	path, isLocal := canonicalLocalPath("file:///home/demo/My%20Podcast.mp3")
	if !isLocal || path != "/home/demo/My Podcast.mp3" {
		t.Fatalf("expected decoded local path from file:// URI, got path=%q isLocal=%v", path, isLocal)
	}
	if _, isLocal := canonicalLocalPath("https://example.com/ep1.mp3"); isLocal {
		t.Fatal("https:// URL must not be treated as local file path")
	}
}

func TestFileURINoDoubleDecodeAndCoverFanOut(t *testing.T) {
	// %2520 MUST decode once to literal %20 (never double-decoded to space).
	path, isLocal := canonicalLocalPath("file:///tmp/movie%2520final.mp4")
	if !isLocal || path != "/tmp/movie%20final.mp4" {
		t.Fatalf("expected single-decoded path '/tmp/movie%%20final.mp4', got %q (isLocal=%v)", path, isLocal)
	}

	// coverCache must notify ALL cards sharing the same in-flight artwork URL.
	gate := make(chan struct{})
	done := make(chan int, 2)
	cc := &coverCache{
		dir:      t.TempDir(),
		inFlight: map[string][]func(string){},
		failed:   map[string]bool{},
		fetchFn: func(_, _ string) bool {
			<-gate
			return true
		},
	}
	const url = "https://example.com/shared-cover.png"
	if got := cc.resolveLocal(url, func(_ string) { done <- 1 }); got != "" {
		t.Fatalf("expected empty on first miss, got %q", got)
	}
	if got := cc.resolveLocal(url, func(_ string) { done <- 2 }); got != "" {
		t.Fatalf("expected empty on in-flight hit, got %q", got)
	}
	close(gate)
	got1 := <-done
	got2 := <-done
	if got1+got2 != 3 {
		t.Fatalf("expected both waiters (1 and 2) notified, got %d and %d", got1, got2)
	}
}

func TestMapWidgetToBrowserScaledHiDPI(t *testing.T) {
	// 1x exact fit: widget (100, 50) -> browser (100, 50).
	bx, by, ok := MapWidgetToBrowserScaled(100, 50, 1000, 500, 1000, 500, 1.0)
	if !ok || bx != 100 || by != 50 {
		t.Fatalf("1x exact: got (%d,%d,%v)", bx, by, ok)
	}
	// 2x HiDPI exact fit: physical frame is 2000x1000 for 1000x500 logical widget -> coords stay 1:1 logical.
	bx, by, ok = MapWidgetToBrowserScaled(100, 50, 1000, 500, 2000, 1000, 2.0)
	if !ok || bx != 100 || by != 50 {
		t.Fatalf("2x HiDPI exact: got (%d,%d,%v)", bx, by, ok)
	}
	// Letterboxed click outside content must return ok=false.
	if _, _, ok := MapWidgetToBrowserScaled(10, 10, 1000, 1000, 2000, 1000, 2.0); ok {
		t.Fatal("expected click inside letterbox bar rejected")
	}
}

func TestBuildOPMLAndUnsupportedWebTileAndCLI(t *testing.T) {
	xml := string(BuildOPML([]coreabi.PodcastShow{{Title: "Demo Show", FeedURL: "https://example.com/feed.xml"}}))
	if xml == "" || !containsSub(xml, "https://example.com/feed.xml") || !containsSub(xml, "Demo Show") {
		t.Fatalf("unexpected OPML output: %s", xml)
	}
	if !isUnsupportedWebTile("web:https://example.com") || isUnsupportedWebTile("/movies/a.mp4") {
		t.Fatal("unexpected web tile guard behavior")
	}
	if handled, code := HandleHeadlessCLI([]string{"--version", "--json"}); !handled || code != 0 {
		t.Fatalf("expected --version --json handled exit 0, got handled=%v code=%d", handled, code)
	}
}

func TestMouseButtonFlagAndClampScaleFactor(t *testing.T) {
	if MouseButtonFlag(1) != CEFEventFlagLeftMouse || MouseButtonFlag(2) != CEFEventFlagMiddleMouse || MouseButtonFlag(3) != CEFEventFlagRightMouse {
		t.Fatal("unexpected CEF mouse button modifier flags")
	}
	if MouseButtonFlag(99) != 0 {
		t.Fatal("unknown button must produce 0 flag")
	}
	if ClampScaleFactor(0) != 1.0 || ClampScaleFactor(2.0) != 2.0 || ClampScaleFactor(8.0) != 4.0 {
		t.Fatal("unexpected ClampScaleFactor bounds")
	}
}

func TestCLIListFailsWhenCoreUnavailable(t *testing.T) {
	missing := filepath.Join(t.TempDir(), "does-not-exist.so")
	if code := runChannelCLIWithLib([]string{"list"}, missing, true); code == 0 {
		t.Fatal("expected channel list to exit non-zero when Rust core fails to load")
	}
	if code := runPluginCLIWithLib([]string{"list"}, missing, true); code == 0 {
		t.Fatal("expected plugin list to exit non-zero when Rust core fails to load")
	}
}

func TestPluginCLIDisableEnableYtDlp(t *testing.T) {
	tmp := t.TempDir()
	t.Setenv("XDG_CONFIG_HOME", tmp)
	t.Setenv("XDG_DATA_HOME", tmp)
	if handled, code := HandleHeadlessCLI([]string{"plugin", "disable", YtDlpPluginID, "--json"}); !handled || code != 0 {
		t.Fatalf("plugin disable failed: handled=%v code=%d", handled, code)
	}
	prefs := state.NewPreferencesStore(filepath.Join(tmp, "scena"), filepath.Join(tmp, "scena"))
	if prefs.IsPluginEnabled(YtDlpPluginID) {
		t.Fatal("expected yt-dlp persisted disabled in preferences.json")
	}
	if _, err := os.Stat(prefs.Path()); err != nil {
		t.Fatalf("expected preferences.json written: %v", err)
	}
	if handled, code := HandleHeadlessCLI([]string{"plugin", "enable", YtDlpPluginID, "--json"}); !handled || code != 0 {
		t.Fatalf("plugin enable failed: handled=%v code=%d", handled, code)
	}
	prefs2 := state.NewPreferencesStore(filepath.Join(tmp, "scena"), filepath.Join(tmp, "scena"))
	if !prefs2.IsPluginEnabled(YtDlpPluginID) {
		t.Fatal("expected yt-dlp persisted enabled after re-enable")
	}
}

func TestQuitArmExpiryRepeatedPresses(t *testing.T) {
	a := &AppController{
		QuitProtection: NewQuitProtectionPolicy(QuitProtectionWindow, nil),
	}
	// Simulate 3 separate Ctrl+Q presses that each arm and expire cleanly via onQuitArmExpiryFired.
	for i := 1; i <= 3; i++ {
		if act := a.QuitProtection.HandleKeyboardQuit(); act != QuitActionHideAndArm {
			t.Fatalf("press %d: expected QuitActionHideAndArm, got %v", i, act)
		}
		if !a.QuitProtection.IsArmed() {
			t.Fatalf("press %d: expected policy armed", i)
		}
		a.quitArmDeadline = a.QuitProtection.armedUntil
		// Early spurious timer tick must NOT disarm before deadline.
		if fired := a.onQuitArmExpiryFired(); fired {
			t.Fatalf("press %d: timer must return false", i)
		}
		if !a.QuitProtection.IsArmed() {
			t.Fatalf("press %d: early tick must not reset active arm", i)
		}
		// Force deadline elapsed -> timer resets cleanly for the next cycle.
		a.quitArmDeadline = a.QuitProtection.armedUntil.Add(-2 * QuitProtectionWindow)
		if fired := a.onQuitArmExpiryFired(); fired {
			t.Fatalf("press %d: timer must return false after expiry", i)
		}
		if a.QuitProtection.IsArmed() {
			t.Fatalf("press %d: expected policy disarmed after expiry", i)
		}
	}
}

func TestPodcastDownloadStemAndExtAndDarkThemeHints(t *testing.T) {
	longGUID := "https://podcasts.example.com/episodes/" + string(make([]byte, 300))
	s1 := episodeDownloadStem(longGUID + "a")
	s2 := episodeDownloadStem(longGUID + "b")
	if len(s1) > 64 || s1 == s2 {
		t.Fatalf("expected capped unique stems, got len=%d s1=%q s2=%q", len(s1), s1, s2)
	}
	if episodeAudioExt("https://cdn.example.com/ep.m4a?token=1") != ".m4a" {
		t.Fatal("expected .m4a preserved")
	}
	if episodeAudioExt("https://cdn.example.com/ep.opus") != ".opus" {
		t.Fatal("expected .opus preserved")
	}
	if episodeAudioExt("https://cdn.example.com/stream") != ".mp3" {
		t.Fatal("expected fallback .mp3")
	}
	sep := "&"
	scheme, js := buildDarkThemeHints(&coreabi.WebChannelDarkThemeConfig{
		Cookies: []coreabi.WebChannelDarkThemeCookieHint{
			{Name: "PREF", Value: "f6=400", MergeSeparator: &sep, SkipIfContains: []string{"f6=400", "f6=40000"}},
		},
		LocalStorage: map[string]string{"theme": "dark"},
	}, []string{"youtube.com"})
	_ = scheme
	if !containsSub(js, "f6=400") || !containsSub(js, "f6=40000") || !containsSub(js, `"&"`) {
		t.Fatalf("expected MergeSeparator and SkipIfContains in dark theme JS, got %s", js)
	}
	if !containsSub(js, "; Secure") {
		t.Fatalf("expected Secure cookie attribute in dark theme JS, got %s", js)
	}
	if !containsSub(js, `location.protocol!=='https:'`) || !containsSub(js, `"youtube.com"`) {
		t.Fatalf("expected primary-host HTTPS guard in dark theme JS, got %s", js)
	}
	if _, emptyJS := buildDarkThemeHints(&coreabi.WebChannelDarkThemeConfig{
		LocalStorage: map[string]string{"theme": "dark"},
	}, nil); emptyJS != "" {
		t.Fatalf("expected dark theme storage JS omitted when primaryHosts is empty, got %s", emptyJS)
	}
}

func TestWebChannelFullscreenStateTransitions(t *testing.T) {
	var st WebChannelFullscreenState

	// Inactive route or empty active channel must ignore enter events.
	if act := st.OnBrowserEvent(true, "ch-a", "cinema", "ch-a", false); act != (WebChannelFullscreenAction{}) || st.IsActive() {
		t.Fatalf("expected inactive route ignored, got act=%+v active=%v", act, st.IsActive())
	}
	if act := st.OnBrowserEvent(true, "ch-a", "channel", "", false); act != (WebChannelFullscreenAction{}) || st.IsActive() {
		t.Fatalf("expected empty active channel ignored, got act=%+v active=%v", act, st.IsActive())
	}
	// Mismatched non-empty channelID must be ignored on enter.
	if act := st.OnBrowserEvent(true, "ch-stale", "channel", "ch-a", false); act != (WebChannelFullscreenAction{}) || st.IsActive() {
		t.Fatalf("expected stale channel enter ignored, got act=%+v active=%v", act, st.IsActive())
	}

	// Normal enter from windowed mode hides chrome and fullscreens window.
	act := st.OnBrowserEvent(true, "ch-a", "channel", "ch-a", false)
	if !act.HideChrome || !act.FullscreenWin || act.RestoreChrome || act.UnfullscreenWin || act.SendExitJS {
		t.Fatalf("unexpected windowed enter action: %+v", act)
	}
	if !st.IsActive() || !st.EnteredWindow() || st.ChannelID() != "ch-a" {
		t.Fatalf("unexpected active state: active=%v entered=%v ch=%q", st.IsActive(), st.EnteredWindow(), st.ChannelID())
	}

	// Stale exit event from another channel must NOT exit active fullscreen.
	if act = st.OnBrowserEvent(false, "ch-stale", "channel", "ch-a", true); act != (WebChannelFullscreenAction{}) || !st.IsActive() {
		t.Fatalf("expected stale exit ignored, got act=%+v active=%v", act, st.IsActive())
	}

	// Normal exit restores chrome and unfullscreens window because we entered it.
	act = st.OnBrowserEvent(false, "ch-a", "channel", "ch-a", true)
	if !act.RestoreChrome || !act.UnfullscreenWin || act.HideChrome || act.FullscreenWin || act.SendExitJS {
		t.Fatalf("unexpected windowed exit action: %+v", act)
	}
	if st.IsActive() || st.EnteredWindow() || st.ChannelID() != "" {
		t.Fatalf("expected cleared state after exit, got active=%v entered=%v ch=%q", st.IsActive(), st.EnteredWindow(), st.ChannelID())
	}

	// Manual window fullscreen before HTML5 fullscreen MUST be preserved on exit.
	act = st.OnBrowserEvent(true, "", "channel", "ch-b", true)
	if !act.HideChrome || act.FullscreenWin || !st.IsActive() || st.EnteredWindow() {
		t.Fatalf("expected manual fullscreen preserved on enter, got act=%+v entered=%v", act, st.EnteredWindow())
	}
	// Duplicate enter while active must preserve enteredWindow=false.
	if act = st.OnBrowserEvent(true, "ch-b", "channel", "ch-b", false); act != (WebChannelFullscreenAction{}) || st.EnteredWindow() {
		t.Fatalf("expected duplicate enter no-op preserving enteredWindow=false, got act=%+v entered=%v", act, st.EnteredWindow())
	}
	act = st.OnBrowserEvent(false, "", "channel", "ch-b", true)
	if !act.RestoreChrome || act.UnfullscreenWin {
		t.Fatalf("expected manual fullscreen preserved on exit, got act=%+v", act)
	}

	// Exiting GTK fullscreen via WM/F11/Esc restores chrome and sends document.exitFullscreen().
	_ = st.OnBrowserEvent(true, "ch-c", "channel", "ch-c", false)
	if act = st.OnWindowFullscreenChanged(true); act != (WebChannelFullscreenAction{}) || !st.IsActive() {
		t.Fatalf("expected window fullscreen=true no-op, got act=%+v", act)
	}
	act = st.OnWindowFullscreenChanged(false)
	if !act.RestoreChrome || !act.SendExitJS || act.UnfullscreenWin || st.IsActive() {
		t.Fatalf("unexpected window exit action: %+v active=%v", act, st.IsActive())
	}
	// Repeated notify(false) after state cleared must be a no-op (no loop).
	if act = st.OnWindowFullscreenChanged(false); act != (WebChannelFullscreenAction{}) {
		t.Fatalf("expected second window exit no-op, got act=%+v", act)
	}

	// Explicit Exit clears state on route/channel switch (sendExitJS=true) and close (sendExitJS=false).
	_ = st.OnBrowserEvent(true, "ch-d", "channel", "ch-d", false)
	act = st.Exit(true)
	if !act.RestoreChrome || !act.UnfullscreenWin || !act.SendExitJS || st.IsActive() {
		t.Fatalf("unexpected Exit(true) action: %+v", act)
	}
	_ = st.OnBrowserEvent(true, "ch-e", "channel", "ch-e", true)
	act = st.Exit(false)
	if !act.RestoreChrome || act.UnfullscreenWin || act.SendExitJS || st.IsActive() {
		t.Fatalf("unexpected Exit(false) action: %+v", act)
	}
}

func containsSub(s, sub string) bool {
	return len(sub) > 0 && len(s) >= len(sub) && func() bool {
		for i := 0; i+len(sub) <= len(s); i++ {
			if s[i:i+len(sub)] == sub {
				return true
			}
		}
		return false
	}()
}
