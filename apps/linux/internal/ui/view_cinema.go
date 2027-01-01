package ui

import (
	"fmt"
	"math"
	"math/rand"
	"time"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"codeberg.org/puregotk/puregotk/v4/pango"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

type CinemaView struct {
	Root            *gtk.Box
	app             *AppController
	mw              *MainWindow
	splitView       *adw.OverlaySplitView
	inspector       *CinemaInspector
	player          *mpv.Player
	playerErr       string
	surface         *VideoSurface
	subLabel        *gtk.Label
	sub2Label       *gtk.Label
	titleLabel      *gtk.Label
	sourcePill      *gtk.Label
	timeLabel       *gtk.Label
	seekScale       *gtk.Scale
	seekOverlayPic  *gtk.Picture
	topHUDRev       *gtk.Revealer
	botHUDRev       *gtk.Revealer
	osdRev          *gtk.Revealer
	osdLbl          *gtk.Label
	bufferRev          *gtk.Revealer
	bufferSpinner      *gtk.Spinner
	bufferLbl          *gtk.Label
	posterRev          *gtk.Revealer
	posterPic          *gtk.Picture
	audioStage         *CinemaAudioStage
	scrub              *ScrubPreview
	hasShownFirstFrame bool
	lastPreconnectKey  string
	onPreconnect       func(string)
	isBuffering        bool
	bufferingSince     time.Time
	hudPinned       bool
	freezeRender    bool
	lastHUDWakeAt   time.Time
	lastOSDStepAt   time.Time
	lastScrubKey    string
	prevBtn         *gtk.Button
	playBtn         *gtk.Button
	nextBtn         *gtk.Button
	muteBtn         *gtk.ToggleButton
	loopBtn         *gtk.ToggleButton
	inspBtn         *gtk.ToggleButton
	speedDrop       *gtk.DropDown
	audioDrop       *gtk.DropDown
	subDrop         *gtk.DropDown
	sleepDrop       *gtk.DropDown
	volScale        *gtk.Scale
	stageStack      *gtk.Stack
	cues            []coreabi.SubtitleCue
	cues2           []coreabi.SubtitleCue
	audioTrackIDs   []int64
	subTrackIDs     []int64
	trackCountSeen  int64
	suppressTracks  bool
	activeTitle       string
	activeSubtitle    string
	activeURI         string
	activeEntryID     string
	activePodcastEpID string
	activeArtwork     string
	activeSpeed       float64
	loopStatus        string
	shuffle           bool
	queue             []string
	queueIdx          int
	timerID           uint32
	ignoreSeek        bool
	suppressPersist   bool
	suppressSpeedSync bool
	suppressLoopSync  bool
	isSeeking         bool
	lastUserSeekAt  time.Time
	isPlaying       bool
	lastHistorySec  float64
	abLoopA         float64
	abLoopB         float64
	aspectOverride        string
	lastCropPollAt        time.Time
	cropReconfigPumpUntil time.Time
	lastFitDims           [2]float64
	sleepDeadline   time.Time
	sleepEndOfTrack bool
	miniWin         *adw.Window
	miniTitleLbl    *gtk.Label
	miniPlayBtn     *gtk.Button
	miniSeek        *gtk.Scale
	miniVol         *gtk.Scale
	miniPreview     *miniVideoPreview
	ignoreMiniSync  bool
	onMiniPlay      func(gtk.Button)
	onMiniPrev      func(gtk.Button)
	onMiniNext      func(gtk.Button)
	onMiniExpand    func(gtk.Button)
	onMiniSeek      func(gtk.Range)
	onMiniVol       func(gtk.Range)
	onMiniQuitKey   func(gtk.EventControllerKey, uint32, uint32, gdk.ModifierType) bool
	onMiniQuitRel   func(gtk.EventControllerKey, uint32, uint32, gdk.ModifierType)
	onMiniQuitFocus func(gtk.EventControllerFocus)

	speedNotify   notifySlot
	audioNotify   notifySlot
	subNotify     notifySlot
	sleepNotify   notifySlot
	onTick        glib.SourceFunc
	onMotion      func(gtk.EventControllerMotion, float64, float64)
	onPrev        func(gtk.Button)
	onPlay        func(gtk.Button)
	onNext        func(gtk.Button)
	onBack10      func(gtk.Button)
	onFwd10       func(gtk.Button)
	onMute        func(gtk.ToggleButton)
	onFull        func(gtk.Button)
	onMiniOpen    func(gtk.Button)
	onShortcuts   func(gtk.Button)
	onInspToggle  func(gtk.ToggleButton)
	onLoop        func(gtk.ToggleButton)
	onSeek        func(gtk.Range)
	onSeekChange  func(gtk.Range, gtk.ScrollType, float64) bool
	onSeekPressed func(gtk.GestureClick, int32, float64, float64)
	onSeekRelease func(gtk.GestureClick, int32, float64, float64)
	onVol         func(gtk.Range)
	onDblClick    func(gtk.GestureClick, int32, float64, float64)
	onEmptyOpen   func(gtk.Button)
}

func NewCinemaView(app *AppController, mw *MainWindow) *CinemaView {
	initLoop := "None"
	if app.Prefs.Snapshot().LoopEnabled {
		initLoop = "Track"
	}
	initSpeed := app.Prefs.Snapshot().PlaybackSpeed
	if initSpeed < 0.25 || initSpeed > 4.0 {
		initSpeed = 1.0
	}
	v := &CinemaView{
		app:           app,
		mw:            mw,
		abLoopA:       -1,
		abLoopB:       -1,
		activeSpeed:   initSpeed,
		loopStatus:    initLoop,
		lastHUDWakeAt: time.Now(),
	}

	if p, err := mpv.NewCore(960, 540); err != nil {
		v.playerErr = err.Error()
	} else {
		v.player = p
		if app.BandwidthStore != nil {
			p.SetBandwidthStore(app.BandwidthStore)
		}
		snap := app.Prefs.Snapshot()
		p.SetVolume(snap.Volume * 100.0)
		p.SetSpeed(snap.PlaybackSpeed)
		p.SetLoop(snap.LoopEnabled)
		if snap.AudioDelayMS != 0 {
			p.SetAudioDelay(float64(snap.AudioDelayMS) / 1000.0)
		}
		if snap.AudioDevice != "" {
			p.SetAudioDevice(snap.AudioDevice)
		}
		v.ApplyAudioDSP()
	}

	root := gtk.NewBox(gtk.OrientationVerticalValue, 0)
	root.AddCssClass("scena-cinema-root")
	v.Root = root

	// Sliding Inspector via AdwOverlaySplitView on the trailing edge (Ctrl+I).
	split := adw.NewOverlaySplitView()
	split.SetSidebarPosition(gtk.PackEndValue)
	split.SetCollapsed(true)
	split.SetShowSidebar(false)
	split.SetMinSidebarWidth(320)
	split.SetMaxSidebarWidth(380)
	split.SetVexpand(true)
	split.SetHexpand(true)
	v.splitView = split

	// Full-bleed dark #0A0B0E video overlay with auto-hiding floating dark glass HUD.
	overlay := gtk.NewOverlay()
	overlay.AddCssClass("scena-cinema-root")
	overlay.SetVexpand(true)
	overlay.SetHexpand(true)

	stageStack := gtk.NewStack()
	stageStack.SetVexpand(true)
	stageStack.SetHexpand(true)
	stageStack.SetHhomogeneous(false)
	stageStack.SetVhomogeneous(false)
	v.stageStack = stageStack

	surface := NewLabeledVideoSurface("cinema", v.player)
	surface.OnStateChanged = func(_ string) {
		if v.mw != nil && v.mw.activeRoute.Kind == "cinema" && v.mw.ContentTitle != nil {
			v.mw.ContentTitle.SetSubtitle(v.activeTitle)
		}
	}
	v.surface = surface
	dbl := gtk.NewGestureClick()
	dbl.SetButton(1)
	v.onDblClick = func(_ gtk.GestureClick, nPress int32, _ float64, _ float64) {
		v.wakeHUD()
		if nPress == 2 {
			v.toggleFullscreen()
		}
	}
	dbl.ConnectPressed(&v.onDblClick)
	surface.Stack.AddController(&dbl.EventController)

	emptyBox := gtk.NewBox(gtk.OrientationVerticalValue, SpaceSM)
	emptyBox.AddCssClass("scena-cinema-root")
	emptyBox.SetValign(gtk.AlignCenterValue)
	emptyBox.SetHalign(gtk.AlignCenterValue)
	emptyIcon := gtk.NewImageFromIconName("media-playback-start-symbolic")
	emptyIcon.AddCssClass("scena-cinema-title")
	emptyIcon.SetPixelSize(56)
	emptyTitle := gtk.NewLabel(state.Tr("cinema.stageReady", "Cinema Stage Ready"))
	emptyTitle.AddCssClass("title-2")
	emptyTitle.AddCssClass("scena-cinema-title")
	emptyDesc := gtk.NewLabel(state.Tr("cinema.fullscreenHint", "Open a file or pick media from Local Media / Podcasts."))
	emptyDesc.AddCssClass("scena-cinema-dim")
	emptyDesc.SetWrap(true)
	emptyDesc.SetJustify(gtk.JustifyCenterValue)
	emptyDesc.SetMaxWidthChars(50)
	if v.playerErr != "" {
		emptyDesc.SetText(state.Tr("cinema.libmpvUnavailablePrefix", "libmpv unavailable: ") + v.playerErr)
	}
	openCTA := gtk.NewButtonWithLabel(state.Tr("action.openFile", "Open Media File…"))
	openCTA.AddCssClass("pill")
	openCTA.AddCssClass("suggested-action")
	openCTA.SetMarginTop(SpaceSM)
	v.onEmptyOpen = func(_ gtk.Button) { v.mw.PromptOpenMediaFile() }
	openCTA.ConnectClicked(&v.onEmptyOpen)
	emptyBox.Append(&emptyIcon.Widget)
	emptyBox.Append(&emptyTitle.Widget)
	emptyBox.Append(&emptyDesc.Widget)
	emptyBox.Append(&openCTA.Widget)

	audioStage := NewCinemaAudioStage(v)
	v.audioStage = audioStage
	stageStack.AddNamed(&emptyBox.Widget, "empty")
	stageStack.AddNamed(&surface.Stack.Widget, "video")
	stageStack.AddNamed(&audioStage.Root.Widget, "audio")
	stageStack.SetVisibleChildName("empty")
	overlay.SetChild(&stageStack.Widget)

	// Poster-to-first-frame crossfade overlay (fades out when first frame renders).
	posterRev := gtk.NewRevealer()
	posterRev.SetTransitionType(gtk.RevealerTransitionTypeCrossfadeValue)
	posterRev.SetTransitionDuration(SpinaMotionMs("fast", 150))
	posterRev.SetRevealChild(false)
	posterRev.SetCanTarget(false)
	posterWrap := gtk.NewBox(gtk.OrientationVerticalValue, 0)
	posterWrap.AddCssClass("scena-cinema-root")
	posterPic := gtk.NewPicture()
	posterPic.SetCanShrink(true)
	posterPic.SetHexpand(true)
	posterPic.SetVexpand(true)
	posterWrap.Append(&posterPic.Widget)
	posterRev.SetChild(&posterWrap.Widget)
	v.posterRev = posterRev
	v.posterPic = posterPic
	overlay.AddOverlay(&posterRev.Widget)

	// Dual subtitles.
	sub2Lbl := gtk.NewLabel("")
	sub2Lbl.AddCssClass("scena-subtitle-overlay")
	sub2Lbl.SetHalign(gtk.AlignCenterValue)
	sub2Lbl.SetValign(gtk.AlignStartValue)
	sub2Lbl.SetJustify(gtk.JustifyCenterValue)
	sub2Lbl.SetWrap(true)
	sub2Lbl.SetMarginTop(marginStageTop)
	sub2Lbl.SetVisible(false)
	v.sub2Label = sub2Lbl
	overlay.AddOverlay(&sub2Lbl.Widget)

	subLbl := gtk.NewLabel("")
	subLbl.AddCssClass("scena-subtitle-overlay")
	subLbl.SetHalign(gtk.AlignCenterValue)
	subLbl.SetValign(gtk.AlignEndValue)
	subLbl.SetJustify(gtk.JustifyCenterValue)
	subLbl.SetWrap(true)
	subLbl.SetMarginBottom(marginSubtitleBottom)
	subLbl.SetVisible(false)
	v.subLabel = subLbl
	overlay.AddOverlay(&subLbl.Widget)
	v.ApplySubtitleStyle()

	// Center OSD feedback pill on keyboard shortcuts.
	osdRev := gtk.NewRevealer()
	osdRev.SetTransitionType(gtk.RevealerTransitionTypeCrossfadeValue)
	osdRev.SetTransitionDuration(160)
	osdRev.SetRevealChild(false)
	osdRev.SetHalign(gtk.AlignCenterValue)
	osdRev.SetValign(gtk.AlignCenterValue)
	osdRev.SetCanTarget(false)
	osdLbl := gtk.NewLabel("")
	osdLbl.AddCssClass("scena-osd-pill")
	osdRev.SetChild(&osdLbl.Widget)
	v.osdRev = osdRev
	v.osdLbl = osdLbl
	overlay.AddOverlay(&osdRev.Widget)

	// 400ms-debounced remote buffering pill positioned cleanly above the bottom HUD.
	bufferRev := gtk.NewRevealer()
	bufferRev.SetTransitionType(gtk.RevealerTransitionTypeCrossfadeValue)
	bufferRev.SetTransitionDuration(SpinaMotionMs("fast", 150))
	bufferRev.SetRevealChild(false)
	bufferRev.SetHalign(gtk.AlignCenterValue)
	bufferRev.SetValign(gtk.AlignEndValue)
	bufferRev.SetMarginBottom(marginBufferPillBottom)
	bufferRev.SetCanTarget(false)
	bufferBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpinaSpacePx("xs", SpaceXS))
	bufferBox.AddCssClass("scena-osd-pill")
	bufferSpinner := gtk.NewSpinner()
	bufferLbl := gtk.NewLabel(state.Tr("inspector.channelLoading", "Loading…"))
	bufferLbl.AddCssClass("caption")
	bufferBox.Append(&bufferSpinner.Widget)
	bufferBox.Append(&bufferLbl.Widget)
	bufferRev.SetChild(&bufferBox.Widget)
	v.bufferRev = bufferRev
	v.bufferSpinner = bufferSpinner
	v.bufferLbl = bufferLbl
	overlay.AddOverlay(&bufferRev.Widget)

	// Floating TOP dark glass HUD capsule (ZERO light-grey top strip even in Light Mode!).
	topRev := gtk.NewRevealer()
	topRev.SetTransitionType(gtk.RevealerTransitionTypeCrossfadeValue)
	topRev.SetTransitionDuration(200)
	topRev.SetRevealChild(true)
	topRev.SetValign(gtk.AlignStartValue)
	topRev.SetMarginTop(SpaceMD)
	topRev.SetMarginStart(SpaceMD)
	topRev.SetMarginEnd(SpaceMD)
	topBar := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	topBar.AddCssClass("scena-hud-glass")

	titleLbl := gtk.NewLabel(state.Tr("cinema.stageReady", "Cinema Stage Ready"))
	titleLbl.SetXalign(0)
	titleLbl.SetEllipsize(pango.EllipsizeEndValue)
	titleLbl.SetWidthChars(1)
	titleLbl.SetHexpand(true)
	titleLbl.AddCssClass("heading")
	v.titleLabel = titleLbl
	topBar.Append(&titleLbl.Widget)

	srcPill := gtk.NewLabel(state.Tr("cinema.sourcePill", "Cinema"))
	srcPill.AddCssClass("scena-chip-badge")
	v.sourcePill = srcPill
	topBar.Append(&srcPill.Widget)

	audioDrop := gtk.NewDropDown(gtk.NewStringList([]string{state.Tr("audio.none", "Audio: Auto")}), nil)
	audioDrop.SetTooltipText(state.Tr("a11y.audioTrack", "Audio track"))
	setA11yLabel(audioDrop, state.Tr("a11y.audioTrack", "Audio track"))
	v.audioNotify.watchUint(&audioDrop.Object, audioDrop.GetSelected, func(sel uint32) {
		if v.suppressTracks || v.player == nil || int(sel) >= len(v.audioTrackIDs) {
			return
		}
		v.player.SetAudioTrack(v.audioTrackIDs[sel])
	})
	v.audioDrop = audioDrop
	topBar.Append(&audioDrop.Widget)

	subDrop := gtk.NewDropDown(gtk.NewStringList([]string{state.Tr("subtitle.off", "Subs: Off")}), nil)
	subDrop.SetTooltipText(state.Tr("a11y.primarySubtitleTrack", "Subtitle track"))
	setA11yLabel(subDrop, state.Tr("a11y.primarySubtitleTrack", "Subtitle track"))
	v.subNotify.watchUint(&subDrop.Object, subDrop.GetSelected, func(sel uint32) {
		if v.suppressTracks || v.player == nil || int(sel) >= len(v.subTrackIDs) {
			return
		}
		v.player.SetSubtitleTrack(v.subTrackIDs[sel])
	})
	v.subDrop = subDrop
	topBar.Append(&subDrop.Widget)

	sleepDrop := gtk.NewDropDown(gtk.NewStringList([]string{
		state.Tr("sleepTimer.off", "Timer: Off"),
		"15m", "30m", "60m",
		state.Tr("sleepTimer.endOfTrack", "End of Track"),
	}), nil)
	v.sleepNotify.watchUint(&sleepDrop.Object, sleepDrop.GetSelected, func(sel uint32) {
		v.sleepEndOfTrack = false
		v.sleepDeadline = time.Time{}
		switch sel {
		case 1:
			v.sleepDeadline = time.Now().Add(15 * time.Minute)
		case 2:
			v.sleepDeadline = time.Now().Add(30 * time.Minute)
		case 3:
			v.sleepDeadline = time.Now().Add(60 * time.Minute)
		case 4:
			v.sleepEndOfTrack = true
		}
	})
	v.sleepDrop = sleepDrop
	topBar.Append(&sleepDrop.Widget)

	miniBtn := gtk.NewButtonFromIconName("window-new-symbolic")
	miniBtn.AddCssClass("flat")
	miniBtn.SetTooltipText(state.Tr("nav.miniPlayer", "Mini-Player"))
	setA11yLabel(miniBtn, state.Tr("nav.miniPlayer", "Mini-Player"))
	v.onMiniOpen = func(_ gtk.Button) { v.ShowMiniPlayer() }
	miniBtn.ConnectClicked(&v.onMiniOpen)
	topBar.Append(&miniBtn.Widget)

	helpBtn := gtk.NewButtonFromIconName("help-about-symbolic")
	helpBtn.AddCssClass("flat")
	helpBtn.SetTooltipText(state.Tr("shortcuts.title", "Keyboard Shortcuts") + " (?)")
	setA11yLabel(helpBtn, state.Tr("shortcuts.title", "Keyboard Shortcuts"))
	v.onShortcuts = func(_ gtk.Button) { v.mw.ShowShortcutsDialog() }
	helpBtn.ConnectClicked(&v.onShortcuts)
	topBar.Append(&helpBtn.Widget)

	inspBtn := gtk.NewToggleButton()
	inspBtn.SetIconName("sidebar-show-right-symbolic")
	inspBtn.AddCssClass("flat")
	inspBtn.SetTooltipText(state.Tr("nav.inspector", "Inspector") + " (Ctrl+I)")
	setA11yLabel(inspBtn, state.Tr("shortcuts.toggleInspector", "Toggle Cinema Inspector"))
	v.inspBtn = inspBtn
	v.onInspToggle = func(b gtk.ToggleButton) {
		v.SetInspectorVisible(b.GetActive())
	}
	inspBtn.ConnectToggled(&v.onInspToggle)
	topBar.Append(&inspBtn.Widget)

	topRev.SetChild(&topBar.Widget)
	v.topHUDRev = topRev
	overlay.AddOverlay(&topRev.Widget)

	// Floating BOTTOM dark glass HUD dock.
	botRev := gtk.NewRevealer()
	botRev.SetTransitionType(gtk.RevealerTransitionTypeCrossfadeValue)
	botRev.SetTransitionDuration(200)
	botRev.SetRevealChild(true)
	botRev.SetValign(gtk.AlignEndValue)
	botRev.SetMarginBottom(SpaceMD)
	botRev.SetMarginStart(SpaceMD)
	botRev.SetMarginEnd(SpaceMD)

	botCard := gtk.NewBox(gtk.OrientationVerticalValue, SpaceXS)
	botCard.AddCssClass("scena-hud-glass")

	// Scrubber layered with chapter tick & A-B loop highlight bar.
	seekRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceSM)
	seekStack := gtk.NewOverlay()
	seekStack.SetHexpand(true)

	scrubPic := gtk.NewPicture()
	scrubPic.SetCanShrink(true)
	scrubPic.SetHexpand(true)
	scrubPic.SetSizeRequest(-1, sizeScrubOverlayHeight)
	scrubPic.SetValign(gtk.AlignCenterValue)
	scrubPic.SetCanTarget(false)
	v.seekOverlayPic = scrubPic
	seekStack.SetChild(&scrubPic.Widget)

	seek := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 0, 100, 0.5)
	seek.SetDrawValue(false)
	seek.SetHexpand(true)
	setA11yLabel(seek, state.Tr("a11y.playbackSeekBar", "Playback seek bar"))
	v.seekScale = seek
	v.scrub = NewScrubPreview(v, seek)
	seekStack.AddOverlay(&seek.Widget)

	seekClick := gtk.NewGestureClick()
	seekClick.SetButton(1)
	v.onSeekPressed = func(_ gtk.GestureClick, _ int32, _ float64, _ float64) {
		v.isSeeking = true
		v.wakeHUD()
	}
	v.onSeekRelease = func(_ gtk.GestureClick, _ int32, _ float64, _ float64) {
		v.isSeeking = false
		v.lastUserSeekAt = time.Now()
		if v.player != nil {
			v.player.SeekAbsolute(seek.GetValue())
		}
	}
	seekClick.ConnectPressed(&v.onSeekPressed)
	seekClick.ConnectReleased(&v.onSeekRelease)
	seek.AddController(&seekClick.EventController)

	v.onSeekChange = func(_ gtk.Range, _ gtk.ScrollType, value float64) bool {
		v.lastUserSeekAt = time.Now()
		if v.player != nil && !v.isSeeking {
			v.player.SeekAbsolute(value)
		}
		return false
	}
	seek.ConnectChangeValue(&v.onSeekChange)

	v.onSeek = func(r gtk.Range) {
		if v.ignoreSeek || v.player == nil || v.isSeeking {
			return
		}
		v.lastUserSeekAt = time.Now()
		v.player.SeekAbsolute(r.GetValue())
	}
	seek.ConnectValueChanged(&v.onSeek)

	timeLbl := gtk.NewLabel("00:00 / 00:00")
	timeLbl.AddCssClass("caption")
	timeLbl.AddCssClass("numeric")
	v.timeLabel = timeLbl
	seekRow.Append(&seekStack.Widget)
	seekRow.Append(&timeLbl.Widget)
	botCard.Append(&seekRow.Widget)

	ctrlRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	prevBtn := gtk.NewButtonFromIconName("media-skip-backward-symbolic")
	prevBtn.AddCssClass("flat")
	prevBtn.SetTooltipText(state.Tr("a11y.previousItem", "Previous item"))
	setA11yLabel(prevBtn, state.Tr("a11y.previousItem", "Previous item"))
	prevBtn.SetSensitive(false)
	v.prevBtn = prevBtn
	v.onPrev = func(_ gtk.Button) { v.PrevTrackInQueue() }
	prevBtn.ConnectClicked(&v.onPrev)

	backBtn := gtk.NewButtonFromIconName("media-seek-backward-symbolic")
	backBtn.AddCssClass("flat")
	backBtn.SetTooltipText(state.Tr("action.skipBack", "Skip back 10 seconds"))
	setA11yLabel(backBtn, state.Tr("action.skipBack", "Skip back 10 seconds"))
	v.onBack10 = func(_ gtk.Button) { v.SeekRelative(-10); v.ShowOSD(state.Tr("cinema.osdSeekBack10", "Seek −10s")) }
	backBtn.ConnectClicked(&v.onBack10)

	playBtn := gtk.NewButtonFromIconName("media-playback-start-symbolic")
	playBtn.AddCssClass("suggested-action")
	playBtn.SetTooltipText(state.Tr("action.play", "Play / Pause (Space)"))
	setA11yLabel(playBtn, state.Tr("action.play", "Play / Pause"))
	v.playBtn = playBtn
	v.onPlay = func(_ gtk.Button) { v.TogglePlayPause() }
	playBtn.ConnectClicked(&v.onPlay)

	fwdBtn := gtk.NewButtonFromIconName("media-seek-forward-symbolic")
	fwdBtn.AddCssClass("flat")
	fwdBtn.SetTooltipText(state.Tr("action.skipForward", "Skip forward 10 seconds"))
	setA11yLabel(fwdBtn, state.Tr("action.skipForward", "Skip forward 10 seconds"))
	v.onFwd10 = func(_ gtk.Button) { v.SeekRelative(10); v.ShowOSD(state.Tr("cinema.osdSeekForward10", "Seek +10s")) }
	fwdBtn.ConnectClicked(&v.onFwd10)

	nextBtn := gtk.NewButtonFromIconName("media-skip-forward-symbolic")
	nextBtn.AddCssClass("flat")
	nextBtn.SetTooltipText(state.Tr("a11y.nextItem", "Next item"))
	setA11yLabel(nextBtn, state.Tr("a11y.nextItem", "Next item"))
	nextBtn.SetSensitive(false)
	v.nextBtn = nextBtn
	v.onNext = func(_ gtk.Button) { v.NextTrackInQueue() }
	nextBtn.ConnectClicked(&v.onNext)

	loopBtn := gtk.NewToggleButton()
	loopBtn.SetIconName("media-playlist-repeat-symbolic")
	loopBtn.AddCssClass("flat")
	v.suppressPersist = true
	v.suppressLoopSync = true
	loopBtn.SetActive(app.Prefs.Snapshot().LoopEnabled)
	v.suppressLoopSync = false
	v.loopBtn = loopBtn
	v.onLoop = func(b gtk.ToggleButton) {
		if v.suppressLoopSync {
			return
		}
		v.SetLoop(b.GetActive())
	}
	loopBtn.ConnectToggled(&v.onLoop)

	speedVals := []float64{0.75, 1.0, 1.25, 1.5, 2.0}
	speedDrop := gtk.NewDropDown(gtk.NewStringList([]string{"0.75x", "1.0x", "1.25x", "1.5x", "2.0x"}), nil)
	v.suppressSpeedSync = true
	if idx, ok := matchPresetSpeedIndex(app.Prefs.Snapshot().PlaybackSpeed, speedVals); ok {
		speedDrop.SetSelected(idx)
	} else {
		speedDrop.SetSelected(1)
	}
	v.suppressSpeedSync = false
	v.speedNotify.watchUint(&speedDrop.Object, speedDrop.GetSelected, func(sel uint32) {
		if v.suppressSpeedSync || v.suppressPersist {
			return
		}
		if int(sel) >= 0 && int(sel) < len(speedVals) {
			v.SetSpeed(speedVals[sel])
		}
	})
	v.speedDrop = speedDrop

	muteBtn := gtk.NewToggleButton()
	muteBtn.SetIconName("audio-volume-medium-symbolic")
	muteBtn.AddCssClass("flat")
	v.muteBtn = muteBtn
	v.onMute = func(b gtk.ToggleButton) {
		muted := b.GetActive()
		if v.player != nil {
			v.player.SetMute(muted)
		}
		if muted {
			b.SetIconName("audio-volume-muted-symbolic")
			v.ShowOSD(state.Tr("osd.muted", "Muted"))
		} else {
			b.SetIconName("audio-volume-medium-symbolic")
			v.ShowOSD(state.Tr("osd.unmuted", "Unmuted"))
		}
		if v.mw != nil {
			v.mw.UpdateSidebarStatus()
		}
	}
	muteBtn.ConnectToggled(&v.onMute)

	volScale := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 0, 200, 2)
	volScale.SetDrawValue(false)
	volScale.SetSizeRequest(sizeVolumeSliderCompact, -1)
	volScale.SetValue(app.Prefs.Snapshot().Volume * 100.0)
	v.volScale = volScale
	v.onVol = func(r gtk.Range) {
		val := r.GetValue()
		if v.player != nil {
			v.player.SetVolume(val)
		}
		if !v.suppressPersist {
			_ = v.app.Prefs.Update(func(p *models.Preferences) { p.Volume = val / 100.0 })
		}
	}
	volScale.ConnectValueChanged(&v.onVol)
	v.suppressPersist = false

	fullBtn := gtk.NewButtonFromIconName("view-fullscreen-symbolic")
	fullBtn.AddCssClass("flat")
	fullBtn.SetTooltipText(state.Tr("a11y.toggleFullscreen", "Toggle fullscreen (F)"))
	setA11yLabel(fullBtn, state.Tr("a11y.toggleFullscreen", "Toggle fullscreen"))
	v.onFull = func(_ gtk.Button) { v.toggleFullscreen() }
	fullBtn.ConnectClicked(&v.onFull)

	spacer := gtk.NewBox(gtk.OrientationHorizontalValue, 0)
	spacer.SetHexpand(true)

	ctrlRow.Append(&prevBtn.Widget)
	ctrlRow.Append(&backBtn.Widget)
	ctrlRow.Append(&playBtn.Widget)
	ctrlRow.Append(&fwdBtn.Widget)
	ctrlRow.Append(&nextBtn.Widget)
	ctrlRow.Append(&loopBtn.Widget)
	ctrlRow.Append(&speedDrop.Widget)
	ctrlRow.Append(&spacer.Widget)
	ctrlRow.Append(&muteBtn.Widget)
	ctrlRow.Append(&volScale.Widget)
	ctrlRow.Append(&fullBtn.Widget)
	botCard.Append(&ctrlRow.Widget)
	botRev.SetChild(&botCard.Widget)
	v.botHUDRev = botRev
	overlay.AddOverlay(&botRev.Widget)

	motion := gtk.NewEventControllerMotion()
	v.onMotion = func(_ gtk.EventControllerMotion, _, _ float64) { v.wakeHUD() }
	motion.ConnectMotion(&v.onMotion)
	overlay.AddController(&motion.EventController)

	// Build Inspector panel on the trailing overlay edge.
	v.inspector = NewCinemaInspector(v)
	split.SetContent(&overlay.Widget)
	split.SetSidebar(&v.inspector.Root.Widget)
	root.Append(&split.Widget)

	v.onTick = func(_ uintptr) bool {
		v.tick()
		return true
	}
	v.timerID = glib.TimeoutAdd(33, &v.onTick, 0)
	return v
}

