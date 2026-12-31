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
	"strconv"
	"strings"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
)

const (
	IMDbSuggestionBaseURL     = "https://v3.sg.media-imdb.com/suggestion"
	MaxIMDbSuggestRespBytes   = 1 * 1024 * 1024
	MaxMatchSearchResults     = 15
	MaxMatchSearchQueryLength = 128
)

// MatchSearchCandidate represents a clickable title search hit from IMDb Suggestions or TMDb.
type MatchSearchCandidate struct {
	Source    string `json:"source"` // "imdb" | "tmdb"
	Title     string `json:"title"`
	Year      *int   `json:"year,omitempty"`
	IMDbID    string `json:"imdbID,omitempty"`
	TMDBID    *int   `json:"tmdbID,omitempty"`
	Kind      string `json:"kind,omitempty"` // "movie" | "tv"
	PosterURL string `json:"posterURL,omitempty"`
	Overview  string `json:"overview,omitempty"`
}

// BuildIMDbSuggestionURL builds a validated HTTPS-only IMDb Suggestion API endpoint URL for query.
func BuildIMDbSuggestionURL(baseURL, query string) (string, error) {
	base := strings.TrimRight(strings.TrimSpace(baseURL), "/")
	if base == "" {
		base = IMDbSuggestionBaseURL
	}
	if ValidatedHTTPSURL(base) == "" {
		return "", errors.New("IMDb suggestion base URL must use https://")
	}
	q := strings.TrimSpace(query)
	if q == "" {
		return "", errors.New("search query must not be empty")
	}
	if len(q) > MaxMatchSearchQueryLength {
		q = q[:MaxMatchSearchQueryLength]
	}
	bucket := "x"
	for _, r := range strings.ToLower(q) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			bucket = string(r)
			break
		}
	}
	// IMDb v3 suggestion API uses underscores or standard URL escaping in the last path segment.
	encoded := url.PathEscape(strings.ToLower(q))
	return fmt.Sprintf("%s/%s/%s.json", base, bucket, encoded), nil
}

// SearchIMDbSuggestions queries the keyless IMDb v3 suggestion API (HTTPS-only, bounded size/timeout).
func (s *RatingsService) SearchIMDbSuggestions(ctx context.Context, query string) ([]MatchSearchCandidate, error) {
	s.mu.Lock()
	base := s.imdbSuggestBaseURL
	s.mu.Unlock()
	return s.SearchIMDbSuggestionsAt(ctx, base, query)
}

// SearchIMDbSuggestionsAt allows deterministic HTTPS test servers to override the IMDb suggestion base URL.
func (s *RatingsService) SearchIMDbSuggestionsAt(ctx context.Context, baseURL, query string) ([]MatchSearchCandidate, error) {
	if strings.TrimSpace(baseURL) == "" || strings.HasPrefix(strings.TrimSpace(baseURL), IMDbSuggestionBaseURL) {
		if body, code, usedRust, err := s.doSpecRequest(ctx, coreabi.RatingsHTTPBuildRequest{
			Provider: "imdb_suggestion",
			Query:    query,
		}, nil); usedRust {
			if err != nil {
				return nil, err
			}
			if code != http.StatusOK {
				return nil, fmt.Errorf("IMDb suggestion HTTP %d", code)
			}
			return s.parseIMDbSuggestionBody(body)
		}
	}
	endpoint, err := BuildIMDbSuggestionURL(baseURL, query)
	if err != nil {
		return nil, err
	}
	reqCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "Scena/1.0 (Linux)")

	resp, err := s.client().Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("IMDb suggestion HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, MaxIMDbSuggestRespBytes+1))
	if err != nil {
		return nil, err
	}
	if len(body) > MaxIMDbSuggestRespBytes {
		return nil, errors.New("IMDb suggestion response exceeded 1 MB limit")
	}
	return s.parseIMDbSuggestionBody(body)
}

func (s *RatingsService) parseIMDbSuggestionBody(body []byte) ([]MatchSearchCandidate, error) {
	if k := s.httpKernel(); k != nil {
		var parsed rustIMDbSuggestResp
		if err := k.ParseRatingsResponse(coreabi.RatingsHTTPParseRequest{
			Provider: "imdb_suggestion",
			Body:     string(body),
		}, &parsed); err == nil {
			out := make([]MatchSearchCandidate, 0, len(parsed.Items))
			for _, it := range parsed.Items {
				if it.Title == "" || !reIMDbID.MatchString(strings.ToLower(it.ID)) {
					continue
				}
				kind := "movie"
				if strings.Contains(it.QID, "tv") || strings.Contains(it.QID, "series") {
					kind = "tv"
				}
				out = append(out, MatchSearchCandidate{
					Source:    "imdb",
					Title:     it.Title,
					Year:      it.Year,
					IMDbID:    strings.ToLower(it.ID),
					Kind:      kind,
					PosterURL: ValidatedHTTPSURL(it.ImageURL),
					Overview:  strings.TrimSpace(it.Stars),
				})
				if len(out) >= MaxMatchSearchResults {
					break
				}
			}
			return out, nil
		}
	}
	return ParseIMDbSuggestionJSON(body)
}

