import AppKit
import Darwin
import Foundation
import Observation
import TubeWallCore
import ScenaDesignSystem
import ScenaPluginSDK

public enum DirectorPreset: String, CaseIterable, Identifiable, Sendable {
    case calm
    case balanced
    case energetic

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .calm: return ScenaLocalized.wallDirectorPresetCalm
        case .balanced: return ScenaLocalized.wallDirectorPresetBalanced
        case .energetic: return ScenaLocalized.wallDirectorPresetEnergetic
        }
    }

    public var timing: (minHold: Double, maxHold: Double, cooldown: Double) {
        switch self {
        case .calm: return (25, 60, 60)
        case .balanced: return (12, 35, 35)
        case .energetic: return (6, 18, 15)
        }
    }
}

public enum WallSourceMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case libraryFolders
    case favorites
    case bestMoments
    case streamURL

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .libraryFolders: return ScenaLocalized.wallSourceLibrary
        case .favorites: return ScenaLocalized.wallSourceFavorites
        case .bestMoments: return ScenaLocalized.wallSourceBestMoments
        case .streamURL: return ScenaLocalized.wallSourceStreamURL
        }
    }

    public var systemImage: String {
        switch self {
        case .libraryFolders: return "folder"
        case .favorites: return "heart.fill"
        case .bestMoments: return "bookmark.fill"
        case .streamURL: return "globe"
        }
    }

    public static func parse(_ raw: String) -> WallSourceMode? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "library", "libraryfolders", "folders": return .libraryFolders
        case "favorites", "fav", "favs": return .favorites
        case "bestmoments", "best-moments", "best", "bookmarks": return .bestMoments
        case "stream", "streamurl", "url": return .streamURL
        default: return nil
        }
    }
}

public struct StreamTileItem: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let streamURL: String
    public let title: String
    public let duration: Double
    public let httpHeaders: [String: String]?
    public let overlay: ExternalTimelineOverlay?
}

private struct TubeWallPersistedSettings: Codable {
    var layoutStyle: WallLayoutStyle
    var directorMode: DirectorMode
    var sourceMode: WallSourceMode
    var minHoldSec: Double
    var maxHoldSec: Double
    var cooldownSec: Double
    var preCueEnabled: Bool
    var audioCrossfadeEnabled: Bool
    var styleDriftEnabled: Bool
    var randomIntervalSec: Double
    var favoritesDirPath: String
    var hasExplicitFavoritesDirOverride: Bool?
    var manualFolderPaths: [String]
    var globalMuted: Bool
    var knownCollections: [String]
    var isControlsPinned: Bool?
}

public struct WallFolderScanReport: Sendable, Equatable {
    public let playableURLs: [URL]
    public let skippedVideoCount: Int
    public let truncated: Bool

    public init(playableURLs: [URL], skippedVideoCount: Int, truncated: Bool = false) {
        self.playableURLs = playableURLs
        self.skippedVideoCount = skippedVideoCount
        self.truncated = truncated
    }
}

@MainActor
@Observable
public final class WallStageController {
    nonisolated private static let supportedExtensions: Set<String> = [
        "mp4", "mov", "m4v"
    ]
    nonisolated private static let unsupportedVideoExtensions: Set<String> = [
        "mkv", "webm", "avi", "flv", "wmv", "ts", "mpg", "mpeg", "ogv", "3gp", "rmvb"
    ]
    nonisolated public static let maxScanDepth = 4
    nonisolated public static let maxScanEntries = 20_000
    nonisolated private static let subprocessQueue = DispatchQueue(
        label: "com.scenaplayer.tubewall.subprocess",
        qos: .utility,
        attributes: .concurrent
    )
    nonisolated private static let pipeReadChunkBytes = 65536
    private struct SidecarCacheKey: Hashable, Sendable {
        let path: String
        let size: Int64
        let modifiedAt: Date?
    }
    nonisolated private static let sidecarCacheLock = NSLock()
    nonisolated(unsafe) private static var sidecarCache: [SidecarCacheKey: SidecarMetadata] = [:]
    nonisolated(unsafe) private static var sidecarCacheOrder: [SidecarCacheKey] = []
    nonisolated private static let maxSidecarCacheEntries = 512

    public var layoutStyle: WallLayoutStyle = WallLayoutStyle.parse(ScenaTokens.Defaults.tubeWallLayoutStyle) ?? .stageRail
    public var directorMode: DirectorMode = DirectorMode.parse(ScenaTokens.Defaults.tubeWallDirectorMode) ?? .smartHeat
    public var sourceMode: WallSourceMode = .libraryFolders
    public var fixedGridSize: Int? = nil
    public var currentPage: Int = 0

    public var minHoldSec: Double = ScenaTokens.Defaults.tubeWallMinHoldSec
    public var maxHoldSec: Double = ScenaTokens.Defaults.tubeWallMaxHoldSec
    public var cooldownSec: Double = ScenaTokens.Defaults.tubeWallCooldownSec
    public var preCueEnabled: Bool = ScenaTokens.Defaults.tubeWallPreCueEnabled
    public var audioCrossfadeEnabled: Bool = ScenaTokens.Defaults.tubeWallAudioCrossfade
    public var styleDriftEnabled: Bool = false
    public var randomIntervalSec: Double = 18
    public var globalMuted: Bool = true
    public var favoritesDirPath: String = FavoritesStore.preferredDefaultFavoritesDirectoryPath
    public var chromeOpacity: Double = ScenaTokens.Opacity.chromeVisible
    public var isControlsPinned: Bool = false
    public var isControlsHovered: Bool = false
    public private(set) var isMenuTracking: Bool = false

    public var shouldLockChromeVisible: Bool {
        isControlsPinned
            || isControlsHovered
            || isMenuTracking
            || isShortcutsPopoverPresented
            || isStreamSheetPresented
            || pendingRenameCollection != nil
    }

    public var activeFilter: FavoriteFilterChip = .all
    public var availableFilterChips: [FavoriteFilterChip] = [.all, .hasBookmarks, .superFavorites, .shortUnder10m, .long10mPlus]
    public var knownCollections: [String] = ["Highlights", "Rewatch", "Reference"]

    public private(set) var visibleTiles: [WallTileController] = []
    public private(set) var playingTileCount: Int = 0
    public private(set) var isAnyTilePlaying: Bool = false
    public private(set) var allCandidateCount: Int = 0
    public private(set) var heroTileID: String?
    public private(set) var anticipation: AnticipationCue?
    public private(set) var isManualOverridePaused: Bool = false
    public private(set) var undoRecord: TrashUndoRecord?
    public private(set) var statusMessage: String?
    public private(set) var isStageActive: Bool = false
    public private(set) var isFetchingFeeds: Bool = false
    public private(set) var lastFeedFetchAt: Date?
    public private(set) var lastFeedError: String?
    public private(set) var isResolvingStream: Bool = false
    public var streamErrorMessage: String?
    public var isStreamSheetPresented: Bool = false
    public var streamURLDraft: String = ""
    public var isShortcutsPopoverPresented: Bool = false
    public var pendingRenameCollection: String?

    public var feedsDoc: TubeWallFeedsDocument
    public private(set) var externalProviders: [ExternalFeedProviderSpec] = []
    public private(set) var manualFolderURLs: [URL] = []
    public private(set) var streamItems: [StreamTileItem] = []

    public private(set) var favoritesStore: FavoritesStore
    public let tasteProfileStore: TasteProfileStore
    public let feedConfigStore: FeedConfigStore
    public let dualHeroWindow = DualHeroWindowController()

    @ObservationIgnored
    public var onRecordHeroWatch: (@MainActor (_ url: URL, _ title: String, _ position: Double, _ duration: Double) -> Void)?
    @ObservationIgnored
    public var onAnyTileStartedPlaying: (@MainActor () -> Void)?
    @ObservationIgnored
    public var launchdPlistURL: URL
    @ObservationIgnored
    public var allowLaunchctl: Bool
    @ObservationIgnored
    public var launchctlRunner: (([String]) -> Int32)?
    @ObservationIgnored
    public var inactiveTeardownGrace: Duration = .seconds(10)

    public var liveTileCount: Int { tilesByID.count }

    private let hasInjectedFavoritesRoot: Bool
    private var hasExplicitFavoritesDirOverride: Bool = false
    var defaultHomeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    private let scheduler = DirectorScheduler()
    private var watchTracker = TubeWallWatchTracker()
    private var tilesByID: [String: WallTileController] = [:]
    private var inspectedIDs: Set<String> = []
    private var directorTask: Task<Void, Never>?
    private var inactiveTeardownTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshGeneration: Int = 0
    private var pendingFocusHeroURL: URL?
    private var streamResolveTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var statusTask: Task<Void, Never>?
    private var stageClock: Double = 0
    private var settingsStore: PluginSettingsStore?
    private weak var context: PluginHostContext?
    private var favoritesRevision: Int = 0
    private var launchdSyncGeneration: Int = 0
    private var menuTrackingObservers: [NSObjectProtocol] = []

    public init(
        favoritesRootDirectory: URL = FavoritesStore.defaultRootDirectory(),
        tasteProfileURL: URL = TasteProfileStore.defaultFileURL(),
        feedSupportDirectory: URL = FeedConfigStore.defaultSupportDirectory(),
        hasInjectedFavoritesRoot: Bool? = nil,
        launchdPlistURL: URL = LaunchdPlistGenerator.defaultPlistURL(),
        allowLaunchctl: Bool = true
    ) {
        self.hasInjectedFavoritesRoot = hasInjectedFavoritesRoot
            ?? (favoritesRootDirectory.standardizedFileURL != FavoritesStore.defaultRootDirectory().standardizedFileURL)
        self.favoritesStore = FavoritesStore(rootDirectory: favoritesRootDirectory)
        self.tasteProfileStore = TasteProfileStore(fileURL: tasteProfileURL)
        self.feedConfigStore = FeedConfigStore(supportDirectory: feedSupportDirectory)
        self.launchdPlistURL = launchdPlistURL
        self.allowLaunchctl = allowLaunchctl
        self.feedsDoc = feedConfigStore.load()
        self.externalProviders = feedConfigStore.discoverExternalProviders()
        self.favoritesDirPath = favoritesStore.favoritesDirectory.path
        self.dualHeroWindow.onDismissed = { [weak self] in
            guard let self, self.layoutStyle == .dualHero else { return }
            self.applyLayoutStyle(.stageRail)
        }
        syncSchedulerConfig()
    }

