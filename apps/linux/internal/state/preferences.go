package state

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"

	"github.com/xiaolai/scena/apps/linux/generated"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
)

// PreferencesStore manages atomic mutex-guarded user preferences under XDG_CONFIG_HOME/scena.
type PreferencesStore struct {
	mu           sync.RWMutex
	configDir    string
	dataDir      string
	path         string
	current      models.Preferences
	corruptError string
	paused       bool
}

// DefaultPreferences returns safe cross-platform defaults sourced from Spina generated constants (Douban OFF by default).
func DefaultPreferences(dataDir string) models.Preferences {
	defaultDockAnim := generated.DefaultDockAnimationEnabled
	defaultPreCue := generated.DefaultTubeWallPreCueEnabled
	defaultCrossfade := generated.DefaultTubeWallAudioCrossfade
	defaultRestoreWin := generated.DefaultRestoreWindowOnLeaveVideo
	defaultStyle := "build_echo"
	if !defaultDockAnim {
		defaultStyle = "off"
	}
	return models.Preferences{
		Theme:                        generated.DefaultAppearanceMode,
		Volume:                       generated.DefaultVolume,
		PlaybackSpeed:                generated.DefaultPlaybackSpeed,
		AutoNextEpisode:              generated.DefaultAutoNextEpisode,
		LoopEnabled:                  generated.DefaultLoopEnabled,
		DockAnimationEnabled:         &defaultDockAnim,
		TrayAnimationStyle:           defaultStyle,
		DoubanEnabled:                false,
		LibraryFolders:               []string{},
		DisabledChannelIDs:           []string{},
		IsolatedChannelIDs:           []string{},
		SecretChannelIDs:             []string{},
		SelectedRegionByID:           map[string]string{},
		ExtraAllowedHosts:            map[string][]string{},
		WidevineCDMPath:              "",
		ImdbDatabasePath:             filepath.Join(dataDir, "imdb-ratings.sqlite"),
		LastRoute:                    "recently-enjoyed",
		SecondarySubtitleTopAnchored: generated.DefaultSecondarySubtitleTopAnchored,
		ScreenshotIncludeSubtitles:   generated.DefaultScreenshotIncludeSubtitles,
		WallLayout:                   generated.DefaultTubeWallLayoutStyle,
		WallDirectorPacingPreset:     "balanced",
		WallMinHoldSec:               generated.DefaultTubeWallMinHoldSec,
		WallMaxHoldSec:               generated.DefaultTubeWallMaxHoldSec,
		WallCooldownSec:              generated.DefaultTubeWallCooldownSec,
		WallPreCueEnabled:            &defaultPreCue,
		WallAudioCrossfade:           &defaultCrossfade,
		WallFavoritesDir:             generated.DefaultTubeWallFavoritesDir,
		AudioEQPreset:                generated.DefaultAudioEQPreset,
		AudioEQEnabled:               generated.DefaultAudioEQEnabled,
		WindowAspectFitMode:          generated.DefaultWindowAspectFitMode,
		RestoreWindowOnLeaveVideo:    &defaultRestoreWin,
		AutoCropBlackBars:            generated.DefaultAutoCropBlackBars,
	}
}

// XDGDirs returns (configDir, dataDir) following the XDG Base Directory Specification.
func XDGDirs() (string, string) {
	cfgBase := os.Getenv("XDG_CONFIG_HOME")
	if cfgBase == "" {
		if h, err := os.UserHomeDir(); err == nil {
			cfgBase = filepath.Join(h, ".config")
		} else {
			cfgBase = "."
		}
	}
	dataBase := os.Getenv("XDG_DATA_HOME")
	if dataBase == "" {
		if h, err := os.UserHomeDir(); err == nil {
			dataBase = filepath.Join(h, ".local", "share")
		} else {
			dataBase = "."
		}
	}
	return filepath.Join(cfgBase, "scena"), filepath.Join(dataBase, "scena")
}

// NewPreferencesStore loads preferences.json or initializes defaults. Corrupt files fail closed with a backup copy.
func NewPreferencesStore(configDir, dataDir string) *PreferencesStore {
	if configDir == "" || dataDir == "" {
		defCfg, defData := XDGDirs()
		if configDir == "" {
			configDir = defCfg
		}
		if dataDir == "" {
			dataDir = defData
		}
	}
	s := &PreferencesStore{
		configDir: configDir,
		dataDir:   dataDir,
		path:      filepath.Join(configDir, "preferences.json"),
		current:   DefaultPreferences(dataDir),
	}
	s.load()
	return s
}

