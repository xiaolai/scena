package ui

import (
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

const maxWallSlots = 6

type wallSlot struct {
	card        *gtk.Overlay
	surface     *VideoSurface
	topRev      *gtk.Revealer
	botRev      *gtk.Revealer
	titleLbl    *gtk.Label
	badgeLbl    *gtk.Label
	subLbl      *gtk.Label
	heatmapPic  *gtk.Picture
	audioBtn    *gtk.Button
	preCueBtn   *gtk.Button
	expandBtn   *gtk.Button
	clearBtn    *gtk.Button
	player      *mpv.Player
	hasError    bool
	heatCurve   []float64
	lastHeatKey string
	hovered     bool
	onMotionEn  func(gtk.EventControllerMotion, float64, float64)
	onMotionLv  func(gtk.EventControllerMotion)
	onHeatClick func(gtk.GestureClick, int32, float64, float64)
	onAudio     func(gtk.Button)
	onPreCue    func(gtk.Button)
	onExpand    func(gtk.Button)
	onClear     func(gtk.Button)
}

type trashedTileEntry struct {
	tile  models.TubeWallTile
	index int
}

type VideoWallView struct {
	Root             *gtk.Box
	app              *AppController
	mw               *MainWindow
	stageStack       *gtk.Stack
	grid             *gtk.Grid
	stageRailBox     *gtk.Paned
	heroBox          *gtk.Box
	railBox          *gtk.Box
	slots            [maxWallSlots]*wallSlot
	tiles            []models.TubeWallTile
	pageTiles        []models.TubeWallTile
	currentPage      int
	totalPages       int
	trashedTiles     []trashedTileEntry
	layout           string
	heatDirector     bool
	lastDirectorTick time.Time
	lastSwitchAt     time.Time
	activeTileID     string
	preCueTileID     string
	lastActiveTileID string
	wallPaused       bool
	stageActive      bool
	freezeRender     bool

	// 400ms smooth audio crossfade state.
	fadeFromIdx int
	fadeToIdx   int
	fadeStartAt time.Time
	fadeActive  bool

	// Real video Hero Window state.
	heroWin      *adw.Window
	heroSurface  *VideoSurface
	heroTitleLbl *gtk.Label
	heroTileIdx  int
	onHeroClose  func(gtk.Window) bool

	// Dialogs & dock controls.
	layoutDrop     *gtk.DropDown
	heatBtn        *gtk.ToggleButton
	favBtn         *gtk.Button
	prevPageBtn    *gtk.Button
	nextPageBtn    *gtk.Button
	pageLbl        *gtk.Label
	streamDlg      *adw.AlertDialog
	streamEnt      *gtk.Entry
	libDlg         *adw.Dialog
	bmList         *gtk.ListBox
	collList       *gtk.ListBox
	renameDlg      *adw.AlertDialog
	renameEnt      *gtk.Entry
	renameCollIdx  int
	timerID        uint32
	lastPanedW     int32

	layoutNotify   notifySlot
	onTick         glib.SourceFunc
	onAdd          func(gtk.Button)
	onStream       func(gtk.Button)
	onFolder       func(gtk.Button)
	onStreamResp   func(adw.AlertDialog, string)
	onRenameResp   func(adw.AlertDialog, string)
	onPreCueNext   func(gtk.Button)
	onPeakJump     func(gtk.Button)
	onRandPeak     func(gtk.Button)
	onShuffleTiles func(gtk.Button)
	onPrevPage     func(gtk.Button)
	onNextPage     func(gtk.Button)
	onBookmark   func(gtk.Button)
	onFavorite   func(gtk.Button)
	onSaveColl   func(gtk.Button)
	onOpenLib    func(gtk.Button)
	onHero       func(gtk.Button)
	onHeatToggle func(gtk.ToggleButton)
	onMuteAll    func(gtk.Button)
	onHelp       func(gtk.Button)
	onTrim30     func(gio.SimpleAction, uintptr)
	onTrim60     func(gio.SimpleAction, uintptr)
	onUndoTrash  func(gio.SimpleAction, uintptr)
	onBmSeek     func(gio.SimpleAction, uintptr)
	onBmDel      func(gio.SimpleAction, uintptr)
	onCollLoad   func(gio.SimpleAction, uintptr)
	onCollRename func(gio.SimpleAction, uintptr)
	onCollDel    func(gio.SimpleAction, uintptr)
}

func NewVideoWallView(app *AppController, mw *MainWindow) *VideoWallView {
	snap := app.Prefs.Snapshot()
	lay := snap.WallLayout
	if lay == "" {
		lay = "stageRail"
	}
	v := &VideoWallView{
		app:          app,
		mw:           mw,
		tiles:        snap.VideoWallTiles,
		layout:       lay,
		heatDirector: snap.HeatDirectorEnabled,
		fadeFromIdx:  -1,
		fadeToIdx:    -1,
		heroTileIdx:  -1,
	}

	root := gtk.NewBox(gtk.OrientationVerticalValue, 0)
	root.AddCssClass("scena-wall-root")
	v.Root = root

	// Full-bleed dark #0A0B0E canvas with floating bottom dark glass dock (ZERO light top strip!).
	wallOverlay := gtk.NewOverlay()
	wallOverlay.AddCssClass("scena-wall-root")
	wallOverlay.SetVexpand(true)
	wallOverlay.SetHexpand(true)

	stageStack := gtk.NewStack()
	stageStack.SetVexpand(true)
	stageStack.SetHexpand(true)
	v.stageStack = stageStack

	// Broadcast empty state (replaces ugly "Empty Slot 1/2/3/4" grid boxes!).
	emptyBox := gtk.NewBox(gtk.OrientationVerticalValue, SpaceMD)
	emptyBox.AddCssClass("scena-wall-root")
	emptyBox.SetValign(gtk.AlignCenterValue)
	emptyBox.SetHalign(gtk.AlignCenterValue)
	eIcon := gtk.NewImageFromIconName("view-grid-symbolic")
	eIcon.AddCssClass("scena-cinema-title")
	eIcon.SetPixelSize(52)
	eTitle := gtk.NewLabel(state.Tr("wall.emptyTitle", "Multi-Stream Wall"))
	eTitle.AddCssClass("title-2")
	eTitle.AddCssClass("scena-cinema-title")
	eDesc := gtk.NewLabel(state.Tr("wall.emptyDescription", "Load up to 6 simultaneous streams or videos into a 74% Hero Stage + 26% Vertical Rail with heatmap director and 400ms audio crossfade."))
	eDesc.AddCssClass("scena-cinema-dim")
	eDesc.SetWrap(true)
	eDesc.SetJustify(gtk.JustifyCenterValue)
	eDesc.SetMaxWidthChars(54)
	ctaRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceSM)
	ctaRow.SetHalign(gtk.AlignCenterValue)
	ctaAdd := gtk.NewButtonWithLabel(state.Tr("wall.addVideoAction", "Add Video…"))
	ctaAdd.AddCssClass("pill")
	ctaAdd.AddCssClass("suggested-action")
	ctaURL := gtk.NewButtonWithLabel(state.Tr("wall.addStreamURLAction", "Add Stream URL…"))
	ctaURL.AddCssClass("pill")
	ctaDir := gtk.NewButtonWithLabel(state.Tr("wall.loadFolderAction", "Load Folder…"))
	ctaDir.AddCssClass("pill")
	ctaLib := gtk.NewButtonWithLabel(state.Tr("wall.collectionsAction", "Collections…"))
	ctaLib.AddCssClass("pill")
	v.onAdd = func(_ gtk.Button) { v.PromptAddTile() }
	v.onStream = func(_ gtk.Button) { v.promptAddStreamURL() }
	v.onFolder = func(_ gtk.Button) { v.promptLoadFolder() }
	v.onOpenLib = func(_ gtk.Button) { v.showWallLibraryDialog() }
	ctaAdd.ConnectClicked(&v.onAdd)
	ctaURL.ConnectClicked(&v.onStream)
	ctaDir.ConnectClicked(&v.onFolder)
	ctaLib.ConnectClicked(&v.onOpenLib)
	ctaRow.Append(&ctaAdd.Widget)
	ctaRow.Append(&ctaURL.Widget)
	ctaRow.Append(&ctaDir.Widget)
	ctaRow.Append(&ctaLib.Widget)
	emptyBox.Append(&eIcon.Widget)
	emptyBox.Append(&eTitle.Widget)
	emptyBox.Append(&eDesc.Widget)
	emptyBox.Append(&ctaRow.Widget)

	// Container 1: Grid (1x2, 2x2, 2x3).
	grid := gtk.NewGrid()
	grid.SetColumnSpacing(uint32(SpaceSM))
	grid.SetRowSpacing(uint32(SpaceSM))
	grid.SetColumnHomogeneous(true)
	grid.SetRowHomogeneous(true)
	grid.SetMarginTop(SpaceSM)
	grid.SetMarginBottom(marginWallDockClearance)
	grid.SetMarginStart(SpaceSM)
	grid.SetMarginEnd(SpaceSM)
	v.grid = grid

	// Container 2: True 74% Hero Stage + 26% Vertical Rail.
	paned := gtk.NewPaned(gtk.OrientationHorizontalValue)
	paned.SetWideHandle(false)
	paned.SetResizeStartChild(true)
	paned.SetResizeEndChild(false)
	paned.SetMarginTop(SpaceSM)
	paned.SetMarginBottom(marginWallDockClearance)
	paned.SetMarginStart(SpaceSM)
	paned.SetMarginEnd(SpaceSM)
	heroBox := gtk.NewBox(gtk.OrientationVerticalValue, 0)
	heroBox.SetHexpand(true)
	heroBox.SetVexpand(true)
	heroBox.SetMarginEnd(SpaceXS)
	railBox := gtk.NewBox(gtk.OrientationVerticalValue, SpaceSM)
	railBox.SetVexpand(true)
	railBox.SetSizeRequest(sizeWallRailMinWidth, -1)
	railBox.SetMarginStart(SpaceXS)
	paned.SetStartChild(&heroBox.Widget)
	paned.SetEndChild(&railBox.Widget)
	v.stageRailBox = paned
	v.heroBox = heroBox
	v.railBox = railBox

	v.setupFixedSlots()
	stageStack.AddNamed(&emptyBox.Widget, "empty")
	stageStack.AddNamed(&grid.Widget, "grid")
	stageStack.AddNamed(&paned.Widget, "stageRail")
	wallOverlay.SetChild(&stageStack.Widget)

	// Floating bottom dark glass dock (full width scroll wrapper so centered dock never collapses!).
	dockScroll := gtk.NewScrolledWindow()
	dockScroll.SetPolicy(gtk.PolicyAutomaticValue, gtk.PolicyNeverValue)
	dockScroll.SetPropagateNaturalWidth(true)
	dockScroll.SetPropagateNaturalHeight(true)
	dockScroll.SetValign(gtk.AlignEndValue)
	dockScroll.SetHalign(gtk.AlignCenterValue)
	dockScroll.SetMarginBottom(SpaceMD)
	dockScroll.SetMarginStart(SpaceMD)
	dockScroll.SetMarginEnd(SpaceMD)

	dock := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceXS)
	dock.AddCssClass("scena-hud-glass")

	layoutDrop := gtk.NewDropDown(gtk.NewStringList([]string{
		"1×2",
		"2×2",
		"2×3",
		state.Tr("wall.layout.stageRail", "Stage+Rail"),
		state.Tr("wall.layout.spotlight", "Spotlight"),
	}), nil)
	for i, l := range wallLayoutIDs {
		if l == lay {
			layoutDrop.SetSelected(uint32(i))
			break
		}
	}
	v.layoutDrop = layoutDrop
	v.layoutNotify.watchUint(&layoutDrop.Object, layoutDrop.GetSelected, func(sel uint32) {
		if int(sel) < len(wallLayoutIDs) {
			v.SetLayout(wallLayoutIDs[sel])
		}
	})
	dock.Append(&layoutDrop.Widget)

	heatBtn := gtk.NewToggleButton()
	heatBtn.SetLabel(state.Tr("tubeWall.director", "Director"))
	heatBtn.SetTooltipText(state.Tr("wall.heatDirectorTooltip", "Heat Director (auto-focus peak moments)"))
	heatBtn.SetActive(v.heatDirector)
	v.heatBtn = heatBtn
	v.onHeatToggle = func(b gtk.ToggleButton) { v.SetHeatDirector(b.GetActive()) }
	heatBtn.ConnectToggled(&v.onHeatToggle)
	dock.Append(&heatBtn.Widget)

	nextBtn := gtk.NewButtonFromIconName("media-skip-forward-symbolic")
	nextBtn.AddCssClass("flat")
	nextBtn.SetTooltipText(state.Tr("wall.nextTileTooltip", "Send Next Tile to Stage (N)"))
	v.onPreCueNext = func(_ gtk.Button) { v.PromoteNextToStage() }
	nextBtn.ConnectClicked(&v.onPreCueNext)
	dock.Append(&nextBtn.Widget)

	peakBtn := gtk.NewButtonFromIconName("starred-symbolic")
	peakBtn.AddCssClass("flat")
	peakBtn.SetTooltipText(state.Tr("wall.startAtFirstPeak", "Start at First Peak"))
	v.onPeakJump = func(_ gtk.Button) { v.JumpActiveToPeak(false) }
	peakBtn.ConnectClicked(&v.onPeakJump)
	dock.Append(&peakBtn.Widget)

	randBtn := gtk.NewButtonFromIconName("media-playlist-shuffle-symbolic")
	randBtn.AddCssClass("flat")
	randBtn.SetTooltipText(state.Tr("wall.randomHeatPoint", "Random Heat Point"))
	v.onRandPeak = func(_ gtk.Button) { v.JumpActiveToPeak(true) }
	randBtn.ConnectClicked(&v.onRandPeak)
	dock.Append(&randBtn.Widget)

	shuffleBtn := gtk.NewButtonFromIconName("emblem-synchronizing-symbolic")
	shuffleBtn.AddCssClass("flat")
	shuffleBtn.SetTooltipText(state.Tr("wall.shuffleTilesTooltip", "Randomize tile order (R)"))
	setA11yLabel(shuffleBtn, state.Tr("wall.shuffleTilesTooltip", "Randomize tile order"))
	v.onShuffleTiles = func(_ gtk.Button) { v.ShuffleTiles() }
	shuffleBtn.ConnectClicked(&v.onShuffleTiles)
	dock.Append(&shuffleBtn.Widget)

	prevPgBtn := gtk.NewButtonFromIconName("go-previous-symbolic")
	prevPgBtn.AddCssClass("flat")
	prevPgBtn.SetTooltipText(state.Tr("wall.prevPageTooltip", "Previous Wall page"))
	setA11yLabel(prevPgBtn, state.Tr("wall.prevPageTooltip", "Previous Wall page"))
	prevPgBtn.SetVisible(false)
	v.prevPageBtn = prevPgBtn
	v.onPrevPage = func(_ gtk.Button) { v.PrevPage() }
	prevPgBtn.ConnectClicked(&v.onPrevPage)
	dock.Append(&prevPgBtn.Widget)

	pgLbl := gtk.NewLabel("")
	pgLbl.AddCssClass("caption")
	pgLbl.AddCssClass("numeric")
	pgLbl.SetVisible(false)
	v.pageLbl = pgLbl
	dock.Append(&pgLbl.Widget)

	nextPgBtn := gtk.NewButtonFromIconName("go-next-symbolic")
	nextPgBtn.AddCssClass("flat")
	nextPgBtn.SetTooltipText(state.Tr("wall.nextPageTooltip", "Next Wall page"))
	setA11yLabel(nextPgBtn, state.Tr("wall.nextPageTooltip", "Next Wall page"))
	nextPgBtn.SetVisible(false)
	v.nextPageBtn = nextPgBtn
	v.onNextPage = func(_ gtk.Button) { v.NextPage() }
	nextPgBtn.ConnectClicked(&v.onNextPage)
	dock.Append(&nextPgBtn.Widget)

	bmBtn := gtk.NewButtonFromIconName("bookmark-new-symbolic")
	bmBtn.AddCssClass("flat")
	bmBtn.SetTooltipText(state.Tr("wall.bookmarkActiveTooltip", "Bookmark Active Tile (B)"))
	v.onBookmark = func(_ gtk.Button) { v.BookmarkActiveTile() }
	bmBtn.ConnectClicked(&v.onBookmark)
	dock.Append(&bmBtn.Widget)

	favBtn := gtk.NewButtonFromIconName("non-starred-symbolic")
	favBtn.AddCssClass("flat")
	favBtn.SetTooltipText(state.Tr("tubeWall.favorite", "Favorite"))
	setA11yLabel(favBtn, state.Tr("tubeWall.favorite", "Favorite"))
	v.onFavorite = func(_ gtk.Button) { v.ToggleActiveFavorite() }
	favBtn.ConnectClicked(&v.onFavorite)
	v.favBtn = favBtn
	v.syncFavoriteButton()
	dock.Append(&favBtn.Widget)

	trimMenu := gio.NewMenu()
	trimMenu.Append(state.Tr("wall.trimClip", "Trim Clip")+" (±30s)", "wall.trim-30")
	trimMenu.Append(state.Tr("wall.trimClip", "Trim Clip")+" (±60s)", "wall.trim-60")
	trimBtn := gtk.NewMenuButton()
	trimBtn.SetIconName("edit-cut-symbolic")
	trimBtn.AddCssClass("flat")
	trimBtn.SetTooltipText(state.Tr("wall.trimClip", "Trim Clip"))
	setA11yLabel(trimBtn, state.Tr("wall.trimClip", "Trim Clip"))
	trimBtn.SetMenuModel(&trimMenu.MenuModel)
	dock.Append(&trimBtn.Widget)
	v.setupWallDockActions(&root.Widget)

	saveBtn := gtk.NewButtonFromIconName("document-save-symbolic")
	saveBtn.AddCssClass("flat")
	saveBtn.SetTooltipText(state.Tr("wall.saveCollection", "Save Collection"))
	v.onSaveColl = func(_ gtk.Button) { v.SaveCollection() }
	saveBtn.ConnectClicked(&v.onSaveColl)
	dock.Append(&saveBtn.Widget)

	libBtn := gtk.NewButtonFromIconName("folder-saved-search-symbolic")
	libBtn.AddCssClass("flat")
	libBtn.SetTooltipText(state.Tr("wall.bookmarksAndCollections", "Bookmarks & Collections"))
	libBtn.ConnectClicked(&v.onOpenLib)
	dock.Append(&libBtn.Widget)

	addBtn := gtk.NewButtonFromIconName("list-add-symbolic")
	addBtn.AddCssClass("suggested-action")
	addBtn.SetTooltipText(state.Tr("wall.tile.addLocal", "Add Local Video Tile"))
	addBtn.ConnectClicked(&v.onAdd)
	dock.Append(&addBtn.Widget)

	urlBtn := gtk.NewButtonFromIconName("network-workgroup-symbolic")
	urlBtn.AddCssClass("flat")
	urlBtn.SetTooltipText(state.Tr("wall.addStreamURLTitle", "Add Stream URL"))
	urlBtn.ConnectClicked(&v.onStream)
	dock.Append(&urlBtn.Widget)

	dirBtn := gtk.NewButtonFromIconName("folder-open-symbolic")
	dirBtn.AddCssClass("flat")
	dirBtn.SetTooltipText(state.Tr("wall.loadFolderTooltip", "Load Folder into Wall"))
	dirBtn.ConnectClicked(&v.onFolder)
	dock.Append(&dirBtn.Widget)

	muteBtn := gtk.NewButtonFromIconName("audio-volume-muted-symbolic")
	muteBtn.AddCssClass("flat")
	muteBtn.SetTooltipText(state.Tr("wall.muteAllTooltip", "Mute All (M)"))
	v.onMuteAll = func(_ gtk.Button) { v.MuteAll() }
	muteBtn.ConnectClicked(&v.onMuteAll)
	dock.Append(&muteBtn.Widget)

	heroBtn := gtk.NewButtonFromIconName("video-display-symbolic")
	heroBtn.AddCssClass("flat")
	heroBtn.SetTooltipText(state.Tr("wall.openHeroWindowTooltip", "Open Live Hero Display Window"))
	v.onHero = func(_ gtk.Button) { v.OpenHeroWindow() }
	heroBtn.ConnectClicked(&v.onHero)
	dock.Append(&heroBtn.Widget)

	helpBtn := gtk.NewButtonFromIconName("help-about-symbolic")
	helpBtn.AddCssClass("flat")
	helpBtn.SetTooltipText(state.Tr("shortcuts.title", "Keyboard Shortcuts") + " (?)")
	v.onHelp = func(_ gtk.Button) { v.mw.ShowShortcutsDialog() }
	helpBtn.ConnectClicked(&v.onHelp)
	dock.Append(&helpBtn.Widget)

	dockScroll.SetChild(&dock.Widget)
	wallOverlay.AddOverlay(&dockScroll.Widget)
	root.Append(&wallOverlay.Widget)

	v.Refresh()

	v.onTick = func(_ uintptr) bool {
		if v.stageActive && !v.freezeRender {
			v.updateCrossfade()
			v.renderAllSlots()
			v.runHeatDirector()
			v.syncStageRailRatio()
		}
		return true
	}
	v.timerID = glib.TimeoutAdd(33, &v.onTick, 0)
	return v
}

