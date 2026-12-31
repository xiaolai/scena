package state

import (
	"context"
	"crypto/x509"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
)

func TestParseMediaIdentityJSONLDMovieAndTVEpisode(t *testing.T) {
	ch := models.ChannelInfo{
		Slug:     "netflix",
		Category: "international",
		Section:  models.SectionWatching,
		Descriptor: coreabi.WebChannelDescriptor{
			ID:              NetflixPluginID,
			Name:            "Netflix",
			HistoryPatterns: []string{"/watch/"},
		},
	}

	moviePayload := `{
		"href": "https://www.netflix.com/watch/812345",
		"jsonLDBlocks": ["{\"@type\":\"Movie\",\"name\":\"Arrival (2016) - Netflix\",\"datePublished\":\"2016-11-11\",\"sameAs\":[\"https://www.imdb.com/title/tt2543164/\",\"https://movie.douban.com/subject/21324900/\"]}"],
		"domWatchProviders": [
			{"name":"Netflix","offer":"subscription","href":"https://www.netflix.com/watch/812345"},
			{"name":"Add to Watchlist","offer":"free","href":"https://www.imdb.com/watchlist"}
		]
	}`
	got := ParseMediaIdentityJSON(moviePayload, ch, "https://www.netflix.com/watch/812345")
	if got == nil {
		t.Fatal("expected movie identity, got nil")
	}
	if got.Kind != "movie" || got.Title != "Arrival" || got.Year == nil || *got.Year != 2016 {
		t.Fatalf("unexpected movie identity: %+v", got)
	}
	if got.IMDbID != "tt2543164" || got.DoubanID != "21324900" {
		t.Fatalf("unexpected external IDs: imdb=%q douban=%q", got.IMDbID, got.DoubanID)
	}
	if len(got.WatchProviders) != 1 || got.WatchProviders[0].Name != "Netflix" {
		t.Fatalf("expected denied watchlist provider filtered out, got %+v", got.WatchProviders)
	}

	tvPayload := `{
		"href": "https://www.imdb.com/title/tt11280740/",
		"jsonLDBlocks": ["{\"@type\":\"TVEpisode\",\"name\":\"Good News About Hell\",\"partOfSeries\":{\"@type\":\"TVSeries\",\"name\":\"Severance\",\"startDate\":\"2022\",\"sameAs\":\"https://www.imdb.com/title/tt11280740/\"}}"]
	}`
	tvGot := ParseMediaIdentityJSON(tvPayload, ch, "https://www.imdb.com/title/tt11280740/")
	if tvGot == nil || tvGot.Kind != "tv" || tvGot.Title != "Severance" || tvGot.Year == nil || *tvGot.Year != 2022 {
		t.Fatalf("unexpected tv identity: %+v", tvGot)
	}
}

func TestParseMediaIdentityRejectsBrowseAndMusic(t *testing.T) {
	ch := models.ChannelInfo{
		Slug:     "netflix",
		Category: "international",
		Section:  models.SectionWatching,
		Descriptor: coreabi.WebChannelDescriptor{
			ID:              NetflixPluginID,
			Name:            "Netflix",
			HistoryPatterns: []string{"/watch/"},
		},
	}
	browse := `{"href":"https://www.netflix.com/browse","ogTitle":"Home - Netflix","documentTitle":"Home - Netflix"}`
	if got := ParseMediaIdentityJSON(browse, ch, "https://www.netflix.com/browse"); got != nil {
		t.Fatalf("expected browse page rejected, got %+v", got)
	}
	music := ch
	music.Section = models.SectionListening
	if got := ParseMediaIdentityJSON(`{"href":"https://www.netflix.com/watch/1","jsonLDBlocks":["{\"@type\":\"Movie\",\"name\":\"X\"}"]}`, music, "https://www.netflix.com/watch/1"); got != nil {
		t.Fatalf("expected listening channel rejected, got %+v", got)
	}
}