func (s *PreferencesStore) load() {
	var raw []byte
	if k := coreabi.Shared(); k != nil {
		if res, err := k.LoadPreferences(s.path); err == nil {
			if !res.Exists {
				return
			}
			if res.Corrupt {
				s.paused = true
				msg := "Preferences file was corrupt (writes paused to prevent data loss)"
				if res.Error != nil && *res.Error != "" {
					msg = *res.Error
				}
				if res.BackupPath != nil && *res.BackupPath != "" {
					msg = fmt.Sprintf("%s (backup: %s)", msg, filepath.Base(*res.BackupPath))
				}
				s.corruptError = msg
				return
			}
			raw = res.Preferences
		}
	}
	if len(raw) == 0 {
		var err error
		raw, err = os.ReadFile(s.path)
		if err != nil {
			return
		}
	}
	var loaded models.Preferences
	if err := json.Unmarshal(raw, &loaded); err != nil {
		s.paused = true
		backup := s.path + ".corrupt.bak"
		if bErr := os.WriteFile(backup, raw, 0o600); bErr != nil {
			s.corruptError = fmt.Sprintf("Preferences file corrupt and backup failed (writes paused): %v", bErr)
			return
		}
		s.corruptError = fmt.Sprintf("Preferences file was corrupt and backed up to %s (writes paused to prevent data loss): %v", filepath.Base(backup), err)
		return
	}
	if loaded.Theme != "light" && loaded.Theme != "dark" && loaded.Theme != "system" {
		loaded.Theme = "dark"
	}
	if loaded.Volume < 0 {
		loaded.Volume = 0
	} else if loaded.Volume > 2.0 {
		loaded.Volume = 2.0
	}
	if loaded.PlaybackSpeed < 0.25 {
		loaded.PlaybackSpeed = 0.25
	} else if loaded.PlaybackSpeed > 4.0 {
		loaded.PlaybackSpeed = 4.0
	}
	if loaded.LibraryFolders == nil {
		loaded.LibraryFolders = []string{}
	}
	if loaded.DisabledChannelIDs == nil {
		loaded.DisabledChannelIDs = []string{}
	}
	if loaded.IsolatedChannelIDs == nil {
		loaded.IsolatedChannelIDs = []string{}
	}
	if loaded.SecretChannelIDs == nil {
		loaded.SecretChannelIDs = []string{}
	}
	if loaded.SelectedRegionByID == nil {
		loaded.SelectedRegionByID = map[string]string{}
	}
	if loaded.ExtraAllowedHosts == nil {
		loaded.ExtraAllowedHosts = map[string][]string{}
	}
	if loaded.ImdbDatabasePath == "" {
		loaded.ImdbDatabasePath = filepath.Join(s.dataDir, "imdb-ratings.sqlite")
	}
	loaded.WindowAspectFitMode = normalizeWindowAspectFitMode(loaded.WindowAspectFitMode)
	s.current = loaded
}

func (s *PreferencesStore) ConfigDir() string          { return s.configDir }
func (s *PreferencesStore) DataDir() string            { return s.dataDir }
func (s *PreferencesStore) Path() string               { return s.path }
func (s *PreferencesStore) WebChannelsRoot() string    { return filepath.Join(s.dataDir, "webchannels") }
func (s *PreferencesStore) WatchHistoryPath() string   { return filepath.Join(s.dataDir, "watch-history.json") }
func (s *PreferencesStore) PodcastsPath() string       { return filepath.Join(s.dataDir, "podcasts.json") }
func (s *PreferencesStore) WallFavoritesPath() string  { return filepath.Join(s.dataDir, "wall-favorites.json") }
func (s *PreferencesStore) WallTastePath() string      { return filepath.Join(s.dataDir, "wall-taste-profile.json") }
func (s *PreferencesStore) WallFeedsPath() string      { return filepath.Join(s.dataDir, "wall-feeds.json") }
func (s *PreferencesStore) WidevineDefaultDir() string { return filepath.Join(s.dataDir, "widevine") }

