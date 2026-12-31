package state

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
)

const (
	IMDbDatasetURL             = "https://datasets.imdbws.com/title.ratings.tsv.gz"
	IMDbWeeklyRefreshInterval  = 7 * 24 * time.Hour
	IMDbMaxCompressedBytes     = 64 * 1024 * 1024
	IMDbDefaultMinRows         = 10000
	DoubanDefaultSuggestURL    = "https://movie.douban.com/j/subject_suggest"
	DoubanBreakerDuration      = 6 * time.Hour
	DoubanHitCacheTTLSeconds   = 30 * 24 * 3600
	DoubanMissCacheTTLSeconds  = 24 * 3600
	TMDBProvidersCacheTTLSec   = 7 * 24 * 3600
	MaxMediaIdentityJSONBytes  = 64 * 1024
	MaxMediaIdentityBlockBytes = 16 * 1024
	MaxMediaIdentityBlocks     = 8
)

var doubanCaptchaMarkers = []string{
	"sec.douban.com",
	"captcha",
	"异常请求",
	"<title>登录</title>",
}

var (
	reTrailingYear = regexp.MustCompile(`^(.*?)\s*\(((?:18|19|20)\d{2})\)\s*$`)
	reIMDbID       = regexp.MustCompile(`^tt\d{5,12}$`)
	reDoubanID     = regexp.MustCompile(`^\d{5,12}$`)
)

// WebChannelWatchProvider represents a watch provider link extracted from DOM metadata.
type WebChannelWatchProvider struct {
	Name  string `json:"name"`
	Offer string `json:"offer"` // subscription | free | rent | buy
	Href  string `json:"href,omitempty"`
}

// WebChannelMediaIdentity is the parsed identity of the active title on a WebChannel page.
type WebChannelMediaIdentity struct {
	Kind           string                    `json:"kind"` // movie | tv
	Title          string                    `json:"title"`
	OriginalTitle  string                    `json:"originalTitle,omitempty"`
	ShowTitle      string                    `json:"showTitle,omitempty"`
	Year           *int                      `json:"year,omitempty"`
	IMDbID         string                    `json:"imdbID,omitempty"`
	DoubanID       string                    `json:"doubanID,omitempty"`
	CanonicalURL   string                    `json:"canonicalURL"`
	IsCNChannel    bool                      `json:"isCNChannel"`
	Source         string                    `json:"source"` // json-ld | og | title
	WatchProviders []WebChannelWatchProvider `json:"watchProviders,omitempty"`
}

// AvailableOnProvider represents a single actionable streaming/local availability chip.
type AvailableOnProvider struct {
	Name         string `json:"name"`
	Offer        string `json:"offer"` // local | subscription | free | rent | buy
	SymbolSlug   string `json:"symbolSlug,omitempty"`
	ChannelSlug  string `json:"channelSlug,omitempty"`
	PluginID     string `json:"pluginID,omitempty"`
	URL          string `json:"url,omitempty"`
	OpensInScena bool   `json:"opensInScena"`
}

// TitleRatingsResult holds enriched ratings, metadata, and availability for a movie/TV title.
type TitleRatingsResult struct {
	Title           string                `json:"title"`
	Year            *int                  `json:"year,omitempty"`
	Kind            string                `json:"kind,omitempty"`
	IMDbID          string                `json:"imdbID,omitempty"`
	IMDbScore       *float64              `json:"imdbScore,omitempty"`
	IMDbVotes       *int                  `json:"imdbVotes,omitempty"`
	DoubanID        string                `json:"doubanID,omitempty"`
	DoubanScore     *float64              `json:"doubanScore,omitempty"`
	DoubanVotes     *int                  `json:"doubanVotes,omitempty"`
	DoubanBlocked   bool                  `json:"doubanBlocked,omitempty"`
	DoubanSearchURL string                `json:"doubanSearchURL,omitempty"`
	TMDBID          *int                  `json:"tmdbID,omitempty"`
	PosterURL       string                `json:"posterURL,omitempty"`
	Overview        string                `json:"overview,omitempty"`
	Providers       []AvailableOnProvider `json:"providers,omitempty"`
	Attribution     string                `json:"attribution,omitempty"`
	Region          string                `json:"region,omitempty"`
}

