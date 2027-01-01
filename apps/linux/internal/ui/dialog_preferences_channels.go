package ui

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"slices"
	"strings"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

type channelConfigDialog struct {
	dlg          *adw.Dialog
	h            *PreferencesDialogHolder
	target       models.ChannelInfo
	badgeBox     *gtk.Box
	regionRow    *adw.ComboRow
	regionIDs    []string
	isoRow       *adw.SwitchRow
	uaRow        *adw.EntryRow
	pinRow       *adw.SwitchRow
	secretRow    *adw.SwitchRow
	removeRow    *adw.ActionRow
	suppress     bool

	regionNotify notifySlot
	isoNotify    notifySlot
	pinNotify    notifySlot
	secretNotify notifySlot
	onUAApply    func(adw.EntryRow)
	onMoveUp     func(gtk.Button)
	onMoveDown   func(gtk.Button)
	onSignOut    func(gtk.Button)
	onRemove     func(gtk.Button)
}

func formatFolderCount(count int) string {
	if count == 1 {
		return state.Tr("settings.folderCountOne", "1 folder")
	}
	return fmt.Sprintf(state.Tr("settings.folderCountOther", "%d folders"), count)
}

func newChannelPrefRow(h *PreferencesDialogHolder, ch models.ChannelInfo) *channelPrefRow {
	hosts := strings.ToLower(strings.Join(ch.Descriptor.AllowedHosts, " "))
	cr := &channelPrefRow{
		pluginID:   ch.PluginID(),
		name:       strings.ToLower(ch.Name()),
		category:   ch.Category,
		hostsLower: hosts,
		isCustom:   ch.IsCustom,
	}

	// Clean single-line AdwActionRow — ZERO triple-chevron AdwExpanderRow bug!
	row := adw.NewActionRow()
	row.SetTitle(ch.Name())
	row.SetSubtitle(fmt.Sprintf("%s · %s", primaryChannelHost(ch), localizedCategoryLabel(ch.Category)))
	badge := newChannelBadgeWidget(ch, 34, 18)
	row.AddPrefix(&badge.Widget)

	kindBadge := gtk.NewLabel(state.Tr("plugins.badgeBuiltIn", "Built-in"))
	if ch.IsCustom {
		kindBadge.SetText(state.Tr("channels.categoryCustom", "Custom"))
		kindBadge.AddCssClass("scena-badge-custom")
	} else {
		kindBadge.AddCssClass("scena-badge-builtin")
	}
	kindBadge.SetValign(gtk.AlignCenterValue)
	row.AddSuffix(&kindBadge.Widget)

	sw := gtk.NewSwitch()
	sw.SetValign(gtk.AlignCenterValue)
	sw.SetTooltipText(state.Tr("a11y.channelToggle", "Show in Sidebar"))
	setA11yLabel(sw, state.Tr("a11y.channelToggle", "Show in Sidebar")+" "+ch.Name())
	cr.enabledSwitch = sw
	cr.enabledNotify.watchBool(&sw.Object, sw.GetActive, func(active bool) {
		if h.suppressEvents {
			return
		}
		if h.app.ChannelsState != nil {
			_ = h.app.ChannelsState.SetChannelEnabled(cr.pluginID, active)
		}
		_ = h.app.Prefs.SetChannelEnabled(cr.pluginID, active)
		h.mw.RebuildSidebar()
	})
	row.AddSuffix(&sw.Widget)

	cfgBtn := gtk.NewButtonWithLabel(state.Tr("plugins.configureEllipsis", "Configure…"))
	cfgBtn.SetValign(gtk.AlignCenterValue)
	setA11yLabel(cfgBtn, state.Tr("plugins.configure", "Configure Channel")+" "+ch.Name())
	cr.onConfigure = func(_ gtk.Button) {
		if latest := h.app.Catalog.FindByPluginID(cr.pluginID); latest != nil {
			h.openChannelConfig(*latest)
		}
	}
	cfgBtn.ConnectClicked(&cr.onConfigure)
	row.AddSuffix(&cfgBtn.Widget)

	cr.row = row
	return cr
}