func TestShouldWeeklyRefreshIMDb(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	if ShouldWeeklyRefreshIMDb(false, 0, now) {
		t.Fatal("should not refresh when disabled")
	}
	if !ShouldWeeklyRefreshIMDb(true, 0, now) {
		t.Fatal("should refresh when never synced")
	}
	if ShouldWeeklyRefreshIMDb(true, now.Add(-6*24*time.Hour).Unix(), now) {
		t.Fatal("should not refresh before 7 days")
	}
	if !ShouldWeeklyRefreshIMDb(true, now.Add(-8*24*time.Hour).Unix(), now) {
		t.Fatal("should refresh after 7 days")
	}
}

func TestMatchProviderToChannelAndAvailableOn(t *testing.T) {
	cat := &ChannelCatalog{
		Channels: []models.ChannelInfo{
			{Slug: "netflix", Section: models.SectionWatching, Descriptor: buildNetflixDescriptor()},
			{Slug: "primevideo", Section: models.SectionWatching, Descriptor: buildPrimeVideoDescriptor()},
		},
	}
	sym, slug, _, ok := MatchProviderToChannel("Amazon Prime Video", cat, func(string) bool { return true })
	if sym != "primevideo" || slug != "primevideo" || !ok {
		t.Fatalf("expected primevideo route, got sym=%q slug=%q ok=%v", sym, slug, ok)
	}
	_, _, _, hidden := MatchProviderToChannel("Netflix", cat, func(string) bool { return false })
	if hidden {
		t.Fatal("hidden/disabled channel must NOT report opensInScena=true")
	}
	merged := BuildAvailableOnProviders(
		"/media/arrival.mkv",
		[]AvailableOnProvider{{Name: "Netflix", Offer: "subscription", SymbolSlug: "netflix", ChannelSlug: "netflix", OpensInScena: true}},
		[]WebChannelWatchProvider{
			{Name: "Netflix", Offer: "subscription", Href: "https://www.netflix.com/title/1"},
			{Name: "Hulu", Offer: "subscription", Href: "https://www.hulu.com/movie/1"},
		},
		cat,
		func(string) bool { return true },
	)
	if len(merged) != 3 {
		t.Fatalf("expected 3 deduplicated providers (local, netflix, hulu), got %+v", merged)
	}
	if merged[0].Offer != "local" || merged[1].Name != "Netflix" || merged[2].Name != "Hulu" {
		t.Fatalf("unexpected provider order: %+v", merged)
	}
}

func TestDoubanCircuitBreakerTripsOnCaptcha(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("<html><title>登录</title>sec.douban.com captcha</html>"))
	}))
	defer srv.Close()

	cfgDir := t.TempDir()
	dataDir := t.TempDir()
	prefs := NewPreferencesStore(cfgDir, dataDir)
	_ = prefs.Update(func(p *models.Preferences) {
		p.DoubanEnabled = true
		p.DoubanEndpoint = srv.URL + "/j/subject_suggest"
	})
	svc := NewRatingsService(nil, prefs, "")
	svc.SetHTTPClient(srv.Client())

	_, _, _, blocked, searchURL := svc.LookupDouban(context.Background(), "Arrival", "", nil)
	if !blocked {
		t.Fatal("expected Douban CAPTCHA page to trip circuit breaker")
	}
	if !strings.Contains(searchURL, "search.douban.com") {
		t.Fatalf("expected guaranteed search.douban.com fallback, got %q", searchURL)
	}
	if until := prefs.Snapshot().DoubanBreakerUntilUnix; until <= time.Now().Add(5*time.Hour).Unix() {
		t.Fatalf("expected 6h circuit breaker persisted, got until=%d", until)
	}
}

