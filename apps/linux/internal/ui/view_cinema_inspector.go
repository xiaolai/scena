package ui

import (
	"fmt"
	"math"
	"os"
	"path/filepath"
	"slices"
	"time"

	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"codeberg.org/puregotk/puregotk/v4/pango"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

type eqBandSlot struct {
	scale     *gtk.Scale
	dbLbl     *gtk.Label
	onChanged func(gtk.Range)
}

type CinemaInspector struct {
	Root        *gtk.Box
	cinema      *CinemaView
	tabStack    *gtk.Stack
	tabBtns     [5]*gtk.ToggleButton
	suppress    bool
	eqPreset    *gtk.DropDown
	eqBands     [10]eqBandSlot
	boostScale  *gtk.Scale
	boostLbl    *gtk.Label
	delayLbl    *gtk.Label
	devDrop     *gtk.DropDown
	devNames    []string
	aspectDrop  *gtk.DropDown
	zoomScale   *gtk.Scale
	zoomLbl     *gtk.Label
	flipHBtn    *gtk.ToggleButton
	flipVBtn    *gtk.ToggleButton
	rotateDeg   int
	subPreview  *gtk.Label
	subPrevBox  *gtk.Box
	subFontDrop *gtk.DropDown
	subSizeScl  *gtk.Scale
	subWtDrop   *gtk.DropDown
	subColDrop  *gtk.DropDown
	subBgDrop   *gtk.DropDown
	subPosScl   *gtk.Scale
	subMargScl  *gtk.Scale
	sub2OffLbl  *gtk.Label
	chapList    *gtk.ListBox
	chapTimes   []float64
	queueList   *gtk.ListBox
	infoTitle   *gtk.Label
	infoURI     *gtk.Label
	infoMeta    *gtk.Label
	abLbl       *gtk.Label

	eqPresetNotify notifySlot
	devNotify      notifySlot
	aspectNotify   notifySlot
	subFontNotify  notifySlot
	subWtNotify    notifySlot
	subColNotify   notifySlot
	subBgNotify    notifySlot
	onClose        func(gtk.Button)
	onTabAudio     func(gtk.ToggleButton)
	onTabVideo     func(gtk.ToggleButton)
	onTabSubs      func(gtk.ToggleButton)
	onTabQueue     func(gtk.ToggleButton)
	onTabInfo      func(gtk.ToggleButton)
	onBoost        func(gtk.Range)
	onDelayMinus   func(gtk.Button)
	onDelayPlus    func(gtk.Button)
	onEQReset      func(gtk.Button)
	onZoom         func(gtk.Range)
	onRotate       func(gtk.Button)
	onFlipH        func(gtk.ToggleButton)
	onFlipV        func(gtk.ToggleButton)
	onResetVid     func(gtk.Button)
	onScreenshot   func(gtk.Button)
	onSubSize      func(gtk.Range)
	onSubPos       func(gtk.Range)
	onSubMarg      func(gtk.Range)
	onSub2Minus    func(gtk.Button)
	onSub2Plus     func(gtk.Button)
	onLoadSub1     func(gtk.Button)
	onLoadSub2     func(gtk.Button)
	onSetA         func(gtk.Button)
	onSetB         func(gtk.Button)
	onClearAB      func(gtk.Button)
	onChapAct      func(gtk.ListBox, uintptr)
	onQueueAct     func(gtk.ListBox, uintptr)
	onActQueuePlay func(gio.SimpleAction, uintptr)
}

func NewCinemaInspector(c *CinemaView) *CinemaInspector {
	ins := &CinemaInspector{cinema: c}
	root := gtk.NewBox(gtk.OrientationVerticalValue, SpaceSM)
	root.AddCssClass("scena-inspector-panel")
	root.SetSizeRequest(330, -1)
	ins.Root = root

	hdr := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	title := gtk.NewLabel(state.Tr("nav.inspector", "Inspector"))
	title.AddCssClass("heading")
	title.SetHexpand(true)
	title.SetXalign(0)
	closeBtn := gtk.NewButtonFromIconName("window-close-symbolic")
	closeBtn.AddCssClass("flat")
	closeBtn.SetTooltipText(state.Tr("inspector.close", "Close Inspector") + " (Ctrl+I)")
	setA11yLabel(closeBtn, state.Tr("inspector.close", "Close Inspector"))
	ins.onClose = func(_ gtk.Button) { c.SetInspectorVisible(false) }
	closeBtn.ConnectClicked(&ins.onClose)
	hdr.Append(&title.Widget)
	hdr.Append(&closeBtn.Widget)
	root.Append(&hdr.Widget)

	// Segmented tabs.
	tabRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpinaSpacePx("strokeCurve", 2))
	tabLabels := []string{
		state.Tr("inspector.tabAudio", "Audio"),
		state.Tr("inspector.tabVideo", "Video"),
		state.Tr("inspector.tabSubs", "Subs"),
		state.Tr("inspector.tabQueue", "Queue"),
		state.Tr("inspector.tabInfo", "Info"),
	}
	for i := 0; i < 5; i++ {
		tb := gtk.NewToggleButton()
		tb.SetLabel(tabLabels[i])
		tb.AddCssClass("flat")
		tb.SetHexpand(true)
		if i == 0 {
			tb.SetActive(true)
		}
		ins.tabBtns[i] = tb
		tabRow.Append(&tb.Widget)
	}
	ins.onTabAudio = func(b gtk.ToggleButton) { if b.GetActive() { ins.SelectTab("audio") } }
	ins.onTabVideo = func(b gtk.ToggleButton) { if b.GetActive() { ins.SelectTab("video") } }
	ins.onTabSubs = func(b gtk.ToggleButton) { if b.GetActive() { ins.SelectTab("subs") } }
	ins.onTabQueue = func(b gtk.ToggleButton) { if b.GetActive() { ins.SelectTab("queue") } }
	ins.onTabInfo = func(b gtk.ToggleButton) { if b.GetActive() { ins.SelectTab("info") } }
	ins.tabBtns[0].ConnectToggled(&ins.onTabAudio)
	ins.tabBtns[1].ConnectToggled(&ins.onTabVideo)
	ins.tabBtns[2].ConnectToggled(&ins.onTabSubs)
	ins.tabBtns[3].ConnectToggled(&ins.onTabQueue)
	ins.tabBtns[4].ConnectToggled(&ins.onTabInfo)
	root.Append(&tabRow.Widget)

	stack := gtk.NewStack()
	stack.SetVexpand(true)
	ins.tabStack = stack
	stack.AddNamed(&ins.buildAudioTab().Widget, "audio")
	stack.AddNamed(&ins.buildVideoTab().Widget, "video")
	stack.AddNamed(&ins.buildSubsTab().Widget, "subs")
	stack.AddNamed(&ins.buildQueueTab().Widget, "queue")
	stack.AddNamed(&ins.buildInfoTab().Widget, "info")
	stack.SetVisibleChildName("audio")

	scroll := gtk.NewScrolledWindow()
	scroll.SetVexpand(true)
	scroll.SetPolicy(gtk.PolicyNeverValue, gtk.PolicyAutomaticValue)
	scroll.SetChild(&stack.Widget)
	root.Append(&scroll.Widget)

	ins.Refresh()
	return ins
}