// ParseIMDbSuggestionJSON extracts movie/TV title candidates with valid tt* IDs (ignoring nm* person rows).
func ParseIMDbSuggestionJSON(body []byte) ([]MatchSearchCandidate, error) {
	var payload struct {
		D []struct {
			ID  string `json:"id"`
			L   string `json:"l"`
			Q   string `json:"q"`
			QID string `json:"qid"`
			Y   int    `json:"y"`
			S   string `json:"s"`
			I   *struct {
				ImageURL string `json:"imageUrl"`
			} `json:"i"`
		} `json:"d"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		return nil, err
	}
	out := make([]MatchSearchCandidate, 0, len(payload.D))
	for _, d := range payload.D {
		id := strings.ToLower(strings.TrimSpace(d.ID))
		if !reIMDbID.MatchString(id) {
			continue
		}
		title := strings.TrimSpace(d.L)
		if title == "" {
			continue
		}
		kind := "movie"
		qid := strings.ToLower(strings.TrimSpace(d.QID))
		q := strings.ToLower(strings.TrimSpace(d.Q))
		if strings.Contains(qid, "tv") || strings.Contains(q, "tv") || strings.Contains(q, "series") {
			kind = "tv"
		}
		var yr *int
		if d.Y >= 1888 && d.Y <= 2200 {
			y := d.Y
			yr = &y
		}
		poster := ""
		if d.I != nil {
			poster = ValidatedHTTPSURL(d.I.ImageURL)
		}
		out = append(out, MatchSearchCandidate{
			Source:    "imdb",
			Title:     title,
			Year:      yr,
			IMDbID:    id,
			Kind:      kind,
			PosterURL: poster,
			Overview:  strings.TrimSpace(d.S),
		})
		if len(out) >= MaxMatchSearchResults {
			break
		}
	}
	return out, nil
}

// SearchTMDBTitles searches TMDb movies or TV series when a TMDb API key is configured.
func (s *RatingsService) SearchTMDBTitles(ctx context.Context, query, kind string) ([]MatchSearchCandidate, error) {
	key := s.EffectiveTMDBKey()
	q := strings.TrimSpace(query)
	if key == "" || q == "" {
		return nil, nil
	}
	mtype := "movie"
	if strings.EqualFold(kind, "tv") || strings.EqualFold(kind, "episode") || strings.EqualFold(kind, "show") {
		mtype = "tv"
	}
	snap := models.Preferences{}
	if s.prefs != nil {
		snap = s.prefs.Snapshot()
	}
	lang := strings.TrimSpace(snap.TMDBLanguage)
	if lang == "" {
		lang = "en-US"
	}
	if raw, code, usedRust, err := s.doSpecRequest(ctx, coreabi.RatingsHTTPBuildRequest{
		Provider:      "tmdb_search",
		Query:         q,
		MediaType:     mtype,
		Language:      lang,
		APIKeyOrToken: key,
	}, nil); usedRust {
		if err != nil {
			return nil, err
		}
		if code != http.StatusOK {
			return nil, fmt.Errorf("TMDb HTTP %d", code)
		}
		if k := s.httpKernel(); k != nil {
			var parsed rustTMDBSearchResp
			if pErr := k.ParseRatingsResponse(coreabi.RatingsHTTPParseRequest{
				Provider:  "tmdb_search",
				Body:      string(raw),
				MediaType: mtype,
			}, &parsed); pErr == nil {
				out := make([]MatchSearchCandidate, 0, len(parsed.Items))
				for _, r := range parsed.Items {
					if r.Title == "" {
						continue
					}
					tid := r.ID
					poster := ""
					if strings.HasPrefix(r.PosterPath, "/") {
						poster = "https://image.tmdb.org/t/p/w500" + r.PosterPath
					}
					out = append(out, MatchSearchCandidate{
						Source:    "tmdb",
						Title:     r.Title,
						Year:      r.Year,
						TMDBID:    &tid,
						Kind:      mtype,
						PosterURL: poster,
						Overview:  strings.TrimSpace(r.Overview),
					})
					if len(out) >= MaxMatchSearchResults {
						break
					}
				}
				return out, nil
			}
		}
	}
	params := url.Values{}
	params.Set("query", q)
	params.Set("language", lang)
	params.Set("include_adult", "false")
	raw, err := s.tmdbGet(ctx, "/3/search/"+mtype, params, key)
	if err != nil {
		return nil, err
	}
	var resp struct {
		Results []struct {
			ID           int    `json:"id"`
			Title        string `json:"title"`
			Name         string `json:"name"`
			ReleaseDate  string `json:"release_date"`
			FirstAirDate string `json:"first_air_date"`
			PosterPath   string `json:"poster_path"`
			Overview     string `json:"overview"`
		} `json:"results"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, err
	}
	out := make([]MatchSearchCandidate, 0, len(resp.Results))
	for _, r := range resp.Results {
		title := strings.TrimSpace(r.Title)
		if title == "" {
			title = strings.TrimSpace(r.Name)
		}
		if title == "" {
			continue
		}
		dateStr := r.ReleaseDate
		if dateStr == "" {
			dateStr = r.FirstAirDate
		}
		var yr *int
		if len(dateStr) >= 4 {
			if y, err := strconv.Atoi(dateStr[:4]); err == nil && y >= 1888 && y <= 2200 {
				yr = &y
			}
		}
		tid := r.ID
		poster := ""
		if strings.HasPrefix(r.PosterPath, "/") {
			poster = "https://image.tmdb.org/t/p/w500" + r.PosterPath
		}
		out = append(out, MatchSearchCandidate{
			Source:    "tmdb",
			Title:     title,
			Year:      yr,
			TMDBID:    &tid,
			Kind:      mtype,
			PosterURL: poster,
			Overview:  strings.TrimSpace(r.Overview),
		})
		if len(out) >= MaxMatchSearchResults {
			break
		}
	}
	return out, nil
}