func (h *PreferencesDialogHolder) rebuildChannelRows() {
	if h.chanListBox == nil {
		return
	}
	if h.channelRowCache == nil {
		h.channelRowCache = map[string]*channelPrefRow{}
	}
	// Take a temporary ref on previously cached rows so GTK does not finalize widgets during live reorder.
	prevRefs := make([]*channelPrefRow, 0, len(h.channelRowCache))
	for _, cr := range h.channelRowCache {
		cr.row.Ref()
		prevRefs = append(prevRefs, cr)
	}
	clearListBoxChildren(h.chanListBox)

	ordered := h.app.Catalog.Channels
	if h.app.ChannelsState != nil {
		ordered = h.app.Catalog.OrderedChannels(h.app.ChannelsState.Snapshot().ChannelOrder)
	}
	h.channelRows = make([]*channelPrefRow, 0, len(ordered))
	live := map[string]bool{}
	for _, ch := range ordered {
		pid := ch.PluginID()
		live[pid] = true
		cr, ok := h.channelRowCache[pid]
		if !ok {
			cr = newChannelPrefRow(h, ch)
			h.channelRowCache[pid] = cr
		} else {
			cr.row.SetTitle(ch.Name())
			cr.row.SetSubtitle(fmt.Sprintf("%s · %s", primaryChannelHost(ch), localizedCategoryLabel(ch.Category)))
		}
		h.channelRows = append(h.channelRows, cr)
		h.chanListBox.Append(&cr.row.Widget)
	}
	for _, cr := range prevRefs {
		cr.row.Unref()
	}
	for pid := range h.channelRowCache {
		if !live[pid] {
			delete(h.channelRowCache, pid)
		}
	}
	if h.chanFilterGrp != nil {
		h.chanFilterGrp.SetTitle(fmt.Sprintf(state.Tr("settings.channelsValidatedFormat", "Streaming Channels (%d validated)"), len(ordered)))
	}
}

func (h *PreferencesDialogHolder) openChannelConfig(ch models.ChannelInfo) {
	if h.chanCfgDlg == nil {
		h.chanCfgDlg = newChannelConfigDialog(h)
	}
	h.chanCfgDlg.populate(ch)
	h.chanCfgDlg.dlg.Present(&h.mw.Win.Widget)
}

