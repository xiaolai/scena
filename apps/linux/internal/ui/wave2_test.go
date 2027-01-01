package ui

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func TestRefreshLanguageLocalMediaTitle(t *testing.T) {
	t.Cleanup(state.ResetI18nCache)
	state.SetLanguageOverride("en")
	if got := contentTitleForRoute("local-media"); got != "Local Media" {
		t.Fatalf("en local-media title = %q, want %q", got, "Local Media")
	}
	if got := contentTitleForRoute("library"); got != "" {
		t.Fatalf("obsolete route kind 'library' should not match, got %q", got)
	}
	state.SetLanguageOverride("zh-Hans")
	if got := contentTitleForRoute("local-media"); got == "" || got == "Local Media" {
		t.Fatalf("expected localized zh-Hans local-media title, got %q", got)
	}
}

func TestLoadChannelUserAssetsRequiresExplicitDeclaration(t *testing.T) {
	dir := t.TempDir()
	manifest := filepath.Join(dir, "plugin.json")
	if err := os.WriteFile(manifest, []byte(`{}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "userscript.js"), []byte("alert(1)"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "custom.css"), []byte("body{display:none}"), 0o600); err != nil {
		t.Fatal(err)
	}
	ch := models.ChannelInfo{ManifestPath: manifest}
	if js, css := loadChannelUserAssets(ch); js != "" || css != "" {
		t.Fatalf("undeclared userscript/custom.css must not autoload, got js=%q css=%q", js, css)
	}

	jsRel := "userscript.js"
	cssRel := "custom.css"
	ch.Descriptor = coreabi.WebChannelDescriptor{
		UserScriptPath: &jsRel,
		CustomCSSPath:  &cssRel,
	}
	js, css := loadChannelUserAssets(ch)
	if js != "alert(1)" || css != "body{display:none}" {
		t.Fatalf("declared assets should load, got js=%q css=%q", js, css)
	}
}

func TestScrubFFmpegArgsEnforcesFileProtocolWhitelist(t *testing.T) {
	args := scrubFFmpegArgs("/tmp/movie.mp4", 12.5, "/tmp/out.jpg")
	idx := slices.Index(args, "-protocol_whitelist")
	if idx < 0 || idx+1 >= len(args) || args[idx+1] != "file" {
		t.Fatalf("expected -protocol_whitelist file in ffmpeg args, got %v", args)
	}
	inIdx := slices.Index(args, "-i")
	if inIdx < 0 || idx > inIdx {
		t.Fatalf("expected -protocol_whitelist before -i in ffmpeg args, got %v", args)
	}
}

func TestDiagnosticsBundleAndPanicCrashReport(t *testing.T) {
	tmp := t.TempDir()
	t.Setenv("XDG_CONFIG_HOME", tmp)
	t.Setenv("XDG_DATA_HOME", tmp)

	crashPath := writePanicCrashReportInDir(filepath.Join(tmp, "scena", "logs"), "boom", []byte("goroutine 1 [running]"))
	if crashPath == "" {
		t.Fatal("expected crash report path")
	}
	data, err := os.ReadFile(crashPath)
	if err != nil || !strings.Contains(string(data), "boom") || !strings.Contains(string(data), "goroutine 1") {
		t.Fatalf("unexpected crash report: err=%v body=%q", err, string(data))
	}

	outPath := filepath.Join(tmp, "diag.json")
	var code int
	out := captureStdout(t, func() {
		_, code = HandleHeadlessCLI([]string{"diagnostics", "export", "--output", outPath, "--json"})
	})
	if code != 0 {
		t.Fatalf("diagnostics export failed rc=%d: %s", code, out)
	}
	raw, err := os.ReadFile(outPath)
	if err != nil {
		t.Fatalf("expected diagnostics file written: %v", err)
	}
	var bundle DiagnosticsExportResult
	if err := json.Unmarshal(raw, &bundle); err != nil {
		t.Fatalf("invalid diagnostics JSON: %v", err)
	}
	if bundle.SchemaVersion != 1 || bundle.Platform != "linux" || len(bundle.CrashReports) == 0 {
		t.Fatalf("unexpected diagnostics bundle: %+v", bundle)
	}
}

func TestParseLaunchOptionsExtendedParityFlags(t *testing.T) {
	opts, pos := ParseLaunchOptions([]string{
		"--appearance", "dark",
		"--language", "zh-Hans",
		"--open-settings", "plugins",
		"/tmp/sample.mp4",
	})
	if opts.Theme != "dark" || opts.Language != "zh-Hans" || !opts.OpenPrefs || opts.PrefsPage != "plugins" {
		t.Fatalf("unexpected parsed options: %+v", opts)
	}
	if len(pos) != 1 || pos[0] != "/tmp/sample.mp4" {
		t.Fatalf("unexpected positional args: %v", pos)
	}

	opts2, _ := ParseLaunchOptions([]string{"--settings-tab", "playback"})
	if !opts2.OpenPrefs || opts2.PrefsPage != "playback" {
		t.Fatalf("expected --settings-tab to set OpenPrefs+PrefsPage, got %+v", opts2)
	}
}

func TestAppCSSHasZeroRawFontSizes(t *testing.T) {
	resolved := resolveAppCSS()
	if strings.Contains(resolved, "{{") || strings.Contains(resolved, "}}") {
		t.Fatal("unresolved Spina token placeholder in resolved app.css")
	}
	for _, line := range strings.Split(appCSS, "\n") {
		if strings.Contains(line, "font-size:") && !strings.Contains(line, "{{spina:fontSize.") {
			t.Fatalf("raw font-size found in app.css: %s", strings.TrimSpace(line))
		}
	}
}