// RatingsService coordinates local IMDb SQLite, optional TMDb API, and opt-in polite Douban lookup.
type RatingsService struct {
	kernel             *coreabi.Kernel
	prefs              *PreferencesStore
	secrets            *SecretStore
	cacheHandle        string
	imdbSuggestBaseURL string
	httpClient         *http.Client

	mu               sync.Mutex
	doubanMu         sync.Mutex
	lastDoubanCallAt time.Time
}

func NewRatingsService(kernel *coreabi.Kernel, prefs *PreferencesStore, cacheHandle string) *RatingsService {
	return &RatingsService{
		kernel:      kernel,
		prefs:       prefs,
		cacheHandle: cacheHandle,
		httpClient: &http.Client{
			Timeout: 10 * time.Second,
			CheckRedirect: func(req *http.Request, via []*http.Request) error {
				if len(via) >= 4 || !strings.EqualFold(req.URL.Scheme, "https") {
					return http.ErrUseLastResponse
				}
				return nil
			},
		},
	}
}

func (s *RatingsService) SetCacheHandle(h string) {
	s.mu.Lock()
	s.cacheHandle = h
	s.mu.Unlock()
}

// SetHTTPClient overrides the HTTP client (primarily for deterministic unit tests).
func (s *RatingsService) SetHTTPClient(c *http.Client) {
	if c != nil {
		s.mu.Lock()
		s.httpClient = c
		s.mu.Unlock()
	}
}

// doubanRedirectClient returns a shallow client copy that strips Authorization if any redirect leaves boundTokenOrigin.
func doubanRedirectClient(base *http.Client, boundTokenOrigin string) *http.Client {
	cp := *base
	origCheck := base.CheckRedirect
	cp.CheckRedirect = func(req *http.Request, via []*http.Request) error {
		if len(via) >= 4 || !strings.EqualFold(req.URL.Scheme, "https") {
			return http.ErrUseLastResponse
		}
		if origCheck != nil {
			if err := origCheck(req, via); err != nil {
				return err
			}
		}
		crossOrigin := boundTokenOrigin == "" || EndpointOrigin(req.URL.String()) != boundTokenOrigin
		if !crossOrigin {
			for _, prev := range via {
				if EndpointOrigin(prev.URL.String()) != boundTokenOrigin {
					crossOrigin = true
					break
				}
			}
		}
		if crossOrigin {
			req.Header.Del("Authorization")
		}
		return nil
	}
	return &cp
}

func (s *RatingsService) client() *http.Client {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.httpClient
}

// SetSecretStore wires optional OS keyring secret retrieval (falling back to preferences.json).
func (s *RatingsService) SetSecretStore(store *SecretStore) {
	s.mu.Lock()
	s.secrets = store
	s.mu.Unlock()
}

// EffectiveTMDBKey prefers SecretStore (keyring -> Preferences) and falls back to TMDB_API_KEY env var.
func (s *RatingsService) EffectiveTMDBKey() string {
	s.mu.Lock()
	sec := s.secrets
	s.mu.Unlock()
	if sec != nil {
		if k := sec.Get(SecretKeyTMDBAPIKey); k != "" {
			return k
		}
	} else if s.prefs != nil {
		if k := strings.TrimSpace(s.prefs.Snapshot().TMDBAPIKey); k != "" {
			return k
		}
	}
	return strings.TrimSpace(os.Getenv("TMDB_API_KEY"))
}

func (s *RatingsService) effectiveDoubanToken(snap models.Preferences) string {
	s.mu.Lock()
	sec := s.secrets
	s.mu.Unlock()
	if sec != nil {
		if tok := sec.Get(SecretKeyDoubanToken); tok != "" {
			return tok
		}
	}
	return strings.TrimSpace(snap.DoubanToken)
}

// ShouldWeeklyRefreshIMDb reports whether an automatic IMDb dataset refresh is due.
func ShouldWeeklyRefreshIMDb(autoRefresh bool, lastSyncUnix int64, now time.Time) bool {
	if !autoRefresh {
		return false
	}
	if k := coreabi.Shared(); k != nil {
		payload := map[string]any{
			"action":   "weekly_refresh_due",
			"exists":   lastSyncUnix > 0,
			"nowEpoch": now.Unix(),
		}
		if lastSyncUnix > 0 {
			payload["lastCheckedIso"] = time.Unix(lastSyncUnix, 0).UTC().Format(time.RFC3339)
		}
		var resp struct {
			Due bool `json:"due"`
		}
		if err := k.Dispatch("ratings_match.score_candidates", payload, &resp); err == nil {
			return resp.Due
		}
	}
	if lastSyncUnix <= 0 {
		return true
	}
	return now.Sub(time.Unix(lastSyncUnix, 0)) >= IMDbWeeklyRefreshInterval
}

