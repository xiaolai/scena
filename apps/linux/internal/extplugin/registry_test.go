package extplugin

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

func TestManagerImportEnableLifecycleAndRemove(t *testing.T) {
	cfgDir := t.TempDir()
	dataDir := t.TempDir()
	srcRoot := t.TempDir()
	plugDir := filepath.Join(srcRoot, "demo-plugin")
	if err := os.MkdirAll(plugDir, 0o755); err != nil {
		t.Fatal(err)
	}
	script := "#!/bin/sh\nsleep 30\n"
	if runtime.GOOS == "windows" {
		t.Skip("POSIX shell test")
	}
	if err := os.WriteFile(filepath.Join(plugDir, "run.sh"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	manifest := `{"id":"com.example.demo","name":"Demo Plugin","version":"1.0.0","kind":"external-stdio","capabilities":["urlResolver"],"executablePath":"run.sh"}`
	if err := os.WriteFile(filepath.Join(plugDir, "plugin.json"), []byte(manifest), 0o644); err != nil {
		t.Fatal(err)
	}

	mgr := NewManager(nil, cfgDir, dataDir)
	desc, err := mgr.Import(plugDir)
	if err != nil {
		t.Fatalf("Import failed: %v", err)
	}
	if desc.ID != "com.example.demo" || !desc.Enabled {
		t.Fatalf("unexpected imported plugin: %+v", desc)
	}

	// Disable persists across reload.
	if err := mgr.SetEnabled(desc.ID, false); err != nil {
		t.Fatalf("SetEnabled(false): %v", err)
	}
	reloaded := NewManager(nil, cfgDir, dataDir)
	if reloaded.IsEnabled(desc.ID) {
		t.Fatal("expected disabled state persisted across reload")
	}
	if err := reloaded.SetEnabled(desc.ID, true); err != nil {
		t.Fatalf("SetEnabled(true): %v", err)
	}

	// Lifecycle Start -> IsRunning -> Restart -> Stop.
	if err := reloaded.Start(desc); err != nil {
		t.Fatalf("Start failed: %v", err)
	}
	if !reloaded.IsRunning(desc.ID) {
		t.Fatal("expected plugin running after Start")
	}
	if err := reloaded.Restart(desc); err != nil {
		t.Fatalf("Restart failed: %v", err)
	}
	if !reloaded.IsRunning(desc.ID) {
		t.Fatal("expected plugin running after Restart")
	}
	if err := reloaded.Stop(desc.ID); err != nil {
		t.Fatalf("Stop failed: %v", err)
	}
	if reloaded.IsRunning(desc.ID) {
		t.Fatal("expected plugin stopped after Stop")
	}

	// Remove deletes managed directory and registry entry.
	if err := reloaded.Remove(desc.ID); err != nil {
		t.Fatalf("Remove failed: %v", err)
	}
	if _, err := os.Stat(desc.PluginDir); !os.IsNotExist(err) {
		t.Fatalf("expected managed plugin dir deleted, err=%v", err)
	}
}

func TestManagerImportRejectsExecutableEscape(t *testing.T) {
	cfgDir := t.TempDir()
	dataDir := t.TempDir()
	badDir := t.TempDir()
	manifest := `{"id":"com.example.evil","name":"Evil","version":"1.0.0","kind":"external-stdio","capabilities":["urlResolver"],"executablePath":"../escape.sh"}`
	if err := os.WriteFile(filepath.Join(badDir, "plugin.json"), []byte(manifest), 0o644); err != nil {
		t.Fatal(err)
	}
	mgr := NewManager(nil, cfgDir, dataDir)
	if _, err := mgr.Import(badDir); err == nil {
		t.Fatal("expected path-escape executablePath rejected")
	}
}
