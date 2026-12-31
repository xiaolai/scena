package ui

import (
	"context"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"codeberg.org/puregotk/puregotk/v4/pango"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

type coverSlotWidgets struct {
	backdrop *gtk.Picture
	pic      *gtk.Picture
	plate    *gtk.Box
	aspect   string
}

type RecentlyEnjoyedView struct {
	Root             *gtk.Box
	app              *AppController
	mw               *MainWindow
	flow             *gtk.FlowBox
	statusStack      *gtk.Stack
	searchEntry      *gtk.SearchEntry
	covers           *coverCache
	coverSlots       map[string]coverSlotWidgets
	displayedEntries []coreabi.WatchHistoryEntry
	selectedEntryID  string
	contextEntry     *coreabi.WatchHistoryEntry
	contextPopover   *gtk.PopoverMenu
	filter           string
	query            string
	filterBs         []*gtk.Button

	onSearch         func(gtk.SearchEntry)
	onAll            func(gtk.Button)
	onWatch          func(gtk.Button)
	onListen         func(gtk.Button)
	onRead           func(gtk.Button)
	onClear          func(gtk.Button)
	onChildActivated func(gtk.FlowBox, uintptr)
	onRightClick     func(gtk.GestureClick, int32, float64, float64)
	onCtxResume      func(gio.SimpleAction, uintptr)
	onCtxReveal      func(gio.SimpleAction, uintptr)
	onCtxHide        func(gio.SimpleAction, uintptr)
	onCtxRemove      func(gio.SimpleAction, uintptr)
}

func NewRecentlyEnjoyedView(app *AppController, mw *MainWindow) *RecentlyEnjoyedView {
	v := &RecentlyEnjoyedView{
		app:        app,
		mw:         mw,
		covers:     newCoverCache(),
		coverSlots: map[string]coverSlotWidgets{},
		filter:     "all",
	}

	root := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("none", 0))
	v.Root = root

	barScroll := gtk.NewScrolledWindow()
	barScroll.SetPolicy(gtk.PolicyAutomaticValue, gtk.PolicyNeverValue)
	barScroll.SetPropagateNaturalWidth(false)
	bar := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	bar.AddCssClass("scena-toolbar-strip")

	btnAll := gtk.NewButtonWithLabel(state.Tr("history.filterAll", "All"))
	btnWatch := gtk.NewButtonWithLabel(state.Tr("history.filterVideo", "Watching"))
	btnListen := gtk.NewButtonWithLabel(state.Tr("history.filterAudio", "Listening"))
	btnRead := gtk.NewButtonWithLabel(state.Tr("history.filterReading", "Reading"))
	v.filterBs = []*gtk.Button{btnAll, btnWatch, btnListen, btnRead}
	btnAll.AddCssClass("suggested-action")
	btnWatch.AddCssClass("flat")
	btnListen.AddCssClass("flat")
	btnRead.AddCssClass("flat")
	v.onAll = func(_ gtk.Button) { v.setFilter("all", 0) }
	v.onWatch = func(_ gtk.Button) { v.setFilter("watching", 1) }
	v.onListen = func(_ gtk.Button) { v.setFilter("listening", 2) }
	v.onRead = func(_ gtk.Button) { v.setFilter("reading", 3) }
	btnAll.ConnectClicked(&v.onAll)
	btnWatch.ConnectClicked(&v.onWatch)
	btnListen.ConnectClicked(&v.onListen)
	btnRead.ConnectClicked(&v.onRead)
	bar.Append(&btnAll.Widget)
	bar.Append(&btnWatch.Widget)
	bar.Append(&btnListen.Widget)
	bar.Append(&btnRead.Widget)

	spacer := gtk.NewBox(gtk.OrientationHorizontalValue, SpinaSpacePx("none", 0))
	spacer.SetHexpand(true)
	bar.Append(&spacer.Widget)

	search := gtk.NewSearchEntry()
	search.SetPlaceholderText(state.Tr("history.searchPlaceholder", "Search watch history"))
	search.SetWidthChars(10)
	search.SetMaxWidthChars(18)
	setA11yLabel(search, state.Tr("a11y.searchHistory", "Search history"))
	v.searchEntry = search
	v.onSearch = func(e gtk.SearchEntry) {
		v.query = strings.ToLower(strings.TrimSpace(e.GetText()))
		v.Refresh()
	}
	search.ConnectSearchChanged(&v.onSearch)
	bar.Append(&search.Widget)

	clearBtn := gtk.NewButtonFromIconName("user-trash-symbolic")
	clearBtn.SetTooltipText(state.Tr("a11y.clearAllHistory", "Clear all watch history entries"))
	setA11yLabel(clearBtn, state.Tr("a11y.clearAllHistory", "Clear all watch history entries"))
	clearBtn.AddCssClass("flat")
	v.onClear = func(_ gtk.Button) {
		if len(v.app.History.Entries()) == 0 {
			return
		}
		v.mw.ConfirmDestructive(
			state.Tr("settings.clearHistoryConfirmTitle", "Clear Recently Watched?"),
			state.Tr("settings.clearHistoryConfirmMessage", "This deletes all watch history entries and cached thumbnails. Your hidden folders list is kept."),
			state.Tr("settings.clearRecentlyWatched", "Clear Recently Watched"),
			func() {
				if err := v.app.History.Clear(); err != nil {
					v.mw.ShowToast(err.Error())
					return
				}
				v.Refresh()
			},
		)
	}
	clearBtn.ConnectClicked(&v.onClear)
	bar.Append(&clearBtn.Widget)
	barScroll.SetChild(&bar.Widget)
	root.Append(&barScroll.Widget)

	stack := gtk.NewStack()
	stack.SetVexpand(true)
	v.statusStack = stack

	scroller := gtk.NewScrolledWindow()
	scroller.SetVexpand(true)
	scroller.SetPolicy(gtk.PolicyNeverValue, gtk.PolicyAutomaticValue)

	// Full-width responsive grid (no 1180px / 3-column cap so wide_1920 fills cleanly with 4-6 columns).
	container := gtk.NewBox(gtk.OrientationVerticalValue, SpaceMD)
	container.SetMarginTop(SpaceLG)
	container.SetMarginBottom(SpaceXL)
	container.SetMarginStart(SpaceLG)
	container.SetMarginEnd(SpaceLG)

	heroTitle := gtk.NewLabel(state.Tr("nav.recentlyWatched", "Recently Enjoyed"))
	heroTitle.SetXalign(0)
	heroTitle.AddCssClass("title-2")
	container.Append(&heroTitle.Widget)

	flow := gtk.NewFlowBox()
	flow.SetSelectionMode(gtk.SelectionNoneValue)
	flow.SetActivateOnSingleClick(true)
	flow.SetColumnSpacing(uint32(SpaceMD))
	flow.SetRowSpacing(uint32(SpaceMD))
	flow.SetMinChildrenPerLine(1)
	flow.SetMaxChildrenPerLine(6)
	flow.SetHomogeneous(true)
	flow.SetValign(gtk.AlignStartValue)
	setA11yLabel(flow, state.Tr("a11y.recentlyEnjoyedItems", "Recently enjoyed items"))
	v.flow = flow

	v.setupContextMenu(flow)

	v.onChildActivated = func(_ gtk.FlowBox, childPtr uintptr) {
		if childPtr == 0 {
			return
		}
		child := gtk.FlowBoxChildNewFromInternalPtr(childPtr)
		if child == nil {
			return
		}
		idx := int(child.GetIndex())
		if idx < 0 || idx >= len(v.displayedEntries) {
			return
		}
		entry := v.displayedEntries[idx]
		v.selectedEntryID = entry.ID
		v.resumeEntry(entry)
	}
	flow.ConnectChildActivated(&v.onChildActivated)

	container.Append(&flow.Widget)
	scroller.SetChild(&container.Widget)

	empty := gtk.NewBox(gtk.OrientationVerticalValue, SpaceMD)
	empty.SetValign(gtk.AlignCenterValue)
	empty.SetHalign(gtk.AlignCenterValue)
	empty.SetMarginStart(SpaceXL)
	empty.SetMarginEnd(SpaceXL)
	eIcon := gtk.NewImageFromIconName("document-open-recent-symbolic")
	eIcon.AddCssClass("scena-cinema-dim")
	eIcon.SetPixelSize(52)
	eTitle := gtk.NewLabel(state.Tr("history.emptyTitle", "Nothing Watched Yet"))
	eTitle.AddCssClass("title-2")
	eDesc := gtk.NewLabel(state.Tr("history.emptySubtitle", "Play a local video, open a stream URL, or watch Netflix and Prime Video to see items here."))
	eDesc.AddCssClass("dim-label")
	eDesc.SetWrap(true)
	eDesc.SetJustify(gtk.JustifyCenterValue)
	eDesc.SetMaxWidthChars(52)
	empty.Append(&eIcon.Widget)
	empty.Append(&eTitle.Widget)
	empty.Append(&eDesc.Widget)

	stack.AddNamed(&scroller.Widget, "grid")
	stack.AddNamed(&empty.Widget, "empty")
	root.Append(&stack.Widget)

	v.Refresh()
	return v
}

