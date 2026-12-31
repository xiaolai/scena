package ui

import (
	"fmt"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync/atomic"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/graphene"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"codeberg.org/puregotk/puregotk/v4/pango"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

type libraryGridEntry struct {
	isShow   bool
	showKey  string
	showName string
	rep      models.LocalMediaItem
	episodes []models.LocalMediaItem
	unwatch  int
}

type LocalMediaView struct {
	Root            *gtk.Box
	app             *AppController
	mw              *MainWindow
	searchEntry     *gtk.SearchEntry
	chipFlow        *gtk.FlowBox
	chipFolders     []string
	activeFolder    string
	gridFlow        *gtk.FlowBox
	showHeaderBox   *gtk.Box
	showTitleLbl    *gtk.Label
	showMetaLbl     *gtk.Label
	showEpList      *gtk.ListBox
	statusStack     *gtk.Stack
	tabButtons      []*gtk.Button
	tabFilter       string
	query           string
	allItems        []models.LocalMediaItem
	gridEntries     []libraryGridEntry
	activeShowKey   string
	activeEpisodes  []models.LocalMediaItem
	selectedItem    *models.LocalMediaItem
	contextItem     *models.LocalMediaItem
	contextPopover  *gtk.PopoverMenu
	epContextPop    *gtk.PopoverMenu
	detail          *libraryDetailDialog
	scanGen         atomic.Uint64
	fixMatchDlg     *fixMatchDialog

	onTabAll       func(gtk.Button)
	onTabMovies    func(gtk.Button)
	onTabTV        func(gtk.Button)
	onTabAudio     func(gtk.Button)
	onSearch       func(gtk.SearchEntry)
	onAdd          func(gtk.Button)
	onRescan       func(gtk.Button)
	onBackShow     func(gtk.Button)
	onGridActivate func(gtk.FlowBox, uintptr)
	onGridRight    func(gtk.GestureClick, int32, float64, float64)
	onEpActivate   func(gtk.ListBox, uintptr)
	onEpRight      func(gtk.GestureClick, int32, float64, float64)
	onChipClick    func(gtk.GestureClick, int32, float64, float64)
	onCtxPlay      func(gio.SimpleAction, uintptr)
	onCtxDetails   func(gio.SimpleAction, uintptr)
	onCtxFromStart func(gio.SimpleAction, uintptr)
	onCtxFixMatch  func(gio.SimpleAction, uintptr)
	onCtxReveal    func(gio.SimpleAction, uintptr)
	onCtxVideoWall func(gio.SimpleAction, uintptr)
	onCtxWatched   func(gio.SimpleAction, uintptr)
}

func NewLocalMediaView(app *AppController, mw *MainWindow) *LocalMediaView {
	v := &LocalMediaView{app: app, mw: mw, tabFilter: "all"}

	root := gtk.NewBox(gtk.OrientationVerticalValue, 0)
	v.Root = root

	barScroll := gtk.NewScrolledWindow()
	barScroll.SetPolicy(gtk.PolicyAutomaticValue, gtk.PolicyNeverValue)
	barScroll.SetPropagateNaturalWidth(false)
	bar := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	bar.AddCssClass("scena-toolbar-strip")

	tabAll := gtk.NewButtonWithLabel(state.Tr("library.filterAllMedia", "All"))
	tabMovies := gtk.NewButtonWithLabel(state.Tr("library.tabMovies", "Movies"))
	tabTV := gtk.NewButtonWithLabel(state.Tr("library.tabTV", "TV Shows"))
	tabAudio := gtk.NewButtonWithLabel(state.Tr("library.tabAudio", "Audio"))
	v.tabButtons = []*gtk.Button{tabAll, tabMovies, tabTV, tabAudio}
	tabAll.AddCssClass("suggested-action")
	tabMovies.AddCssClass("flat")
	tabTV.AddCssClass("flat")
	tabAudio.AddCssClass("flat")
	v.onTabAll = func(_ gtk.Button) { v.setTab("all", 0) }
	v.onTabMovies = func(_ gtk.Button) { v.setTab("movie", 1) }
	v.onTabTV = func(_ gtk.Button) { v.setTab("tv", 2) }
	v.onTabAudio = func(_ gtk.Button) { v.setTab("audio", 3) }
	tabAll.ConnectClicked(&v.onTabAll)
	tabMovies.ConnectClicked(&v.onTabMovies)
	tabTV.ConnectClicked(&v.onTabTV)
	tabAudio.ConnectClicked(&v.onTabAudio)
	bar.Append(&tabAll.Widget)
	bar.Append(&tabMovies.Widget)
	bar.Append(&tabTV.Widget)
	bar.Append(&tabAudio.Widget)

	spacer := gtk.NewBox(gtk.OrientationHorizontalValue, 0)
	spacer.SetHexpand(true)
	bar.Append(&spacer.Widget)

	search := gtk.NewSearchEntry()
	search.SetPlaceholderText(state.Tr("library.searchVideos", "Search videos…"))
	search.SetWidthChars(10)
	search.SetMaxWidthChars(18)
	setA11yLabel(search, state.Tr("a11y.searchLibrary", "Search local media library"))
	v.searchEntry = search
	v.onSearch = func(e gtk.SearchEntry) {
		v.query = strings.ToLower(strings.TrimSpace(e.GetText()))
		v.applyFilter()
	}
	search.ConnectSearchChanged(&v.onSearch)
	bar.Append(&search.Widget)

	rescan := gtk.NewButtonFromIconName("view-refresh-symbolic")
	rescan.SetTooltipText(state.Tr("library.scanningTitle", "Scanning Library…"))
	setA11yLabel(rescan, state.Tr("library.scanningTitle", "Rescan library"))
	rescan.AddCssClass("flat")
	v.onRescan = func(_ gtk.Button) { v.Refresh() }
	rescan.ConnectClicked(&v.onRescan)
	bar.Append(&rescan.Widget)

	addBtn := gtk.NewButtonWithLabel(state.Tr("action.addFolder", "Add Folder…"))
	addBtn.AddCssClass("suggested-action")
	setA11yLabel(addBtn, state.Tr("action.addFolder", "Add Folder"))
	v.onAdd = func(_ gtk.Button) { v.PromptAddFolder() }
	addBtn.ConnectClicked(&v.onAdd)
	bar.Append(&addBtn.Widget)
	barScroll.SetChild(&bar.Widget)
	root.Append(&barScroll.Widget)

	// Compact removable folder filter chips (replaces heavy permanent boxed-list).
	chipFlow := gtk.NewFlowBox()
	chipFlow.SetSelectionMode(gtk.SelectionNoneValue)
	chipFlow.SetColumnSpacing(uint32(SpaceXS))
	chipFlow.SetRowSpacing(uint32(SpaceXS))
	chipFlow.SetMarginTop(SpaceSM)
	chipFlow.SetMarginStart(SpaceLG)
	chipFlow.SetMarginEnd(SpaceLG)
	chipFlow.SetValign(gtk.AlignStartValue)
	v.chipFlow = chipFlow
	chipClick := gtk.NewGestureClick()
	chipClick.SetButton(1)
	v.onChipClick = func(_ gtk.GestureClick, _ int32, x, y float64) {
		child := chipFlow.GetChildAtPos(int32(x), int32(y))
		if child == nil {
			return
		}
		idx := int(child.GetIndex())
		if idx == 0 {
			v.activeFolder = ""
			v.rebuildFolderChips(v.app.Prefs.Snapshot().LibraryFolders)
			v.applyFilter()
			return
		}
		fIdx := idx - 1
		if fIdx < 0 || fIdx >= len(v.chipFolders) {
			return
		}
		target := v.chipFolders[fIdx]
		// Clicking trailing remove glyph zone removes the configured folder; clicking body filters by folder.
		bounds := graphene.RectAlloc()
		if child.ComputeBounds(&chipFlow.Widget, bounds) && bounds.GetWidth() > 0 {
			relX := x - float64(bounds.GetX())
			if relX >= float64(bounds.GetWidth())-28 {
				bounds.Free()
				v.confirmRemoveFolder(target)
				return
			}
		}
		bounds.Free()
		if v.activeFolder == target {
			v.activeFolder = ""
		} else {
			v.activeFolder = target
		}
		v.rebuildFolderChips(v.app.Prefs.Snapshot().LibraryFolders)
		v.applyFilter()
	}
	chipClick.ConnectPressed(&v.onChipClick)
	chipFlow.AddController(&chipClick.EventController)
	root.Append(&chipFlow.Widget)

	stack := gtk.NewStack()
	stack.SetVexpand(true)
	v.statusStack = stack

	// Page 1: Responsive 2:3 Poster Grid (full width, fills wide displays cleanly).
	scroller := gtk.NewScrolledWindow()
	scroller.SetVexpand(true)
	scroller.SetPolicy(gtk.PolicyNeverValue, gtk.PolicyAutomaticValue)

	gridFlow := gtk.NewFlowBox()
	gridFlow.SetSelectionMode(gtk.SelectionNoneValue)
	gridFlow.SetActivateOnSingleClick(true)
	gridFlow.SetColumnSpacing(uint32(SpaceMD))
	gridFlow.SetRowSpacing(uint32(SpaceMD))
	gridFlow.SetMinChildrenPerLine(2)
	gridFlow.SetMaxChildrenPerLine(7)
	gridFlow.SetHomogeneous(true)
	gridFlow.SetMarginTop(SpaceMD)
	gridFlow.SetMarginBottom(SpaceXL)
	gridFlow.SetMarginStart(SpaceLG)
	gridFlow.SetMarginEnd(SpaceLG)
	gridFlow.SetValign(gtk.AlignStartValue)
	setA11yLabel(gridFlow, state.Tr("a11y.localMediaItems", "Local media items"))
	v.gridFlow = gridFlow

	v.onGridActivate = func(_ gtk.FlowBox, childPtr uintptr) {
		if childPtr == 0 {
			return
		}
		child := gtk.FlowBoxChildNewFromInternalPtr(childPtr)
		if child == nil {
			return
		}
		idx := int(child.GetIndex())
		if idx < 0 || idx >= len(v.gridEntries) {
			return
		}
		ge := v.gridEntries[idx]
		if ge.isShow {
			v.activeShowKey = ge.showKey
			v.openShowDrillIn(ge)
			return
		}
		cp := ge.rep
		v.selectedItem = &cp
		v.playItem(ge.rep, 0)
	}
	gridFlow.ConnectChildActivated(&v.onGridActivate)
	scroller.SetChild(&gridFlow.Widget)

	// Page 2: TV Show Season / Episode Drill-in View.
	epScroll := gtk.NewScrolledWindow()
	epScroll.SetVexpand(true)
	epScroll.SetPolicy(gtk.PolicyNeverValue, gtk.PolicyAutomaticValue)
	epBox := gtk.NewBox(gtk.OrientationVerticalValue, SpaceMD)
	epBox.SetMarginTop(SpaceMD)
	epBox.SetMarginBottom(SpaceXL)
	epBox.SetMarginStart(SpaceLG)
	epBox.SetMarginEnd(SpaceLG)

	showHead := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceSM)
	backBtn := gtk.NewButtonWithLabel(state.Tr("library.backToLocalMedia", "Back to Local Media"))
	backBtn.SetIconName("go-previous-symbolic")
	backBtn.AddCssClass("flat")
	v.onBackShow = func(_ gtk.Button) {
		v.activeShowKey = ""
		v.activeEpisodes = nil
		v.applyFilter()
	}
	backBtn.ConnectClicked(&v.onBackShow)
	showHead.Append(&backBtn.Widget)

	showMetaBox := gtk.NewBox(gtk.OrientationVerticalValue, 2)
	showMetaBox.SetHexpand(true)
	showTitleLbl := gtk.NewLabel("")
	showTitleLbl.AddCssClass("title-2")
	showTitleLbl.SetXalign(0)
	showMetaLbl := gtk.NewLabel("")
	showMetaLbl.AddCssClass("caption")
	showMetaLbl.AddCssClass("dim-label")
	showMetaLbl.SetXalign(0)
	v.showTitleLbl = showTitleLbl
	v.showMetaLbl = showMetaLbl
	showMetaBox.Append(&showTitleLbl.Widget)
	showMetaBox.Append(&showMetaLbl.Widget)
	showHead.Append(&showMetaBox.Widget)
	v.showHeaderBox = showHead
	epBox.Append(&showHead.Widget)

	epList := gtk.NewListBox()
	epList.AddCssClass("boxed-list")
	epList.SetSelectionMode(gtk.SelectionNoneValue)
	epList.SetActivateOnSingleClick(true)
	epList.SetValign(gtk.AlignStartValue)
	v.showEpList = epList
	v.setupContextActions(gridFlow)
	v.setupEpisodeContextMenu(epList)

	v.onEpActivate = func(_ gtk.ListBox, rowPtr uintptr) {
		if rowPtr == 0 {
			return
		}
		row := gtk.ListBoxRowNewFromInternalPtr(rowPtr)
		if row == nil {
			return
		}
		idx := int(row.GetIndex())
		if idx < 0 || idx >= len(v.activeEpisodes) {
			return
		}
		v.playItem(v.activeEpisodes[idx], 0)
	}
	epList.ConnectRowActivated(&v.onEpActivate)
	epBox.Append(&epList.Widget)
	epScroll.SetChild(&epBox.Widget)

	// Page 3: Scanning spinner.
	scanningBox := gtk.NewBox(gtk.OrientationVerticalValue, SpaceMD)
	scanningBox.SetValign(gtk.AlignCenterValue)
	scanningBox.SetHalign(gtk.AlignCenterValue)
	if hasAdw(6) {
		sp := adw.NewSpinner()
		scanningBox.Append(&sp.Widget)
	} else {
		sp := gtk.NewSpinner()
		sp.Start()
		scanningBox.Append(&sp.Widget)
	}
	scanTitle := gtk.NewLabel(state.Tr("library.scanningTitle", "Scanning Library…"))
	scanTitle.AddCssClass("title-3")
	scanDesc := gtk.NewLabel(state.Tr("library.scanningSubtitle", "Inspecting configured folders and sidecar metadata in the background."))
	scanDesc.AddCssClass("dim-label")
	scanDesc.SetWrap(true)
	scanDesc.SetJustify(gtk.JustifyCenterValue)
	scanDesc.SetMaxWidthChars(46)
	scanningBox.Append(&scanTitle.Widget)
	scanningBox.Append(&scanDesc.Widget)

	// Page 4: No folders status.
	noFolders := adw.NewStatusPage()
	noFolders.SetIconName("folder-videos-symbolic")
	noFolders.SetTitle(state.Tr("library.emptyAllTitle", "No Local Media Yet"))
	noFolders.SetDescription(state.Tr("library.addSourceMessage", "Choose a folder containing videos or audio files."))
	cta := gtk.NewButtonWithLabel(state.Tr("action.addFolder", "Add Folder…"))
	cta.AddCssClass("pill")
	cta.AddCssClass("suggested-action")
	cta.SetHalign(gtk.AlignCenterValue)
	cta.ConnectClicked(&v.onAdd)
	noFolders.SetChild(&cta.Widget)

	// Page 5: Empty folder status.
	emptyFolder := adw.NewStatusPage()
	emptyFolder.SetIconName("folder-symbolic")
	emptyFolder.SetTitle(state.Tr("library.emptyFolder", "No Videos in This Folder"))
	emptyFolder.SetDescription(state.Tr("library.emptyFolderHint", "This folder does not contain any supported video files."))
	efBtnBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceSM)
	efBtnBox.SetHalign(gtk.AlignCenterValue)
	rescanCTA := gtk.NewButtonWithLabel(state.Tr("action.retry", "Retry"))
	rescanCTA.AddCssClass("pill")
	rescanCTA.ConnectClicked(&v.onRescan)
	addCTA2 := gtk.NewButtonWithLabel(state.Tr("action.addFolder", "Add Folder…"))
	addCTA2.AddCssClass("pill")
	addCTA2.AddCssClass("suggested-action")
	addCTA2.ConnectClicked(&v.onAdd)
	efBtnBox.Append(&rescanCTA.Widget)
	efBtnBox.Append(&addCTA2.Widget)
	emptyFolder.SetChild(&efBtnBox.Widget)

	stack.AddNamed(&scroller.Widget, "grid")
	stack.AddNamed(&epScroll.Widget, "show")
	stack.AddNamed(&scanningBox.Widget, "scanning")
	stack.AddNamed(&noFolders.Widget, "no-folders")
	stack.AddNamed(&emptyFolder.Widget, "empty-folder")
	root.Append(&stack.Widget)

	v.Refresh()
	return v
}