func TestDoubanTokenOriginBinding(t *testing.T) {
	var seenAuth atomic.Value
	seenAuth.Store("")
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenAuth.Store(r.Header.Get("Authorization"))
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`[]`))
	}))
	defer srv.Close()

	ep := srv.URL + "/j/subject_suggest"
	if ShouldSendDoubanToken(DoubanDefaultSuggestURL, "tok", EndpointOrigin(ep)) {
		t.Fatal("must NOT send custom endpoint token to default movie.douban.com")
	}
	if ShouldSendDoubanToken(ep, "tok", "") {
		t.Fatal("must NOT send token without bound origin")
	}
	if !ShouldSendDoubanToken(ep, "tok", EndpointOrigin(ep)) {
		t.Fatal("expected token allowed when endpoint origin matches bound origin")
	}

	prefs := NewPreferencesStore(t.TempDir(), t.TempDir())
	_ = prefs.Update(func(p *models.Preferences) {
		p.DoubanEnabled = true
		p.DoubanEndpoint = ep
		p.DoubanToken = "secret-token"
		p.DoubanTokenOrigin = "https://other.example.com"
	})
	svc := NewRatingsService(nil, prefs, "")
	svc.SetHTTPClient(srv.Client())
	svc.LookupDouban(context.Background(), "Dune", "", nil)
	if got := seenAuth.Load().(string); got != "" {
		t.Fatalf("expected mismatched-origin token suppressed, got %q", got)
	}

	_ = prefs.Update(func(p *models.Preferences) {
		p.DoubanTokenOrigin = EndpointOrigin(ep)
	})
	svc2 := NewRatingsService(nil, prefs, "")
	svc2.SetHTTPClient(srv.Client())
	svc2.LookupDouban(context.Background(), "Arrival", "", nil)
	if got := seenAuth.Load().(string); got != "Bearer secret-token" {
		t.Fatalf("expected bound-origin Bearer token sent, got %q", got)
	}
}

func TestDoubanTokenNotLeakedOnCrossOriginOrSubdomainRedirect(t *testing.T) {
	var targetAuth atomic.Value
	targetAuth.Store("")
	targetSrv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		targetAuth.Store(r.Header.Get("Authorization"))
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`[]`))
	}))
	defer targetSrv.Close()

	var redirectTo string
	originSrv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/same" {
			targetAuth.Store(r.Header.Get("Authorization"))
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`[]`))
			return
		}
		http.Redirect(w, r, redirectTo, http.StatusFound)
	}))
	defer originSrv.Close()

	pool := x509.NewCertPool()
	pool.AddCert(originSrv.Certificate())
	pool.AddCert(targetSrv.Certificate())
	tr := originSrv.Client().Transport.(*http.Transport).Clone()
	tr.TLSClientConfig.RootCAs = pool
	sharedClient := &http.Client{Transport: tr, Timeout: 5 * time.Second}

	ep := originSrv.URL + "/j/subject_suggest"
	prefs := NewPreferencesStore(t.TempDir(), t.TempDir())
	_ = prefs.Update(func(p *models.Preferences) {
		p.DoubanEnabled = true
		p.DoubanEndpoint = ep
		p.DoubanToken = "secret-token"
		p.DoubanTokenOrigin = EndpointOrigin(ep)
	})

	// 1. Same-origin redirect preserves Authorization.
	redirectTo = originSrv.URL + "/same"
	svc := NewRatingsService(nil, prefs, "")
	svc.SetHTTPClient(sharedClient)
	svc.LookupDouban(context.Background(), "SameOrigin", "", nil)
	if got := targetAuth.Load().(string); got != "Bearer secret-token" {
		t.Fatalf("expected same-origin redirect to keep Bearer token, got %q", got)
	}

	// 2. Cross-origin (different port) redirect strips Authorization.
	targetAuth.Store("SENTINEL")
	redirectTo = targetSrv.URL + "/land"
	svc2 := NewRatingsService(nil, prefs, "")
	svc2.SetHTTPClient(sharedClient)
	svc2.LookupDouban(context.Background(), "CrossOrigin", "", nil)
	if got := targetAuth.Load().(string); got != "" {
		t.Fatalf("expected cross-origin redirect to strip Authorization, got %q", got)
	}

	// 3. Subdomain redirect off the bound origin strips Authorization (and bounce back stays stripped).
	rc := doubanRedirectClient(&http.Client{}, "https://douban.example")
	prevReq, _ := http.NewRequest(http.MethodGet, "https://douban.example/j/subject_suggest", nil)
	subReq, _ := http.NewRequest(http.MethodGet, "https://sub.douban.example/j/subject_suggest", nil)
	subReq.Header.Set("Authorization", "Bearer secret-token")
	if err := rc.CheckRedirect(subReq, []*http.Request{prevReq}); err != nil {
		t.Fatalf("unexpected subdomain redirect error: %v", err)
	}
	if got := subReq.Header.Get("Authorization"); got != "" {
		t.Fatalf("expected subdomain redirect to strip Authorization, got %q", got)
	}
	bounceReq, _ := http.NewRequest(http.MethodGet, "https://douban.example/final", nil)
	bounceReq.Header.Set("Authorization", "Bearer secret-token")
	if err := rc.CheckRedirect(bounceReq, []*http.Request{prevReq, subReq}); err != nil {
		t.Fatalf("unexpected bounce redirect error: %v", err)
	}
	if got := bounceReq.Header.Get("Authorization"); got != "" {
		t.Fatalf("expected bounce redirect through foreign subdomain to strip Authorization, got %q", got)
	}
}

