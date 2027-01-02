package ui

import (
	"encoding/json"
	"fmt"
	"math/rand"
	"slices"

	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func (v *VideoWallView) computeVisiblePage() (slice []models.TubeWallTile, page, totalPages int, hasPrev, hasNext bool) {
	if len(v.tiles) == 0 {
		return nil, 0, 0, false, false
	}
	if v.app != nil && v.app.Kernel != nil {
		if res, err := v.app.Kernel.PaginateWallTiles(v.tiles, v.currentPage, maxWallSlots); err == nil {
			out := make([]models.TubeWallTile, 0, len(res.Items))
			for _, raw := range res.Items {
				var t models.TubeWallTile
				if json.Unmarshal(raw, &t) == nil {
					out = append(out, t)
				}
			}
			return out, res.Page, res.TotalPages, res.HasPrev, res.HasNext
		}
	}
	// Pure-Go fallback when Rust kernel is unavailable.
	totalPages = (len(v.tiles) + maxWallSlots - 1) / maxWallSlots
	page = v.currentPage
	if page < 0 {
		page = 0
	}
	if page >= totalPages {
		page = totalPages - 1
	}
	start := page * maxWallSlots
	end := min(len(v.tiles), start+maxWallSlots)
	return slices.Clone(v.tiles[start:end]), page, totalPages, page > 0, page+1 < totalPages
}

func (v *VideoWallView) syncPageControls() {
	if v.pageLbl == nil || v.prevPageBtn == nil || v.nextPageBtn == nil {
		return
	}
	multi := v.totalPages > 1
	v.prevPageBtn.SetVisible(multi)
	v.nextPageBtn.SetVisible(multi)
	v.pageLbl.SetVisible(multi)
	if multi {
		v.pageLbl.SetText(fmt.Sprintf("%d / %d", v.currentPage+1, v.totalPages))
		v.prevPageBtn.SetSensitive(v.currentPage > 0)
		v.nextPageBtn.SetSensitive(v.currentPage+1 < v.totalPages)
	}
}

func (v *VideoWallView) closeAllSlotPlayers() {
	v.restoreHeroPlayerToWall()
	for i := 0; i < maxWallSlots; i++ {
		if v.slots[i] == nil {
			continue
		}
		if v.slots[i].player != nil {
			if v.slots[i].surface != nil {
				v.slots[i].surface.SetPlayer(nil)
			}
			v.slots[i].player.Close()
			v.slots[i].player = nil
		}
		v.slots[i].heatCurve = nil
		v.slots[i].hasError = false
	}
	v.fadeActive = false
	v.fadeFromIdx = -1
	v.fadeToIdx = -1
}

// SetPage switches the active Wall grid page while keeping at most 6 concurrent libmpv surfaces live.
func (v *VideoWallView) SetPage(page int) {
	if page < 0 {
		page = 0
	}
	if v.totalPages > 0 && page >= v.totalPages {
		page = v.totalPages - 1
	}
	if page == v.currentPage {
		return
	}
	v.closeAllSlotPlayers()
	v.currentPage = page
	v.Refresh()
	if v.mw != nil {
		if v.hasAudibleActiveTile() {
			v.mw.TransitionAudioSession(sourceStartedPlayingEvent("wall", true))
		} else {
			v.mw.TransitionAudioSession(sourceStoppedEvent("wall"))
		}
		v.mw.syncMPRIS()
		v.mw.UpdateSidebarStatus()
	}
}

func (v *VideoWallView) PrevPage() {
	if v.currentPage > 0 {
		v.SetPage(v.currentPage - 1)
	}
}

func (v *VideoWallView) NextPage() {
	if v.currentPage+1 < v.totalPages {
		v.SetPage(v.currentPage + 1)
	}
}

// ShuffleTiles randomizes the order of all Wall tiles via Rust wall.shuffle_tiles and persists cleanly.
func (v *VideoWallView) ShuffleTiles() {
	if len(v.tiles) < 2 {
		return
	}
	var shuffled []models.TubeWallTile
	if v.app != nil && v.app.Kernel != nil {
		if res, err := v.app.Kernel.ShuffleWallTiles(v.tiles, nil); err == nil && len(res.Items) == len(v.tiles) {
			out := make([]models.TubeWallTile, 0, len(res.Items))
			for _, raw := range res.Items {
				var t models.TubeWallTile
				if json.Unmarshal(raw, &t) == nil {
					out = append(out, t)
				}
			}
			if len(out) == len(v.tiles) {
				shuffled = out
			}
		}
	}
	if shuffled == nil {
		shuffled = slices.Clone(v.tiles)
		rand.Shuffle(len(shuffled), func(i, j int) {
			shuffled[i], shuffled[j] = shuffled[j], shuffled[i]
		})
	}
	v.closeAllSlotPlayers()
	v.tiles = shuffled
	v.currentPage = 0
	_ = v.app.Prefs.Update(func(p *models.Preferences) { p.VideoWallTiles = shuffled })
	v.Refresh()
	if v.mw != nil {
		v.mw.ShowToast(state.Tr("wall.shuffledOrder", "Shuffled Wall tile order"))
	}
}

// activePageTileIndex converts global activeTileID into the current page slot index (or -1).
func (v *VideoWallView) pageSlotIndexForTileID(id string) int {
	if id == "" {
		return -1
	}
	for i, t := range v.pageTiles {
		if t.ID == id {
			return i
		}
	}
	return -1
}

func (v *VideoWallView) globalTileIndexForPageSlot(slotIdx int) int {
	if slotIdx < 0 || slotIdx >= len(v.pageTiles) {
		return -1
	}
	targetID := v.pageTiles[slotIdx].ID
	for i, t := range v.tiles {
		if t.ID == targetID {
			return i
		}
	}
	return -1
}
