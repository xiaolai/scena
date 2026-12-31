package ui

import (
	"fmt"
	"strings"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func (h *PreferencesDialogHolder) buildExternalPluginsGroup(page *adw.PreferencesPage) {
	grp := adw.NewPreferencesGroup()
	grp.SetTitle(state.Tr("plugins.externalStdioTitle", "External Stdio Plugins"))
	grp.SetDescription(state.Tr("plugins.externalStdioDesc", "Discover, import, enable, start, stop, or remove plugin.json JSON-RPC stdio plugins."))

	hdrRow := adw.NewActionRow()
	hdrRow.SetTitle(state.Tr("plugins.manageStdioTitle", "Installed Plugins"))
	if h.app.PluginManager != nil {
		hdrRow.SetSubtitle(h.app.PluginManager.PluginsDir())
	}
	btnBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	btnBox.SetValign(gtk.AlignCenterValue)

	impBtn := gtk.NewButtonWithLabel(state.Tr("plugins.importPlugin", "Import Plugin…"))
	impBtn.AddCssClass("suggested-action")
	setA11yLabel(impBtn, state.Tr("plugins.importPlugin", "Import plugin directory"))
	h.onImportPlugin = func(_ gtk.Button) { h.promptImportStdioPlugin() }
	impBtn.ConnectClicked(&h.onImportPlugin)

	refBtn := gtk.NewButtonFromIconName("view-refresh-symbolic")
	refBtn.AddCssClass("flat")
	refBtn.SetTooltipText(state.Tr("plugins.rescan", "Rescan plugins"))
	setA11yLabel(refBtn, state.Tr("plugins.rescan", "Rescan plugins"))
	h.onRefreshPlugins = func(_ gtk.Button) { h.refreshExternalPluginsList() }
	refBtn.ConnectClicked(&h.onRefreshPlugins)

	btnBox.Append(&refBtn.Widget)
	btnBox.Append(&impBtn.Widget)
	hdrRow.AddSuffix(&btnBox.Widget)
	grp.Add(&hdrRow.Widget)

	list := gtk.NewListBox()
	list.AddCssClass("boxed-list")
	list.SetSelectionMode(gtk.SelectionNoneValue)
	h.setupExternalPluginActions(&list.Widget)
	h.extPluginsBox = list
	grp.Add(&list.Widget)
	page.Add(grp)
}

func (h *PreferencesDialogHolder) setupExternalPluginActions(target *gtk.Widget) {
	grp := gio.NewSimpleActionGroup()
	vt := glib.NewVariantType("i")

	reg := func(name string, cb *func(gio.SimpleAction, uintptr)) {
		act := gio.NewSimpleAction(name, vt)
		act.ConnectActivate(cb)
		grp.AddAction(act)
	}
	h.onPlugToggle = func(_ gio.SimpleAction, p uintptr) {
		idx, ok := variantInt32FromPtr(p)
		if !ok || h.app.PluginManager == nil || int(idx) >= len(h.extPlugins) {
			return
		}
		plug := h.extPlugins[idx]
		nextEnabled := !plug.Enabled
		if err := h.app.PluginManager.SetEnabled(plug.ID, nextEnabled); err != nil {
			h.mw.ShowToast(err.Error())
			return
		}
		if strings.EqualFold(plug.ID, YtDlpPluginID) {
			_ = h.app.Prefs.SetPluginEnabled(YtDlpPluginID, nextEnabled)
		}
		h.refreshExternalPluginsList()
	}
	h.onPlugStartStop = func(_ gio.SimpleAction, p uintptr) {
		idx, ok := variantInt32FromPtr(p)
		if !ok || h.app.PluginManager == nil || int(idx) >= len(h.extPlugins) {
			return
		}
		plug := h.extPlugins[idx]
		if h.app.PluginManager.IsRunning(plug.ID) {
			_ = h.app.PluginManager.Stop(plug.ID)
			h.mw.ShowToast(state.Tr("plugins.stoppedPrefix", "Stopped ") + plug.Name)
		} else {
			if err := h.app.PluginManager.Start(plug); err != nil {
				h.mw.ShowToast(err.Error())
				h.refreshExternalPluginsList()
				return
			}
			h.mw.ShowToast(state.Tr("plugins.startedPrefix", "Started ") + plug.Name)
		}
		h.refreshExternalPluginsList()
	}
	h.onPlugRestart = func(_ gio.SimpleAction, p uintptr) {
		idx, ok := variantInt32FromPtr(p)
		if !ok || h.app.PluginManager == nil || int(idx) >= len(h.extPlugins) {
			return
		}
		plug := h.extPlugins[idx]
		if err := h.app.PluginManager.Restart(plug); err != nil {
			h.mw.ShowToast(err.Error())
		} else {
			h.mw.ShowToast(state.Tr("plugins.restartedPrefix", "Restarted ") + plug.Name)
		}
		h.refreshExternalPluginsList()
	}
	h.onPlugRemove = func(_ gio.SimpleAction, p uintptr) {
		idx, ok := variantInt32FromPtr(p)
		if !ok || h.app.PluginManager == nil || int(idx) >= len(h.extPlugins) {
			return
		}
		plug := h.extPlugins[idx]
		h.mw.ConfirmDestructive(
			state.Tr("plugins.removeTitle", "Remove Plugin?"),
			plug.Name+" ("+plug.ID+")",
			state.Tr("plugins.remove", "Remove"),
			func() {
				if err := h.app.PluginManager.Remove(plug.ID); err != nil {
					h.mw.ShowToast(err.Error())
					return
				}
				h.refreshExternalPluginsList()
				h.mw.ShowToast(state.Tr("plugins.removedPrefix", "Removed ") + plug.Name)
			},
		)
	}
	reg("toggle", &h.onPlugToggle)
	reg("startstop", &h.onPlugStartStop)
	reg("restart", &h.onPlugRestart)
	reg("remove", &h.onPlugRemove)
	vt.Free()
	target.InsertActionGroup("plug", grp)
}

func (h *PreferencesDialogHolder) promptImportStdioPlugin() {
	if h.app.PluginManager == nil {
		return
	}
	fd := gtk.NewFileDialog()
	fd.SetTitle(state.Tr("plugins.selectPluginFolder", "Select Plugin Directory"))
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		f, err := fd.SelectFolderFinish(wrapAsyncResult(resPtr))
		if err != nil || f == nil {
			return
		}
		desc, err := h.app.PluginManager.Import(f.GetPath())
		if err != nil {
			h.mw.ShowToast(state.Tr("plugins.importFailedPrefix", "Plugin import failed: ") + err.Error())
			return
		}
		h.refreshExternalPluginsList()
		h.mw.ShowToast(state.Tr("plugins.importedPrefix", "Imported ") + desc.Name)
	})
	fd.SelectFolder(&h.mw.Win.Window, nil, cb, token)
}

