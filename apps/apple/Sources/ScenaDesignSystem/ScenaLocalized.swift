import Foundation

/// Typed UI copy aligned with `contracts/i18n/en.json` and `Localizable.xcstrings`.
public enum ScenaLocalized {
    private final class LanguageState: @unchecked Sendable {
        let lock = NSLock()
        var option: UILanguageOption = .system
        var bundle: Bundle = .main
    }
    private static let languageState = LanguageState()
    public static var languageOverride: UILanguageOption {
        languageState.lock.lock()
        defer { languageState.lock.unlock() }
        return languageState.option
    }
    public static func setLanguageOverride(_ option: UILanguageOption, bundle: Bundle = .main) {
        let resolved: Bundle = option == .system
            ? bundle
            : (bundle.path(forResource: option.rawValue, ofType: "lproj").flatMap(Bundle.init(path:)) ?? bundle)
        languageState.lock.lock()
        languageState.option = option
        languageState.bundle = resolved
        languageState.lock.unlock()
    }
    public static func string(_ key: String, fallback: String) -> String {
        languageState.lock.lock()
        let activeBundle = languageState.bundle
        languageState.lock.unlock()
        let localized = activeBundle.localizedString(forKey: key, value: fallback, table: nil)
        return localized.isEmpty ? fallback : localized
    }

    public static var appName: String { string("app.name", fallback: "Scena") }
    public static var appTagline: String { string("app.tagline", fallback: "Modular microkernel video player for Apple Silicon") }

    public static var navWatch: String { string("nav.watch", fallback: "Watch") }
    public static var navChannels: String { string("nav.channels", fallback: "CHANNELS") }
    public static var navLibrary: String { string("nav.library", fallback: "Library") }
    public static var navNowPlaying: String { string("nav.nowPlaying", fallback: "Now Playing") }
    public static var navMuteSource: String { string("nav.muteSource", fallback: "Mute Source") }
    public static var navUnmuteSource: String { string("nav.unmuteSource", fallback: "Unmute Source") }
    public static var navSources: String { string("nav.sources", fallback: "Sources") }
    public static var navRecentlyWatched: String { string("nav.recentlyWatched", fallback: "Recently Enjoyed") }
    public static var navLibrarySection: String { string("nav.librarySection", fallback: "Library") }
    public static var navLocalMedia: String { string("nav.localMedia", fallback: "Local Media") }
    public static var navSectionVideo: String { string("nav.sectionVideo", fallback: "Watching") }
    public static var navSectionAudio: String { string("nav.sectionAudio", fallback: "Listening") }
    public static var navSectionReading: String { string("nav.sectionReading", fallback: "Reading") }
    public static var navSectionOther: String { string("nav.sectionOther", fallback: "Other") }
    public static var navAllVideos: String { string("nav.allVideos", fallback: "All Videos") }
    public static var libraryInProgress: String { string("library.inProgress", fallback: "In Progress") }
    public static var librarySort: String { string("library.sort", fallback: "Sort") }
    public static var librarySortTitle: String { string("library.sortTitle", fallback: "Title") }
    public static var librarySortModified: String { string("library.sortModified", fallback: "Date Modified") }
    public static var librarySortDuration: String { string("library.sortDuration", fallback: "Duration") }
    public static var librarySortRecentlyWatched: String { string("library.sortRecentlyWatched", fallback: "Recently Watched") }
    public static var libraryEmptyInProgress: String { string("library.emptyInProgress", fallback: "No Videos in Progress") }
    public static var libraryEmptyInProgressHint: String { string("library.emptyInProgressHint", fallback: "Videos you start watching will stay here until finished.") }
    public static var libraryEmptyFolder: String { string("library.emptyFolder", fallback: "No Videos in This Folder") }
    public static var libraryEmptyFolderHint: String { string("library.emptyFolderHint", fallback: "This folder does not contain any supported video files.") }
    public static var libraryShowAllVideos: String { string("library.showAllVideos", fallback: "Show All Videos") }
    public static var libraryPlay: String { string("library.play", fallback: "Play") }
    public static var libraryPlayFromStart: String { string("library.playFromStart", fallback: "Play from Start") }
    public static var libraryOpenInVideoWall: String { string("library.openInVideoWall", fallback: "Open in Wall") }
    public static var libraryMarkWatched: String { string("library.markWatched", fallback: "Mark as Watched") }
    public static var libraryMarkUnwatched: String { string("library.markUnwatched", fallback: "Mark as Unwatched") }
    public static var libraryHideFolder: String { string("library.hideFolder", fallback: "Hide Folder") }
    public static var libraryRemoveSource: String { string("library.removeSource", fallback: "Remove Source") }
    public static var historyEmptyTitle: String { string("history.emptyTitle", fallback: "Nothing Watched Yet") }
    public static var historyEmptySubtitle: String { string("history.emptySubtitle", fallback: "Play a local video, open a stream URL, or watch Netflix and Prime Video to see items here.") }
    public static var historyResumeOn: String { string("history.resumeOn", fallback: "Resume on") }
    public static var historyResume: String { string("history.resume", fallback: "Resume") }
    public static var historyRemove: String { string("history.remove", fallback: "Remove from Recently Watched") }
    public static var historyHideFolder: String { string("history.hideFolder", fallback: "Hide Folder from Recently Watched") }
    public static var historyRevealInFinder: String { string("history.revealInFinder", fallback: "Reveal in Finder") }
    public static var historyLocalSource: String { string("history.localSource", fallback: "Local") }
    public static var historyURLSource: String { string("history.urlSource", fallback: "Stream") }
    public static var historyTubeWallSource: String { string("history.tubeWallSource", fallback: "Wall") }
    public static var historySearchPlaceholder: String { string("history.searchPlaceholder", fallback: "Search watch history") }
    public static var historyFilterAll: String { string("history.filterAll", fallback: "All") }
    public static var historyFilterVideo: String { string("history.filterVideo", fallback: "Watching") }
    public static var historyFilterAudio: String { string("history.filterAudio", fallback: "Listening") }
    public static var historyFilterReading: String { string("history.filterReading", fallback: "Reading") }
    public static func historyFilterEmpty(_ domain: String) -> String { format("history.filterEmpty", fallback: "No %@ Items", domain) }
    public static var navInspector: String { string("nav.inspector", fallback: "Inspector") }
    public static var navMiniPlayer: String { string("nav.miniPlayer", fallback: "Mini-Player") }
    public static var navToggleSidebar: String { string("nav.toggleSidebar", fallback: "Toggle Sidebar") }

    public static var actionOpenFile: String { string("action.openFile", fallback: "Open File…") }
    public static var actionOpenURL: String { string("action.openURL", fallback: "Open URL…") }
    public static var actionAddFolder: String { string("action.addFolder", fallback: "Add Folder…") }
    public static var actionPlay: String { string("action.play", fallback: "Play") }
    public static var actionPause: String { string("action.pause", fallback: "Pause") }
    public static var actionSkipBack: String { string("action.skipBack", fallback: "Skip Back 10 Seconds") }
    public static var actionSkipForward: String { string("action.skipForward", fallback: "Skip Forward 10 Seconds") }
    public static var actionMute: String { string("action.mute", fallback: "Mute") }
    public static var actionUnmute: String { string("action.unmute", fallback: "Unmute") }
    public static var actionLoop: String { string("action.loop", fallback: "Loop") }
    public static var actionDismiss: String { string("action.dismiss", fallback: "Dismiss") }
    public static var actionRetry: String { string("action.retry", fallback: "Retry") }
    public static var actionOpenInDefaultApp: String { string("action.openInDefaultApp", fallback: "Open in Default App") }
    public static var actionExpandToCinema: String { string("action.expandToCinema", fallback: "Open in Main Window") }
    public static var actionAirPlay: String { string("action.airplay", fallback: "AirPlay") }
    public static var airplayActiveTitle: String { string("airplay.activeTitle", fallback: "Playing on AirPlay") }
    public static var airplayExternalSubtitleNote: String { string("airplay.externalSubtitleNote", fallback: "External subtitle overlays remain local. Use embedded captions for AirPlay video.") }

    public static var subtitleMenuTitle: String { string("subtitle.menuTitle", fallback: "Subtitles") }
    public static var subtitleOff: String { string("subtitle.off", fallback: "Off") }
    public static var subtitleLoadFile: String { string("subtitle.loadFile", fallback: "Load Subtitle…") }
    public static var subtitleEmbeddedSection: String { string("subtitle.embeddedSection", fallback: "Embedded") }
    public static var subtitleExternalSection: String { string("subtitle.externalSection", fallback: "External") }
    public static var subtitleDelayMinus: String { string("subtitle.delayMinus", fallback: "−0.5s") }
    public static var subtitleDelayPlus: String { string("subtitle.delayPlus", fallback: "+0.5s") }
    public static var subtitleDelayReset: String { string("subtitle.delayReset", fallback: "Reset Offset") }
    public static var subtitleOffsetLabel: String { string("subtitle.offsetLabel", fallback: "Offset") }
    public static var subtitleLoaded: String { string("subtitle.loaded", fallback: "Subtitle Loaded") }
    public static var subtitleNone: String { string("subtitle.none", fallback: "No Subtitles") }
    public static var subtitleEmbeddedLabel: String { string("subtitle.embeddedLabel", fallback: "Embedded") }
    public static var subtitleExternalLabel: String { string("subtitle.externalLabel", fallback: "External") }
    public static var subtitleSettingsSection: String { string("subtitle.settingsSection", fallback: "Subtitles") }
    public static var subtitlePreview: String { string("subtitle.preview", fallback: "Preview") }
    public static var subtitlePreviewSample: String { string("subtitle.previewSample", fallback: "Welcome to Scena — crisp bilingual subtitles.\n欢迎使用 Scena —— 清晰易读的中英字幕预览。") }
    public static var subtitleSize: String { string("subtitle.size", fallback: "Size") }
    public static var subtitleSizePresets: String { string("subtitle.sizePresets", fallback: "Presets") }
    public static var subtitleSizeSmall: String { string("subtitle.sizeSmall", fallback: "Small") }
    public static var subtitleSizeMedium: String { string("subtitle.sizeMedium", fallback: "Medium") }
    public static var subtitleSizeLarge: String { string("subtitle.sizeLarge", fallback: "Large") }
    public static var subtitleSizeExtraLarge: String { string("subtitle.sizeExtraLarge", fallback: "Extra Large") }
    public static var subtitleFontFamily: String { string("subtitle.fontFamily", fallback: "Font") }
    public static var subtitleFontWeight: String { string("subtitle.fontWeight", fallback: "Weight") }
    public static var subtitleTextColor: String { string("subtitle.textColor", fallback: "Color") }
    public static var subtitleBackdrop: String { string("subtitle.backdrop", fallback: "Backdrop") }
    public static var subtitleVerticalPosition: String { string("subtitle.verticalPosition", fallback: "Position") }
    public static var subtitleVerticalMargin: String { string("subtitle.verticalMargin", fallback: "Margin") }
    public static var subtitleResetStyle: String { string("subtitle.resetStyle", fallback: "Reset Subtitle Style") }
    public static var subtitleSmallerText: String { string("subtitle.smallerText", fallback: "Smaller Text (−2pt)") }
    public static var subtitleLargerText: String { string("subtitle.largerText", fallback: "Larger Text (+2pt)") }
    public static var subtitleResetSize: String { string("subtitle.resetSize", fallback: "Reset Size") }
    public static var subtitleOpenSettings: String { string("subtitle.openSettings", fallback: "Subtitle Settings…") }
    public static var subtitleFontSystem: String { string("subtitle.fontSystem", fallback: "SF Pro") }
    public static var subtitleFontPingFangSC: String { string("subtitle.fontPingFangSC", fallback: "PingFang SC") }
    public static var subtitleFontHiraginoSans: String { string("subtitle.fontHiraginoSans", fallback: "Hiragino Sans") }
    public static var subtitleFontRounded: String { string("subtitle.fontRounded", fallback: "SF Rounded") }
    public static var subtitleFontSerif: String { string("subtitle.fontSerif", fallback: "New York") }
    public static var subtitleFontMonospaced: String { string("subtitle.fontMonospaced", fallback: "SF Mono") }
    public static var subtitleWeightRegular: String { string("subtitle.weightRegular", fallback: "Regular") }
    public static var subtitleWeightMedium: String { string("subtitle.weightMedium", fallback: "Medium") }
    public static var subtitleWeightSemibold: String { string("subtitle.weightSemibold", fallback: "Semibold") }
    public static var subtitleWeightBold: String { string("subtitle.weightBold", fallback: "Bold") }
    public static var subtitleColorWhite: String { string("subtitle.colorWhite", fallback: "White") }
    public static var subtitleColorCinemaYellow: String { string("subtitle.colorCinemaYellow", fallback: "Cinema Yellow") }
    public static var subtitleColorCyan: String { string("subtitle.colorCyan", fallback: "Cyan") }
    public static var subtitleBackdropCinemaShadow: String { string("subtitle.backdropCinemaShadow", fallback: "Cinema Shadow") }
    public static var subtitleBackdropTranslucentPill: String { string("subtitle.backdropTranslucentPill", fallback: "Translucent Pill") }
    public static var subtitleBackdropHighContrastBox: String { string("subtitle.backdropHighContrastBox", fallback: "High-Contrast Box") }
    public static var subtitlePositionBottom: String { string("subtitle.positionBottom", fallback: "Bottom") }
    public static var subtitlePositionLower: String { string("subtitle.positionLower", fallback: "Lower") }
    public static var subtitlePositionTop: String { string("subtitle.positionTop", fallback: "Top") }
    public static var osdSubtitleSizePrefix: String { string("osd.subtitleSizePrefix", fallback: "Subtitle Size") }
    public static var osdSubtitleStyleReset: String { string("osd.subtitleStyleReset", fallback: "Subtitle Style Reset") }