func newChannelConfigDialog(h *PreferencesDialogHolder) *channelConfigDialog {
	d := &channelConfigDialog{h: h}
	dlg := adw.NewDialog()
	dlg.SetTitle(state.Tr("plugins.configure", "Configure Channel"))
	dlg.SetContentWidth(500)
	dlg.SetContentHeight(540)
	d.dlg = dlg

	tv := adw.NewToolbarView()
	hb := adw.NewHeaderBar()
	tv.AddTopBar(&hb.Widget)

	page := adw.NewPreferencesPage()

	headerGrp := adw.NewPreferencesGroup()
	badgeBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceMD)
	badgeBox.SetHalign(gtk.AlignCenterValue)
	d.badgeBox = badgeBox
	headerGrp.Add(&badgeBox.Widget)
	page.Add(headerGrp)

	cfgGrp := adw.NewPreferencesGroup()
	regionRow := adw.NewComboRow()
	regionRow.SetTitle(state.Tr("a11y.channelRegionPreset", "Region"))
	d.regionRow = regionRow
	d.regionNotify.watchUint(&regionRow.Object, regionRow.GetSelected, func(sel uint32) {
		if d.suppress || int(sel) >= len(d.regionIDs) {
			return
		}
		rid := d.regionIDs[sel]
		_ = d.h.app.Prefs.SetSelectedRegion(d.target.PluginID(), rid)
		d.h.mw.WebChannel.RebindActiveIfMatches(d.target.PluginID())
	})
	cfgGrp.Add(&regionRow.Widget)

	isoRow := adw.NewSwitchRow()
	isoRow.SetTitle(state.Tr("a11y.channelIsolateToggle", "Use isolated profile"))
	d.isoRow = isoRow
	d.isoNotify.watchBool(&isoRow.Object, isoRow.GetActive, func(active bool) {
		if d.suppress {
			return
		}
		_ = d.h.app.Prefs.SetChannelIsolated(d.target.PluginID(), active)
		d.h.mw.WebChannel.RebindActiveIfMatches(d.target.PluginID())
	})
	cfgGrp.Add(&isoRow.Widget)

	uaRow := adw.NewEntryRow()
	uaRow.SetTitle(state.Tr("webChannel.userAgent", "User-Agent"))
	uaRow.SetShowApplyButton(true)
	d.uaRow = uaRow
	d.onUAApply = func(r adw.EntryRow) {
		_ = d.h.app.Prefs.SetCustomUserAgent(d.target.PluginID(), r.GetText())
		d.h.mw.WebChannel.RebindActiveIfMatches(d.target.PluginID())
		d.h.mw.ShowToast(state.Tr("common.saved", "Saved"))
	}
	uaRow.ConnectApply(&d.onUAApply)
	cfgGrp.Add(&uaRow.Widget)

	pinRow := adw.NewSwitchRow()
	pinRow.SetTitle(state.Tr("channels.pin", "Pin to sidebar"))
	d.pinRow = pinRow
	d.pinNotify.watchBool(&pinRow.Object, pinRow.GetActive, func(pinned bool) {
		if d.suppress || d.h.app.ChannelsState == nil {
			return
		}
		_ = d.h.app.ChannelsState.SetChannelPinned(d.target.PluginID(), pinned)
		d.h.mw.RebuildSidebar()
	})
	cfgGrp.Add(&pinRow.Widget)

	secretRow := adw.NewSwitchRow()
	secretRow.SetTitle(state.Tr("a11y.channelSecretToggle", "Secret channel"))
	d.secretRow = secretRow
	d.secretNotify.watchBool(&secretRow.Object, secretRow.GetActive, func(secret bool) {
		if d.suppress {
			return
		}
		if d.h.app.ChannelsState != nil {
			_ = d.h.app.ChannelsState.SetChannelSecret(d.target.PluginID(), secret)
		}
		_ = d.h.app.Prefs.SetChannelSecret(d.target.PluginID(), secret)
		d.h.mw.WebChannel.RebindActiveIfMatches(d.target.PluginID())
		d.h.mw.RebuildSidebar()
	})
	cfgGrp.Add(&secretRow.Widget)
	page.Add(cfgGrp)

	orderGrp := adw.NewPreferencesGroup()
	moveRow := adw.NewActionRow()
	moveRow.SetTitle(escMarkup(state.Tr("channels.order", "Order")))
	moveBtns := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	moveBtns.SetValign(gtk.AlignCenterValue)

	upBtn := gtk.NewButtonWithLabel(state.Tr("channels.moveUp", "Move Up"))
	upBtn.SetIconName("go-up-symbolic")
	d.onMoveUp = func(_ gtk.Button) {
		if d.h.app.ChannelsState == nil {
			return
		}
		_ = d.h.app.ChannelsState.MoveChannel(d.target.PluginID(), -1, d.h.app.Catalog.AllIDs())
		d.h.mw.RebuildSidebar()
		d.h.Refresh()
	}
	upBtn.ConnectClicked(&d.onMoveUp)

	dnBtn := gtk.NewButtonWithLabel(state.Tr("channels.moveDown", "Move Down"))
	dnBtn.SetIconName("go-down-symbolic")
	d.onMoveDown = func(_ gtk.Button) {
		if d.h.app.ChannelsState == nil {
			return
		}
		_ = d.h.app.ChannelsState.MoveChannel(d.target.PluginID(), 1, d.h.app.Catalog.AllIDs())
		d.h.mw.RebuildSidebar()
		d.h.Refresh()
	}
	dnBtn.ConnectClicked(&d.onMoveDown)

	moveBtns.Append(&upBtn.Widget)
	moveBtns.Append(&dnBtn.Widget)
	moveRow.AddSuffix(&moveBtns.Widget)
	orderGrp.Add(&moveRow.Widget)

	signOutRow := adw.NewActionRow()
	signOutRow.SetTitle(escMarkup(state.Tr("settings.clearChannelSession", "Sign Out / Clear Session")))
	soBtn := gtk.NewButtonWithLabel(state.Tr("webChannel.signOutShort", "Sign Out"))
	soBtn.SetValign(gtk.AlignCenterValue)
	d.onSignOut = func(_ gtk.Button) {
		target := d.target
		d.h.mw.OpenChannelAtURL(target.Slug, d.h.mw.WebChannel.effectiveHomeURL(target))
		d.h.mw.WebChannel.ConfirmClearChannelSession()
	}
	soBtn.ConnectClicked(&d.onSignOut)
	signOutRow.AddSuffix(&soBtn.Widget)
	orderGrp.Add(&signOutRow.Widget)

	removeRow := adw.NewActionRow()
	removeRow.SetTitle(state.Tr("plugins.remove", "Remove Custom Channel"))
	rmBtn := gtk.NewButtonWithLabel(state.Tr("plugins.remove", "Remove"))
	rmBtn.AddCssClass("destructive-action")
	rmBtn.SetValign(gtk.AlignCenterValue)
	d.onRemove = func(_ gtk.Button) {
		if d.h.app.ChannelsState == nil {
			return
		}
		pid := d.target.PluginID()
		name := d.target.Name()
		_ = d.h.app.ChannelsState.RemoveCustomChannel(pid)
		d.h.app.Catalog.SyncCustomChannels(d.h.app.ChannelsState.Snapshot().CustomChannels)
		d.dlg.Close()
		d.h.Refresh()
		d.h.mw.RebuildSidebar()
		d.h.mw.ShowToast(name)
	}
	rmBtn.ConnectClicked(&d.onRemove)
	removeRow.AddSuffix(&rmBtn.Widget)
	d.removeRow = removeRow
	orderGrp.Add(&removeRow.Widget)
	page.Add(orderGrp)

	tv.SetContent(&page.Widget)
	dlg.SetChild(&tv.Widget)
	return d
}

