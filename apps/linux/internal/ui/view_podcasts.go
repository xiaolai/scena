package ui

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"encoding/xml"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"codeberg.org/puregotk/puregotk/v4/pango"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

type itunesSearchResult struct {
	CollectionName string `json:"collectionName"`
	ArtistName     string `json:"artistName"`
	FeedURL        string `json:"feedUrl"`
	ArtworkURL100  string `json:"artworkUrl100"`
}

type PodcastsView struct {
	Root              *gtk.Box
	app               *AppController
	mw                *MainWindow
	banner            *adw.Banner
	listBox           *gtk.ListBox
	episodeList       *gtk.ListBox
	searchList        *gtk.ListBox
	statusStack       *gtk.Stack
	detailStack       *gtk.Stack
	epHeroArt         *gtk.Image
	epShowTitle       *gtk.Label
	epShowSub         *gtk.Label
	epShowDesc        *gtk.Label
	epFilterBtns      [3]*gtk.ToggleButton
	epFilter          string
	epQuery           string
	expandedNotesID   string
	speedDrop         *gtk.DropDown
	voiceBtn          *gtk.ToggleButton
	epCtxPop          *gtk.PopoverMenu
	covers            *coverCache
	shows             []coreabi.PodcastShow
	filteredEpisodes  []coreabi.PodcastEpisode
	searchHits        []itunesSearchResult
	activeShow        *coreabi.PodcastShow
	activeEp          *coreabi.PodcastEpisode
	activeEpShowTitle string
	subscribeDlg      *adw.AlertDialog
	subscribeEnt      *gtk.Entry
	searchDlg         *adw.AlertDialog
	searchEnt         *gtk.Entry
	miniBar           *gtk.Box
	miniArtPic        *gtk.Image
	miniTitleLbl      *gtk.Label
	miniShowLbl       *gtk.Label
	miniPlayBtn       *gtk.Button
	suppressSpd       bool

	dlMu       sync.Mutex
	dlProgress map[string]float64

	speedNotify      notifySlot
	onSubscribeURL   func(gtk.Button)
	onSubscribeResp  func(adw.AlertDialog, string)
	onSearchDir      func(gtk.Button)
	onSearchResp     func(adw.AlertDialog, string)
	onSearchHit      func(gtk.ListBox, uintptr)
	onRefreshAll     func(gtk.Button)
	onImportRSS      func(gtk.Button)
	onImportOP       func(gtk.Button)
	onExportOP       func(gtk.Button)
	onRefreshShow    func(gtk.Button)
	onVoiceToggle    func(gtk.ToggleButton)
	onUnsubscribe    func(gtk.Button)
	onRowActivated   func(gtk.ListBox, uintptr)
	onEpActivated    func(gtk.ListBox, uintptr)
	onEpRightClick   func(gtk.GestureClick, int32, float64, float64)
	onFilterAll      func(gtk.ToggleButton)
	onFilterUnplay   func(gtk.ToggleButton)
	onFilterDL       func(gtk.ToggleButton)
	onEpSearch       func(gtk.SearchEntry)
	onEpPlay         func(gio.SimpleAction, uintptr)
	onEpDownload     func(gio.SimpleAction, uintptr)
	onEpDelete       func(gio.SimpleAction, uintptr)
	onEpNotes        func(gio.SimpleAction, uintptr)
	onEpTogglePlayed func(gio.SimpleAction, uintptr)
	onEpCopyLink     func(gio.SimpleAction, uintptr)
	onMiniBack       func(gtk.Button)
	onMiniPlay       func(gtk.Button)
	onMiniFwd        func(gtk.Button)
	onMiniCinema     func(gtk.Button)
}

