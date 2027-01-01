import AppKit
import Foundation
import Observation
import RatingsCore
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK

@MainActor
@Observable
public final class LibraryStore {
    nonisolated public static let avFoundationVideoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    nonisolated public static let libmpvVideoExtensions: Set<String> = ["mkv", "webm", "avi", "flv", "ts", "wmv", "ogv"]
    nonisolated public static let videoExtensions: Set<String> = LibMPVBackend.supportsVideoRendering ? avFoundationVideoExtensions.union(libmpvVideoExtensions) : avFoundationVideoExtensions
    nonisolated public static let unsupportedVideoExtensions: Set<String> = Set(["mkv", "webm", "avi", "flv", "wmv", "ts", "mpg", "mpeg", "ogv", "3gp", "rmvb"]).subtracting(videoExtensions)
    // Align with PlaybackFormatSupport.audioOnlyExtensions (adds aac; excludes ogg/opus until engine decodes them).
    nonisolated public static let audioExtensions: Set<String> = MediaFilenameParser.audioExtensions.subtracting(["ogg", "opus"])
    nonisolated public static let supportedExtensions: Set<String> = videoExtensions.union(audioExtensions)

    nonisolated public static func mediaKind(forExtension ext: String) -> LibraryMediaKind {
        audioExtensions.contains(ext.lowercased()) ? .audio : .video
    }

    public static let thumbnailCountLimit = 128
    public static let thumbnailCostLimitBytes = 64 * 1024 * 1024
    public static let maxConcurrentThumbnails = 4

    public private(set) var folderURLs: [URL] = []
    public private(set) var items: [LibraryVideoItem] = []
    public private(set) var unsupportedVideoCountByFolder: [String: Int] = [:]
    public private(set) var isScanning: Bool = false
    public private(set) var thumbnailRevision: Int = 0
    public var tmdbRevision: Int = 0
    public var ratingsRevision: Int = 0
    public enum PendingDeepLinkSheet: Sendable {
        case detail
        case fixMatch
    }

    public var searchQuery: String = ""
    public var selectedFilter: LibraryFilter = .allMedia
    public var selectedFolderPath: String?
    public var activeDetailItemID: String?
    public var activeFixMatchItemID: String?
    public var pendingDeepLinkSheet: PendingDeepLinkSheet?
    public var sortMode: LibrarySortMode = .title {
        didSet { if oldValue != sortMode { persistState() } }
    }
    public var tmdbLanguageCode: String? {
        didSet { if oldValue != tmdbLanguageCode { persistState() } }
    }

    @ObservationIgnored
    private let thumbnailCache = NSCache<NSString, NSImage>()
    @ObservationIgnored
    private var activeThumbnailJobs: Int = 0
    @ObservationIgnored
    private var thumbnailWaiters: [CheckedContinuation<Void, Never>] = []

    @ObservationIgnored
    let secretStore: any SecretStore
    @ObservationIgnored
    var appSupportDirOverride: URL?
    @ObservationIgnored
    public var tmdbClient: TMDbClient?
    @ObservationIgnored
    public var ratingsService: RatingsService?
    @ObservationIgnored
    public var onOpenRatingURL: ((URL) -> Void)?
    @ObservationIgnored
    public var onOpenAvailabilityProvider: ((WatchAvailabilityProvider) -> Void)?
    @ObservationIgnored
    public var isChannelPluginEnabled: ((String) -> Bool)?

    var manualOverridesByPath: [String: LibraryMatchOverride] = [:]
    var manualOverridesByShowKey: [String: LibraryMatchOverride] = [:]

    public var thumbnailCacheCountLimit: Int { thumbnailCache.countLimit }
    public var thumbnailCacheTotalCostLimit: Int { thumbnailCache.totalCostLimit }

    // Fallback in-memory playback map used ONLY when running detached without a host context.
    private var detachedPositionsByPath: [String: Double] = [:]
    private var detachedDurationsByPath: [String: Double] = [:]
    private var detachedCompletedPaths: Set<String> = []
    private var detachedWatchedDates: [String: Date] = [:]
    var settingsStore: PluginSettingsStore?
    private weak var context: PluginHostContext?
    private var activeScanTask: Task<Void, Never>?
    @ObservationIgnored
    private var scanGeneration: UInt64 = 0

