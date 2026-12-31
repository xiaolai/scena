package state

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
)

func TestPreferencesDefaultsAndDoubanOff(t *testing.T) {
	dir := t.TempDir()
	store := NewPreferencesStore(dir, dir)
	snap := store.Snapshot()
	if snap.DoubanEnabled {
		t.Fatal("expected DoubanEnabled to be false by default")
	}
	if snap.Theme != "dark" {
		t.Fatalf("expected default theme dark, got %q", snap.Theme)
	}
	if err := store.SetChannelEnabled("com.scenaplayer.plugin.douyin", false); err != nil {
		t.Fatalf("SetChannelEnabled: %v", err)
	}
	if store.IsChannelEnabled("com.scenaplayer.plugin.douyin") {
		t.Fatal("expected channel disabled")
	}
	reloaded := NewPreferencesStore(dir, dir)
	if reloaded.IsChannelEnabled("com.scenaplayer.plugin.douyin") {
		t.Fatal("expected disabled channel persisted across reload")
	}
}

func TestPreferencesCorruptBackupFailClosed(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "preferences.json")
	if err := os.WriteFile(p, []byte("{corrupt"), 0o600); err != nil {
		t.Fatal(err)
	}
	store := NewPreferencesStore(dir, dir)
	if store.CorruptError() == "" {
		t.Fatal("expected corrupt error notice")
	}
	matches, err := filepath.Glob(filepath.Join(filepath.Dir(p), "preferences.corrupt.*.json"))
	if _, bakErr := os.Stat(p + ".corrupt.bak"); bakErr != nil && (err != nil || len(matches) == 0) {
		t.Fatalf("expected corrupt backup file created, got bakErr=%v matches=%v", bakErr, matches)
	}
}

func TestPodcastStoreFailClosedWhenCorrupt(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "podcasts.json")
	if err := os.WriteFile(p, []byte("not-json"), 0o600); err != nil {
		t.Fatal(err)
	}
	ps := NewPodcastStore(nil, p)
	if !ps.IsPaused() {
		t.Fatal("expected podcast store paused on corrupt JSON")
	}
	if err := ps.RemoveShow("pod-1"); err == nil {
		t.Fatal("expected write refused while paused")
	}
	matches, err := filepath.Glob(filepath.Join(filepath.Dir(p), "podcasts.corrupt.*.json"))
	if _, bakErr := os.Stat(p + ".corrupt.bak"); bakErr != nil && (err != nil || len(matches) == 0) {
		t.Fatalf("expected backup created, got bakErr=%v matches=%v", bakErr, matches)
	}
}

func TestParseDeepLink(t *testing.T) {
	r, err := ParseDeepLink("scena://route/channel/youtube")
	if err != nil || r.Kind != "channel" || r.ChannelID != "youtube" {
		t.Fatalf("unexpected route: %+v err=%v", r, err)
	}
	if _, err := ParseDeepLink("https://evil.example/route/cinema"); err == nil {
		t.Fatal("expected non-scena scheme rejected")
	}
	if _, err := ParseDeepLink("scena://route/nonexistent"); err == nil {
		t.Fatal("expected unknown route rejected")
	}
}

func TestMatchesSubtitleStemStrictDelimiter(t *testing.T) {
	if !MatchesSubtitleStem("Episode1", "Episode1.srt") {
		t.Fatal("expected exact match")
	}
	if !MatchesSubtitleStem("Episode1", "Episode1.en.srt") {
		t.Fatal("expected delimiter '.' match")
	}
	if !MatchesSubtitleStem("Episode1", "Episode1_zh.vtt") {
		t.Fatal("expected delimiter '_' match")
	}
	if MatchesSubtitleStem("Episode1", "Episode10.srt") {
		t.Fatal("Episode1.mp4 must NOT match Episode10.srt")
	}
}

func TestLocalFeedSyntheticURLUnique(t *testing.T) {
	a := LocalFeedSyntheticURL("/tmp/feed-a.xml", []byte("<rss>1</rss>"))
	b := LocalFeedSyntheticURL("/tmp/feed-b.xml", []byte("<rss>2</rss>"))
	if a == b {
		t.Fatalf("expected distinct synthetic URLs, both=%q", a)
	}
}