func (ins *CinemaInspector) SelectTab(name string) {
	if ins.suppress {
		return
	}
	ins.suppress = true
	names := []string{"audio", "video", "subs", "queue", "info"}
	for i, n := range names {
		if ins.tabBtns[i] != nil {
			ins.tabBtns[i].SetActive(n == name)
		}
	}
	ins.suppress = false
	if ins.tabStack != nil {
		ins.tabStack.SetVisibleChildName(name)
	}
	ins.Refresh()
}

func (ins *CinemaInspector) buildEQColumn(idx int, grid *gtk.Grid) {
	col := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("strokeCurve", 2))
	col.SetHexpand(true)
	col.SetHalign(gtk.AlignCenterValue)
	dbLbl := gtk.NewLabel("0")
	dbLbl.AddCssClass("scena-eq-label")
	dbLbl.AddCssClass("numeric")
	scl := gtk.NewScaleWithRange(gtk.OrientationVerticalValue, -12, 12, 0.5)
	scl.SetInverted(true)
	scl.SetDrawValue(false)
	scl.SetValue(0)
	scl.AddCssClass("scena-eq-slider")
	setA11yLabel(scl, trFmt("a11y.eqBandFormat", "EQ %@ Hz", mpv.EQBandLabels[idx]))
	hzLbl := gtk.NewLabel(mpv.EQBandLabels[idx])
	hzLbl.AddCssClass("scena-eq-label")
	hzLbl.AddCssClass("numeric")

	bandIdx := idx
	ins.eqBands[bandIdx].scale = scl
	ins.eqBands[bandIdx].dbLbl = dbLbl
	ins.eqBands[bandIdx].onChanged = func(r gtk.Range) {
		val := r.GetValue()
		ins.eqBands[bandIdx].dbLbl.SetText(fmt.Sprintf("%+.0f", val))
		if ins.suppress {
			return
		}
		_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) {
			p.AudioEQEnabled = true
			p.AudioEQPreset = "custom"
			p.AudioEQBands[bandIdx] = val
		})
		ins.cinema.ApplyAudioDSP()
	}
	scl.ConnectValueChanged(&ins.eqBands[bandIdx].onChanged)
	col.Append(&dbLbl.Widget)
	col.Append(&scl.Widget)
	col.Append(&hzLbl.Widget)
	grid.Attach(&col.Widget, int32(idx), 0, 1, 1)
}

