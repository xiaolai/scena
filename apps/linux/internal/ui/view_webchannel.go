package ui

import (
	"fmt"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"codeberg.org/puregotk/puregotk/v4/pango"
	"github.com/xiaolai/scena/apps/linux/internal/cefclient"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

type webMediaMeta struct {
	title    string
	subtitle string
	artURL   string
}

type pendingCEFFrame struct {
	bgra   []byte
	width  int
	height int
	stride int
}

type WebChannelView struct {
	Root            *gtk.Box
	app             *AppController
	mw              *MainWindow
	client          *cefclient.Client
	activeChannel   *models.ChannelInfo
	activeChannelID string
	activeProfileID string
	poolSessions    []coreabi.PoolSessionEntry
	poolSnapshots   map[string]*webChannelSessionSnapshot
	currentURL      string
	pendingBlockURL string
	pendingBlockHst string
	lastCrossURL    string
	picture         *gtk.Picture
	addressLbl      *gtk.Label
	chromeBox       *gtk.Box
	isoBadge        *gtk.Label
	regionDrop      *gtk.DropDown
	regionIDs       []string
	suppressRegion  bool
	popupCloseBtn   *gtk.Button
	drmBanner       *adw.Banner
	blockedBanner   *adw.Banner
	crashBanner     *adw.Banner
	loadProgress    *gtk.ProgressBar
	findRev         *gtk.Revealer
	findEntry       *gtk.SearchEntry
	findMatchCase   *gtk.ToggleButton
	zoomLevel       float64
	lastIdentityKey string
	contentStack    *gtk.Stack
	fallbackStatus  *adw.StatusPage
	restartBtn      *gtk.Button
	backBtn          *gtk.Button
	fwdBtn           *gtk.Button
	backgroundMuted  bool
	backgroundPaused bool
	channelPlaying   map[string]bool
	lastWebMeta      map[string]webMediaMeta
	sendCmdFn        func(cefclient.Command) error
	imCtx            *gtk.IMMulticontext

	// Single reusable GLib pump drains latest frame/events (ZERO per-frame IdleAdd allocations!).
	evMu            sync.Mutex
	pendingFrame    *pendingCEFFrame
	pendingEvs      []cefclient.Event
	pumpTimerID     uint32
	frameW          int
	frameH          int
	lastSentW       int
	lastSentH       int
	lastSentScale   float64
	lastCursorX     int
	lastCursorY     int
	lastMouseBtn    int
	heldMouseMods   int
	lastResizeCheck time.Time

	regionNotify  notifySlot
	onPump        glib.SourceFunc
	onBack        func(gtk.Button)
	onFwd         func(gtk.Button)
	onReload      func(gtk.Button)
	onHome        func(gtk.Button)
	onCopyLink    func(gtk.Button)
	onSendWall    func(gtk.Button)
	onZoomOut     func(gtk.Button)
	onZoomIn      func(gtk.Button)
	onFindOpen    func(gtk.Button)
	onFindChanged func(gtk.SearchEntry)
	onFindPrev    func(gtk.Button)
	onFindNext    func(gtk.Button)
	onFindClose   func(gtk.Button)
	onClearSess   func(gtk.Button)
	onClosePopup  func(gtk.Button)
	onOpenExt     func(gtk.Button)
	onRestart     func(gtk.Button)
	onAllowHost   func(adw.Banner)
	onCrashBanner func(adw.Banner)
	onCfgBtn      func(gtk.Button)
	onCfgWV       func(adw.Banner)
	onClick       func(gtk.GestureClick, int32, float64, float64)
	onRelease     func(gtk.GestureClick, int32, float64, float64)
	onMotion      func(gtk.EventControllerMotion, float64, float64)
	onScroll      func(gtk.EventControllerScroll, float64, float64) bool
	onKey         func(gtk.EventControllerKey, uint32, uint32, gdk.ModifierType) bool
	onFocusEnter  func(gtk.EventControllerFocus)
	onFocusLeave  func(gtk.EventControllerFocus)
	onIMCommit    func(gtk.IMContext, string)
}

func NewWebChannelView(app *AppController, mw *MainWindow) *WebChannelView {
	v := &WebChannelView{app: app, mw: mw, frameW: 1024, frameH: 640}

	root := gtk.NewBox(gtk.OrientationVerticalValue, 0)
	v.Root = root

	nav := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	nav.AddCssClass("scena-web-toolbar")

	backBtn := gtk.NewButtonFromIconName("go-previous-symbolic")
	backBtn.SetTooltipText(state.Tr("a11y.goBack", "Back"))
	setA11yLabel(backBtn, state.Tr("a11y.goBack", "Back"))
	backBtn.SetSensitive(false)
	v.backBtn = backBtn
	v.onBack = func(_ gtk.Button) {
		if v.client != nil {
			_ = v.client.Send(cefclient.Command{Type: "back"})
		}
	}
	backBtn.ConnectClicked(&v.onBack)

	fwdBtn := gtk.NewButtonFromIconName("go-next-symbolic")
	fwdBtn.SetTooltipText(state.Tr("a11y.goForward", "Forward"))
	setA11yLabel(fwdBtn, state.Tr("a11y.goForward", "Forward"))
	fwdBtn.SetSensitive(false)
	v.fwdBtn = fwdBtn
	v.onFwd = func(_ gtk.Button) {
		if v.client != nil {
			_ = v.client.Send(cefclient.Command{Type: "forward"})
		}
	}
	fwdBtn.ConnectClicked(&v.onFwd)

	reloadBtn := gtk.NewButtonFromIconName("view-refresh-symbolic")
	reloadBtn.SetTooltipText(state.Tr("a11y.reloadPage", "Reload channel"))
	setA11yLabel(reloadBtn, state.Tr("a11y.reloadPage", "Reload channel"))
	v.onReload = func(_ gtk.Button) {
		if v.client != nil {
			_ = v.client.Send(cefclient.Command{Type: "reload"})
		} else if v.activeChannel != nil {
			v.OpenChannel(*v.activeChannel, v.currentURL)
		}
	}
	reloadBtn.ConnectClicked(&v.onReload)

	homeBtn := gtk.NewButtonFromIconName("go-home-symbolic")
	homeBtn.SetTooltipText(state.Tr("a11y.channelHome", "Channel home"))
	setA11yLabel(homeBtn, state.Tr("a11y.channelHome", "Channel home"))
	v.onHome = func(_ gtk.Button) {
		if v.activeChannel == nil {
			return
		}
		target := v.effectiveHomeURL(*v.activeChannel)
		if v.client != nil {
			_ = v.client.Send(cefclient.Command{Type: "navigate", URL: target})
		} else {
			v.OpenChannel(*v.activeChannel, target)
		}
	}
	homeBtn.ConnectClicked(&v.onHome)

	addr := gtk.NewLabel("https://")
	addr.AddCssClass("scena-address-bar")
	addr.SetXalign(0)
	addr.SetEllipsize(pango.EllipsizeEndValue)
	addr.SetHexpand(true)
	v.addressLbl = addr

	// Region picker (shown only for channels with >1 region preset, P1-9).
	regionDrop := gtk.NewDropDown(gtk.NewStringList([]string{}), nil)
	regionDrop.SetTooltipText(state.Tr("a11y.channelRegionPreset", "Select channel region"))
	setA11yLabel(regionDrop, state.Tr("a11y.channelRegionPreset", "Select channel region"))
	regionDrop.SetVisible(false)
	v.regionDrop = regionDrop
	v.regionNotify.watchUint(&regionDrop.Object, regionDrop.GetSelected, func(sel uint32) {
		if v.suppressRegion || v.activeChannel == nil {
			return
		}
		idx := int(sel)
		if idx < 0 || idx >= len(v.regionIDs) {
			return
		}
		rid := v.regionIDs[idx]
		if err := v.app.Prefs.SetSelectedRegion(v.activeChannel.PluginID(), rid); err != nil {
			v.mw.ShowToast(state.Tr("webChannel.saveRegionFailedPrefix", "Failed to save region: ") + err.Error())
			return
		}
		ch := *v.activeChannel
		v.OpenChannel(ch, v.effectiveHomeURL(ch))
	})

	iso := gtk.NewLabel(state.Tr("webChannel.profileDefault", "Default"))
	iso.SetEllipsize(pango.EllipsizeEndValue)
	iso.AddCssClass("scena-chip-badge")
	v.isoBadge = iso

	popupCloseBtn := gtk.NewButtonFromIconName("window-close-symbolic")
	popupCloseBtn.SetTooltipText(state.Tr("a11y.closeSignInPopup", "Close sign-in popup"))
	setA11yLabel(popupCloseBtn, state.Tr("a11y.closeSignInPopup", "Close sign-in popup"))
	popupCloseBtn.AddCssClass("flat")
	popupCloseBtn.SetVisible(false)
	v.onClosePopup = func(_ gtk.Button) {
		if v.client != nil {
			_ = v.client.Send(cefclient.Command{Type: "close_popup"})
		}
	}
	popupCloseBtn.ConnectClicked(&v.onClosePopup)
	v.popupCloseBtn = popupCloseBtn

	clearSessBtn := gtk.NewButtonFromIconName("edit-clear-symbolic")
	clearSessBtn.SetTooltipText(state.Tr("settings.clearChannelSession", "Clear this channel's cookies & storage (host-scoped)"))
	setA11yLabel(clearSessBtn, state.Tr("settings.clearChannelSession", "Clear channel session"))
	clearSessBtn.AddCssClass("flat")
	v.onClearSess = func(_ gtk.Button) { v.ConfirmClearChannelSession() }
	clearSessBtn.ConnectClicked(&v.onClearSess)

	copyBtn := gtk.NewButtonFromIconName("edit-copy-symbolic")
	copyBtn.AddCssClass("flat")
	copyBtn.SetTooltipText(state.Tr("webChannel.copyLink", "Copy Link"))
	v.onCopyLink = func(_ gtk.Button) {
		if v.currentURL != "" {
			v.mw.CopyTextToClipboard(v.currentURL)
			v.mw.ShowToast(state.Tr("action.copied", "Copied link"))
		}
	}
	copyBtn.ConnectClicked(&v.onCopyLink)

	wallBtn := gtk.NewButtonFromIconName("view-grid-symbolic")
	wallBtn.AddCssClass("flat")
	wallBtn.SetTooltipText(state.Tr("webChannel.sendToVideoWall", "Send to Wall"))
	v.onSendWall = func(_ gtk.Button) {
		if v.currentURL != "" {
			name := v.currentURL
			if v.activeChannel != nil {
				name = v.activeChannel.Name()
			}
			v.mw.VideoWall.AddTile(v.currentURL, name)
			v.mw.ShowToast(trFmt("wall.sentToWallFormat", "Sent %s to Wall", name))
		}
	}
	wallBtn.ConnectClicked(&v.onSendWall)

	findBtn := gtk.NewButtonFromIconName("edit-find-symbolic")
	findBtn.AddCssClass("flat")
	findBtn.SetTooltipText(state.Tr("webChannel.findInPageTooltip", "Find in Page (Ctrl+F)"))
	v.onFindOpen = func(_ gtk.Button) { v.ShowFindBar() }
	findBtn.ConnectClicked(&v.onFindOpen)

	zOutBtn := gtk.NewButtonFromIconName("zoom-out-symbolic")
	zOutBtn.AddCssClass("flat")
	zOutBtn.SetTooltipText(state.Tr("webChannel.zoomOutTooltip", "Zoom Out (Ctrl+-)"))
	v.onZoomOut = func(_ gtk.Button) { v.AdjustZoom(-0.5) }
	zOutBtn.ConnectClicked(&v.onZoomOut)

	zInBtn := gtk.NewButtonFromIconName("zoom-in-symbolic")
	zInBtn.AddCssClass("flat")
	zInBtn.SetTooltipText(state.Tr("webChannel.zoomInTooltip", "Zoom In (Ctrl++)"))
	v.onZoomIn = func(_ gtk.Button) { v.AdjustZoom(0.5) }
	zInBtn.ConnectClicked(&v.onZoomIn)

	extBtn := gtk.NewButtonFromIconName("web-browser-symbolic")
	extBtn.SetTooltipText(state.Tr("a11y.openInBrowser", "Open current channel in system browser"))
	setA11yLabel(extBtn, state.Tr("a11y.openInBrowser", "Open in system browser"))
	extBtn.AddCssClass("flat")
	v.onOpenExt = func(_ gtk.Button) { v.OpenInSystemBrowser() }
	extBtn.ConnectClicked(&v.onOpenExt)

	nav.Append(&backBtn.Widget)
	nav.Append(&fwdBtn.Widget)
	nav.Append(&reloadBtn.Widget)
	nav.Append(&homeBtn.Widget)
	nav.Append(&addr.Widget)
	nav.Append(&regionDrop.Widget)
	nav.Append(&iso.Widget)
	nav.Append(&popupCloseBtn.Widget)
	nav.Append(&findBtn.Widget)
	nav.Append(&zOutBtn.Widget)
	nav.Append(&zInBtn.Widget)
	nav.Append(&copyBtn.Widget)
	nav.Append(&wallBtn.Widget)
	nav.Append(&clearSessBtn.Widget)
	nav.Append(&extBtn.Widget)
	chromeBox := gtk.NewBox(gtk.OrientationVerticalValue, 0)
	v.chromeBox = chromeBox
	chromeBox.Append(&nav.Widget)

	loadPB := gtk.NewProgressBar()
	loadPB.AddCssClass("scena-web-progress")
	loadPB.SetFraction(0)
	loadPB.SetVisible(false)
	v.loadProgress = loadPB
	chromeBox.Append(&loadPB.Widget)

	drmBanner := adw.NewBanner(state.Tr("webChannel.widevineNotConfiguredHint", "Widevine CDM not configured…"))
	drmBanner.SetButtonLabel(state.Tr("webChannel.configureWidevine", "Configure Widevine CDM…"))
	drmBanner.SetRevealed(false)
	v.onCfgWV = func(_ adw.Banner) { mw.OpenPreferencesSection("plugins", "widevine") }
	drmBanner.ConnectButtonClicked(&v.onCfgWV)
	v.drmBanner = drmBanner
	chromeBox.Append(&drmBanner.Widget)

	// Blocked-host banner with one-click Allow Host (only revealed on real blocked events).
	blockedBanner := adw.NewBanner("")
	blockedBanner.SetButtonLabel("")
	blockedBanner.SetRevealed(false)
	v.onAllowHost = func(_ adw.Banner) {
		if v.activeChannel == nil || v.pendingBlockHst == "" {
			return
		}
		host := v.pendingBlockHst
		targetURL := v.pendingBlockURL
		if v.app.ChannelsState != nil {
			if err := v.app.ChannelsState.AddExtraAllowedHost(v.activeChannel.PluginID(), host); err != nil {
				v.mw.ShowToast(state.Tr("webChannel.saveAllowedHostFailedPrefix", "Failed to save allowed host: ") + err.Error())
				return
			}
		}
		_ = v.app.Prefs.AddExtraAllowedHost(v.activeChannel.PluginID(), host)
		v.blockedBanner.SetRevealed(false)
		v.pendingBlockHst = ""
		v.pendingBlockURL = ""
		if v.client != nil {
			_ = v.client.Send(cefclient.Command{Type: "allow_host", Host: host})
			if targetURL != "" {
				_ = v.client.Send(cefclient.Command{Type: "navigate", URL: targetURL})
			}
		} else {
			v.OpenChannel(*v.activeChannel, targetURL)
		}
		v.mw.ShowToast(state.Tr("webChannel.allowedHostPrefix", "Allowed host: ") + host)
	}
	blockedBanner.ConnectButtonClicked(&v.onAllowHost)
	v.blockedBanner = blockedBanner
	chromeBox.Append(&blockedBanner.Widget)

	// Crash/disconnect recovery banner with Restart button (P1-8).
	crashBanner := adw.NewBanner(state.Tr("webChannel.cefProcessStopped", "WebChannel process stopped unexpectedly."))
	crashBanner.SetButtonLabel(state.Tr("webChannel.reload", "Restart Channel"))
	crashBanner.SetRevealed(false)
	v.onCrashBanner = func(_ adw.Banner) { v.RestartActiveChannel() }
	crashBanner.ConnectButtonClicked(&v.onCrashBanner)
	v.crashBanner = crashBanner
	chromeBox.Append(&crashBanner.Widget)
	root.Append(&chromeBox.Widget)

	stack := gtk.NewStack()
	stack.SetVexpand(true)
	stack.SetHexpand(true)
	v.contentStack = stack

	pic := gtk.NewPicture()
	pic.SetCanShrink(true)
	pic.SetHexpand(true)
	pic.SetVexpand(true)
	pic.SetFocusable(true)
	pic.SetContentFit(gtk.ContentFitContainValue)
	v.picture = pic

	// Input forwarding mapped through ContentFitContain letterbox transform (real press/release + all buttons).
	click := gtk.NewGestureClick()
	click.SetButton(0)
	v.onClick = func(g gtk.GestureClick, nPress int32, x, y float64) {
		pic.GrabFocus()
		if v.client == nil {
			return
		}
		bx, by, ok := v.mapWidgetToBrowser(x, y)
		if !ok {
			return
		}
		btn := int(g.GetCurrentButton())
		if btn < 1 || btn > 3 {
			btn = 1
		}
		v.lastMouseBtn = btn
		v.heldMouseMods |= MouseButtonFlag(btn)
		v.lastCursorX, v.lastCursorY = bx, by
		_ = v.client.Send(cefclient.Command{Type: "mouse_click", X: bx, Y: by, Button: btn, Modifiers: v.heldMouseMods, MouseUp: false, ClickCount: int(nPress)})
	}
	v.onRelease = func(g gtk.GestureClick, nPress int32, x, y float64) {
		if v.client == nil {
			return
		}
		bx, by, ok := v.mapWidgetToBrowser(x, y)
		if !ok {
			bx, by = v.lastCursorX, v.lastCursorY
		} else {
			v.lastCursorX, v.lastCursorY = bx, by
		}
		btn := int(g.GetCurrentButton())
		if btn < 1 || btn > 3 {
			btn = v.lastMouseBtn
		}
		if btn < 1 || btn > 3 {
			btn = 1
		}
		v.heldMouseMods &^= MouseButtonFlag(btn)
		_ = v.client.Send(cefclient.Command{Type: "mouse_click", X: bx, Y: by, Button: btn, Modifiers: v.heldMouseMods, MouseUp: true, ClickCount: int(nPress)})
	}
	click.ConnectPressed(&v.onClick)
	click.ConnectReleased(&v.onRelease)
	pic.AddController(&click.EventController)

	motion := gtk.NewEventControllerMotion()
	v.onMotion = func(_ gtk.EventControllerMotion, x, y float64) {
		if v.client != nil {
			if bx, by, ok := v.mapWidgetToBrowser(x, y); ok {
				v.lastCursorX, v.lastCursorY = bx, by
				_ = v.client.Send(cefclient.Command{Type: "mouse_move", X: bx, Y: by, Modifiers: v.heldMouseMods})
			}
		}
	}
	motion.ConnectMotion(&v.onMotion)
	pic.AddController(&motion.EventController)

	scroll := gtk.NewEventControllerScroll(gtk.EventControllerScrollBothAxesValue)
	v.onScroll = func(_ gtk.EventControllerScroll, dx, dy float64) bool {
		if v.client == nil {
			return false
		}
		_ = v.client.Send(cefclient.Command{
			Type:   "mouse_wheel",
			X:      v.lastCursorX,
			Y:      v.lastCursorY,
			DeltaX: int(-dx * 40),
			DeltaY: int(-dy * 40),
		})
		return true
	}
	scroll.ConnectScroll(&v.onScroll)
	pic.AddController(&scroll.EventController)

	// Proper GDK->Windows VK translation + Unicode/CJK + GtkIMMulticontext client widget & focus hooks.
	imCtx := gtk.NewIMMulticontext()
	imCtx.SetClientWidget(&pic.Widget)
	v.imCtx = imCtx
	v.onIMCommit = func(_ gtk.IMContext, committed string) {
		if v.client == nil || committed == "" {
			return
		}
		_ = v.client.Send(cefclient.Command{Type: "ime_commit", Text: committed})
	}
	imCtx.ConnectCommit(&v.onIMCommit)

	focus := gtk.NewEventControllerFocus()
	v.onFocusEnter = func(_ gtk.EventControllerFocus) {
		if v.imCtx != nil {
			v.imCtx.FocusIn()
		}
	}
	v.onFocusLeave = func(_ gtk.EventControllerFocus) {
		v.heldMouseMods = 0
		if v.imCtx != nil {
			v.imCtx.FocusOut()
		}
	}
	focus.ConnectEnter(&v.onFocusEnter)
	focus.ConnectLeave(&v.onFocusLeave)
	pic.AddController(&focus.EventController)

	key := gtk.NewEventControllerKey()
	key.SetImContext(&imCtx.IMContext)
	v.onKey = func(_ gtk.EventControllerKey, keyval, _ uint32, mods gdk.ModifierType) bool {
		if v.client == nil {
			return false
		}
		// Let shell-level shortcuts (Ctrl+Q/O/W/,/F/1..9 and Ctrl+Alt+Shift+H) propagate to the window.
		ctrl := (mods & gdk.ControlMaskValue) != 0
		if ctrl {
			switch keyval {
			case 'q', 'Q', 'o', 'O', 'w', 'W', ',', 'f', 'F',
				'1', '2', '3', '4', '5', '6', '7', '8', '9':
				return false
			case 'h', 'H':
				if (mods&gdk.AltMaskValue) != 0 && (mods&gdk.ShiftMaskValue) != 0 {
					return false
				}
			}
		}
		uni := rune(gdk.KeyvalToUnicode(keyval))
		vk, txt, cefMods := TranslateGDKKeyToCEF(keyval, uni, uint32(mods))
		if vk == 0 && txt == "" {
			return false
		}
		_ = v.client.Send(cefclient.Command{Type: "key", KeyCode: vk, Modifiers: cefMods, Text: txt})
		return true
	}
	key.ConnectKeyPressed(&v.onKey)
	pic.AddController(&key.EventController)

	fb := adw.NewStatusPage()
	fb.SetIconName("dialog-password-symbolic")
	fb.SetTitle(state.Tr("webChannel.drmRequiresWidevine", "DRM Playback Requires Widevine CDM"))
	fb.SetDescription(state.Tr("webChannel.drmPolicyDesc", "Scena never bundles proprietary Google Widevine binaries. Configure an existing local CDM in Preferences, or open this channel directly in your system browser."))
	fbBtns := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceMD)
	fbBtns.SetHalign(gtk.AlignCenterValue)

	restartBtn := gtk.NewButtonWithLabel(state.Tr("webChannel.reload", "Restart Channel"))
	restartBtn.AddCssClass("pill")
	restartBtn.AddCssClass("suggested-action")
	restartBtn.SetVisible(false)
	v.onRestart = func(_ gtk.Button) { v.RestartActiveChannel() }
	restartBtn.ConnectClicked(&v.onRestart)
	v.restartBtn = restartBtn

	cfgBtn := gtk.NewButtonWithLabel(state.Tr("webChannel.configureWidevine", "Configure Widevine CDM…"))
	cfgBtn.AddCssClass("pill")
	v.onCfgBtn = func(_ gtk.Button) { v.mw.OpenPreferencesSection("plugins", "widevine") }
	cfgBtn.ConnectClicked(&v.onCfgBtn)
	openBtn := gtk.NewButtonWithLabel(state.Tr("webChannel.openInBrowser", "Open in System Browser"))
	openBtn.AddCssClass("pill")
	openBtn.ConnectClicked(&v.onOpenExt)
	fbBtns.Append(&restartBtn.Widget)
	fbBtns.Append(&cfgBtn.Widget)
	fbBtns.Append(&openBtn.Widget)
	fb.SetChild(&fbBtns.Widget)
	v.fallbackStatus = fb

	stack.AddNamed(&pic.Widget, "osr")
	stack.AddNamed(&fb.Widget, "fallback")
	stack.SetVisibleChildName("fallback")

	webOverlay := gtk.NewOverlay()
	webOverlay.SetVexpand(true)
	webOverlay.SetHexpand(true)
	webOverlay.SetChild(&stack.Widget)

	findRev := gtk.NewRevealer()
	findRev.SetTransitionType(gtk.RevealerTransitionTypeSlideDownValue)
	findRev.SetRevealChild(false)
	findRev.SetHalign(gtk.AlignEndValue)
	findRev.SetValign(gtk.AlignStartValue)
	findRev.SetMarginTop(SpaceSM)
	findRev.SetMarginEnd(SpaceSM)
	findBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	findBox.AddCssClass("scena-find-bar")
	fEnt := gtk.NewSearchEntry()
	fEnt.SetPlaceholderText(state.Tr("webChannel.findPlaceholder", "Find in page…"))
	fEnt.SetWidthChars(18)
	v.findEntry = fEnt
	v.onFindChanged = func(e gtk.SearchEntry) {
		v.runFindInPage(e.GetText(), true, false)
	}
	fEnt.ConnectSearchChanged(&v.onFindChanged)
	fPrev := gtk.NewButtonFromIconName("go-up-symbolic")
	fPrev.AddCssClass("flat")
	fPrev.SetTooltipText(state.Tr("webChannel.findPreviousMatch", "Previous match"))
	setA11yLabel(fPrev, state.Tr("webChannel.findPreviousMatch", "Previous match"))
	v.onFindPrev = func(_ gtk.Button) { v.runFindInPage(v.findEntry.GetText(), false, true) }
	fPrev.ConnectClicked(&v.onFindPrev)
	fNext := gtk.NewButtonFromIconName("go-down-symbolic")
	fNext.AddCssClass("flat")
	fNext.SetTooltipText(state.Tr("webChannel.findNextMatch", "Next match"))
	setA11yLabel(fNext, state.Tr("webChannel.findNextMatch", "Next match"))
	v.onFindNext = func(_ gtk.Button) { v.runFindInPage(v.findEntry.GetText(), true, true) }
	fNext.ConnectClicked(&v.onFindNext)
	fCase := gtk.NewToggleButton()
	fCase.SetLabel("Aa")
	fCase.AddCssClass("flat")
	fCase.SetTooltipText(state.Tr("webChannel.findMatchCase", "Match case"))
	v.findMatchCase = fCase
	fClose := gtk.NewButtonFromIconName("window-close-symbolic")
	fClose.AddCssClass("flat")
	fClose.SetTooltipText(state.Tr("webChannel.findCloseTooltip", "Close find bar (Esc)"))
	setA11yLabel(fClose, state.Tr("webChannel.findCloseA11y", "Close find bar"))
	v.onFindClose = func(_ gtk.Button) { v.HideFindBar() }
	fClose.ConnectClicked(&v.onFindClose)
	findBox.Append(&fEnt.Widget)
	findBox.Append(&fPrev.Widget)
	findBox.Append(&fNext.Widget)
	findBox.Append(&fCase.Widget)
	findBox.Append(&fClose.Widget)
	findRev.SetChild(&findBox.Widget)
	v.findRev = findRev
	webOverlay.AddOverlay(&findRev.Widget)
	root.Append(&webOverlay.Widget)

	v.onPump = func(_ uintptr) bool {
		v.drainPendingOnUI()
		return true
	}
	v.pumpTimerID = glib.TimeoutAdd(16, &v.onPump, 0)
	return v
}

