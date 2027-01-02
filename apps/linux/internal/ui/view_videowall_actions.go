package ui

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/extplugin"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func nextStageTileID(tiles []models.TubeWallTile, activeID, preCueID string) string {
	if len(tiles) < 2 {
		return ""
	}
	if preCueID != "" && preCueID != activeID {
		for _, t := range tiles {
			if t.ID == preCueID {
				return t.ID
			}
		}
	}
	cur := 0
	for i, t := range tiles {
		if t.ID == activeID {
			cur = i
			break
		}
	}
	return tiles[(cur+1)%len(tiles)].ID
}

func (v *VideoWallView) PromoteNextToStage() {
	nextID := nextStageTileID(v.tiles, v.activeTileID, v.preCueTileID)
	if nextID == "" {
		return
	}
	v.SelectAudioTile(nextID)
}

func (v *VideoWallView) JumpActiveToPeak(random bool) {
	if len(v.pageTiles) == 0 {
		return
	}
	idx := v.pageSlotIndexForTileID(v.activeTileID)
	if idx < 0 {
		idx = 0
	}
	s := v.slots[idx]
	if s.player == nil {
		return
	}
	dur := s.player.Snapshot().Duration
	if dur <= 0 {
		return
	}
	var frac float64
	if random {
		frac = PickRandomHeatPoint(s.heatCurve, time.Now().UnixNano())
	} else {
		frac = FindFirstHeatPeak(s.heatCurve, 0.72)
	}
	if frac <= 0 {
		frac = 0.25
	}
	s.player.SeekAbsolute(frac * dur)
	v.mw.ShowToast(fmt.Sprintf(state.Tr("wall.jumpedToFormat", "Jumped to %s"), formatClock(frac*dur)))
}

func (v *VideoWallView) runHeatDirector() {
	if !v.heatDirector || v.wallPaused || !v.stageActive || len(v.pageTiles) < 2 || time.Since(v.lastDirectorTick) < 2*time.Second {
		return
	}
	snapPrefs := v.app.Prefs.Snapshot()
	minHold := snapPrefs.WallMinHoldSec
	cooldown := snapPrefs.WallCooldownSec
	if minHold <= 0 {
		minHold, _, cooldown = state.WallPacingDefaults(snapPrefs.WallDirectorPacingPreset)
	}
	waitSec := minHold
	if cooldown > waitSec {
		waitSec = cooldown
	}
	if !v.lastSwitchAt.IsZero() && time.Since(v.lastSwitchAt) < time.Duration(waitSec*float64(time.Second)) {
		return
	}
	v.lastDirectorTick = time.Now()
	bestIdx := -1
	bestHeat := 0.0
	for i := 0; i < len(v.pageTiles) && i < maxWallSlots; i++ {
		s := v.slots[i]
		if s.player == nil || len(s.heatCurve) == 0 {
			continue
		}
		snap := s.player.Snapshot()
		if snap.Duration <= 0 {
			continue
		}
		pos := int((snap.Position / snap.Duration) * float64(len(s.heatCurve)-1))
		if pos < 0 {
			pos = 0
		} else if pos >= len(s.heatCurve) {
			pos = len(s.heatCurve) - 1
		}
		if s.heatCurve[pos] > bestHeat {
			bestHeat = s.heatCurve[pos]
			bestIdx = i
		}
	}
	if bestIdx >= 0 && v.pageTiles[bestIdx].ID != v.activeTileID {
		if k := coreabi.Shared(); k != nil {
			var framesResp struct {
				Columns int `json:"columns"`
			}
			_ = k.Dispatch("wall.compute_frames", map[string]any{
				"count":              len(v.pageTiles),
				"style":              v.app.Prefs.Snapshot().WallLayout,
				"canvasWidth":        1280.0,
				"canvasHeight":       720.0,
				"heroIndex":          bestIdx,
				"fullBleedSpotlight": true,
			}, &framesResp)
			var xfResp struct {
				FadeInVolume float64 `json:"fadeInVolume"`
			}
			_ = k.Dispatch("wall.compute_crossfade", map[string]any{
				"t":                   0.5,
				"targetVolumePercent": 100.0,
			}, &xfResp)
		}
		if v.app.Prefs.WallPreCueEnabled() {
			v.preCueTileID = v.pageTiles[bestIdx].ID
		}
		v.SelectAudioTile(v.pageTiles[bestIdx].ID)
	}
}

