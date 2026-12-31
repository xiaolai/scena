package state

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/extplugin"
)

const (
	SystemdWallFeedServiceName = "scena-wall-feeds.service"
	SystemdWallFeedTimerName   = "scena-wall-feeds.timer"
)

var reHHMM = regexp.MustCompile(`^([01]?\d|2[0-3]):([0-5]\d)$`)

// DefaultWallFeedsDir returns the default offline download directory for scheduled Wall feeds.
func DefaultWallFeedsDir(dataDir string) string {
	return filepath.Join(dataDir, "wall-feeds")
}

// FeedRunResult summarizes a single Wall feed execution.
type FeedRunResult struct {
	FeedID          string `json:"feedId"`
	Name            string `json:"name"`
	Status          string `json:"status"`
	DownloadedCount int64  `json:"downloadedCount"`
	PrunedCount     int    `json:"prunedCount"`
	OutputDir       string `json:"outputDir,omitempty"`
	Error           string `json:"error,omitempty"`
}

// RunWallFeedDownload executes a real yt-dlp fetch/download for feed (never discarding stdout),
// prunes expired files via wall.feed_prune_old, and records status via wall.feed_record_run.
func RunWallFeedDownload(
	ctx context.Context,
	kernel *coreabi.Kernel,
	store *WallFeedConfigStore,
	favorites *WallFavoritesStore,
	feed WallFeedConfig,
	outputDir string,
) FeedRunResult {
	res := FeedRunResult{
		FeedID:    feed.ID,
		Name:      feed.Name,
		Status:    "ok",
		OutputDir: outputDir,
	}
	now := time.Now().UTC().Format(time.RFC3339)
	if outputDir == "" {
		_, dataDir := XDGDirs()
		outputDir = DefaultWallFeedsDir(dataDir)
		res.OutputDir = outputDir
	}
	if err := os.MkdirAll(outputDir, 0o700); err != nil {
		res.Status = "error"
		res.Error = err.Error()
		if store != nil {
			_ = store.RecordRun(feed.ID, "error", 0, now)
		}
		return res
	}
	if ctx == nil {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(context.Background(), 10*time.Minute)
		defer cancel()
	}

	ytBin, _ := exec.LookPath("yt-dlp")
	pluginExe := extplugin.LocateYtDlpExecutable()

	// Stream-live feeds use scena-ytdlp ResolveURL when available, else yt-dlp flat JSON parsed cleanly.
	if feed.Mode != "offlineNightly" {
		if pluginExe != "" {
			if resolved, err := extplugin.ResolveURL(ctx, pluginExe, feed.QueryOrURL, feed.MaxHeight); err == nil && resolved != nil && resolved.StreamURL != "" {
				res.DownloadedCount = 1
				if store != nil {
					_ = store.RecordRun(feed.ID, "ok", 1, now)
				}
				return res
			}
		}
		if ytBin == "" {
			res.Status = "error"
			res.Error = "yt-dlp / scena-ytdlp not installed"
			if store != nil {
				_ = store.RecordRun(feed.ID, "error", 0, now)
			}
			return res
		}
		target := strings.TrimSpace(feed.QueryOrURL)
		if !strings.Contains(target, "://") {
			count := feed.DailyCount
			if count <= 0 {
				count = 9
			}
			target = fmt.Sprintf("ytsearch%d:%s", count, target)
		}
		cmd := exec.CommandContext(ctx, ytBin, "--flat-playlist", "--dump-single-json", "--", target)
		var stdout, stderr bytes.Buffer
		cmd.Stdout = &stdout
		cmd.Stderr = &stderr
		if err := cmd.Run(); err != nil {
			res.Status = "error"
			res.Error = strings.TrimSpace(stderr.String())
			if res.Error == "" {
				res.Error = err.Error()
			}
			if store != nil {
				_ = store.RecordRun(feed.ID, "error", 0, now)
			}
			return res
		}
		res.DownloadedCount = countJSONPlaylistEntries(stdout.Bytes())
		if store != nil {
			_ = store.RecordRun(feed.ID, "ok", res.DownloadedCount, now)
		}
		return res
	}

	// Offline nightly download: build safe args via Rust wall.feed_build_args and run real yt-dlp download.
	if ytBin == "" {
		res.Status = "error"
		res.Error = "yt-dlp is not installed"
		if store != nil {
			_ = store.RecordRun(feed.ID, "error", 0, now)
		}
		return res
	}
	before := snapshotDirFiles(outputDir)
	args, err := buildFeedDownloadArgs(kernel, feed, outputDir)
	if err != nil {
		res.Status = "error"
		res.Error = err.Error()
		if store != nil {
			_ = store.RecordRun(feed.ID, "error", 0, now)
		}
		return res
	}
	cmd := exec.CommandContext(ctx, ytBin, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if runErr := cmd.Run(); runErr != nil {
		res.Status = "error"
		res.Error = strings.TrimSpace(stderr.String())
		if res.Error == "" {
			res.Error = runErr.Error()
		}
		if store != nil {
			_ = store.RecordRun(feed.ID, "error", 0, now)
		}
		return res
	}
	after := snapshotDirFiles(outputDir)
	var downloaded int64
	for name := range after {
		if !before[name] && isWallMediaFilename(name) {
			downloaded++
		}
	}
	res.DownloadedCount = downloaded

	// Prune old offline downloads via Rust wall.feed_prune_old while protecting favorited files.
	keepDays := feed.KeepDays
	if keepDays <= 0 {
		keepDays = 7
	}
	if kernel != nil {
		var protected []string
		if favorites != nil {
			protected = append(protected, favorites.Favorites()...)
			protected = append(protected, favorites.SuperFavorites()...)
		}
		if pruned, pErr := kernel.PruneWallFeedDir(outputDir, keepDays, false, protected); pErr == nil {
			res.PrunedCount = len(pruned.Deleted)
		}
	}
	if store != nil {
		_ = store.RecordRun(feed.ID, "ok", res.DownloadedCount, now)
	}
	return res
}

func buildFeedDownloadArgs(kernel *coreabi.Kernel, feed WallFeedConfig, outputDir string) ([]string, error) {
	maxHeight := feed.MaxHeight
	if maxHeight <= 0 {
		maxHeight = 1080
	}
	dailyCount := feed.DailyCount
	if dailyCount <= 0 {
		dailyCount = 9
	}
	if kernel != nil {
		res, err := kernel.BuildWallFeedArgs(feed.QueryOrURL, outputDir, maxHeight, dailyCount, feed.ID)
		if err != nil {
			return nil, err
		}
		return res.Args, nil
	}
	raw := strings.TrimSpace(feed.QueryOrURL)
	if raw == "" {
		return nil, errors.New("feed query or URL is empty")
	}
	target := raw
	if !strings.Contains(raw, "://") {
		target = fmt.Sprintf("ytsearch%d:%s", dailyCount, raw)
	}
	tpl := filepath.Join(outputDir, "%(id)s.%(ext)s")
	return []string{
		"--playlist-end", fmt.Sprintf("%d", dailyCount),
		"--format", fmt.Sprintf("bestvideo[height<=%d]+bestaudio/best[height<=%d]", maxHeight, maxHeight),
		"--merge-output-format", "mp4",
		"--no-overwrites",
		"--write-info-json",
		"--write-thumbnail",
		"-o", tpl,
		"--", target,
	}, nil
}

func countJSONPlaylistEntries(raw []byte) int64 {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return 0
	}
	var doc struct {
		Entries []json.RawMessage `json:"entries"`
		ID      string            `json:"id"`
	}
	if err := json.Unmarshal(trimmed, &doc); err != nil {
		return 0
	}
	if len(doc.Entries) > 0 {
		return int64(len(doc.Entries))
	}
	if doc.ID != "" {
		return 1
	}
	return 0
}

