package ui

import (
	"context"
	"flag"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unsafe"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/graphene"
	"codeberg.org/puregotk/puregotk/v4/gsk"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/cefclient"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/dbus"
	"github.com/xiaolai/scena/apps/linux/internal/extplugin"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

const AppID = "com.scenaplayer.app"

// LaunchOptions configures startup flags (including deterministic screenshot automation routes).
type LaunchOptions struct {
	InitialRoute    string
	Theme           string
	Language        string
	MediaPath       string
	SubtitlePath    string
	Width           int
	Height          int
	OpenPrefs       bool
	PrefsPage       string
	OpenInspector   bool
	InspectorTab    string
	OpenShortcuts   bool
	ShowHUD         bool
	DemoMode        bool
	RevealSecret    bool
	SnapshotPath    string
	SnapshotDelayMS int
	ChannelURL      string
	Args            []string
}

// ParseLaunchOptions parses CLI arguments (used both at startup and on secondary GApplication launches).
func ParseLaunchOptions(args []string) (LaunchOptions, []string) {
	fs := flag.NewFlagSet("scena-gtk", flag.ContinueOnError)
	fs.SetOutput(os.Stderr)
	route := fs.String("route", "", "Initial route")
	theme := fs.String("theme", "", "Override color scheme: system|light|dark")
	appearance := fs.String("appearance", "", "Alias for --theme: system|light|dark")
	language := fs.String("language", "", "Override UI language: en|zh-Hans")
	media := fs.String("media", "", "Open local media file in Cinema Player")
	sub := fs.String("subtitle", "", "Optional subtitle file for Cinema Player")
	width := fs.Int("width", 0, "Initial window width")
	height := fs.Int("height", 0, "Initial window height")
	openPrefs := fs.Bool("open-preferences", false, "Open Preferences dialog")
	prefsPage := fs.String("prefs-page", "", "Open specific Preferences page: general|playback|channels|plugins|videowall|ratings")
	openSettings := fs.String("open-settings", "", "Open Preferences dialog on tab")
	settingsTab := fs.String("settings-tab", "", "Open Preferences dialog on tab")
	openInsp := fs.Bool("open-inspector", false, "Open Cinema sliding Inspector")
	inspTab := fs.String("inspector-tab", "", "Select Cinema Inspector tab: audio|video|subs|queue|info")
	openShortcuts := fs.Bool("open-shortcuts", false, "Open Keyboard Shortcuts dialog")
	showHUD := fs.Bool("show-hud", false, "Keep Cinema floating HUD visible (disables auto-hide)")
	demo := fs.Bool("demo", false, "Seed sample watch history cards when empty")
	revealSecret := fs.Bool("reveal-secret", false, "Start with secret channels revealed")
	snapshot := fs.String("snapshot", "", "Capture GTK window tree to PNG path and exit")
	snapshotDelay := fs.Int("snapshot-delay-ms", 1800, "Delay before capturing --snapshot (ms)")
	channelURL := fs.String("channel-url", "", "Optional initial URL override for WebChannel")
	_ = fs.Parse(args)
	resolvedTheme := *theme
	if resolvedTheme == "" {
		resolvedTheme = *appearance
	}
	resolvedOpenPrefs := *openPrefs
	resolvedPrefsPage := *prefsPage
	if *openSettings != "" {
		resolvedOpenPrefs = true
		resolvedPrefsPage = *openSettings
	}
	if *settingsTab != "" {
		resolvedOpenPrefs = true
		resolvedPrefsPage = *settingsTab
	}
	return LaunchOptions{
		InitialRoute:    *route,
		Theme:           resolvedTheme,
		Language:        strings.TrimSpace(*language),
		MediaPath:       *media,
		SubtitlePath:    *sub,
		Width:           *width,
		Height:          *height,
		OpenPrefs:       resolvedOpenPrefs,
		PrefsPage:       resolvedPrefsPage,
		OpenInspector:   *openInsp,
		InspectorTab:    *inspTab,
		OpenShortcuts:   *openShortcuts,
		ShowHUD:         *showHUD,
		DemoMode:        *demo,
		RevealSecret:    *revealSecret,
		SnapshotPath:    *snapshot,
		SnapshotDelayMS: *snapshotDelay,
		ChannelURL:      *channelURL,
		Args:            fs.Args(),
	}, fs.Args()
}

type AppController struct {
	AdwApp             *adw.Application
	Opts               LaunchOptions
	Kernel             *coreabi.Kernel
	kernelEr           string
	Prefs              *state.PreferencesStore
	ChannelsState      *state.ChannelsStateStore
	Catalog            *state.ChannelCatalog
	History            *state.WatchHistoryStore
	Podcasts           *state.PodcastStore
	Favorites          *state.WallFavoritesStore
	TasteProfile       *state.WallTasteProfileStore
	WallFeeds          *state.WallFeedConfigStore
	Secrets            *state.SecretStore
	PluginManager      *extplugin.Manager
	Ratings            *state.RatingsService
	RatingsCacheHandle string
	SecretRevealed     bool
	BandwidthStore     *mpv.BandwidthMemoryStore
	MPRIS              *dbus.MPRISService
	SNI                *dbus.SNIService
	Inhibitor          *dbus.SleepInhibitor
	PowerMonitor       *dbus.PowerMonitor
	secretSvc          *dbus.FreeDesktopSecrets
	gtkAnimNotify      notifySlot
	Window             *MainWindow
	QuitProtection     *QuitProtectionPolicy
	exitCode           int
	isPrimaryInstance  bool
	isSnapshotMode     bool
	didInitialLaunch   bool

	// Single reusable UI dispatch queue (eliminates per-event purego IdleAdd leaks, P0-3).
	uiMu          sync.Mutex
	uiQueue       []func()
	uiDrainQueued bool
	onUIDrain     glib.SourceFunc

	// Retained long-lived callbacks (never GC-unsafe local &cb).
	onStartup         func(gio.Application)
	onActivate        func(gio.Application)
	onCommandLine     func(gio.Application, uintptr) int32
	onOpen            func(gio.Application, uintptr, int32, string)
	onActPrefs        func(gio.SimpleAction, uintptr)
	onActQuit         func(gio.SimpleAction, uintptr)
	onActQuitShortcut func(gio.SimpleAction, uintptr)
	onActOpen         func(gio.SimpleAction, uintptr)
	onActCloseMed     func(gio.SimpleAction, uintptr)
	onActOpenURL      func(gio.SimpleAction, uintptr)
	onActHideToTray   func(gio.SimpleAction, uintptr)
	onActSecret       func(gio.SimpleAction, uintptr)
	onActCheckUpdates func(gio.SimpleAction, uintptr)
	onActOpenRelease  func(gio.SimpleAction, uintptr)
	updateCheckBusy   bool
	latestReleaseURL  string
	onQuitArmTimer    glib.SourceFunc
	quitArmTimerID    uint32
	quitArmDeadline   time.Time
	onSnapTimer       glib.SourceFunc
	snapAttempts      int
	snapTarget        string
}

func NewAppController(opts LaunchOptions) *AppController {
	cfgDir, dataDir := state.XDGDirs()
	prefs := state.NewPreferencesStore(cfgDir, dataDir)
	lang := prefs.Snapshot().UILanguage
	if opts.Language != "" {
		lang = state.NormalizeUILanguage(opts.Language)
	}
	state.SetLanguageOverride(lang)
	if opts.Theme == "light" || opts.Theme == "dark" || opts.Theme == "system" {
		_ = prefs.Update(func(p *models.Preferences) { p.Theme = opts.Theme })
	}

	var k *coreabi.Kernel
	var kErr string
	if opened, err := coreabi.Open("", `{"platform":"linux"}`); err != nil {
		kErr = err.Error()
	} else {
		k = opened
		coreabi.SetShared(opened)
	}

	catalog := state.LoadChannelCatalog(k, "")
	chState := state.NewChannelsStateStore(k, cfgDir, prefs, catalog.AllIDs())
	catalog.SyncCustomChannels(chState.Snapshot().CustomChannels)
	history := state.NewWatchHistoryStore(k, prefs.WatchHistoryPath())
	// Never fabricate watch history on normal first launch; strictly gate behind --demo or --snapshot.
	if opts.DemoMode || opts.SnapshotPath != "" {
		history.SeedDemoIfEmpty()
	}
	podcasts := state.NewPodcastStore(k, prefs.PodcastsPath())
	favorites := state.NewWallFavoritesStore(prefs.WallFavoritesPath())
	taste := state.NewWallTasteProfileStore(prefs.WallTastePath())
	wallFeeds := state.NewWallFeedConfigStore(prefs.WallFeedsPath())
	var ratingsHandle string
	if k != nil {
		cacheDB := filepath.Join(dataDir, "ratings-cache.sqlite")
		if h, err := state.OpenRatingsCacheWithBackup(k, cacheDB); err == nil && h != "" {
			ratingsHandle = h
		}
	}

	flags := gio.GApplicationHandlesOpenValue | gio.GApplicationHandlesCommandLineValue
	if opts.SnapshotPath != "" {
		// Snapshot runs must never hijack an already-running primary desktop instance.
		flags |= gio.GApplicationNonUniqueValue
	}
	app := adw.NewApplication(AppID, flags)
	var secretSvc *dbus.FreeDesktopSecrets
	var secretBackend state.SecretBackend
	if opts.SnapshotPath == "" {
		if svc, err := dbus.NewFreeDesktopSecrets(); err == nil {
			secretSvc = svc
			secretBackend = svc
		}
	}
	secrets := state.NewSecretStore(prefs, secretBackend)
	if opts.SnapshotPath == "" {
		secrets.MigrateFromPreferences()
	}
	pluginMgr := extplugin.NewManager(k, cfgDir, dataDir)
	ratingsSvc := state.NewRatingsService(k, prefs, ratingsHandle)
	ratingsSvc.SetSecretStore(secrets)
	ac := &AppController{
		AdwApp:             app,
		Opts:               opts,
		Kernel:             k,
		kernelEr:           kErr,
		Prefs:              prefs,
		ChannelsState:      chState,
		Catalog:            catalog,
		History:            history,
		Podcasts:           podcasts,
		Favorites:          favorites,
		TasteProfile:       taste,
		WallFeeds:          wallFeeds,
		Secrets:            secrets,
		PluginManager:      pluginMgr,
		Ratings:            ratingsSvc,
		RatingsCacheHandle: ratingsHandle,
		BandwidthStore:     mpv.NewBandwidthMemoryStore(mpv.DefaultBandwidthMemoryPath()),
		QuitProtection:     NewQuitProtectionPolicy(QuitProtectionWindow, nil),
		secretSvc:          secretSvc,
		isSnapshotMode:     opts.SnapshotPath != "",
	}
	if !ac.isSnapshotMode {
		snap := prefs.Snapshot()
		if state.ShouldWeeklyRefreshIMDb(snap.IMDbAutoRefresh, snap.IMDbLastSyncUnix, time.Now()) {
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), 120*time.Second)
				defer cancel()
				_, _ = ratingsSvc.DownloadAndImportIMDb(ctx, snap.ImdbDatabasePath, state.IMDbDatasetURL)
			}()
		}
	}
	ac.onUIDrain = func(_ uintptr) bool {
		ac.drainUIQueue()
		return false
	}
	return ac
}