func TestParsePOCatalog(t *testing.T) {
	m := ParsePOCatalog("msgctxt \"nav.podcasts\"\nmsgid \"Podcasts\"\nmsgstr \"播客\"\n")
	if m["nav.podcasts"] != "播客" {
		t.Fatalf("unexpected catalog: %+v", m)
	}
}

func TestPreferencesSnapshotClonesTilesAndOmitsRuntimeFlags(t *testing.T) {
	dir := t.TempDir()
	store := NewPreferencesStore(dir, dir)
	if err := store.Update(func(p *models.Preferences) {
		p.VideoWallTiles = []models.TubeWallTile{{
			ID:        "t1",
			Title:     "Clip",
			Source:    "/tmp/clip.mp4",
			IsAudioOn: true,
			IsPlaying: true,
		}}
	}); err != nil {
		t.Fatalf("Update: %v", err)
	}

	raw, err := os.ReadFile(store.Path())
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), "IsAudioOn") || strings.Contains(string(raw), "IsPlaying") || strings.Contains(string(raw), "isAudioOn") || strings.Contains(string(raw), "isPlaying") {
		t.Fatalf("expected runtime flags excluded from persisted JSON, got %s", string(raw))
	}

	snap := store.Snapshot()
	snap.VideoWallTiles[0].Title = "MUTATED"
	if store.Snapshot().VideoWallTiles[0].Title != "Clip" {
		t.Fatal("Snapshot() aliased store.current.VideoWallTiles")
	}
}

func TestPreferencesCorruptBackupRefusesWrites(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "preferences.json")
	if err := os.WriteFile(p, []byte("{bad"), 0o600); err != nil {
		t.Fatal(err)
	}
	store := NewPreferencesStore(dir, dir)
	if !store.IsPaused() {
		t.Fatal("expected preferences store paused on corrupt JSON even when backup succeeds")
	}
	if err := store.Update(func(pr *models.Preferences) { pr.Theme = "light" }); err == nil {
		t.Fatal("expected Update refused on corrupt preferences file")
	}
	raw, err := os.ReadFile(p)
	if err != nil || string(raw) != "{bad" {
		t.Fatalf("original corrupt file must remain untouched, got %q err=%v", string(raw), err)
	}
}

func TestWatchHistoryUpdateProgressPreservesPlayCount(t *testing.T) {
	dir := t.TempDir()
	hs := NewWatchHistoryStore(nil, filepath.Join(dir, "watch-history.json"))
	if err := hs.Record(coreabi.WatchHistoryEntry{
		ID:             "file:/movies/a.mp4",
		SourcePluginID: "com.scenaplayer.plugin.library",
		SourceKind:     "local",
		Title:          "Movie A",
		ResumeTarget:   "/movies/a.mp4",
	}); err != nil {
		t.Fatalf("Record: %v", err)
	}
	for i := 1; i <= 5; i++ {
		if err := hs.UpdateProgress("file:/movies/a.mp4", float64(i*5), 120, false); err != nil {
			t.Fatalf("UpdateProgress: %v", err)
		}
	}
	entries := hs.Entries()
	if len(entries) != 1 || entries[0].PlayCount != 1 {
		t.Fatalf("expected PlayCount==1 after progress ticks, got %+v", entries)
	}
	if entries[0].PositionSeconds == nil || *entries[0].PositionSeconds != 25 {
		t.Fatalf("expected PositionSeconds==25, got %+v", entries[0])
	}
}

