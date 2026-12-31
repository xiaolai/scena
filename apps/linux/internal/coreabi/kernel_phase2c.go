package coreabi

import (
	"fmt"
)

// External stdio plugins (5 ops).

func (k *Kernel) DiscoverStdioPlugins(pluginsDir string, enabledIDs, disabledIDs []string) (DiscoverPluginsResult, error) {
	payload := map[string]any{
		"pluginsDir":  pluginsDir,
		"disabledIds": nonNilStrings(disabledIDs),
	}
	if enabledIDs != nil {
		payload["enabledIds"] = enabledIDs
	}
	var resp DiscoverPluginsResult
	err := k.Dispatch("plugins.discover_stdio", payload, &resp)
	return resp, err
}

func (k *Kernel) LoadPluginRegistry(filePath string) (PluginRegistryLoadResult, error) {
	var resp PluginRegistryLoadResult
	err := k.Dispatch("plugins.registry_load", map[string]any{
		"filePath": filePath,
	}, &resp)
	return resp, err
}

func (k *Kernel) SavePluginRegistry(filePath string, reg PluginRegistryDoc) (PluginRegistryDoc, error) {
	if reg.DisabledIDs == nil {
		reg.DisabledIDs = []string{}
	}
	if reg.EnabledIDs == nil {
		reg.EnabledIDs = []string{}
	}
	if reg.Paths == nil {
		reg.Paths = map[string]string{}
	}
	var resp struct {
		Saved    bool              `json:"saved"`
		FilePath string            `json:"filePath"`
		Registry PluginRegistryDoc `json:"registry"`
	}
	err := k.Dispatch("plugins.registry_save", map[string]any{
		"filePath": filePath,
		"registry": reg,
	}, &resp)
	return resp.Registry, err
}

func (k *Kernel) FrameJSONRPC(id any, method string, params any) (JSONRPCFrameResult, error) {
	if params == nil {
		params = map[string]any{}
	}
	if id == nil {
		id = 1
	}
	var resp JSONRPCFrameResult
	err := k.Dispatch("plugins.jsonrpc_frame", map[string]any{
		"id":     id,
		"method": method,
		"params": params,
	}, &resp)
	return resp, err
}

func (k *Kernel) ParseJSONRPC(raw string, expectedID any) (JSONRPCParseResult, error) {
	payload := map[string]any{
		"raw": raw,
	}
	if expectedID != nil {
		payload["expectedId"] = expectedID
	}
	var resp JSONRPCParseResult
	err := k.Dispatch("plugins.jsonrpc_parse", payload, &resp)
	return resp, err
}

// Wall pagination, shuffle, recursive folder scan & yt-dlp feeds (6 ops).

func (k *Kernel) PaginateWallTiles(items any, page, pageSize int) (WallPaginateResult, error) {
	if items == nil {
		items = []any{}
	}
	var resp WallPaginateResult
	err := k.Dispatch("wall.paginate", map[string]any{
		"items":    items,
		"page":     page,
		"pageSize": pageSize,
	}, &resp)
	return resp, err
}

func (k *Kernel) ShuffleWallTiles(items any, seed *uint64) (WallShuffleResult, error) {
	if items == nil {
		items = []any{}
	}
	payload := map[string]any{
		"items": items,
	}
	if seed != nil {
		payload["seed"] = *seed
	}
	var resp WallShuffleResult
	err := k.Dispatch("wall.shuffle_tiles", payload, &resp)
	return resp, err
}

func (k *Kernel) ScanWallFolder(folderPath string, hiddenFolders, extensions []string, maxDepth int) (WallScanFolderResult, error) {
	payload := map[string]any{
		"folderPath":    folderPath,
		"hiddenFolders": nonNilStrings(hiddenFolders),
	}
	if len(extensions) > 0 {
		payload["extensions"] = extensions
	}
	if maxDepth > 0 {
		payload["maxDepth"] = maxDepth
	}
	var resp WallScanFolderResult
	err := k.Dispatch("wall.scan_folder", payload, &resp)
	return resp, err
}

func (k *Kernel) BuildWallFeedArgs(queryOrURL, outputDir string, maxHeight, dailyCount int, feedID string) (WallFeedBuildArgsResult, error) {
	payload := map[string]any{
		"queryOrURL": queryOrURL,
		"outputDir":  outputDir,
	}
	if maxHeight > 0 {
		payload["maxHeight"] = maxHeight
	}
	if dailyCount > 0 {
		payload["dailyCount"] = dailyCount
	}
	if feedID != "" {
		payload["feedId"] = feedID
	}
	var resp WallFeedBuildArgsResult
	err := k.Dispatch("wall.feed_build_args", payload, &resp)
	return resp, err
}

func (k *Kernel) PruneWallFeedDir(directory string, keepDays int, dryRun bool, protectedPaths []string) (WallFeedPruneResult, error) {
	if keepDays <= 0 {
		keepDays = 7
	}
	var resp WallFeedPruneResult
	err := k.Dispatch("wall.feed_prune_old", map[string]any{
		"directory":      directory,
		"keepDays":       keepDays,
		"dryRun":         dryRun,
		"protectedPaths": nonNilStrings(protectedPaths),
	}, &resp)
	return resp, err
}

func (k *Kernel) RecordWallFeedRun(filePath, feedID, status string, downloadedCount int64, fetchedAt string) error {
	payload := map[string]any{
		"filePath":        filePath,
		"feedId":          feedID,
		"lastStatus":      status,
		"downloadedCount": downloadedCount,
		"dialect":         "linux",
	}
	if fetchedAt != "" {
		payload["lastFetchedAt"] = fetchedAt
	}
	return k.Dispatch("wall.feed_record_run", payload, nil)
}

// WebChannel bounded LRU pool (1 op).