// WallPacingDefaults returns (minHoldSec, maxHoldSec, cooldownSec) for calm, balanced, or energetic presets.
func WallPacingDefaults(preset string) (minHold, maxHold, cooldown float64) {
	if k := coreabi.Shared(); k != nil {
		var resp struct {
			MinHoldSec  float64 `json:"minHoldSec"`
			MaxHoldSec  float64 `json:"maxHoldSec"`
			CooldownSec float64 `json:"cooldownSec"`
		}
		if err := k.Dispatch("wall.director_decide", map[string]any{
			"action": "timings",
			"preset": preset,
		}, &resp); err == nil {
			return resp.MinHoldSec, resp.MaxHoldSec, resp.CooldownSec
		}
	}
	switch strings.ToLower(strings.TrimSpace(preset)) {
	case "calm":
		return 25, 60, 60
	case "energetic":
		return 6, 18, 15
	default:
		return generated.DefaultTubeWallMinHoldSec, generated.DefaultTubeWallMaxHoldSec, generated.DefaultTubeWallCooldownSec
	}
}

// ResolvedWallFavoritesDir returns the configured favorites output directory with leading "~/" expanded.
func (s *PreferencesStore) ResolvedWallFavoritesDir() string {
	s.mu.RLock()
	raw := strings.TrimSpace(s.current.WallFavoritesDir)
	s.mu.RUnlock()
	if raw == "" {
		raw = generated.DefaultTubeWallFavoritesDir
	}
	if strings.HasPrefix(raw, "~/") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			return filepath.Join(home, raw[2:])
		}
	}
	return raw
}

// WallPreCueEnabled returns whether Heat Director pre-cueing is enabled (defaults to Spina default).
func (s *PreferencesStore) WallPreCueEnabled() bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.current.WallPreCueEnabled == nil {
		return generated.DefaultTubeWallPreCueEnabled
	}
	return *s.current.WallPreCueEnabled
}

// WallAudioCrossfadeEnabled returns whether 400ms equal-power audio crossfade is enabled.
func (s *PreferencesStore) WallAudioCrossfadeEnabled() bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.current.WallAudioCrossfade == nil {
		return generated.DefaultTubeWallAudioCrossfade
	}
	return *s.current.WallAudioCrossfade
}

func normalizeWindowAspectFitMode(mode string) string {
	switch strings.TrimSpace(mode) {
	case "off", "onVideoStart", "fitAndLock":
		return strings.TrimSpace(mode)
	default:
		return generated.DefaultWindowAspectFitMode
	}
}

// WindowAspectFitMode returns the normalized window-fit policy ("off", "onVideoStart", or "fitAndLock").
func (s *PreferencesStore) WindowAspectFitMode() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return normalizeWindowAspectFitMode(s.current.WindowAspectFitMode)
}

// RestoreWindowOnLeaveVideo reports whether leaving Cinema restores the saved browse window size.
func (s *PreferencesStore) RestoreWindowOnLeaveVideo() bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.current.RestoreWindowOnLeaveVideo == nil {
		return generated.DefaultRestoreWindowOnLeaveVideo
	}
	return *s.current.RestoreWindowOnLeaveVideo
}

func (s *PreferencesStore) CorruptError() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.corruptError
}

func (s *PreferencesStore) IsPaused() bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.paused
}

func (s *PreferencesStore) Snapshot() models.Preferences {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return clonePrefs(s.current)
}

func (s *PreferencesStore) withFileLock(fn func() error) error {
	dir := filepath.Dir(s.path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	f, err := os.OpenFile(s.path+".lock", os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	defer f.Close()
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	defer func() { _ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN) }()
	return fn()
}

func (s *PreferencesStore) readDiskDisabledPluginIDs() ([]string, bool, error) {
	raw, err := os.ReadFile(s.path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, false, nil
		}
		return nil, false, err
	}
	var partial struct {
		DisabledPluginIDs []string `json:"disabledPluginIDs"`
	}
	if err := json.Unmarshal(raw, &partial); err != nil {
		return nil, false, err
	}
	return partial.DisabledPluginIDs, true, nil
}