func (v *VideoWallView) syncStageRailRatio() {
	if v.layout != "stageRail" || v.stageRailBox == nil {
		return
	}
	w := v.stageRailBox.GetWidth()
	if w > 300 && w != v.lastPanedW {
		v.lastPanedW = w
		hero, _ := ComputeStageRailGeometry(float64(w), float64(v.stageRailBox.GetHeight()), max(2, len(v.pageTiles)))
		v.stageRailBox.SetPosition(int32(hero.W))
	}
}

func (v *VideoWallView) ActiveTileTitle() string {
	for _, t := range v.tiles {
		if t.ID == v.activeTileID {
			return t.Title
		}
	}
	return ""
}

func (v *VideoWallView) setupFixedSlots() {
	for i := 0; i < maxWallSlots; i++ {
		v.slots[i] = v.createFixedSlot(i)
	}
}

func (v *VideoWallView) SetLayout(layout string) {
	v.layout = layout
	v.lastPanedW = 0
	_ = v.app.Prefs.Update(func(p *models.Preferences) { p.WallLayout = layout })
	v.applyLayout(layout)
}

func (v *VideoWallView) applyLayout(layout string) {
	for i := 0; i < maxWallSlots; i++ {
		if parent := v.slots[i].card.GetParent(); parent != nil {
			if parent.GoPointer() == v.grid.GoPointer() {
				v.grid.Remove(&v.slots[i].card.Widget)
			} else if parent.GoPointer() == v.heroBox.GoPointer() {
				v.heroBox.Remove(&v.slots[i].card.Widget)
			} else if parent.GoPointer() == v.railBox.GoPointer() {
				v.railBox.Remove(&v.slots[i].card.Widget)
			}
		}
		v.slots[i].card.SetVisible(false)
	}
	if len(v.pageTiles) == 0 {
		v.stageStack.SetVisibleChildName("empty")
		return
	}
	n := len(v.pageTiles)
	if n > maxWallSlots {
		n = maxWallSlots
	}
	switch layout {
	case "spotlight":
		heroIdx := 0
		for i := 0; i < n; i++ {
			if v.pageTiles[i].ID == v.activeTileID {
				heroIdx = i
				break
			}
		}
		v.grid.Attach(&v.slots[heroIdx].card.Widget, 0, 0, 1, 1)
		v.slots[heroIdx].card.SetVisible(true)
		v.stageStack.SetVisibleChildName("grid")
	case "stageRail":
		heroIdx := 0
		for i := 0; i < n; i++ {
			if v.pageTiles[i].ID == v.activeTileID {
				heroIdx = i
				break
			}
		}
		v.slots[heroIdx].card.SetVexpand(true)
		v.slots[heroIdx].card.SetHexpand(true)
		v.heroBox.Append(&v.slots[heroIdx].card.Widget)
		v.slots[heroIdx].card.SetVisible(true)
		for i := 0; i < n; i++ {
			if i == heroIdx {
				continue
			}
			v.slots[i].card.SetVexpand(true)
			v.slots[i].card.SetHexpand(true)
			v.railBox.Append(&v.slots[i].card.Widget)
			v.slots[i].card.SetVisible(true)
		}
		v.stageStack.SetVisibleChildName("stageRail")
		v.syncStageRailRatio()
	case "1x2":
		for i := 0; i < min(2, n); i++ {
			v.grid.Attach(&v.slots[i].card.Widget, int32(i), 0, 1, 1)
			v.slots[i].card.SetVisible(true)
		}
		v.stageStack.SetVisibleChildName("grid")
	case "2x3":
		for i := 0; i < min(6, n); i++ {
			v.grid.Attach(&v.slots[i].card.Widget, int32(i%3), int32(i/3), 1, 1)
			v.slots[i].card.SetVisible(true)
		}
		v.stageStack.SetVisibleChildName("grid")
	default: // "2x2"
		for i := 0; i < min(4, n); i++ {
			v.grid.Attach(&v.slots[i].card.Widget, int32(i%2), int32(i/2), 1, 1)
			v.slots[i].card.SetVisible(true)
		}
		v.stageStack.SetVisibleChildName("grid")
	}
}