func (ins *CinemaInspector) buildAudioTab() *gtk.Box {
	box := gtk.NewBox(gtk.OrientationVerticalValue, SpaceSM)

	eqCard := gtk.NewBox(gtk.OrientationVerticalValue, SpaceXS)
	eqCard.AddCssClass("scena-inspector-card")
	eqHdr := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	eqTitle := gtk.NewLabel(state.Tr("audio.eqTenBand", "10-Band Equalizer"))
	eqTitle.AddCssClass("heading")
	eqTitle.SetHexpand(true)
	eqTitle.SetXalign(0)
	resetBtn := gtk.NewButtonWithLabel(state.Tr("audio.eqPreset.flat", "Flat"))
	resetBtn.AddCssClass("flat")
	ins.onEQReset = func(_ gtk.Button) {
		_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) {
			p.AudioEQPreset = "flat"
			p.AudioEQBands = [10]float64{}
			p.AudioEQEnabled = false
		})
		ins.Refresh()
		ins.cinema.ApplyAudioDSP()
	}
	resetBtn.ConnectClicked(&ins.onEQReset)
	eqHdr.Append(&eqTitle.Widget)
	eqHdr.Append(&resetBtn.Widget)
	eqCard.Append(&eqHdr.Widget)

	presets := []string{"flat", "dialogue", "cinema", "music", "bassBoost", "trebleLift", "lateNight", "custom"}
	pDrop := gtk.NewDropDown(gtk.NewStringList([]string{state.Tr("audio.eqPreset.flat", "Flat"), state.Tr("audio.eqPreset.dialogue", "Dialogue"), state.Tr("audio.eqPreset.cinema", "Cinema"), state.Tr("audio.eqPreset.music", "Music"), state.Tr("audio.eqPreset.bassBoost", "Bass Boost"), state.Tr("audio.eqPreset.trebleLift", "Treble Lift"), state.Tr("audio.eqPreset.lateNight", "Late Night"), state.Tr("audio.eqPreset.custom", "Custom")}), nil)
	ins.eqPreset = pDrop
	ins.eqPresetNotify.watchUint(&pDrop.Object, pDrop.GetSelected, func(sel uint32) {
		if ins.suppress || int(sel) >= len(presets) {
			return
		}
		preset := presets[sel]
		if preset == "custom" {
			return
		}
		bands := mpv.EQPresetBands(preset)
		_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) {
			p.AudioEQEnabled = preset != "flat"
			p.AudioEQPreset = preset
			p.AudioEQBands = bands
		})
		ins.Refresh()
		ins.cinema.ApplyAudioDSP()
	})
	eqCard.Append(&pDrop.Widget)

	grid := gtk.NewGrid()
	grid.SetColumnHomogeneous(true)
	grid.SetColumnSpacing(2)
	ins.buildEQColumn(0, grid)
	ins.buildEQColumn(1, grid)
	ins.buildEQColumn(2, grid)
	ins.buildEQColumn(3, grid)
	ins.buildEQColumn(4, grid)
	ins.buildEQColumn(5, grid)
	ins.buildEQColumn(6, grid)
	ins.buildEQColumn(7, grid)
	ins.buildEQColumn(8, grid)
	ins.buildEQColumn(9, grid)
	eqCard.Append(&grid.Widget)
	box.Append(&eqCard.Widget)

	// Audio Boost (0-200%) + Delay (±50ms) + Output Device.
	boostCard := gtk.NewBox(gtk.OrientationVerticalValue, SpaceXS)
	boostCard.AddCssClass("scena-inspector-card")
	bRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	bTitle := gtk.NewLabel(state.Tr("audio.boostLabel", "Audio Boost"))
	bTitle.SetHexpand(true)
	bTitle.SetXalign(0)
	bLbl := gtk.NewLabel("100%")
	bLbl.AddCssClass("numeric")
	bLbl.AddCssClass("caption")
	ins.boostLbl = bLbl
	bRow.Append(&bTitle.Widget)
	bRow.Append(&bLbl.Widget)
	bScl := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 100, 200, 5)
	bScl.SetDrawValue(false)
	bScl.SetValue(100)
	ins.boostScale = bScl
	ins.onBoost = func(r gtk.Range) {
		val := r.GetValue()
		ins.boostLbl.SetText(fmt.Sprintf("%.0f%%", val))
		if ins.suppress {
			return
		}
		_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) { p.AudioBoostPct = val })
		ins.cinema.ApplyAudioDSP()
	}
	bScl.ConnectValueChanged(&ins.onBoost)
	boostCard.Append(&bRow.Widget)
	boostCard.Append(&bScl.Widget)

	dRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	dTitle := gtk.NewLabel(state.Tr("audio.delay", "Audio Delay"))
	dTitle.SetHexpand(true)
	dTitle.SetXalign(0)
	dMinus := gtk.NewButtonWithLabel("−50ms")
	dMinus.AddCssClass("flat")
	dLbl := gtk.NewLabel("0ms")
	dLbl.AddCssClass("numeric")
	dLbl.AddCssClass("caption")
	ins.delayLbl = dLbl
	dPlus := gtk.NewButtonWithLabel("+50ms")
	dPlus.AddCssClass("flat")
	ins.onDelayMinus = func(_ gtk.Button) { ins.adjustAudioDelay(-50) }
	ins.onDelayPlus = func(_ gtk.Button) { ins.adjustAudioDelay(50) }
	dMinus.ConnectClicked(&ins.onDelayMinus)
	dPlus.ConnectClicked(&ins.onDelayPlus)
	dRow.Append(&dTitle.Widget)
	dRow.Append(&dMinus.Widget)
	dRow.Append(&dLbl.Widget)
	dRow.Append(&dPlus.Widget)
	boostCard.Append(&dRow.Widget)

	devLbl := gtk.NewLabel(state.Tr("audio.outputDevice", "Output Device"))
	devLbl.SetXalign(0)
	devLbl.AddCssClass("caption")
	devDrop := gtk.NewDropDown(gtk.NewStringList([]string{state.Tr("audio.outputSystemDefault", "Auto (System Default)")}), nil)
	ins.devDrop = devDrop
	ins.devNames = []string{"auto"}
	ins.devNotify.watchUint(&devDrop.Object, devDrop.GetSelected, func(sel uint32) {
		if ins.suppress || int(sel) >= len(ins.devNames) {
			return
		}
		name := ins.devNames[sel]
		_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) { p.AudioDevice = name })
		if ins.cinema.player != nil {
			ins.cinema.player.SetAudioDevice(name)
		}
	})
	boostCard.Append(&devLbl.Widget)
	boostCard.Append(&devDrop.Widget)
	box.Append(&boostCard.Widget)
	return box
}

func formatAudioDelayLabel(ms int) string {
	if ms == 0 {
		return "0ms"
	}
	return fmt.Sprintf("%+dms", ms)
}