func TestScanLibraryFoldersExtensionsDotDirsAndHidden(t *testing.T) {
	root := t.TempDir()
	mustWrite := func(rel string) {
		full := filepath.Join(root, rel)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte("stub"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	mustWrite("clip.ts")
	mustWrite("track.aac")
	mustWrite("symphony.aiff")
	mustWrite("book.m4b")
	mustWrite(".hidden-dir/secret.mp4")
	mustWrite(".dotfile.mp4")
	mustWrite("blocked/private.mp4")

	items := ScanLibraryFolders(nil, []string{root}, []string{filepath.Join(root, "blocked")}, "")
	got := map[string]bool{}
	for _, it := range items {
		got[filepath.Base(it.Path)] = true
	}
	for _, want := range []string{"clip.ts", "track.aac", "symphony.aiff", "book.m4b"} {
		if !got[want] {
			t.Fatalf("expected %s discovered, got=%v", want, got)
		}
	}
	for _, deny := range []string{"secret.mp4", ".dotfile.mp4", "private.mp4"} {
		if got[deny] {
			t.Fatalf("expected %s skipped, got=%v", deny, got)
		}
	}
}

func TestUnifiedProfileAndLegacyDetection(t *testing.T) {
	defUUID := DeterministicProfileUUID(SharedDefaultProfileKey)
	secUUID := DeterministicProfileUUID(SharedSecretProfileKey)
	if defUUID == secUUID {
		t.Fatal("default and secret profile UUIDs must differ")
	}
	ch := models.ChannelInfo{DataStoreUUID: "11111111-2222-3333-4444-555555555555"}
	if u, mode, _ := EffectiveProfileUUID(ch, false, false, defUUID, secUUID); u != defUUID || mode != "default" {
		t.Fatalf("expected shared default, got %s %s", u, mode)
	}
	if u, mode, _ := EffectiveProfileUUID(ch, true, false, defUUID, secUUID); u != secUUID || mode != "secret" {
		t.Fatalf("expected shared secret, got %s %s", u, mode)
	}
	if u, mode, _ := EffectiveProfileUUID(ch, false, true, defUUID, secUUID); u != ch.DataStoreUUID || mode != "isolated" {
		t.Fatalf("expected isolated UUID, got %s %s", u, mode)
	}

	dir := t.TempDir()
	_ = os.MkdirAll(filepath.Join(dir, defUUID), 0o700)
	_ = os.MkdirAll(filepath.Join(dir, "OLD-UUID-1"), 0o700)
	legacy := DetectLegacyProfileDirs(dir, defUUID, secUUID)
	if len(legacy) != 1 || legacy[0] != "OLD-UUID-1" {
		t.Fatalf("unexpected legacy dirs: %v", legacy)
	}
}

func TestEmbeddedI18nPrecedence(t *testing.T) {
	t.Setenv("LANGUAGE", "zh_CN:en")
	t.Setenv("LC_ALL", "C")
	t.Setenv("LC_MESSAGES", "en_US.UTF-8")
	t.Setenv("LANG", "en_US.UTF-8")
	ResetI18nCache()
	t.Cleanup(ResetI18nCache)
	if got := Tr("nav.podcasts", "Podcasts"); got != "播客" {
		t.Fatalf("expected embedded zh-Hans translation via LANGUAGE, got %q", got)
	}
	t.Setenv("LANGUAGE", "")
	t.Setenv("LC_ALL", "")
	t.Setenv("LC_MESSAGES", "zh_CN.UTF-8")
	ResetI18nCache()
	if got := Tr("nav.podcasts", "Podcasts"); got != "播客" {
		t.Fatalf("expected embedded zh-Hans translation via LC_MESSAGES, got %q", got)
	}
}

func TestFindChannelForURLCrossPluginRouting(t *testing.T) {
	cat := &ChannelCatalog{
		Channels: []models.ChannelInfo{
			{Slug: "mini4k", Descriptor: coreabi.WebChannelDescriptor{ID: "com.scenaplayer.plugin.mini4k", AllowedHosts: []string{"mini4k.com"}}},
			{Slug: "imdb", Descriptor: coreabi.WebChannelDescriptor{ID: "com.scenaplayer.plugin.imdb", AllowedHosts: []string{"imdb.com"}}},
		},
	}
	if hit := cat.FindChannelForURL("https://www.imdb.com/title/tt2543164/", "com.scenaplayer.plugin.mini4k", nil); hit == nil || hit.Slug != "imdb" {
		t.Fatalf("expected cross-plugin match imdb, got %+v", hit)
	}
	if hit := cat.FindChannelForURL("https://accounts.google.com/o/oauth2/auth", "com.scenaplayer.plugin.mini4k", nil); hit != nil {
		t.Fatalf("shared auth host must never cross-route, got %+v", hit)
	}
}

func TestLocatePluginsDirectoryXDGPluginsFallback(t *testing.T) {
	tmp := t.TempDir()
	xdgPlugins := filepath.Join(tmp, "scena", "Plugins")
	if err := os.MkdirAll(xdgPlugins, 0o755); err != nil {
		t.Fatal(err)
	}
	origWD, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	isoWD := t.TempDir()
	if err := os.Chdir(isoWD); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chdir(origWD) })
	t.Setenv("SCENA_PLUGINS_DIR", "")
	t.Setenv("XDG_DATA_HOME", tmp)
	if got := LocatePluginsDirectory(); got != xdgPlugins {
		t.Fatalf("expected XDG Plugins fallback %q, got %q", xdgPlugins, got)
	}
}