func (v *RecentlyEnjoyedView) setupContextMenu(flow *gtk.FlowBox) {
	grp := gio.NewSimpleActionGroup()

	actResume := gio.NewSimpleAction("resume", nil)
	v.onCtxResume = func(_ gio.SimpleAction, _ uintptr) {
		if v.contextEntry != nil {
			v.resumeEntry(*v.contextEntry)
		}
	}
	actResume.ConnectActivate(&v.onCtxResume)
	grp.AddAction(actResume)

	actReveal := gio.NewSimpleAction("reveal", nil)
	v.onCtxReveal = func(_ gio.SimpleAction, _ uintptr) {
		if v.contextEntry == nil || v.contextEntry.SourceKind != "local" {
			return
		}
		v.revealFolder(filepath.Dir(v.contextEntry.ResumeTarget))
	}
	actReveal.ConnectActivate(&v.onCtxReveal)
	grp.AddAction(actReveal)

	actHide := gio.NewSimpleAction("hide", nil)
	v.onCtxHide = func(_ gio.SimpleAction, _ uintptr) {
		if v.contextEntry == nil || v.contextEntry.SourceKind != "local" {
			return
		}
		dir := filepath.Dir(v.contextEntry.ResumeTarget)
		_ = v.app.History.AddHiddenFolder(dir)
		v.mw.LocalMedia.Refresh()
		v.Refresh()
		v.mw.ShowToast(state.Tr("history.hideFolder", "Hide Folder") + ": " + filepath.Base(dir))
	}
	actHide.ConnectActivate(&v.onCtxHide)
	grp.AddAction(actHide)

	actRemove := gio.NewSimpleAction("remove", nil)
	v.onCtxRemove = func(_ gio.SimpleAction, _ uintptr) {
		if v.contextEntry == nil {
			return
		}
		id := v.contextEntry.ID
		title := v.contextEntry.Title
		_ = v.app.History.Remove(id)
		v.contextEntry = nil
		v.Refresh()
		v.mw.ShowToast(title)
	}
	actRemove.ConnectActivate(&v.onCtxRemove)
	grp.AddAction(actRemove)

	v.Root.InsertActionGroup("histcard", grp)

	pop := gtk.NewPopoverMenuFromModel(&gio.NewMenu().MenuModel)
	pop.SetHasArrow(true)
	pop.SetParent(&v.Root.Widget)
	v.contextPopover = pop

	right := gtk.NewGestureClick()
	right.SetButton(3)
	v.onRightClick = func(_ gtk.GestureClick, _ int32, x, y float64) {
		child := flow.GetChildAtPos(int32(x), int32(y))
		if child == nil {
			return
		}
		idx := int(child.GetIndex())
		if idx < 0 || idx >= len(v.displayedEntries) {
			return
		}
		cp := v.displayedEntries[idx]
		v.contextEntry = &cp
		v.selectedEntryID = cp.ID

		menu := gio.NewMenu()
		menu.Append(state.Tr("history.resume", "Resume"), "histcard.resume")
		if cp.SourceKind == "local" && !strings.HasPrefix(cp.ResumeTarget, "demo://") {
			menu.Append(revealInFolderLabel(), "histcard.reveal")
			menu.Append(state.Tr("history.hideFolder", "Hide Folder"), "histcard.hide")
		}
		menu.Append(state.Tr("history.remove", "Remove"), "histcard.remove")
		v.contextPopover.SetMenuModel(&menu.MenuModel)
		rx, ry := x, y
		flow.TranslateCoordinates(&v.Root.Widget, x, y, &rx, &ry)
		rect := gdk.Rectangle{X: int32(rx), Y: int32(ry), Width: 1, Height: 1}
		v.contextPopover.SetPointingTo(&rect)
		v.contextPopover.Popup()
	}
	right.ConnectPressed(&v.onRightClick)
	flow.AddController(&right.EventController)
}

