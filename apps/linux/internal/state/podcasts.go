package state

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
)

const (
	MaxPodcastFeedBytes    = 5 * 1024 * 1024
	MaxXiaoyuzhouHTMLBytes = coreabi.MaxXiaoyuzhouHTMLBytes
)

// IsXiaoyuzhouEpisodeURL reports whether raw points to an HTTPS Xiaoyuzhou (小宇宙) episode page.
func IsXiaoyuzhouEpisodeURL(raw string) bool {
	parsed, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || !strings.EqualFold(parsed.Scheme, "https") {
		return false
	}
	host := strings.ToLower(parsed.Hostname())
	if host != "xiaoyuzhoufm.com" && host != "www.xiaoyuzhoufm.com" {
		return false
	}
	return strings.HasPrefix(parsed.Path, "/episode/")
}

// ResolveXiaoyuzhouEpisode fetches an HTTPS Xiaoyuzhou episode page (<= 1 MB, HTTPS-only redirects)
// and parses og:audio/title/image metadata via Rust core op podcast.parse_xiaoyuzhou_html.
func (s *PodcastStore) ResolveXiaoyuzhouEpisode(rawURL string) (coreabi.XiaoyuzhouMeta, error) {
	if s == nil || s.kernel == nil {
		return coreabi.XiaoyuzhouMeta{}, fmt.Errorf("Rust core kernel unavailable")
	}
	return resolveXiaoyuzhouEpisodeWith(rawURL, nil, s.kernel.ParseXiaoyuzhouHTML)
}

func resolveXiaoyuzhouEpisodeWith(rawURL string, client *http.Client, parseFn func(string) (coreabi.XiaoyuzhouMeta, error)) (coreabi.XiaoyuzhouMeta, error) {
	clean := strings.TrimSpace(rawURL)
	if !IsXiaoyuzhouEpisodeURL(clean) {
		return coreabi.XiaoyuzhouMeta{}, fmt.Errorf("not a valid https://www.xiaoyuzhoufm.com/episode/ URL")
	}
	if parseFn == nil {
		return coreabi.XiaoyuzhouMeta{}, fmt.Errorf("HTML parser unavailable")
	}
	httpClient := client
	if httpClient == nil {
		httpClient = &http.Client{Timeout: 15 * time.Second}
	} else {
		cp := *httpClient
		httpClient = &cp
	}
	// Always enforce HTTPS-only redirects (max 5 hops), even when caller supplies a custom client.
	httpClient.CheckRedirect = func(req *http.Request, via []*http.Request) error {
		if len(via) >= 5 {
			return fmt.Errorf("too many redirects")
		}
		if !strings.EqualFold(req.URL.Scheme, "https") {
			return fmt.Errorf("refusing redirect to non-HTTPS URL")
		}
		return nil
	}
	req, err := http.NewRequest(http.MethodGet, clean, nil)
	if err != nil {
		return coreabi.XiaoyuzhouMeta{}, err
	}
	req.Header.Set("User-Agent", "Scena/1.0 (Linux)")
	resp, err := httpClient.Do(req)
	if err != nil {
		return coreabi.XiaoyuzhouMeta{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return coreabi.XiaoyuzhouMeta{}, fmt.Errorf("HTTP %d fetching Xiaoyuzhou episode", resp.StatusCode)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, MaxXiaoyuzhouHTMLBytes+1))
	if err != nil {
		return coreabi.XiaoyuzhouMeta{}, err
	}
	if len(raw) > MaxXiaoyuzhouHTMLBytes {
		return coreabi.XiaoyuzhouMeta{}, fmt.Errorf("Xiaoyuzhou page exceeds 1 MB limit")
	}
	return parseFn(string(raw))
}

// PodcastStore provides mutex-guarded, fail-closed atomic persistence for Podcast subscriptions.
type PodcastStore struct {
	mu           sync.Mutex
	kernel       *coreabi.Kernel
	path         string
	doc          models.PodcastStoreDocument
	corruptError string
	paused       bool
}

func NewPodcastStore(kernel *coreabi.Kernel, filePath string) *PodcastStore {
	s := &PodcastStore{
		kernel: kernel,
		path:   filePath,
		doc: models.PodcastStoreDocument{
			SchemaVersion: 1,
			Shows:         []coreabi.PodcastShow{},
		},
	}
	s.load()
	return s
}