func (v *CinemaView) wakeHUD() {
	v.lastHUDWakeAt = time.Now()
	if v.topHUDRev != nil {
		v.topHUDRev.SetRevealChild(true)
	}
	if v.botHUDRev != nil {
		v.botHUDRev.SetRevealChild(true)
	}
}

func (v *CinemaView) ShowOSD(text string) {
	if v.osdLbl == nil || v.osdRev == nil {
		return
	}
	v.osdLbl.SetText(text)
	v.osdRev.SetRevealChild(true)
	v.lastOSDStepAt = time.Now()
}

func (v *CinemaView) SetInspectorVisible(visible bool) {
	if v.splitView != nil {
		v.splitView.SetShowSidebar(visible)
	}
	if v.inspBtn != nil && v.inspBtn.GetActive() != visible {
		v.inspBtn.SetActive(visible)
	}
	if visible && v.inspector != nil {
		v.inspector.Refresh()
		v.wakeHUD()
	}
}

func (v *CinemaView) ToggleInspector() {
	if v.splitView == nil {
		return
	}
	v.SetInspectorVisible(!v.splitView.GetShowSidebar())
}

func (v *CinemaView) ToggleMute() {
	if v.muteBtn != nil {
		v.muteBtn.SetActive(!v.muteBtn.GetActive())
	}
}

