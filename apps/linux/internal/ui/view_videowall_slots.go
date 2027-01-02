package ui

import (
	"fmt"
	"os/exec"
	"strings"
	"time"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"codeberg.org/puregotk/puregotk/v4/pango"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func (v *VideoWallView) OpenHeroWindow() {
	if v.heroWin == nil {
		win := adw.NewWindow()
		win.SetTitle(state.Tr("wall.heroDisplayTitle", "Hero Display — Wall"))
		win.SetDefaultSize(1024, 576)
		win.SetHideOnClose(true)

		tv := adw.NewToolbarView()
		hb := adw.NewHeaderBar()
		lbl := gtk.NewLabel(state.Tr("wall.heroStage", "Hero Stage"))
		lbl.AddCssClass("heading")
		hb.SetTitleWidget(&lbl.Widget)
		v.heroTitleLbl = lbl
		tv.AddTopBar(&hb.Widget)

		surf := NewLabeledVideoSurface("videowall-hero", nil)
		surf.Stack.SetVexpand(true)
		surf.Stack.SetHexpand(true)
		surf.Stack.AddCssClass("scena-cinema-root")
		v.heroSurface = surf
		tv.SetContent(&surf.Stack.Widget)
		win.SetContent(&tv.Widget)

		v.onHeroClose = func(_ gtk.Window) bool {
			v.restoreHeroPlayerToWall()
			win.SetVisible(false)
			return true
		}
		win.ConnectCloseRequest(&v.onHeroClose)
		v.heroWin = win
	}
	v.attachActiveToHeroWindow()
	v.heroWin.Present()
	if disp := gdk.DisplayGetDefault(); disp != nil {
		if mons := disp.GetMonitors(); mons != nil && mons.GetNItems() >= 2 {
			if obj := mons.GetObject(1); obj != nil {
				if secMon := gdk.MonitorNewFromInternalPtr(obj.GoPointer()); secMon != nil {
					v.heroWin.FullscreenOnMonitor(secMon)
				}
			}
		}
	}
}

func (v *VideoWallView) attachActiveToHeroWindow() {
	if v.heroSurface == nil || len(v.pageTiles) == 0 {
		return
	}
	idx := 0
	for i, t := range v.pageTiles {
		if t.ID == v.activeTileID {
			idx = i
			break
		}
	}
	if v.heroTileIdx == idx {
		return
	}
	v.restoreHeroPlayerToWall()
	p := v.slots[idx].player
	if p == nil {
		return
	}
	v.slots[idx].surface.SetPlayer(nil)
	v.heroSurface.SetPlayer(p)
	v.heroTileIdx = idx
	v.heroTitleLbl.SetText(state.Tr("wall.onStagePrefix", "On Stage: ") + v.pageTiles[idx].Title)
}

func (v *VideoWallView) restoreHeroPlayerToWall() {
	if v.heroSurface == nil || v.heroTileIdx < 0 || v.heroTileIdx >= maxWallSlots {
		v.heroTileIdx = -1
		return
	}
	idx := v.heroTileIdx
	p := v.slots[idx].player
	v.heroSurface.SetPlayer(nil)
	if p != nil && v.slots[idx].surface != nil {
		v.slots[idx].surface.SetPlayer(p)
	}
	v.heroTileIdx = -1
}


func (v *VideoWallView) createFixedSlot(idx int) *wallSlot {
	s := &wallSlot{}
	card := gtk.NewOverlay()
	card.AddCssClass("scena-wall-tile-clean")
	card.SetOverflow(gtk.OverflowHiddenValue)
	card.SetVexpand(true)
	card.SetHexpand(true)
	s.card = card

	surface := NewLabeledVideoSurface(fmt.Sprintf("videowall-%d", idx), nil)
	surface.Stack.SetVexpand(true)
	surface.Stack.SetHexpand(true)
	surface.OnStateChanged = func(_ string) { v.updateSlotChrome() }
	s.surface = surface
	card.SetChild(&surface.Stack.Widget)

	// Hover-only TOP chrome overlay (status pill + title).
	topRev := gtk.NewRevealer()
	topRev.SetTransitionType(gtk.RevealerTransitionTypeCrossfadeValue)
	topRev.SetRevealChild(false)
	topRev.SetValign(gtk.AlignStartValue)
	topBar := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	topBar.AddCssClass("scena-wall-tile-overlay-top")

	tLbl := gtk.NewLabel("")
	tLbl.SetXalign(0)
	tLbl.SetHexpand(true)
	tLbl.SetEllipsize(pango.EllipsizeEndValue)
	tLbl.AddCssClass("heading")
	s.titleLbl = tLbl

	bLbl := gtk.NewLabel("")
	bLbl.AddCssClass("scena-badge-onstage")
	bLbl.SetVisible(false)
	s.badgeLbl = bLbl

	topBar.Append(&tLbl.Widget)
	topBar.Append(&bLbl.Widget)
	topRev.SetChild(&topBar.Widget)
	s.topRev = topRev
	card.AddOverlay(&topRev.Widget)

	// Hover-only BOTTOM chrome overlay (clickable 0Hz heatmap + controls).
	botRev := gtk.NewRevealer()
	botRev.SetTransitionType(gtk.RevealerTransitionTypeCrossfadeValue)
	botRev.SetRevealChild(false)
	botRev.SetValign(gtk.AlignEndValue)
	botBar := gtk.NewBox(gtk.OrientationVerticalValue, 4)
	botBar.AddCssClass("scena-wall-tile-overlay-bottom")

	heatPic := gtk.NewPicture()
	heatPic.SetCanShrink(true)
	heatPic.SetHexpand(true)
	heatPic.SetSizeRequest(-1, sizeWallHeatmapHeight)
	s.heatmapPic = heatPic
	hClick := gtk.NewGestureClick()
	hClick.SetButton(1)
	s.onHeatClick = func(_ gtk.GestureClick, _ int32, x, _ float64) {
		if idx >= len(v.pageTiles) || s.player == nil {
			return
		}
		w := float64(heatPic.GetWidth())
		dur := s.player.Snapshot().Duration
		if w > 1 && dur > 0 {
			frac := x / w
			if frac < 0 {
				frac = 0
			}
			if frac > 1 {
				frac = 1
			}
			s.player.SeekAbsolute(frac * dur)
		}
	}
	hClick.ConnectPressed(&s.onHeatClick)
	heatPic.AddController(&hClick.EventController)
	botBar.Append(&heatPic.Widget)

	ctrlRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	sLbl := gtk.NewLabel("")
	sLbl.SetXalign(0)
	sLbl.SetHexpand(true)
	sLbl.AddCssClass("caption")
	s.subLbl = sLbl
	ctrlRow.Append(&sLbl.Widget)

	preBtn := gtk.NewButtonWithLabel(state.Tr("wall.preCue", "Pre-Cue"))
	preBtn.AddCssClass("flat")
	s.onPreCue = func(_ gtk.Button) {
		if idx < len(v.pageTiles) {
			v.preCueTileID = v.pageTiles[idx].ID
			v.updateSlotChrome()
		}
	}
	preBtn.ConnectClicked(&s.onPreCue)
	s.preCueBtn = preBtn
	ctrlRow.Append(&preBtn.Widget)

	audioBtn := gtk.NewButtonFromIconName("audio-volume-muted-symbolic")
	audioBtn.AddCssClass("flat")
	audioBtn.SetTooltipText(state.Tr("wall.toggleTileAudio", "Toggle active audio for this tile"))
	setA11yLabel(audioBtn, state.Tr("wall.toggleTileAudio", "Toggle tile audio"))
	s.onAudio = func(_ gtk.Button) {
		if idx < len(v.pageTiles) {
			v.SelectAudioTile(v.pageTiles[idx].ID)
		}
	}
	audioBtn.ConnectClicked(&s.onAudio)
	s.audioBtn = audioBtn
	ctrlRow.Append(&audioBtn.Widget)

	expandBtn := gtk.NewButtonFromIconName("view-fullscreen-symbolic")
	expandBtn.AddCssClass("flat")
	expandBtn.SetTooltipText(state.Tr("cinema.openInCinema", "Open tile in Cinema Player"))
	setA11yLabel(expandBtn, state.Tr("cinema.openInCinema", "Open tile in Cinema Player"))
	s.onExpand = func(_ gtk.Button) {
		if idx < len(v.pageTiles) && v.pageTiles[idx].Source != "" {
			if isUnsupportedWebTile(v.pageTiles[idx].Source) {
				v.mw.ShowToast(state.Tr("wall.webTileNotice", "Web tiles open via their WebChannel sidebar item."))
				return
			}
			v.mw.PlayInCinema(v.pageTiles[idx].Source, v.pageTiles[idx].Title, "", 0)
		}
	}
	expandBtn.ConnectClicked(&s.onExpand)
	s.expandBtn = expandBtn
	ctrlRow.Append(&expandBtn.Widget)

	clearBtn := gtk.NewButtonFromIconName("edit-clear-symbolic")
	clearBtn.AddCssClass("flat")
	clearBtn.SetTooltipText(state.Tr("wall.removeTile", "Remove tile from Wall"))
	setA11yLabel(clearBtn, state.Tr("wall.removeTile", "Remove tile"))
	s.onClear = func(_ gtk.Button) {
		if gIdx := v.globalTileIndexForPageSlot(idx); gIdx >= 0 {
			v.RemoveTile(gIdx)
		}
	}
	clearBtn.ConnectClicked(&s.onClear)
	s.clearBtn = clearBtn
	ctrlRow.Append(&clearBtn.Widget)

	botBar.Append(&ctrlRow.Widget)
	botRev.SetChild(&botBar.Widget)
	s.botRev = botRev
	card.AddOverlay(&botRev.Widget)

	motion := gtk.NewEventControllerMotion()
	s.onMotionEn = func(_ gtk.EventControllerMotion, _, _ float64) {
		s.hovered = true
		s.topRev.SetRevealChild(true)
		s.botRev.SetRevealChild(true)
	}
	s.onMotionLv = func(_ gtk.EventControllerMotion) {
		s.hovered = false
		s.topRev.SetRevealChild(false)
		s.botRev.SetRevealChild(false)
	}
	motion.ConnectEnter(&s.onMotionEn)
	motion.ConnectLeave(&s.onMotionLv)
	card.AddController(&motion.EventController)

	return s
}


func (v *VideoWallView) updateSlotChrome() {
	for i := 0; i < len(v.pageTiles) && i < maxWallSlots; i++ {
		s := v.slots[i]
		if s == nil || s.titleLbl == nil {
			continue
		}
		t := v.pageTiles[i]
		s.titleLbl.SetText(t.Title)
		s.card.RemoveCssClass("scena-wall-tile-clean")
		s.card.RemoveCssClass("scena-wall-tile-stage")
		s.card.RemoveCssClass("scena-wall-tile-next")
		s.badgeLbl.RemoveCssClass("scena-badge-onstage")
		s.badgeLbl.RemoveCssClass("scena-badge-upnext")

		switch {
		case t.ID == v.activeTileID || t.IsAudioOn:
			s.card.AddCssClass("scena-wall-tile-stage")
			s.badgeLbl.AddCssClass("scena-badge-onstage")
			s.badgeLbl.SetText(state.Tr("wall.onStage", "On Stage"))
			s.badgeLbl.SetVisible(true)
			s.subLbl.SetText(state.Tr("wall.audioOn", "Audio ON"))
			s.audioBtn.SetIconName("audio-volume-high-symbolic")
		case t.ID == v.preCueTileID:
			s.card.AddCssClass("scena-wall-tile-next")
			s.badgeLbl.AddCssClass("scena-badge-upnext")
			s.badgeLbl.SetText(state.Tr("wall.upNext", "Up Next"))
			s.badgeLbl.SetVisible(true)
			s.subLbl.SetText(state.Tr("wall.preCued", "Pre-Cued"))
			s.audioBtn.SetIconName("audio-volume-muted-symbolic")
		default:
			s.card.AddCssClass("scena-wall-tile-clean")
			s.badgeLbl.SetVisible(false)
			if isUnsupportedWebTile(t.Source) {
				s.subLbl.SetText(state.Tr("wall.openViaWebChannel", "Open via WebChannel"))
			} else {
				s.subLbl.SetText(state.Tr("wall.muted", "Muted"))
			}
			s.audioBtn.SetIconName("audio-volume-muted-symbolic")
		}
		if v.heroTileIdx == i {
			s.subLbl.SetText(state.Tr("wall.onHeroDisplay", "On Hero Display"))
		}
	}
	v.syncFavoriteButton()
}

func (v *VideoWallView) renderAllSlots() {
	if v.heroWin != nil && v.heroWin.IsVisible() && v.heroSurface != nil {
		v.heroSurface.Present(false)
	}
	for i := 0; i < len(v.pageTiles) && i < maxWallSlots; i++ {
		s := v.slots[i]
		if s.player == nil {
			continue
		}
		ev := s.player.PollEvents()
		if ev.RouteChange != nil || ev.AudioDeviceLost != "" {
			if v.mw != nil {
				v.mw.HandleAudioRouteChange(ev, s.player)
			}
			if ev.AudioDeviceLost != "" {
				continue
			}
		}
		if ev.ErrorMsg != "" {
			if !s.hasError {
				s.hasError = true
				if i < len(v.pageTiles) && v.pageTiles[i].ID == v.activeTileID {
					v.pageTiles[i].IsAudioOn = false
					if v.mw != nil {
						v.mw.TransitionAudioSession(sourceStoppedEvent("wall"))
						v.mw.syncMPRIS()
						v.mw.UpdateSidebarStatus()
					}
				}
				v.syncSNIPlayback()
			}
			s.subLbl.SetText(state.Tr("wall.loadErrorPrefix", "Load error: ") + ev.ErrorMsg)
			continue
		}
		if v.heroTileIdx != i && s.surface != nil {
			s.surface.Present(false)
		}
		// Refresh heatmap curve bitmap when progress ticks by >= 1% or when hovered.
		snap := s.player.Snapshot()
		if snap.Duration > 0 && s.heatmapPic != nil {
			prog := snap.Position / snap.Duration
			bms := v.bookmarkFractionsForTile(v.pageTiles[i], snap.Duration)
			key := fmt.Sprintf("%.2f|%d|%d", prog, len(s.heatCurve), len(bms))
			if key != s.lastHeatKey {
				s.lastHeatKey = key
				if rgba := RenderHeatmapCurveRGBA(240, 24, s.heatCurve, prog, bms); rgba != nil {
					if tex := renderRGBAtoTexture(rgba, 240, 24); tex != nil {
						s.heatmapPic.SetPaintable(tex)
						tex.Unref()
					}
				}
			}
		}
	}
}


// LocateFFmpegExecutable locates ffmpeg on PATH for Video Wall highlight clip trimming.
func LocateFFmpegExecutable() string {
	p, err := exec.LookPath("ffmpeg")
	if err != nil {
		return ""
	}
	return p
}

// BuildTrimClipArgs constructs lossless stream-copy ffmpeg arguments for ±window clip trimming.
func BuildTrimClipArgs(src, dst string, startSec, durationSec float64) []string {
	if startSec < 0 {
		startSec = 0
	}
	if durationSec <= 0 {
		durationSec = 60
	}
	return []string{
		"-y",
		"-ss", fmt.Sprintf("%.2f", startSec),
		"-i", src,
		"-t", fmt.Sprintf("%.2f", durationSec),
		"-c", "copy",
		"-avoid_negative_ts", "make_zero",
		dst,
	}
}

func (v *VideoWallView) HandleKey(keyval uint32, mods gdk.ModifierType) bool {
	ctrl := (mods & gdk.ControlMaskValue) != 0
	if ctrl && (keyval == 'z' || keyval == 'Z') {
		return v.UndoTrash()
	}
	switch keyval {
	case uint32(gdk.KEY_space):
		v.TogglePlayPause()
		return true
	case 'n', 'N':
		v.PromoteNextToStage()
		return true
	case 'l', 'L':
		for i, l := range wallLayoutIDs {
			if l == v.layout {
				next := wallLayoutIDs[(i+1)%len(wallLayoutIDs)]
				v.SetLayout(next)
				label := strings.ReplaceAll(next, "x", "×")
				if next == "stageRail" {
					label = state.Tr("wall.layout.stageRail", "Stage + Rail")
				} else if next == "spotlight" {
					label = state.Tr("wall.layout.spotlight", "Spotlight")
				}
				v.mw.ShowToast(state.Tr("wall.layoutToastPrefix", "Wall Layout: ") + label)
				return true
			}
		}
	case 'b', 'B':
		v.BookmarkActiveTile()
		return true
	case 'r', 'R':
		v.ShuffleTiles()
		return true
	case 'm', 'M':
		v.MuteAll()
		return true
	case '?':
		v.mw.ShowShortcutsDialog()
		return true
	case uint32(gdk.KEY_Escape):
		if v.heroWin != nil && v.heroWin.IsVisible() {
			v.restoreHeroPlayerToWall()
			v.heroWin.SetVisible(false)
			return true
		}
		if v.mw != nil && v.mw.Win != nil && v.mw.Win.IsFullscreen() {
			v.mw.Win.Unfullscreen()
			return true
		}
		v.MuteAll()
		v.SetPaused(true)
		if v.mw != nil {
			if v.mw.App != nil && v.mw.App.SNI != nil && v.mw.App.SNI.IsRegistered() {
				v.mw.HideToTray()
			} else {
				v.mw.Navigate(models.Route{Kind: "recently-enjoyed"})
			}
		}
		return true
	}
	return false
}

func (v *VideoWallView) updateCrossfade() {
	if !v.fadeActive {
		return
	}
	elapsed := float64(time.Since(v.fadeStartAt).Milliseconds())
	outPct, inPct := InterpolateCrossfadeStep(elapsed, 400.0)
	if v.fadeFromIdx >= 0 && v.fadeFromIdx < maxWallSlots && v.slots[v.fadeFromIdx].player != nil {
		p := v.slots[v.fadeFromIdx].player
		p.SetVolume(outPct)
		if elapsed >= 400.0 {
			p.SetMute(true)
			p.SetVolume(100)
		}
	}
	if v.fadeToIdx >= 0 && v.fadeToIdx < maxWallSlots && v.slots[v.fadeToIdx].player != nil {
		p := v.slots[v.fadeToIdx].player
		p.SetMute(false)
		p.SetVolume(inPct)
	}
	if elapsed >= 400.0 {
		v.fadeActive = false
		v.fadeFromIdx = -1
		v.fadeToIdx = -1
	}
}

func (v *VideoWallView) hasAudibleActiveTile() bool {
	if v == nil || !v.stageActive || v.wallPaused || v.activeTileID == "" {
		return false
	}
	idx := v.pageSlotIndexForTileID(v.activeTileID)
	if idx < 0 || idx >= maxWallSlots || v.slots[idx] == nil {
		return false
	}
	if idx < len(v.pageTiles) && !v.pageTiles[idx].IsAudioOn {
		return false
	}
	return v.slots[idx].player != nil && !v.slots[idx].hasError
}

func (v *VideoWallView) hasPlayingSlot() bool {
	if v == nil || !v.stageActive || v.wallPaused {
		return false
	}
	for i := 0; i < maxWallSlots; i++ {
		if v.slots[i] != nil && v.slots[i].player != nil && !v.slots[i].hasError {
			return true
		}
	}
	return false
}

func (v *VideoWallView) IsActivelyPlaying() bool {
	return v.hasAudibleActiveTile()
}

func (v *VideoWallView) syncSNIPlayback() {
	if v.app != nil {
		v.app.SyncSNIPlayback()
	}
}

