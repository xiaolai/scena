package ui

import (
	"fmt"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

// RectSpec represents a unit-testable layout rectangle for Stage+Rail geometry.
type RectSpec struct {
	X float64
	Y float64
	W float64
	H float64
}

// ComputeStageRailGeometry computes the exact 74% Hero Stage + 26% Vertical Rail split.
func ComputeStageRailGeometry(totalW, totalH float64, tileCount int) (hero RectSpec, rail []RectSpec) {
	if totalW <= 0 || totalH <= 0 || tileCount <= 0 {
		return RectSpec{}, nil
	}
	if tileCount == 1 {
		return RectSpec{X: 0, Y: 0, W: totalW, H: totalH}, nil
	}
	heroW := math.Round(totalW * 0.74)
	railW := totalW - heroW
	hero = RectSpec{X: 0, Y: 0, W: heroW, H: totalH}
	railCount := tileCount - 1
	slotH := totalH / float64(railCount)
	rail = make([]RectSpec, railCount)
	for i := 0; i < railCount; i++ {
		rail[i] = RectSpec{
			X: heroW,
			Y: float64(i) * slotH,
			W: railW,
			H: slotH,
		}
	}
	return hero, rail
}

// InterpolateCrossfadeStep computes a smooth equal-power 400ms audio crossfade pair (0..100).
func InterpolateCrossfadeStep(elapsedMS, durationMS float64) (fadeOutPct, fadeInPct float64) {
	if durationMS <= 0 {
		return 0, 100
	}
	t := elapsedMS / durationMS
	if t <= 0 {
		return 100, 0
	}
	if t >= 1 {
		return 0, 100
	}
	angle := t * (math.Pi / 2.0)
	return math.Cos(angle) * 100.0, math.Sin(angle) * 100.0
}

// FindFirstHeatPeak returns the normalized fraction [0..1] of the first point >= threshold.
func FindFirstHeatPeak(curve []float64, threshold float64) float64 {
	if len(curve) == 0 {
		return 0
	}
	maxVal := 0.0
	for _, v := range curve {
		if v > maxVal {
			maxVal = v
		}
	}
	if maxVal <= 0 {
		return 0
	}
	target := threshold * maxVal
	for i, v := range curve {
		if v >= target {
			if len(curve) == 1 {
				return 0
			}
			return float64(i) / float64(len(curve)-1)
		}
	}
	return 0
}

// PickRandomHeatPoint deterministically picks a high-heat fraction [0..1] given seed.
func PickRandomHeatPoint(curve []float64, seed int64) float64 {
	if len(curve) == 0 {
		return 0
	}
	maxVal := 0.0
	for _, v := range curve {
		if v > maxVal {
			maxVal = v
		}
	}
	if maxVal <= 0 {
		return 0
	}
	var peaks []int
	for i, v := range curve {
		if v >= maxVal*0.60 {
			peaks = append(peaks, i)
		}
	}
	if len(peaks) == 0 {
		return FindFirstHeatPeak(curve, 0.5)
	}
	if seed < 0 {
		seed = -seed
	}
	chosen := peaks[int(seed)%len(peaks)]
	if len(curve) == 1 {
		return 0
	}
	return float64(chosen) / float64(len(curve)-1)
}

func (v *VideoWallView) promptAddStreamURL() {
	if v.streamDlg == nil {
		dlg := adw.NewAlertDialog(state.Tr("wall.addStreamURLTitle", "Add Stream URL"), state.Tr("wall.addStreamURLPrompt", "Enter an https:// HLS (.m3u8) or direct video stream URL:"))
		ent := gtk.NewEntry()
		ent.SetPlaceholderText("https://example.com/stream.m3u8")
		dlg.SetExtraChild(&ent.Widget)
		dlg.AddResponse("cancel", state.Tr("panel.cancel", "Cancel"))
		dlg.AddResponse("add", state.Tr("wall.addTileButton", "Add Tile"))
		dlg.SetResponseAppearance("add", adw.ResponseSuggestedValue)
		dlg.SetDefaultResponse("add")
		dlg.SetCloseResponse("cancel")
		v.streamEnt = ent
		v.onStreamResp = func(_ adw.AlertDialog, resp string) {
			if resp != "add" {
				return
			}
			raw := strings.TrimSpace(v.streamEnt.GetText())
			if !strings.HasPrefix(strings.ToLower(raw), "https://") && !strings.HasPrefix(strings.ToLower(raw), "http://") {
				v.mw.ShowToast(state.Tr("wall.streamURLSchemeError", "Stream URL must start with https:// or http://"))
				return
			}
			v.AddTile(raw, filepath.Base(raw))
		}
		dlg.ConnectResponse(&v.onStreamResp)
		v.streamDlg = dlg
	}
	v.streamEnt.SetText("")
	v.streamDlg.Present(&v.mw.Win.Widget)
}

func (v *VideoWallView) promptLoadFolder() {
	dlg := gtk.NewFileDialog()
	dlg.SetTitle(state.Tr("wall.loadFolderTitle", "Load Folder into Wall"))
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		f, err := dlg.SelectFolderFinish(wrapAsyncResult(resPtr))
		if err != nil || f == nil {
			return
		}
		dir := f.GetPath()
		var hidden []string
		if v.app != nil && v.app.History != nil {
			hidden = v.app.History.HiddenFolderPaths()
		}
		var paths []string
		if v.app != nil && v.app.Kernel != nil {
			if scanned, sErr := v.app.Kernel.ScanWallFolder(dir, hidden, nil, 8); sErr == nil {
				for _, sf := range scanned.Files {
					paths = append(paths, sf.Path)
				}
			}
		}
		if len(paths) == 0 {
			videoExts := map[string]bool{".mp4": true, ".mkv": true, ".mov": true, ".webm": true, ".m4v": true, ".avi": true, ".ts": true, ".m2ts": true, ".wmv": true, ".flv": true, ".mpg": true, ".mpeg": true, ".ogv": true}
			_ = filepath.WalkDir(dir, func(p string, d os.DirEntry, wErr error) error {
				if wErr != nil {
					return nil
				}
				if d.IsDir() {
					if p != dir && strings.HasPrefix(d.Name(), ".") {
						return filepath.SkipDir
					}
					if state.IsPathHidden(p, hidden) {
						return filepath.SkipDir
					}
					return nil
				}
				if strings.HasPrefix(d.Name(), ".") || state.IsPathHidden(p, hidden) {
					return nil
				}
				if videoExts[strings.ToLower(filepath.Ext(d.Name()))] {
					paths = append(paths, p)
				}
				return nil
			})
		}
		if len(paths) == 0 {
			v.mw.ShowToast(state.Tr("wall.noVideosInFolder", "No supported video files found in folder."))
			return
		}
		now := time.Now().UnixNano()
		next := slices.Clone(v.tiles)
		for i, p := range paths {
			next = append(next, models.TubeWallTile{
				ID:         fmt.Sprintf("tile-%d-%d", now, i),
				Title:      filepath.Base(p),
				Source:     p,
				Subtitle:   state.Tr("nav.muteSource", "Muted"),
				Resolution: "Auto",
			})
		}
		if err := v.app.Prefs.Update(func(p *models.Preferences) { p.VideoWallTiles = next }); err != nil {
			v.mw.ShowToast(state.Tr("wall.saveTileFailedPrefix", "Failed to save Wall tile: ") + err.Error())
			return
		}
		wasAudible := v.hasAudibleActiveTile()
		v.tiles = next
		if v.activeTileID == "" && len(next) > 0 {
			v.activeTileID = next[0].ID
		}
		v.Refresh()
		v.syncAddTileAudioSession(wasAudible)
		v.mw.ShowToast(fmt.Sprintf(state.Tr("wall.loadedFolderFormat", "Loaded %d tile(s) from %s"), len(paths), filepath.Base(dir)))
	})
	dlg.SelectFolder(&v.mw.Win.Window, nil, cb, token)
}

