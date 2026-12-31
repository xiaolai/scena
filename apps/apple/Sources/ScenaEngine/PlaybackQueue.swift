import Foundation
import Observation
import RatingsCore

public enum PlaybackRepeatMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case off
    case all
    case one

    public var id: String { rawValue }

    public var next: PlaybackRepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
}

private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

public struct PlaybackQueueItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let url: URL
    public let title: String
    public var duration: Double?
    public let isPrivate: Bool

    public init(
        id: String? = nil,
        url: URL,
        title: String? = nil,
        duration: Double? = nil,
        isPrivate: Bool = false
    ) {
        let canonical = url.standardizedFileURL
        self.id = id ?? (canonical.isFileURL ? canonical.path : canonical.absoluteString)
        self.url = canonical
        let stem = canonical.deletingPathExtension().lastPathComponent
        self.title = title ?? (stem.isEmpty ? canonical.lastPathComponent : stem)
        self.duration = duration
        self.isPrivate = isPrivate
    }
}

public enum PlaybackQueueDiscovery {
    public static let maxEntries = 500

    public struct DiscoveryResult: Sendable, Equatable {
        public let items: [PlaybackQueueItem]
        public let isPrivateSession: Bool
    }

    /// Scans only the direct parent directory (`skipsHiddenFiles`, capped at 500),
    /// sorted naturally via `localizedStandardCompare` (`E2 < E10`).
    /// Enforces `hiddenFolderPaths`: if the current file is inside a hidden folder,
    /// in-memory sibling navigation stays enabled with `isPrivateSession = true` (never persisted);
    /// otherwise hidden siblings are excluded completely.
    public static func discoverSiblings(
        for url: URL,
        isPathHidden: (String) -> Bool,
        fileManager: FileManager = .default
    ) -> DiscoveryResult {
        guard url.isFileURL else {
            return DiscoveryResult(items: [], isPrivateSession: false)
        }
        let targetURL = url.standardizedFileURL
        let currentHidden = isPathHidden(targetURL.path)
        let parentURL = targetURL.deletingLastPathComponent()

        let entries: [URL]
        do {
            entries = try fileManager.contentsOfDirectory(
                at: parentURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            return DiscoveryResult(
                items: [PlaybackQueueItem(url: targetURL, isPrivate: currentHidden)],
                isPrivateSession: currentHidden
            )
        }

        let filtered = entries.filter { candidate in
            let ext = candidate.pathExtension.lowercased()
            guard PlaybackFormatSupport.allSupportedExtensions.contains(ext) else {
                return false
            }
            if let values = try? candidate.resourceValues(forKeys: [.isRegularFileKey]),
               values.isRegularFile == false {
                return false
            }
            let stdPath = candidate.standardizedFileURL.path
            if !currentHidden && isPathHidden(stdPath) {
                return false
            }
            return true
        }

        let sorted = filtered.sorted { lhs, rhs in
            let order = lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent)
            if order != .orderedSame {
                return order == .orderedAscending
            }
            return lhs.path < rhs.path
        }

        var capped = Array(sorted.prefix(maxEntries))
        if !capped.contains(where: { $0.standardizedFileURL == targetURL }) {
            if sorted.contains(where: { $0.standardizedFileURL == targetURL }) || fileManager.fileExists(atPath: targetURL.path) {
                if capped.count >= maxEntries && !capped.isEmpty {
                    capped.removeLast()
                }
                capped.append(targetURL)
                capped.sort { lhs, rhs in
                    let order = lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent)
                    if order != .orderedSame {
                        return order == .orderedAscending
                    }
                    return lhs.path < rhs.path
                }
            }
        }

        let items = capped.map { PlaybackQueueItem(url: $0, isPrivate: currentHidden) }
        return DiscoveryResult(items: items, isPrivateSession: currentHidden)
    }
}

@MainActor
@Observable
public final class PlaybackQueue {
    public private(set) var items: [PlaybackQueueItem] = []
    public private(set) var currentIndex: Int?
    public private(set) var isCurrentSessionPrivate: Bool = false
    public var autoNextEnabled: Bool
    public var repeatMode: PlaybackRepeatMode
    public private(set) var shuffleEnabled: Bool = false

    @ObservationIgnored
    private var originalOrder: [PlaybackQueueItem] = []
    @ObservationIgnored
    private var discoveryTask: Task<Void, Never>?
    @ObservationIgnored
    private var generation: Int = 0

    public init(autoNextEnabled: Bool = true, repeatMode: PlaybackRepeatMode = .off) {
        self.autoNextEnabled = autoNextEnabled
        self.repeatMode = repeatMode
    }

    public var currentItem: PlaybackQueueItem? {
        guard let idx = currentIndex, items.indices.contains(idx) else { return nil }
        return items[idx]
    }

    public var previousItem: PlaybackQueueItem? {
        guard let idx = currentIndex else { return nil }
        if idx > 0, items.indices.contains(idx - 1) {
            return items[idx - 1]
        }
        if repeatMode == .all, items.count > 1 {
            return items.last
        }
        return nil
    }