func (d *channelConfigDialog) populate(ch models.ChannelInfo) {
	d.suppress = true
	defer func() { d.suppress = false }()
	d.target = ch
	d.dlg.SetTitle(ch.Name())

	clearBoxChildren(d.badgeBox)
	d.badgeBox.Append(&newChannelBadgeWidget(ch, 56, 30).Widget)
	titleCol := gtk.NewBox(gtk.OrientationVerticalValue, 2)
	titleCol.SetValign(gtk.AlignCenterValue)
	tLbl := gtk.NewLabel(ch.Name())
	tLbl.AddCssClass("title-3")
	tLbl.SetXalign(0)
	sLbl := gtk.NewLabel(fmt.Sprintf("%s · %s", primaryChannelHost(ch), localizedCategoryLabel(ch.Category)))
	sLbl.AddCssClass("caption")
	sLbl.AddCssClass("dim-label")
	sLbl.SetXalign(0)
	titleCol.Append(&tLbl.Widget)
	titleCol.Append(&sLbl.Widget)
	d.badgeBox.Append(&titleCol.Widget)

	if len(ch.Descriptor.RegionPresets) > 1 {
		labels := make([]string, len(ch.Descriptor.RegionPresets))
		ids := make([]string, len(ch.Descriptor.RegionPresets))
		selID := d.h.app.Prefs.GetSelectedRegion(ch.PluginID(), ch.Descriptor.DefaultRegionID)
		var selIdx uint32
		for i, r := range ch.Descriptor.RegionPresets {
			labels[i] = r.Label
			ids[i] = r.ID
			if r.ID == selID {
				selIdx = uint32(i)
			}
		}
		d.regionIDs = ids
		d.regionRow.SetModel(gtk.NewStringList(labels))
		d.regionRow.SetSelected(selIdx)
		d.regionRow.SetVisible(true)
	} else {
		d.regionIDs = nil
		d.regionRow.SetVisible(false)
	}

	d.isoRow.SetActive(d.h.app.Prefs.IsChannelIsolated(ch.PluginID()))
	d.uaRow.SetText(d.h.app.Prefs.GetCustomUserAgent(ch.PluginID()))
	if d.h.app.ChannelsState != nil {
		d.pinRow.SetActive(d.h.app.ChannelsState.IsChannelPinned(ch.PluginID()))
	} else {
		d.pinRow.SetActive(false)
	}
	d.secretRow.SetActive(d.h.app.IsChannelSecret(ch.PluginID()))
	d.removeRow.SetVisible(ch.IsCustom)
}