func (v *VideoWallView) SetHeatDirector(on bool) {
	v.heatDirector = on
	if v.heatBtn != nil && v.heatBtn.GetActive() != on {
		v.heatBtn.SetActive(on)
	}
	_ = v.app.Prefs.Update(func(p *models.Preferences) { p.HeatDirectorEnabled = on })
}

// OpenHeroWindow transfers the active tile's live *mpv.Player to a real VideoSurface
// (strictly respecting libmpv's single render-context invariant) and returns it cleanly on close.
func isUnsupportedWebTile(source string) bool {
	low := strings.ToLower(strings.TrimSpace(source))
	return strings.HasPrefix(low, "web:") || strings.HasPrefix(low, "webchannel:")
}

func (v *VideoWallView) ReloadAudioOutputs(skip *mpv.Player) {
	if v == nil {
		return
	}
	for i := 0; i < maxWallSlots; i++ {
		if s := v.slots[i]; s != nil && s.player != nil && s.player != skip {
			s.player.ReloadAudioOutput()
		}
	}
}

func (v *VideoWallView) SetStageActive(active bool) {
	v.stageActive = active
	for i := 0; i < maxWallSlots; i++ {
		if v.slots[i] == nil || v.slots[i].player == nil || v.slots[i].hasError {
			if i < len(v.pageTiles) {
				v.pageTiles[i].IsAudioOn = false
			}
			continue
		}
		p := v.slots[i].player
		if !active || v.wallPaused {
			if i < len(v.pageTiles) {
				v.pageTiles[i].IsAudioOn = false
			}
			p.SetMute(true)
			p.SetPaused(true)
		} else {
			isAudioOn := i < len(v.pageTiles) && v.pageTiles[i].ID == v.activeTileID
			if i < len(v.pageTiles) {
				v.pageTiles[i].IsAudioOn = isAudioOn
			}
			p.SetPaused(false)
			p.SetMute(!isAudioOn)
		}
	}
	for i := range v.tiles {
		v.tiles[i].IsAudioOn = (active && !v.wallPaused && v.tiles[i].ID == v.activeTileID)
	}
	v.updateSlotChrome()
	if !active && v.mw != nil {
		v.mw.TransitionAudioSession(sourceStoppedEvent("wall"))
	}
	v.syncSNIPlayback()
}