func (v *CinemaView) IsMuted() bool {
	return v.muteBtn != nil && v.muteBtn.GetActive()
}

func (v *CinemaView) toggleFullscreen() {
	if v.mw.Win.IsFullscreen() {
		v.mw.Win.Unfullscreen()
	} else {
		v.mw.Win.Fullscreen()
	}
}

func (v *CinemaView) setLoopA() {
	if v.player == nil {
		return
	}
	v.abLoopA = v.player.Snapshot().Position
	v.player.SetABLoop(v.abLoopA, v.abLoopB)
	v.ShowOSD(fmt.Sprintf(state.Tr("cinema.osdLoopAFormat", "Loop A · %s"), formatClock(v.abLoopA)))
	v.lastScrubKey = ""
}

func (v *CinemaView) setLoopB() {
	if v.player == nil {
		return
	}
	pos := v.player.Snapshot().Position
	if v.abLoopA >= 0 && pos <= v.abLoopA+0.5 {
		v.ShowOSD(state.Tr("cinema.osdLoopTooShort", "Loop range too short"))
		return
	}
	v.abLoopB = pos
	v.player.SetABLoop(v.abLoopA, v.abLoopB)
	v.ShowOSD(fmt.Sprintf(state.Tr("cinema.osdLoopBFormat", "Loop B · %s"), formatClock(v.abLoopB)))
	v.lastScrubKey = ""
}