func (h *PreferencesDialogHolder) promptAddCustomChannel() {
	if h.addChanDlg == nil {
		dlg := adw.NewAlertDialog(state.Tr("plugins.addChannelTitle", "Add Streaming Channel"), state.Tr("plugins.addChannelURLHint", "Only https:// URLs are allowed."))
		box := gtk.NewBox(gtk.OrientationVerticalValue, SpaceSM)
		nameEnt := gtk.NewEntry()
		nameEnt.SetPlaceholderText(state.Tr("plugins.addChannelNamePlaceholder", "e.g. Example TV"))
		urlEnt := gtk.NewEntry()
		urlEnt.SetPlaceholderText(state.Tr("plugins.addChannelURLPlaceholder", "https://www.example.com"))
		secChk := gtk.NewCheckButtonWithLabel(state.Tr("plugins.addChannelSecret", "Secret channel"))
		box.Append(&nameEnt.Widget)
		box.Append(&urlEnt.Widget)
		box.Append(&secChk.Widget)
		dlg.SetExtraChild(&box.Widget)
		dlg.AddResponse("cancel", state.Tr("panel.cancel", "Cancel"))
		dlg.AddResponse("add", state.Tr("plugins.addChannelSubmit", "Add Channel"))
		dlg.SetResponseAppearance("add", adw.ResponseSuggestedValue)
		dlg.SetDefaultResponse("add")
		dlg.SetCloseResponse("cancel")
		h.addChanNameEnt = nameEnt
		h.addChanURLEnt = urlEnt
		h.addChanSecChk = secChk
		h.onAddChannelResp = func(_ adw.AlertDialog, resp string) {
			if resp != "add" || h.app.ChannelsState == nil {
				return
			}
			name := strings.TrimSpace(h.addChanNameEnt.GetText())
			home := strings.TrimSpace(h.addChanURLEnt.GetText())
			if name == "" || !strings.HasPrefix(strings.ToLower(home), "https://") {
				h.mw.ShowToast(state.Tr("plugins.addChannelURLError", "Enter a valid name and https:// URL."))
				return
			}
			slug := strings.Trim(strings.Map(func(r rune) rune {
				if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
					return r
				}
				return '-'
			}, strings.ToLower(name)), "-")
			if slug == "" {
				sum := sha256.Sum256([]byte(name + "|" + home))
				slug = "ch-" + hex.EncodeToString(sum[:4])
			}
			host := ""
			if parsed, err := url.Parse(home); err == nil {
				host = strings.ToLower(parsed.Hostname())
			}
			if host == "" {
				h.mw.ShowToast(state.Tr("plugins.addChannelURLError", "Enter a valid name and https:// URL."))
				return
			}
			desc := coreabi.WebChannelDescriptor{
				ID:           "com.scenaplayer.custom." + slug,
				Name:         name,
				HomeURL:      home,
				AllowedHosts: []string{host},
				Category:     "custom",
			}
			validated, err := h.app.ChannelsState.AddCustomChannel(desc, h.app.Catalog.AllIDs(), nil, nil)
			if err != nil {
				h.mw.ShowToast(err.Error())
				return
			}
			if h.addChanSecChk.GetActive() {
				_ = h.app.ChannelsState.SetChannelSecret(validated.ID, true)
			}
			h.app.Catalog.SyncCustomChannels(h.app.ChannelsState.Snapshot().CustomChannels)
			h.Refresh()
			h.mw.RebuildSidebar()
			h.mw.ShowToast(validated.Name)
		}
		dlg.ConnectResponse(&h.onAddChannelResp)
		h.addChanDlg = dlg
	}
	h.addChanNameEnt.SetText("")
	h.addChanURLEnt.SetText("")
	h.addChanSecChk.SetActive(false)
	h.addChanDlg.Present(&h.mw.Win.Widget)
}

func (h *PreferencesDialogHolder) promptImportChannelJSON() {
	fd := gtk.NewFileDialog()
	fd.SetTitle(state.Tr("plugins.import", "Import…"))
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		f, err := fd.OpenFinish(wrapAsyncResult(resPtr))
		if err != nil || f == nil || h.app.ChannelsState == nil {
			return
		}
		raw, err := os.ReadFile(f.GetPath())
		if err != nil {
			h.mw.ShowToast(err.Error())
			return
		}
		var desc coreabi.WebChannelDescriptor
		if err := json.Unmarshal(raw, &desc); err != nil {
			h.mw.ShowToast(err.Error())
			return
		}
		validated, err := h.app.ChannelsState.AddCustomChannel(desc, h.app.Catalog.AllIDs(), nil, nil)
		if err != nil {
			h.mw.ShowToast(err.Error())
			return
		}
		h.app.Catalog.SyncCustomChannels(h.app.ChannelsState.Snapshot().CustomChannels)
		h.Refresh()
		h.mw.RebuildSidebar()
		h.mw.ShowToast(validated.Name)
	})
	fd.Open(&h.mw.Win.Window, nil, cb, token)
}