func (v *LocalMediaView) setupContextActions(gridFlow *gtk.FlowBox) {
	grp := gio.NewSimpleActionGroup()

	actPlay := gio.NewSimpleAction("play", nil)
	v.onCtxPlay = func(_ gio.SimpleAction, _ uintptr) {
		if v.contextItem != nil {
			v.playItem(*v.contextItem, -1)
		}
	}
	actPlay.ConnectActivate(&v.onCtxPlay)
	grp.AddAction(actPlay)

	actDetails := gio.NewSimpleAction("details", nil)
	v.onCtxDetails = func(_ gio.SimpleAction, _ uintptr) {
		if v.contextItem != nil {
			v.ShowDetails(*v.contextItem)
		}
	}
	actDetails.ConnectActivate(&v.onCtxDetails)
	grp.AddAction(actDetails)

	actStart := gio.NewSimpleAction("from-start", nil)
	v.onCtxFromStart = func(_ gio.SimpleAction, _ uintptr) {
		if v.contextItem != nil {
			v.playItem(*v.contextItem, 0)
		}
	}
	actStart.ConnectActivate(&v.onCtxFromStart)
	grp.AddAction(actStart)

	actFix := gio.NewSimpleAction("fix-match", nil)
	v.onCtxFixMatch = func(_ gio.SimpleAction, _ uintptr) {
		if v.contextItem != nil {
			v.PromptFixMatch(*v.contextItem)
		}
	}
	actFix.ConnectActivate(&v.onCtxFixMatch)
	grp.AddAction(actFix)

	actReveal := gio.NewSimpleAction("reveal", nil)
	v.onCtxReveal = func(_ gio.SimpleAction, _ uintptr) {
		if v.contextItem != nil {
			v.revealItemFolder(*v.contextItem)
		}
	}
	actReveal.ConnectActivate(&v.onCtxReveal)
	grp.AddAction(actReveal)

	actWall := gio.NewSimpleAction("videowall", nil)
	v.onCtxVideoWall = func(_ gio.SimpleAction, _ uintptr) {
		if v.contextItem != nil {
			v.mw.VideoWall.AddTile(v.contextItem.Path, v.contextItem.Title)
			v.mw.Navigate(models.Route{Kind: "videowall"})
		}
	}
	actWall.ConnectActivate(&v.onCtxVideoWall)
	grp.AddAction(actWall)

	actWatched := gio.NewSimpleAction("toggle-watched", nil)
	v.onCtxWatched = func(_ gio.SimpleAction, _ uintptr) {
		if v.contextItem == nil {
			return
		}
		cur := v.app.Prefs.IsLocalWatched(v.contextItem.Path)
		_ = v.app.Prefs.SetLocalWatched(v.contextItem.Path, !cur)
		v.applyFilter()
	}
	actWatched.ConnectActivate(&v.onCtxWatched)
	grp.AddAction(actWatched)

	v.Root.InsertActionGroup("libcard", grp)

	pop := gtk.NewPopoverMenuFromModel(&gio.NewMenu().MenuModel)
	pop.SetHasArrow(true)
	pop.SetParent(&v.Root.Widget)
	v.contextPopover = pop

	right := gtk.NewGestureClick()
	right.SetButton(3)
	v.onGridRight = func(_ gtk.GestureClick, _ int32, x, y float64) {
		child := gridFlow.GetChildAtPos(int32(x), int32(y))
		if child == nil {
			return
		}
		idx := int(child.GetIndex())
		if idx < 0 || idx >= len(v.gridEntries) {
			return
		}
		cp := v.gridEntries[idx].rep
		v.contextItem = &cp
		v.selectedItem = &cp
		rx, ry := x, y
		gridFlow.TranslateCoordinates(&v.Root.Widget, x, y, &rx, &ry)
		v.popupItemMenu(v.contextPopover, cp, int32(rx), int32(ry))
	}
	right.ConnectPressed(&v.onGridRight)
	gridFlow.AddController(&right.EventController)
}

