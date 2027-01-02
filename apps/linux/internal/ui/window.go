package ui

import (
	"fmt"
	"path/filepath"
	"slices"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

type MainWindow struct {
	App          *AppController
	Win          *adw.ApplicationWindow
	SplitView    *adw.NavigationSplitView
	ToastOverlay *adw.ToastOverlay
	ContentStack *gtk.Stack
	ContentTitle *adw.WindowTitle
	Sidebar      *SidebarView
	Banner       *adw.Banner
	MigBanner    *adw.Banner

	imdbPillBtn   *gtk.Button
	imdbPillLbl   *gtk.Label
	doubanPillBtn *gtk.Button
	doubanPillLbl *gtk.Label
	menuBtn       *gtk.MenuButton
	sidebarToggle *gtk.Button
	openFileBtn   *gtk.Button
	prefsBtn      *gtk.Button
	sidebarPage   *adw.NavigationPage
	contentTV     *adw.ToolbarView
	activeRatings *state.TitleRatingsResult
	onIMDbPill    func(gtk.Button)
	onDoubanPill  func(gtk.Button)

	RecentlyEnjoyed *RecentlyEnjoyedView
	Cinema          *CinemaView
	LocalMedia      *LocalMediaView
	Podcasts        *PodcastsView
	VideoWall       *VideoWallView
	WebChannel      *WebChannelView

	prefsDlg          *PreferencesDialogHolder
	shortcutsDlg      *adw.Dialog
	streamURLDlg      *adw.AlertDialog
	streamURLEnt      *gtk.Entry
	onStreamURLResp   func(adw.AlertDialog, string)
	confirmDlg        *adw.AlertDialog
	confirmAction     func()
	onConfirmResponse func(adw.AlertDialog, string)

	navHistory        *navHistoryStack
	inHistoryJump     bool
	navBackBtn        *gtk.Button
	navFwdBtn         *gtk.Button
	onNavBack         func(gtk.Button)
	onNavForward      func(gtk.Button)
	activeRoute       models.Route
	activeMediaStage  string
	audioSession      coreabi.AudioSessionState
	narrowMode        bool
	sidebarHiddenWide bool
	hiddenMutedWeb    bool
	forceQuitting     bool
	webFS             WebChannelFullscreenState
	windowFit         *windowFitController

	// Keep signal callbacks alive for the window lifetime (purego maxCB safety).
	fullscreenNotify    notifySlot
	onCloseRequest      func(gtk.Window) bool
	onBreakpointApply   func(adw.Breakpoint)
	onBreakpointUnapply func(adw.Breakpoint)
	breakpointRefitID   uint32
	onBreakpointRefit   glib.SourceFunc
	restoreResizableID  uint32
	onRestoreResizable  glib.SourceFunc
	onSidebarToggle     func(gtk.Button)
	onOpenPrefs         func(gtk.Button)
	onOpenFile          func(gtk.Button)
	onMigDismiss        func(adw.Banner)
	onKeyPressed        func(gtk.EventControllerKey, uint32, uint32, gdk.ModifierType) bool
	onQuitKeyPressed    func(gtk.EventControllerKey, uint32, uint32, gdk.ModifierType) bool
	onQuitKeyReleased   func(gtk.EventControllerKey, uint32, uint32, gdk.ModifierType)
	onQuitFocusLeave    func(gtk.EventControllerFocus)
}

func NewMainWindow(appCtrl *AppController) *MainWindow {
	mw := &MainWindow{
		App:              appCtrl,
		activeRoute:      models.Route{Kind: "recently-enjoyed"},
		activeMediaStage: "cinema",
		audioSession:     coreabi.DefaultAudioSessionState(),
		navHistory:       newNavHistoryStack(models.Route{Kind: "recently-enjoyed"}),
	}

	win := adw.NewApplicationWindow(&appCtrl.AdwApp.Application)
	win.SetTitle(state.Tr("app.name", "Scena"))
	defW, defH := int32(WindowDefaultWidth), int32(WindowDefaultHeight)
	if snap := appCtrl.Prefs.Snapshot(); snap.WindowWidth >= WindowMinWidth && snap.WindowHeight >= WindowMinHeight {
		defW, defH = int32(snap.WindowWidth), int32(snap.WindowHeight)
	}
	win.SetDefaultSize(defW, defH)
	win.SetSizeRequest(int32(WindowMinWidth), int32(WindowMinHeight))
	mw.Win = win
	mw.windowFit = newWindowFitController(int(defW), int(defH))
	mw.fullscreenNotify.watchBool(&win.Object, win.IsFullscreen, func(fs bool) {
		if mw.App != nil && mw.App.SNI != nil {
			mw.App.SNI.SetSuspended(fs)
		}
		mw.applyWebChannelFullscreenAction(mw.webFS.OnWindowFullscreenChanged(fs))
	})
	mw.onCloseRequest = func(_ gtk.Window) bool {
		if !mw.forceQuitting && mw.App != nil && mw.App.Prefs.Snapshot().CloseToTray &&
			mw.App.SNI != nil && mw.App.SNI.IsRegistered() {
			mw.HideToTray()
			return true
		}
		mw.cancelPendingWindowFitSources()
		return false
	}
	win.ConnectCloseRequest(&mw.onCloseRequest)

	toastOverlay := adw.NewToastOverlay()
	mw.ToastOverlay = toastOverlay

	split := adw.NewNavigationSplitView()
	split.SetMinSidebarWidth(220)
	split.SetMaxSidebarWidth(300)
	split.SetSidebarWidthFraction(0.22)
	mw.SplitView = split

	// Adaptive breakpoint: collapse sidebar smoothly at <= 760sp while tracking narrowMode (P0-6).
	cond := adw.BreakpointConditionParse("max-width: 760sp")
	bp := adw.NewBreakpoint(cond)
	mw.onBreakpointRefit = func(_ uintptr) bool {
		mw.breakpointRefitID = 0
		mw.fitCinemaWindow(coreabi.SizingPolicyPreserveArea, false, false)
		return false
	}
	mw.onRestoreResizable = func(_ uintptr) bool {
		mw.restoreResizableID = 0
		if mw.Win != nil {
			collapsed := mw.SplitView == nil || mw.SplitView.GetCollapsed()
			minW, minH := mw.windowFit.TargetMinSize(mw.activeRoute.Kind, mw.cinemaHasActiveVideo(), collapsed)
			mw.Win.SetSizeRequest(int32(minW), int32(minH))
			mw.Win.SetResizable(true)
		}
		return false
	}
	mw.onBreakpointApply = func(_ adw.Breakpoint) {
		mw.narrowMode = true
		mw.SplitView.SetCollapsed(true)
		mw.SplitView.SetShowContent(true)
		mw.updateCinemaMinSize()
		mw.scheduleBreakpointRefit()
	}
	mw.onBreakpointUnapply = func(_ adw.Breakpoint) {
		mw.narrowMode = false
		if !mw.webFS.IsActive() {
			mw.SplitView.SetCollapsed(mw.sidebarHiddenWide)
		}
		mw.SplitView.SetShowContent(true)
		mw.updateCinemaMinSize()
		mw.scheduleBreakpointRefit()
	}
	bp.ConnectApply(&mw.onBreakpointApply)
	bp.ConnectUnapply(&mw.onBreakpointUnapply)
	win.AddBreakpoint(bp)

	// Sidebar pane.
	sidebarTV := adw.NewToolbarView()
	sidebarHeader := adw.NewHeaderBar()
	sidebarTitle := adw.NewWindowTitle(state.Tr("app.name", "Scena"), "")
	sidebarHeader.SetTitleWidget(&sidebarTitle.Widget)

	menu := gio.NewMenu()
	menu.Append(state.Tr("action.openFile", "Open Media File…"), "win.open-file")
	menu.Append(state.Tr("action.openURL", "Open Stream URL…"), "win.open-url")
	menu.Append(state.Tr("action.closeMedia", "Close Media"), "win.close-media")
	menu.Append(state.Tr("nav.revealSecretPlugins", "Toggle Secret Channels"), "app.toggle-secret")
	menu.Append(state.Tr("updates.checkForUpdates", "Check for Updates…"), "app.check-updates")
	menu.Append(state.Tr("nav.settings", "Preferences"), "app.preferences")
	menu.Append(state.Tr("tray.quit", "Quit Scena"), "app.quit")
	menuBtn := gtk.NewMenuButton()
	menuBtn.SetIconName("open-menu-symbolic")
	menuBtn.SetTooltipText(state.Tr("a11y.mainMenu", "Main menu"))
	setA11yLabel(menuBtn, state.Tr("a11y.mainMenu", "Main menu"))
	menuBtn.SetMenuModel(&menu.MenuModel)
	menuBtn.SetPrimary(true)
	mw.menuBtn = menuBtn
	sidebarHeader.PackEnd(&menuBtn.Widget)
	sidebarTV.AddTopBar(&sidebarHeader.Widget)

	mw.Sidebar = NewSidebarView(
		appCtrl.Catalog.Channels,
		appCtrl.IsChannelVisible,
		func(route models.Route) {
			mw.Navigate(route)
			if mw.SplitView.GetCollapsed() {
				mw.SplitView.SetShowContent(true)
			}
		},
	)
	mw.Sidebar.SetCallbacks(mw.handleSidebarContextAction, mw.handleSidebarInlineMute)
	mw.RebuildSidebar()
	sidebarTV.SetContent(&mw.Sidebar.Root.Widget)
	sidebarPage := adw.NewNavigationPage(&sidebarTV.Widget, state.Tr("app.name", "Scena"))
	mw.sidebarPage = sidebarPage
	split.SetSidebar(sidebarPage)

	// Content pane.
	contentTV := adw.NewToolbarView()
	mw.contentTV = contentTV
	contentHeader := adw.NewHeaderBar()
	contentHeader.SetShowBackButton(false)
	mw.ContentTitle = adw.NewWindowTitle(state.Tr("nav.recentlyWatched", "Recently Enjoyed"), "")
	contentHeader.SetTitleWidget(&mw.ContentTitle.Widget)

	sidebarToggle := gtk.NewButtonFromIconName("sidebar-show-symbolic")
	sidebarToggle.SetTooltipText(state.Tr("a11y.toggleSidebar", "Toggle navigation sidebar"))
	setA11yLabel(sidebarToggle, state.Tr("a11y.toggleSidebar", "Toggle navigation sidebar"))
	mw.sidebarToggle = sidebarToggle
	mw.onSidebarToggle = func(_ gtk.Button) {
		nextCollapsed, nextShow := NextSidebarState(mw.narrowMode, mw.SplitView.GetCollapsed(), mw.SplitView.GetShowContent())
		if !mw.narrowMode {
			mw.sidebarHiddenWide = nextCollapsed
		}
		mw.SplitView.SetCollapsed(nextCollapsed)
		mw.SplitView.SetShowContent(nextShow)
		mw.updateCinemaMinSize()
	}
	sidebarToggle.ConnectClicked(&mw.onSidebarToggle)
	contentHeader.PackStart(&sidebarToggle.Widget)
	mw.navBackBtn, mw.navFwdBtn = mw.buildNavHistoryButtons()
	contentHeader.PackStart(&mw.navBackBtn.Widget)
	contentHeader.PackStart(&mw.navFwdBtn.Widget)

	imdbBtn, imdbLbl := makeRatingPillButton("scena-ch-imdb-symbolic", "scena-header-rating-imdb")
	mw.imdbPillBtn = imdbBtn
	mw.imdbPillLbl = imdbLbl
	mw.onIMDbPill = func(_ gtk.Button) { mw.OpenActiveIMDb() }
	imdbBtn.ConnectClicked(&mw.onIMDbPill)
	contentHeader.PackEnd(&imdbBtn.Widget)

	doubanBtn, doubanLbl := makeRatingPillButton("scena-ch-douban-symbolic", "scena-header-rating-douban")
	mw.doubanPillBtn = doubanBtn
	mw.doubanPillLbl = doubanLbl
	mw.onDoubanPill = func(_ gtk.Button) { mw.OpenActiveDouban() }
	doubanBtn.ConnectClicked(&mw.onDoubanPill)
	contentHeader.PackEnd(&doubanBtn.Widget)

	openFileBtn := gtk.NewButtonFromIconName("document-open-symbolic")
	openFileBtn.SetTooltipText(state.Tr("action.openFile", "Open local media file"))
	setA11yLabel(openFileBtn, state.Tr("action.openFile", "Open local media file"))
	mw.openFileBtn = openFileBtn
	mw.onOpenFile = func(_ gtk.Button) {
		mw.PromptOpenMediaFile()
	}
	openFileBtn.ConnectClicked(&mw.onOpenFile)
	contentHeader.PackEnd(&openFileBtn.Widget)

	prefsBtn := gtk.NewButtonFromIconName("emblem-system-symbolic")
	prefsBtn.SetTooltipText(state.Tr("nav.settings", "Preferences") + " (Ctrl+,)")
	setA11yLabel(prefsBtn, state.Tr("nav.settings", "Preferences"))
	mw.prefsBtn = prefsBtn
	mw.onOpenPrefs = func(_ gtk.Button) {
		mw.OpenPreferences()
	}
	prefsBtn.ConnectClicked(&mw.onOpenPrefs)
	contentHeader.PackEnd(&prefsBtn.Widget)
	contentTV.AddTopBar(&contentHeader.Widget)

	bodyBox := gtk.NewBox(gtk.OrientationVerticalValue, 0)
	mw.Banner = adw.NewBanner("")
	mw.Banner.SetRevealed(false)
	bodyBox.Append(&mw.Banner.Widget)

	if errText := appCtrl.KernelError(); errText != "" {
		mw.Banner.SetTitle(state.Tr("settings.coreUnavailable", "Core unavailable") + ": " + errText)
		mw.Banner.SetRevealed(true)
	} else if pErr := appCtrl.Prefs.CorruptError(); pErr != "" {
		mw.Banner.SetTitle(pErr)
		mw.Banner.SetRevealed(true)
	}

	// Honest one-time Unified Shared Profile migration notice when legacy per-channel UUID dirs exist (§6).
	mw.MigBanner = adw.NewBanner(state.Tr("settings.unifiedSharedProfile", "Unified Shared Profile"))
	mw.MigBanner.SetButtonLabel(state.Tr("action.dismiss", "Dismiss"))
	mw.MigBanner.SetRevealed(false)
	mw.onMigDismiss = func(_ adw.Banner) {
		mw.MigBanner.SetRevealed(false)
		_ = appCtrl.Prefs.Update(func(p *models.Preferences) { p.ProfileMigrationNoticeDismissed = true })
	}
	mw.MigBanner.ConnectButtonClicked(&mw.onMigDismiss)
	bodyBox.Append(&mw.MigBanner.Widget)
	if !appCtrl.Prefs.Snapshot().ProfileMigrationNoticeDismissed {
		if legacy := state.DetectLegacyProfileDirs(appCtrl.Prefs.WebChannelsRoot(), appCtrl.Catalog.DefaultProfileUUID, appCtrl.Catalog.SecretProfileUUID); len(legacy) > 0 {
			mw.MigBanner.SetRevealed(true)
		}
	}

	stack := gtk.NewStack()
	stack.SetVexpand(true)
	stack.SetHexpand(true)
	stack.SetHhomogeneous(false)
	stack.SetVhomogeneous(false)
	if appCtrl.isSnapshotMode {
		stack.SetTransitionType(gtk.StackTransitionTypeNoneValue)
	} else {
		stack.SetTransitionType(gtk.StackTransitionTypeCrossfadeValue)
	}
	mw.ContentStack = stack

	mw.RecentlyEnjoyed = NewRecentlyEnjoyedView(appCtrl, mw)
	mw.Cinema = NewCinemaView(appCtrl, mw)
	mw.LocalMedia = NewLocalMediaView(appCtrl, mw)
	mw.Podcasts = NewPodcastsView(appCtrl, mw)
	mw.VideoWall = NewVideoWallView(appCtrl, mw)
	mw.WebChannel = NewWebChannelView(appCtrl, mw)

	stack.AddNamed(&mw.RecentlyEnjoyed.Root.Widget, "recently-enjoyed")
	stack.AddNamed(&mw.Cinema.Root.Widget, "cinema")
	stack.AddNamed(&mw.LocalMedia.Root.Widget, "local-media")
	stack.AddNamed(&mw.Podcasts.Root.Widget, "podcasts")
	stack.AddNamed(&mw.VideoWall.Root.Widget, "videowall")
	stack.AddNamed(&mw.WebChannel.Root.Widget, "webchannel")

	bodyBox.Append(&stack.Widget)
	contentTV.SetContent(&bodyBox.Widget)
	contentPage := adw.NewNavigationPage(&contentTV.Widget, state.Tr("nav.recentlyWatched", "Recently Enjoyed"))
	split.SetContent(contentPage)

	toastOverlay.SetChild(&split.Widget)
	win.SetContent(&toastOverlay.Widget)

	mw.attachKeyControllers(win)

	mw.Sidebar.SelectRoute(mw.activeRoute)
	mw.ContentStack.SetVisibleChildName("recently-enjoyed")
	return mw
}

func (mw *MainWindow) ShowToast(msg string) {
	t := adw.NewToast(msg)
	t.SetTimeout(4)
	mw.ToastOverlay.AddToast(t)
}

// PresentMain clears any armed quit-protection state, restores muted web audio without forcing
// playback resume, and brings the main window to the foreground.
func (mw *MainWindow) PresentMain() {
	if mw.App != nil {
		mw.App.cancelQuitArm()
		if mw.App.QuitProtection != nil {
			mw.App.QuitProtection.ReleaseQuitKey()
		}
	}
	if mw.hiddenMutedWeb {
		mw.hiddenMutedWeb = false
		if mw.WebChannel != nil && mw.WebChannel.activeChannel != nil {
			muted := mw.isChannelMuted(mw.WebChannel.activeChannel.PluginID())
			mw.WebChannel.SetBackgroundMuted(muted)
		}
	}
	mw.Win.Present()
}

// HideToTray pauses non-audio video stages and hides the main window when the SNI tray icon is
// registered. If no tray watcher is available, it closes the window instead of stranding audio.
func (mw *MainWindow) HideToTray() {
	if mw.App != nil {
		mw.App.cancelQuitArm()
	}
	if mw.App == nil || mw.App.SNI == nil || !mw.App.SNI.IsRegistered() {
		mw.Win.Close()
		return
	}
	if mw.activeMediaStage == "videowall" && mw.VideoWall != nil {
		mw.VideoWall.SetPaused(true)
	} else if mw.activeMediaStage == "webchannel" && mw.WebChannel != nil {
		mw.hiddenMutedWeb = true
		mw.WebChannel.SetBackgroundPaused(true, true)
	} else if mw.Cinema != nil && !isAudioOnlyURI(mw.Cinema.activeURI) {
		mw.Cinema.SetPaused(true)
	}
	mw.Win.SetVisible(false)
}

func (mw *MainWindow) isChannelMuted(pluginID string) bool {
	if pluginID == "" || mw.App == nil || mw.App.Prefs == nil {
		return false
	}
	return slices.Contains(mw.App.Prefs.Snapshot().MutedChannelIDs, pluginID)
}

func (mw *MainWindow) applyAudioExclusion(destKind string) {
	mw.applyAudioExclusionForChannel(destKind, "")
}

func (mw *MainWindow) applyAudioExclusionForChannel(destKind, pluginID string) {
	mw.ensureAudioSessionState()
	prevWebID := webChannelIDFromSource(derefString(mw.audioSession.ActiveSource))
	if destKind != "channel" && prevWebID != "" {
		prevCh := mw.lookupChannelByID(prevWebID)
		isAudio := mw.recordChannelAudioClassification(prevCh)
		mw.TransitionAudioSession(channelDeactivatedEvent(prevWebID, isAudio))
	}
	if destKind != "videowall" {
		if mw.VideoWall != nil {
			mw.VideoWall.SetStageActive(false)
		}
		mw.TransitionAudioSession(sourceStoppedEvent("wall"))
	}
	switch destKind {
	case "channel":
		mw.activeMediaStage = "webchannel"
		if prevWebID != "" && prevWebID != pluginID {
			prevCh := mw.lookupChannelByID(prevWebID)
			prevAudio := mw.recordChannelAudioClassification(prevCh)
			mw.TransitionAudioSession(channelDeactivatedEvent(prevWebID, prevAudio))
		}
		if pluginID != "" {
			nextCh := mw.lookupChannelByID(pluginID)
			nextAudio := mw.recordChannelAudioClassification(nextCh)
			mw.TransitionAudioSession(channelActivatedEvent(pluginID, nextAudio))
		}
	case "videowall":
		mw.activeMediaStage = "videowall"
		if mw.VideoWall != nil {
			mw.VideoWall.SetStageActive(true)
			if mw.VideoWall.IsActivelyPlaying() && mw.VideoWall.activeTileID != "" {
				mw.TransitionAudioSession(sourceStartedPlayingEvent("wall", true))
			}
		}
	default:
		mw.activeMediaStage = "cinema"
	}
	mw.syncMPRIS()
}

// ActiveStagePlayPause routes MPRIS2 / SNI tray PlayPause to whichever stage is active (P1-13).
func (mw *MainWindow) ActiveStagePlayPause() {
	switch mw.activeMediaStage {
	case "videowall":
		mw.VideoWall.TogglePlayPause()
	case "webchannel":
		mw.WebChannel.ToggleMediaPlayPause()
	default:
		mw.Cinema.TogglePlayPause()
	}
}

func (mw *MainWindow) ActiveStageSetPaused(paused bool) {
	switch mw.activeMediaStage {
	case "videowall":
		mw.VideoWall.SetPaused(paused)
	case "webchannel":
		mw.WebChannel.SetBackgroundPaused(paused, paused)
	default:
		mw.Cinema.SetPaused(paused)
	}
}

func (mw *MainWindow) ActiveStageStop() {
	switch mw.activeMediaStage {
	case "videowall":
		mw.VideoWall.Stop()
	case "webchannel":
		mw.WebChannel.SetBackgroundPaused(true, true)
	default:
		mw.Cinema.Stop()
	}
}

func (mw *MainWindow) handleWebChannelFullscreenEvent(entering bool, evChannelID, activeChannelID string) {
	if mw == nil || mw.Win == nil {
		return
	}
	act := mw.webFS.OnBrowserEvent(entering, evChannelID, mw.activeRoute.Kind, activeChannelID, mw.Win.IsFullscreen())
	mw.applyWebChannelFullscreenAction(act)
}

func (mw *MainWindow) exitWebChannelFullscreen(sendExitJS bool) {
	if mw == nil {
		return
	}
	mw.applyWebChannelFullscreenAction(mw.webFS.Exit(sendExitJS))
}

func (mw *MainWindow) applyWebChannelFullscreenAction(act WebChannelFullscreenAction) {
	if act.HideChrome {
		mw.hideWebChannelChrome()
	}
	if act.FullscreenWin && mw.Win != nil && !mw.Win.IsFullscreen() {
		mw.Win.Fullscreen()
	}
	if act.SendExitJS && mw.WebChannel != nil && mw.WebChannel.client != nil {
		_ = mw.WebChannel.client.ExitFullscreen()
	}
	if act.RestoreChrome {
		mw.restoreWebChannelChrome()
	}
	if act.UnfullscreenWin && mw.Win != nil && mw.Win.IsFullscreen() {
		mw.Win.Unfullscreen()
	}
}

func (mw *MainWindow) hideWebChannelChrome() {
	if mw.SplitView != nil {
		mw.SplitView.SetCollapsed(true)
		mw.SplitView.SetShowContent(true)
	}
	if mw.contentTV != nil {
		mw.contentTV.SetRevealTopBars(false)
	}
	if mw.Banner != nil {
		mw.Banner.SetVisible(false)
	}
	if mw.MigBanner != nil {
		mw.MigBanner.SetVisible(false)
	}
	if mw.WebChannel != nil {
		mw.WebChannel.setFullscreenChromeHidden(true)
	}
}

func (mw *MainWindow) restoreWebChannelChrome() {
	if mw.SplitView != nil {
		if mw.narrowMode {
			mw.SplitView.SetCollapsed(true)
		} else {
			mw.SplitView.SetCollapsed(mw.sidebarHiddenWide)
		}
		mw.SplitView.SetShowContent(true)
	}
	if mw.contentTV != nil {
		mw.contentTV.SetRevealTopBars(true)
	}
	if mw.Banner != nil {
		mw.Banner.SetVisible(true)
	}
	if mw.MigBanner != nil {
		mw.MigBanner.SetVisible(true)
	}
	if mw.WebChannel != nil {
		mw.WebChannel.setFullscreenChromeHidden(false)
	}
}

func (mw *MainWindow) Navigate(route models.Route) {
	if route.Kind != "channel" && route.Kind != "settings" {
		mw.exitWebChannelFullscreen(true)
	}
	prevKind := mw.activeRoute.Kind
	if prevKind == "cinema" && route.Kind != "cinema" && route.Kind != "settings" {
		mw.onLeaveCinemaForWindowFit()
	}
	mw.activeRoute = route
	switch route.Kind {
	case "recently-enjoyed":
		mw.applyAudioExclusion("recently-enjoyed")
		mw.ContentTitle.SetTitle(state.Tr("nav.recentlyWatched", "Recently Enjoyed"))
		mw.ContentTitle.SetSubtitle("")
		mw.UpdateHeaderRatings(nil)
		mw.RecentlyEnjoyed.Refresh()
		mw.ContentStack.SetVisibleChildName("recently-enjoyed")
	case "cinema":
		mw.applyAudioExclusion("cinema")
		mw.ContentTitle.SetTitle(state.Tr("nav.nowPlaying", "Cinema Player"))
		mw.ContentTitle.SetSubtitle("")
		mw.RefreshHeaderRatingsVisibility()
		mw.ContentStack.SetVisibleChildName("cinema")
	case "local-media":
		mw.applyAudioExclusion("local-media")
		mw.ContentTitle.SetTitle(state.Tr("nav.localMedia", "Local Media"))
		mw.ContentTitle.SetSubtitle("")
		mw.UpdateHeaderRatings(nil)
		mw.LocalMedia.Refresh()
		mw.ContentStack.SetVisibleChildName("local-media")
	case "podcasts":
		mw.applyAudioExclusion("podcasts")
		mw.ContentTitle.SetTitle(state.Tr("nav.podcasts", "Podcasts"))
		mw.ContentTitle.SetSubtitle("")
		mw.UpdateHeaderRatings(nil)
		mw.Podcasts.Refresh()
		mw.ContentStack.SetVisibleChildName("podcasts")
	case "videowall":
		mw.applyAudioExclusion("videowall")
		mw.ContentTitle.SetTitle(state.Tr("nav.tubeWall", "Wall"))
		mw.ContentTitle.SetSubtitle("")
		mw.UpdateHeaderRatings(nil)
		mw.VideoWall.Refresh()
		mw.ContentStack.SetVisibleChildName("videowall")
	case "settings":
		mw.OpenPreferences()
		return
	case "channel":
		ch := mw.App.Catalog.FindBySlug(route.ChannelID)
		if ch == nil {
			ch = mw.App.Catalog.FindByPluginID(route.ChannelID)
		}
		if ch == nil {
			mw.ShowToast(state.Tr("webChannel.notFound", "Channel not found: ") + route.ChannelID)
			return
		}
		if !mw.App.IsChannelEnabled(ch.PluginID()) {
			mw.ShowToast(ch.Name() + " — " + state.Tr("settings.webChannelsDisabledBanner", "disabled in Preferences"))
			return
		}
		mw.applyAudioExclusionForChannel("channel", ch.PluginID())
		mw.ContentTitle.SetTitle(ch.Name())
		mw.ContentTitle.SetSubtitle(primaryChannelHost(*ch))
		mw.WebChannel.OpenChannel(*ch, "")
		mw.ContentStack.SetVisibleChildName("webchannel")
	}
	if mw.narrowMode {
		mw.SplitView.SetShowContent(true)
	}
	if !mw.inHistoryJump {
		mw.navHistory.Push(route)
	}
	mw.syncNavButtons()
	mw.Sidebar.SelectRoute(route)
	mw.updateCinemaMinSize()
}

func (mw *MainWindow) OpenChannelAtURL(slugOrID, targetURL string) {
	ch := mw.App.Catalog.FindBySlug(slugOrID)
	if ch == nil {
		ch = mw.App.Catalog.FindByPluginID(slugOrID)
	}
	if ch == nil {
		mw.ShowToast(state.Tr("webChannel.notFound", "Channel not found: ") + slugOrID)
		return
	}
	if !mw.App.IsChannelVisible(ch.PluginID()) {
		mw.ShowToast(ch.Name() + " — " + state.Tr("settings.webChannelsDisabledBanner", "disabled or hidden"))
		return
	}
	mw.applyAudioExclusionForChannel("channel", ch.PluginID())
	if mw.activeRoute.Kind == "cinema" {
		mw.onLeaveCinemaForWindowFit()
	}
	mw.activeRoute = models.Route{Kind: "channel", ChannelID: ch.Slug}
	mw.ContentTitle.SetTitle(ch.Name())
	mw.ContentTitle.SetSubtitle(primaryChannelHost(*ch))
	mw.WebChannel.OpenChannel(*ch, targetURL)
	mw.ContentStack.SetVisibleChildName("webchannel")
	if mw.narrowMode {
		mw.SplitView.SetShowContent(true)
	}
	if !mw.inHistoryJump {
		mw.navHistory.Push(mw.activeRoute)
	}
	mw.syncNavButtons()
	mw.Sidebar.SelectRoute(mw.activeRoute)
}

func (mw *MainWindow) PlayInCinema(uriOrPath, title, subtitlePath string, seekSec float64) {
	mw.Navigate(models.Route{Kind: "cinema"})
	mw.Cinema.OpenMedia(uriOrPath, title, subtitlePath, seekSec)
}

func (mw *MainWindow) OpenPreferences() {
	mw.OpenPreferencesSection("", "")
}

func (mw *MainWindow) OpenPreferencesSection(page, section string) {
	if mw.prefsDlg == nil {
		mw.prefsDlg = NewPreferencesDialogHolder(mw.App, mw)
	}
	mw.prefsDlg.Refresh()
	mw.prefsDlg.isOpen = true
	if page != "" || section != "" {
		mw.prefsDlg.ShowSection(page, section)
	}
	mw.prefsDlg.Dialog.Present(&mw.Win.Widget)
}

func contentTitleForRoute(kind string) string {
	switch kind {
	case "recently-enjoyed":
		return state.Tr("nav.recentlyWatched", "Recently Enjoyed")
	case "cinema":
		return state.Tr("nav.nowPlaying", "Cinema Player")
	case "local-media":
		return state.Tr("nav.localMedia", "Local Media")
	case "podcasts":
		return state.Tr("nav.podcasts", "Podcasts")
	case "videowall":
		return state.Tr("nav.tubeWall", "Wall")
	default:
		return ""
	}
}

// RefreshLanguage updates localized main-window chrome, sidebar, and header labels immediately.
func (mw *MainWindow) RefreshLanguage() {
	if mw.menuBtn != nil {
		menu := gio.NewMenu()
		menu.Append(state.Tr("action.openFile", "Open Media File…"), "win.open-file")
		menu.Append(state.Tr("action.openURL", "Open Stream URL…"), "win.open-url")
		menu.Append(state.Tr("action.closeMedia", "Close Media"), "win.close-media")
		menu.Append(state.Tr("nav.revealSecretPlugins", "Toggle Secret Channels"), "app.toggle-secret")
		menu.Append(state.Tr("updates.checkForUpdates", "Check for Updates…"), "app.check-updates")
		menu.Append(state.Tr("nav.settings", "Preferences"), "app.preferences")
		menu.Append(state.Tr("tray.quit", "Quit Scena"), "app.quit")
		mw.menuBtn.SetMenuModel(&menu.MenuModel)
		mw.menuBtn.SetTooltipText(state.Tr("a11y.mainMenu", "Main menu"))
		setA11yLabel(mw.menuBtn, state.Tr("a11y.mainMenu", "Main menu"))
	}
	if mw.sidebarToggle != nil {
		mw.sidebarToggle.SetTooltipText(state.Tr("a11y.toggleSidebar", "Toggle navigation sidebar"))
		setA11yLabel(mw.sidebarToggle, state.Tr("a11y.toggleSidebar", "Toggle navigation sidebar"))
	}
	if mw.openFileBtn != nil {
		mw.openFileBtn.SetTooltipText(state.Tr("action.openFile", "Open local media file"))
		setA11yLabel(mw.openFileBtn, state.Tr("action.openFile", "Open local media file"))
	}
	if mw.prefsBtn != nil {
		mw.prefsBtn.SetTooltipText(state.Tr("nav.settings", "Preferences") + " (Ctrl+,)")
		setA11yLabel(mw.prefsBtn, state.Tr("nav.settings", "Preferences"))
	}
	if mw.sidebarPage != nil {
		mw.sidebarPage.SetTitle(state.Tr("app.name", "Scena"))
	}
	if mw.MigBanner != nil {
		mw.MigBanner.SetTitle(state.Tr("settings.unifiedSharedProfile", "Unified Shared Profile"))
		mw.MigBanner.SetButtonLabel(state.Tr("action.dismiss", "Dismiss"))
	}
	if mw.ContentTitle != nil {
		if title := contentTitleForRoute(mw.activeRoute.Kind); title != "" {
			mw.ContentTitle.SetTitle(title)
		}
	}
	mw.RebuildSidebar()
	mw.RefreshHeaderRatingsVisibility()
}

func (mw *MainWindow) handleSidebarContextAction(action string, it sidebarItem) {
	switch action {
	case "pin":
		if mw.App.ChannelsState != nil && it.pluginID != "" {
			_ = mw.App.ChannelsState.SetChannelPinned(it.pluginID, !it.isPinned)
			mw.RebuildSidebar()
		}
	case "open-browser":
		if it.homeURL != "" {
			launcher := gtk.NewUriLauncher(it.homeURL)
			cb, token := registerAsyncCallback(func(resPtr uintptr) {
				_, _ = launcher.LaunchFinish(wrapAsyncResult(resPtr))
			})
			launcher.Launch(&mw.Win.Window, nil, cb, token)
		}
	case "copy-link":
		if it.homeURL != "" {
			mw.CopyTextToClipboard(it.homeURL)
			mw.ShowToast(state.Tr("action.copied", "Copied link"))
		}
	case "mute":
		mw.handleSidebarInlineMute(it)
	case "send-wall":
		if it.homeURL != "" && mw.VideoWall != nil {
			mw.VideoWall.AddTile(it.homeURL, it.label)
			mw.ShowToast(trFmt("wall.sentToWallFormat", "Sent %s to Wall", it.label))
		}
	case "sign-out":
		if it.route.Kind == "channel" && mw.WebChannel != nil {
			mw.Navigate(it.route)
			mw.WebChannel.ConfirmClearChannelSession()
		}
	}
}

func (mw *MainWindow) handleSidebarInlineMute(it sidebarItem) {
	if it.route.Kind == "channel" && it.pluginID != "" {
		nextMuted := !it.isMuted
		_ = mw.App.Prefs.Update(func(p *models.Preferences) {
			p.MutedChannelIDs = slices.DeleteFunc(p.MutedChannelIDs, func(id string) bool { return id == it.pluginID })
			if nextMuted {
				p.MutedChannelIDs = append(p.MutedChannelIDs, it.pluginID)
			}
		})
		if mw.WebChannel != nil && mw.WebChannel.activeChannelID == it.pluginID {
			mw.WebChannel.SetBackgroundMuted(nextMuted)
		}
		mw.TransitionAudioSession(userMuteToggledEvent(it.pluginID, nextMuted))
		mw.syncMPRIS()
		mw.UpdateSidebarStatus()
		return
	}
	if it.route.Kind == "videowall" && mw.VideoWall != nil {
		if it.isMuted {
			mw.VideoWall.SetPaused(false)
		} else {
			mw.VideoWall.MuteAll()
		}
		mw.UpdateSidebarStatus()
		return
	}
	if mw.Cinema != nil {
		mw.Cinema.ToggleMute()
		mw.UpdateSidebarStatus()
	}
}

func (mw *MainWindow) CopyTextToClipboard(text string) {
	if disp := gdk.DisplayGetDefault(); disp != nil {
		if cb := disp.GetClipboard(); cb != nil {
			cb.SetText(text)
		}
	}
}

func (mw *MainWindow) computeSidebarOptions() (channels []models.ChannelInfo, opts SidebarFilterOptions) {
	snap := mw.App.Prefs.Snapshot()
	unplayed := 0
	if mw.App.Podcasts != nil {
		for _, sh := range mw.App.Podcasts.Shows() {
			for _, ep := range sh.Episodes {
				if !slices.Contains(snap.PlayedPodcastEpisodeIDs, ep.ID) {
					unplayed++
				}
			}
		}
	}
	recCount := 0
	if mw.App.History != nil {
		recCount = len(mw.App.History.Entries())
	}
	localCount := 0
	if mw.LocalMedia != nil {
		localCount = len(mw.LocalMedia.allItems)
	}
	npActive := false
	npTitle := ""
	npMuted := false
	audioKind := mw.activeMediaStage
	audioChID := ""
	if mw.Cinema != nil && mw.Cinema.activeURI != "" {
		npActive = true
		npTitle = mw.Cinema.activeTitle
		npMuted = mw.Cinema.IsMuted()
		audioKind = "cinema"
	} else if mw.VideoWall != nil && mw.VideoWall.activeTileID != "" && !mw.VideoWall.wallPaused {
		npActive = true
		npTitle = mw.VideoWall.ActiveTileTitle()
		audioKind = "videowall"
	} else if mw.WebChannel != nil && mw.WebChannel.activeChannel != nil && mw.activeRoute.Kind == "channel" {
		npActive = true
		npTitle = mw.WebChannel.activeChannel.Name()
		npMuted = mw.WebChannel.backgroundMuted
		audioKind = "channel"
		audioChID = mw.WebChannel.activeChannel.Slug
	}
	opts = SidebarFilterOptions{
		MasterEnabled:        true,
		MutedIDs:             snap.MutedChannelIDs,
		IsVisible:            mw.App.IsChannelVisible,
		IsSecret:             mw.App.IsChannelSecret,
		SecretRevealed:       mw.App.SecretRevealed,
		RecentlyCount:        recCount,
		LocalMediaCount:      localCount,
		UnplayedPodcasts:     unplayed,
		NowPlayingActive:     npActive,
		NowPlayingTitle:      npTitle,
		NowPlayingMuted:      npMuted,
		ActiveAudioKind:      audioKind,
		ActiveAudioChannelID: audioChID,
	}
	channels = mw.App.Catalog.Channels
	if mw.App.ChannelsState != nil {
		st := mw.App.ChannelsState.Snapshot()
		opts.MasterEnabled = st.MasterEnabled
		opts.PinnedIDs = st.PinnedIDs
		channels = mw.App.Catalog.OrderedChannels(st.ChannelOrder)
	}
	return channels, opts
}

// UpdateSidebarStatus updates sidebar badges and Now Playing state in place when structure is unchanged.
func (mw *MainWindow) UpdateSidebarStatus() {
	channels, opts := mw.computeSidebarOptions()
	if !mw.Sidebar.UpdateBadgesAndNowPlaying(opts) {
		mw.Sidebar.RebuildWithOptions(channels, opts)
		mw.Sidebar.SelectRoute(mw.activeRoute)
	}
}

func (mw *MainWindow) RebuildSidebar() {
	channels, opts := mw.computeSidebarOptions()
	mw.Sidebar.RebuildWithOptions(channels, opts)
	mw.Sidebar.SelectRoute(mw.activeRoute)
}

func (mw *MainWindow) UpdateHeaderRatings(res *state.TitleRatingsResult) {
	mw.activeRatings = res
	mw.RefreshHeaderRatingsVisibility()
}

func (mw *MainWindow) RefreshHeaderRatingsVisibility() {
	if mw.imdbPillBtn == nil || mw.doubanPillBtn == nil {
		return
	}
	res := mw.activeRatings
	showCtx := mw.activeRoute.Kind == "channel" || mw.activeRoute.Kind == "cinema"
	if res == nil || !showCtx {
		mw.imdbPillBtn.SetVisible(false)
		mw.doubanPillBtn.SetVisible(false)
		return
	}
	if res.IMDbScore != nil || res.IMDbID != "" {
		txt := state.Tr("ratings.imdbShort", "IMDb")
		if res.IMDbScore != nil {
			txt = fmt.Sprintf("%.1f", *res.IMDbScore)
		}
		mw.imdbPillLbl.SetText(txt)
		imdbTip := formatVotesTooltip(state.Tr("ratings.imdbShort", "IMDb"), res.IMDbScore, res.IMDbVotes, state.Tr("ratings.openInIMDbChannel", "Open in IMDb channel"))
		mw.imdbPillBtn.SetTooltipText(imdbTip)
		setA11yLabel(mw.imdbPillBtn, imdbTip)
		mw.imdbPillBtn.SetVisible(true)
	} else {
		mw.imdbPillBtn.SetVisible(false)
	}

	showDouban := mw.App.Prefs.Snapshot().ShowDoubanInToolbar
	if showDouban && (res.DoubanScore != nil || res.DoubanSearchURL != "") {
		txt := state.Tr("ratings.doubanShort", "Douban")
		if res.DoubanScore != nil {
			txt = fmt.Sprintf("%.1f", *res.DoubanScore)
		}
		mw.doubanPillLbl.SetText(txt)
		tip := formatVotesTooltip(state.Tr("ratings.doubanShort", "Douban"), res.DoubanScore, res.DoubanVotes, state.Tr("ratings.openOnDouban", "Open on Douban"))
		if res.DoubanBlocked {
			tip = state.Tr("ratings.doubanCooldownTooltip", "Douban cooling down (6h breaker) — Open search")
		}
		mw.doubanPillBtn.SetTooltipText(tip)
		setA11yLabel(mw.doubanPillBtn, tip)
		mw.doubanPillBtn.SetVisible(true)
	} else {
		mw.doubanPillBtn.SetVisible(false)
	}
}

func (mw *MainWindow) OpenActiveIMDb() {
	if mw.activeRatings == nil {
		return
	}
	target := state.IMDbTitleURL(mw.activeRatings.IMDbID)
	if target == "" {
		target = state.IMDbSearchURL(mw.activeRatings.Title)
	}
	if ch := mw.App.Catalog.FindBySlug("imdb"); ch != nil && mw.App.IsChannelVisible(ch.PluginID()) {
		mw.OpenChannelAtURL("imdb", target)
		return
	}
	launcher := gtk.NewUriLauncher(target)
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		_, _ = launcher.LaunchFinish(wrapAsyncResult(resPtr))
	})
	launcher.Launch(&mw.Win.Window, nil, cb, token)
}

func (mw *MainWindow) OpenActiveDouban() {
	if mw.activeRatings == nil {
		return
	}
	target := ""
	if mw.activeRatings.DoubanID != "" {
		target = "https://movie.douban.com/subject/" + mw.activeRatings.DoubanID + "/"
	} else if mw.activeRatings.DoubanSearchURL != "" {
		target = mw.activeRatings.DoubanSearchURL
	}
	if target == "" {
		return
	}
	launcher := gtk.NewUriLauncher(target)
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		_, _ = launcher.LaunchFinish(wrapAsyncResult(resPtr))
	})
	launcher.Launch(&mw.Win.Window, nil, cb, token)
}

func baseNameOrFull(p string) string {
	b := filepath.Base(p)
	if b == "" || b == "." || b == "/" {
		return p
	}
	return b
}