func (h *PreferencesDialogHolder) refreshExternalPluginsList() {
	if h.extPluginsBox == nil {
		return
	}
	clearListBoxChildren(h.extPluginsBox)
	h.extPlugins = nil
	if h.app.PluginManager == nil {
		return
	}
	plugins, errs := h.app.PluginManager.Discover()
	h.extPlugins = plugins
	if len(plugins) == 0 && len(errs) == 0 {
		row := adw.NewActionRow()
		row.SetTitle(state.Tr("plugins.noneDiscovered", "No external plugins discovered"))
		row.SetSubtitle(state.Tr("plugins.noneDiscoveredHint", "Import a folder containing plugin.json to extend Scena."))
		h.extPluginsBox.Append(&row.Widget)
		return
	}
	for i, p := range plugins {
		h.appendExternalPluginRow(i, p)
	}
	for _, de := range errs {
		row := adw.NewActionRow()
		row.SetTitle(state.Tr("plugins.discoveryError", "Manifest Error") + " · " + de.Code)
		row.SetSubtitle(de.Message + " · " + de.Path)
		h.extPluginsBox.Append(&row.Widget)
	}
}

func (h *PreferencesDialogHolder) appendExternalPluginRow(idx int, p coreabi.DiscoveredPlugin) {
	row := adw.NewActionRow()
	row.SetTitle(fmt.Sprintf("%s · %s", p.Name, p.Version))
	running := h.app.PluginManager != nil && h.app.PluginManager.IsRunning(p.ID)
	statusText := state.Tr("plugins.statusDisabled", "Disabled")
	if p.Enabled {
		if running {
			statusText = state.Tr("plugins.statusRunning", "Running")
		} else {
			statusText = state.Tr("plugins.statusStopped", "Stopped")
		}
	}
	sub := fmt.Sprintf("%s · %s · %s", p.ID, statusText, strings.Join(p.Capabilities, ", "))
	if h.app.PluginManager != nil {
		if lastErr := h.app.PluginManager.LastError(p.ID); lastErr != "" {
			sub += " · " + lastErr
		}
	}
	row.SetSubtitle(sub)

	btns := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	btns.SetValign(gtk.AlignCenterValue)

	idxVar := glib.NewVariantInt32(int32(idx))
	togLabel := state.Tr("plugins.enable", "Enable")
	if p.Enabled {
		togLabel = state.Tr("plugins.disable", "Disable")
	}
	togBtn := gtk.NewButtonWithLabel(togLabel)
	togBtn.AddCssClass("flat")
	togBtn.SetActionName("plug.toggle")
	togBtn.SetActionTargetValue(idxVar)
	btns.Append(&togBtn.Widget)

	if p.ResolvedExecutablePath != nil && *p.ResolvedExecutablePath != "" {
		runBtn := gtk.NewButtonFromIconName("media-playback-start-symbolic")
		runTip := state.Tr("plugins.start", "Start plugin")
		if running {
			runBtn.SetIconName("media-playback-stop-symbolic")
			runTip = state.Tr("plugins.stop", "Stop plugin")
		}
		runBtn.AddCssClass("flat")
		runBtn.SetTooltipText(runTip)
		setA11yLabel(runBtn, runTip)
		runBtn.SetActionName("plug.startstop")
		runBtn.SetActionTargetValue(idxVar)
		btns.Append(&runBtn.Widget)

		rstBtn := gtk.NewButtonFromIconName("view-refresh-symbolic")
		rstBtn.AddCssClass("flat")
		rstBtn.SetTooltipText(state.Tr("plugins.restart", "Restart plugin"))
		setA11yLabel(rstBtn, state.Tr("plugins.restart", "Restart plugin"))
		rstBtn.SetActionName("plug.restart")
		rstBtn.SetActionTargetValue(idxVar)
		btns.Append(&rstBtn.Widget)
	}

	rmBtn := gtk.NewButtonFromIconName("user-trash-symbolic")
	rmBtn.AddCssClass("flat")
	rmBtn.SetTooltipText(state.Tr("plugins.remove", "Remove plugin"))
	setA11yLabel(rmBtn, state.Tr("plugins.remove", "Remove plugin"))
	rmBtn.SetActionName("plug.remove")
	rmBtn.SetActionTargetValue(idxVar)
	btns.Append(&rmBtn.Widget)

	row.AddSuffix(&btns.Widget)
	h.extPluginsBox.Append(&row.Widget)
}