    public static var audioMenuTitle: String { string("audio.menuTitle", fallback: "Audio Track") }
    public static var audioNone: String { string("audio.none", fallback: "No Audio Tracks") }

    public static var playbackSpeed: String { string("playback.speed", fallback: "Speed") }
    public static var playbackFrameBack: String { string("playback.frameBack", fallback: "Previous Frame") }
    public static var playbackFrameForward: String { string("playback.frameForward", fallback: "Next Frame") }

    public static var osdPlay: String { string("osd.play", fallback: "Play") }
    public static var osdPause: String { string("osd.pause", fallback: "Pause") }
    public static var osdMuted: String { string("osd.muted", fallback: "Muted") }
    public static var osdUnmuted: String { string("osd.unmuted", fallback: "Unmuted") }
    public static var osdSubtitlesOff: String { string("osd.subtitlesOff", fallback: "Subtitles Off") }
    public static var osdSubtitlesOn: String { string("osd.subtitlesOn", fallback: "Subtitles On") }
    public static var osdNoSubtitle: String { string("osd.noSubtitle", fallback: "No Subtitle") }
    public static var osdFrameStepBack: String { string("osd.frameStepBack", fallback: "−1 Frame") }
    public static var osdFrameStepForward: String { string("osd.frameStepForward", fallback: "+1 Frame") }
    public static var actionEnterFullScreen: String { string("action.enterFullScreen", fallback: "Enter Full Screen") }
    public static var actionExitFullScreen: String { string("action.exitFullScreen", fallback: "Exit Full Screen") }
    public static var actionRevealPlugins: String { string("action.revealPlugins", fallback: "Reveal Plugins Folder") }

    public static var emptyLibraryTitle: String { string("empty.libraryTitle", fallback: "No Videos Yet") }
    public static var emptyLibrarySubtitle: String { string("empty.librarySubtitle", fallback: "Add a local folder to browse videos and resume playback.") }
    public static var emptyPlayerTitle: String { string("empty.playerTitle", fallback: "Ready to Play") }
    public static var emptyPlayerSubtitle: String { string("empty.playerSubtitle", fallback: "Open a video file or select one from your library.") }

    public static var inspectorTracksInfo: String { string("inspector.tracksInfo", fallback: "Tracks & Info") }
    public static var inspectorAudioTrack: String { string("inspector.audioTrack", fallback: "Audio") }
    public static var inspectorSubtitles: String { string("inspector.subtitles", fallback: "Subtitles") }
    public static var inspectorSubtitleOffset: String { string("inspector.subtitleOffset", fallback: "Subtitle Offset") }
    public static var settingsAutoPauseAudioFocus: String { string("settings.autoPauseAudioFocus", fallback: "Pause other sources when switching playback") }
    public static var settingsSingleClickPause: String { string("settings.singleClickPause", fallback: "Single-click video to play or pause") }
    public static var settingsShowMenuBarIcon: String { string("settings.showMenuBarIcon", fallback: "Show menu bar icon") }
    public static var settingsCloseToTray: String { string("settings.closeToTray", fallback: "Close window to system tray") }
    public static var settingsCloseToTrayDesc: String { string("settings.closeToTrayDesc", fallback: "Keep Scena running in the tray when closing the main window") }
    public static var settingsTabRatings: String { string("settings.tab.ratings", fallback: "Ratings") }
    public static var settingsDockAnimationEnabled: String { string("settings.dockAnimationEnabled", fallback: "Animate Dock & menu bar icon while playing") }
    public static var settingsTrayAnimationStyle: String { string("settings.trayAnimationStyle", fallback: "Tray icon animation") }
    public static var settingsTrayAnimationStyleDescription: String { string("settings.trayAnimationStyleDescription", fallback: "Animate the tray icon while media is playing. The app icon stays static.") }
    public static var settingsTrayAnimationBuildEcho: String { string("settings.trayAnimation.buildEcho", fallback: "Build & Echo") }
    public static var settingsTrayAnimationDepthShimmer: String { string("settings.trayAnimation.depthShimmer", fallback: "Depth Shimmer") }
    public static var settingsTrayAnimationOff: String { string("settings.trayAnimation.off", fallback: "Off") }
    public static var inspectorNoPluginData: String { string("inspector.noPluginData", fallback: "No Plugin Data") }
    public static var inspectorNoPluginDataDetail: String { string("inspector.noPluginDataDetail", fallback: "This plugin has no items to show for the current video.") }
    public static var inspectorInspecting: String { string("inspector.inspecting", fallback: "Inspecting Media…") }

    public static var settingsGeneral: String { string("settings.general", fallback: "General") }
    public static var settingsAppearance: String { string("settings.appearance", fallback: "Appearance") }
    public static var settingsAppearanceDark: String { string("settings.appearanceDark", fallback: "Dark") }
    public static var settingsAppearanceSystem: String { string("settings.appearanceSystem", fallback: "System") }
    public static var settingsAppearanceLight: String { string("settings.appearanceLight", fallback: "Light") }
    public static var settingsWatchHistory: String { string("settings.watchHistory", fallback: "Watch History") }
    public static var settingsPauseHistory: String { string("settings.pauseHistory", fallback: "Pause Watch History") }
    public static var settingsHiddenFolders: String { string("settings.hiddenFolders", fallback: "Hidden Folders") }
    public static var settingsHiddenFoldersEmpty: String { string("settings.hiddenFoldersEmpty", fallback: "No hidden folders. Files inside hidden folders are never logged or thumbnailed.") }
    public static var settingsAddHiddenFolder: String { string("settings.addHiddenFolder", fallback: "Add Folder…") }
    public static var settingsRemoveHiddenFolder: String { string("settings.removeHiddenFolder", fallback: "Remove") }
    public static var settingsClearHistory: String { string("settings.clearHistory", fallback: "Clear Recently Watched…") }
    public static var settingsClearHistoryConfirmTitle: String { string("settings.clearHistoryConfirmTitle", fallback: "Clear Recently Watched?") }
    public static var settingsClearHistoryConfirmMessage: String { string("settings.clearHistoryConfirmMessage", fallback: "This deletes all watch history entries and cached thumbnails. Your hidden folders list is kept.") }
    public static var settingsClearHistoryAction: String { string("settings.clearHistoryAction", fallback: "Clear History") }
    public static var settingsPlayback: String { string("settings.playback", fallback: "Playback") }
    public static var settingsPlugins: String { string("settings.plugins", fallback: "Plugins") }
    public static var settingsPluginsHint: String { string("settings.pluginsHint", fallback: "Toggle capabilities live without restarting playback. Drop external JSON-RPC or .webChannel plugins into Application Support/Scena/Plugins.") }
    public static var pluginsSectionChannels: String { string("plugins.sectionChannels", fallback: "Streaming Channels") }
    public static var pluginsSectionCore: String { string("plugins.sectionCore", fallback: "Core & Extension Plugins") }
    public static var pluginsAddChannel: String { string("plugins.addChannel", fallback: "Add Channel…") }
    public static var pluginsImport: String { string("plugins.import", fallback: "Import…") }
    public static var pluginsImportPrompt: String { string("plugins.importPrompt", fallback: "Import") }
    public static var pluginsImportMessage: String { string("plugins.importMessage", fallback: "Choose a plugin folder containing plugin.json or a standalone plugin.json manifest.") }
    public static var pluginsReload: String { string("plugins.reload", fallback: "Reload Plugins") }
    public static var pluginsSearchPlaceholder: String { string("plugins.searchPlaceholder", fallback: "Filter by name, host, or ID…") }
    public static var pluginsClearSearch: String { string("plugins.clearSearch", fallback: "Clear Filter") }
    public static var pluginsBadgeBuiltIn: String { string("plugins.badgeBuiltIn", fallback: "Built-in") }
    public static var pluginsBadgeExternal: String { string("plugins.badgeExternal", fallback: "External") }
    public static var pluginsConfigure: String { string("plugins.configure", fallback: "Configure Channel") }
    public static var pluginsRemove: String { string("plugins.remove", fallback: "Remove Plugin") }
    public static var pluginsRemoveConfirmTitle: String { string("plugins.removeConfirmTitle", fallback: "Remove External Plugin?") }
    public static var pluginsRemoveConfirmAction: String { string("plugins.removeConfirmAction", fallback: "Remove Plugin") }
    public static var pluginsNoMatches: String { string("plugins.noMatches", fallback: "No plugins match the current filter.") }
    public static var pluginsDismissBanner: String { string("plugins.dismissBanner", fallback: "Dismiss Message") }
    public static var pluginsDone: String { string("plugins.done", fallback: "Done") }
    public static var pluginsDiscoveryErrors: String { string("plugins.discoveryErrors", fallback: "Invalid Plugin Folders") }
    public static var pluginsAddChannelTitle: String { string("plugins.addChannelTitle", fallback: "Add Streaming Channel") }
    public static var pluginsAddChannelName: String { string("plugins.addChannelName", fallback: "Service Name") }
    public static var pluginsAddChannelNamePlaceholder: String { string("plugins.addChannelNamePlaceholder", fallback: "e.g. Disney+") }
    public static var pluginsAddChannelURL: String { string("plugins.addChannelURL", fallback: "Home URL") }
    public static var pluginsAddChannelURLPlaceholder: String { string("plugins.addChannelURLPlaceholder", fallback: "https://www.example.com") }
    public static var pluginsAddChannelIcon: String { string("plugins.addChannelIcon", fallback: "Icon") }
    public static var pluginsAddChannelAdvanced: String { string("plugins.addChannelAdvanced", fallback: "Advanced") }
    public static var pluginsAddChannelAllowedHosts: String { string("plugins.addChannelAllowedHosts", fallback: "Extra Allowed Hosts") }
    public static var pluginsAddChannelAllowedHostsPlaceholder: String { string("plugins.addChannelAllowedHostsPlaceholder", fallback: "cdn.example.net, video.example.com") }
    public static var pluginsAddChannelAuthHosts: String { string("plugins.addChannelAuthHosts", fallback: "Auth / SSO Hosts") }
    public static var pluginsAddChannelAuthHostsPlaceholder: String { string("plugins.addChannelAuthHostsPlaceholder", fallback: "auth.example.com") }
    public static var pluginsAddChannelHistoryPatterns: String { string("plugins.addChannelHistoryPatterns", fallback: "Watch History Prefixes") }
    public static var pluginsAddChannelHistoryPatternsPlaceholder: String { string("plugins.addChannelHistoryPatternsPlaceholder", fallback: "/watch/, /video/") }
    public static var pluginsAddChannelSummary: String { string("plugins.addChannelSummary", fallback: "Summary") }
    public static var pluginsAddChannelSummaryPlaceholder: String { string("plugins.addChannelSummaryPlaceholder", fallback: "Optional description shown in Settings") }
    public static var pluginsAddChannelSubmit: String { string("plugins.addChannelSubmit", fallback: "Add Channel") }
    public static var pluginsAddChannelURLHint: String { string("plugins.addChannelURLHint", fallback: "Only https:// URLs are allowed. The channel's host is automatically added to Allowed Hosts.") }
    public static var pluginsAddChannelNameError: String { string("plugins.addChannelNameError", fallback: "Enter a service name.") }
    public static var pluginsAddChannelURLError: String { string("plugins.addChannelURLError", fallback: "Enter a valid https:// URL with a host.") }

    public static var openURLTitle: String { string("openURL.title", fallback: "Open URL") }
    public static var openURLPlaceholder: String { string("openURL.placeholder", fallback: "https://example.com/video") }
    public static var openURLDirectStream: String { string("openURL.directStream", fallback: "Direct stream URL") }
    public static var openURLResolving: String { string("openURL.resolving", fallback: "Resolving stream…") }
    public static var openURLCancel: String { string("openURL.cancel", fallback: "Cancel") }
    public static var openURLOpen: String { string("openURL.open", fallback: "Open") }

