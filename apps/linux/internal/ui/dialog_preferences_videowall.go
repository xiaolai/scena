package ui

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"slices"
	"strings"
	"time"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/extplugin"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func (h *PreferencesDialogHolder) buildVideoWallPage(dlg *adw.PreferencesDialog) {
	page := adw.NewPreferencesPage()
	page.SetTitle(state.Tr("settings.tab.videoWall", "Wall"))
	page.SetIconName("view-grid-symbolic")
	h.pagesByName["videowall"] = page

	// Director & Layout group (P03, P11, P17).
	grp := adw.NewPreferencesGroup()
	grp.SetTitle(escMarkup(state.Tr("wall.directorAndLayoutSection", "Director & Layout")))

	layoutRow := adw.NewComboRow()
	layoutRow.SetTitle(state.Tr("wall.layout", "Grid Layout"))
	layoutRow.SetModel(gtk.NewStringList([]string{
		"1×2",
		"2×2",
		"2×3",
		state.Tr("wall.layout.stageRail", "Stage + Rail"),
		state.Tr("wall.layout.spotlight", "Spotlight"),
	}))
	setA11yLabel(layoutRow, state.Tr("wall.layout", "Wall layout"))
	h.wallLayoutRow = layoutRow
	h.wallLayoutNotify.watchUint(&layoutRow.Object, layoutRow.GetSelected, func(sel uint32) {
		if h.suppressEvents || int(sel) >= len(wallLayoutIDs) {
			return
		}
		lay := wallLayoutIDs[sel]
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.WallLayout = lay })
		h.mw.VideoWall.SetLayout(lay)
	})
	grp.Add(&layoutRow.Widget)

	heatRow := adw.NewSwitchRow()
	heatRow.SetTitle(state.Tr("wall.heatDirector", "Heat Director"))
	heatRow.SetSubtitle(escMarkup(state.Tr("wall.heatDirectorDesc", "Automatically focus tiles at high-activity moments.")))
	setA11yLabel(heatRow, state.Tr("wall.heatDirector", "Heat Director"))
	h.heatDirectorRow = heatRow
	h.heatDirectorNotify.watchBool(&heatRow.Object, heatRow.GetActive, func(on bool) {
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.HeatDirectorEnabled = on })
		h.mw.VideoWall.SetHeatDirector(on)
	})
	grp.Add(&heatRow.Widget)

	pacingRow := adw.NewComboRow()
	pacingRow.SetTitle(state.Tr("wall.pacingPreset", "Pacing"))
	pacingRow.SetModel(gtk.NewStringList([]string{
		state.Tr("wall.directorPresetCalm", "Calm"),
		state.Tr("wall.directorPresetBalanced", "Balanced"),
		state.Tr("wall.directorPresetEnergetic", "Energetic"),
	}))
	setA11yLabel(pacingRow, state.Tr("wall.pacingPreset", "Pacing"))
	h.wallPacingRow = pacingRow
	h.wallPacingNotify.watchUint(&pacingRow.Object, pacingRow.GetSelected, func(sel uint32) {
		if h.suppressEvents || int(sel) >= len(wallPacingPresetIDs) {
			return
		}
		preset := wallPacingPresetIDs[sel]
		minH, maxH, cool := state.WallPacingDefaults(preset)
		_ = h.app.Prefs.Update(func(p *models.Preferences) {
			p.WallDirectorPacingPreset = preset
			p.WallMinHoldSec = minH
			p.WallMaxHoldSec = maxH
			p.WallCooldownSec = cool
		})
		h.suppressEvents = true
		if h.wallMinHoldScale != nil {
			h.wallMinHoldScale.SetValue(minH)
			h.wallMinHoldLbl.SetText(fmt.Sprintf("%.0fs", minH))
		}
		if h.wallMaxHoldScale != nil {
			h.wallMaxHoldScale.SetValue(maxH)
			h.wallMaxHoldLbl.SetText(fmt.Sprintf("%.0fs", maxH))
		}
		if h.wallCooldownScale != nil {
			h.wallCooldownScale.SetValue(cool)
			h.wallCooldownLbl.SetText(fmt.Sprintf("%.0fs", cool))
		}
		h.suppressEvents = false
	})
	grp.Add(&pacingRow.Widget)

	minRow := adw.NewActionRow()
	minRow.SetTitle(state.Tr("wall.minHold", "Min Hold"))
	minBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	minBox.SetValign(gtk.AlignCenterValue)
	minScale := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 4, 60, 1)
	minScale.SetDrawValue(false)
	minScale.SetSizeRequest(SpinaSpacePx("inputMinWidthSm", 150), -1)
	minLbl := gtk.NewLabel("12s")
	minLbl.AddCssClass("numeric")
	minLbl.AddCssClass("caption")
	minLbl.SetWidthChars(5)
	h.wallMinHoldScale = minScale
	h.wallMinHoldLbl = minLbl
	h.onWallMinHold = func(r gtk.Range) {
		val := r.GetValue()
		h.wallMinHoldLbl.SetText(fmt.Sprintf("%.0fs", val))
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.WallMinHoldSec = val })
	}
	minScale.ConnectValueChanged(&h.onWallMinHold)
	minBox.Append(&minScale.Widget)
	minBox.Append(&minLbl.Widget)
	minRow.AddSuffix(&minBox.Widget)
	grp.Add(&minRow.Widget)

	maxRow := adw.NewActionRow()
	maxRow.SetTitle(state.Tr("wall.maxHold", "Max Hold"))
	maxBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	maxBox.SetValign(gtk.AlignCenterValue)
	maxScale := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 10, 120, 1)
	maxScale.SetDrawValue(false)
	maxScale.SetSizeRequest(SpinaSpacePx("inputMinWidthSm", 150), -1)
	maxLbl := gtk.NewLabel("35s")
	maxLbl.AddCssClass("numeric")
	maxLbl.AddCssClass("caption")
	maxLbl.SetWidthChars(5)
	h.wallMaxHoldScale = maxScale
	h.wallMaxHoldLbl = maxLbl
	h.onWallMaxHold = func(r gtk.Range) {
		val := r.GetValue()
		h.wallMaxHoldLbl.SetText(fmt.Sprintf("%.0fs", val))
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.WallMaxHoldSec = val })
	}
	maxScale.ConnectValueChanged(&h.onWallMaxHold)
	maxBox.Append(&maxScale.Widget)
	maxBox.Append(&maxLbl.Widget)
	maxRow.AddSuffix(&maxBox.Widget)
	grp.Add(&maxRow.Widget)

	coolRow := adw.NewActionRow()
	coolRow.SetTitle(state.Tr("wall.cooldown", "Cooldown"))
	coolBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	coolBox.SetValign(gtk.AlignCenterValue)
	coolScale := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 0, 120, 1)
	coolScale.SetDrawValue(false)
	coolScale.SetSizeRequest(SpinaSpacePx("inputMinWidthSm", 150), -1)
	coolLbl := gtk.NewLabel("35s")
	coolLbl.AddCssClass("numeric")
	coolLbl.AddCssClass("caption")
	coolLbl.SetWidthChars(5)
	h.wallCooldownScale = coolScale
	h.wallCooldownLbl = coolLbl
	h.onWallCooldown = func(r gtk.Range) {
		val := r.GetValue()
		h.wallCooldownLbl.SetText(fmt.Sprintf("%.0fs", val))
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.WallCooldownSec = val })
	}
	coolScale.ConnectValueChanged(&h.onWallCooldown)
	coolBox.Append(&coolScale.Widget)
	coolBox.Append(&coolLbl.Widget)
	coolRow.AddSuffix(&coolBox.Widget)
	grp.Add(&coolRow.Widget)

	preCueRow := adw.NewSwitchRow()
	preCueRow.SetTitle(state.Tr("wall.preCueHighlights", "Pre-Cue Highlights"))
	setA11yLabel(preCueRow, state.Tr("wall.preCueHighlights", "Pre-Cue Highlights"))
	h.wallPreCueRow = preCueRow
	h.wallPreCueNotify.watchBool(&preCueRow.Object, preCueRow.GetActive, func(on bool) {
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) {
			v := on
			p.WallPreCueEnabled = &v
		})
	})
	grp.Add(&preCueRow.Widget)

	fadeRow := adw.NewSwitchRow()
	fadeRow.SetTitle(state.Tr("wall.audioCrossfade", "Audio Crossfade (400ms)"))
	setA11yLabel(fadeRow, state.Tr("wall.audioCrossfade", "Audio Crossfade (400ms)"))
	h.wallCrossfadeRow = fadeRow
	h.wallCrossfadeNotify.watchBool(&fadeRow.Object, fadeRow.GetActive, func(on bool) {
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) {
			v := on
			p.WallAudioCrossfade = &v
		})
	})
	grp.Add(&fadeRow.Widget)
	page.Add(grp)

	// Favorites & Taste Profile group (P14).
	favGrp := adw.NewPreferencesGroup()
	favGrp.SetTitle(escMarkup(state.Tr("wall.favoritesAndTrimSection", "Favorites & Clip Trim")))

	favDirRow := adw.NewActionRow()
	favDirRow.SetTitle(state.Tr("wall.favoritesFolder", "Favorites Folder"))
	chooseDirBtn := gtk.NewButtonWithLabel(state.Tr("wall.chooseFolder", "Choose Folder…"))
	chooseDirBtn.SetValign(gtk.AlignCenterValue)
	setA11yLabel(chooseDirBtn, state.Tr("wall.chooseFolder", "Choose Folder…"))
	h.onChooseFavDir = func(_ gtk.Button) {
		fd := gtk.NewFileDialog()
		fd.SetTitle(state.Tr("wall.selectFavoritesPrompt", "Select Favorites Folder"))
		cb, token := registerAsyncCallback(func(resPtr uintptr) {
			f, err := fd.SelectFolderFinish(wrapAsyncResult(resPtr))
			if err != nil || f == nil {
				return
			}
			chosen := f.GetPath()
			if chosen == "" {
				return
			}
			if err := h.app.Prefs.Update(func(p *models.Preferences) { p.WallFavoritesDir = chosen }); err != nil {
				h.mw.ShowToast(err.Error())
				return
			}
			h.Refresh()
			h.mw.ShowToast(state.Tr("wall.favoritesDirUpdated", "Favorites folder updated"))
		})
		fd.SelectFolder(&h.mw.Win.Window, nil, cb, token)
	}
	chooseDirBtn.ConnectClicked(&h.onChooseFavDir)
	favDirRow.AddSuffix(&chooseDirBtn.Widget)
	h.wallFavDirRow = favDirRow
	favGrp.Add(&favDirRow.Widget)

	favSummaryRow := adw.NewActionRow()
	favSummaryRow.SetTitle(state.Tr("wall.sourceFavorites", "Favorites"))
	h.wallFavSummaryRow = favSummaryRow
	favGrp.Add(&favSummaryRow.Widget)

	tasteRow := adw.NewActionRow()
	tasteRow.SetTitle(state.Tr("wall.resetTasteProfile", "Reset Taste Profile"))
	resetTasteBtn := gtk.NewButtonWithLabel(state.Tr("wall.resetTasteProfile", "Reset Taste Profile"))
	resetTasteBtn.AddCssClass("destructive-action")
	resetTasteBtn.SetValign(gtk.AlignCenterValue)
	h.onResetTaste = func(_ gtk.Button) {
		if h.app.TasteProfile == nil {
			return
		}
		if err := h.app.TasteProfile.Reset(); err != nil {
			h.mw.ShowToast(state.Tr("wall.tasteProfileResetFailed", "Failed to reset taste profile"))
			return
		}
		h.Refresh()
		h.mw.ShowToast(state.Tr("wall.tasteProfileReset", "Taste profile reset"))
	}
	resetTasteBtn.ConnectClicked(&h.onResetTaste)
	tasteRow.AddSuffix(&resetTasteBtn.Widget)
	h.wallTasteRow = tasteRow
	favGrp.Add(&tasteRow.Widget)
	page.Add(favGrp)

	// Feeds & Schedule group (P12).
	feedGrp := adw.NewPreferencesGroup()
	feedGrp.SetTitle(escMarkup(state.Tr("wall.feedsSchedule", "Feeds & Schedule")))

	feedCtrlRow := adw.NewActionRow()
	feedCtrlRow.SetTitle(escMarkup(state.Tr("wall.feedsAndScheduleSection", "Feeds & Schedule")))
	feedBtns := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	feedBtns.SetValign(gtk.AlignCenterValue)

	addFeedBtn := gtk.NewButtonWithLabel(state.Tr("wall.tile.addEllipsis", "Add…"))
	addFeedBtn.AddCssClass("suggested-action")
	h.onAddFeed = func(_ gtk.Button) { h.promptAddWallFeed() }
	addFeedBtn.ConnectClicked(&h.onAddFeed)

	fetchBtn := gtk.NewButtonWithLabel(state.Tr("wall.fetchNow", "Fetch Now"))
	h.onFetchFeedsNow = func(_ gtk.Button) { h.fetchWallFeedsNow() }
	fetchBtn.ConnectClicked(&h.onFetchFeedsNow)

	feedBtns.Append(&addFeedBtn.Widget)
	feedBtns.Append(&fetchBtn.Widget)
	feedCtrlRow.AddSuffix(&feedBtns.Widget)
	feedGrp.Add(&feedCtrlRow.Widget)

	timerRow := adw.NewActionRow()
	timerRow.SetTitle(state.Tr("wall.systemdTimerTitle", "Systemd User Schedule Timer"))
	timerBtn := gtk.NewButtonWithLabel(state.Tr("wall.installTimer", "Install Timer"))
	timerBtn.SetValign(gtk.AlignCenterValue)
	h.onToggleWallTimer = func(_ gtk.Button) { h.toggleWallFeedSystemdTimer() }
	timerBtn.ConnectClicked(&h.onToggleWallTimer)
	timerRow.AddSuffix(&timerBtn.Widget)
	h.wallTimerRow = timerRow
	h.wallTimerBtn = timerBtn
	feedGrp.Add(&timerRow.Widget)

	feedsBox := gtk.NewListBox()
	feedsBox.AddCssClass("boxed-list")
	feedsBox.SetSelectionMode(gtk.SelectionNoneValue)
	feedsBox.SetActivateOnSingleClick(true)
	h.onFeedRowAct = func(_ gtk.ListBox, rowPtr uintptr) {
		if rowPtr == 0 || h.app.WallFeeds == nil {
			return
		}
		row := gtk.ListBoxRowNewFromInternalPtr(rowPtr)
		if row == nil {
			return
		}
		idx := int(row.GetIndex())
		if idx < 0 || idx >= len(h.wallFeedIDs) {
			return
		}
		id := h.wallFeedIDs[idx]
		h.mw.ConfirmDestructive(
			state.Tr("wall.removeFeed", "Remove Feed?"),
			id,
			state.Tr("wall.removeFeed", "Remove"),
			func() {
				if err := h.app.WallFeeds.Remove(id); err != nil {
					h.mw.ShowToast(err.Error())
					return
				}
				h.Refresh()
			},
		)
	}
	feedsBox.ConnectRowActivated(&h.onFeedRowAct)
	h.wallFeedsBox = feedsBox
	feedGrp.Add(&feedsBox.Widget)
	page.Add(feedGrp)

	dlg.Add(page)
}

