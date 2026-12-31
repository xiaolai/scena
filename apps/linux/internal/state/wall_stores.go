package state

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

// WallFavoritesDocument stores Video Wall regular and super favorites atomically.
type WallFavoritesDocument struct {
	SchemaVersion  int      `json:"schemaVersion"`
	Favorites      []string `json:"favorites"`
	SuperFavorites []string `json:"superFavorites"`
}

// WallFavoritesStore provides mutex-guarded JSON persistence for Video Wall favorites and super favorites.
type WallFavoritesStore struct {
	mu           sync.Mutex
	path         string
	doc          WallFavoritesDocument
	corruptError string
	paused       bool
}

func NewWallFavoritesStore(filePath string) *WallFavoritesStore {
	s := &WallFavoritesStore{
		path: filePath,
		doc: WallFavoritesDocument{
			SchemaVersion:  1,
			Favorites:      []string{},
			SuperFavorites: []string{},
		},
	}
	s.Reload()
	return s
}

func (s *WallFavoritesStore) Reload() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if k := coreabi.Shared(); k != nil {
		var resp struct {
			Exists     bool                  `json:"exists"`
			Corrupt    bool                  `json:"corrupt"`
			BackupPath string                `json:"backupPath"`
			Error      string                `json:"error"`
			Document   WallFavoritesDocument `json:"document"`
		}
		if err := k.Dispatch("wall.favorites_load", map[string]any{"filePath": s.path, "dialect": "linux"}, &resp); err == nil {
			if resp.Corrupt {
				s.paused = true
				s.corruptError = resp.Error
				return
			}
			if !resp.Exists {
				return
			}
			if resp.Document.SchemaVersion <= 0 {
				resp.Document.SchemaVersion = 1
			}
			if resp.Document.Favorites == nil {
				resp.Document.Favorites = []string{}
			}
			if resp.Document.SuperFavorites == nil {
				resp.Document.SuperFavorites = []string{}
			}
			s.doc = resp.Document
			s.corruptError = ""
			s.paused = false
			return
		}
	}
	raw, err := os.ReadFile(s.path)
	if err != nil {
		if !os.IsNotExist(err) {
			s.paused = true
			s.corruptError = fmt.Sprintf("Failed to read favorites store: %v", err)
		}
		return
	}
	var doc WallFavoritesDocument
	if err := json.Unmarshal(raw, &doc); err != nil {
		backup := s.path + ".corrupt.bak"
		_ = os.WriteFile(backup, raw, 0o600)
		s.paused = true
		s.corruptError = fmt.Sprintf("Favorites store corrupt (backed up to %s); writes paused.", filepath.Base(backup))
		return
	}
	if doc.SchemaVersion <= 0 {
		doc.SchemaVersion = 1
	}
	if doc.Favorites == nil {
		doc.Favorites = []string{}
	}
	if doc.SuperFavorites == nil {
		doc.SuperFavorites = []string{}
	}
	s.doc = doc
	s.corruptError = ""
	s.paused = false
}

func (s *WallFavoritesStore) CorruptError() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.corruptError
}

func (s *WallFavoritesStore) Favorites() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.doc.Favorites)
}

func (s *WallFavoritesStore) SuperFavorites() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.doc.SuperFavorites)
}

func (s *WallFavoritesStore) IsFavorite(src string) bool {
	clean := strings.TrimSpace(src)
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Contains(s.doc.Favorites, clean) || slices.Contains(s.doc.SuperFavorites, clean)
}

func (s *WallFavoritesStore) IsSuperFavorite(src string) bool {
	clean := strings.TrimSpace(src)
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Contains(s.doc.SuperFavorites, clean)
}

func (s *WallFavoritesStore) SetFavorite(src string, on bool) error {
	clean := strings.TrimSpace(src)
	if clean == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.paused {
		return fmt.Errorf("favorites persistence paused: %s", s.corruptError)
	}
	next := s.doc
	next.Favorites = slices.DeleteFunc(slices.Clone(s.doc.Favorites), func(v string) bool { return v == clean })
	next.SuperFavorites = slices.Clone(s.doc.SuperFavorites)
	if on {
		next.Favorites = append(next.Favorites, clean)
	} else {
		next.SuperFavorites = slices.DeleteFunc(next.SuperFavorites, func(v string) bool { return v == clean })
	}
	if err := saveWallFavoritesAtomic(s.path, next); err != nil {
		return err
	}
	s.doc = next
	return nil
}