    public var nextItem: PlaybackQueueItem? {
        guard let idx = currentIndex else { return nil }
        if items.indices.contains(idx + 1) {
            return items[idx + 1]
        }
        if repeatMode == .all, items.count > 1 {
            return items.first
        }
        return nil
    }

    public var hasPrevious: Bool { previousItem != nil }
    public var hasNext: Bool { nextItem != nil }

    @discardableResult
    public func cycleRepeatMode() -> PlaybackRepeatMode {
        repeatMode = repeatMode.next
        return repeatMode
    }

    public func setShuffleEnabled(_ enabled: Bool, seed: UInt64? = nil) {
        guard shuffleEnabled != enabled else { return }
        let activeID = currentItem?.id
        shuffleEnabled = enabled
        if enabled {
            originalOrder = items
            guard items.count > 1 else { return }
            let resolvedSeed = seed ?? UInt64.random(in: UInt64.min...UInt64.max)
            var rng = SplitMix64(seed: resolvedSeed)
            if let active = currentItem {
                var others = items.filter { $0.id != active.id }
                others.shuffle(using: &rng)
                items = [active] + others
                currentIndex = 0
            } else {
                var shuffled = items
                shuffled.shuffle(using: &rng)
                items = shuffled
                currentIndex = shuffled.isEmpty ? nil : 0
            }
        } else {
            if !originalOrder.isEmpty {
                items = originalOrder
                originalOrder = []
            }
            currentIndex = activeID.flatMap { id in items.firstIndex(where: { $0.id == id }) }
                ?? (items.isEmpty ? nil : 0)
        }
    }

    public func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty else { return }
        let activeID = currentItem?.id
        let validIndices = source.filter { items.indices.contains($0) }.sorted()
        guard !validIndices.isEmpty else { return }