func (v *VideoWallView) showWallLibraryDialog() {
	if v.libDlg == nil {
		dlg := adw.NewDialog()
		dlg.SetTitle(state.Tr("wall.bookmarksAndCollections", "Bookmarks & Collections"))
		dlg.SetContentWidth(600)
		dlg.SetContentHeight(520)

		tv := adw.NewToolbarView()
		hb := adw.NewHeaderBar()
		tv.AddTopBar(&hb.Widget)

		scroll := gtk.NewScrolledWindow()
		scroll.SetPolicy(gtk.PolicyNeverValue, gtk.PolicyAutomaticValue)

		body := gtk.NewBox(gtk.OrientationVerticalValue, SpaceLG)
		body.SetMarginTop(SpaceMD)
		body.SetMarginBottom(SpaceLG)
		body.SetMarginStart(SpaceMD)
		body.SetMarginEnd(SpaceMD)

		v.setupWallLibraryActions(&body.Widget)

		bmGrp := adw.NewPreferencesGroup()
		bmGrp.SetTitle(state.Tr("wall.savedBookmarks", "Saved Bookmarks"))
		bmList := gtk.NewListBox()
		bmList.AddCssClass("boxed-list")
		bmList.SetSelectionMode(gtk.SelectionNoneValue)
		v.bmList = bmList
		bmGrp.Add(&bmList.Widget)
		body.Append(&bmGrp.Widget)

		collGrp := adw.NewPreferencesGroup()
		collGrp.SetTitle(state.Tr("wall.collections", "Collections"))
		collList := gtk.NewListBox()
		collList.AddCssClass("boxed-list")
		collList.SetSelectionMode(gtk.SelectionNoneValue)
		v.collList = collList
		collGrp.Add(&collList.Widget)
		body.Append(&collGrp.Widget)

		scroll.SetChild(&body.Widget)
		tv.SetContent(&scroll.Widget)
		dlg.SetChild(&tv.Widget)
		v.libDlg = dlg
	}
	v.refreshWallLibraryDialog()
	v.libDlg.Present(&v.mw.Win.Widget)
}

