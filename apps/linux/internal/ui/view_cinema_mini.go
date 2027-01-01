package ui

import (
	"strings"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"codeberg.org/puregotk/puregotk/v4/pango"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

type miniVideoPreview struct {
	videoBox     *gtk.Box
	picture      *gtk.Picture
	subtitleLbl  *gtk.Label
	showingVideo bool
	lastWidth    int32
	lastHeight   int32
	onHide       func(gtk.Widget)
}

func miniPlayerShowsVideo(mediaURI string) bool {
	return strings.TrimSpace(mediaURI) != "" && !isAudioOnlyURI(mediaURI)
}

func applySubtitleClasses(lbl *gtk.Label, snap models.Preferences) {
	if lbl == nil {
		return
	}
	for _, cls := range []string{
		"scena-sub-sm", "scena-sub-md", "scena-sub-lg", "scena-sub-xl",
		"scena-sub-color-white", "scena-sub-color-yellow", "scena-sub-color-cyan", "scena-sub-color-amber",
		"scena-sub-weight-normal", "scena-sub-weight-medium", "scena-sub-weight-bold",
		"scena-sub-box-none", "scena-sub-box-soft", "scena-sub-box-outline",
		"scena-sub-font-sans", "scena-sub-font-serif", "scena-sub-font-mono", "scena-sub-font-cjk",
	} {
		lbl.RemoveCssClass(cls)
	}
	switch snap.SubtitleFontFamily {
	case "Serif":
		lbl.AddCssClass("scena-sub-font-serif")
	case "Monospace":
		lbl.AddCssClass("scena-sub-font-mono")
	case "Noto Sans CJK SC":
		lbl.AddCssClass("scena-sub-font-cjk")
	default:
		lbl.AddCssClass("scena-sub-font-sans")
	}
	scale := snap.SubtitleFontScale
	switch {
	case scale > 0 && scale <= 0.9:
		lbl.AddCssClass("scena-sub-sm")
	case scale >= 1.35:
		lbl.AddCssClass("scena-sub-xl")
	case scale >= 1.15:
		lbl.AddCssClass("scena-sub-lg")
	default:
		lbl.AddCssClass("scena-sub-md")
	}
	switch snap.SubtitleColor {
	case "yellow":
		lbl.AddCssClass("scena-sub-color-yellow")
	case "cyan":
		lbl.AddCssClass("scena-sub-color-cyan")
	case "amber":
		lbl.AddCssClass("scena-sub-color-amber")
	default:
		lbl.AddCssClass("scena-sub-color-white")
	}
	switch snap.SubtitleWeight {
	case 400:
		lbl.AddCssClass("scena-sub-weight-normal")
	case 700:
		lbl.AddCssClass("scena-sub-weight-bold")
	default:
		lbl.AddCssClass("scena-sub-weight-medium")
	}
	switch snap.SubtitleBackdrop {
	case "none":
		lbl.AddCssClass("scena-sub-box-none")
	case "soft":
		lbl.AddCssClass("scena-sub-box-soft")
	case "outline":
		lbl.AddCssClass("scena-sub-box-outline")
	}
	margin := snap.SubtitleMarginPx
	if margin <= 0 {
		margin = 18
	}
	posExtra := int(snap.SubtitlePosPercent * 4.0)
	lbl.SetMarginBottom(int32(margin + posExtra))
}

func (v *CinemaView) ApplySubtitleStyle() {
	snap := v.app.Prefs.Snapshot()
	applySubtitleClasses(v.subLabel, snap)
	applySubtitleClasses(v.sub2Label, snap)
	if v.sub2Label != nil {
		if snap.SecondarySubtitleTopAnchored {
			v.sub2Label.SetValign(gtk.AlignStartValue)
			v.sub2Label.SetMarginBottom(0)
			v.sub2Label.SetMarginTop(marginStageTop)
		} else {
			margin := snap.SubtitleMarginPx
			if margin <= 0 {
				margin = 18
			}
			posExtra := int(snap.SubtitlePosPercent * 4.0)
			v.sub2Label.SetValign(gtk.AlignEndValue)
			v.sub2Label.SetMarginTop(0)
			v.sub2Label.SetMarginBottom(int32(margin + posExtra + 44))
		}
	}
	if v.player != nil {
		v.player.ApplyEmbeddedSubtitleStyle(
			snap.SubtitleFontFamily,
			snap.SubtitleFontScale,
			snap.SubtitleColor,
			snap.SubtitleBackdrop,
			snap.SubtitlePosPercent,
			snap.SubtitleMarginPx,
		)
		v.player.SetSubtitleDelay(snap.SubtitleOffsetSec)
	}
}

// ToggleMiniPlayer shows or hides the detached Mini-Player window (Ctrl+Shift+M).
func (v *CinemaView) ToggleMiniPlayer() {
	if v == nil {
		return
	}
	if v.miniWin != nil && v.miniWin.GetVisible() {
		if v.surface != nil {
			v.surface.SetPreviewActive(false)
		}
		v.miniWin.SetVisible(false)
		return
	}
	v.ShowMiniPlayer()
}

func (v *CinemaView) ShowMiniPlayer() {
	if v.miniWin == nil {
		win := adw.NewWindow()
		win.SetTitle(state.Tr("nav.miniPlayer", "Mini-Player"))
		showVideo := miniPlayerShowsVideo(v.activeURI)
		initW, initH := miniPlayerWindowSize(showVideo, v.miniVideoAspectRatio())
		win.SetDefaultSize(initW, initH)
		win.SetTransientFor(&v.mw.Win.Window)
		win.SetHideOnClose(true)
		tv := adw.NewToolbarView()
		hb := adw.NewHeaderBar()
		tv.AddTopBar(&hb.Widget)

		outer := gtk.NewBox(gtk.OrientationVerticalValue, 0)

		videoBox := gtk.NewBox(gtk.OrientationVerticalValue, 0)
		videoBox.AddCssClass("scena-cinema-root")
		videoBox.SetSizeRequest(-1, -1)
		videoBox.SetHexpand(true)
		videoBox.SetVexpand(true)
		videoBox.SetVisible(showVideo)

		miniPic := gtk.NewPicture()
		miniPic.SetCanShrink(true)
		miniPic.SetHexpand(true)
		miniPic.SetVexpand(true)
		miniPic.SetContentFit(gtk.ContentFitContainValue)
		videoBox.Append(&miniPic.Widget)

		box := gtk.NewBox(gtk.OrientationVerticalValue, SpaceXS)
		box.AddCssClass("scena-mini-player")
		box.SetMarginTop(SpaceSM)
		box.SetMarginBottom(SpaceSM)
		box.SetMarginStart(SpaceMD)
		box.SetMarginEnd(SpaceMD)

		tLbl := gtk.NewLabel(v.activeTitle)
		tLbl.SetEllipsize(pango.EllipsizeEndValue)
		tLbl.AddCssClass("heading")
		v.miniTitleLbl = tLbl

		subLbl := gtk.NewLabel(v.activeSubtitle)
		subLbl.SetEllipsize(pango.EllipsizeEndValue)
		subLbl.AddCssClass("caption")
		subLbl.AddCssClass("dim-label")
		subLbl.SetVisible(strings.TrimSpace(v.activeSubtitle) != "")

		pv := &miniVideoPreview{
			videoBox:     videoBox,
			picture:      miniPic,
			subtitleLbl:  subLbl,
			showingVideo: showVideo,
			lastWidth:    initW,
			lastHeight:   initH,
		}
		pv.onHide = func(_ gtk.Widget) {
			if v.surface != nil {
				v.surface.SetPreviewActive(false)
			}
			var empty *gdk.MemoryTexture
			pv.picture.SetPaintable(empty)
		}
		win.ConnectHide(&pv.onHide)
		v.miniPreview = pv

		if v.surface != nil {
			v.surface.OnPreviewFrame = func(tex *gdk.MemoryTexture) {
				if v.miniWin == nil || !v.miniWin.GetVisible() || v.miniPreview == nil {
					return
				}
				if !miniPlayerShowsVideo(v.activeURI) {
					return
				}
				v.miniPreview.picture.SetPaintable(tex)
			}
		}

		mSeek := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 0, 100, 0.5)
		mSeek.SetDrawValue(false)
		v.miniSeek = mSeek
		v.onMiniSeek = func(r gtk.Range) {
			if !v.ignoreMiniSync && v.player != nil {
				v.player.SeekAbsolute(r.GetValue())
			}
		}
		mSeek.ConnectValueChanged(&v.onMiniSeek)

		row := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
		pBtn := gtk.NewButtonFromIconName("media-skip-backward-symbolic")
		pBtn.AddCssClass("flat")
		pBtn.SetTooltipText(state.Tr("a11y.previousItem", "Previous item"))
		setA11yLabel(pBtn, state.Tr("a11y.previousItem", "Previous item"))
		v.onMiniPrev = func(_ gtk.Button) { v.PrevTrackInQueue() }
		pBtn.ConnectClicked(&v.onMiniPrev)

		plBtn := gtk.NewButtonFromIconName("media-playback-start-symbolic")
		plBtn.AddCssClass("suggested-action")
		plBtn.SetTooltipText(state.Tr("action.play", "Play / Pause"))
		setA11yLabel(plBtn, state.Tr("action.play", "Play / Pause"))
		v.miniPlayBtn = plBtn
		v.onMiniPlay = func(_ gtk.Button) { v.TogglePlayPause() }
		plBtn.ConnectClicked(&v.onMiniPlay)

		nBtn := gtk.NewButtonFromIconName("media-skip-forward-symbolic")
		nBtn.AddCssClass("flat")
		nBtn.SetTooltipText(state.Tr("a11y.nextItem", "Next item"))
		setA11yLabel(nBtn, state.Tr("a11y.nextItem", "Next item"))
		v.onMiniNext = func(_ gtk.Button) { v.NextTrackInQueue() }
		nBtn.ConnectClicked(&v.onMiniNext)

		mVol := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 0, 200, 2)
		mVol.SetDrawValue(false)
		mVol.SetSizeRequest(SpinaSpacePx("trayVolumeWidth", 84), -1)
		mVol.SetValue(v.app.Prefs.Snapshot().Volume * 100.0)
		v.miniVol = mVol
		v.onMiniVol = func(r gtk.Range) {
			if !v.ignoreMiniSync {
				v.SetVolumePercent(r.GetValue())
			}
		}
		mVol.ConnectValueChanged(&v.onMiniVol)

		expBtn := gtk.NewButtonFromIconName("view-fullscreen-symbolic")
		expBtn.AddCssClass("flat")
		expBtn.SetTooltipText(state.Tr("action.expandToCinema", "Open in Main Window"))
		setA11yLabel(expBtn, state.Tr("action.expandToCinema", "Open in Main Window"))
		v.onMiniExpand = func(_ gtk.Button) {
			if v.surface != nil {
				v.surface.SetPreviewActive(false)
			}
			win.SetVisible(false)
			v.mw.Win.Present()
			v.mw.Navigate(models.Route{Kind: "cinema"})
		}
		expBtn.ConnectClicked(&v.onMiniExpand)

		sp := gtk.NewBox(gtk.OrientationHorizontalValue, 0)
		sp.SetHexpand(true)
		row.Append(&pBtn.Widget)
		row.Append(&plBtn.Widget)
		row.Append(&nBtn.Widget)
		row.Append(&sp.Widget)
		row.Append(&mVol.Widget)
		row.Append(&expBtn.Widget)

		hint := gtk.NewLabel(state.Tr("cinema.miniWaylandPinTip", "Tip: use your compositor's Keep Above shortcut to pin on Wayland."))
		hint.AddCssClass("caption")
		hint.AddCssClass("dim-label")
		hint.SetXalign(0)

		box.Append(&tLbl.Widget)
		box.Append(&subLbl.Widget)
		box.Append(&mSeek.Widget)
		box.Append(&row.Widget)
		box.Append(&hint.Widget)
		outer.Append(&videoBox.Widget)
		outer.Append(&box.Widget)
		tv.SetContent(&outer.Widget)
		win.SetContent(&tv.Widget)
		quitKeyCtrl := gtk.NewEventControllerKey()
		quitKeyCtrl.SetPropagationPhase(gtk.PhaseCaptureValue)
		v.onMiniQuitKey = func(_ gtk.EventControllerKey, keyval uint32, _ uint32, mods gdk.ModifierType) bool {
			if (mods&gdk.ControlMaskValue) == 0 || (keyval != 'q' && keyval != 'Q') {
				return false
			}
			if v.app == nil {
				return false
			}
			if v.app.QuitProtection == nil {
				v.app.QuitProtection = NewQuitProtectionPolicy(QuitProtectionWindow, nil)
			}
			if !v.app.QuitProtection.BeginQuitKeyPress() {
				return true
			}
			v.app.handleQuitShortcut()
			return true
		}
		v.onMiniQuitRel = func(_ gtk.EventControllerKey, keyval uint32, _ uint32, _ gdk.ModifierType) {
			if v.app == nil || v.app.QuitProtection == nil {
				return
			}
			if keyval == 'q' || keyval == 'Q' || keyval == uint32(gdk.KEY_Control_L) || keyval == uint32(gdk.KEY_Control_R) {
				v.app.QuitProtection.ReleaseQuitKey()
			}
		}
		quitKeyCtrl.ConnectKeyPressed(&v.onMiniQuitKey)
		quitKeyCtrl.ConnectKeyReleased(&v.onMiniQuitRel)
		win.AddController(&quitKeyCtrl.EventController)

		quitFocusCtrl := gtk.NewEventControllerFocus()
		v.onMiniQuitFocus = func(_ gtk.EventControllerFocus) {
			if v.app != nil && v.app.QuitProtection != nil {
				v.app.QuitProtection.ReleaseQuitKey()
			}
		}
		quitFocusCtrl.ConnectLeave(&v.onMiniQuitFocus)
		win.AddController(&quitFocusCtrl.EventController)
		v.miniWin = win
	}
	v.miniWin.Present()
	v.syncMiniPlayer()
	if v.surface != nil && miniPlayerShowsVideo(v.activeURI) {
		v.renderOnce(true)
	}
}

