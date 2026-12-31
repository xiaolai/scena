import Foundation
import Observation
import RatingsCore

/// Pure-Swift unified watch history store with zero-trace Hidden Folders exclusion.
/// Contains zero AppKit, WebKit, or AVFoundation imports so all invariants are unit-testable.
@MainActor
@Observable
public final class WatchHistoryStore {
    public static let currentSchemaVersion = 1
    public static let defaultMaxEntries = 200
    public static let completionThreshold = 0.95

    public let fileURL: URL
    public let thumbsDirectoryURL: URL
    public let maxEntries: Int

    public private(set) var isHistoryPaused: Bool = false
    public private(set) var hiddenFolderPaths: [String] = []
    public private(set) var entries: [WatchHistoryEntry] = []
    public private(set) var thumbnailRevision: Int = 0
    public private(set) var lastLoadError: String?
    public private(set) var lastSaveError: String?
    var didFailToLoadExistingFile: Bool = false
    var didBackupCorruptFile: Bool = false
    var canonicalHiddenFolders: [String] = []
    var canonicalPathCache: [String: String] = [:]
    static let maxCanonicalPathCacheEntries = 512
    static let asyncSaveDebounceSeconds: TimeInterval = 1.0
    private let ioQueue = DispatchQueue(label: "com.scenaplayer.watchhistory.io", qos: .utility)
    private var pendingAsyncSaveTask: Task<Void, Never>?

    public init(
        appSupportDir: URL = WatchHistoryStore.defaultAppSupportDirectory(),
        maxEntries: Int = WatchHistoryStore.defaultMaxEntries
    ) {
        self.fileURL = appSupportDir.appendingPathComponent("watch-history.json")
        self.thumbsDirectoryURL = appSupportDir.appendingPathComponent("history-thumbs", isDirectory: true)
        self.maxEntries = max(1, maxEntries)
        load()
    }

    public static func defaultAppSupportDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["SCENA_SUPPORT_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("Scena", isDirectory: true)
    }

