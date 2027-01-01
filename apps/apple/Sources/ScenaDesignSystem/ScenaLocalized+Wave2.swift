import Foundation

extension ScenaLocalized {
    // MARK: - Playback & AirPlay
    public static var playbackAirplayRequiresAVFoundation: String {
        string(
            "playback.airplayRequiresAVFoundation",
            fallback: "AirPlay requires AVFoundation playback and is unavailable while using libmpv."
        )
    }

    // MARK: - Cinema HUD & Shortcuts
    public static var cinemaHudSubtitleDelayEarlier: String {
        string("cinema.hudSubtitleDelayEarlier", fallback: "Subtitle Delay −0.1s (G)")
    }
    public static func cinemaHudSubtitleDelayFormat(_ value: String) -> String {
        format("cinema.hudSubtitleDelayFormat", fallback: "Subtitle Delay: %@", value)
    }
    public static var cinemaHudSubtitleDelayLater: String {
        string("cinema.hudSubtitleDelayLater", fallback: "Subtitle Delay +0.1s (H)")
    }
    public static var shortcutsSubtitleDelay: String {
        string("shortcuts.subtitleDelay", fallback: "Adjust Subtitle Delay (−0.1s / +0.1s)")
    }

    // MARK: - Settings: WebChannel Background Audio & Companion Tools
    public static var settingsWebChannelBackgroundAudio: String {
        string("settings.webChannelBackgroundAudio", fallback: "Allow background audio for video channels")
    }
    public static var settingsWebChannelBackgroundAudioDesc: String {
        string(
            "settings.webChannelBackgroundAudioDesc",
            fallback: "Keep audio playing when switching away from a video web channel or hiding the window."
        )
    }
    public static var settingsToolsHealthTitle: String {
        string("settings.toolsHealthTitle", fallback: "Companion Tools")
    }
    public static var settingsToolsHealthRefresh: String {
        string("settings.toolsHealthRefresh", fallback: "Recheck")
    }
    public static var settingsToolsHealthAvailable: String {
        string("settings.toolsHealthAvailable", fallback: "Available")
    }
    public static var settingsToolsHealthMissing: String {
        string("settings.toolsHealthMissing", fallback: "Not Found")
    }
    public static var settingsToolsHealthLibmpv: String {
        string("settings.toolsHealthLibmpv", fallback: "libmpv")
    }
    public static var settingsToolsHealthFfmpeg: String {
        string("settings.toolsHealthFfmpeg", fallback: "ffmpeg")
    }
    public static var settingsToolsHealthYtDlp: String {
        string("settings.toolsHealthYtDlp", fallback: "yt-dlp")
    }
    public static var settingsToolsHealthImdb: String {
        string("settings.toolsHealthImdb", fallback: "IMDb Ratings Index")
    }
    public static var settingsToolsHealthCef: String {
        string("settings.toolsHealthCef", fallback: "CEF Runtime")
    }

    // MARK: - Podcasts HTTP Opt-In & Chapters
    public static var podcastsAllowHttpFeeds: String {
        string("podcasts.allowHttpFeeds", fallback: "Allow unencrypted HTTP feeds")
    }
    public static var podcastsAllowHttpFeedsDesc: String {
        string(
            "podcasts.allowHttpFeedsDesc",
            fallback: "Opt in to http:// RSS/Atom feeds when a podcast host does not support HTTPS."
        )
    }
    public static var podcastsChapters: String {
        string("podcasts.chapters", fallback: "Chapters")
    }
    public static var podcastsNoChapters: String {
        string("podcasts.noChapters", fallback: "No chapters in this episode.")
    }