    public static var statusReady: String { string("status.ready", fallback: "Ready") }
    public static var statusPlaying: String { string("status.playing", fallback: "Playing") }
    public static var statusPaused: String { string("status.paused", fallback: "Paused") }

    public static var navTubeWall: String { string("nav.tubeWall", fallback: "Wall") }
    public static var navStages: String { string("nav.stages", fallback: "Watch") }
    public static var tubeWallDirector: String { string("tubeWall.director", fallback: "Director") }
    public static var settingsTubeWall: String { string("settings.tubeWall", fallback: "Wall") }
    public static var settingsChannelsAndPlugins: String { string("settings.channelsAndPlugins", fallback: "Channels & Plugins") }
    public static var settingsChannels: String { string("settings.channels", fallback: "Channels") }
    public static var settingsWebChannelsMasterToggle: String { string("settings.webChannelsMasterToggle", fallback: "Enable Web Channels") }
    public static var settingsWebChannelsMasterDescription: String { string("settings.webChannelsMasterDescription", fallback: "Turning Web Channels off hides them from the sidebar and releases active web sessions while preserving logins, order, and preferences.") }
    public static var settingsWebChannelsDisabledBanner: String { string("settings.webChannelsDisabledBanner", fallback: "Web Channels are turned off. All active sessions were released; logins, order, and per-channel settings are preserved.") }
    public static func settingsChannelsFooter(_ path: String) -> String {
        string("settings.channelsFooter", fallback: "User channels live in \(path)/Channels/. Legacy web channels in Plugins/ are still discovered read-only.")
            .replacingOccurrences(of: "{path}", with: path)
    }
    public static func settingsImportedChannelRedirect(_ name: String) -> String {
        string("settings.importedChannelRedirect", fallback: "Imported web channel \"\(name)\" into Channels/.")
            .replacingOccurrences(of: "{name}", with: name)
    }
    public static var settingsRevealSupportFolder: String { string("settings.revealSupportFolder", fallback: "Reveal") }
    public static var settingsApplication: String { string("settings.application", fallback: "Application") }
    public static var settingsPresenceAndMiniPlayer: String { string("settings.presenceAndMiniPlayer", fallback: "Presence & Mini-Player") }
    public static var settingsName: String { string("settings.name", fallback: "Name") }
    public static var settingsVersion: String { string("settings.version", fallback: "Version") }
    public static var settingsSupportFolder: String { string("settings.supportFolder", fallback: "Support Folder") }
    public static var settingsKeepMiniOnTop: String { string("settings.keepMiniOnTop", fallback: "Keep Mini-Player always on top") }
    public static var settingsDefaults: String { string("settings.defaults", fallback: "Defaults") }
    public static var settingsBackends: String { string("settings.backends", fallback: "Backends") }
    public static var settingsVolume: String { string("settings.volume", fallback: "Volume") }
    public static var settingsEnableVideoWall: String { string("settings.enableVideoWall", fallback: "Enable Wall") }
    public static var settingsEnableVideoWallHint: String { string("settings.enableVideoWallHint", fallback: "Enable Wall to configure layouts, Director pacing, collections, and feeds.") }
    public static var channelsCategoryAll: String { string("channels.categoryAll", fallback: "All") }
    public static var channelsCategoryInternational: String { string("channels.categoryInternational", fallback: "International") }
    public static var channelsCategoryCN: String { string("channels.categoryCN", fallback: "CN") }
    public static var channelsCategoryMusic: String { string("channels.categoryMusic", fallback: "Listening") }
    public static var channelsCategoryReading: String { string("channels.categoryReading", fallback: "Reading") }
    public static var channelsCategoryCustom: String { string("channels.categoryCustom", fallback: "Custom") }
    public static var channelsPin: String { string("channels.pin", fallback: "Pin Channel") }
    public static var channelsUnpin: String { string("channels.unpin", fallback: "Unpin Channel") }
    public static var channelsMoveUp: String { string("channels.moveUp", fallback: "Move Up") }
    public static var channelsMoveDown: String { string("channels.moveDown", fallback: "Move Down") }
    public static var channelsPinnedSection: String { string("channels.pinnedSection", fallback: "Pinned") }
    public static var trayOpenFile: String { string("tray.openFile", fallback: "Open File…") }
    public static var trayRecentlyWatched: String { string("tray.recentlyWatched", fallback: "Recently Enjoyed") }
    public static var trayNoHistory: String { string("tray.noHistory", fallback: "No Recent Items") }
    public static var trayShowWindow: String { string("tray.showWindow", fallback: "Show Scena") }
    public static var trayQuit: String { string("tray.quit", fallback: "Quit Scena") }
    public static var inspectorMediaInfo: String { string("inspector.mediaInfo", fallback: "Media Info") }
    public static var inspectorTracks: String { string("inspector.tracks", fallback: "Tracks") }
    public static var inspectorNoMediaOpen: String { string("inspector.noMediaOpen", fallback: "No Media Open") }
    public static var inspectorNoMediaOpenHint: String { string("inspector.noMediaOpenHint", fallback: "Open a video to inspect container metadata, audio tracks, and subtitles.") }
    public static var inspectorActions: String { string("inspector.actions", fallback: "Actions") }
    public static var inspectorQuality: String { string("inspector.quality", fallback: "Quality") }
    public static var inspectorResolution: String { string("inspector.resolution", fallback: "Resolution") }
    public static var inspectorSize: String { string("inspector.size", fallback: "Size") }
    public static var wallShortcuts: String { string("wall.shortcuts", fallback: "Shortcuts") }
    public static var wallStartFirstPeak: String { string("wall.startFirstPeak", fallback: "Start at First Peak") }
    public static var wallRandomHeatPoint: String { string("wall.randomHeatPoint", fallback: "Random Heat Point") }
    public static var wallCollections: String { string("wall.collections", fallback: "Collections") }
    public static var wallNewCollection: String { string("wall.newCollection", fallback: "New Collection") }
    public static var wallCollectionPrompt: String { string("wall.collectionPrompt", fallback: "e.g., Sci-Fi, Docs") }
    public static var wallAddCollection: String { string("wall.addCollection", fallback: "Add") }
    public static var pluginsConfigureShort: String { string("plugins.configureShort", fallback: "Configure") }
    public static var pluginsAddOrImport: String { string("plugins.addOrImport", fallback: "Add") }
    public static var pluginsCategory: String { string("plugins.category", fallback: "Category") }
    public static var inspectorDefaultAudio: String { string("inspector.defaultAudio", fallback: "Default Audio") }
    public static var wallRenameCollection: String { string("wall.renameCollection", fallback: "Rename") }
    public static var wallDeleteCollection: String { string("wall.deleteCollection", fallback: "Delete") }
    public static var wallDirectorPresetCalm: String { string("wall.directorPresetCalm", fallback: "Calm") }
    public static var wallDirectorPresetBalanced: String { string("wall.directorPresetBalanced", fallback: "Balanced") }
    public static var wallDirectorPresetEnergetic: String { string("wall.directorPresetEnergetic", fallback: "Energetic") }
    public static var wallAdvanced: String { string("wall.advanced", fallback: "Advanced") }
    public static var wallTargetDisplay: String { string("wall.targetDisplay", fallback: "Hero Display") }
    public static var inspectorChannelInfo: String { string("inspector.channelInfo", fallback: "Channel") }
    public static var inspectorWallInfo: String { string("inspector.wallInfo", fallback: "Wall") }
    public static var inspectorBookmarks: String { string("inspector.bookmarks", fallback: "Bookmarks") }

    public static var tubeWallEmptyTitle: String { string("tubeWall.emptyTitle", fallback: "No Videos on Wall") }
    public static var tubeWallEmptySubtitle: String { string("tubeWall.emptySubtitle", fallback: "Add a folder to Local Library, open a folder here, or stream a web URL.") }
    public static var tubeWallOpenFolder: String { string("tubeWall.openFolder", fallback: "Open Folder…") }
    public static var tubeWallStreamURL: String { string("tubeWall.streamURL", fallback: "Stream URL…") }
    public static var tubeWallOnStage: String { string("tubeWall.onStage", fallback: "ON STAGE") }
    public static var tubeWallUpNext: String { string("tubeWall.upNext", fallback: "UP NEXT") }
    public static var tubeWallNextCut: String { string("tubeWall.nextCut", fallback: "Next Cut") }
    public static var tubeWallPreCue: String { string("tubeWall.preCue", fallback: "Pre-Cue") }
    public static var tubeWallFavorite: String { string("tubeWall.favorite", fallback: "Favorite") }
    public static var tubeWallSuperFavorite: String { string("tubeWall.superFavorite", fallback: "Super Favorite") }
    public static var tubeWallBookmarkMoment: String { string("tubeWall.bookmarkMoment", fallback: "Bookmark Moment") }
    public static var tubeWallTrimClip: String { string("tubeWall.trimClip", fallback: "Trim Highlight Clip") }
    public static var tubeWallMoveToTrash: String { string("tubeWall.moveToTrash", fallback: "Move to Trash") }
    public static var tubeWallUndoTrash: String { string("tubeWall.undoTrash", fallback: "Undo") }
    public static var tubeWallMovedToTrash: String { string("tubeWall.movedToTrash", fallback: "Moved to Trash") }
    public static var tubeWallDualDisplayActive: String { string("tubeWall.dualDisplayActive", fallback: "Dual Display Active") }
    public static var tubeWallBoostSimilar: String { string("tubeWall.boostSimilar", fallback: "Boost Similar to Favorites") }
    public static var tubeWallFetchNow: String { string("tubeWall.fetchNow", fallback: "Fetch Now") }

    public static var navStreaming: String { string("nav.streaming", fallback: "CHANNELS") }
    public static var navNetflix: String { string("nav.netflix", fallback: "Netflix") }
    public static var navPrimeVideo: String { string("nav.primeVideo", fallback: "Prime Video") }
    public static var settingsNetflix: String { string("settings.netflix", fallback: "Netflix") }
    public static var settingsPrimeVideo: String { string("settings.primeVideo", fallback: "Prime Video") }
    public static var webChannelBack: String { string("webChannel.back", fallback: "Back") }
    public static var webChannelForward: String { string("webChannel.forward", fallback: "Forward") }
    public static var webChannelReload: String { string("webChannel.reload", fallback: "Reload") }
    public static var webChannelStop: String { string("webChannel.stop", fallback: "Stop Loading") }
    public static var webChannelHome: String { string("webChannel.home", fallback: "Home") }
    public static var webChannelCopyLink: String { string("webChannel.copyLink", fallback: "Copy Link") }
    public static var webChannelMore: String { string("webChannel.more", fallback: "Channel Actions") }
    public static var webChannelRegion: String { string("webChannel.region", fallback: "Region") }
    public static var webChannelOpenInSafari: String { string("webChannel.openInSafari", fallback: "Open in Safari") }
    public static var webChannelSignOut: String { string("webChannel.signOut", fallback: "Sign Out / Clear Session") }
    public static var webChannelSignOutConfirmTitle: String { string("webChannel.signOutConfirmTitle", fallback: "Clear Session Data?") }
    public static var webChannelSignOutConfirmAction: String { string("webChannel.signOutConfirmAction", fallback: "Clear Session") }
    public static var webChannelUserAgent: String { string("webChannel.userAgent", fallback: "User-Agent") }
    public static var webChannelUserAgentReset: String { string("webChannel.userAgentReset", fallback: "Reset to Safari Default") }
    public static var webChannelUserAgentHint: String { string("webChannel.userAgentHint", fallback: "Leave blank to use the built-in macOS Safari Desktop User-Agent for FairPlay DRM playback.") }
    public static var webChannelSendToVideoWall: String { string("webChannel.sendToVideoWall", fallback: "Send to Wall") }
    public static var webChannelAllowHostAndReload: String { string("webChannel.allowHostAndReload", fallback: "Allow Host & Reload") }
    public static var webChannelFindPlaceholder: String { string("webChannel.findPlaceholder", fallback: "Find in Page…") }

