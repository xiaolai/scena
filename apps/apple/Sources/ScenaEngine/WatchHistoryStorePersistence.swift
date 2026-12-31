import Foundation
import RatingsCore

extension WatchHistoryStore {
    func cachedCanonicalPath(for rawPath: String) -> String {
        if let hit = canonicalPathCache[rawPath] {
            return hit
        }
        let resolved = Self.canonicalizePath(rawPath)
        if canonicalPathCache.count >= Self.maxCanonicalPathCacheEntries {
            canonicalPathCache.removeAll(keepingCapacity: true)
        }
        canonicalPathCache[rawPath] = resolved
        return resolved
    }

    func rebuildCanonicalHiddenFolders() {
        canonicalHiddenFolders = hiddenFolderPaths.map { Self.canonicalizePath($0) }
        canonicalPathCache.removeAll(keepingCapacity: true)
    }

    nonisolated static func writeDocumentOffMain(_ doc: WatchHistoryDocument, to targetURL: URL) -> String? {
        do {
            let bridge = try ScenaCoreBridge.requireShared()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(doc)
            guard let docObj = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
                return "Failed to save watch history: invalid JSON object."
            }
            _ = try bridge.dispatch(
                op: "watch_history.save_atomic",
                payload: ["filePath": targetURL.path, "document": docObj]
            )
            return nil
        } catch {
            return "Failed to save watch history: \(error.localizedDescription)"
        }
    }
}

extension JSONDecoder {
    static var watchHistoryDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension JSONDecoder {
    static var watchHistoryDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
