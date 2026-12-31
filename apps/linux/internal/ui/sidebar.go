package ui

import (
	"fmt"
	"slices"
	"strings"

	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"codeberg.org/puregotk/puregotk/v4/pango"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

type sidebarItem struct {
	route    models.Route
	label    string
	icon     string
	pluginID string
	homeURL  string
	isCustom bool
	isPinned bool
	isMuted  bool
	isLive   bool
}

type sidebarRowHandle struct {
	route     models.Route
	pluginID  string
	isNowPlay bool
	img       *gtk.Image
	lbl       *gtk.Label
	badge     *gtk.Label
	muteBtn   *gtk.Button
}

type SidebarView struct {
	Root         *gtk.Box
	ListBox      *gtk.ListBox
	items        []sidebarItem
	rowHandles   []sidebarRowHandle
	onSelect     func(models.Route)
	onCtxAction  func(action string, item sidebarItem)
	onInlineMute func(item sidebarItem)
	ctxTarget    *sidebarItem
	ctxPopover   *gtk.PopoverMenu
	lastOpts     SidebarFilterOptions
	suppressEmit bool

	rowSelected  func(gtk.ListBox, uintptr)
	onRightClick func(gtk.GestureClick, int32, float64, float64)
	onActPin     func(gio.SimpleAction, uintptr)
	onActBrowser func(gio.SimpleAction, uintptr)
	onActCopy    func(gio.SimpleAction, uintptr)
	onActMute    func(gio.SimpleAction, uintptr)
	onActWall    func(gio.SimpleAction, uintptr)
	onActSignOut func(gio.SimpleAction, uintptr)
	onActRowMute func(gio.SimpleAction, uintptr)
}

// SidebarFilterOptions configures pinned, secret, badges, live-playing indicator, and master visibility.
type SidebarFilterOptions struct {
	MasterEnabled        bool
	PinnedIDs            []string
	MutedIDs             []string
	IsVisible            func(string) bool
	IsSecret             func(string) bool
	SecretRevealed       bool
	RecentlyCount        int
	LocalMediaCount      int
	UnplayedPodcasts     int
	NowPlayingActive     bool
	NowPlayingTitle      string
	NowPlayingMuted      bool
	ActiveAudioKind      string // "cinema" | "videowall" | "channel"
	ActiveAudioChannelID string
}

func NewSidebarView(channels []models.ChannelInfo, isEnabled func(string) bool, onSelect func(models.Route)) *SidebarView {
	sv := &SidebarView{onSelect: onSelect}
	root := gtk.NewBox(gtk.OrientationVerticalValue, 0)
	sv.Root = root

	sv.setupActions()

	scroller := gtk.NewScrolledWindow()
	scroller.SetVexpand(true)
	scroller.SetPolicy(gtk.PolicyNeverValue, gtk.PolicyAutomaticValue)

	list := gtk.NewListBox()
	list.AddCssClass("navigation-sidebar")
	list.SetSelectionMode(gtk.SelectionSingleValue)
	setA11yLabel(list, state.Tr("a11y.mainNavigation", "Main Navigation"))
	sv.ListBox = list

	sv.RebuildWithOptions(channels, SidebarFilterOptions{
		MasterEnabled: true,
		IsVisible:     isEnabled,
	})

	sv.rowSelected = func(_ gtk.ListBox, rowPtr uintptr) {
		if sv.suppressEmit || rowPtr == 0 {
			return
		}
		row := gtk.ListBoxRowNewFromInternalPtr(rowPtr)
		if row == nil {
			return
		}
		idx := int(row.GetIndex())
		if idx < 0 || idx >= len(sv.items) {
			return
		}
		it := sv.items[idx]
		if it.route.Kind == "" {
			return
		}
		if sv.onSelect != nil {
			sv.onSelect(it.route)
		}
	}
	list.ConnectRowSelected(&sv.rowSelected)

	rclick := gtk.NewGestureClick()
	rclick.SetButton(3)
	sv.onRightClick = func(_ gtk.GestureClick, _ int32, x, y float64) {
		row := sv.ListBox.GetRowAtY(int32(y))
		if row == nil {
			return
		}
		idx := int(row.GetIndex())
		if idx < 0 || idx >= len(sv.items) {
			return
		}
		it := sv.items[idx]
		if it.route.Kind == "" {
			return
		}
		cp := it
		sv.ctxTarget = &cp
		sv.showContextMenu(cp, int32(x), int32(y))
	}
	rclick.ConnectPressed(&sv.onRightClick)
	list.AddController(&rclick.EventController)

	scroller.SetChild(&list.Widget)
	root.Append(&scroller.Widget)
	return sv
}

func (sv *SidebarView) SetCallbacks(onCtxAction func(action string, item sidebarItem), onInlineMute func(item sidebarItem)) {
	sv.onCtxAction = onCtxAction
	sv.onInlineMute = onInlineMute
}

func (sv *SidebarView) setupActions() {
	grp := gio.NewSimpleActionGroup()

	add := func(name string, cb *func(gio.SimpleAction, uintptr)) {
		act := gio.NewSimpleAction(name, nil)
		act.ConnectActivate(cb)
		grp.AddAction(act)
	}
	sv.onActPin = func(_ gio.SimpleAction, _ uintptr) {
		if sv.ctxTarget != nil && sv.onCtxAction != nil {
			sv.onCtxAction("pin", *sv.ctxTarget)
		}
	}
	sv.onActBrowser = func(_ gio.SimpleAction, _ uintptr) {
		if sv.ctxTarget != nil && sv.onCtxAction != nil {
			sv.onCtxAction("open-browser", *sv.ctxTarget)
		}
	}
	sv.onActCopy = func(_ gio.SimpleAction, _ uintptr) {
		if sv.ctxTarget != nil && sv.onCtxAction != nil {
			sv.onCtxAction("copy-link", *sv.ctxTarget)
		}
	}
	sv.onActMute = func(_ gio.SimpleAction, _ uintptr) {
		if sv.ctxTarget != nil && sv.onCtxAction != nil {
			sv.onCtxAction("mute", *sv.ctxTarget)
		}
	}
	sv.onActWall = func(_ gio.SimpleAction, _ uintptr) {
		if sv.ctxTarget != nil && sv.onCtxAction != nil {
			sv.onCtxAction("send-wall", *sv.ctxTarget)
		}
	}
	sv.onActSignOut = func(_ gio.SimpleAction, _ uintptr) {
		if sv.ctxTarget != nil && sv.onCtxAction != nil {
			sv.onCtxAction("sign-out", *sv.ctxTarget)
		}
	}

	add("pin", &sv.onActPin)
	add("open-browser", &sv.onActBrowser)
	add("copy-link", &sv.onActCopy)
	add("mute", &sv.onActMute)
	add("send-wall", &sv.onActWall)
	add("sign-out", &sv.onActSignOut)

	vt := glib.NewVariantType("i")
	muteIdxAct := gio.NewSimpleAction("rowmute", vt)
	vt.Free()
	sv.onActRowMute = func(_ gio.SimpleAction, paramPtr uintptr) {
		idx, ok := variantInt32FromPtr(paramPtr)
		if !ok {
			return
		}
		if idx >= 0 && idx < len(sv.items) && sv.onInlineMute != nil {
			sv.onInlineMute(sv.items[idx])
		}
	}
	muteIdxAct.ConnectActivate(&sv.onActRowMute)
	grp.AddAction(muteIdxAct)

	sv.Root.InsertActionGroup("sb", grp)
}

func (sv *SidebarView) showContextMenu(it sidebarItem, x, y int32) {
	menu := gio.NewMenu()
	if it.route.Kind == "channel" {
		if it.isPinned {
			menu.Append(state.Tr("nav.unpin", "Unpin"), "sb.pin")
		} else {
			menu.Append(state.Tr("nav.pin", "Pin to Top"), "sb.pin")
		}
		menu.Append(state.Tr("webChannel.openInBrowser", "Open in Browser"), "sb.open-browser")
		menu.Append(state.Tr("action.copyLink", "Copy Link"), "sb.copy-link")
		if it.isMuted {
			menu.Append(state.Tr("nav.unmuteSource", "Unmute"), "sb.mute")
		} else {
			menu.Append(state.Tr("nav.muteSource", "Mute"), "sb.mute")
		}
		menu.Append(state.Tr("webChannel.sendToVideoWall", "Send to Wall"), "sb.send-wall")
		menu.Append(state.Tr("webChannel.signOutShort", "Sign Out"), "sb.sign-out")
	} else {
		if it.isMuted {
			menu.Append(state.Tr("nav.unmuteSource", "Unmute"), "sb.mute")
		} else {
			menu.Append(state.Tr("nav.muteSource", "Mute"), "sb.mute")
		}
	}
	if sv.ctxPopover == nil {
		pop := gtk.NewPopoverMenuFromModel(&menu.MenuModel)
		pop.SetHasArrow(false)
		pop.SetParent(&sv.ListBox.Widget)
		sv.ctxPopover = pop
	} else {
		sv.ctxPopover.SetMenuModel(&menu.MenuModel)
	}
	rect := gdk.Rectangle{X: x, Y: y, Width: 1, Height: 1}
	sv.ctxPopover.SetPointingTo(&rect)
	sv.ctxPopover.Popup()
	menu.Unref()
}

func (sv *SidebarView) Rebuild(channels []models.ChannelInfo, isEnabled func(string) bool) {
	sv.RebuildWithOptions(channels, SidebarFilterOptions{
		MasterEnabled: true,
		IsVisible:     isEnabled,
	})
}

func (sv *SidebarView) RebuildWithOptions(channels []models.ChannelInfo, opts SidebarFilterOptions) {
	sv.suppressEmit = true
	sv.lastOpts = opts
	defer func() { sv.suppressEmit = false }()

	clearListBoxChildren(sv.ListBox)
	sv.items = nil
	sv.rowHandles = nil

	sv.appendHeader(strings.ToUpper(state.Tr("nav.library", "LIBRARY")))
	sv.appendNavRowRich(sidebarItem{
		route: models.Route{Kind: "recently-enjoyed"},
		label: state.Tr("nav.recentlyWatched", "Recently Enjoyed"),
		icon:  "document-open-recent-symbolic",
	}, opts.RecentlyCount, false)

	// Dynamic Now Playing row only when media is active (replaces permanent idle Cinema Player).
	if opts.NowPlayingActive {
		lbl := state.Tr("nav.nowPlaying", "Now Playing")
		if strings.TrimSpace(opts.NowPlayingTitle) != "" {
			lbl = opts.NowPlayingTitle
		}
		npRoute := models.Route{Kind: "cinema"}
		if opts.ActiveAudioKind == "videowall" {
			npRoute = models.Route{Kind: "videowall"}
		} else if opts.ActiveAudioKind == "channel" && opts.ActiveAudioChannelID != "" {
			npRoute = models.Route{Kind: "channel", ChannelID: opts.ActiveAudioChannelID}
		}
		sv.appendNavRowRich(sidebarItem{
			route:   npRoute,
			label:   lbl,
			icon:    "media-playback-start-symbolic",
			isLive:  true,
			isMuted: opts.NowPlayingMuted,
		}, 0, false)
	}

	sv.appendNavRowRich(sidebarItem{
		route: models.Route{Kind: "local-media"},
		label: state.Tr("nav.localMedia", "Local Media"),
		icon:  "folder-videos-symbolic",
	}, opts.LocalMediaCount, false)

	// Pinned channels section.
	if opts.MasterEnabled && len(opts.PinnedIDs) > 0 {
		shown := 0
		for _, pid := range opts.PinnedIDs {
			for _, ch := range channels {
				if ch.PluginID() != pid {
					continue
				}
				if opts.IsVisible != nil && !opts.IsVisible(ch.PluginID()) {
					continue
				}
				if shown == 0 {
					sv.appendHeader(strings.ToUpper(state.Tr("nav.pinned", "PINNED")))
				}
				sv.appendChannelRow(ch, opts, true)
				shown++
			}
		}
	}

	// SECRET section (revealed via Ctrl+Alt+Shift+H).
	if opts.MasterEnabled && opts.SecretRevealed {
		shown := 0
		for _, ch := range channels {
			if opts.IsSecret == nil || !opts.IsSecret(ch.PluginID()) {
				continue
			}
			if opts.IsVisible != nil && !opts.IsVisible(ch.PluginID()) {
				continue
			}
			if shown == 0 {
				sv.appendHeader(strings.ToUpper(state.Tr("nav.sectionSecret", "SECRET")))
			}
			sv.appendChannelRow(ch, opts, false)
			shown++
		}
	}

	// WATCHING: Video Wall + built-in watching channels.
	sv.appendHeader(strings.ToUpper(state.Tr("nav.sectionVideo", "WATCHING")))
	sv.appendNavRowRich(sidebarItem{
		route:   models.Route{Kind: "videowall"},
		label:   state.Tr("nav.tubeWall", "Wall"),
		icon:    "view-grid-symbolic",
		isLive:  opts.ActiveAudioKind == "videowall" && opts.NowPlayingActive,
		isMuted: opts.ActiveAudioKind == "videowall" && opts.NowPlayingMuted,
	}, 0, false)
	if opts.MasterEnabled {
		sv.appendFilteredChannels(channels, models.SectionWatching, opts, false, false)
	}

	// LISTENING: Podcasts (with unplayed badge) + built-in listening channels.
	sv.appendHeader(strings.ToUpper(state.Tr("nav.sectionAudio", "LISTENING")))
	sv.appendNavRowRich(sidebarItem{
		route: models.Route{Kind: "podcasts"},
		label: state.Tr("nav.podcasts", "Podcasts"),
		icon:  "audio-input-microphone-symbolic",
	}, opts.UnplayedPodcasts, opts.UnplayedPodcasts > 0)
	if opts.MasterEnabled {
		sv.appendFilteredChannels(channels, models.SectionListening, opts, false, false)
	}

	// READING: built-in reading channels.
	if opts.MasterEnabled && sv.countFilteredChannels(channels, models.SectionReading, opts, false, false) > 0 {
		sv.appendHeader(strings.ToUpper(state.Tr("nav.sectionReading", "READING")))
		sv.appendFilteredChannels(channels, models.SectionReading, opts, false, false)
	}

	// OTHER: custom user-added channels.
	if opts.MasterEnabled && sv.countFilteredChannels(channels, "", opts, false, true) > 0 {
		sv.appendHeader(strings.ToUpper(state.Tr("nav.sectionOther", "OTHER")))
		sv.appendFilteredChannels(channels, "", opts, false, true)
	}
}

func (sv *SidebarView) appendChannelRow(ch models.ChannelInfo, opts SidebarFilterOptions, isPinned bool) {
	isLive := opts.ActiveAudioKind == "channel" && (opts.ActiveAudioChannelID == ch.Slug || opts.ActiveAudioChannelID == ch.PluginID())
	isMuted := slices.Contains(opts.MutedIDs, ch.PluginID()) || (isLive && opts.NowPlayingMuted)
	sv.appendNavRowRich(sidebarItem{
		route:    models.Route{Kind: "channel", ChannelID: ch.Slug},
		label:    ch.Name(),
		icon:     channelSymbolIconName(ch),
		pluginID: ch.PluginID(),
		homeURL:  ch.Descriptor.HomeURL,
		isCustom: ch.IsCustom,
		isPinned: isPinned,
		isMuted:  isMuted,
		isLive:   isLive,
	}, 0, false)
}

func channelIcon(ch models.ChannelInfo) string {
	return channelSymbolIconName(ch)
}

func (sv *SidebarView) countFilteredChannels(channels []models.ChannelInfo, sec models.ChannelSection, opts SidebarFilterOptions, onlySecret, onlyCustom bool) int {
	n := 0
	for _, ch := range channels {
		if onlyCustom {
			if !ch.IsCustom {
				continue
			}
		} else if ch.IsCustom || ch.Section != sec {
			continue
		}
		if opts.IsVisible != nil && !opts.IsVisible(ch.PluginID()) {
			continue
		}
		isSec := opts.IsSecret != nil && opts.IsSecret(ch.PluginID())
		if isSec != onlySecret {
			continue
		}
		if !onlySecret && slices.Contains(opts.PinnedIDs, ch.PluginID()) {
			continue
		}
		n++
	}
	return n
}

func (sv *SidebarView) appendFilteredChannels(channels []models.ChannelInfo, sec models.ChannelSection, opts SidebarFilterOptions, onlySecret, onlyCustom bool) {
	for _, ch := range channels {
		if onlyCustom {
			if !ch.IsCustom {
				continue
			}
		} else if ch.IsCustom || ch.Section != sec {
			continue
		}
		if opts.IsVisible != nil && !opts.IsVisible(ch.PluginID()) {
			continue
		}
		isSec := opts.IsSecret != nil && opts.IsSecret(ch.PluginID())
		if isSec != onlySecret {
			continue
		}
		if !onlySecret && slices.Contains(opts.PinnedIDs, ch.PluginID()) {
			continue
		}
		sv.appendChannelRow(ch, opts, false)
	}
}

func (sv *SidebarView) appendHeader(label string) {
	row := gtk.NewListBoxRow()
	row.SetSelectable(false)
	row.SetActivatable(false)
	lbl := gtk.NewLabel(label)
	lbl.SetXalign(0)
	lbl.AddCssClass("scena-section-label")
	row.SetChild(&lbl.Widget)
	sv.ListBox.Append(&row.Widget)
	sv.items = append(sv.items, sidebarItem{label: label})
	sv.rowHandles = append(sv.rowHandles, sidebarRowHandle{})
}

func (sv *SidebarView) appendNavRowRich(it sidebarItem, countBadge int, accentBadge bool) {
	rowIdx := len(sv.items)
	row := gtk.NewListBoxRow()
	setA11yLabel(row, it.label)
	box := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceSM)
	box.AddCssClass("scena-sidebar-row")

	img := gtk.NewImageFromIconName(it.icon)
	if it.isLive {
		img.AddCssClass("scena-live-dot")
	}
	lbl := gtk.NewLabel(it.label)
	lbl.SetXalign(0)
	lbl.SetEllipsize(pango.EllipsizeEndValue)
	lbl.SetHexpand(true)
	box.Append(&img.Widget)
	box.Append(&lbl.Widget)

	var muteBtn *gtk.Button
	var badgeLbl *gtk.Label
	if it.isLive || it.isMuted {
		mBtn := gtk.NewButtonFromIconName("audio-volume-high-symbolic")
		if it.isMuted {
			mBtn.SetIconName("audio-volume-muted-symbolic")
		}
		mBtn.AddCssClass("flat")
		mBtn.AddCssClass("scena-sidebar-mute")
		mBtn.SetTooltipText(state.Tr("a11y.toggleMute", "Mute / Unmute"))
		setA11yLabel(mBtn, state.Tr("a11y.toggleMute", "Mute / Unmute"))
		mBtn.SetActionName("sb.rowmute")
		tv := glib.NewVariantInt32(int32(rowIdx))
		mBtn.SetActionTargetValue(tv)
		box.Append(&mBtn.Widget)
		muteBtn = mBtn
	} else if countBadge > 0 {
		badge := gtk.NewLabel(fmt.Sprintf("%d", countBadge))
		badge.AddCssClass("numeric")
		if accentBadge {
			badge.AddCssClass("scena-count-badge-accent")
		} else {
			badge.AddCssClass("scena-count-badge")
		}
		badge.SetValign(gtk.AlignCenterValue)
		box.Append(&badge.Widget)
		badgeLbl = badge
	}

	isNowPlay := rowIdx == 2 && it.isLive && it.icon == "media-playback-start-symbolic"
	row.SetChild(&box.Widget)
	sv.ListBox.Append(&row.Widget)
	sv.items = append(sv.items, it)
	sv.rowHandles = append(sv.rowHandles, sidebarRowHandle{
		route:     it.route,
		pluginID:  it.pluginID,
		isNowPlay: isNowPlay,
		img:       img,
		lbl:       lbl,
		badge:     badgeLbl,
		muteBtn:   muteBtn,
	})
}