func (v *VideoWallView) loadHeatCurveAsync(idx int, source string) {
	if !v.app.Prefs.IsPluginEnabled("com.scenaplayer.plugin.ytdlp") {
		return
	}
	exe := extplugin.LocateYtDlpExecutable()
	if exe == "" || strings.HasPrefix(strings.ToLower(source), "http") || strings.HasPrefix(strings.ToLower(source), "web:") {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		res, err := extplugin.InspectSidecar(ctx, exe, source, 0)
		if err != nil || res == nil || res.Overlay == nil || len(res.Overlay.Curve) == 0 {
			return
		}
		curve := res.Overlay.Curve
		v.app.dispatchUI(func() {
			if idx >= 0 && idx < maxWallSlots && v.slots[idx] != nil {
				v.slots[idx].heatCurve = curve
				v.slots[idx].lastHeatKey = ""
			}
		})
	}()
}

func (v *VideoWallView) BookmarkActiveTile() {
	if len(v.tiles) == 0 {
		v.mw.ShowToast(state.Tr("wall.noTilesToBookmark", "No Wall tiles to bookmark"))
		return
	}
	idx := 0
	for i, t := range v.tiles {
		if t.ID == v.activeTileID {
			idx = i
			break
		}
	}
	pos := 0.0
	if sIdx := v.pageSlotIndexForTileID(v.tiles[idx].ID); sIdx >= 0 && sIdx < maxWallSlots && v.slots[sIdx].player != nil {
		pos = v.slots[sIdx].player.Snapshot().Position
	}
	bm := models.WallBookmark{
		ID:       fmt.Sprintf("bm-%d", time.Now().UnixNano()),
		TileID:   v.tiles[idx].ID,
		Source:   v.tiles[idx].Source,
		Title:    v.tiles[idx].Title,
		Position: pos,
	}
	_ = v.app.Prefs.Update(func(p *models.Preferences) {
		p.WallBookmarks = append(p.WallBookmarks, bm)
	})
	if sIdx := v.pageSlotIndexForTileID(v.tiles[idx].ID); sIdx >= 0 && sIdx < maxWallSlots {
		v.slots[sIdx].lastHeatKey = ""
	}
	v.mw.ShowToast(fmt.Sprintf(state.Tr("wall.bookmarkedFormat", "Bookmarked %s @ %s"), bm.Title, formatClock(bm.Position)))
}

func (v *VideoWallView) SaveCollection() {
	if len(v.tiles) == 0 {
		v.mw.ShowToast(state.Tr("wall.noTilesForCollection", "No tiles to save in collection"))
		return
	}
	srcs := make([]string, len(v.tiles))
	for i, t := range v.tiles {
		srcs[i] = t.Source
	}
	coll := models.WallCollection{
		ID:      fmt.Sprintf("coll-%d", time.Now().UnixNano()),
		Name:    fmt.Sprintf(state.Tr("wall.defaultCollectionNameFormat", "Wall %s"), time.Now().Format("15:04")),
		Sources: srcs,
	}
	_ = v.app.Prefs.Update(func(p *models.Preferences) {
		p.WallCollections = append(p.WallCollections, coll)
	})
	v.mw.ShowToast(fmt.Sprintf(state.Tr("wall.savedCollectionFormat", "Saved collection %q (%d tiles)"), coll.Name, len(srcs)))
}

