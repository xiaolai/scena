package coreabi

// WebChannelRegionPreset defines a selectable regional endpoint for a web channel.
type WebChannelRegionPreset struct {
	ID           string   `json:"id"`
	Label        string   `json:"label"`
	HomeURL      string   `json:"homeURL"`
	AllowedHosts []string `json:"allowedHosts"`
}

// WebChannelDOMSelectors declares fallback selectors for page metadata extraction.
type WebChannelDOMSelectors struct {
	Title      []string `json:"title,omitempty"`
	Subtitle   []string `json:"subtitle,omitempty"`
	CoverImage []string `json:"coverImage,omitempty"`
}

// WebChannelCoverURLTemplate maps a watch URL regex to a declarative artwork URL.
type WebChannelCoverURLTemplate struct {
	URLRegex string `json:"urlRegex"`
	Template string `json:"template"`
}

// WebChannelRecentlyEnjoyedConfig describes cover/provenance/DRM policy for a channel.
type WebChannelRecentlyEnjoyedConfig struct {
	MediaKind              string                       `json:"mediaKind,omitempty"`
	CoverAspect            string                       `json:"coverAspect,omitempty"`
	DrmProtected           bool                         `json:"drmProtected"`
	CoverStrategies        []string                     `json:"coverStrategies,omitempty"`
	CoverURLTemplates      []WebChannelCoverURLTemplate `json:"coverURLTemplates,omitempty"`
	DomSelectors           *WebChannelDOMSelectors      `json:"domSelectors,omitempty"`
	CarryCoverAcrossRoutes bool                         `json:"carryCoverAcrossRoutes,omitempty"`
	Enrichment             string                       `json:"enrichment,omitempty"`
	RefererPolicy          string                       `json:"refererPolicy,omitempty"`
}

// WebChannelDarkThemeCookieHint describes a dark-theme cookie hint validated by Rust core.
type WebChannelDarkThemeCookieHint struct {
	Name            string   `json:"name"`
	Value           string   `json:"value"`
	MergeSeparator  *string  `json:"mergeSeparator,omitempty"`
	SkipIfContains  []string `json:"skipIfContains,omitempty"`
}

// WebChannelDarkThemeConfig mirrors Rust core webchannel::WebChannelDarkThemeConfig.
type WebChannelDarkThemeConfig struct {
	ColorScheme  *string                         `json:"colorScheme,omitempty"`
	Cookies      []WebChannelDarkThemeCookieHint `json:"cookies,omitempty"`
	LocalStorage map[string]string               `json:"localStorage,omitempty"`
}

// WebChannelDescriptor is the validated manifest model returned by Rust core.
type WebChannelDescriptor struct {
	ID                  string                           `json:"id"`
	Name                string                           `json:"name"`
	SystemImage         string                           `json:"systemImage,omitempty"`
	HomeURL             string                           `json:"homeURL"`
	AllowedHosts        []string                         `json:"allowedHosts"`
	AuthHosts           []string                         `json:"authHosts,omitempty"`
	HistoryPatterns     []string                         `json:"historyPatterns,omitempty"`
	Category            string                           `json:"category,omitempty"`
	UserAgent           string                           `json:"userAgent,omitempty"`
	IsolatedDataStoreID string                           `json:"isolatedDataStoreID,omitempty"`
	UserScriptPath      *string                          `json:"userScriptPath,omitempty"`
	CustomCSSPath       *string                          `json:"customCSSPath,omitempty"`
	DefaultRegionID     string                           `json:"defaultRegionID,omitempty"`
	RegionPresets       []WebChannelRegionPreset         `json:"regionPresets,omitempty"`
	RecentlyEnjoyed     *WebChannelRecentlyEnjoyedConfig `json:"recentlyEnjoyed,omitempty"`
	DarkTheme           *WebChannelDarkThemeConfig       `json:"darkTheme,omitempty"`
}

// NavigationDecisionResult is returned by webchannel.decide_navigation.
type NavigationDecisionResult struct {
	Decision string `json:"decision"`
	Reason   string `json:"reason,omitempty"`
}

func (r NavigationDecisionResult) IsAllowed() bool {
	return r.Decision == "allow" || r.Decision == "allowInApp"
}

func (r NavigationDecisionResult) WantsExternal() bool {
	return r.Decision == "openExternally"
}