func (a *AppController) KernelError() string { return a.kernelEr }

func (a *AppController) WidevineStatus() models.WidevineStatus {
	return cefclient.DiscoverWidevineCDM(a.Prefs.Snapshot().WidevineCDMPath, a.Prefs.DataDir())
}

func (a *AppController) IsDarkMode() bool {
	mode := a.Prefs.Snapshot().Theme
	switch mode {
	case "light":
		return false
	case "dark":
		return true
	default:
		if sm := adw.StyleManagerGetDefault(); sm != nil {
			return sm.GetDark()
		}
		return true
	}
}

func (a *AppController) ApplyTheme(mode string) {
	sm := adw.StyleManagerGetDefault()
	if sm != nil {
		switch mode {
		case "light":
			sm.SetColorScheme(adw.ColorSchemeForceLightValue)
		case "dark":
			sm.SetColorScheme(adw.ColorSchemeForceDarkValue)
		default:
			sm.SetColorScheme(adw.ColorSchemeDefaultValue)
		}
	}
	if a.Window != nil && a.Window.WebChannel != nil {
		a.Window.WebChannel.SyncColorScheme(a.Prefs.PreferDarkThemeOnWebsites() && a.IsDarkMode())
	}
}

// ApplyLanguage switches the active UI language immediately across tray, window, and open dialogs.
func (a *AppController) ApplyLanguage(lang string) {
	state.SetLanguageOverride(lang)
	if a.SNI != nil {
		a.SNI.RefreshMenu()
	}
	if a.Window == nil {
		return
	}
	a.Window.RefreshLanguage()
	if a.Window.prefsDlg != nil && a.Window.prefsDlg.IsOpen() {
		a.dispatchUI(func() {
			if a.Window == nil || a.Window.prefsDlg == nil || !a.Window.prefsDlg.IsOpen() {
				return
			}
			a.Window.prefsDlg.Dialog.ForceClose()
			a.Window.prefsDlg = nil
			a.Window.OpenPreferences()
			a.Window.prefsDlg.ShowPage("general")
			a.Window.ShowToast(state.Tr("settings.languageRestartHint", "Some system menus update after relaunching Scena."))
		})
	}
}