func (v *LocalMediaView) setupEpisodeContextMenu(epList *gtk.ListBox) {
	pop := gtk.NewPopoverMenuFromModel(&gio.NewMenu().MenuModel)
	pop.SetHasArrow(true)
	pop.SetParent(&v.Root.Widget)
	v.epContextPop = pop

	right := gtk.NewGestureClick()
	right.SetButton(3)
	v.onEpRight = func(_ gtk.GestureClick, _ int32, x, y float64) {
		row := epList.GetRowAtY(int32(y))
		if row == nil {
			return
		}
		idx := int(row.GetIndex())
		if idx < 0 || idx >= len(v.activeEpisodes) {
			return
		}
		cp := v.activeEpisodes[idx]
		v.contextItem = &cp
		v.selectedItem = &cp
		rx, ry := x, y
		epList.TranslateCoordinates(&v.Root.Widget, x, y, &rx, &ry)
		v.popupItemMenu(v.epContextPop, cp, int32(rx), int32(ry))
	}
	right.ConnectPressed(&v.onEpRight)
	epList.AddController(&right.EventController)
}

func (v *LocalMediaView) popupItemMenu(pop *gtk.PopoverMenu, item models.LocalMediaItem, x, y int32) {
	menu := gio.NewMenu()
	menu.Append(state.Tr("action.play", "Play"), "libcard.play")
	menu.Append(state.Tr("library.details", "Details")+"…", "libcard.details")
	menu.Append(state.Tr("library.playFromStart", "Play from Start"), "libcard.from-start")
	menu.Append(state.Tr("library.fixMatch", "Fix Match…"), "libcard.fix-match")
	menu.Append(revealInFolderLabel(), "libcard.reveal")
	menu.Append(state.Tr("nav.tubeWall", "Wall"), "libcard.videowall")
	if v.app.Prefs.IsLocalWatched(item.Path) {
		menu.Append(state.Tr("library.markUnwatchedShort", "Mark Unwatched"), "libcard.toggle-watched")
	} else {
		menu.Append(state.Tr("library.markWatchedShort", "Mark Watched"), "libcard.toggle-watched")
	}
	pop.SetMenuModel(&menu.MenuModel)
	rect := gdk.Rectangle{X: x, Y: y, Width: 1, Height: 1}
	pop.SetPointingTo(&rect)
	pop.Popup()
}