    // MARK: - TubeWall Status Messages
    public static func wallStatusBookmarkFailed(_ error: String) -> String {
        format("wall.status.bookmarkFailedFormat", fallback: "Bookmark failed: %@", error)
    }
    public static func wallStatusBookmarkedMoment(_ label: String) -> String {
        format("wall.status.bookmarkedMomentFormat", fallback: "Bookmarked moment at %@", label)
    }
    public static func wallStatusCollectionFailed(_ error: String) -> String {
        format("wall.status.collectionFailedFormat", fallback: "Collection failed: %@", error)
    }
    public static func wallStatusFavoriteFailed(_ error: String) -> String {
        format("wall.status.favoriteFailedFormat", fallback: "Favorite failed: %@", error)
    }
    public static func wallStatusFeedFetchFinished(_ succeeded: Int, _ total: Int) -> String {
        format(
            "wall.status.feedFetchFinishedFormat",
            fallback: "Feed fetch finished (%d/%d offline feeds succeeded)",
            succeeded,
            total
        )
    }
    public static func wallStatusFeedSaveFailed(_ error: String) -> String {
        format("wall.status.feedSaveFailedFormat", fallback: "Failed to save feeds: %@", error)
    }
    public static var wallStatusFeedSaved: String {
        string("wall.status.feedSaved", fallback: "Saved feed configuration")
    }
    public static func wallStatusFetchingFeeds(_ count: Int) -> String {
        format("wall.status.fetchingFeedsFormat", fallback: "Fetching %d feed(s)…", count)
    }
    public static var wallStatusFfmpegNotFound: String {
        string(
            "wall.status.ffmpegNotFound",
            fallback: "ffmpeg not found in /opt/homebrew/bin/ffmpeg or /usr/local/bin/ffmpeg"
        )
    }
    public static func wallStatusInvalidFeed(_ name: String, _ error: String) -> String {
        format("wall.status.invalidFeedFormat", fallback: "Invalid feed '%@': %@", name, error)
    }
    public static func wallStatusLaunchAgentLoadFailed(_ exitCode: Int32) -> String {
        format(
            "wall.status.launchAgentLoadFailedFormat",
            fallback: "Failed to load LaunchAgent (launchctl exit %d)",
            Int(exitCode)
        )
    }
    public static func wallStatusLaunchAgentRecoveryFailed(_ exitCode: Int32, _ recoveryExitCode: Int32) -> String {
        format(
            "wall.status.launchAgentRecoveryFailedFormat",
            fallback: "Failed to load LaunchAgent (exit %d) and recovery failed (exit %d); schedule disabled",
            Int(exitCode),
            Int(recoveryExitCode)
        )
    }
    public static func wallStatusLaunchAgentRemoveFailed(_ error: String) -> String {
        format("wall.status.launchAgentRemoveFailedFormat", fallback: "Failed to remove LaunchAgent: %@", error)
    }
    public static func wallStatusLaunchAgentScheduled(_ time: String) -> String {
        format("wall.status.launchAgentScheduledFormat", fallback: "LaunchAgent scheduled for %@", time)
    }
    public static func wallStatusLaunchAgentUnloadFailed(_ exitCode: Int32) -> String {
        format(
            "wall.status.launchAgentUnloadFailedFormat",
            fallback: "Failed to unload LaunchAgent (launchctl exit %d)",
            Int(exitCode)
        )
    }
    public static func wallStatusLaunchAgentWriteFailed(_ error: String) -> String {
        format("wall.status.launchAgentWriteFailedFormat", fallback: "Failed to write LaunchAgent: %@", error)
    }
    public static func wallStatusMoveToTrashFailed(_ error: String) -> String {
        format("wall.status.moveToTrashFailedFormat", fallback: "Move to Trash failed: %@", error)
    }
    public static var wallStatusNeedTwoTilesToRandomize: String {
        string("wall.status.needTwoTilesToRandomize", fallback: "Need at least 2 tiles to randomize")
    }
    public static var wallStatusNoActiveTileToSeek: String {
        string("wall.status.noActiveTileToSeek", fallback: "No active tile to seek")
    }
    public static var wallStatusNoEnabledOfflineFeeds: String {
        string("wall.status.noEnabledOfflineFeeds", fallback: "No enabled offline feeds to fetch")
    }
    public static var wallStatusNoHeatmapPeaks: String {
        string("wall.status.noHeatmapPeaks", fallback: "No heatmap peaks loaded for current tile")
    }
    public static var wallStatusRandomizedTileOrder: String {
        string("wall.status.randomizedTileOrder", fallback: "Randomized tile order")
    }
    public static var wallStatusRemovedFromFavorites: String {
        string("wall.status.removedFromFavorites", fallback: "Removed from Favorites")
    }
    public static func wallStatusRestoredFile(_ name: String) -> String {
        format("wall.status.restoredFileFormat", fallback: "Restored %@", name)
    }
    public static func wallStatusSavedHighlightClip(_ name: String) -> String {
        format("wall.status.savedHighlightClipFormat", fallback: "Saved highlight clip: %@", name)
    }
    public static var wallStatusSavedToFavoritesClone: String {
        string("wall.status.savedToFavoritesClone", fallback: "Saved to Favorites (APFS Clone)")
    }
    public static func wallStatusScheduleInvalidQuery(_ name: String) -> String {
        format("wall.status.scheduleInvalidQueryFormat", fallback: "Cannot enable schedule: invalid query in '%@'", name)
    }
    public static var wallStatusScheduledFeedsDisabled: String {
        string("wall.status.scheduledFeedsDisabled", fallback: "Scheduled feeds disabled")
    }
    public static var wallStatusStreamCloneUnsupported: String {
        string("wall.status.streamCloneUnsupported", fallback: "Stream URLs cannot be cloned offline yet")
    }
    public static func wallStatusTrimFailedExit(_ exitCode: Int32, _ detail: String) -> String {
        format("wall.status.trimFailedExitFormat", fallback: "Trim failed (ffmpeg exit %d)%@", Int(exitCode), detail)
    }
    public static func wallStatusTrimFailed(_ error: String) -> String {
        format("wall.status.trimFailedFormat", fallback: "Trim failed: %@", error)
    }
    public static var wallStatusTrimRequiresLocalFile: String {
        string("wall.status.trimRequiresLocalFile", fallback: "Trim requires a local file")
    }
    public static var wallStatusTrimTimedOut: String {
        string("wall.status.trimTimedOut", fallback: "Trim timed out")
    }
    public static var wallStatusTrimmingHighlight: String {
        string("wall.status.trimmingHighlight", fallback: "Trimming highlight clip…")
    }
    public static func wallStatusUndoFailed(_ error: String) -> String {
        format("wall.status.undoFailedFormat", fallback: "Undo failed: %@", error)
    }
    public static func wallStatusUpdateFailed(_ error: String) -> String {
        format("wall.status.updateFailedFormat", fallback: "Update failed: %@", error)
    }
    public static func wallStatusUpdatedCollection(_ name: String) -> String {
        format("wall.status.updatedCollectionFormat", fallback: "Updated collection: %@", name)
    }
    public static var wallStatusUpdatedSuperFavorite: String {
        string("wall.status.updatedSuperFavorite", fallback: "Updated Super Favorite")
    }
    public static var wallStatusYtDlpNotInstalled: String {
        string("wall.status.ytDlpNotInstalled", fallback: "yt-dlp not installed; add feeds or install yt-dlp via Homebrew")
    }
}
