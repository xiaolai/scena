package ui

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path"
	"strconv"
	"strings"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

// QuitProtectionWindow is the double-press interval for Ctrl+Q quit protection.
const QuitProtectionWindow = 1500 * time.Millisecond

// QuitProtectionAction describes the action to take on a quit shortcut or menu invocation.
type QuitProtectionAction int

const (
	QuitActionHideAndArm QuitProtectionAction = iota
	QuitActionQuitNow
)

// QuitProtectionPolicy guards Ctrl+Q against accidental exit while keeping menu quits immediate.
type QuitProtectionPolicy struct {
	window     time.Duration
	armed      bool
	armedUntil time.Time
	keyHeld    bool
	nowFn      func() time.Time
}

// NewQuitProtectionPolicy creates a policy using window (default 1.5s) and injectable clock (default time.Now).
func NewQuitProtectionPolicy(window time.Duration, nowFn func() time.Time) *QuitProtectionPolicy {
	if window <= 0 {
		window = QuitProtectionWindow
	}
	if nowFn == nil {
		nowFn = time.Now
	}
	return &QuitProtectionPolicy{window: window, nowFn: nowFn}
}

// HandleKeyboardQuit arms on first Ctrl+Q press and returns QuitActionQuitNow on a second press within window.
func (p *QuitProtectionPolicy) HandleKeyboardQuit() QuitProtectionAction {
	now := p.nowFn()
	if p.armed && !now.After(p.armedUntil) {
		p.armed = false
		p.armedUntil = time.Time{}
		return QuitActionQuitNow
	}
	p.armed = true
	p.armedUntil = now.Add(p.window)
	return QuitActionHideAndArm
}

// HandleMenuQuit clears any armed state and immediately authorizes quitting.
func (p *QuitProtectionPolicy) HandleMenuQuit() QuitProtectionAction {
	p.Reset()
	return QuitActionQuitNow
}

// Reset cancels any active double-press quit arm.
func (p *QuitProtectionPolicy) Reset() {
	p.armed = false
	p.armedUntil = time.Time{}
}

// BeginQuitKeyPress returns false when Ctrl+Q is auto-repeating without a prior key release.
func (p *QuitProtectionPolicy) BeginQuitKeyPress() bool {
	if p.keyHeld {
		return false
	}
	p.keyHeld = true
	return true
}

// ReleaseQuitKey marks Ctrl+Q released (or window focus lost) so a subsequent press counts.
func (p *QuitProtectionPolicy) ReleaseQuitKey() {
	p.keyHeld = false
}

// IsKeyHeld reports whether Ctrl+Q is currently held down.
func (p *QuitProtectionPolicy) IsKeyHeld() bool {
	return p.keyHeld
}

// IsArmed reports whether a second Ctrl+Q press right now would quit immediately.
func (p *QuitProtectionPolicy) IsArmed() bool {
	return p.armed && !p.nowFn().After(p.armedUntil)
}

// WebChannelFullscreenAction describes window, chrome, and browser sync actions
// for a WebChannel HTML5 Element Fullscreen transition.
type WebChannelFullscreenAction struct {
	HideChrome      bool
	RestoreChrome   bool
	FullscreenWin   bool
	UnfullscreenWin bool
	SendExitJS      bool
}

// WebChannelFullscreenState tracks whether GTK fullscreen was entered specifically
// for WebChannel HTML5 Element Fullscreen so manual window fullscreen is preserved.
type WebChannelFullscreenState struct {
	active        bool
	enteredWindow bool
	channelID     string
}

// IsActive reports whether WebChannel HTML5 fullscreen chrome suppression is active.
func (s *WebChannelFullscreenState) IsActive() bool {
	return s != nil && s.active
}

// EnteredWindow reports whether GTK window fullscreen was entered for WebChannel fullscreen.
func (s *WebChannelFullscreenState) EnteredWindow() bool {
	return s != nil && s.enteredWindow
}

// ChannelID returns the channel ID owning the current WebChannel fullscreen session.
func (s *WebChannelFullscreenState) ChannelID() string {
	if s == nil {
		return ""
	}
	return s.channelID
}