    public init(
        secretStore: any SecretStore = KeychainSecretStore(service: KeychainSecretStore.tmdbService),
        appSupportDir: URL? = nil
    ) {
        self.secretStore = secretStore
        self.appSupportDirOverride = appSupportDir
        thumbnailCache.countLimit = Self.thumbnailCountLimit
        thumbnailCache.totalCostLimit = Self.thumbnailCostLimitBytes
        if let appSupportDir {
            Self.configureDurationCache(supportDirectory: appSupportDir)
        }
    }

    public func cachedThumbnail(for id: String, role: ArtworkRole = .poster) -> NSImage? {
        _ = thumbnailRevision
        let key = SidecarArtworkResolver.cacheKey(for: id, role: role)
        return thumbnailCache.object(forKey: key as NSString)
    }

    public func storeThumbnail(_ image: NSImage, for id: String, role: ArtworkRole = .poster) {
        let key = SidecarArtworkResolver.cacheKey(for: id, role: role)
        thumbnailCache.setObject(image, forKey: key as NSString, cost: Self.estimatedImageByteCost(image))
        thumbnailRevision += 1
    }

    func invalidateThumbnails(for id: String) {
        for role in [ArtworkRole.poster, .backdrop, .frame] {
            thumbnailCache.removeObject(forKey: SidecarArtworkResolver.cacheKey(for: id, role: role) as NSString)
        }
        thumbnailRevision += 1
    }

    func clearThumbnailCache() {
        thumbnailCache.removeAllObjects()
        thumbnailRevision += 1
    }

    func isItemHidden(_ path: String) -> Bool {
        context?.isPathHidden(path) == true
    }

    func replaceItems(_ updated: [LibraryVideoItem]) {
        items = updated
    }

    public func attach(context: PluginHostContext) {
        self.context = context
        self.settingsStore = context.settingsStore
        if let dir = resolvedAppSupportDir() {
            Self.configureDurationCache(supportDirectory: dir)
        }
        loadState()
        rescan()
    }

    public func detach() {
        persistState()
        activeScanTask?.cancel()
        activeScanTask = nil
        scanGeneration &+= 1
        isScanning = false
        context = nil
    }

    public func addFolder(_ url: URL) {
        let standardized = url.standardizedFileURL
        guard !folderURLs.contains(standardized) else { return }
        folderURLs.append(standardized)
        persistState()
        rescan()
    }

    public func removeFolder(_ url: URL) {
        folderURLs.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        if selectedFolderPath == url.standardizedFileURL.path { selectedFolderPath = nil }
        persistState()
        rescan()
    }