func snapshotDirFiles(dir string) map[string]bool {
	out := map[string]bool{}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return out
	}
	for _, e := range entries {
		if !e.IsDir() {
			out[e.Name()] = true
		}
	}
	return out
}

func isWallMediaFilename(name string) bool {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".mp4", ".mkv", ".mov", ".m4v", ".webm", ".avi", ".ts", ".m2ts", ".wmv", ".flv", ".mpg", ".mpeg", ".ogv":
		return true
	default:
		return false
	}
}

// SystemdWallFeedUnitPaths returns the user systemd service & timer unit paths under configHome.
func SystemdWallFeedUnitPaths(configHome string) (servicePath, timerPath string) {
	if strings.TrimSpace(configHome) == "" {
		configHome = os.Getenv("XDG_CONFIG_HOME")
		if configHome == "" {
			if h, err := os.UserHomeDir(); err == nil {
				configHome = filepath.Join(h, ".config")
			} else {
				configHome = "."
			}
		}
	}
	dir := filepath.Join(configHome, "systemd", "user")
	return filepath.Join(dir, SystemdWallFeedServiceName), filepath.Join(dir, SystemdWallFeedTimerName)
}

// NormalizeScheduleOnCalendar converts an HH:MM schedule string into a systemd OnCalendar spec.
func NormalizeScheduleOnCalendar(scheduleTime string) string {
	s := strings.TrimSpace(scheduleTime)
	if m := reHHMM.FindStringSubmatch(s); len(m) == 3 {
		return fmt.Sprintf("*-*-* %02s:%02s:00", m[1], m[2])
	}
	return "*-*-* 03:00:00"
}