func (a *AppController) Run(args []string) int {
	a.onStartup = func(_ gio.Application) {
		a.isPrimaryInstance = true
		registerIconSearchPath()
		loadStylesheets()
		a.ApplyTheme(a.Prefs.Snapshot().Theme)
		a.registerActions()
		a.startDBusServices()
	}
	a.AdwApp.ConnectStartup(&a.onStartup)

	// Present window BEFORE applyLaunchOptions so AdwDialog.Present (e.g. --open-preferences / --route settings)
	// always targets a mapped window.
	a.onActivate = func(_ gio.Application) {
		a.isPrimaryInstance = true
		a.ensureWindow()
		a.Window.PresentMain()
		if !a.didInitialLaunch {
			a.didInitialLaunch = true
			a.applyLaunchOptions(a.Opts)
			a.maybeStartAutoUpdateCheck()
		}
	}
	a.AdwApp.ConnectActivate(&a.onActivate)

	// Preserve CLI flags on second launches by parsing forwarded GApplicationCommandLine argv (P2).
	a.onCommandLine = func(_ gio.Application, cmdPtr uintptr) int32 {
		a.isPrimaryInstance = true
		a.ensureWindow()
		a.Window.PresentMain()
		if cmdPtr != 0 {
			cmd := gio.ApplicationCommandLineNewFromInternalPtr(cmdPtr)
			if cmd != nil {
				var argc int32
				argv := cmd.GetArguments(&argc)
				cwd := cmd.GetCwd()
				if len(argv) > 1 {
					parsed, pos := ParseLaunchOptions(argv[1:])
					a.didInitialLaunch = true
					if parsed.Theme == "light" || parsed.Theme == "dark" || parsed.Theme == "system" {
						if err := a.Prefs.Update(func(p *models.Preferences) { p.Theme = parsed.Theme }); err == nil {
							a.ApplyTheme(parsed.Theme)
						}
					}
					if parsed.Language != "" {
						a.ApplyLanguage(state.NormalizeUILanguage(parsed.Language))
					}
					if parsed.DemoMode && a.History != nil {
						a.History.SeedDemoIfEmpty()
					}
					if parsed.ChannelURL != "" {
						a.Opts.ChannelURL = parsed.ChannelURL
					}
					if parsed.MediaPath != "" && !filepath.IsAbs(parsed.MediaPath) && !strings.Contains(parsed.MediaPath, "://") && cwd != "" {
						parsed.MediaPath = filepath.Join(cwd, parsed.MediaPath)
					}
					if parsed.SubtitlePath != "" && !filepath.IsAbs(parsed.SubtitlePath) && cwd != "" {
						parsed.SubtitlePath = filepath.Join(cwd, parsed.SubtitlePath)
					}
					a.applyLaunchOptions(parsed)
					for _, arg := range pos {
						a.handleOpenTargetWithCwd(arg, cwd)
					}
				} else if !a.didInitialLaunch {
					a.didInitialLaunch = true
					a.applyLaunchOptions(a.Opts)
				}
			}
		} else if !a.didInitialLaunch {
			a.didInitialLaunch = true
			a.applyLaunchOptions(a.Opts)
		}
		return 0
	}
	a.AdwApp.ConnectCommandLine(&a.onCommandLine)

	// Decode the GFile** array passed by GApplication::open (never inspect argv[0]).
	a.onOpen = func(_ gio.Application, filesPtr uintptr, nFiles int32, _ string) {
		a.ensureWindow()
		a.Window.PresentMain()
		if nFiles <= 0 || filesPtr == 0 {
			return
		}
		ptrs := unsafe.Slice((*uintptr)(unsafe.Pointer(filesPtr)), int(nFiles)) // nolint:unsafeptr // GIO-owned GFile* array for callback duration.
		for _, fp := range ptrs {
			if fp == 0 {
				continue
			}
			f := &gio.FileBase{Ptr: fp}
			if uri := f.GetUri(); strings.HasPrefix(uri, "scena://") {
				a.handleOpenTarget(uri)
				return
			}
			if p := f.GetPath(); p != "" {
				a.handleOpenTarget(p)
				return
			}
		}
	}
	a.AdwApp.ConnectOpen(&a.onOpen)

	rc := a.AdwApp.Run(int32(len(args)), args)
	a.Shutdown()
	if a.exitCode != 0 {
		return a.exitCode
	}
	return int(rc)
}