func (h *PreferencesDialogHolder) promptAddWallFeed() {
	if h.addFeedDlg == nil {
		dlg := adw.NewAlertDialog(state.Tr("wall.feedsSchedule", "Feeds & Schedule"), state.Tr("wall.queryOrURLPrompt", "Enter a topic keyword or channel URL:"))
		box := gtk.NewBox(gtk.OrientationVerticalValue, SpaceSM)
		nameEnt := gtk.NewEntry()
		nameEnt.SetPlaceholderText(state.Tr("wall.feedsSchedule", "Feed name"))
		queryEnt := gtk.NewEntry()
		queryEnt.SetPlaceholderText(state.Tr("wall.queryOrURL", "Keyword or https:// channel URL"))
		modeDrop := gtk.NewDropDown(gtk.NewStringList([]string{
			state.Tr("wall.feed.streamLive", "Stream Live"),
			state.Tr("wall.feed.offlineNightly", "Offline Nightly"),
		}), nil)
		schedEnt := gtk.NewEntry()
		schedEnt.SetPlaceholderText("03:00")
		box.Append(&nameEnt.Widget)
		box.Append(&queryEnt.Widget)
		box.Append(&modeDrop.Widget)
		box.Append(&schedEnt.Widget)
		dlg.SetExtraChild(&box.Widget)
		dlg.AddResponse("cancel", state.Tr("panel.cancel", "Cancel"))
		dlg.AddResponse("save", state.Tr("wall.save", "Save"))
		dlg.SetResponseAppearance("save", adw.ResponseSuggestedValue)
		dlg.SetDefaultResponse("save")
		dlg.SetCloseResponse("cancel")
		h.addFeedNameEnt = nameEnt
		h.addFeedQueryEnt = queryEnt
		h.addFeedModeDrop = modeDrop
		h.addFeedSchedEnt = schedEnt
		h.onAddFeedResp = func(_ adw.AlertDialog, resp string) {
			if resp != "save" || h.app.WallFeeds == nil {
				return
			}
			mode := "streamLive"
			if h.addFeedModeDrop.GetSelected() == 1 {
				mode = "offlineNightly"
			}
			feed := state.WallFeedConfig{
				Name:         strings.TrimSpace(h.addFeedNameEnt.GetText()),
				QueryOrURL:   strings.TrimSpace(h.addFeedQueryEnt.GetText()),
				Mode:         mode,
				ScheduleTime: strings.TrimSpace(h.addFeedSchedEnt.GetText()),
				Enabled:      true,
			}
			if err := h.app.WallFeeds.Upsert(feed); err != nil {
				h.mw.ShowToast(err.Error())
				return
			}
			h.Refresh()
		}
		dlg.ConnectResponse(&h.onAddFeedResp)
		h.addFeedDlg = dlg
	}
	h.addFeedNameEnt.SetText("")
	h.addFeedQueryEnt.SetText("")
	h.addFeedSchedEnt.SetText("03:00")
	h.addFeedModeDrop.SetSelected(0)
	h.addFeedDlg.Present(&h.mw.Win.Widget)
}

