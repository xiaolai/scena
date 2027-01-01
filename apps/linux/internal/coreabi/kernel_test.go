package coreabi

import (
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

func TestKernelAllSevenSymbolsAndParsers(t *testing.T) {
	libPath := ResolveLibraryPath()
	if libPath == "" {
		t.Skip("libscena_core.so not built yet")
	}

	k, err := Open(libPath, `{"platform":"linux"}`)
	if err != nil {
		t.Fatalf("Open(%s): %v", libPath, err)
	}
	defer k.Close()

	if k.ABIVersion() != ExpectedABIVersion {
		t.Fatalf("expected ABI %d, got %d", ExpectedABIVersion, k.ABIVersion())
	}

	// Test spina_kernel_poll_effects.
	effects, err := k.PollEffects(8)
	if err != nil {
		t.Fatalf("PollEffects: %v", err)
	}
	if len(effects) != 0 {
		t.Fatalf("expected 0 initial effects, got %d", len(effects))
	}

	// Test subtitle.parse.
	srt := "1\n00:00:01,000 --> 00:00:03,500\nHello Linux Theater\n\n2\n00:00:04,000 --> 00:00:06,000\nSecond cue\n"
	cues, err := k.ParseSubtitle(srt, "srt")
	if err != nil {
		t.Fatalf("ParseSubtitle: %v", err)
	}
	if len(cues) != 2 || cues[0].Text != "Hello Linux Theater" {
		t.Fatalf("unexpected cues: %+v", cues)
	}

	// Test media.parse_filename.
	mf, err := k.ParseMediaFilename("/movies/Blade.Runner.2049.2017.2160p.BluRay.x265.mkv")
	if err != nil {
		t.Fatalf("ParseMediaFilename: %v", err)
	}
	if mf.Title != "Blade Runner 2049" || mf.Year == nil || *mf.Year != 2017 {
		t.Fatalf("unexpected media parse: %+v", mf)
	}

	// Test media.parse_nfo including numeric tmdbID via Kodi <uniqueid> and ratings source/isDefault.
	nfo, err := k.ParseNFO(`<movie><title>Arrival</title><year>2016</year><uniqueid type="imdb">tt2543164</uniqueid><uniqueid type="tmdb">329865</uniqueid><ratings><rating name="imdb" max="10" default="true"><value>7.9</value><votes>750000</votes></rating></ratings></movie>`)
	if err != nil {
		t.Fatalf("ParseNFO: %v", err)
	}
	if nfo.Title == nil || *nfo.Title != "Arrival" || nfo.IMDBID == nil || *nfo.IMDBID != "tt2543164" || nfo.TMDBID == nil || *nfo.TMDBID != 329865 {
		t.Fatalf("unexpected nfo: %+v", nfo)
	}
	if len(nfo.Ratings) != 1 || nfo.Ratings[0].Source != "imdb" || !nfo.Ratings[0].IsDefault || nfo.Ratings[0].Value != 7.9 {
		t.Fatalf("unexpected nfo ratings: %+v", nfo.Ratings)
	}

	// Test podcast.parse_feed (including allowLocal=true) & parse_opml websiteURL tag.
	rss := `<?xml version="1.0"?><rss version="2.0"><channel><title>Cine Cast</title><item><guid>ep1</guid><title>Pilot</title><enclosure url="https://example.com/ep1.mp3" type="audio/mpeg"/></item></channel></rss>`
	show, err := k.ParsePodcastFeed(rss, "https://example.com/feed.xml", false)
	if err != nil {
		t.Fatalf("ParsePodcastFeed: %v", err)
	}
	if show.Title != "Cine Cast" || len(show.Episodes) != 1 {
		t.Fatalf("unexpected podcast show: %+v", show)
	}
	localRSS := `<?xml version="1.0"?><rss version="2.0"><channel><title>Local Cast</title><item><guid>loc1</guid><title>Local Ep</title><enclosure url="file:///tmp/ep1.mp3" type="audio/mpeg"/></item></channel></rss>`
	localShow, err := k.ParsePodcastFeed(localRSS, "file:///tmp/local.xml", true)
	if err != nil || len(localShow.Episodes) != 1 || localShow.Episodes[0].AudioURL != "file:///tmp/ep1.mp3" {
		t.Fatalf("ParsePodcastFeed(allowLocal=true): show=%+v err=%v", localShow, err)
	}

	opml := `<opml version="2.0"><body><outline text="Cine Cast" xmlUrl="https://example.com/feed.xml" htmlUrl="https://example.com/"/></body></opml>`
	subs, err := k.ParseOPML(opml)
	if err != nil {
		t.Fatalf("ParseOPML: %v", err)
	}
	if len(subs) != 1 || subs[0].WebsiteURL == nil || *subs[0].WebsiteURL != "https://example.com/" {
		t.Fatalf("expected OPML websiteURL decoded, got %+v", subs)
	}

	// Test real Rust ABI roundtrip for webchannel.parse_watch_url, webchannel.resolve_cover, watch_history.canonical_entry_id (P0-1).
	ytDesc, err := k.ValidateDescriptor(WebChannelDescriptor{
		ID:              "com.scenaplayer.plugin.youtube",
		Name:            "YouTube",
		HomeURL:         "https://www.youtube.com/",
		AllowedHosts:    []string{"youtube.com"},
		HistoryPatterns: []string{"/watch"},
	})
	if err != nil {
		t.Fatalf("ValidateDescriptor(youtube): %v", err)
	}
	watchItem, err := k.ParseWatchURL(
		"https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=12s",
		"Never Gonna Give You Up - YouTube",
		"https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg",
		ytDesc,
		"Rick Astley",
		"og_image",
	)
	if err != nil || watchItem == nil {
		t.Fatalf("ParseWatchURL: item=%+v err=%v", watchItem, err)
	}
	if watchItem.PluginID != "com.scenaplayer.plugin.youtube" || watchItem.ContentID != "watch_dQw4w9WgXcQ" || !strings.Contains(watchItem.CanonicalURL, "v=dQw4w9WgXcQ") {
		t.Fatalf("P0-1 mismatch in ParsedWatchItem: %+v", watchItem)
	}
	if watchItem.ArtworkURL == nil || *watchItem.ArtworkURL != "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg" {
		t.Fatalf("expected ArtworkURL decoded, got %+v", watchItem)
	}
	cid, err := k.CanonicalEntryID("channel", "", "", watchItem.PluginID, watchItem.ContentID)
	if err != nil || cid != "channel:com.scenaplayer.plugin.youtube:watch_dQw4w9WgXcQ" {
		t.Fatalf("P0-1 mismatch in CanonicalEntryID: got=%q err=%v", cid, err)
	}
	localCID, err := k.CanonicalEntryID("local", "/tmp/video.mp4", "", "", "")
	if err != nil || !strings.HasPrefix(localCID, "file:") {
		t.Fatalf("unexpected local CanonicalEntryID: got=%q err=%v", localCID, err)
	}
	cov, err := k.ResolveCover(&ytDesc, "https://www.youtube.com/watch?v=dQw4w9WgXcQ", "channelOrigin", "")
	if err != nil {
		t.Fatalf("ResolveCover: %v", err)
	}
	if cov.RefererURL == nil || *cov.RefererURL != "https://www.youtube.com/" {
		t.Fatalf("P0-1 mismatch in ResolvedCoverResult.RefererURL: %+v", cov)
	}
	hiddenRes, err := k.IsPathHidden("/tmp/secret/movie.mp4", []string{"/tmp/secret"})
	if err != nil || !hiddenRes.Hidden {
		t.Fatalf("IsPathHidden failed: res=%+v err=%v", hiddenRes, err)
	}

	// Test watch_history save_atomic & load.
	tmp := filepath.Join(t.TempDir(), "watch-history.json")
	doc := WatchHistoryDocument{
		SchemaVersion:     1,
		HiddenFolderPaths: []string{},
		Entries: []WatchHistoryEntry{{
			ID:             "url:https://example.com/v1",
			SourcePluginID: "com.scenaplayer.plugin.youtube",
			SourceKind:     "webChannel",
			Title:          "Test Video",
			ResumeTarget:   "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
			LastWatchedAt:  "2026-12-29T12:00:00Z",
			PlayCount:      1,
		}},
	}
	if err := k.SaveWatchHistoryAtomic(tmp, doc); err != nil {
		t.Fatalf("SaveWatchHistoryAtomic: %v", err)
	}
	loaded, err := k.LoadWatchHistory(tmp, 200)
	if err != nil {
		t.Fatalf("LoadWatchHistory: %v", err)
	}
	if !loaded.Exists || loaded.Corrupt || len(loaded.Document.Entries) != 1 {
		t.Fatalf("unexpected loaded history: %+v", loaded)
	}

	// Test spina_kernel_snapshot.
	snap, err := k.Snapshot()
	if err != nil {
		t.Fatalf("Snapshot: %v", err)
	}
	if snap.DispatchedCount < 7 {
		t.Fatalf("expected >=7 dispatched ops, got %d", snap.DispatchedCount)
	}

	// Validate all 29 bundled streaming channel manifests via Rust core.
	chanDir := filepath.Join("..", "..", "..", "..", "plugins", "streaming", "channels")
	entries, err := os.ReadDir(chanDir)
	if err != nil {
		t.Fatalf("ReadDir(%s): %v", chanDir, err)
	}
	validated := 0
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		p := filepath.Join(chanDir, e.Name(), "plugin.json")
		raw, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		desc, err := k.ValidateManifestJSON(raw)
		if err != nil {
			t.Fatalf("ValidateManifestJSON(%s): %v", e.Name(), err)
		}
		uuid, err := k.DeterministicUUID(desc.ID)
		if err != nil || len(uuid) < 32 {
			t.Fatalf("DeterministicUUID(%s): uuid=%q err=%v", desc.ID, uuid, err)
		}
		validated++
	}
	if validated != 29 {
		t.Fatalf("expected 29 validated streaming channels, got %d", validated)
	}

	// Verify channels_state.* ops round-trip.
	csPath := filepath.Join(t.TempDir(), "channels-state.json")
	csLoaded, err := k.LoadChannelsState(csPath, "", nil, true)
	if err != nil || csLoaded.Exists || csLoaded.Corrupt {
		t.Fatalf("LoadChannelsState initial: res=%+v err=%v", csLoaded, err)
	}
	masterOff := false
	merged, changed, err := k.MergeChannelsStateDelta(csLoaded.State, ChannelsStateDelta{
		MasterEnabled: &masterOff,
		DisableIDs:    []string{"com.scenaplayer.plugin.youtube"},
		PinIDs:        []string{"com.scenaplayer.plugin.netflix"},
	})
	if err != nil || !changed || merged.MasterEnabled {
		t.Fatalf("MergeChannelsStateDelta: changed=%v st=%+v err=%v", changed, merged, err)
	}
	if err := k.SaveChannelsStateAtomic(csPath, merged, false); err != nil {
		t.Fatalf("SaveChannelsStateAtomic: %v", err)
	}
	eff, err := k.EffectiveChannelEnabled(merged, "com.scenaplayer.plugin.netflix", false, nil)
	if err != nil || eff.Enabled || !eff.IsPinned {
		t.Fatalf("EffectiveChannelEnabled: eff=%+v err=%v", eff, err)
	}

	// Verify provenance_rank & merge_cover ops.
	rank, err := k.ProvenanceRank("official_poster", "https://example.com/a.jpg", true)
	if err != nil || rank != 60 {
		t.Fatalf("ProvenanceRank: rank=%d err=%v", rank, err)
	}
	mc, err := k.MergeCover("https://example.com/low.jpg", "og_image", "poster", "https://example.com/high.jpg", "official_poster", "poster")
	if err != nil || !mc.Accepted || mc.ArtworkPathOrURL == nil || *mc.ArtworkPathOrURL != "https://example.com/high.jpg" {
		t.Fatalf("MergeCover: mc=%+v err=%v", mc, err)
	}

	// Verify ratings_cache.* lifecycle and malformed IMDb lookup quirk.
	badIMDb, err := k.LookupIMDbRating(filepath.Join(t.TempDir(), "missing.sqlite"), "not-a-tconst")
	if err != nil || badIMDb.Found || badIMDb.Record != nil {
		t.Fatalf("expected found=false/nil on malformed tconst: res=%+v err=%v", badIMDb, err)
	}
	cacheRes, err := k.OpenRatingsCache(filepath.Join(t.TempDir(), "ratings_cache.sqlite"))
	if err != nil || cacheRes.HandleID == nil || *cacheRes.HandleID == "" {
		t.Fatalf("OpenRatingsCache: res=%+v err=%v", cacheRes, err)
	}
	hid := *cacheRes.HandleID
	defer k.CloseRatingsCache(hid)
	if err := k.PutRatingsPin(hid, RatingsPin{SubjectKey: "movie:inception", LockedAtEpoch: 1700000000}); err != nil {
		t.Fatalf("PutRatingsPin: %v", err)
	}
	if pins, err := k.ListRatingsPins(hid); err != nil || len(pins) != 1 {
		t.Fatalf("ListRatingsPins: pins=%+v err=%v", pins, err)
	}
	if _, err := k.ClearExpiredRatingsCache(hid); err != nil {
		t.Fatalf("ClearExpiredRatingsCache: %v", err)
	}
	if err := k.ClearRatingsCachePreservingPins(hid); err != nil {
		t.Fatalf("ClearRatingsCachePreservingPins: %v", err)
	}
	if pin, err := k.GetRatingsPin(hid, "movie:inception"); err != nil || pin == nil {
		t.Fatalf("expected pin preserved after clear_caches_preserving_pins: pin=%+v err=%v", pin, err)
	}
	// Verify decide_navigation op.
	nav, err := k.DecideNavigation("https://www.youtube.com/watch?v=123", ytDesc, "", nil)
	if err != nil || !nav.IsAllowed() {
		t.Fatalf("DecideNavigation: nav=%+v err=%v", nav, err)
	}
}