func (a *AppController) handleOpenTarget(target string) {
	a.handleOpenTargetWithCwd(target, "")
}

func (a *AppController) handleOpenTargetWithCwd(target, cwd string) {
	if a.Window == nil || target == "" {
		return
	}
	low := strings.ToLower(strings.TrimSpace(target))
	if strings.HasPrefix(low, "scena://") {
		if r, err := state.ParseDeepLink(target); err == nil {
			a.Window.Navigate(r)
		} else {
			a.Window.ShowToast(err.Error())
		}
		return
	}
	if strings.HasPrefix(low, "http://") || strings.HasPrefix(low, "https://") {
		if state.IsXiaoyuzhouEpisodeURL(target) && a.Podcasts != nil {
			a.Window.ResolveAndPlayXiaoyuzhou(target)
			return
		}
		a.Window.PlayInCinema(target, "", "", 0)
		return
	}
	resolved := target
	if strings.HasPrefix(low, "file://") {
		if u, err := url.Parse(target); err == nil && u.Path != "" {
			// url.Parse already percent-decodes u.Path once; do NOT call PathUnescape again (%2520 -> %20).
			resolved = u.Path
		}
	} else if !filepath.IsAbs(resolved) && cwd != "" {
		resolved = filepath.Join(cwd, resolved)
	}
	if st, err := os.Stat(resolved); err == nil && !st.IsDir() {
		a.Window.PlayInCinema(resolved, "", "", 0)
	}
}

