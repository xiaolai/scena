package extplugin

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestInspectSidecarWithRealYtDlpPlugin(t *testing.T) {
	exe := LocateYtDlpExecutable()
	if exe == "" {
		t.Skip("plugins/yt-dlp/bin/scena-ytdlp not found")
	}
	dir := t.TempDir()
	media := filepath.Join(dir, "sample.mp4")
	if err := os.WriteFile(media, []byte("stub"), 0o644); err != nil {
		t.Fatal(err)
	}
	info := map[string]any{
		"title":    "Heat Demo",
		"duration": 100.0,
		"heatmap": []map[string]any{
			{"start_time": 0, "end_time": 20, "value": 0.1},
			{"start_time": 20, "end_time": 40, "value": 0.9},
			{"start_time": 40, "end_time": 60, "value": 0.2},
			{"start_time": 60, "end_time": 80, "value": 0.8},
			{"start_time": 80, "end_time": 100, "value": 0.1},
		},
	}
	b, _ := json.Marshal(info)
	if err := os.WriteFile(filepath.Join(dir, "sample.info.json"), b, 0o644); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	res, err := InspectSidecar(ctx, exe, media, 100.0)
	if err != nil {
		t.Fatalf("InspectSidecar: %v", err)
	}
	if res == nil || res.Overlay == nil || len(res.Overlay.Curve) < 2 {
		t.Fatalf("expected non-empty heatmap curve, got %+v", res)
	}
}

func TestCappedBufferAndSanitizedPluginEnv(t *testing.T) {
	buf := newCappedBuffer(MaxStderrBytes)
	chunk := strings.Repeat("x", MaxStderrBytes+1024)
	if n, err := buf.Write([]byte(chunk)); err != nil || n != len(chunk) {
		t.Fatalf("expected full logical write count without error, got n=%d err=%v", n, err)
	}
	if buf.Len() != MaxStderrBytes {
		t.Fatalf("expected buffer capped at %d bytes, got %d", MaxStderrBytes, buf.Len())
	}
	if !strings.HasSuffix(buf.String(), "[stderr truncated]") {
		t.Fatalf("expected truncation marker on overflow")
	}

	t.Setenv("SCENA_SECRET_TOKEN", "should-not-leak")
	t.Setenv("LD_PRELOAD", "/tmp/evil.so")
	t.Setenv("XDG_CONFIG_HOME", "/tmp/cfg")
	env := sanitizedPluginEnv()
	for _, entry := range env {
		if strings.HasPrefix(entry, "SCENA_SECRET_TOKEN=") || strings.HasPrefix(entry, "LD_PRELOAD=") {
			t.Fatalf("sanitizedPluginEnv leaked forbidden variable: %s", entry)
		}
	}
	foundXDG := false
	for _, entry := range env {
		if entry == "XDG_CONFIG_HOME=/tmp/cfg" {
			foundXDG = true
		}
	}
	if !foundXDG {
		t.Fatal("expected allowlisted XDG_CONFIG_HOME preserved")
	}
}

func TestCallKillsProcessGroupOnTimeout(t *testing.T) {
	dir := t.TempDir()
	pidFile := filepath.Join(dir, "child.pid")
	script := filepath.Join(dir, "hang.sh")
	body := "#!/bin/sh\nsleep 30 &\necho $! > " + pidFile + "\nwait\n"
	if err := os.WriteFile(script, []byte(body), 0o700); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	_, err := CallWithKernel(ctx, nil, script, "ping", map[string]any{})
	if err == nil {
		t.Fatal("expected timeout error")
	}
	rawPID, rErr := os.ReadFile(pidFile)
	if rErr != nil {
		t.Skip("child did not finish writing pid before kill")
	}
	if pid := strings.TrimSpace(string(rawPID)); pid != "" {
		time.Sleep(100 * time.Millisecond)
		if _, statErr := os.Stat(filepath.Join("/proc", pid)); statErr == nil {
			t.Fatalf("expected child process %s in killed process group to exit", pid)
		}
	}
}