    public func attach(context: PluginHostContext) {
        self.context = context
        self.settingsStore = context.settingsStore
        loadSettings()
        feedsDoc = feedConfigStore.load()
        externalProviders = feedConfigStore.discoverExternalProviders()
        syncSchedulerConfig()
        refreshSources()
    }

    public func detach() {
        persistSettings()
        inactiveTeardownTask?.cancel()
        inactiveTeardownTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        isStageActive = false
        stopStageLoop()
        dualHeroWindow.close()
        teardownAllTiles()
        syncPlayingTileState()
        context = nil
    }

    public func setStageActive(_ active: Bool) {
        isStageActive = active
        if active {
            installMenuTrackingObservers()
            inactiveTeardownTask?.cancel()
            inactiveTeardownTask = nil
            pruneHiddenTilesImmediately()
            for tile in visibleTiles {
                tile.setStageActive(true)
                if !tile.isPlaying {
                    tile.start()
                }
            }
            refreshSourcesInBackground()
            startDirectorLoop()
            syncDualHeroWindow()
        } else {
            removeMenuTrackingObservers()
            isControlsHovered = false
            isMenuTracking = false
            stopStageLoop()
            dualHeroWindow.close()
            for tile in visibleTiles {
                tile.setStageActive(false)
                tile.player.pause()
                tile.isPlaying = false
            }
            scheduleInactiveTeardown()
        }
        syncPlayingTileState()
    }