// ParsedWatchItem mirrors Rust core webchannel_watch::ParsedWebChannelWatchItem.
type ParsedWatchItem struct {
	PluginID        string  `json:"pluginID"`
	ContentID       string  `json:"contentID"`
	CanonicalURL    string  `json:"canonicalURL"`
	Title           string  `json:"title"`
	Subtitle        *string `json:"subtitle,omitempty"`
	ChannelName     string  `json:"channelName"`
	ArtworkURL      *string `json:"artworkURL,omitempty"`
	ArtworkStrategy *string `json:"artworkStrategy,omitempty"`
}

// ResolvedCoverResult mirrors Rust core webchannel_watch::ResolvedCover.
type ResolvedCoverResult struct {
	IsKnownDRMHost        bool    `json:"isKnownDRMHost"`
	AllowsWebViewSnapshot bool    `json:"allowsWebViewSnapshot"`
	RefererURL            *string `json:"refererURL,omitempty"`
	TemplateCoverURL      *string `json:"templateCoverURL,omitempty"`
}

// SubtitleCue represents a single parsed subtitle line from Rust subtitle.parse.
type SubtitleCue struct {
	ID        int     `json:"id"`
	StartTime float64 `json:"startTime"`
	EndTime   float64 `json:"endTime"`
	Text      string  `json:"text"`
}

// ParsedMediaFilename is returned by media.parse_filename.
type ParsedMediaFilename struct {
	Kind         string   `json:"kind"`
	Title        string   `json:"title"`
	Year         *int     `json:"year,omitempty"`
	Season       *int     `json:"season,omitempty"`
	Episode      *int     `json:"episode,omitempty"`
	EpisodeEnd   *int     `json:"episodeEnd,omitempty"`
	EpisodeTitle *string  `json:"episodeTitle,omitempty"`
	SourceTags   []string `json:"sourceTags,omitempty"`
}

// NFOCastMember represents a cast entry inside a Kodi/Plex .nfo file.
type NFOCastMember struct {
	Name string  `json:"name"`
	Role *string `json:"role,omitempty"`
}

// NFORatingEntry mirrors Rust core media_nfo::NFORatingEntry.
type NFORatingEntry struct {
	Source    string  `json:"source"`
	Value     float64 `json:"value"`
	Votes     *int64  `json:"votes,omitempty"`
	IsDefault bool    `json:"isDefault"`
}

// NFOMetadata mirrors Rust core media_nfo::NFOMetadata.
type NFOMetadata struct {
	RootKind      string           `json:"rootKind"`
	Title         *string          `json:"title,omitempty"`
	OriginalTitle *string          `json:"originalTitle,omitempty"`
	Year          *int             `json:"year,omitempty"`
	Plot          *string          `json:"plot,omitempty"`
	LegacyRating  *float64         `json:"legacyRating,omitempty"`
	Ratings       []NFORatingEntry `json:"ratings,omitempty"`
	IMDBID        *string          `json:"imdbID,omitempty"`
	TMDBID        *int64           `json:"tmdbID,omitempty"`
	DoubanID      *string          `json:"doubanID,omitempty"`
	Genres        []string         `json:"genres,omitempty"`
	Cast          []NFOCastMember  `json:"cast,omitempty"`
	Season        *int             `json:"season,omitempty"`
	Episode       *int             `json:"episode,omitempty"`
	Runtime       *int             `json:"runtimeMinutes,omitempty"`
	ThumbURLs     []string         `json:"thumbURLs,omitempty"`
	FanartURLs    []string         `json:"fanartURLs,omitempty"`
}