func saveWallFavoritesAtomic(path string, doc WallFavoritesDocument) error {
	if k := coreabi.Shared(); k != nil {
		if err := k.Dispatch("wall.favorites_save", map[string]any{
			"filePath": path,
			"dialect":  "linux",
			"document": doc,
		}, nil); err == nil {
			return nil
		}
	}
	return writeJSONAtomic(path, doc)
}

func (s *WallFavoritesStore) SetSuperFavorite(src string, on bool) error {
	clean := strings.TrimSpace(src)
	if clean == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.paused {
		return fmt.Errorf("favorites persistence paused: %s", s.corruptError)
	}
	next := s.doc
	next.Favorites = slices.Clone(s.doc.Favorites)
	next.SuperFavorites = slices.DeleteFunc(slices.Clone(s.doc.SuperFavorites), func(v string) bool { return v == clean })
	if on {
		next.SuperFavorites = append(next.SuperFavorites, clean)
		if !slices.Contains(next.Favorites, clean) {
			next.Favorites = append(next.Favorites, clean)
		}
	}
	if err := saveWallFavoritesAtomic(s.path, next); err != nil {
		return err
	}
	s.doc = next
	return nil
}

// WallTasteProfileDocument tracks lightweight local ranking affinities for Video Wall curation.
type WallTasteProfileDocument struct {
	SchemaVersion int                `json:"schemaVersion"`
	TagWeights    map[string]float64 `json:"tagWeights"`
	ChannelBoosts map[string]float64 `json:"channelBoosts"`
	KeepCount     int                `json:"keepCount"`
	SkipCount     int                `json:"skipCount"`
	UpdatedAt     string             `json:"updatedAt,omitempty"`
}

// WallTasteProfileStore persists user keep/skip taste signals atomically.
type WallTasteProfileStore struct {
	mu           sync.Mutex
	path         string
	doc          WallTasteProfileDocument
	corruptError string
	paused       bool
}

func NewWallTasteProfileStore(filePath string) *WallTasteProfileStore {
	s := &WallTasteProfileStore{
		path: filePath,
		doc: WallTasteProfileDocument{
			SchemaVersion: 1,
			TagWeights:    map[string]float64{},
			ChannelBoosts: map[string]float64{},
		},
	}
	s.Reload()
	return s
}

func (s *WallTasteProfileStore) Reload() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if k := coreabi.Shared(); k != nil {
		var resp struct {
			Exists   bool   `json:"exists"`
			Corrupt  bool   `json:"corrupt"`
			Error    string `json:"error"`
			Document struct {
				Version       int                `json:"version"`
				TagScores     map[string]float64 `json:"tagScores"`
				ChannelScores map[string]float64 `json:"channelScores"`
				KeepCount     int                `json:"keepCount"`
				SkipCount     int                `json:"skipCount"`
				UpdatedAt     string             `json:"updatedAt"`
			} `json:"document"`
		}
		if err := k.Dispatch("wall.taste_load", map[string]any{"filePath": s.path}, &resp); err == nil {
			if resp.Corrupt {
				s.paused = true
				s.corruptError = resp.Error
				return
			}
			if !resp.Exists {
				return
			}
			doc := WallTasteProfileDocument{
				SchemaVersion: max(1, resp.Document.Version),
				TagWeights:    resp.Document.TagScores,
				ChannelBoosts: resp.Document.ChannelScores,
				KeepCount:     resp.Document.KeepCount,
				SkipCount:     resp.Document.SkipCount,
				UpdatedAt:     resp.Document.UpdatedAt,
			}
			if doc.TagWeights == nil {
				doc.TagWeights = map[string]float64{}
			}
			if doc.ChannelBoosts == nil {
				doc.ChannelBoosts = map[string]float64{}
			}
			s.doc = doc
			s.corruptError = ""
			s.paused = false
			return
		}
	}
	raw, err := os.ReadFile(s.path)
	if err != nil {
		if !os.IsNotExist(err) {
			s.paused = true
			s.corruptError = fmt.Sprintf("Failed to read taste profile: %v", err)
		}
		return
	}
	var doc WallTasteProfileDocument
	if err := json.Unmarshal(raw, &doc); err != nil {
		backup := s.path + ".corrupt.bak"
		_ = os.WriteFile(backup, raw, 0o600)
		s.paused = true
		s.corruptError = fmt.Sprintf("Taste profile corrupt (backed up to %s); writes paused.", filepath.Base(backup))
		return
	}
	if doc.SchemaVersion <= 0 {
		doc.SchemaVersion = 1
	}
	if doc.TagWeights == nil {
		doc.TagWeights = map[string]float64{}
	}
	if doc.ChannelBoosts == nil {
		doc.ChannelBoosts = map[string]float64{}
	}
	s.doc = doc
	s.corruptError = ""
	s.paused = false
}