// ValidatedHTTPSURL enforces https:// URLs with non-empty host.
func ValidatedHTTPSURL(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	u, err := url.Parse(raw)
	if err != nil || !strings.EqualFold(u.Scheme, "https") || u.Host == "" {
		return ""
	}
	return u.String()
}

// EndpointOrigin returns the canonical lowercase "https://host[:port]" origin of a valid HTTPS URL.
func EndpointOrigin(raw string) string {
	valid := ValidatedHTTPSURL(raw)
	if valid == "" {
		return ""
	}
	u, err := url.Parse(valid)
	if err != nil {
		return ""
	}
	return strings.ToLower(u.Scheme) + "://" + strings.ToLower(u.Host)
}

// ShouldSendDoubanToken permits sending a Bearer token only when bound to the exact validated endpoint origin.
func ShouldSendDoubanToken(endpointURL, token, tokenOrigin string) bool {
	if strings.TrimSpace(token) == "" {
		return false
	}
	epOrigin := EndpointOrigin(endpointURL)
	boundOrigin := EndpointOrigin(tokenOrigin)
	if epOrigin == "" || boundOrigin == "" {
		return false
	}
	return epOrigin == boundOrigin
}

// DoubanSearchURL constructs a guaranteed 1-click Douban subject search fallback URL.
func DoubanSearchURL(title, originalTitle string) string {
	q := strings.TrimSpace(title)
	if q == "" {
		q = strings.TrimSpace(originalTitle)
	}
	if q == "" {
		return "https://search.douban.com/movie/subject_search"
	}
	return "https://search.douban.com/movie/subject_search?search_text=" + url.QueryEscape(q)
}

// IMDbTitleURL returns the canonical IMDb title page URL for a validated tconst.
func IMDbTitleURL(tconst string) string {
	id := strings.ToLower(strings.TrimSpace(tconst))
	if reIMDbID.MatchString(id) {
		return "https://www.imdb.com/title/" + id + "/"
	}
	return ""
}

// IMDbSearchURL constructs a search URL for IMDb routing when no tconst is known yet.
func IMDbSearchURL(title string) string {
	q := strings.TrimSpace(title)
	if q == "" {
		return "https://www.imdb.com/"
	}
	return "https://www.imdb.com/find/?q=" + url.QueryEscape(q)
}

// DownloadAndImportIMDb streams title.ratings.tsv.gz into a bounded temp file and imports it via Rust core.
func (s *RatingsService) DownloadAndImportIMDb(ctx context.Context, dbPath, datasetURL string) (int, error) {
	if s.kernel == nil {
		return 0, errors.New("Rust core unavailable — cannot import IMDb ratings")
	}
	if strings.TrimSpace(datasetURL) == "" {
		datasetURL = IMDbDatasetURL
	}
	safeURL := ValidatedHTTPSURL(datasetURL)
	if safeURL == "" {
		return 0, errors.New("IMDb dataset URL must use https://")
	}
	if dbPath == "" && s.prefs != nil {
		dbPath = s.prefs.Snapshot().ImdbDatabasePath
	}
	if err := os.MkdirAll(filepath.Dir(dbPath), 0o700); err != nil {
		return 0, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, safeURL, nil)
	if err != nil {
		return 0, err
	}
	req.Header.Set("User-Agent", "Scena/1.0 (Linux)")
	hc := &http.Client{
		Timeout: 120 * time.Second,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 4 || !strings.EqualFold(req.URL.Scheme, "https") {
				return http.ErrUseLastResponse
			}
			return nil
		},
	}
	resp, err := hc.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return 0, fmt.Errorf("IMDb dataset HTTP %d", resp.StatusCode)
	}
	tmp, err := os.CreateTemp(filepath.Dir(dbPath), ".imdb-*.tsv.gz")
	if err != nil {
		return 0, err
	}
	tmpPath := tmp.Name()
	defer os.Remove(tmpPath)
	written, err := io.Copy(tmp, io.LimitReader(resp.Body, IMDbMaxCompressedBytes+1))
	_ = tmp.Close()
	if err != nil {
		return 0, err
	}
	if written > IMDbMaxCompressedBytes {
		return 0, errors.New("IMDb dataset exceeds 64MB limit")
	}
	res, err := s.kernel.ImportIMDbGzip(tmpPath, dbPath, IMDbDefaultMinRows)
	if err != nil {
		return 0, err
	}
	s.UpdateIMDbLastChecked(dbPath, time.Now())
	if s.prefs != nil {
		_ = s.prefs.Update(func(p *models.Preferences) {
			p.ImdbDatabasePath = dbPath
			p.IMDbLastSyncUnix = time.Now().Unix()
		})
	}
	return int(res.RowCount), nil
}

