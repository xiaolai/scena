import Foundation
import RatingsCore

extension FavoritesStore {
    func resolveKey(forURL url: URL) -> String? {
        let canonical = cachedCanonicalKey(for: url)
        if recordsByFilename[canonical] != nil {
            return canonical
        }
        if url.deletingLastPathComponent().standardizedFileURL == favoritesDirectory
            || cachedCanonicalURL(for: url.deletingLastPathComponent()) == canonicalFavoritesDirURL {
            if let key = cloneNameToKey[url.lastPathComponent] {
                return key
            }
        }
        let legacy = url.lastPathComponent
        if let rec = recordsByFilename[legacy], rec.sourcePath == nil {
            return legacy
        }
        return nil
    }

    func resolveKey(forFilename filename: String) -> String? {
        if recordsByFilename[filename] != nil {
            return filename
        }
        let matches = recordsByFilename.filter { _, rec in
            rec.clonedFilename == filename ||
                (rec.sourcePath.map { URL(fileURLWithPath: $0).lastPathComponent == filename } ?? (rec.filename == filename))
        }
        return matches.count == 1 ? matches.first?.key : nil
    }

    func cachedCanonicalKey(for url: URL) -> String {
        let raw = url.path
        if let hit = canonicalKeyByRawPath[raw] {
            return hit
        }
        let resolved = Self.canonicalKey(for: url)
        if canonicalKeyByRawPath.count >= Self.maxCanonicalCacheEntries {
            canonicalKeyByRawPath.removeAll(keepingCapacity: true)
        }
        canonicalKeyByRawPath[raw] = resolved
        return resolved
    }

    func cachedCanonicalURL(for url: URL) -> URL {
        URL(fileURLWithPath: cachedCanonicalKey(for: url))
    }

    func rebuildRecordIndexes() {
        var nextCloneMap: [String: String] = [:]
        nextCloneMap.reserveCapacity(recordsByFilename.count)
        for (key, rec) in recordsByFilename {
            if let cloneName = rec.clonedFilename {
                nextCloneMap[cloneName] = key
            }
        }
        cloneNameToKey = nextCloneMap
        canonicalFavoritesDirURL = favoritesDirectory.resolvingSymlinksInPath().standardizedFileURL
    }

    func disambiguatedCloneFilename(for videoURL: URL, canonicalKey: String) -> String {
        let fm = FileManager.default
        let baseName = videoURL.lastPathComponent
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let ext = videoURL.pathExtension
        let hash = FavoritesFileHelpers.shortStableHash(canonicalKey)
        let hashedName = ext.isEmpty ? "\(stem)-\(hash)" : "\(stem)-\(hash).\(ext)"

        if canReuseExistingClone(candidateName: hashedName, sourceURL: videoURL, canonicalKey: canonicalKey) {
            return hashedName
        }

        let claimedBase = recordsByFilename.contains { key, rec in
            key != canonicalKey && rec.clonedFilename == baseName
        }
        let baseDest = favoritesDirectory.appendingPathComponent(baseName)
        if !claimedBase {
            if !fm.fileExists(atPath: baseDest.path)
                || canReuseExistingClone(candidateName: baseName, sourceURL: videoURL, canonicalKey: canonicalKey) {
                return baseName
            }
        }

        var suffix = 0
        while true {
            let tag = suffix == 0 ? hash : "\(hash)-\(suffix + 1)"
            let candidate = ext.isEmpty ? "\(stem)-\(tag)" : "\(stem)-\(tag).\(ext)"
            let candidateDest = favoritesDirectory.appendingPathComponent(candidate)
            let taken = recordsByFilename.contains { key, rec in
                key != canonicalKey && rec.clonedFilename == candidate
            }
            if !taken {
                if !fm.fileExists(atPath: candidateDest.path)
                    || canReuseExistingClone(candidateName: candidate, sourceURL: videoURL, canonicalKey: canonicalKey) {
                    return candidate
                }
            }
            suffix += 1
        }
    }

    func canReuseExistingClone(candidateName: String, sourceURL: URL, canonicalKey: String) -> Bool {
        let taken = recordsByFilename.contains { key, rec in
            key != canonicalKey && rec.clonedFilename == candidateName
        }
        guard !taken else { return false }
        return FavoritesFileHelpers.videoAndSidecarMatch(
            sourceURL: sourceURL,
            destURL: favoritesDirectory.appendingPathComponent(candidateName)
        )
    }

    public struct ReloadSnapshot: Sendable {
        fileprivate let recordsByFilename: [String: FavoriteRecord]
        fileprivate let didFailCorruptLoadWithoutBackup: Bool

        public var allRecords: [FavoriteRecord] {
            recordsByFilename.values.sorted { $0.addedAt > $1.addedAt }
        }
    }

    public static func loadReloadSnapshot(metadataFileURL: URL) -> ReloadSnapshot {
        let bridge = try! ScenaCoreBridge.requireShared()
        guard let res = try? bridge.dispatch(
            op: "wall.favorites_load",
            payload: ["filePath": metadataFileURL.path, "dialect": "macos"]
        ) else {
            return ReloadSnapshot(recordsByFilename: [:], didFailCorruptLoadWithoutBackup: true)
        }
        if (res["corrupt"] as? Bool) == true {
            let backedUp = res["backupPath"] is String
            return ReloadSnapshot(recordsByFilename: [:], didFailCorruptLoadWithoutBackup: !backedUp)
        }
        guard (res["exists"] as? Bool) == true,
              let docDict = res["document"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: docDict, options: []) else {
            return ReloadSnapshot(recordsByFilename: [:], didFailCorruptLoadWithoutBackup: false)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let doc = try? decoder.decode(FavoritesMetaDocument.self, from: data) {
            return ReloadSnapshot(recordsByFilename: doc.records, didFailCorruptLoadWithoutBackup: false)
        }
        let backedUp = TubeWallCorruptFileBackup.preserve(at: metadataFileURL) != nil
        return ReloadSnapshot(recordsByFilename: [:], didFailCorruptLoadWithoutBackup: !backedUp)
    }

    public func applyReloadSnapshot(_ snapshot: ReloadSnapshot) {
        canonicalKeyByRawPath.removeAll(keepingCapacity: true)
        recordsByFilename = snapshot.recordsByFilename
        didFailCorruptLoadWithoutBackup = snapshot.didFailCorruptLoadWithoutBackup
        rebuildRecordIndexes()
    }

    func load() {
        applyReloadSnapshot(Self.loadReloadSnapshot(metadataFileURL: metadataFileURL))
    }

    func save() throws {
        rebuildRecordIndexes()
        guard !didFailCorruptLoadWithoutBackup else {
            throw CocoaError(.fileWriteUnknown)
        }
        let bridge = try ScenaCoreBridge.requireShared()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(FavoritesMetaDocument(records: recordsByFilename))
        guard let docDict = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw CocoaError(.fileWriteUnknown)
        }
        _ = try bridge.dispatch(
            op: "wall.favorites_save",
            payload: ["filePath": metadataFileURL.path, "document": docDict, "dialect": "macos"]
        )
    }
}