func (v *LocalMediaView) FocusSearch() {
	if v.searchEntry != nil {
		v.searchEntry.GrabFocus()
	}
}

func (v *LocalMediaView) setTab(kind string, activeIdx int) {
	v.tabFilter = kind
	v.activeShowKey = ""
	v.activeEpisodes = nil
	for i, b := range v.tabButtons {
		if i == activeIdx {
			b.RemoveCssClass("flat")
			b.AddCssClass("suggested-action")
		} else {
			b.RemoveCssClass("suggested-action")
			b.AddCssClass("flat")
		}
	}
	v.applyFilter()
}

func resolvePlaybackQueue(activeShowKey string, activeEpisodes, allItems []models.LocalMediaItem, target models.LocalMediaItem) (paths []string, idx int) {
	var queue []models.LocalMediaItem
	if activeShowKey != "" && len(activeEpisodes) > 0 {
		for _, ep := range activeEpisodes {
			if ep.Path == target.Path {
				queue = activeEpisodes
				break
			}
		}
	}
	if len(queue) == 0 {
		for _, it := range allItems {
			if it.Path == target.Path {
				queue = allItems
				break
			}
		}
	}
	if len(queue) == 0 {
		return []string{target.Path}, 0
	}
	paths = make([]string, len(queue))
	for i, q := range queue {
		paths[i] = q.Path
		if q.Path == target.Path {
			idx = i
		}
	}
	return paths, idx
}