// providerRouteRule maps a streaming brand name to its Scena symbol SVG slug and plugin ID.
type providerRouteRule struct {
	Match      []string
	SymbolSlug string
	PluginID   string
}

var providerRoutingTable = []providerRouteRule{
	{Match: []string{"netflix"}, SymbolSlug: "netflix", PluginID: NetflixPluginID},
	{Match: []string{"amazon prime video", "prime video", "amazon video"}, SymbolSlug: "primevideo", PluginID: PrimeVideoPluginID},
	{Match: []string{"apple tv+", "apple tv"}, SymbolSlug: "appletv", PluginID: "com.scenaplayer.plugin.appletv"},
	{Match: []string{"disney+", "disney plus"}, SymbolSlug: "disneyplus", PluginID: "com.scenaplayer.plugin.disneyplus"},
	{Match: []string{"max", "hbo max"}, SymbolSlug: "max", PluginID: "com.scenaplayer.plugin.max"},
	{Match: []string{"hulu"}, SymbolSlug: "hulu", PluginID: "com.scenaplayer.plugin.hulu"},
	{Match: []string{"paramount+", "paramount plus"}, SymbolSlug: "paramountplus", PluginID: "com.scenaplayer.plugin.paramountplus"},
	{Match: []string{"crunchyroll"}, SymbolSlug: "crunchyroll", PluginID: "com.scenaplayer.plugin.crunchyroll"},
	{Match: []string{"youtube"}, SymbolSlug: "youtube", PluginID: "com.scenaplayer.plugin.youtube"},
	{Match: []string{"bilibili", "哔哩哔哩"}, SymbolSlug: "bilibili", PluginID: "com.scenaplayer.plugin.bilibili"},
	{Match: []string{"iqiyi", "爱奇艺"}, SymbolSlug: "iqiyi", PluginID: "com.scenaplayer.plugin.iqiyi"},
	{Match: []string{"tencent video", "wetv", "腾讯视频"}, SymbolSlug: "tencent-video", PluginID: "com.scenaplayer.plugin.tencentvideo"},
	{Match: []string{"youku", "优酷"}, SymbolSlug: "youku", PluginID: "com.scenaplayer.plugin.youku"},
	{Match: []string{"mango tv", "mgtv", "芒果tv"}, SymbolSlug: "mgtv", PluginID: "com.scenaplayer.plugin.mgtv"},
	{Match: []string{"migu", "咪咕"}, SymbolSlug: "migu", PluginID: "com.scenaplayer.plugin.migu"},
}

// MatchProviderToChannel resolves a provider name into symbol slug and visible Scena channel route.
func MatchProviderToChannel(name string, catalog *ChannelCatalog, isVisible func(string) bool) (symbolSlug, channelSlug, pluginID string, opensInScena bool) {
	low := strings.ToLower(strings.TrimSpace(name))
	for _, rule := range providerRoutingTable {
		for _, m := range rule.Match {
			if low == m || (len(m) >= 5 && strings.Contains(low, m)) {
				symbolSlug = rule.SymbolSlug
				pluginID = rule.PluginID
				if catalog != nil {
					if ch := catalog.FindByPluginID(rule.PluginID); ch != nil {
						channelSlug = ch.Slug
						if isVisible == nil || isVisible(ch.PluginID()) {
							opensInScena = true
						}
					}
				}
				return symbolSlug, channelSlug, pluginID, opensInScena
			}
		}
	}
	return "", "", "", false
}