func (a *AppController) ensureWindow() {
	if a.Window != nil {
		return
	}
	a.Window = NewMainWindow(a)
	if a.Opts.Width > 0 && a.Opts.Height > 0 {
		a.Window.Win.SetDefaultSize(int32(a.Opts.Width), int32(a.Opts.Height))
	}
	a.registerWindowActions()
}

func (a *AppController) applyLaunchOptions(opts LaunchOptions) {
	if opts.Width > 0 && opts.Height > 0 && a.Window != nil {
		a.Window.Win.SetDefaultSize(int32(opts.Width), int32(opts.Height))
	}
	if opts.InitialRoute != "" {
		raw := opts.InitialRoute
		if strings.HasPrefix(raw, "scena://") {
			if r, err := state.ParseDeepLink(raw); err == nil {
				a.Window.Navigate(r)
			}
		} else if strings.HasPrefix(raw, "channel:") {
			a.Window.Navigate(models.Route{Kind: "channel", ChannelID: strings.TrimPrefix(raw, "channel:")})
		} else {
			a.Window.Navigate(models.Route{Kind: raw})
		}
	}
	if opts.MediaPath != "" {
		if opts.InitialRoute == "videowall" {
			a.Window.VideoWall.AddTile(opts.MediaPath, "demo.mp4")
			if len(a.Window.VideoWall.tiles) > 0 {
				a.Window.VideoWall.SelectAudioTile(a.Window.VideoWall.tiles[0].ID)
			}
		} else {
			a.Window.PlayInCinema(opts.MediaPath, "", opts.SubtitlePath, 0)
		}
	}
	if opts.RevealSecret {
		a.SecretRevealed = true
		if a.Window != nil {
			a.Window.RebuildSidebar()
		}
	}
	if opts.ShowHUD && a.Window != nil && a.Window.Cinema != nil {
		a.Window.Cinema.hudPinned = true
		a.Window.Cinema.wakeHUD()
	}
	if opts.OpenInspector && a.Window != nil && a.Window.Cinema != nil {
		tab := opts.InspectorTab
		a.dispatchUI(func() {
			a.Window.Cinema.SetInspectorVisible(true)
			if tab != "" && a.Window.Cinema.inspector != nil {
				a.Window.Cinema.inspector.SelectTab(tab)
			}
		})
	}
	if opts.OpenShortcuts && a.Window != nil {
		a.dispatchUI(func() {
			a.Window.ShowShortcutsDialog()
		})
	}
	if opts.OpenPrefs || opts.PrefsPage != "" {
		page := opts.PrefsPage
		a.dispatchUI(func() {
			a.Window.OpenPreferences()
			if page != "" && a.Window.prefsDlg != nil {
				a.Window.prefsDlg.ShowPage(page)
			}
		})
	}
	if opts.SnapshotPath != "" {
		delay := opts.SnapshotDelayMS
		if delay < 400 {
			delay = 400
		}
		a.snapAttempts = 0
		a.snapTarget = opts.SnapshotPath
		a.onSnapTimer = func(_ uintptr) bool {
			a.snapAttempts++
			// Freeze SetPaintable churn right before capturing so GTK4's WidgetPaintable has a stable
			// frame with real decoded video pixels (never an invalidated mid-upload empty render node).
			if a.Window != nil && a.snapAttempts >= 1 {
				if a.Window.Cinema != nil {
					a.Window.Cinema.hudPinned = true
					a.Window.Cinema.freezeRender = true
				}
				if a.Window.VideoWall != nil {
					a.Window.VideoWall.freezeRender = true
				}
			}
			// Wait 1 extra retry after freezing so the current compositor tick completes cleanly.
			if a.snapAttempts == 1 && (a.Window.activeRoute.Kind == "cinema" || a.Window.activeRoute.Kind == "videowall") {
				return true
			}
			err := a.captureWindowSnapshot(a.snapTarget)
			if err != nil {
				fmt.Fprintf(os.Stderr, "snapshot attempt %d failed: %v\n", a.snapAttempts, err)
				if a.snapAttempts < 20 {
					return true
				}
				a.exitCode = 1
			}
			a.AdwApp.Quit()
			return false
		}
		glib.TimeoutAdd(uint32(delay), &a.onSnapTimer, 0)
	}
}

