package ui

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"

	"github.com/xiaolai/scena/apps/linux/internal/cefclient"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/dbus"
	"github.com/xiaolai/scena/apps/linux/internal/extplugin"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

const (
	AppVersion    = "0.3.1-linux"
	YtDlpPluginID = "com.scenaplayer.plugin.ytdlp"
)

func cliBinaryName() string {
	if len(os.Args) > 0 && strings.TrimSpace(os.Args[0]) != "" {
		return filepath.Base(os.Args[0])
	}
	return "scena-linux"
}

// HandleHeadlessCLI delegates flag parsing to Rust cli.parse_args (with pure-Go fallback when
// libscena_core.so is absent) and runs headless commands without opening a GTK window or display.
func HandleHeadlessCLI(args []string) (bool, int) {
	if len(args) == 0 {
		return false, 0
	}
	asJSON := slices.Contains(args, "--json")
	filtered := make([]string, 0, len(args))
	for _, a := range args {
		if a != "--json" {
			filtered = append(filtered, a)
		}
	}
	if len(filtered) == 0 {
		return false, 0
	}

	// Extract optional --support-dir override before dispatching any headless subcommand.
	cleaned := make([]string, 0, len(filtered))
	supportDirOverride := ""
	for i := 0; i < len(filtered); i++ {
		if filtered[i] == "--support-dir" && i+1 < len(filtered) {
			supportDirOverride = strings.TrimSpace(filtered[i+1])
			i++
			continue
		}
		cleaned = append(cleaned, filtered[i])
	}
	if supportDirOverride != "" {
		_ = os.Setenv("XDG_DATA_HOME", supportDirOverride)
		_ = os.Setenv("XDG_CONFIG_HOME", supportDirOverride)
	}
	filtered = cleaned
	if len(filtered) == 0 {
		return false, 0
	}

	// Handle non-flag subcommands directly.
	switch filtered[0] {
	case "version":
		return true, runVersionCLI(asJSON)
	case "doctor":
		return true, runDoctor(asJSON)
	case "diagnostics":
		return true, runDiagnosticsCLI(filtered[1:], asJSON)
	case "plugin", "plugins":
		return true, runPluginCLI(filtered[1:], asJSON)
	case "channel", "channels":
		return true, runChannelCLI(filtered[1:], asJSON)
	case "--run-wall-feeds":
		return true, runWallFeedsCLI(asJSON)
	case "--enable-plugin":
		if len(filtered) < 2 {
			printCLIError("--enable-plugin requires a plugin id", asJSON)
			return true, 2
		}
		return true, runPluginCLI([]string{"enable", filtered[1]}, asJSON)
	case "--disable-plugin":
		if len(filtered) < 2 {
			printCLIError("--disable-plugin requires a plugin id", asJSON)
			return true, 2
		}
		return true, runPluginCLI([]string{"disable", filtered[1]}, asJSON)
	}

	// Delegate flag parsing to Rust cli.parse_args whenever kernel is available.
	if k, err := coreabi.Open("", `{"platform":"linux"}`); err == nil {
		defer k.Close()
		parseArgs := make([]string, 0, len(filtered)+1)
		parseArgs = append(parseArgs, filtered...)
		if asJSON {
			parseArgs = append(parseArgs, "--json")
		}
		if parsed, pErr := k.ParseCLIArgs(parseArgs, false); pErr == nil {
			if parsed.Mode != "headless" {
				return false, 0
			}
			if len(parsed.Errors) > 0 {
				printCLIError(strings.Join(parsed.Errors, "; "), parsed.WantsJSON)
				code := 2
				if parsed.ExitCode != nil {
					code = *parsed.ExitCode
				}
				return true, code
			}
			if parsed.Action == nil {
				return false, 0
			}
			return true, dispatchParsedCLIAction(k, *parsed.Action, parsed.Options, parsed.WantsJSON)
		}
	}

	// Pure-Go fallback when libscena_core.so is unavailable on the host.
	switch filtered[0] {
	case "--version", "-v":
		return true, runVersionCLI(asJSON)
	case "--help", "-h":
		return true, runHelpCLI(asJSON)
	case "--doctor":
		return true, runDoctor(asJSON)
	case "--ratings":
		return true, runRatingsCLI(filtered[1:], asJSON)
	case "--refresh-imdb-ratings":
		return true, runRefreshIMDbCLI(slices.Contains(filtered[1:], "--force"), asJSON)
	case "--library-scan":
		return true, runLibraryScanCLI(filtered[1:], asJSON)
	case "--podcasts-list":
		return true, runPodcastsListCLI(asJSON)
	case "--subscribe-podcast":
		return true, runSubscribePodcastCLI(filtered[1:], asJSON)
	case "--import-opml":
		return true, runImportOPMLCLI(filtered[1:], asJSON)
	case "--import-plugin":
		return true, runImportPluginCLI(filtered[1:], asJSON)
	case "--remove-plugin":
		return true, runRemovePluginCLI(filtered[1:], asJSON)
	case "--audio-devices":
		return true, runAudioDevicesCLI(asJSON)
	case "--add-channel":
		return true, runAddChannelCLI(filtered[1:], asJSON)
	default:
		return false, 0
	}
}