func (s *WallTasteProfileStore) Snapshot() WallTasteProfileDocument {
	s.mu.Lock()
	defer s.mu.Unlock()
	cp := s.doc
	cp.TagWeights = make(map[string]float64, len(s.doc.TagWeights))
	for k, v := range s.doc.TagWeights {
		cp.TagWeights[k] = v
	}
	cp.ChannelBoosts = make(map[string]float64, len(s.doc.ChannelBoosts))
	for k, v := range s.doc.ChannelBoosts {
		cp.ChannelBoosts[k] = v
	}
	return cp
}

func (s *WallTasteProfileStore) RecordSignal(tags []string, channel string, delta float64, isKeep bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.paused {
		return fmt.Errorf("taste profile persistence paused: %s", s.corruptError)
	}
	next := s.doc
	next.TagWeights = make(map[string]float64, len(s.doc.TagWeights))
	for k, v := range s.doc.TagWeights {
		next.TagWeights[k] = v
	}
	next.ChannelBoosts = make(map[string]float64, len(s.doc.ChannelBoosts))
	for k, v := range s.doc.ChannelBoosts {
		next.ChannelBoosts[k] = v
	}
	if k := coreabi.Shared(); k != nil {
		var resp struct {
			Document struct {
				Version       int                `json:"version"`
				TagScores     map[string]float64 `json:"tagScores"`
				ChannelScores map[string]float64 `json:"channelScores"`
				KeepCount     int                `json:"keepCount"`
				SkipCount     int                `json:"skipCount"`
				UpdatedAt     string             `json:"updatedAt"`
			} `json:"document"`
		}
		if err := k.Dispatch("wall.taste_record_signal", map[string]any{
			"document": s.doc,
			"tags":     tags,
			"channel":  channel,
			"delta":    delta,
			"isKeep":   isKeep,
			"clampMin": -10.0,
			"clampMax": 10.0,
		}, &resp); err == nil {
			next.SchemaVersion = max(1, resp.Document.Version)
			next.TagWeights = resp.Document.TagScores
			next.ChannelBoosts = resp.Document.ChannelScores
			next.KeepCount = resp.Document.KeepCount
			next.SkipCount = resp.Document.SkipCount
			next.UpdatedAt = resp.Document.UpdatedAt
			if err := saveWallTasteAtomic(s.path, next); err != nil {
				return err
			}
			s.doc = next
			return nil
		}
	}
	for _, rawTag := range tags {
		tag := strings.ToLower(strings.TrimSpace(rawTag))
		if tag == "" {
			continue
		}
		next.TagWeights[tag] = clampWeight(next.TagWeights[tag] + delta)
	}
	if ch := strings.ToLower(strings.TrimSpace(channel)); ch != "" {
		next.ChannelBoosts[ch] = clampWeight(next.ChannelBoosts[ch] + delta)
	}
	if isKeep {
		next.KeepCount++
	} else {
		next.SkipCount++
	}
	next.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	if err := saveWallTasteAtomic(s.path, next); err != nil {
		return err
	}
	s.doc = next
	return nil
}

func saveWallTasteAtomic(path string, doc WallTasteProfileDocument) error {
	if k := coreabi.Shared(); k != nil {
		if err := k.Dispatch("wall.taste_save", map[string]any{
			"filePath": path,
			"dialect":  "linux",
			"document": doc,
		}, nil); err == nil {
			return nil
		}
	}
	return writeJSONAtomic(path, doc)
}

func (s *WallTasteProfileStore) Score(tags []string, channel string) float64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	score := 0.0
	for _, rawTag := range tags {
		score += s.doc.TagWeights[strings.ToLower(strings.TrimSpace(rawTag))]
	}
	if ch := strings.ToLower(strings.TrimSpace(channel)); ch != "" {
		score += s.doc.ChannelBoosts[ch]
	}
	return score
}

func (s *WallTasteProfileStore) Reset() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	next := WallTasteProfileDocument{
		SchemaVersion: 1,
		TagWeights:    map[string]float64{},
		ChannelBoosts: map[string]float64{},
		UpdatedAt:     time.Now().UTC().Format(time.RFC3339),
	}
	if err := writeJSONAtomic(s.path, next); err != nil {
		return err
	}
	s.doc = next
	s.paused = false
	s.corruptError = ""
	return nil
}