func (v *CinemaView) syncMiniPlayer() {
	if v.miniTitleLbl != nil {
		title := v.activeTitle
		if title == "" {
			title = state.Tr("cinema.stageReady", "No active media")
		}
		v.miniTitleLbl.SetText(title)
	}
	if v.miniPreview != nil {
		showVideo := miniPlayerShowsVideo(v.activeURI)
		sub := strings.TrimSpace(v.activeSubtitle)
		v.miniPreview.subtitleLbl.SetText(sub)
		v.miniPreview.subtitleLbl.SetVisible(sub != "")
		v.miniPreview.videoBox.SetVisible(showVideo)
		v.miniPreview.videoBox.SetSizeRequest(-1, -1)
		targetW, targetH := miniPlayerWindowSize(showVideo, v.miniVideoAspectRatio())
		if showVideo != v.miniPreview.showingVideo || targetW != v.miniPreview.lastWidth || targetH != v.miniPreview.lastHeight {
			v.miniPreview.showingVideo = showVideo
			v.miniPreview.lastWidth = targetW
			v.miniPreview.lastHeight = targetH
			if v.miniWin != nil {
				v.miniWin.SetDefaultSize(targetW, targetH)
			}
		}
		if !showVideo {
			var empty *gdk.MemoryTexture
			v.miniPreview.picture.SetPaintable(empty)
		}
		if v.surface != nil {
			visible := v.miniWin != nil && v.miniWin.GetVisible()
			v.surface.SetPreviewActive(showVideo && visible)
		}
	}
	if v.miniPlayBtn != nil {
		if v.isPlaying {
			v.miniPlayBtn.SetIconName("media-playback-pause-symbolic")
		} else {
			v.miniPlayBtn.SetIconName("media-playback-start-symbolic")
		}
	}
	if v.miniVol != nil && v.volScale != nil {
		v.ignoreMiniSync = true
		v.miniVol.SetValue(v.volScale.GetValue())
		v.ignoreMiniSync = false
	}
}