    public func isPathHidden(_ rawPath: String) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !canonicalHiddenFolders.isEmpty else { return false }
        if let bridge = ScenaCoreBridge.shared,
           let res = try? bridge.dispatch(
               op: "watch_history.is_path_hidden",
               payload: ["path": trimmed, "hiddenFolders": canonicalHiddenFolders]
           ),
           let hidden = res["hidden"] as? Bool {
            return hidden
        }
        let candidate = cachedCanonicalPath(for: trimmed)
        return canonicalHiddenFolders.contains { folder in
            if folder == "/" {
                return candidate.hasPrefix("/")
            }
            let normalizedFolder = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
            guard !normalizedFolder.isEmpty else { return false }
            return candidate == normalizedFolder || candidate.hasPrefix(normalizedFolder + "/")
        }
    }

    public func shouldRecord(localPath: String?) -> Bool {
        if isHistoryPaused { return false }
        if let localPath, isPathHidden(localPath) { return false }
        return true
    }

    @discardableResult
    public func record(
        id: String,
        sourcePluginID: String,
        sourceKind: WatchSourceKind,
        title: String,
        subtitle: String? = nil,
        resumeTarget: String,
        artworkPathOrURL: String? = nil,
        coverAspect: String? = nil,
        coverProvenance: String? = nil,
        positionSeconds: Double? = nil,
        durationSeconds: Double? = nil,
        watchedAt: Date = Date(),
        incrementPlayCount: Bool = false,
        persist: Bool = true,
        persistAsync: Bool = false
    ) -> WatchHistoryEntry? {
        guard !isHistoryPaused else { return nil }

        let isLocal = sourceKind == .local || id.hasPrefix("file:") || (sourceKind == .tubeWall && resumeTarget.hasPrefix("/"))
        let effectiveTarget: String
        let effectiveID: String
        if isLocal {
            let canonical = Self.canonicalizePath(resumeTarget)
            guard !isPathHidden(canonical) else { return nil }
            effectiveTarget = canonical
            effectiveID = id.hasPrefix("file:") ? "file:\(canonical)" : id
        } else {
            effectiveTarget = resumeTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            effectiveID = id
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = cleanTitle.isEmpty ? effectiveTarget : cleanTitle
        let cleanPos = positionSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let cleanDur = durationSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }

        let cleanAspect = coverAspect?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedAspect = (cleanAspect?.isEmpty == true) ? nil : cleanAspect
        let cleanProvenance = coverProvenance?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedProvenance = (cleanProvenance?.isEmpty == true) ? nil : cleanProvenance

        let sanitizedArtwork = sanitizeArtwork(artworkPathOrURL)
        let resultEntry: WatchHistoryEntry
        if let idx = entries.firstIndex(where: { $0.id == effectiveID }) {
            var existing = entries[idx]
            if sourceKind == .webChannel {
                let incomingGeneric = Self.isGenericWebChannelTitle(finalTitle, channelName: subtitle ?? existing.subtitle, sourcePluginID: sourcePluginID, resumeTarget: effectiveTarget)
                let existingGeneric = Self.isGenericWebChannelTitle(existing.title, channelName: existing.subtitle ?? subtitle, sourcePluginID: sourcePluginID, resumeTarget: existing.resumeTarget)
                if !incomingGeneric || existingGeneric { existing.title = finalTitle }
            } else {
                existing.title = finalTitle
            }
            if let subtitle, !subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !Self.shouldPreserveExistingSubtitle(existing: existing.subtitle, incoming: subtitle) {
                existing.subtitle = subtitle
            }
            existing.resumeTarget = effectiveTarget
            if let normalizedAspect, existing.coverAspect == nil || existing.localThumbnailFilename == nil {
                existing.coverAspect = normalizedAspect
            }
            if let sanitizedArtwork {
                if let bridge = ScenaCoreBridge.shared {
                    var mergePayload: [String: Any] = ["incomingArtwork": sanitizedArtwork]
                    if let existingArt = existing.artworkPathOrURL { mergePayload["existingArtwork"] = existingArt }
                    if let existingProv = existing.coverProvenance { mergePayload["existingProvenance"] = existingProv }
                    if let existingAsp = existing.coverAspect { mergePayload["existingAspect"] = existingAsp }
                    if let normalizedProvenance { mergePayload["incomingProvenance"] = normalizedProvenance }
                    if let normalizedAspect { mergePayload["incomingAspect"] = normalizedAspect }
                    if let merged = try? bridge.dispatch(op: "watch_history.merge_cover", payload: mergePayload),
                       (merged["accepted"] as? Bool) == true {
                        existing.artworkPathOrURL = (merged["artworkPathOrUrl"] as? String) ?? sanitizedArtwork
                        existing.coverProvenance = (merged["coverProvenance"] as? String) ?? existing.coverProvenance
                        existing.coverAspect = (merged["coverAspect"] as? String) ?? existing.coverAspect
                    }
                } else {
                    let keepsLocalThumb = existing.localThumbnailFilename != nil && sanitizedArtwork.lowercased().hasPrefix("https://")
                    if !keepsLocalThumb {
                        let incomingRank = Self.incomingCoverProvenanceRank(normalizedProvenance)
                        let existingRank = Self.effectiveCoverProvenanceRank(for: existing)
                        if existing.artworkPathOrURL == nil || existingRank == 0 || incomingRank >= existingRank {
                            existing.artworkPathOrURL = sanitizedArtwork
                            if let normalizedProvenance {
                                existing.coverProvenance = normalizedProvenance
                            }
                            if let normalizedAspect {
                                existing.coverAspect = normalizedAspect
                            }
                        }
                    }
                }
            }
            if let cleanPos { existing.positionSeconds = cleanPos }
            if let cleanDur { existing.durationSeconds = cleanDur }
            if let pos = existing.positionSeconds, let dur = existing.durationSeconds, dur > 0 {
                existing.isCompleted = (pos / dur) >= Self.completionThreshold
            }
            existing.lastWatchedAt = max(existing.lastWatchedAt, watchedAt)
            if incrementPlayCount { existing.playCount += 1 }
            entries[idx] = existing
            resultEntry = existing
        } else {
            let completed: Bool
            if let cleanPos, let cleanDur, cleanDur > 0 {
                completed = (cleanPos / cleanDur) >= Self.completionThreshold
            } else {
                completed = false
            }
            let created = WatchHistoryEntry(
                id: effectiveID,
                sourcePluginID: sourcePluginID,
                sourceKind: sourceKind,
                title: finalTitle,
                subtitle: subtitle,
                resumeTarget: effectiveTarget,
                artworkPathOrURL: sanitizedArtwork,
                coverAspect: normalizedAspect,
                coverProvenance: sanitizedArtwork != nil ? normalizedProvenance : nil,
                positionSeconds: cleanPos,
                durationSeconds: cleanDur,
                lastWatchedAt: watchedAt,
                playCount: 1,
                isCompleted: completed
            )
            entries.append(created)
            resultEntry = created
        }

        sortAndTrimEntries()
        if persist { save(async: persistAsync) }
        return resultEntry
    }

    public func setHistoryPaused(_ paused: Bool) {
        guard isHistoryPaused != paused else { return }
        if !paused && didFailToLoadExistingFile && !didBackupCorruptFile {
            lastLoadError = "Cannot resume watch history: existing watch-history.json failed to load and backup failed. Clear history to reset."
            return
        }
        isHistoryPaused = paused
        if !paused {
            didFailToLoadExistingFile = false
            didBackupCorruptFile = false
            lastLoadError = nil
        }
        save()
    }

    @discardableResult
    public func addHiddenFolder(_ rawPath: String) -> [String] {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let canonical = Self.canonicalizePath(trimmed)
        if !hiddenFolderPaths.contains(canonical) {
            hiddenFolderPaths.append(canonical)
            hiddenFolderPaths.sort()
            rebuildCanonicalHiddenFolders()
        }
        let purgedIDs = purgeEntries(matchingFolder: canonical)
        save()
        return purgedIDs
    }

    public func removeHiddenFolder(_ rawPath: String) {
        let canonical = Self.canonicalizePath(rawPath)
        let before = hiddenFolderPaths.count
        hiddenFolderPaths.removeAll { Self.canonicalizePath($0) == canonical }
        if hiddenFolderPaths.count != before {
            rebuildCanonicalHiddenFolders()
            save()
        }
    }

    public func removeEntry(id: String) {
        let removed = entries.filter { $0.id == id }
        guard !removed.isEmpty else { return }
        entries.removeAll { $0.id == id }
        deleteUnreferencedThumbnails(for: removed)
        thumbnailRevision += 1
        save()
    }

    public func clearAllHistory() {
        entries.removeAll()
        wipeThumbsDirectory()
        thumbnailRevision += 1
        didFailToLoadExistingFile = false
        didBackupCorruptFile = false
        lastLoadError = nil
        save()
    }

    public func entry(id: String) -> WatchHistoryEntry? {
        entries.first { $0.id == id }
    }

    func markUnwatched(entryID: String) {
        guard let idx = entries.firstIndex(where: { $0.id == entryID }) else { return }
        entries[idx].positionSeconds = 0
        entries[idx].isCompleted = false
        save()
    }

    public func flush() {
        save()
    }

    public func load() {
        if let bridge = ScenaCoreBridge.shared,
           let res = try? bridge.dispatch(
               op: "watch_history.load",
               payload: ["filePath": fileURL.path, "maxEntries": maxEntries]
           ) {
            let exists = (res["exists"] as? Bool) ?? false
            if !exists {
                isHistoryPaused = false
                hiddenFolderPaths = []
                rebuildCanonicalHiddenFolders()
                entries = []
                didFailToLoadExistingFile = false
                didBackupCorruptFile = false
                lastLoadError = nil
                return
            }
            if (res["unsupportedFutureSchema"] as? Bool) == true {
                didFailToLoadExistingFile = true
                didBackupCorruptFile = false
                isHistoryPaused = true
                hiddenFolderPaths = []
                rebuildCanonicalHiddenFolders()
                entries = []
                lastLoadError = (res["error"] as? String) ?? "Unsupported future watch history schema."
                return
            }
            if (res["corrupt"] as? Bool) == true {
                didFailToLoadExistingFile = true
                let backupOK = (res["backupSucceeded"] as? Bool) ?? false
                didBackupCorruptFile = backupOK
                isHistoryPaused = true
                hiddenFolderPaths = []
                rebuildCanonicalHiddenFolders()
                entries = []
                let errDetail = (res["error"] as? String) ?? "unknown"
                if backupOK {
                    lastLoadError = "Failed to load watch history (paused fail-closed): \(errDetail)"
                } else {
                    lastLoadError = "Failed to load watch history (paused fail-closed; backup failed: \(errDetail))"
                }
                return
            }
            if let docDict = res["document"] as? [String: Any],
               let docData = try? JSONSerialization.data(withJSONObject: docDict, options: []),
               let doc = try? JSONDecoder.watchHistoryDecoder.decode(WatchHistoryDocument.self, from: docData) {
                didFailToLoadExistingFile = false
                didBackupCorruptFile = false
                lastLoadError = nil
                isHistoryPaused = doc.isHistoryPaused
                hiddenFolderPaths = doc.hiddenFolderPaths
                rebuildCanonicalHiddenFolders()
                entries = doc.entries
                sortAndTrimEntries()
                let purgedNames = (res["purgedArtwork"] as? [String]) ?? []
                if !purgedNames.isEmpty {
                    let activeFiles = Set(entries.compactMap(\.localThumbnailFilename))
                    let fm = FileManager.default
                    for name in purgedNames where !activeFiles.contains(name) {
                        try? fm.removeItem(at: thumbsDirectoryURL.appendingPathComponent(name))
                    }
                }
                let didMutate = (res["didMutate"] as? Bool) ?? false
                if didMutate || !purgedNames.isEmpty {
                    save()
                }
                if lastLoadError == nil {
                    sweepOrphanedThumbnails()
                }
                return
            }
        }
        didFailToLoadExistingFile = true
        didBackupCorruptFile = false
        isHistoryPaused = true
        hiddenFolderPaths = []
        rebuildCanonicalHiddenFolders()
        entries = []
        lastLoadError = "Failed to load watch history: native Rust core bridge unavailable or returned invalid state."
    }

    func save(async: Bool = false) {
        guard lastLoadError == nil, (!didFailToLoadExistingFile || didBackupCorruptFile) else {
            return
        }
        let doc = WatchHistoryDocument(
            schemaVersion: Self.currentSchemaVersion,
            isHistoryPaused: isHistoryPaused,
            hiddenFolderPaths: hiddenFolderPaths,
            entries: entries
        )
        let targetURL = fileURL
        pendingAsyncSaveTask?.cancel()
        pendingAsyncSaveTask = nil
        if async {
            let queue = ioQueue
            let debounce = Self.asyncSaveDebounceSeconds
            pendingAsyncSaveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(debounce))
                guard !Task.isCancelled, let self else { return }
                let errMsg = await Self.enqueueDocumentWrite(on: queue, doc: doc, to: targetURL)
                guard !Task.isCancelled else { return }
                self.lastSaveError = errMsg
            }
        } else {
            lastSaveError = Self.writeDocumentSync(on: ioQueue, doc: doc, to: targetURL)
        }
    }

    nonisolated private static func enqueueDocumentWrite(
        on queue: DispatchQueue,
        doc: WatchHistoryDocument,
        to targetURL: URL
    ) async -> String? {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: writeDocumentOffMain(doc, to: targetURL))
            }
        }
    }

    nonisolated private static func writeDocumentSync(
        on queue: DispatchQueue,
        doc: WatchHistoryDocument,
        to targetURL: URL
    ) -> String? {
        queue.sync {
            writeDocumentOffMain(doc, to: targetURL)
        }
    }

    func updateEntry(at index: Int, _ body: (inout WatchHistoryEntry) -> Void) {
        body(&entries[index])
    }

    func bumpThumbnailRevision() {
        thumbnailRevision += 1
    }

    func applyLoadedState(isHistoryPaused: Bool, hiddenFolderPaths: [String], entries: [WatchHistoryEntry]) {
        self.isHistoryPaused = isHistoryPaused
        self.hiddenFolderPaths = hiddenFolderPaths
        self.entries = entries
    }

    func setLastLoadError(_ message: String?) {
        lastLoadError = message
    }

    func sortAndTrimEntries() {
        entries.sort { $0.lastWatchedAt != $1.lastWatchedAt ? $0.lastWatchedAt > $1.lastWatchedAt : $0.id < $1.id }
        if entries.count > maxEntries {
            let evicted = Array(entries[maxEntries...])
            entries = Array(entries.prefix(maxEntries))
            deleteUnreferencedThumbnails(for: evicted)
        }
    }

    private func purgeEntries(matchingFolder canonicalFolder: String) -> [String] {
        let matching = entries.filter { $0.isLocalFile && Self.isPath($0.resumeTarget, insideFolder: canonicalFolder) }
        guard !matching.isEmpty else { return [] }
        let removedIDs = matching.map(\.id)
        let removedIDSet = Set(removedIDs)
        entries.removeAll { removedIDSet.contains($0.id) }
        deleteUnreferencedThumbnails(for: matching)
        thumbnailRevision += 1
        return removedIDs
    }
}