    public static var queueSectionTitle: String { string("queue.sectionTitle", fallback: "Up Next") }
    public static var queueAutoNext: String { string("queue.autoNext", fallback: "Auto-Next Episode") }
    public static var queueNext: String { string("queue.next", fallback: "Next Episode") }
    public static var queuePrevious: String { string("queue.previous", fallback: "Previous Episode") }
    public static var queueEmpty: String { string("queue.empty", fallback: "No sibling videos in this folder.") }
    public static var queuePrivateBadge: String { string("queue.privateBadge", fallback: "Private session") }
    public static var chaptersSectionTitle: String { string("chapters.sectionTitle", fallback: "Chapters") }
    public static var chaptersPrevious: String { string("chapters.previous", fallback: "Previous Chapter") }
    public static var chaptersNext: String { string("chapters.next", fallback: "Next Chapter") }
    public static var subtitlePrimarySection: String { string("subtitle.primarySection", fallback: "Primary") }
    public static var subtitleSecondarySection: String { string("subtitle.secondarySection", fallback: "Secondary") }
    public static var subtitleSecondaryTopAnchored: String { string("subtitle.secondaryTopAnchored", fallback: "Anchor secondary subtitles at top") }
    public static var subtitleDualEmbeddedWarning: String { string("subtitle.dualEmbeddedWarning", fallback: "Two embedded tracks require libmpv") }
    public static var transformSectionTitle: String { string("transform.sectionTitle", fallback: "Video") }
    public static var transformAspect: String { string("transform.aspect", fallback: "Aspect") }
    public static var transformZoom: String { string("transform.zoom", fallback: "Zoom") }
    public static var transformRotate: String { string("transform.rotate", fallback: "Rotate 90°") }
    public static var transformFlipH: String { string("transform.flipH", fallback: "Flip Horizontal") }
    public static var transformFlipV: String { string("transform.flipV", fallback: "Flip Vertical") }
    public static var transformReset: String { string("transform.reset", fallback: "Reset Transform") }
    public static var abLoopSectionTitle: String { string("abLoop.sectionTitle", fallback: "A–B Loop") }
    public static var abLoopSetA: String { string("abLoop.setA", fallback: "Set A") }
    public static var abLoopSetB: String { string("abLoop.setB", fallback: "Set B") }
    public static var abLoopClear: String { string("abLoop.clear", fallback: "Clear Loop") }
    public static var abLoopTooShort: String { string("abLoop.tooShort", fallback: "B must be >0.2s after A") }
    public static var screenshotSave: String { string("screenshot.save", fallback: "Save Frame Screenshot") }
    public static var screenshotCopy: String { string("screenshot.copy", fallback: "Copy Frame Screenshot") }
    public static var screenshotIncludeSubtitles: String { string("screenshot.includeSubtitles", fallback: "Include subtitles in screenshots") }
    public static var screenshotSaved: String { string("screenshot.saved", fallback: "Screenshot Saved") }
    public static var screenshotCopied: String { string("screenshot.copied", fallback: "Screenshot Copied") }
    public static var audioDSPSection: String { string("audio.dspSection", fallback: "Audio DSP") }
    public static var audioBoost: String { string("audio.boost", fallback: "Volume") }
    public static var audioDelay: String { string("audio.delay", fallback: "Audio Delay") }
    public static var audioDelayReset: String { string("audio.delayReset", fallback: "0 ms") }
    public static var audioEQEnable: String { string("audio.eqEnable", fallback: "10-Band EQ") }
    public static var audioEQPreset: String { string("audio.eqPreset", fallback: "Preset") }
    public static var audioDSPUnavailable: String { string("audio.dspUnavailable", fallback: "Audio DSP unavailable for this stream") }
    public static var audioResetDSP: String { string("audio.resetDSP", fallback: "Reset Audio") }
    public static var audioBoostHint: String { string("audio.boostHint", fallback: "Soft-limiter active above 100%.") }

    public static var toolbarMore: String { string("toolbar.more", fallback: "More") }
    public static var toolbarStop: String { string("toolbar.stop", fallback: "Stop") }
    public static var toolbarAddFolder: String { string("toolbar.addFolder", fallback: "Add Folder") }
    public static var toolbarOpenFile: String { string("toolbar.openFile", fallback: "Open File") }
    public static var toolbarOpenURL: String { string("toolbar.openURL", fallback: "Open URL") }
    public static var toolbarRefresh: String { string("toolbar.refresh", fallback: "Refresh") }
    public static var toolbarOpenFolder: String { string("toolbar.openFolder", fallback: "Open Folder") }
    public static var toolbarStreamURL: String { string("toolbar.streamURL", fallback: "Stream URL") }
    public static var toolbarClearHistory: String { string("toolbar.clearHistory", fallback: "Clear") }
    public static var toolbarAddFeed: String { string("toolbar.addFeed", fallback: "Add Feed") }

    public static var navPodcasts: String { string("nav.podcasts", fallback: "Podcasts") }

    public static var trayPreviousTrack: String { string("tray.previousTrack", fallback: "Previous Track") }
    public static var trayNextTrack: String { string("tray.nextTrack", fallback: "Next Track") }
    public static var trayPopOutMiniPlayer: String { string("tray.popOutMiniPlayer", fallback: "Mini-Player") }
    public static var trayOpenMainWindow: String { string("tray.openMainWindow", fallback: "Open in Scena") }
    public static var trayNothingPlaying: String { string("tray.nothingPlaying", fallback: "Nothing Playing") }
    public static var trayNothingPlayingHint: String { string("tray.nothingPlayingHint", fallback: "Pick a video, podcast, or channel below.") }
    public static var trayQuickSwitch: String { string("tray.quickSwitch", fallback: "Quick Switch") }
    public static var traySettings: String { string("tray.settings", fallback: "Settings…") }
    public static var trayPlayFromChannel: String { string("tray.playFromChannel", fallback: "Channel Playback") }

    public static var podcastsTitle: String { string("podcasts.title", fallback: "Podcasts") }
    public static var podcastsAddFeed: String { string("podcasts.addFeed", fallback: "Add Feed") }
    public static var podcastsAddFeedTitle: String { string("podcasts.addFeedTitle", fallback: "Add Podcast Feed") }
    public static var podcastsFeedURLPlaceholder: String { string("podcasts.feedURLPlaceholder", fallback: "https://example.com/feed.xml") }
    public static var podcastsSearchPlaceholder: String { string("podcasts.searchPlaceholder", fallback: "Search podcasts…") }
    public static var podcastsImportOPML: String { string("podcasts.importOPML", fallback: "Import OPML…") }
    public static var podcastsExportOPML: String { string("podcasts.exportOPML", fallback: "Export OPML…") }
    public static var podcastsRefreshAll: String { string("podcasts.refreshAll", fallback: "Refresh") }
    public static var podcastsUnsubscribe: String { string("podcasts.unsubscribe", fallback: "Unsubscribe") }
    public static var podcastsCurated: String { string("podcasts.curated", fallback: "Curated Starters") }
    public static var podcastsFilterAll: String { string("podcasts.filterAll", fallback: "All") }
    public static var podcastsFilterUnplayed: String { string("podcasts.filterUnplayed", fallback: "Unplayed") }
    public static var podcastsFilterDownloaded: String { string("podcasts.filterDownloaded", fallback: "Downloaded") }
    public static var podcastsDownload: String { string("podcasts.download", fallback: "Download") }
    public static var podcastsCancelDownload: String { string("podcasts.cancelDownload", fallback: "Cancel") }
    public static var podcastsDeleteDownload: String { string("podcasts.deleteDownload", fallback: "Delete Download") }
    public static var podcastsRevealInFinder: String { string("podcasts.revealInFinder", fallback: "Reveal in Finder") }
    public static var podcastsMarkPlayed: String { string("podcasts.markPlayed", fallback: "Mark Played") }
    public static var podcastsMarkUnplayed: String { string("podcasts.markUnplayed", fallback: "Mark Unplayed") }
    public static var podcastsVoiceClarity: String { string("podcasts.voiceClarity", fallback: "Voice Clarity") }
    public static var podcastsEmptyShowsTitle: String { string("podcasts.emptyShowsTitle", fallback: "No Podcasts Yet") }
    public static var podcastsEmptyShowsSubtitle: String { string("podcasts.emptyShowsSubtitle", fallback: "Subscribe to an RSS feed, search the directory, or import an OPML file.") }
    public static var podcastsEmptyEpisodesTitle: String { string("podcasts.emptyEpisodesTitle", fallback: "No Episodes") }
    public static var podcastsEmptyEpisodesSubtitle: String { string("podcasts.emptyEpisodesSubtitle", fallback: "Select a show or refresh feeds to browse episodes.") }
    public static var podcastsResume: String { string("podcasts.resume", fallback: "Resume") }
    public static var podcastsPlay: String { string("podcasts.play", fallback: "Play") }
    public static var podcastsSubscribed: String { string("podcasts.subscribed", fallback: "Subscribed") }
    public static var podcastsSubscribe: String { string("podcasts.subscribe", fallback: "Subscribe") }
    public static var podcastsSearch: String { string("podcasts.search", fallback: "Search") }
    public static var podcastsImportShort: String { string("podcasts.importShort", fallback: "Import…") }
    public static var podcastsExportShort: String { string("podcasts.exportShort", fallback: "Export…") }
    public static var podcastsPlaybackSpeed: String { string("podcasts.playbackSpeed", fallback: "Show Speed") }
    public static var podcastsSpeedDefault: String { string("podcasts.speedDefault", fallback: "Default") }

    public static var trayQuitShort: String { string("tray.quitShort", fallback: "Quit") }

    public static var audioOutputDevice: String { string("audio.outputDevice", fallback: "Output Device") }
    public static var audioOutputSystemDefault: String { string("audio.outputSystemDefault", fallback: "System Default") }
    public static var audioOutputWebChannelNote: String { string("audio.outputWebChannelNote", fallback: "Web channels follow macOS system default output.") }
    public static var audioOutputDisconnectedFallback: String { string("audio.outputDisconnectedFallback", fallback: "Output disconnected — Switched to System Default") }

    public static var subtitleSecondaryOffsetLabel: String { string("subtitle.secondaryOffsetLabel", fallback: "Secondary Delay") }

    public static var queueRepeat: String { string("queue.repeat", fallback: "Repeat") }
    public static var queueRepeatOff: String { string("queue.repeatOff", fallback: "Repeat Off") }
    public static var queueRepeatAll: String { string("queue.repeatAll", fallback: "Repeat All") }
    public static var queueRepeatOne: String { string("queue.repeatOne", fallback: "Repeat One") }
    public static var queueShuffle: String { string("queue.shuffle", fallback: "Shuffle") }
    public static var queueRemove: String { string("queue.remove", fallback: "Remove from Queue") }

    public static var sleepTimerTitle: String { string("sleepTimer.title", fallback: "Sleep Timer") }
    public static var sleepTimerOff: String { string("sleepTimer.off", fallback: "Off") }
    public static var sleepTimer15m: String { string("sleepTimer.15m", fallback: "15 Minutes") }
    public static var sleepTimer30m: String { string("sleepTimer.30m", fallback: "30 Minutes") }
    public static var sleepTimer45m: String { string("sleepTimer.45m", fallback: "45 Minutes") }
    public static var sleepTimer60m: String { string("sleepTimer.60m", fallback: "60 Minutes") }
    public static var sleepTimerEndOfItem: String { string("sleepTimer.endOfItem", fallback: "End of Current Item") }
    public static var sleepTimerFading: String { string("sleepTimer.fading", fallback: "Fading out…") }
    public static var sleepTimerSet: String { string("sleepTimer.set", fallback: "Sleep Timer On") }
    public static var sleepTimerCancelled: String { string("sleepTimer.cancelled", fallback: "Sleep Timer Off") }

    public static var shortcutsTitle: String { string("shortcuts.title", fallback: "Keyboard Shortcuts") }
    public static var shortcutsMenuItem: String { string("shortcuts.menuItem", fallback: "Keyboard Shortcuts…") }
    public static var shortcutsGroupPlayback: String { string("shortcuts.groupPlayback", fallback: "Playback") }
    public static var shortcutsGroupSubtitles: String { string("shortcuts.groupSubtitles", fallback: "Subtitles") }
    public static var shortcutsGroupNavigation: String { string("shortcuts.groupNavigation", fallback: "Navigation") }
    public static var shortcutsGroupVideoWall: String { string("shortcuts.groupVideoWall", fallback: "Wall") }
    public static var shortcutsGroupAudioDSP: String { string("shortcuts.groupAudioDSP", fallback: "Audio & DSP") }
    public static var shortcutsAudioHints: String { string("shortcuts.audioHints", fallback: "Configure Output Device in Settings › Playback. Set Sleep Timer in the Inspector.") }
    public static var shortcutsToggleSubtitles: String { string("shortcuts.toggleSubtitles", fallback: "Toggle Subtitles") }
    public static var shortcutsSeekPercent: String { string("shortcuts.seekPercent", fallback: "Jump to 0%–90%") }
    public static var shortcutsToggleFullScreen: String { string("shortcuts.toggleFullScreen", fallback: "Toggle Full Screen") }
    public static var shortcutsAdjustSpeed: String { string("shortcuts.adjustSpeed", fallback: "Decrease / Increase Speed") }
    public static var shortcutsWallUndoTrash: String { string("shortcuts.wallUndoTrash", fallback: "Undo Trash") }
    public static var shortcutsWallTrashHero: String { string("shortcuts.wallTrashHero", fallback: "Move Hero to Trash") }