func (v *VideoWallView) setupWallLibraryActions(target *gtk.Widget) {
	grp := gio.NewSimpleActionGroup()
	vt := glib.NewVariantType("i")

	reg := func(name string, cb *func(gio.SimpleAction, uintptr)) {
		act := gio.NewSimpleAction(name, vt)
		act.ConnectActivate(cb)
		grp.AddAction(act)
	}
	v.onBmSeek = func(_ gio.SimpleAction, p uintptr) {
		idx, ok := variantInt32FromPtr(p)
		if !ok {
			return
		}
		bms := v.app.Prefs.Snapshot().WallBookmarks
		if idx < 0 || idx >= len(bms) {
			return
		}
		bm := bms[idx]
		v.libDlg.Close()
		v.jumpToBookmark(bm)
	}
	v.onBmDel = func(_ gio.SimpleAction, p uintptr) {
		idx, ok := variantInt32FromPtr(p)
		if !ok {
			return
		}
		_ = v.app.Prefs.Update(func(pr *models.Preferences) {
			if idx >= 0 && idx < len(pr.WallBookmarks) {
				pr.WallBookmarks = slices.Delete(pr.WallBookmarks, idx, idx+1)
			}
		})
		v.refreshWallLibraryDialog()
		v.updateSlotChrome()
	}
	v.onCollLoad = func(_ gio.SimpleAction, p uintptr) {
		idx, ok := variantInt32FromPtr(p)
		if !ok {
			return
		}
		colls := v.app.Prefs.Snapshot().WallCollections
		if idx < 0 || idx >= len(colls) {
			return
		}
		v.loadCollection(colls[idx])
		v.libDlg.Close()
	}
	v.onCollRename = func(_ gio.SimpleAction, p uintptr) {
		idx, ok := variantInt32FromPtr(p)
		if !ok {
			return
		}
		v.promptRenameCollection(idx)
	}
	v.onCollDel = func(_ gio.SimpleAction, p uintptr) {
		idx, ok := variantInt32FromPtr(p)
		if !ok {
			return
		}
		_ = v.app.Prefs.Update(func(pr *models.Preferences) {
			if idx >= 0 && idx < len(pr.WallCollections) {
				pr.WallCollections = slices.Delete(pr.WallCollections, idx, idx+1)
			}
		})
		v.refreshWallLibraryDialog()
	}
	reg("bm-seek", &v.onBmSeek)
	reg("bm-del", &v.onBmDel)
	reg("coll-load", &v.onCollLoad)
	reg("coll-rename", &v.onCollRename)
	reg("coll-del", &v.onCollDel)
	vt.Free()
	target.InsertActionGroup("walllib", grp)
}

