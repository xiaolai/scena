package state

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

func TestWallFavoritesStoreRoundTripAndCorruptGuard(t *testing.T) {
	path := filepath.Join(t.TempDir(), "wall-favorites.json")
	store := NewWallFavoritesStore(path)

	if err := store.SetFavorite("/videos/a.mp4", true); err != nil {
		t.Fatalf("SetFavorite: %v", err)
	}
	if err := store.SetSuperFavorite("/videos/b.mp4", true); err != nil {
		t.Fatalf("SetSuperFavorite: %v", err)
	}
	if !store.IsFavorite("/videos/a.mp4") || !store.IsFavorite("/videos/b.mp4") || !store.IsSuperFavorite("/videos/b.mp4") {
		t.Fatal("expected favorite and super-favorite flags set")
	}

	reloaded := NewWallFavoritesStore(path)
	if !slices.Equal(reloaded.Favorites(), []string{"/videos/a.mp4", "/videos/b.mp4"}) {
		t.Fatalf("unexpected favorites after reload: %v", reloaded.Favorites())
	}
	if !slices.Equal(reloaded.SuperFavorites(), []string{"/videos/b.mp4"}) {
		t.Fatalf("unexpected super favorites after reload: %v", reloaded.SuperFavorites())
	}

	// Removing favorite must also clear super-favorite status.
	if err := reloaded.SetFavorite("/videos/b.mp4", false); err != nil {
		t.Fatalf("SetFavorite(false): %v", err)
	}
	if reloaded.IsFavorite("/videos/b.mp4") || reloaded.IsSuperFavorite("/videos/b.mp4") {
		t.Fatal("expected removing favorite to clear super-favorite")
	}

	// Corrupt JSON must fail closed with backup.
	if err := os.WriteFile(path, []byte("{bad json"), 0o600); err != nil {
		t.Fatal(err)
	}
	corrupt := NewWallFavoritesStore(path)
	if corrupt.CorruptError() == "" {
		t.Fatal("expected corrupt error message")
	}
	if err := corrupt.SetFavorite("/videos/c.mp4", true); err == nil {
		t.Fatal("expected writes refused on corrupt favorites store")
	}
	matches, err := filepath.Glob(filepath.Join(filepath.Dir(path), "wall-favorites.corrupt.*.json"))
	if _, bakErr := os.Stat(path + ".corrupt.bak"); bakErr != nil && (err != nil || len(matches) == 0) {
		t.Fatalf("expected corrupt backup created, got bakErr=%v matches=%v", bakErr, matches)
	}
}

func TestWallTasteProfileStoreRoundTrip(t *testing.T) {
	path := filepath.Join(t.TempDir(), "wall-taste.json")
	store := NewWallTasteProfileStore(path)

	if err := store.RecordSignal([]string{"Sci-Fi", "Cinema"}, "Netflix", 1.5, true); err != nil {
		t.Fatalf("RecordSignal keep: %v", err)
	}
	if err := store.RecordSignal([]string{"Sci-Fi"}, "Netflix", -0.5, false); err != nil {
		t.Fatalf("RecordSignal skip: %v", err)
	}
	reloaded := NewWallTasteProfileStore(path)
	snap := reloaded.Snapshot()
	if snap.KeepCount != 1 || snap.SkipCount != 1 {
		t.Fatalf("expected keep=1 skip=1, got %+v", snap)
	}
	if got := reloaded.Score([]string{"sci-fi"}, "netflix"); got != 2.0 {
		t.Fatalf("expected score 2.0 (1.0 tag + 1.0 channel), got %v", got)
	}
	if err := reloaded.Reset(); err != nil {
		t.Fatalf("Reset: %v", err)
	}
	if got := reloaded.Score([]string{"sci-fi"}, "netflix"); got != 0 {
		t.Fatalf("expected score 0 after reset, got %v", got)
	}
}

func TestWallFeedConfigStoreRoundTrip(t *testing.T) {
	path := filepath.Join(t.TempDir(), "wall-feeds.json")
	store := NewWallFeedConfigStore(path)

	feed := WallFeedConfig{
		ID:           "feed-1",
		Name:         "Cinema Essays",
		QueryOrURL:   "https://www.youtube.com/@example",
		Mode:         "offlineNightly",
		ScheduleTime: "03:00",
		Enabled:      true,
	}
	if err := store.Upsert(feed); err != nil {
		t.Fatalf("Upsert: %v", err)
	}
	if err := store.MarkFetched("feed-1", "ok", "2026-12-31T03:00:00Z"); err != nil {
		t.Fatalf("MarkFetched: %v", err)
	}
	reloaded := NewWallFeedConfigStore(path)
	feeds := reloaded.Feeds()
	if len(feeds) != 1 || feeds[0].LastStatus != "ok" || feeds[0].Mode != "offlineNightly" {
		t.Fatalf("unexpected feeds after reload: %+v", feeds)
	}
	if err := reloaded.Remove("feed-1"); err != nil {
		t.Fatalf("Remove: %v", err)
	}
	if len(reloaded.Feeds()) != 0 {
		t.Fatalf("expected empty feeds after remove, got %+v", reloaded.Feeds())
	}
}

