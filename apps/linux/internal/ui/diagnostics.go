package ui

import (
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/cefclient"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/extplugin"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

const (
	maxLogFileBytes      = 5 * 1024 * 1024
	maxDiagnosticsTail   = 128 * 1024
	diagnosticsLogSubdir = "logs"
	mainLogFileName      = "scena.log"
)

// rollingLogWriter writes structured slog output to a size-bounded file with one backup (.1).
type rollingLogWriter struct {
	mu       sync.Mutex
	path     string
	maxBytes int64
	file     *os.File
	size     int64
}

func newRollingLogWriter(path string, maxBytes int64) (*rollingLogWriter, error) {
	if maxBytes <= 0 {
		maxBytes = maxLogFileBytes
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return nil, err
	}
	var sz int64
	if st, sErr := f.Stat(); sErr == nil {
		sz = st.Size()
	}
	return &rollingLogWriter{path: path, maxBytes: maxBytes, file: f, size: sz}, nil
}

func (w *rollingLogWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.file == nil {
		return 0, os.ErrClosed
	}
	if w.size+int64(len(p)) > w.maxBytes && w.size > 0 {
		_ = w.file.Close()
		w.file = nil
		_ = os.Rename(w.path, w.path+".1")
		f, err := os.OpenFile(w.path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
		if err != nil {
			return 0, err
		}
		w.file = f
		w.size = 0
	}
	n, err := w.file.Write(p)
	w.size += int64(n)
	return n, err
}

func (w *rollingLogWriter) Close() error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.file == nil {
		return nil
	}
	err := w.file.Close()
	w.file = nil
	return err
}

// LogsDir returns the XDG logs directory for Scena.
func LogsDir() string {
	_, dataDir := state.XDGDirs()
	return filepath.Join(dataDir, diagnosticsLogSubdir)
}

// InstallLogger installs a default structured JSON slog logger writing to <dataDir>/logs/scena.log.
func InstallLogger() io.Closer {
	logPath := filepath.Join(LogsDir(), mainLogFileName)
	w, err := newRollingLogWriter(logPath, maxLogFileBytes)
	if err != nil {
		return io.NopCloser(nil)
	}
	handler := slog.NewJSONHandler(w, &slog.HandlerOptions{Level: slog.LevelInfo})
	slog.SetDefault(slog.New(handler))
	slog.Info("scena-gtk logger initialized", "version", AppVersion, "go", runtime.Version())
	return w
}

// WritePanicCrashReport writes a timestamped panic stack dump under <dataDir>/logs/ and logs it.
func WritePanicCrashReport(recovered any, stack []byte) string {
	return writePanicCrashReportInDir(LogsDir(), recovered, stack)
}

func writePanicCrashReportInDir(dir string, recovered any, stack []byte) string {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return ""
	}
	name := fmt.Sprintf("crash-%s.log", time.Now().UTC().Format("20060102T150405.000Z"))
	path := filepath.Join(dir, name)
	body := fmt.Sprintf("app: scena-gtk\nversion: %s\ntime: %s\npanic: %v\n\n%s\n",
		AppVersion, time.Now().UTC().Format(time.RFC3339), recovered, string(stack))
	if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
		return ""
	}
	slog.Error("scena-gtk panic recovered", "panic", fmt.Sprint(recovered), "crashReport", path)
	return path
}

// DiagnosticsExportResult summarizes an exported diagnostics JSON bundle (zero secrets or .env values).
type DiagnosticsExportResult struct {
	SchemaVersion int            `json:"schemaVersion"`
	GeneratedAt   string         `json:"generatedAt"`
	OutputPath    string         `json:"outputPath,omitempty"`
	App           string         `json:"app"`
	Version       string         `json:"version"`
	Platform      string         `json:"platform"`
	Architecture  string         `json:"architecture"`
	GoVersion     string         `json:"goVersion"`
	Core          map[string]any `json:"core"`
	Plugins       map[string]any `json:"plugins"`
	Widevine      map[string]any `json:"widevine"`
	CEFHelper     string         `json:"cefHelper"`
	YtDlpPlugin   string         `json:"ytDlpPlugin"`
	LogsDir       string         `json:"logsDir"`
	CrashReports  []string       `json:"crashReports"`
	RecentLogTail string         `json:"recentLogTail"`
}

