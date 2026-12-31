package coreabi

import "encoding/json"

// PluginRegistryDoc mirrors Rust plugins::PluginRegistryDoc.
type PluginRegistryDoc struct {
	SchemaVersion int               `json:"schemaVersion"`
	DisabledIDs   []string          `json:"disabledIds"`
	EnabledIDs    []string          `json:"enabledIds"`
	Paths         map[string]string `json:"paths"`
	UpdatedAt     *string           `json:"updatedAt,omitempty"`
}

// DiscoveredPlugin mirrors Rust plugins::DiscoveredPlugin.
type DiscoveredPlugin struct {
	ID                     string          `json:"id"`
	Name                   string          `json:"name"`
	Version                string          `json:"version"`
	Summary                string          `json:"summary"`
	Kind                   string          `json:"kind"`
	Capabilities           []string        `json:"capabilities"`
	Permissions            []string        `json:"permissions"`
	Author                 string          `json:"author"`
	ExecutablePath         *string         `json:"executablePath,omitempty"`
	ResolvedExecutablePath *string         `json:"resolvedExecutablePath,omitempty"`
	ManifestPath           string          `json:"manifestPath"`
	PluginDir              string          `json:"pluginDir"`
	Enabled                bool            `json:"enabled"`
	WebChannel             json.RawMessage `json:"webChannel,omitempty"`
}

// PluginDiscoveryError mirrors Rust plugins::PluginDiscoveryError.
type PluginDiscoveryError struct {
	Path     string  `json:"path"`
	PluginID *string `json:"pluginId,omitempty"`
	Code     string  `json:"code"`
	Message  string  `json:"message"`
}

// DiscoverPluginsResult mirrors plugins.discover_stdio response.
type DiscoverPluginsResult struct {
	Plugins []DiscoveredPlugin     `json:"plugins"`
	Errors  []PluginDiscoveryError `json:"errors"`
}

// PluginRegistryLoadResult mirrors plugins.registry_load response.
type PluginRegistryLoadResult struct {
	Exists     bool              `json:"exists"`
	Corrupt    bool              `json:"corrupt"`
	BackupPath *string           `json:"backupPath,omitempty"`
	Error      *string           `json:"error,omitempty"`
	Registry   PluginRegistryDoc `json:"registry"`
}

// JSONRPCFrameResult mirrors plugins.jsonrpc_frame response.
type JSONRPCFrameResult struct {
	ID   any    `json:"id"`
	JSON string `json:"json"`
	Line string `json:"line"`
}

// JSONRPCErrorPayload mirrors Rust plugins.jsonrpc_parse error object.
type JSONRPCErrorPayload struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
	Data    any    `json:"data,omitempty"`
}

// JSONRPCParseResult mirrors plugins.jsonrpc_parse response.
type JSONRPCParseResult struct {
	OK     bool                 `json:"ok"`
	ID     any                  `json:"id"`
	Result json.RawMessage      `json:"result,omitempty"`
	Error  *JSONRPCErrorPayload `json:"error,omitempty"`
}

// WallPaginateResult mirrors wall.paginate response.
type WallPaginateResult struct {
	Items      []json.RawMessage `json:"items"`
	Page       int               `json:"page"`
	PageSize   int               `json:"pageSize"`
	TotalItems int               `json:"totalItems"`
	TotalPages int               `json:"totalPages"`
	HasPrev    bool              `json:"hasPrev"`
	HasNext    bool              `json:"hasNext"`
}

// WallShuffleResult mirrors wall.shuffle_tiles response.
type WallShuffleResult struct {
	Items []json.RawMessage `json:"items"`
	Seed  uint64            `json:"seed"`
}

// ScannedWallFile mirrors Rust wall_feeds::ScannedWallFile.
type ScannedWallFile struct {
	Path          string `json:"path"`
	FileName      string `json:"fileName"`
	Extension     string `json:"extension"`
	SizeBytes     uint64 `json:"sizeBytes"`
	ModifiedEpoch int64  `json:"modifiedEpoch"`
}