// OnBrowserEvent transitions state for an IPC "fullscreen" event from CEF.
// Events for inactive routes or mismatched non-empty channel IDs are ignored.
func (s *WebChannelFullscreenState) OnBrowserEvent(entering bool, evChannelID, activeRouteKind, activeChannelID string, winIsFullscreen bool) WebChannelFullscreenAction {
	if entering {
		if activeRouteKind != "channel" || activeChannelID == "" {
			return WebChannelFullscreenAction{}
		}
		if evChannelID != "" && evChannelID != activeChannelID {
			return WebChannelFullscreenAction{}
		}
		if s.active {
			if s.channelID != activeChannelID {
				s.channelID = activeChannelID
			}
			return WebChannelFullscreenAction{}
		}
		s.active = true
		s.channelID = activeChannelID
		s.enteredWindow = !winIsFullscreen
		return WebChannelFullscreenAction{
			HideChrome:    true,
			FullscreenWin: !winIsFullscreen,
		}
	}

	if !s.active {
		return WebChannelFullscreenAction{}
	}
	if evChannelID != "" && s.channelID != "" && evChannelID != s.channelID {
		return WebChannelFullscreenAction{}
	}
	unfullscreen := s.enteredWindow
	s.active = false
	s.enteredWindow = false
	s.channelID = ""
	return WebChannelFullscreenAction{
		RestoreChrome:   true,
		UnfullscreenWin: unfullscreen,
	}
}

// OnWindowFullscreenChanged handles GTK notify::fullscreened transitions.
// Exiting GTK fullscreen while WebChannel fullscreen is active restores chrome and asks CEF to exit.
func (s *WebChannelFullscreenState) OnWindowFullscreenChanged(winIsFullscreen bool) WebChannelFullscreenAction {
	if winIsFullscreen || !s.active {
		return WebChannelFullscreenAction{}
	}
	s.active = false
	s.enteredWindow = false
	s.channelID = ""
	return WebChannelFullscreenAction{
		RestoreChrome: true,
		SendExitJS:    true,
	}
}

// Exit clears any active WebChannel fullscreen state (e.g., on route/channel switch or close).
func (s *WebChannelFullscreenState) Exit(sendExitJS bool) WebChannelFullscreenAction {
	if !s.active {
		return WebChannelFullscreenAction{}
	}
	unfullscreen := s.enteredWindow
	s.active = false
	s.enteredWindow = false
	s.channelID = ""
	return WebChannelFullscreenAction{
		RestoreChrome:   true,
		UnfullscreenWin: unfullscreen,
		SendExitJS:      sendExitJS,
	}
}

func isAudioOnlyURI(raw string) bool {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return false
	}
	target := trimmed
	if u, err := url.Parse(trimmed); err == nil && u.Path != "" {
		target = u.Path
	}
	switch strings.ToLower(path.Ext(target)) {
	case ".mp3", ".m4a", ".m4b", ".flac", ".wav", ".ogg", ".opus", ".aac", ".alac", ".wma":
		return true
	default:
		return false
	}
}

// NextSidebarState computes the next (collapsed, showContent) values for AdwNavigationSplitView (P0-6).
// In wide desktop mode, toggling hides/shows the sidebar WITHOUT ever setting (collapsed=true, showContent=false),
// which previously expanded the sidebar full-screen on the 2nd click.
func NextSidebarState(narrow, collapsed, showContent bool) (nextCollapsed, nextShowContent bool) {
	if narrow {
		return true, !showContent
	}
	if collapsed {
		return false, true
	}
	return true, true
}

// StageAudioAction describes audio exclusion state transitions when navigating to destKind (P0-2, P1-7).
type StageAudioAction struct {
	PauseCinema     bool
	PauseVideoWall  bool
	PauseWebChannel bool
	MuteWebChannel  bool
	ActiveStage     string
}

