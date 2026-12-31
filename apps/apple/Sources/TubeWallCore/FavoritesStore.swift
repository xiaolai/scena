import Foundation
import RatingsCore

struct FavoritesMetaDocument: Codable {
    var version: Int = 1
    var records: [String: FavoriteRecord] = [:]
}

/// Pure Foundation store managing Favorites, APFS clones, Moment Bookmarks, and Trash undo.
public final class FavoritesStore {
    public let rootDirectory: URL
    public let favoritesDirectory: URL
    public let metadataFileURL: URL

    var recordsByFilename: [String: FavoriteRecord] = [:]
    var canonicalKeyByRawPath: [String: String] = [:]
    var canonicalFavoritesDirURL: URL
    var cloneNameToKey: [String: String] = [:]
    static let maxCanonicalCacheEntries = 512
    var didFailCorruptLoadWithoutBackup: Bool = false

    public static let preferredDefaultFavoritesDirectoryPath = "~/Movies/Scena/Favorites"

    public static func preferredDefaultRootDirectory(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent("Movies", isDirectory: true)
            .appendingPathComponent("Scena", isDirectory: true)
    }

    public static func legacyRootDirectory(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent("Movies", isDirectory: true)
            .appendingPathComponent("WallTube", isDirectory: true)
    }

    public static func resolveDefaultRootDirectory(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        explicitFavoritesDirOverride: String? = nil,
        fileManager: FileManager = .default
    ) -> URL {
        let trimmedOverride = explicitFavoritesDirOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedOverride.isEmpty {
            let expanded = (trimmedOverride as NSString).expandingTildeInPath
            let chosenURL = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            return chosenURL.lastPathComponent == "Favorites"
                ? chosenURL.deletingLastPathComponent()
                : chosenURL
        }
        let preferred = preferredDefaultRootDirectory(homeDirectory: homeDirectory)
        let preferredFavorites = preferred.appendingPathComponent("Favorites", isDirectory: true)
        let legacy = legacyRootDirectory(homeDirectory: homeDirectory)
        let legacyFavorites = legacy.appendingPathComponent("Favorites", isDirectory: true)
        if !directoryHasVisibleFiles(preferredFavorites, fileManager: fileManager)
            && directoryHasVisibleFiles(legacyFavorites, fileManager: fileManager) {
            return legacy
        }
        return preferred
    }

    private static func directoryHasVisibleFiles(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir),
              isDir.boolValue,
              let entries = try? fileManager.contentsOfDirectory(
                  at: url,
                  includingPropertiesForKeys: [.isRegularFileKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return false
        }
        return !entries.isEmpty
    }