func (ins *CinemaInspector) adjustAudioDelay(deltaMS int) {
	next := 0
	_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) {
		p.AudioDelayMS += deltaMS
		if p.AudioDelayMS < -5000 {
			p.AudioDelayMS = -5000
		}
		if p.AudioDelayMS > 5000 {
			p.AudioDelayMS = 5000
		}
		next = p.AudioDelayMS
	})
	if ins.cinema.player != nil {
		ins.cinema.player.SetAudioDelay(float64(next) / 1000.0)
	}
	lbl := formatAudioDelayLabel(next)
	ins.delayLbl.SetText(lbl)
	ins.cinema.ShowOSD(state.Tr("audio.delay", "Audio Delay") + " " + lbl)
}

func (ins *CinemaInspector) buildVideoTab() *gtk.Box {
	box := gtk.NewBox(gtk.OrientationVerticalValue, SpaceSM)
	card := gtk.NewBox(gtk.OrientationVerticalValue, SpaceXS)
	card.AddCssClass("scena-inspector-card")

	aspects := []string{"auto", "16:9", "4:3", "2.39:1", "1:1"}
	aspectLabels := []string{state.Tr("aspect.auto", "Auto"), "16:9", "4:3", state.Tr("transform.aspectCinema", "2.39:1 Cinema"), "1:1"}
	aLbl := gtk.NewLabel(state.Tr("inspector.aspectRatio", "Aspect Ratio"))
	aLbl.SetXalign(0)
	aLbl.AddCssClass("caption")
	aDrop := gtk.NewDropDown(gtk.NewStringList(aspectLabels), nil)
	ins.aspectDrop = aDrop
	ins.aspectNotify.watchUint(&aDrop.Object, aDrop.GetSelected, func(sel uint32) {
		if ins.suppress || int(sel) >= len(aspects) || ins.cinema.player == nil {
			return
		}
		ins.cinema.player.SetAspectRatio(aspects[sel])
		ins.cinema.ShowOSD(state.Tr("transform.aspect", "Aspect") + " " + aspectLabels[sel])
	})
	card.Append(&aLbl.Widget)
	card.Append(&aDrop.Widget)

	zRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	zTitle := gtk.NewLabel(state.Tr("inspector.channelZoom", "Zoom"))
	zTitle.SetHexpand(true)
	zTitle.SetXalign(0)
	zLbl := gtk.NewLabel("100%")
	zLbl.AddCssClass("numeric")
	zLbl.AddCssClass("caption")
	ins.zoomLbl = zLbl
	zRow.Append(&zTitle.Widget)
	zRow.Append(&zLbl.Widget)
	zScl := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 50, 200, 5)
	zScl.SetDrawValue(false)
	zScl.SetValue(100)
	ins.zoomScale = zScl
	ins.onZoom = func(r gtk.Range) {
		pct := r.GetValue()
		ins.zoomLbl.SetText(fmt.Sprintf("%.0f%%", pct))
		if !ins.suppress && ins.cinema.player != nil && pct > 0 {
			// mpv video-zoom is log2 scale (0 = 100%, 1 = 200%, -1 = 50%).
			ins.cinema.player.SetVideoZoom(math.Log2(pct / 100.0))
		}
	}
	zScl.ConnectValueChanged(&ins.onZoom)
	card.Append(&zRow.Widget)
	card.Append(&zScl.Widget)

	xfRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	rotBtn := gtk.NewButtonWithLabel(state.Tr("transform.rotate", "Rotate 90°"))
	rotBtn.SetHexpand(true)
	ins.onRotate = func(_ gtk.Button) {
		ins.rotateDeg = (ins.rotateDeg + 90) % 360
		if ins.cinema.player != nil {
			ins.cinema.player.SetVideoRotate(ins.rotateDeg)
		}
		ins.cinema.ShowOSD(fmt.Sprintf(state.Tr("transform.rotateFormat", "Rotate %d°"), ins.rotateDeg))
	}
	rotBtn.ConnectClicked(&ins.onRotate)

	fh := gtk.NewToggleButton()
	fh.SetLabel(state.Tr("transform.flipHShort", "Flip H"))
	ins.flipHBtn = fh
	ins.onFlipH = func(_ gtk.ToggleButton) { ins.applyVideoFlip() }
	fh.ConnectToggled(&ins.onFlipH)

	fv := gtk.NewToggleButton()
	fv.SetLabel(state.Tr("transform.flipVShort", "Flip V"))
	ins.flipVBtn = fv
	ins.onFlipV = func(_ gtk.ToggleButton) { ins.applyVideoFlip() }
	fv.ConnectToggled(&ins.onFlipV)
	xfRow.Append(&rotBtn.Widget)
	xfRow.Append(&fh.Widget)
	xfRow.Append(&fv.Widget)
	card.Append(&xfRow.Widget)

	actRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	resetBtn := gtk.NewButtonWithLabel(state.Tr("transform.reset", "Reset Transform"))
	resetBtn.SetHexpand(true)
	ins.onResetVid = func(_ gtk.Button) {
		ins.rotateDeg = 0
		ins.suppress = true
		ins.aspectDrop.SetSelected(0)
		ins.zoomScale.SetValue(100)
		ins.zoomLbl.SetText("100%")
		ins.flipHBtn.SetActive(false)
		ins.flipVBtn.SetActive(false)
		ins.suppress = false
		if ins.cinema.player != nil {
			ins.cinema.player.SetAspectRatio("auto")
			ins.cinema.player.SetVideoZoom(0)
			ins.cinema.player.SetVideoRotate(0)
			ins.cinema.player.SetVideoFilter("")
		}
		ins.cinema.ShowOSD(state.Tr("transform.resetDone", "Transform Reset"))
	}
	resetBtn.ConnectClicked(&ins.onResetVid)

	shotBtn := gtk.NewButtonWithLabel(state.Tr("cinema.captureScreenshot", "Screenshot"))
	shotBtn.AddCssClass("suggested-action")
	ins.onScreenshot = func(_ gtk.Button) { ins.captureScreenshot() }
	shotBtn.ConnectClicked(&ins.onScreenshot)
	actRow.Append(&resetBtn.Widget)
	actRow.Append(&shotBtn.Widget)
	card.Append(&actRow.Widget)
	box.Append(&card.Widget)
	return box
}