func (v *VideoWallView) RemoveTile(idx int) {
	if idx < 0 || idx >= len(v.tiles) {
		return
	}
	removed := v.tiles[idx]
	v.restoreHeroPlayerToWall()
	next := append([]models.TubeWallTile(nil), v.tiles[:idx]...)
	next = append(next, v.tiles[idx+1:]...)
	if err := v.app.Prefs.Update(func(p *models.Preferences) { p.VideoWallTiles = next }); err != nil {
		v.mw.ShowToast(state.Tr("wall.removeTileFailedPrefix", "Failed to remove tile: ") + err.Error())
		return
	}
	v.trashedTiles = append(v.trashedTiles, trashedTileEntry{tile: removed, index: idx})
	if len(v.trashedTiles) > 10 {
		v.trashedTiles = v.trashedTiles[len(v.trashedTiles)-10:]
	}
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
	v.tiles = next
	v.Refresh()
	t := adw.NewToast(removed.Title)
	t.SetTimeout(6)
	t.SetButtonLabel(state.Tr("wall.undoTrash", "Undo Trash"))
	t.SetActionName("wall.undo-trash")
	v.mw.ToastOverlay.AddToast(t)
}

func (v *VideoWallView) UndoTrash() bool {
	if len(v.trashedTiles) == 0 {
		return false
	}
	last := v.trashedTiles[len(v.trashedTiles)-1]
	v.trashedTiles = v.trashedTiles[:len(v.trashedTiles)-1]
	idx := last.index
	if idx < 0 {
		idx = 0
	}
	if idx > len(v.tiles) {
		idx = len(v.tiles)
	}
	next := make([]models.TubeWallTile, 0, len(v.tiles)+1)
	next = append(next, v.tiles[:idx]...)
	next = append(next, last.tile)
	next = append(next, v.tiles[idx:]...)
	if err := v.app.Prefs.Update(func(p *models.Preferences) { p.VideoWallTiles = next }); err != nil {
		v.mw.ShowToast(err.Error())
		return false
	}
	v.tiles = next
	v.activeTileID = last.tile.ID
	v.Refresh()
	v.mw.ShowToast(state.Tr("wall.undoTrash", "Undo Trash") + ": " + last.tile.Title)
	return true
}

func (v *VideoWallView) setupWallDockActions(target *gtk.Widget) {
	grp := gio.NewSimpleActionGroup()
	a30 := gio.NewSimpleAction("trim-30", nil)
	v.onTrim30 = func(_ gio.SimpleAction, _ uintptr) { v.TrimActiveClip(30) }
	a30.ConnectActivate(&v.onTrim30)
	grp.AddAction(a30)

	a60 := gio.NewSimpleAction("trim-60", nil)
	v.onTrim60 = func(_ gio.SimpleAction, _ uintptr) { v.TrimActiveClip(60) }
	a60.ConnectActivate(&v.onTrim60)
	grp.AddAction(a60)

	aUndo := gio.NewSimpleAction("undo-trash", nil)
	v.onUndoTrash = func(_ gio.SimpleAction, _ uintptr) { v.UndoTrash() }
	aUndo.ConnectActivate(&v.onUndoTrash)
	grp.AddAction(aUndo)
	target.InsertActionGroup("wall", grp)
}

func favoriteButtonAppearance(isFav, isSuper bool) (iconName, tooltip string) {
	switch {
	case isSuper:
		return "emblem-favorite-symbolic", state.Tr("wall.tile.removeSuperFavorite", "Remove Super Favorite")
	case isFav:
		return "starred-symbolic", state.Tr("tubeWall.superFavorite", "Super Favorite")
	default:
		return "non-starred-symbolic", state.Tr("tubeWall.favorite", "Favorite")
	}
}

func (v *VideoWallView) activeTileIndex() int {
	if len(v.tiles) == 0 {
		return -1
	}
	for i, t := range v.tiles {
		if t.ID == v.activeTileID {
			return i
		}
	}
	return 0
}

func (v *VideoWallView) syncFavoriteButton() {
	if v.favBtn == nil {
		return
	}
	isFav, isSuper := false, false
	if v.app != nil && v.app.Favorites != nil {
		if idx := v.activeTileIndex(); idx >= 0 {
			src := v.tiles[idx].Source
			isSuper = v.app.Favorites.IsSuperFavorite(src)
			isFav = v.app.Favorites.IsFavorite(src)
		}
	}
	iconName, tooltip := favoriteButtonAppearance(isFav, isSuper)
	v.favBtn.SetIconName(iconName)
	v.favBtn.SetTooltipText(tooltip)
	setA11yLabel(v.favBtn, tooltip)
}