func (v *RecentlyEnjoyedView) revealFolder(dir string) {
	launcher := gtk.NewUriLauncher("file://" + dir)
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		ok, err := launcher.LaunchFinish(wrapAsyncResult(resPtr))
		if err != nil || !ok {
			v.mw.ShowToast(state.Tr("action.openInDefaultApp", "Open folder failed"))
		}
	})
	launcher.Launch(&v.mw.Win.Window, nil, cb, token)
}

func (v *RecentlyEnjoyedView) FocusSearch() {
	if v.searchEntry != nil {
		v.searchEntry.GrabFocus()
	}
}

func (v *RecentlyEnjoyedView) setFilter(f string, activeIdx int) {
	v.filter = f
	for i, b := range v.filterBs {
		if i == activeIdx {
			b.RemoveCssClass("flat")
			b.AddCssClass("suggested-action")
		} else {
			b.RemoveCssClass("suggested-action")
			b.AddCssClass("flat")
		}
	}
	v.Refresh()
}

func filterHistoryEntries(entries []coreabi.WatchHistoryEntry, hiddenFolders []string, filter, query string, isHidden func(string, []string) bool) []coreabi.WatchHistoryEntry {
	q := strings.ToLower(strings.TrimSpace(query))
	out := make([]coreabi.WatchHistoryEntry, 0, len(entries))
	for _, entry := range entries {
		if entry.SourceKind == "local" && len(hiddenFolders) > 0 && !strings.HasPrefix(entry.ResumeTarget, "demo://") {
			if isHidden != nil && isHidden(entry.ResumeTarget, hiddenFolders) {
				continue
			}
		}
		cat := state.EntryCategory(entry)
		if filter != "all" && cat != filter {
			continue
		}
		if q != "" {
			sub := ""
			if entry.Subtitle != nil {
				sub = *entry.Subtitle
			}
			if !strings.Contains(strings.ToLower(entry.Title), q) && !strings.Contains(strings.ToLower(sub), q) {
				continue
			}
		}
		out = append(out, entry)
	}
	return out
}