    public static func defaultRootDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["SCENA_SUPPORT_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
                .appendingPathComponent("WallTube", isDirectory: true)
        }
        return resolveDefaultRootDirectory()
    }

    public static func canonicalKey(for url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    public init(
        rootDirectory: URL = FavoritesStore.defaultRootDirectory(),
        favoritesDirectory: URL? = nil
    ) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.favoritesDirectory = (favoritesDirectory ?? self.rootDirectory.appendingPathComponent("Favorites", isDirectory: true)).standardizedFileURL
        self.canonicalFavoritesDirURL = self.favoritesDirectory.resolvingSymlinksInPath().standardizedFileURL
        self.metadataFileURL = self.rootDirectory.appendingPathComponent("favorites-meta.json")
        load()
    }

    public func reload() {
        load()
    }

    public var allRecords: [FavoriteRecord] {
        recordsByFilename.values.sorted { $0.addedAt > $1.addedAt }
    }

    public func record(for filename: String) -> FavoriteRecord? {
        guard let key = resolveKey(forFilename: filename) else { return nil }
        return recordsByFilename[key]
    }

    public func record(for url: URL) -> FavoriteRecord? {
        guard let key = resolveKey(forURL: url) else { return nil }
        return recordsByFilename[key]
    }

    public func isFavorite(filename: String) -> Bool {
        if resolveKey(forFilename: filename) != nil {
            return true
        }
        let favFile = favoritesDirectory.appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: favFile.path)
    }

    public func isFavorite(url: URL) -> Bool {
        if let key = resolveKey(forURL: url), recordsByFilename[key] != nil {
            return true
        }
        if url.deletingLastPathComponent().standardizedFileURL == favoritesDirectory {
            return cloneNameToKey[url.lastPathComponent] != nil
        }
        return false
    }

    public func favoriteVideoURLs() -> [URL] {
        let fm = FileManager.default
        let exts: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "flv", "ts", "m2ts"]
        guard let urls = try? fm.contentsOfDirectory(
            at: favoritesDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// APFS clones (`copyItem`) the video and sibling `.info.json` sidecar into `Favorites/`.
    /// Uses canonical path keys and disambiguates duplicate basenames across folders.
    @discardableResult
    public func addFavorite(
        videoURL: URL,
        collection: String? = nil,
        superFavorite: Bool = false
    ) throws -> FavoriteRecord {
        let fm = FileManager.default
        try fm.createDirectory(at: favoritesDirectory, withIntermediateDirectories: true)

        let canonical = Self.canonicalKey(for: videoURL)
        let existingKey = resolveKey(forURL: videoURL)
        let record = existingKey.flatMap { recordsByFilename[$0] }
        let cloneName = record?.clonedFilename ?? disambiguatedCloneFilename(for: videoURL, canonicalKey: canonical)
        let destVideoURL = favoritesDirectory.appendingPathComponent(cloneName)

        if videoURL.resolvingSymlinksInPath().standardizedFileURL != destVideoURL.resolvingSymlinksInPath().standardizedFileURL,
           fm.fileExists(atPath: videoURL.path),
           !fm.fileExists(atPath: destVideoURL.path) {
            try fm.copyItem(at: videoURL, to: destVideoURL)
        }

        if let sidecar = Self.siblingInfoJSONURL(for: videoURL), fm.fileExists(atPath: sidecar.path) {
            let cloneStem = destVideoURL.deletingPathExtension().lastPathComponent
            let destSidecar = favoritesDirectory.appendingPathComponent("\(cloneStem).info.json")
            if sidecar.resolvingSymlinksInPath().standardizedFileURL != destSidecar.resolvingSymlinksInPath().standardizedFileURL,
               !fm.fileExists(atPath: destSidecar.path) {
                try? fm.copyItem(at: sidecar, to: destSidecar)
            }
        }

        var updated: FavoriteRecord
        if var current = record {
            if let existingKey, existingKey != canonical {
                recordsByFilename.removeValue(forKey: existingKey)
            }
            current.sourcePath = current.sourcePath ?? canonical
            current.clonedFilename = current.clonedFilename ?? cloneName
            updated = current
        } else {
            updated = FavoriteRecord(
                filename: cloneName,
                sourcePath: canonical,
                clonedFilename: cloneName
            )
        }
        if let collection = collection?.trimmingCharacters(in: .whitespacesAndNewlines),
           !collection.isEmpty,
           !updated.collections.contains(collection) {
            updated.collections.append(collection)
        }
        if superFavorite {
            updated.isSuperFavorite = true
        }
        recordsByFilename[canonical] = updated
        rebuildRecordIndexes()
        try save()
        return updated
    }

    public func removeFavorite(url: URL, removeClonedFile: Bool = false) throws {
        guard let key = resolveKey(forURL: url) else { return }
        try removeFavoriteByKey(key, removeClonedFile: removeClonedFile)
    }

    public func removeFavorite(filename: String, removeClonedFile: Bool = false) throws {
        guard let key = resolveKey(forFilename: filename) else {
            if removeClonedFile {
                let fm = FileManager.default
                let cloned = favoritesDirectory.appendingPathComponent(filename)
                if fm.fileExists(atPath: cloned.path) {
                    try fm.removeItem(at: cloned)
                }
                if let sidecar = Self.siblingInfoJSONURL(for: cloned), fm.fileExists(atPath: sidecar.path) {
                    try? fm.removeItem(at: sidecar)
                }
            }
            return
        }
        try removeFavoriteByKey(key, removeClonedFile: removeClonedFile)
    }

    private func removeFavoriteByKey(_ key: String, removeClonedFile: Bool) throws {
        let removed = recordsByFilename.removeValue(forKey: key)
        if removeClonedFile, let cloneName = removed?.clonedFilename {
            let fm = FileManager.default
            let cloned = favoritesDirectory.appendingPathComponent(cloneName)
            if fm.fileExists(atPath: cloned.path) {
                try fm.removeItem(at: cloned)
            }
            if let sidecar = Self.siblingInfoJSONURL(for: cloned), fm.fileExists(atPath: sidecar.path) {
                try? fm.removeItem(at: sidecar)
            }
        }
        try save()
    }

    @discardableResult
    public func toggleSuperFavorite(url: URL) throws -> FavoriteRecord {
        let key = resolveKey(forURL: url) ?? Self.canonicalKey(for: url)
        var record = recordsByFilename[key] ?? FavoriteRecord(filename: url.lastPathComponent, sourcePath: key)
        record.isSuperFavorite.toggle()
        recordsByFilename[key] = record
        try save()
        return record
    }

    @discardableResult
    public func toggleSuperFavorite(filename: String) throws -> FavoriteRecord {
        let key = resolveKey(forFilename: filename) ?? filename
        var record = recordsByFilename[key] ?? FavoriteRecord(filename: filename)
        record.isSuperFavorite.toggle()
        recordsByFilename[key] = record
        try save()
        return record
    }

    @discardableResult
    public func addToCollection(url: URL, collection: String) throws -> FavoriteRecord {
        let trimmed = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = resolveKey(forURL: url) ?? Self.canonicalKey(for: url)
        var record = recordsByFilename[key] ?? FavoriteRecord(filename: url.lastPathComponent, sourcePath: key)
        if !trimmed.isEmpty && !record.collections.contains(trimmed) {
            record.collections.append(trimmed)
        }
        recordsByFilename[key] = record
        try save()
        return record
    }

    @discardableResult
    public func addToCollection(filename: String, collection: String) throws -> FavoriteRecord {
        let trimmed = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = resolveKey(forFilename: filename) ?? filename
        var record = recordsByFilename[key] ?? FavoriteRecord(filename: filename)
        if !trimmed.isEmpty && !record.collections.contains(trimmed) {
            record.collections.append(trimmed)
        }
        recordsByFilename[key] = record
        try save()
        return record
    }

    @discardableResult
    public func removeFromCollection(url: URL, collection: String) throws -> FavoriteRecord {
        let key = resolveKey(forURL: url) ?? Self.canonicalKey(for: url)
        var record = recordsByFilename[key] ?? FavoriteRecord(filename: url.lastPathComponent, sourcePath: key)
        record.collections.removeAll { $0 == collection }
        recordsByFilename[key] = record
        try save()
        return record
    }

    @discardableResult
    public func removeFromCollection(filename: String, collection: String) throws -> FavoriteRecord {
        let key = resolveKey(forFilename: filename) ?? filename
        var record = recordsByFilename[key] ?? FavoriteRecord(filename: filename)
        record.collections.removeAll { $0 == collection }
        recordsByFilename[key] = record
        try save()
        return record
    }

    @discardableResult
    public func addBookmark(url: URL, time: Double, label: String) throws -> MomentBookmark {
        let key = resolveKey(forURL: url) ?? Self.canonicalKey(for: url)
        var record = recordsByFilename[key] ?? FavoriteRecord(filename: url.lastPathComponent, sourcePath: key)
        let bookmark = MomentBookmark(time: time, label: label)
        record.bookmarks.append(bookmark)
        record.bookmarks.sort { $0.time < $1.time }
        recordsByFilename[key] = record
        try save()
        return bookmark
    }

    @discardableResult
    public func addBookmark(filename: String, time: Double, label: String) throws -> MomentBookmark {
        let key = resolveKey(forFilename: filename) ?? filename
        var record = recordsByFilename[key] ?? FavoriteRecord(filename: filename)
        let bookmark = MomentBookmark(time: time, label: label)
        record.bookmarks.append(bookmark)
        record.bookmarks.sort { $0.time < $1.time }
        recordsByFilename[key] = record
        try save()
        return bookmark
    }

    public func removeBookmark(filename: String, bookmarkID: UUID) throws {
        guard let key = resolveKey(forFilename: filename),
              var record = recordsByFilename[key] else { return }
        record.bookmarks.removeAll { $0.id == bookmarkID }
        recordsByFilename[key] = record
        try save()
    }

    /// Moves a video (and its sibling `.info.json`, if present) to Trash and returns an undo record.
    public func moveToTrash(videoURL: URL) throws -> TrashUndoRecord {
        let fm = FileManager.default
        let prevKey = resolveKey(forURL: videoURL)
        let prevRecord = prevKey.flatMap { recordsByFilename[$0] }

        var trashedVideoNS: NSURL?
        try fm.trashItem(at: videoURL, resultingItemURL: &trashedVideoNS)
        guard let trashedVideoURL = trashedVideoNS as URL? else {
            throw CocoaError(.fileWriteUnknown)
        }

        var originalSidecar: URL?
        var trashedSidecar: URL?
        if let sidecar = Self.siblingInfoJSONURL(for: videoURL), fm.fileExists(atPath: sidecar.path) {
            originalSidecar = sidecar
            var trashedSidecarNS: NSURL?
            try? fm.trashItem(at: sidecar, resultingItemURL: &trashedSidecarNS)
            trashedSidecar = trashedSidecarNS as URL?
        }

        if let prevKey, videoURL.deletingLastPathComponent().standardizedFileURL == favoritesDirectory {
            recordsByFilename.removeValue(forKey: prevKey)
            try save()
        }

        return TrashUndoRecord(
            originalURL: videoURL.standardizedFileURL,
            trashedURL: trashedVideoURL,
            originalSidecarURL: originalSidecar,
            trashedSidecarURL: trashedSidecar,
            previousRecord: prevRecord,
            previousKey: prevKey
        )
    }

    /// Restores a previously trashed video (and sibling `.info.json` + metadata record).
    /// If the original destination is occupied, restores into a unique disambiguated filename inside `Favorites/`.
    public func restoreFromTrash(_ record: TrashUndoRecord) throws {
        let fm = FileManager.default
        let parentDir = record.originalURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        var restoredVideoURL = record.originalURL
        var restoredSidecarURL = record.originalSidecarURL
        var didMoveVideo = false

        if fm.fileExists(atPath: record.trashedURL.path) {
            if !fm.fileExists(atPath: record.originalURL.path) {
                try fm.moveItem(at: record.trashedURL, to: record.originalURL)
                didMoveVideo = true
            } else {
                let isInFavorites = parentDir.resolvingSymlinksInPath().standardizedFileURL == favoritesDirectory.resolvingSymlinksInPath().standardizedFileURL
                guard isInFavorites else {
                    throw CocoaError(.fileWriteFileExists)
                }
                let candidate = FavoritesFileHelpers.uniqueRestoredURL(for: record.originalURL, in: parentDir)
                try fm.moveItem(at: record.trashedURL, to: candidate)
                restoredVideoURL = candidate
                let restoredStem = candidate.deletingPathExtension().lastPathComponent
                restoredSidecarURL = parentDir.appendingPathComponent("\(restoredStem).info.json")
                didMoveVideo = true
            }
        }
        if let srcSidecar = record.trashedSidecarURL,
           let dstSidecar = restoredSidecarURL,
           fm.fileExists(atPath: srcSidecar.path),
           !fm.fileExists(atPath: dstSidecar.path) {
            try? fm.moveItem(at: srcSidecar, to: dstSidecar)
        }
        if let prev = record.previousRecord {
            let isInsideFavorites = parentDir.resolvingSymlinksInPath().standardizedFileURL.path == favoritesDirectory.resolvingSymlinksInPath().standardizedFileURL.path
            guard !isInsideFavorites || didMoveVideo || !fm.fileExists(atPath: record.originalURL.path) else {
                return
            }
            let restoreKey = record.previousKey ?? prev.sourcePath ?? prev.filename
            let newCloneName = restoredVideoURL.lastPathComponent
            let updatedRecord: FavoriteRecord
            if isInsideFavorites && prev.clonedFilename != nil && newCloneName != prev.clonedFilename {
                updatedRecord = FavoriteRecord(
                    filename: newCloneName,
                    collections: prev.collections,
                    isSuperFavorite: prev.isSuperFavorite,
                    bookmarks: prev.bookmarks,
                    addedAt: prev.addedAt,
                    sourcePath: prev.sourcePath,
                    clonedFilename: newCloneName
                )
            } else {
                updatedRecord = prev
            }
            recordsByFilename[restoreKey] = updatedRecord
            try save()
        }
    }
}