// ResolveProviderRoutes recomputes Scena channel routing against current catalog & visibility state.
func ResolveProviderRoutes(providers []AvailableOnProvider, catalog *ChannelCatalog, isVisible func(string) bool) []AvailableOnProvider {
	out := make([]AvailableOnProvider, len(providers))
	for i, p := range providers {
		if p.Offer == "local" {
			out[i] = p
			continue
		}
		sym, slug, pid, inScena := MatchProviderToChannel(p.Name, catalog, isVisible)
		p.SymbolSlug = sym
		p.ChannelSlug = slug
		p.PluginID = pid
		p.OpensInScena = inScena
		out[i] = p
	}
	return out
}

// LookupDouban performs a polite, serialized, zero-retry, circuit-breaker-guarded Douban rating lookup.
func (s *RatingsService) LookupDouban(ctx context.Context, title, originalTitle string, year *int) (score *float64, votes *int, doubanID string, blocked bool, searchURL string) {
	searchURL = DoubanSearchURL(title, originalTitle)
	if s.prefs == nil {
		return nil, nil, "", false, searchURL
	}
	query := strings.TrimSpace(title)
	if originalTitle != "" && hasCJK(originalTitle) {
		query = strings.TrimSpace(originalTitle)
	}
	if query == "" {
		return nil, nil, "", false, searchURL
	}
	normKey := strings.ToLower(strings.TrimSpace(title))
	if year != nil {
		normKey = fmt.Sprintf("%s_%d", normKey, *year)
	}

	// Serialize Douban admission, spacing sleep, post-wait breaker/cache recheck, and HTTP call.
	s.doubanMu.Lock()
	defer s.doubanMu.Unlock()

	checkState := func() (snap models.Preferences, cachedScore *float64, cachedVotes *int, cachedID string, hit, isBlocked bool) {
		snap = s.prefs.Snapshot()
		if !snap.DoubanEnabled {
			return snap, nil, nil, "", false, false
		}
		if snap.DoubanBreakerUntilUnix > time.Now().Unix() {
			return snap, nil, nil, "", false, true
		}
		s.mu.Lock()
		handle := s.cacheHandle
		s.mu.Unlock()
		if s.kernel != nil && handle != "" {
			if cached, err := s.kernel.GetRatingsDouban(handle, normKey); err == nil && cached != nil {
				switch cached.Status {
				case "hit":
					var votes *int
					if cached.Votes != nil {
						vi := int(*cached.Votes)
						votes = &vi
					}
					return snap, cached.Rating, votes, safeStrPtr(cached.DoubanID), true, false
				case "blocked":
					return snap, nil, nil, "", true, true
				case "miss":
					return snap, nil, nil, "", true, false
				}
			}
		}
		return snap, nil, nil, "", false, false
	}

	snap, cs, cv, cid, hit, isBlocked := checkState()
	if !snap.DoubanEnabled {
		return nil, nil, "", false, searchURL
	}
	if isBlocked {
		return nil, nil, "", true, searchURL
	}
	if hit {
		return cs, cv, cid, false, searchURL
	}

	if wait := 2500*time.Millisecond - time.Since(s.lastDoubanCallAt); wait > 0 {
		timer := time.NewTimer(wait)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return nil, nil, "", false, searchURL
		}
		// Recheck enabled flag, circuit breaker, and cache after waiting.
		snap, cs, cv, cid, hit, isBlocked = checkState()
		if !snap.DoubanEnabled {
			return nil, nil, "", false, searchURL
		}
		if isBlocked {
			return nil, nil, "", true, searchURL
		}
		if hit {
			return cs, cv, cid, false, searchURL
		}
	}

	endpoint := DoubanDefaultSuggestURL
	if custom := ValidatedHTTPSURL(snap.DoubanEndpoint); custom != "" {
		endpoint = custom
	}
	now := time.Now()
	s.lastDoubanCallAt = now

	reqURL := endpoint + "?q=" + url.QueryEscape(query)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, reqURL, nil)
	if err != nil {
		return nil, nil, "", false, searchURL
	}
	req.Header.Set("User-Agent", "Scena/1.0 (Linux)")
	boundOrigin := ""
	doubanToken := s.effectiveDoubanToken(snap)
	if ShouldSendDoubanToken(endpoint, doubanToken, snap.DoubanTokenOrigin) {
		boundOrigin = EndpointOrigin(snap.DoubanTokenOrigin)
		req.Header.Set("Authorization", "Bearer "+doubanToken)
	}
	resp, err := doubanRedirectClient(s.client(), boundOrigin).Do(req)
	if err != nil {
		return nil, nil, "", false, searchURL
	}
	defer resp.Body.Close()

	body, _ := io.ReadAll(io.LimitReader(resp.Body, 512*1024))
	bodyLow := strings.ToLower(string(body))
	isCaptcha := false
	for _, m := range doubanCaptchaMarkers {
		if strings.Contains(bodyLow, m) {
			isCaptcha = true
			break
		}
	}
	if resp.StatusCode == 403 || resp.StatusCode == 418 || resp.StatusCode == 429 || isCaptcha {
		until := now.Add(DoubanBreakerDuration).Unix()
		_ = s.prefs.Update(func(p *models.Preferences) { p.DoubanBreakerUntilUnix = until })
		if s.kernel != nil && s.cacheHandle != "" {
			_ = s.kernel.PutRatingsDouban(s.cacheHandle, coreabi.RatingsDoubanEntry{
				NormKey:        normKey,
				Status:         "blocked",
				Source:         "suggest",
				FetchedAtEpoch: now.Unix(),
				ExpiresAtEpoch: until,
			})
		}
		return nil, nil, "", true, searchURL
	}
	if resp.StatusCode != 200 {
		return nil, nil, "", false, searchURL
	}
	var items []struct {
		ID    string `json:"id"`
		Title string `json:"title"`
		Year  string `json:"year"`
		Rate  string `json:"rate"`
	}
	if err := json.Unmarshal(body, &items); err != nil || len(items) == 0 {
		if s.kernel != nil && s.cacheHandle != "" {
			_ = s.kernel.PutRatingsDouban(s.cacheHandle, coreabi.RatingsDoubanEntry{
				NormKey:        normKey,
				Status:         "miss",
				Source:         "suggest",
				FetchedAtEpoch: now.Unix(),
				ExpiresAtEpoch: now.Unix() + DoubanMissCacheTTLSeconds,
			})
		}
		return nil, nil, "", false, searchURL
	}
	pick := items[0]
	if year != nil {
		ys := strconv.Itoa(*year)
		for _, it := range items {
			if strings.TrimSpace(it.Year) == ys {
				pick = it
				break
			}
		}
	}
	var parsedScore *float64
	if pick.Rate != "" {
		if f, err := strconv.ParseFloat(strings.TrimSpace(pick.Rate), 64); err == nil && f > 0 && f <= 10 {
			parsedScore = &f
		}
	}
	id := strings.TrimSpace(pick.ID)
	var idPtr, titlePtr *string
	if id != "" {
		idPtr = &id
	}
	if pick.Title != "" {
		tp := pick.Title
		titlePtr = &tp
	}
	if s.kernel != nil && s.cacheHandle != "" {
		_ = s.kernel.PutRatingsDouban(s.cacheHandle, coreabi.RatingsDoubanEntry{
			NormKey:        normKey,
			Status:         "hit",
			DoubanID:       idPtr,
			Title:          titlePtr,
			Rating:         parsedScore,
			Source:         "suggest",
			FetchedAtEpoch: now.Unix(),
			ExpiresAtEpoch: now.Unix() + DoubanHitCacheTTLSeconds,
		})
	}
	return parsedScore, nil, id, false, searchURL
}