func (a *AppController) captureWindowSnapshot(outPath string) error {
	if a.Window == nil || a.Window.Win == nil {
		return fmt.Errorf("window not initialized")
	}
	w := float64(a.Window.Win.GetWidth())
	h := float64(a.Window.Win.GetHeight())
	if w <= 1 || h <= 1 {
		if a.Opts.Width > 0 {
			w = float64(a.Opts.Width)
		} else {
			w = float64(WindowDefaultWidth)
		}
		if a.Opts.Height > 0 {
			h = float64(a.Opts.Height)
		} else {
			h = float64(WindowDefaultHeight)
		}
	}
	// Capture visible PreferencesDialog directly when open (AdwDialog renders outside Win root on some backends).
	var targetWidget *gtk.Widget
	if (a.Opts.OpenPrefs || a.Opts.PrefsPage != "") && a.Window.prefsDlg != nil && a.Window.prefsDlg.Dialog != nil {
		targetWidget = &a.Window.prefsDlg.Dialog.Widget
		if tw := float64(targetWidget.GetWidth()); tw > 1 {
			w = tw
		}
		if th := float64(targetWidget.GetHeight()); th > 1 {
			h = th
		}
	} else if a.Opts.OpenShortcuts && a.Window.shortcutsDlg != nil {
		targetWidget = &a.Window.shortcutsDlg.Widget
		if tw := float64(targetWidget.GetWidth()); tw > 1 {
			w = tw
		}
		if th := float64(targetWidget.GetHeight()); th > 1 {
			h = th
		}
	} else {
		targetWidget = &a.Window.Win.Widget
	}
	paintable := gtk.NewWidgetPaintable(targetWidget)
	defer paintable.Unref()
	snap := gtk.NewSnapshot()
	defer snap.Unref()
	paintable.Snapshot(&snap.Snapshot, w, h)
	node := snap.ToNode()
	if node == nil {
		return fmt.Errorf("empty render node (w=%.0f h=%.0f route=%s)", w, h, a.Window.activeRoute.Kind)
	}
	defer node.Unref()

	renderer := gsk.NewCairoRenderer()
	defer renderer.Unref()
	if ok, err := renderer.Realize(nil); !ok {
		return fmt.Errorf("cairo renderer realize failed: %v", err)
	}
	defer renderer.Unrealize()
	rect := graphene.RectAlloc()
	rect.Init(0, 0, float32(w), float32(h))
	tex := renderer.RenderTexture(node, rect)
	if tex == nil {
		return fmt.Errorf("RenderTexture returned nil")
	}
	defer tex.Unref()
	if !tex.SaveToPng(outPath) {
		return fmt.Errorf("SaveToPng(%s) failed", outPath)
	}
	return nil
}

