package ui

import (
	"fmt"
	"os"
	"path/filepath"
	"time"

	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func (ins *CinemaInspector) captureScreenshot() {
	if ins.cinema.player == nil {
		return
	}
	dir := filepath.Join(ins.cinema.app.Prefs.DataDir(), "screenshots")
	_ = os.MkdirAll(dir, 0o700)
	dest := filepath.Join(dir, fmt.Sprintf("scena-%s.png", time.Now().Format("20060102-150405")))
	snap := ins.cinema.app.Prefs.Snapshot()
	includeSubs := snap.ScreenshotIncludeSubtitles
	if err := ins.cinema.player.ScreenshotToFileWithSubtitles(dest, includeSubs); err != nil {
		ins.cinema.mw.ShowToast(state.Tr("screenshot.failedPrefix", "Screenshot failed: ") + err.Error())
		return
	}
	if includeSubs {
		pSnap := ins.cinema.player.Snapshot()
		primary := ActiveSubtitleText(ins.cinema.cues, pSnap.Position-snap.SubtitleOffsetSec)
		secondary := ActiveSubtitleText(ins.cinema.cues2, pSnap.Position-snap.SecondarySubtitleOffsetSec)
		if primary != "" || secondary != "" {
			if err := CompositeSubtitlesOnPNG(dest, primary, secondary, snap); err != nil {
				ins.cinema.mw.ShowToast(state.Tr("screenshot.subtitleCompositeFailed", "Subtitle overlay failed: ") + err.Error())
			}
		}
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

	// Secondary embedded subtitle track selector (mpv secondary-sid).
	s2Lbl := gtk.NewLabel(state.Tr("subtitle.secondaryEmbedded", "Secondary Embedded Track"))
	s2Lbl.SetXalign(0)
	s2Lbl.AddCssClass("caption")
	s2Drop := gtk.NewDropDown(gtk.NewStringList([]string{state.Tr("subtitle.secondaryOff", "Sub 2: Off")}), nil)
	setA11yLabel(s2Drop, state.Tr("subtitle.secondaryEmbedded", "Secondary embedded subtitle track"))
	ins.sub2Drop = s2Drop
	ins.sub2Notify.watchUint(&s2Drop.Object, s2Drop.GetSelected, func(sel uint32) {
		if ins.suppress || ins.cinema.player == nil || int(sel) >= len(ins.cinema.subTrackIDs) {
			return
		}
		ins.cinema.player.SetSecondarySubtitleTrack(ins.cinema.subTrackIDs[sel])
	})
	card.Append(&s2Lbl.Widget)
	card.Append(&s2Drop.Widget)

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

	off1Row := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	off1Title := gtk.NewLabel(state.Tr("subtitle.offsetLabel", "Offset"))
	off1Title.SetHexpand(true)
	off1Title.SetXalign(0)
	o1Minus := gtk.NewButtonWithLabel(state.Tr("subtitle.delayMinus", "−0.5s"))
	o1Minus.AddCssClass("flat")
	o1Lbl := gtk.NewLabel("0.0s")
	o1Lbl.AddCssClass("numeric")
	ins.sub1OffLbl = o1Lbl
	o1Plus := gtk.NewButtonWithLabel(state.Tr("subtitle.delayPlus", "+0.5s"))
	o1Plus.AddCssClass("flat")
	o1Reset := gtk.NewButtonFromIconName("edit-undo-symbolic")
	o1Reset.AddCssClass("flat")
	o1Reset.SetTooltipText(state.Tr("subtitle.delayReset", "Reset Offset"))
	setA11yLabel(o1Reset, state.Tr("subtitle.delayReset", "Reset Offset"))
	ins.onSub1Minus = func(_ gtk.Button) { ins.adjustSub1Offset(-0.5) }
	ins.onSub1Plus = func(_ gtk.Button) { ins.adjustSub1Offset(0.5) }
	ins.onSub1Reset = func(_ gtk.Button) { ins.setSub1Offset(0) }
	o1Minus.ConnectClicked(&ins.onSub1Minus)
	o1Plus.ConnectClicked(&ins.onSub1Plus)
	o1Reset.ConnectClicked(&ins.onSub1Reset)
	off1Row.Append(&off1Title.Widget)
	off1Row.Append(&o1Minus.Widget)
	off1Row.Append(&o1Lbl.Widget)
	off1Row.Append(&o1Plus.Widget)
	off1Row.Append(&o1Reset.Widget)
	card.Append(&off1Row.Widget)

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

func (ins *CinemaInspector) adjustSub1Offset(delta float64) {
	var cur float64
	_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) {
		p.SubtitleOffsetSec += delta
		cur = p.SubtitleOffsetSec
	})
	ins.applySub1Offset(cur)
}

func (ins *CinemaInspector) setSub1Offset(val float64) {
	_ = ins.cinema.app.Prefs.Update(func(p *models.Preferences) {
		p.SubtitleOffsetSec = val
	})
	ins.applySub1Offset(val)
}

func (ins *CinemaInspector) applySub1Offset(cur float64) {
	if ins.sub1OffLbl != nil {
		ins.sub1OffLbl.SetText(fmt.Sprintf("%+.1fs", cur))
	}
	if ins.cinema.player != nil {
		ins.cinema.player.SetSubtitleDelay(cur)
	}
	ins.cinema.ShowOSD(fmt.Sprintf("%s %+.1fs", state.Tr("subtitle.offsetLabel", "Offset"), cur))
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