func TestSecretWinsOverIsolatedProfile(t *testing.T) {
	defUUID := DeterministicProfileUUID(SharedDefaultProfileKey)
	secUUID := DeterministicProfileUUID(SharedSecretProfileKey)
	ch := models.ChannelInfo{DataStoreUUID: "11111111-2222-3333-4444-555555555555"}
	if u, mode, _ := EffectiveProfileUUID(ch, true, true, defUUID, secUUID); u != secUUID || mode != "secret" {
		t.Fatalf("expected secret to win over isolated, got uuid=%s mode=%s", u, mode)
	}
}

func TestCrossPluginRoutingSpecificityAndAuthExclusion(t *testing.T) {
	cat := &ChannelCatalog{
		Channels: []models.ChannelInfo{
			{Slug: "applemusic", Descriptor: coreabi.WebChannelDescriptor{
				ID:           "com.scenaplayer.plugin.applemusic",
				HomeURL:      "https://music.apple.com/",
				AllowedHosts: []string{"music.apple.com", "apple.com", "accounts.google.com"},
			}},
			{Slug: "appletv", Descriptor: coreabi.WebChannelDescriptor{
				ID:           "com.scenaplayer.plugin.appletv",
				HomeURL:      "https://tv.apple.com/",
				AllowedHosts: []string{"tv.apple.com", "apple.com"},
			}},
			{Slug: "applepodcasts", Descriptor: coreabi.WebChannelDescriptor{
				ID:           "com.scenaplayer.plugin.applepodcasts",
				HomeURL:      "https://podcasts.apple.com/",
				AllowedHosts: []string{"podcasts.apple.com", "apple.com"},
			}},
			{Slug: "tencentvideo", Descriptor: coreabi.WebChannelDescriptor{
				ID:           "com.scenaplayer.plugin.tencentvideo",
				HomeURL:      "https://v.qq.com/",
				AllowedHosts: []string{"v.qq.com", "qq.com"},
			}},
		},
	}
	if hit := cat.FindChannelForURL("https://tv.apple.com/show/severance", "com.scenaplayer.plugin.applemusic", nil); hit == nil || hit.Slug != "appletv" {
		t.Fatalf("expected tv.apple.com -> appletv, got %+v", hit)
	}
	if hit := cat.FindChannelForURL("https://podcasts.apple.com/podcast/id123", "com.scenaplayer.plugin.applemusic", nil); hit == nil || hit.Slug != "applepodcasts" {
		t.Fatalf("expected podcasts.apple.com -> applepodcasts, got %+v", hit)
	}
	if hit := cat.FindChannelForURL("https://v.qq.com/x/cover/abc", "com.scenaplayer.plugin.imdb", nil); hit == nil || hit.Slug != "tencentvideo" {
		t.Fatalf("expected v.qq.com -> tencentvideo, got %+v", hit)
	}
	// Overlapping allowedHosts containing accounts.google.com must NEVER cross-route.
	if hit := cat.FindChannelForURL("https://accounts.google.com/o/oauth2/auth", "com.scenaplayer.plugin.imdb", nil); hit != nil {
		t.Fatalf("overlapping shared auth host must NOT cross-route, got %+v", hit)
	}
}

func TestOwnedNonSharedHostsStripsAmazonAndSharedParents(t *testing.T) {
	ch := models.ChannelInfo{
		Descriptor: coreabi.WebChannelDescriptor{
			ID:           "com.scenaplayer.plugin.primevideo",
			HomeURL:      "https://www.primevideo.com/",
			AllowedHosts: []string{"primevideo.com", "amazon.com", "media-amazon.com", "cloudfront.net"},
		},
	}
	owned := OwnedNonSharedHosts(ch, "")
	joined := strings.Join(owned, ",")
	if !strings.Contains(joined, "primevideo.com") {
		t.Fatalf("expected primevideo.com retained, got %v", owned)
	}
	for _, banned := range []string{"amazon.com", "media-amazon.com", "cloudfront.net"} {
		for _, h := range owned {
			if h == banned {
				t.Fatalf("expected shared host %s stripped from OwnedNonSharedHosts, got %v", banned, owned)
			}
		}
	}
}