func (s *PreferencesStore) Update(mutator func(p *models.Preferences)) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.paused {
		return fmt.Errorf("preferences writes refused (fail-closed): %s", s.corruptError)
	}
	return s.withFileLock(func() error {
		next := clonePrefs(s.current)
		// Preserve CLI plugin enable/disable updates written since this store loaded.
		if diskDisabled, exists, err := s.readDiskDisabledPluginIDs(); err != nil {
			return fmt.Errorf("preferences writes refused (fail-closed): %w", err)
		} else if exists {
			next.DisabledPluginIDs = slices.Clone(diskDisabled)
		}
		mutator(&next)
		if k := coreabi.Shared(); k != nil {
			if encoded, mErr := json.Marshal(next); mErr == nil {
				var obj map[string]any
				if json.Unmarshal(encoded, &obj) == nil {
					var validated struct {
						Normalized map[string]any `json:"normalized"`
					}
					if vErr := k.Dispatch("preferences.validate", map[string]any{"preferences": obj}, &validated); vErr == nil && len(validated.Normalized) > 0 {
						obj = validated.Normalized
					}
					if saved, sErr := k.SavePreferences(s.path, obj); sErr == nil {
						if len(saved.Preferences) > 0 {
							var norm models.Preferences
							if json.Unmarshal(saved.Preferences, &norm) == nil {
								next = norm
							}
						}
						_ = os.Chmod(s.path, 0o600)
						s.current = next
						return nil
					}
				}
			}
		}
		if err := writeJSONAtomic(s.path, next); err != nil {
			return err
		}
		s.current = next
		return nil
	})
}

func clonePrefs(src models.Preferences) models.Preferences {
	cp := src
	cp.LibraryFolders = slices.Clone(src.LibraryFolders)
	cp.DisabledChannelIDs = slices.Clone(src.DisabledChannelIDs)
	cp.DisabledPluginIDs = slices.Clone(src.DisabledPluginIDs)
	cp.IsolatedChannelIDs = slices.Clone(src.IsolatedChannelIDs)
	cp.SecretChannelIDs = slices.Clone(src.SecretChannelIDs)
	cp.MutedChannelIDs = slices.Clone(src.MutedChannelIDs)
	cp.PlayedPodcastEpisodeIDs = slices.Clone(src.PlayedPodcastEpisodeIDs)
	cp.VideoWallTiles = slices.Clone(src.VideoWallTiles)
	cp.WallBookmarks = slices.Clone(src.WallBookmarks)
	cp.WallCollections = slices.Clone(src.WallCollections)
	cp.PodcastSpeedByShow = make(map[string]float64, len(src.PodcastSpeedByShow))
	for k, v := range src.PodcastSpeedByShow {
		cp.PodcastSpeedByShow[k] = v
	}
	cp.PodcastResumeByEpisode = make(map[string]float64, len(src.PodcastResumeByEpisode))
	for k, v := range src.PodcastResumeByEpisode {
		cp.PodcastResumeByEpisode[k] = v
	}
	cp.SelectedRegionByID = make(map[string]string, len(src.SelectedRegionByID))
	for k, v := range src.SelectedRegionByID {
		cp.SelectedRegionByID[k] = v
	}
	cp.ExtraAllowedHosts = make(map[string][]string, len(src.ExtraAllowedHosts))
	for k, v := range src.ExtraAllowedHosts {
		cp.ExtraAllowedHosts[k] = slices.Clone(v)
	}
	cp.CustomUserAgentByChannel = make(map[string]string, len(src.CustomUserAgentByChannel))
	for k, v := range src.CustomUserAgentByChannel {
		cp.CustomUserAgentByChannel[k] = v
	}
	cp.WatchedLocalPaths = slices.Clone(src.WatchedLocalPaths)
	if src.PreferDarkThemeOnWebsites != nil {
		b := *src.PreferDarkThemeOnWebsites
		cp.PreferDarkThemeOnWebsites = &b
	}
	if src.DockAnimationEnabled != nil {
		b := *src.DockAnimationEnabled
		cp.DockAnimationEnabled = &b
	}
	if src.AutoCheckUpdates != nil {
		b := *src.AutoCheckUpdates
		cp.AutoCheckUpdates = &b
	}
	if src.WallPreCueEnabled != nil {
		b := *src.WallPreCueEnabled
		cp.WallPreCueEnabled = &b
	}
	if src.WallAudioCrossfade != nil {
		b := *src.WallAudioCrossfade
		cp.WallAudioCrossfade = &b
	}
	if src.RestoreWindowOnLeaveVideo != nil {
		b := *src.RestoreWindowOnLeaveVideo
		cp.RestoreWindowOnLeaveVideo = &b
	}
	return cp
}