// ResolveTMDBIMDbID resolves the canonical IMDb tt* ID for a selected TMDb movie or TV item.
func (s *RatingsService) ResolveTMDBIMDbID(ctx context.Context, tmdbID int, kind string) (string, error) {
	key := s.EffectiveTMDBKey()
	if key == "" || tmdbID <= 0 {
		return "", nil
	}
	mtype := "movie"
	if strings.EqualFold(kind, "tv") || strings.EqualFold(kind, "episode") || strings.EqualFold(kind, "show") {
		mtype = "tv"
	}
	raw, err := s.tmdbGet(ctx, fmt.Sprintf("/3/%s/%d/external_ids", mtype, tmdbID), url.Values{}, key)
	if err != nil {
		return "", err
	}
	var resp struct {
		IMDbID string `json:"imdb_id"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return "", err
	}
	id := strings.ToLower(strings.TrimSpace(resp.IMDbID))
	if !reIMDbID.MatchString(id) {
		return "", nil
	}
	return id, nil
}

// SearchMatchCandidates queries TMDb (when configured) and IMDb Suggestion API as a keyless fallback.
func (s *RatingsService) SearchMatchCandidates(ctx context.Context, query, kind string) (imdbHits, tmdbHits []MatchSearchCandidate, err error) {
	var tmdbErr, imdbErr error
	if s.EffectiveTMDBKey() != "" {
		tmdbHits, tmdbErr = s.SearchTMDBTitles(ctx, query, kind)
	}
	imdbHits, imdbErr = s.SearchIMDbSuggestions(ctx, query)
	if len(imdbHits) == 0 && len(tmdbHits) == 0 {
		if imdbErr != nil {
			return nil, nil, imdbErr
		}
		if tmdbErr != nil {
			return nil, nil, tmdbErr
		}
	}
	return imdbHits, tmdbHits, nil
}

// OpenRatingsCacheWithBackup opens the SQLite ratings cache via Rust core, backing up corrupt
// sidecar files before returning when open fails due to corruption or unreadable state.
func OpenRatingsCacheWithBackup(k *coreabi.Kernel, dbPath string) (string, error) {
	if k == nil || strings.TrimSpace(dbPath) == "" {
		return "", nil
	}
	res, err := k.OpenRatingsCache(dbPath)
	if err == nil && res.HandleID != nil && *res.HandleID != "" {
		return *res.HandleID, nil
	}
	if !res.ReadOnlyNewerSchema {
		if _, statErr := os.Stat(dbPath); statErr == nil {
			stamp := time.Now().UTC().Format("20060102T150405Z")
			backupBase := filepath.Join(filepath.Dir(dbPath), fmt.Sprintf("ratings-cache.corrupt.%s.sqlite", stamp))
			_, _ = k.BackupCorruptRatingsCache(dbPath, backupBase)
		}
	}
	if err != nil {
		return "", err
	}
	if res.LastError != nil && *res.LastError != "" {
		return "", errors.New(*res.LastError)
	}
	return "", errors.New("could not open ratings cache")
}

// UpdateIMDbLastChecked records the latest IMDb freshness check timestamp inside SQLite meta.
func (s *RatingsService) UpdateIMDbLastChecked(dbPath string, now time.Time) {
	if s.kernel == nil || strings.TrimSpace(dbPath) == "" {
		return
	}
	if _, err := os.Stat(dbPath); err != nil {
		return
	}
	_, _ = s.kernel.UpdateIMDbLastChecked(dbPath, now.UTC().Format(time.RFC3339))
}

// CloseIMDb releases any cached read-only IMDb SQLite reader handle held by the Rust kernel.
func (s *RatingsService) CloseIMDb() {
	if s.kernel == nil || s.prefs == nil {
		return
	}
	dbPath := strings.TrimSpace(s.prefs.Snapshot().ImdbDatabasePath)
	if dbPath == "" {
		return
	}
	_ = s.kernel.CloseIMDb(dbPath)
}

func ratingsIDMapNormKey(title, kind string, year *int) string {
	y := 0
	if year != nil {
		y = *year
	}
	return fmt.Sprintf("%s:%s:%d", strings.ToLower(strings.TrimSpace(kind)), strings.ToLower(strings.TrimSpace(title)), y)
}

func (s *RatingsService) getCachedIDMap(normKey string) *coreabi.RatingsIDMapEntry {
	s.mu.Lock()
	handle := s.cacheHandle
	s.mu.Unlock()
	if s.kernel == nil || handle == "" || normKey == "" {
		return nil
	}
	entry, err := s.kernel.GetRatingsIDMap(handle, normKey)
	if err != nil {
		return nil
	}
	return entry
}

func (s *RatingsService) putCachedIDMap(normKey, imdbID, posterURL string, tmdbID *int) {
	s.mu.Lock()
	handle := s.cacheHandle
	s.mu.Unlock()
	if s.kernel == nil || handle == "" || normKey == "" {
		return
	}
	now := time.Now().Unix()
	var imdbPtr, posterPtr *string
	var tmdbPtr *int64
	if strings.TrimSpace(imdbID) != "" {
		v := strings.ToLower(strings.TrimSpace(imdbID))
		imdbPtr = &v
	}
	if strings.TrimSpace(posterURL) != "" {
		v := strings.TrimSpace(posterURL)
		posterPtr = &v
	}
	if tmdbID != nil && *tmdbID > 0 {
		v := int64(*tmdbID)
		tmdbPtr = &v
	}
	_ = s.kernel.PutRatingsIDMap(handle, coreabi.RatingsIDMapEntry{
		NormKey:        normKey,
		IMDbID:         imdbPtr,
		TMDBID:         tmdbPtr,
		Source:         "tmdb",
		Confidence:     0.85,
		FetchedAtEpoch: now,
		ExpiresAtEpoch: now + TMDBProvidersCacheTTLSec,
		PosterURL:      posterPtr,
	})
}

// BuildAvailableOnProviders merges local availability, TMDb providers, and DOM providers without duplicates.
func BuildAvailableOnProviders(localPath string, tmdb []AvailableOnProvider, dom []WebChannelWatchProvider, catalog *ChannelCatalog, isVisible func(string) bool) []AvailableOnProvider {
	seen := map[string]bool{}
	var out []AvailableOnProvider
	if strings.TrimSpace(localPath) != "" {
		out = append(out, AvailableOnProvider{
			Name:         "Local Media",
			Offer:        "local",
			URL:          localPath,
			OpensInScena: true,
		})
		seen["local media|local"] = true
	}
	for _, p := range tmdb {
		k := strings.ToLower(p.Name) + "|" + p.Offer
		if seen[k] {
			continue
		}
		seen[k] = true
		out = append(out, p)
	}
	for _, d := range dom {
		k := strings.ToLower(d.Name) + "|" + d.Offer
		if seen[k] {
			continue
		}
		seen[k] = true
		sym, slug, pid, inScena := MatchProviderToChannel(d.Name, catalog, isVisible)
		out = append(out, AvailableOnProvider{
			Name:         d.Name,
			Offer:        d.Offer,
			SymbolSlug:   sym,
			ChannelSlug:  slug,
			PluginID:     pid,
			URL:          d.Href,
			OpensInScena: inScena,
		})
	}
	return out
}