// UpdateBadgesAndNowPlaying updates sidebar count badges, live dots, Now Playing text, and mute
// icons strictly in place without clearing ListBox rows or losing scroll position.
// Returns false if structural rows changed and caller must fall back to RebuildWithOptions.
func (sv *SidebarView) UpdateBadgesAndNowPlaying(opts SidebarFilterOptions) bool {
	if len(sv.rowHandles) == 0 || len(sv.rowHandles) != len(sv.items) {
		return false
	}
	if opts.MasterEnabled != sv.lastOpts.MasterEnabled ||
		opts.SecretRevealed != sv.lastOpts.SecretRevealed ||
		opts.NowPlayingActive != sv.lastOpts.NowPlayingActive ||
		!slices.Equal(opts.PinnedIDs, sv.lastOpts.PinnedIDs) {
		return false
	}
	// If a badge transitions between 0 and >0 without an existing label widget, request rebuild once.
	needsBadgeWidget := func(routeKind string, count int) bool {
		if count <= 0 {
			return false
		}
		for _, h := range sv.rowHandles {
			if h.route.Kind == routeKind {
				return h.badge == nil
			}
		}
		return false
	}
	if needsBadgeWidget("recently-enjoyed", opts.RecentlyCount) ||
		needsBadgeWidget("local-media", opts.LocalMediaCount) ||
		needsBadgeWidget("podcasts", opts.UnplayedPodcasts) {
		return false
	}
	sv.lastOpts = opts
	for i := range sv.rowHandles {
		h := &sv.rowHandles[i]
		it := &sv.items[i]
		if h.isNowPlay {
			title := state.Tr("nav.nowPlaying", "Now Playing")
			if strings.TrimSpace(opts.NowPlayingTitle) != "" {
				title = opts.NowPlayingTitle
			}
			it.label = title
			it.isMuted = opts.NowPlayingMuted
			if h.lbl != nil {
				h.lbl.SetText(title)
			}
			if h.muteBtn != nil {
				if opts.NowPlayingMuted {
					h.muteBtn.SetIconName("audio-volume-muted-symbolic")
				} else {
					h.muteBtn.SetIconName("audio-volume-high-symbolic")
				}
			}
			continue
		}
		switch h.route.Kind {
		case "recently-enjoyed":
			if h.badge != nil {
				h.badge.SetText(fmt.Sprintf("%d", opts.RecentlyCount))
				h.badge.SetVisible(opts.RecentlyCount > 0)
			}
		case "local-media":
			if h.badge != nil {
				h.badge.SetText(fmt.Sprintf("%d", opts.LocalMediaCount))
				h.badge.SetVisible(opts.LocalMediaCount > 0)
			}
		case "podcasts":
			if h.badge != nil {
				h.badge.SetText(fmt.Sprintf("%d", opts.UnplayedPodcasts))
				h.badge.SetVisible(opts.UnplayedPodcasts > 0)
			}
		case "videowall":
			isLive := opts.ActiveAudioKind == "videowall" && opts.NowPlayingActive
			isMuted := opts.ActiveAudioKind == "videowall" && opts.NowPlayingMuted
			it.isLive = isLive
			it.isMuted = isMuted
			if h.img != nil {
				if isLive {
					h.img.AddCssClass("scena-live-dot")
				} else {
					h.img.RemoveCssClass("scena-live-dot")
				}
			}
			if h.muteBtn != nil {
				h.muteBtn.SetVisible(isLive || isMuted)
				if isMuted {
					h.muteBtn.SetIconName("audio-volume-muted-symbolic")
				} else {
					h.muteBtn.SetIconName("audio-volume-high-symbolic")
				}
			}
		case "channel":
			isLive := opts.ActiveAudioKind == "channel" && (opts.ActiveAudioChannelID == h.route.ChannelID || opts.ActiveAudioChannelID == h.pluginID)
			isMuted := slices.Contains(opts.MutedIDs, h.pluginID) || (isLive && opts.NowPlayingMuted)
			it.isLive = isLive
			it.isMuted = isMuted
			if h.img != nil {
				if isLive {
					h.img.AddCssClass("scena-live-dot")
				} else {
					h.img.RemoveCssClass("scena-live-dot")
				}
			}
			if h.muteBtn != nil {
				h.muteBtn.SetVisible(isLive || isMuted)
				if isMuted {
					h.muteBtn.SetIconName("audio-volume-muted-symbolic")
				} else {
					h.muteBtn.SetIconName("audio-volume-high-symbolic")
				}
			}
		}
	}
	return true
}

func (sv *SidebarView) SelectRoute(route models.Route) {
	sv.suppressEmit = true
	defer func() { sv.suppressEmit = false }()
	for i, it := range sv.items {
		if it.route.Kind == route.Kind && it.route.ChannelID == route.ChannelID {
			if row := sv.ListBox.GetRowAtIndex(int32(i)); row != nil {
				sv.ListBox.SelectRow(row)
			}
			return
		}
	}
}