        let moving = validIndices.map { items[$0] }
        let removedSet = Set(validIndices)
        var remaining = items.enumerated().compactMap { removedSet.contains($0.offset) ? nil : $0.element }
        let removedBeforeDest = validIndices.filter { $0 < destination }.count
        let clampedDest = max(0, min(remaining.count, destination - removedBeforeDest))
        remaining.insert(contentsOf: moving, at: clampedDest)
        items = remaining
        if !shuffleEnabled {
            originalOrder = []
        } else if !originalOrder.isEmpty {
            let movingIDs = Set(moving.map(\.id))
            var updatedOriginal = originalOrder.filter { !movingIDs.contains($0.id) }
            if clampedDest + moving.count < items.count {
                let anchorID = items[clampedDest + moving.count].id
                if let anchorIdx = updatedOriginal.firstIndex(where: { $0.id == anchorID }) {
                    updatedOriginal.insert(contentsOf: moving, at: anchorIdx)
                } else {
                    updatedOriginal.append(contentsOf: moving)
                }
            } else {
                updatedOriginal.append(contentsOf: moving)
            }
            originalOrder = updatedOriginal
        }
        currentIndex = activeID.flatMap { id in items.firstIndex(where: { $0.id == id }) }
    }

    @discardableResult
    public func remove(id: String) -> PlaybackQueueItem? {
        guard let removeIdx = items.firstIndex(where: { $0.id == id }) else { return nil }
        let activeID = currentItem?.id
        let removed = items.remove(at: removeIdx)
        originalOrder.removeAll { $0.id == id }
        if items.isEmpty {
            currentIndex = nil
            isCurrentSessionPrivate = false
        } else if activeID == id {
            currentIndex = min(removeIdx, items.count - 1)
        } else {
            currentIndex = activeID.flatMap { target in items.firstIndex(where: { $0.id == target }) }
        }
        return removed
    }

    public func append(_ item: PlaybackQueueItem) {
        if items.contains(where: { $0.id == item.id }) {
            return
        }
        items.append(item)
        if shuffleEnabled {
            originalOrder.append(item)
        }
        if currentIndex == nil {
            currentIndex = 0
        }
        if item.isPrivate {
            isCurrentSessionPrivate = true
        }
    }

    /// Returns queue file paths safe to persist. Strictly empty for hidden-folder sessions.
    public func persistableSnapshot() -> [String] {
        guard !isCurrentSessionPrivate else { return [] }
        return items.filter { !$0.isPrivate }.map { $0.url.path }
    }

    public func rebuildSync(for url: URL, isPathHidden: (String) -> Bool) {
        discoveryTask?.cancel()
        generation += 1
        let result = PlaybackQueueDiscovery.discoverSiblings(for: url, isPathHidden: isPathHidden)
        applyResult(result, activeURL: url)
    }

    nonisolated public static func matchesHiddenFolder(_ rawPath: String, canonicalHiddenFolders: [String]) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !canonicalHiddenFolders.isEmpty else { return false }
        let bridge = try! ScenaCoreBridge.requireShared()
        guard let res = try? bridge.dispatch(
            op: "watch_history.is_path_hidden",
            payload: ["path": trimmed, "hiddenFolders": canonicalHiddenFolders]
        ),
        let hidden = res["hidden"] as? Bool else {
            return false
        }
        return hidden
    }

    public func rebuild(for url: URL, hiddenFolderPaths: [String]) {
        discoveryTask?.cancel()
        generation += 1
        let gen = generation
        let targetURL = url.standardizedFileURL
        guard targetURL.isFileURL else {
            items = []
            currentIndex = nil
            isCurrentSessionPrivate = false
            return
        }
        let canonicalFolders = hiddenFolderPaths.map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
        }
        let isHidden: @Sendable (String) -> Bool = { path in
            Self.matchesHiddenFolder(path, canonicalHiddenFolders: canonicalFolders)
        }
        let parentMatchesExisting = items.first.map { $0.url.deletingLastPathComponent() == targetURL.deletingLastPathComponent() } ?? false
        if parentMatchesExisting, let existingIdx = items.firstIndex(where: { $0.url == targetURL }) {
            currentIndex = existingIdx
            isCurrentSessionPrivate = isHidden(targetURL.path)
            return
        }
        let currentHidden = isHidden(targetURL.path)
        shuffleEnabled = false
        originalOrder = []
        items = [PlaybackQueueItem(url: targetURL, isPrivate: currentHidden)]
        currentIndex = 0
        isCurrentSessionPrivate = currentHidden

        discoveryTask = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .utility) {
                PlaybackQueueDiscovery.discoverSiblings(for: targetURL, isPathHidden: isHidden)
            }.value
            guard let self, !Task.isCancelled, self.generation == gen else { return }
            self.applyResult(result, activeURL: targetURL)
        }
    }

    private func applyResult(_ result: PlaybackQueueDiscovery.DiscoveryResult, activeURL: URL) {
        let std = activeURL.standardizedFileURL
        self.shuffleEnabled = false
        self.originalOrder = []
        self.items = result.items
        self.isCurrentSessionPrivate = result.isPrivateSession
        self.currentIndex = result.items.firstIndex(where: { $0.url == std })
    }

    public func updateDuration(_ duration: Double, for url: URL) {
        guard duration.isFinite, duration > 0 else { return }
        let std = url.standardizedFileURL
        if let idx = items.firstIndex(where: { $0.url == std }) {
            items[idx].duration = duration
        }
        if let origIdx = originalOrder.firstIndex(where: { $0.url == std }) {
            originalOrder[origIdx].duration = duration
        }
    }

    public func selectItem(id: String) -> PlaybackQueueItem? {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return nil }
        currentIndex = idx
        return items[idx]
    }

    public func stepNext(wrap: Bool = false) -> PlaybackQueueItem? {
        guard let idx = currentIndex else { return nil }
        if items.indices.contains(idx + 1) {
            currentIndex = idx + 1
            return items[idx + 1]
        }
        if wrap || repeatMode == .all, !items.isEmpty, (wrap || items.count > 1) {
            currentIndex = 0
            return items[0]
        }
        return nil
    }

    public func stepPrevious(wrap: Bool = false) -> PlaybackQueueItem? {
        guard let idx = currentIndex else { return nil }
        if idx > 0, items.indices.contains(idx - 1) {
            currentIndex = idx - 1
            return items[idx - 1]
        }
        if wrap || repeatMode == .all, !items.isEmpty, (wrap || items.count > 1) {
            currentIndex = items.count - 1
            return items[items.count - 1]
        }
        return nil
    }

    public func clear() {
        discoveryTask?.cancel()
        discoveryTask = nil
        generation += 1
        shuffleEnabled = false
        originalOrder = []
        items = []
        currentIndex = nil
        isCurrentSessionPrivate = false
    }

    /// Replaces the queue with an explicit multi-file open/drop batch without auto-scanning sibling folders.
    public func setExplicitItems(_ urls: [URL], startAt: Int = 0, hiddenFolderPaths: [String] = []) {
        let canonicalFolders = hiddenFolderPaths.map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
        }
        let built = urls.map(\.standardizedFileURL).map { url in
            let isHidden = url.isFileURL && Self.matchesHiddenFolder(url.path, canonicalHiddenFolders: canonicalFolders)
            return PlaybackQueueItem(url: url, isPrivate: isHidden)
        }
        setExplicitItems(built, startAt: startAt)
    }

    /// Replaces the queue with explicit pre-built items (e.g. podcast show episodes with titles and durations).
    public func setExplicitItems(_ explicitItems: [PlaybackQueueItem], startAt: Int = 0) {
        discoveryTask?.cancel()
        discoveryTask = nil
        generation += 1
        shuffleEnabled = false
        originalOrder = []
        items = explicitItems
        if explicitItems.indices.contains(startAt) {
            currentIndex = startAt
        } else {
            currentIndex = explicitItems.isEmpty ? nil : 0
        }
        isCurrentSessionPrivate = currentItem?.isPrivate ?? false
    }
}