func NewPodcastsView(app *AppController, mw *MainWindow) *PodcastsView {
	v := &PodcastsView{
		app:        app,
		mw:         mw,
		covers:     newCoverCache(),
		epFilter:   "all",
		dlProgress: map[string]float64{},
	}

	root := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("none", 0))
	v.Root = root
	v.setupEpisodeActions()

	banner := adw.NewBanner("")
	banner.SetRevealed(false)
	v.banner = banner
	root.Append(&banner.Widget)

	// Top action strip.
	barScroll := gtk.NewScrolledWindow()
	barScroll.SetPolicy(gtk.PolicyAutomaticValue, gtk.PolicyNeverValue)
	barScroll.SetPropagateNaturalWidth(false)
	bar := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	bar.AddCssClass("scena-toolbar-strip")

	searchBtn := gtk.NewButtonFromIconName("system-search-symbolic")
	searchBtn.SetTooltipText(state.Tr("podcasts.search", "Search iTunes Podcast Directory"))
	v.onSearchDir = func(_ gtk.Button) { v.PromptSearchDirectory() }
	searchBtn.ConnectClicked(&v.onSearchDir)
	bar.Append(&searchBtn.Widget)

	refreshBtn := gtk.NewButtonFromIconName("view-refresh-symbolic")
	refreshBtn.SetTooltipText(state.Tr("podcasts.refreshAllFeeds", "Refresh all HTTPS podcast feeds"))
	v.onRefreshAll = func(_ gtk.Button) { v.RefreshRemoteAll() }
	refreshBtn.ConnectClicked(&v.onRefreshAll)
	bar.Append(&refreshBtn.Widget)

	sp := gtk.NewBox(gtk.OrientationHorizontalValue, SpinaSpacePx("none", 0))
	sp.SetHexpand(true)
	bar.Append(&sp.Widget)

	subURLBtn := gtk.NewButtonWithLabel(state.Tr("podcasts.addFeed", "URL…"))
	subURLBtn.AddCssClass("suggested-action")
	v.onSubscribeURL = func(_ gtk.Button) { v.PromptSubscribeURL() }
	subURLBtn.ConnectClicked(&v.onSubscribeURL)
	bar.Append(&subURLBtn.Widget)

	opmlBtn := gtk.NewButtonWithLabel(state.Tr("podcasts.importShort", "OPML…"))
	v.onImportOP = func(_ gtk.Button) { v.PromptImportOPML() }
	opmlBtn.ConnectClicked(&v.onImportOP)
	bar.Append(&opmlBtn.Widget)

	expBtn := gtk.NewButtonWithLabel(state.Tr("podcasts.exportShort", "Export…"))
	v.onExportOP = func(_ gtk.Button) { v.PromptExportOPML() }
	expBtn.ConnectClicked(&v.onExportOP)
	bar.Append(&expBtn.Widget)

	rssBtn := gtk.NewButtonWithLabel("RSS…")
	v.onImportRSS = func(_ gtk.Button) { v.PromptImportRSS() }
	rssBtn.ConnectClicked(&v.onImportRSS)
	bar.Append(&rssBtn.Widget)
	barScroll.SetChild(&bar.Widget)
	root.Append(&barScroll.Widget)

	stack := gtk.NewStack()
	stack.SetVexpand(true)
	v.statusStack = stack

	// Page 1: Persistent 2-column Master-Detail split (Shows | Episodes).
	paned := gtk.NewPaned(gtk.OrientationHorizontalValue)
	paned.SetPosition(320)
	paned.SetVexpand(true)
	paned.SetHexpand(true)

	showScroll := gtk.NewScrolledWindow()
	showScroll.SetPolicy(gtk.PolicyNeverValue, gtk.PolicyAutomaticValue)
	showScroll.SetSizeRequest(SpinaSpacePx("sidebarMinWidth", 220), -1)
	showList := gtk.NewListBox()
	showList.AddCssClass("navigation-sidebar")
	showList.SetSelectionMode(gtk.SelectionSingleValue)
	v.listBox = showList
	v.onRowActivated = func(_ gtk.ListBox, rowPtr uintptr) {
		if rowPtr == 0 {
			return
		}
		row := gtk.ListBoxRowNewFromInternalPtr(rowPtr)
		if row == nil {
			return
		}
		idx := int(row.GetIndex())
		if idx >= 0 && idx < len(v.shows) {
			v.selectShow(v.shows[idx])
		}
	}
	showList.ConnectRowActivated(&v.onRowActivated)
	showScroll.SetChild(&showList.Widget)
	paned.SetStartChild(&showScroll.Widget)

	detailStack := gtk.NewStack()
	detailStack.SetVexpand(true)
	detailStack.SetHexpand(true)
	v.detailStack = detailStack

	epScroll := gtk.NewScrolledWindow()
	epScroll.SetVexpand(true)
	epBox := gtk.NewBox(gtk.OrientationVerticalValue, SpaceMD)
	epBox.SetMarginTop(SpaceMD)
	epBox.SetMarginBottom(SpaceLG)
	epBox.SetMarginStart(SpaceMD)
	epBox.SetMarginEnd(SpaceMD)

	// Show Hero header with exact 88x88 artwork, title, per-show speed, and Voice Clarity EQ.
	hero := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceMD)
	heroArt := gtk.NewImage()
	heroArt.SetPixelSize(88)
	heroArt.SetValign(gtk.AlignStartValue)
	heroArt.AddCssClass("scena-cover-image")
	heroArt.SetVisible(false)
	v.epHeroArt = heroArt
	hero.Append(&heroArt.Widget)

	heroMeta := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("xs", 4))
	heroMeta.SetHexpand(true)
	epTitle := gtk.NewLabel("")
	epTitle.AddCssClass("title-2")
	epTitle.SetXalign(0)
	epTitle.SetWrap(true)
	epSub := gtk.NewLabel("")
	epSub.AddCssClass("caption")
	epSub.AddCssClass("dim-label")
	epSub.SetXalign(0)
	epDesc := gtk.NewLabel("")
	epDesc.AddCssClass("caption")
	epDesc.SetXalign(0)
	epDesc.SetWrap(true)
	epDesc.SetLines(2)
	epDesc.SetEllipsize(pango.EllipsizeEndValue)
	v.epShowTitle = epTitle
	v.epShowSub = epSub
	v.epShowDesc = epDesc
	heroMeta.Append(&epTitle.Widget)
	heroMeta.Append(&epSub.Widget)
	heroMeta.Append(&epDesc.Widget)

	heroCtrl := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	speedVals := []float64{1.0, 1.25, 1.5, 1.75, 2.0}
	speedDrop := gtk.NewDropDown(gtk.NewStringList([]string{"1.0x", "1.25x", "1.5x", "1.75x", "2.0x"}), nil)
	v.speedDrop = speedDrop
	v.speedNotify.watchUint(&speedDrop.Object, speedDrop.GetSelected, func(sel uint32) {
		if v.suppressSpd || v.activeShow == nil || int(sel) >= len(speedVals) {
			return
		}
		showID := v.activeShow.ID
		sp := speedVals[sel]
		_ = v.app.Prefs.Update(func(p *models.Preferences) {
			if p.PodcastSpeedByShow == nil {
				p.PodcastSpeedByShow = map[string]float64{}
			}
			p.PodcastSpeedByShow[showID] = sp
		})
		v.mw.Cinema.SetSpeed(sp)
	})
	heroCtrl.Append(&speedDrop.Widget)

	voiceBtn := gtk.NewToggleButton()
	voiceBtn.SetLabel(state.Tr("podcasts.voiceEQ", "Voice EQ"))
	voiceBtn.SetActive(app.Prefs.Snapshot().PodcastVoiceClarity)
	v.voiceBtn = voiceBtn
	v.onVoiceToggle = func(b gtk.ToggleButton) {
		on := b.GetActive()
		_ = v.app.Prefs.Update(func(p *models.Preferences) {
			p.PodcastVoiceClarity = on
			p.AudioEQEnabled = on
			if on {
				p.AudioEQPreset = "dialogue"
			}
		})
		v.mw.Cinema.ApplyAudioDSP()
	}
	voiceBtn.ConnectToggled(&v.onVoiceToggle)
	heroCtrl.Append(&voiceBtn.Widget)

	rfShowBtn := gtk.NewButtonFromIconName("view-refresh-symbolic")
	rfShowBtn.SetTooltipText(state.Tr("podcasts.refreshFeed", "Refresh Feed"))
	v.onRefreshShow = func(_ gtk.Button) { v.refreshActiveShow() }
	rfShowBtn.ConnectClicked(&v.onRefreshShow)
	heroCtrl.Append(&rfShowBtn.Widget)

	unsubBtn := gtk.NewButtonFromIconName("user-trash-symbolic")
	unsubBtn.AddCssClass("destructive-action")
	unsubBtn.SetTooltipText(state.Tr("podcasts.unsubscribe", "Unsubscribe"))
	v.onUnsubscribe = func(_ gtk.Button) { v.confirmUnsubscribeActive() }
	unsubBtn.ConnectClicked(&v.onUnsubscribe)
	heroCtrl.Append(&unsubBtn.Widget)
	heroMeta.Append(&heroCtrl.Widget)
	hero.Append(&heroMeta.Widget)
	epBox.Append(&hero.Widget)

	// Filter bar: All / Unplayed / Downloaded + search.
	filtRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	labels := []string{
		state.Tr("podcasts.filterAll", "All"),
		state.Tr("podcasts.filterUnplayed", "Unplayed"),
		state.Tr("podcasts.filterDownloaded", "Downloaded"),
	}
	for i := 0; i < 3; i++ {
		tb := gtk.NewToggleButton()
		tb.SetLabel(labels[i])
		if i == 0 {
			tb.SetActive(true)
		}
		v.epFilterBtns[i] = tb
		filtRow.Append(&tb.Widget)
	}
	v.onFilterAll = func(b gtk.ToggleButton) { if b.GetActive() { v.setEpisodeFilter("all", 0) } }
	v.onFilterUnplay = func(b gtk.ToggleButton) { if b.GetActive() { v.setEpisodeFilter("unplayed", 1) } }
	v.onFilterDL = func(b gtk.ToggleButton) { if b.GetActive() { v.setEpisodeFilter("downloaded", 2) } }
	v.epFilterBtns[0].ConnectToggled(&v.onFilterAll)
	v.epFilterBtns[1].ConnectToggled(&v.onFilterUnplay)
	v.epFilterBtns[2].ConnectToggled(&v.onFilterDL)

	fSpacer := gtk.NewBox(gtk.OrientationHorizontalValue, SpinaSpacePx("none", 0))
	fSpacer.SetHexpand(true)
	filtRow.Append(&fSpacer.Widget)

	epSearch := gtk.NewSearchEntry()
	epSearch.SetPlaceholderText(state.Tr("podcasts.filterEpisodesPlaceholder", "Filter episodes…"))
	v.onEpSearch = func(e gtk.SearchEntry) {
		v.epQuery = strings.ToLower(strings.TrimSpace(e.GetText()))
		v.rebuildEpisodeRows()
	}
	epSearch.ConnectSearchChanged(&v.onEpSearch)
	filtRow.Append(&epSearch.Widget)
	epBox.Append(&filtRow.Widget)

	epList := gtk.NewListBox()
	epList.AddCssClass("boxed-list")
	epList.SetSelectionMode(gtk.SelectionNoneValue)
	epList.SetActivateOnSingleClick(true)
	v.episodeList = epList
	v.onEpActivated = func(_ gtk.ListBox, rowPtr uintptr) {
		if rowPtr == 0 {
			return
		}
		row := gtk.ListBoxRowNewFromInternalPtr(rowPtr)
		if row == nil {
			return
		}
		idx := int(row.GetIndex())
		if idx >= 0 && idx < len(v.filteredEpisodes) {
			v.playEpisode(v.filteredEpisodes[idx])
		}
	}
	epList.ConnectRowActivated(&v.onEpActivated)

	rc := gtk.NewGestureClick()
	rc.SetButton(3)
	v.onEpRightClick = func(_ gtk.GestureClick, _ int32, x, y float64) {
		row := v.episodeList.GetRowAtY(int32(y))
		if row == nil {
			return
		}
		v.showEpisodeContextMenu(int(row.GetIndex()), int32(x), int32(y))
	}
	rc.ConnectPressed(&v.onEpRightClick)
	epList.AddController(&rc.EventController)

	epBox.Append(&epList.Widget)
	epScroll.SetChild(&epBox.Widget)

	noSel := adw.NewStatusPage()
	noSel.SetIconName("audio-input-microphone-symbolic")
	noSel.SetTitle(state.Tr("podcasts.selectShowTitle", "Select a Podcast"))
	noSel.SetDescription(state.Tr("podcasts.selectShowSubtitle", "Choose a show on the left to browse episodes, notes, and offline downloads."))

	detailStack.AddNamed(&noSel.Widget, "none")
	detailStack.AddNamed(&epScroll.Widget, "show")
	detailStack.SetVisibleChildName("none")
	paned.SetEndChild(&detailStack.Widget)

	// Page 2: Directory search results.
	searchScroll := gtk.NewScrolledWindow()
	searchScroll.SetVexpand(true)
	searchClamp := adw.NewClamp()
	searchClamp.SetMaximumSize(920)
	searchClamp.SetMarginTop(SpaceLG)
	searchClamp.SetMarginStart(SpaceLG)
	searchClamp.SetMarginEnd(SpaceLG)
	searchList := gtk.NewListBox()
	searchList.AddCssClass("boxed-list")
	searchList.SetSelectionMode(gtk.SelectionNoneValue)
	searchList.SetActivateOnSingleClick(true)
	v.searchList = searchList
	v.onSearchHit = func(_ gtk.ListBox, rowPtr uintptr) {
		if rowPtr == 0 {
			return
		}
		row := gtk.ListBoxRowNewFromInternalPtr(rowPtr)
		if row == nil {
			return
		}
		idx := int(row.GetIndex())
		if idx < 0 || idx >= len(v.searchHits) {
			return
		}
		hit := v.searchHits[idx]
		if !strings.HasPrefix(strings.ToLower(hit.FeedURL), "https://") {
			v.mw.ShowToast(state.Tr("podcasts.urlNotHTTPS", "Feed URL is not HTTPS"))
			return
		}
		go func() {
			show, err := v.app.Podcasts.FetchAndSubscribeHTTPS(hit.FeedURL)
			v.app.dispatchUI(func() {
				if err != nil {
					v.mw.ShowToast(state.Tr("podcasts.subscribeFailedPrefix", "Subscribe failed: ") + err.Error())
					return
				}
				v.activeShow = &show
				v.Refresh()
				v.mw.ShowToast(state.Tr("podcasts.subscribedPrefix", "Subscribed to ") + show.Title)
			})
		}()
	}
	searchList.ConnectRowActivated(&v.onSearchHit)
	searchClamp.SetChild(&searchList.Widget)
	searchScroll.SetChild(&searchClamp.Widget)

	// Page 3: Empty state.
	empty := adw.NewStatusPage()
	empty.SetIconName("audio-input-microphone-symbolic")
	empty.SetTitle(state.Tr("podcasts.emptyShowsTitle", "No Podcast Subscriptions"))
	empty.SetDescription(state.Tr("podcasts.emptyShowsSubtitle", "Subscribe to an RSS feed, search the directory, or import an OPML file."))
	ctaBox := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceSM)
	ctaBox.SetHalign(gtk.AlignCenterValue)
	ctaSearch := gtk.NewButtonWithLabel(state.Tr("podcasts.search", "Search Directory…"))
	ctaSearch.AddCssClass("pill")
	ctaSearch.ConnectClicked(&v.onSearchDir)
	ctaURL := gtk.NewButtonWithLabel(state.Tr("podcasts.addFeed", "Subscribe URL…"))
	ctaURL.AddCssClass("pill")
	ctaURL.AddCssClass("suggested-action")
	ctaURL.ConnectClicked(&v.onSubscribeURL)
	ctaRSS := gtk.NewButtonWithLabel(state.Tr("podcasts.importRSSXML", "Import RSS XML…"))
	ctaRSS.AddCssClass("pill")
	ctaRSS.ConnectClicked(&v.onImportRSS)
	ctaBox.Append(&ctaSearch.Widget)
	ctaBox.Append(&ctaURL.Widget)
	ctaBox.Append(&ctaRSS.Widget)
	empty.SetChild(&ctaBox.Widget)

	stack.AddNamed(&paned.Widget, "split")
	stack.AddNamed(&searchScroll.Widget, "search")
	stack.AddNamed(&empty.Widget, "empty")
	root.Append(&stack.Widget)
	root.Append(&v.buildMiniPlayerBar().Widget)

	v.Refresh()
	return v
}