// WallScanFolderResult mirrors wall.scan_folder response.
type WallScanFolderResult struct {
	FolderPath    string            `json:"folderPath"`
	Files         []ScannedWallFile `json:"files"`
	SkippedHidden int               `json:"skippedHidden"`
	SkippedCycles int               `json:"skippedCycles"`
}

// WallFeedBuildArgsResult mirrors wall.feed_build_args response.
type WallFeedBuildArgsResult struct {
	Args           []string `json:"args"`
	Target         string   `json:"target"`
	IsURL          bool     `json:"isUrl"`
	OutputTemplate string   `json:"outputTemplate"`
}

// WallFeedPruneResult mirrors wall.feed_prune_old response.
type WallFeedPruneResult struct {
	Directory      string   `json:"directory"`
	CutoffEpoch    int64    `json:"cutoffEpoch"`
	KeepDays       int      `json:"keepDays"`
	DryRun         bool     `json:"dryRun"`
	PlannedDelete  []string `json:"plannedDelete"`
	Deleted        []string `json:"deleted"`
	KeptCount      int      `json:"keptCount"`
	ReclaimedBytes uint64   `json:"reclaimedBytes"`
	Errors         []string `json:"errors"`
}

// PoolSessionEntry mirrors Rust webchannel_pool::PoolSessionEntry.
type PoolSessionEntry struct {
	ChannelID      string `json:"channelId"`
	LastUsedMS     int64  `json:"lastUsedMs"`
	IsAudioPlaying bool   `json:"isAudioPlaying"`
	Pinned         bool   `json:"pinned"`
}

// WebChannelPoolUpdateRequest mirrors webchannel_pool.update request.
type WebChannelPoolUpdateRequest struct {
	Action         string             `json:"action"`
	Sessions       []PoolSessionEntry `json:"sessions"`
	ChannelID      string             `json:"channelId,omitempty"`
	MaxSessions    int                `json:"maxSessions,omitempty"`
	TimestampMS    *int64             `json:"timestampMs,omitempty"`
	IsAudioPlaying *bool              `json:"isAudioPlaying,omitempty"`
	Pinned         *bool              `json:"pinned,omitempty"`
}

// WebChannelPoolUpdateResult mirrors webchannel_pool.update response.
type WebChannelPoolUpdateResult struct {
	Sessions    []PoolSessionEntry `json:"sessions"`
	EvictedIDs  []string           `json:"evictedIds"`
	ActiveCount int                `json:"activeCount"`
	MaxSessions int                `json:"maxSessions"`
}

// CLIParsedUIFlags mirrors uiFlags in cli.parse_args response.
type CLIParsedUIFlags struct {
	Appearance   *string `json:"appearance,omitempty"`
	Language     *string `json:"language,omitempty"`
	OpenSettings bool    `json:"openSettings"`
	SettingsTab  *string `json:"settingsTab,omitempty"`
}

// CLIParseResult mirrors cli.parse_args response.
type CLIParseResult struct {
	Mode       string           `json:"mode"`
	WantsJSON  bool             `json:"wantsJson"`
	Action     *string          `json:"action,omitempty"`
	ExitCode   *int             `json:"exitCode,omitempty"`
	Options    map[string]any   `json:"options"`
	UIFlags    CLIParsedUIFlags `json:"uiFlags"`
	Positional []string         `json:"positional"`
	Errors     []string         `json:"errors"`
}