func (s *PodcastStore) load() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.kernel != nil {
		if res, err := s.kernel.LoadPodcastStore(s.path); err == nil {
			if !res.Exists {
				return
			}
			if res.Corrupt {
				s.paused = true
				msg := "Podcast store corrupt; writes paused to prevent data loss."
				if res.Error != nil && *res.Error != "" {
					msg = *res.Error
				}
				if res.BackupPath != nil && *res.BackupPath != "" {
					msg = fmt.Sprintf("Podcast store corrupt — backed up to %s; writes paused.", filepath.Base(*res.BackupPath))
				}
				s.corruptError = msg
				return
			}
			var doc models.PodcastStoreDocument
			if len(res.Document) > 0 && json.Unmarshal(res.Document, &doc) == nil {
				if doc.Shows == nil {
					doc.Shows = []coreabi.PodcastShow{}
				}
				if doc.SchemaVersion <= 0 {
					doc.SchemaVersion = 1
				}
				s.doc = doc
				return
			}
		}
	}
	raw, err := os.ReadFile(s.path)
	if err != nil {
		if os.IsNotExist(err) {
			return
		}
		s.paused = true
		s.corruptError = fmt.Sprintf("Failed to read podcasts store (writes paused): %v", err)
		return
	}
	var doc models.PodcastStoreDocument
	if err := json.Unmarshal(raw, &doc); err != nil {
		backup := s.path + ".corrupt.bak"
		if bErr := os.WriteFile(backup, raw, 0o600); bErr != nil {
			s.paused = true
			s.corruptError = fmt.Sprintf("Podcast store corrupt AND backup failed (%v); writes paused.", bErr)
			return
		}
		s.paused = true
		s.corruptError = fmt.Sprintf("Podcast store corrupt — backed up to %s; writes paused to prevent data loss.", filepath.Base(backup))
		return
	}
	if doc.Shows == nil {
		doc.Shows = []coreabi.PodcastShow{}
	}
	s.doc = doc
}

func (s *PodcastStore) saveDocLocked(nextDoc models.PodcastStoreDocument) error {
	if s.kernel != nil {
		if err := s.kernel.SavePodcastStore(s.path, nextDoc); err == nil {
			_ = os.Chmod(s.path, 0o600)
			return nil
		}
	}
	return writeJSONAtomic(s.path, nextDoc)
}

// UpdateEpisodeProgress delegates episode completion/position updates to Rust podcast_store.update_progress
// and persists the updated document atomically.
func (s *PodcastStore) UpdateEpisodeProgress(showID, epID string, posSec float64, durSec *float64, markPlayed *bool, resetPos bool) (coreabi.PodcastUpdateProgressResult, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.paused {
		return coreabi.PodcastUpdateProgressResult{}, fmt.Errorf("podcast persistence paused (fail-closed): %s", s.corruptError)
	}
	nextShows := slices.Clone(s.doc.Shows)
	showIdx := -1
	epIdx := -1
	for i := range nextShows {
		if showID != "" && nextShows[i].ID != showID {
			continue
		}
		for j := range nextShows[i].Episodes {
			if nextShows[i].Episodes[j].ID == epID {
				showIdx = i
				epIdx = j
				break
			}
		}
		if showIdx >= 0 {
			break
		}
	}
	if showIdx < 0 {
		return coreabi.PodcastUpdateProgressResult{}, nil
	}
	ep := nextShows[showIdx].Episodes[epIdx]
	var res coreabi.PodcastUpdateProgressResult
	if s.kernel != nil {
		r, err := s.kernel.UpdatePodcastProgress(ep, posSec, durSec, markPlayed, resetPos)
		if err != nil {
			return coreabi.PodcastUpdateProgressResult{}, err
		}
		res = r
		ep = r.Episode
	} else {
		if posSec < 0 {
			posSec = 0
		}
		if markPlayed != nil {
			ep.IsPlayed = *markPlayed
			if !*markPlayed && resetPos {
				posSec = 0
			}
		} else if durSec != nil && *durSec > 0 && (posSec >= *durSec*0.9 || (*durSec-posSec) <= 15) {
			ep.IsPlayed = true
		}
		ep.PlaybackPosition = posSec
		res = coreabi.PodcastUpdateProgressResult{
			Episode:         ep,
			IsPlayed:        ep.IsPlayed,
			PositionSeconds: posSec,
			DurationSeconds: durSec,
		}
	}
	eps := slices.Clone(nextShows[showIdx].Episodes)
	eps[epIdx] = ep
	nextShows[showIdx].Episodes = eps
	nextDoc := models.PodcastStoreDocument{SchemaVersion: s.doc.SchemaVersion, Shows: nextShows}
	if err := s.saveDocLocked(nextDoc); err != nil {
		return coreabi.PodcastUpdateProgressResult{}, err
	}
	s.doc = nextDoc
	return res, nil
}