func (a *AppController) IsChannelEnabled(pluginID string) bool {
	if a.ChannelsState != nil {
		return a.ChannelsState.IsChannelEnabled(pluginID)
	}
	return a.Prefs.IsChannelEnabled(pluginID)
}

func (a *AppController) IsChannelVisible(pluginID string) bool {
	if a.ChannelsState != nil {
		return a.ChannelsState.IsChannelVisible(pluginID, a.SecretRevealed)
	}
	if !a.Prefs.IsChannelEnabled(pluginID) {
		return false
	}
	if a.Prefs.IsChannelSecret(pluginID) && !a.SecretRevealed {
		return false
	}
	return true
}

func (a *AppController) IsChannelSecret(pluginID string) bool {
	if a.ChannelsState != nil {
		return a.ChannelsState.IsChannelSecret(pluginID)
	}
	return a.Prefs.IsChannelSecret(pluginID)
}

func (a *AppController) GetExtraAllowedHosts(pluginID string) []string {
	if a.ChannelsState != nil {
		return a.ChannelsState.GetExtraAllowedHosts(pluginID)
	}
	return a.Prefs.GetExtraAllowedHosts(pluginID)
}

func (a *AppController) ToggleSecretRevealed() {
	a.SecretRevealed = !a.SecretRevealed
	if a.Window != nil {
		a.Window.RebuildSidebar()
		if a.SecretRevealed {
			a.Window.ShowToast(state.Tr("nav.revealSecretPlugins", "Secret channels revealed"))
		} else {
			a.Window.ShowToast(state.Tr("nav.hideSecretPlugins", "Secret channels hidden"))
		}
	}
}