func (v *PodcastsView) setEpisodeFilter(name string, activeIdx int) {
	v.epFilter = name
	for i := 0; i < 3; i++ {
		if v.epFilterBtns[i] != nil && v.epFilterBtns[i].GetActive() != (i == activeIdx) {
			v.epFilterBtns[i].SetActive(i == activeIdx)
		}
	}
	v.rebuildEpisodeRows()
}

func (v *PodcastsView) downloadsDir() string {
	dir := filepath.Join(v.app.Prefs.DataDir(), "podcasts", "downloads")
	_ = os.MkdirAll(dir, 0o700)
	return dir
}

var podcastAudioExts = []string{".mp3", ".m4a", ".opus", ".ogg", ".aac", ".flac", ".wav"}

func episodeDownloadStem(epID string) string {
	prefix := strings.Map(func(r rune) rune {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			return r
		}
		return '_'
	}, epID)
	if len(prefix) > 32 {
		prefix = prefix[:32]
	}
	prefix = strings.Trim(prefix, "_")
	if prefix == "" {
		prefix = "ep"
	}
	sum := sha256.Sum256([]byte(epID))
	return prefix + "_" + hex.EncodeToString(sum[:8])
}

func episodeAudioExt(audioURL string) string {
	u, err := url.Parse(strings.TrimSpace(audioURL))
	if err == nil {
		ext := strings.ToLower(filepath.Ext(u.Path))
		for _, okExt := range podcastAudioExts {
			if ext == okExt {
				return ext
			}
		}
	}
	return ".mp3"
}