func (v *VideoWallView) SetPaused(paused bool) {
	v.wallPaused = paused
	if paused && v.activeTileID != "" {
		v.lastActiveTileID = v.activeTileID
	}
	if !paused && v.activeTileID == "" && v.lastActiveTileID != "" {
		v.activeTileID = v.lastActiveTileID
	}
	activeTitle := ""
	for i := 0; i < maxWallSlots; i++ {
		if v.slots[i] == nil || v.slots[i].player == nil || v.slots[i].hasError {
			if i < len(v.pageTiles) {
				v.pageTiles[i].IsAudioOn = false
			}
			continue
		}
		p := v.slots[i].player
		p.SetPaused(paused || !v.stageActive)
		isAudioOn := i < len(v.pageTiles) && v.pageTiles[i].ID == v.activeTileID && !paused && v.stageActive
		if i < len(v.pageTiles) {
			v.pageTiles[i].IsAudioOn = isAudioOn
			if isAudioOn {
				activeTitle = v.pageTiles[i].Title
			}
		}
		p.SetMute(!isAudioOn)
	}
	for i := range v.tiles {
		v.tiles[i].IsAudioOn = (!paused && v.stageActive && v.tiles[i].ID == v.activeTileID)
	}
	v.updateSlotChrome()
	if v.mw != nil {
		if paused || !v.stageActive || activeTitle == "" {
			v.mw.TransitionAudioSession(sourceStoppedEvent("wall"))
		} else {
			v.mw.TransitionAudioSession(sourceStartedPlayingEvent("wall", true))
		}
		v.mw.syncMPRIS()
	}
	v.syncSNIPlayback()
	if v.mw != nil {
		v.mw.UpdateSidebarStatus()
	}
}

