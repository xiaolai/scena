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
    public static let windowAspectFitModeDefaultsKey = "windowAspectFitMode"
    public static let restoreWindowOnLeaveVideoDefaultsKey = "restoreWindowOnLeaveVideo"
    public static let autoCropBlackBarsDefaultsKey = "autoCropBlackBars"

    struct ActivePlaybackMeta {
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
    public let windowAspectController: CinemaWindowAspectController
    public let ratingsService: RatingsService
    public let doubanSecretStore: any SecretStore
    var prePodcastPlaybackRate: Double?
    var isPlayingPodcastEpisode: Bool = false
    let userDefaults: UserDefaults

    public var navigationHistory = NavigationHistoryStack<WorkspaceMode>(maxEntries: 50)
    public internal(set) var lastActivePlaybackSource: AudioPlaybackSource?
    var lastAudioDisconnectOSDAt: Date?
    public var workspaceMode: WorkspaceMode = .library {
        didSet {
            if workspaceMode != oldValue {
                if !isApplyingLaunchArguments && !isTraversingHistory {
                    navigationHistory.recordTransition(from: oldValue, to: workspaceMode)
                }
                if case .webChannel(let pluginID) = workspaceMode {
                    if (isWebChannelHTMLFullscreenActive || webChannelPool.activeWebFullscreenChannelID != nil),
                       webChannelPool.activeWebFullscreenChannelID != pluginID {
                        exitWebChannelFullscreen()
                    }
                    if !isChannelSecret(pluginID) {
                        userDefaults.set(pluginID, forKey: Self.lastUsedWebChannelDefaultsKey)
                    }
                } else {
                    if isWebChannelHTMLFullscreenActive || webChannelPool.activeWebFullscreenChannelID != nil {
                        exitWebChannelFullscreen()
                    }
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
    public var allowBackgroundVideoAudio: Bool = false {
        didSet {
            if !isInitializingPool {
                webChannelPool.allowBackgroundVideoAudio = allowBackgroundVideoAudio
            }
        }
    }
    public var isSecretModeRevealed: Bool = false
    public var hasLegacyChannelProfiles: Bool = false
    var secretChannelRevision: Int = 0
    var isInitializingPool: Bool = true
    var hasFinishedInit: Bool = false
    public var defaultPlaybackRate: Double = ScenaTokens.Defaults.playbackSpeed {
        didSet {
            let clamped = PlaybackRatePreset.clamp(defaultPlaybackRate)
            if clamped != defaultPlaybackRate {
                defaultPlaybackRate = clamped
                return
            }
            userDefaults.set(clamped, forKey: Self.defaultPlaybackRateDefaultsKey)
            session.setRate(clamped)
            if hasFinishedInit { savePortablePreferences() }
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
            if hasFinishedInit { savePortablePreferences() }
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
            if !isInitializingPool {
                webChannelPool.autoPauseAudioFocus = autoPauseAudioFocus
            }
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
            if hasFinishedInit { savePortablePreferences() }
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
            session.applySubtitleAppearance(subtitleAppearance, secondaryTopAnchored: secondarySubtitleTopAnchored)
        }
    }
    public var screenshotIncludeSubtitles: Bool = ScenaTokens.Defaults.screenshotIncludeSubtitles {
        didSet {
            userDefaults.set(screenshotIncludeSubtitles, forKey: Self.screenshotIncludeSubtitlesDefaultsKey)
        }
    }
    public var windowAspectFitMode: WindowAspectFitMode = WindowAspectFitMode.parse(ScenaTokens.Defaults.windowAspectFitMode) {
        didSet {
            userDefaults.set(windowAspectFitMode.rawValue, forKey: Self.windowAspectFitModeDefaultsKey)
            if hasFinishedInit { syncWindowAspectState() }
        }
    }
    public var restoreWindowOnLeaveVideo: Bool = ScenaTokens.Defaults.restoreWindowOnLeaveVideo {
        didSet {
            userDefaults.set(restoreWindowOnLeaveVideo, forKey: Self.restoreWindowOnLeaveVideoDefaultsKey)
            if hasFinishedInit { syncWindowAspectState() }
        }
    }
    public var autoCropBlackBars: Bool = ScenaTokens.Defaults.autoCropBlackBars {
        didSet {
            userDefaults.set(autoCropBlackBars, forKey: Self.autoCropBlackBarsDefaultsKey)
            session.setAutoCropBlackBars(autoCropBlackBars)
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

    public var isWebChannelHTMLFullscreenActive: Bool = false
    public var didEnterWindowFullScreenForWebChannel: Bool = false
    @ObservationIgnored public weak var webFullscreenWindow: NSWindow?
    @ObservationIgnored var webFullscreenExitObserver: NSObjectProtocol?
    public var fullScreenToggleHandler: ((NSWindow?) -> Void)?
    var resolveURLTask: Task<Void, Never>?
    var resolveURLToken: UUID?
    var osdClearTask: Task<Void, Never>?
    var isApplyingAudioFocus: Bool = false
    var isApplyingLaunchArguments: Bool = false
    var isTraversingHistory: Bool = false
    var isObservingPowerState: Bool = false
    var isShutdown: Bool = false
    var previousPlaybackActive: Bool = false
    var activePlaybackMeta: ActivePlaybackMeta?
    var inFlightHistoryThumbs: Set<String> = []
    var preconnectHostCooldowns: [String: Date] = [:]
    static let preconnectHostCooldownSeconds: TimeInterval = 60
    /// Reusable lightweight session kept alive so OS DNS cache and URLSession/AVFoundation TLS
    /// session tickets persist across preconnects (note: libmpv uses its own FFmpeg sockets).
    @ObservationIgnored var hasCreatedPreconnectSession: Bool = false
    @ObservationIgnored lazy var preconnectSession: URLSession = {
        hasCreatedPreconnectSession = true
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config)
    }()
    @ObservationIgnored var openPanelPresenter: (@MainActor (
        _ panel: NSOpenPanel,
        _ completion: @escaping @MainActor (NSApplication.ModalResponse, [URL]) -> Void
    ) -> Void)?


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
        let loadedSubtitleAppearance = Self.loadSubtitleAppearance(from: userDefaults)
        self.subtitleAppearance = loadedSubtitleAppearance
        let loadedSecondaryTopAnchored: Bool
        if userDefaults.object(forKey: Self.secondarySubtitleTopAnchoredDefaultsKey) != nil {
            loadedSecondaryTopAnchored = userDefaults.bool(forKey: Self.secondarySubtitleTopAnchoredDefaultsKey)
        } else {
            loadedSecondaryTopAnchored = ScenaTokens.Defaults.secondarySubtitleTopAnchored
        }
        self.secondarySubtitleTopAnchored = loadedSecondaryTopAnchored
        if userDefaults.object(forKey: Self.screenshotIncludeSubtitlesDefaultsKey) != nil {
            self.screenshotIncludeSubtitles = userDefaults.bool(forKey: Self.screenshotIncludeSubtitlesDefaultsKey)
        } else {
            self.screenshotIncludeSubtitles = ScenaTokens.Defaults.screenshotIncludeSubtitles
        }
        let savedFitMode = userDefaults.string(forKey: Self.windowAspectFitModeDefaultsKey)
        self.windowAspectFitMode = WindowAspectFitMode.parse(savedFitMode ?? ScenaTokens.Defaults.windowAspectFitMode)
        if userDefaults.object(forKey: Self.restoreWindowOnLeaveVideoDefaultsKey) != nil {
            self.restoreWindowOnLeaveVideo = userDefaults.bool(forKey: Self.restoreWindowOnLeaveVideoDefaultsKey)
        } else {
            self.restoreWindowOnLeaveVideo = ScenaTokens.Defaults.restoreWindowOnLeaveVideo
        }
        let savedAutoCrop: Bool
        if userDefaults.object(forKey: Self.autoCropBlackBarsDefaultsKey) != nil {
            savedAutoCrop = userDefaults.bool(forKey: Self.autoCropBlackBarsDefaultsKey)
        } else {
            savedAutoCrop = ScenaTokens.Defaults.autoCropBlackBars
        }
        self.autoCropBlackBars = savedAutoCrop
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
        self.audioRouteMonitor = AudioRouteMonitor(
            contextProvider: {
                guard let m = routeWeakModel else { return AudioRouteEvaluationContext() }
                let selectedUID = m.audioOutputDeviceManager.selectedDeviceUID
                let selectedStillPresent: Bool? = selectedUID.flatMap { uid in
                    uid.isEmpty ? nil : m.audioOutputDeviceManager.isDevicePresentLive(uid: uid)
                }
                return AudioRouteEvaluationContext(
                    selectedDeviceUID: selectedUID,
                    selectedDeviceStillPresent: selectedStillPresent,
                    isAnyMediaPlaying: m.isAnyMediaPlaying,
                    activeWebChannelPlaying: !m.webChannelPool.playingChannelIDs.isEmpty,
                    wallAudiblePlaying: m.tubeWallPlugin.controller.isAnyTilePlaying && !m.tubeWallPlugin.controller.globalMuted,
                    usingLibmpv: m.session.backendKind == .libmpv
                )
            },
            onRouteDecision: { decision in
                routeWeakModel?.handleAudioRouteDecision(decision)
            }
        )
        self.audioOutputDeviceManager = AudioOutputDeviceManager()
        self.sleepTimer = SleepTimerController()
        self.windowGeometryStore = WindowGeometryStore(defaults: userDefaults)
        self.windowAspectController = CinemaWindowAspectController(geometryStore: self.windowGeometryStore)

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
        playback.applySubtitleAppearance(
            loadedSubtitleAppearance,
            secondaryTopAnchored: loadedSecondaryTopAnchored
        )
        playback.setAutoCropBlackBars(savedAutoCrop)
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
        self.allowBackgroundVideoAudio = channelPool.preferencesStore.allowBackgroundVideoAudio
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
        channelPool.autoPauseAudioFocus = autoPauseAudioFocus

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
        playback.onVideoDisplayDimensionsChanged = { [weak self] in
            self?.syncWindowAspectState()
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
        tubeWall.controller.onRequestExit = { [weak self] in
            guard let self else { return }
            let previous = self.workspaceMode
            if self.navigationHistory.canGoBack {
                self.navigateBack()
            }
            if self.workspaceMode == previous {
                if self.hasMediaSourcePlugin {
                    self.selectLibrary()
                } else {
                    self.selectCinema()
                }
            }
        }

        channelPool.onChannelStartedPlaying = { [weak self] channelID in
            self?.notifySourceStartedPlaying(.webChannel(channelID))
        }

        channelPool.onWebFullscreenChanged = { [weak self] channelID, isFullscreen in
            self?.handleWebFullscreenChanged(channelID: channelID, isFullscreen: isFullscreen)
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
        loadPortablePreferencesIfNeeded()
        installNowPlayingHandlers()
        audioRouteMonitor.start()
        audioOutputDeviceManager.start()
        observeAndSyncPowerAssertion()
        webFullscreenExitObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didExitFullScreenNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let exitedWindow = note.object as? NSWindow
            MainActor.assumeIsolated {
                self?.handleWindowDidExitFullScreen(exitedWindow)
            }
        }
        applyLaunchArguments(Array(arguments.dropFirst()))
        hasFinishedInit = true
        syncNowPlaying()
    }

    isolated deinit {
        if let observer = webFullscreenExitObserver {
            NotificationCenter.default.removeObserver(observer)
            webFullscreenExitObserver = nil
        }
    }

    public var portablePreferencesURL: URL {
        pluginManager.appSupportDir.appendingPathComponent("preferences.json")
    }

    public func loadPortablePreferencesIfNeeded() {
        guard let bridge = try? ScenaCoreBridge.requireShared(),
              let res = try? bridge.dispatch(
                op: "preferences.load",
                payload: ["filePath": portablePreferencesURL.path]
              ),
              (res["exists"] as? Bool) == true,
              (res["corrupt"] as? Bool) != true,
              let prefs = res["preferences"] as? [String: Any] else {
            return
        }
        if userDefaults.string(forKey: Self.appearanceDefaultsKey) == nil,
           let raw = prefs["appearanceMode"] as? String {
            appearanceMode = ScenaAppearanceMode.parse(raw)
        }
        if userDefaults.object(forKey: Self.defaultPlaybackRateDefaultsKey) == nil,
           let rate = (prefs["playbackSpeed"] as? NSNumber)?.doubleValue {
            defaultPlaybackRate = PlaybackRatePreset.clamp(rate)
        }
        if userDefaults.string(forKey: Self.trayAnimationStyleDefaultsKey) == nil,
           let rawStyle = prefs["trayAnimationStyle"] as? String,
           let parsed = TrayAnimationStyle(rawValue: rawStyle) {
            trayAnimationStyle = parsed
        }
    }

    public func savePortablePreferences() {
        guard let bridge = try? ScenaCoreBridge.requireShared() else { return }
        let payload: [String: Any] = [
            "filePath": portablePreferencesURL.path,
            "preferences": [
                "appearanceMode": appearanceMode.rawValue,
                "playbackSpeed": defaultPlaybackRate,
                "volume": session.volume,
                "audioDelayMs": session.audioDSPSettings.delayMs,
                "audioEQPreset": session.audioDSPSettings.eqPreset.rawValue,
                "trayAnimationStyle": trayAnimationStyle.rawValue,
                "tubeWallLayoutStyle": tubeWallPlugin.controller.layoutStyle.rawValue,
                "tubeWallDirectorMode": tubeWallPlugin.controller.directorMode.rawValue
            ]
        ]
        _ = try? bridge.dispatch(op: "preferences.save", payload: payload)
    }

}