func (v *LocalMediaView) playItem(it models.LocalMediaItem, seek float64) {
	if seek < 0 {
		seek = v.historyPositionFor(it.Path)
	}
	sub := ""
	if len(it.SubtitlePaths) > 0 {
		sub = it.SubtitlePaths[0]
	}
	paths, qIdx := resolvePlaybackQueue(v.activeShowKey, v.activeEpisodes, v.allItems, it)
	v.mw.Cinema.SetQueue(paths, qIdx)
	v.mw.Navigate(models.Route{Kind: "cinema"})
	v.mw.Cinema.OpenMediaWithArtwork(it.Path, it.Title, sub, it.PosterPath, seek)
}

func (v *LocalMediaView) historyPositionFor(path string) float64 {
	if v.app.History == nil {
		return 0
	}
	clean := filepath.Clean(path)
	for _, e := range v.app.History.Entries() {
		if e.SourceKind == "local" && filepath.Clean(e.ResumeTarget) == clean && e.PositionSeconds != nil && *e.PositionSeconds > 0 && !e.IsCompleted {
			return *e.PositionSeconds
		}
	}
	return 0
}

func (v *LocalMediaView) historyFractionFor(path string) (float64, bool) {
	if v.app.History == nil {
		return 0, false
	}
	clean := filepath.Clean(path)
	for _, e := range v.app.History.Entries() {
		if e.SourceKind == "local" && filepath.Clean(e.ResumeTarget) == clean && e.PositionSeconds != nil && e.DurationSeconds != nil && *e.DurationSeconds > 0 {
			f := *e.PositionSeconds / *e.DurationSeconds
			if f > 0 && f < 0.98 {
				return f, true
			}
		}
	}
	return 0, false
}