// ExportDiagnosticsBundle collects safe runtime status, crash report filenames, and a bounded
// log tail (no secrets or .env values). When outPath is non-empty, writes the JSON bundle atomically.
func ExportDiagnosticsBundle(outPath string) (DiagnosticsExportResult, error) {
	cfgDir, dataDir := state.XDGDirs()
	logsDir := filepath.Join(dataDir, diagnosticsLogSubdir)

	coreInfo := map[string]any{"ok": false}
	var k *coreabi.Kernel
	if opened, err := coreabi.Open("", `{"platform":"linux"}`); err == nil {
		k = opened
		defer k.Close()
		coreInfo = map[string]any{
			"ok":           true,
			"abiVersion":   k.ABIVersion(),
			"resolvedPath": k.ResolvedPath(),
			"bufFreeParts": k.HasBufFreeParts(),
		}
	} else {
		coreInfo["error"] = err.Error()
	}

	mgr := extplugin.NewManager(k, cfgDir, dataDir)
	plugins, discErrs := mgr.Discover()
	enabled := 0
	for _, p := range plugins {
		if p.Enabled {
			enabled++
		}
	}
	wv := cefclient.DiscoverWidevineCDM("", dataDir)

	var crashes []string
	if entries, err := os.ReadDir(logsDir); err == nil {
		for _, e := range entries {
			if !e.IsDir() && strings.HasPrefix(e.Name(), "crash-") && strings.HasSuffix(e.Name(), ".log") {
				crashes = append(crashes, e.Name())
			}
		}
		sort.Strings(crashes)
	}

	logTail := readBoundedTail(filepath.Join(logsDir, mainLogFileName), maxDiagnosticsTail)
	bundle := DiagnosticsExportResult{
		SchemaVersion: 1,
		GeneratedAt:   time.Now().UTC().Format(time.RFC3339),
		OutputPath:    outPath,
		App:           "Scena",
		Version:       AppVersion,
		Platform:      "linux",
		Architecture:  runtime.GOARCH,
		GoVersion:     runtime.Version(),
		Core:          coreInfo,
		Plugins: map[string]any{
			"registered": len(plugins),
			"enabled":    enabled,
			"errors":     len(discErrs),
		},
		Widevine: map[string]any{
			"found":    wv.Found,
			"source":   wv.Source,
			"version":  wv.Version,
			"security": wv.Security,
		},
		CEFHelper:     cefclient.ResolveHelperBinary(),
		YtDlpPlugin:   extplugin.LocateYtDlpExecutable(),
		LogsDir:       logsDir,
		CrashReports:  crashes,
		RecentLogTail: logTail,
	}
	if strings.TrimSpace(outPath) != "" {
		raw, err := json.MarshalIndent(bundle, "", "  ")
		if err != nil {
			return DiagnosticsExportResult{}, err
		}
		if err := os.MkdirAll(filepath.Dir(outPath), 0o700); err != nil {
			return DiagnosticsExportResult{}, err
		}
		if err := os.WriteFile(outPath, raw, 0o600); err != nil {
			return DiagnosticsExportResult{}, err
		}
	}
	return bundle, nil
}

func readBoundedTail(path string, maxBytes int64) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || st.Size() == 0 {
		return ""
	}
	start := st.Size() - maxBytes
	if start < 0 {
		start = 0
	}
	if _, err := f.Seek(start, io.SeekStart); err != nil {
		return ""
	}
	raw, err := io.ReadAll(io.LimitReader(f, maxBytes))
	if err != nil {
		return ""
	}
	return string(raw)
}