// DoctorReportRequest mirrors cli.doctor_report request.
type DoctorReportRequest struct {
	Platform          string            `json:"platform"`
	App               string            `json:"app,omitempty"`
	Version           string            `json:"version"`
	Architecture      string            `json:"architecture,omitempty"`
	OSVersion         string            `json:"osVersion,omitempty"`
	CoreOK            bool              `json:"coreOk"`
	CoreABIVersion    *uint32           `json:"coreAbiVersion,omitempty"`
	CorePath          string            `json:"corePath,omitempty"`
	CoreError         string            `json:"coreError,omitempty"`
	SupportDirectory  string            `json:"supportDirectory,omitempty"`
	PluginsDirectory  string            `json:"pluginsDirectory,omitempty"`
	RegisteredPlugins int               `json:"registeredPlugins"`
	EnabledPlugins    int               `json:"enabledPlugins"`
	PluginErrors      map[string]string `json:"pluginErrors,omitempty"`
	PlaybackBackend   map[string]any    `json:"playbackBackend,omitempty"`
	Extras            map[string]any    `json:"extras,omitempty"`
}

// ScannedLibraryItem mirrors Rust library::ScannedLibraryItem.
type ScannedLibraryItem struct {
	Path          string              `json:"path"`
	FileName      string              `json:"fileName"`
	Extension     string              `json:"extension"`
	MediaKind     string              `json:"mediaKind"`
	SizeBytes     uint64              `json:"sizeBytes"`
	ModifiedEpoch int64               `json:"modifiedEpoch"`
	Parsed        ParsedMediaFilename `json:"parsed"`
}

// LibraryScanResult mirrors library.scan_folder response.
type LibraryScanResult struct {
	FolderPath            string               `json:"folderPath"`
	Items                 []ScannedLibraryItem `json:"items"`
	SkippedHidden         int                  `json:"skippedHidden"`
	SkippedCycles         int                  `json:"skippedCycles"`
	UnsupportedVideoCount int                  `json:"unsupportedVideoCount"`
}

// GroupableLibraryItem mirrors Rust library::GroupableLibraryItem.
type GroupableLibraryItem struct {
	ID            string  `json:"id"`
	Path          string  `json:"path"`
	Title         string  `json:"title"`
	MediaKind     *string `json:"mediaKind,omitempty"`
	ParsedKind    *string `json:"parsedKind,omitempty"`
	ShowTitle     *string `json:"showTitle,omitempty"`
	ShowKey       *string `json:"showKey,omitempty"`
	Year          *int    `json:"year,omitempty"`
	Season        *int    `json:"season,omitempty"`
	Episode       *int    `json:"episode,omitempty"`
	TMDBID        *int64  `json:"tmdbId,omitempty"`
	IMDbID        *string `json:"imdbId,omitempty"`
	IsCompleted   bool    `json:"isCompleted"`
	IsInProgress  bool    `json:"isInProgress"`
	LastWatchedAt *string `json:"lastWatchedAt,omitempty"`
}

// GroupedLibrarySeason mirrors a season bucket in library.group_items.
type GroupedLibrarySeason struct {
	ID             string                 `json:"id"`
	SeasonNumber   int                    `json:"seasonNumber"`
	TotalCount     int                    `json:"totalCount"`
	WatchedCount   int                    `json:"watchedCount"`
	UnwatchedCount int                    `json:"unwatchedCount"`
	Episodes       []GroupableLibraryItem `json:"episodes"`
}

// GroupedLibraryShow mirrors a show bucket in library.group_items.
type GroupedLibraryShow struct {
	ID                string                 `json:"id"`
	Title             string                 `json:"title"`
	YearRange         *string                `json:"yearRange,omitempty"`
	TotalEpisodes     int                    `json:"totalEpisodes"`
	WatchedEpisodes   int                    `json:"watchedEpisodes"`
	UnwatchedEpisodes int                    `json:"unwatchedEpisodes"`
	IsAllWatched      bool                   `json:"isAllWatched"`
	NextUpEpisodeID   *string                `json:"nextUpEpisodeId,omitempty"`
	LastWatchedAt     *string                `json:"lastWatchedAt,omitempty"`
	Seasons           []GroupedLibrarySeason `json:"seasons"`
}

// LibraryGroupResult mirrors library.group_items response.
type LibraryGroupResult struct {
	Movies []GroupableLibraryItem `json:"movies"`
	Audio  []GroupableLibraryItem `json:"audio"`
	Shows  []GroupedLibraryShow   `json:"shows"`
}