func dispatchParsedCLIAction(k *coreabi.Kernel, action string, opts map[string]any, asJSON bool) int {
	strOpt := func(key string) string {
		if v, ok := opts[key].(string); ok {
			return v
		}
		return ""
	}
	boolOpt := func(key string) bool {
		if v, ok := opts[key].(bool); ok {
			return v
		}
		return false
	}
	strSliceOpt := func(key string) []string {
		raw, ok := opts[key].([]any)
		if !ok {
			return nil
		}
		out := make([]string, 0, len(raw))
		for _, item := range raw {
			if s, ok := item.(string); ok && strings.TrimSpace(s) != "" {
				out = append(out, strings.TrimSpace(s))
			}
		}
		return out
	}

	switch action {
	case "version":
		return runVersionCLI(asJSON)
	case "help":
		return runHelpCLI(asJSON)
	case "doctor":
		return runDoctor(asJSON)
	case "ratings":
		q := strOpt("query")
		if q == "" {
			printCLIError(fmt.Sprintf("usage: %s --ratings <title> [--year YYYY] [--type movie|tv] [--imdb-id tt...] [--json]", cliBinaryName()), asJSON)
			return 2
		}
		var yearPtr *int
		if yf, ok := opts["year"].(float64); ok && yf > 0 {
			y := int(yf)
			yearPtr = &y
		}
		mediaType := strOpt("type")
		if mediaType == "" {
			mediaType = "movie"
		}
		return runRatingsCLIWithOpts(q, mediaType, yearPtr, strOpt("imdbId"), asJSON)
	case "refresh_imdb_ratings":
		return runRefreshIMDbCLI(boolOpt("force"), asJSON)
	case "library_scan":
		return runLibraryScanCLI([]string{strOpt("dir")}, asJSON)
	case "podcasts_list":
		return runPodcastsListCLI(asJSON)
	case "subscribe_podcast":
		return runSubscribePodcastCLI([]string{strOpt("url")}, asJSON)
	case "import_opml":
		return runImportOPMLCLI([]string{strOpt("path")}, asJSON)
	case "import_plugin":
		return runImportPluginCLI([]string{strOpt("path")}, asJSON)
	case "remove_plugin":
		return runRemovePluginCLI([]string{strOpt("id")}, asJSON)
	case "audio_devices":
		return runAudioDevicesCLI(asJSON)
	case "add_channel":
		return runAddChannelCLIWithOpts(k, strOpt("name"), strOpt("homeUrl"), strOpt("icon"), strOpt("summary"), strSliceOpt("hosts"), strSliceOpt("authHosts"), strSliceOpt("history"), asJSON)
	default:
		printCLIError("unsupported CLI action: "+action, asJSON)
		return 2
	}
}

func runVersionCLI(asJSON bool) int {
	bin := cliBinaryName()
	if asJSON {
		printJSON(map[string]any{"name": bin, "version": AppVersion, "platform": "linux"})
	} else {
		fmt.Printf("%s %s (linux)\n", bin, AppVersion)
	}
	return 0
}

func runHelpCLI(asJSON bool) int {
	cmds := []string{
		"--version", "--help", "--doctor", "--support-dir <dir>",
		"--ratings <title> [--year YYYY] [--type movie|tv] [--imdb-id tt...]",
		"--refresh-imdb-ratings [--force]", "--library-scan <dir>",
		"--podcasts-list", "--subscribe-podcast <https-url>", "--import-opml <path>",
		"--import-plugin <dir|plugin.json>", "--remove-plugin <id>",
		"--enable-plugin <id>", "--disable-plugin <id>",
		"--audio-devices", "--add-channel <name> <https-url>", "--run-wall-feeds",
		"diagnostics export [--output <path>]",
		"plugin list|enable <id>|disable <id>", "channel list|enable|disable|import|remove",
		"--appearance system|light|dark", "--language en|zh-Hans",
		"--open-settings <tab>", "--settings-tab <tab>",
	}
	if asJSON {
		printJSON(map[string]any{"app": "Scena", "version": AppVersion, "commands": cmds})
		return 0
	}
	fmt.Printf("Scena (%s) CLI commands:\n", AppVersion)
	for _, c := range cmds {
		fmt.Printf("  %s %s [--json]\n", cliBinaryName(), c)
	}
	return 0
}

