import Foundation
import LibraryPlugin
import Observation
import PodcastsPlugin
import RatingsCore
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import StreamingChannelsPlugin
import TubeWallCore
import TubeWallPlugin
import UniformTypeIdentifiers
import AppKit
import WebChannelCore
import WebKit

public enum WorkspaceMode: Equatable, Hashable, Identifiable, Sendable {
    case library
    case recentlyWatched
    case cinema
    case stage(pluginID: String)
    case webChannel(pluginID: String)

    public var id: String {
        switch self {
        case .library: return "library"
        case .recentlyWatched: return "recentlyWatched"
        case .cinema: return "cinema"
        case .stage(let pluginID): return "stage:\(pluginID)"
        case .webChannel(let pluginID): return "channel:\(pluginID)"
        }
    }
}

public enum SettingsTab: Hashable, Sendable, CaseIterable {
    case general
    case playback
    case channels
    case plugins
    case videoWall
    case ratings

    public static func resolve(_ raw: String, pluginTabs: [PluginSettingsTab] = []) -> SettingsTab {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "general": return .general
        case "playback": return .playback
        case "channels", "netflix", "primevideo", "prime":
            return .channels
        case "plugins":
            return .plugins
        case "videowall", "video-wall", "video wall", "tubewall", "wall":
            return .videoWall
        case "ratings", "imdb", "douban", "tmdb":
            return .ratings
        default:
            if normalized.contains("tubewall") || normalized.contains("wall") {
                return .videoWall
            }
            if normalized.contains("rating") || normalized.contains("imdb") || normalized.contains("douban") || normalized.contains("tmdb") {
                return .ratings
            }
            if normalized.contains("netflix") || normalized.contains("prime") || normalized.contains("channel") {
                return .channels
            }
            return .plugins
        }
    }
}

public struct SidebarShortcutTarget: Identifiable, Equatable, Sendable {
    public let slot: Int
    public let sidebarID: String
    public let title: String
    public var id: Int { slot }

    public init(slot: Int, sidebarID: String, title: String) {
        self.slot = slot
        self.sidebarID = sidebarID
        self.title = title
    }
}

public enum AudioPlaybackSource: Equatable, Sendable {
    case cinema
    case tubeWall
    case webChannel(String)
}

@MainActor
@Observable
public final class AppModel {
    public static let recentlyWatchedSidebarID = "core.recentlyWatched"
    public static let continueWatchingSidebarID = recentlyWatchedSidebarID
    public static let nowPlayingSidebarID = "core.cinema"
    public static let appearanceDefaultsKey = "appearanceMode"
    public static let uiLanguageDefaultsKey = "scena.uiLanguage"
    public static let autoPauseAudioFocusDefaultsKey = "autoPauseAudioFocus"
    public static let autoPauseOnOutputDisconnectDefaultsKey = "autoPauseOnOutputDisconnect"
    public static let singleClickPauseDefaultsKey = "singleClickPause"
    public static let showMenuBarIconDefaultsKey = "showMenuBarIcon"
    public static let closeToTrayDefaultsKey = "closeToTray"
    public static let dockAnimationEnabledDefaultsKey = "dockAnimationEnabled"
    public static let trayAnimationStyleDefaultsKey = "trayAnimationStyle"
    public static let subtitleAppearanceDefaultsKey = "subtitleAppearance"
    public static let autoNextEpisodeDefaultsKey = "autoNextEpisode"
    public static let secondarySubtitleTopAnchoredDefaultsKey = "secondarySubtitleTopAnchored"
    public static let screenshotIncludeSubtitlesDefaultsKey = "screenshotIncludeSubtitles"
    public static let audioOutputDeviceUIDDefaultsKey = "audioOutputDeviceUID"
    public static let lastUsedWebChannelDefaultsKey = "lastUsedWebChannelID"
    public static let defaultPlaybackRateDefaultsKey = "defaultPlaybackRate"
    public static let defaultLoopEnabledDefaultsKey = "defaultLoopEnabled"

    private struct ActivePlaybackMeta {
        let entryID: String
        let sourceKind: WatchSourceKind
        let sourcePluginID: String
        let resumeTarget: String
        let title: String
        let subtitle: String?
        let remoteArtworkURL: String?
        var lastLoggedAt: Date = .distantPast
    }

    public let session: PlaybackSession
    public let watchHistoryStore: WatchHistoryStore
    public let pluginManager: PluginManager
    public let libraryPlugin: LibraryPlugin
    public let podcastsPlugin: PodcastsPlugin
    public let tubeWallPlugin: TubeWallPlugin
    public let webChannelPool: WebChannelSessionPool
    public let webChannelsPlugin: WebChannelsPlugin
    public let nowPlayingController: NowPlayingController
    public let powerAssertionController: PlaybackPowerAssertionController
    public let audioRouteMonitor: AudioRouteMonitor
    public let audioOutputDeviceManager: AudioOutputDeviceManager
    public let sleepTimer: SleepTimerController
    public let windowGeometryStore: WindowGeometryStore
    public let ratingsService: RatingsService
    public let doubanSecretStore: any SecretStore
    private var prePodcastPlaybackRate: Double?
    private var isPlayingPodcastEpisode: Bool = false
    let userDefaults: UserDefaults