func (a *AppController) registerActions() {
	prefsAct := gio.NewSimpleAction("preferences", nil)
	a.onActPrefs = func(_ gio.SimpleAction, _ uintptr) {
		if a.Window != nil {
			a.Window.OpenPreferences()
		}
	}
	prefsAct.ConnectActivate(&a.onActPrefs)
	a.AdwApp.AddAction(prefsAct)
	a.AdwApp.SetAccelsForAction("app.preferences", []string{"<Primary>comma"})

	quitAct := gio.NewSimpleAction("quit", nil)
	a.onActQuit = func(_ gio.SimpleAction, _ uintptr) {
		a.cancelQuitArm()
		if a.QuitProtection != nil {
			_ = a.QuitProtection.HandleMenuQuit()
		}
		if a.Window != nil {
			a.Window.forceQuitting = true
		}
		a.AdwApp.Quit()
	}
	quitAct.ConnectActivate(&a.onActQuit)
	a.AdwApp.AddAction(quitAct)

	quitShortcutAct := gio.NewSimpleAction("quit-shortcut", nil)
	a.onActQuitShortcut = func(_ gio.SimpleAction, _ uintptr) {
		if a.QuitProtection != nil && a.QuitProtection.IsKeyHeld() {
			return
		}
		a.handleQuitShortcut()
	}
	quitShortcutAct.ConnectActivate(&a.onActQuitShortcut)
	a.AdwApp.AddAction(quitShortcutAct)
	a.AdwApp.SetAccelsForAction("app.quit-shortcut", []string{"<Primary>q"})

	secretAct := gio.NewSimpleAction("toggle-secret", nil)
	a.onActSecret = func(_ gio.SimpleAction, _ uintptr) {
		a.ToggleSecretRevealed()
	}
	secretAct.ConnectActivate(&a.onActSecret)
	a.AdwApp.AddAction(secretAct)
	a.AdwApp.SetAccelsForAction("app.toggle-secret", []string{"<Primary><Alt><Shift>h"})

	checkUpdatesAct := gio.NewSimpleAction("check-updates", nil)
	a.onActCheckUpdates = func(_ gio.SimpleAction, _ uintptr) {
		if a.Window != nil {
			a.Window.CheckForUpdates()
		}
	}
	checkUpdatesAct.ConnectActivate(&a.onActCheckUpdates)
	a.AdwApp.AddAction(checkUpdatesAct)

	openReleaseAct := gio.NewSimpleAction("open-update-release", nil)
	a.onActOpenRelease = func(_ gio.SimpleAction, _ uintptr) {
		if a.Window != nil {
			a.Window.OpenLatestReleaseURL()
		}
	}
	openReleaseAct.ConnectActivate(&a.onActOpenRelease)
	a.AdwApp.AddAction(openReleaseAct)
}

// dispatchUI enqueues work onto the GLib main loop using ONE reusable callback slot (P0-3).
func (a *AppController) dispatchUI(fn func()) {
	a.uiMu.Lock()
	a.uiQueue = append(a.uiQueue, fn)
	shouldSchedule := !a.uiDrainQueued
	if shouldSchedule {
		a.uiDrainQueued = true
	}
	a.uiMu.Unlock()
	if shouldSchedule {
		glib.IdleAdd(&a.onUIDrain, 0)
	}
}

func (a *AppController) drainUIQueue() {
	for {
		a.uiMu.Lock()
		if len(a.uiQueue) == 0 {
			a.uiDrainQueued = false
			a.uiMu.Unlock()
			return
		}
		batch := a.uiQueue
		a.uiQueue = nil
		a.uiMu.Unlock()
		for _, fn := range batch {
			fn()
		}
	}
}

func (a *AppController) Shutdown() {
	a.cancelQuitArm()
	// Secondary forwarding processes never become primary and MUST NOT delete the live primary instance's Secret profile!
	if !a.isPrimaryInstance {
		if a.Kernel != nil {
			a.Kernel.Close()
		}
		return
	}
	if a.Window != nil {
		a.saveWindowGeometry()
		a.Window.Cinema.Close()
		a.Window.VideoWall.Close()
		a.Window.WebChannel.Close()
	}
	if a.BandwidthStore != nil {
		a.BandwidthStore.Flush()
	}
	if a.PowerMonitor != nil {
		a.PowerMonitor.Close()
		a.PowerMonitor = nil
	}
	if a.PluginManager != nil {
		a.PluginManager.StopAll()
	}
	if a.secretSvc != nil {
		a.secretSvc.Close()
		a.secretSvc = nil
	}
	if a.Inhibitor != nil {
		a.Inhibitor.Close()
		a.Inhibitor = nil
	}
	if a.isPrimaryInstance && !a.isSnapshotMode && a.Prefs.Snapshot().ClearSecretOnExit && a.Catalog != nil && a.Catalog.SecretProfileUUID != "" {
		secretDir := a.Prefs.WebChannelsRoot() + string(os.PathSeparator) + a.Catalog.SecretProfileUUID
		_ = os.RemoveAll(secretDir)
	}
	if a.MPRIS != nil {
		a.MPRIS.Close()
	}
	if a.SNI != nil {
		a.SNI.Close()
	}
	if a.Ratings != nil {
		a.Ratings.CloseIMDb()
	}
	if a.Kernel != nil && a.RatingsCacheHandle != "" {
		_ = a.Kernel.CloseRatingsCache(a.RatingsCacheHandle)
		a.RatingsCacheHandle = ""
	}
	if a.Kernel != nil {
		a.Kernel.Close()
	}
	cleanupChannelSymbolsDir()
}