func (v *RecentlyEnjoyedView) Refresh() {
	for _, ws := range v.coverSlots {
		var empty *gdk.MemoryTexture
		if ws.backdrop != nil {
			ws.backdrop.SetPaintable(empty)
			ws.backdrop.Unref()
		}
		if ws.pic != nil {
			ws.pic.SetPaintable(empty)
			ws.pic.Unref()
		}
		if ws.plate != nil {
			ws.plate.Unref()
		}
	}
	v.coverSlots = map[string]coverSlotWidgets{}
	clearFlowBoxChildren(v.flow)
	v.displayedEntries = nil

	now := time.Now()
	hidden := v.app.History.HiddenFolderPaths()
	isHidden := func(path string, folders []string) bool {
		if v.app.Kernel != nil {
			if res, err := v.app.Kernel.IsPathHidden(path, folders); err == nil {
				return res.Hidden
			}
		}
		return state.IsPathHidden(path, folders)
	}
	visible := filterHistoryEntries(v.app.History.Entries(), hidden, v.filter, v.query, isHidden)
	for i, entry := range visible {
		v.displayedEntries = append(v.displayedEntries, entry)
		v.appendCard(entry, i, now)
	}

	if len(visible) == 0 {
		v.statusStack.SetVisibleChildName("empty")
	} else {
		v.statusStack.SetVisibleChildName("grid")
	}
}