func TestXiaoyuzhouURLMatchingAndResolver(t *testing.T) {
	valid := []string{
		"https://www.xiaoyuzhoufm.com/episode/65a1b2c3d4e5f6",
		"https://xiaoyuzhoufm.com/episode/abc123",
	}
	invalid := []string{
		"http://www.xiaoyuzhoufm.com/episode/abc123",
		"https://www.xiaoyuzhoufm.com/podcast/abc123",
		"https://evil.example.com/episode/abc123",
		"https://www.xiaoyuzhoufm.com.evil.com/episode/abc123",
		"",
	}
	for _, u := range valid {
		if !IsXiaoyuzhouEpisodeURL(u) {
			t.Errorf("expected valid Xiaoyuzhou episode URL: %q", u)
		}
	}
	for _, u := range invalid {
		if IsXiaoyuzhouEpisodeURL(u) {
			t.Errorf("expected invalid Xiaoyuzhou episode URL: %q", u)
		}
	}

	// Verify HTTPS-only redirect refusal and >1 MB cap using custom RoundTripper.
	var bodyToServe string
	var statusToServe int
	var locToServe string
	mockClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			if locToServe != "" {
				rec.Header().Set("Location", locToServe)
			}
			rec.WriteHeader(statusToServe)
			_, _ = rec.WriteString(bodyToServe)
			return rec.Result(), nil
		}),
	}
	title := "Episode Title"
	parseOK := func(html string) (coreabi.XiaoyuzhouMeta, error) {
		if !strings.Contains(html, "og:audio") {
			return coreabi.XiaoyuzhouMeta{}, fmt.Errorf("missing og:audio")
		}
		return coreabi.XiaoyuzhouMeta{AudioURL: "https://media.xyzcdn.net/ep.m4a", Title: &title}, nil
	}

	statusToServe, locToServe, bodyToServe = http.StatusFound, "http://insecure.example.com/ep", ""
	if _, err := resolveXiaoyuzhouEpisodeWith(valid[0], mockClient, parseOK); err == nil {
		t.Fatal("expected HTTP redirect to be refused")
	}

	statusToServe, locToServe, bodyToServe = http.StatusOK, "", strings.Repeat("a", MaxXiaoyuzhouHTMLBytes+10)
	if _, err := resolveXiaoyuzhouEpisodeWith(valid[0], mockClient, parseOK); err == nil {
		t.Fatal("expected >1MB HTML body to be rejected")
	}

	statusToServe, locToServe, bodyToServe = http.StatusOK, "", `<meta property="og:audio" content="https://media.xyzcdn.net/ep.m4a">`
	meta, err := resolveXiaoyuzhouEpisodeWith(valid[0], mockClient, parseOK)
	if err != nil || meta.AudioURL != "https://media.xyzcdn.net/ep.m4a" {
		t.Fatalf("unexpected resolver output: meta=%+v err=%v", meta, err)
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestWatchHistoryPauseAndHiddenFoldersFallback(t *testing.T) {
	path := filepath.Join(t.TempDir(), "watch-history.json")
	store := NewWatchHistoryStore(nil, path)

	if err := store.Record(coreabi.WatchHistoryEntry{ID: "file:/a.mp4", Title: "A", ResumeTarget: "/a.mp4"}); err != nil {
		t.Fatalf("Record: %v", err)
	}
	if err := store.SetPaused(true); err != nil {
		t.Fatalf("SetPaused(true): %v", err)
	}
	if !store.IsPaused() {
		t.Fatal("expected history paused")
	}
	if err := store.Record(coreabi.WatchHistoryEntry{ID: "file:/b.mp4", Title: "B", ResumeTarget: "/b.mp4"}); err != nil {
		t.Fatalf("Record while paused: %v", err)
	}
	if len(store.Entries()) != 1 {
		t.Fatalf("expected paused history not to record new entries, got %d", len(store.Entries()))
	}

	if err := store.AddHiddenFolder("/private/videos"); err != nil {
		t.Fatalf("AddHiddenFolder: %v", err)
	}
	if err := store.AddHiddenFolder("/private/videos"); err != nil {
		t.Fatalf("AddHiddenFolder duplicate: %v", err)
	}
	if !slices.Equal(store.HiddenFolderPaths(), []string{"/private/videos"}) {
		t.Fatalf("unexpected hidden folders: %v", store.HiddenFolderPaths())
	}
	if err := store.RemoveHiddenFolder("/private/videos"); err != nil {
		t.Fatalf("RemoveHiddenFolder: %v", err)
	}
	if len(store.HiddenFolderPaths()) != 0 {
		t.Fatalf("expected empty hidden folders after remove, got %v", store.HiddenFolderPaths())
	}

	if err := store.Clear(); err != nil {
		t.Fatalf("Clear: %v", err)
	}
	if len(store.Entries()) != 0 {
		t.Fatalf("expected empty history after Clear, got %d", len(store.Entries()))
	}
}