func clampWeight(v float64) float64 {
	if v < -10 {
		return -10
	}
	if v > 10 {
		return 10
	}
	return v
}

// WallFeedConfig describes a scheduled keyword or channel bucket fetched via scena-ytdlp / yt-dlp.
type WallFeedConfig struct {
	ID              string `json:"id"`
	Name            string `json:"name"`
	QueryOrURL      string `json:"queryOrURL"`
	Mode            string `json:"mode"` // "streamLive" or "offlineNightly"
	ScheduleTime    string `json:"scheduleTime,omitempty"`
	MaxHeight       int    `json:"maxHeight,omitempty"`
	DailyCount      int    `json:"dailyCount,omitempty"`
	KeepDays        int    `json:"keepDays,omitempty"`
	Enabled         bool   `json:"enabled"`
	LastFetchedAt   string `json:"lastFetchedAt,omitempty"`
	LastStatus      string `json:"lastStatus,omitempty"`
	DownloadedCount int64  `json:"downloadedCount,omitempty"`
}

// WallFeedsDocument persists configured Video Wall feed buckets atomically.
type WallFeedsDocument struct {
	SchemaVersion int              `json:"schemaVersion"`
	Feeds         []WallFeedConfig `json:"feeds"`
}

// WallFeedConfigStore provides mutex-guarded JSON persistence for Video Wall feed configurations.
type WallFeedConfigStore struct {
	mu           sync.Mutex
	path         string
	doc          WallFeedsDocument
	corruptError string
	paused       bool
}

func NewWallFeedConfigStore(filePath string) *WallFeedConfigStore {
	s := &WallFeedConfigStore{
		path: filePath,
		doc: WallFeedsDocument{
			SchemaVersion: 1,
			Feeds:         []WallFeedConfig{},
		},
	}
	s.Reload()
	return s
}

func (s *WallFeedConfigStore) Reload() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if k := coreabi.Shared(); k != nil {
		var resp struct {
			Exists   bool   `json:"exists"`
			Corrupt  bool   `json:"corrupt"`
			Error    string `json:"error"`
			Document struct {
				Version int `json:"version"`
				Feeds   []struct {
					ID              string `json:"id"`
					Name            string `json:"name"`
					QueryOrURL      string `json:"queryOrURL"`
					DeliveryMode    string `json:"deliveryMode"`
					ScheduleTime    string `json:"scheduleTime"`
					MaxHeight       int    `json:"maxHeight"`
					DailyCount      int    `json:"dailyCount"`
					KeepDays        int    `json:"keepDays"`
					Enabled         bool   `json:"enabled"`
					LastFetchedAt   string `json:"lastFetchedAt"`
					LastStatus      string `json:"lastStatus"`
					DownloadedCount int64  `json:"downloadedCount"`
				} `json:"feeds"`
			} `json:"document"`
		}
		if err := k.Dispatch("wall.feeds_load", map[string]any{"filePath": s.path}, &resp); err == nil {
			if resp.Corrupt {
				s.paused = true
				s.corruptError = resp.Error
				return
			}
			if !resp.Exists {
				return
			}
			feeds := make([]WallFeedConfig, 0, len(resp.Document.Feeds))
			for _, f := range resp.Document.Feeds {
				feeds = append(feeds, WallFeedConfig{
					ID:              f.ID,
					Name:            f.Name,
					QueryOrURL:      f.QueryOrURL,
					Mode:            f.DeliveryMode,
					ScheduleTime:    f.ScheduleTime,
					MaxHeight:       f.MaxHeight,
					DailyCount:      f.DailyCount,
					KeepDays:        f.KeepDays,
					Enabled:         f.Enabled,
					LastFetchedAt:   f.LastFetchedAt,
					LastStatus:      f.LastStatus,
					DownloadedCount: f.DownloadedCount,
				})
			}
			s.doc = WallFeedsDocument{SchemaVersion: max(1, resp.Document.Version), Feeds: feeds}
			s.corruptError = ""
			s.paused = false
			return
		}
	}
	raw, err := os.ReadFile(s.path)
	if err != nil {
		if !os.IsNotExist(err) {
			s.paused = true
			s.corruptError = fmt.Sprintf("Failed to read wall feeds store: %v", err)
		}
		return
	}
	var doc WallFeedsDocument
	if err := json.Unmarshal(raw, &doc); err != nil {
		backup := s.path + ".corrupt.bak"
		_ = os.WriteFile(backup, raw, 0o600)
		s.paused = true
		s.corruptError = fmt.Sprintf("Wall feeds store corrupt (backed up to %s); writes paused.", filepath.Base(backup))
		return
	}
	if doc.SchemaVersion <= 0 {
		doc.SchemaVersion = 1
	}
	if doc.Feeds == nil {
		doc.Feeds = []WallFeedConfig{}
	}
	s.doc = doc
	s.corruptError = ""
	s.paused = false
}