    public static func format(_ key: String, fallback: String, _ args: CVarArg...) -> String {
        String(format: string(key, fallback: fallback), locale: Locale.current, arguments: args)
    }

    public static var menuNavigate: String { string("menu.navigate", fallback: "Navigate") }
    public static var menuPlayback: String { string("menu.playback", fallback: "Playback") }
    public static func menuSlot(_ slot: Int) -> String { format("menu.slotFormat", fallback: "Slot %d", slot) }
    public static var menuFindInPage: String { string("menu.findInPage", fallback: "Find in Page…") }
    public static var menuZoomIn: String { string("menu.zoomIn", fallback: "Zoom In") }
    public static var menuZoomOut: String { string("menu.zoomOut", fallback: "Zoom Out") }
    public static var menuActualSize: String { string("menu.actualSize", fallback: "Actual Size") }
    public static var windowTrayPreview: String { string("window.trayPreview", fallback: "Tray Preview") }

    public static var librarySearchVideos: String { string("library.searchVideos", fallback: "Search media") }
    public static func libraryRemoveFolderTitle(_ name: String) -> String {
        format("library.removeFolderTitle", fallback: "Remove Folder \"%@\" from Library?", name)
    }
    public static func libraryRemoveFolderButton(_ name: String) -> String {
        format("library.removeFolderButton", fallback: "Remove Folder \"%@\"", name)
    }
    public static var libraryRemoveFolderMessage: String { string("library.removeFolderMessage", fallback: "Files on disk are not deleted. Only the folder source is removed from Scena.") }
    public static var libraryWatched: String { string("library.watched", fallback: "Watched") }
    public static var libraryAddSourcePrompt: String { string("library.addSourcePrompt", fallback: "Add Source") }
    public static var libraryAddSourceMessage: String { string("library.addSourceMessage", fallback: "Choose a folder containing videos or audio files.") }

    public static var historyMissing: String { string("history.missing", fallback: "Missing") }
    public static var historyJustNow: String { string("history.justNow", fallback: "Just now") }
    public static func historyMinutesAgo(_ n: Int) -> String { format("history.minutesAgo", fallback: "%dm ago", n) }
    public static func historyHoursAgo(_ n: Int) -> String { format("history.hoursAgo", fallback: "%dh ago", n) }
    public static func historyDaysAgo(_ n: Int) -> String { format("history.daysAgo", fallback: "%dd ago", n) }
    public static func historyWeeksAgo(_ n: Int) -> String { format("history.weeksAgo", fallback: "%dw ago", n) }

    public static func alertFileNotFoundTitle(_ name: String) -> String {
        format("alert.fileNotFoundTitle", fallback: "File Not Found: %@", name)
    }
    public static var alertFileNotFoundMessage: String { string("alert.fileNotFoundMessage", fallback: "The file may have been moved or deleted. Current playback was kept intact.") }
    public static var alertRemoveFromHistory: String { string("alert.removeFromHistory", fallback: "Remove from History") }
    public static var alertLocate: String { string("alert.locate", fallback: "Locate…") }
    public static var alertMoveHeroTitle: String { string("alert.moveHeroTitle", fallback: "Move Hero Video to Trash?") }
    public static func alertMoveHeroMessage(_ name: String) -> String {
        format("alert.moveHeroMessage", fallback: "Move \"%@\" to the Trash? You can undo from the toast banner.", name)
    }

    public static var toolbarRefreshLibrary: String { string("toolbar.refreshLibrary", fallback: "Refresh Library") }
    public static var tubeWallLayout: String { string("tubeWall.layout", fallback: "Layout") }
    public static var actionCloseMedia: String { string("action.closeMedia", fallback: "Close Media") }
    public static var actionCloseWindow: String { string("action.closeWindow", fallback: "Close Window") }
    public static var quitProtectionHudHint: String { string("quitProtection.hudHint", fallback: "Hidden to menu bar — press ⌘Q again to quit") }
    public static var quitProtectionHudHintNoTray: String { string("quitProtection.hudHintNoTray", fallback: "Hidden — press ⌘Q again to quit") }
    public static var quitProtectionToastHint: String { string("quitProtection.toastHint", fallback: "Press Ctrl+Q again to quit") }
    public static var actionOpen: String { string("action.open", fallback: "Open") }

    public static var osdAudioOutputChangedPaused: String { string("osd.audioOutputChangedPaused", fallback: "Audio output changed — Paused") }
    public static var osdAudioOutputDisconnectedPausedFallback: String { string("osd.audioOutputDisconnectedPausedFallback", fallback: "Audio output disconnected — Paused and switched to System Default") }
    public static func osdVolume(_ percent: Int) -> String { format("osd.volumeFormat", fallback: "Vol %d%%", percent) }
    public static var osdScreenshotFailed: String { string("osd.screenshotFailed", fallback: "Screenshot Failed") }

    public static var panelHideFolder: String { string("panel.hideFolder", fallback: "Hide Folder") }
    public static var panelHideFolderMessage: String { string("panel.hideFolderMessage", fallback: "Videos in this folder and its subfolders will never appear in Recently Watched.") }
    public static var panelLocate: String { string("panel.locate", fallback: "Locate") }
    public static var panelLoad: String { string("panel.load", fallback: "Load") }
    public static var panelLoadSubtitleMessage: String { string("panel.loadSubtitleMessage", fallback: "Choose a .srt, .vtt, .ass, or .ssa subtitle file.") }
    public static var panelOK: String { string("panel.ok", fallback: "OK") }
    public static var panelCancel: String { string("panel.cancel", fallback: "Cancel") }

    public static var wallSourceLibrary: String { string("wall.sourceLibrary", fallback: "Library") }
    public static var wallSourceFavorites: String { string("wall.sourceFavorites", fallback: "Favorites") }
    public static var wallSourceBestMoments: String { string("wall.sourceBestMoments", fallback: "Best Moments") }
    public static var wallSourceStreamURL: String { string("wall.sourceStreamURL", fallback: "Stream URL") }
    public static var wallOpenFolderPrompt: String { string("wall.openFolderPrompt", fallback: "Open Wall Folder") }
    public static var wallSelectFavoritesPrompt: String { string("wall.selectFavoritesPrompt", fallback: "Select Favorites Folder") }
    public static var wallCollectionNamePlaceholder: String { string("wall.collectionNamePlaceholder", fallback: "Collection Name") }
    public static var wallSave: String { string("wall.save", fallback: "Save") }
    public static var wallDirectorAndLayoutSection: String { string("wall.directorAndLayoutSection", fallback: "Director & Layout") }
    public static var wallDefaultLayout: String { string("wall.defaultLayout", fallback: "Default Layout") }
    public static var wallDirectorMode: String { string("wall.directorMode", fallback: "Director Mode") }
    public static var wallDirectorPacing: String { string("wall.directorPacing", fallback: "Director Pacing") }
    public static var wallMinHold: String { string("wall.minHold", fallback: "Min Hold") }
    public static var wallMaxHold: String { string("wall.maxHold", fallback: "Max Hold") }
    public static var wallCooldown: String { string("wall.cooldown", fallback: "Cooldown") }
    public static var wallPreCueHighlights: String { string("wall.preCueHighlights", fallback: "Pre-Cue Highlights") }
    public static var wallAudioCrossfade: String { string("wall.audioCrossfade", fallback: "Audio Crossfade (400ms)") }
    public static var wallFeedsEmpty: String { string("wall.feedsEmpty", fallback: "No feed buckets configured yet. Add a topic keyword or channel URL below.") }
    public static var wallEnableFeed: String { string("wall.enableFeed", fallback: "Enable feed") }
    public static var wallBucketName: String { string("wall.bucketName", fallback: "Bucket Name") }
    public static var wallRemoveFeed: String { string("wall.removeFeed", fallback: "Remove Feed") }
    public static var wallQueryOrURL: String { string("wall.queryOrURL", fallback: "Query or URL") }
    public static var wallQueryOrURLPrompt: String { string("wall.queryOrURLPrompt", fallback: "Keyword query or feed URL") }
    public static var wallCount: String { string("wall.count", fallback: "Count") }
    public static func wallVideosCount(_ n: Int) -> String { format("wall.videosCountFormat", fallback: "%d videos", n) }
    public static var wallResolution: String { string("wall.resolution", fallback: "Resolution") }
    public static var wallMode: String { string("wall.mode", fallback: "Mode") }
    public static var wallKeep: String { string("wall.keep", fallback: "Keep") }
    public static func wallDaysCount(_ n: Int) -> String { format("wall.daysCountFormat", fallback: "%d days", n) }
    public static var wallExternalProviders: String { string("wall.externalProviders", fallback: "External Providers") }
    public static var wallEnableLaunchdSchedule: String { string("wall.enableLaunchdSchedule", fallback: "Enable Nightly launchd Schedule") }
    public static var wallScheduleTime: String { string("wall.scheduleTime", fallback: "Schedule Time") }
    public static var wallHour: String { string("wall.hour", fallback: "Hour") }
    public static var wallMinute: String { string("wall.minute", fallback: "Minute") }
    public static var wallAddFeedBucket: String { string("wall.addFeedBucket", fallback: "Add Feed Bucket") }
    public static func wallUpdatedAt(_ time: String) -> String { format("wall.updatedAtFormat", fallback: "Updated %@", time) }
    public static var wallFeedsAndScheduleSection: String { string("wall.feedsAndScheduleSection", fallback: "Feeds & Schedule") }
    public static func wallFeedsFooter(_ path: String) -> String { format("wall.feedsFooterFormat", fallback: "Stored in %@. External templates load from FeedProviders/*.json.", path) }
    public static var wallFavoritesAndTrimSection: String { string("wall.favoritesAndTrimSection", fallback: "Favorites & Trim") }
    public static var wallFavoritesFolder: String { string("wall.favoritesFolder", fallback: "Favorites Folder") }
    public static var wallChoose: String { string("wall.choose", fallback: "Choose…") }
    public static var wallHighlightTrimWindow: String { string("wall.highlightTrimWindow", fallback: "Highlight Trim Window") }
    public static var wallFavoritesDirUpdated: String { string("wall.favoritesDirUpdated", fallback: "Favorites directory updated (applies to new clones on next restart)") }
    public static var wallInvalidStreamURL: String { string("wall.invalidStreamURL", fallback: "Enter a valid http:// or https:// URL.") }

    public static var podcastsImportPrompt: String { string("podcasts.importPrompt", fallback: "Import") }
    public static func podcastsExported(_ n: Int) -> String { format("podcasts.exportedFormat", fallback: "Exported %d show(s)", n) }
    public static func podcastsLoaded(_ title: String) -> String { format("podcasts.loadedFormat", fallback: "Loaded %@", title) }
    public static func podcastsSubscribed(_ title: String) -> String { format("podcasts.subscribedFormat", fallback: "Subscribed to %@", title) }
    public static func podcastsImported(_ n: Int) -> String { format("podcasts.importedFormat", fallback: "Imported %d show(s)", n) }
    public static var podcastsCorruptRecovered: String { string("podcasts.corruptRecovered", fallback: "Recovered from corrupt podcasts store (backup saved).") }
    public static var podcastsCorruptBackupFailed: String { string("podcasts.corruptBackupFailed", fallback: "Corrupt podcasts store could not be backed up; refusing to overwrite.") }
    public static func podcastsSaveFailed(_ detail: String) -> String { format("podcasts.saveFailedFormat", fallback: "Failed to save podcasts: %@", detail) }
    public static func podcastsDownloadFailedRetry(_ detail: String) -> String { format("podcasts.downloadFailedRetry", fallback: "Download failed: %@. Click to retry.", detail) }

    public static var inspectorSelectChannelHint: String { string("inspector.selectChannelHint", fallback: "Select a streaming channel to inspect its session and region.") }
    public static var inspectorTiles: String { string("inspector.tiles", fallback: "Tiles") }
    public static var inspectorHero: String { string("inspector.hero", fallback: "Hero") }
    public static var inspectorHeroTime: String { string("inspector.heroTime", fallback: "Hero Time") }
    public static var inspectorNoBookmarks: String { string("inspector.noBookmarks", fallback: "No bookmarks on the current Hero tile yet.") }
    public static var inspectorTitle: String { string("inspector.title", fallback: "Title") }
    public static var inspectorContainer: String { string("inspector.container", fallback: "Container") }
    public static var inspectorDuration: String { string("inspector.duration", fallback: "Duration") }
    public static var inspectorReset: String { string("inspector.reset", fallback: "Reset") }
    public static var inspectorNoTracks: String { string("inspector.noTracks", fallback: "No track metadata loaded yet.") }