func (s *PreferencesStore) IsChannelEnabled(pluginID string) bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return !slices.Contains(s.current.DisabledChannelIDs, pluginID)
}

func (s *PreferencesStore) SetChannelEnabled(pluginID string, enabled bool) error {
	return s.Update(func(p *models.Preferences) {
		p.DisabledChannelIDs = slices.DeleteFunc(p.DisabledChannelIDs, func(id string) bool {
			return id == pluginID
		})
		if !enabled {
			p.DisabledChannelIDs = append(p.DisabledChannelIDs, pluginID)
		}
	})
}

func (s *PreferencesStore) IsPluginEnabled(pluginID string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	disabled := s.current.DisabledPluginIDs
	if diskDisabled, exists, err := s.readDiskDisabledPluginIDs(); err != nil {
		return false
	} else if exists {
		disabled = diskDisabled
		s.current.DisabledPluginIDs = slices.Clone(diskDisabled)
	}
	return !slices.ContainsFunc(disabled, func(id string) bool {
		return strings.EqualFold(id, pluginID)
	})
}

func (s *PreferencesStore) SetPluginEnabled(pluginID string, enabled bool) error {
	return s.Update(func(p *models.Preferences) {
		p.DisabledPluginIDs = slices.DeleteFunc(p.DisabledPluginIDs, func(id string) bool {
			return strings.EqualFold(id, pluginID)
		})
		if !enabled {
			p.DisabledPluginIDs = append(p.DisabledPluginIDs, pluginID)
		}
	})
}

func (s *PreferencesStore) IsChannelIsolated(pluginID string) bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return slices.Contains(s.current.IsolatedChannelIDs, pluginID)
}

func (s *PreferencesStore) SetChannelIsolated(pluginID string, isolated bool) error {
	return s.Update(func(p *models.Preferences) {
		p.IsolatedChannelIDs = slices.DeleteFunc(p.IsolatedChannelIDs, func(id string) bool {
			return id == pluginID
		})
		if isolated {
			p.IsolatedChannelIDs = append(p.IsolatedChannelIDs, pluginID)
		}
	})
}

func (s *PreferencesStore) IsChannelSecret(pluginID string) bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return slices.Contains(s.current.SecretChannelIDs, pluginID)
}

func (s *PreferencesStore) SetChannelSecret(pluginID string, secret bool) error {
	return s.Update(func(p *models.Preferences) {
		p.SecretChannelIDs = slices.DeleteFunc(p.SecretChannelIDs, func(id string) bool {
			return id == pluginID
		})
		if secret {
			p.SecretChannelIDs = append(p.SecretChannelIDs, pluginID)
		}
	})
}

func (s *PreferencesStore) RemoveLibraryFolder(folder string) error {
	return s.Update(func(p *models.Preferences) {
		p.LibraryFolders = slices.DeleteFunc(p.LibraryFolders, func(f string) bool {
			return f == folder
		})
	})
}

func (s *PreferencesStore) RemoveExtraAllowedHost(pluginID, host string) error {
	host = strings.TrimSpace(strings.ToLower(host))
	return s.Update(func(p *models.Preferences) {
		if p.ExtraAllowedHosts == nil {
			return
		}
		p.ExtraAllowedHosts[pluginID] = slices.DeleteFunc(p.ExtraAllowedHosts[pluginID], func(h string) bool {
			return strings.EqualFold(h, host)
		})
		if len(p.ExtraAllowedHosts[pluginID]) == 0 {
			delete(p.ExtraAllowedHosts, pluginID)
		}
	})
}

func (s *PreferencesStore) GetSelectedRegion(pluginID, fallback string) string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if v, ok := s.current.SelectedRegionByID[pluginID]; ok && v != "" {
		return v
	}
	return fallback
}

func (s *PreferencesStore) SetSelectedRegion(pluginID, regionID string) error {
	return s.Update(func(p *models.Preferences) {
		if p.SelectedRegionByID == nil {
			p.SelectedRegionByID = map[string]string{}
		}
		p.SelectedRegionByID[pluginID] = regionID
	})
}

func (s *PreferencesStore) GetExtraAllowedHosts(pluginID string) []string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return slices.Clone(s.current.ExtraAllowedHosts[pluginID])
}