func (v *VideoWallView) TogglePlayPause() {
	if len(v.tiles) == 0 {
		return
	}
	if !v.wallPaused {
		v.SetPaused(true)
		return
	}
	if v.activeTileID == "" && v.lastActiveTileID == "" {
		v.lastActiveTileID = v.tiles[0].ID
	}
	v.SetPaused(false)
}

func (v *VideoWallView) Stop() {
	v.SetPaused(true)
	if v.mw != nil {
		v.mw.syncMPRIS()
	}
	v.app.SyncSNIPlayback()
}

func (v *VideoWallView) PromptAddTile() {
	dlg := gtk.NewFileDialog()
	dlg.SetTitle(state.Tr("wall.tile.addLocal", "Add Local Video Tile"))
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		f, err := dlg.OpenFinish(wrapAsyncResult(resPtr))
		if err != nil || f == nil {
			return
		}
		if path := f.GetPath(); path != "" {
			v.AddTile(path, filepath.Base(path))
		}
	})
	dlg.Open(&v.mw.Win.Window, nil, cb, token)
}

func (v *VideoWallView) AddTile(source, title string) {
	tile := models.TubeWallTile{
		ID:         fmt.Sprintf("tile-%d", time.Now().UnixNano()),
		Title:      title,
		Source:     source,
		Subtitle:   state.Tr("nav.muteSource", "Muted"),
		Resolution: "Auto",
	}
	next := append(append([]models.TubeWallTile(nil), v.tiles...), tile)
	if err := v.app.Prefs.Update(func(p *models.Preferences) { p.VideoWallTiles = next }); err != nil {
		v.mw.ShowToast(state.Tr("wall.saveTileFailedPrefix", "Failed to save Wall tile: ") + err.Error())
		return
	}
	wasAudible := v.hasAudibleActiveTile()
	v.tiles = next
	if v.activeTileID == "" {
		v.activeTileID = tile.ID
	}
	// Jump cleanly to the last page when a newly added tile lands past the current page.
	v.currentPage = (len(next) - 1) / maxWallSlots
	v.closeAllSlotPlayers()
	v.Refresh()
	v.syncAddTileAudioSession(wasAudible)
}