func (v *PodcastsView) localEpisodePath(epID string) string {
	dir := v.downloadsDir()
	stem := episodeDownloadStem(epID)
	for _, ext := range podcastAudioExts {
		p := filepath.Join(dir, stem+ext)
		if st, err := os.Stat(p); err == nil && st.Size() > 0 {
			return p
		}
	}
	// Legacy fallback for previously downloaded unsalted filenames that fit OS path limits.
	if len(epID) > 0 && len(epID) <= 120 {
		safe := strings.Map(func(r rune) rune {
			if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
				return r
			}
			return '_'
		}, epID)
		p := filepath.Join(dir, safe+".mp3")
		if st, err := os.Stat(p); err == nil && st.Size() > 0 {
			return p
		}
	}
	return ""
}

func (v *PodcastsView) refreshActiveShow() {
	if v.activeShow == nil {
		return
	}
	target := *v.activeShow
	if !strings.HasPrefix(strings.ToLower(target.FeedURL), "https://") || strings.Contains(target.FeedURL, "local.invalid/") {
		v.mw.ShowToast(state.Tr("podcasts.localRefreshUnsupported", "Local XML feeds cannot be refreshed over HTTPS."))
		return
	}
	v.mw.ShowToast(state.Tr("podcasts.refreshingPrefix", "Refreshing ") + target.Title + "…")
	go func() {
		updated, err := v.app.Podcasts.RefreshShowHTTPS(target.FeedURL)
		v.app.dispatchUI(func() {
			if err != nil {
				v.mw.ShowToast(state.Tr("podcasts.refreshFailedPrefix", "Refresh failed: ") + err.Error())
				return
			}
			v.shows = v.app.Podcasts.Shows()
			v.selectShow(updated)
			v.mw.ShowToast(state.Tr("podcasts.updatedPrefix", "Updated ") + updated.Title)
		})
	}()
}