func (h *PreferencesDialogHolder) promptImportIMDbGzip() {
	fd := gtk.NewFileDialog()
	fd.SetTitle(state.Tr("settings.imdbImportTsvGz", "Import title.ratings.tsv.gz…"))
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		f, err := fd.OpenFinish(wrapAsyncResult(resPtr))
		if err != nil || f == nil || h.app.Kernel == nil {
			return
		}
		gzPath := f.GetPath()
		outPath := h.app.Prefs.Snapshot().ImdbDatabasePath
		h.mw.ShowToast(state.Tr("settings.imdbImportGzip", "Importing IMDb dataset…"))
		go func() {
			res, err := h.app.Kernel.ImportIMDbGzip(gzPath, outPath, 1)
			h.app.dispatchUI(func() {
				if err != nil {
					h.mw.ShowToast(err.Error())
					return
				}
				h.mw.ShowToast(fmt.Sprintf("%s: %d", state.Tr("ratings.imdbShort", "IMDb"), res.RowCount))
				h.Refresh()
			})
		}()
	})
	fd.Open(&h.mw.Win.Window, nil, cb, token)
}

func (h *PreferencesDialogHolder) applyChannelFilter() {
	q := h.chanFilterQuery
	cat := h.chanFilterCat
	for _, cr := range h.channelRows {
		catOK := cat == "all" || cr.category == cat || (cat == "custom" && cr.isCustom)
		qOK := q == "" || strings.Contains(cr.name, q) || strings.Contains(cr.pluginID, q) || strings.Contains(cr.hostsLower, q)
		cr.row.SetVisible(catOK && qOK)
	}
}