func (v *LocalMediaView) revealItemFolder(it models.LocalMediaItem) {
	launcher := gtk.NewUriLauncher("file://" + filepath.Dir(it.Path))
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		ok, err := launcher.LaunchFinish(wrapAsyncResult(resPtr))
		if err != nil || !ok {
			v.mw.ShowToast(state.Tr("action.openInDefaultApp", "Open folder failed"))
		}
	})
	launcher.Launch(&v.mw.Win.Window, nil, cb, token)
}

func (v *LocalMediaView) confirmRemoveFolder(target string) {
	v.mw.ConfirmDestructive(
		state.Tr("library.removeSource", "Remove Source?"),
		fmt.Sprintf("%s (%s)", state.Tr("library.removeFolderMessage", "Files on disk are not deleted."), target),
		state.Tr("library.removeSource", "Remove Source"),
		func() {
			if err := v.app.Prefs.RemoveLibraryFolder(target); err != nil {
				v.mw.ShowToast(err.Error())
				return
			}
			if v.activeFolder == target {
				v.activeFolder = ""
			}
			v.Refresh()
		},
	)
}

func (v *LocalMediaView) rebuildFolderChips(folders []string) {
	clearFlowBoxChildren(v.chipFlow)
	v.chipFolders = slices.Clone(folders)
	v.chipFlow.SetVisible(len(folders) > 0)
	if len(folders) == 0 {
		return
	}
	// Leading "All" chip.
	allChip := gtk.NewLabel(state.Tr("library.filterAllMedia", "All"))
	if v.activeFolder == "" {
		allChip.AddCssClass("scena-folder-chip-active")
	} else {
		allChip.AddCssClass("scena-folder-chip")
	}
	v.chipFlow.Insert(&allChip.Widget, -1)

	for _, f := range folders {
		chip := gtk.NewBox(gtk.OrientationHorizontalValue, 6)
		if v.activeFolder == f {
			chip.AddCssClass("scena-folder-chip-active")
		} else {
			chip.AddCssClass("scena-folder-chip")
		}
		ic := gtk.NewImageFromIconName("folder-symbolic")
		ic.SetPixelSize(13)
		lbl := gtk.NewLabel(baseNameOrFull(f))
		lbl.SetEllipsize(pango.EllipsizeEndValue)
		lbl.SetMaxWidthChars(18)
		rm := gtk.NewImageFromIconName("window-close-symbolic")
		rm.SetPixelSize(12)
		rm.SetOpacity(0.75)
		chip.SetTooltipText(f)
		chip.Append(&ic.Widget)
		chip.Append(&lbl.Widget)
		chip.Append(&rm.Widget)
		v.chipFlow.Insert(&chip.Widget, -1)
	}
}