// PodcastEpisode is returned inside PodcastShow from podcast.parse_feed.
type PodcastEpisode struct {
	ID               string   `json:"id"`
	ShowID           string   `json:"showID"`
	GUID             string   `json:"guid"`
	Title            string   `json:"title"`
	Summary          string   `json:"summary"`
	PubDateISO       *string  `json:"pubDateISO,omitempty"`
	PubDateEpoch     *int64   `json:"pubDateEpoch,omitempty"`
	Duration         *float64 `json:"duration,omitempty"`
	AudioURL         string   `json:"audioURL"`
	ArtworkURL       *string  `json:"artworkURL,omitempty"`
	ShowNotes        *string  `json:"showNotes,omitempty"`
	LinkURL          *string  `json:"linkURL,omitempty"`
	IsPlayed         bool     `json:"isPlayed,omitempty"`
	PlaybackPosition float64  `json:"playbackPosition,omitempty"`
	LastPlayedAt     *string  `json:"lastPlayedAt,omitempty"`
	LocalFilePath    *string  `json:"localFilePath,omitempty"`
	IsDownloaded     bool     `json:"isDownloaded,omitempty"`
	DownloadedAt     *string  `json:"downloadedAt,omitempty"`
	FileSizeBytes    *int64   `json:"fileSizeBytes,omitempty"`
}

// PodcastShow is returned by podcast.parse_feed.
type PodcastShow struct {
	ID         string           `json:"id"`
	FeedURL    string           `json:"feedURL"`
	Title      string           `json:"title"`
	Author     string           `json:"author"`
	Summary    string           `json:"summary"`
	ArtworkURL *string          `json:"artworkURL,omitempty"`
	WebsiteURL *string          `json:"websiteURL,omitempty"`
	Episodes   []PodcastEpisode `json:"episodes"`
}

// OPMLSubscription mirrors Rust core podcast_opml::OPMLSubscription.
type OPMLSubscription struct {
	Title      string  `json:"title"`
	FeedURL    string  `json:"feedURL"`
	WebsiteURL *string `json:"websiteURL,omitempty"`
}

// XiaoyuzhouMeta mirrors Rust core podcast_xiaoyuzhou::XiaoyuzhouMeta.
type XiaoyuzhouMeta struct {
	AudioURL string  `json:"audioUrl"`
	Title    *string `json:"title,omitempty"`
	ImageURL *string `json:"imageUrl,omitempty"`
}

// WatchHistoryEntry mirrors Rust core watch_history::WatchHistoryEntry.
type WatchHistoryEntry struct {
	ID               string   `json:"id"`
	SourcePluginID   string   `json:"sourcePluginID"`
	SourceKind       string   `json:"sourceKind"`
	Title            string   `json:"title"`
	Subtitle         *string  `json:"subtitle,omitempty"`
	ResumeTarget     string   `json:"resumeTarget"`
	ArtworkPathOrURL *string  `json:"artworkPathOrURL,omitempty"`
	CoverAspect      *string  `json:"coverAspect,omitempty"`
	CoverProvenance  *string  `json:"coverProvenance,omitempty"`
	PositionSeconds  *float64 `json:"positionSeconds,omitempty"`
	DurationSeconds  *float64 `json:"durationSeconds,omitempty"`
	LastWatchedAt    string   `json:"lastWatchedAt"`
	PlayCount        int      `json:"playCount"`
	IsCompleted      bool     `json:"isCompleted"`
	// Optional UI display fields populated when enriching from IMDb/local catalog.
	IMDbRating *float64 `json:"imdbRating,omitempty"`
}

// WatchHistoryDocument mirrors Rust core watch_history::WatchHistoryDocument.
type WatchHistoryDocument struct {
	SchemaVersion     int                 `json:"schemaVersion"`
	IsHistoryPaused   bool                `json:"isHistoryPaused"`
	HiddenFolderPaths []string            `json:"hiddenFolderPaths"`
	Entries           []WatchHistoryEntry `json:"entries"`
}

// WatchHistoryLoadResult is returned by watch_history.load.
type WatchHistoryLoadResult struct {
	Exists          bool                 `json:"exists"`
	Corrupt         bool                 `json:"corrupt"`
	BackupSucceeded bool                 `json:"backupSucceeded"`
	BackupPath      *string              `json:"backupPath,omitempty"`
	Error           *string              `json:"error,omitempty"`
	DidMutate       bool                 `json:"didMutate"`
	PurgedArtwork   []string             `json:"purgedArtwork,omitempty"`
	Document        WatchHistoryDocument `json:"document"`
}

// IMDbStatusResult is returned by ratings_imdb.status.
type IMDbStatusResult struct {
	Exists        bool    `json:"exists"`
	DBPath        string  `json:"dbPath,omitempty"`
	RowCount      int64   `json:"rowCount"`
	RunDate       *string `json:"runDate,omitempty"`
	ETag          *string `json:"etag,omitempty"`
	LastModified  *string `json:"lastModified,omitempty"`
	ImportedAt    *string `json:"importedAt,omitempty"`
	LastCheckedAt *string `json:"lastCheckedAt,omitempty"`
	FileSizeBytes int64   `json:"fileSizeBytes,omitempty"`
}