    public static func webChannelLoading(_ name: String) -> String { format("webChannel.loadingFormat", fallback: "Loading %@…", name) }
    public static func webChannelSignOutMessage(_ name: String) -> String { format("webChannel.signOutMessageFormat", fallback: "This removes cookies, logins, and cached site data only for %@. Other channels and Safari are unaffected.", name) }
    public static func webChannelSignOutSettingsMessage(_ name: String) -> String { format("webChannel.signOutSettingsMessageFormat", fallback: "This removes cookies, logins, and cached site data only for %@.", name) }
    public static func webChannelAllowBlockedHost(_ host: String) -> String { format("webChannel.allowBlockedHostFormat", fallback: "Allow %@ & Reload", host) }
    public static var webChannelChannelSection: String { string("webChannel.channelSection", fallback: "Channel") }
    public static var webChannelService: String { string("webChannel.service", fallback: "Service") }
    public static var webChannelHomeURL: String { string("webChannel.homeURL", fallback: "Home URL") }
    public static var webChannelIsolatedStoreID: String { string("webChannel.isolatedStoreID", fallback: "Isolated Store ID") }
    public static var webChannelSessionAndPrivacy: String { string("webChannel.sessionAndPrivacy", fallback: "Session & Privacy") }
    public static func webChannelSessionIsolationHint(_ name: String) -> String { format("webChannel.sessionIsolationHintFormat", fallback: "Logins and cookies are stored in a dedicated WKWebsiteDataStore isolated strictly to %@.", name) }
    public static var webChannelSaveUserAgent: String { string("webChannel.saveUserAgent", fallback: "Save User-Agent") }
    public static var webChannelSafariUserAgentHeader: String { string("webChannel.safariUserAgentHeader", fallback: "Safari Desktop User-Agent") }
    public static func webChannelZoom(_ percent: Int) -> String { format("webChannel.zoomFormat", fallback: "Zoom %d%%", percent) }
    public static func webChannelAllowedHost(_ host: String) -> String { format("webChannel.allowedHostFormat", fallback: "Allowed %@", host) }
    public static func webChannelUpdatedUA(_ name: String) -> String { format("webChannel.updatedUAFormat", fallback: "Updated User-Agent for %@.", name) }
    public static var webChannelResetUA: String { string("webChannel.resetUA", fallback: "Reset User-Agent to Safari default.") }
    public static var webChannelCopiedLink: String { string("webChannel.copiedLink", fallback: "Copied link to clipboard.") }
    public static func webChannelClearedSession(_ name: String) -> String { format("webChannel.clearedSessionFormat", fallback: "Cleared session data for %@.", name) }

    public static func settingsPluginsFooter(_ path: String) -> String { format("settings.pluginsFooterFormat", fallback: "Toggle capabilities live without restarting playback. Drop external JSON-RPC plugins into %@/Plugins. Web channels are managed in the Channels tab.", path) }
    public static func settingsAddedChannel(_ name: String) -> String { format("settings.addedChannelFormat", fallback: "Added \"%@\".", name) }
    public static func settingsRemovePluginMessage(_ name: String, _ path: String) -> String { format("settings.removePluginMessageFormat", fallback: "This deletes the \"%@\" plugin folder from %@/Plugins and closes any active session.", name, path) }

    public static var libraryFilterAllMedia: String { string("library.filterAllMedia", fallback: "All Media") }
    public static var libraryFilterVideos: String { string("library.filterVideos", fallback: "Videos") }
    public static var libraryFilterAudio: String { string("library.filterAudio", fallback: "Audio") }
    public static var libraryEmptyAudio: String { string("library.emptyAudio", fallback: "No Audio Files") }
    public static var libraryEmptyAudioHint: String { string("library.emptyAudioHint", fallback: "Add a folder containing audio files such as MP3, M4A, FLAC, WAV, or AIFF.") }
    public static var libraryEmptyVideos: String { string("library.emptyVideos", fallback: "No Videos") }
    public static var libraryEmptyVideosHint: String { string("library.emptyVideosHint", fallback: "Add a folder containing video files such as MP4, MOV, or M4V.") }

    public static var podcastsShowNotes: String { string("podcasts.showNotes", fallback: "Show Notes") }
    public static var podcastsHideShowNotes: String { string("podcasts.hideShowNotes", fallback: "Hide Show Notes") }
    public static var podcastsCopyEpisodeLink: String { string("podcasts.copyEpisodeLink", fallback: "Copy Episode Link") }
    public static var podcastsCopiedEpisodeLink: String { string("podcasts.copiedEpisodeLink", fallback: "Copied episode link.") }
    public static var podcastsNoShowNotes: String { string("podcasts.noShowNotes", fallback: "No show notes provided.") }
    public static func podcastsDownloadedWithSize(_ size: String) -> String { format("podcasts.downloadedWithSizeFormat", fallback: "Downloaded · %@", size) }

    public static var a11yOn: String { string("a11y.on", fallback: "On") }
    public static var a11yOff: String { string("a11y.off", fallback: "Off") }
    public static var a11yPlaybackPosition: String { string("a11y.playbackPosition", fallback: "Playback position") }
    public static func a11yPlaybackProgress(_ elapsed: String, _ total: String) -> String { format("a11y.playbackProgressFormat", fallback: "%@ of %@", elapsed, total) }
    public static var a11yLive: String { string("a11y.live", fallback: "LIVE") }
    public static func a11yEQBand(_ band: String) -> String { format("a11y.eqBandFormat", fallback: "EQ %@ Hz", band) }
    public static func a11yDecibels(_ db: String) -> String { format("a11y.decibelsFormat", fallback: "%@ dB", db) }
    public static var a11yZeroMatches: String { string("a11y.zeroMatches", fallback: "0 matches") }
    public static var a11yFindPrevious: String { string("a11y.findPrevious", fallback: "Find Previous") }
    public static var a11yFindNext: String { string("a11y.findNext", fallback: "Find Next") }
    public static var a11yDismissError: String { string("a11y.dismissError", fallback: "Dismiss Error") }

    // Milestone 3A — Infuse-style Library v2 & optional TMDb metadata
    public static var libraryFilterMovies: String { string("library.filterMovies", fallback: "Movies") }
    public static var libraryFilterTVShows: String { string("library.filterTVShows", fallback: "TV Shows") }
    public static var libraryEmptyMovies: String { string("library.emptyMovies", fallback: "No Movies") }
    public static var libraryEmptyMoviesHint: String { string("library.emptyMoviesHint", fallback: "Add a folder containing movie files or tag files with movie.nfo.") }
    public static var libraryEmptyTVShows: String { string("library.emptyTVShows", fallback: "No TV Shows") }
    public static var libraryEmptyTVShowsHint: String { string("library.emptyTVShowsHint", fallback: "Use S01E01, 1x02, 第01季第05集, or Season folders to organize episodes.") }
    public static var librarySeasons: String { string("library.seasons", fallback: "Seasons") }
    public static func librarySeasonNumber(_ number: Int) -> String { format("library.seasonNumberFormat", fallback: "Season %d", number) }
    public static var libraryEpisodes: String { string("library.episodes", fallback: "Episodes") }
    public static func libraryUnwatchedCount(_ count: Int) -> String { format("library.unwatchedCountFormat", fallback: "%d left", count) }
    public static func librarySeasonWatchedCount(_ watched: Int, _ total: Int) -> String { format("library.seasonWatchedCountFormat", fallback: "%d / %d watched", watched, total) }
    public static var libraryAllWatched: String { string("library.allWatched", fallback: "All Watched") }
    public static func libraryContinueEpisode(_ code: String) -> String { format("library.continueEpisodeFormat", fallback: "Continue %@", code) }
    public static var libraryPlayNextUnwatched: String { string("library.playNextUnwatched", fallback: "Play Next Unwatched") }
    public static var libraryDetails: String { string("library.details", fallback: "Details") }
    public static var libraryFixMatch: String { string("library.fixMatch", fallback: "Fix Match…") }
    public static var libraryFixMatchTitle: String { string("library.fixMatchTitle", fallback: "Fix Match") }
    public static var libraryFixMatchSearchPlaceholder: String { string("library.fixMatchSearchPlaceholder", fallback: "Search TMDb title…") }
    public static var libraryFixMatchSearchButton: String { string("library.fixMatchSearchButton", fallback: "Search") }
    public static var libraryFixMatchSearching: String { string("library.fixMatchSearching", fallback: "Searching TMDb…") }
    public static var libraryFixMatchNoKeyHint: String { string("library.fixMatchNoKeyHint", fallback: "Configure an optional TMDb API key in Settings to search online, or enter metadata manually below.") }
    public static var libraryFixMatchManualSection: String { string("library.fixMatchManualSection", fallback: "Manual Metadata") }
    public static var libraryFixMatchOriginalTitle: String { string("library.fixMatchOriginalTitle", fallback: "Original Title") }
    public static var libraryFixMatchYear: String { string("library.fixMatchYear", fallback: "Year") }
    public static var libraryFixMatchIMDbID: String { string("library.fixMatchIMDbID", fallback: "IMDb ID (e.g. tt1375666)") }
    public static var libraryFixMatchDoubanID: String { string("library.fixMatchDoubanID", fallback: "Douban ID or URL") }
    public static var libraryFixMatchDoubanScore: String { string("library.fixMatchDoubanScore", fallback: "Douban Score (0–10)") }
    public static var libraryFixMatchPin: String { string("library.fixMatchPin", fallback: "Pin Match") }
    public static var libraryFixMatchClear: String { string("library.fixMatchClear", fallback: "Clear Match") }
    public static var libraryFixMatchPinnedBadge: String { string("library.fixMatchPinnedBadge", fallback: "Pinned") }
    public static var libraryFixMatchInvalidScore: String { string("library.fixMatchInvalidScore", fallback: "Enter a valid score between 0 and 10.") }
    public static var libraryFixMatchResults: String { string("library.fixMatchResults", fallback: "TMDb Results") }
    public static var libraryFixMatchNoResults: String { string("library.fixMatchNoResults", fallback: "No matching titles found.") }
    public static var libraryCast: String { string("library.cast", fallback: "Cast") }
    public static var librarySynopsis: String { string("library.synopsis", fallback: "Synopsis") }
    public static var libraryQuality: String { string("library.quality", fallback: "Quality") }
    public static var libraryUnknownShow: String { string("library.unknownShow", fallback: "TV Show") }
    public static var libraryBackToLibrary: String { string("library.backToLibrary", fallback: "Back") }
    public static var libraryClose: String { string("library.close", fallback: "Close") }
    public static func libraryEpisodeNumber(_ number: Int) -> String { format("library.episodeNumberFormat", fallback: "Ep %d", number) }
    public static var libraryResume: String { string("library.resume", fallback: "Resume") }
    public static var libraryTitleField: String { string("library.titleField", fallback: "Title") }

    public static var settingsTMDbSection: String { string("settings.tmdbSection", fallback: "Metadata (TMDb)") }
    public static var settingsTMDbKeyLabel: String { string("settings.tmdbKeyLabel", fallback: "API Key / Token") }
    public static var settingsTMDbKeyPlaceholder: String { string("settings.tmdbKeyPlaceholder", fallback: "Optional v3 key or v4 Bearer token") }
    public static var settingsTMDbSaveKey: String { string("settings.tmdbSaveKey", fallback: "Save Key") }
    public static var settingsTMDbRemoveKey: String { string("settings.tmdbRemoveKey", fallback: "Remove Key") }
    public static var settingsTMDbStatusDisabled: String { string("settings.tmdbStatusDisabled", fallback: "Not Configured (offline mode)") }
    public static var settingsTMDbStatusConfigured: String { string("settings.tmdbStatusConfigured", fallback: "Configured in Keychain") }
    public static var settingsTMDbStatusInvalid: String { string("settings.tmdbStatusInvalid", fallback: "Invalid TMDb API key") }
    public static var settingsTMDbStatusRateLimited: String { string("settings.tmdbStatusRateLimited", fallback: "Rate limited by TMDb") }
    public static var settingsTMDbLanguage: String { string("settings.tmdbLanguage", fallback: "Metadata Language") }
    public static var settingsTMDbLanguageAuto: String { string("settings.tmdbLanguageAuto", fallback: "Auto (System)") }
    public static func settingsTMDbCacheSize(_ size: String) -> String { format("settings.tmdbCacheSizeFormat", fallback: "Metadata Cache: %@", size) }
    public static var settingsTMDbPurgeCache: String { string("settings.tmdbPurgeCache", fallback: "Purge Cache") }
    public static var settingsTMDbFooter: String { string("settings.tmdbFooter", fallback: "Stored only in macOS Keychain. Offline filename, .nfo, and local poster metadata work without an API key.") }
    public static var settingsTMDbKeySaved: String { string("settings.tmdbKeySaved", fallback: "Saved to Keychain.") }
    public static var settingsTMDbKeyRemoved: String { string("settings.tmdbKeyRemoved", fallback: "Removed from Keychain.") }
    public static var settingsTMDbCachePurged: String { string("settings.tmdbCachePurged", fallback: "Metadata cache cleared.") }