func (v *WebChannelView) effectiveHomeURL(ch models.ChannelInfo) string {
	sel := v.app.Prefs.GetSelectedRegion(ch.PluginID(), ch.Descriptor.DefaultRegionID)
	if sel != "" {
		for _, r := range ch.Descriptor.RegionPresets {
			if r.ID == sel && r.HomeURL != "" {
				return r.HomeURL
			}
		}
	}
	return ch.Descriptor.HomeURL
}

func (v *WebChannelView) effectiveAllowedHosts(ch models.ChannelInfo) []string {
	hosts := append([]string(nil), ch.Descriptor.AllowedHosts...)
	sel := v.app.Prefs.GetSelectedRegion(ch.PluginID(), ch.Descriptor.DefaultRegionID)
	if sel != "" {
		for _, r := range ch.Descriptor.RegionPresets {
			if r.ID == sel {
				hosts = append(hosts, r.AllowedHosts...)
			}
		}
	}
	return hosts
}

func (v *WebChannelView) currentScaleFactor() float64 {
	if v.picture != nil {
		return ClampScaleFactor(float64(v.picture.GetScaleFactor()))
	}
	return 1.0
}

// mapWidgetToBrowser converts GtkPicture widget coords through ContentFitContain letterboxing.
func (v *WebChannelView) mapWidgetToBrowser(wx, wy float64) (int, int, bool) {
	sf := v.lastSentScale
	if sf < 1.0 {
		sf = v.currentScaleFactor()
	}
	return MapWidgetToBrowserScaled(
		wx, wy,
		float64(v.picture.GetWidth()),
		float64(v.picture.GetHeight()),
		float64(v.frameW),
		float64(v.frameH),
		sf,
	)
}