func locateFeedFetcher() (tool string, isPlugin bool) {
	if exe := extplugin.LocateYtDlpExecutable(); exe != "" {
		return exe, true
	}
	if exe, err := exec.LookPath("yt-dlp"); err == nil && exe != "" {
		return exe, false
	}
	return "", false
}

func (h *PreferencesDialogHolder) toggleWallFeedSystemdTimer() {
	cfgHome := os.Getenv("XDG_CONFIG_HOME")
	if state.WallFeedTimerInstalled(cfgHome) {
		_ = state.RemoveWallFeedTimer(cfgHome)
		h.Refresh()
		h.mw.ShowToast(state.Tr("wall.timerRemoved", "Removed scena-wall-feeds systemd timer"))
		return
	}
	exe, err := os.Executable()
	if err != nil {
		h.mw.ShowToast(err.Error())
		return
	}
	sched := "03:00"
	if h.app.WallFeeds != nil {
		for _, f := range h.app.WallFeeds.Feeds() {
			if f.Enabled && strings.TrimSpace(f.ScheduleTime) != "" {
				sched = f.ScheduleTime
				break
			}
		}
	}
	warn, err := state.InstallWallFeedTimer(cfgHome, exe, sched)
	if err != nil {
		h.mw.ShowToast(state.Tr("wall.timerInstallFailedPrefix", "Timer install failed: ") + err.Error())
		return
	}
	h.Refresh()
	if warn != "" {
		h.mw.ShowToast(warn)
	} else {
		h.mw.ShowToast(state.Tr("wall.timerInstalled", "Enabled daily scena-wall-feeds systemd timer"))
	}
}