    // Milestone 3B — Universal IMDb + Douban Ratings
    public static var settingsRatingsIMDbSection: String { string("settings.ratingsImdbSection", fallback: "IMDb Ratings Index") }
    public static var settingsRatingsIMDbStatusMissing: String { string("settings.ratingsImdbStatusMissing", fallback: "Not Downloaded (offline)") }
    public static func settingsRatingsIMDbStatusReady(_ count: Int) -> String { format("settings.ratingsImdbStatusReadyFormat", fallback: "%d titles ready", count) }
    public static func settingsRatingsIMDbRunDate(_ date: String) -> String { format("settings.ratingsImdbRunDateFormat", fallback: "Snapshot: %@", date) }
    public static var settingsRatingsIMDbDownload: String { string("settings.ratingsImdbDownload", fallback: "Download IMDb Ratings") }
    public static var settingsRatingsIMDbRefresh: String { string("settings.ratingsImdbRefresh", fallback: "Refresh") }
    public static var settingsRatingsIMDbRefreshing: String { string("settings.ratingsImdbRefreshing", fallback: "Updating…") }
    public static var settingsRatingsIMDbUpToDate: String { string("settings.ratingsImdbUpToDate", fallback: "Already up to date.") }
    public static func settingsRatingsIMDbUpdated(_ count: Int) -> String { format("settings.ratingsImdbUpdatedFormat", fallback: "Updated %d titles.", count) }
    public static var settingsRatingsIMDbAutoRefresh: String { string("settings.ratingsImdbAutoRefresh", fallback: "Auto-refresh weekly") }
    public static var settingsRatingsIMDbAttribution: String { string("settings.ratingsImdbAttribution", fallback: "Information courtesy of IMDb (https://www.imdb.com). Used with permission. Personal, non-commercial local use only.") }
    public static var settingsRatingsDoubanSection: String { string("settings.ratingsDoubanSection", fallback: "Douban Ratings (豆瓣)") }
    public static var settingsRatingsDoubanEnable: String { string("settings.ratingsDoubanEnable", fallback: "Enable Polite Lookup (Experimental)") }
    public static var settingsRatingsDoubanEndpointLabel: String { string("settings.ratingsDoubanEndpointLabel", fallback: "Authorized Endpoint") }
    public static var settingsRatingsDoubanEndpointPlaceholder: String { string("settings.ratingsDoubanEndpointPlaceholder", fallback: "Optional https:// endpoint") }
    public static var settingsRatingsDoubanTokenLabel: String { string("settings.ratingsDoubanTokenLabel", fallback: "Authorized Token") }
    public static var settingsRatingsDoubanTokenPlaceholder: String { string("settings.ratingsDoubanTokenPlaceholder", fallback: "Optional authorized token (Keychain)") }
    public static var settingsRatingsDoubanBreakerActive: String { string("settings.ratingsDoubanBreakerActive", fallback: "Paused for cooldown (circuit breaker active)") }
    public static var settingsRatingsDoubanFooter: String { string("settings.ratingsDoubanFooter", fallback: "No anti-bot bypass or cookie forging. Disabled by default; unauthenticated requests return empty results, so 1-click \"Search on Douban\" is always available.") }
    public static var settingsRatingsDoubanTokenSaved: String { string("settings.ratingsDoubanTokenSaved", fallback: "Douban token saved to Keychain.") }
    public static var settingsRatingsDoubanTokenRemoved: String { string("settings.ratingsDoubanTokenRemoved", fallback: "Douban token removed from Keychain.") }
    public static var settingsRatingsDoubanEndpointInvalid: String { string("settings.ratingsDoubanEndpointInvalid", fallback: "Endpoint must be a valid https:// URL.") }
    public static var inspectorRatingsSection: String { string("inspector.ratingsSection", fallback: "Ratings") }
    public static var inspectorRatingsDownloadHint: String { string("inspector.ratingsDownloadHint", fallback: "Download the local IMDb ratings index to see instant scores here.") }
    public static var ratingsSearchOnDouban: String { string("ratings.searchOnDouban", fallback: "Search on Douban") }
    public static var ratingsOpenOnIMDb: String { string("ratings.openOnIMDb", fallback: "Open on IMDb") }
    public static var ratingsIMDbIndexMissingShort: String { string("ratings.imdbIndexMissingShort", fallback: "Download IMDb Ratings") }
    public static var ratingsAmbiguousMatch: String { string("ratings.ambiguousMatch", fallback: "Multiple matches found — use Fix Match to pick one.") }
    public static var libraryFixMatchIMDbResults: String { string("library.fixMatchIMDbResults", fallback: "IMDb Results") }
    public static var libraryFixMatchSearchIMDbButton: String { string("library.fixMatchSearchIMDbButton", fallback: "Search IMDb") }
    public static var libraryFixMatchSearchIMDbPlaceholder: String { string("library.fixMatchSearchIMDbPlaceholder", fallback: "Search IMDb or TMDb title…") }
    public static var settingsRatingsDoubanShowInToolbar: String { string("settings.ratings.douban.showInToolbar", fallback: "Show in toolbar") }
    public static var ratingsIMDbShort: String { string("ratings.imdbShort", fallback: "IMDb") }
    public static var ratingsDoubanShort: String { string("ratings.doubanShort", fallback: "Douban") }
    public static var availabilitySectionTitle: String { string("availability.sectionTitle", fallback: "Available On") }
    public static var availabilityLocalMedia: String { string("availability.localMedia", fallback: "Local Media") }
    public static var availabilityOfferLocal: String { string("availability.offerLocal", fallback: "Play") }
    public static var availabilityOfferSubscription: String { string("availability.offerSubscription", fallback: "Stream") }
    public static var availabilityOfferFree: String { string("availability.offerFree", fallback: "Free") }
    public static var availabilityOfferRent: String { string("availability.offerRent", fallback: "Rent") }
    public static var availabilityOfferBuy: String { string("availability.offerBuy", fallback: "Buy") }
    public static var availabilityOpenInScena: String { string("availability.openInScena", fallback: "Open in Scena") }
    public static var availabilityOpenInBrowser: String { string("availability.openInBrowser", fallback: "Open in Browser") }
    public static var availabilityAttributionTMDB: String { string("availability.attributionTMDB", fallback: "Availability powered by TMDb / JustWatch") }
    public static var availabilityEmptyNoTMDbKey: String { string("availability.emptyNoTMDbKey", fallback: "Add a free TMDb API key in Settings to check streaming availability.") }
    public static var availabilityEmptyNoneFound: String { string("availability.emptyNoneFound", fallback: "No streaming options found for this region.") }
    public static func availabilityRegion(_ region: String) -> String { format("availability.regionFormat", fallback: "Region: %@", region) }

    public static var settingsPreferDarkThemeOnWebChannels: String { string("settings.preferDarkThemeOnWebChannels", fallback: "Prefer Dark Theme on Websites") }
    public static var settingsSecretPlugin: String { string("settings.secretPlugin", fallback: "Secret") }
    public static var pluginsAddChannelSecret: String { string("plugins.addChannelSecret", fallback: "Secret plugin (hidden until ⌘⌥⇧H)") }
    public static var navSectionSecret: String { string("nav.sectionSecret", fallback: "Secret") }
    public static var navRevealSecretPlugins: String { string("nav.revealSecretPlugins", fallback: "Reveal Secret Plugins") }
    public static var navHideSecretPlugins: String { string("nav.hideSecretPlugins", fallback: "Hide Secret Plugins") }
    public static var osdSecretPluginsRevealed: String { string("osd.secretPluginsRevealed", fallback: "Secret Plugins Revealed") }
    public static var osdSecretPluginsHidden: String { string("osd.secretPluginsHidden", fallback: "Secret Plugins Hidden") }
    public static var shortcutsToggleSecretPlugins: String { string("shortcuts.toggleSecretPlugins", fallback: "Reveal / Hide Secret Plugins") }
    public static var shortcutsHideToTray: String { string("shortcuts.hideToTray", fallback: "Hide to Tray / Close Window") }
    public static var shortcutsDoubleQuit: String { string("shortcuts.doubleQuit", fallback: "Hide to Tray (Press Twice to Quit)") }
    public static var wallPinControls: String { string("wall.pinControls", fallback: "Pin Controls") }
    public static var wallUnpinControls: String { string("wall.unpinControls", fallback: "Unpin Controls") }
    public static var wallStreamURLPlaceholder: String { string("wall.streamURLPlaceholder", fallback: "https://www.youtube.com/watch?v=... or https://.../stream.m3u8") }
    public static var wallStreamURLHelper: String { string("wall.streamURLHelper", fallback: "Paste a specific video URL (uses yt-dlp) or a direct .mp4 / .m3u8 stream link.") }
    public static func webChannelOpenedIn(_ name: String) -> String { format("webChannel.openedInFormat", fallback: "Opened in %@", name) }
    public static func webChannelSignInTitle(_ name: String) -> String { format("webChannel.signInTitleFormat", fallback: "Sign In — %@", name) }

    public static var wallPinStatePinned: String { string("wall.pin.statePinned", fallback: "Pinned") }
    public static var wallPinStateUnpinned: String { string("wall.pin.stateUnpinned", fallback: "Unpinned") }
    public static var wallFolderScanLimitSuffix: String { string("wall.folder.scanLimitSuffix", fallback: " (scan limit reached)") }
    public static func wallFolderHidden(_ name: String) -> String { format("wall.folder.hiddenFormat", fallback: "%@ is hidden in Settings → Hidden Folders", name) }
    public static func wallFolderLoadedOne(_ name: String, suffix: String) -> String { format("wall.folder.loadedOneFormat", fallback: "Loaded 1 video from %@%@", name, suffix) }
    public static func wallFolderLoadedMany(_ count: Int, name: String, suffix: String) -> String { format("wall.folder.loadedManyFormat", fallback: "Loaded %d videos from %@%@", count, name, suffix) }
    public static func wallFolderNoPlayableSkipped(_ count: Int, name: String, suffix: String) -> String {
        if count == 1 {
            return format("wall.folder.noPlayableSkippedOneFormat", fallback: "No MP4/MOV/M4V videos in %@ (1 other video file like MKV/WEBM skipped — Wall uses native AVPlayer tiles)%@", name, suffix)
        }
        return format("wall.folder.noPlayableSkippedFormat", fallback: "No MP4/MOV/M4V videos in %@ (%d other video files like MKV/WEBM skipped — Wall uses native AVPlayer tiles)%@", name, count, suffix)
    }
    public static func wallFolderNoPlayable(_ name: String, suffix: String) -> String { format("wall.folder.noPlayableFormat", fallback: "No MP4/MOV/M4V videos found in %@%@", name, suffix) }
    public static var wallTileLoadFailed: String { string("wall.tile.loadFailed", fallback: "Unable to play video") }
    public static var wallTileRetry: String { string("wall.tile.retry", fallback: "Retry") }

    public static var osdSecretPluginAddedLocked: String { string("osd.secretPluginAddedLocked", fallback: "Secret plugin added — press ⌘⌥⇧H to reveal") }
    public static func settingsSecretSaveFailed(_ name: String) -> String { format("settings.secretSaveFailedFormat", fallback: "Could not save secret setting for %@.", name) }
    public static var settingsResetSharedProfile: String { string("settings.resetSharedProfile", fallback: "Reset Shared Profile…") }
    public static var settingsResetSharedProfileConfirmTitle: String { string("settings.resetSharedProfileConfirmTitle", fallback: "Reset Shared Profile?") }
    public static var settingsResetSharedProfileConfirmMessage: String { string("settings.resetSharedProfileConfirmMessage", fallback: "This clears cookies and site data shared across default channels. You will need to sign in again.") }
    public static var settingsResetSharedProfileAction: String { string("settings.resetSharedProfileAction", fallback: "Reset Profile") }
    public static var settingsResetSharedProfileDone: String { string("settings.resetSharedProfileDone", fallback: "Shared profile reset. Default channels will ask to sign in again.") }
    public static var settingsLegacyProfilesNotice: String { string("settings.legacyProfilesNotice", fallback: "Legacy per-channel profiles were detected. Default channels now share one SSO profile, so a one-time sign-in may be needed.") }