func (v *PodcastsView) confirmUnsubscribeActive() {
	if v.activeShow == nil {
		return
	}
	show := *v.activeShow
	v.mw.ConfirmDestructive(
		state.Tr("podcasts.unsubscribe", "Unsubscribe")+" — "+show.Title,
		show.FeedURL,
		state.Tr("podcasts.unsubscribe", "Unsubscribe"),
		func() {
			_, err := v.app.Podcasts.RemoveShowByIDOrFeed(show.ID, show.FeedURL)
			if err != nil {
				v.mw.ShowToast(state.Tr("podcasts.unsubscribeFailedPrefix", "Unsubscribe failed: ") + err.Error())
				return
			}
			v.activeShow = nil
			v.Refresh()
			v.mw.ShowToast(state.Tr("podcasts.unsubscribedPrefix", "Unsubscribed from ") + show.Title)
		},
	)
}

func (v *PodcastsView) selectShow(show coreabi.PodcastShow) {
	cp := show
	v.activeShow = &cp
	v.epShowTitle.SetText(show.Title)
	sub := show.Author
	if sub == "" {
		sub = show.FeedURL
	}
	v.epShowSub.SetText(fmt.Sprintf(state.Tr("podcasts.showMetaFormat", "%s · %d episode(s)"), sub, len(show.Episodes)))
	v.epShowDesc.SetText(show.Summary)
	v.epHeroArt.SetVisible(false)
	if show.ArtworkURL != nil && *show.ArtworkURL != "" {
		applyImageAsync(v.covers, v.app, *show.ArtworkURL, v.epHeroArt)
	}
	v.suppressSpd = true
	speedVals := []float64{1.0, 1.25, 1.5, 1.75, 2.0}
	sel := uint32(0)
	if saved, ok := v.app.Prefs.Snapshot().PodcastSpeedByShow[show.ID]; ok {
		for i, sv := range speedVals {
			if sv == saved {
				sel = uint32(i)
				break
			}
		}
	}
	v.speedDrop.SetSelected(sel)
	v.suppressSpd = false
	v.rebuildEpisodeRows()
	v.detailStack.SetVisibleChildName("show")
}