func (h *PreferencesDialogHolder) fetchWallFeedsNow() {
	if h.app.WallFeeds == nil {
		return
	}
	feeds := h.app.WallFeeds.Feeds()
	if len(feeds) == 0 {
		h.mw.ShowToast(state.Tr("wall.feedsEmpty", "No feed buckets configured yet."))
		return
	}
	exe, _ := locateFeedFetcher()
	if exe == "" {
		h.mw.ShowToast(state.Tr("settings.ytDlpNotInstalled", "scena-ytdlp / yt-dlp is not installed"))
		return
	}
	outDir := state.DefaultWallFeedsDir(h.app.Prefs.DataDir())
	h.mw.ShowToast(state.Tr("inspector.channelLoading", "Fetching feeds…"))
	go func() {
		okCount := 0
		failCount := 0
		totalDL := int64(0)
		for _, f := range feeds {
			if !f.Enabled {
				continue
			}
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
			res := state.RunWallFeedDownload(ctx, h.app.Kernel, h.app.WallFeeds, h.app.Favorites, f, outDir)
			cancel()
			if res.Status != "ok" {
				failCount++
			} else {
				okCount++
				totalDL += res.DownloadedCount
			}
		}
		h.app.dispatchUI(func() {
			h.Refresh()
			h.mw.ShowToast(fmt.Sprintf(state.Tr("wall.feedsFooterFormat", "%d ok · %d failed (%d item(s))"), okCount, failCount, totalDL))
		})
	}()
}