func (ins *CinemaInspector) applyVideoFlip() {
	if ins.cinema.player == nil {
		return
	}
	ins.cinema.player.SetVideoFilter(mpv.BuildVideoFlipFilter(ins.flipHBtn.GetActive(), ins.flipVBtn.GetActive()))
}

func (ins *CinemaInspector) captureScreenshot() {
	if ins.cinema.player == nil {
		return
	}
	dir := filepath.Join(ins.cinema.app.Prefs.DataDir(), "screenshots")
	_ = os.MkdirAll(dir, 0o700)
	dest := filepath.Join(dir, fmt.Sprintf("scena-%s.png", time.Now().Format("20060102-150405")))
	includeSubs := ins.cinema.app.Prefs.Snapshot().ScreenshotIncludeSubtitles
	if err := ins.cinema.player.ScreenshotToFileWithSubtitles(dest, includeSubs); err != nil {
		ins.cinema.mw.ShowToast(state.Tr("screenshot.failedPrefix", "Screenshot failed: ") + err.Error())
		return
	}
	ins.cinema.ShowOSD(state.Tr("screenshot.saved", "Screenshot Saved"))
	ins.cinema.mw.ShowToast(state.Tr("screenshot.savedPrefix", "Saved ") + filepath.Base(dest))
}