func (h *PreferencesDialogHolder) Refresh() {
	h.suppressEvents = true
	defer func() { h.suppressEvents = false }()

	snap := h.app.Prefs.Snapshot()
	switch snap.Theme {
	case "light":
		h.themeRow.SetSelected(1)
	case "dark":
		h.themeRow.SetSelected(2)
	default:
		h.themeRow.SetSelected(0)
	}
	if h.langRow != nil {
		switch state.NormalizeUILanguage(snap.UILanguage) {
		case "en":
			h.langRow.SetSelected(1)
		case "zh-Hans":
			h.langRow.SetSelected(2)
		default:
			h.langRow.SetSelected(0)
		}
	}
	h.autoNextRow.SetActive(snap.AutoNextEpisode)
	h.loopRow.SetActive(snap.LoopEnabled)
	if h.windowFitRow != nil {
		mode := h.app.Prefs.WindowAspectFitMode()
		if idx := slices.Index(windowFitModeIDs, mode); idx >= 0 {
			h.windowFitRow.SetSelected(uint32(idx))
		} else {
			h.windowFitRow.SetSelected(1)
		}
	}
	if h.restoreWindowRow != nil {
		h.restoreWindowRow.SetActive(h.app.Prefs.RestoreWindowOnLeaveVideo())
	}
	if h.autoCropRow != nil {
		h.autoCropRow.SetActive(snap.AutoCropBlackBars)
	}
	if h.trayAnimRow != nil {
		switch h.app.Prefs.TrayAnimationStyle() {
		case "depth_shimmer":
			h.trayAnimRow.SetSelected(1)
		case "off":
			h.trayAnimRow.SetSelected(2)
		default:
			h.trayAnimRow.SetSelected(0)
		}
	}
	if h.closeToTrayRow != nil {
		h.closeToTrayRow.SetActive(snap.CloseToTray)
	}
	if h.autoCheckUpdatesRow != nil {
		h.autoCheckUpdatesRow.SetActive(snap.AutoCheckUpdates == nil || *snap.AutoCheckUpdates)
	}
	if h.pauseHistoryRow != nil && h.app.History != nil {
		h.pauseHistoryRow.SetActive(h.app.History.IsPaused())
	}
	if h.hiddenFolderRowsBox != nil && h.app.History != nil {
		clearListBoxChildren(h.hiddenFolderRowsBox)
		h.hiddenFolderPaths = slices.Clone(h.app.History.HiddenFolderPaths())
		h.hiddenFolderRowsBox.SetVisible(len(h.hiddenFolderPaths) > 0)
		for _, f := range h.hiddenFolderPaths {
			row := adw.NewActionRow()
			row.SetActivatable(true)
			row.SetTitle(baseNameOrFull(f))
			row.SetSubtitle(f)
			rm := gtk.NewImageFromIconName("user-trash-symbolic")
			row.AddSuffix(&rm.Widget)
			h.hiddenFolderRowsBox.Append(&row.Widget)
		}
		if h.addHiddenFolderRow != nil {
			h.addHiddenFolderRow.SetSubtitle(escMarkup(formatFolderCount(len(h.hiddenFolderPaths))))
		}
	}
	h.clearSecExitRow.SetActive(snap.ClearSecretOnExit)
	h.preferDarkWebRow.SetActive(h.app.Prefs.PreferDarkThemeOnWebsites())
	h.eqEnableRow.SetActive(snap.AudioEQEnabled)
	h.doubanRow.SetActive(snap.DoubanEnabled)

	for i, p := range eqPresetIDs {
		if p == snap.AudioEQPreset {
			h.eqPresetRow.SetSelected(uint32(i))
			break
		}
	}
	bands := snap.AudioEQBands
	if snap.AudioEQPreset != "custom" && snap.AudioEQPreset != "" {
		bands = mpv.EQPresetBands(snap.AudioEQPreset)
	}
	h.syncPrefEQSliders(bands)
	if h.audioBoostScale != nil {
		boost := snap.AudioBoostPct
		if boost <= 0 {
			boost = 100
		}
		h.audioBoostScale.SetValue(boost)
		h.audioBoostLbl.SetText(fmt.Sprintf("%.0f%%", boost))
	}
	if h.audioDelayLbl != nil {
		h.audioDelayLbl.SetText(formatAudioDelayLabel(snap.AudioDelayMS))
	}
	if h.audioDevRow != nil && h.mw.Cinema != nil && h.mw.Cinema.player != nil {
		devs := h.mw.Cinema.player.AudioDevices()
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
			h.audioDevNames = names
			h.audioDevRow.SetModel(gtk.NewStringList(labels))
			h.audioDevRow.SetSelected(sel)
		}
	}
	if h.subFontRow != nil {
		if idx := slices.Index(subFontFamilies, snap.SubtitleFontFamily); idx >= 0 {
			h.subFontRow.SetSelected(uint32(idx))
		} else {
			h.subFontRow.SetSelected(0)
		}
	}
	if h.subWeightRow != nil {
		if idx := slices.Index(subWeights, snap.SubtitleWeight); idx >= 0 {
			h.subWeightRow.SetSelected(uint32(idx))
		} else {
			h.subWeightRow.SetSelected(1)
		}
	}
	if h.subColorRow != nil {
		if idx := slices.Index(subColors, snap.SubtitleColor); idx >= 0 {
			h.subColorRow.SetSelected(uint32(idx))
		} else {
			h.subColorRow.SetSelected(0)
		}
	}
	if h.subBackdropRow != nil {
		if idx := slices.Index(subBackdrops, snap.SubtitleBackdrop); idx >= 0 {
			h.subBackdropRow.SetSelected(uint32(idx))
		} else {
			h.subBackdropRow.SetSelected(0)
		}
	}
	if h.subPosScale != nil {
		h.subPosScale.SetValue(snap.SubtitlePosPercent)
		h.subPosLbl.SetText(fmt.Sprintf("%.0f%%", snap.SubtitlePosPercent))
	}
	if h.subMarginScale != nil {
		m := snap.SubtitleMarginPx
		if m <= 0 {
			m = 18
		}
		h.subMarginScale.SetValue(float64(m))
		h.subMarginLbl.SetText(fmt.Sprintf("%dpx", m))
	}
	if h.sub2TopRow != nil {
		h.sub2TopRow.SetActive(snap.SecondarySubtitleTopAnchored)
	}
	if h.screenshotSubsRow != nil {
		h.screenshotSubsRow.SetActive(snap.ScreenshotIncludeSubtitles)
	}
	h.refreshVideoWallFields(snap)
	speeds := []float64{0.75, 1.0, 1.25, 1.5, 2.0}
	selSpeed := uint32(1)
	for i, sp := range speeds {
		if sp == snap.PlaybackSpeed {
			selSpeed = uint32(i)
			break
		}
	}
	h.speedRow.SetSelected(selSpeed)

	if h.subScaleRow != nil {
		subScales := []float64{0.85, 1.0, 1.2, 1.4}
		cur := snap.SubtitleFontScale
		if cur <= 0 {
			cur = 1.0
		}
		best := uint32(1)
		bestDiff := 1e9
		for i, sc := range subScales {
			diff := cur - sc
			if diff < 0 {
				diff = -diff
			}
			if diff < bestDiff {
				bestDiff = diff
				best = uint32(i)
			}
		}
		h.subScaleRow.SetSelected(best)
	}

	if h.app.ChannelsState != nil {
		masterOn := h.app.ChannelsState.MasterEnabled()
		h.masterChanRow.SetActive(masterOn)
		h.masterBanner.SetVisible(!masterOn)
	}

	h.addFolderRow.SetSubtitle(escMarkup(formatFolderCount(len(snap.LibraryFolders))))
	clearListBoxChildren(h.folderRowsBox)
	h.folderPaths = slices.Clone(snap.LibraryFolders)
	h.folderRowsBox.SetVisible(len(h.folderPaths) > 0)
	for _, f := range h.folderPaths {
		row := adw.NewActionRow()
		row.SetActivatable(true)
		row.SetTitle(baseNameOrFull(f))
		row.SetSubtitle(f)
		rm := gtk.NewImageFromIconName("user-trash-symbolic")
		row.AddSuffix(&rm.Widget)
		h.folderRowsBox.Append(&row.Widget)
	}

	clearListBoxChildren(h.extraHostsBox)
	h.extraHostItems = nil
	hostSource := snap.ExtraAllowedHosts
	if h.app.ChannelsState != nil {
		hostSource = h.app.ChannelsState.Snapshot().ExtraAllowedHosts
	}
	for pid, hosts := range hostSource {
		for _, host := range hosts {
			h.extraHostItems = append(h.extraHostItems, [2]string{pid, host})
			row := adw.NewActionRow()
			row.SetActivatable(true)
			row.SetTitle(host)
			row.SetSubtitle(pid)
			rm := gtk.NewImageFromIconName("edit-delete-symbolic")
			row.AddSuffix(&rm.Widget)
			h.extraHostsBox.Append(&row.Widget)
		}
	}
	h.extraHostsBox.SetVisible(len(h.extraHostItems) > 0)

	wv := h.app.WidevineStatus()
	if wv.Found {
		ver := wv.Version
		if ver == "" {
			ver = "?"
		}
		h.wvSummaryRow.SetTitle(escMarkup(state.Tr("settings.widevineDetected", "Widevine CDM Detected")))
		h.wvSummaryRow.SetSubtitle(escMarkup(fmt.Sprintf("%s · %s · %s", wv.Source, ver, wv.Security)))
		h.wvRow.SetTitle(escMarkup(state.Tr("settings.widevineDetected", "Widevine CDM Detected")))
		h.wvRow.SetSubtitle(escMarkup(fmt.Sprintf("%s · %s · %s", wv.Source, ver, wv.Security)))
	} else {
		h.wvSummaryRow.SetTitle(escMarkup(state.Tr("settings.widevineNotConfigured", "Widevine CDM Not Configured")))
		h.wvSummaryRow.SetSubtitle(escMarkup(state.Tr("settings.drmNoBundledNote", "Zero bundled DRM binaries — runtime discovery only or Open in Browser fallback")))
		h.wvRow.SetTitle(escMarkup(state.Tr("settings.widevineNotConfigured", "Widevine CDM Not Configured")))
		h.wvRow.SetSubtitle(escMarkup(state.Tr("settings.widevineBlockedNote", "DRM channels offer Open in System Browser until a local CDM is configured.")))
	}

	h.refreshRatingsFields(snap)
	h.refreshExternalPluginsList()

	// Rebuild channel rows live so reorder/add/import/remove reflects immediately without restart.
	h.rebuildChannelRows()
	for _, cr := range h.channelRows {
		cr.enabledSwitch.SetActive(h.app.IsChannelEnabled(cr.pluginID))
	}
	h.applyChannelFilter()
}