func (v *LocalMediaView) PromptAddFolder() {
	dlg := gtk.NewFileDialog()
	dlg.SetTitle(state.Tr("settings.addLibraryFolder", "Add Local Media Folder"))
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		f, err := dlg.SelectFolderFinish(wrapAsyncResult(resPtr))
		if err != nil || f == nil {
			return
		}
		folder := f.GetPath()
		if folder == "" {
			return
		}
		if err := v.app.Prefs.Update(func(p *models.Preferences) {
			if !slices.Contains(p.LibraryFolders, folder) {
				p.LibraryFolders = append(p.LibraryFolders, folder)
			}
		}); err != nil {
			v.mw.ShowToast(err.Error())
			return
		}
		v.Refresh()
		v.mw.ShowToast(baseNameOrFull(folder))
	})
	dlg.SelectFolder(&v.mw.Win.Window, nil, cb, token)
}

func (v *LocalMediaView) Refresh() {
	snap := v.app.Prefs.Snapshot()
	hidden := v.app.History.HiddenFolderPaths()
	v.rebuildFolderChips(snap.LibraryFolders)

	if len(snap.LibraryFolders) == 0 {
		v.scanGen.Add(1)
		v.allItems = nil
		v.gridEntries = nil
		v.statusStack.SetVisibleChildName("no-folders")
		return
	}

	gen := v.scanGen.Add(1)
	v.statusStack.SetVisibleChildName("scanning")
	folders := slices.Clone(snap.LibraryFolders)
	imdbPath := snap.ImdbDatabasePath
	cacheHandle := v.app.RatingsCacheHandle
	kernel := v.app.Kernel

	go func() {
		found := state.ScanLibraryFoldersWithCache(kernel, folders, hidden, imdbPath, cacheHandle)
		v.app.dispatchUI(func() {
			if v.scanGen.Load() != gen {
				return
			}
			v.allItems = found
			v.applyFilter()
		})
	}()
}

func isTVItem(it models.LocalMediaItem) bool {
	kind := strings.ToLower(it.Kind)
	return kind == "tv" || kind == "episode" || it.Season != nil
}

// tvShowGroupKey groups TV episodes by show folder (stripping Season subdirs) and stable series title,
// preventing episode-specific NFO titles (e.g. "Pilot") from splitting a show or merging unrelated shows.
func tvShowGroupKey(it models.LocalMediaItem) (key, displayName string) {
	showDir := state.ShowRootDir(it.Path)
	displayName = strings.TrimSpace(it.ShowTitle)
	if displayName == "" {
		base := filepath.Base(showDir)
		if base != "" && base != "." && base != string(filepath.Separator) {
			displayName = base
		} else {
			displayName = strings.TrimSpace(it.Title)
		}
	}
	key = strings.ToLower(showDir) + "|" + strings.ToLower(displayName)
	return key, displayName
}