    private func installMenuTrackingObservers() {
        guard menuTrackingObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        menuTrackingObservers = [
            nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isMenuTracking = true
                }
            },
            nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isMenuTracking = false
                }
            }
        ]
    }

    private func removeMenuTrackingObservers() {
        for token in menuTrackingObservers {
            NotificationCenter.default.removeObserver(token)
        }
        menuTrackingObservers.removeAll()
    }

    public func toggleControlsPinned() {
        isControlsPinned.toggle()
        persistSettings()
    }

    private func scheduleInactiveTeardown() {
        inactiveTeardownTask?.cancel()
        let grace = inactiveTeardownGrace
        inactiveTeardownTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: grace)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, !self.isStageActive else { return }
            self.inactiveTeardownTask = nil
            self.teardownAllTiles()
        }
    }

    public func applyLayoutStyle(_ style: WallLayoutStyle) {
        layoutStyle = style
        persistSettings()
        syncDualHeroWindow()
    }

    public func applyDirectorMode(_ mode: DirectorMode) {
        directorMode = mode
        anticipation = nil
        syncSchedulerConfig()
        persistSettings()
        if mode == .off {
            isManualOverridePaused = false
        }
    }

    public func applySourceMode(_ mode: WallSourceMode) {
        sourceMode = mode
        currentPage = 0
        activeFilter = .all
        persistSettings()
        refreshSources()
    }

    public func setFilter(_ chip: FavoriteFilterChip) {
        activeFilter = chip
        currentPage = 0
        refreshSources()
    }

    public func setFixedGrid(_ size: Int?) {
        fixedGridSize = size
        currentPage = 0
        refreshSources()
    }

    public func setPage(_ page: Int) {
        let total = WallGeometry.totalPages(totalCount: allCandidateCount)
        currentPage = max(0, min(total - 1, page))
        refreshSources()
    }

    public func togglePreCue() {
        preCueEnabled.toggle()
        syncSchedulerConfig()
        persistSettings()
    }

    public func toggleAudioCrossfade() {
        audioCrossfadeEnabled.toggle()
        persistSettings()
    }

    public func toggleGlobalMute() {
        globalMuted.toggle()
        applyAudioFocus(to: heroTileID)
        persistSettings()
    }

    public func pauseAllTiles() {
        var didPause = false
        for tile in tilesByID.values where tile.isPlaying {
            tile.player.pause()
            tile.isPlaying = false
            didPause = true
        }
        if didPause {
            syncPlayingTileState()
        }
    }

    public var activeDirectorPreset: DirectorPreset? {
        for preset in DirectorPreset.allCases {
            let t = preset.timing
            if abs(minHoldSec - t.minHold) < 0.5 && abs(maxHoldSec - t.maxHold) < 0.5 && abs(cooldownSec - t.cooldown) < 0.5 {
                return preset
            }
        }
        return nil
    }

    public func applyDirectorPreset(_ preset: DirectorPreset) {
        let t = preset.timing
        directorMode = .smartHeat
        minHoldSec = t.minHold
        maxHoldSec = t.maxHold
        cooldownSec = t.cooldown
        syncSchedulerConfig()
        persistSettings()
    }

    public func createCollection(named rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !knownCollections.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return
        }
        knownCollections.append(trimmed)
        persistSettings()
    }

    public func renameCollection(from oldName: String, to rawNewName: String) {
        let trimmed = rawNewName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              oldName != trimmed,
              let idx = knownCollections.firstIndex(of: oldName),
              !knownCollections.contains(where: { $0 != oldName && $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return
        }
        knownCollections[idx] = trimmed
        for url in favoritesStore.favoriteVideoURLs() {
            if let rec = favoritesStore.record(for: url), rec.collections.contains(oldName) {
                _ = try? favoritesStore.removeFromCollection(url: url, collection: oldName)
                _ = try? favoritesStore.addToCollection(url: url, collection: trimmed)
            }
        }
        favoritesRevision += 1
        persistSettings()
    }

    public func deleteCollection(named name: String) {
        guard let idx = knownCollections.firstIndex(of: name) else { return }
        knownCollections.remove(at: idx)
        for url in favoritesStore.favoriteVideoURLs() {
            if let rec = favoritesStore.record(for: url), rec.collections.contains(name) {
                _ = try? favoritesStore.removeFromCollection(url: url, collection: name)
            }
        }
        favoritesRevision += 1
        persistSettings()
    }

    public func enqueueLocalVideoAndFocus(_ url: URL) {
        let standardized = url.standardizedFileURL
        let folder = standardized.deletingLastPathComponent().standardizedFileURL
        if !manualFolderURLs.contains(folder) {
            manualFolderURLs.append(folder)
        }
        sourceMode = .libraryFolders
        activeFilter = .all
        pendingFocusHeroURL = standardized
        persistSettings()
        refreshSources()
        let key = standardized.path
        if visibleTiles.contains(where: { $0.id == key }) {
            pendingFocusHeroURL = nil
            promoteHero(id: key, isManual: true)
        }
    }

    public func enqueueStreamURL(_ url: URL, title: String?) {
        let cleaned = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle: String
        if let cleaned, !cleaned.isEmpty {
            resolvedTitle = cleaned
        } else {
            resolvedTitle = url.host ?? url.absoluteString
        }
        let item = StreamTileItem(
            id: url.absoluteString,
            streamURL: url.absoluteString,
            title: resolvedTitle,
            duration: 0,
            httpHeaders: nil,
            overlay: nil
        )
        activateStreamItem(item, status: "Stream added to wall")
    }

    public func setPreferredHeroDisplay(_ displayID: CGDirectDisplayID?) {
        dualHeroWindow.preferredDisplayID = displayID
        syncDualHeroWindow()
    }

    public func updateDirectorTiming(minHold: Double, maxHold: Double, cooldown: Double) {
        minHoldSec = max(4, minHold)
        maxHoldSec = max(minHoldSec, maxHold)
        cooldownSec = max(0, cooldown)
        syncSchedulerConfig()
        persistSettings()
    }

    public func updateFavoritesDirectory(_ url: URL) {
        let previousStore = favoritesStore
        let previousFavoritesDirPath = favoritesDirPath
        let previousHasExplicitOverride = hasExplicitFavoritesDirOverride
        let previousRoot = previousStore.rootDirectory
        let chosenURL = url.standardizedFileURL
        let rootURL = chosenURL.lastPathComponent == "Favorites"
            ? chosenURL.deletingLastPathComponent()
            : chosenURL
        dismissUndoToast()
        hasExplicitFavoritesDirOverride = true
        favoritesStore = FavoritesStore(rootDirectory: rootURL, favoritesDirectory: chosenURL)
        favoritesDirPath = favoritesStore.favoritesDirectory.path
        persistSettings()
        if feedsDoc.scheduleEnabled && rootURL != previousRoot {
            if launchctlRunner != nil || !allowLaunchctl {
                let outcome = syncLaunchdSchedule(
                    enabled: true,
                    showFeedback: true,
                    shouldRebootstrapPreviousOnFailure: true
                )
                if outcome != .succeeded {
                    favoritesStore = previousStore
                    favoritesDirPath = previousFavoritesDirPath
                    hasExplicitFavoritesDirOverride = previousHasExplicitOverride
                    if outcome == .failedUnloaded {
                        feedsDoc.scheduleEnabled = false
                        try? feedConfigStore.save(feedsDoc)
                    }
                    persistSettings()
                    refreshSourcesInBackground()
                    return
                }
            } else {
                refreshSourcesInBackground()
                scheduleAsyncLaunchdSync(
                    enabled: true,
                    targetDoc: feedsDoc,
                    previousDoc: feedsDoc,
                    shouldRebootstrapPreviousOnFailure: true,
                    showSuccessMessage: ScenaLocalized.wallFavoritesDirUpdated,
                    onFailure: { [weak self] kind in
                        guard let self, self.favoritesStore.rootDirectory == rootURL else { return }
                        self.favoritesStore = previousStore
                        self.favoritesDirPath = previousFavoritesDirPath
                        self.hasExplicitFavoritesDirOverride = previousHasExplicitOverride
                        if kind == .failedUnloaded {
                            self.feedsDoc.scheduleEnabled = false
                            try? self.feedConfigStore.save(self.feedsDoc)
                        }
                        self.persistSettings()
                        self.refreshSourcesInBackground()
                    }
                )
                return
            }
        }
        refreshSourcesInBackground()
        showStatus(ScenaLocalized.wallFavoritesDirUpdated)
    }

    public func promptOpenFolder() {
        NSApp?.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = ScenaLocalized.wallOpenFolderPrompt
        if let window = NSApp?.keyWindow ?? NSApp?.mainWindow {
            guard window.attachedSheet == nil else { return }
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor [weak self] in
                    await self?.addManualFolderAsync(url)
                }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            Task { @MainActor [weak self] in
                await self?.addManualFolderAsync(url)
            }
        }
    }

    public func promptChooseFavoritesFolder() {
        NSApp?.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = ScenaLocalized.wallSelectFavoritesPrompt
        if let window = NSApp?.keyWindow ?? NSApp?.mainWindow {
            guard window.attachedSheet == nil else { return }
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor [weak self] in
                    self?.updateFavoritesDirectory(url)
                }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            updateFavoritesDirectory(url)
        }
    }

    private static let directStreamExtensions: Set<String> = ["mp4", "m4v", "mov", "m3u8"]

    public func presentStreamSheet() {
        streamURLDraft = ""
        streamErrorMessage = nil
        isStreamSheetPresented = true
    }

    public func cancelStreamSheet() {
        streamResolveTask?.cancel()
        streamResolveTask = nil
        isResolvingStream = false
        streamErrorMessage = nil
        isStreamSheetPresented = false
    }

    public func handleStreamSheetDismissed() {
        streamResolveTask?.cancel()
        streamResolveTask = nil
        isResolvingStream = false
        streamErrorMessage = nil
    }

    private func applyFolderScanReport(_ report: WallFolderScanReport, for standardized: URL) {
        let folderName = standardized.lastPathComponent.isEmpty ? standardized.path : standardized.lastPathComponent
        let visiblePlayable = report.playableURLs.filter { context?.isPathHidden($0.path) != true }
        let truncatedSuffix = report.truncated ? ScenaLocalized.wallFolderScanLimitSuffix : ""

        if visiblePlayable.isEmpty {
            // Do not pollute manualFolderURLs with empty, hidden, or unsupported-only folders.
            if !report.playableURLs.isEmpty {
                showStatus(ScenaLocalized.wallFolderHidden(folderName))
            } else if report.skippedVideoCount > 0 {
                showStatus(ScenaLocalized.wallFolderNoPlayableSkipped(report.skippedVideoCount, name: folderName, suffix: truncatedSuffix))
            } else {
                showStatus(ScenaLocalized.wallFolderNoPlayable(folderName, suffix: truncatedSuffix))
            }
            return
        }

        if !manualFolderURLs.contains(standardized) {
            manualFolderURLs.append(standardized)
        }
        sourceMode = .libraryFolders
        activeFilter = .all
        currentPage = 0
        persistSettings()
        refreshSourcesInBackground()

        if visiblePlayable.count == 1 {
            showStatus(ScenaLocalized.wallFolderLoadedOne(folderName, suffix: truncatedSuffix))
        } else {
            showStatus(ScenaLocalized.wallFolderLoadedMany(visiblePlayable.count, name: folderName, suffix: truncatedSuffix))
        }
    }

    public func addManualFolderAsync(_ url: URL) async {
        let standardized = url.standardizedFileURL
        let folderName = standardized.lastPathComponent.isEmpty ? standardized.path : standardized.lastPathComponent
        if context?.isPathHidden(standardized.path) == true {
            showStatus(ScenaLocalized.wallFolderHidden(folderName))
            return
        }
        let report = await Task.detached(priority: .utility) {
            Self.scanFolderReport(standardized)
        }.value
        applyFolderScanReport(report, for: standardized)
    }

    public func addManualFolder(_ url: URL) {
        let standardized = url.standardizedFileURL
        let folderName = standardized.lastPathComponent.isEmpty ? standardized.path : standardized.lastPathComponent
        if context?.isPathHidden(standardized.path) == true {
            showStatus(ScenaLocalized.wallFolderHidden(folderName))
            return
        }
        let report = Self.scanFolderReport(standardized)
        let visiblePlayable = report.playableURLs.filter { context?.isPathHidden($0.path) != true }
        let truncatedSuffix = report.truncated ? ScenaLocalized.wallFolderScanLimitSuffix : ""
        if visiblePlayable.isEmpty {
            if !report.playableURLs.isEmpty {
                showStatus(ScenaLocalized.wallFolderHidden(folderName))
            } else if report.skippedVideoCount > 0 {
                showStatus(ScenaLocalized.wallFolderNoPlayableSkipped(report.skippedVideoCount, name: folderName, suffix: truncatedSuffix))
            } else {
                showStatus(ScenaLocalized.wallFolderNoPlayable(folderName, suffix: truncatedSuffix))
            }
            return
        }
        if !manualFolderURLs.contains(standardized) {
            manualFolderURLs.append(standardized)
        }
        sourceMode = .libraryFolders
        activeFilter = .all
        currentPage = 0
        persistSettings()
        refreshSources()
        if visiblePlayable.count == 1 {
            showStatus(ScenaLocalized.wallFolderLoadedOne(folderName, suffix: truncatedSuffix))
        } else {
            showStatus(ScenaLocalized.wallFolderLoadedMany(visiblePlayable.count, name: folderName, suffix: truncatedSuffix))
        }
    }

    private func activateStreamItem(_ item: StreamTileItem, status: String) {
        streamItems.removeAll { $0.id == item.id }
        streamItems.insert(item, at: 0)
        activeFilter = .all
        currentPage = 0
        sourceMode = .streamURL
        streamURLDraft = ""
        streamErrorMessage = nil
        isStreamSheetPresented = false
        applyStreamSources()
        promoteHero(id: item.id, isManual: true)
        showStatus(status)
    }

    public func submitStreamURL(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = ExternalStdioPlugin.validatedHTTPURL(trimmed) else {
            streamErrorMessage = ScenaLocalized.wallInvalidStreamURL
            return
        }
        streamResolveTask?.cancel()
        streamErrorMessage = nil
        isResolvingStream = true

        let isDirectMedia = Self.directStreamExtensions.contains(url.pathExtension.lowercased())
        streamResolveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isResolvingStream = false
                self.streamResolveTask = nil
            }
            do {
                if let resolved = try await self.context?.resolveURL(url, maxHeight: 1080) {
                    guard !Task.isCancelled else { return }
                    let item = StreamTileItem(
                        id: resolved.streamURL,
                        streamURL: resolved.streamURL,
                        title: resolved.title ?? url.host ?? "Stream",
                        duration: resolved.duration ?? 0,
                        httpHeaders: resolved.httpHeaders,
                        overlay: resolved.overlay
                    )
                    self.activateStreamItem(item, status: "Stream added to wall")
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                if !isDirectMedia {
                    self.streamErrorMessage = error.localizedDescription
                    return
                }
            }

            guard !Task.isCancelled else { return }
            let direct = StreamTileItem(
                id: url.absoluteString,
                streamURL: url.absoluteString,
                title: url.lastPathComponent.isEmpty ? (url.host ?? "Stream") : url.lastPathComponent,
                duration: 0,
                httpHeaders: nil,
                overlay: nil
            )
            self.activateStreamItem(direct, status: "Direct stream added to wall")
        }
    }

    public func promoteHero(id: String, isManual: Bool) {
        guard visibleTiles.contains(where: { $0.id == id }) else { return }
        heroTileID = id
        if isManual {
            scheduler.noteManualInteraction(now: stageClock)
            isManualOverridePaused = true
            anticipation = nil
        }
        scheduler.noteHeroChanged(id, now: stageClock)
        watchTracker.setHero(id)
        applyAudioFocus(to: id)
        syncDualHeroWindow()
    }

    public func toggleHeroPlayPause() {
        guard let hero = visibleTiles.first(where: { $0.id == heroTileID }) else { return }
        hero.togglePlayPause()
    }

    public func triggerNextCut() {
        let decision = scheduler.forceNextCut(
            now: stageClock,
            candidates: buildCandidates(),
            currentHeroID: heroTileID,
            playbackTimes: currentPlaybackTimes(),
            currentStyle: layoutStyle
        )
        applyDirectorDecision(decision)
    }

    public func seekHeroToFirstPeak() {
        guard let tile = visibleTiles.first(where: { $0.id == heroTileID }) ?? visibleTiles.first else {
            showStatus("No active tile to seek")
            return
        }
        guard let target = Self.heatmapPeakTimes(for: tile).first else {
            showStatus("No heatmap peaks loaded for current tile")
            return
        }
        tile.seek(to: target)
        showStatus("\(ScenaLocalized.wallStartFirstPeak) · \(Self.formatTimestamp(target))")
    }

    public func seekHeroToRandomHeatPoint() {
        guard let tile = visibleTiles.first(where: { $0.id == heroTileID }) ?? visibleTiles.first else {
            showStatus("No active tile to seek")
            return
        }
        let peaks = Self.heatmapPeakTimes(for: tile)
        guard !peaks.isEmpty else {
            showStatus("No heatmap peaks loaded for current tile")
            return
        }
        let currentTime = tile.latestPlaybackTime()
        let candidates = peaks.count > 1 ? peaks.filter { abs($0 - currentTime) >= 2.0 } : peaks
        let pool = candidates.isEmpty ? peaks : candidates
        guard let target = pool.randomElement() else { return }
        tile.seek(to: target)
        showStatus("\(ScenaLocalized.wallRandomHeatPoint) · \(Self.formatTimestamp(target))")
    }

    static func heatmapPeakTimes(for tile: WallTileController) -> [Double] {
        let duration = tile.duration
        var peaks = tile.peakTimes().filter { $0.isFinite && $0 >= 0 && (duration <= 0 || $0 <= duration) }
        if peaks.isEmpty, let sample = tile.activitySample(), duration > 0, sample.points.count >= 2 {
            let denom = Double(sample.points.count - 1)
            if sample.points.count >= 3 {
                for idx in 1..<(sample.points.count - 1) {
                    let prev = sample.points[idx - 1]
                    let val = sample.points[idx]
                    let next = sample.points[idx + 1]
                    if val >= prev && val >= next && val >= 0.70 {
                        peaks.append((Double(idx) / denom) * duration)
                    }
                }
            }
            if peaks.isEmpty,
               let maxIdx = sample.points.indices.max(by: { sample.points[$0] < sample.points[$1] }),
               sample.points[maxIdx] > 0 {
                peaks.append((Double(maxIdx) / denom) * duration)
            }
        }
        return peaks.sorted()
    }

    private static func formatTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }

    public func isFavorite(_ tile: WallTileController) -> Bool {
        _ = favoritesRevision
        return favoritesStore.isFavorite(url: tile.url)
    }

    public func favoriteRecord(for tile: WallTileController) -> FavoriteRecord? {
        _ = favoritesRevision
        return favoritesStore.record(for: tile.url)
    }

    public func toggleFavorite(tile: WallTileController) {
        do {
            if favoritesStore.isFavorite(url: tile.url) {
                try favoritesStore.removeFavorite(url: tile.url, removeClonedFile: false)
                showStatus("Removed from Favorites")
            } else if tile.url.isFileURL {
                try favoritesStore.addFavorite(videoURL: tile.url)
                tasteProfileStore.recordFavorite(tags: tile.metadata.tags, channel: tile.metadata.uploader)
                showStatus("Saved to Favorites (APFS Clone)")
            } else {
                showStatus("Stream URLs cannot be cloned offline yet")
            }
            favoritesRevision += 1
        } catch {
            showStatus("Favorite failed: \(error.localizedDescription)")
        }
    }

    public func toggleSuperFavorite(tile: WallTileController) {
        do {
            if !favoritesStore.isFavorite(url: tile.url) && tile.url.isFileURL {
                try favoritesStore.addFavorite(videoURL: tile.url, superFavorite: true)
                tasteProfileStore.recordFavorite(tags: tile.metadata.tags, channel: tile.metadata.uploader)
            } else {
                try favoritesStore.toggleSuperFavorite(url: tile.url)
            }
            favoritesRevision += 1
            showStatus("Updated Super Favorite")
        } catch {
            showStatus("Update failed: \(error.localizedDescription)")
        }
    }

    public func toggleCollection(tile: WallTileController, name: String) {
        do {
            if !favoritesStore.isFavorite(url: tile.url) && tile.url.isFileURL {
                try favoritesStore.addFavorite(videoURL: tile.url, collection: name)
            } else if let rec = favoritesStore.record(for: tile.url), rec.collections.contains(name) {
                try favoritesStore.removeFromCollection(url: tile.url, collection: name)
            } else {
                try favoritesStore.addToCollection(url: tile.url, collection: name)
            }
            if !knownCollections.contains(name) {
                knownCollections.append(name)
                persistSettings()
            }
            favoritesRevision += 1
            showStatus("Updated collection: \(name)")
        } catch {
            showStatus("Collection failed: \(error.localizedDescription)")
        }
    }

    public func bookmarkCurrentMoment(tile: WallTileController) {
        let seconds = max(0, tile.latestPlaybackTime())
        let label = Self.formatClock(seconds)
        do {
            try favoritesStore.addBookmark(url: tile.url, time: seconds, label: label)
            tasteProfileStore.recordBookmark(tags: tile.metadata.tags, channel: tile.metadata.uploader)
            favoritesRevision += 1
            showStatus("Bookmarked moment at \(label)")
        } catch {
            showStatus("Bookmark failed: \(error.localizedDescription)")
        }
    }

    public func trimHighlightClip(tile: WallTileController) {
        guard tile.url.isFileURL else {
            showStatus("Trim requires a local file")
            return
        }
        guard let ffmpegPath = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) else {
            showStatus("ffmpeg not found in /opt/homebrew/bin/ffmpeg or /usr/local/bin/ffmpeg")
            return
        }
        let halfWindow = Double(max(15, feedsDoc.trimWindowSeconds))
        let currentTime = tile.latestPlaybackTime()
        let anchor = tile.peakTimes().min(by: { abs($0 - currentTime) < abs($1 - currentTime) }) ?? currentTime
        let startSec = max(0, anchor - halfWindow)
        let clipDuration = halfWindow * 2
        let favDir = favoritesStore.favoritesDirectory
        let stem = tile.url.deletingPathExtension().lastPathComponent
        let ext = tile.url.pathExtension.isEmpty ? "mp4" : tile.url.pathExtension
        let baseName = "\(stem)-clip-\(Int(startSec))s"
        let inputPath = tile.url.path

        showStatus("Trimming highlight clip…")
        Task { @MainActor [weak self] in
            let result = await withCheckedContinuation { continuation in
                Self.subprocessQueue.async {
                    do {
                        try FileManager.default.createDirectory(at: favDir, withIntermediateDirectories: true)
                        let outURL = Self.uniqueOutputURL(directory: favDir, baseName: baseName, ext: ext)
                        let procResult = Self.runBoundedSubprocess(
                            executableURL: URL(fileURLWithPath: ffmpegPath),
                            arguments: [
                                "-n",
                                "-ss", String(format: "%.2f", startSec),
                                "-i", inputPath,
                                "-t", String(format: "%.2f", clipDuration),
                                "-c", "copy",
                                outURL.path
                            ],
                            timeout: 120
                        )
                        let stderrTail = String(data: procResult.stderr, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .split(whereSeparator: \.isNewline)
                            .last
                            .map(String.init) ?? ""
                        continuation.resume(returning: Result<(URL, Int32, Bool, String), Error>.success((outURL, procResult.exitCode, procResult.timedOut, stderrTail)))
                    } catch {
                        continuation.resume(returning: Result<(URL, Int32, Bool, String), Error>.failure(error))
                    }
                }
            }
            guard let self else { return }
            switch result {
            case .success(let (outURL, exitCode, timedOut, stderrTail)):
                if timedOut {
                    self.showStatus("Trim timed out")
                } else if exitCode == 0 {
                    self.favoritesRevision += 1
                    self.refreshSourcesInBackground()
                    self.showStatus("Saved highlight clip: \(outURL.lastPathComponent)")
                } else {
                    let detail = stderrTail.isEmpty ? "" : ": \(stderrTail)"
                    self.showStatus("Trim failed (ffmpeg exit \(exitCode))\(detail)")
                }
            case .failure(let error):
                self.showStatus("Trim failed: \(error.localizedDescription)")
            }
        }
    }

    public func moveTileToTrash(tile: WallTileController) {
        guard tile.url.isFileURL else {
            streamItems.removeAll { $0.id == tile.id }
            refreshSources()
            return
        }
        do {
            let record = try favoritesStore.moveToTrash(videoURL: tile.url)
            tasteProfileStore.recordTrash(tags: tile.metadata.tags, channel: tile.metadata.uploader)
            undoRecord = record
            favoritesRevision += 1
            refreshSources()
            scheduleUndoToastExpiry()
        } catch {
            showStatus("Move to Trash failed: \(error.localizedDescription)")
        }
    }

    public func undoLastTrash() {
        guard let record = undoRecord else { return }
        toastTask?.cancel()
        toastTask = nil
        do {
            try favoritesStore.restoreFromTrash(record)
            undoRecord = nil
            favoritesRevision += 1
            refreshSources()
            showStatus("Restored \(record.originalURL.lastPathComponent)")
        } catch {
            showStatus("Undo failed: \(error.localizedDescription)")
        }
    }

    public func dismissUndoToast() {
        toastTask?.cancel()
        toastTask = nil
        undoRecord = nil
    }

    private enum LaunchdSyncOutcome {
        case succeeded
        case failedRolledBack
        case failedUnloaded
    }

    public func saveFeedsConfig() {
        let previousDoc = feedConfigStore.load()
        do {
            try feedConfigStore.save(feedsDoc)
        } catch {
            showStatus("Failed to save feeds: \(error.localizedDescription)")
            return
        }
        if feedsDoc.scheduleEnabled {
            if launchctlRunner != nil || !allowLaunchctl {
                switch syncLaunchdSchedule(
                    enabled: true,
                    showFeedback: true,
                    shouldRebootstrapPreviousOnFailure: previousDoc.scheduleEnabled
                ) {
                case .succeeded:
                    break
                case .failedRolledBack:
                    feedsDoc = previousDoc
                    try? feedConfigStore.save(previousDoc)
                    return
                case .failedUnloaded:
                    feedsDoc = previousDoc
                    feedsDoc.scheduleEnabled = false
                    try? feedConfigStore.save(feedsDoc)
                    return
                }
            } else {
                scheduleAsyncLaunchdSync(
                    enabled: true,
                    targetDoc: feedsDoc,
                    previousDoc: previousDoc,
                    shouldRebootstrapPreviousOnFailure: previousDoc.scheduleEnabled,
                    showSuccessMessage: "Saved feed configuration"
                )
                return
            }
        }
        showStatus("Saved feed configuration")
    }

    public func addFeed(name: String = "New Topic Bucket", queryOrURL: String = "", tags: [String] = []) {
        let hasQuery = !queryOrURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        feedsDoc.feeds.append(
            FeedItemConfig(name: name, queryOrURL: queryOrURL, tags: tags, dailyCount: 9, maxHeight: 1080, enabled: hasQuery)
        )
        saveFeedsConfig()
    }

    public func removeFeed(id: UUID) {
        feedsDoc.feeds.removeAll { $0.id == id }
        saveFeedsConfig()
    }

    public func setLaunchdScheduleEnabled(_ enabled: Bool) {
        if enabled {
            let offlineEnabled = feedsDoc.feeds.filter { $0.enabled && $0.deliveryMode == .offlineNightly }
            for feed in offlineEnabled {
                do {
                    _ = try LaunchdPlistGenerator.validateQueryOrURL(feed.queryOrURL)
                } catch {
                    showStatus("Invalid feed '\(feed.name)': \(error.localizedDescription)")
                    return
                }
            }
        }
        let previousDoc = feedsDoc
        feedsDoc.scheduleEnabled = enabled
        do {
            try feedConfigStore.save(feedsDoc)
        } catch {
            feedsDoc = previousDoc
            showStatus("Failed to save feeds: \(error.localizedDescription)")
            return
        }
        if launchctlRunner != nil || !allowLaunchctl {
            switch syncLaunchdSchedule(
                enabled: enabled,
                showFeedback: true,
                shouldRebootstrapPreviousOnFailure: previousDoc.scheduleEnabled
            ) {
            case .succeeded:
                break
            case .failedRolledBack:
                feedsDoc = previousDoc
                try? feedConfigStore.save(previousDoc)
            case .failedUnloaded:
                feedsDoc = previousDoc
                feedsDoc.scheduleEnabled = false
                try? feedConfigStore.save(feedsDoc)
            }
        } else {
            scheduleAsyncLaunchdSync(
                enabled: enabled,
                targetDoc: feedsDoc,
                previousDoc: previousDoc,
                shouldRebootstrapPreviousOnFailure: previousDoc.scheduleEnabled,
                showSuccessMessage: nil
            )
        }
    }

    private func scheduleAsyncLaunchdSync(
        enabled: Bool,
        targetDoc: TubeWallFeedsDocument,
        previousDoc: TubeWallFeedsDocument,
        shouldRebootstrapPreviousOnFailure: Bool,
        showSuccessMessage: String?,
        onFailure: (@MainActor (LaunchdSyncOutcome) -> Void)? = nil
    ) {
        launchdSyncGeneration += 1
        let gen = launchdSyncGeneration
        let plistURL = launchdPlistURL
        let feedsOutputDir = favoritesStore.rootDirectory.appendingPathComponent("Feeds", isDirectory: true)
        let feedsConfigPath = feedConfigStore.fileURL.path
        Task { @MainActor [weak self] in
            let outcome = await withCheckedContinuation { continuation in
                Self.subprocessQueue.async {
                    let result = Self.performLaunchdSyncOffMain(
                        enabled: enabled,
                        targetDoc: targetDoc,
                        plistURL: plistURL,
                        feedsOutputDir: feedsOutputDir,
                        feedsConfigPath: feedsConfigPath,
                        shouldRebootstrapPreviousOnFailure: shouldRebootstrapPreviousOnFailure
                    )
                    continuation.resume(returning: result)
                }
            }
            guard let self, self.launchdSyncGeneration == gen else { return }
            switch outcome.kind {
            case .succeeded:
                self.showStatus(showSuccessMessage ?? outcome.message)
            case .failedRolledBack:
                if let onFailure {
                    onFailure(.failedRolledBack)
                } else {
                    self.feedsDoc = previousDoc
                    try? self.feedConfigStore.save(previousDoc)
                }
                self.showStatus(outcome.message)
            case .failedUnloaded:
                if let onFailure {
                    onFailure(.failedUnloaded)
                } else {
                    self.feedsDoc = previousDoc
                    self.feedsDoc.scheduleEnabled = false
                    try? self.feedConfigStore.save(self.feedsDoc)
                }
                self.showStatus(outcome.message)
            }
        }
    }

    nonisolated private static func performLaunchdSyncOffMain(
        enabled: Bool,
        targetDoc: TubeWallFeedsDocument,
        plistURL: URL,
        feedsOutputDir: URL,
        feedsConfigPath: String,
        shouldRebootstrapPreviousOnFailure: Bool
    ) -> (kind: LaunchdSyncOutcome, message: String) {
        let fm = FileManager.default
        let uid = getuid()
        let domainTarget = "gui/\(uid)"
        let serviceTarget = "\(domainTarget)/\(LaunchdPlistGenerator.defaultLabel)"

        if enabled {
            let offlineEnabled = targetDoc.feeds.filter { $0.enabled && $0.deliveryMode == .offlineNightly }
            for feed in offlineEnabled {
                if (try? LaunchdPlistGenerator.validateQueryOrURL(feed.queryOrURL)) == nil {
                    return (.failedRolledBack, "Cannot enable schedule: invalid query in '\(feed.name)'")
                }
            }
            let xml = LaunchdPlistGenerator.generatePlistXML(
                document: targetDoc,
                feedsConfigPath: feedsConfigPath,
                outputDirectoryPath: feedsOutputDir.path
            )
            let hadPreviousPlist = fm.fileExists(atPath: plistURL.path)
            let previousData = try? Data(contentsOf: plistURL)
            do {
                try fm.createDirectory(at: feedsOutputDir, withIntermediateDirectories: true)
                try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(xml.utf8).write(to: plistURL, options: .atomic)
                _ = runLaunchctl(arguments: ["bootout", serviceTarget])
                let bootstrapStatus = runLaunchctl(arguments: ["bootstrap", domainTarget, plistURL.path])
                if bootstrapStatus != 0 {
                    var recoveryFailed = false
                    var recoveryStatus: Int32 = 0
                    if hadPreviousPlist, let previousData {
                        try? previousData.write(to: plistURL, options: .atomic)
                        if shouldRebootstrapPreviousOnFailure {
                            recoveryStatus = runLaunchctl(arguments: ["bootstrap", domainTarget, plistURL.path])
                            recoveryFailed = (recoveryStatus != 0)
                            if recoveryFailed {
                                try? fm.removeItem(at: plistURL)
                            }
                        }
                    } else {
                        try? fm.removeItem(at: plistURL)
                    }
                    if recoveryFailed {
                        return (.failedUnloaded, "Failed to load LaunchAgent (exit \(bootstrapStatus)) and recovery failed (exit \(recoveryStatus)); schedule disabled")
                    }
                    return (.failedRolledBack, "Failed to load LaunchAgent (launchctl exit \(bootstrapStatus))")
                }
                return (.succeeded, "LaunchAgent scheduled for \(String(format: "%02d:%02d", targetDoc.scheduleHour, targetDoc.scheduleMinute))")
            } catch {
                return (.failedRolledBack, "Failed to write LaunchAgent: \(error.localizedDescription)")
            }
        } else {
            let bootoutStatus = runLaunchctl(arguments: ["bootout", serviceTarget])
            if bootoutStatus != 0 && bootoutStatus != 3 && bootoutStatus != 113 {
                return (.failedRolledBack, "Failed to unload LaunchAgent (launchctl exit \(bootoutStatus))")
            }
            if fm.fileExists(atPath: plistURL.path) {
                do {
                    try fm.removeItem(at: plistURL)
                } catch {
                    return (.failedRolledBack, "Failed to remove LaunchAgent: \(error.localizedDescription)")
                }
            }
            return (.succeeded, "Scheduled feeds disabled")
        }
    }

    @discardableResult
    private func syncLaunchdSchedule(
        enabled: Bool,
        showFeedback: Bool,
        shouldRebootstrapPreviousOnFailure: Bool = false
    ) -> LaunchdSyncOutcome {
        let plistURL = launchdPlistURL
        let fm = FileManager.default
        let uid = getuid()
        let domainTarget = "gui/\(uid)"
        let serviceTarget = "\(domainTarget)/\(LaunchdPlistGenerator.defaultLabel)"

        if enabled {
            let offlineEnabled = feedsDoc.feeds.filter { $0.enabled && $0.deliveryMode == .offlineNightly }
            for feed in offlineEnabled {
                if (try? LaunchdPlistGenerator.validateQueryOrURL(feed.queryOrURL)) == nil {
                    if showFeedback {
                        showStatus("Cannot enable schedule: invalid query in '\(feed.name)'")
                    }
                    return .failedRolledBack
                }
            }
            let feedsOutputDir = favoritesStore.rootDirectory.appendingPathComponent("Feeds", isDirectory: true)
            let xml = LaunchdPlistGenerator.generatePlistXML(
                document: feedsDoc,
                feedsConfigPath: feedConfigStore.fileURL.path,
                outputDirectoryPath: feedsOutputDir.path
            )
            let hadPreviousPlist = fm.fileExists(atPath: plistURL.path)
            let previousData = try? Data(contentsOf: plistURL)
            do {
                try fm.createDirectory(at: feedsOutputDir, withIntermediateDirectories: true)
                try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(xml.utf8).write(to: plistURL, options: .atomic)

                var bootstrapStatus: Int32 = 0
                if let runner = launchctlRunner {
                    _ = runner(["bootout", serviceTarget])
                    bootstrapStatus = runner(["bootstrap", domainTarget, plistURL.path])
                } else if allowLaunchctl {
                    _ = Self.runLaunchctl(arguments: ["bootout", serviceTarget])
                    bootstrapStatus = Self.runLaunchctl(arguments: ["bootstrap", domainTarget, plistURL.path])
                }
                if bootstrapStatus != 0 {
                    var recoveryFailed = false
                    var recoveryStatus: Int32 = 0
                    if hadPreviousPlist, let previousData {
                        try? previousData.write(to: plistURL, options: .atomic)
                        if shouldRebootstrapPreviousOnFailure {
                            if let runner = launchctlRunner {
                                recoveryStatus = runner(["bootstrap", domainTarget, plistURL.path])
                            } else if allowLaunchctl {
                                recoveryStatus = Self.runLaunchctl(arguments: ["bootstrap", domainTarget, plistURL.path])
                            }
                            recoveryFailed = (recoveryStatus != 0)
                            if recoveryFailed {
                                try? fm.removeItem(at: plistURL)
                            }
                        }
                    } else {
                        try? fm.removeItem(at: plistURL)
                    }
                    if showFeedback {
                        if recoveryFailed {
                            showStatus("Failed to load LaunchAgent (exit \(bootstrapStatus)) and recovery failed (exit \(recoveryStatus)); schedule disabled")
                        } else {
                            showStatus("Failed to load LaunchAgent (launchctl exit \(bootstrapStatus))")
                        }
                    }
                    return recoveryFailed ? .failedUnloaded : .failedRolledBack
                }
                if showFeedback {
                    showStatus("LaunchAgent scheduled for \(String(format: "%02d:%02d", feedsDoc.scheduleHour, feedsDoc.scheduleMinute))")
                }
                return .succeeded
            } catch {
                if showFeedback {
                    showStatus("Failed to write LaunchAgent: \(error.localizedDescription)")
                }
                return .failedRolledBack
            }
        } else {
            var bootoutStatus: Int32 = 0
            if let runner = launchctlRunner {
                bootoutStatus = runner(["bootout", serviceTarget])
            } else if allowLaunchctl {
                bootoutStatus = Self.runLaunchctl(arguments: ["bootout", serviceTarget])
            }
            // launchctl returns 3 (ESRCH) or 113 when the service is already unloaded.
            if bootoutStatus != 0 && bootoutStatus != 3 && bootoutStatus != 113 {
                if showFeedback {
                    showStatus("Failed to unload LaunchAgent (launchctl exit \(bootoutStatus))")
                }
                return .failedRolledBack
            }
            if fm.fileExists(atPath: plistURL.path) {
                do {
                    try fm.removeItem(at: plistURL)
                } catch {
                    if showFeedback {
                        showStatus("Failed to remove LaunchAgent: \(error.localizedDescription)")
                    }
                    return .failedRolledBack
                }
            }
            if showFeedback {
                showStatus("Scheduled feeds disabled")
            }
            return .succeeded
        }
    }

    nonisolated private static func runLaunchctl(arguments: [String]) -> Int32 {
        let result = runBoundedSubprocess(
            executableURL: URL(fileURLWithPath: "/bin/launchctl"),
            arguments: arguments,
            timeout: 10
        )
        return result.timedOut ? -1 : result.exitCode
    }

    public func fetchFeedsNow() {
        let enabledFeeds = feedsDoc.feeds.filter { $0.enabled && $0.deliveryMode == .offlineNightly }
        guard !enabledFeeds.isEmpty else {
            lastFeedError = "No enabled offline feeds to fetch."
            showStatus("No enabled offline feeds to fetch")
            return
        }
        var validatedFeedArgs: [[String]] = []
        let outDir = favoritesStore.rootDirectory.appendingPathComponent("Feeds", isDirectory: true)
        for feed in enabledFeeds {
            do {
                let args = try LaunchdPlistGenerator.ytDlpArguments(for: feed, outputDirectoryPath: outDir.path)
                validatedFeedArgs.append(args)
            } catch {
                lastFeedError = "Invalid feed '\(feed.name)': \(error.localizedDescription)"
                showStatus("Invalid feed '\(feed.name)': \(error.localizedDescription)")
                return
            }
        }
        let ytdlpPath = ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
        guard let ytdlpPath else {
            lastFeedError = "yt-dlp not found. Install yt-dlp via Homebrew to fetch offline feeds."
            showStatus("yt-dlp not installed; add feeds or install yt-dlp via Homebrew")
            return
        }
        lastFeedError = nil
        isFetchingFeeds = true
        let feedArgsSnapshot = validatedFeedArgs
        showStatus("Fetching \(feedArgsSnapshot.count) feed(s)…")

        Task { @MainActor [weak self] in
            let succeeded = await withCheckedContinuation { continuation in
                Self.subprocessQueue.async {
                    var okCount = 0
                    try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                    for args in feedArgsSnapshot {
                        let result = Self.runBoundedSubprocess(
                            executableURL: URL(fileURLWithPath: ytdlpPath),
                            arguments: args,
                            timeout: 300
                        )
                        if !result.timedOut && result.exitCode == 0 {
                            okCount += 1
                        }
                    }
                    continuation.resume(returning: okCount)
                }
            }
            guard let self else { return }
            self.isFetchingFeeds = false
            self.lastFeedFetchAt = Date()
            if succeeded < feedArgsSnapshot.count {
                self.lastFeedError = "Fetched \(succeeded) of \(feedArgsSnapshot.count) feeds. Check feed queries or network."
            } else {
                self.lastFeedError = nil
            }
            if succeeded > 0 {
                await self.addManualFolderAsync(outDir)
            }
            self.showStatus("Feed fetch finished (\(succeeded)/\(feedArgsSnapshot.count) offline feeds succeeded)")
        }
    }

    nonisolated private static func uniqueOutputURL(directory: URL, baseName: String, ext: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent("\(baseName).\(ext)")
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)-\(suffix).\(ext)")
            suffix += 1
        }
        return candidate
    }

    nonisolated private static func runBoundedSubprocess(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval,
        maxStdoutBytes: Int = 256 * 1024,
        maxStderrBytes: Int = 64 * 1024
    ) -> (exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool) {
        final class BoundedChunkBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private let limit: Int
            private var data = Data()
            init(limit: Int) { self.limit = limit }
            func append(_ chunk: Data) {
                guard !chunk.isEmpty else { return }
                lock.lock()
                defer { lock.unlock() }
                let room = limit - data.count
                if room > 0 { data.append(chunk.prefix(room)) }
            }
            func snapshot() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return data
            }
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        do {
            try process.run()
        } catch {
            try? stdoutHandle.close()
            try? stderrHandle.close()
            return (-1, Data(), Data(error.localizedDescription.utf8), false)
        }

        let childPID = process.processIdentifier
        let ownsProcessGroup = (childPID > 0) && ((setpgid(childPID, childPID) == 0) || (getpgid(childPID) == childPID))
        if ownsProcessGroup {
            ChildProcessRegistry.register(pgid: childPID)
        }
        defer {
            if ownsProcessGroup {
                ChildProcessRegistry.unregister(pgid: childPID)
            }
        }

        let stdoutBuf = BoundedChunkBuffer(limit: maxStdoutBytes)
        let stderrBuf = BoundedChunkBuffer(limit: maxStderrBytes)
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        subprocessQueue.async {
            defer {
                try? stdoutHandle.close()
                ioGroup.leave()
            }
            while true {
                do {
                    guard let chunk = try stdoutHandle.read(upToCount: pipeReadChunkBytes), !chunk.isEmpty else {
                        break
                    }
                    stdoutBuf.append(chunk)
                } catch {
                    break
                }
            }
        }
        ioGroup.enter()
        subprocessQueue.async {
            defer {
                try? stderrHandle.close()
                ioGroup.leave()
            }
            while true {
                do {
                    guard let chunk = try stderrHandle.read(upToCount: pipeReadChunkBytes), !chunk.isEmpty else {
                        break
                    }
                    stderrBuf.append(chunk)
                } catch {
                    break
                }
            }
        }

        let timedOut = (done.wait(timeout: .now() + timeout) == .timedOut)
        if timedOut {
            let hostPID = getpid()
            let hostPGID = getpgrp()
            let canSignalGroup = ownsProcessGroup && childPID > 0 && childPID != hostPID && childPID != hostPGID && getpgid(childPID) == childPID
            if canSignalGroup {
                _ = kill(-childPID, SIGTERM)
            } else {
                process.terminate()
            }
            if done.wait(timeout: .now() + 0.5) == .timedOut {
                if canSignalGroup {
                    _ = kill(-childPID, SIGKILL)
                } else if childPID > 0 && childPID != hostPID {
                    _ = kill(childPID, SIGKILL)
                }
                _ = done.wait(timeout: .now() + 0.5)
            } else if canSignalGroup {
                _ = kill(-childPID, SIGKILL)
            }
        }
        _ = ioGroup.wait(timeout: .now() + 1.0)
        return (process.terminationStatus, stdoutBuf.snapshot(), stderrBuf.snapshot(), timedOut)
    }

    public func refreshSourcesInBackground() {
        pruneHiddenTilesImmediately()
        refreshTask?.cancel()
        refreshGeneration += 1
        let generation = refreshGeneration
        let capturedFavoritesRevision = favoritesRevision
        let currentSourceMode = sourceMode
        let metadataFileURL = favoritesStore.metadataFileURL
        let favoritesDirURL = favoritesStore.favoritesDirectory
        let libraryItemsSnapshot = context?.libraryItems() ?? []
        let libraryFoldersSnapshot = context?.libraryFolders() ?? []
        let manualFoldersSnapshot = manualFolderURLs
        let activeFilterSnapshot = activeFilter
        let pageSnapshot = currentPage

        refreshTask = Task { @MainActor [weak self] in
            let prepared = await withCheckedContinuation { continuation in
                Self.subprocessQueue.async {
                    let snapshot = FavoritesStore.loadReloadSnapshot(metadataFileURL: metadataFileURL)
                    if currentSourceMode == .streamURL {
                        continuation.resume(returning: (snapshot, [URL](), [String: SidecarMetadata]()))
                        return
                    }
                    let favoriteURLsSnapshot = Self.scanFavoriteVideoURLsOffMain(in: favoritesDirURL)
                    var recordSnapshotBuilder: [String: FavoriteRecord] = [:]
                    for rec in snapshot.allRecords {
                        if let sourcePath = rec.sourcePath, recordSnapshotBuilder[sourcePath] == nil {
                            recordSnapshotBuilder[sourcePath] = rec
                        }
                        if let clonedFilename = rec.clonedFilename, recordSnapshotBuilder[clonedFilename] == nil {
                            recordSnapshotBuilder[clonedFilename] = rec
                        }
                    }
                    var seen = Set<String>()
                    var candidates: [URL] = []
                    func appendUnique(_ url: URL) {
                        let std = url.standardizedFileURL
                        if seen.insert(std.path).inserted {
                            candidates.append(std)
                        }
                    }
                    switch currentSourceMode {
                    case .favorites:
                        for url in favoriteURLsSnapshot { appendUnique(url) }
                    case .bestMoments:
                        for url in favoriteURLsSnapshot { appendUnique(url) }
                        for url in libraryItemsSnapshot {
                            let rec = recordSnapshotBuilder[url.standardizedFileURL.path] ?? recordSnapshotBuilder[url.lastPathComponent]
                            if rec?.isSuperFavorite == true || !(rec?.bookmarks.isEmpty ?? true) {
                                appendUnique(url)
                            }
                        }
                        for folder in manualFoldersSnapshot {
                            for url in Self.scanFolderOffMain(folder) {
                                let rec = recordSnapshotBuilder[url.standardizedFileURL.path] ?? recordSnapshotBuilder[url.lastPathComponent]
                                if rec?.isSuperFavorite == true || !(rec?.bookmarks.isEmpty ?? true) {
                                    appendUnique(url)
                                }
                            }
                        }
                    case .libraryFolders:
                        for url in libraryItemsSnapshot { appendUnique(url) }
                        for folder in libraryFoldersSnapshot {
                            for url in Self.scanFolderOffMain(folder) { appendUnique(url) }
                        }
                        for folder in manualFoldersSnapshot {
                            for url in Self.scanFolderOffMain(folder) { appendUnique(url) }
                        }
                        if candidates.isEmpty {
                            for url in favoriteURLsSnapshot { appendUnique(url) }
                        }
                    case .streamURL:
                        break
                    }
                    let metadataByPath = Dictionary(
                        uniqueKeysWithValues: candidates.map { ($0.path, Self.cachedSidecarMetadata(for: $0)) }
                    )
                    continuation.resume(returning: (snapshot, candidates, metadataByPath))
                }
            }
            guard let self, !Task.isCancelled, self.refreshGeneration == generation else { return }
            if self.favoritesRevision == capturedFavoritesRevision {
                self.favoritesStore.applyReloadSnapshot(prepared.0)
            }
            if currentSourceMode == .streamURL {
                self.applyStreamSources(cancelPendingRefresh: false)
                return
            }
            let filteredCandidates = prepared.1.filter { self.context?.isPathHidden($0.path) != true }
            let annotated = filteredCandidates.map { url -> SidecarAnnotatedVideo in
                let meta = prepared.2[url.path] ?? .empty
                let rec = self.favoritesStore.record(for: url)
                return SidecarAnnotatedVideo(url: url, duration: meta.duration ?? 0, metadata: meta, record: rec)
            }
            self.applyAnnotatedSources(annotated, activeFilter: activeFilterSnapshot, page: pageSnapshot)
        }
    }

    public func refreshSources() {
        refreshSourcesInBackground()
    }

    private func pruneHiddenTilesImmediately() {
        guard let context else { return }
        let hiddenIDs = Set(
            tilesByID.compactMap { id, tile -> String? in
                let path = tile.url.standardizedFileURL.path
                return (context.isPathHidden(path) || context.isPathHidden(id)) ? id : nil
            }
        )
        guard !hiddenIDs.isEmpty else { return }
        for id in hiddenIDs {
            tilesByID.removeValue(forKey: id)?.teardown()
            inspectedIDs.remove(id)
        }
        visibleTiles.removeAll { hiddenIDs.contains($0.id) }
        if let hero = heroTileID, hiddenIDs.contains(hero) {
            heroTileID = visibleTiles.first?.id
        }
        allCandidateCount = max(0, allCandidateCount - hiddenIDs.count)
        syncHeroAndAudio()
        syncPlayingTileState()
    }

    private func applyStreamSources(cancelPendingRefresh: Bool = true) {
        if cancelPendingRefresh {
            refreshTask?.cancel()
            refreshTask = nil
            refreshGeneration += 1
            pendingFocusHeroURL = nil
        }
        allCandidateCount = streamItems.count
        let range = WallGeometry.pageRange(totalCount: streamItems.count, page: currentPage)
        let pageItems = Array(streamItems[range])
        let activeIDs = Set(pageItems.map(\.id))
        pruneTiles(keeping: activeIDs)
        visibleTiles = pageItems.map { item in
            if let existing = tilesByID[item.id] {
                existing.setStageActive(isStageActive)
                return existing
            }
            let tile = WallTileController(
                id: item.id,
                url: URL(string: item.streamURL) ?? URL(fileURLWithPath: item.streamURL),
                displayTitle: item.title,
                httpHeaders: item.httpHeaders
            )
            tile.setStageActive(isStageActive)
            tile.overlayInit(item.overlay)
            tile.onPlaybackStateChanged = { [weak self] in
                self?.syncPlayingTileState()
            }
            tilesByID[item.id] = tile
            if isStageActive { tile.start() }
            return tile
        }
        syncHeroAndAudio()
        syncPlayingTileState()
    }

    nonisolated static func scanFavoriteVideoURLsOffMain(in favoritesDir: URL) -> [URL] {
        let fm = FileManager.default
        let exts = Self.supportedExtensions
        guard let urls = try? fm.contentsOfDirectory(
            at: favoritesDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private func applyAnnotatedSources(_ annotated: [SidecarAnnotatedVideo], activeFilter: FavoriteFilterChip, page: Int) {
        availableFilterChips = FavoritesStore.availableFilterChips(for: annotated)
        let filtered = FavoritesStore.filterItems(annotated, by: activeFilter)
        allCandidateCount = filtered.count

        var effectivePage = page
        if let focusURL = pendingFocusHeroURL,
           let focusIdx = filtered.firstIndex(where: { $0.url.standardizedFileURL == focusURL.standardizedFileURL }) {
            effectivePage = focusIdx / WallGeometry.defaultMaxTilesPerPage
            if currentPage != effectivePage {
                currentPage = effectivePage
            }
        }
        let range = WallGeometry.pageRange(totalCount: filtered.count, page: effectivePage)
        let pageItems = Array(filtered[range])
        let activeIDs = Set(pageItems.map { $0.url.standardizedFileURL.path })
        pruneTiles(keeping: activeIDs)

        visibleTiles = pageItems.map { entry in
            let key = entry.url.standardizedFileURL.path
            if let existing = tilesByID[key] {
                existing.metadata = entry.metadata
                existing.setStageActive(isStageActive)
                // Refreshing the source list must preserve an explicit pause.
                return existing
            }
            let tile = WallTileController(
                id: key,
                url: entry.url,
                metadata: entry.metadata
            )
            tile.setStageActive(isStageActive)
            tile.onPlaybackStateChanged = { [weak self] in
                self?.syncPlayingTileState()
            }
            tilesByID[key] = tile
            if isStageActive {
                tile.start()
            }
            inspectTileIfNeeded(tile)
            return tile
        }
        if let focusURL = pendingFocusHeroURL {
            pendingFocusHeroURL = nil
            let key = focusURL.standardizedFileURL.path
            if visibleTiles.contains(where: { $0.id == key }) {
                promoteHero(id: key, isManual: true)
            }
        }
        syncHeroAndAudio()
        syncPlayingTileState()
    }

    nonisolated private static func cachedSidecarMetadata(for videoURL: URL) -> SidecarMetadata {
        guard let sidecar = FavoritesStore.siblingInfoJSONURL(for: videoURL),
              let values = try? sidecar.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize else {
            return .empty
        }
        let key = SidecarCacheKey(path: sidecar.path, size: Int64(size), modifiedAt: values.contentModificationDate)
        sidecarCacheLock.lock()
        if let hit = sidecarCache[key] {
            if let idx = sidecarCacheOrder.firstIndex(of: key) {
                sidecarCacheOrder.remove(at: idx)
            }
            sidecarCacheOrder.append(key)
            sidecarCacheLock.unlock()
            return hit
        }
        sidecarCacheLock.unlock()
        let parsed = FavoritesStore.readSidecarMetadata(for: videoURL)
        sidecarCacheLock.lock()
        if let idx = sidecarCacheOrder.firstIndex(of: key) {
            sidecarCacheOrder.remove(at: idx)
        }
        sidecarCache[key] = parsed
        sidecarCacheOrder.append(key)
        while sidecarCacheOrder.count > maxSidecarCacheEntries {
            let evicted = sidecarCacheOrder.removeFirst()
            sidecarCache.removeValue(forKey: evicted)
        }
        sidecarCacheLock.unlock()
        return parsed
    }

    nonisolated public static func scanFolderReport(
        _ folder: URL,
        maxDepth: Int = WallStageController.maxScanDepth,
        maxEntries: Int = WallStageController.maxScanEntries
    ) -> WallFolderScanReport {
        let fm = FileManager.default
        let root = folder.standardizedFileURL
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]
        var playable: [URL] = []
        var skippedVideoCount = 0
        var inspectedCount = 0
        var truncated = false
        var queue: [(url: URL, depth: Int)] = [(root, 0)]
        var head = 0

        while head < queue.count {
            let current = queue[head]
            head += 1
            guard let entries = try? fm.contentsOfDirectory(
                at: current.url,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                continue
            }
            let sorted = entries.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            for entry in sorted {
                if inspectedCount >= maxEntries {
                    truncated = true
                    break
                }
                inspectedCount += 1
                guard let values = try? entry.resourceValues(forKeys: resourceKeys),
                      values.isSymbolicLink != true else {
                    continue
                }
                if values.isDirectory == true {
                    if values.isPackage == true {
                        continue
                    }
                    if current.depth < maxDepth {
                        queue.append((entry.standardizedFileURL, current.depth + 1))
                    } else {
                        truncated = true
                    }
                    continue
                }
                guard values.isRegularFile == true else { continue }
                let ext = entry.pathExtension.lowercased()
                if supportedExtensions.contains(ext) {
                    playable.append(entry.standardizedFileURL)
                } else if unsupportedVideoExtensions.contains(ext) {
                    skippedVideoCount += 1
                }
            }
            if truncated {
                break
            }
        }
        playable.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return WallFolderScanReport(
            playableURLs: playable,
            skippedVideoCount: skippedVideoCount,
            truncated: truncated
        )
    }

    nonisolated private static func scanFolderOffMain(_ folder: URL) -> [URL] {
        scanFolderReport(folder).playableURLs
    }

    public func currentFrameRects(canvasSize: CGSize) -> [String: WallTileFrame] {
        let frames = WallGeometry.computeFrames(
            count: visibleTiles.count,
            style: layoutStyle,
            canvasWidth: Double(canvasSize.width),
            canvasHeight: Double(canvasSize.height),
            heroIndex: visibleTiles.firstIndex(where: { $0.id == heroTileID }) ?? 0,
            fixedGrid: fixedGridSize,
            gutter: Double(ScenaTokens.Space.wallGutter),
            tileRadius: Double(ScenaTokens.Radius.wallTile),
            heroRadius: Double(ScenaTokens.Radius.wallHero),
            heroWidthRatio: ScenaTokens.Wall.heroWidthRatio
        )
        var map: [String: WallTileFrame] = [:]
        for frame in frames where frame.index < visibleTiles.count {
            map[visibleTiles[frame.index].id] = frame
        }
        return map
    }

    public static func formatClock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }

    private func inspectTileIfNeeded(_ tile: WallTileController) {
        guard !inspectedIDs.contains(tile.id) else { return }
        inspectedIDs.insert(tile.id)
        let url = tile.url
        let duration = tile.duration
        Task { @MainActor [weak self, weak tile] in
            guard let self, let tile else { return }
            if let result = await self.context?.inspectMedia(url: url, duration: duration),
               let overlay = result.overlay {
                tile.activityOverlay = overlay
            }
        }
    }

    private func pruneTiles(keeping activeIDs: Set<String>) {
        let stale = tilesByID.keys.filter { !activeIDs.contains($0) }
        for id in stale {
            tilesByID[id]?.teardown()
            tilesByID.removeValue(forKey: id)
        }
        syncPlayingTileState()
    }

    private func teardownAllTiles() {
        for tile in tilesByID.values {
            tile.teardown()
        }
        tilesByID.removeAll()
        visibleTiles.removeAll()
        heroTileID = nil
        anticipation = nil
        syncPlayingTileState()
    }

    private func syncPlayingTileState() {
        let count = isStageActive ? tilesByID.values.reduce(0) { $0 + ($1.isPlaying ? 1 : 0) } : 0
        if playingTileCount != count {
            playingTileCount = count
        }
        let anyPlaying = count > 0
        let wasPlaying = isAnyTilePlaying
        if isAnyTilePlaying != anyPlaying {
            isAnyTilePlaying = anyPlaying
            if !wasPlaying && anyPlaying {
                onAnyTileStartedPlaying?()
            }
        }
    }

    private func syncHeroAndAudio() {
        if let current = heroTileID, visibleTiles.contains(where: { $0.id == current }) {
            applyAudioFocus(to: current)
            syncDualHeroWindow()
            return
        }
        heroTileID = visibleTiles.first?.id
        if let heroTileID {
            scheduler.noteHeroChanged(heroTileID, now: stageClock)
        }
        applyAudioFocus(to: heroTileID)
        syncDualHeroWindow()
    }

    private func applyAudioFocus(to activeHeroID: String?) {
        for tile in visibleTiles {
            let isHero = (tile.id == activeHeroID)
            tile.setIsHero(isHero)
            tile.transitionVolume(
                to: isHero ? 1.0 : 0.0,
                muted: globalMuted || !isHero,
                crossfadeEnabled: audioCrossfadeEnabled
            )
        }
    }

    private func syncDualHeroWindow() {
        if isStageActive && layoutStyle == .dualHero {
            let heroPlayer = visibleTiles.first(where: { $0.id == heroTileID })?.player
            dualHeroWindow.present(player: heroPlayer)
        } else {
            dualHeroWindow.close()
        }
    }

    private func buildCandidates() -> [DirectorCandidate] {
        visibleTiles.map { tile in
            let rec = favoritesStore.record(for: tile.url)
            let taste = feedsDoc.boostSimilarToFavorites
                ? tasteProfileStore.scoreCandidate(tags: tile.metadata.tags, channel: tile.metadata.uploader)
                : 0
            return DirectorCandidate(
                id: tile.id,
                duration: max(tile.duration, tile.metadata.duration ?? 0),
                curve: tile.activitySample(),
                bookmarkTimes: rec?.bookmarks.map(\.time) ?? [],
                tasteScore: taste
            )
        }
    }

    private func currentPlaybackTimes() -> [String: Double] {
        var times: [String: Double] = [:]
        for tile in visibleTiles {
            times[tile.id] = tile.latestPlaybackTime()
        }
        return times
    }

    private func startDirectorLoop() {
        guard directorTask == nil else { return }
        directorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isStageActive else { return }
                self.stageClock += 1
                self.tickDirector()
            }
        }
    }

    private func stopStageLoop() {
        directorTask?.cancel()
        directorTask = nil
    }

    private func tickDirector() {
        syncSchedulerConfig()
        let decision = scheduler.advance(
            now: stageClock,
            candidates: buildCandidates(),
            currentHeroID: heroTileID,
            playbackTimes: currentPlaybackTimes(),
            currentStyle: layoutStyle
        )
        applyDirectorDecision(decision)
        if let heroID = heroTileID,
           let hero = tilesByID[heroID],
           watchTracker.tick(
               heroID: heroID,
               isStageActive: isStageActive,
               isHeroPlaying: hero.isPlaying,
               deltaSeconds: 1.0
           ) {
            onRecordHeroWatch?(hero.url, hero.displayTitle, hero.latestPlaybackTime(), hero.duration)
        } else if heroTileID == nil {
            watchTracker.setHero(nil)
        }
    }

    private func applyDirectorDecision(_ decision: DirectorDecision) {
        isManualOverridePaused = decision.isPausedByManualOverride
        anticipation = decision.anticipation

        for (tileID, targetTime) in decision.preCueTargets {
            if let tile = tilesByID[tileID] {
                tile.seek(to: targetTime, tolerant: true)
            }
        }

        if let nextHero = decision.promotedHeroID {
            heroTileID = nextHero
            watchTracker.setHero(nextHero)
            applyAudioFocus(to: nextHero)
            syncDualHeroWindow()
        }

        if let suggestedStyle = decision.suggestedStyle, suggestedStyle != layoutStyle {
            layoutStyle = suggestedStyle
            syncDualHeroWindow()
        }
    }

    private func syncSchedulerConfig() {
        scheduler.config = DirectorConfig(
            mode: directorMode,
            minHoldSec: minHoldSec,
            maxHoldSec: maxHoldSec,
            cooldownSec: cooldownSec,
            randomIntervalSec: randomIntervalSec,
            preCueEnabled: preCueEnabled,
            anticipationWindowSec: ScenaTokens.Motion.wallAnticipationSeconds,
            styleDriftEnabled: styleDriftEnabled
        )
    }

    private func scheduleUndoToastExpiry() {
        toastTask?.cancel()
        let lifetime = ScenaTokens.Motion.wallUndoToastSeconds
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(lifetime))
            guard !Task.isCancelled else { return }
            self?.undoRecord = nil
        }
    }

    private func showStatus(_ message: String) {
        statusMessage = message
        context?.setStatusMessage(message)
        statusTask?.cancel()
        statusTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            if self?.statusMessage == message {
                self?.statusMessage = nil
            }
        }
    }

    static func isExplicitFavoritesDirOverride(
        savedPath: String,
        savedExplicitFlag: Bool?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let trimmed = savedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let savedExplicitFlag {
            return savedExplicitFlag
        }
        let expanded = URL(
            fileURLWithPath: (trimmed as NSString).expandingTildeInPath,
            isDirectory: true
        ).standardizedFileURL
        let legacyDefault = FavoritesStore.legacyRootDirectory(homeDirectory: homeDirectory)
            .appendingPathComponent("Favorites", isDirectory: true)
            .standardizedFileURL
        let preferredDefault = FavoritesStore.preferredDefaultRootDirectory(homeDirectory: homeDirectory)
            .appendingPathComponent("Favorites", isDirectory: true)
            .standardizedFileURL
        return expanded != legacyDefault && expanded != preferredDefault
    }

    private func loadSettings() {
        guard let saved = settingsStore?.load(TubeWallPersistedSettings.self) else { return }
        layoutStyle = saved.layoutStyle
        directorMode = saved.directorMode
        sourceMode = saved.sourceMode
        minHoldSec = saved.minHoldSec
        maxHoldSec = saved.maxHoldSec
        cooldownSec = saved.cooldownSec
        preCueEnabled = saved.preCueEnabled
        audioCrossfadeEnabled = saved.audioCrossfadeEnabled
        styleDriftEnabled = saved.styleDriftEnabled
        randomIntervalSec = saved.randomIntervalSec
        if !hasInjectedFavoritesRoot {
            let trimmedSavedFav = saved.favoritesDirPath.trimmingCharacters(in: .whitespacesAndNewlines)
            let isExplicit = Self.isExplicitFavoritesDirOverride(
                savedPath: trimmedSavedFav,
                savedExplicitFlag: saved.hasExplicitFavoritesDirOverride,
                homeDirectory: defaultHomeDirectory
            )
            hasExplicitFavoritesDirOverride = isExplicit
            let resolvedURL: URL
            if isExplicit, !trimmedSavedFav.isEmpty {
                let expanded = (trimmedSavedFav as NSString).expandingTildeInPath
                resolvedURL = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            } else {
                let resolvedRoot = FavoritesStore.resolveDefaultRootDirectory(homeDirectory: defaultHomeDirectory)
                resolvedURL = resolvedRoot.appendingPathComponent("Favorites", isDirectory: true).standardizedFileURL
            }
            if resolvedURL != favoritesStore.favoritesDirectory {
                let rootURL = resolvedURL.lastPathComponent == "Favorites"
                    ? resolvedURL.deletingLastPathComponent()
                    : resolvedURL
                favoritesStore = FavoritesStore(rootDirectory: rootURL, favoritesDirectory: resolvedURL)
            }
        }
        favoritesDirPath = favoritesStore.favoritesDirectory.path
        manualFolderURLs = saved.manualFolderPaths
            .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        globalMuted = saved.globalMuted
        knownCollections = saved.knownCollections
        isControlsPinned = saved.isControlsPinned ?? false
    }

    private func persistSettings() {
        let payload = TubeWallPersistedSettings(
            layoutStyle: layoutStyle,
            directorMode: directorMode,
            sourceMode: sourceMode,
            minHoldSec: minHoldSec,
            maxHoldSec: maxHoldSec,
            cooldownSec: cooldownSec,
            preCueEnabled: preCueEnabled,
            audioCrossfadeEnabled: audioCrossfadeEnabled,
            styleDriftEnabled: styleDriftEnabled,
            randomIntervalSec: randomIntervalSec,
            favoritesDirPath: favoritesDirPath,
            hasExplicitFavoritesDirOverride: hasExplicitFavoritesDirOverride,
            manualFolderPaths: manualFolderURLs.map(\.path),
            globalMuted: globalMuted,
            knownCollections: knownCollections,
            isControlsPinned: isControlsPinned
        )
        try? settingsStore?.save(payload)
    }
}

private extension WallTileController {
    func overlayInit(_ overlay: ExternalTimelineOverlay?) {
        self.activityOverlay = overlay
    }
}