func (h *PreferencesDialogHolder) refreshVideoWallFields(snap models.Preferences) {
	if h.wallLayoutRow != nil {
		if idx := slices.Index(wallLayoutIDs, snap.WallLayout); idx >= 0 {
			h.wallLayoutRow.SetSelected(uint32(idx))
		}
	}
	if h.heatDirectorRow != nil {
		h.heatDirectorRow.SetActive(snap.HeatDirectorEnabled)
	}
	if h.wallPacingRow != nil {
		preset := snap.WallDirectorPacingPreset
		if preset == "" {
			preset = "balanced"
		}
		if idx := slices.Index(wallPacingPresetIDs, preset); idx >= 0 {
			h.wallPacingRow.SetSelected(uint32(idx))
		}
	}
	minH, maxH, cool := snap.WallMinHoldSec, snap.WallMaxHoldSec, snap.WallCooldownSec
	if minH <= 0 || maxH <= 0 {
		minH, maxH, cool = state.WallPacingDefaults(snap.WallDirectorPacingPreset)
	}
	if h.wallMinHoldScale != nil {
		h.wallMinHoldScale.SetValue(minH)
		h.wallMinHoldLbl.SetText(fmt.Sprintf("%.0fs", minH))
	}
	if h.wallMaxHoldScale != nil {
		h.wallMaxHoldScale.SetValue(maxH)
		h.wallMaxHoldLbl.SetText(fmt.Sprintf("%.0fs", maxH))
	}
	if h.wallCooldownScale != nil {
		h.wallCooldownScale.SetValue(cool)
		h.wallCooldownLbl.SetText(fmt.Sprintf("%.0fs", cool))
	}
	if h.wallPreCueRow != nil {
		h.wallPreCueRow.SetActive(h.app.Prefs.WallPreCueEnabled())
	}
	if h.wallCrossfadeRow != nil {
		h.wallCrossfadeRow.SetActive(h.app.Prefs.WallAudioCrossfadeEnabled())
	}
	if h.wallFavDirRow != nil {
		h.wallFavDirRow.SetSubtitle(escMarkup(h.app.Prefs.ResolvedWallFavoritesDir()))
	}
	if h.wallFavSummaryRow != nil {
		favN, superN := 0, 0
		if h.app.Favorites != nil {
			favN = len(h.app.Favorites.Favorites())
			superN = len(h.app.Favorites.SuperFavorites())
		}
		h.wallFavSummaryRow.SetSubtitle(fmt.Sprintf("%d / %d", favN, superN))
	}
	if h.wallTasteRow != nil {
		keepN, skipN := 0, 0
		if h.app.TasteProfile != nil {
			tp := h.app.TasteProfile.Snapshot()
			keepN, skipN = tp.KeepCount, tp.SkipCount
		}
		h.wallTasteRow.SetSubtitle(fmt.Sprintf("%d / %d", keepN, skipN))
	}
	if h.wallTimerRow != nil && h.wallTimerBtn != nil {
		cfgHome := os.Getenv("XDG_CONFIG_HOME")
		if state.WallFeedTimerInstalled(cfgHome) {
			h.wallTimerRow.SetSubtitle(state.Tr("wall.timerInstalledSubtitle", "Installed (scena-wall-feeds.timer)"))
			h.wallTimerBtn.SetLabel(state.Tr("wall.removeTimer", "Remove Timer"))
		} else {
			h.wallTimerRow.SetSubtitle(state.Tr("wall.timerNotInstalledSubtitle", "Not installed — writes ~/.config/systemd/user/scena-wall-feeds.{service,timer}"))
			h.wallTimerBtn.SetLabel(state.Tr("wall.installTimer", "Install Timer"))
		}
	}
	if h.wallFeedsBox != nil {
		clearListBoxChildren(h.wallFeedsBox)
		h.wallFeedIDs = nil
		if h.app.WallFeeds == nil {
			h.wallFeedsBox.SetVisible(false)
			return
		}
		feeds := h.app.WallFeeds.Feeds()
		if len(feeds) == 0 {
			r := adw.NewActionRow()
			r.SetTitle(state.Tr("wall.feedsEmpty", "No feed buckets configured yet."))
			h.wallFeedsBox.Append(&r.Widget)
			h.wallFeedsBox.SetVisible(true)
			return
		}
		for _, f := range feeds {
			h.wallFeedIDs = append(h.wallFeedIDs, f.ID)
			r := adw.NewActionRow()
			r.SetActivatable(true)
			r.SetTitle(f.Name)
			sub := f.QueryOrURL
			if f.ScheduleTime != "" {
				sub = sub + " · " + f.ScheduleTime
			}
			if f.LastStatus != "" {
				sub = sub + " · " + f.LastStatus
			}
			if f.DownloadedCount > 0 {
				sub = sub + fmt.Sprintf(" · %d", f.DownloadedCount)
			}
			r.SetSubtitle(sub)
			rm := gtk.NewImageFromIconName("user-trash-symbolic")
			r.AddSuffix(&rm.Widget)
			h.wallFeedsBox.Append(&r.Widget)
		}
		h.wallFeedsBox.SetVisible(true)
	}
}
