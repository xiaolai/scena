package ui

import (
	"fmt"
	"slices"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func (h *PreferencesDialogHolder) buildHistoryPrivacyGroup(page *adw.PreferencesPage) {
	// Watch History & Privacy group (P20).
	privacyGrp := adw.NewPreferencesGroup()
	privacyGrp.SetTitle(escMarkup(state.Tr("settings.historyPrivacy", "Watch History & Privacy")))

	pauseHistRow := adw.NewSwitchRow()
	pauseHistRow.SetTitle(state.Tr("settings.pauseHistory", "Pause Watch History"))
	setA11yLabel(pauseHistRow, state.Tr("settings.pauseHistory", "Pause Watch History"))
	h.pauseHistoryRow = pauseHistRow
	h.pauseHistoryNotify.watchBool(&pauseHistRow.Object, pauseHistRow.GetActive, func(on bool) {
		if h.suppressEvents || h.app.History == nil {
			return
		}
		if err := h.app.History.SetPaused(on); err != nil {
			h.mw.ShowToast(state.Tr("settings.saveFailed", "Failed to save setting: ") + err.Error())
		}
	})
	privacyGrp.Add(&pauseHistRow.Widget)

	clearHistRow := adw.NewActionRow()
	clearHistRow.SetTitle(state.Tr("settings.clearHistory", "Clear Recently Watched…"))
	clearHistBtn := gtk.NewButtonWithLabel(state.Tr("settings.clearHistoryAction", "Clear History"))
	clearHistBtn.AddCssClass("destructive-action")
	clearHistBtn.SetValign(gtk.AlignCenterValue)
	setA11yLabel(clearHistBtn, state.Tr("settings.clearHistoryAction", "Clear History"))
	h.onClearHistory = func(_ gtk.Button) {
		if h.app.History == nil {
			return
		}
		h.mw.ConfirmDestructive(
			state.Tr("settings.clearHistoryConfirmTitle", "Clear Watch History?"),
			state.Tr("settings.clearHistoryConfirmMessage", "This removes all recently watched entries from local history."),
			state.Tr("settings.clearHistoryAction", "Clear History"),
			func() {
				if err := h.app.History.Clear(); err != nil {
					h.mw.ShowToast(err.Error())
					return
				}
				h.mw.RecentlyEnjoyed.Refresh()
				h.app.SyncSNIRecents()
				h.Refresh()
			},
		)
	}
	clearHistBtn.ConnectClicked(&h.onClearHistory)
	clearHistRow.AddSuffix(&clearHistBtn.Widget)
	h.clearHistoryRow = clearHistRow
	privacyGrp.Add(&clearHistRow.Widget)

	addHiddenRow := adw.NewActionRow()
	addHiddenRow.SetTitle(state.Tr("settings.hiddenFolders", "Hidden Folders"))
	addHiddenBtn := gtk.NewButtonWithLabel(state.Tr("action.addFolder", "Add Folder…"))
	addHiddenBtn.SetValign(gtk.AlignCenterValue)
	setA11yLabel(addHiddenBtn, state.Tr("settings.hiddenFolders", "Hidden Folders"))
	h.onAddHiddenFolder = func(_ gtk.Button) {
		if h.app.History == nil {
			return
		}
		fd := gtk.NewFileDialog()
		fd.SetTitle(state.Tr("settings.hiddenFolders", "Select Hidden Folder"))
		cb, token := registerAsyncCallback(func(resPtr uintptr) {
			f, err := fd.SelectFolderFinish(wrapAsyncResult(resPtr))
			if err != nil || f == nil {
				return
			}
			folder := f.GetPath()
			if folder == "" {
				return
			}
			if err := h.app.History.AddHiddenFolder(folder); err != nil {
				h.mw.ShowToast(err.Error())
				return
			}
			h.Refresh()
			h.mw.RecentlyEnjoyed.Refresh()
		})
		fd.SelectFolder(&h.mw.Win.Window, nil, cb, token)
	}
	addHiddenBtn.ConnectClicked(&h.onAddHiddenFolder)
	addHiddenRow.AddSuffix(&addHiddenBtn.Widget)
	privacyGrp.Add(&addHiddenRow.Widget)
	h.addHiddenFolderRow = addHiddenRow

	hiddenBox := gtk.NewListBox()
	hiddenBox.AddCssClass("boxed-list")
	hiddenBox.SetSelectionMode(gtk.SelectionNoneValue)
	hiddenBox.SetActivateOnSingleClick(true)
	h.onHiddenFolderRem = func(_ gtk.ListBox, rowPtr uintptr) {
		if rowPtr == 0 || h.app.History == nil {
			return
		}
		row := gtk.ListBoxRowNewFromInternalPtr(rowPtr)
		if row == nil {
			return
		}
		idx := int(row.GetIndex())
		if idx < 0 || idx >= len(h.hiddenFolderPaths) {
			return
		}
		target := h.hiddenFolderPaths[idx]
		h.mw.ConfirmDestructive(
			state.Tr("library.removeSource", "Remove Hidden Folder?"),
			target,
			state.Tr("library.removeSource", "Remove"),
			func() {
				if err := h.app.History.RemoveHiddenFolder(target); err != nil {
					h.mw.ShowToast(err.Error())
					return
				}
				h.Refresh()
				h.mw.RecentlyEnjoyed.Refresh()
			},
		)
	}
	hiddenBox.ConnectRowActivated(&h.onHiddenFolderRem)
	privacyGrp.Add(&hiddenBox.Widget)
	h.hiddenFolderRowsBox = hiddenBox
	page.Add(privacyGrp)
}

func (h *PreferencesDialogHolder) buildPlaybackPage(dlg *adw.PreferencesDialog) {
	page := adw.NewPreferencesPage()
	page.SetTitle(state.Tr("settings.tab.playback", "Playback"))
	page.SetIconName("media-playback-start-symbolic")
	h.pagesByName["playback"] = page

	playGrp := adw.NewPreferencesGroup()
	playGrp.SetTitle(state.Tr("nav.nowPlaying", "Cinema Player"))

	autoNextRow := adw.NewSwitchRow()
	autoNextRow.SetTitle(state.Tr("settings.autoNextEpisode", "Auto-Next Episode"))
	autoNextRow.SetSubtitle(state.Tr("settings.autoNextEpisodeDesc", "Advance automatically when an episode finishes"))
	setA11yLabel(autoNextRow, state.Tr("settings.autoNextEpisode", "Auto-Next Episode"))
	h.autoNextRow = autoNextRow
	h.autoNextNotify.watchBool(&autoNextRow.Object, autoNextRow.GetActive, func(v bool) {
		if h.suppressEvents {
			return
		}
		if err := h.app.Prefs.Update(func(p *models.Preferences) { p.AutoNextEpisode = v }); err != nil {
			h.mw.ShowToast(state.Tr("settings.saveAutoNextFailedPrefix", "Failed to save auto-next: ") + err.Error())
		}
	})
	playGrp.Add(&autoNextRow.Widget)

	loopRow := adw.NewSwitchRow()
	loopRow.SetTitle(state.Tr("action.loop", "Loop Active Media"))
	setA11yLabel(loopRow, state.Tr("action.loop", "Loop Active Media"))
	h.loopRow = loopRow
	h.loopNotify.watchBool(&loopRow.Object, loopRow.GetActive, func(v bool) {
		if h.suppressEvents {
			return
		}
		if err := h.app.Prefs.Update(func(p *models.Preferences) { p.LoopEnabled = v }); err != nil {
			h.mw.ShowToast(state.Tr("settings.saveLoopFailedPrefix", "Failed to save loop setting: ") + err.Error())
			return
		}
		h.mw.Cinema.SetLoop(v)
	})
	playGrp.Add(&loopRow.Widget)

	speeds := []float64{0.75, 1.0, 1.25, 1.5, 2.0}
	speedRow := adw.NewComboRow()
	speedRow.SetTitle(state.Tr("settings.defaults", "Default Playback Speed"))
	speedRow.SetModel(gtk.NewStringList([]string{"0.75x", "1.0x", "1.25x", "1.5x", "2.0x"}))
	setA11yLabel(speedRow, state.Tr("settings.defaults", "Default Playback Speed"))
	h.speedRow = speedRow
	h.speedNotify.watchUint(&speedRow.Object, speedRow.GetSelected, func(sel uint32) {
		if h.suppressEvents {
			return
		}
		idx := int(sel)
		if idx >= 0 && idx < len(speeds) {
			sp := speeds[idx]
			if err := h.app.Prefs.Update(func(p *models.Preferences) { p.PlaybackSpeed = sp }); err != nil {
				h.mw.ShowToast(state.Tr("settings.saveSpeedFailedPrefix", "Failed to save playback speed: ") + err.Error())
				return
			}
			h.mw.Cinema.SetSpeed(sp)
		}
	})
	playGrp.Add(&speedRow.Widget)
	page.Add(playGrp)

	fitGrp := adw.NewPreferencesGroup()
	fitGrp.SetTitle(state.Tr("settings.windowAspectFit", "Fit Window to Video Aspect"))
	fitGrp.SetDescription(state.Tr("settings.windowAspectLockWaylandNote", "Aspect lock applies best-effort on Wayland compositors that restrict client window sizing."))

	windowFitRow := adw.NewComboRow()
	windowFitRow.SetTitle(state.Tr("settings.windowAspectFit", "Fit Window to Video Aspect"))
	windowFitRow.SetSubtitle(state.Tr("settings.windowAspectFitDesc", "Automatically adapt the player window to match the active video aspect ratio."))
	windowFitRow.SetModel(gtk.NewStringList([]string{
		formatFitModeLabel(windowFitModeOff),
		formatFitModeLabel(windowFitModeOnVideoStart),
		formatFitModeLabel(windowFitModeFitAndLock),
	}))
	setA11yLabel(windowFitRow, state.Tr("settings.windowAspectFit", "Fit Window to Video Aspect"))
	h.windowFitRow = windowFitRow
	h.windowFitNotify.watchUint(&windowFitRow.Object, windowFitRow.GetSelected, func(sel uint32) {
		if h.suppressEvents || int(sel) >= len(windowFitModeIDs) {
			return
		}
		mode := windowFitModeIDs[sel]
		if err := h.app.Prefs.Update(func(p *models.Preferences) { p.WindowAspectFitMode = mode }); err != nil {
			h.mw.ShowToast(state.Tr("settings.saveFailed", "Failed to save setting: ") + err.Error())
			return
		}
		if mode != windowFitModeOff && h.mw != nil {
			h.mw.fitCinemaWindow(coreabi.SizingPolicyPreserveArea, false, false)
		}
	})
	fitGrp.Add(&windowFitRow.Widget)

	restoreWinRow := adw.NewSwitchRow()
	restoreWinRow.SetTitle(state.Tr("settings.restoreWindowOnLeaveVideo", "Restore window size when leaving video"))
	setA11yLabel(restoreWinRow, state.Tr("settings.restoreWindowOnLeaveVideo", "Restore window size when leaving video"))
	h.restoreWindowRow = restoreWinRow
	h.restoreWindowNotify.watchBool(&restoreWinRow.Object, restoreWinRow.GetActive, func(on bool) {
		if h.suppressEvents {
			return
		}
		if err := h.app.Prefs.Update(func(p *models.Preferences) {
			v := on
			p.RestoreWindowOnLeaveVideo = &v
		}); err != nil {
			h.mw.ShowToast(state.Tr("settings.saveFailed", "Failed to save setting: ") + err.Error())
		}
	})
	fitGrp.Add(&restoreWinRow.Widget)

	autoCropRow := adw.NewSwitchRow()
	autoCropRow.SetTitle(state.Tr("settings.autoCropBlackBars", "Auto-crop black bars"))
	autoCropRow.SetSubtitle(state.Tr("settings.autoCropBlackBarsDesc", "Detect baked-in black bars and fit the window to the active picture area."))
	setA11yLabel(autoCropRow, state.Tr("settings.autoCropBlackBars", "Auto-crop black bars"))
	h.autoCropRow = autoCropRow
	h.autoCropNotify.watchBool(&autoCropRow.Object, autoCropRow.GetActive, func(on bool) {
		if h.suppressEvents {
			return
		}
		if err := h.app.Prefs.Update(func(p *models.Preferences) { p.AutoCropBlackBars = on }); err != nil {
			h.mw.ShowToast(state.Tr("settings.saveFailed", "Failed to save setting: ") + err.Error())
			return
		}
		if h.mw != nil && h.mw.Cinema != nil {
			h.mw.Cinema.SetAutoCropBlackBars(on)
		}
	})
	fitGrp.Add(&autoCropRow.Widget)
	page.Add(fitGrp)

	dspGrp := adw.NewPreferencesGroup()
	dspGrp.SetTitle(escMarkup(state.Tr("audio.dspSection", "Audio DSP & 10-Band EQ")))

	audioDevRow := adw.NewComboRow()
	audioDevRow.SetTitle(state.Tr("audio.outputDevice", "Output Device"))
	audioDevRow.SetModel(gtk.NewStringList([]string{state.Tr("audio.outputSystemDefault", "Auto (System Default)")}))
	setA11yLabel(audioDevRow, state.Tr("audio.outputDevice", "Output Device"))
	h.audioDevRow = audioDevRow
	h.audioDevNames = []string{"auto"}
	h.audioDevNotify.watchUint(&audioDevRow.Object, audioDevRow.GetSelected, func(sel uint32) {
		if h.suppressEvents || int(sel) >= len(h.audioDevNames) {
			return
		}
		name := h.audioDevNames[sel]
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.AudioDevice = name })
		if h.mw.Cinema != nil && h.mw.Cinema.player != nil {
			h.mw.Cinema.player.SetAudioDevice(name)
		}
	})
	dspGrp.Add(&audioDevRow.Widget)

	boostRow := adw.NewActionRow()
	boostRow.SetTitle(state.Tr("audio.boostLabel", "Audio Boost"))
	boostBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	boostBox.SetValign(gtk.AlignCenterValue)
	boostScale := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 100, 200, 5)
	boostScale.SetDrawValue(false)
	boostScale.SetSizeRequest(sizePrefScaleWidth, -1)
	boostScale.SetValue(100)
	boostLbl := gtk.NewLabel("100%")
	boostLbl.AddCssClass("numeric")
	boostLbl.AddCssClass("caption")
	boostLbl.SetWidthChars(5)
	h.audioBoostScale = boostScale
	h.audioBoostLbl = boostLbl
	h.onAudioBoost = func(r gtk.Range) {
		val := r.GetValue()
		h.audioBoostLbl.SetText(fmt.Sprintf("%.0f%%", val))
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.AudioBoostPct = val })
		h.mw.Cinema.ApplyAudioDSP()
	}
	boostScale.ConnectValueChanged(&h.onAudioBoost)
	boostBox.Append(&boostScale.Widget)
	boostBox.Append(&boostLbl.Widget)
	boostRow.AddSuffix(&boostBox.Widget)
	dspGrp.Add(&boostRow.Widget)

	delayRow := adw.NewActionRow()
	delayRow.SetTitle(state.Tr("audio.delay", "Audio Delay"))
	delayBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	delayBox.SetValign(gtk.AlignCenterValue)
	dMinus := gtk.NewButtonWithLabel("−50ms")
	dMinus.AddCssClass("flat")
	dLbl := gtk.NewLabel("0ms")
	dLbl.AddCssClass("numeric")
	dLbl.AddCssClass("caption")
	dLbl.SetWidthChars(7)
	dPlus := gtk.NewButtonWithLabel("+50ms")
	dPlus.AddCssClass("flat")
	h.audioDelayLbl = dLbl
	h.onAudioDelayMinus = func(_ gtk.Button) { h.adjustPrefAudioDelay(-50) }
	h.onAudioDelayPlus = func(_ gtk.Button) { h.adjustPrefAudioDelay(50) }
	dMinus.ConnectClicked(&h.onAudioDelayMinus)
	dPlus.ConnectClicked(&h.onAudioDelayPlus)
	delayBox.Append(&dMinus.Widget)
	delayBox.Append(&dLbl.Widget)
	delayBox.Append(&dPlus.Widget)
	delayRow.AddSuffix(&delayBox.Widget)
	dspGrp.Add(&delayRow.Widget)

	eqEnableRow := adw.NewSwitchRow()
	eqEnableRow.SetTitle(state.Tr("audio.eqEnable", "Enable Equalizer"))
	setA11yLabel(eqEnableRow, state.Tr("audio.eqEnable", "Enable Equalizer"))
	h.eqEnableRow = eqEnableRow
	h.eqEnableNotify.watchBool(&eqEnableRow.Object, eqEnableRow.GetActive, func(v bool) {
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.AudioEQEnabled = v })
		h.mw.Cinema.ApplyAudioDSP()
	})
	dspGrp.Add(&eqEnableRow.Widget)

	eqPresetRow := adw.NewComboRow()
	eqPresetRow.SetTitle(state.Tr("audio.eqPreset", "EQ Preset"))
	eqPresetRow.SetModel(gtk.NewStringList([]string{
		state.Tr("audio.eqPreset.flat", "Flat"),
		state.Tr("audio.eqPreset.dialogue", "Dialogue"),
		state.Tr("audio.eqPreset.cinema", "Cinema"),
		state.Tr("audio.eqPreset.music", "Music"),
		state.Tr("audio.eqPreset.bassBoost", "Bass Boost"),
		state.Tr("audio.eqPreset.trebleLift", "Treble Lift"),
		state.Tr("audio.eqPreset.lateNight", "Late Night"),
		state.Tr("audio.eqPreset.custom", "Custom"),
	}))
	setA11yLabel(eqPresetRow, state.Tr("audio.eqPreset", "EQ Preset"))
	h.eqPresetRow = eqPresetRow
	h.eqPresetNotify.watchUint(&eqPresetRow.Object, eqPresetRow.GetSelected, func(sel uint32) {
		if h.suppressEvents || int(sel) >= len(eqPresetIDs) {
			return
		}
		preset := eqPresetIDs[sel]
		if preset == "custom" {
			_ = h.app.Prefs.Update(func(p *models.Preferences) {
				p.AudioEQPreset = "custom"
				p.AudioEQEnabled = true
			})
			h.mw.Cinema.ApplyAudioDSP()
			return
		}
		bands := mpv.EQPresetBands(preset)
		_ = h.app.Prefs.Update(func(p *models.Preferences) {
			p.AudioEQEnabled = preset != "flat"
			p.AudioEQPreset = preset
			p.AudioEQBands = bands
		})
		h.syncPrefEQSliders(bands)
		h.mw.Cinema.ApplyAudioDSP()
	})
	dspGrp.Add(&eqPresetRow.Widget)

	eqGrid := gtk.NewGrid()
	eqGrid.SetColumnHomogeneous(true)
	eqGrid.SetColumnSpacing(spacingTight)
	eqGrid.SetMarginTop(SpaceXS)
	eqGrid.SetMarginBottom(SpaceXS)
	eqGrid.SetMarginStart(SpaceXS)
	eqGrid.SetMarginEnd(SpaceXS)
	eqGrid.SetHexpand(true)
	h.buildPrefEQBand(0, eqGrid)
	h.buildPrefEQBand(1, eqGrid)
	h.buildPrefEQBand(2, eqGrid)
	h.buildPrefEQBand(3, eqGrid)
	h.buildPrefEQBand(4, eqGrid)
	h.buildPrefEQBand(5, eqGrid)
	h.buildPrefEQBand(6, eqGrid)
	h.buildPrefEQBand(7, eqGrid)
	h.buildPrefEQBand(8, eqGrid)
	h.buildPrefEQBand(9, eqGrid)
	dspGrp.Add(&eqGrid.Widget)
	page.Add(dspGrp)

	subGrp := adw.NewPreferencesGroup()
	subGrp.SetTitle(state.Tr("subtitle.settingsSection", "Subtitle Studio"))

	subFontRow := adw.NewComboRow()
	subFontRow.SetTitle(state.Tr("subtitle.fontFamily", "Font Family"))
	subFontRow.SetModel(gtk.NewStringList(subFontFamilies))
	setA11yLabel(subFontRow, state.Tr("subtitle.fontFamily", "Font Family"))
	h.subFontRow = subFontRow
	h.subFontNotify.watchUint(&subFontRow.Object, subFontRow.GetSelected, func(sel uint32) {
		if h.suppressEvents || int(sel) >= len(subFontFamilies) {
			return
		}
		f := subFontFamilies[sel]
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.SubtitleFontFamily = f })
		h.mw.Cinema.ApplySubtitleStyle()
	})
	subGrp.Add(&subFontRow.Widget)

	subWeightRow := adw.NewComboRow()
	subWeightRow.SetTitle(state.Tr("subtitle.fontWeight", "Font Weight"))
	subWeightRow.SetModel(gtk.NewStringList([]string{
		state.Tr("subtitle.weightRegular", "Regular"),
		state.Tr("subtitle.weightMedium", "Medium"),
		state.Tr("subtitle.weightBold", "Bold"),
	}))
	setA11yLabel(subWeightRow, state.Tr("subtitle.fontWeight", "Font Weight"))
	h.subWeightRow = subWeightRow
	h.subWeightNotify.watchUint(&subWeightRow.Object, subWeightRow.GetSelected, func(sel uint32) {
		if h.suppressEvents || int(sel) >= len(subWeights) {
			return
		}
		w := subWeights[sel]
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.SubtitleWeight = w })
		h.mw.Cinema.ApplySubtitleStyle()
	})
	subGrp.Add(&subWeightRow.Widget)

	subColorRow := adw.NewComboRow()
	subColorRow.SetTitle(state.Tr("subtitle.colorLabel", "Text Color"))
	subColorRow.SetModel(gtk.NewStringList([]string{
		state.Tr("subtitle.colorWhite", "White"),
		state.Tr("subtitle.colorYellow", "Yellow"),
		state.Tr("subtitle.colorCyan", "Cyan"),
		state.Tr("subtitle.colorAmber", "Amber"),
	}))
	setA11yLabel(subColorRow, state.Tr("subtitle.colorLabel", "Text Color"))
	h.subColorRow = subColorRow
	h.subColorNotify.watchUint(&subColorRow.Object, subColorRow.GetSelected, func(sel uint32) {
		if h.suppressEvents || int(sel) >= len(subColors) {
			return
		}
		col := subColors[sel]
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.SubtitleColor = col })
		h.mw.Cinema.ApplySubtitleStyle()
	})
	subGrp.Add(&subColorRow.Widget)

	subBackdropRow := adw.NewComboRow()
	subBackdropRow.SetTitle(state.Tr("subtitle.backdrop", "Backdrop Style"))
	subBackdropRow.SetModel(gtk.NewStringList([]string{
		state.Tr("subtitle.bgDarkPill", "Dark Pill"),
		state.Tr("subtitle.bgSoftBox", "Soft Box"),
		state.Tr("subtitle.bgOutline", "Outline"),
		state.Tr("subtitle.bgNone", "None"),
	}))
	setA11yLabel(subBackdropRow, state.Tr("subtitle.backdrop", "Backdrop Style"))
	h.subBackdropRow = subBackdropRow
	h.subBackdropNotify.watchUint(&subBackdropRow.Object, subBackdropRow.GetSelected, func(sel uint32) {
		if h.suppressEvents || int(sel) >= len(subBackdrops) {
			return
		}
		bg := subBackdrops[sel]
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.SubtitleBackdrop = bg })
		h.mw.Cinema.ApplySubtitleStyle()
	})
	subGrp.Add(&subBackdropRow.Widget)

	subScales := []float64{0.85, 1.0, 1.2, 1.4}
	subScaleRow := adw.NewComboRow()
	subScaleRow.SetTitle(state.Tr("subtitle.sizeLabel", "Subtitle Scale"))
	subScaleRow.SetModel(gtk.NewStringList([]string{"85%", "100%", "120%", "140%"}))
	setA11yLabel(subScaleRow, state.Tr("subtitle.sizeLabel", "Subtitle Scale"))
	h.subScaleRow = subScaleRow
	h.subScaleNotify.watchUint(&subScaleRow.Object, subScaleRow.GetSelected, func(sel uint32) {
		if h.suppressEvents || int(sel) >= len(subScales) {
			return
		}
		sc := subScales[sel]
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.SubtitleFontScale = sc })
		h.mw.Cinema.ApplySubtitleStyle()
	})
	subGrp.Add(&subScaleRow.Widget)

	posRow := adw.NewActionRow()
	posRow.SetTitle(state.Tr("subtitle.verticalPosition", "Vertical Position"))
	posBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	posBox.SetValign(gtk.AlignCenterValue)
	posScale := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 0, 40, 2)
	posScale.SetDrawValue(false)
	posScale.SetSizeRequest(sizePrefScaleWidth, -1)
	posLbl := gtk.NewLabel("0%")
	posLbl.AddCssClass("numeric")
	posLbl.AddCssClass("caption")
	posLbl.SetWidthChars(4)
	h.subPosScale = posScale
	h.subPosLbl = posLbl
	h.onSubPos = func(r gtk.Range) {
		val := r.GetValue()
		h.subPosLbl.SetText(fmt.Sprintf("%.0f%%", val))
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.SubtitlePosPercent = val })
		h.mw.Cinema.ApplySubtitleStyle()
	}
	posScale.ConnectValueChanged(&h.onSubPos)
	posBox.Append(&posScale.Widget)
	posBox.Append(&posLbl.Widget)
	posRow.AddSuffix(&posBox.Widget)
	subGrp.Add(&posRow.Widget)

	margRow := adw.NewActionRow()
	margRow.SetTitle(state.Tr("subtitle.verticalMargin", "Vertical Margin"))
	margBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	margBox.SetValign(gtk.AlignCenterValue)
	margScale := gtk.NewScaleWithRange(gtk.OrientationHorizontalValue, 4, 96, 2)
	margScale.SetDrawValue(false)
	margScale.SetSizeRequest(sizePrefScaleWidth, -1)
	margScale.SetValue(18)
	margLbl := gtk.NewLabel("18px")
	margLbl.AddCssClass("numeric")
	margLbl.AddCssClass("caption")
	margLbl.SetWidthChars(5)
	h.subMarginScale = margScale
	h.subMarginLbl = margLbl
	h.onSubMargin = func(r gtk.Range) {
		val := int(r.GetValue())
		h.subMarginLbl.SetText(fmt.Sprintf("%dpx", val))
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.SubtitleMarginPx = val })
		h.mw.Cinema.ApplySubtitleStyle()
	}
	margScale.ConnectValueChanged(&h.onSubMargin)
	margBox.Append(&margScale.Widget)
	margBox.Append(&margLbl.Widget)
	margRow.AddSuffix(&margBox.Widget)
	subGrp.Add(&margRow.Widget)

	sub2TopRow := adw.NewSwitchRow()
	sub2TopRow.SetTitle(state.Tr("subtitle.secondaryTopAnchored", "Anchor secondary subtitles at top"))
	setA11yLabel(sub2TopRow, state.Tr("subtitle.secondaryTopAnchored", "Anchor secondary subtitles at top"))
	h.sub2TopRow = sub2TopRow
	h.sub2TopNotify.watchBool(&sub2TopRow.Object, sub2TopRow.GetActive, func(on bool) {
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.SecondarySubtitleTopAnchored = on })
		h.mw.Cinema.ApplySubtitleStyle()
	})
	subGrp.Add(&sub2TopRow.Widget)

	shotSubsRow := adw.NewSwitchRow()
	shotSubsRow.SetTitle(state.Tr("screenshot.includeSubtitles", "Include subtitles in screenshots"))
	setA11yLabel(shotSubsRow, state.Tr("screenshot.includeSubtitles", "Include subtitles in screenshots"))
	h.screenshotSubsRow = shotSubsRow
	h.screenshotSubNotify.watchBool(&shotSubsRow.Object, shotSubsRow.GetActive, func(on bool) {
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) { p.ScreenshotIncludeSubtitles = on })
	})
	subGrp.Add(&shotSubsRow.Widget)

	page.Add(subGrp)

	dlg.Add(page)
}

