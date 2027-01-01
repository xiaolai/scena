package ui

import (
	"context"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/extplugin"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

var reChannelSlugChars = regexp.MustCompile(`[^a-z0-9]+`)

func runPluginCLI(args []string, asJSON bool) int {
	return runPluginCLIWithLib(args, "", asJSON)
}

func runPluginCLIWithLib(args []string, libPath string, asJSON bool) int {
	if len(args) == 0 || args[0] == "list" {
		cfgDir, dataDir := state.XDGDirs()
		prefs := state.NewPreferencesStore(cfgDir, dataDir)
		k, err := coreabi.Open(libPath, `{"platform":"linux"}`)
		if err != nil {
			printCLIError("Rust core unavailable: "+err.Error(), asJSON)
			return 1
		}
		defer k.Close()
		cat := state.LoadChannelCatalog(k, "")
		cs := state.NewChannelsStateStore(k, cfgDir, prefs, cat.AllIDs())
		mgr := extplugin.NewManager(k, cfgDir, dataDir)
		discovered, _ := mgr.Discover()
		rows := make([]map[string]any, 0, len(cat.Channels)+len(discovered)+1)
		seen := map[string]bool{}
		for _, p := range discovered {
			seen[p.ID] = true
			rows = append(rows, map[string]any{
				"id":           p.ID,
				"name":         p.Name,
				"version":      p.Version,
				"kind":         p.Kind,
				"enabled":      p.Enabled,
				"capabilities": p.Capabilities,
				"path":         p.ManifestPath,
			})
		}
		if yt := extplugin.LocateYtDlpExecutable(); yt != "" && !seen[YtDlpPluginID] {
			rows = append(rows, map[string]any{
				"id":      YtDlpPluginID,
				"name":    "yt-dlp",
				"kind":    "external-stdio",
				"enabled": prefs.IsPluginEnabled(YtDlpPluginID),
				"path":    yt,
			})
		}
		for _, ch := range cat.Channels {
			rows = append(rows, map[string]any{"id": ch.PluginID(), "name": ch.Name(), "kind": "webChannel", "enabled": cs.IsChannelEnabled(ch.PluginID())})
		}
		if asJSON {
			printJSON(map[string]any{"plugins": rows})
		} else {
			for _, r := range rows {
				fmt.Printf("%-42s %-14s enabled=%v\n", r["id"], r["kind"], r["enabled"])
			}
		}
		return 0
	}
	if (args[0] == "enable" || args[0] == "disable") && len(args) >= 2 {
		targetID := strings.TrimSpace(args[1])
		enabled := args[0] == "enable"
		cfgDir, dataDir := state.XDGDirs()
		prefs := state.NewPreferencesStore(cfgDir, dataDir)
		if strings.EqualFold(targetID, YtDlpPluginID) {
			if err := prefs.SetPluginEnabled(YtDlpPluginID, enabled); err != nil {
				printCLIError(err.Error(), asJSON)
				return 1
			}
			mgr := extplugin.NewManager(nil, cfgDir, dataDir)
			_ = mgr.SetEnabled(YtDlpPluginID, enabled)
			if asJSON {
				printJSON(map[string]any{"ok": true, "id": YtDlpPluginID, "enabled": enabled})
			} else {
				fmt.Printf("%s enabled=%v\n", YtDlpPluginID, enabled)
			}
			return 0
		}
		return toggleChannelCLI(targetID, enabled, asJSON)
	}
	printCLIError(fmt.Sprintf("usage: %s plugin list|enable <id>|disable <id> [--json]", cliBinaryName()), asJSON)
	return 2
}

func runChannelCLI(args []string, asJSON bool) int {
	return runChannelCLIWithLib(args, "", asJSON)
}

func runChannelCLIWithLib(args []string, libPath string, asJSON bool) int {
	if len(args) == 0 || args[0] == "list" {
		cfgDir, dataDir := state.XDGDirs()
		prefs := state.NewPreferencesStore(cfgDir, dataDir)
		k, err := coreabi.Open(libPath, `{"platform":"linux"}`)
		if err != nil {
			printCLIError("Rust core unavailable: "+err.Error(), asJSON)
			return 1
		}
		defer k.Close()
		cat := state.LoadChannelCatalog(k, "")
		cs := state.NewChannelsStateStore(k, cfgDir, prefs, cat.AllIDs())
		cat.SyncCustomChannels(cs.Snapshot().CustomChannels)
		rows := make([]map[string]any, 0, len(cat.Channels))
		for _, ch := range cat.OrderedChannels(cs.Snapshot().ChannelOrder) {
			rows = append(rows, map[string]any{
				"id":       ch.PluginID(),
				"slug":     ch.Slug,
				"name":     ch.Name(),
				"section":  ch.Section,
				"enabled":  cs.IsChannelEnabled(ch.PluginID()),
				"secret":   cs.IsChannelSecret(ch.PluginID()),
				"pinned":   cs.IsChannelPinned(ch.PluginID()),
				"isCustom": ch.IsCustom,
			})
		}
		if asJSON {
			printJSON(map[string]any{"masterEnabled": cs.MasterEnabled(), "channels": rows})
		} else {
			fmt.Printf("masterEnabled=%v (%d channels)\n", cs.MasterEnabled(), len(rows))
			for _, r := range rows {
				fmt.Printf("%-38s %-18s enabled=%v pinned=%v\n", r["id"], r["name"], r["enabled"], r["pinned"])
			}
		}
		return 0
	}
	switch args[0] {
	case "enable":
		if len(args) < 2 {
			printCLIError("missing channel id", asJSON)
			return 2
		}
		return toggleChannelCLI(args[1], true, asJSON)
	case "disable":
		if len(args) < 2 {
			printCLIError("missing channel id", asJSON)
			return 2
		}
		return toggleChannelCLI(args[1], false, asJSON)
	case "import":
		if len(args) < 2 {
			printCLIError("missing json file path", asJSON)
			return 2
		}
		return importChannelCLI(args[1], asJSON)
	case "remove":
		if len(args) < 2 {
			printCLIError("missing channel id", asJSON)
			return 2
		}
		return removeChannelCLI(args[1], asJSON)
	default:
		printCLIError(fmt.Sprintf("usage: %s channel list|enable|disable|import|remove [--json]", cliBinaryName()), asJSON)
		return 2
	}
}

func toggleChannelCLI(id string, enabled, asJSON bool) int {
	cfgDir, dataDir := state.XDGDirs()
	prefs := state.NewPreferencesStore(cfgDir, dataDir)
	k, err := coreabi.Open("", `{"platform":"linux"}`)
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	defer k.Close()
	cat := state.LoadChannelCatalog(k, "")
	cs := state.NewChannelsStateStore(k, cfgDir, prefs, cat.AllIDs())
	if err := cs.SetChannelEnabled(id, enabled); err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	_ = prefs.SetChannelEnabled(id, enabled)
	if asJSON {
		printJSON(map[string]any{"ok": true, "id": id, "enabled": enabled})
	} else {
		fmt.Printf("%s enabled=%v\n", id, enabled)
	}
	return 0
}

func importChannelCLI(path string, asJSON bool) int {
	raw, err := os.ReadFile(path)
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	var desc coreabi.WebChannelDescriptor
	if err := json.Unmarshal(raw, &desc); err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	cfgDir, dataDir := state.XDGDirs()
	prefs := state.NewPreferencesStore(cfgDir, dataDir)
	k, err := coreabi.Open("", `{"platform":"linux"}`)
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	defer k.Close()
	cat := state.LoadChannelCatalog(k, "")
	cs := state.NewChannelsStateStore(k, cfgDir, prefs, cat.AllIDs())
	validated, err := cs.AddCustomChannel(desc, cat.AllIDs(), nil, nil)
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	if asJSON {
		printJSON(map[string]any{"ok": true, "channel": validated})
	} else {
		fmt.Printf("Imported %s (%s)\n", validated.Name, validated.ID)
	}
	return 0
}

func removeChannelCLI(id string, asJSON bool) int {
	cfgDir, dataDir := state.XDGDirs()
	prefs := state.NewPreferencesStore(cfgDir, dataDir)
	k, err := coreabi.Open("", `{"platform":"linux"}`)
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	defer k.Close()
	cat := state.LoadChannelCatalog(k, "")
	cs := state.NewChannelsStateStore(k, cfgDir, prefs, cat.AllIDs())
	if err := cs.RemoveCustomChannel(strings.TrimSpace(id)); err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	if asJSON {
		printJSON(map[string]any{"ok": true, "removed": id})
	} else {
		fmt.Printf("Removed %s\n", id)
	}
	return 0
}

func runDiagnosticsCLI(args []string, asJSON bool) int {
	if len(args) == 0 || args[0] != "export" {
		printCLIError(fmt.Sprintf("usage: %s diagnostics export [--output <path>] [--json]", cliBinaryName()), asJSON)
		return 2
	}
	outPath := ""
	for i := 1; i < len(args); i++ {
		if (args[i] == "--output" || args[i] == "-o") && i+1 < len(args) {
			outPath = strings.TrimSpace(args[i+1])
			i++
		}
	}
	bundle, err := ExportDiagnosticsBundle(outPath)
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	if asJSON || outPath == "" {
		printJSON(bundle)
	} else {
		fmt.Printf("Exported diagnostics bundle -> %s\n", outPath)
	}
	return 0
}

func runRatingsCLI(args []string, asJSON bool) int {
	if len(args) < 1 || strings.TrimSpace(args[0]) == "" {
		printCLIError(fmt.Sprintf("usage: %s --ratings <title> [--json]", cliBinaryName()), asJSON)
		return 2
	}
	return runRatingsCLIWithOpts(strings.TrimSpace(strings.Join(args, " ")), "movie", nil, "", asJSON)
}

func runRatingsCLIWithOpts(title, mediaType string, year *int, knownIMDb string, asJSON bool) int {
	title = strings.TrimSpace(title)
	if title == "" {
		printCLIError(fmt.Sprintf("usage: %s --ratings <title> [--json]", cliBinaryName()), asJSON)
		return 2
	}
	if mediaType != "tv" {
		mediaType = "movie"
	}
	cfgDir, dataDir := state.XDGDirs()
	prefs := state.NewPreferencesStore(cfgDir, dataDir)
	k, _ := coreabi.Open("", `{"platform":"linux"}`)
	var cacheHandle string
	if k != nil {
		defer k.Close()
		cacheDB := filepath.Join(dataDir, "ratings-cache.sqlite")
		if h, err := state.OpenRatingsCacheWithBackup(k, cacheDB); err == nil && h != "" {
			cacheHandle = h
			defer func() { _ = k.CloseRatingsCache(cacheHandle) }()
		}
	}
	svc := state.NewRatingsService(k, prefs, cacheHandle)
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	imdbHits, tmdbHits, _ := svc.SearchMatchCandidates(ctx, title, "")
	if knownIMDb == "" && len(imdbHits) > 0 {
		knownIMDb = imdbHits[0].IMDbID
	}
	res := svc.LookupTitle(ctx, title, "", mediaType, year, knownIMDb, "", nil, nil, nil)
	if asJSON {
		printJSON(map[string]any{
			"ok":          true,
			"result":      res,
			"suggestions": append(imdbHits, tmdbHits...),
		})
	} else {
		score := "n/a"
		if res.IMDbScore != nil {
			score = fmt.Sprintf("%.1f", *res.IMDbScore)
		}
		fmt.Printf("%s | IMDb: %s (%s) | Douban: %s\n", res.Title, res.IMDbID, score, res.DoubanSearchURL)
	}
	return 0
}

func runRefreshIMDbCLI(force, asJSON bool) int {
	cfgDir, dataDir := state.XDGDirs()
	prefs := state.NewPreferencesStore(cfgDir, dataDir)
	snap := prefs.Snapshot()
	if !force && !state.ShouldWeeklyRefreshIMDb(true, snap.IMDbLastSyncUnix, time.Now()) {
		if asJSON {
			printJSON(map[string]any{"ok": true, "skipped": true, "reason": "dataset is fresh", "dbPath": snap.ImdbDatabasePath})
		} else {
			fmt.Println("IMDb dataset is already up to date (use --force to refresh).")
		}
		return 0
	}
	k, err := coreabi.Open("", `{"platform":"linux"}`)
	if err != nil {
		printCLIError("Rust core unavailable: "+err.Error(), asJSON)
		return 1
	}
	defer k.Close()
	svc := state.NewRatingsService(k, prefs, "")
	ctx, cancel := context.WithTimeout(context.Background(), 120*time.Second)
	defer cancel()
	rows, err := svc.DownloadAndImportIMDb(ctx, snap.ImdbDatabasePath, state.IMDbDatasetURL)
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	if asJSON {
		printJSON(map[string]any{"ok": true, "rows": rows, "dbPath": snap.ImdbDatabasePath})
	} else {
		fmt.Printf("Imported %d IMDb ratings into %s\n", rows, snap.ImdbDatabasePath)
	}
	return 0
}

func runLibraryScanCLI(args []string, asJSON bool) int {
	if len(args) < 1 || strings.TrimSpace(args[0]) == "" {
		printCLIError(fmt.Sprintf("usage: %s --library-scan <dir> [--json]", cliBinaryName()), asJSON)
		return 2
	}
	dir := strings.TrimSpace(args[0])
	st, err := os.Stat(dir)
	if err != nil || !st.IsDir() {
		printCLIError("directory not found or not a directory: "+dir, asJSON)
		return 1
	}
	cfgDir, dataDir := state.XDGDirs()
	prefs := state.NewPreferencesStore(cfgDir, dataDir)
	k, _ := coreabi.Open("", `{"platform":"linux"}`)
	if k != nil {
		defer k.Close()
	}
	items := state.ScanLibraryFolders(k, []string{dir}, nil, prefs.Snapshot().ImdbDatabasePath)
	if asJSON {
		printJSON(map[string]any{"ok": true, "dir": dir, "count": len(items), "items": items})
	} else {
		fmt.Printf("Scanned %s: %d item(s)\n", dir, len(items))
		for _, it := range items {
			fmt.Printf("  [%s] %s (%s)\n", it.Kind, it.Title, it.Path)
		}
	}
	return 0
}

func runPodcastsListCLI(asJSON bool) int {
	cfgDir, dataDir := state.XDGDirs()
	prefs := state.NewPreferencesStore(cfgDir, dataDir)
	store := state.NewPodcastStore(nil, prefs.PodcastsPath())
	shows := store.Shows()
	rows := make([]map[string]any, 0, len(shows))
	for _, sh := range shows {
		rows = append(rows, map[string]any{
			"id":           sh.ID,
			"title":        sh.Title,
			"author":       sh.Author,
			"feedURL":      sh.FeedURL,
			"episodeCount": len(sh.Episodes),
		})
	}
	if asJSON {
		printJSON(map[string]any{"ok": true, "count": len(rows), "shows": rows})
	} else {
		fmt.Printf("%d subscribed podcast(s)\n", len(rows))
		for _, r := range rows {
			fmt.Printf("  %-24s %-32s %v ep(s)\n", r["title"], r["feedURL"], r["episodeCount"])
		}
	}
	return 0
}

func runSubscribePodcastCLI(args []string, asJSON bool) int {
	if len(args) < 1 || strings.TrimSpace(args[0]) == "" {
		printCLIError(fmt.Sprintf("usage: %s --subscribe-podcast <https-url> [--json]", cliBinaryName()), asJSON)
		return 2
	}
	k, err := coreabi.Open("", `{"platform":"linux"}`)
	if err != nil {
		printCLIError("Rust core unavailable: "+err.Error(), asJSON)
		return 1
	}
	defer k.Close()
	cfgDir, dataDir := state.XDGDirs()
	prefs := state.NewPreferencesStore(cfgDir, dataDir)
	store := state.NewPodcastStore(k, prefs.PodcastsPath())
	show, err := store.FetchAndSubscribeHTTPS(args[0])
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	if asJSON {
		printJSON(map[string]any{"ok": true, "show": show})
	} else {
		fmt.Printf("Subscribed to %s (%d episode(s))\n", show.Title, len(show.Episodes))
	}
	return 0
}

func runImportOPMLCLI(args []string, asJSON bool) int {
	if len(args) < 1 || strings.TrimSpace(args[0]) == "" {
		printCLIError(fmt.Sprintf("usage: %s --import-opml <path> [--json]", cliBinaryName()), asJSON)
		return 2
	}
	raw, err := os.ReadFile(args[0])
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	k, err := coreabi.Open("", `{"platform":"linux"}`)
	if err != nil {
		printCLIError("Rust core unavailable: "+err.Error(), asJSON)
		return 1
	}
	defer k.Close()
	cfgDir, dataDir := state.XDGDirs()
	prefs := state.NewPreferencesStore(cfgDir, dataDir)
	store := state.NewPodcastStore(k, prefs.PodcastsPath())
	subs, added, err := store.ImportOPMLBytes(raw)
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	if asJSON {
		printJSON(map[string]any{"ok": true, "total": len(subs), "added": added})
	} else {
		fmt.Printf("Imported OPML: %d total, %d added\n", len(subs), added)
	}
	return 0
}

func runImportPluginCLI(args []string, asJSON bool) int {
	if len(args) < 1 || strings.TrimSpace(args[0]) == "" {
		printCLIError(fmt.Sprintf("usage: %s --import-plugin <dir|plugin.json> [--json]", cliBinaryName()), asJSON)
		return 2
	}
	cfgDir, dataDir := state.XDGDirs()
	k, _ := coreabi.Open("", `{"platform":"linux"}`)
	if k != nil {
		defer k.Close()
	}
	mgr := extplugin.NewManager(k, cfgDir, dataDir)
	desc, err := mgr.Import(args[0])
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	if asJSON {
		printJSON(map[string]any{"ok": true, "plugin": desc})
	} else {
		fmt.Printf("Imported plugin %s (%s)\n", desc.Name, desc.ID)
	}
	return 0
}

func runRemovePluginCLI(args []string, asJSON bool) int {
	if len(args) < 1 || strings.TrimSpace(args[0]) == "" {
		printCLIError(fmt.Sprintf("usage: %s --remove-plugin <id> [--json]", cliBinaryName()), asJSON)
		return 2
	}
	cfgDir, dataDir := state.XDGDirs()
	k, _ := coreabi.Open("", `{"platform":"linux"}`)
	if k != nil {
		defer k.Close()
	}
	mgr := extplugin.NewManager(k, cfgDir, dataDir)
	if err := mgr.Remove(args[0]); err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	if asJSON {
		printJSON(map[string]any{"ok": true, "removed": args[0]})
	} else {
		fmt.Printf("Removed plugin %s\n", args[0])
	}
	return 0
}

func runAudioDevicesCLI(asJSON bool) int {
	devs, err := mpv.ProbeAudioDevices()
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	if asJSON {
		printJSON(map[string]any{"ok": true, "devices": devs})
	} else {
		for _, d := range devs {
			fmt.Printf("%-32s %s\n", d.Name, d.Description)
		}
	}
	return 0
}

func runWallFeedsCLI(asJSON bool) int {
	cfgDir, dataDir := state.XDGDirs()
	prefs := state.NewPreferencesStore(cfgDir, dataDir)
	k, _ := coreabi.Open("", `{"platform":"linux"}`)
	if k != nil {
		defer k.Close()
	}
	store := state.NewWallFeedConfigStore(prefs.WallFeedsPath())
	favs := state.NewWallFavoritesStore(prefs.WallFavoritesPath())
	outDir := state.DefaultWallFeedsDir(dataDir)
	var results []state.FeedRunResult
	for _, f := range store.Feeds() {
		if !f.Enabled {
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
		res := state.RunWallFeedDownload(ctx, k, store, favs, f, outDir)
		cancel()
		results = append(results, res)
	}
	if asJSON {
		printJSON(map[string]any{"ok": true, "outputDir": outDir, "results": results})
	} else {
		fmt.Printf("Ran %d Wall feed(s) -> %s\n", len(results), outDir)
	}
	return 0
}

func runAddChannelCLI(args []string, asJSON bool) int {
	if len(args) < 2 || strings.TrimSpace(args[0]) == "" || strings.TrimSpace(args[1]) == "" {
		printCLIError(fmt.Sprintf("usage: %s --add-channel <name> <url> [--json]", cliBinaryName()), asJSON)
		return 2
	}
	k, err := coreabi.Open("", `{"platform":"linux"}`)
	if err != nil {
		printCLIError("Rust core unavailable: "+err.Error(), asJSON)
		return 1
	}
	defer k.Close()
	return runAddChannelCLIWithOpts(k, args[0], args[1], "", "", nil, nil, nil, asJSON)
}

func runAddChannelCLIWithOpts(k *coreabi.Kernel, rawName, rawURL, icon, _ string, extraHosts, authHosts, historyPatterns []string, asJSON bool) int {
	name := strings.TrimSpace(rawName)
	cleanURL := strings.TrimSpace(rawURL)
	parsed, err := url.Parse(cleanURL)
	if err != nil || !strings.EqualFold(parsed.Scheme, "https") || parsed.Hostname() == "" {
		printCLIError("channel URL must be a valid https:// URL", asJSON)
		return 1
	}
	host := strings.ToLower(parsed.Hostname())
	slug := strings.Trim(reChannelSlugChars.ReplaceAllString(strings.ToLower(name), "-"), "-")
	if slug == "" {
		slug = strings.Trim(reChannelSlugChars.ReplaceAllString(host, "-"), "-")
	}
	if slug == "" {
		slug = "custom"
	}
	pluginID := "com.scenaplayer.custom." + slug
	hosts := []string{host}
	for _, h := range extraHosts {
		if h != "" && !strings.EqualFold(h, host) {
			hosts = append(hosts, strings.ToLower(h))
		}
	}
	cfgDir, dataDir := state.XDGDirs()
	prefs := state.NewPreferencesStore(cfgDir, dataDir)
	cat := state.LoadChannelCatalog(k, "")
	cs := state.NewChannelsStateStore(k, cfgDir, prefs, cat.AllIDs())
	desc := coreabi.WebChannelDescriptor{
		ID:              pluginID,
		Name:            name,
		SystemImage:     icon,
		HomeURL:         parsed.String(),
		AllowedHosts:    hosts,
		AuthHosts:       authHosts,
		HistoryPatterns: historyPatterns,
		Category:        "custom",
	}
	validated, err := cs.AddCustomChannel(desc, cat.AllIDs(), nil, nil)
	if err != nil {
		printCLIError(err.Error(), asJSON)
		return 1
	}
	if asJSON {
		printJSON(map[string]any{"ok": true, "channel": validated})
	} else {
		fmt.Printf("Added %s (%s) -> %s\n", validated.Name, validated.ID, validated.HomeURL)
	}
	return 0
}