func (v *PodcastsView) rebuildShowRows() {
	clearListBoxChildren(v.listBox)
	played := v.app.Prefs.Snapshot().PlayedPodcastEpisodeIDs
	for _, s := range v.shows {
		row := gtk.NewListBoxRow()
		box := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceSM)
		box.SetMarginTop(SpinaSpacePx("rowPadV", 6))
		box.SetMarginBottom(SpinaSpacePx("rowPadV", 6))
		box.SetMarginStart(SpinaSpacePx("sm", 8))
		box.SetMarginEnd(SpinaSpacePx("sm", 8))

		if s.ArtworkURL != nil && *s.ArtworkURL != "" {
			img := gtk.NewImage()
			img.SetPixelSize(SpinaSpacePx("miniArt", 44))
			img.SetValign(gtk.AlignCenterValue)
			img.AddCssClass("scena-cover-image")
			img.SetVisible(false)
			box.Append(&img.Widget)
			applyImageAsync(v.covers, v.app, *s.ArtworkURL, img)
		} else {
			ic := gtk.NewImageFromIconName("audio-input-microphone-symbolic")
			ic.SetPixelSize(SpinaSpacePx("glyphHero", 28))
			box.Append(&ic.Widget)
		}

		meta := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("strokeCurve", 2))
		meta.SetHexpand(true)
		t := gtk.NewLabel(s.Title)
		t.SetXalign(0)
		t.SetEllipsize(pango.EllipsizeEndValue)
		t.AddCssClass("heading")
		a := gtk.NewLabel(s.Author)
		a.SetXalign(0)
		a.SetEllipsize(pango.EllipsizeEndValue)
		a.AddCssClass("caption")
		a.AddCssClass("dim-label")
		meta.Append(&t.Widget)
		meta.Append(&a.Widget)
		box.Append(&meta.Widget)

		if unp := v.unplayedCountForShow(s, played); unp > 0 {
			badge := gtk.NewLabel(fmt.Sprintf("%d", unp))
			badge.AddCssClass("scena-count-badge-accent")
			badge.AddCssClass("numeric")
			badge.SetValign(gtk.AlignCenterValue)
			box.Append(&badge.Widget)
		}
		row.SetChild(&box.Widget)
		v.listBox.Append(&row.Widget)
	}
}

func (v *PodcastsView) Refresh() {
	if errText := v.app.Podcasts.CorruptError(); errText != "" {
		v.banner.SetTitle(errText)
		v.banner.SetRevealed(true)
	} else {
		v.banner.SetRevealed(false)
	}
	v.shows = v.app.Podcasts.Shows()
	if len(v.shows) == 0 {
		v.activeShow = nil
		v.statusStack.SetVisibleChildName("empty")
		return
	}
	v.rebuildShowRows()
	v.statusStack.SetVisibleChildName("split")
	if v.activeShow != nil {
		for i, s := range v.shows {
			if s.ID == v.activeShow.ID {
				v.selectShow(s)
				if r := v.listBox.GetRowAtIndex(int32(i)); r != nil {
					v.listBox.SelectRow(r)
				}
				return
			}
		}
	}
	v.selectShow(v.shows[0])
	if r := v.listBox.GetRowAtIndex(0); r != nil {
		v.listBox.SelectRow(r)
	}
}