// SidecarArtworkResult mirrors library.resolve_sidecar_artwork response.
type SidecarArtworkResult struct {
	PosterPath         *string  `json:"posterPath,omitempty"`
	BackdropPath       *string  `json:"backdropPath,omitempty"`
	ThumbPath          *string  `json:"thumbPath,omitempty"`
	PosterCandidates   []string `json:"posterCandidates"`
	BackdropCandidates []string `json:"backdropCandidates"`
	ThumbCandidates    []string `json:"thumbCandidates"`
}

// PodcastStoreLoadResult mirrors podcast_store.load response.
type PodcastStoreLoadResult struct {
	Exists     bool            `json:"exists"`
	Corrupt    bool            `json:"corrupt"`
	BackupPath *string         `json:"backupPath,omitempty"`
	Error      *string         `json:"error,omitempty"`
	Document   json.RawMessage `json:"document"`
}

// PodcastMergeEpisodesResult mirrors podcast_store.merge_episodes response.
type PodcastMergeEpisodesResult struct {
	Episodes       []PodcastEpisode `json:"episodes"`
	AddedCount     int              `json:"addedCount"`
	UpdatedCount   int              `json:"updatedCount"`
	PreservedCount int              `json:"preservedCount"`
}

// PodcastUpdateProgressResult mirrors podcast_store.update_progress response.
type PodcastUpdateProgressResult struct {
	Episode         PodcastEpisode `json:"episode"`
	IsPlayed        bool           `json:"isPlayed"`
	PositionSeconds float64        `json:"positionSeconds"`
	DurationSeconds *float64       `json:"durationSeconds,omitempty"`
	CompletedNow    bool           `json:"completedNow"`
}

// PreferencesLoadResult mirrors preferences.load response.
type PreferencesLoadResult struct {
	Exists      bool            `json:"exists"`
	Corrupt     bool            `json:"corrupt"`
	BackupPath  *string         `json:"backupPath,omitempty"`
	Error       *string         `json:"error,omitempty"`
	Preferences json.RawMessage `json:"preferences"`
	ClampedKeys []string        `json:"clampedKeys"`
}

// PreferencesSaveResult mirrors preferences.save response.
type PreferencesSaveResult struct {
	Saved       bool            `json:"saved"`
	FilePath    string          `json:"filePath"`
	Preferences json.RawMessage `json:"preferences"`
	ClampedKeys []string        `json:"clampedKeys"`
}

// RatingsHTTPBuildRequest mirrors ratings_http.build_request input.
type RatingsHTTPBuildRequest struct {
	Provider       string `json:"provider"`
	Query          string `json:"query,omitempty"`
	TMDBID         *int64 `json:"tmdbId,omitempty"`
	MediaType      string `json:"mediaType,omitempty"`
	Year           *int   `json:"year,omitempty"`
	Language       string `json:"language,omitempty"`
	APIKeyOrToken  string `json:"apiKeyOrToken,omitempty"`
	DoubanEndpoint string `json:"doubanEndpoint,omitempty"`
	DoubanToken    string `json:"doubanToken,omitempty"`
}

// RatingsHTTPRequestSpec mirrors ratings_http.build_request output.
type RatingsHTTPRequestSpec struct {
	Provider         string            `json:"provider"`
	Method           string            `json:"method"`
	URL              string            `json:"url"`
	Headers          map[string]string `json:"headers"`
	TimeoutMS        int               `json:"timeoutMs"`
	MaxResponseBytes int64             `json:"maxResponseBytes"`
}

// RatingsHTTPParseRequest mirrors ratings_http.parse_response input.
type RatingsHTTPParseRequest struct {
	Provider  string `json:"provider"`
	Body      string `json:"body"`
	Region    string `json:"region,omitempty"`
	MediaType string `json:"mediaType,omitempty"`
}