func safeStrPtr(p *string) string {
	if p == nil {
		return ""
	}
	return *p
}

func hasCJK(s string) bool {
	for _, r := range s {
		if r >= 0x4E00 && r <= 0x9FFF {
			return true
		}
	}
	return false
}

// FetchTMDBEnrichment searches TMDb (v3 api_key or v4 Bearer token) and fetches watch providers + poster + IMDb ID.
func (s *RatingsService) FetchTMDBEnrichment(ctx context.Context, title, kind string, year *int, catalog *ChannelCatalog, isVisible func(string) bool) (imdbID, posterURL, overview, attribution, region string, tmdbID *int, providers []AvailableOnProvider) {
	key := s.EffectiveTMDBKey()
	if key == "" || strings.TrimSpace(title) == "" {
		return
	}
	snap := models.Preferences{}
	if s.prefs != nil {
		snap = s.prefs.Snapshot()
	}
	lang := strings.TrimSpace(snap.TMDBLanguage)
	if lang == "" {
		lang = "en-US"
	}
	region = strings.ToUpper(strings.TrimSpace(snap.TMDBRegion))
	if region == "" {
		region = "US"
	}
	mtype := "movie"
	if strings.EqualFold(kind, "tv") || strings.EqualFold(kind, "episode") || strings.EqualFold(kind, "show") {
		mtype = "tv"
	}

	yVal := 0
	if year != nil {
		yVal = *year
	}
	cacheKey := fmt.Sprintf("tmdb_enrich_%s_%s_%s_%d_%s", mtype, lang, region, yVal, strings.ToLower(strings.TrimSpace(title)))
	if s.kernel != nil && s.cacheHandle != "" {
		if cached, err := s.kernel.GetRatingsTMDB(s.cacheHandle, cacheKey); err == nil && cached != nil && *cached != "" {
			var res TitleRatingsResult
			if json.Unmarshal([]byte(*cached), &res) == nil {
				return res.IMDbID, res.PosterURL, res.Overview, res.Attribution, res.Region, res.TMDBID, res.Providers
			}
		}
	}

	params := url.Values{}
	params.Set("query", strings.TrimSpace(title))
	params.Set("language", lang)
	params.Set("include_adult", "false")
	if yVal > 0 {
		if mtype == "movie" {
			params.Set("year", strconv.Itoa(yVal))
		} else {
			params.Set("first_air_date_year", strconv.Itoa(yVal))
		}
	}
	searchData, err := s.tmdbGet(ctx, "/3/search/"+mtype, params, key)
	if err != nil {
		return
	}
	var searchResp struct {
		Results []struct {
			ID         int    `json:"id"`
			PosterPath string `json:"poster_path"`
			Overview   string `json:"overview"`
		} `json:"results"`
	}
	if err := json.Unmarshal(searchData, &searchResp); err != nil || len(searchResp.Results) == 0 {
		return
	}
	hit := searchResp.Results[0]
	tid := hit.ID
	tmdbID = &tid
	if strings.HasPrefix(hit.PosterPath, "/") {
		posterURL = "https://image.tmdb.org/t/p/w500" + hit.PosterPath
	}
	overview = strings.TrimSpace(hit.Overview)

	detParams := url.Values{}
	detParams.Set("language", lang)
	detParams.Set("append_to_response", "external_ids,watch/providers")
	detData, err := s.tmdbGet(ctx, fmt.Sprintf("/3/%s/%d", mtype, hit.ID), detParams, key)
	if err == nil {
		var det struct {
			PosterPath  string `json:"poster_path"`
			Overview    string `json:"overview"`
			ExternalIDs struct {
				IMDbID string `json:"imdb_id"`
			} `json:"external_ids"`
			WatchProviders struct {
				Results map[string]struct {
					Link     string `json:"link"`
					Flatrate []struct {
						ProviderName string `json:"provider_name"`
					} `json:"flatrate"`
					Free []struct {
						ProviderName string `json:"provider_name"`
					} `json:"free"`
					Rent []struct {
						ProviderName string `json:"provider_name"`
					} `json:"rent"`
					Buy []struct {
						ProviderName string `json:"provider_name"`
					} `json:"buy"`
				} `json:"results"`
			} `json:"watch/providers"`
		}
		if json.Unmarshal(detData, &det) == nil {
			if strings.HasPrefix(det.PosterPath, "/") {
				posterURL = "https://image.tmdb.org/t/p/w500" + det.PosterPath
			}
			if strings.TrimSpace(det.Overview) != "" {
				overview = strings.TrimSpace(det.Overview)
			}
			if reIMDbID.MatchString(strings.ToLower(det.ExternalIDs.IMDbID)) {
				imdbID = strings.ToLower(det.ExternalIDs.IMDbID)
			}
			if reg, ok := det.WatchProviders.Results[region]; ok {
				attribution = "JustWatch / TMDb"
				addList := func(offer string, list []struct {
					ProviderName string `json:"provider_name"`
				}) {
					for _, p := range list {
						sym, slug, pid, inScena := MatchProviderToChannel(p.ProviderName, catalog, isVisible)
						providers = append(providers, AvailableOnProvider{
							Name:         p.ProviderName,
							Offer:        offer,
							SymbolSlug:   sym,
							ChannelSlug:  slug,
							PluginID:     pid,
							URL:          ValidatedHTTPSURL(reg.Link),
							OpensInScena: inScena,
						})
					}
				}
				addList("subscription", reg.Flatrate)
				addList("free", reg.Free)
				addList("rent", reg.Rent)
				addList("buy", reg.Buy)
			}
		}
	}

	if s.kernel != nil && s.cacheHandle != "" {
		rec := TitleRatingsResult{
			IMDbID:      imdbID,
			PosterURL:   posterURL,
			Overview:    overview,
			Attribution: attribution,
			Region:      region,
			TMDBID:      tmdbID,
			Providers:   providers,
		}
		if b, err := json.Marshal(rec); err == nil {
			now := time.Now().Unix()
			_ = s.kernel.PutRatingsTMDB(s.cacheHandle, cacheKey, string(b), now, now+TMDBProvidersCacheTTLSec)
		}
	}
	s.putCachedIDMap(ratingsIDMapNormKey(title, mtype, year), imdbID, posterURL, tmdbID)
	return
}

