package state

import (
	"os"
	"strings"
	"testing"
)

func TestWallFeedSystemdUnitsAndJSONCounting(t *testing.T) {
	svc, timer := BuildSystemdWallFeedUnits("/opt/scena/scena gtk", "04:30")
	if !strings.Contains(svc, `ExecStart="/opt/scena/scena gtk" --run-wall-feeds --json`) {
		t.Fatalf("unexpected service unit:\n%s", svc)
	}
	if !strings.Contains(timer, "OnCalendar=*-*-* 04:30:00") {
		t.Fatalf("unexpected timer unit:\n%s", timer)
	}
	if got := NormalizeScheduleOnCalendar("bad"); got != "*-*-* 03:00:00" {
		t.Fatalf("expected default 03:00:00, got %q", got)
	}

	if n := countJSONPlaylistEntries([]byte(`{"entries":[{"id":"a"},{"id":"b"},{"id":"c"}]}`)); n != 3 {
		t.Fatalf("expected 3 entries, got %d", n)
	}
	if n := countJSONPlaylistEntries([]byte(`{"id":"single"}`)); n != 1 {
		t.Fatalf("expected 1 single entry, got %d", n)
	}

	// Unit file install/check/remove in temp XDG config dir without touching real home.
	cfgHome := t.TempDir()
	// Avoid calling real systemctl --user inside tests by checking written unit files directly.
	svcPath, timerPath := SystemdWallFeedUnitPaths(cfgHome)
	if err := os.MkdirAll(svcPath[:strings.LastIndex(svcPath, "/")], 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(svcPath, []byte(svc), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(timerPath, []byte(timer), 0o600); err != nil {
		t.Fatal(err)
	}
	if !WallFeedTimerInstalled(cfgHome) {
		t.Fatal("expected WallFeedTimerInstalled true")
	}
}

func TestBuildFeedDownloadArgsContainsDashDashSeparator(t *testing.T) {
	args, err := buildFeedDownloadArgs(nil, WallFeedConfig{
		ID:         "f1",
		QueryOrURL: "nature 4k",
		DailyCount: 5,
		MaxHeight:  720,
	}, "/tmp/out")
	if err != nil {
		t.Fatalf("buildFeedDownloadArgs: %v", err)
	}
	if len(args) < 2 || args[len(args)-2] != "--" || args[len(args)-1] != "ytsearch5:nature 4k" {
		t.Fatalf("unexpected feed args tail: %v", args)
	}
}