func (v *PodcastsView) PromptSearchDirectory() {
	if v.searchDlg == nil {
		dlg := adw.NewAlertDialog(state.Tr("podcasts.search", "Search Podcasts"), state.Tr("podcasts.searchDirectoryPrompt", "Search the Apple Podcasts directory via HTTPS:"))
		ent := gtk.NewEntry()
		ent.SetPlaceholderText(state.Tr("podcasts.searchPlaceholder", "Search podcasts…"))
		dlg.SetExtraChild(&ent.Widget)
		dlg.AddResponse("cancel", state.Tr("panel.cancel", "Cancel"))
		dlg.AddResponse("search", state.Tr("podcasts.search", "Search"))
		dlg.SetResponseAppearance("search", adw.ResponseSuggestedValue)
		dlg.SetDefaultResponse("search")
		dlg.SetCloseResponse("cancel")
		v.searchEnt = ent
		v.onSearchResp = func(_ adw.AlertDialog, resp string) {
			if resp != "search" {
				return
			}
			term := strings.TrimSpace(v.searchEnt.GetText())
			if term == "" {
				return
			}
			go v.runITunesSearch(term)
		}
		dlg.ConnectResponse(&v.onSearchResp)
		v.searchDlg = dlg
	}
	v.searchEnt.SetText("")
	v.searchDlg.Present(&v.mw.Win.Widget)
}