func (v *CinemaView) clearABLoop() {
	v.abLoopA, v.abLoopB = -1, -1
	if v.player != nil {
		v.player.SetABLoop(-1, -1)
	}
	v.ShowOSD(state.Tr("cinema.osdLoopCleared", "A–B Loop Cleared"))
	v.lastScrubKey = ""
}

func (v *CinemaView) HandleKey(keyval uint32, mods gdk.ModifierType) bool {
	if v.handleWindowFitKey(keyval, mods) {
		return true
	}
	shift := (mods & gdk.ShiftMaskValue) != 0
	ctrl := (mods & gdk.ControlMaskValue) != 0
	if ctrl && (keyval == 'i' || keyval == 'I') {
		v.ToggleInspector()
		return true
	}
	switch keyval {
	case uint32(gdk.KEY_space):
		v.TogglePlayPause()
		if v.isPlaying {
			v.ShowOSD(state.Tr("status.playing", "Playing"))
		} else {
			v.ShowOSD(state.Tr("status.paused", "Paused"))
		}
		return true
	case uint32(gdk.KEY_Left):
		d := -10.0
		if shift {
			d = -30.0
		}
		v.SeekRelative(d)
		v.ShowOSD(fmt.Sprintf(state.Tr("cinema.osdSeekFormat", "Seek %+.0fs"), d))
		return true
	case uint32(gdk.KEY_Right):
		d := 10.0
		if shift {
			d = 30.0
		}
		v.SeekRelative(d)
		v.ShowOSD(fmt.Sprintf(state.Tr("cinema.osdSeekFormat", "Seek %+.0fs"), d))
		return true
	case '[', '{':
		if v.player != nil {
			next := math.Max(0.25, v.player.Snapshot().Speed-0.25)
			v.SetSpeed(next)
			v.ShowOSD(fmt.Sprintf(state.Tr("cinema.osdSpeedFormat", "Speed %.2gx"), next))
		}
		return true
	case ']', '}':
		if v.player != nil {
			next := math.Min(4.0, v.player.Snapshot().Speed+0.25)
			v.SetSpeed(next)
			v.ShowOSD(fmt.Sprintf(state.Tr("cinema.osdSpeedFormat", "Speed %.2gx"), next))
		}
		return true
	case 'm', 'M':
		v.ToggleMute()
		return true
	case 'a', 'A':
		v.setLoopA()
		return true
	case 'b', 'B':
		v.setLoopB()
		return true
	case '\\':
		v.clearABLoop()
		return true
	case 'f', 'F':
		v.toggleFullscreen()
		return true
	case '?':
		v.mw.ShowShortcutsDialog()
		return true
	case uint32(gdk.KEY_Escape):
		if v.splitView != nil && v.splitView.GetShowSidebar() {
			v.SetInspectorVisible(false)
			return true
		}
		if v.mw.Win.IsFullscreen() {
			v.mw.Win.Unfullscreen()
			return true
		}
	}
	return false
}