func TestDoubanConcurrentAdmissionRespectsBreaker(t *testing.T) {
	var hits atomic.Int32
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		time.Sleep(40 * time.Millisecond)
		w.WriteHeader(http.StatusTooManyRequests)
	}))
	defer srv.Close()

	prefs := NewPreferencesStore(t.TempDir(), t.TempDir())
	_ = prefs.Update(func(p *models.Preferences) {
		p.DoubanEnabled = true
		p.DoubanEndpoint = srv.URL + "/j/subject_suggest"
	})
	svc := NewRatingsService(nil, prefs, "")
	svc.SetHTTPClient(srv.Client())

	var wg sync.WaitGroup
	var blockedCount atomic.Int32
	for i := 0; i < 3; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			_, _, _, blocked, _ := svc.LookupDouban(context.Background(), "Title", "", &idx)
			if blocked {
				blockedCount.Add(1)
			}
		}(2020 + i)
	}
	wg.Wait()
	if got := hits.Load(); got != 1 {
		t.Fatalf("expected exactly 1 HTTP request before breaker tripped, got %d", got)
	}
	if got := blockedCount.Load(); got != 3 {
		t.Fatalf("expected all 3 concurrent callers blocked, got %d", got)
	}
}

func TestResolveProviderRoutesRecomputesVisibility(t *testing.T) {
	cat := &ChannelCatalog{
		Channels: []models.ChannelInfo{
			{Slug: "netflix", Section: models.SectionWatching, Descriptor: buildNetflixDescriptor()},
		},
	}
	cached := []AvailableOnProvider{
		{Name: "Netflix", Offer: "subscription", SymbolSlug: "netflix", ChannelSlug: "netflix", OpensInScena: true},
		{Name: "Local Media", Offer: "local", URL: "/media/x.mkv", OpensInScena: true},
	}
	hidden := ResolveProviderRoutes(cached, cat, func(string) bool { return false })
	if hidden[0].OpensInScena {
		t.Fatal("expected disabled/hidden channel route recomputed to OpensInScena=false")
	}
	if !hidden[1].OpensInScena {
		t.Fatal("expected local media route preserved")
	}
}

func TestPreferencesVolumeRange200Percent(t *testing.T) {
	cfgDir := t.TempDir()
	dataDir := t.TempDir()
	store := NewPreferencesStore(cfgDir, dataDir)
	if err := store.Update(func(p *models.Preferences) { p.Volume = 2.0 }); err != nil {
		t.Fatalf("Update volume=2.0: %v", err)
	}
	reloaded := NewPreferencesStore(cfgDir, dataDir)
	if got := reloaded.Snapshot().Volume; got != 2.0 {
		t.Fatalf("expected persisted Volume 2.0, got %v", got)
	}
	if err := reloaded.Update(func(p *models.Preferences) { p.Volume = 2.5 }); err != nil {
		t.Fatalf("Update volume=2.5: %v", err)
	}
	clamped := NewPreferencesStore(cfgDir, dataDir)
	if got := clamped.Snapshot().Volume; got != 2.0 {
		t.Fatalf("expected invalid Volume 2.5 clamped to 2.0, got %v", got)
	}
}