func (v *PodcastsView) runITunesSearch(term string) {
	u := "https://itunes.apple.com/search?media=podcast&limit=20&term=" + url.QueryEscape(term)
	client := &http.Client{Timeout: 15 * time.Second}
	resp, err := client.Get(u)
	if err != nil {
		v.app.dispatchUI(func() { v.mw.ShowToast(state.Tr("podcasts.searchFailedPrefix", "Search failed: ") + err.Error()) })
		return
	}
	defer resp.Body.Close()
	var payload struct {
		Results []itunesSearchResult `json:"results"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 2*1024*1024)).Decode(&payload); err != nil {
		v.app.dispatchUI(func() { v.mw.ShowToast(state.Tr("podcasts.searchDecodeFailedPrefix", "Search decode failed: ") + err.Error()) })
		return
	}
	v.app.dispatchUI(func() {
		clearListBoxChildren(v.searchList)
		v.searchHits = payload.Results
		for _, h := range payload.Results {
			row := adw.NewActionRow()
			row.SetActivatable(true)
			row.SetTitle(h.CollectionName)
			row.SetSubtitle(h.ArtistName)
			add := gtk.NewImageFromIconName("list-add-symbolic")
			row.AddSuffix(&add.Widget)
			v.searchList.Append(&row.Widget)
		}
		v.statusStack.SetVisibleChildName("search")
	})
}

func (v *PodcastsView) PromptExportOPML() {
	shows := v.app.Podcasts.Shows()
	if len(shows) == 0 {
		v.mw.ShowToast(state.Tr("podcasts.exportEmpty", "No podcast subscriptions to export"))
		return
	}
	dlg := gtk.NewFileDialog()
	dlg.SetTitle(state.Tr("podcasts.exportOPML", "Export OPML"))
	dlg.SetInitialName("scena-podcasts.opml")
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		f, err := dlg.SaveFinish(wrapAsyncResult(resPtr))
		if err != nil || f == nil {
			return
		}
		if err := os.WriteFile(f.GetPath(), BuildOPML(shows), 0o644); err != nil {
			v.mw.ShowToast(state.Tr("podcasts.exportFailedPrefix", "Export failed: ") + err.Error())
			return
		}
		v.mw.ShowToast(fmt.Sprintf(state.Tr("podcasts.exportedFormat", "Exported %d show(s)"), len(shows)))
	})
	dlg.Save(&v.mw.Win.Window, nil, cb, token)
}

// BuildOPML serializes podcast subscriptions to standard OPML 2.0 XML.
func BuildOPML(shows []coreabi.PodcastShow) []byte {
	type opmlOutline struct {
		Text    string `xml:"text,attr"`
		Type    string `xml:"type,attr"`
		XMLURL  string `xml:"xmlUrl,attr"`
		HTMLURL string `xml:"htmlUrl,attr,omitempty"`
	}
	type opmlDoc struct {
		XMLName xml.Name      `xml:"opml"`
		Version string        `xml:"version,attr"`
		Title   string        `xml:"head>title"`
		Items   []opmlOutline `xml:"body>outline"`
	}
	doc := opmlDoc{Version: "2.0", Title: "Scena Podcasts"}
	for _, s := range shows {
		html := ""
		if s.WebsiteURL != nil {
			html = *s.WebsiteURL
		}
		doc.Items = append(doc.Items, opmlOutline{Text: s.Title, Type: "rss", XMLURL: s.FeedURL, HTMLURL: html})
	}
	out, _ := xml.MarshalIndent(doc, "", "  ")
	return append([]byte(xml.Header), out...)
}

func (v *PodcastsView) PromptSubscribeURL() {
	if v.subscribeDlg == nil {
		dlg := adw.NewAlertDialog(state.Tr("podcasts.addFeedTitle", "Subscribe to Podcast"), state.Tr("podcasts.addFeedPrompt", "Enter an https:// RSS or Atom feed URL:"))
		ent := gtk.NewEntry()
		ent.SetPlaceholderText(state.Tr("podcasts.feedURLPlaceholder", "https://example.com/feed.xml"))
		dlg.SetExtraChild(&ent.Widget)
		dlg.AddResponse("cancel", state.Tr("panel.cancel", "Cancel"))
		dlg.AddResponse("subscribe", state.Tr("podcasts.addFeed", "Subscribe"))
		dlg.SetResponseAppearance("subscribe", adw.ResponseSuggestedValue)
		dlg.SetDefaultResponse("subscribe")
		dlg.SetCloseResponse("cancel")
		v.subscribeEnt = ent
		v.onSubscribeResp = func(_ adw.AlertDialog, resp string) {
			if resp != "subscribe" {
				return
			}
			feedURL := strings.TrimSpace(v.subscribeEnt.GetText())
			if !strings.HasPrefix(strings.ToLower(feedURL), "https://") {
				v.mw.ShowToast(state.Tr("podcasts.urlMustStartHTTPS", "Feed URL must start with https://"))
				return
			}
			if state.IsXiaoyuzhouEpisodeURL(feedURL) {
				v.mw.ResolveAndPlayXiaoyuzhou(feedURL)
				return
			}
			go func() {
				show, err := v.app.Podcasts.FetchAndSubscribeHTTPS(feedURL)
				v.app.dispatchUI(func() {
					if err != nil {
						v.mw.ShowToast(state.Tr("podcasts.subscribeFailedPrefix", "Subscribe failed: ") + err.Error())
						return
					}
					v.activeShow = &show
					v.Refresh()
					v.mw.ShowToast(state.Tr("podcasts.subscribedPrefix", "Subscribed to ") + show.Title)
				})
			}()
		}
		dlg.ConnectResponse(&v.onSubscribeResp)
		v.subscribeDlg = dlg
	}
	v.subscribeEnt.SetText("")
	v.subscribeDlg.Present(&v.mw.Win.Widget)
}

func (v *PodcastsView) PromptImportRSS() {
	dlg := gtk.NewFileDialog()
	dlg.SetTitle(state.Tr("podcasts.importRSSXML", "Import Podcast RSS/Atom XML"))
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		f, err := dlg.OpenFinish(wrapAsyncResult(resPtr))
		if err != nil || f == nil {
			return
		}
		path := f.GetPath()
		raw, err := os.ReadFile(path)
		if err != nil {
			v.mw.ShowToast(state.Tr("podcasts.readFailedPrefix", "Read failed: ") + err.Error())
			return
		}
		show, err := v.app.Podcasts.AddFeedBytes(raw, state.LocalFeedSyntheticURL(path, raw), true)
		if err != nil {
			v.mw.ShowToast(state.Tr("podcasts.feedImportFailedPrefix", "Feed import failed: ") + err.Error())
			return
		}
		v.activeShow = &show
		v.Refresh()
		v.mw.ShowToast(state.Tr("podcasts.subscribedPrefix", "Subscribed to ") + show.Title)
	})
	dlg.Open(&v.mw.Win.Window, nil, cb, token)
}

func (v *PodcastsView) PromptImportOPML() {
	dlg := gtk.NewFileDialog()
	dlg.SetTitle(state.Tr("podcasts.importOPML", "Import Podcast OPML"))
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		f, err := dlg.OpenFinish(wrapAsyncResult(resPtr))
		if err != nil || f == nil {
			return
		}
		raw, err := os.ReadFile(f.GetPath())
		if err != nil {
			v.mw.ShowToast(state.Tr("podcasts.readFailedPrefix", "Read failed: ") + err.Error())
			return
		}
		subs, added, err := v.app.Podcasts.ImportOPMLBytes(raw)
		if err != nil {
			v.mw.ShowToast(state.Tr("podcasts.opmlImportFailedPrefix", "OPML import failed: ") + err.Error())
			return
		}
		v.Refresh()
		v.mw.ShowToast(fmt.Sprintf(state.Tr("podcasts.importedOPMLFormat", "Imported %d new of %d OPML subscription(s)"), added, len(subs)))
		v.RefreshRemoteAll()
	})
	dlg.Open(&v.mw.Win.Window, nil, cb, token)
}

func (v *PodcastsView) RefreshRemoteAll() {
	shows := v.app.Podcasts.Shows()
	if len(shows) == 0 {
		return
	}
	go func() {
		updated, failed := v.app.Podcasts.RefreshRemoteFeeds(shows)
		v.app.dispatchUI(func() {
			v.Refresh()
			if len(failed) > 0 {
				v.mw.ShowToast(fmt.Sprintf(state.Tr("podcasts.refreshedWithFailuresFormat", "Refreshed %d feed(s), %d failed"), updated, len(failed)))
			} else if updated > 0 {
				v.mw.ShowToast(fmt.Sprintf(state.Tr("podcasts.refreshedFormat", "Refreshed %d podcast feed(s)"), updated))
			}
		})
	}()
}