func (v *WebChannelView) sendCommand(cmd cefclient.Command) error {
	if v == nil {
		return nil
	}
	if v.sendCmdFn != nil {
		return v.sendCmdFn(cmd)
	}
	if v.client == nil {
		return nil
	}
	return v.client.Send(cmd)
}

func (v *WebChannelView) isChannelMuted(channelID string) bool {
	if v == nil || channelID == "" {
		return false
	}
	if v.app != nil && v.app.Prefs != nil {
		return slices.Contains(v.app.Prefs.Snapshot().MutedChannelIDs, channelID)
	}
	return v.activeChannelID == channelID && v.backgroundMuted
}

func (v *WebChannelView) setChannelPlaying(channelID string, playing bool) {
	if v == nil || channelID == "" {
		return
	}
	if v.channelPlaying == nil {
		v.channelPlaying = map[string]bool{}
	}
	if playing {
		v.channelPlaying[channelID] = true
	} else {
		delete(v.channelPlaying, channelID)
	}
}

func (v *WebChannelView) clearAllChannelPlaying() []string {
	if v == nil || len(v.channelPlaying) == 0 {
		return nil
	}
	ids := make([]string, 0, len(v.channelPlaying))
	for id := range v.channelPlaying {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	clear(v.channelPlaying)
	return ids
}

func (v *WebChannelView) knownPoolChannelIDs() []string {
	seen := map[string]bool{}
	add := func(id string) {
		id = strings.TrimSpace(id)
		if id != "" {
			seen[id] = true
		}
	}
	add(v.activeChannelID)
	for _, s := range v.poolSessions {
		add(s.ChannelID)
	}
	for id := range v.channelPlaying {
		add(id)
	}
	ids := make([]string, 0, len(seen))
	for id := range seen {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	return ids
}

func (v *WebChannelView) audiblePlayingChannelID() string {
	if v == nil || len(v.channelPlaying) == 0 {
		return ""
	}
	if v.activeChannelID != "" && v.channelPlaying[v.activeChannelID] && !v.isChannelMuted(v.activeChannelID) {
		return v.activeChannelID
	}
	ids := make([]string, 0, len(v.channelPlaying))
	for id := range v.channelPlaying {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	for _, id := range ids {
		if !v.isChannelMuted(id) {
			return id
		}
	}
	return ""
}

func (v *WebChannelView) hasAudiblePlayingChannel() bool {
	return v.audiblePlayingChannelID() != ""
}

func (v *WebChannelView) pauseChannelForSession(channelID string) {
	if v == nil || channelID == "" {
		return
	}
	v.setChannelPlaying(channelID, false)
	if v.activeChannelID == channelID {
		v.backgroundPaused = true
	}
	_ = v.sendCommand(cefclient.Command{Type: "pause_media", ChannelID: channelID})
}

func (v *WebChannelView) muteChannelForSession(channelID string, muted bool) {
	if v == nil || channelID == "" {
		return
	}
	if v.activeChannelID == channelID {
		v.backgroundMuted = muted
	}
	_ = v.sendCommand(cefclient.Command{Type: "mute", ChannelID: channelID, Muted: cefclient.BoolPtr(muted)})
}

// PauseAllForRouteChange pauses every active/pooled CEF channel when an audio output sink is lost.
func (v *WebChannelView) PauseAllForRouteChange() {
	if v == nil {
		return
	}
	ids := v.knownPoolChannelIDs()
	v.backgroundPaused = true
	for _, id := range ids {
		v.setChannelPlaying(id, false)
		_ = v.sendCommand(cefclient.Command{Type: "pause_media", ChannelID: id})
		if v.mw != nil {
			v.mw.TransitionAudioSession(sourceStoppedEvent(audioSessionSourceWebChannel(id)))
		}
	}
}

// ResyncWebAudio re-asserts authoritative user mute state across active/pooled CEF channels after route changes.
func (v *WebChannelView) ResyncWebAudio() {
	if v == nil {
		return
	}
	for _, id := range v.knownPoolChannelIDs() {
		muted := v.isChannelMuted(id)
		if v.activeChannelID == id {
			v.backgroundMuted = muted
		}
		_ = v.sendCommand(cefclient.Command{Type: "mute", ChannelID: id, Muted: cefclient.BoolPtr(muted)})
	}
}

// SetBackgroundMuted updates browser mute state without forcing play() or pause().
func (v *WebChannelView) SetBackgroundMuted(muted bool) {
	v.backgroundMuted = muted
	_ = v.sendCommand(cefclient.Command{Type: "mute", ChannelID: v.activeChannelID, Muted: cefclient.BoolPtr(muted)})
}

// IsMediaActive reports whether any unmuted WebChannel is actively playing media for SNI/inhibit tracking.
func (v *WebChannelView) IsMediaActive() bool {
	return v != nil && (v.client != nil || v.sendCmdFn != nil) && v.hasAudiblePlayingChannel()
}

// SetBackgroundPaused mutes/pauses on stage switch AND unmutes/resumes cleanly on return without
// claiming MPRIS "Playing" until the browser emits an actual playback event.
func (v *WebChannelView) SetBackgroundPaused(paused, muted bool) {
	v.backgroundPaused = paused
	v.backgroundMuted = muted
	_ = v.sendCommand(cefclient.Command{Type: "mute", ChannelID: v.activeChannelID, Muted: cefclient.BoolPtr(muted)})
	if paused {
		v.setChannelPlaying(v.activeChannelID, false)
		_ = v.sendCommand(cefclient.Command{Type: "pause_media", ChannelID: v.activeChannelID})
		if v.mw != nil && v.activeChannelID != "" {
			v.mw.TransitionAudioSession(sourceStoppedEvent(audioSessionSourceWebChannel(v.activeChannelID)))
		}
	} else {
		_ = v.sendCommand(cefclient.Command{Type: "resume_media", ChannelID: v.activeChannelID})
	}
	v.syncMPRIS()
	if v.app != nil {
		v.app.SyncSNIPlayback()
	}
}

func (v *WebChannelView) ToggleMediaPlayPause() {
	if v.client == nil && v.sendCmdFn == nil {
		return
	}
	_ = v.sendCommand(cefclient.Command{Type: "toggle_play_pause", ChannelID: v.activeChannelID})
	v.backgroundPaused = !v.backgroundPaused
	if v.backgroundPaused {
		v.setChannelPlaying(v.activeChannelID, false)
		if v.mw != nil && v.activeChannelID != "" {
			v.mw.TransitionAudioSession(sourceStoppedEvent(audioSessionSourceWebChannel(v.activeChannelID)))
		}
		v.syncMPRIS()
	}
}

func (v *WebChannelView) SyncColorScheme(dark bool) {
	if v.client != nil {
		_ = v.client.Send(cefclient.Command{Type: "set_theme", DarkMode: cefclient.BoolPtr(dark)})
	}
}

func (v *WebChannelView) RefreshWidevineBanner() {
	if v.activeChannel == nil {
		return
	}
	wv := v.app.WidevineStatus()
	if v.activeChannel.DrmProtected && !wv.Found {
		v.drmBanner.SetTitle(state.Tr("webChannel.widevineNotConfiguredHint", "Widevine CDM not configured…"))
		v.drmBanner.SetRevealed(true)
	} else {
		v.drmBanner.SetRevealed(false)
	}
}

func (v *WebChannelView) updateRegionPicker(ch models.ChannelInfo) {
	v.suppressRegion = true
	defer func() { v.suppressRegion = false }()
	if len(ch.Descriptor.RegionPresets) <= 1 {
		v.regionIDs = nil
		v.regionDrop.SetVisible(false)
		return
	}
	labels := make([]string, len(ch.Descriptor.RegionPresets))
	ids := make([]string, len(ch.Descriptor.RegionPresets))
	sel := v.app.Prefs.GetSelectedRegion(ch.PluginID(), ch.Descriptor.DefaultRegionID)
	selIdx := uint32(0)
	for i, r := range ch.Descriptor.RegionPresets {
		labels[i] = r.Label
		ids[i] = r.ID
		if r.ID == sel {
			selIdx = uint32(i)
		}
	}
	v.regionIDs = ids
	v.regionDrop.SetModel(gtk.NewStringList(labels))
	v.regionDrop.SetSelected(selIdx)
	v.regionDrop.SetVisible(true)
}

func (v *WebChannelView) currentViewportSize() (int, int) {
	w := int(v.picture.GetWidth())
	h := int(v.picture.GetHeight())
	if w < 320 || h < 240 {
		if v.mw != nil && v.mw.Win != nil {
			ww := int(v.mw.Win.GetWidth()) - 280
			wh := int(v.mw.Win.GetHeight()) - 140
			if ww >= 480 && wh >= 320 {
				return ww, wh
			}
		}
		return 1024, 640
	}
	return w, h
}

func (v *WebChannelView) setFullscreenChromeHidden(hidden bool) {
	if v.chromeBox != nil {
		v.chromeBox.SetVisible(!hidden)
	}
	if hidden {
		v.HideFindBar()
	}
	v.lastResizeCheck = time.Time{}
}

func (v *WebChannelView) ShutdownClient() {
	if v.mw != nil {
		v.mw.exitWebChannelFullscreen(false)
	}
	v.heldMouseMods = 0
	if v.activeChannelID != "" {
		v.removePoolSession(v.activeChannelID)
	}
	if v.client != nil {
		v.client.Close()
		v.client = nil
	}
	stopped := v.clearAllChannelPlaying()
	if v.mw != nil {
		for _, id := range stopped {
			v.mw.TransitionAudioSession(sourceStoppedEvent(audioSessionSourceWebChannel(id)))
		}
	}
	v.activeChannelID = ""
	v.activeProfileID = ""
	v.syncMPRIS()
	v.evMu.Lock()
	v.pendingFrame = nil
	v.pendingEvs = nil
	v.evMu.Unlock()
}

func (v *WebChannelView) ensurePumpTimer() {
	if v.pumpTimerID == 0 {
		v.pumpTimerID = glib.TimeoutAdd(16, &v.onPump, 0)
	}
}

// RebindActiveIfMatches restarts the running helper when Secret, Isolated, or ExtraAllowedHosts changes.
// When crossing a profile boundary (e.g. Secret -> Default), navigates to homeURL rather than replaying a private URL.
func (v *WebChannelView) RebindActiveIfMatches(pluginID string) {
	if v.activeChannel == nil || !strings.EqualFold(v.activeChannel.PluginID(), pluginID) {
		return
	}
	if v.client == nil {
		return
	}
	ch := *v.activeChannel
	prevProfile := v.activeProfileID
	isSecret := v.app.IsChannelSecret(ch.PluginID())
	useIsolated := v.app.Prefs.IsChannelIsolated(ch.PluginID())
	nextProfile, _, _ := state.EffectiveProfileUUID(ch, isSecret, useIsolated, v.app.Catalog.DefaultProfileUUID, v.app.Catalog.SecretProfileUUID)
	targetURL := v.currentURL
	if prevProfile != "" && prevProfile != nextProfile {
		targetURL = v.effectiveHomeURL(ch)
	}
	v.ShutdownClient()
	v.OpenChannel(ch, targetURL)
}

func (v *WebChannelView) RestartActiveChannel() {
	if v.activeChannel == nil {
		return
	}
	ch := *v.activeChannel
	url := v.currentURL
	v.ShutdownClient()
	v.OpenChannel(ch, url)
}

func (v *WebChannelView) ConfirmClearChannelSession() {
	if v.activeChannel == nil {
		return
	}
	ch := *v.activeChannel
	selRegion := v.app.Prefs.GetSelectedRegion(ch.PluginID(), ch.Descriptor.DefaultRegionID)
	owned := state.OwnedNonSharedHosts(ch, selRegion)
	if len(owned) == 0 {
		v.mw.ShowToast(state.Tr("webChannel.noDomainsToClear", "No channel-specific domains available to clear safely."))
		return
	}
	v.mw.ConfirmDestructive(
		state.Tr("settings.clearChannelSession", "Clear Channel Session")+" ("+ch.Name()+")",
		strings.Join(owned, ", "),
		state.Tr("webChannel.signOutShort", "Sign Out"),
		func() {
			if v.client == nil {
				v.mw.ShowToast(fmt.Sprintf(state.Tr("webChannel.cannotClearNotOpenFormat", "Cannot clear session: %s is not currently open."), ch.Name()))
				return
			}
			if err := v.client.Send(cefclient.Command{Type: "clear_host_data", Hosts: owned}); err != nil {
				v.mw.ShowToast(state.Tr("webChannel.clearSessionFailedPrefix", "Failed to clear session: ") + err.Error())
				return
			}
			_ = v.client.Send(cefclient.Command{Type: "reload"})
			v.mw.ShowToast(fmt.Sprintf(state.Tr("webChannel.clearingSessionFormat", "Clearing session for %s (awaiting confirmation)…"), ch.Name()))
		},
	)
}

func (v *WebChannelView) ShowFindBar() {
	if v.findRev == nil || v.findEntry == nil {
		return
	}
	v.findRev.SetRevealChild(true)
	v.findEntry.GrabFocus()
}

func (v *WebChannelView) HideFindBar() {
	if v.findRev != nil {
		v.findRev.SetRevealChild(false)
	}
	if v.client != nil {
		_ = v.client.Send(cefclient.Command{Type: "stop_finding"})
	}
}

func (v *WebChannelView) runFindInPage(query string, forward, findNext bool) {
	if v.client == nil {
		return
	}
	matchCase := v.findMatchCase != nil && v.findMatchCase.GetActive()
	_ = v.client.Send(cefclient.Command{
		Type:      "find_in_page",
		Query:     query,
		Forward:   cefclient.BoolPtr(forward),
		MatchCase: matchCase,
		FindNext:  findNext,
	})
}

func (v *WebChannelView) AdjustZoom(delta float64) {
	v.zoomLevel += delta
	if v.zoomLevel < -4.0 {
		v.zoomLevel = -4.0
	}
	if v.zoomLevel > 6.0 {
		v.zoomLevel = 6.0
	}
	if v.client != nil {
		z := v.zoomLevel
		_ = v.client.Send(cefclient.Command{Type: "set_zoom", ZoomLevel: &z})
	}
	pct := 100 + int(v.zoomLevel*15)
	v.mw.ShowToast(fmt.Sprintf(state.Tr("webChannel.zoomFormat", "Zoom %d%%"), pct))
}

func (v *WebChannelView) ResetZoom() {
	v.zoomLevel = 0
	if v.client != nil {
		z := 0.0
		_ = v.client.Send(cefclient.Command{Type: "set_zoom", ZoomLevel: &z})
	}
	v.mw.ShowToast(fmt.Sprintf(state.Tr("webChannel.zoomFormat", "Zoom %d%%"), 100))
}