// IMDbLookupRecord matches Rust ratings_imdb.lookup's nested record object.
type IMDbLookupRecord struct {
	TConst string  `json:"tconst"`
	Rating float64 `json:"rating"`
	Votes  int64   `json:"votes"`
}

// IMDbLookupResult is returned by ratings_imdb.lookup.
type IMDbLookupResult struct {
	Found  bool              `json:"found"`
	Record *IMDbLookupRecord `json:"record,omitempty"`
}

// KernelSnapshot is returned by spina_kernel_snapshot.
type KernelSnapshot struct {
	ABIVersion      uint32  `json:"abiVersion"`
	DispatchedCount uint64  `json:"dispatchedCount"`
	LastOp          *string `json:"lastOp,omitempty"`
	PendingEffects  int     `json:"pendingEffects"`
	HasConfig       bool    `json:"hasConfig"`
}

// CanonicalEntryIDResult mirrors Rust core watch_history.canonical_entry_id output.
type CanonicalEntryIDResult struct {
	EntryID       string  `json:"entryId"`
	CanonicalPath *string `json:"canonicalPath,omitempty"`
}

// IsPathHiddenResult mirrors Rust core watch_history.is_path_hidden output.
type IsPathHiddenResult struct {
	Hidden        bool    `json:"hidden"`
	MatchedFolder *string `json:"matchedFolder,omitempty"`
}

// ChannelsState mirrors Rust core channels_state::ChannelsState.
type ChannelsState struct {
	SchemaVersion            int                    `json:"schemaVersion"`
	MasterEnabled            bool                   `json:"masterEnabled"`
	EnabledIDs               []string               `json:"enabledIds"`
	DisabledIDs              []string               `json:"disabledIds"`
	SecretIDs                []string               `json:"secretIds"`
	PinnedIDs                []string               `json:"pinnedIds"`
	ChannelOrder             []string               `json:"channelOrder"`
	ExtraAllowedHosts        map[string][]string    `json:"extraAllowedHosts"`
	CustomChannels           []WebChannelDescriptor `json:"customChannels"`
	MigratedFromPluginsState bool                   `json:"migratedFromPluginsState"`
}

// ChannelsStateDelta mirrors Rust core channels_state::ChannelsStateDelta.
type ChannelsStateDelta struct {
	MasterEnabled            *bool                  `json:"masterEnabled,omitempty"`
	EnableIDs                []string               `json:"enableIds,omitempty"`
	DisableIDs               []string               `json:"disableIds,omitempty"`
	AddSecretIDs             []string               `json:"addSecretIds,omitempty"`
	RemoveSecretIDs          []string               `json:"removeSecretIds,omitempty"`
	PinIDs                   []string               `json:"pinIds,omitempty"`
	UnpinIDs                 []string               `json:"unpinIds,omitempty"`
	PinnedIDs                []string               `json:"pinnedIds,omitempty"`
	ChannelOrder             []string               `json:"channelOrder,omitempty"`
	RemoveChannelIDs         []string               `json:"removeChannelIds,omitempty"`
	AddExtraAllowedHosts     map[string][]string    `json:"addExtraAllowedHosts,omitempty"`
	RemoveExtraAllowedHosts  map[string][]string    `json:"removeExtraAllowedHosts,omitempty"`
	UpsertCustomChannels     []WebChannelDescriptor `json:"upsertCustomChannels,omitempty"`
	RemoveCustomChannelIDs   []string               `json:"removeCustomChannelIds,omitempty"`
	MigratedFromPluginsState *bool                  `json:"migratedFromPluginsState,omitempty"`
}

// ChannelsStateLoadResult mirrors channels_state.load output.
type ChannelsStateLoadResult struct {
	Exists                  bool          `json:"exists"`
	Corrupt                 bool          `json:"corrupt"`
	UnsupportedFutureSchema bool          `json:"unsupportedFutureSchema"`
	MigratedNow             bool          `json:"migratedNow"`
	BackupSucceeded         *bool         `json:"backupSucceeded,omitempty"`
	BackupPath              *string       `json:"backupPath,omitempty"`
	Error                   *string       `json:"error,omitempty"`
	State                   ChannelsState `json:"state"`
}