func (v *VideoWallView) refreshWallLibraryDialog() {
	snap := v.app.Prefs.Snapshot()
	clearListBoxChildren(v.bmList)
	if len(snap.WallBookmarks) == 0 {
		r := adw.NewActionRow()
		r.SetTitle(state.Tr("wall.noBookmarksTitle", "No bookmarks saved yet"))
		r.SetSubtitle(state.Tr("wall.noBookmarksSubtitle", "Press B or click Bookmark in the Wall dock."))
		v.bmList.Append(&r.Widget)
	} else {
		for i, bm := range snap.WallBookmarks {
			r := adw.NewActionRow()
			r.SetTitle(bm.Title)
			r.SetSubtitle(fmt.Sprintf("@ %s · %s", formatClock(bm.Position), filepath.Base(bm.Source)))
			btns := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
			btns.SetValign(gtk.AlignCenterValue)
			seekBtn := gtk.NewButtonWithLabel(state.Tr("wall.seekAction", "Seek"))
			seekBtn.AddCssClass("suggested-action")
			seekBtn.SetActionName("walllib.bm-seek")
			sv := glib.NewVariantInt32(int32(i))
			seekBtn.SetActionTargetValue(sv)
			delBtn := gtk.NewButtonFromIconName("user-trash-symbolic")
			delBtn.AddCssClass("flat")
			delBtn.SetTooltipText(state.Tr("wall.deleteBookmark", "Delete bookmark"))
			setA11yLabel(delBtn, state.Tr("wall.deleteBookmark", "Delete bookmark"))
			delBtn.SetActionName("walllib.bm-del")
			dv := glib.NewVariantInt32(int32(i))
			delBtn.SetActionTargetValue(dv)
			btns.Append(&seekBtn.Widget)
			btns.Append(&delBtn.Widget)
			r.AddSuffix(&btns.Widget)
			v.bmList.Append(&r.Widget)
		}
	}

	clearListBoxChildren(v.collList)
	if len(snap.WallCollections) == 0 {
		r := adw.NewActionRow()
		r.SetTitle(state.Tr("wall.noCollectionsTitle", "No collections saved yet"))
		r.SetSubtitle(state.Tr("wall.noCollectionsSubtitle", "Click Save Collection in the Wall dock."))
		v.collList.Append(&r.Widget)
	} else {
		for i, coll := range snap.WallCollections {
			r := adw.NewActionRow()
			r.SetTitle(coll.Name)
			r.SetSubtitle(fmt.Sprintf(state.Tr("wall.tileCountFormat", "%d tile(s)"), len(coll.Sources)))
			btns := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
			btns.SetValign(gtk.AlignCenterValue)
			loadBtn := gtk.NewButtonWithLabel(state.Tr("panel.load", "Load"))
			loadBtn.AddCssClass("suggested-action")
			loadBtn.SetActionName("walllib.coll-load")
			lv := glib.NewVariantInt32(int32(i))
			loadBtn.SetActionTargetValue(lv)
			renBtn := gtk.NewButtonFromIconName("document-edit-symbolic")
			renBtn.AddCssClass("flat")
			renBtn.SetTooltipText(state.Tr("wall.renameCollection", "Rename collection"))
			setA11yLabel(renBtn, state.Tr("wall.renameCollection", "Rename collection"))
			renBtn.SetActionName("walllib.coll-rename")
			rv := glib.NewVariantInt32(int32(i))
			renBtn.SetActionTargetValue(rv)
			delBtn := gtk.NewButtonFromIconName("user-trash-symbolic")
			delBtn.AddCssClass("flat")
			delBtn.SetTooltipText(state.Tr("wall.deleteCollection", "Delete collection"))
			setA11yLabel(delBtn, state.Tr("wall.deleteCollection", "Delete collection"))
			delBtn.SetActionName("walllib.coll-del")
			dv := glib.NewVariantInt32(int32(i))
			delBtn.SetActionTargetValue(dv)
			btns.Append(&loadBtn.Widget)
			btns.Append(&renBtn.Widget)
			btns.Append(&delBtn.Widget)
			r.AddSuffix(&btns.Widget)
			v.collList.Append(&r.Widget)
		}
	}
}

