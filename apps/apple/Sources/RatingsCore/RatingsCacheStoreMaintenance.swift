import Foundation

// MARK: - Open / Corrupt Backup / Maintenance via ScenaCoreBridge

extension RatingsCacheStore {
    func openAndMigrateLocked() {
        do {
            let bridge = try ScenaCoreBridge.requireShared()
            let data = try bridge.dispatch(
                op: "ratings_cache.open",
                payload: ["dbPath": dbURL.path]
            )
            handleID = data["handleId"] as? String
            _isReadOnlyDueToNewerSchema = (data["readOnlyNewerSchema"] as? Bool) ?? false
            _lastError = data["lastError"] as? String
        } catch {
            handleID = nil
            _isReadOnlyDueToNewerSchema = false
            _lastError = "Failed opening ratings cache via scena_core: \(error.localizedDescription)"
        }
    }

    public func clearExpired(now: Date = Date()) {
        let (hid, ro) = lock.withLock { (handleID, _isReadOnlyDueToNewerSchema) }
        guard let hid, !ro, let bridge = try? ScenaCoreBridge.requireShared() else { return }
        _ = try? bridge.dispatch(
            op: "ratings_cache.clear_expired",
            payload: ["handleId": hid, "nowEpoch": Int64(now.timeIntervalSince1970)]
        )
    }

    public func clearCachesPreservingPins() {
        let (hid, ro) = lock.withLock { (handleID, _isReadOnlyDueToNewerSchema) }
        guard let hid, !ro, let bridge = try? ScenaCoreBridge.requireShared() else { return }
        _ = try? bridge.dispatch(
            op: "ratings_cache.clear_caches_preserving_pins",
            payload: ["handleId": hid]
        )
    }

    static func backupCorruptFiles(
        dbURL: URL,
        backupBase: URL,
        fm: FileManager = .default
    ) throws -> [URL] {
        _ = fm
        let bridge = try ScenaCoreBridge.requireShared()
        let data = try bridge.dispatch(
            op: "ratings_cache.backup_corrupt_files",
            payload: ["dbPath": dbURL.path, "backupBase": backupBase.path]
        )
        let paths = (data["copiedPaths"] as? [String]) ?? []
        return paths.map { URL(fileURLWithPath: $0) }
    }
}