// LocalFeedSyntheticURL derives a stable, unique synthetic feed URL per imported local file.
func LocalFeedSyntheticURL(filePath string, content []byte) string {
	h := sha256.New()
	_, _ = h.Write([]byte(filepath.Clean(filePath)))
	_, _ = h.Write([]byte{0})
	_, _ = h.Write(content)
	sum := hex.EncodeToString(h.Sum(nil))[:12]
	return fmt.Sprintf("https://local.invalid/feed/%s.xml", sum)
}

func (s *PodcastStore) Shows() []coreabi.PodcastShow {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.doc.Shows)
}

func (s *PodcastStore) CorruptError() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.corruptError
}

func (s *PodcastStore) IsPaused() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.paused
}

// AddFeedBytes parses raw RSS/Atom bytes through Rust core (preserving non-UTF-8 encodings) and persists atomically.
// Set allowLocal=true strictly for user-selected local XML files; remote HTTPS subscriptions must keep allowLocal=false.
func (s *PodcastStore) AddFeedBytes(raw []byte, feedURL string, allowLocal bool) (coreabi.PodcastShow, error) {
	return s.addFeedBytesInternal(raw, feedURL, allowLocal, false)
}

func (s *PodcastStore) addFeedBytesInternal(raw []byte, feedURL string, allowLocal, onlyIfSubscribed bool) (coreabi.PodcastShow, error) {
	if s.kernel == nil {
		return coreabi.PodcastShow{}, fmt.Errorf("Rust core kernel unavailable")
	}
	show, err := s.kernel.ParsePodcastFeedBytes(raw, feedURL, allowLocal)
	if err != nil {
		return coreabi.PodcastShow{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.paused {
		return coreabi.PodcastShow{}, fmt.Errorf("podcast persistence paused (fail-closed): %s", s.corruptError)
	}
	nextShows := slices.Clone(s.doc.Shows)
	idx := slices.IndexFunc(nextShows, func(existing coreabi.PodcastShow) bool {
		return existing.ID == show.ID || existing.FeedURL == show.FeedURL
	})
	if onlyIfSubscribed && idx < 0 {
		// User unsubscribed while refresh was in flight — do NOT resurrect the show!
		return coreabi.PodcastShow{}, fmt.Errorf("show no longer subscribed")
	}
	if idx >= 0 {
		if s.kernel != nil {
			if merged, mErr := s.kernel.MergePodcastEpisodes(nextShows[idx].Episodes, show.Episodes, true); mErr == nil {
				show.Episodes = merged.Episodes
			}
		}
		nextShows[idx] = show
	} else {
		nextShows = append(nextShows, show)
	}
	nextDoc := models.PodcastStoreDocument{SchemaVersion: s.doc.SchemaVersion, Shows: nextShows}
	if err := s.saveDocLocked(nextDoc); err != nil {
		return coreabi.PodcastShow{}, err
	}
	s.doc = nextDoc
	return show, nil
}

func (s *PodcastStore) AddFeedXML(xml, feedURL string) (coreabi.PodcastShow, error) {
	return s.AddFeedBytes([]byte(xml), feedURL, false)
}

func (s *PodcastStore) IsSubscribed(feedURL string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.ContainsFunc(s.doc.Shows, func(existing coreabi.PodcastShow) bool {
		return existing.FeedURL == feedURL
	})
}

// FetchAndSubscribeHTTPS fetches an https:// RSS/Atom feed (enforcing HTTPS on redirects and a 5 MB cap) and persists it.
func (s *PodcastStore) FetchAndSubscribeHTTPS(feedURL string) (coreabi.PodcastShow, error) {
	return s.fetchHTTPS(feedURL, false)
}

// RefreshShowHTTPS refreshes an existing subscribed feed; aborts cleanly if unsubscribed while in flight.
func (s *PodcastStore) RefreshShowHTTPS(feedURL string) (coreabi.PodcastShow, error) {
	return s.fetchHTTPS(feedURL, true)
}

func (s *PodcastStore) fetchHTTPS(feedURL string, onlyIfSubscribed bool) (coreabi.PodcastShow, error) {
	clean := strings.TrimSpace(feedURL)
	parsed, err := url.Parse(clean)
	if err != nil || !strings.EqualFold(parsed.Scheme, "https") || parsed.Host == "" {
		return coreabi.PodcastShow{}, fmt.Errorf("podcast feed URL must use https://")
	}
	if onlyIfSubscribed && !s.IsSubscribed(clean) {
		return coreabi.PodcastShow{}, fmt.Errorf("show no longer subscribed")
	}
	client := &http.Client{
		Timeout: 20 * time.Second,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 5 {
				return fmt.Errorf("too many redirects")
			}
			if !strings.EqualFold(req.URL.Scheme, "https") {
				return fmt.Errorf("refusing redirect to non-HTTPS URL")
			}
			return nil
		},
	}
	req, err := http.NewRequest(http.MethodGet, clean, nil)
	if err != nil {
		return coreabi.PodcastShow{}, err
	}
	req.Header.Set("User-Agent", "Scena/1.0 (Linux)")
	resp, err := client.Do(req)
	if err != nil {
		return coreabi.PodcastShow{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return coreabi.PodcastShow{}, fmt.Errorf("HTTP %d fetching %s", resp.StatusCode, parsed.Host)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, MaxPodcastFeedBytes+1))
	if err != nil {
		return coreabi.PodcastShow{}, err
	}
	if len(raw) > MaxPodcastFeedBytes {
		return coreabi.PodcastShow{}, fmt.Errorf("feed exceeds 5 MB limit")
	}
	return s.addFeedBytesInternal(raw, clean, false, onlyIfSubscribed)
}

// RefreshRemoteFeeds refreshes all subscribed HTTPS feeds (skipping synthetic local.invalid feeds
// and any show unsubscribed while in flight).
func (s *PodcastStore) RefreshRemoteFeeds(targets []coreabi.PodcastShow) (updated int, failed []string) {
	for _, show := range targets {
		if !strings.HasPrefix(strings.ToLower(show.FeedURL), "https://") || strings.Contains(strings.ToLower(show.FeedURL), "local.invalid/") {
			continue
		}
		if !s.IsSubscribed(show.FeedURL) {
			continue
		}
		if _, err := s.RefreshShowHTTPS(show.FeedURL); err != nil {
			if strings.Contains(err.Error(), "no longer subscribed") {
				continue
			}
			failed = append(failed, fmt.Sprintf("%s: %v", show.Title, err))
			continue
		}
		updated++
	}
	return updated, failed
}

// ImportOPMLBytes parses OPML bytes via Rust core and atomically persists new placeholder subscriptions.
func (s *PodcastStore) ImportOPMLBytes(raw []byte) ([]coreabi.OPMLSubscription, int, error) {
	if s.kernel == nil {
		return nil, 0, fmt.Errorf("Rust core kernel unavailable")
	}
	subs, err := s.kernel.ParseOPMLBytes(raw)
	if err != nil {
		return nil, 0, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.paused {
		return nil, 0, fmt.Errorf("podcast persistence paused (fail-closed): %s", s.corruptError)
	}
	nextShows := slices.Clone(s.doc.Shows)
	added := 0
	for _, sub := range subs {
		if sub.FeedURL == "" {
			continue
		}
		if slices.ContainsFunc(nextShows, func(existing coreabi.PodcastShow) bool {
			return existing.FeedURL == sub.FeedURL
		}) {
			continue
		}
		sum := sha256.Sum256([]byte(sub.FeedURL))
		title := sub.Title
		if title == "" {
			title = sub.FeedURL
		}
		nextShows = append(nextShows, coreabi.PodcastShow{
			ID:       fmt.Sprintf("pod-%s", hex.EncodeToString(sum[:8])),
			FeedURL:  sub.FeedURL,
			Title:    title,
			Author:   "Imported from OPML",
			Episodes: []coreabi.PodcastEpisode{},
		})
		added++
	}
	if added > 0 {
		nextDoc := models.PodcastStoreDocument{SchemaVersion: s.doc.SchemaVersion, Shows: nextShows}
		if err := s.saveDocLocked(nextDoc); err != nil {
			return nil, 0, err
		}
		s.doc = nextDoc
	}
	return subs, added, nil
}

// RemoveShow removes a subscribed podcast atomically without mutating memory on failure.
func (s *PodcastStore) RemoveShow(id string) error {
	_, err := s.RemoveShowByIDOrFeed(id, "")
	return err
}

// RemoveShowByIDOrFeed removes a show matching id OR feedURL (handles SHA-256 -> FNV ID swaps during OPML refresh).
// Returns (true, nil) only when a matching subscription was actually removed.
func (s *PodcastStore) RemoveShowByIDOrFeed(id, feedURL string) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.paused {
		return false, fmt.Errorf("podcast persistence paused (fail-closed): %s", s.corruptError)
	}
	origLen := len(s.doc.Shows)
	nextShows := slices.DeleteFunc(slices.Clone(s.doc.Shows), func(show coreabi.PodcastShow) bool {
		return (id != "" && show.ID == id) || (feedURL != "" && show.FeedURL == feedURL)
	})
	if len(nextShows) == origLen {
		return false, nil
	}
	nextDoc := models.PodcastStoreDocument{SchemaVersion: s.doc.SchemaVersion, Shows: nextShows}
	if err := s.saveDocLocked(nextDoc); err != nil {
		return false, err
	}
	s.doc = nextDoc
	return true, nil
}