    public var navigationHistory = NavigationHistoryStack<WorkspaceMode>(maxEntries: 50)
    public private(set) var lastActivePlaybackSource: AudioPlaybackSource?
    private var lastAudioDisconnectOSDAt: Date?
    public var workspaceMode: WorkspaceMode = .library {
        didSet {
            if workspaceMode != oldValue {
                if !isApplyingLaunchArguments && !isTraversingHistory {
                    navigationHistory.recordTransition(from: oldValue, to: workspaceMode)
                }
                if case .webChannel(let pluginID) = workspaceMode, !isChannelSecret(pluginID) {
                    userDefaults.set(pluginID, forKey: Self.lastUsedWebChannelDefaultsKey)
                } else if case .webChannel = workspaceMode {
                    // keep active web channel tracked by pool when webView(for:) runs
                } else {
                    webChannelPool.clearActiveChannel()
                }
                syncNowPlaying()
            }
        }
    }
    public var preferDarkThemeOnWebChannels: Bool = true {
        didSet {
            if !isInitializingPool {
                webChannelPool.applyDarkThemePreference(preferDarkThemeOnWebChannels)
            }
        }
    }
    public var isSecretModeRevealed: Bool = false
    public var hasLegacyChannelProfiles: Bool = false
    private var secretChannelRevision: Int = 0
    private var isInitializingPool: Bool = true
    public var defaultPlaybackRate: Double = ScenaTokens.Defaults.playbackSpeed {
        didSet {
            let clamped = PlaybackRatePreset.clamp(defaultPlaybackRate)
            if clamped != defaultPlaybackRate {
                defaultPlaybackRate = clamped
                return
            }
            userDefaults.set(clamped, forKey: Self.defaultPlaybackRateDefaultsKey)
            session.setRate(clamped)
        }
    }
    public var defaultLoopEnabled: Bool = ScenaTokens.Defaults.loopEnabled {
        didSet {
            userDefaults.set(defaultLoopEnabled, forKey: Self.defaultLoopEnabledDefaultsKey)
            session.loopEnabled = defaultLoopEnabled
        }
    }
    public var selectedSidebarID: String?
    public var appearanceMode: ScenaAppearanceMode = .defaultMode {
        didSet {
            userDefaults.set(appearanceMode.rawValue, forKey: Self.appearanceDefaultsKey)
            applyAppAppearance()
        }
    }
    public var uiLanguage: UILanguageOption = .system {
        didSet {
            userDefaults.set(uiLanguage.rawValue, forKey: Self.uiLanguageDefaultsKey)
            if uiLanguage == .system {
                userDefaults.removeObject(forKey: "AppleLanguages")
            } else {
                userDefaults.set([uiLanguage.rawValue], forKey: "AppleLanguages")
            }
            ScenaLocalized.setLanguageOverride(uiLanguage)
            languageRevision &+= 1
        }
    }
    public var languageRevision: Int = 0
    public var autoPauseAudioFocus: Bool = ScenaTokens.Defaults.autoPauseAudioFocus {
        didSet {
            userDefaults.set(autoPauseAudioFocus, forKey: Self.autoPauseAudioFocusDefaultsKey)
        }
    }
    public var autoPauseOnOutputDisconnect: Bool = true {
        didSet {
            userDefaults.set(autoPauseOnOutputDisconnect, forKey: Self.autoPauseOnOutputDisconnectDefaultsKey)
        }
    }
    public var singleClickPause: Bool = ScenaTokens.Defaults.singleClickPause {
        didSet {
            userDefaults.set(singleClickPause, forKey: Self.singleClickPauseDefaultsKey)
        }
    }
    public var showMenuBarIcon: Bool = ScenaTokens.Defaults.showMenuBarIcon {
        didSet {
            userDefaults.set(showMenuBarIcon, forKey: Self.showMenuBarIconDefaultsKey)
        }
    }
    public var closeToTray: Bool = true {
        didSet {
            userDefaults.set(closeToTray, forKey: Self.closeToTrayDefaultsKey)
        }
    }
    public var dockAnimationEnabled: Bool = ScenaTokens.Defaults.dockAnimationEnabled {
        didSet {
            userDefaults.set(dockAnimationEnabled, forKey: Self.dockAnimationEnabledDefaultsKey)
            if !dockAnimationEnabled && trayAnimationStyle != .off {
                trayAnimationStyle = .off
            } else if dockAnimationEnabled && trayAnimationStyle == .off {
                trayAnimationStyle = .buildEcho
            }
        }
    }
    public var trayAnimationStyle: TrayAnimationStyle = .buildEcho {
        didSet {
            userDefaults.set(trayAnimationStyle.rawValue, forKey: Self.trayAnimationStyleDefaultsKey)
            let enabled = trayAnimationStyle != .off
            if dockAnimationEnabled != enabled {
                dockAnimationEnabled = enabled
            }
        }
    }
    public var subtitleAppearance: SubtitleAppearance = .default {
        didSet {
            persistSubtitleAppearance()
        }
    }
    public var secondarySubtitleTopAnchored: Bool = ScenaTokens.Defaults.secondarySubtitleTopAnchored {
        didSet {
            userDefaults.set(secondarySubtitleTopAnchored, forKey: Self.secondarySubtitleTopAnchoredDefaultsKey)
        }
    }
    public var screenshotIncludeSubtitles: Bool = ScenaTokens.Defaults.screenshotIncludeSubtitles {
        didSet {
            userDefaults.set(screenshotIncludeSubtitles, forKey: Self.screenshotIncludeSubtitlesDefaultsKey)
        }
    }
    public var osdMessage: PlaybackOSDMessage?
    public var sidebarOpen: Bool = true
    public var userSidebarOverride: Bool?
    public var pointerAtTopEdge: Bool = false
    public var pointerIdleSeconds: Double = 0
    public var inspectorVisible: Bool = ScenaTokens.Defaults.inspectorVisible
    public var shouldShowInspectorOnLaunch: Bool = false
    public var selectedInspectorTabID: String = "core.tracks"
    public var pendingInspectorTabQuery: String?
    public var selectedSettingsTab: SettingsTab = .general
    public var pendingSettingsTabQuery: String?
    public var shouldOpenSettingsOnLaunch: Bool = false
    public var isOpenURLSheetPresented: Bool = false
    public var shouldOpenURLSheetOnLaunch: Bool = false
    public var shouldOpenMiniPlayerOnLaunch: Bool = false
    public var shouldOpenTrayPopoverOnLaunch: Bool = false
    public var isPodcastAddFeedSheetPresented: Bool = false
    public var isAddWebChannelSheetPresented: Bool = false
    public var addWebChannelSheetHasDraft: Bool = false
    public var configuringWebChannelDescriptor: WebChannelDescriptor?
    public var missingFileEntry: WatchHistoryEntry?
    public var missingFileName: String?
    public var pendingTrashHeroTile: WallTileController?
    public var hudInteractionLocks: Set<String> = []
    public var isHUDInteractionLocked: Bool { !hudInteractionLocks.isEmpty }
    var webChannelRatingsByChannelID: [String: RatingDisplayPayload] = [:]
    var webChannelRatingLookupKeys: [String: String] = [:]
    @ObservationIgnored var webChannelRatingTasksByChannelID: [String: Task<Void, Never>] = [:]
    var webChannelAvailabilityByChannelID: [String: WatchAvailabilityResult] = [:]
    var webChannelAvailabilityLookupKeys: [String: String] = [:]
    public var historyRatingsByEntryID: [String: RatingDisplayPayload] = [:]
    @ObservationIgnored var inFlightHistoryRatingIDs: Set<String> = []
    @ObservationIgnored var attemptedHistoryPosterIDs: Set<String> = []
    @ObservationIgnored var historyPosterSessionConfigFactory: @Sendable () -> URLSessionConfiguration = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        return config
    }
    public var imdbDatabaseStatus: IMDbDatabaseStatus?
    public var isRefreshingIMDb: Bool = false
    public var imdbRefreshFeedback: String?
    public var imdbRefreshIsError: Bool = false
    public var doubanBreakerUntil: Date?
    public var imdbAutoRefreshWeekly: Bool = false
    public var doubanPoliteLookupEnabled: Bool = false
    public var showDoubanInToolbar: Bool = false
    public var doubanEndpointURLString: String = ""
    public var doubanTokenRevision: Int = 0
    public var openURLDraft: String = ""
    public var isResolvingURL: Bool = false
    public var openURLError: String?
    public var hudVisible: Bool = true
    public var statusMessage: String?

    public var fullScreenToggleHandler: ((NSWindow?) -> Void)?
    private var resolveURLTask: Task<Void, Never>?
    private var resolveURLToken: UUID?
    private var osdClearTask: Task<Void, Never>?
    private var isApplyingAudioFocus: Bool = false
    private var isApplyingLaunchArguments: Bool = false
    private var isTraversingHistory: Bool = false
    private var isObservingPowerState: Bool = false
    private var isShutdown: Bool = false
    private var previousPlaybackActive: Bool = false
    private var activePlaybackMeta: ActivePlaybackMeta?
    private var inFlightHistoryThumbs: Set<String> = []
    private var preconnectHostCooldowns: [String: Date] = [:]
    private static let preconnectHostCooldownSeconds: TimeInterval = 60
    /// Reusable lightweight session kept alive so OS DNS cache and URLSession/AVFoundation TLS
    /// session tickets persist across preconnects (note: libmpv uses its own FFmpeg sockets).
    @ObservationIgnored private var hasCreatedPreconnectSession: Bool = false
    @ObservationIgnored private lazy var preconnectSession: URLSession = {
        hasCreatedPreconnectSession = true
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config)
    }()

    public var activeRemoteArtworkURL: String? {
        activePlaybackMeta?.remoteArtworkURL
    }

    public var theaterRoute: TheaterRoute {
        switch workspaceMode {
        case .library, .recentlyWatched: return .library
        case .cinema: return .cinema
        case .stage(let pluginID):
            return pluginID == PodcastsPlugin.pluginID ? .podcasts : .tubeWall
        case .webChannel: return .webChannel
        }
    }

    public var canNavigateBack: Bool {
        if case .webChannel = workspaceMode, activeWebChannelState?.canGoBack == true {
            return true
        }
        return navigationHistory.backStack.contains(where: { !isUnavailableWorkspaceMode($0) })
    }

    public var canNavigateForward: Bool {
        if navigationHistory.forwardStack.contains(where: { !isUnavailableWorkspaceMode($0) }) {
            return true
        }
        if case .webChannel = workspaceMode, activeWebChannelState?.canGoForward == true {
            return true
        }
        return false
    }

    public func navigateBack() {
        if case .webChannel = workspaceMode,
           let descriptor = activeWebChannelDescriptor,
           activeWebChannelState?.canGoBack == true {
            webChannelPool.goBack(for: descriptor.id)
            return
        }
        while let target = navigationHistory.popBack(current: workspaceMode) {
            if isUnavailableWorkspaceMode(target) {
                continue
            }
            restoreHistoryRoute(target)
            return
        }
    }

    public func navigateForward() {
        while let target = navigationHistory.popForward(current: workspaceMode) {
            if isUnavailableWorkspaceMode(target) {
                continue
            }
            restoreHistoryRoute(target)
            return
        }
        if case .webChannel = workspaceMode,
           let descriptor = activeWebChannelDescriptor,
           activeWebChannelState?.canGoForward == true {
            webChannelPool.goForward(for: descriptor.id)
        }
    }

    private func isHiddenSecretWorkspaceMode(_ mode: WorkspaceMode) -> Bool {
        if case .webChannel(let pluginID) = mode {
            return !isChannelVisible(pluginID)
        }
        return false
    }

    private func isUnavailableWorkspaceMode(_ mode: WorkspaceMode) -> Bool {
        switch mode {
        case .webChannel(let pluginID):
            return !isChannelVisible(pluginID)
                || !isWebChannelsMasterEnabled
                || webChannelsPlugin.catalogStore.channel(id: pluginID) == nil
                || !webChannelsPlugin.catalogStore.isChannelEnabled(pluginID)
        case .stage(let pluginID):
            return !pluginManager.isEnabled(pluginID)
        case .library:
            return !hasMediaSourcePlugin
        case .recentlyWatched, .cinema:
            return false
        }
    }

    private func restoreHistoryRoute(_ target: WorkspaceMode) {
        if isUnavailableWorkspaceMode(target) {
            return
        }
        isTraversingHistory = true
        defer { isTraversingHistory = false }
        pointerIdleSeconds = 0
        switch target {
        case .library, .recentlyWatched, .stage:
            if userSidebarOverride == false {
                userSidebarOverride = nil
            }
        case .cinema, .webChannel:
            break
        }
        workspaceMode = target
        selectedSidebarID = effectiveSidebarID
    }

    public var isAnyMediaPlaying: Bool {
        session.isPlaying || tubeWallPlugin.isAnyTilePlaying || webChannelPool.isAnyChannelPlaying
    }

    /// True when media should animate Dock/tray presence (excludes silent WebChannel autoplay previews).
    public var isAnyAudibleMediaPlaying: Bool {
        session.isPlaying || tubeWallPlugin.isAnyTilePlaying || webChannelPool.isAnyAudibleChannelPlaying
    }

    public var isActiveRoutePlaying: Bool {
        switch workspaceMode {
        case .library, .recentlyWatched:
            return false
        case .cinema:
            return session.isPlaying
        case .stage(let pluginID):
            return pluginID == TubeWallPlugin.pluginID ? tubeWallPlugin.isAnyTilePlaying : false
        case .webChannel(let pluginID):
            return webChannelPool.isChannelPlaying(pluginID)
        }
    }

    public var activeWebChannelDescriptor: WebChannelDescriptor? {
        activeWebChannel?.descriptor
    }

    public var activeWebChannelState: WebChannelSessionState? {
        guard let descriptor = activeWebChannelDescriptor else { return nil }
        return webChannelPool.state(for: descriptor)
    }

    public var isActiveWebWatchRoute: Bool {
        guard let descriptor = activeWebChannelDescriptor,
              let url = activeWebChannelState?.currentURL else { return false }
        return WebChannelWatchURLParser.pathMatchesAnyPattern(url: url, descriptor: descriptor)
    }

    public var canTogglePlayPauseActiveSource: Bool {
        if isAnyMediaPlaying { return true }
        switch workspaceMode {
        case .webChannel:
            return activeWebChannelDescriptor != nil
        case .cinema:
            return session.currentURL != nil
        case .stage(let pluginID) where pluginID == TubeWallPlugin.pluginID:
            return !tubeWallPlugin.controller.visibleTiles.isEmpty
        default:
            if case .webChannel = lastActivePlaybackSource { return true }
            return session.currentURL != nil
        }
    }

    public var playbackMenuState: PlaybackMenuState {
        PlaybackMenuState(
            isAnyPlaying: isAnyMediaPlaying,
            canTogglePlayPause: canTogglePlayPauseActiveSource,
            isActiveMuted: isActiveSourceMuted,
            hasCinemaMedia: session.currentURL != nil,
            primarySubtitleActive: session.subtitleSelection.isActive,
            secondarySubtitleActive: session.secondarySubtitleSelection.isActive
        )
    }

    public func setHUDInteractionLocked(_ locked: Bool, for reason: String) {
        if locked {
            hudInteractionLocks.insert(reason)
        } else {
            hudInteractionLocks.remove(reason)
        }
    }

    public var theaterChromeOutput: TheaterChromeOutput {
        let wallLocked = theaterRoute == .tubeWall && tubeWallPlugin.controller.shouldLockChromeVisible
        return TheaterChromePolicy.resolve(
            TheaterChromeInput(
                route: theaterRoute,
                isPlaying: isActiveRoutePlaying,
                isWebWatchRoute: isActiveWebWatchRoute,
                pointerAtTopEdge: pointerAtTopEdge,
                pointerIdleSeconds: pointerIdleSeconds,
                userSidebarOverride: userSidebarOverride,
                sidebarOpen: sidebarOpen,
                inspectorVisible: inspectorVisible,
                isHUDInteractionLocked: isHUDInteractionLocked || wallLocked
            )
        )
    }

    public var activeToolbarItems: [TheaterToolbarItem] {
        TheaterToolbarPolicy.items(
            for: theaterRoute,
            hasRegionPresets: (activeWebChannelDescriptor?.regionPresets.count ?? 0) > 1,
            canRefreshLibrary: canRefreshLibrary
        )
    }

    public var currentWindowTitle: String {
        switch workspaceMode {
        case .library:
            return ScenaLocalized.navLibrary
        case .recentlyWatched:
            return ScenaLocalized.navRecentlyWatched
        case .cinema:
            return session.currentURL != nil ? session.title : ScenaLocalized.navRecentlyWatched
        case .stage(let pluginID):
            if pluginID == TubeWallPlugin.pluginID {
                return ScenaLocalized.navTubeWall
            }
            if pluginID == PodcastsPlugin.pluginID {
                return ScenaLocalized.navPodcasts
            }
            return activeWorkspaceStagePlugin?.manifest.name ?? ScenaLocalized.navTubeWall
        case .webChannel:
            if let pageTitle = activeWebChannelState?.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines),
               !pageTitle.isEmpty {
                return pageTitle
            }
            return activeWebChannelDescriptor?.name ?? ScenaLocalized.appName
        }
    }

    public var activeURLResolverPlugin: (any ScenaPlugin)? {
        pluginManager.urlResolverPlugins.first
    }

    public var hasMediaSourcePlugin: Bool {
        !pluginManager.mediaSourcePlugins.isEmpty
    }

    public var hasSidebarPlugins: Bool {
        !pluginManager.mediaSourcePlugins.isEmpty
            || !pluginManager.workspaceStagePlugins.isEmpty
            || (isWebChannelsMasterEnabled && !webChannelsPlugin.enabledChannels.isEmpty)
    }

    public var isWebChannelsMasterEnabled: Bool {
        pluginManager.isEnabled(WebChannelsPlugin.pluginID)
    }

    public var activeSettingsTabs: [PluginSettingsTab] {
        pluginManager.settingsTabs
    }

    public var activeWorkspaceStagePlugin: (any ScenaPlugin)? {
        guard case .stage(let pluginID) = workspaceMode else { return nil }
        return pluginManager.workspaceStagePlugins.first { $0.manifest.id == pluginID }
    }

    public var activeWebChannel: DiscoveredWebChannel? {
        guard case .webChannel(let pluginID) = workspaceMode,
              isWebChannelsMasterEnabled,
              webChannelsPlugin.catalogStore.isChannelEnabled(pluginID),
              isChannelVisible(pluginID) else {
            return nil
        }
        return webChannelsPlugin.catalogStore.channel(id: pluginID)
    }

    public var usesDarkTitlebarChrome: Bool {
        if appearanceMode == .dark {
            return true
        }
        return usesDarkStageWindowAppearance
    }

    /// True strictly while viewing dark video stages (Cinema / Video Wall) so Light Mode renders dark-aqua titlebar chrome.
    public var usesDarkStageWindowAppearance: Bool {
        switch workspaceMode {
        case .stage(let pluginID):
            return pluginID == TubeWallPlugin.pluginID
        case .cinema:
            return true
        case .library, .recentlyWatched, .webChannel:
            return false
        }
    }

    public var canRefreshLibrary: Bool {
        pluginManager.isEnabled(LibraryPlugin.pluginID) && !libraryPlugin.store.folderURLs.isEmpty
    }

    public var canReloadActiveRoute: Bool {
        switch workspaceMode {
        case .webChannel:
            return activeWebChannelDescriptor != nil
        case .library:
            return canRefreshLibrary
        case .recentlyWatched, .cinema, .stage:
            return false
        }
    }

    public func reloadActiveRoute() {
        switch workspaceMode {
        case .webChannel:
            if let descriptor = activeWebChannelDescriptor {
                webChannelPool.reloadOrStop(for: descriptor.id)
            }
        case .library:
            refreshLibrary()
        case .recentlyWatched, .cinema, .stage:
            break
        }
    }

    public var effectiveSidebarID: String? {
        if workspaceMode == .cinema {
            return session.currentURL != nil ? Self.nowPlayingSidebarID : Self.recentlyWatchedSidebarID
        }
        if workspaceMode == .recentlyWatched || !hasSidebarPlugins {
            return Self.recentlyWatchedSidebarID
        }
        if case .webChannel(let pluginID) = workspaceMode {
            if isWebChannelsMasterEnabled,
               webChannelsPlugin.catalogStore.isChannelEnabled(pluginID),
               webChannelsPlugin.catalogStore.channel(id: pluginID) != nil {
                return PluginManager.channelSidebarID(for: pluginID)
            }
        }
        if case .stage(let pluginID) = workspaceMode {
            if pluginManager.workspaceStagePlugins.contains(where: { $0.manifest.id == pluginID }) {
                if let candidate = pluginManager.sidebarSections
                    .flatMap(\.items)
                    .first(where: { $0.id == "\(pluginID).stage" })?.id {
                    return candidate
                }
                return "\(pluginID).stage"
            }
        }
        if pluginManager.isEnabled(LibraryPlugin.pluginID) {
            if libraryPlugin.store.selectedFilter == .continueWatching && libraryPlugin.store.selectedFolderPath == nil {
                return Self.continueWatchingSidebarID
            }
            return LibraryPlugin.allVideosSidebarID
        }
        return selectedSidebarID ?? pluginManager.sidebarSections.first?.items.first(where: { !$0.isAction })?.id
    }

    public var activeOverlayPlugins: [any ScenaPlugin] {
        pluginManager.overlayPlugins
    }

    public var activeInspectorPanes: [PluginInspectorPane] {
        pluginManager.inspectorPanes
    }

    public init(
        arguments: [String] = CommandLine.arguments,
        appSupportDir: URL = PluginManager.defaultAppSupportDirectory(),
        userDefaults: UserDefaults = .standard
    ) {
        self.userDefaults = userDefaults
        let savedLanguage = UILanguageOption.parse(userDefaults.string(forKey: Self.uiLanguageDefaultsKey))
        self.uiLanguage = savedLanguage
        ScenaLocalized.setLanguageOverride(savedLanguage)
        let savedAppearance = userDefaults.string(forKey: Self.appearanceDefaultsKey)
        self.appearanceMode = ScenaAppearanceMode.parse(savedAppearance ?? ScenaTokens.Defaults.appearanceMode)
        if userDefaults.object(forKey: Self.autoPauseAudioFocusDefaultsKey) != nil {
            self.autoPauseAudioFocus = userDefaults.bool(forKey: Self.autoPauseAudioFocusDefaultsKey)
        } else {
            self.autoPauseAudioFocus = ScenaTokens.Defaults.autoPauseAudioFocus
        }
        if userDefaults.object(forKey: Self.autoPauseOnOutputDisconnectDefaultsKey) != nil {
            self.autoPauseOnOutputDisconnect = userDefaults.bool(forKey: Self.autoPauseOnOutputDisconnectDefaultsKey)
        } else {
            self.autoPauseOnOutputDisconnect = true
        }
        if userDefaults.object(forKey: Self.singleClickPauseDefaultsKey) != nil {
            self.singleClickPause = userDefaults.bool(forKey: Self.singleClickPauseDefaultsKey)
        } else {
            self.singleClickPause = ScenaTokens.Defaults.singleClickPause
        }
        if userDefaults.object(forKey: Self.showMenuBarIconDefaultsKey) != nil {
            self.showMenuBarIcon = userDefaults.bool(forKey: Self.showMenuBarIconDefaultsKey)
        } else {
            self.showMenuBarIcon = ScenaTokens.Defaults.showMenuBarIcon
        }
        if userDefaults.object(forKey: Self.closeToTrayDefaultsKey) != nil {
            self.closeToTray = userDefaults.bool(forKey: Self.closeToTrayDefaultsKey)
        } else {
            self.closeToTray = true
        }
        if let rawStyle = userDefaults.string(forKey: Self.trayAnimationStyleDefaultsKey),
           let parsedStyle = TrayAnimationStyle(rawValue: rawStyle) {
            self.trayAnimationStyle = parsedStyle
            self.dockAnimationEnabled = parsedStyle != .off
        } else if userDefaults.object(forKey: Self.dockAnimationEnabledDefaultsKey) != nil {
            let legacyEnabled = userDefaults.bool(forKey: Self.dockAnimationEnabledDefaultsKey)
            self.trayAnimationStyle = legacyEnabled ? .buildEcho : .off
            self.dockAnimationEnabled = legacyEnabled
        } else {
            let defaultEnabled = ScenaTokens.Defaults.dockAnimationEnabled
            self.trayAnimationStyle = defaultEnabled ? .buildEcho : .off
            self.dockAnimationEnabled = defaultEnabled
        }
        self.subtitleAppearance = Self.loadSubtitleAppearance(from: userDefaults)
        if userDefaults.object(forKey: Self.secondarySubtitleTopAnchoredDefaultsKey) != nil {
            self.secondarySubtitleTopAnchored = userDefaults.bool(forKey: Self.secondarySubtitleTopAnchoredDefaultsKey)
        } else {
            self.secondarySubtitleTopAnchored = ScenaTokens.Defaults.secondarySubtitleTopAnchored
        }
        if userDefaults.object(forKey: Self.screenshotIncludeSubtitlesDefaultsKey) != nil {
            self.screenshotIncludeSubtitles = userDefaults.bool(forKey: Self.screenshotIncludeSubtitlesDefaultsKey)
        } else {
            self.screenshotIncludeSubtitles = ScenaTokens.Defaults.screenshotIncludeSubtitles
        }
        let savedAutoNext: Bool = userDefaults.object(forKey: Self.autoNextEpisodeDefaultsKey) != nil
            ? userDefaults.bool(forKey: Self.autoNextEpisodeDefaultsKey)
            : ScenaTokens.Defaults.autoNextEpisode
        let loadedDSP = AudioDSPSettingsStore.load(
            appSupportDir: appSupportDir,
            defaultVolume: ScenaTokens.Defaults.volume
        )
        self.nowPlayingController = NowPlayingController()
        self.powerAssertionController = PlaybackPowerAssertionController()
        weak var routeWeakModel: AppModel?
        self.audioRouteMonitor = AudioRouteMonitor {
            routeWeakModel?.pauseAllForAudioRouteDisconnect()
        }
        self.audioOutputDeviceManager = AudioOutputDeviceManager()
        self.sleepTimer = SleepTimerController()
        self.windowGeometryStore = WindowGeometryStore(defaults: userDefaults)

        let savedDefaultRate: Double = userDefaults.object(forKey: Self.defaultPlaybackRateDefaultsKey) != nil
            ? PlaybackRatePreset.clamp(userDefaults.double(forKey: Self.defaultPlaybackRateDefaultsKey))
            : ScenaTokens.Defaults.playbackSpeed
        let savedDefaultLoop: Bool = userDefaults.object(forKey: Self.defaultLoopEnabledDefaultsKey) != nil
            ? userDefaults.bool(forKey: Self.defaultLoopEnabledDefaultsKey)
            : ScenaTokens.Defaults.loopEnabled
        self.defaultPlaybackRate = savedDefaultRate
        self.defaultLoopEnabled = savedDefaultLoop
        let playback = PlaybackSession(
            defaultRate: savedDefaultRate,
            defaultVolume: loadedDSP.volume,
            defaultLoop: savedDefaultLoop,
            defaultAutoNext: savedAutoNext,
            initialAudioDSP: loadedDSP
        )
        self.session = playback
        let supportDir = appSupportDir
        let historyStore = WatchHistoryStore(appSupportDir: supportDir)
        self.watchHistoryStore = historyStore

        let lib = LibraryPlugin()
        self.libraryPlugin = lib

        let doubanKeychain = KeychainSecretStore(service: KeychainSecretStore.doubanService)
        self.doubanSecretStore = doubanKeychain
        let savedDoubanEnabled = userDefaults.bool(forKey: Self.doubanPoliteLookupDefaultsKey)
        let savedDoubanEndpoint = userDefaults.string(forKey: Self.doubanEndpointDefaultsKey) ?? ""
        self.doubanPoliteLookupEnabled = savedDoubanEnabled
        self.showDoubanInToolbar = userDefaults.bool(forKey: Self.showDoubanInToolbarDefaultsKey)
        self.doubanEndpointURLString = savedDoubanEndpoint
        self.imdbAutoRefreshWeekly = userDefaults.bool(forKey: Self.imdbAutoRefreshWeeklyDefaultsKey)
        let ratingsDir = supportDir.appendingPathComponent("ratings", isDirectory: true)
        let ratingsCache = RatingsCacheStore(directory: ratingsDir)
        let imdbDB = IMDbRatingsDatabase(directory: ratingsDir)
        let sharedTMDbClient = TMDbClient(appSupportDir: supportDir, ratingsCacheStore: ratingsCache)
        let doubanClient = DoubanRatingsClient(
            cacheStore: ratingsCache,
            secretStore: doubanKeychain,
            isEnabled: savedDoubanEnabled,
            customEndpointURL: MediaIdentityNormalizer.validatedHTTPSURL(savedDoubanEndpoint)
        )
        self.ratingsService = RatingsService(
            imdbDB: imdbDB,
            cacheStore: ratingsCache,
            doubanClient: doubanClient,
            tmdbClient: sharedTMDbClient
        )

        let podcasts = PodcastsPlugin(
            storageDirectory: PodcastStore.defaultDirectory(appSupportDir: supportDir)
        )
        self.podcastsPlugin = podcasts

        let isDefaultSupportDir = supportDir.standardizedFileURL == PluginManager.defaultAppSupportDirectory().standardizedFileURL
        let hasCustomEnvSupport = !(ProcessInfo.processInfo.environment["SCENA_SUPPORT_DIR"] ?? "").isEmpty
        let useSupportDerivedFavorites = !isDefaultSupportDir || hasCustomEnvSupport
        let tubeWall = TubeWallPlugin(
            favoritesRootDirectory: useSupportDerivedFavorites
                ? supportDir.appendingPathComponent("WallTube", isDirectory: true)
                : FavoritesStore.defaultRootDirectory(),
            tasteProfileURL: supportDir.appendingPathComponent("taste-profile.json"),
            feedSupportDirectory: supportDir,
            hasInjectedFavoritesRoot: useSupportDerivedFavorites,
            launchdPlistURL: useSupportDerivedFavorites
                ? supportDir.appendingPathComponent("LaunchAgents/\(LaunchdPlistGenerator.defaultLabel).plist")
                : LaunchdPlistGenerator.defaultPlistURL(),
            allowLaunchctl: !useSupportDerivedFavorites
        )
        self.tubeWallPlugin = tubeWall

        let channelPool = WebChannelSessionPool(
            preferencesStore: WebChannelPreferencesStore(
                fileURL: supportDir.appendingPathComponent("web-channels.json")
            )
        )
        self.webChannelPool = channelPool
        self.preferDarkThemeOnWebChannels = channelPool.preferencesStore.preferDarkThemeOnWebChannels
        self.isInitializingPool = false
        let catalogStore = WebChannelCatalogStore(appSupportDir: supportDir)
        let webChannels = WebChannelsPlugin(catalogStore: catalogStore, pool: channelPool)
        self.webChannelsPlugin = webChannels

        weak var weakModel: AppModel?
        let manager = PluginManager(
            appSupportDir: supportDir,
            snapshotProvider: {
                let s = playback
                return PlaybackSnapshot(
                    currentURL: s.currentURL,
                    title: s.title,
                    isPlaying: s.isPlaying,
                    currentTime: s.currentTime,
                    duration: s.duration,
                    rate: s.rate,
                    volume: s.volume,
                    isMuted: s.isMuted,
                    backendName: s.backendName
                )
            },
            actions: PluginHostActions(
                open: { url, startAt in
                    weakModel?.cancelPendingURLResolution()
                    playback.open(url: url, autoPlay: true, startAt: startAt)
                    weakModel?.beginLocalPlaybackMeta(for: url)
                    weakModel?.workspaceMode = .cinema
                    weakModel?.selectedSidebarID = AppModel.nowPlayingSidebarID
                },
                seek: { seconds in
                    playback.seek(to: seconds)
                },
                togglePlayPause: {
                    playback.togglePlayPause()
                },
                skip: { delta in
                    playback.skip(by: delta)
                },
                setStatusMessage: { msg in
                    weakModel?.statusMessage = msg
                },
                isPathHidden: { path in
                    weakModel?.watchHistoryStore.isPathHidden(path) ?? false
                },
                hideFolder: { folderPath in
                    weakModel?.addHiddenHistoryFolder(folderPath)
                    weakModel?.libraryPlugin.store.refreshHiddenPrivacy()
                    weakModel?.tubeWallPlugin.controller.refreshSources()
                },
                playbackStateForPath: { path in
                    guard let entry = weakModel?.watchHistoryStore.entry(forLocalURL: URL(fileURLWithPath: path)) else {
                        return nil
                    }
                    return (
                        position: entry.positionSeconds ?? 0,
                        duration: entry.durationSeconds ?? 0,
                        isCompleted: entry.isCompleted,
                        lastWatchedAt: entry.lastWatchedAt
                    )
                },
                setWatchedState: { url, watched, duration in
                    weakModel?.watchHistoryStore.setWatched(watched, for: url, duration: duration)
                },
                openInVideoWall: { url in
                    weakModel?.openLocalVideoInVideoWall(url)
                },
                importLegacyPositions: { positions, durations in
                    weakModel?.watchHistoryStore.importLegacyLibraryPositions(positions: positions, durations: durations)
                }
            )
        )
        self.pluginManager = manager
        weakModel = self
        routeWeakModel = self

        webChannels.isChannelVisibleProvider = { [weak weakModel] id in
            weakModel?.isChannelVisible(id) ?? true
        }
        manager.ensureDirectories()
        manager.register(lib)
        manager.register(podcasts)
        manager.register(tubeWall)
        manager.register(webChannels)
        manager.discoverExternalPlugins()
        webChannels.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
            .union(manager.registeredManifests.map(\.id))
        webChannels.reloadChannels()

        podcasts.onPlayEpisode = { [weak self] episode, show in
            self?.playPodcastEpisode(episode, show: show)
        }
        podcasts.onApplyVoiceClarity = { [weak self] in
            self?.applyVoiceClarityEQPreset()
        }
        podcasts.store.onSyncEpisodeHistory = { [weak self] episode, show, seconds, duration, force in
            guard let self, !self.watchHistoryStore.isHistoryPaused else { return }
            let target = episode.localFilePath ?? episode.audioURL
            let id = episode.localFilePath != nil
                ? WatchHistoryStore.localEntryID(for: WatchHistoryStore.canonicalizePath(target))
                : WatchHistoryStore.urlEntryID(for: target)
            self.watchHistoryStore.record(
                id: id,
                sourcePluginID: PodcastsPlugin.pluginID,
                sourceKind: episode.localFilePath != nil ? .local : .url,
                title: episode.title,
                subtitle: show.title,
                resumeTarget: target,
                artworkPathOrURL: episode.artworkURL ?? show.artworkURL,
                positionSeconds: seconds,
                durationSeconds: duration,
                incrementPlayCount: false,
                persistAsync: !force
            )
        }

        playback.hiddenFolderPathsProvider = { [weak historyStore] in
            historyStore?.hiddenFolderPaths ?? []
        }
        playback.onAudioDSPSettingsChanged = { [weak self] dsp in
            guard let self else { return }
            AudioDSPSettingsStore.save(dsp, appSupportDir: self.pluginManager.appSupportDir)
        }
        playback.onQueueJump = { [weak self] item in
            self?.playQueueItem(item)
        }
        playback.onPreconnectNextRemoteURL = { [weak self] url in
            self?.preconnectNextRemoteURL(url)
        }
        playback.onNowPlayingStateChanged = { [weak self] in
            self?.syncNowPlaying()
        }
        playback.onMediaChanged = { [weak manager, weak self] url in
            manager?.notifyMediaChanged(url: url)
            if url == nil {
                self?.activePlaybackMeta = nil
            }
            self?.syncNowPlaying()
        }
        playback.onWillPlay = { [weak self] in
            self?.notifySourceStartedPlaying(.cinema)
        }
        playback.onPositionSample = { [weak manager, weak self] url, time, duration in
            manager?.notifyPlaybackPosition(url: url, time: time, duration: duration)
            self?.recordActivePlaybackProgress(url: url, time: time, duration: duration, force: false)
            if let match = self?.podcastsPlugin.store.findEpisode(byPlaybackURL: url) {
                self?.podcastsPlugin.store.updateEpisodeProgress(episodeID: match.0.id, seconds: time, duration: duration)
            }
        }
        playback.onPlayingChanged = { [weak self] isPlaying in
            guard let self else { return }
            if isPlaying {
                self.notifySourceStartedPlaying(.cinema)
                return
            }
            guard !self.session.isSwitchingMedia, let url = self.session.currentURL else {
                self.watchHistoryStore.flush()
                return
            }
            self.recordActivePlaybackProgress(url: url, time: self.session.currentTime, duration: self.session.duration, force: true)
            if let match = self.podcastsPlugin.store.findEpisode(byPlaybackURL: url) {
                self.podcastsPlugin.store.updateEpisodeProgress(
                    episodeID: match.0.id,
                    seconds: self.session.currentTime,
                    duration: self.session.duration,
                    forceSyncHistory: true
                )
            }
            if self.pluginManager.isEnabled(LibraryPlugin.pluginID) {
                self.libraryPlugin.store.updatePlaybackPosition(url: url, time: self.session.currentTime, duration: self.session.duration, force: true)
            }
            self.watchHistoryStore.flush()
        }
        playback.onBeforeMediaSwitch = { [weak self] url, time, duration in
            guard let self else { return }
            defer {
                self.watchHistoryStore.flush()
                self.activePlaybackMeta = nil
            }
            if let meta = self.activePlaybackMeta, url.isFileURL {
                let outgoingCanonical = WatchHistoryStore.canonicalizePath(url.path)
                guard meta.resumeTarget == outgoingCanonical else { return }
            }
            self.recordActivePlaybackProgress(url: url, time: time, duration: duration, force: true)
        }

        tubeWall.controller.onRecordHeroWatch = { [weak self] url, title, position, duration in
            self?.recordTubeWallHeroWatch(url: url, title: title, position: position, duration: duration)
        }
        tubeWall.controller.onAnyTileStartedPlaying = { [weak self] in
            self?.notifySourceStartedPlaying(.tubeWall)
        }

        channelPool.onChannelStartedPlaying = { [weak self] channelID in
            self?.notifySourceStartedPlaying(.webChannel(channelID))
        }

        channelPool.isChannelSecretProvider = { [weak self] channelID in
            self?.isChannelSecret(channelID) ?? false
        }

        channelPool.hasActiveForegroundNonWebAudio = { [weak self] in
            guard let self else { return false }
            return self.session.isPlaying || self.tubeWallPlugin.controller.isAnyTilePlaying
        }

        channelPool.onClearChannelExternalState = { [weak self] channelID in
            self?.clearWebChannelRatingsAndAvailability(for: channelID)
        }

        channelPool.onRouteExternalURL = { [weak self] url, sourceChannelID in
            self?.routeExternalWebChannelURL(url, from: sourceChannelID)
        }

        channelPool.onWatchHistoryEvent = { [weak self] item in
            guard let self, !self.isChannelSecret(item.pluginID) else { return }
            let id = WatchHistoryStore.channelEntryID(pluginID: item.pluginID, contentID: item.contentID)
            let config = self.webChannelDescriptor(for: item.pluginID)?.resolvedRecentlyEnjoyed
            self.watchHistoryStore.record(
                id: id,
                sourcePluginID: item.pluginID,
                sourceKind: .webChannel,
                title: item.title,
                subtitle: item.subtitle ?? item.channelName,
                resumeTarget: item.canonicalURL.absoluteString,
                artworkPathOrURL: item.artworkURL,
                coverAspect: config?.coverAspect.rawValue,
                coverProvenance: item.artworkURL != nil ? item.artworkStrategy : nil,
                positionSeconds: nil,
                durationSeconds: nil,
                incrementPlayCount: false
            )
        }
        channelPool.onWatchHistorySnapshotRequest = { [weak self] item, videoRect, webView in
            guard let self, !self.isChannelSecret(item.pluginID) else { return }
            self.scheduleWebChannelThumbnailIfNeeded(item: item, videoRect: videoRect, webView: webView)
        }
        setupRatingsWiring()

        if !hasSidebarPlugins {
            workspaceMode = .cinema
            selectedSidebarID = Self.recentlyWatchedSidebarID
        } else if !hasMediaSourcePlugin, let firstStage = manager.workspaceStagePlugins.first {
            workspaceMode = .stage(pluginID: firstStage.manifest.id)
            selectedSidebarID = effectiveSidebarID
        } else if !hasMediaSourcePlugin, let firstChannel = visibleWebChannels.first {
            workspaceMode = .webChannel(pluginID: firstChannel.id)
            selectedSidebarID = effectiveSidebarID
        } else {
            selectedSidebarID = effectiveSidebarID
        }
        channelPool.preferredIsDarkProvider = { [weak self] in
            guard let self else { return true }
            switch self.appearanceMode {
            case .dark: return true
            case .light: return false
            case .system:
                return NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) != .aqua
            }
        }

        playback.onShouldStopAtEnd = { [weak self] in
            self?.sleepTimer.handleItemDidReachEnd() ?? false
        }

        sleepTimer.shouldFade = { [weak self] in
            self?.session.isPlaying == true
        }
        sleepTimer.onReadVolume = { 1.0 }
        sleepTimer.onApplyFadeVolume = { [weak self] gain in
            self?.session.setFadeGain(gain)
        }
        sleepTimer.onRestoreVolume = { [weak self] gain in
            self?.session.setFadeGain(gain)
        }
        playback.onUserVolumeChanged = { [weak self] in
            guard let self else { return }
            self.sleepTimer.noteUserAdjustedVolume()
        }
        sleepTimer.onExpire = { [weak self] in
            self?.pauseAllMediaForSleepTimer()
        }

        audioOutputDeviceManager.onStaleDeviceFallback = { [weak self] _ in
            guard let self else { return }
            self.userDefaults.removeObject(forKey: Self.audioOutputDeviceUIDDefaultsKey)
            self.session.setAudioOutputDevice(uid: nil)
            let pausedAny = self.pausePlayingMediaIfNeededForDisconnect()
            self.emitAudioDisconnectOSD(switchedToDefault: true, didPause: pausedAny)
        }

        let savedOutputUID = userDefaults.string(forKey: Self.audioOutputDeviceUIDDefaultsKey)
        if audioOutputDeviceManager.restorePersistedSelection(savedOutputUID) {
            playback.setAudioOutputDevice(uid: audioOutputDeviceManager.selectedDeviceUID)
        }

        applyAppAppearance()
        installNowPlayingHandlers()
        audioRouteMonitor.start()
        audioOutputDeviceManager.start()
        observeAndSyncPowerAssertion()
        applyLaunchArguments(Array(arguments.dropFirst()))
        syncNowPlaying()
    }

    public func syncPowerAssertion() {
        let playingWebIsAudio: Bool?
        if webChannelPool.playingChannelIDs.isEmpty {
            playingWebIsAudio = nil
        } else {
            playingWebIsAudio = webChannelPool.playingChannelIDs.allSatisfy { id in
                let cat = webChannelsPlugin.catalogStore.descriptor(for: id)?.resolvedCategory
                return cat == .music || cat == .reading
            }
        }
        let level = PlaybackPowerAssertionController.resolveLevel(
            cinemaPlaying: session.isPlaying,
            cinemaAudioOnly: session.isAudioOnly,
            tubeWallPlaying: tubeWallPlugin.isAnyTilePlaying,
            playingWebChannelIsAudioOnly: playingWebIsAudio
        )
        powerAssertionController.update(level: level)
    }

    private func observeAndSyncPowerAssertion() {
        guard !isShutdown, !isObservingPowerState else { return }
        isObservingPowerState = true
        withObservationTracking {
            _ = session.isPlaying
            _ = session.currentURL
            _ = session.tracks
            _ = tubeWallPlugin.isAnyTilePlaying
            _ = webChannelPool.playingChannelIDs
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isShutdown else { return }
                self.isObservingPowerState = false
                self.observeAndSyncPowerAssertion()
            }
        }
        syncPowerAssertion()
    }

    private func pausePlayingMediaIfNeededForDisconnect() -> Bool {
        guard autoPauseOnOutputDisconnect, isAnyMediaPlaying else { return false }
        session.pause()
        tubeWallPlugin.controller.pauseAllTiles()
        webChannelPool.pauseAllPlayback(except: nil)
        return true
    }

    private func emitAudioDisconnectOSD(switchedToDefault: Bool, didPause: Bool) {
        let now = Date()
        if switchedToDefault {
            lastAudioDisconnectOSDAt = now
            let text = didPause
                ? ScenaLocalized.osdAudioOutputDisconnectedPausedFallback
                : ScenaLocalized.audioOutputDisconnectedFallback
            showOSD(systemImage: didPause ? "speaker.slash.fill" : "speaker.wave.2", text: text)
            return
        }
        if let prev = lastAudioDisconnectOSDAt, now.timeIntervalSince(prev) < 1.5 {
            return
        }
        lastAudioDisconnectOSDAt = now
        showOSD(systemImage: "speaker.slash.fill", text: ScenaLocalized.osdAudioOutputChangedPaused)
    }

    public func pauseAllForAudioRouteDisconnect() {
        audioOutputDeviceManager.refreshDevices()
        guard pausePlayingMediaIfNeededForDisconnect() else { return }
        emitAudioDisconnectOSD(switchedToDefault: false, didPause: true)
    }

    public func pauseAllMediaForSleepTimer() {
        session.pause()
        tubeWallPlugin.controller.pauseAllTiles()
        webChannelPool.pauseAllPlayback(except: nil)
        showOSD(systemImage: "moon.zzz.fill", text: ScenaLocalized.sleepTimerTitle)
    }

    public func setSleepTimerPreset(_ preset: SleepTimerPreset) {
        sleepTimer.setPreset(preset)
        if preset == .off {
            showOSD(systemImage: "moon.zzz", text: ScenaLocalized.sleepTimerCancelled)
        } else {
            showOSD(systemImage: "moon.zzz.fill", text: sleepTimerOSDLabel(for: preset))
        }
    }

    public func sleepTimerOSDLabel(for preset: SleepTimerPreset) -> String {
        switch preset {
        case .off: return ScenaLocalized.sleepTimerOff
        case .minutes(15): return ScenaLocalized.sleepTimer15m
        case .minutes(30): return ScenaLocalized.sleepTimer30m
        case .minutes(45): return ScenaLocalized.sleepTimer45m
        case .minutes(60): return ScenaLocalized.sleepTimer60m
        case .minutes(let m): return "\(m)m"
        case .endOfCurrentItem: return ScenaLocalized.sleepTimerEndOfItem
        }
    }

    public func selectAudioOutputDevice(uid: String?) {
        let accepted = audioOutputDeviceManager.selectDevice(uid: uid)
        let effective = audioOutputDeviceManager.selectedDeviceUID
        session.setAudioOutputDevice(uid: effective)
        if let effective {
            userDefaults.set(effective, forKey: Self.audioOutputDeviceUIDDefaultsKey)
        } else {
            userDefaults.removeObject(forKey: Self.audioOutputDeviceUIDDefaultsKey)
        }
        if accepted {
            let label = audioOutputDeviceManager.resolvedDisplayName(
                for: effective,
                defaultLabel: ScenaLocalized.audioOutputSystemDefault
            )
            showOSD(systemImage: "hifispeaker", text: label)
        }
    }

    func restoreNonPodcastPlaybackRateIfNeeded() {
        guard isPlayingPodcastEpisode else { return }
        isPlayingPodcastEpisode = false
        if let saved = prePodcastPlaybackRate {
            prePodcastPlaybackRate = nil
            session.setRate(saved)
        }
    }

    public func handleMainWindowWillClose(hasVisibleMiniPlayer: Bool) {
        let decision = WindowClosePolicy.resolve(
            isAudioOnly: session.isAudioOnly,
            isPrivateSession: session.queue.isCurrentSessionPrivate,
            hasMiniPlayer: hasVisibleMiniPlayer
        )
        if decision.pauseCinema {
            session.pause()
        }
        if decision.pauseTubeWall {
            tubeWallPlugin.controller.pauseAllTiles()
        }
        if decision.pauseVideoWebChannels {
            let videoChannelIDs = Set(webChannelPool.playingChannelIDs.filter { id in
                let desc = webChannelsPlugin.catalogStore.descriptor(for: id)
                return desc?.resolvedCategory != .music && desc?.resolvedCategory != .reading
            })
            webChannelPool.pausePlayback(in: videoChannelIDs)
        }
    }

    private func applyAppAppearance() {
        if let nsApp = NSApp {
            switch appearanceMode {
            case .dark:
                nsApp.appearance = NSAppearance(named: .darkAqua)
            case .light:
                nsApp.appearance = NSAppearance(named: .aqua)
            case .system:
                nsApp.appearance = nil
            }
        }
        if !isInitializingPool {
            webChannelPool.refreshDarkThemeScripts()
        }
    }

    // MARK: - Unified Watch History

    func beginLocalPlaybackMeta(for url: URL, sourceKind: WatchSourceKind = .local, sourcePluginID: String = LibraryPlugin.pluginID) {
        if sourcePluginID != PodcastsPlugin.pluginID {
            restoreNonPodcastPlaybackRateIfNeeded()
        }
        let canonical = WatchHistoryStore.canonicalizePath(url.path)
        let entryID = WatchHistoryStore.localEntryID(for: canonical)
        let title = url.deletingPathExtension().lastPathComponent
        let folderName = url.deletingLastPathComponent().lastPathComponent
        let meta = ActivePlaybackMeta(
            entryID: entryID,
            sourceKind: sourceKind,
            sourcePluginID: sourcePluginID,
            resumeTarget: canonical,
            title: title.isEmpty ? url.lastPathComponent : title,
            subtitle: folderName.isEmpty ? nil : folderName,
            remoteArtworkURL: nil,
            lastLoggedAt: Date()
        )
        activePlaybackMeta = meta
        guard watchHistoryStore.shouldRecord(localPath: canonical) else { return }
        watchHistoryStore.record(
            id: meta.entryID,
            sourcePluginID: meta.sourcePluginID,
            sourceKind: meta.sourceKind,
            title: meta.title,
            subtitle: meta.subtitle,
            resumeTarget: meta.resumeTarget,
            incrementPlayCount: true
        )
        scheduleLocalThumbnailIfNeeded(entryID: meta.entryID, fileURL: URL(fileURLWithPath: canonical), preferredSeconds: nil)
    }

    private func beginRemotePlaybackMeta(
        originalURL: URL,
        title: String?,
        duration: Double?,
        thumbnailURL: String?,
        sourcePluginID: String
    ) {
        if sourcePluginID != PodcastsPlugin.pluginID {
            restoreNonPodcastPlaybackRateIfNeeded()
        }
        let entryID = WatchHistoryStore.urlEntryID(for: originalURL.absoluteString)
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle: String
        if let cleanTitle, !cleanTitle.isEmpty {
            resolvedTitle = cleanTitle
        } else {
            resolvedTitle = originalURL.host ?? originalURL.absoluteString
        }
        let meta = ActivePlaybackMeta(
            entryID: entryID,
            sourceKind: .url,
            sourcePluginID: sourcePluginID,
            resumeTarget: WatchHistoryStore.normalizeRemoteURL(originalURL.absoluteString) ?? originalURL.absoluteString,
            title: resolvedTitle,
            subtitle: originalURL.host,
            remoteArtworkURL: thumbnailURL,
            lastLoggedAt: Date()
        )
        activePlaybackMeta = meta
        watchHistoryStore.record(
            id: meta.entryID,
            sourcePluginID: meta.sourcePluginID,
            sourceKind: meta.sourceKind,
            title: meta.title,
            subtitle: meta.subtitle,
            resumeTarget: meta.resumeTarget,
            artworkPathOrURL: meta.remoteArtworkURL,
            positionSeconds: 0,
            durationSeconds: duration,
            incrementPlayCount: true
        )
    }

    private func recordActivePlaybackProgress(url: URL, time: Double, duration: Double, force: Bool) {
        let now = Date()
        if let meta = activePlaybackMeta {
            if !force && now.timeIntervalSince(meta.lastLoggedAt) < 5.0 {
                return
            }
            let isLocalMeta = meta.sourceKind == .local || (meta.sourceKind == .tubeWall && meta.resumeTarget.hasPrefix("/"))
            if isLocalMeta {
                guard url.isFileURL,
                      WatchHistoryStore.canonicalizePath(url.path) == meta.resumeTarget else {
                    return
                }
            } else if url.isFileURL {
                return
            }
            activePlaybackMeta?.lastLoggedAt = now
            let localPath = isLocalMeta ? meta.resumeTarget : nil
            guard watchHistoryStore.shouldRecord(localPath: localPath) else { return }
            let resolvedTitle = (session.currentURL != nil && !session.title.isEmpty) ? session.title : meta.title
            watchHistoryStore.record(
                id: meta.entryID,
                sourcePluginID: meta.sourcePluginID,
                sourceKind: meta.sourceKind,
                title: resolvedTitle,
                subtitle: meta.subtitle,
                resumeTarget: meta.resumeTarget,
                artworkPathOrURL: meta.remoteArtworkURL,
                positionSeconds: time,
                durationSeconds: duration > 0 ? duration : nil,
                watchedAt: now,
                incrementPlayCount: false,
                persistAsync: !force
            )
            if let localPath {
                scheduleLocalThumbnailIfNeeded(
                    entryID: meta.entryID,
                    fileURL: URL(fileURLWithPath: localPath),
                    preferredSeconds: time
                )
            }
        } else if url.isFileURL && !session.isSwitchingMedia && !force {
            beginLocalPlaybackMeta(for: url)
        }
    }

    private func recordTubeWallHeroWatch(url: URL, title: String, position: Double, duration: Double) {
        if url.isFileURL {
            let canonical = WatchHistoryStore.canonicalizePath(url.path)
            guard watchHistoryStore.shouldRecord(localPath: canonical) else { return }
            let entryID = WatchHistoryStore.localEntryID(for: canonical)
            let isNew = watchHistoryStore.entry(id: entryID) == nil
            watchHistoryStore.record(
                id: entryID,
                sourcePluginID: TubeWallPlugin.pluginID,
                sourceKind: .tubeWall,
                title: title,
                subtitle: ScenaLocalized.historyTubeWallSource,
                resumeTarget: canonical,
                positionSeconds: position,
                durationSeconds: duration > 0 ? duration : nil,
                incrementPlayCount: isNew
            )
            scheduleLocalThumbnailIfNeeded(entryID: entryID, fileURL: URL(fileURLWithPath: canonical), preferredSeconds: position)
        } else {
            let entryID = WatchHistoryStore.urlEntryID(for: url.absoluteString)
            let isNew = watchHistoryStore.entry(id: entryID) == nil
            watchHistoryStore.record(
                id: entryID,
                sourcePluginID: TubeWallPlugin.pluginID,
                sourceKind: .tubeWall,
                title: title,
                subtitle: url.host ?? ScenaLocalized.historyTubeWallSource,
                resumeTarget: url.absoluteString,
                positionSeconds: position,
                durationSeconds: duration > 0 ? duration : nil,
                incrementPlayCount: isNew
            )
        }
    }

    private func scheduleLocalThumbnailIfNeeded(entryID: String, fileURL: URL, preferredSeconds: Double?) {
        guard watchHistoryStore.shouldRecord(localPath: fileURL.path) else { return }
        if let existing = watchHistoryStore.entry(id: entryID),
           watchHistoryStore.cachedThumbnailURL(for: existing) != nil {
            return
        }
        guard !inFlightHistoryThumbs.contains(entryID) else { return }
        inFlightHistoryThumbs.insert(entryID)
        let path = fileURL.path
        let isAudio = WatchHistoryThumbnailer.audioArtworkExtensions.contains(fileURL.pathExtension.lowercased())
        let provenance = isAudio ? "embedded_artwork" : "snapshot"
        let aspect: String? = isAudio ? WebChannelCoverAspect.square.rawValue : nil
        Task { @MainActor [weak self] in
            defer { self?.inFlightHistoryThumbs.remove(entryID) }
            guard let self, self.watchHistoryStore.shouldRecord(localPath: path) else { return }
            if let png = await WatchHistoryThumbnailer.generatePNGData(url: fileURL, preferredSeconds: preferredSeconds) {
                self.watchHistoryStore.saveThumbnailPNG(
                    png,
                    forEntryID: entryID,
                    localPath: path,
                    coverAspect: aspect,
                    coverProvenance: provenance
                )
            }
        }
    }

    private func scheduleWebChannelThumbnailIfNeeded(
        item: ParsedWebChannelWatchItem,
        videoRect: CGRect?,
        webView: WKWebView
    ) {
        guard !watchHistoryStore.isHistoryPaused, !isChannelSecret(item.pluginID) else { return }
        let entryID = WatchHistoryStore.channelEntryID(pluginID: item.pluginID, contentID: item.contentID)
        guard let existing = watchHistoryStore.entry(id: entryID),
              !inFlightHistoryThumbs.contains(entryID) else {
            return
        }
        let descriptor = webChannelDescriptor(for: item.pluginID)
        let config = descriptor?.resolvedRecentlyEnjoyed
        let aspect = config?.coverAspect ?? .landscape
        let existingHasCachedThumb = watchHistoryStore.cachedThumbnailURL(for: existing) != nil
        let existingRank = WatchHistoryStore.effectiveCoverProvenanceRank(for: existing)
        let sourceURL = webView.url ?? item.canonicalURL
        let templateURL: URL? = {
            guard let config, config.coverStrategies.contains(.urlTemplate) else { return nil }
            return WebChannelCoverResolver.resolveTemplateCoverURL(for: sourceURL, templates: config.coverURLTemplates)
                ?? WebChannelCoverResolver.resolveTemplateCoverURL(for: item.canonicalURL, templates: config.coverURLTemplates)
        }()
        let domArtworkURL = item.artworkURL.flatMap { WebChannelNavigationPolicy.validatedHTTPSURL($0) }
        let domProvenance = item.artworkStrategy ?? "og_image"

        var candidates: [(url: URL, provenance: String)] = []
        if let templateURL {
            candidates.append((url: templateURL, provenance: "url_template"))
        }
        if let domArtworkURL, domArtworkURL != templateURL {
            candidates.append((url: domArtworkURL, provenance: domProvenance))
        }

        let bestCandidateRank = candidates.map { WatchHistoryStore.coverProvenanceRank($0.provenance) }.max() ?? 0
        if existingHasCachedThumb && (existingRank >= WatchHistoryStore.coverProvenanceRank("url_template") || bestCandidateRank <= existingRank) {
            return
        }

        let referer = descriptor.flatMap { desc -> URL? in
            let activeRegion = webChannelPool.state(for: desc).activeRegionID
            return WebChannelCoverResolver.refererURL(
                for: desc,
                policy: desc.resolvedRecentlyEnjoyed.refererPolicy,
                selectedRegionID: activeRegion
            )
        }
        let allowsSnapshot = WebChannelCoverResolver.allowsWebViewSnapshot(for: descriptor, url: sourceURL)
            && WebChannelCoverResolver.allowsWebViewSnapshot(for: descriptor, url: item.canonicalURL)
        let maxBounds = Self.thumbnailBounds(for: aspect)

        inFlightHistoryThumbs.insert(entryID)
        Task { @MainActor [weak self, weak webView] in
            defer { self?.inFlightHistoryThumbs.remove(entryID) }
            guard let self, !self.watchHistoryStore.isHistoryPaused else { return }

            // Path 1: Declarative urlTemplate / extracted HTTPS artwork ordered by contract priority.
            for candidate in candidates {
                let candidateRank = WatchHistoryStore.coverProvenanceRank(candidate.provenance)
                if existingHasCachedThumb && candidateRank <= existingRank {
                    continue
                }
                if let rawData = await WebHistoryPosterFetcher.fetchImageData(from: candidate.url, referer: referer) {
                    let png = await Task.detached(priority: .utility) { () -> Data? in
                        guard let cg = WebHistoryThumbnailValidator.decodeCGImage(from: rawData),
                              WebHistoryThumbnailValidator.isUsableThumbnail(cg) else {
                            return nil
                        }
                        return WebHistoryThumbnailValidator.encodeResizedPNG(
                            cg,
                            maxWidth: maxBounds.width,
                            maxHeight: maxBounds.height
                        )
                    }.value
                    if let png {
                        self.watchHistoryStore.saveThumbnailPNG(
                            png,
                            forEntryID: entryID,
                            localPath: nil,
                            coverAspect: aspect.rawValue,
                            coverProvenance: candidate.provenance
                        )
                        return
                    }
                }
            }

            // Path 2: Live WKWebView snapshot cropped to the playing <video> rect (strictly when contract allows).
            guard !existingHasCachedThumb,
                  allowsSnapshot,
                  let webView,
                  webView.window != nil,
                  !webView.isHidden,
                  webView.bounds.width >= 32,
                  webView.bounds.height >= 32 else {
                return
            }
            let configSnapshot = WKSnapshotConfiguration()
            if let rawRect = videoRect {
                let zoom = CGFloat(max(0.5, webView.pageZoom))
                let scaled = CGRect(
                    x: rawRect.origin.x * zoom,
                    y: rawRect.origin.y * zoom,
                    width: rawRect.size.width * zoom,
                    height: rawRect.size.height * zoom
                )
                let clamped = scaled.intersection(webView.bounds)
                if !clamped.isNull && clamped.width >= 64 && clamped.height >= 36 {
                    configSnapshot.rect = clamped
                } else {
                    configSnapshot.rect = webView.bounds
                }
            } else {
                configSnapshot.rect = webView.bounds
            }
            configSnapshot.snapshotWidth = NSNumber(value: WebHistoryThumbnailValidator.defaultMaxWidth)
            configSnapshot.afterScreenUpdates = false

            let snapshotImage: NSImage? = await withCheckedContinuation { continuation in
                webView.takeSnapshot(with: configSnapshot) { image, _ in
                    continuation.resume(returning: image)
                }
            }
            guard let snapshotImage else { return }
            var proposedRect = CGRect(origin: .zero, size: snapshotImage.size)
            guard let cgImage = snapshotImage.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
                return
            }
            let png = await Task.detached(priority: .utility) { () -> Data? in
                guard WebHistoryThumbnailValidator.isUsableThumbnail(cgImage) else {
                    return nil
                }
                return WebHistoryThumbnailValidator.encodeResizedPNG(cgImage)
            }.value
            if let png {
                self.watchHistoryStore.saveThumbnailPNG(
                    png,
                    forEntryID: entryID,
                    localPath: nil,
                    coverAspect: aspect.rawValue,
                    coverProvenance: "snapshot"
                )
            }
        }
    }

    static func thumbnailBounds(for aspect: WebChannelCoverAspect) -> (width: Int, height: Int) {
        switch aspect {
        case .landscape:
            return (WebHistoryThumbnailValidator.defaultMaxWidth, WebHistoryThumbnailValidator.defaultMaxHeight)
        case .poster:
            return (400, 600)
        case .square:
            return (480, 480)
        }
    }

    public func resumeHistoryEntry(_ entry: WatchHistoryEntry) {
        switch entry.sourceKind {
        case .webChannel:
            guard isChannelVisible(entry.sourcePluginID) else { return }
            guard let url = WebChannelNavigationPolicy.validatedHTTPSURL(entry.resumeTarget) else { return }
            let targetLower = entry.sourcePluginID.lowercased()
            if let channel = visibleWebChannels.first(where: {
                $0.id.lowercased() == targetLower || $0.descriptor.id.lowercased() == targetLower
            }) {
                selectWebChannel(pluginID: channel.id)
                _ = webChannelPool.openURL(url, for: channel.descriptor)
            } else {
                NSWorkspace.shared.open(url)
            }
        case .url:
            let startAt = entry.isCompleted ? nil : entry.positionSeconds
            resolveURLTask?.cancel()
            resolveURLTask = Task { @MainActor [weak self] in
                await self?.openRemoteURL(entry.resumeTarget, closeSheetOnSuccess: false, startAt: startAt)
            }
        case .local, .tubeWall:
            if entry.isLocalFile {
                guard FileManager.default.fileExists(atPath: entry.resumeTarget) else {
                    missingFileEntry = entry
                    missingFileName = URL(fileURLWithPath: entry.resumeTarget).lastPathComponent
                    statusMessage = ScenaLocalized.alertFileNotFoundTitle(URL(fileURLWithPath: entry.resumeTarget).lastPathComponent)
                    return
                }
                cancelPendingURLResolution()
                let url = URL(fileURLWithPath: entry.resumeTarget)
                let startAt = entry.isCompleted ? nil : entry.positionSeconds
                session.open(url: url, autoPlay: true, startAt: startAt)
                beginLocalPlaybackMeta(for: url, sourceKind: entry.sourceKind, sourcePluginID: entry.sourcePluginID)
                workspaceMode = .cinema
                selectedSidebarID = Self.nowPlayingSidebarID
                hudVisible = true
            } else {
                resolveURLTask?.cancel()
                resolveURLTask = Task { @MainActor [weak self] in
                    await self?.openRemoteURL(entry.resumeTarget, closeSheetOnSuccess: false, startAt: entry.positionSeconds)
                }
            }
        }
    }

    public func addHiddenHistoryFolder(_ folderPath: String) {
        let purgedIDs = watchHistoryStore.addHiddenFolder(folderPath)
        for id in purgedIDs {
            clearHistoryAttemptCache(forEntryID: id)
        }
    }

    public func hideFolderFromHistory(for entry: WatchHistoryEntry) {
        guard entry.isLocalFile else { return }
        let folderPath = URL(fileURLWithPath: entry.resumeTarget).deletingLastPathComponent().path
        addHiddenHistoryFolder(folderPath)
        libraryPlugin.store.refreshHiddenPrivacy()
        tubeWallPlugin.controller.refreshSources()
    }

    public func openLocalVideoInVideoWall(_ url: URL) {
        guard pluginManager.isEnabled(TubeWallPlugin.pluginID) else { return }
        selectTubeWall()
        tubeWallPlugin.controller.enqueueLocalVideoAndFocus(url)
    }

    public func sendActiveWebChannelToVideoWall() {
        guard let descriptor = activeWebChannelDescriptor,
              let url = activeWebChannelState?.currentURL ?? descriptor.effectiveHomeURL(selectedRegionID: activeWebChannelState?.activeRegionID),
              pluginManager.isEnabled(TubeWallPlugin.pluginID) else {
            return
        }
        selectTubeWall()
        tubeWallPlugin.controller.submitStreamURL(url.absoluteString)
    }

    public func revealHistoryEntryInFinder(_ entry: WatchHistoryEntry) {
        guard entry.isLocalFile else { return }
        let url = URL(fileURLWithPath: entry.resumeTarget)
        guard FileManager.default.fileExists(atPath: url.path) else {
            missingFileEntry = entry
            missingFileName = url.lastPathComponent
            statusMessage = ScenaLocalized.alertFileNotFoundTitle(url.lastPathComponent)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @ObservationIgnored var openPanelPresenter: (@MainActor (
        _ panel: NSOpenPanel,
        _ completion: @escaping @MainActor (NSApplication.ModalResponse, [URL]) -> Void
    ) -> Void)?

    @MainActor
    func presentOpenPanel(
        _ panel: NSOpenPanel,
        lockKey: String,
        completion: @escaping @MainActor (NSApplication.ModalResponse, [URL]) -> Void
    ) {
        // Lock HUD synchronously before dispatching onto the next main-queue turn so
        // Lights-Down auto-hide cannot race with SwiftUI Menu / NSMenu dismissal.
        setHUDInteractionLocked(true, for: lockKey)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let finish: @MainActor (NSApplication.ModalResponse, [URL]) -> Void = { [weak self] response, urls in
                self?.setHUDInteractionLocked(false, for: lockKey)
                completion(response, urls)
            }
            if let presenter = self.openPanelPresenter {
                presenter(panel, finish)
                return
            }
            NSApp?.activate(ignoringOtherApps: true)
            if let hostWindow = NSApp?.keyWindow ?? NSApp?.mainWindow,
               hostWindow.attachedSheet == nil {
                panel.beginSheetModal(for: hostWindow) { response in
                    let urls = panel.urls
                    Task { @MainActor in
                        finish(response, urls)
                    }
                }
            } else {
                let response = panel.runModal()
                finish(response, panel.urls)
            }
        }
    }

    public func promptAddHiddenFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = ScenaLocalized.panelHideFolder
        panel.message = ScenaLocalized.panelHideFolderMessage
        presentOpenPanel(panel, lockKey: "open-panel-hidden-folder") { [weak self] response, urls in
            guard response == .OK, let url = urls.first, let self else { return }
            self.addHiddenHistoryFolder(url.path)
            self.libraryPlugin.store.refreshHiddenPrivacy()
            self.tubeWallPlugin.controller.refreshSources()
        }
    }

    public func locateMissingHistoryEntry(_ entry: WatchHistoryEntry) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = Self.supportedOpenContentTypes()
        panel.prompt = ScenaLocalized.panelLocate
        presentOpenPanel(panel, lockKey: "open-panel-locate-missing") { [weak self] response, urls in
            guard response == .OK, let url = urls.first, let self else { return }
            self.removeHistoryEntry(id: entry.id)
            self.openURL(url)
        }
    }

    static func supportedOpenContentTypes() -> [UTType] {
        var types: [UTType] = [.movie, .audiovisualContent, .audio, .mpeg4Movie, .quickTimeMovie, .mp3, .mpeg4Audio, .wav, .aiff]
        for ext in ["flac", "m4b", "caf", "alac", "mkv", "webm", "avi", "flv", "wmv", "ogv", "m2ts", "ts"] {
            if let utType = UTType(filenameExtension: ext), !types.contains(utType) {
                types.append(utType)
            }
        }
        return types
    }

    public static func supportedSubtitleContentTypes() -> [UTType] {
        var types: [UTType] = []
        var seen = Set<String>()
        func appendUnique(_ type: UTType) {
            if seen.insert(type.identifier).inserted {
                types.append(type)
            }
        }
        for ext in ["srt", "vtt", "ass", "ssa"] {
            for utType in UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: nil) {
                appendUnique(utType)
            }
            if let fallback = UTType(filenameExtension: ext) {
                appendUnique(fallback)
            }
        }
        return types
    }

    public func promptOpenFile() {
        let panel = NSOpenPanel()
        let inTubeWall = (workspaceMode == .stage(pluginID: TubeWallPlugin.pluginID))
        panel.canChooseFiles = true
        panel.canChooseDirectories = inTubeWall
        panel.allowsMultipleSelection = !inTubeWall
        panel.allowedContentTypes = Self.supportedOpenContentTypes()
        panel.prompt = ScenaLocalized.actionOpen
        presentOpenPanel(panel, lockKey: "open-panel-file") { [weak self] response, urls in
            guard response == .OK, let self else { return }
            if inTubeWall, let first = urls.first {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir) && isDir.boolValue {
                    Task { @MainActor [weak self] in
                        await self?.tubeWallPlugin.controller.addManualFolderAsync(first)
                    }
                    return
                }
            }
            self.openDroppedURLs(urls)
        }
    }

    public func openDroppedURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var mediaFiles: [URL] = []
        var subtitles: [URL] = []
        var folders: [URL] = []
        var remotes: [URL] = []
        for url in urls {
            if url.scheme?.lowercased() == "scena" {
                _ = handleDeepLink(url)
                continue
            }
            if !url.isFileURL {
                if let remote = ExternalStdioPlugin.validatedHTTPURL(url.absoluteString) {
                    remotes.append(remote)
                }
                continue
            }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                folders.append(url)
            } else if SubtitleFormat.isSubtitleFile(url) {
                subtitles.append(url)
            } else {
                mediaFiles.append(url)
            }
        }

        if let folder = folders.first, mediaFiles.isEmpty && remotes.isEmpty {
            openURL(folder)
        } else if !mediaFiles.isEmpty || !remotes.isEmpty {
            let existing = mediaFiles.filter { FileManager.default.fileExists(atPath: $0.path) }
            if !mediaFiles.isEmpty && existing.isEmpty && remotes.isEmpty {
                missingFileEntry = nil
                missingFileName = mediaFiles.first?.lastPathComponent
                return
            }
            let sorted = existing.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            let combinedQueue = sorted + remotes
            if combinedQueue.count > 1 {
                cancelPendingURLResolution()
                if let firstLocal = sorted.first {
                    session.queue.setExplicitItems(combinedQueue, startAt: 0, hiddenFolderPaths: watchHistoryStore.hiddenFolderPaths)
                    session.open(url: firstLocal, autoPlay: true, preserveExplicitQueue: true)
                    beginLocalPlaybackMeta(for: firstLocal)
                    workspaceMode = .cinema
                    selectedSidebarID = Self.nowPlayingSidebarID
                    hudVisible = true
                } else if let firstRemote = remotes.first {
                    // Defer replacing the active queue until remote validation/resolution succeeds.
                    resolveURLTask = Task { @MainActor [weak self] in
                        await self?.openRemoteURL(
                            firstRemote.absoluteString,
                            closeSheetOnSuccess: true,
                            revealSheetOnError: true,
                            preserveExplicitQueue: true,
                            pendingExplicitQueue: combinedQueue
                        )
                    }
                }
            } else if let firstLocal = sorted.first {
                openURL(firstLocal)
            } else if let remote = remotes.first {
                resolveURLTask?.cancel()
                resolveURLTask = Task { @MainActor [weak self] in
                    await self?.openRemoteURL(remote.absoluteString, closeSheetOnSuccess: true, revealSheetOnError: true)
                }
            }
        }
        for sub in subtitles {
            loadSubtitle(url: sub)
        }
    }

    @discardableResult
    public func handleDeepLink(_ url: URL) -> Bool {
        let parsed: [String: Any]
        if let bridge = ScenaCoreBridge.shared,
           let res = try? bridge.dispatch(
               op: "deeplink.parse",
               payload: ["raw": url.absoluteString, "tabLayout": "apple"]
           ) {
            parsed = res
        } else {
            return false
        }
        guard (parsed["valid"] as? Bool) == true,
              let routeID = (parsed["rawRoute"] as? String)?.lowercased(),
              !routeID.isEmpty else {
            return false
        }

        switch routeID {
        case "main-shell", "library":
            guard pluginManager.isEnabled(LibraryPlugin.pluginID) else { return false }
            workspaceMode = .library
            selectedSidebarID = LibraryPlugin.allVideosSidebarID
            return true
        case "library-detail-sheet":
            guard pluginManager.isEnabled(LibraryPlugin.pluginID),
                  !libraryPlugin.store.folderURLs.isEmpty
            else { return false }
            if let first = libraryPlugin.store.visibleItems.first {
                workspaceMode = .library
                selectedSidebarID = LibraryPlugin.allVideosSidebarID
                libraryPlugin.store.pendingDeepLinkSheet = nil
                libraryPlugin.store.activeFixMatchItemID = nil
                libraryPlugin.store.activeDetailItemID = first.id
                return true
            }
            guard libraryPlugin.store.isScanning else { return false }
            workspaceMode = .library
            selectedSidebarID = LibraryPlugin.allVideosSidebarID
            libraryPlugin.store.activeFixMatchItemID = nil
            libraryPlugin.store.pendingDeepLinkSheet = .detail
            return true
        case "fix-match-sheet":
            guard pluginManager.isEnabled(LibraryPlugin.pluginID),
                  !libraryPlugin.store.folderURLs.isEmpty
            else { return false }
            if let first = libraryPlugin.store.visibleItems.first {
                workspaceMode = .library
                selectedSidebarID = LibraryPlugin.allVideosSidebarID
                libraryPlugin.store.pendingDeepLinkSheet = nil
                libraryPlugin.store.activeDetailItemID = nil
                libraryPlugin.store.activeFixMatchItemID = first.id
                return true
            }
            guard libraryPlugin.store.isScanning else { return false }
            workspaceMode = .library
            selectedSidebarID = LibraryPlugin.allVideosSidebarID
            libraryPlugin.store.activeDetailItemID = nil
            libraryPlugin.store.pendingDeepLinkSheet = .fixMatch
            return true
        case "podcasts":
            guard pluginManager.isEnabled(PodcastsPlugin.pluginID) else { return false }
            workspaceMode = .stage(pluginID: PodcastsPlugin.pluginID)
            selectedSidebarID = PodcastsPlugin.stageSidebarID
            return true
        case "add-podcast-feed-sheet":
            guard pluginManager.isEnabled(PodcastsPlugin.pluginID) else { return false }
            workspaceMode = .stage(pluginID: PodcastsPlugin.pluginID)
            selectedSidebarID = PodcastsPlugin.stageSidebarID
            isPodcastAddFeedSheetPresented = true
            return true
        case "tubewall":
            guard pluginManager.isEnabled(TubeWallPlugin.pluginID) else { return false }
            workspaceMode = .stage(pluginID: TubeWallPlugin.pluginID)
            selectedSidebarID = TubeWallPlugin.stageSidebarID
            return true
        case "wall-shortcuts":
            guard pluginManager.isEnabled(TubeWallPlugin.pluginID) else { return false }
            workspaceMode = .stage(pluginID: TubeWallPlugin.pluginID)
            selectedSidebarID = TubeWallPlugin.stageSidebarID
            tubeWallPlugin.controller.isShortcutsPopoverPresented = true
            return true
        case "wall-stream-url-sheet":
            guard pluginManager.isEnabled(TubeWallPlugin.pluginID) else { return false }
            workspaceMode = .stage(pluginID: TubeWallPlugin.pluginID)
            selectedSidebarID = TubeWallPlugin.stageSidebarID
            tubeWallPlugin.controller.isStreamSheetPresented = true
            return true
        case "open-url-sheet":
            workspaceMode = .library
            selectedSidebarID = LibraryPlugin.allVideosSidebarID
            promptOpenURL()
            return true
        case "settings-tab-1":
            selectedSettingsTab = .general
            shouldOpenSettingsOnLaunch = true
            return true
        case "settings-tab-2":
            selectedSettingsTab = .playback
            shouldOpenSettingsOnLaunch = true
            return true
        case "settings-tab-3":
            selectedSettingsTab = .channels
            shouldOpenSettingsOnLaunch = true
            return true
        case "settings-tab-channels":
            selectedSettingsTab = .channels
            shouldOpenSettingsOnLaunch = true
            return true
        case "settings-tab-plugins", "settings-tab-5":
            selectedSettingsTab = .plugins
            shouldOpenSettingsOnLaunch = true
            return true
        case "add-web-channel-sheet":
            selectedSettingsTab = .channels
            configuringWebChannelDescriptor = nil
            isAddWebChannelSheetPresented = true
            shouldOpenSettingsOnLaunch = true
            return true
        case "channel-configuration-sheet":
            guard !(isAddWebChannelSheetPresented && addWebChannelSheetHasDraft),
                  let firstChannel = webChannelsPlugin.catalogStore.orderedChannels.first?.descriptor else {
                return false
            }
            selectedSettingsTab = .channels
            isAddWebChannelSheetPresented = false
            configuringWebChannelDescriptor = firstChannel
            shouldOpenSettingsOnLaunch = true
            return true
        case "settings-tab-4":
            selectedSettingsTab = .videoWall
            shouldOpenSettingsOnLaunch = true
            return true
        case "settings-tab-ratings", "settings-tab-6":
            selectedSettingsTab = .ratings
            shouldOpenSettingsOnLaunch = true
            return true
        case "rename-collection-sheet":
            guard pluginManager.isEnabled(TubeWallPlugin.pluginID),
                  tubeWallPlugin.controller.pendingRenameCollection == nil,
                  let firstCollection = tubeWallPlugin.controller.knownCollections.first
            else { return false }
            selectedSettingsTab = .videoWall
            tubeWallPlugin.controller.pendingRenameCollection = firstCollection
            shouldOpenSettingsOnLaunch = true
            return true
        default:
            return false
        }
    }

    public func promptOpenURL(prefill: String = "") {
        openURLError = nil
        if !prefill.isEmpty {
            openURLDraft = prefill
        }
        isOpenURLSheetPresented = true
    }

    func cancelPendingURLResolution() {
        resolveURLTask?.cancel()
        resolveURLTask = nil
        resolveURLToken = nil
        isResolvingURL = false
        openURLError = nil
    }

    public func cancelOpenURLResolution() {
        cancelPendingURLResolution()
        isOpenURLSheetPresented = false
    }

    public func submitOpenURL(_ raw: String) {
        resolveURLTask?.cancel()
        resolveURLTask = Task { @MainActor [weak self] in
            await self?.openRemoteURL(raw, closeSheetOnSuccess: true)
        }
    }

    public func openRemoteURL(
        _ raw: String,
        closeSheetOnSuccess: Bool = true,
        startAt: Double? = nil,
        revealSheetOnError: Bool = false,
        preserveExplicitQueue: Bool = false,
        pendingExplicitQueue: [URL]? = nil
    ) async {
        let token = UUID()
        resolveURLToken = token
        defer {
            if resolveURLToken == token {
                isResolvingURL = false
                resolveURLTask = nil
                resolveURLToken = nil
            }
        }

        guard let url = ExternalStdioPlugin.validatedHTTPURL(raw) else {
            let message = "Enter a valid http:// or https:// URL."
            openURLError = message
            isResolvingURL = false
            if revealSheetOnError {
                isOpenURLSheetPresented = true
                showOSD(systemImage: "exclamationmark.triangle", text: message)
            } else if !closeSheetOnSuccess {
                session.engineDidEncounterError(message)
            }
            return
        }

        openURLDraft = url.absoluteString
        openURLError = nil
        isResolvingURL = true

        if XiaoyuzhouEpisodeResolver.episodeID(from: url) != nil {
            do {
                if let episode = try await XiaoyuzhouEpisodeResolver.resolve(url) {
                    guard !Task.isCancelled, resolveURLToken == token else { return }
                    if let pendingExplicitQueue, pendingExplicitQueue.count > 1 {
                        session.queue.setExplicitItems(pendingExplicitQueue, startAt: 0, hiddenFolderPaths: watchHistoryStore.hiddenFolderPaths)
                    }
                    session.open(
                        url: episode.audioURL,
                        autoPlay: true,
                        startAt: startAt,
                        displayTitle: episode.title,
                        preserveExplicitQueue: preserveExplicitQueue || (pendingExplicitQueue != nil)
                    )
                    beginRemotePlaybackMeta(
                        originalURL: url,
                        title: episode.title,
                        duration: nil,
                        thumbnailURL: episode.artworkURL?.absoluteString,
                        sourcePluginID: XiaoyuzhouEpisodeResolver.sourceID
                    )
                    workspaceMode = .cinema
                    selectedSidebarID = Self.nowPlayingSidebarID
                    hudVisible = true
                    statusMessage = episode.title ?? "Xiaoyuzhou"
                    if closeSheetOnSuccess {
                        isOpenURLSheetPresented = false
                    }
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, resolveURLToken == token else { return }
                openURLError = error.localizedDescription
                if revealSheetOnError {
                    isOpenURLSheetPresented = true
                    showOSD(systemImage: "exclamationmark.triangle", text: error.localizedDescription)
                } else if !closeSheetOnSuccess {
                    session.engineDidEncounterError(error.localizedDescription)
                }
                return
            }
        }

        if !pluginManager.urlResolverPlugins.isEmpty {
            do {
                if let resolvedOutcome = try await pluginManager.resolveURL(url, maxHeight: 1080) {
                    guard !Task.isCancelled, resolveURLToken == token else { return }
                    guard let streamURL = ExternalStdioPlugin.validatedHTTPURL(resolvedOutcome.resolved.streamURL) else {
                        let message = "Resolver returned an invalid stream URL."
                        openURLError = message
                        if revealSheetOnError {
                            isOpenURLSheetPresented = true
                            showOSD(systemImage: "exclamationmark.triangle", text: message)
                        } else if !closeSheetOnSuccess {
                            session.engineDidEncounterError(message)
                        }
                        return
                    }
                    if let pendingExplicitQueue, pendingExplicitQueue.count > 1 {
                        session.queue.setExplicitItems(pendingExplicitQueue, startAt: 0, hiddenFolderPaths: watchHistoryStore.hiddenFolderPaths)
                    }
                    session.open(
                        url: streamURL,
                        autoPlay: true,
                        startAt: startAt,
                        displayTitle: resolvedOutcome.resolved.title,
                        httpHeaders: resolvedOutcome.resolved.httpHeaders,
                        preserveExplicitQueue: preserveExplicitQueue || (pendingExplicitQueue != nil)
                    )
                    beginRemotePlaybackMeta(
                        originalURL: url,
                        title: resolvedOutcome.resolved.title,
                        duration: resolvedOutcome.resolved.duration,
                        thumbnailURL: resolvedOutcome.resolved.thumbnailURL,
                        sourcePluginID: resolvedOutcome.plugin.manifest.id
                    )
                    workspaceMode = .cinema
                    selectedSidebarID = Self.nowPlayingSidebarID
                    hudVisible = true
                    statusMessage = "Resolved via \(resolvedOutcome.plugin.manifest.name)"
                    if closeSheetOnSuccess {
                        isOpenURLSheetPresented = false
                    }
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, resolveURLToken == token else { return }
                openURLError = error.localizedDescription
                if revealSheetOnError {
                    isOpenURLSheetPresented = true
                    showOSD(systemImage: "exclamationmark.triangle", text: error.localizedDescription)
                } else if !closeSheetOnSuccess {
                    session.engineDidEncounterError(error.localizedDescription)
                }
                return
            }
        }

        guard !Task.isCancelled, resolveURLToken == token else { return }
        if let pendingExplicitQueue, pendingExplicitQueue.count > 1 {
            session.queue.setExplicitItems(pendingExplicitQueue, startAt: 0, hiddenFolderPaths: watchHistoryStore.hiddenFolderPaths)
        }
        session.open(url: url, autoPlay: true, startAt: startAt, preserveExplicitQueue: preserveExplicitQueue || (pendingExplicitQueue != nil))
        beginRemotePlaybackMeta(
            originalURL: url,
            title: nil,
            duration: nil,
            thumbnailURL: nil,
            sourcePluginID: "core.url"
        )
        workspaceMode = .cinema
        selectedSidebarID = Self.nowPlayingSidebarID
        hudVisible = true
        if closeSheetOnSuccess {
            isOpenURLSheetPresented = false
        }
    }

    public func openURL(_ url: URL, autoPlay: Bool = true) {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            if pluginManager.isEnabled(LibraryPlugin.pluginID) {
                libraryPlugin.store.addFolder(url)
                workspaceMode = .library
                selectedSidebarID = LibraryPlugin.sourceSidebarID(for: url.path)
            }
            return
        }
        if SubtitleFormat.isSubtitleFile(url) {
            loadSubtitle(url: url)
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            missingFileEntry = nil
            missingFileName = url.lastPathComponent
            statusMessage = ScenaLocalized.alertFileNotFoundTitle(url.lastPathComponent)
            return
        }
        cancelPendingURLResolution()
        session.open(url: url, autoPlay: autoPlay)
        beginLocalPlaybackMeta(for: url)
        workspaceMode = .cinema
        selectedSidebarID = Self.nowPlayingSidebarID
        hudVisible = true
    }

    public func loadSubtitle(url: URL) {
        do {
            let track = try session.loadExternalSubtitle(url: url)
            showOSD(systemImage: "captions.bubble.fill", text: "\(ScenaLocalized.subtitleLoaded): \(track.displayName)")
            statusMessage = "\(ScenaLocalized.subtitleLoaded): \(track.displayName)"
        } catch {
            let message = error.localizedDescription
            session.engineDidEncounterError(message)
            statusMessage = message
        }
    }

    public func promptLoadSubtitle() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let currentURL = session.currentURL, currentURL.isFileURL {
            panel.directoryURL = currentURL.deletingLastPathComponent()
        }
        let types = Self.supportedSubtitleContentTypes()
        if !types.isEmpty {
            panel.allowedContentTypes = types
        }
        panel.prompt = ScenaLocalized.panelLoad
        panel.message = ScenaLocalized.panelLoadSubtitleMessage
        presentOpenPanel(panel, lockKey: "open-panel-subtitle") { [weak self] response, urls in
            guard response == .OK, let url = urls.first else { return }
            self?.loadSubtitle(url: url)
        }
    }

    public func retryCurrentMedia() {
        guard let url = session.currentURL else { return }
        let resumeAt = session.currentTime > 1 ? session.currentTime : nil
        if url.isFileURL {
            session.open(url: url, autoPlay: true, startAt: resumeAt)
        } else {
            let retryTarget: String
            if let original = activePlaybackMeta?.resumeTarget,
               ExternalStdioPlugin.validatedHTTPURL(original) != nil {
                retryTarget = original
            } else {
                retryTarget = url.absoluteString
            }
            resolveURLTask?.cancel()
            resolveURLTask = Task { @MainActor [weak self] in
                await self?.openRemoteURL(retryTarget, closeSheetOnSuccess: false, startAt: resumeAt)
            }
        }
    }

    public func openCurrentMediaInDefaultApp() {
        guard let url = session.currentURL else { return }
        if url.isFileURL {
            NSWorkspace.shared.open(url)
        } else if let remote = ExternalStdioPlugin.validatedHTTPURL(url.absoluteString) {
            NSWorkspace.shared.open(remote)
        }
    }

    public func notifySourceStartedPlaying(_ source: AudioPlaybackSource) {
        lastActivePlaybackSource = source
        guard autoPauseAudioFocus, !isApplyingAudioFocus else { return }
        isApplyingAudioFocus = true
        defer { isApplyingAudioFocus = false }

        switch source {
        case .cinema:
            tubeWallPlugin.controller.pauseAllTiles()
            webChannelPool.pauseAllPlayback(except: nil)
        case .tubeWall:
            session.pause()
            webChannelPool.pauseAllPlayback(except: nil)
        case .webChannel(let channelID):
            session.pause()
            tubeWallPlugin.controller.pauseAllTiles()
            webChannelPool.pauseAllPlayback(except: channelID)
        }
    }

    public func showOSD(systemImage: String, text: String) {
        let message = PlaybackOSDMessage(systemImage: systemImage, text: text)
        osdMessage = message
        osdClearTask?.cancel()
        let displaySeconds = ScenaTokens.Motion.osdDisplaySeconds
        osdClearTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(displaySeconds))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.osdMessage?.id == message.id else { return }
            self.osdMessage = nil
        }
    }

    public func togglePlayPauseWithOSD() {
        guard session.currentURL != nil else { return }
        session.togglePlayPause()
        showOSD(
            systemImage: session.isPlaying ? "play.fill" : "pause.fill",
            text: session.isPlaying ? ScenaLocalized.osdPlay : ScenaLocalized.osdPause
        )
    }

    public func skipWithOSD(by delta: Double) {
        guard session.currentURL != nil else { return }
        session.skip(by: delta)
        let label = delta < 0 ? "\(Int(delta))s" : "+\(Int(delta))s"
        showOSD(systemImage: delta < 0 ? "gobackward.10" : "goforward.10", text: label)
    }

    public func adjustVolumeWithOSD(by delta: Double) {
        session.setVolume(session.volume + delta)
        let percent = Int((session.volume * 100).rounded())
        let symbol = (session.isMuted || percent == 0) ? "speaker.slash.fill" : "speaker.wave.2.fill"
        showOSD(systemImage: symbol, text: ScenaLocalized.osdVolume(percent))
    }

    public func toggleMuteWithOSD() {
        session.toggleMute()
        showOSD(
            systemImage: session.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
            text: session.isMuted ? ScenaLocalized.osdMuted : ScenaLocalized.osdUnmuted
        )
    }

    public func adjustSpeedWithOSD(by delta: Double) {
        let stepped = ((session.rate + delta) * 4).rounded() / 4
        session.setRate(stepped)
        showOSD(systemImage: "speedometer", text: PlaybackRatePreset.label(for: session.rate))
    }

    public func stepFrameWithOSD(by count: Int) {
        guard session.currentURL != nil else { return }
        session.stepFrame(by: count)
        showOSD(
            systemImage: count < 0 ? "backward.frame.fill" : "forward.frame.fill",
            text: count < 0 ? ScenaLocalized.osdFrameStepBack : ScenaLocalized.osdFrameStepForward
        )
    }

    public func seekFractionWithOSD(_ fraction: Double) {
        guard session.currentURL != nil, session.duration > 0 else { return }
        let clamped = max(0, min(1, fraction))
        session.seek(to: session.duration * clamped)
        showOSD(systemImage: "clock.fill", text: "\(Int((clamped * 100).rounded()))%")
    }

    public func toggleSubtitlesWithOSD() {
        let next = session.toggleSubtitles()
        switch next {
        case .off:
            if session.hasAnySubtitles {
                showOSD(systemImage: "captions.bubble", text: ScenaLocalized.osdSubtitlesOff)
            } else {
                showOSD(systemImage: "captions.bubble", text: ScenaLocalized.osdNoSubtitle)
            }
        case .embedded, .external:
            let label = session.activeSubtitleDisplayName ?? ScenaLocalized.osdSubtitlesOn
            showOSD(systemImage: "captions.bubble.fill", text: label)
        }
    }

    public func adjustSubtitleOffsetWithOSD(by delta: Double) {
        session.adjustSubtitleOffset(by: delta)
        showOSD(
            systemImage: "captions.bubble.fill",
            text: "\(ScenaLocalized.subtitleOffsetLabel) \(session.formattedSubtitleOffset)"
        )
    }

    private static func defaultSubtitleAppearanceFromContracts() -> SubtitleAppearance {
        SubtitleAppearance(
            fontSize: ScenaTokens.Defaults.subtitleFontSize,
            fontFamily: SubtitleFontFamily(rawValue: ScenaTokens.Defaults.subtitleFontFamily) ?? .system,
            fontWeight: SubtitleFontWeight(rawValue: ScenaTokens.Defaults.subtitleFontWeight) ?? .semibold,
            textColor: SubtitleTextColor(rawValue: ScenaTokens.Defaults.subtitleTextColor) ?? .white,
            backdropStyle: SubtitleBackdropStyle(rawValue: ScenaTokens.Defaults.subtitleBackdropStyle) ?? .cinemaShadow,
            verticalPosition: SubtitleVerticalPosition(rawValue: ScenaTokens.Defaults.subtitleVerticalPosition) ?? .bottom,
            verticalMarginPercent: ScenaTokens.Defaults.subtitleVerticalMarginPercent
        )
    }

    private static func loadSubtitleAppearance(from defaults: UserDefaults) -> SubtitleAppearance {
        guard let data = defaults.data(forKey: subtitleAppearanceDefaultsKey),
              let decoded = try? JSONDecoder().decode(SubtitleAppearance.self, from: data) else {
            return defaultSubtitleAppearanceFromContracts()
        }
        return decoded
    }

    private func persistSubtitleAppearance() {
        if let data = try? JSONEncoder().encode(subtitleAppearance) {
            userDefaults.set(data, forKey: Self.subtitleAppearanceDefaultsKey)
        }
    }

    public func adjustSubtitleFontSize(by delta: Double) {
        let updated = SubtitleAppearance.clampFontSize(subtitleAppearance.fontSize + delta)
        subtitleAppearance.fontSize = updated
        showOSD(
            systemImage: "textformat.size",
            text: "\(ScenaLocalized.osdSubtitleSizePrefix): \(Int(updated))pt"
        )
    }

    public func resetSubtitleFontSize() {
        let target = Self.defaultSubtitleAppearanceFromContracts().fontSize
        subtitleAppearance.fontSize = target
        showOSD(
            systemImage: "textformat.size",
            text: "\(ScenaLocalized.osdSubtitleSizePrefix): \(Int(target))pt"
        )
    }

    public func resetSubtitleAppearance() {
        subtitleAppearance = Self.defaultSubtitleAppearanceFromContracts()
        showOSD(
            systemImage: "captions.bubble",
            text: ScenaLocalized.osdSubtitleStyleReset
        )
    }

    public func resetSubtitleOffsetWithOSD() {
        session.resetSubtitleOffset()
        showOSD(systemImage: "captions.bubble.fill", text: "\(ScenaLocalized.subtitleOffsetLabel) 0.0s")
    }

    public func adjustSecondarySubtitleOffsetWithOSD(by delta: Double) {
        session.adjustSecondarySubtitleOffset(by: delta)
        showOSD(
            systemImage: "captions.bubble.fill",
            text: "\(ScenaLocalized.subtitleSecondaryOffsetLabel) \(session.formattedSecondarySubtitleOffset)"
        )
    }

    public func resetSecondarySubtitleOffsetWithOSD() {
        session.resetSecondarySubtitleOffset()
        showOSD(
            systemImage: "captions.bubble.fill",
            text: "\(ScenaLocalized.subtitleSecondaryOffsetLabel) 0.0s"
        )
    }

    public func selectCinema() {
        guard session.currentURL != nil else { return }
        userSidebarOverride = nil
        pointerIdleSeconds = 0
        workspaceMode = .cinema
        selectedSidebarID = Self.nowPlayingSidebarID
    }

    public func handleSidebarSelection(_ newID: String?) {
        guard let newID else { return }
        if newID == Self.nowPlayingSidebarID {
            selectCinema()
            return
        }
        if newID == Self.recentlyWatchedSidebarID {
            userSidebarOverride = nil
            pointerIdleSeconds = 0
            workspaceMode = .recentlyWatched
            selectedSidebarID = newID
            return
        }
        if let channel = webChannelsPlugin.channel(forSidebarItemID: newID) {
            guard isWebChannelsMasterEnabled, isChannelVisible(channel.id) else { return }
            userSidebarOverride = nil
            pointerAtTopEdge = false
            pointerIdleSeconds = 0
            workspaceMode = .webChannel(pluginID: channel.id)
            selectedSidebarID = newID
            return
        }
        if let stagePlugin = pluginManager.workspaceStagePlugin(forSidebarItemID: newID) {
            userSidebarOverride = nil
            pointerIdleSeconds = 0
            workspaceMode = .stage(pluginID: stagePlugin.manifest.id)
            selectedSidebarID = newID
            pluginManager.sidebarItem(id: newID)?.onSelect()
            return
        }
        if let item = pluginManager.sidebarItem(id: newID), !item.isAction {
            userSidebarOverride = nil
            pointerIdleSeconds = 0
            workspaceMode = .library
            selectedSidebarID = newID
            item.onSelect()
        }
    }

    public func toggleSidebar() {
        let nextVisible = !theaterChromeOutput.effectiveSidebarVisible
        if nextVisible {
            pointerIdleSeconds = 0
            if theaterRoute == .webChannel {
                pointerAtTopEdge = false
            }
        }
        if theaterRoute == .cinema {
            userSidebarOverride = nextVisible
        } else {
            sidebarOpen = nextVisible
            userSidebarOverride = nil
        }
    }

    public func syncSidebarVisibilityFromUser(_ visible: Bool) {
        if theaterRoute == .cinema {
            userSidebarOverride = visible
        } else {
            sidebarOpen = visible
            userSidebarOverride = nil
        }
    }

    public func updatePointerState(atTopEdge: Bool, idleSeconds: Double) {
        let playbackNow = isActiveRoutePlaying && theaterRoute != .webChannel
        if playbackNow != previousPlaybackActive {
            previousPlaybackActive = playbackNow
        }
        if pointerAtTopEdge != atTopEdge {
            pointerAtTopEdge = atTopEdge
        }
        if pointerIdleSeconds != idleSeconds {
            pointerIdleSeconds = idleSeconds
        }
    }

    public func shutdown() {
        isShutdown = true
        sleepTimer.cancel(restoreVolumeIfFading: true)
        audioRouteMonitor.stop()
        audioOutputDeviceManager.stop()
        powerAssertionController.release()
        nowPlayingController.teardown()
        watchHistoryStore.flush()
        webChannelPool.releaseAllSessions()
        podcastsPlugin.store.shutdown()
        tubeWallPlugin.deactivate()
        ChildProcessRegistry.terminateAll()
        if hasCreatedPreconnectSession {
            preconnectSession.invalidateAndCancel()
        }
    }

    public func toggleFullScreen(in window: NSWindow? = nil) {
        if let handler = fullScreenToggleHandler {
            handler(window)
            return
        }
        let target = window ?? NSApp?.keyWindow ?? NSApp?.mainWindow
        target?.toggleFullScreen(nil)
    }

    public func selectLibrary() {
        guard pluginManager.isEnabled(LibraryPlugin.pluginID) else { return }
        userSidebarOverride = nil
        pointerIdleSeconds = 0
        libraryPlugin.store.selectedFolderPath = nil
        libraryPlugin.store.selectedFilter = .allVideos
        workspaceMode = .library
        selectedSidebarID = LibraryPlugin.allVideosSidebarID
    }

    public func selectPodcasts() {
        guard pluginManager.isEnabled(PodcastsPlugin.pluginID) else { return }
        userSidebarOverride = nil
        pointerIdleSeconds = 0
        workspaceMode = .stage(pluginID: PodcastsPlugin.pluginID)
        selectedSidebarID = PodcastsPlugin.stageSidebarID
    }

    public func playPodcastEpisode(_ episode: PodcastEpisode, show: PodcastShow, preserveExplicitQueue: Bool = false) {
        guard let playbackURL = episode.resolvedPlaybackURL else { return }
        cancelPendingURLResolution()
        notifySourceStartedPlaying(.cinema)
        if !isPlayingPodcastEpisode {
            prePodcastPlaybackRate = session.rate
        }
        isPlayingPodcastEpisode = true
        if let preferred = show.preferredPlaybackRate {
            session.setRate(preferred)
        } else if let saved = prePodcastPlaybackRate {
            session.setRate(saved)
        }
        if !preserveExplicitQueue {
            let playable = show.episodes.compactMap { ep -> (PodcastEpisode, URL)? in
                guard let url = ep.resolvedPlaybackURL else { return nil }
                return (ep, url)
            }
            let queuePairs: [(PodcastEpisode, URL)]
            if let startIdx = playable.firstIndex(where: { $0.0.id == episode.id }) {
                let subsequent = Array(playable[(startIdx + 1)...])
                let unplayedSubsequent = subsequent.filter { !$0.0.isPlayed }
                queuePairs = [playable[startIdx]] + (unplayedSubsequent.isEmpty ? subsequent : unplayedSubsequent)
            } else {
                queuePairs = [(episode, playbackURL)]
            }
            let queueItems = queuePairs.map { ep, url in
                PlaybackQueueItem(id: ep.id, url: url, title: ep.title, duration: ep.duration, isPrivate: false)
            }
            session.queue.setExplicitItems(queueItems, startAt: 0)
        }
        let startAt = (!episode.isPlayed && episode.resumeSeconds > 2) ? episode.resumeSeconds : nil
        session.open(url: playbackURL, autoPlay: true, startAt: startAt, displayTitle: episode.title, preserveExplicitQueue: true)
        if playbackURL.isFileURL {
            beginLocalPlaybackMeta(for: playbackURL, sourceKind: .local, sourcePluginID: PodcastsPlugin.pluginID)
        } else if !watchHistoryStore.isHistoryPaused {
            beginRemotePlaybackMeta(
                originalURL: playbackURL,
                title: episode.title,
                duration: episode.duration,
                thumbnailURL: episode.artworkURL ?? show.artworkURL,
                sourcePluginID: PodcastsPlugin.pluginID
            )
        }
        workspaceMode = .cinema
        selectedSidebarID = Self.nowPlayingSidebarID
        hudVisible = true
        showOSD(systemImage: "dot.radiowaves.left.and.right", text: episode.title)
    }

    public func applyVoiceClarityEQPreset() {
        session.setEQEnabled(true)
        session.selectEQPreset(.dialogue)
        showOSD(systemImage: "waveform.badge.mic", text: ScenaLocalized.podcastsVoiceClarity)
    }

    public func selectTubeWall() {
        guard pluginManager.isEnabled(TubeWallPlugin.pluginID) else { return }
        userSidebarOverride = nil
        pointerIdleSeconds = 0
        workspaceMode = .stage(pluginID: TubeWallPlugin.pluginID)
        selectedSidebarID = TubeWallPlugin.stageSidebarID
        tubeWallPlugin.controller.refreshSources()
    }

    public func selectWebChannel(pluginID: String) {
        guard isWebChannelsMasterEnabled,
              webChannelsPlugin.catalogStore.channel(id: pluginID) != nil,
              webChannelsPlugin.catalogStore.isChannelEnabled(pluginID) else { return }
        if isChannelSecret(pluginID) && !isSecretModeRevealed {
            return
        }
        userSidebarOverride = nil
        pointerAtTopEdge = false
        pointerIdleSeconds = 0
        workspaceMode = .webChannel(pluginID: pluginID)
        selectedSidebarID = PluginManager.channelSidebarID(for: pluginID)
    }

    public func isChannelSecret(_ pluginOrChannelID: String) -> Bool {
        _ = secretChannelRevision
        if webChannelPool.preferencesStore.isSecret(for: pluginOrChannelID) {
            return true
        }
        if let descID = webChannelDescriptor(for: pluginOrChannelID)?.id,
           descID != pluginOrChannelID,
           webChannelPool.preferencesStore.isSecret(for: descID) {
            return true
        }
        if let owner = webChannelsPlugin.catalogStore.channel(id: pluginOrChannelID),
           owner.id != pluginOrChannelID,
           webChannelPool.preferencesStore.isSecret(for: owner.id) {
            return true
        }
        return false
    }

    public func isChannelVisible(_ pluginOrChannelID: String) -> Bool {
        !isChannelSecret(pluginOrChannelID) || isSecretModeRevealed
    }

    public var visibleWebChannels: [DiscoveredWebChannel] {
        _ = secretChannelRevision
        _ = pluginManager.revision
        guard isWebChannelsMasterEnabled else { return [] }
        return webChannelsPlugin.enabledChannels.filter { isChannelVisible($0.id) }
    }

    public var visibleWatchHistoryEntries: [WatchHistoryEntry] {
        _ = secretChannelRevision
        return watchHistoryStore.entries.filter { entry in
            guard entry.sourceKind == .webChannel else { return true }
            return isChannelVisible(entry.sourcePluginID)
        }
    }

    @discardableResult
    public func setChannelSecret(_ isSecret: Bool, for pluginID: String) -> Bool {
        let descriptor = webChannelDescriptor(for: pluginID)
        let descriptorID = descriptor?.id
        let previousPluginSecret = webChannelPool.preferencesStore.isSecret(for: pluginID)
        let previousDescSecret = descriptorID.map { webChannelPool.preferencesStore.isSecret(for: $0) }
        guard webChannelPool.preferencesStore.setSecret(isSecret, for: pluginID) else {
            return false
        }
        if let descriptorID, descriptorID != pluginID {
            if !webChannelPool.preferencesStore.setSecret(isSecret, for: descriptorID) {
                _ = webChannelPool.preferencesStore.setSecret(previousPluginSecret, for: pluginID)
                if let previousDescSecret {
                    _ = webChannelPool.preferencesStore.setSecret(previousDescSecret, for: descriptorID)
                }
                return false
            }
        }
        secretChannelRevision += 1
        if let descriptor {
            webChannelPool.releaseSessionIfStoreChanged(for: descriptor)
        }
        if isSecret {
            clearWebChannelRatingsAndAvailability(for: pluginID)
            if let descriptorID, descriptorID != pluginID {
                clearWebChannelRatingsAndAvailability(for: descriptorID)
            }
            if !isSecretModeRevealed {
                purgeHiddenSecretState(pluginID: pluginID, descriptorID: descriptorID)
            }
        }
        return true
    }

    public func refreshLegacyChannelProfilesFlag() async {
        let explicitIsolated = Set(
            webChannelsPlugin.catalogStore.channels.compactMap { channel -> UUID? in
                guard webChannelPool.isUsingIsolatedProfile(for: channel.descriptor.id) else {
                    return nil
                }
                return channel.descriptor.isolatedDataStoreID
            }
        )
        hasLegacyChannelProfiles = await webChannelPool.hasLegacyPerChannelDataStores(knownIsolatedIDs: explicitIsolated)
    }

    public func resetSharedDefaultProfile() async {
        await webChannelPool.resetSharedDefaultProfile()
    }

    public var secretWebChannels: [DiscoveredWebChannel] {
        _ = secretChannelRevision
        return webChannelsPlugin.catalogStore.orderedChannels.filter { isChannelSecret($0.id) }
    }

    public func toggleSecretModeRevealed() {
        if isSecretModeRevealed {
            isSecretModeRevealed = false
            for channel in secretWebChannels {
                purgeHiddenSecretState(pluginID: channel.id, descriptorID: channel.descriptor.id)
            }
            navigationHistory.removeAll { isHiddenSecretWorkspaceMode($0) }
            if case .webChannel(let activeID) = workspaceMode, isChannelSecret(activeID) {
                workspaceMode = .recentlyWatched
                selectedSidebarID = Self.recentlyWatchedSidebarID
            }
            showOSD(systemImage: "lock.fill", text: ScenaLocalized.osdSecretPluginsHidden)
        } else {
            isSecretModeRevealed = true
            let secrets = secretWebChannels
            if secrets.count == 1 {
                selectWebChannel(pluginID: secrets[0].id)
            }
            showOSD(systemImage: "lock.open.fill", text: ScenaLocalized.osdSecretPluginsRevealed)
        }
    }

    private func purgeHiddenSecretState(pluginID: String, descriptorID: String?) {
        let ids = Set([pluginID, descriptorID].compactMap { $0 })
        for id in ids {
            webChannelPool.releaseSession(for: id)
            clearWebChannelRatingsAndAvailability(for: id)
        }
        for channel in webChannelsPlugin.catalogStore.channels where ids.contains(channel.id) || ids.contains(channel.descriptor.id) {
            let state = webChannelPool.state(for: channel.descriptor)
            state.nowPlayingTitle = nil
            state.nowPlayingArtist = nil
            state.nowPlayingArtworkURL = nil
            state.pageTitle = ""
            state.mediaIdentity = nil
        }
        if case .webChannel(let lastID) = lastActivePlaybackSource, ids.contains(lastID) {
            lastActivePlaybackSource = nil
        }
        navigationHistory.removeAll { mode in
            if case .webChannel(let id) = mode {
                return ids.contains(id)
            }
            return false
        }
        if case .webChannel(let activeID) = workspaceMode, ids.contains(activeID) {
            workspaceMode = .recentlyWatched
            selectedSidebarID = Self.recentlyWatchedSidebarID
        }
    }

    @discardableResult
    public func routeExternalWebChannelURL(_ url: URL, from sourceChannelID: String) -> String? {
        guard isWebChannelsMasterEnabled, url.scheme?.lowercased() == "https" else { return nil }
        var bestMatch: (channel: DiscoveredWebChannel, matchLength: Int)?
        for channel in webChannelsPlugin.enabledChannels {
            let descriptor = channel.descriptor
            guard channel.id != sourceChannelID,
                  descriptor.id != sourceChannelID else {
                continue
            }
            if isChannelSecret(channel.id) && !isSecretModeRevealed {
                continue
            }
            guard let matchedHost = descriptor.longestMatchingPrimaryLinkHost(for: url) else {
                continue
            }
            if bestMatch == nil || matchedHost.count > bestMatch!.matchLength {
                bestMatch = (channel: channel, matchLength: matchedHost.count)
            }
        }
        guard let winner = bestMatch else { return nil }
        guard webChannelPool.openURL(url, for: winner.channel.descriptor) else { return nil }
        selectWebChannel(pluginID: winner.channel.id)
        webChannelPool.showNotice(ScenaLocalized.webChannelOpenedIn(winner.channel.descriptor.name), for: winner.channel.descriptor.id)
        return winner.channel.descriptor.name
    }

    public func preconnectLastUsedWebChannel() {
        guard isWebChannelsMasterEnabled,
              let lastID = userDefaults.string(forKey: Self.lastUsedWebChannelDefaultsKey),
              webChannelsPlugin.catalogStore.isChannelEnabled(lastID),
              !isChannelSecret(lastID),
              let descriptor = webChannelDescriptor(for: lastID) else {
            return
        }
        webChannelPool.preconnect(to: descriptor)
    }

    public func preconnectNextRemoteURL(_ url: URL) {
        guard !session.queue.isCurrentSessionPrivate,
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else {
            return
        }
        let now = Date()
        if let last = preconnectHostCooldowns[host],
           now.timeIntervalSince(last) < Self.preconnectHostCooldownSeconds {
            return
        }
        preconnectHostCooldowns[host] = now

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let sharedSession = preconnectSession
        Task.detached(priority: .utility) {
            // Warms OS DNS + URLSession/AVFoundation TLS session tickets; libmpv uses FFmpeg sockets.
            if let (bytes, response) = try? await sharedSession.bytes(for: request) {
                if let http = response as? HTTPURLResponse,
                   let lenStr = http.value(forHTTPHeaderField: "Content-Length"),
                   let len = Int64(lenStr), len > 0 {
                    bytes.task.cancel()
                    return
                }
                do {
                    for try await _ in bytes {
                        bytes.task.cancel()
                        break
                    }
                } catch {
                    bytes.task.cancel()
                }
            }
        }
    }

    public func categoryForChannelSidebarID(_ sidebarID: String) -> WebChannelCategory {
        guard let channel = webChannelsPlugin.catalogStore.channels.first(where: {
            PluginManager.channelSidebarID(for: $0.id) == sidebarID
        }) else {
            return .custom
        }
        return channel.descriptor.resolvedCategory
    }

    public func isSecretChannelSidebarID(_ sidebarID: String) -> Bool {
        _ = secretChannelRevision
        guard let channel = webChannelsPlugin.catalogStore.channels.first(where: {
            PluginManager.channelSidebarID(for: $0.id) == sidebarID
        }) else {
            return false
        }
        return isChannelSecret(channel.id)
    }

    public func groupedSidebarSections() -> SidebarGroupedSections {
        let watchPlugins = pluginManager.sidebarSections
            .first(where: { $0.id == PluginManager.watchSectionID })?.items ?? []
        let channelItems = pluginManager.sidebarSections
            .first(where: { $0.id == PluginManager.streamingSectionID })?.items ?? []
        return SidebarGroupedSections(
            watchPlugins: watchPlugins,
            channelItems: channelItems,
            categoryForChannelSidebarID: { categoryForChannelSidebarID($0) },
            isSecretChannelSidebarID: { isSecretChannelSidebarID($0) },
            isSecretModeRevealed: isSecretModeRevealed
        )
    }

    public var visibleSidebarShortcuts: [SidebarShortcutTarget] {
        let ordered = groupedSidebarSections()
            .orderedShortcutEntries(recentlyEnjoyedTitle: ScenaLocalized.navRecentlyWatched)
        return Array(ordered.prefix(9)).enumerated().map { idx, entry in
            SidebarShortcutTarget(slot: idx + 1, sidebarID: entry.id, title: entry.title)
        }
    }

    public func toggleActiveSourceMute() {
        switch workspaceMode {
        case .cinema:
            toggleMuteWithOSD()
        case .stage(let pluginID) where pluginID == TubeWallPlugin.pluginID:
            tubeWallPlugin.controller.toggleGlobalMute()
        case .webChannel:
            if let id = activeWebChannelDescriptor?.id {
                webChannelPool.toggleChannelMute(for: id)
            }
        default:
            if session.isPlaying {
                toggleMuteWithOSD()
            } else if tubeWallPlugin.isAnyTilePlaying {
                tubeWallPlugin.controller.toggleGlobalMute()
            } else if let playingID = webChannelPool.playingChannelIDs.first {
                webChannelPool.toggleChannelMute(for: playingID)
            } else {
                toggleMuteWithOSD()
            }
        }
    }

    public var isActiveSourceMuted: Bool {
        switch workspaceMode {
        case .cinema:
            return session.isMuted
        case .stage(let pluginID) where pluginID == TubeWallPlugin.pluginID:
            return tubeWallPlugin.controller.globalMuted
        case .webChannel:
            if let id = activeWebChannelDescriptor?.id {
                return webChannelPool.isChannelMuted(id)
            }
            return false
        default:
            if session.isPlaying { return session.isMuted }
            if tubeWallPlugin.isAnyTilePlaying { return tubeWallPlugin.controller.globalMuted }
            if let playingID = webChannelPool.playingChannelIDs.first {
                return webChannelPool.isChannelMuted(playingID)
            }
            return session.isMuted
        }
    }

    public func playPauseActiveSource() {
        // 1. If any source is currently playing, pause THAT playing source immediately.
        if session.isPlaying {
            session.pause()
            return
        }
        if tubeWallPlugin.isAnyTilePlaying {
            tubeWallPlugin.controller.pauseAllTiles()
            return
        }
        if !webChannelPool.playingChannelIDs.isEmpty {
            webChannelPool.pauseAllPlayback(except: nil)
            return
        }

        // 2. Otherwise if viewing a WebChannel, toggle that channel.
        if case .webChannel(let pluginID) = workspaceMode {
            let channelID = activeWebChannelDescriptor?.id ?? pluginID
            webChannelPool.toggleChannelPlayPause(for: channelID)
            return
        }

        // 3. Otherwise if in Cinema (or Cinema was last active with media loaded), play Cinema.
        if workspaceMode == .cinema || (session.currentURL != nil && lastActivePlaybackSource == .cinema) {
            if session.currentURL != nil {
                session.play()
            }
            return
        }

        // 4. Otherwise if viewing Video Wall, toggle hero play/pause.
        if workspaceMode == .stage(pluginID: TubeWallPlugin.pluginID) {
            tubeWallPlugin.controller.toggleHeroPlayPause()
            return
        }

        // 5. Otherwise if a WebChannel was last active, toggle that channel.
        if case .webChannel(let lastID) = lastActivePlaybackSource, isChannelVisible(lastID) {
            webChannelPool.toggleChannelPlayPause(for: lastID)
            return
        }

        // 6. Otherwise fall back to loaded Cinema media if present.
        if session.currentURL != nil {
            session.play()
        }
    }

    public func promptAddLibraryFolder() {
        guard pluginManager.isEnabled(LibraryPlugin.pluginID) else { return }
        let beforeCount = libraryPlugin.store.folderURLs.count
        let beforeSelected = libraryPlugin.store.selectedFolderPath
        libraryPlugin.store.promptAddFolder()
        if libraryPlugin.store.folderURLs.count > beforeCount || libraryPlugin.store.selectedFolderPath != beforeSelected {
            workspaceMode = .library
            selectedSidebarID = effectiveSidebarID
        }
    }

    public func refreshLibrary() {
        guard canRefreshLibrary else { return }
        libraryPlugin.store.rescan()
    }

    public func setPluginEnabled(_ id: String, enabled: Bool) {
        if pluginManager.plugin(id: id) != nil {
            pluginManager.setPluginEnabled(id, enabled: enabled)
            reconcileWorkspaceAfterPluginChange()
            return
        }
        if webChannelsPlugin.catalogStore.channel(id: id) != nil {
            setChannelEnabled(id, enabled: enabled)
            return
        }
        pluginManager.setPluginEnabled(id, enabled: enabled)
        reconcileWorkspaceAfterPluginChange()
    }

    public func setChannelEnabled(_ id: String, enabled: Bool) {
        webChannelsPlugin.setChannelEnabled(id, enabled: enabled)
        reconcileWorkspaceAfterPluginChange()
    }

    public func webChannelDescriptor(for pluginID: String) -> WebChannelDescriptor? {
        webChannelsPlugin.catalogStore.descriptor(for: pluginID)
    }

    public func webChannelPluginDirectoryURL(for pluginID: String) -> URL? {
        webChannelsPlugin.catalogStore.directoryURL(for: pluginID)
    }

    @discardableResult
    public func addExternalWebChannel(
        name: String,
        homeURL: String,
        systemImage: String = WebChannelDescriptor.defaultSystemImage,
        allowedHosts: [String] = [],
        authHosts: [String] = [],
        historyPatterns: [String] = [],
        summary: String? = nil,
        isSecret: Bool = false
    ) throws -> DiscoveredWebChannel {
        let channel = try webChannelsPlugin.catalogStore.addChannel(
            name: name,
            homeURL: homeURL,
            systemImage: systemImage,
            allowedHosts: allowedHosts,
            authHosts: authHosts,
            historyPatterns: historyPatterns,
            summary: summary
        )
        if isSecret {
            guard setChannelSecret(true, for: channel.id) else {
                try? webChannelsPlugin.removeChannel(id: channel.id)
                throw NSError(
                    domain: "com.scenaplayer.app",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: ScenaLocalized.settingsSecretSaveFailed(name)]
                )
            }
            if !isSecretModeRevealed {
                showOSD(systemImage: "lock.fill", text: ScenaLocalized.osdSecretPluginAddedLocked)
            }
        }
        return channel
    }

    @discardableResult
    public func importChannel(from url: URL) throws -> DiscoveredWebChannel {
        try webChannelsPlugin.catalogStore.importChannel(from: url)
    }

    public func importChannelOrPlugin(from url: URL) throws -> (name: String, id: String, redirectedToChannels: Bool) {
        if WebChannelCatalogStore.isWebChannelManifestURL(url) {
            let channel = try webChannelsPlugin.catalogStore.importChannel(from: url)
            return (name: channel.name, id: channel.id, redirectedToChannels: true)
        }
        let manifest = try pluginManager.importExternalPlugin(from: url)
        webChannelsPlugin.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
            .union(pluginManager.registeredManifests.map(\.id))
        return (name: manifest.name, id: manifest.id, redirectedToChannels: false)
    }

    @discardableResult
    public func importExternalPlugin(from url: URL) throws -> PluginManifest {
        let manifest = try pluginManager.importExternalPlugin(from: url)
        webChannelsPlugin.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
            .union(pluginManager.registeredManifests.map(\.id))
        return manifest
    }

    public func removeWebChannel(id: String) throws {
        try webChannelsPlugin.removeChannel(id: id)
        reconcileWorkspaceAfterPluginChange()
    }

    public func removeExternalPlugin(id: String) throws {
        if pluginManager.plugin(id: id) != nil {
            try pluginManager.removeExternalPlugin(id: id)
            webChannelsPlugin.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
                .union(pluginManager.registeredManifests.map(\.id))
            reconcileWorkspaceAfterPluginChange()
            return
        }
        if webChannelsPlugin.catalogStore.channel(id: id) != nil {
            try webChannelsPlugin.removeChannel(id: id)
            reconcileWorkspaceAfterPluginChange()
            return
        }
        try pluginManager.removeExternalPlugin(id: id)
        reconcileWorkspaceAfterPluginChange()
    }

    public func reloadWebChannels() {
        webChannelsPlugin.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
            .union(pluginManager.registeredManifests.map(\.id))
        webChannelsPlugin.reloadChannels()
        ChannelSymbolLoader.shared.invalidateExternalSymbols()
        reconcileWorkspaceAfterPluginChange()
    }

    public func reloadExternalPlugins() {
        pluginManager.reloadExternalPlugins()
        webChannelsPlugin.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
            .union(pluginManager.registeredManifests.map(\.id))
        webChannelsPlugin.reloadChannels()
        ChannelSymbolLoader.shared.invalidateExternalSymbols()
        reconcileWorkspaceAfterPluginChange()
    }

    public func promptImportExternalPlugin(
        completion: @escaping @MainActor (Result<PluginManifest, Error>) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json, .folder]
        panel.prompt = ScenaLocalized.pluginsImportPrompt
        panel.message = ScenaLocalized.pluginsImportMessage
        presentOpenPanel(panel, lockKey: "open-panel-import-plugin") { [weak self] response, urls in
            guard response == .OK, let url = urls.first, let self else { return }
            completion(Result { try self.importExternalPlugin(from: url) })
        }
    }

    public func promptImportChannelOrPlugin(
        completion: @escaping @MainActor (Result<(name: String, id: String, redirectedToChannels: Bool), Error>) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json, .folder]
        panel.prompt = ScenaLocalized.pluginsImportPrompt
        panel.message = ScenaLocalized.pluginsImportMessage
        presentOpenPanel(panel, lockKey: "open-panel-import-plugin") { [weak self] response, urls in
            guard response == .OK, let url = urls.first, let self else { return }
            completion(Result { try self.importChannelOrPlugin(from: url) })
        }
    }

    public func promptImportChannel(
        completion: @escaping @MainActor (Result<DiscoveredWebChannel, Error>) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json, .folder]
        panel.prompt = ScenaLocalized.pluginsImportPrompt
        panel.message = ScenaLocalized.pluginsImportMessage
        presentOpenPanel(panel, lockKey: "open-panel-import-channel") { [weak self] response, urls in
            guard response == .OK, let url = urls.first, let self else { return }
            completion(Result { try self.importChannel(from: url) })
        }
    }

    private func reconcileWorkspaceAfterPluginChange() {
        isTraversingHistory = true
        defer { isTraversingHistory = false }
        if !hasMediaSourcePlugin && workspaceMode == .library {
            if let firstStage = pluginManager.workspaceStagePlugins.first {
                workspaceMode = .stage(pluginID: firstStage.manifest.id)
            } else if let firstChannel = visibleWebChannels.first {
                workspaceMode = .webChannel(pluginID: firstChannel.id)
            } else {
                workspaceMode = .cinema
            }
        }
        if case .stage(let activeID) = workspaceMode,
           !pluginManager.workspaceStagePlugins.contains(where: { $0.manifest.id == activeID }) {
            workspaceMode = hasMediaSourcePlugin ? .library : .cinema
        }
        if case .webChannel(let activeID) = workspaceMode,
           !visibleWebChannels.contains(where: { $0.id == activeID }) {
            if hasMediaSourcePlugin {
                workspaceMode = .library
            } else if let firstChannel = visibleWebChannels.first {
                workspaceMode = .webChannel(pluginID: firstChannel.id)
            } else if let firstStage = pluginManager.workspaceStagePlugins.first {
                workspaceMode = .stage(pluginID: firstStage.manifest.id)
            } else {
                workspaceMode = .cinema
            }
        }
        selectedSidebarID = effectiveSidebarID
        let validIDs = Set(["core.tracks"] + activeInspectorPanes.map(\.id))
        if !validIDs.contains(selectedInspectorTabID) {
            selectedInspectorTabID = "core.tracks"
        }
    }

    public func toggleInspector() {
        inspectorVisible.toggle()
    }

    public func showLibraryOrCinemaToggle() {
        guard hasMediaSourcePlugin else { return }
        workspaceMode = (workspaceMode == .library) ? .cinema : .library
        selectedSidebarID = effectiveSidebarID
    }

    static func shouldConsumeCocoaLaunchValue(after flag: String, nextArg: String) -> Bool {
        guard flag.hasPrefix("-Apple") || flag.hasPrefix("-NS") else { return false }
        if nextArg.hasPrefix("-") { return false }
        if nextArg.hasPrefix("/") || nextArg.hasPrefix("./") || nextArg.hasPrefix("../") || nextArg.hasPrefix("~/") {
            return false
        }
        return !FileManager.default.fileExists(atPath: nextArg)
    }

    private func applyLaunchArguments(_ rawArgs: [String]) {
        isApplyingLaunchArguments = true
        defer {
            isApplyingLaunchArguments = false
            navigationHistory.reset()
        }
        var args: [String] = []
        args.reserveCapacity(rawArgs.count)
        for token in rawArgs {
            if token.hasPrefix("--"), let eqIdx = token.firstIndex(of: "=") {
                args.append(String(token[..<eqIdx]))
                args.append(String(token[token.index(after: eqIdx)...]))
            } else {
                args.append(token)
            }
        }
        var idx = 0
        var positional: [String] = []
        var pendingSubtitlePaths: [String] = []
        var pendingSecondarySubtitlePaths: [String] = []
        var pendingABLoop: (Double, Double)?
        var pendingSeekSeconds: Double?
        var startPaused = false
        while idx < args.count {
            let arg = args[idx]
            switch arg {
            case "--add-folder":
                if idx + 1 < args.count {
                    let folder = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
                    if pluginManager.isEnabled(LibraryPlugin.pluginID) {
                        libraryPlugin.store.addFolder(folder)
                    }
                    idx += 2
                    continue
                }
            case "--disable-plugin":
                if idx + 1 < args.count {
                    setPluginEnabled(args[idx + 1], enabled: false)
                    idx += 2
                    continue
                }
            case "--enable-plugin":
                if idx + 1 < args.count {
                    setPluginEnabled(args[idx + 1], enabled: true)
                    idx += 2
                    continue
                }
            case "--open-library":
                workspaceMode = .library
            case "--recently-watched":
                workspaceMode = .recentlyWatched
                selectedSidebarID = Self.recentlyWatchedSidebarID
            case "--add-hidden-folder":
                if idx + 1 < args.count {
                    addHiddenHistoryFolder(args[idx + 1])
                    idx += 2
                    continue
                }
            case "--open-file":
                if idx + 1 < args.count {
                    positional.append(args[idx + 1])
                    idx += 2
                    continue
                }
            case "--open-subtitle":
                if idx + 1 < args.count {
                    pendingSubtitlePaths.append(args[idx + 1])
                    idx += 2
                    continue
                }
            case "--open-secondary-subtitle":
                if idx + 1 < args.count {
                    pendingSecondarySubtitlePaths.append(args[idx + 1])
                    idx += 2
                    continue
                }
            case "--ab-loop":
                if idx + 1 < args.count {
                    let parts = args[idx + 1].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                    if parts.count == 2 {
                        pendingABLoop = (parts[0], parts[1])
                    }
                    idx += 2
                    continue
                }
            case "--seek":
                if idx + 1 < args.count, let secs = Double(args[idx + 1]), secs.isFinite, secs >= 0 {
                    pendingSeekSeconds = secs
                    idx += 2
                    continue
                }
            case "--show-inspector":
                shouldShowInspectorOnLaunch = true
            case "--inspector-tab":
                if idx + 1 < args.count {
                    let raw = args[idx + 1]
                    selectInspectorTab(matching: raw)
                    idx += 2
                    continue
                }
            case "--open-url-sheet":
                shouldOpenURLSheetOnLaunch = true
            case "--open-mini-player":
                shouldOpenMiniPlayerOnLaunch = true
            case "--open-tray-popover":
                shouldOpenTrayPopoverOnLaunch = true
            case "--podcasts":
                if pluginManager.isEnabled(PodcastsPlugin.pluginID) {
                    workspaceMode = .stage(pluginID: PodcastsPlugin.pluginID)
                    selectedSidebarID = PodcastsPlugin.stageSidebarID
                }
            case "--podcast-fixture":
                if idx + 1 < args.count {
                    let fixtureURL = URL(fileURLWithPath: args[idx + 1])
                    _ = try? podcastsPlugin.store.previewFixtureFeed(from: fixtureURL)
                    if pluginManager.isEnabled(PodcastsPlugin.pluginID) {
                        workspaceMode = .stage(pluginID: PodcastsPlugin.pluginID)
                        selectedSidebarID = PodcastsPlugin.stageSidebarID
                    }
                    idx += 2
                    continue
                }
            case "--paused":
                startPaused = true
            case "--video-wall", "--tubewall":
                if pluginManager.isEnabled(TubeWallPlugin.pluginID) {
                    workspaceMode = .stage(pluginID: TubeWallPlugin.pluginID)
                    selectedSidebarID = TubeWallPlugin.stageSidebarID
                }
            case "--tubewall-layout":
                if idx + 1 < args.count {
                    if let layout = WallLayoutStyle.parse(args[idx + 1]) {
                        tubeWallPlugin.controller.applyLayoutStyle(layout)
                    }
                    idx += 2
                    continue
                }
            case "--tubewall-director":
                if idx + 1 < args.count {
                    if let director = DirectorMode.parse(args[idx + 1]) {
                        tubeWallPlugin.controller.applyDirectorMode(director)
                    }
                    idx += 2
                    continue
                }
            case "--tubewall-source":
                if idx + 1 < args.count {
                    if let source = WallSourceMode.parse(args[idx + 1]) {
                        tubeWallPlugin.controller.applySourceMode(source)
                    }
                    idx += 2
                    continue
                }
            case "--netflix":
                if isWebChannelsMasterEnabled,
                   webChannelsPlugin.catalogStore.isChannelEnabled(WebChannelCatalog.netflixID),
                   isChannelVisible(WebChannelCatalog.netflixID) {
                    userSidebarOverride = nil
                    workspaceMode = .webChannel(pluginID: WebChannelCatalog.netflixID)
                    selectedSidebarID = PluginManager.channelSidebarID(for: WebChannelCatalog.netflixID)
                }
            case "--primevideo":
                if isWebChannelsMasterEnabled,
                   webChannelsPlugin.catalogStore.isChannelEnabled(WebChannelCatalog.primeVideoID),
                   isChannelVisible(WebChannelCatalog.primeVideoID) {
                    userSidebarOverride = nil
                    workspaceMode = .webChannel(pluginID: WebChannelCatalog.primeVideoID)
                    selectedSidebarID = PluginManager.channelSidebarID(for: WebChannelCatalog.primeVideoID)
                }
            case "--primevideo-region":
                if idx + 1 < args.count {
                    webChannelPool.selectRegion(args[idx + 1].lowercased(), for: WebChannelCatalog.primeVideo)
                    idx += 2
                    continue
                }
            case "--channel":
                if idx + 1 < args.count {
                    let query = args[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if isWebChannelsMasterEnabled,
                       let match = webChannelsPlugin.enabledChannels.first(where: {
                        $0.id.lowercased() == query ||
                            $0.name.lowercased() == query ||
                            $0.id.lowercased().hasSuffix(".\(query)")
                    }), !isChannelSecret(match.id) {
                        userSidebarOverride = nil
                        workspaceMode = .webChannel(pluginID: match.id)
                        selectedSidebarID = PluginManager.channelSidebarID(for: match.id)
                    }
                    idx += 2
                    continue
                }
            case "--appearance":
                if idx + 1 < args.count {
                    appearanceMode = ScenaAppearanceMode.parse(args[idx + 1])
                    idx += 2
                    continue
                }
            case "--language":
                if idx + 1 < args.count {
                    uiLanguage = UILanguageOption.parse(args[idx + 1])
                    idx += 2
                    continue
                }
            case "--open-settings", "--settings-tab":
                if idx + 1 < args.count {
                    let query = args[idx + 1]
                    pendingSettingsTabQuery = query
                    selectedSettingsTab = SettingsTab.resolve(query, pluginTabs: activeSettingsTabs)
                    shouldOpenSettingsOnLaunch = true
                    idx += 2
                    continue
                }
                shouldOpenSettingsOnLaunch = true
            default:
                if arg.hasPrefix("-Apple") || arg.hasPrefix("-NS") {
                    if idx + 1 < args.count && Self.shouldConsumeCocoaLaunchValue(after: arg, nextArg: args[idx + 1]) {
                        idx += 2
                        continue
                    }
                    idx += 1
                    continue
                }
                if !arg.hasPrefix("-") {
                    positional.append(arg)
                }
            }
            idx += 1
        }

        if let pending = pendingSettingsTabQuery {
            selectedSettingsTab = SettingsTab.resolve(pending, pluginTabs: activeSettingsTabs)
        }

        if let first = positional.first {
            if let remoteURL = ExternalStdioPlugin.validatedHTTPURL(first) {
                resolveURLTask?.cancel()
                resolveURLTask = Task { @MainActor [weak self] in
                    await self?.openRemoteURL(remoteURL.absoluteString, closeSheetOnSuccess: false)
                }
            } else {
                openURL(URL(fileURLWithPath: first), autoPlay: !startPaused)
            }
        } else if workspaceMode == .library && !hasMediaSourcePlugin {
            if let firstStage = pluginManager.workspaceStagePlugins.first {
                workspaceMode = .stage(pluginID: firstStage.manifest.id)
            } else if let firstChannel = visibleWebChannels.first {
                userSidebarOverride = false
                workspaceMode = .webChannel(pluginID: firstChannel.id)
            } else {
                workspaceMode = .cinema
            }
        }

        for subtitlePath in pendingSubtitlePaths {
            loadSubtitle(url: URL(fileURLWithPath: subtitlePath))
        }
        for secPath in pendingSecondarySubtitlePaths {
            _ = try? session.loadExternalSubtitle(url: URL(fileURLWithPath: secPath), asSecondary: true)
        }
        if let loop = pendingABLoop {
            session.setABLoop(a: loop.0, b: loop.1)
        }
        if let seekSecs = pendingSeekSeconds, session.currentURL != nil {
            session.seek(to: seekSecs)
        }
    }

    public func selectInspectorTab(matching query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered == "tracks" || lowered == "core.tracks" {
            selectedInspectorTabID = "core.tracks"
            pendingInspectorTabQuery = nil
            return
        }
        if let pane = activeInspectorPanes.first(where: {
            $0.id.lowercased() == lowered ||
                $0.pluginID.lowercased() == lowered ||
                $0.title.lowercased() == lowered ||
                $0.pluginID.lowercased().hasSuffix(".\(lowered)")
        }) {
            selectedInspectorTabID = pane.id
            pendingInspectorTabQuery = nil
            return
        }
        pendingInspectorTabQuery = lowered
    }

    public func resolvePendingInspectorTab() {
        guard let pending = pendingInspectorTabQuery else { return }
        selectInspectorTab(matching: pending)
    }
}