func TestScanLibraryFoldersBlocksSymlinkIntoHiddenFolder(t *testing.T) {
	root := t.TempDir()
	hiddenDir := filepath.Join(root, "private")
	visibleDir := filepath.Join(root, "visible")
	if err := os.MkdirAll(hiddenDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(visibleDir, 0o755); err != nil {
		t.Fatal(err)
	}
	secretFile := filepath.Join(hiddenDir, "secret.mp4")
	if err := os.WriteFile(secretFile, []byte("stub"), 0o644); err != nil {
		t.Fatal(err)
	}
	linkPath := filepath.Join(visibleDir, "alias.mp4")
	if err := os.Symlink(secretFile, linkPath); err != nil {
		t.Skipf("symlink unsupported: %v", err)
	}
	normalFile := filepath.Join(visibleDir, "ok.mp4")
	if err := os.WriteFile(normalFile, []byte("stub"), 0o644); err != nil {
		t.Fatal(err)
	}
	items := ScanLibraryFolders(nil, []string{visibleDir}, []string{hiddenDir}, "")
	for _, it := range items {
		if filepath.Base(it.Path) == "alias.mp4" {
			t.Fatalf("symlink pointing into hidden folder must be filtered out: %+v", items)
		}
	}
	foundOK := false
	for _, it := range items {
		if filepath.Base(it.Path) == "ok.mp4" {
			foundOK = true
		}
	}
	if !foundOK {
		t.Fatalf("expected ok.mp4 kept, got %+v", items)
	}
}

func TestPodcastStoreIsSubscribedCheck(t *testing.T) {
	dir := t.TempDir()
	ps := NewPodcastStore(nil, filepath.Join(dir, "podcasts.json"))
	if ps.IsSubscribed("https://example.com/feed.xml") {
		t.Fatal("expected empty store not subscribed")
	}
	// RefreshShowHTTPS must refuse when unsubscribed without making network calls.
	if _, err := ps.RefreshShowHTTPS("https://example.com/feed.xml"); err == nil || !strings.Contains(err.Error(), "no longer subscribed") {
		t.Fatalf("expected unsubscribed guard error, got %v", err)
	}
}

func TestOwnedNonSharedHostsExcludesSiblingParentsAndWWWAmazon(t *testing.T) {
	ytm := models.ChannelInfo{
		Descriptor: coreabi.WebChannelDescriptor{
			ID:           "com.scenaplayer.plugin.youtubemusic",
			HomeURL:      "https://music.youtube.com/",
			AllowedHosts: []string{"music.youtube.com", "youtube.com"},
		},
	}
	ytmOwned := OwnedNonSharedHosts(ytm, "")
	for _, h := range ytmOwned {
		if h == "youtube.com" {
			t.Fatalf("YouTube Music must NOT include parent youtube.com in OwnedNonSharedHosts: %v", ytmOwned)
		}
	}
	prime := models.ChannelInfo{
		Descriptor: coreabi.WebChannelDescriptor{
			ID:           "com.scenaplayer.plugin.primevideo",
			HomeURL:      "https://www.primevideo.com/",
			AllowedHosts: []string{"primevideo.com", "www.amazon.com", "amazon.co.jp"},
		},
	}
	primeOwned := OwnedNonSharedHosts(prime, "")
	for _, h := range primeOwned {
		if strings.Contains(h, "amazon.") {
			t.Fatalf("Prime Video must NOT include shared commerce %q in OwnedNonSharedHosts: %v", h, primeOwned)
		}
	}
}

func TestPodcastRemoveShowByIDOrFeedFallback(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "podcasts.json")
	raw := `{"schemaVersion":1,"shows":[{"id":"fnv-new-id","feedURL":"https://example.com/feed.xml","title":"Demo","author":"","summary":"","episodes":[]}]}`
	if err := os.WriteFile(p, []byte(raw), 0o600); err != nil {
		t.Fatal(err)
	}
	ps := NewPodcastStore(nil, p)
	removed, err := ps.RemoveShowByIDOrFeed("sha256-old-id", "https://example.com/feed.xml")
	if err != nil || !removed || len(ps.Shows()) != 0 {
		t.Fatalf("expected FeedURL fallback removal, removed=%v err=%v shows=%d", removed, err, len(ps.Shows()))
	}
	removed2, err := ps.RemoveShowByIDOrFeed("missing", "https://example.com/missing.xml")
	if err != nil || removed2 {
		t.Fatalf("expected removed=false for missing show, removed=%v err=%v", removed2, err)
	}
}