// PlanStageAudio computes deterministic mutual-exclusion audio policy on route navigation.
// Ensures returning to a WebChannel explicitly unmutes it (P0-2) and leaving WebChannel/VideoWall
// pauses background playback (P1-7).
func PlanStageAudio(destKind string) StageAudioAction {
	switch destKind {
	case "cinema":
		return StageAudioAction{
			PauseCinema:     false,
			PauseVideoWall:  true,
			PauseWebChannel: true,
			MuteWebChannel:  true,
			ActiveStage:     "cinema",
		}
	case "channel":
		return StageAudioAction{
			PauseCinema:     true,
			PauseVideoWall:  true,
			PauseWebChannel: false,
			MuteWebChannel:  false,
			ActiveStage:     "webchannel",
		}
	case "videowall":
		return StageAudioAction{
			PauseCinema:     true,
			PauseVideoWall:  false,
			PauseWebChannel: true,
			MuteWebChannel:  true,
			ActiveStage:     "videowall",
		}
	default:
		// Browsing library/recently-enjoyed/podcasts stops background video stages cleanly
		// while preserving active Cinema audio (e.g., listening to a podcast while browsing).
		return StageAudioAction{
			PauseCinema:     false,
			PauseVideoWall:  true,
			PauseWebChannel: true,
			MuteWebChannel:  true,
			ActiveStage:     "cinema",
		}
	}
}

// CEF cef_event_flags_t mouse button flags (include/internal/cef_types_input.h).
const (
	CEFEventFlagLeftMouse   = 1 << 4
	CEFEventFlagMiddleMouse = 1 << 5
	CEFEventFlagRightMouse  = 1 << 6
)

// MouseButtonFlag converts GTK button index (1=left, 2=middle, 3=right) into CEF modifier bitmask.
func MouseButtonFlag(btn int) int {
	switch btn {
	case 1:
		return CEFEventFlagLeftMouse
	case 2:
		return CEFEventFlagMiddleMouse
	case 3:
		return CEFEventFlagRightMouse
	default:
		return 0
	}
}

// ClampScaleFactor clamps HiDPI scaleFactor into [1.0, 4.0] matching CEF clamp_scale_factor.
func ClampScaleFactor(sf float64) float64 {
	if !(sf >= 1.0) {
		return 1.0
	}
	if sf > 4.0 {
		return 4.0
	}
	return sf
}

// MapWidgetToBrowserScaled converts GtkPicture logical widget coordinates through ContentFitContain
// letterboxing into CEF logical view coordinates accounting for HiDPI device_scale_factor.
func MapWidgetToBrowserScaled(wx, wy, ww, wh, fw, fh, scaleFactor float64) (int, int, bool) {
	if scaleFactor < 1.0 {
		scaleFactor = 1.0
	}
	logicalFW := fw / scaleFactor
	logicalFH := fh / scaleFactor
	if ww <= 0 || wh <= 0 || logicalFW <= 0 || logicalFH <= 0 {
		return int(wx), int(wy), true
	}
	scale := ww / logicalFW
	if sy := wh / logicalFH; sy < scale {
		scale = sy
	}
	rw := logicalFW * scale
	rh := logicalFH * scale
	ox := (ww - rw) / 2.0
	oy := (wh - rh) / 2.0
	if wx < ox || wy < oy || wx > ox+rw || wy > oy+rh {
		return 0, 0, false
	}
	return int((wx - ox) / scale), int((wy - oy) / scale), true
}

// ActiveSubtitleText collects and stacks ALL overlapping cues at posSec (deduplicated),
// matching Rust core subtitle::cue_text for bilingual subtitles (P2).
func ActiveSubtitleText(cues []coreabi.SubtitleCue, posSec float64) string {
	if len(cues) == 0 || posSec < 0 {
		return ""
	}
	var lines []string
	seen := make(map[string]bool, 2)
	for _, c := range cues {
		if posSec >= c.StartTime && posSec < c.EndTime {
			t := strings.TrimSpace(c.Text)
			if t != "" && !seen[t] {
				seen[t] = true
				lines = append(lines, t)
			}
		}
	}
	return strings.Join(lines, "\n")
}