func (v *VideoWallView) syncAddTileAudioSession(wasAudible bool) {
	if v == nil || v.mw == nil {
		return
	}
	if v.hasAudibleActiveTile() {
		v.mw.TransitionAudioSession(sourceStartedPlayingEvent("wall", true))
	} else if wasAudible {
		v.mw.TransitionAudioSession(sourceStoppedEvent("wall"))
	}
	v.mw.syncMPRIS()
	v.mw.UpdateSidebarStatus()
}

func (v *VideoWallView) MuteAll() {
	v.abortAbandonedFade(-1, -1)
	v.activeTileID = ""
	v.lastActiveTileID = ""
	for i := range v.tiles {
		v.tiles[i].IsAudioOn = false
	}
	for i := range v.pageTiles {
		v.pageTiles[i].IsAudioOn = false
		if i < maxWallSlots && v.slots[i].player != nil {
			v.slots[i].player.SetMute(true)
			v.slots[i].player.SetVolume(100)
		}
	}
	v.updateSlotChrome()
	if v.mw != nil {
		v.mw.TransitionAudioSession(sourceStoppedEvent("wall"))
		v.mw.syncMPRIS()
		v.mw.UpdateSidebarStatus()
	}
}

// fadeParticipantActions returns which slot indices must be muted & reset when starting a new transition.
func fadeParticipantActions(fadeActive bool, oldFrom, oldTo, nextFrom, nextTo int) (muteIndices []int) {
	if !fadeActive {
		return nil
	}
	if oldFrom >= 0 && oldFrom != nextFrom && oldFrom != nextTo {
		muteIndices = append(muteIndices, oldFrom)
	}
	if oldTo >= 0 && oldTo != oldFrom && oldTo != nextFrom && oldTo != nextTo {
		muteIndices = append(muteIndices, oldTo)
	}
	return muteIndices
}