    public static var webChannelProfileSection: String { string("webChannel.profileSection", fallback: "Profile") }
    public static var webChannelUseIsolatedProfile: String { string("webChannel.useIsolatedProfile", fallback: "Use isolated profile") }
    public static var webChannelUseIsolatedProfileHint: String { string("webChannel.useIsolatedProfileHint", fallback: "Keep cookies and logins separate from the shared default profile (for multi-account or privacy).") }
    public static var webChannelProfileSharedDefault: String { string("webChannel.profileSharedDefault", fallback: "Shared Default Profile") }
    public static var webChannelProfileSharedSecret: String { string("webChannel.profileSharedSecret", fallback: "Isolated Secret Profile") }
    public static var webChannelProfilePerChannel: String { string("webChannel.profilePerChannel", fallback: "Isolated Channel Profile") }
    public static func webChannelSharedProfileClearHint(_ name: String) -> String { format("webChannel.sharedProfileClearHintFormat", fallback: "Clear Session removes cookies and site data only for %@'s domains.", name) }
    public static func webChannelPopupBlocked(_ host: String) -> String { format("webChannel.popupBlockedFormat", fallback: "Popup blocked for %@.", host) }

    public static var libraryScanningTitle: String { string("library.scanningTitle", fallback: "Scanning Library…") }
    public static var libraryScanningSubtitle: String { string("library.scanningSubtitle", fallback: "Reading videos and metadata from your folders.") }
    public static func libraryUnsupportedOnlyFolder(_ count: Int) -> String { format("library.unsupportedOnlyFolderFormat", fallback: "No supported videos in this folder (%d MKV/WEBM or other video files skipped).", count) }
    public static var libraryFixMatchInvalidYear: String { string("library.fixMatchInvalidYear", fallback: "Enter a valid year between 1888 and 2200.") }
    public static var libraryFixMatchInvalidIMDbID: String { string("library.fixMatchInvalidIMDbID", fallback: "IMDb ID must start with tt followed by digits (e.g., tt1375666).") }
    public static var libraryFixMatchInvalidDoubanID: String { string("library.fixMatchInvalidDoubanID", fallback: "Douban ID must contain digits only.") }
    public static var libraryFixMatchAppliedMatch: String { string("library.fixMatchAppliedMatch", fallback: "Match saved.") }

    public static var settingsLoopPlayback: String { string("settings.loopPlayback", fallback: "Loop playback") }
    public static var settingsAutoPauseOnOutputDisconnect: String { string("settings.autoPauseOnOutputDisconnect", fallback: "Pause playback when headphones disconnect") }
    public static var settingsBackendAVFoundationReady: String { string("settings.backendAVFoundationReady", fallback: "Ready (Native Hardware Decode)") }
    public static var settingsBackendLibmpvPreview: String { string("settings.backendLibmpvPreview", fallback: "Preview (probe only — video rendering pending)") }
    public static var settingsBackendNotFound: String { string("settings.backendNotFound", fallback: "Not Found") }
    public static var settingsBackendLibmpvPath: String { string("settings.backendLibmpvPath", fallback: "libmpv Path") }
    public static var settingsReloadedChannelsFromDisk: String { string("settings.reloadedChannelsFromDisk", fallback: "Reloaded channels from disk.") }
    public static var settingsReloadedPluginsFromDisk: String { string("settings.reloadedPluginsFromDisk", fallback: "Reloaded plugins from disk.") }
    public static func settingsImportedItem(_ name: String) -> String { format("settings.importedItemFormat", fallback: "Imported \"%@\".", name) }
    public static func settingsRemovedItem(_ name: String) -> String { format("settings.removedItemFormat", fallback: "Removed \"%@\".", name) }

    public static var inspectorSectionPickerLabel: String { string("inspector.sectionPickerLabel", fallback: "Inspector Section") }
    public static var inspectorChannelService: String { string("inspector.channelService", fallback: "Service") }
    public static var inspectorChannelHost: String { string("inspector.channelHost", fallback: "Host") }
    public static var inspectorChannelSession: String { string("inspector.channelSession", fallback: "Session") }
    public static var inspectorChannelLoading: String { string("inspector.channelLoading", fallback: "Loading…") }
    public static var inspectorChannelZoom: String { string("inspector.channelZoom", fallback: "Zoom") }
    public static var inspectorSubtitleExternalActive: String { string("inspector.subtitleExternalActive", fallback: "Subtitle · External · Active") }
    public static var inspectorSubtitleExternal: String { string("inspector.subtitleExternal", fallback: "Subtitle · External") }

    public static var audioEQPresetFlat: String { string("audio.eqPreset.flat", fallback: "Flat") }
    public static var audioEQPresetDialogue: String { string("audio.eqPreset.dialogue", fallback: "Dialogue / Voice") }
    public static var audioEQPresetCinema: String { string("audio.eqPreset.cinema", fallback: "Cinema") }
    public static var audioEQPresetLateNight: String { string("audio.eqPreset.lateNight", fallback: "Late Night") }
    public static var audioEQPresetBassBoost: String { string("audio.eqPreset.bassBoost", fallback: "Bass Boost") }
    public static var audioEQPresetTrebleLift: String { string("audio.eqPreset.trebleLift", fallback: "Treble Lift") }
    public static var audioEQPresetMusic: String { string("audio.eqPreset.music", fallback: "Music") }
    public static var audioEQPresetCustom: String { string("audio.eqPreset.custom", fallback: "Custom") }

    public static var wallLayoutGrid: String { string("wall.layout.grid", fallback: "Grid") }
    public static var wallLayoutStageRail: String { string("wall.layout.stageRail", fallback: "Stage + Rail") }
    public static var wallLayoutDualHero: String { string("wall.layout.dualHero", fallback: "Dual Hero") }
    public static var wallLayoutSpotlight: String { string("wall.layout.spotlight", fallback: "Spotlight") }
    public static var wallDirectorOff: String { string("wall.director.off", fallback: "Off") }
    public static var wallDirectorSmartHeat: String { string("wall.director.smartHeat", fallback: "Smart Heat") }
    public static var wallDirectorRandomCruise: String { string("wall.director.randomCruise", fallback: "Random") }
    public static var wallFeedOfflineNightly: String { string("wall.feed.offlineNightly", fallback: "Offline Nightly") }
    public static var wallFeedStreamLive: String { string("wall.feed.streamLive", fallback: "Stream Live") }
    public static var wallDualDisplaySingle: String { string("wall.dualDisplaySingle", fallback: "Single Display") }
    public static var wallShortcutPlayPauseHero: String { string("wall.shortcut.playPauseHero", fallback: "Play / Pause Hero") }
    public static var wallShortcutExitHeroDisplay: String { string("wall.shortcut.exitHeroDisplay", fallback: "Exit Hero Display") }
    public static var wallTileMakeHero: String { string("wall.tile.makeHero", fallback: "Make Hero") }
    public static var wallTileRemoveFavorite: String { string("wall.tile.removeFavorite", fallback: "Remove Favorite") }
    public static var wallTileRemoveSuperFavorite: String { string("wall.tile.removeSuperFavorite", fallback: "Remove Super Favorite") }

    public static var aspectFit: String { string("aspect.fit", fallback: "Fit") }
    public static var aspectFill: String { string("aspect.fill", fallback: "Fill") }

    public static var pluginKindInProcess: String { string("plugin.kind.inProcess", fallback: "Built-in") }
    public static var pluginKindExternalStdio: String { string("plugin.kind.externalStdio", fallback: "External") }
    public static var pluginKindExternalWebChannel: String { string("plugin.kind.externalWebChannel", fallback: "External Channel") }
    public static var pluginCapabilityMediaSource: String { string("plugin.capability.mediaSource", fallback: "Media Source") }
    public static var pluginCapabilityWorkspaceStage: String { string("plugin.capability.workspaceStage", fallback: "Workspace Stage") }
    public static var pluginCapabilityWebChannel: String { string("plugin.capability.webChannel", fallback: "Streaming Channel") }
    public static var pluginCapabilitySettingsPane: String { string("plugin.capability.settingsPane", fallback: "Settings Pane") }
    public static var pluginCapabilityPlayerOverlay: String { string("plugin.capability.playerOverlay", fallback: "Player Overlay") }
    public static var pluginCapabilityInspectorPane: String { string("plugin.capability.inspectorPane", fallback: "Inspector Pane") }
    public static var pluginCapabilityURLResolver: String { string("plugin.capability.urlResolver", fallback: "URL Resolver") }
    public static var pluginCapabilityCommandPalette: String { string("plugin.capability.commandPalette", fallback: "Command Palette") }
    public static var pluginInspectorTimelineCurve: String { string("plugin.inspector.timelineCurve", fallback: "Timeline Curve") }

    public static var webChannelIconPlayTv: String { string("webChannel.icon.playTv", fallback: "TV Play") }
    public static var webChannelIconFilm: String { string("webChannel.icon.film", fallback: "Film") }
    public static var webChannelIconTv: String { string("webChannel.icon.tv", fallback: "Television") }
    public static var webChannelIconPlayRectangle: String { string("webChannel.icon.playRectangle", fallback: "Video Frame") }
    public static var webChannelIconMusicNoteList: String { string("webChannel.icon.musicNoteList", fallback: "Music Video") }
    public static var webChannelIconHeadphones: String { string("webChannel.icon.headphones", fallback: "Audio") }
    public static var webChannelIconWaveform: String { string("webChannel.icon.waveform", fallback: "Waveform") }
    public static var webChannelIconMic: String { string("webChannel.icon.mic", fallback: "Podcast") }
    public static var webChannelIconRadio: String { string("webChannel.icon.radio", fallback: "Radio") }
    public static var webChannelIconSparklesTv: String { string("webChannel.icon.sparklesTv", fallback: "Featured TV") }
    public static var webChannelIconTv4k: String { string("webChannel.icon.tv4k", fallback: "4K TV") }
    public static var webChannelIconGlobe: String { string("webChannel.icon.globe", fallback: "Web Globe") }
    public static var webChannelIconLiveBroadcast: String { string("webChannel.icon.liveBroadcast", fallback: "Live Broadcast") }
    public static var webChannelIconFlame: String { string("webChannel.icon.flame", fallback: "Trending") }
    public static var webChannelIconSports: String { string("webChannel.icon.sports", fallback: "Sports") }
    public static var webChannelIconPlaylist: String { string("webChannel.icon.playlist", fallback: "Playlist") }

    public static var webChannelOpenedExternalBrowser: String { string("webChannel.openedExternalBrowser", fallback: "Opened external link in your browser.") }
    public static func webChannelBlockedRedirect(_ host: String, channelName: String) -> String {
        format("webChannel.blockedRedirectFormat", fallback: "Blocked navigation to %@ (outside %@ allowed hosts). Click Reload or open in Safari.", host, channelName)
    }
    public static func webChannelBlockedPopup(_ host: String, channelName: String) -> String {
        format("webChannel.blockedPopupFormat", fallback: "Blocked popup navigation to %@ (outside %@ allowed hosts).", host, channelName)
    }

    public static var updatesSectionTitle: String { string("updates.sectionTitle", fallback: "Software Updates") }
    public static var updatesCheckForUpdates: String { string("updates.checkForUpdates", fallback: "Check for Updates…") }
    public static var updatesAutoCheck: String { string("updates.autoCheck", fallback: "Automatically check for updates") }
    public static var updatesAutoDownload: String { string("updates.autoDownload", fallback: "Automatically download updates") }
    public static func updatesAvailable(_ version: String) -> String {
        format("updates.availableFormat", fallback: "Update Available: %@…", version)
    }
    public static var updatesUpToDate: String { string("updates.upToDate", fallback: "Scena is up to date") }
    public static var updatesChecking: String { string("updates.checking", fallback: "Checking for updates…") }
    public static var updatesCheckFailed: String { string("updates.checkFailed", fallback: "Could not check for updates") }
    public static var updatesOpenReleasePage: String { string("updates.openReleasePage", fallback: "View Release") }
    public static var updatesDisabledInDev: String { string("updates.disabledInDev", fallback: "Updates are available in signed release builds") }
    public static var settingsLanguage: String { string("settings.language", fallback: "Language") }
    public static var settingsLanguageDesc: String { string("settings.languageDesc", fallback: "Choose the interface language. Changes apply immediately.") }
    public static var settingsLanguageSystem: String { string("settings.languageSystem", fallback: "System Default") }
    public static var settingsLanguageEnglish: String { string("settings.languageEnglish", fallback: "English") }
    public static var settingsLanguageChineseSimplified: String { string("settings.languageChineseSimplified", fallback: "简体中文") }
    public static var settingsLanguageRestartHint: String { string("settings.languageRestartHint", fallback: "Some system menus update after relaunching Scena.") }
}