func (v *RecentlyEnjoyedView) entryChannelLabel(entry coreabi.WatchHistoryEntry) (name, iconName string) {
	if entry.SourceKind == "local" {
		return state.Tr("history.localSource", "Local"), "folder-videos-symbolic"
	}
	if entry.SourceKind == "url" || strings.Contains(strings.ToLower(entry.SourcePluginID), "podcast") {
		if strings.Contains(strings.ToLower(entry.SourcePluginID), "podcast") {
			return state.Tr("nav.podcasts", "Podcasts"), "audio-input-microphone-symbolic"
		}
		return state.Tr("history.urlSource", "Stream"), "applications-multimedia-symbolic"
	}
	if ch := v.app.Catalog.FindByPluginID(entry.SourcePluginID); ch != nil {
		return ch.Name(), channelSymbolIconName(*ch)
	}
	return state.Tr("history.urlSource", "Stream"), channelSymbolIconForPluginID(entry.SourcePluginID, "applications-multimedia-symbolic")
}

func (v *RecentlyEnjoyedView) appendCard(entry coreabi.WatchHistoryEntry, idx int, now time.Time) {
	card := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("rowPadV", 6))
	card.AddCssClass("scena-media-card")
	card.SetValign(gtk.AlignStartValue)
	setA11yLabel(card, entry.Title)

	aspect := "landscape"
	if entry.CoverAspect != nil && *entry.CoverAspect != "" {
		aspect = *entry.CoverAspect
	}
	chName, chIcon := v.entryChannelLabel(entry)

	aspectFrame := gtk.NewAspectFrame(0.5, 0.5, 16.0/10.0, false)
	aspectFrame.SetObeyChild(false)
	aspectFrame.SetHexpand(true)
	aspectFrame.SetValign(gtk.AlignStartValue)

	overlay := gtk.NewOverlay()
	overlay.AddCssClass("scena-art-frame")
	overlay.SetOverflow(gtk.OverflowHiddenValue)

	slot := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("none", 0))
	switch idx % 3 {
	case 1:
		slot.AddCssClass("scena-poster-slot-alt")
	case 2:
		slot.AddCssClass("scena-poster-slot-warm")
	default:
		slot.AddCssClass("scena-poster-slot")
	}
	slot.SetHexpand(true)
	slot.SetVexpand(true)

	// Atmospheric blurred backdrop layer fills the slot behind inset 2:3 posters / 1:1 album covers.
	backdropPic := gtk.NewPicture()
	backdropPic.SetCanShrink(true)
	backdropPic.SetHexpand(true)
	backdropPic.SetVexpand(true)
	backdropPic.SetContentFit(gtk.ContentFitCoverValue)
	backdropPic.SetVisible(false)

	// Crisp foreground artwork layer (inset aspect-correct for poster/square, cover for landscape).
	pic := gtk.NewPicture()
	pic.AddCssClass("scena-cover-image")
	pic.SetCanShrink(true)
	pic.SetHexpand(true)
	pic.SetVexpand(true)
	if aspect == "poster" || aspect == "square" {
		pic.SetContentFit(gtk.ContentFitContainValue)
		pic.SetMarginTop(SpinaSpacePx("rowPadV", 6))
		pic.SetMarginBottom(SpinaSpacePx("rowPadV", 6))
		pic.SetMarginStart(SpinaSpacePx("wallGutter", 10))
		pic.SetMarginEnd(SpinaSpacePx("wallGutter", 10))
	} else {
		pic.SetContentFit(gtk.ContentFitCoverValue)
	}
	pic.SetVisible(false)

	// Plated rounded-square brand emblem fallback (matches macOS ChannelIconBadge.history).
	plate := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("none", 0))
	plate.AddCssClass("scena-plate-fallback")
	plate.SetSizeRequest(60, 60)
	plate.SetHalign(gtk.AlignCenterValue)
	plate.SetValign(gtk.AlignCenterValue)
	plate.SetVexpand(true)
	plateIcon := gtk.NewImageFromIconName(chIcon)
	plateIcon.AddCssClass("scena-plate-icon")
	plateIcon.SetPixelSize(SpinaSpacePx("wallTileBarHeight", 30))
	plateIcon.SetHexpand(true)
	plateIcon.SetVexpand(true)
	plateIcon.SetHalign(gtk.AlignCenterValue)
	plateIcon.SetValign(gtk.AlignCenterValue)
	plate.Append(&plateIcon.Widget)

	artStack := gtk.NewOverlay()
	artStack.SetHexpand(true)
	artStack.SetVexpand(true)
	artStack.SetChild(&slot.Widget)
	artStack.AddOverlay(&backdropPic.Widget)
	artStack.AddOverlay(&pic.Widget)
	artStack.AddOverlay(&plate.Widget)

	// Subtle bottom vignette scrim keeps progress/pill overlays crisp.
	scrim := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("none", 0))
	scrim.AddCssClass("scena-art-scrim")
	scrim.SetHexpand(true)
	scrim.SetVexpand(true)
	artStack.AddOverlay(&scrim.Widget)

	overlay.SetChild(&artStack.Widget)

	backdropPic.Ref()
	pic.Ref()
	plate.Ref()
	v.coverSlots[entry.ID] = coverSlotWidgets{
		backdrop: backdropPic,
		pic:      pic,
		plate:    plate,
		aspect:   aspect,
	}

	if entry.ArtworkPathOrURL != nil && *entry.ArtworkPathOrURL != "" {
		entryID := entry.ID
		referer := ""
		if v.app.Kernel != nil && entry.SourceKind == "webChannel" {
			if ch := v.app.Catalog.FindByPluginID(entry.SourcePluginID); ch != nil {
				selRegion := v.app.Prefs.GetSelectedRegion(ch.PluginID(), ch.Descriptor.DefaultRegionID)
				if cov, err := v.app.Kernel.ResolveCover(&ch.Descriptor, entry.ResumeTarget, "channelOrigin", selRegion); err == nil && cov.RefererURL != nil {
					referer = *cov.RefererURL
				}
			}
		}
		localPath := v.covers.resolveLocalWithReferer(*entry.ArtworkPathOrURL, referer, func(fetchedPath string) {
			v.app.dispatchUI(func() {
				v.applyCoverInPlace(entryID, fetchedPath)
			})
		})
		if localPath != "" {
			v.applyCoverInPlace(entryID, localPath)
		}
	}

	// Top-right IMDb rating badge (crisp gold pill; also enriched asynchronously when missing).
	rBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpinaSpacePx("xs", 4))
	rBox.SetHalign(gtk.AlignEndValue)
	rBox.SetValign(gtk.AlignStartValue)
	rBox.SetMarginTop(SpaceSM)
	rBox.SetMarginEnd(SpaceSM)
	rLbl := gtk.NewLabel("")
	rLbl.AddCssClass("scena-rating-badge")
	rLbl.AddCssClass("numeric")
	rLbl.SetVisible(entry.IMDbRating != nil)
	if entry.IMDbRating != nil {
		rLbl.SetText(fmt.Sprintf("%s %.1f", state.Tr("ratings.imdbShort", "IMDb"), *entry.IMDbRating))
	}
	dLbl := gtk.NewLabel("")
	dLbl.AddCssClass("scena-douban-badge")
	dLbl.AddCssClass("numeric")
	dLbl.SetVisible(false)
	rBox.Append(&rLbl.Widget)
	rBox.Append(&dLbl.Widget)
	overlay.AddOverlay(&rBox.Widget)

	if v.app.Ratings != nil && (v.app.Ratings.EffectiveTMDBKey() != "" || v.app.Prefs.Snapshot().DoubanEnabled) && (entry.IMDbRating == nil || entry.ArtworkPathOrURL == nil || *entry.ArtworkPathOrURL == "") && entry.SourceKind != "podcast" {
		entCopy := entry
		rLblRef := rLbl
		dLblRef := dLbl
		rLblRef.Ref()
		dLblRef.Ref()
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			res := v.app.Ratings.LookupTitle(ctx, entCopy.Title, "", "movie", nil, "", "", nil, nil, nil)
			v.app.dispatchUI(func() {
				defer rLblRef.Unref()
				defer dLblRef.Unref()
				if res.IMDbScore != nil {
					rLblRef.SetText(fmt.Sprintf("%s %.1f", state.Tr("ratings.imdbShort", "IMDb"), *res.IMDbScore))
					rLblRef.SetVisible(true)
				}
				if res.DoubanScore != nil && v.app.Prefs.Snapshot().ShowDoubanInToolbar {
					dLblRef.SetText(fmt.Sprintf("%s %.1f", state.Tr("ratings.doubanShort", "Douban"), *res.DoubanScore))
					dLblRef.SetVisible(true)
				}
				if res.PosterURL != "" && (entCopy.ArtworkPathOrURL == nil || *entCopy.ArtworkPathOrURL == "") {
					v.covers.resolveLocal(res.PosterURL, func(fetchedPath string) {
						v.app.dispatchUI(func() {
							v.applyCoverInPlace(entCopy.ID, fetchedPath)
						})
					})
				}
			})
		}()
	}

	hasProgress := entry.PositionSeconds != nil && entry.DurationSeconds != nil && *entry.DurationSeconds > 0
	if hasProgress {
		frac := *entry.PositionSeconds / *entry.DurationSeconds
		if frac < 0 {
			frac = 0
		}
		if frac > 1 {
			frac = 1
		}
		// Edge-to-edge bottom accent progress bar pinned cleanly to artwork bottom.
		pb := gtk.NewProgressBar()
		pb.AddCssClass("scena-progress-edge")
		pb.SetFraction(frac)
		pb.SetHexpand(true)
		pb.SetHalign(gtk.AlignFillValue)
		pb.SetValign(gtk.AlignEndValue)
		overlay.AddOverlay(&pb.Widget)
	} else {
		// Clean "Resume on <Channel>" pill only when there is no progress bar.
		resumeBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpinaSpacePx("xs", 4))
		resumeBox.SetHalign(gtk.AlignStartValue)
		resumeBox.SetValign(gtk.AlignEndValue)
		resumeBox.SetMarginBottom(SpaceSM)
		resumeBox.SetMarginStart(SpaceSM)
		resumeLbl := gtk.NewLabel(trFmt("history.resumeOnFormat", "Resume on %s", chName))
		resumeLbl.AddCssClass("scena-resume-chip")
		resumeBox.Append(&resumeLbl.Widget)
		overlay.AddOverlay(&resumeBox.Widget)
	}

	aspectFrame.SetChild(&overlay.Widget)
	card.Append(&aspectFrame.Widget)

	title := gtk.NewLabel(entry.Title)
	title.SetXalign(0)
	title.SetEllipsize(pango.EllipsizeEndValue)
	title.AddCssClass("heading")
	card.Append(&title.Widget)

	metaRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	subText := chName
	if entry.Subtitle != nil && *entry.Subtitle != "" {
		subText = *entry.Subtitle
	}
	sub := gtk.NewLabel(subText)
	sub.SetXalign(0)
	sub.SetHexpand(true)
	sub.SetEllipsize(pango.EllipsizeEndValue)
	sub.AddCssClass("caption")
	sub.AddCssClass("dim-label")
	metaRow.Append(&sub.Widget)

	if rel := formatRelativeTime(entry.LastWatchedAt, now); rel != "" {
		relLbl := gtk.NewLabel(rel)
		relLbl.AddCssClass("caption")
		relLbl.AddCssClass("dim-label")
		relLbl.AddCssClass("numeric")
		relLbl.SetXalign(1)
		metaRow.Append(&relLbl.Widget)
	}
	card.Append(&metaRow.Widget)

	v.flow.Insert(&card.Widget, -1)
}