func (v *VideoWallView) abortAbandonedFade(nextFrom, nextTo int) {
	for _, idx := range fadeParticipantActions(v.fadeActive, v.fadeFromIdx, v.fadeToIdx, nextFrom, nextTo) {
		if idx < maxWallSlots && v.slots[idx].player != nil {
			v.slots[idx].player.SetMute(true)
			v.slots[idx].player.SetVolume(100)
		}
	}
	v.fadeActive = false
	v.fadeFromIdx = -1
	v.fadeToIdx = -1
}

func (v *VideoWallView) SelectAudioTile(id string) {
	// If target tile lives on another page, jump to that page cleanly first.
	globalIdx := -1
	for i, t := range v.tiles {
		if t.ID == id {
			globalIdx = i
			break
		}
	}
	jumpedPage := false
	if globalIdx >= 0 {
		targetPage := globalIdx / maxWallSlots
		if targetPage != v.currentPage {
			jumpedPage = true
			v.closeAllSlotPlayers()
			v.currentPage = targetPage
			v.Refresh()
		}
	}
	nextIdx := v.pageSlotIndexForTileID(id)
	if nextIdx < 0 || nextIdx >= maxWallSlots || v.slots[nextIdx] == nil || v.slots[nextIdx].player == nil || v.slots[nextIdx].hasError {
		if v.mw != nil {
			if jumpedPage || v.activeTileID == id {
				v.mw.TransitionAudioSession(sourceStoppedEvent("wall"))
				v.mw.syncMPRIS()
				v.mw.UpdateSidebarStatus()
			}
			if v.mw.ToastOverlay != nil {
				v.mw.ShowToast(state.Tr("wall.tileUnavailable", "Tile unavailable"))
			}
		}
		return
	}
	prevIdx := v.pageSlotIndexForTileID(v.activeTileID)
	// Mute & reset any unfinished prior fade participants (e.g. A->B->C within 400ms).
	v.abortAbandonedFade(prevIdx, nextIdx)
	if v.mw != nil {
		v.mw.TransitionAudioSession(sourceStartedPlayingEvent("wall", true))
	}
	v.wallPaused = false
	v.activeTileID = id
	v.lastActiveTileID = id
	v.lastSwitchAt = time.Now()
	if v.preCueTileID == id {
		v.preCueTileID = ""
	}
	for i := range v.tiles {
		v.tiles[i].IsAudioOn = (v.tiles[i].ID == id)
	}
	for i := range v.pageTiles {
		v.pageTiles[i].IsAudioOn = (i == nextIdx)
		if i < maxWallSlots && v.slots[i].player != nil && v.stageActive {
			v.slots[i].player.SetPaused(false)
		}
	}
	// Trigger smooth 400ms audio crossfade between old & new active tiles when enabled.
	if v.app.Prefs.WallAudioCrossfadeEnabled() && nextIdx >= 0 && prevIdx >= 0 && prevIdx != nextIdx {
		v.fadeFromIdx = prevIdx
		v.fadeToIdx = nextIdx
		v.fadeStartAt = time.Now()
		v.fadeActive = true
	} else {
		for i := range v.pageTiles {
			if i < maxWallSlots && v.slots[i].player != nil {
				v.slots[i].player.SetVolume(100)
				v.slots[i].player.SetMute(i != nextIdx)
			}
		}
	}
	if v.layout == "stageRail" || v.layout == "spotlight" {
		v.applyLayout(v.layout)
	}
	if v.heroWin != nil && v.heroWin.IsVisible() {
		v.attachActiveToHeroWindow()
	}
	v.updateSlotChrome()
	if v.mw != nil {
		v.mw.syncMPRIS()
	}
	v.syncSNIPlayback()
	if v.mw != nil {
		v.mw.UpdateSidebarStatus()
	}
}