func (ins *CinemaInspector) buildSubsTab() *gtk.Box {
	box := gtk.NewBox(gtk.OrientationVerticalValue, SpaceSM)

	// Live Subtitle Studio preview stage.
	prevStage := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("none", 0))
	prevStage.AddCssClass("scena-sub-preview-stage")
	prevStage.SetValign(gtk.AlignCenterValue)
	prevLbl := gtk.NewLabel(state.Tr("subtitle.linuxPreviewSample", "The quick brown fox jumps · 字幕实时预览"))
	prevLbl.AddCssClass("scena-subtitle-overlay")
	prevLbl.SetHalign(gtk.AlignCenterValue)
	prevLbl.SetValign(gtk.AlignEndValue)
	prevLbl.SetWrap(true)
	prevLbl.SetJustify(gtk.JustifyCenterValue)
	ins.subPrevBox = prevStage
	ins.subPreview = prevLbl
	prevStage.Append(&prevLbl.Widget)
	box.Append(&prevStage.Widget)

	card := gtk.NewBox(gtk.OrientationVerticalValue, SpaceXS)
	card.AddCssClass("scena-inspector-card")

	fileRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	l1 := gtk.NewButtonWithLabel(state.Tr("cinema.loadPrimarySubtitle", "Load Sub 1…"))
	l1.SetHexpand(true)
	l2 := gtk.NewButtonWithLabel(state.Tr("cinema.loadSecondarySubtitle", "Load Sub 2…"))
	l2.SetHexpand(true)
	ins.onLoadSub1 = func(_ gtk.Button) { ins.cinema.PromptSubtitleFile(false) }
	ins.onLoadSub2 = func(_ gtk.Button) { ins.cinema.PromptSubtitleFile(true) }
	l1.ConnectClicked(&ins.onLoadSub1)
	l2.ConnectClicked(&ins.onLoadSub2)
	fileRow.Append(&l1.Widget)
	fileRow.Append(&l2.Widget)
	card.Append(&fileRow.Widget)

	fonts := []string{"Sans", "Serif", "Monospace", "Noto Sans CJK SC"}
	fDrop := gtk.NewDropDown(gtk.NewStringList(fonts), nil)
	ins.subFontDrop = fDrop
	ins.subFontNotify.watchUint(&fDrop.Object, fDrop.GetSelected, func(sel uint32) {
		if ins.suppress || int(sel) >= len(fonts) {
			return
		}
		f := fonts[sel]
		_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) { p.SubtitleFontFamily = f })
		ins.applySubtitlePreview()
	})
	card.Append(&fDrop.Widget)

	sRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	sLbl := gtk.NewLabel(state.Tr("subtitle.size", "Size"))
	sScl := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 70, 180, 5)
	sScl.SetDrawValue(false)
	sScl.SetHexpand(true)
	sScl.SetValue(100)
	ins.subSizeScl = sScl
	ins.onSubSize = func(r gtk.Range) {
		if ins.suppress {
			return
		}
		sc := r.GetValue() / 100.0
		_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) { p.SubtitleFontScale = sc })
		ins.applySubtitlePreview()
	}
	sScl.ConnectValueChanged(&ins.onSubSize)
	sRow.Append(&sLbl.Widget)
	sRow.Append(&sScl.Widget)
	card.Append(&sRow.Widget)

	weights := []int{400, 500, 700}
	wDrop := gtk.NewDropDown(gtk.NewStringList([]string{state.Tr("subtitle.weightRegular", "Regular"), state.Tr("subtitle.weightMedium", "Medium"), state.Tr("subtitle.weightBold", "Bold")}), nil)
	ins.subWtDrop = wDrop
	ins.subWtNotify.watchUint(&wDrop.Object, wDrop.GetSelected, func(sel uint32) {
		if ins.suppress || int(sel) >= len(weights) {
			return
		}
		w := weights[sel]
		_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) { p.SubtitleWeight = w })
		ins.applySubtitlePreview()
	})

	colors := []string{"white", "yellow", "cyan", "amber"}
	cDrop := gtk.NewDropDown(gtk.NewStringList([]string{state.Tr("subtitle.colorWhite", "White"), state.Tr("subtitle.colorYellow", "Yellow"), state.Tr("subtitle.colorCyan", "Cyan"), state.Tr("subtitle.colorAmber", "Amber")}), nil)
	ins.subColDrop = cDrop
	ins.subColNotify.watchUint(&cDrop.Object, cDrop.GetSelected, func(sel uint32) {
		if ins.suppress || int(sel) >= len(colors) {
			return
		}
		col := colors[sel]
		_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) { p.SubtitleColor = col })
		ins.applySubtitlePreview()
	})

	bgs := []string{"pill", "soft", "outline", "none"}
	bgDrop := gtk.NewDropDown(gtk.NewStringList([]string{state.Tr("subtitle.bgDarkPill", "Dark Pill"), state.Tr("subtitle.bgSoftBox", "Soft Box"), state.Tr("subtitle.bgOutline", "Outline"), state.Tr("subtitle.bgNone", "None")}), nil)
	ins.subBgDrop = bgDrop
	ins.subBgNotify.watchUint(&bgDrop.Object, bgDrop.GetSelected, func(sel uint32) {
		if ins.suppress || int(sel) >= len(bgs) {
			return
		}
		bg := bgs[sel]
		_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) { p.SubtitleBackdrop = bg })
		ins.applySubtitlePreview()
	})

	stRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	stRow.Append(&wDrop.Widget)
	stRow.Append(&cDrop.Widget)
	stRow.Append(&bgDrop.Widget)
	card.Append(&stRow.Widget)

	pRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	pLbl := gtk.NewLabel(state.Tr("subtitle.verticalPosition", "Vertical"))
	pScl := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 0, 40, 2)
	pScl.SetDrawValue(false)
	pScl.SetHexpand(true)
	ins.subPosScl = pScl
	ins.onSubPos = func(r gtk.Range) {
		if ins.suppress {
			return
		}
		val := r.GetValue()
		_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) { p.SubtitlePosPercent = val })
		ins.applySubtitlePreview()
	}
	pScl.ConnectValueChanged(&ins.onSubPos)
	pRow.Append(&pLbl.Widget)
	pRow.Append(&pScl.Widget)
	card.Append(&pRow.Widget)

	mRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	mLbl := gtk.NewLabel(state.Tr("subtitle.verticalMargin", "Margin"))
	mScl := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 4, 96, 2)
	mScl.SetDrawValue(false)
	mScl.SetHexpand(true)
	mScl.SetValue(18)
	ins.subMargScl = mScl
	ins.onSubMarg = func(r gtk.Range) {
		if ins.suppress {
			return
		}
		val := int(r.GetValue())
		_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) { p.SubtitleMarginPx = val })
		ins.applySubtitlePreview()
	}
	mScl.ConnectValueChanged(&ins.onSubMarg)
	mRow.Append(&mLbl.Widget)
	mRow.Append(&mScl.Widget)
	card.Append(&mRow.Widget)

	offRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	offTitle := gtk.NewLabel(state.Tr("subtitle.secondaryOffset", "Sub 2 Offset"))
	offTitle.SetHexpand(true)
	offTitle.SetXalign(0)
	oMinus := gtk.NewButtonWithLabel("−0.5s")
	oMinus.AddCssClass("flat")
	oLbl := gtk.NewLabel("0.0s")
	oLbl.AddCssClass("numeric")
	ins.sub2OffLbl = oLbl
	oPlus := gtk.NewButtonWithLabel("+0.5s")
	oPlus.AddCssClass("flat")
	ins.onSub2Minus = func(_ gtk.Button) { ins.adjustSub2Offset(-0.5) }
	ins.onSub2Plus = func(_ gtk.Button) { ins.adjustSub2Offset(0.5) }
	oMinus.ConnectClicked(&ins.onSub2Minus)
	oPlus.ConnectClicked(&ins.onSub2Plus)
	offRow.Append(&offTitle.Widget)
	offRow.Append(&oMinus.Widget)
	offRow.Append(&oLbl.Widget)
	offRow.Append(&oPlus.Widget)
	card.Append(&offRow.Widget)

	box.Append(&card.Widget)
	return box
}

func (ins *CinemaInspector) adjustSub2Offset(delta float64) {
	var cur float64
	_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) {
		p.SecondarySubtitleOffsetSec += delta
		cur = p.SecondarySubtitleOffsetSec
	})
	ins.sub2OffLbl.SetText(fmt.Sprintf("%+.1fs", cur))
	ins.cinema.ShowOSD(fmt.Sprintf(state.Tr("subtitle.secondaryOffsetFormat", "Sub 2 Offset %+.1fs"), cur))
}

func (ins *CinemaInspector) applySubtitlePreview() {
	ins.cinema.ApplySubtitleStyle()
	if ins.subPreview != nil {
		applySubtitleClasses(ins.subPreview, ins.cinema.app.Prefs.Snapshot())
	}
}