func (v *LocalMediaView) applyFilter() {
	clearFlowBoxChildren(v.gridFlow)
	filtered := make([]models.LocalMediaItem, 0, len(v.allItems))
	for _, it := range v.allItems {
		if v.activeFolder != "" {
			cleanF := filepath.Clean(v.activeFolder)
			cleanP := filepath.Clean(it.Path)
			if cleanP != cleanF && !strings.HasPrefix(cleanP, cleanF+string(filepath.Separator)) {
				continue
			}
		}
		tv := isTVItem(it)
		if v.tabFilter == "movie" && (tv || strings.ToLower(it.Kind) == "audio") {
			continue
		}
		if v.tabFilter == "tv" && !tv {
			continue
		}
		if v.tabFilter == "audio" && strings.ToLower(it.Kind) != "audio" {
			continue
		}
		if v.query != "" && !strings.Contains(strings.ToLower(it.Title), v.query) && !strings.Contains(strings.ToLower(it.ShowTitle), v.query) && !strings.Contains(strings.ToLower(it.Plot), v.query) {
			continue
		}
		filtered = append(filtered, it)
	}

	// Group TV episodes into Show Cards using Rust library.group_items (with Go fallback).
	var entries []libraryGridEntry
	if grouped, ok := state.GroupLibraryItems(v.app.Kernel, filtered, v.app.Prefs.IsLocalWatched); ok {
		byPath := make(map[string]models.LocalMediaItem, len(filtered))
		for _, it := range filtered {
			byPath[it.Path] = it
		}
		entries = make([]libraryGridEntry, 0, len(grouped.Movies)+len(grouped.Audio)+len(grouped.Shows))
		for _, mv := range grouped.Movies {
			if it, ok := byPath[mv.Path]; ok {
				entries = append(entries, libraryGridEntry{rep: it})
			}
		}
		for _, au := range grouped.Audio {
			if it, ok := byPath[au.Path]; ok {
				entries = append(entries, libraryGridEntry{rep: it})
			}
		}
		for _, sh := range grouped.Shows {
			var eps []models.LocalMediaItem
			for _, season := range sh.Seasons {
				for _, ep := range season.Episodes {
					if it, ok := byPath[ep.Path]; ok {
						eps = append(eps, it)
					}
				}
			}
			if len(eps) == 0 {
				continue
			}
			rep := eps[0]
			rep.Title = sh.Title
			for _, ep := range eps {
				if rep.PosterPath == "" && ep.PosterPath != "" {
					rep.PosterPath = ep.PosterPath
					break
				}
			}
			entries = append(entries, libraryGridEntry{
				isShow:   true,
				showKey:  sh.ID,
				showName: sh.Title,
				rep:      rep,
				episodes: eps,
				unwatch:  sh.UnwatchedEpisodes,
			})
		}
	} else {
		showIdx := map[string]int{}
		entries = make([]libraryGridEntry, 0, len(filtered))
		for _, it := range filtered {
			if isTVItem(it) {
				key, showName := tvShowGroupKey(it)
				if idx, ok := showIdx[key]; ok {
					entries[idx].episodes = append(entries[idx].episodes, it)
					if !v.app.Prefs.IsLocalWatched(it.Path) {
						entries[idx].unwatch++
					}
					if entries[idx].rep.PosterPath == "" && it.PosterPath != "" {
						entries[idx].rep.PosterPath = it.PosterPath
					}
					continue
				}
				unw := 0
				if !v.app.Prefs.IsLocalWatched(it.Path) {
					unw = 1
				}
				showIdx[key] = len(entries)
				rep := it
				rep.Title = showName
				entries = append(entries, libraryGridEntry{
					isShow:   true,
					showKey:  key,
					showName: showName,
					rep:      rep,
					episodes: []models.LocalMediaItem{it},
					unwatch:  unw,
				})
			} else {
				entries = append(entries, libraryGridEntry{rep: it})
			}
		}
	}
	sort.SliceStable(entries, func(i, j int) bool {
		return strings.ToLower(entries[i].rep.Title) < strings.ToLower(entries[j].rep.Title)
	})
	v.gridEntries = entries

	// Stay inside TV show drill-in view if still active.
	if v.activeShowKey != "" {
		for _, ge := range entries {
			if ge.isShow && ge.showKey == v.activeShowKey {
				v.openShowDrillIn(ge)
				return
			}
		}
		v.activeShowKey = ""
		v.activeEpisodes = nil
	}

	if len(entries) == 0 {
		v.statusStack.SetVisibleChildName("empty-folder")
		return
	}
	for i, ge := range entries {
		v.appendPosterCard(ge, i)
	}
	v.statusStack.SetVisibleChildName("grid")
}