func (h *PreferencesDialogHolder) buildPrefEQBand(idx int, grid *gtk.Grid) {
	col := gtk.NewBox(gtk.OrientationVerticalValue, 2)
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
	h.eqBands[bandIdx].scale = scl
	h.eqBands[bandIdx].dbLbl = dbLbl
	h.eqBands[bandIdx].onChanged = func(r gtk.Range) {
		val := r.GetValue()
		h.eqBands[bandIdx].dbLbl.SetText(fmt.Sprintf("%+.0f", val))
		if h.suppressEvents {
			return
		}
		_ = h.app.Prefs.Update(func(p *models.Preferences) {
			p.AudioEQEnabled = true
			p.AudioEQPreset = "custom"
			p.AudioEQBands[bandIdx] = val
		})
		if h.eqPresetRow != nil {
			if ci := slices.Index(eqPresetIDs, "custom"); ci >= 0 {
				h.suppressEvents = true
				h.eqPresetRow.SetSelected(uint32(ci))
				h.suppressEvents = false
			}
		}
		h.mw.Cinema.ApplyAudioDSP()
	}
	scl.ConnectValueChanged(&h.eqBands[bandIdx].onChanged)
	col.Append(&dbLbl.Widget)
	col.Append(&scl.Widget)
	col.Append(&hzLbl.Widget)
	grid.Attach(&col.Widget, int32(idx), 0, 1, 1)
}

func (h *PreferencesDialogHolder) syncPrefEQSliders(bands [10]float64) {
	prev := h.suppressEvents
	h.suppressEvents = true
	for i := 0; i < 10; i++ {
		if h.eqBands[i].scale != nil {
			h.eqBands[i].scale.SetValue(bands[i])
			h.eqBands[i].dbLbl.SetText(fmt.Sprintf("%+.0f", bands[i]))
		}
	}
	h.suppressEvents = prev
}

func (h *PreferencesDialogHolder) adjustPrefAudioDelay(deltaMS int) {
	next := 0
	_ = h.app.Prefs.Update(func(p *models.Preferences) {
		p.AudioDelayMS += deltaMS
		if p.AudioDelayMS < -5000 {
			p.AudioDelayMS = -5000
		}
		if p.AudioDelayMS > 5000 {
			p.AudioDelayMS = 5000
		}
		next = p.AudioDelayMS
	})
	if h.mw.Cinema != nil && h.mw.Cinema.player != nil {
		h.mw.Cinema.player.SetAudioDelay(float64(next) / 1000.0)
	}
	if h.audioDelayLbl != nil {
		h.audioDelayLbl.SetText(formatAudioDelayLabel(next))
	}
}
