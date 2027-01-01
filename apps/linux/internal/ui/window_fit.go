package ui

import (
	"math"
	"strings"
	"time"

	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

const (
	windowFitModeOff          = "off"
	windowFitModeOnVideoStart = "onVideoStart"
	windowFitModeFitAndLock   = "fitAndLock"

	cropPollInterval = 250 * time.Millisecond
)

var windowFitModeIDs = []string{
	windowFitModeOff,
	windowFitModeOnVideoStart,
	windowFitModeFitAndLock,
}

// windowFitInput captures all window-fit inputs in a toolkit-free struct for unit testing.
type windowFitInput struct {
	Mode           string
	RouteKind      string
	HasVideo       bool
	IsPodcast      bool
	IsFullscreen   bool
	IsMaximized    bool
	AspectOverride string
	VideoDW        float64
	VideoDH        float64
	RotationDeg    int
	CurrentWidth   int
	CurrentHeight  int
	ChromeInsets   coreabi.WindowInsets
	WorkArea       coreabi.WindowRect
	MinStageWidth  int
	MinStageHeight int
	Policy         coreabi.WindowSizingPolicy
	Force          bool
}

// windowFitController tracks browse vs ephemeral video-fitted geometry without polluting persisted prefs.
type windowFitController struct {
	browseWidth     int
	browseHeight    int
	hasBrowseSize   bool
	videoFittedSize *coreabi.WindowSize
	lastFittedRatio *float64
	relaxedMinSize  bool
}

func newWindowFitController(initW, initH int) *windowFitController {
	c := &windowFitController{}
	c.RecordBrowseSize(initW, initH, false, false)
	return c
}

func (c *windowFitController) RecordBrowseSize(w, h int, isFullscreen, isMaximized bool) {
	if c == nil || isFullscreen || isMaximized || c.videoFittedSize != nil {
		return
	}
	if w >= WindowMinWidth && h >= WindowMinHeight {
		c.browseWidth = w
		c.browseHeight = h
		c.hasBrowseSize = true
	}
}

func (c *windowFitController) PersistableWindowSize(curW, curH int) (int, int, bool) {
	if c != nil && c.videoFittedSize != nil && c.hasBrowseSize {
		return c.browseWidth, c.browseHeight, true
	}
	if curW >= WindowMinWidth && curH >= WindowMinHeight {
		return curW, curH, true
	}
	return 0, 0, false
}

func (c *windowFitController) ResetForNewMedia() {
	if c == nil {
		return
	}
	c.lastFittedRatio = nil
}

func (c *windowFitController) PrepareLeaveVideo(restorePref bool) (int, int, bool) {
	if c == nil {
		return 0, 0, false
	}
	hadFitted := c.videoFittedSize != nil
	c.videoFittedSize = nil
	c.lastFittedRatio = nil
	if restorePref && hadFitted && c.hasBrowseSize {
		return c.browseWidth, c.browseHeight, true
	}
	return 0, 0, false
}

func (c *windowFitController) ShouldRelaxMinSize(routeKind string, hasVideo, sidebarCollapsed bool) bool {
	return routeKind == "cinema" && hasVideo && sidebarCollapsed
}

func (c *windowFitController) TargetMinSize(routeKind string, hasVideo, sidebarCollapsed bool) (int, int) {
	if c.ShouldRelaxMinSize(routeKind, hasVideo, sidebarCollapsed) {
		return CinemaStageMinWidth, CinemaStageMinHeight
	}
	return WindowMinWidth, WindowMinHeight
}

func (c *windowFitController) SetRelaxedMinSize(relaxed bool) bool {
	if c == nil || c.relaxedMinSize == relaxed {
		return false
	}
	c.relaxedMinSize = relaxed
	return true
}

func (c *windowFitController) ShouldSkipFit(in windowFitInput) (bool, string) {
	if in.IsFullscreen {
		return true, "fullscreen"
	}
	if in.IsMaximized {
		return true, "maximized"
	}
	if in.RouteKind != "cinema" {
		return true, "not_cinema"
	}
	if !in.HasVideo {
		return true, "no_video"
	}
	if in.IsPodcast {
		return true, "podcast"
	}
	if !in.Force && strings.EqualFold(strings.TrimSpace(in.AspectOverride), "fill") {
		return true, "fill_mode"
	}
	mode := strings.TrimSpace(in.Mode)
	if mode == "" {
		mode = windowFitModeOnVideoStart
	}
	if !in.Force && mode == windowFitModeOff {
		return true, "mode_off"
	}
	if in.VideoDW <= 0 || in.VideoDH <= 0 {
		return true, "no_video_dims"
	}
	return false, ""
}

func computeWindowChromeInsets(sidebarVisible bool, sidebarWidth int, headerVisible bool, headerHeight int, inspectorVisible bool, inspectorWidth int) coreabi.WindowInsets {
	var out coreabi.WindowInsets
	if sidebarVisible && sidebarWidth > 0 {
		out.Left = float64(sidebarWidth)
	}
	if inspectorVisible && inspectorWidth > 0 {
		out.Right = float64(inspectorWidth)
	}
	if headerVisible && headerHeight > 0 {
		out.Top = float64(headerHeight)
	}
	return out
}

func (c *windowFitController) Evaluate(k *coreabi.Kernel, in windowFitInput) (coreabi.FitVideoAspectResponse, bool, error) {
	if c == nil || k == nil {
		return coreabi.FitVideoAspectResponse{}, false, nil
	}
	if skip, reason := c.ShouldSkipFit(in); skip {
		return coreabi.FitVideoAspectResponse{ShouldResize: false, Reason: reason}, false, nil
	}
	if in.CurrentWidth <= 0 || in.CurrentHeight <= 0 {
		in.CurrentWidth = WindowDefaultWidth
		in.CurrentHeight = WindowDefaultHeight
	}
	if in.WorkArea.Width <= 0 || in.WorkArea.Height <= 0 {
		in.WorkArea = coreabi.WindowRect{
			X:      0,
			Y:      0,
			Width:  float64(WindowDefaultWidth),
			Height: float64(WindowDefaultHeight),
		}
	}
	if in.MinStageWidth <= 0 {
		in.MinStageWidth = CinemaStageMinWidth
	}
	if in.MinStageHeight <= 0 {
		in.MinStageHeight = CinemaStageMinHeight
	}
	policy := in.Policy
	if policy == "" {
		policy = coreabi.SizingPolicyPreserveArea
	}
	var aspectOverride *string
	if ov := strings.TrimSpace(in.AspectOverride); ov != "" && !strings.EqualFold(ov, "auto") {
		if !(in.Force && strings.EqualFold(ov, "fill")) {
			aspectOverride = &ov
		}
	}
	var lastRatio *float64
	if !in.Force && c.lastFittedRatio != nil {
		r := *c.lastFittedRatio
		lastRatio = &r
	}
	req := coreabi.FitVideoAspectRequest{
		VideoDW:        in.VideoDW,
		VideoDH:        in.VideoDH,
		RotationDeg:    in.RotationDeg,
		AspectOverride: aspectOverride,
		CurrentWindowRect: coreabi.WindowRect{
			X:      0,
			Y:      0,
			Width:  float64(in.CurrentWidth),
			Height: float64(in.CurrentHeight),
		},
		ChromeInsets:    in.ChromeInsets,
		OSBorderInsets:  coreabi.WindowSize{Width: 0, Height: 0},
		WorkAreaRect:    in.WorkArea,
		MinStageSize:    coreabi.WindowSize{Width: float64(in.MinStageWidth), Height: float64(in.MinStageHeight)},
		SizingPolicy:    policy,
		LastFittedRatio: lastRatio,
		Force:           in.Force,
	}
	resp, err := k.FitVideoAspect(req)
	if err != nil {
		return coreabi.FitVideoAspectResponse{}, false, err
	}
	if resp.ShouldResize {
		if c.videoFittedSize == nil && !in.IsFullscreen && !in.IsMaximized {
			c.RecordBrowseSize(in.CurrentWidth, in.CurrentHeight, false, false)
		}
		sz := coreabi.WindowSize{
			Width:  resp.TargetWindowRect.Width,
			Height: resp.TargetWindowRect.Height,
		}
		c.videoFittedSize = &sz
		ratio := resp.EffectiveRatio
		c.lastFittedRatio = &ratio
	} else if resp.Reason == "already_fitted" {
		ratio := resp.EffectiveRatio
		c.lastFittedRatio = &ratio
	}
	return resp, true, nil
}

func (mw *MainWindow) cinemaHasActiveVideo() bool {
	if mw == nil || mw.Cinema == nil {
		return false
	}
	return miniPlayerShowsVideo(mw.Cinema.activeURI) && mw.Cinema.activePodcastEpID == ""
}

func (mw *MainWindow) updateCinemaMinSize() {
	if mw == nil || mw.Win == nil || mw.windowFit == nil {
		return
	}
	collapsed := mw.SplitView == nil || mw.SplitView.GetCollapsed()
	hasVideo := mw.cinemaHasActiveVideo()
	relaxed := mw.windowFit.ShouldRelaxMinSize(mw.activeRoute.Kind, hasVideo, collapsed)
	if mw.windowFit.SetRelaxedMinSize(relaxed) {
		minW, minH := mw.windowFit.TargetMinSize(mw.activeRoute.Kind, hasVideo, collapsed)
		mw.Win.SetSizeRequest(int32(minW), int32(minH))
	}
	if mw.Cinema != nil {
		stageW := int(mw.Win.GetWidth())
		if !collapsed {
			stageW -= int(SpinaSpacePx("sidebarMinWidth", 220))
		}
		mw.Cinema.SetCompactHUD(shouldUseCompactCinemaHUD(stageW, mw.narrowMode))
		mw.syncCompactHeaderChrome(stageW)
	}
}

func (mw *MainWindow) cancelPendingWindowFitSources() {
	if mw == nil {
		return
	}
	if mw.restoreResizableID != 0 {
		glib.SourceRemove(mw.restoreResizableID)
		mw.restoreResizableID = 0
	}
	if mw.breakpointRefitID != 0 {
		glib.SourceRemove(mw.breakpointRefitID)
		mw.breakpointRefitID = 0
	}
}

func (mw *MainWindow) scheduleBreakpointRefit() {
	if mw == nil || mw.activeRoute.Kind != "cinema" || !mw.cinemaHasActiveVideo() {
		return
	}
	if mw.Cinema != nil {
		mw.Cinema.lastFitDims = [2]float64{}
	}
	if mw.windowFit != nil {
		mw.windowFit.ResetForNewMedia()
	}
	if mw.breakpointRefitID == 0 {
		mw.breakpointRefitID = glib.IdleAdd(&mw.onBreakpointRefit, 0)
	}
}

func shouldHideHeaderNavButtons(routeKind string, stageWidth int, narrowMode bool) bool {
	return routeKind == "cinema" && shouldUseCompactCinemaHUD(stageWidth, narrowMode)
}

func (mw *MainWindow) syncCompactHeaderChrome(stageWidth int) {
	if mw == nil {
		return
	}
	showNav := !shouldHideHeaderNavButtons(mw.activeRoute.Kind, stageWidth, mw.narrowMode)
	if mw.navBackBtn != nil {
		mw.navBackBtn.SetVisible(showNav)
	}
	if mw.navFwdBtn != nil {
		mw.navFwdBtn.SetVisible(showNav)
	}
}

func shouldUseCompactCinemaHUD(stageWidth int, narrowMode bool) bool {
	breakpoint := int(SpinaSpacePx("cinemaCompactHudBreakpoint", 560))
	return narrowMode || (stageWidth > 0 && stageWidth < breakpoint)
}

// SetCompactHUD hides secondary Cinema HUD controls when narrow/portrait so GTK min width drops below 380px.
func (v *CinemaView) SetCompactHUD(compact bool) {
	if v == nil {
		return
	}
	showFull := !compact
	if v.sourcePill != nil {
		v.sourcePill.SetVisible(showFull)
	}
	if v.audioDrop != nil {
		v.audioDrop.SetVisible(showFull)
	}
	if v.subDrop != nil {
		v.subDrop.SetVisible(showFull)
	}
	if v.sleepDrop != nil {
		v.sleepDrop.SetVisible(showFull)
	}
	if v.prevBtn != nil {
		v.prevBtn.SetVisible(showFull)
	}
	if v.nextBtn != nil {
		v.nextBtn.SetVisible(showFull)
	}
	if v.loopBtn != nil {
		v.loopBtn.SetVisible(showFull)
	}
	if v.speedDrop != nil {
		v.speedDrop.SetVisible(showFull)
	}
	if v.volScale != nil {
		v.volScale.SetVisible(showFull)
	}
}

func (mw *MainWindow) readMonitorWorkArea() coreabi.WindowRect {
	if mw != nil && mw.Win != nil {
		if disp := gdk.DisplayGetDefault(); disp != nil {
			if surf := mw.Win.GetSurface(); surf != nil {
				if mon := disp.GetMonitorAtSurface(surf); mon != nil {
					var geo gdk.Rectangle
					mon.GetGeometry(&geo)
					if geo.Width > 0 && geo.Height > 0 {
						// Wayland exposes monitor-local dimensions without client global (x, y) placement.
						return coreabi.WindowRect{
							X:      0,
							Y:      0,
							Width:  float64(geo.Width),
							Height: float64(geo.Height),
						}
					}
				}
			}
		}
	}
	return coreabi.WindowRect{
		X:      0,
		Y:      0,
		Width:  float64(WindowDefaultWidth),
		Height: float64(WindowDefaultHeight),
	}
}

func (mw *MainWindow) computeCurrentChromeInsets() coreabi.WindowInsets {
	sidebarVisible := false
	sidebarWidth := 0
	if mw.SplitView != nil && !mw.SplitView.GetCollapsed() {
		sidebarVisible = true
		if mw.sidebarPage != nil {
			sidebarWidth = int(mw.sidebarPage.GetWidth())
		}
		if sidebarWidth <= 0 {
			sidebarWidth = int(SpinaSpacePx("sidebarMinWidth", 220))
		}
	}
	headerVisible := mw.contentTV == nil || mw.contentTV.GetRevealTopBars()
	headerHeight := 0
	if headerVisible {
		headerHeight = int(SpinaSpacePx("toolbarHeight", 44))
	}
	inspectorVisible := mw.Cinema != nil && mw.Cinema.splitView != nil && !mw.Cinema.splitView.GetCollapsed() && mw.Cinema.splitView.GetShowSidebar()
	inspectorWidth := 0
	if inspectorVisible {
		inspectorWidth = int(sizeInspectorPaneWidth)
	}
	return computeWindowChromeInsets(sidebarVisible, sidebarWidth, headerVisible, headerHeight, inspectorVisible, inspectorWidth)
}

func abs32(v int32) int32 {
	if v < 0 {
		return -v
	}
	return v
}

// applyWindowTargetSize sets default size before mapping and pulses fixed bounds briefly after mapping
// so Wayland/xdg_toplevel compositors apply programmatic aspect-ratio resizes while keeping the window resizable.
func (mw *MainWindow) applyWindowTargetSize(w, h int32) {
	if mw == nil || mw.Win == nil || w <= 0 || h <= 0 {
		return
	}
	mw.Win.SetDefaultSize(w, h)
	if !mw.Win.GetMapped() {
		return
	}
	curW := mw.Win.GetWidth()
	curH := mw.Win.GetHeight()
	if curW <= 0 || curH <= 0 || (abs32(curW-w) <= 1 && abs32(curH-h) <= 1) {
		return
	}
	if mw.restoreResizableID != 0 {
		glib.SourceRemove(mw.restoreResizableID)
		mw.restoreResizableID = 0
	}
	mw.Win.SetSizeRequest(w, h)
	mw.Win.SetResizable(false)
	mw.restoreResizableID = glib.TimeoutAdd(150, &mw.onRestoreResizable, 0)
}

// isEffectivelyMaximized guards against Wayland/Hyprland reporting maximized state on floating
// windows that are substantially smaller than the monitor work area.
func isEffectivelyMaximized(isMaximized bool, curW, curH int, workArea coreabi.WindowRect) bool {
	if !isMaximized || curW <= 0 || curH <= 0 || workArea.Width <= 0 || workArea.Height <= 0 {
		return false
	}
	return float64(curW) >= workArea.Width*0.95 && float64(curH) >= workArea.Height*0.95
}

func (mw *MainWindow) fitCinemaWindow(policy coreabi.WindowSizingPolicy, force bool, showOSD bool) {
	if mw == nil || mw.Win == nil || mw.Cinema == nil || mw.windowFit == nil || mw.App == nil || mw.App.Kernel == nil {
		return
	}
	if mw.Cinema.player == nil {
		return
	}
	dims := mw.Cinema.player.VideoDisplayDims()
	if dims.DW <= 0 || dims.DH <= 0 {
		return
	}
	collapsed := mw.SplitView == nil || mw.SplitView.GetCollapsed()
	minW, minH := mw.windowFit.TargetMinSize(mw.activeRoute.Kind, mw.cinemaHasActiveVideo(), collapsed)
	curW := int(mw.Win.GetWidth())
	curH := int(mw.Win.GetHeight())
	workArea := mw.readMonitorWorkArea()
	in := windowFitInput{
		Mode:           mw.App.Prefs.WindowAspectFitMode(),
		RouteKind:      mw.activeRoute.Kind,
		HasVideo:       mw.cinemaHasActiveVideo(),
		IsPodcast:      mw.Cinema.activePodcastEpID != "",
		IsFullscreen:   mw.Win.IsFullscreen(),
		IsMaximized:    isEffectivelyMaximized(mw.Win.IsMaximized(), curW, curH, workArea),
		AspectOverride: mw.Cinema.aspectOverride,
		VideoDW:        dims.DW,
		VideoDH:        dims.DH,
		RotationDeg:    dims.RotateDeg,
		CurrentWidth:   curW,
		CurrentHeight:  curH,
		ChromeInsets:   mw.computeCurrentChromeInsets(),
		WorkArea:       workArea,
		MinStageWidth:  minW,
		MinStageHeight: minH,
		Policy:         policy,
		Force:          force,
	}
	mw.updateCinemaMinSize()
	resp, ok, err := mw.windowFit.Evaluate(mw.App.Kernel, in)
	if err != nil || !ok {
		return
	}
	if resp.ShouldResize && mw.SplitView != nil && !mw.SplitView.GetCollapsed() && resp.TargetWindowRect.Width <= float64(BreakpointWidthSP) {
		mw.narrowMode = true
		mw.SplitView.SetCollapsed(true)
		mw.SplitView.SetShowContent(true)
		mw.updateCinemaMinSize()
		minW, minH = mw.windowFit.TargetMinSize(mw.activeRoute.Kind, mw.cinemaHasActiveVideo(), true)
		in.ChromeInsets = mw.computeCurrentChromeInsets()
		in.MinStageWidth = minW
		in.MinStageHeight = minH
		in.Force = true
		resp, ok, err = mw.windowFit.Evaluate(mw.App.Kernel, in)
		if err != nil || !ok {
			return
		}
	}
	if resp.ShouldResize {
		w := int32(math.Round(resp.TargetWindowRect.Width))
		h := int32(math.Round(resp.TargetWindowRect.Height))
		if w > 0 && h > 0 {
			stageW := int(math.Round(resp.TargetStageSize.Width))
			mw.Cinema.SetCompactHUD(shouldUseCompactCinemaHUD(stageW, mw.narrowMode))
			mw.syncCompactHeaderChrome(stageW)
			mw.applyWindowTargetSize(w, h)
		}
		if showOSD {
			mw.Cinema.ShowOSD(windowFitOSDText(policy))
		}
	} else if showOSD && force {
		mw.Cinema.ShowOSD(windowFitOSDText(policy))
	}
}

func windowFitOSDText(policy coreabi.WindowSizingPolicy) string {
	switch policy {
	case coreabi.SizingPolicyScale1x:
		return state.Tr("menu.actualVideoSize", "Actual Size (100%)")
	case coreabi.SizingPolicyScale2x:
		return state.Tr("menu.doubleVideoSize", "Double Size (200%)")
	default:
		return state.Tr("osd.windowFitted", "Window Fitted")
	}
}

func (mw *MainWindow) onLeaveCinemaForWindowFit() {
	if mw == nil || mw.windowFit == nil || mw.Win == nil {
		return
	}
	restorePref := mw.App != nil && mw.App.Prefs != nil && mw.App.Prefs.RestoreWindowOnLeaveVideo()
	if rw, rh, shouldRestore := mw.windowFit.PrepareLeaveVideo(restorePref); shouldRestore {
		mw.updateCinemaMinSize()
		if !mw.Win.IsFullscreen() && !isEffectivelyMaximized(mw.Win.IsMaximized(), int(mw.Win.GetWidth()), int(mw.Win.GetHeight()), mw.readMonitorWorkArea()) {
			mw.applyWindowTargetSize(int32(rw), int32(rh))
		}
		return
	}
	mw.updateCinemaMinSize()
}

func (mw *MainWindow) onCinemaVideoDimsChanged(dims mpv.VideoDisplayDims) {
	if mw == nil || mw.Cinema == nil || dims.DW <= 0 || dims.DH <= 0 {
		return
	}
	mw.updateCinemaMinSize()
	mw.fitCinemaWindow(coreabi.SizingPolicyPreserveArea, false, false)
	if mw.Cinema.miniWin != nil && mw.Cinema.miniWin.GetVisible() {
		mw.Cinema.syncMiniPlayer()
	}
}

type windowFitShortcutAction string

const (
	shortcutNone          windowFitShortcutAction = ""
	shortcutFitWindow     windowFitShortcutAction = "fit"
	shortcutActualSize1x  windowFitShortcutAction = "1x"
	shortcutDoubleSize2x  windowFitShortcutAction = "2x"
	shortcutToggleCrop    windowFitShortcutAction = "crop"
	shortcutToggleMiniWin windowFitShortcutAction = "mini"
)

func resolveWindowFitShortcut(keyval uint32, mods gdk.ModifierType, routeKind string) windowFitShortcutAction {
	ctrl := (mods & gdk.ControlMaskValue) != 0
	alt := (mods & gdk.AltMaskValue) != 0
	shift := (mods & gdk.ShiftMaskValue) != 0
	if ctrl && shift && !alt && (keyval == 'm' || keyval == 'M') {
		return shortcutToggleMiniWin
	}
	if routeKind != "cinema" {
		return shortcutNone
	}
	if ctrl && alt && !shift {
		if keyval == uint32(gdk.KEY_1) {
			return shortcutActualSize1x
		}
		if keyval == uint32(gdk.KEY_2) {
			return shortcutDoubleSize2x
		}
	}
	if !ctrl && !alt && shift {
		if keyval == 'f' || keyval == 'F' {
			return shortcutFitWindow
		}
		if keyval == 'c' || keyval == 'C' {
			return shortcutToggleCrop
		}
	}
	return shortcutNone
}

func (v *CinemaView) handleWindowFitKey(keyval uint32, mods gdk.ModifierType) bool {
	switch resolveWindowFitShortcut(keyval, mods, "cinema") {
	case shortcutFitWindow:
		if v.mw != nil {
			v.mw.fitCinemaWindow(coreabi.SizingPolicyPreserveArea, true, true)
		}
		return true
	case shortcutToggleCrop:
		v.ToggleAutoCropBlackBars()
		return true
	default:
		return false
	}
}

// ToggleAutoCropBlackBars flips the opt-in cropdetect preference and updates libmpv immediately.
func (v *CinemaView) ToggleAutoCropBlackBars() {
	if v == nil || v.app == nil || v.app.Prefs == nil {
		return
	}
	next := !v.app.Prefs.Snapshot().AutoCropBlackBars
	_ = v.app.Prefs.Update(func(p *models.Preferences) { p.AutoCropBlackBars = next })
	v.SetAutoCropBlackBars(next)
	if next {
		v.ShowOSD(state.Tr("osd.autoCropOn", "Auto-Crop On"))
	} else {
		v.ShowOSD(state.Tr("osd.autoCropOff", "Auto-Crop Off"))
	}
}

// SetAutoCropBlackBars enables or clears libmpv lavfi cropdetect and resets cached fit dims.
func (v *CinemaView) SetAutoCropBlackBars(enabled bool) {
	if v == nil || v.player == nil {
		return
	}
	v.lastFitDims = [2]float64{}
	v.lastCropPollAt = time.Time{}
	v.player.SetAutoCropBlackBars(enabled)
}

func (v *CinemaView) pollWindowFitAndCrop() {
	if v == nil || v.player == nil || !miniPlayerShowsVideo(v.activeURI) {
		return
	}
	if v.player.AutoCropBlackBars() && (v.lastCropPollAt.IsZero() || time.Since(v.lastCropPollAt) >= cropPollInterval) {
		v.lastCropPollAt = time.Now()
		if _, changed := v.player.PollCropDetect(); changed {
			v.lastFitDims = [2]float64{}
			v.cropReconfigPumpUntil = time.Now().Add(1500 * time.Millisecond)
		}
	}
	if v.player.AutoCropBlackBars() && v.isPlaying && v.surface != nil && v.surface.GLArea != nil &&
		(time.Now().Before(v.cropReconfigPumpUntil) || v.player.FramesRendered() < 10) {
		v.surface.GLArea.QueueRender()
	}
	dims := v.player.VideoDisplayDims()
	if dims.DW > 0 && dims.DH > 0 {
		if math.Abs(dims.DW-v.lastFitDims[0]) > 1.0 || math.Abs(dims.DH-v.lastFitDims[1]) > 1.0 {
			v.lastFitDims = [2]float64{dims.DW, dims.DH}
			if v.mw != nil {
				v.mw.onCinemaVideoDimsChanged(dims)
			}
		}
	}
}

func miniPlayerWindowSize(showVideo bool, videoRatio float64) (int32, int32) {
	defW := float64(SpinaSpacePx("miniDefaultWidth", 420))
	defH := float64(SpinaSpacePx("miniDefaultHeight", 236))
	minW := float64(SpinaSpacePx("miniMinWidth", 280))
	minH := float64(SpinaSpacePx("miniMinHeight", 158))
	controlsH := defH - minH + float64(SpinaSpacePx("controlLg", 40))*1.5
	if !showVideo {
		return int32(math.Round(defW)), int32(math.Round(minH))
	}
	if videoRatio <= 0 || math.IsNaN(videoRatio) || math.IsInf(videoRatio, 0) {
		videoRatio = 16.0 / 9.0
	}
	targetW := defW
	targetH := targetW / videoRatio
	if targetH > defW {
		targetH = defW
		targetW = math.Max(minW, targetH*videoRatio)
	}
	if targetH < minH*0.75 {
		targetH = minH * 0.75
	}
	return int32(math.Round(math.Max(minW, targetW))), int32(math.Round(math.Max(minH, targetH+controlsH)))
}

// formatFitModeLabel resolves the localized Preferences label for a windowAspectFitMode value.
func formatFitModeLabel(mode string) string {
	switch mode {
	case windowFitModeOff:
		return state.Tr("settings.windowAspectFitOff", "Off")
	case windowFitModeFitAndLock:
		return state.Tr("settings.windowAspectFitAndLock", "Fit and Lock")
	default:
		return state.Tr("settings.windowAspectFitOnVideoStart", "On Video Start")
	}
}

func (v *CinemaView) miniVideoAspectRatio() float64 {
	if v == nil || v.player == nil || !miniPlayerShowsVideo(v.activeURI) {
		return 16.0 / 9.0
	}
	dims := v.player.VideoDisplayDims()
	if dims.DW <= 0 || dims.DH <= 0 {
		return 16.0 / 9.0
	}
	w, h := dims.DW, dims.DH
	rot := ((dims.RotateDeg % 360) + 360) % 360
	if rot == 90 || rot == 270 {
		w, h = h, w
	}
	if h <= 0 {
		return 16.0 / 9.0
	}
	return w / h
}