func (ins *CinemaInspector) buildQueueTab() *gtk.Box {
	box := gtk.NewBox(gtk.OrientationVerticalValue, SpaceSM)
	cHdr := gtk.NewLabel(state.Tr("chapters.sectionTitle", "Chapters"))
	cHdr.AddCssClass("heading")
	cHdr.SetXalign(0)
	cList := gtk.NewListBox()
	cList.AddCssClass("boxed-list")
	cList.SetSelectionMode(gtk.SelectionNoneValue)
	cList.SetActivateOnSingleClick(true)
	ins.chapList = cList
	ins.onChapAct = func(_ gtk.ListBox, rowPtr uintptr) {
		if rowPtr == 0 {
			return
		}
		row := gtk.ListBoxRowNewFromInternalPtr(rowPtr)
		if row == nil {
			return
		}
		idx := int(row.GetIndex())
		if idx >= 0 && idx < len(ins.chapTimes) {
			ins.cinema.SeekAbsolute(ins.chapTimes[idx])
			ins.cinema.ShowOSD(state.Tr("chapters.osdPrefix", "Chapter ") + formatClock(ins.chapTimes[idx]))
		}
	}
	cList.ConnectRowActivated(&ins.onChapAct)
	box.Append(&cHdr.Widget)
	box.Append(&cList.Widget)

	qHdr := gtk.NewLabel(state.Tr("queue.sectionTitle", "Up Next"))
	qHdr.AddCssClass("heading")
	qHdr.SetXalign(0)
	qList := gtk.NewListBox()
	qList.AddCssClass("boxed-list")
	qList.SetSelectionMode(gtk.SelectionNoneValue)
	qList.SetActivateOnSingleClick(true)
	ins.queueList = qList
	ins.onQueueAct = func(_ gtk.ListBox, rowPtr uintptr) {
		if rowPtr == 0 {
			return
		}
		row := gtk.ListBoxRowNewFromInternalPtr(rowPtr)
		if row == nil {
			return
		}
		idx := int(row.GetIndex())
		if idx >= 0 && idx < len(ins.cinema.queue) {
			ins.cinema.queueIdx = idx
			ins.cinema.updateQueueNavState()
			ins.cinema.OpenMedia(ins.cinema.queue[idx], "", "", 0)
		}
	}
	qList.ConnectRowActivated(&ins.onQueueAct)
	box.Append(&qHdr.Widget)
	box.Append(&qList.Widget)
	return box
}

func (ins *CinemaInspector) buildInfoTab() *gtk.Box {
	box := gtk.NewBox(gtk.OrientationVerticalValue, SpaceSM)
	card := gtk.NewBox(gtk.OrientationVerticalValue, SpaceXS)
	card.AddCssClass("scena-inspector-card")
	t := gtk.NewLabel(state.Tr("inspector.noMediaOpen", "No active media"))
	t.AddCssClass("heading")
	t.SetXalign(0)
	t.SetWrap(true)
	u := gtk.NewLabel("")
	u.AddCssClass("caption")
	u.AddCssClass("dim-label")
	u.SetXalign(0)
	u.SetEllipsize(pango.EllipsizeMiddleValue)
	m := gtk.NewLabel("")
	m.AddCssClass("caption")
	m.AddCssClass("numeric")
	m.SetXalign(0)
	ins.infoTitle = t
	ins.infoURI = u
	ins.infoMeta = m
	card.Append(&t.Widget)
	card.Append(&u.Widget)
	card.Append(&m.Widget)
	box.Append(&card.Widget)

	abCard := gtk.NewBox(gtk.OrientationVerticalValue, SpaceXS)
	abCard.AddCssClass("scena-inspector-card")
	abHdr := gtk.NewLabel(state.Tr("abLoop.sectionTitle", "A–B Loop"))
	abHdr.AddCssClass("heading")
	abHdr.SetXalign(0)
	abLbl := gtk.NewLabel(state.Tr("inspector.abLoopInactive", "Inactive"))
	abLbl.AddCssClass("caption")
	abLbl.AddCssClass("numeric")
	abLbl.SetXalign(0)
	ins.abLbl = abLbl
	abBtns := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	btnA := gtk.NewButtonWithLabel(state.Tr("abLoop.setA", "Set A"))
	btnB := gtk.NewButtonWithLabel(state.Tr("abLoop.setB", "Set B"))
	btnC := gtk.NewButtonWithLabel(state.Tr("abLoop.clearShort", "Clear"))
	btnA.SetHexpand(true)
	btnB.SetHexpand(true)
	btnC.SetHexpand(true)
	ins.onSetA = func(_ gtk.Button) {
		ins.cinema.setLoopA()
		ins.Refresh()
	}
	ins.onSetB = func(_ gtk.Button) {
		ins.cinema.setLoopB()
		ins.Refresh()
	}
	ins.onClearAB = func(_ gtk.Button) {
		ins.cinema.clearABLoop()
		ins.Refresh()
	}
	btnA.ConnectClicked(&ins.onSetA)
	btnB.ConnectClicked(&ins.onSetB)
	btnC.ConnectClicked(&ins.onClearAB)
	abBtns.Append(&btnA.Widget)
	abBtns.Append(&btnB.Widget)
	abBtns.Append(&btnC.Widget)
	abCard.Append(&abHdr.Widget)
	abCard.Append(&abLbl.Widget)
	abCard.Append(&abBtns.Widget)
	box.Append(&abCard.Widget)
	return box
}