func (s *PreferencesStore) AddExtraAllowedHost(pluginID, host string) error {
	host = strings.TrimSpace(strings.ToLower(host))
	if host == "" {
		return nil
	}
	return s.Update(func(p *models.Preferences) {
		if p.ExtraAllowedHosts == nil {
			p.ExtraAllowedHosts = map[string][]string{}
		}
		if !slices.Contains(p.ExtraAllowedHosts[pluginID], host) {
			p.ExtraAllowedHosts[pluginID] = append(p.ExtraAllowedHosts[pluginID], host)
		}
	})
}

// PreferDarkThemeOnWebsites mirrors macOS default: enabled when unset on legacy configs.
func (s *PreferencesStore) PreferDarkThemeOnWebsites() bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.current.PreferDarkThemeOnWebsites == nil {
		return true
	}
	return *s.current.PreferDarkThemeOnWebsites
}

func (s *PreferencesStore) SetPreferDarkThemeOnWebsites(enabled bool) error {
	return s.Update(func(p *models.Preferences) {
		v := enabled
		p.PreferDarkThemeOnWebsites = &v
	})
}

func normalizeTrayAnimationStyle(style string, fallbackEnabled bool) string {
	switch strings.ToLower(strings.TrimSpace(style)) {
	case "build_echo":
		return "build_echo"
	case "depth_shimmer":
		return "depth_shimmer"
	case "off":
		return "off"
	default:
		if fallbackEnabled {
			return "build_echo"
		}
		return "off"
	}
}

// DockAnimationEnabled defaults to Spina's generated default when unset on legacy configs.
func (s *PreferencesStore) DockAnimationEnabled() bool {
	return s.TrayAnimationStyle() != "off"
}

// TrayAnimationStyle returns "build_echo", "depth_shimmer", or "off", migrating legacy DockAnimationEnabled.
func (s *PreferencesStore) TrayAnimationStyle() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	fallback := generated.DefaultDockAnimationEnabled
	if s.current.DockAnimationEnabled != nil {
		fallback = *s.current.DockAnimationEnabled
	}
	return normalizeTrayAnimationStyle(s.current.TrayAnimationStyle, fallback)
}

func (s *PreferencesStore) SetTrayAnimationStyle(style string) error {
	normalized := normalizeTrayAnimationStyle(style, true)
	return s.Update(func(p *models.Preferences) {
		p.TrayAnimationStyle = normalized
		v := normalized != "off"
		p.DockAnimationEnabled = &v
	})
}

func (s *PreferencesStore) SetDockAnimationEnabled(enabled bool) error {
	if enabled {
		return s.SetTrayAnimationStyle("build_echo")
	}
	return s.SetTrayAnimationStyle("off")
}

func (s *PreferencesStore) GetCustomUserAgent(pluginID string) string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return strings.TrimSpace(s.current.CustomUserAgentByChannel[pluginID])
}

func (s *PreferencesStore) SetCustomUserAgent(pluginID, ua string) error {
	ua = strings.TrimSpace(ua)
	return s.Update(func(p *models.Preferences) {
		if p.CustomUserAgentByChannel == nil {
			p.CustomUserAgentByChannel = map[string]string{}
		}
		if ua == "" {
			delete(p.CustomUserAgentByChannel, pluginID)
			return
		}
		p.CustomUserAgentByChannel[pluginID] = ua
	})
}

func (s *PreferencesStore) IsLocalWatched(path string) bool {
	clean := filepath.Clean(strings.TrimSpace(path))
	if clean == "" {
		return false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	return slices.Contains(s.current.WatchedLocalPaths, clean)
}

func (s *PreferencesStore) SetLocalWatched(path string, watched bool) error {
	clean := filepath.Clean(strings.TrimSpace(path))
	if clean == "" {
		return nil
	}
	return s.Update(func(p *models.Preferences) {
		p.WatchedLocalPaths = slices.DeleteFunc(p.WatchedLocalPaths, func(cur string) bool {
			return cur == clean
		})
		if watched {
			p.WatchedLocalPaths = append(p.WatchedLocalPaths, clean)
		}
	})
}

func writeJSONAtomic(targetPath string, value any) error {
	dir := filepath.Dir(targetPath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".scena-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	success := false
	defer func() {
		if !success {
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Chmod(tmpPath, 0o600); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, targetPath); err != nil {
		return err
	}
	success = true
	return nil
}