func (v *VideoWallView) promptRenameCollection(idx int) {
	colls := v.app.Prefs.Snapshot().WallCollections
	if idx < 0 || idx >= len(colls) {
		return
	}
	v.renameCollIdx = idx
	if v.renameDlg == nil {
		dlg := adw.NewAlertDialog(state.Tr("wall.renameCollectionTitle", "Rename Collection"), state.Tr("wall.renameCollectionPrompt", "Enter a new collection name:"))
		ent := gtk.NewEntry()
		dlg.SetExtraChild(&ent.Widget)
		dlg.AddResponse("cancel", state.Tr("panel.cancel", "Cancel"))
		dlg.AddResponse("save", state.Tr("wall.renameButton", "Rename"))
		dlg.SetResponseAppearance("save", adw.ResponseSuggestedValue)
		dlg.SetDefaultResponse("save")
		dlg.SetCloseResponse("cancel")
		v.renameEnt = ent
		v.onRenameResp = func(_ adw.AlertDialog, resp string) {
			if resp != "save" {
				return
			}
			name := strings.TrimSpace(v.renameEnt.GetText())
			if name == "" {
				return
			}
			ti := v.renameCollIdx
			_ = v.app.Prefs.Update(func(p *models.Preferences) {
				if ti >= 0 && ti < len(p.WallCollections) {
					p.WallCollections[ti].Name = name
				}
			})
			v.refreshWallLibraryDialog()
		}
		dlg.ConnectResponse(&v.onRenameResp)
		v.renameDlg = dlg
	}
	v.renameEnt.SetText(colls[idx].Name)
	v.renameDlg.Present(&v.mw.Win.Widget)
}

func (v *VideoWallView) jumpToBookmark(bm models.WallBookmark) {
	for i, t := range v.tiles {
		if t.ID == bm.TileID || t.Source == bm.Source {
			v.SelectAudioTile(t.ID)
			if i < maxWallSlots && v.slots[i].player != nil {
				v.slots[i].player.SeekAbsolute(bm.Position)
			}
			v.mw.ShowToast(fmt.Sprintf(state.Tr("wall.seekedFormat", "Seeked %s @ %s"), bm.Title, formatClock(bm.Position)))
			return
		}
	}
	v.mw.PlayInCinema(bm.Source, bm.Title, "", bm.Position)
}

func (v *VideoWallView) loadCollection(coll models.WallCollection) {
	wasAudible := v.hasAudibleActiveTile()
	heroOpen := v.heroWin != nil && v.heroWin.IsVisible()
	v.restoreHeroPlayerToWall()
	for i := 0; i < maxWallSlots; i++ {
		if v.slots[i].player != nil {
			if v.slots[i].surface != nil {
				v.slots[i].surface.SetPlayer(nil)
			}
			v.slots[i].player.Close()
			v.slots[i].player = nil
		}
	}
	v.fadeActive = false
	v.fadeFromIdx = -1
	v.fadeToIdx = -1
	v.activeTileID = ""
	v.lastActiveTileID = ""
	v.preCueTileID = ""
	var next []models.TubeWallTile
	for _, src := range coll.Sources {
		next = append(next, models.TubeWallTile{
			ID:     fmt.Sprintf("tile-%d-%d", time.Now().UnixNano(), len(next)),
			Title:  filepath.Base(src),
			Source: src,
		})
	}
	v.tiles = next
	v.currentPage = 0
	_ = v.app.Prefs.Update(func(p *models.Preferences) { p.VideoWallTiles = next })
	v.Refresh()
	v.syncAddTileAudioSession(wasAudible)
	if heroOpen && len(v.tiles) > 0 {
		v.attachActiveToHeroWindow()
	}
	v.mw.ShowToast(fmt.Sprintf(state.Tr("wall.loadedCollectionFormat", "Loaded collection %q (%d tiles)"), coll.Name, len(next)))
}

func (v *VideoWallView) bookmarkFractionsForTile(tile models.TubeWallTile, duration float64) []float64 {
	if duration <= 0 {
		return nil
	}
	var fracs []float64
	for _, bm := range v.app.Prefs.Snapshot().WallBookmarks {
		if bm.TileID == tile.ID || bm.Source == tile.Source {
			fracs = append(fracs, bm.Position/duration)
		}
	}
	return fracs
}