    public func promptAddFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = ScenaLocalized.libraryAddSourcePrompt
        panel.message = ScenaLocalized.libraryAddSourceMessage
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSApp?.activate(ignoringOtherApps: true)
            if let hostWindow = NSApp?.keyWindow ?? NSApp?.mainWindow,
               hostWindow.attachedSheet == nil {
                panel.beginSheetModal(for: hostWindow) { [weak self] response in
                    guard response == .OK, let url = panel.url else { return }
                    Task { @MainActor [weak self] in
                        self?.addFolder(url)
                    }
                }
            } else if panel.runModal() == .OK, let url = panel.url {
                self.addFolder(url)
            }
        }
    }

    public func openItem(_ item: LibraryVideoItem) {
        context?.open(url: item.url, startAt: item.isInProgress ? item.lastPosition : nil)
    }

    public func openFromStart(_ item: LibraryVideoItem) {
        context?.open(url: item.url, startAt: 0)
    }

    public func openInVideoWall(_ item: LibraryVideoItem) {
        context?.openInVideoWall(url: item.url)
    }

    public func revealInFinder(_ item: LibraryVideoItem) {
        guard FileManager.default.fileExists(atPath: item.url.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    public func setWatched(_ watched: Bool, for item: LibraryVideoItem) {
        let path = item.url.standardizedFileURL.path
        if let context {
            context.setWatched(watched, for: item.url, duration: item.duration)
            syncItemFromHost(at: path)
        } else {
            if watched {
                detachedPositionsByPath[path] = max(item.duration, 1)
                detachedCompletedPaths.insert(path)
                detachedWatchedDates[path] = Date()
            } else {
                detachedPositionsByPath[path] = 0
                detachedCompletedPaths.remove(path)
            }
            if let idx = items.firstIndex(where: { $0.id == path }) {
                let existing = items[idx]
                items[idx] = existing.updatingPlayback(
                    duration: existing.duration,
                    lastPosition: watched ? max(existing.duration, 1) : 0,
                    isCompleted: watched,
                    lastWatchedAt: watched ? Date() : existing.lastWatchedAt
                )
            }
        }
    }

    public func hideFolder(for item: LibraryVideoItem) {
        context?.hideFolder(item.url.deletingLastPathComponent().standardizedFileURL.path)
        refreshHiddenPrivacy()
    }

    public func refreshHiddenPrivacy() {
        guard let context else { return }
        let removed = items.filter { context.isPathHidden($0.url.path) }
        items.removeAll { context.isPathHidden($0.url.path) }
        for item in removed {
            for role in [ArtworkRole.poster, .backdrop, .frame] {
                thumbnailCache.removeObject(forKey: SidecarArtworkResolver.cacheKey(for: item.id, role: role) as NSString)
            }
        }
        if !removed.isEmpty { thumbnailRevision += 1 }
    }

    public func refreshFromHost() {
        guard let context else { return }
        items = items
            .filter { !context.isPathHidden($0.url.path) }
            .map { existing in
                guard let state = context.playbackState(for: existing.url) else { return existing }
                return existing.updatingPlayback(
                    duration: state.duration > 0 ? state.duration : existing.duration,
                    lastPosition: state.position,
                    isCompleted: state.isCompleted,
                    lastWatchedAt: state.lastWatchedAt
                )
            }
    }

    public func updatePlaybackPosition(url: URL, time: Double, duration: Double, force: Bool = false) {
        guard time.isFinite else { return }
        let path = url.standardizedFileURL.path
        let newPosition = max(0, time)
        let incomingDuration = (duration.isFinite && duration > 0) ? duration : 0
        if context == nil {
            detachedPositionsByPath[path] = newPosition
            if incomingDuration > 0 { detachedDurationsByPath[path] = incomingDuration }
            detachedWatchedDates[path] = Date()
        }
        guard let idx = items.firstIndex(where: { $0.url.standardizedFileURL.path == path }) else { return }
        let existing = items[idx]
        let newDuration = incomingDuration > 0 ? incomingDuration : existing.duration
        let hostState = context?.playbackState(for: existing.url)
        let effectivePosition = hostState?.position ?? newPosition
        let completed = hostState?.isCompleted ?? (newDuration > 0 && (effectivePosition / newDuration) >= 0.95)
        let shouldUpdate = force || existing.lastWatchedAt == nil || completed != existing.isCompleted
            || (incomingDuration > 0 && abs(newDuration - existing.duration) >= 1.0)
            || abs(effectivePosition - existing.lastPosition) >= 2.0
        guard shouldUpdate else { return }
        items[idx] = existing.updatingPlayback(
            duration: newDuration,
            lastPosition: effectivePosition,
            isCompleted: completed,
            lastWatchedAt: hostState?.lastWatchedAt ?? Date()
        )
    }

    public var visibleItems: [LibraryVideoItem] {
        guard let context else { return items }
        return items.filter { !context.isPathHidden($0.url.path) }
    }

    public func itemCount(inFolder folderPath: String) -> Int {
        let standardized = URL(fileURLWithPath: folderPath).standardizedFileURL.path
        return visibleItems.reduce(0) { $0 + ($1.folderURL.standardizedFileURL.path == standardized ? 1 : 0) }
    }

    public var movieItems: [LibraryVideoItem] { LibraryGrouping.movies(from: scopedItems) }
    public var videoItems: [LibraryVideoItem] { visibleItems.filter { $0.mediaKind == .video } }
    public var audioItems: [LibraryVideoItem] { LibraryGrouping.audio(from: scopedItems) }
    public var tvShowGroups: [LibraryTVShowGroup] { LibraryGrouping.tvShows(from: scopedItems) }
    public var filteredMovies: [LibraryVideoItem] { sortItems(matchingSearch(movieItems), by: sortMode) }
    public var filteredAudio: [LibraryVideoItem] { sortItems(matchingSearch(audioItems), by: sortMode) }
    public var filteredTVShows: [LibraryTVShowGroup] { sortShows(matchingShowSearch(tvShowGroups), by: sortMode) }
    public var continueWatchingItems: [LibraryVideoItem] {
        sortItems(visibleItems.filter(\.isInProgress), by: .recentlyWatched)
    }

    public var filteredItems: [LibraryVideoItem] {
        var result = scopedItems
        switch selectedFilter {
        case .allMedia: break
        case .movies: result = LibraryGrouping.movies(from: result)
        case .tvShows: result = result.filter { $0.mediaKind == .video && $0.parsedKind == .episode }
        case .audio: result = LibraryGrouping.audio(from: result)
        case .continueWatching: result = result.filter(\.isInProgress)
        }
        return sortItems(matchingSearch(result), by: sortMode)
    }

    private var scopedItems: [LibraryVideoItem] {
        guard let folderPath = selectedFolderPath else { return visibleItems }
        return visibleItems.filter { $0.folderURL.standardizedFileURL.path == folderPath }
    }

    private func matchingSearch(_ list: [LibraryVideoItem]) -> [LibraryVideoItem] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return list }
        return list.filter { item in
            item.displayTitle.localizedCaseInsensitiveContains(trimmed)
                || item.title.localizedCaseInsensitiveContains(trimmed)
                || (item.originalTitle?.localizedCaseInsensitiveContains(trimmed) == true)
                || (item.showTitle?.localizedCaseInsensitiveContains(trimmed) == true)
                || item.fileExtension.localizedCaseInsensitiveContains(trimmed)
                || item.genres.contains(where: { $0.localizedCaseInsensitiveContains(trimmed) })
        }
    }

    private func matchingShowSearch(_ list: [LibraryTVShowGroup]) -> [LibraryTVShowGroup] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return list }
        return list.filter { show in
            show.title.localizedCaseInsensitiveContains(trimmed)
                || (show.originalTitle?.localizedCaseInsensitiveContains(trimmed) == true)
                || show.genres.contains(where: { $0.localizedCaseInsensitiveContains(trimmed) })
        }
    }

    public func rescan() {
        activeScanTask?.cancel()
        scanGeneration &+= 1
        let generation = scanGeneration
        isScanning = true
        let folders = folderURLs
        let fallbackPositions = detachedPositionsByPath
        let fallbackDurations = detachedDurationsByPath

        activeScanTask = Task { [weak self] in
            defer {
                if let self, self.scanGeneration == generation {
                    self.isScanning = false
                }
            }
            // 1. Enumerate candidate paths only (zero .nfo, sidecar, or metadata reads).
            let enumeration = await Task.detached(priority: .utility) {
                Self.enumerateMediaCandidatesWithUnsupported(in: folders)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.unsupportedVideoCountByFolder = enumeration.unsupportedByFolder

            // 2. Filter hidden folders BEFORE parsing .nfo, resolving sidecars, or reading tags.
            let visibleCandidates = enumeration.candidates.filter { !self.isItemHidden($0.url.path) }

            // 3. Hydrate metadata for visible files only.
            let discovered = await Self.hydrateCandidates(
                visibleCandidates,
                positions: fallbackPositions,
                durations: fallbackDurations
            )
            guard !Task.isCancelled else { return }

            let hydrated: [LibraryVideoItem] = discovered.compactMap { rawItem in
                if self.isItemHidden(rawItem.url.path) { return nil }
                let overridden = self.applyOverride(to: rawItem)
                if let state = self.context?.playbackState(for: overridden.url) {
                    return overridden.updatingPlayback(
                        duration: state.duration > 0 ? state.duration : overridden.duration,
                        lastPosition: state.position,
                        isCompleted: state.isCompleted,
                        lastWatchedAt: state.lastWatchedAt
                    )
                }
                return overridden.updatingPlayback(
                    duration: overridden.duration,
                    lastPosition: overridden.lastPosition,
                    isCompleted: self.detachedCompletedPaths.contains(overridden.id),
                    lastWatchedAt: self.detachedWatchedDates[overridden.id]
                )
            }
            self.items = hydrated
            if let pending = self.pendingDeepLinkSheet, let first = self.visibleItems.first {
                self.pendingDeepLinkSheet = nil
                switch pending {
                case .detail:
                    self.activeFixMatchItemID = nil
                    self.activeDetailItemID = first.id
                case .fixMatch:
                    self.activeDetailItemID = nil
                    self.activeFixMatchItemID = first.id
                }
            } else if self.pendingDeepLinkSheet != nil {
                self.pendingDeepLinkSheet = nil
            }
        }
    }

    private func syncItemFromHost(at path: String) {
        guard let context, let idx = items.firstIndex(where: { $0.id == path }),
              let state = context.playbackState(for: items[idx].url) else { return }
        items[idx] = items[idx].updatingPlayback(
            duration: state.duration > 0 ? state.duration : items[idx].duration,
            lastPosition: state.position,
            isCompleted: state.isCompleted,
            lastWatchedAt: state.lastWatchedAt
        )
    }

    public func loadThumbnailIfNeeded(for item: LibraryVideoItem, role: ArtworkRole = .poster) async -> NSImage? {
        let key = SidecarArtworkResolver.cacheKey(for: item.id, role: role) as NSString
        if let hit = thumbnailCache.object(forKey: key) { return hit }
        guard !Task.isCancelled, !isItemHidden(item.url.path) else { return nil }
        await acquireThumbnailSlot()
        defer { releaseThumbnailSlot() }
        guard !Task.isCancelled, !isItemHidden(item.url.path) else { return nil }
        if let hit = thumbnailCache.object(forKey: key) { return hit }
        guard let image = await loadArtworkForRole(item: item, role: role),
              !Task.isCancelled, !isItemHidden(item.url.path) else { return nil }
        storeThumbnail(image, for: item.id, role: role)
        return image
    }

    private func acquireThumbnailSlot() async {
        if activeThumbnailJobs < Self.maxConcurrentThumbnails {
            activeThumbnailJobs += 1
            return
        }
        await withCheckedContinuation { continuation in
            thumbnailWaiters.append(continuation)
        }
    }

    private func releaseThumbnailSlot() {
        if !thumbnailWaiters.isEmpty {
            thumbnailWaiters.removeFirst().resume()
        } else {
            activeThumbnailJobs = max(0, activeThumbnailJobs - 1)
        }
    }

    private func loadState() {
        guard let state = settingsStore?.load(LibraryPersistedState.self) else { return }
        folderURLs = state.folderPaths
            .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        if let savedSort = state.sortMode { sortMode = savedSort }
        manualOverridesByPath = state.manualOverridesByPath ?? [:]
        manualOverridesByShowKey = state.manualOverridesByShowKey ?? [:]
        tmdbLanguageCode = state.tmdbLanguageCode

        let legacyPos = state.legacyPositionsByPath ?? [:]
        let legacyDur = state.legacyDurationsByPath ?? [:]
        if !legacyPos.isEmpty || !legacyDur.isEmpty {
            if let context {
                context.importLegacyPositions(legacyPos, durations: legacyDur)
                persistState()
            } else {
                detachedPositionsByPath = legacyPos
                detachedDurationsByPath = legacyDur
            }
        }
    }

    func persistState() {
        guard let settingsStore else { return }
        let state = LibraryPersistedState(
            folderPaths: folderURLs.map(\.path),
            sortMode: sortMode,
            manualOverridesByPath: manualOverridesByPath,
            manualOverridesByShowKey: manualOverridesByShowKey,
            tmdbLanguageCode: tmdbLanguageCode
        )
        try? settingsStore.save(state)
    }
}