func (v *RecentlyEnjoyedView) applyCoverInPlace(entryID, localPath string) {
	widgets, ok := v.coverSlots[entryID]
	if !ok || widgets.pic == nil || localPath == "" {
		return
	}
	tex, err := gdk.NewTextureFromFilename(localPath)
	if err != nil || tex == nil {
		return
	}
	needsBackdrop := widgets.aspect == "poster" || widgets.aspect == "square"
	if !needsBackdrop {
		if iw, ih, ok := imageDimensions(localPath); ok && ih > 0 {
			ratio := float64(iw) / float64(ih)
			if ratio < 1.25 {
				needsBackdrop = true
			}
		}
	}
	if needsBackdrop {
		widgets.pic.SetContentFit(gtk.ContentFitContainValue)
		widgets.pic.SetMarginTop(SpinaSpacePx("rowPadV", 6))
		widgets.pic.SetMarginBottom(SpinaSpacePx("rowPadV", 6))
		widgets.pic.SetMarginStart(SpinaSpacePx("wallGutter", 10))
		widgets.pic.SetMarginEnd(SpinaSpacePx("wallGutter", 10))
		if widgets.backdrop != nil {
			if blurTex := makeBlurBackdropTexture(localPath, 64, 40); blurTex != nil {
				widgets.backdrop.SetPaintable(blurTex)
				blurTex.Unref()
				widgets.backdrop.SetVisible(true)
			}
		}
	} else {
		widgets.pic.SetContentFit(gtk.ContentFitCoverValue)
	}
	widgets.pic.SetPaintable(tex)
	tex.Unref()
	widgets.pic.SetVisible(true)
	if widgets.plate != nil {
		widgets.plate.SetVisible(false)
	}
}

func (v *RecentlyEnjoyedView) resumeEntry(entry coreabi.WatchHistoryEntry) {
	if entry.SourceKind == "webChannel" {
		if ch := v.app.Catalog.FindByPluginID(entry.SourcePluginID); ch != nil {
			v.mw.OpenChannelAtURL(ch.Slug, entry.ResumeTarget)
			return
		}
	}
	if strings.HasPrefix(entry.ResumeTarget, "demo://") {
		v.mw.Navigate(models.Route{Kind: "cinema"})
		v.mw.ShowToast(state.Tr("action.openFile", "Open File…") + " · " + entry.Title)
		return
	}
	seek := 0.0
	if entry.PositionSeconds != nil && *entry.PositionSeconds > 0 {
		seek = *entry.PositionSeconds
	}
	art := ""
	if entry.ArtworkPathOrURL != nil {
		art = *entry.ArtworkPathOrURL
	}
	v.mw.Navigate(models.Route{Kind: "cinema"})
	v.mw.Cinema.OpenMediaWithArtwork(entry.ResumeTarget, entry.Title, "", art, seek)
}

func revealInFolderLabel() string {
	return state.Tr("library.revealInFolder", "Reveal in Folder")
}
