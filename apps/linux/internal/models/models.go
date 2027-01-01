package models

import (
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

// ChannelSection mirrors macOS/Windows navigation groupings.
type ChannelSection string

const (
	SectionWatching  ChannelSection = "watching"
	SectionListening ChannelSection = "listening"
	SectionReading   ChannelSection = "reading"
)

// ChannelInfo describes a built-in or plugin streaming channel validated by Rust core.
type ChannelInfo struct {
	Slug          string
	Summary       string
	DataStoreUUID string
	ManifestPath  string
	IsBuiltIn     bool
	IsCustom      bool
	Section       ChannelSection
	Category      string
	MediaKind     string
	CoverAspect   string
	DrmProtected  bool
	IconName      string
	Descriptor    coreabi.WebChannelDescriptor
}

func (c ChannelInfo) PluginID() string { return c.Descriptor.ID }
func (c ChannelInfo) Name() string     { return c.Descriptor.Name }

// Preferences persists user settings atomically under XDG_CONFIG_HOME/scena/preferences.json.
type Preferences struct {
	Theme                           string              `json:"theme"`
	UILanguage                      string              `json:"ui_language,omitempty"`
	Volume                          float64             `json:"volume"`
	PlaybackSpeed                   float64             `json:"playbackSpeed"`
	AutoNextEpisode                 bool                `json:"autoNextEpisode"`
	LoopEnabled                     bool                `json:"loopEnabled"`
	DoubanEnabled                   bool                `json:"doubanEnabled"`
	ShowDoubanInToolbar             bool                `json:"showDoubanInToolbar,omitempty"`
	DoubanEndpoint                  string              `json:"doubanEndpoint,omitempty"`
	DoubanToken                     string              `json:"doubanToken,omitempty"`
	DoubanTokenOrigin               string              `json:"doubanTokenOrigin,omitempty"`
	DoubanBreakerUntilUnix          int64               `json:"doubanBreakerUntilUnix,omitempty"`
	TMDBAPIKey                      string              `json:"tmdbAPIKey,omitempty"`
	TMDBLanguage                    string              `json:"tmdbLanguage,omitempty"`
	TMDBRegion                      string              `json:"tmdbRegion,omitempty"`
	IMDbAutoRefresh                 bool                `json:"imdbAutoRefresh,omitempty"`
	IMDbLastSyncUnix                int64               `json:"imdbLastSyncUnix,omitempty"`
	LibraryFolders                  []string            `json:"libraryFolders"`
	DisabledChannelIDs              []string            `json:"disabledChannelIDs"`
	DisabledPluginIDs               []string            `json:"disabledPluginIDs,omitempty"`
	IsolatedChannelIDs              []string            `json:"isolatedChannelIDs,omitempty"`
	SecretChannelIDs                []string            `json:"secretChannelIDs,omitempty"`
	MutedChannelIDs                 []string            `json:"mutedChannelIDs,omitempty"`
	AllowBackgroundVideoAudio       bool                `json:"allowBackgroundVideoAudio,omitempty"`
	ClearSecretOnExit               bool                `json:"clearSecretOnExit,omitempty"`
	ProfileMigrationNoticeDismissed bool                `json:"profileMigrationNoticeDismissed,omitempty"`
	SelectedRegionByID              map[string]string   `json:"selectedRegionByID"`
	ExtraAllowedHosts               map[string][]string `json:"extraAllowedHosts"`
	WidevineCDMPath                 string              `json:"widevineCDMPath"`
	ImdbDatabasePath                string              `json:"imdbDatabasePath"`
	LastRoute                       string              `json:"lastRoute"`
	SubtitlePath                    string              `json:"subtitlePath,omitempty"`
	SecondarySubtitlePath           string              `json:"secondarySubtitlePath,omitempty"`
	SubtitleOffsetSec               float64             `json:"subtitleOffsetSec,omitempty"`
	SecondarySubtitleOffsetSec      float64             `json:"secondarySubtitleOffsetSec,omitempty"`
	SubtitleFontScale               float64             `json:"subtitleFontScale,omitempty"`
	SubtitleFontFamily              string              `json:"subtitleFontFamily,omitempty"`
	SubtitleWeight                  int                 `json:"subtitleWeight,omitempty"`
	SubtitleColor                   string              `json:"subtitleColor,omitempty"`
	SubtitleBackdrop                string              `json:"subtitleBackdrop,omitempty"`
	SubtitlePosPercent              float64             `json:"subtitlePosPercent,omitempty"`
	SubtitleMarginPx                int                 `json:"subtitleMarginPx,omitempty"`
	SecondarySubtitleTopAnchored    bool                `json:"secondarySubtitleTopAnchored,omitempty"`
	ScreenshotIncludeSubtitles      bool                `json:"screenshotIncludeSubtitles,omitempty"`
	AudioEQEnabled                  bool                `json:"audioEQEnabled,omitempty"`
	AudioEQPreset                   string              `json:"audioEQPreset,omitempty"`
	AudioEQBands                    [10]float64         `json:"audioEQBands,omitempty"`
	AudioBoostPct                   float64             `json:"audioBoostPct,omitempty"`
	AudioDelayMS                    int                 `json:"audioDelayMS,omitempty"`
	AudioDevice                     string              `json:"audioDevice,omitempty"`
	WallLayout                      string              `json:"wallLayout,omitempty"`
	HeatDirectorEnabled             bool                `json:"heatDirectorEnabled,omitempty"`
	WallDirectorPacingPreset        string              `json:"wallDirectorPacingPreset,omitempty"`
	WallMinHoldSec                  float64             `json:"wallMinHoldSec,omitempty"`
	WallMaxHoldSec                  float64             `json:"wallMaxHoldSec,omitempty"`
	WallCooldownSec                 float64             `json:"wallCooldownSec,omitempty"`
	WallPreCueEnabled               *bool               `json:"wallPreCueEnabled,omitempty"`
	WallAudioCrossfade              *bool               `json:"wallAudioCrossfade,omitempty"`
	WallFavoritesDir                string              `json:"wallFavoritesDir,omitempty"`
	VideoWallTiles                  []TubeWallTile      `json:"videoWallTiles,omitempty"`
	PodcastSpeedByShow              map[string]float64  `json:"podcastSpeedByShow,omitempty"`
	PodcastVoiceClarity             bool                `json:"podcastVoiceClarity,omitempty"`
	PlayedPodcastEpisodeIDs         []string            `json:"playedPodcastEpisodeIDs,omitempty"`
	PodcastResumeByEpisode          map[string]float64  `json:"podcastResumeByEpisode,omitempty"`
	WallBookmarks                   []WallBookmark      `json:"wallBookmarks,omitempty"`
	WallCollections                 []WallCollection    `json:"wallCollections,omitempty"`
	PreferDarkThemeOnWebsites       *bool               `json:"preferDarkThemeOnWebsites,omitempty"`
	DockAnimationEnabled            *bool               `json:"dockAnimationEnabled,omitempty"`
	TrayAnimationStyle              string              `json:"trayAnimationStyle,omitempty"`
	CloseToTray                     bool                `json:"closeToTray,omitempty"`
	WindowWidth                     int                 `json:"windowWidth,omitempty"`
	WindowHeight                    int                 `json:"windowHeight,omitempty"`
	WindowAspectFitMode             string              `json:"windowAspectFitMode,omitempty"`
	RestoreWindowOnLeaveVideo       *bool               `json:"restoreWindowOnLeaveVideo,omitempty"`
	AutoCropBlackBars               bool                `json:"autoCropBlackBars,omitempty"`
	CustomUserAgentByChannel        map[string]string   `json:"customUserAgentByChannel,omitempty"`
	WatchedLocalPaths               []string            `json:"watchedLocalPaths,omitempty"`
	UpdateCheckETag                 string              `json:"updateCheckETag,omitempty"`
	UpdateCheckCachedTag            string              `json:"updateCheckCachedTag,omitempty"`
	UpdateCheckCachedURL            string              `json:"updateCheckCachedURL,omitempty"`
	UpdateCheckLastUnix             int64               `json:"updateCheckLastUnix,omitempty"`
	AutoCheckUpdates                *bool               `json:"autoCheckUpdates,omitempty"`
}

// WallBookmark stores a saved Video Wall position marker.
type WallBookmark struct {
	ID       string  `json:"id"`
	TileID   string  `json:"tileID"`
	Source   string  `json:"source"`
	Title    string  `json:"title"`
	Position float64 `json:"position"`
}

// WallCollection stores a named set of Video Wall tile sources.
type WallCollection struct {
	ID      string   `json:"id"`
	Name    string   `json:"name"`
	Sources []string `json:"sources"`
}

// LocalMediaItem represents a scanned local video/audio file enriched with Rust core metadata.
type LocalMediaItem struct {
	Path        string
	Title       string
	ShowTitle   string
	Kind        string
	Year        *int
	Season      *int
	Episode     *int
	SourceTags  []string
	Plot        string
	// Sidecar/playback flags
	PosterPath     string
	IMDbID         string
	IMDbRating     *float64
	DoubanID       string
	DoubanScore    *float64
	Genres         []string
	Cast           []string
	RuntimeMinutes *int
	SubtitlePaths  []string
}

// PodcastStoreDocument persists podcast subscriptions atomically with mutex guard.
type PodcastStoreDocument struct {
	SchemaVersion int                   `json:"schemaVersion"`
	Shows         []coreabi.PodcastShow `json:"shows"`
}

// TubeWallTile describes a single stream tile on the Video Wall.
// Runtime playback/audio flags are excluded from persistence.
type TubeWallTile struct {
	ID         string  `json:"id"`
	Title      string  `json:"title"`
	Source     string  `json:"source"`
	Subtitle   string  `json:"subtitle"`
	IsAudioOn  bool    `json:"-"`
	IsPlaying  bool    `json:"-"`
	Progress   float64 `json:"progress,omitempty"`
	Duration   float64 `json:"duration,omitempty"`
	Resolution string  `json:"resolution,omitempty"`
}

// WidevineStatus summarizes runtime-only Widevine CDM discovery (never bundled).
type WidevineStatus struct {
	Found     bool   `json:"found"`
	Path      string `json:"path,omitempty"`
	Source    string `json:"source,omitempty"`
	Version   string `json:"version,omitempty"`
	Security  string `json:"security,omitempty"`
	ErrorText string `json:"error,omitempty"`
}

// Route represents a parsed scena://route/* destination.
type Route struct {
	Kind      string // recently-enjoyed, cinema, local-media, podcasts, videowall, settings, channel
	ChannelID string
	RawURL    string
}