func (s *RatingsService) tmdbGet(ctx context.Context, path string, params url.Values, key string) ([]byte, error) {
	isBearer := strings.HasPrefix(key, "eyJ") || len(key) > 64
	if !isBearer {
		params.Set("api_key", key)
	}
	reqURL := "https://api.themoviedb.org" + path + "?" + params.Encode()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, reqURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	if isBearer {
		req.Header.Set("Authorization", "Bearer "+key)
	}
	resp, err := s.client().Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("TMDb HTTP %d", resp.StatusCode)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 2*1024*1024))
}

// LookupTitle aggregates IMDb SQLite, TMDb enrichment, Douban opt-in lookup, and Available On providers.
func (s *RatingsService) LookupTitle(ctx context.Context, title, originalTitle, kind string, year *int, knownIMDbID, localPath string, domProviders []WebChannelWatchProvider, catalog *ChannelCatalog, isVisible func(string) bool) TitleRatingsResult {
	res := TitleRatingsResult{
		Title:           title,
		Year:            year,
		Kind:            kind,
		IMDbID:          strings.ToLower(strings.TrimSpace(knownIMDbID)),
		DoubanSearchURL: DoubanSearchURL(title, originalTitle),
	}
	if cachedMap := s.getCachedIDMap(ratingsIDMapNormKey(title, kind, year)); cachedMap != nil {
		if res.IMDbID == "" && cachedMap.IMDbID != nil {
			res.IMDbID = strings.ToLower(strings.TrimSpace(*cachedMap.IMDbID))
		}
		if cachedMap.PosterURL != nil {
			res.PosterURL = *cachedMap.PosterURL
		}
		if cachedMap.TMDBID != nil && *cachedMap.TMDBID > 0 {
			tid := int(*cachedMap.TMDBID)
			res.TMDBID = &tid
		}
	}
	imdbID, posterURL, overview, attr, reg, tmdbID, tmdbProviders := s.FetchTMDBEnrichment(ctx, title, kind, year, catalog, isVisible)
	if res.IMDbID == "" {
		res.IMDbID = imdbID
	}
	if posterURL != "" {
		res.PosterURL = posterURL
	}
	res.Overview = overview
	res.Attribution = attr
	res.Region = reg
	if tmdbID != nil {
		res.TMDBID = tmdbID
	}

	if res.IMDbID != "" && s.kernel != nil && s.prefs != nil {
		dbPath := s.prefs.Snapshot().ImdbDatabasePath
		if dbPath != "" {
			if hit, err := s.kernel.LookupIMDbRating(dbPath, res.IMDbID); err == nil && hit.Found && hit.Record != nil {
				r := hit.Record.Rating
				res.IMDbScore = &r
				v := int(hit.Record.Votes)
				res.IMDbVotes = &v
			}
		}
	}

	dScore, dVotes, dID, dBlocked, dSearch := s.LookupDouban(ctx, title, originalTitle, year)
	res.DoubanScore = dScore
	res.DoubanVotes = dVotes
	res.DoubanID = dID
	res.DoubanBlocked = dBlocked
	res.DoubanSearchURL = dSearch

	res.Providers = BuildAvailableOnProviders(localPath, tmdbProviders, domProviders, catalog, isVisible)
	return res
}