func TestContractShapesAndBoolPreservation(t *testing.T) {
	cfg := WebChannelRecentlyEnjoyedConfig{DrmProtected: false}
	b, err := json.Marshal(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), `"drmProtected":false`) {
		t.Fatalf("expected drmProtected:false preserved, got %s", string(b))
	}

	raw := `{"found":true,"record":{"tconst":"tt2543164","rating":7.9,"votes":750000}}`
	var res IMDbLookupResult
	if err := json.Unmarshal([]byte(raw), &res); err != nil {
		t.Fatalf("unmarshal IMDbLookupResult: %v", err)
	}
	if !res.Found || res.Record == nil || res.Record.Rating != 7.9 || res.Record.Votes != 750000 {
		t.Fatalf("unexpected IMDbLookupResult: %+v", res)
	}
}

func TestWave2BufFreePartsNewOpsAndConcurrentDispatch(t *testing.T) {
	libPath := ResolveLibraryPath()
	if libPath == "" {
		t.Skip("libscena_core.so not built yet")
	}
	k, err := Open(libPath, `{"platform":"linux"}`)
	if err != nil {
		t.Fatalf("Open(%s): %v", libPath, err)
	}
	defer k.Close()

	if !k.HasBufFreeParts() {
		t.Fatalf("expected spina_buf_free_parts symbol resolved in %s", libPath)
	}

	ord, err := k.CompareSemver("v0.2.0-beta", "0.2.0")
	if err != nil || ord != -1 {
		t.Fatalf("CompareSemver(beta, release) = (%d, %v), want (-1, nil)", ord, err)
	}
	if ord, err := k.CompareSemver("v1.2.0", "1.1.9+build.1"); err != nil || ord != 1 {
		t.Fatalf("CompareSemver(1.2.0, 1.1.9) = (%d, %v), want (1, nil)", ord, err)
	}

	okURL, err := k.ValidateReleaseURL("https://github.com/xiaolai/scena/releases/tag/v0.2.1")
	if err != nil || !okURL.Valid || okURL.NormalizedURL == "" {
		t.Fatalf("ValidateReleaseURL(valid) = (%+v, %v)", okURL, err)
	}
	badURL, err := k.ValidateReleaseURL("https://github.com/xiaolai/scena/releases/../evil")
	if err != nil || badURL.Valid || badURL.Reason == "" {
		t.Fatalf("ValidateReleaseURL(bad) = (%+v, %v)", badURL, err)
	}

	bw, err := k.EstimateBandwidthBps(BandwidthEstimateRequest{
		PreviousBps:           1_000_000,
		ElapsedSeconds:        10,
		HalfLifeSeconds:       10,
		SampleBytes:           375_000,
		SampleDurationSeconds: 1,
	})
	if err != nil || math.Abs(bw.Alpha-0.5) > 1e-9 || math.Abs(bw.EstimatedBps-2_000_000) > 1.0 {
		t.Fatalf("EstimateBandwidthBps = (%+v, %v), want alpha=0.5 est=2000000", bw, err)
	}

	rec1, err := k.RecordBandwidthSample(BandwidthRecordSampleRequest{
		NewSample: BandwidthSample{
			Bytes:                 125_000,
			DurationSeconds:       1.0,
			TimestampEpochSeconds: 100.0,
		},
		MaxSamples:      2,
		HalfLifeSeconds: 10.0,
	})
	if err != nil || rec1.SampleCount != 1 || math.Abs(rec1.EWMABps-1_000_000) > 1.0 {
		t.Fatalf("RecordBandwidthSample(1) = (%+v, %v), want count=1 ewma=1000000", rec1, err)
	}
	rec2, err := k.RecordBandwidthSample(BandwidthRecordSampleRequest{
		Samples: rec1.Samples,
		NewSample: BandwidthSample{
			Bytes:                 375_000,
			DurationSeconds:       1.0,
			TimestampEpochSeconds: 110.0,
		},
		MaxSamples:      2,
		HalfLifeSeconds: 10.0,
	})
	if err != nil || rec2.SampleCount != 2 || math.Abs(rec2.EWMABps-2_000_000) > 1.0 {
		t.Fatalf("RecordBandwidthSample(2) = (%+v, %v), want count=2 ewma=2000000", rec2, err)
	}

	// Verify concurrent Dispatch calls succeed safely under sync.RWMutex RLock.
	var wg sync.WaitGroup
	errCh := make(chan error, 8)
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			for j := 0; j < 20; j++ {
				if _, dErr := k.CompareSemver("0.2.0", "0.2.1"); dErr != nil {
					errCh <- dErr
					return
				}
			}
			_ = idx
		}(i)
	}
	wg.Wait()
	close(errCh)
	for e := range errCh {
		t.Fatalf("concurrent Dispatch failed: %v", e)
	}
}