func (ins *CinemaInspector) Refresh() {
	ins.suppress = true
	defer func() { ins.suppress = false }()

	snap := ins.cinema.app.Prefs.Snapshot()
	presets := []string{"flat", "dialogue", "cinema", "music", "bassBoost", "trebleLift", "lateNight", "custom"}
	if idx := slices.Index(presets, snap.AudioEQPreset); idx >= 0 && ins.eqPreset != nil {
		ins.eqPreset.SetSelected(uint32(idx))
	}
	bands := snap.AudioEQBands
	if snap.AudioEQPreset != "custom" && snap.AudioEQPreset != "" {
		bands = mpv.EQPresetBands(snap.AudioEQPreset)
	}
	for i := 0; i < 10; i++ {
		if ins.eqBands[i].scale != nil {
			ins.eqBands[i].scale.SetValue(bands[i])
			ins.eqBands[i].dbLbl.SetText(fmt.Sprintf("%+.0f", bands[i]))
		}
	}
	boost := snap.AudioBoostPct
	if boost <= 0 {
		boost = 100
	}
	if ins.boostScale != nil {
		ins.boostScale.SetValue(boost)
		ins.boostLbl.SetText(fmt.Sprintf("%.0f%%", boost))
	}
	if ins.delayLbl != nil {
		ins.delayLbl.SetText(formatAudioDelayLabel(snap.AudioDelayMS))
	}
	if ins.cinema.player != nil && ins.devDrop != nil {
		devs := ins.cinema.player.AudioDevices()
		if len(devs) > 0 {
			labels := make([]string, 0, len(devs))
			names := make([]string, 0, len(devs))
			sel := uint32(0)
			for i, d := range devs {
				labels = append(labels, d.Description)
				names = append(names, d.Name)
				if d.Name == snap.AudioDevice {
					sel = uint32(i)
				}
			}
			ins.devNames = names
			ins.devDrop.SetModel(gtk.NewStringList(labels))
			ins.devDrop.SetSelected(sel)
		}
	}

	if ins.subSizeScl != nil {
		sc := snap.SubtitleFontScale
		if sc <= 0 {
			sc = 1.0
		}
		ins.subSizeScl.SetValue(sc * 100)
	}
	if ins.subPosScl != nil {
		ins.subPosScl.SetValue(snap.SubtitlePosPercent)
	}
	if ins.subMargScl != nil {
		m := snap.SubtitleMarginPx
		if m <= 0 {
			m = 18
		}
		ins.subMargScl.SetValue(float64(m))
	}
	if ins.sub2OffLbl != nil {
		ins.sub2OffLbl.SetText(fmt.Sprintf("%+.1fs", snap.SecondarySubtitleOffsetSec))
	}
	if ins.subPreview != nil {
		applySubtitleClasses(ins.subPreview, snap)
	}

	if ins.chapList != nil {
		clearListBoxChildren(ins.chapList)
		ins.chapTimes = nil
		if ins.cinema.player != nil {
			chaps := ins.cinema.player.Chapters()
			for _, ch := range chaps {
				ins.chapTimes = append(ins.chapTimes, ch.Time)
				row := gtk.NewListBoxRow()
				hb := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
				hb.SetMarginTop(SpinaSpacePx("rowPadV", 6))
				hb.SetMarginBottom(SpinaSpacePx("rowPadV", 6))
				hb.SetMarginStart(SpinaSpacePx("sm", 8))
				hb.SetMarginEnd(SpinaSpacePx("sm", 8))
				lbl := gtk.NewLabel(ch.Title)
				lbl.SetXalign(0)
				lbl.SetHexpand(true)
				lbl.SetEllipsize(pango.EllipsizeEndValue)
				tm := gtk.NewLabel(formatClock(ch.Time))
				tm.AddCssClass("caption")
				tm.AddCssClass("numeric")
				hb.Append(&lbl.Widget)
				hb.Append(&tm.Widget)
				row.SetChild(&hb.Widget)
				ins.chapList.Append(&row.Widget)
			}
		}
	}

	if ins.queueList != nil {
		clearListBoxChildren(ins.queueList)
		for i, q := range ins.cinema.queue {
			row := gtk.NewListBoxRow()
			lbl := gtk.NewLabel(filepath.Base(q))
			lbl.SetXalign(0)
			lbl.SetMarginTop(SpinaSpacePx("rowPadV", 6))
			lbl.SetMarginBottom(SpinaSpacePx("rowPadV", 6))
			lbl.SetMarginStart(SpinaSpacePx("sm", 8))
			lbl.SetMarginEnd(SpinaSpacePx("sm", 8))
			lbl.SetEllipsize(pango.EllipsizeEndValue)
			if i == ins.cinema.queueIdx {
				lbl.AddCssClass("heading")
			}
			row.SetChild(&lbl.Widget)
			ins.queueList.Append(&row.Widget)
		}
	}

	if ins.infoTitle != nil {
		t := ins.cinema.activeTitle
		if t == "" {
			t = state.Tr("cinema.stageReady", "Cinema Stage Ready")
		}
		ins.infoTitle.SetText(t)
		ins.infoURI.SetText(ins.cinema.activeURI)
		if ins.cinema.player != nil {
			w, h, codec := ins.cinema.player.VideoDimensions()
			pSnap := ins.cinema.player.Snapshot()
			ins.infoMeta.SetText(fmt.Sprintf("%dx%d · %s · %s", w, h, codec, formatClock(pSnap.Duration)))
		}
	}
	if ins.abLbl != nil {
		switch {
		case ins.cinema.abLoopA >= 0 && ins.cinema.abLoopB >= 0:
			ins.abLbl.SetText(fmt.Sprintf("%s → %s", formatClock(ins.cinema.abLoopA), formatClock(ins.cinema.abLoopB)))
		case ins.cinema.abLoopA >= 0:
			ins.abLbl.SetText(fmt.Sprintf(state.Tr("inspector.abLoopWaitBFormat", "A: %s (press B)"), formatClock(ins.cinema.abLoopA)))
		default:
			ins.abLbl.SetText(state.Tr("inspector.abLoopInactive", "Inactive"))
		}
	}
}