// LatestReleaseAPIURL is the GitHub Releases API endpoint used for update checks on Linux.
const LatestReleaseAPIURL = "https://api.github.com/repos/xiaolai/scena/releases/latest"

// ReleasesURLPrefix enforces that release links stay under Scena's GitHub Releases page.
const ReleasesURLPrefix = "https://github.com/xiaolai/scena/releases/"

// LatestReleaseInfo describes a verified GitHub Release metadata response.
type LatestReleaseInfo struct {
	TagName string `json:"tag_name"`
	HTMLURL string `json:"html_url"`
}

// parseSemver extracts numeric (major, minor, patch) and optional pre-release identifiers
// (ignoring build metadata after '+') so 0.1.4-beta < 0.1.4 per SemVer 2.0.0.
func parseSemver(raw string) ([3]int, []string, bool) {
	s := strings.TrimSpace(raw)
	s = strings.TrimPrefix(strings.TrimPrefix(s, "v"), "V")
	if idx := strings.IndexByte(s, '+'); idx >= 0 {
		s = s[:idx]
	}
	var prerelease []string
	if idx := strings.IndexByte(s, '-'); idx >= 0 {
		pre := strings.TrimSpace(s[idx+1:])
		// Treat Scena's platform build suffix ("-linux") as release metadata, not a pre-release tag.
		if pre != "" && !strings.EqualFold(pre, "linux") {
			prerelease = strings.Split(pre, ".")
		}
		s = s[:idx]
	}
	if s == "" {
		return [3]int{}, nil, false
	}
	parts := strings.Split(s, ".")
	if len(parts) < 1 || len(parts) > 3 {
		return [3]int{}, nil, false
	}
	var out [3]int
	for i, part := range parts {
		if part == "" {
			return [3]int{}, nil, false
		}
		n, err := strconv.Atoi(part)
		if err != nil || n < 0 {
			return [3]int{}, nil, false
		}
		out[i] = n
	}
	return out, prerelease, true
}

func comparePrerelease(a, b []string) int {
	if len(a) == 0 && len(b) == 0 {
		return 0
	}
	if len(a) == 0 {
		return 1 // release > pre-release
	}
	if len(b) == 0 {
		return -1 // pre-release < release
	}
	for i := 0; i < len(a) && i < len(b); i++ {
		if a[i] == b[i] {
			continue
		}
		aNum, aErr := strconv.Atoi(a[i])
		bNum, bErr := strconv.Atoi(b[i])
		switch {
		case aErr == nil && bErr == nil:
			if aNum < bNum {
				return -1
			}
			return 1
		case aErr == nil:
			return -1 // numeric identifiers have lower precedence than non-numeric
		case bErr == nil:
			return 1
		default:
			if a[i] < b[i] {
				return -1
			}
			return 1
		}
	}
	if len(a) < len(b) {
		return -1
	}
	if len(a) > len(b) {
		return 1
	}
	return 0
}

// CompareSemver returns -1 if current < latest, 0 if equal (or invalid), and 1 if current > latest.
// Delegates to Rust core update.compare_semver when libscena_core.so is available.
func CompareSemver(current, latest string) int {
	stripLinux := func(raw string) string {
		s := strings.TrimSpace(raw)
		if strings.HasSuffix(strings.ToLower(s), "-linux") {
			return s[:len(s)-len("-linux")]
		}
		return s
	}
	if k := coreabi.Shared(); k != nil {
		if ord, err := k.CompareSemver(stripLinux(current), stripLinux(latest)); err == nil {
			return ord
		}
	}
	a, preA, okA := parseSemver(current)
	b, preB, okB := parseSemver(latest)
	if !okA || !okB {
		return 0
	}
	for i := 0; i < 3; i++ {
		if a[i] < b[i] {
			return -1
		}
		if a[i] > b[i] {
			return 1
		}
	}
	return comparePrerelease(preA, preB)
}