func TestWindowFitABIRoundTrip(t *testing.T) {
	libPath := ResolveLibraryPath()
	if libPath == "" {
		t.Skip("libscena_core.so not built yet")
	}
	k, err := Open(libPath, `{"platform":"linux"}`)
	if err != nil {
		t.Fatalf("Open(%s): %v", libPath, err)
	}
	defer k.Close()

	fitResp, err := k.FitVideoAspect(FitVideoAspectRequest{
		VideoDW:           1920,
		VideoDH:           1080,
		CurrentWindowRect: WindowRect{X: 0, Y: 0, Width: 900, Height: 900},
		ChromeInsets:      WindowInsets{Left: 220, Top: 44},
		OSBorderInsets:    WindowSize{Width: 0, Height: 0},
		WorkAreaRect:      WindowRect{X: 0, Y: 0, Width: 1920, Height: 1080},
		MinStageSize:      WindowSize{Width: 380, Height: 240},
		SizingPolicy:      SizingPolicyPreserveArea,
	})
	if err != nil {
		t.Fatalf("FitVideoAspect: %v", err)
	}
	if !fitResp.ShouldResize || fitResp.Reason != "fitted" {
		t.Fatalf("unexpected FitVideoAspect response: %+v", fitResp)
	}
	gotRatio := fitResp.TargetStageSize.Width / fitResp.TargetStageSize.Height
	if math.Abs(gotRatio-(16.0/9.0)) > 0.02 {
		t.Fatalf("expected ~16:9 stage ratio, got %.4f (%+v)", gotRatio, fitResp.TargetStageSize)
	}

	conResp, err := k.ConstrainResize(ConstrainResizeRequest{
		ProposedWindowRect: WindowRect{X: 200, Y: 100, Width: 1200, Height: 500},
		DraggedEdge:        DraggedEdgeRight,
		EffectiveRatio:     16.0 / 9.0,
		ChromeInsets:       WindowInsets{Left: 220, Top: 44},
		OSBorderInsets:     WindowSize{Width: 0, Height: 0},
		WorkAreaRect:       WindowRect{X: 0, Y: 0, Width: 1920, Height: 1080},
		MinStageSize:       WindowSize{Width: 380, Height: 240},
	})
	if err != nil {
		t.Fatalf("ConstrainResize: %v", err)
	}
	cRatio := conResp.StageSize.Width / conResp.StageSize.Height
	if math.Abs(cRatio-(16.0/9.0)) > 0.02 {
		t.Fatalf("expected constrained ~16:9 stage ratio, got %.4f (%+v)", cRatio, conResp.StageSize)
	}
	if math.Abs(conResp.ConstrainedWindowRect.Width-(conResp.StageSize.Width+220)) > 0.5 {
		t.Fatalf("expected chrome inset preserved in width, got %+v", conResp)
	}
}