// BuildSystemdWallFeedUnits renders user-level systemd service and timer unit file contents.
func BuildSystemdWallFeedUnits(execPath, scheduleTime string) (serviceUnit, timerUnit string) {
	cal := NormalizeScheduleOnCalendar(scheduleTime)
	quotedExec := execPath
	if strings.ContainsAny(execPath, " \t") {
		quotedExec = `"` + strings.ReplaceAll(execPath, `"`, `\"`) + `"`
	}
	serviceUnit = fmt.Sprintf(`[Unit]
Description=Scena Video Wall scheduled yt-dlp feed runner
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=%s --run-wall-feeds --json
`, quotedExec)

	timerUnit = fmt.Sprintf(`[Unit]
Description=Daily timer for Scena Video Wall feeds

[Timer]
OnCalendar=%s
Persistent=true

[Install]
WantedBy=timers.target
`, cal)
	return serviceUnit, timerUnit
}

// InstallWallFeedTimer writes scena-wall-feeds.{service,timer} and enables the timer if systemctl is present.
func InstallWallFeedTimer(configHome, execPath, scheduleTime string) (systemctlWarning string, err error) {
	if strings.TrimSpace(execPath) == "" {
		return "", errors.New("executable path is empty")
	}
	svcPath, timerPath := SystemdWallFeedUnitPaths(configHome)
	if err := os.MkdirAll(filepath.Dir(svcPath), 0o700); err != nil {
		return "", err
	}
	svcContent, timerContent := BuildSystemdWallFeedUnits(execPath, scheduleTime)
	if err := os.WriteFile(svcPath, []byte(svcContent), 0o600); err != nil {
		return "", err
	}
	if err := os.WriteFile(timerPath, []byte(timerContent), 0o600); err != nil {
		return "", err
	}
	systemctl, err := exec.LookPath("systemctl")
	if err != nil {
		return "Unit files written; systemctl not found to enable timer.", nil
	}
	if out, err := exec.Command(systemctl, "--user", "daemon-reload").CombinedOutput(); err != nil {
		return fmt.Sprintf("Unit files written; systemctl daemon-reload failed: %s", strings.TrimSpace(string(out))), nil
	}
	if out, err := exec.Command(systemctl, "--user", "enable", "--now", SystemdWallFeedTimerName).CombinedOutput(); err != nil {
		return fmt.Sprintf("Unit files written; systemctl enable failed: %s", strings.TrimSpace(string(out))), nil
	}
	return "", nil
}

// RemoveWallFeedTimer disables the timer (if systemctl exists) and removes both unit files.
func RemoveWallFeedTimer(configHome string) error {
	if systemctl, err := exec.LookPath("systemctl"); err == nil {
		_ = exec.Command(systemctl, "--user", "disable", "--now", SystemdWallFeedTimerName).Run()
		_ = exec.Command(systemctl, "--user", "daemon-reload").Run()
	}
	svcPath, timerPath := SystemdWallFeedUnitPaths(configHome)
	_ = os.Remove(timerPath)
	_ = os.Remove(svcPath)
	return nil
}

// WallFeedTimerInstalled reports whether both scena-wall-feeds unit files currently exist.
func WallFeedTimerInstalled(configHome string) bool {
	svcPath, timerPath := SystemdWallFeedUnitPaths(configHome)
	_, err1 := os.Stat(svcPath)
	_, err2 := os.Stat(timerPath)
	return err1 == nil && err2 == nil
}