func (k *Kernel) UpdateWebChannelPool(req WebChannelPoolUpdateRequest) (WebChannelPoolUpdateResult, error) {
	if req.Sessions == nil {
		req.Sessions = []PoolSessionEntry{}
	}
	var resp WebChannelPoolUpdateResult
	err := k.Dispatch("webchannel_pool.update", req, &resp)
	return resp, err
}

// CLI argument parsing & canonical doctor report (2 ops).

func (k *Kernel) ParseCLIArgs(args []string, stripProgramName bool) (CLIParseResult, error) {
	var resp CLIParseResult
	err := k.Dispatch("cli.parse_args", map[string]any{
		"args":             nonNilStrings(args),
		"stripProgramName": stripProgramName,
	}, &resp)
	return resp, err
}

func (k *Kernel) BuildDoctorReport(req DoctorReportRequest) (map[string]any, error) {
	var resp map[string]any
	err := k.Dispatch("cli.doctor_report", req, &resp)
	return resp, err
}

// Library scanning, grouping & sidecar artwork resolution (3 ops).

func (k *Kernel) ScanLibraryFolder(folderPath string, hiddenFolders []string, currentYear, maxDepth int) (LibraryScanResult, error) {
	payload := map[string]any{
		"folderPath":    folderPath,
		"hiddenFolders": nonNilStrings(hiddenFolders),
	}
	if currentYear > 0 {
		payload["currentYear"] = currentYear
	}
	if maxDepth > 0 {
		payload["maxDepth"] = maxDepth
	}
	var resp LibraryScanResult
	err := k.Dispatch("library.scan_folder", payload, &resp)
	return resp, err
}

func (k *Kernel) GroupLibraryItems(items []GroupableLibraryItem) (LibraryGroupResult, error) {
	if items == nil {
		items = []GroupableLibraryItem{}
	}
	var resp LibraryGroupResult
	err := k.Dispatch("library.group_items", map[string]any{
		"items": items,
	}, &resp)
	return resp, err
}

func (k *Kernel) ResolveSidecarArtwork(mediaPath, libraryRoot string, isEpisode, checkExists bool) (SidecarArtworkResult, error) {
	payload := map[string]any{
		"mediaPath":   mediaPath,
		"isEpisode":   isEpisode,
		"checkExists": checkExists,
	}
	if libraryRoot != "" {
		payload["libraryRoot"] = libraryRoot
	}
	var resp SidecarArtworkResult
	err := k.Dispatch("library.resolve_sidecar_artwork", payload, &resp)
	return resp, err
}

// Podcast store persistence, merge & progress (4 ops).

func (k *Kernel) LoadPodcastStore(filePath string) (PodcastStoreLoadResult, error) {
	var resp PodcastStoreLoadResult
	err := k.Dispatch("podcast_store.load", map[string]any{
		"filePath": filePath,
	}, &resp)
	return resp, err
}

func (k *Kernel) SavePodcastStore(filePath string, doc any) error {
	var resp struct {
		Saved bool `json:"saved"`
	}
	return k.Dispatch("podcast_store.save", map[string]any{
		"filePath": filePath,
		"document": doc,
	}, &resp)
}

func (k *Kernel) MergePodcastEpisodes(existing, incoming []PodcastEpisode, keepOrphaned bool) (PodcastMergeEpisodesResult, error) {
	if existing == nil {
		existing = []PodcastEpisode{}
	}
	if incoming == nil {
		incoming = []PodcastEpisode{}
	}
	var resp PodcastMergeEpisodesResult
	err := k.Dispatch("podcast_store.merge_episodes", map[string]any{
		"existing":     existing,
		"incoming":     incoming,
		"keepOrphaned": keepOrphaned,
	}, &resp)
	return resp, err
}

func (k *Kernel) UpdatePodcastProgress(ep PodcastEpisode, positionSec float64, durationSec *float64, markPlayed *bool, resetPos bool) (PodcastUpdateProgressResult, error) {
	payload := map[string]any{
		"episode":         ep,
		"positionSeconds": positionSec,
		"resetPosition":   resetPos,
	}
	if durationSec != nil {
		payload["durationSeconds"] = *durationSec
	}
	if markPlayed != nil {
		payload["markPlayed"] = *markPlayed
	}
	var resp PodcastUpdateProgressResult
	err := k.Dispatch("podcast_store.update_progress", payload, &resp)
	return resp, err
}

// Preferences atomic load & save (2 ops).

func (k *Kernel) LoadPreferences(filePath string) (PreferencesLoadResult, error) {
	var resp PreferencesLoadResult
	err := k.Dispatch("preferences.load", map[string]any{
		"filePath": filePath,
	}, &resp)
	return resp, err
}

func (k *Kernel) SavePreferences(filePath string, prefs map[string]any) (PreferencesSaveResult, error) {
	if prefs == nil {
		prefs = map[string]any{}
	}
	var resp PreferencesSaveResult
	err := k.Dispatch("preferences.save", map[string]any{
		"filePath":    filePath,
		"preferences": prefs,
	}, &resp)
	return resp, err
}

// Ratings HTTP request builder & response parser (2 ops).

func (k *Kernel) BuildRatingsRequest(req RatingsHTTPBuildRequest) (RatingsHTTPRequestSpec, error) {
	var resp RatingsHTTPRequestSpec
	err := k.Dispatch("ratings_http.build_request", req, &resp)
	return resp, err
}

func (k *Kernel) ParseRatingsResponse(req RatingsHTTPParseRequest, out any) error {
	if out == nil {
		return fmt.Errorf("ratings_http.parse_response: nil destination")
	}
	return k.Dispatch("ratings_http.parse_response", req, out)
}

func nonNilStrings(in []string) []string {
	if in == nil {
		return []string{}
	}
	return in
}
