import AppKit
import Darwin
import Foundation
import Observation
import TubeWallCore
import ScenaDesignSystem
import ScenaPluginSDK

@MainActor
@Observable
public final class WallStageController {
    nonisolated static let supportedExtensions: Set<String> = [
        "mp4", "mov", "m4v"
    ]
    nonisolated static let unsupportedVideoExtensions: Set<String> = [
        "mkv", "webm", "avi", "flv", "wmv", "ts", "mpg", "mpeg", "ogv", "3gp", "rmvb"
    ]
    nonisolated public static let maxScanDepth = 4
    nonisolated public static let maxScanEntries = 20_000
    nonisolated static let subprocessQueue = DispatchQueue(
        label: "com.scenaplayer.tubewall.subprocess",
        qos: .utility,
        attributes: .concurrent
    )
    nonisolated static let pipeReadChunkBytes = 65536
    struct SidecarCacheKey: Hashable, Sendable {
        let path: String
        let size: Int64
        let modifiedAt: Date?
    }
    final class SidecarMetadataCache: @unchecked Sendable {
        private let lock = NSLock()
        private let maxEntries: Int
        private var entries: [SidecarCacheKey: SidecarMetadata] = [:]
        private var order: [SidecarCacheKey] = []

        init(maxEntries: Int) {
            self.maxEntries = maxEntries
        }

        func get(_ key: SidecarCacheKey) -> SidecarMetadata? {
            lock.lock()
            defer { lock.unlock() }
            guard let hit = entries[key] else { return nil }
            if let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
            }
            order.append(key)
            return hit
        }

        func set(_ value: SidecarMetadata, for key: SidecarCacheKey) {
            lock.lock()
            defer { lock.unlock() }
            if let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
            }
            entries[key] = value
            order.append(key)
            while order.count > maxEntries {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }
    }
    nonisolated static let maxSidecarCacheEntries = 512
    nonisolated static let sidecarCache = SidecarMetadataCache(maxEntries: maxSidecarCacheEntries)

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

    public internal(set) var visibleTiles: [WallTileController] = []
    public internal(set) var playingTileCount: Int = 0
    public internal(set) var isAnyTilePlaying: Bool = false
    public internal(set) var allCandidateCount: Int = 0
    public internal(set) var heroTileID: String?
    public internal(set) var anticipation: AnticipationCue?
    public internal(set) var isManualOverridePaused: Bool = false
    public internal(set) var undoRecord: TrashUndoRecord?
    public internal(set) var statusMessage: String?
    public internal(set) var isStageActive: Bool = false
    public internal(set) var isFetchingFeeds: Bool = false
    public internal(set) var lastFeedFetchAt: Date?
    public internal(set) var lastFeedError: String?
    public internal(set) var isResolvingStream: Bool = false
    public var streamErrorMessage: String?
    public var isStreamSheetPresented: Bool = false
    public var streamURLDraft: String = ""
    public var isShortcutsPopoverPresented: Bool = false
    public var pendingRenameCollection: String?

    public var feedsDoc: TubeWallFeedsDocument
    public private(set) var externalProviders: [ExternalFeedProviderSpec] = []
    public internal(set) var manualFolderURLs: [URL] = []
    public internal(set) var streamItems: [StreamTileItem] = []

    public internal(set) var favoritesStore: FavoritesStore
    public let tasteProfileStore: TasteProfileStore
    public let feedConfigStore: FeedConfigStore
    public let dualHeroWindow = DualHeroWindowController()

    @ObservationIgnored
    public var onRecordHeroWatch: (@MainActor (_ url: URL, _ title: String, _ position: Double, _ duration: Double) -> Void)?
    @ObservationIgnored
    public var onAnyTileStartedPlaying: (@MainActor () -> Void)?
    @ObservationIgnored
    public var onRequestExit: (@MainActor () -> Void)?
    public var shuffledOrderIDs: [String] = []
    @ObservationIgnored
    public var launchdPlistURL: URL
    @ObservationIgnored
    public var allowLaunchctl: Bool
    @ObservationIgnored
    public var launchctlRunner: (([String]) -> Int32)?
    @ObservationIgnored
    public var inactiveTeardownGrace: Duration = .seconds(10)

    public var liveTileCount: Int { tilesByID.count }

    let hasInjectedFavoritesRoot: Bool
    var hasExplicitFavoritesDirOverride: Bool = false
    var defaultHomeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    let scheduler = DirectorScheduler()
    var watchTracker = TubeWallWatchTracker()
    var tilesByID: [String: WallTileController] = [:]
    var inspectedIDs: Set<String> = []
    var directorTask: Task<Void, Never>?
    private var inactiveTeardownTask: Task<Void, Never>?
    var refreshTask: Task<Void, Never>?
    var refreshGeneration: Int = 0
    var pendingFocusHeroURL: URL?
    var streamResolveTask: Task<Void, Never>?
    var toastTask: Task<Void, Never>?
    var statusTask: Task<Void, Never>?
    var stageClock: Double = 0
    var settingsStore: PluginSettingsStore?
    weak var context: PluginHostContext?
    var favoritesRevision: Int = 0
    var launchdSyncGeneration: Int = 0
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

    public func hideAndMuteForEscape() {
        globalMuted = true
        applyAudioFocus(to: nil)
        pauseAllTiles()
        persistSettings()
        if let onRequestExit {
            onRequestExit()
        } else {
            setStageActive(false)
        }
    }

    public func randomizeTileOrder() {
        let currentIDs = visibleTiles.map(\.id)
        guard currentIDs.count > 1 else {
            showStatus(ScenaLocalized.wallStatusNeedTwoTilesToRandomize)
            return
        }
        let shuffled = WallGeometry.shuffle(currentIDs)
        shuffledOrderIDs = shuffled
        let byID = Dictionary(uniqueKeysWithValues: visibleTiles.map { ($0.id, $0) })
        visibleTiles = shuffled.compactMap { byID[$0] }
        syncHeroAndAudio()
        showStatus(ScenaLocalized.wallStatusRandomizedTileOrder)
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

    static let directStreamExtensions: Set<String> = ["mp4", "m4v", "mov", "m3u8"]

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

}
