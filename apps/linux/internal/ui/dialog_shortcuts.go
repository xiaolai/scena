package ui

import (
	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

type shortcutEntry struct {
	keys string
	desc string
}

type shortcutGroupSpec struct {
	title string
	items []shortcutEntry
}

// ShowShortcutsDialog presents a categorized keyboard shortcuts dialog (safe on Adwaita 1.5+).
func (mw *MainWindow) ShowShortcutsDialog() {
	if mw.shortcutsDlg == nil {
		dlg := adw.NewDialog()
		dlg.SetTitle(state.Tr("shortcuts.title", "Keyboard Shortcuts"))
		dlg.SetContentWidth(700)
		dlg.SetContentHeight(680)

		tv := adw.NewToolbarView()
		hb := adw.NewHeaderBar()
		tv.AddTopBar(&hb.Widget)

		scroll := gtk.NewScrolledWindow()
		scroll.SetPolicy(gtk.PolicyNeverValue, gtk.PolicyAutomaticValue)

		clamp := adw.NewClamp()
		clamp.SetMaximumSize(580)
		clamp.SetMarginTop(SpaceMD)
		clamp.SetMarginBottom(SpaceLG)
		clamp.SetMarginStart(SpaceMD)
		clamp.SetMarginEnd(SpaceMD)

		body := gtk.NewBox(gtk.OrientationVerticalValue, SpaceLG)
		groups := []shortcutGroupSpec{
			{
				title: state.Tr("shortcuts.groupNavigation", "Navigation"),
				items: []shortcutEntry{
					{"Ctrl+1", state.Tr("nav.recentlyWatched", "Recently Enjoyed")},
					{"Ctrl+2", state.Tr("cinema.title", "Cinema Player")},
					{"Ctrl+3", state.Tr("nav.localMedia", "Local Media")},
					{"Ctrl+4", state.Tr("shortcuts.groupVideoWall", "Wall")},
					{"Ctrl+5", state.Tr("nav.podcasts", "Podcasts")},
					{"Ctrl+6–9", state.Tr("shortcuts.pinnedChannels", "Pinned Channels")},
					{"Alt+← / Alt+→", state.Tr("a11y.goBack", "Go back") + " / " + state.Tr("a11y.goForward", "Go forward")},
					{"Ctrl+O", state.Tr("shortcuts.openLocalFile", "Open Local Media File…")},
					{"Ctrl+U", state.Tr("action.openURL", "Open Stream URL…")},
					{"Ctrl+,", state.Tr("nav.settings", "Preferences")},
					{"Ctrl+/", state.Tr("shortcuts.showDialog", "Show Keyboard Shortcuts")},
					{"Ctrl+Alt+Shift+H", state.Tr("shortcuts.toggleSecretChannels", "Reveal / Hide Secret Channels")},
				},
			},
			{
				title: state.Tr("shortcuts.groupCinemaPlayback", "Cinema Playback"),
				items: []shortcutEntry{
					{"Space", state.Tr("tray.playPause", "Play / Pause")},
					{"← / →", state.Tr("shortcuts.seek10", "Seek ±10 seconds")},
					{"Shift+← / →", state.Tr("shortcuts.seek30", "Seek ±30 seconds")},
					{"[ / ]", state.Tr("shortcuts.adjustSpeed", "Decrease / Increase Speed")},
					{"M", state.Tr("shortcuts.muteToggle", "Mute / Unmute")},
					{"F", state.Tr("shortcuts.toggleFullScreen", "Toggle Fullscreen")},
					{"Shift+F", state.Tr("shortcuts.fitWindowToVideo", "Fit Window to Video")},
					{"Ctrl+Alt+1", state.Tr("shortcuts.actualVideoSize", "Actual Video Size (1×)")},
					{"Ctrl+Alt+2", state.Tr("shortcuts.doubleVideoSize", "Double Video Size (2×)")},
					{"Shift+C", state.Tr("shortcuts.autoCropBlackBars", "Toggle Auto-Crop Black Bars")},
					{"Ctrl+Shift+M", state.Tr("nav.miniPlayer", "Mini-Player")},
					{"Ctrl+I", state.Tr("shortcuts.toggleInspector", "Toggle Cinema Inspector")},
					{"A / B / \\", state.Tr("shortcuts.abLoop", "Set Loop A / Loop B / Clear A–B Loop")},
				},
			},
			{
				title: state.Tr("shortcuts.groupVideoWall", "Wall"),
				items: []shortcutEntry{
					{"Space", state.Tr("shortcuts.wallPlayPause", "Play / Pause Active Wall")},
					{"N", state.Tr("shortcuts.wallNextTile", "Send Next Tile to Stage")},
					{"L", state.Tr("shortcuts.wallCycleLayout", "Cycle Layout (1×2 / 2×2 / 2×3 / Stage+Rail)")},
					{"B", state.Tr("shortcuts.wallBookmark", "Bookmark Active Tile")},
					{"R", state.Tr("shortcuts.wallShuffle", "Randomize Tile Order")},
					{"M", state.Tr("shortcuts.wallMuteAll", "Mute All Tiles")},
					{"Esc", state.Tr("shortcuts.wallHideMute", "Hide & Mute Wall / Exit Hero")},
				},
			},
			{
				title: state.Tr("shortcuts.groupWebChannels", "Web Channels"),
				items: []shortcutEntry{
					{"Ctrl+F", state.Tr("shortcuts.findOrSearch", "Find in Page / Search View")},
					{"Ctrl++ / Ctrl+-", state.Tr("shortcuts.zoomInOut", "Zoom In / Zoom Out")},
					{"Ctrl+0", state.Tr("shortcuts.resetZoom", "Reset Zoom (100%)")},
					{"Ctrl+W", state.Tr("shortcuts.hideToTray", "Hide to Tray / Close Window")},
					{"Ctrl+Q / Ctrl+Q ×2", state.Tr("shortcuts.doubleQuit", "Hide to Tray (Press Twice to Quit)")},
				},
			},
		}

		for _, g := range groups {
			pg := adw.NewPreferencesGroup()
			pg.SetTitle(g.title)
			for _, it := range g.items {
				row := adw.NewActionRow()
				row.SetTitle(it.desc)
				capLbl := gtk.NewLabel(it.keys)
				capLbl.AddCssClass("scena-keycap")
				capLbl.AddCssClass("numeric")
				capLbl.SetValign(gtk.AlignCenterValue)
				row.AddSuffix(&capLbl.Widget)
				pg.Add(&row.Widget)
			}
			body.Append(&pg.Widget)
		}

		clamp.SetChild(&body.Widget)
		scroll.SetChild(&clamp.Widget)
		tv.SetContent(&scroll.Widget)
		dlg.SetChild(&tv.Widget)
		mw.shortcutsDlg = dlg
	}
	mw.shortcutsDlg.Present(&mw.Win.Widget)
}