// IsSafeReleaseURL validates that raw is an HTTPS URL pointing strictly inside Scena's GitHub Releases path.
// Delegates to Rust core update.validate_release_url when libscena_core.so is available.
func IsSafeReleaseURL(raw string) bool {
	if k := coreabi.Shared(); k != nil {
		if res, err := k.ValidateReleaseURL(raw); err == nil {
			return res.Valid
		}
	}
	trimmed := strings.TrimSpace(raw)
	if !strings.HasPrefix(trimmed, ReleasesURLPrefix) {
		return false
	}
	u, err := url.Parse(trimmed)
	if err != nil || u.User != nil {
		return false
	}
	if !strings.EqualFold(u.Scheme, "https") || !strings.EqualFold(u.Host, "github.com") {
		return false
	}
	if !strings.HasPrefix(u.Path, "/xiaolai/scena/releases/") || strings.Contains(u.Path, "..") {
		return false
	}
	return true
}

// AutoUpdateCheckInterval bounds background startup release checks to once per 24h.
const AutoUpdateCheckInterval = 24 * time.Hour

// ShouldAutoCheckUpdates reports whether a silent background update check is due.
func ShouldAutoCheckUpdates(enabled *bool, lastCheckUnix int64, now time.Time) bool {
	if enabled != nil && !*enabled {
		return false
	}
	if lastCheckUnix <= 0 {
		return true
	}
	return now.Sub(time.Unix(lastCheckUnix, 0)) >= AutoUpdateCheckInterval
}

// CheckLatestRelease queries GitHub Releases (10s timeout) and validates the returned release link.
func CheckLatestRelease(ctx context.Context, currentVersion, apiURL string) (LatestReleaseInfo, bool, error) {
	info, _, _, hasUpdate, err := CheckLatestReleaseConditional(ctx, currentVersion, apiURL, "", nil)
	return info, hasUpdate, err
}

// CheckLatestReleaseConditional sends If-None-Match when prevETag is non-empty so HTTP 304 Not Modified
// reuses the cached release metadata without consuming GitHub's 60 req/hr unauthenticated rate limit.
func CheckLatestReleaseConditional(ctx context.Context, currentVersion, apiURL, prevETag string, cached *LatestReleaseInfo) (info LatestReleaseInfo, newETag string, notModified bool, hasUpdate bool, err error) {
	if strings.TrimSpace(apiURL) == "" {
		apiURL = LatestReleaseAPIURL
	}
	reqCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, apiURL, nil)
	if err != nil {
		return LatestReleaseInfo{}, "", false, false, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "Scena/"+strings.TrimSpace(currentVersion))
	etag := strings.TrimSpace(prevETag)
	if etag != "" {
		req.Header.Set("If-None-Match", etag)
	}

	client := &http.Client{Timeout: 10 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return LatestReleaseInfo{}, "", false, false, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotModified {
		newETag = strings.TrimSpace(resp.Header.Get("ETag"))
		if newETag == "" {
			newETag = etag
		}
		if cached != nil && strings.TrimSpace(cached.TagName) != "" && IsSafeReleaseURL(cached.HTMLURL) {
			return *cached, newETag, true, CompareSemver(currentVersion, cached.TagName) < 0, nil
		}
		return LatestReleaseInfo{}, newETag, true, false, nil
	}
	if resp.StatusCode != http.StatusOK {
		return LatestReleaseInfo{}, "", false, false, fmt.Errorf("unexpected status %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return LatestReleaseInfo{}, "", false, false, err
	}
	if err := json.Unmarshal(body, &info); err != nil {
		return LatestReleaseInfo{}, "", false, false, err
	}
	if strings.TrimSpace(info.TagName) == "" {
		return LatestReleaseInfo{}, "", false, false, fmt.Errorf("missing tag_name")
	}
	if !IsSafeReleaseURL(info.HTMLURL) {
		return LatestReleaseInfo{}, "", false, false, fmt.Errorf("unsafe release url")
	}
	newETag = strings.TrimSpace(resp.Header.Get("ETag"))
	hasUpdate = CompareSemver(currentVersion, info.TagName) < 0
	return info, newETag, false, hasUpdate, nil
}