// resolveAudioDSPConfig gates EQ bands and late-night compression strictly on AudioEQEnabled.
func resolveAudioDSPConfig(snap models.Preferences) (bands [10]float64, boostPct float64, lateNight bool) {
	boostPct = snap.AudioBoostPct
	if boostPct <= 0 {
		boostPct = 100
	}
	if !snap.AudioEQEnabled {
		return [10]float64{}, boostPct, false
	}
	bands = snap.AudioEQBands
	if snap.AudioEQPreset != "custom" && snap.AudioEQPreset != "" {
		bands = mpv.EQPresetBands(snap.AudioEQPreset)
	}
	return bands, boostPct, snap.AudioEQPreset == "lateNight"
}

func (v *CinemaView) ApplyAudioDSP() {
	if v.player == nil {
		return
	}
	bands, boostPct, lateNight := resolveAudioDSPConfig(v.app.Prefs.Snapshot())
	af := mpv.BuildLavfiEQFilter(bands, boostPct, lateNight)
	v.player.SetAudioFilter(af)
}

func matchPresetSpeedIndex(val float64, vals []float64) (uint32, bool) {
	for i, s := range vals {
		if math.Abs(s-val) < 1e-3 {
			return uint32(i), true
		}
	}
	return 0, false
}

func nextQueueIndex(length, curIdx int, loopStatus string, shuffle bool, pick func(int) int) int {
	if length <= 0 {
		return -1
	}
	if shuffle && length > 1 {
		n := 0
		if pick != nil {
			n = pick(length - 1)
			if n < 0 {
				n = -n
			}
			n %= length - 1
		}
		if n >= curIdx {
			n++
		}
		return n
	}
	if curIdx+1 < length {
		return curIdx + 1
	}
	if loopStatus == "Playlist" {
		return 0
	}
	return -1
}