func (v *VideoWallView) Refresh() {
	if v.activeTileID == "" && len(v.tiles) > 0 {
		v.activeTileID = v.tiles[0].ID
	}
	pageSlice, page, totalPages, _, _ := v.computeVisiblePage()
	v.currentPage = page
	v.totalPages = totalPages
	v.pageTiles = pageSlice
	for i := range v.pageTiles {
		v.pageTiles[i].IsAudioOn = (v.pageTiles[i].ID == v.activeTileID && !v.wallPaused && v.stageActive)
	}
	v.syncPageControls()

	for i := 0; i < maxWallSlots; i++ {
		s := v.slots[i]
		if i < len(v.pageTiles) {
			t := v.pageTiles[i]
			if isUnsupportedWebTile(t.Source) {
				if s.player != nil {
					if s.surface != nil {
						s.surface.SetPlayer(nil)
					}
					s.player.Close()
					s.player = nil
				}
				continue
			}
			if s.player == nil {
				if p, err := mpv.NewCore(480, 270); err == nil {
					if v.app != nil && v.app.BandwidthStore != nil {
						p.SetBandwidthStore(v.app.BandwidthStore)
					}
					p.SetLoop(true)
					paused := !v.stageActive || v.wallPaused
					p.SetMute(!t.IsAudioOn || paused)
					p.SetPaused(paused)
					s.player = p
					s.hasError = false
					if s.surface != nil {
						s.surface.SetPlayer(p)
						if loadErr := s.surface.LoadWhenReady(t.Source, 0); loadErr != nil {
							s.surface.SetPlayer(nil)
							p.Close()
							s.player = nil
							s.hasError = true
							continue
						}
					} else if loadErr := p.Load(t.Source); loadErr != nil {
						p.Close()
						s.player = nil
						s.hasError = true
						continue
					}
					v.loadHeatCurveAsync(i, t.Source)
				}
			}
		} else {
			if s.player != nil {
				if s.surface != nil {
					s.surface.SetPlayer(nil)
				}
				s.player.Close()
				s.player = nil
			} else if s.surface != nil {
				s.surface.Clear()
			}
			s.heatCurve = nil
		}
	}
	v.applyLayout(v.layout)
	v.updateSlotChrome()
	v.syncSNIPlayback()
}

func (v *VideoWallView) Close() {
	if v.timerID != 0 {
		glib.SourceRemove(v.timerID)
		v.timerID = 0
	}
	v.restoreHeroPlayerToWall()
	if v.heroWin != nil {
		v.heroWin.Destroy()
		v.heroWin = nil
	}
	for i := 0; i < maxWallSlots; i++ {
		if v.slots[i].surface != nil {
			v.slots[i].surface.Close()
			v.slots[i].surface = nil
		}
		if v.slots[i].player != nil {
			v.slots[i].player.Close()
			v.slots[i].player = nil
		}
	}
}