func (s *WallFeedConfigStore) Feeds() []WallFeedConfig {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.doc.Feeds)
}

func (s *WallFeedConfigStore) Upsert(feed WallFeedConfig) error {
	feed.Name = strings.TrimSpace(feed.Name)
	feed.QueryOrURL = strings.TrimSpace(feed.QueryOrURL)
	if feed.QueryOrURL == "" {
		return fmt.Errorf("feed query or URL is required")
	}
	if feed.ID == "" {
		feed.ID = fmt.Sprintf("feed-%d", time.Now().UnixNano())
	}
	if feed.Name == "" {
		feed.Name = feed.QueryOrURL
	}
	if feed.Mode != "offlineNightly" {
		feed.Mode = "streamLive"
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.paused {
		return fmt.Errorf("wall feeds persistence paused: %s", s.corruptError)
	}
	nextFeeds := slices.Clone(s.doc.Feeds)
	if idx := slices.IndexFunc(nextFeeds, func(cur WallFeedConfig) bool { return cur.ID == feed.ID }); idx >= 0 {
		nextFeeds[idx] = feed
	} else {
		nextFeeds = append(nextFeeds, feed)
	}
	next := WallFeedsDocument{SchemaVersion: s.doc.SchemaVersion, Feeds: nextFeeds}
	if err := saveWallFeedsAtomic(s.path, next); err != nil {
		return err
	}
	s.doc = next
	return nil
}

func saveWallFeedsAtomic(path string, doc WallFeedsDocument) error {
	if k := coreabi.Shared(); k != nil {
		if err := k.Dispatch("wall.feeds_save", map[string]any{
			"filePath": path,
			"dialect":  "linux",
			"document": doc,
		}, nil); err == nil {
			return nil
		}
	}
	return writeJSONAtomic(path, doc)
}

func (s *WallFeedConfigStore) Remove(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.paused {
		return fmt.Errorf("wall feeds persistence paused: %s", s.corruptError)
	}
	nextFeeds := slices.DeleteFunc(slices.Clone(s.doc.Feeds), func(cur WallFeedConfig) bool { return cur.ID == id })
	next := WallFeedsDocument{SchemaVersion: s.doc.SchemaVersion, Feeds: nextFeeds}
	if err := saveWallFeedsAtomic(s.path, next); err != nil {
		return err
	}
	s.doc = next
	return nil
}

func (s *WallFeedConfigStore) MarkFetched(id, status, fetchedAt string) error {
	return s.RecordRun(id, status, 0, fetchedAt)
}

// RecordRun persists feed fetch status and downloaded item count via Rust wall.feed_record_run when available.
func (s *WallFeedConfigStore) RecordRun(id, status string, downloadedCount int64, fetchedAt string) error {
	if downloadedCount < 0 {
		downloadedCount = 0
	}
	if fetchedAt == "" {
		fetchedAt = time.Now().UTC().Format(time.RFC3339)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.paused {
		return fmt.Errorf("wall feeds persistence paused: %s", s.corruptError)
	}
	if k := coreabi.Shared(); k != nil {
		if err := k.RecordWallFeedRun(s.path, id, status, downloadedCount, fetchedAt); err == nil {
			for i := range s.doc.Feeds {
				if s.doc.Feeds[i].ID == id {
					s.doc.Feeds[i].LastFetchedAt = fetchedAt
					s.doc.Feeds[i].LastStatus = status
					s.doc.Feeds[i].DownloadedCount = downloadedCount
					break
				}
			}
			return nil
		}
	}
	nextFeeds := slices.Clone(s.doc.Feeds)
	idx := slices.IndexFunc(nextFeeds, func(cur WallFeedConfig) bool { return cur.ID == id })
	if idx < 0 {
		return nil
	}
	nextFeeds[idx].LastFetchedAt = fetchedAt
	nextFeeds[idx].LastStatus = status
	nextFeeds[idx].DownloadedCount = downloadedCount
	next := WallFeedsDocument{SchemaVersion: s.doc.SchemaVersion, Feeds: nextFeeds}
	if err := saveWallFeedsAtomic(s.path, next); err != nil {
		return err
	}
	s.doc = next
	return nil
}