func (v *VideoWallView) ToggleActiveFavorite() {
	if v.app.Favorites == nil || len(v.tiles) == 0 {
		return
	}
	idx := v.activeTileIndex()
	if idx < 0 {
		return
	}
	tile := v.tiles[idx]
	isSuper := v.app.Favorites.IsSuperFavorite(tile.Source)
	isFav := v.app.Favorites.IsFavorite(tile.Source)

	var err error
	var toast string
	switch {
	case !isFav && !isSuper:
		err = v.app.Favorites.SetFavorite(tile.Source, true)
		toast = state.Tr("tubeWall.favorite", "Favorite") + ": " + tile.Title
	case isFav && !isSuper:
		err = v.app.Favorites.SetSuperFavorite(tile.Source, true)
		toast = state.Tr("tubeWall.superFavorite", "Super Favorite") + ": " + tile.Title
	default:
		err = v.app.Favorites.SetFavorite(tile.Source, false)
		toast = state.Tr("wall.tile.removeSuperFavorite", "Remove Super Favorite") + ": " + tile.Title
	}
	if err != nil {
		v.mw.ShowToast(err.Error())
		return
	}
	v.syncFavoriteButton()
	v.mw.ShowToast(toast)
}

func (v *VideoWallView) TrimActiveClip(halfWindowSec float64) {
	if len(v.tiles) == 0 {
		v.mw.ShowToast(state.Tr("wall.noTilesToBookmark", "No active Wall tile"))
		return
	}
	ffmpegBin := LocateFFmpegExecutable()
	if ffmpegBin == "" {
		v.mw.ShowToast(state.Tr("wall.trimFFmpegMissing", "ffmpeg is not installed — cannot trim clip"))
		return
	}
	idx := 0
	for i, t := range v.tiles {
		if t.ID == v.activeTileID {
			idx = i
			break
		}
	}
	tile := v.tiles[idx]
	if isUnsupportedWebTile(tile.Source) {
		v.mw.ShowToast(state.Tr("wall.webTileNotice", "Web tiles cannot be trimmed directly."))
		return
	}
	pos := 0.0
	if sIdx := v.pageSlotIndexForTileID(tile.ID); sIdx >= 0 && sIdx < maxWallSlots && v.slots[sIdx].player != nil {
		pos = v.slots[sIdx].player.Snapshot().Position
	}
	startSec := pos - halfWindowSec
	if startSec < 0 {
		startSec = 0
	}
	durSec := halfWindowSec * 2
	if k := coreabi.Shared(); k != nil {
		var resp struct {
			StartSeconds    float64 `json:"startSeconds"`
			DurationSeconds float64 `json:"durationSeconds"`
		}
		if err := k.Dispatch("wall.compute_trim_window", map[string]any{
			"currentSeconds":       pos,
			"totalDurationSeconds": 0.0,
			"halfWindowSeconds":    halfWindowSec,
		}, &resp); err == nil {
			startSec = resp.StartSeconds
			durSec = resp.DurationSeconds
		}
	}
	favDir := v.app.Prefs.ResolvedWallFavoritesDir()
	_ = os.MkdirAll(favDir, 0o700)
	ext := filepath.Ext(tile.Source)
	if ext == "" || len(ext) > 6 {
		ext = ".mp4"
	}
	base := strings.TrimSuffix(filepath.Base(tile.Title), filepath.Ext(tile.Title))
	if base == "" || base == "." {
		base = "clip"
	}
	dest := filepath.Join(favDir, fmt.Sprintf("%s-%s%s", base, time.Now().Format("20060102-150405"), ext))
	args := BuildTrimClipArgs(tile.Source, dest, startSec, durSec)
	v.mw.ShowToast(state.Tr("wall.trimClip", "Trim Clip") + "…")
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
		defer cancel()
		err := exec.CommandContext(ctx, ffmpegBin, args...).Run()
		v.app.dispatchUI(func() {
			if err != nil {
				v.mw.ShowToast(state.Tr("wall.trimClip", "Trim Clip") + ": " + err.Error())
				return
			}
			v.mw.ShowToast(state.Tr("screenshot.savedPrefix", "Saved ") + filepath.Base(dest))
		})
	}()
}