func runDoctor(asJSON bool) int {
	cfgDir, dataDir := state.XDGDirs()
	k, kErr := coreabi.Open("", `{"platform":"linux"}`)
	coreOK := k != nil
	corePath := ""
	var abiPtr *uint32
	if k != nil {
		corePath = k.ResolvedPath()
		abi := k.ABIVersion()
		abiPtr = &abi
		defer k.Close()
	}

	mgr := extplugin.NewManager(k, cfgDir, dataDir)
	plugins, discErrs := mgr.Discover()
	enabledCount := 0
	for _, p := range plugins {
		if p.Enabled {
			enabledCount++
		}
	}
	pluginErrors := map[string]string{}
	for _, de := range discErrs {
		key := de.Path
		if de.PluginID != nil && *de.PluginID != "" {
			key = *de.PluginID
		}
		pluginErrors[key] = de.Message
	}

	keyringAvailable := false
	keyringUnlocked := false
	keyringDetail := "org.freedesktop.secrets unavailable — using 0600 preferences.json fallback"
	if svc, err := dbus.NewFreeDesktopSecrets(); err == nil {
		keyringAvailable, keyringUnlocked, keyringDetail = svc.Status()
		svc.Close()
	} else if err != nil {
		keyringDetail = err.Error()
	}

	cefPath := cefclient.ResolveHelperBinary()
	ytPath := extplugin.LocateYtDlpExecutable()
	wv := cefclient.DiscoverWidevineCDM("", dataDir)

	extras := map[string]any{
		"keyringAvailable": keyringAvailable,
		"keyringUnlocked":  keyringUnlocked,
		"keyringDetail":    keyringDetail,
		"cefHelper":        cefPath,
		"ytDlpPlugin":      ytPath,
		"widevine":         wv,
		"configDir":        cfgDir,
		"dataDir":          dataDir,
	}

	var report map[string]any
	if k != nil {
		if rep, rErr := k.BuildDoctorReport(coreabi.DoctorReportRequest{
			Platform:          "linux",
			App:               "Scena",
			Version:           AppVersion,
			Architecture:      runtime.GOARCH,
			OSVersion:         runtime.GOOS,
			CoreOK:            coreOK,
			CoreABIVersion:    abiPtr,
			CorePath:          corePath,
			CoreError:         errStr(kErr),
			SupportDirectory:  dataDir,
			PluginsDirectory:  mgr.PluginsDir(),
			RegisteredPlugins: len(plugins),
			EnabledPlugins:    enabledCount,
			PluginErrors:      pluginErrors,
			PlaybackBackend:   map[string]any{"engine": "libmpv"},
			Extras:            extras,
		}); rErr == nil {
			report = rep
		}
	}
	if report == nil {
		report = map[string]any{
			"schemaVersion": 1,
			"healthy":       coreOK && len(pluginErrors) == 0,
			"app":           "Scena",
			"platform":      "linux",
			"version":       AppVersion,
			"architecture":  runtime.GOARCH,
			"core": map[string]any{
				"ok":         coreOK,
				"abiVersion": abiPtr,
				"path":       corePath,
				"error":      errStr(kErr),
			},
			"directories": map[string]any{
				"support": dataDir,
				"plugins": mgr.PluginsDir(),
			},
			"plugins": map[string]any{
				"registered": len(plugins),
				"enabled":    enabledCount,
				"errors":     pluginErrors,
			},
			"extras": extras,
		}
	}
	if asJSON {
		printJSON(report)
	} else {
		fmt.Printf("Scena Doctor (%s)\n  core: %v (%s)\n  keyring: available=%v unlocked=%v (%s)\n  plugins: %d registered (%d enabled)\n  cef-helper: %s\n  yt-dlp plugin: %s\n  widevine: %v (%s)\n",
			AppVersion, coreOK, corePath, keyringAvailable, keyringUnlocked, keyringDetail, len(plugins), enabledCount, cefPath, ytPath, wv.Found, wv.Source)
	}
	if !coreOK {
		return 1
	}
	return 0
}

func printJSON(v any) {
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	_ = enc.Encode(v)
}

func printCLIError(msg string, asJSON bool) {
	if asJSON {
		printJSON(map[string]any{"ok": false, "error": msg})
	} else {
		fmt.Fprintln(os.Stderr, "error:", msg)
	}
}

func errStr(err error) string {
	if err == nil {
		return ""
	}
	return err.Error()
}