// EffectiveChannelResult mirrors channels_state.effective_enabled output.
type EffectiveChannelResult struct {
	ChannelID     string `json:"channelId"`
	MasterEnabled bool   `json:"masterEnabled"`
	IsDisabled    bool   `json:"isDisabled"`
	IsSecret      bool   `json:"isSecret"`
	IsPinned      bool   `json:"isPinned"`
	Enabled       bool   `json:"enabled"`
	Visible       bool   `json:"visible"`
}

// MergeCoverResult mirrors watch_history.merge_cover output.
type MergeCoverResult struct {
	Accepted         bool    `json:"accepted"`
	ArtworkPathOrURL *string `json:"artworkPathOrUrl,omitempty"`
	CoverProvenance  *string `json:"coverProvenance,omitempty"`
	CoverAspect      *string `json:"coverAspect,omitempty"`
	ExistingRank     int     `json:"existingRank"`
	IncomingRank     int     `json:"incomingRank"`
}

// IMDbImportResult mirrors ratings_imdb.import_gzip output.
type IMDbImportResult struct {
	RowCount        int64  `json:"rowCount"`
	OutputPath      string `json:"outputPath"`
	BytesCompressed int64  `json:"bytesCompressed"`
	BytesInflated   int64  `json:"bytesInflated"`
}

// RatingsCacheOpenResult mirrors ratings_cache.open output (outer envelope carries ok=true).
type RatingsCacheOpenResult struct {
	HandleID             *string `json:"handleId,omitempty"`
	ReadOnlyNewerSchema  bool    `json:"readOnlyNewerSchema"`
	UserVersion          int     `json:"userVersion"`
	LastError            *string `json:"lastError,omitempty"`
	RecoveredFromCorrupt bool    `json:"recoveredFromCorrupt"`
}

// RatingsPin mirrors ratings_cache user pin rows.
type RatingsPin struct {
	SubjectKey    string   `json:"subjectKey"`
	IMDbID        *string  `json:"imdbId,omitempty"`
	TMDBID        *int64   `json:"tmdbId,omitempty"`
	TMDBType      *string  `json:"tmdbType,omitempty"`
	DoubanID      *string  `json:"doubanId,omitempty"`
	DoubanScore   *float64 `json:"doubanScore,omitempty"`
	DoubanVotes   *int64   `json:"doubanVotes,omitempty"`
	LockedAtEpoch int64    `json:"lockedAtEpoch"`
}

// RatingsIDMapEntry mirrors ratings_cache id_map rows.
type RatingsIDMapEntry struct {
	NormKey        string  `json:"normKey"`
	IMDbID         *string `json:"imdbId,omitempty"`
	TMDBID         *int64  `json:"tmdbId,omitempty"`
	Source         string  `json:"source"`
	Confidence     float64 `json:"confidence"`
	FetchedAtEpoch int64   `json:"fetchedAtEpoch"`
	ExpiresAtEpoch int64   `json:"expiresAtEpoch"`
	PosterURL      *string `json:"posterUrl,omitempty"`
}

// RatingsDoubanEntry mirrors ratings_cache douban_cache rows.
type RatingsDoubanEntry struct {
	NormKey        string   `json:"normKey"`
	DoubanID       *string  `json:"doubanId,omitempty"`
	Title          *string  `json:"title,omitempty"`
	Rating         *float64 `json:"rating,omitempty"`
	Votes          *int64   `json:"votes,omitempty"`
	Source         string   `json:"source"`
	Status         string   `json:"status"`
	FetchedAtEpoch int64    `json:"fetchedAtEpoch"`
	ExpiresAtEpoch int64    `json:"expiresAtEpoch"`
}

// RatingsClearExpiredResult mirrors ratings_cache.clear_expired output.
type RatingsClearExpiredResult struct {
	Deleted struct {
		IDMap       int64 `json:"idMap"`
		DoubanCache int64 `json:"doubanCache"`
		TMDBCache   int64 `json:"tmdbCache"`
	} `json:"deleted"`
}