func (v *CinemaView) SetQueue(paths []string, idx int) {
	v.queue = append([]string(nil), paths...)
	v.queueIdx = idx
	v.updateQueueNavState()
}

func (v *CinemaView) updateQueueNavState() {
	canPrev := len(v.queue) > 0 && (v.queueIdx > 0 || v.loopStatus == "Playlist")
	canNext := len(v.queue) > 0 && (v.queueIdx+1 < len(v.queue) || v.loopStatus == "Playlist" || (v.shuffle && len(v.queue) > 1))
	if v.prevBtn != nil {
		v.prevBtn.SetSensitive(canPrev)
	}
	if v.nextBtn != nil {
		v.nextBtn.SetSensitive(canNext)
	}
	if v.app.MPRIS != nil {
		v.app.MPRIS.SetQueueCapabilities(canNext, canPrev)
	}
}

func (v *CinemaView) NextTrackInQueue() {
	if len(v.queue) == 0 {
		return
	}
	next := nextQueueIndex(len(v.queue), v.queueIdx, v.loopStatus, v.shuffle, rand.Intn)
	if next < 0 {
		return
	}
	v.queueIdx = next
	v.updateQueueNavState()
	v.OpenMedia(v.queue[v.queueIdx], "", "", 0)
}

func (v *CinemaView) PrevTrackInQueue() {
	if len(v.queue) == 0 {
		return
	}
	if v.queueIdx > 0 {
		v.queueIdx--
	} else if v.loopStatus == "Playlist" {
		v.queueIdx = len(v.queue) - 1
	} else {
		return
	}
	v.updateQueueNavState()
	v.OpenMedia(v.queue[v.queueIdx], "", "", 0)
}

func (v *CinemaView) SetVolumePercent(pct float64) {
	pct = math.Max(0, math.Min(200, pct))
	if v.player != nil {
		v.player.SetVolume(pct)
	}
	if v.volScale != nil {
		v.volScale.SetValue(pct)
	}
}

func (v *CinemaView) SeekAbsolute(sec float64) {
	if v.player != nil {
		v.player.SeekAbsolute(sec)
		if v.app.MPRIS != nil {
			v.app.MPRIS.EmitSeeked(sec)
		}
	}
}
