import Foundation

public struct IDMapEntry: Sendable, Equatable {
    public let normKey: String
    public let imdbID: String?
    public let tmdbID: Int?
    public let source: String
    public let confidence: Double
    public let fetchedAt: Date
    public let expiresAt: Date
    public let posterURL: String?

    public init(
        normKey: String, imdbID: String?, tmdbID: Int?, source: String,
        confidence: Double, fetchedAt: Date, expiresAt: Date, posterURL: String? = nil
    ) {
        self.normKey = normKey; self.imdbID = imdbID; self.tmdbID = tmdbID; self.source = source
        self.confidence = confidence; self.fetchedAt = fetchedAt; self.expiresAt = expiresAt; self.posterURL = posterURL
    }
}

public struct DoubanCacheEntry: Sendable, Equatable {
    public let normKey: String
    public let doubanID: String?
    public let title: String?
    public let rating: Double?
    public let votes: Int?
    public let source: String
    public let status: String
    public let fetchedAt: Date
    public let expiresAt: Date
}

/// Durable SQLite cache & user-pin store (`ratings_cache.sqlite`), backed by Rust `scena_core`
/// via `ScenaCoreBridge` (zero direct SQLite3 in Swift). Never wipes unknown newer schema versions.
public final class RatingsCacheStore: @unchecked Sendable {
    public static let schemaVersion: Int32 = 2
    public static let fileName = "ratings_cache.sqlite"
    public static let doubanBreakerKey = "__douban_breaker__"

    public let dbURL: URL
    let lock = NSLock()
    var handleID: String?
    var _isReadOnlyDueToNewerSchema = false
    var _lastError: String?

    public var isReadOnlyDueToNewerSchema: Bool {
        lock.withLock { _isReadOnlyDueToNewerSchema }
    }

    public var lastError: String? {
        lock.withLock { _lastError }
    }

    public convenience init(appSupportDir: URL) {
        self.init(directory: appSupportDir.appendingPathComponent("ratings", isDirectory: true))
    }

    public init(directory: URL) {
        self.dbURL = directory.appendingPathComponent(Self.fileName)
        lock.withLock {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            openAndMigrateLocked()
        }
    }

    deinit {
        close()
    }

    public func close() {
        let toClose: String? = lock.withLock {
            let h = handleID
            handleID = nil
            return h
        }
        guard let toClose, let bridge = ScenaCoreBridge.shared else { return }
        _ = try? bridge.dispatch(op: "ratings_cache.close", payload: ["handleId": toClose])
    }

    // MARK: - User Pins

    public func getPin(subjectKey: String) -> RatingsCachePin? {
        let hid = lock.withLock { handleID }
        guard let hid, let bridge = try? ScenaCoreBridge.requireShared(),
              let data = try? bridge.dispatch(
                  op: "ratings_cache.get_pin",
                  payload: ["handleId": hid, "subjectKey": subjectKey]
              ),
              let row = data["pin"] as? [String: Any] else {
            return nil
        }
        return decodePin(row, fallbackKey: subjectKey)
    }

    public func savePin(_ pin: RatingsCachePin) {
        let (hid, ro) = lock.withLock { (handleID, _isReadOnlyDueToNewerSchema) }
        guard let hid, !ro, let bridge = try? ScenaCoreBridge.requireShared() else { return }
        var payload: [String: Any] = [
            "handleId": hid,
            "subjectKey": pin.subjectKey,
            "lockedAtEpoch": Int64(pin.lockedAt.timeIntervalSince1970)
        ]
        if let v = pin.imdbID { payload["imdbId"] = v }
        if let v = pin.tmdbID { payload["tmdbId"] = v }
        if let v = pin.tmdbType { payload["tmdbType"] = v }
        if let v = pin.doubanID { payload["doubanId"] = v }
        if let v = pin.doubanScore { payload["doubanScore"] = v }
        if let v = pin.doubanVotes { payload["doubanVotes"] = v }
        _ = try? bridge.dispatch(op: "ratings_cache.put_pin", payload: payload)
    }

    public func deletePin(subjectKey: String) {
        let (hid, ro) = lock.withLock { (handleID, _isReadOnlyDueToNewerSchema) }
        guard let hid, !ro, let bridge = try? ScenaCoreBridge.requireShared() else { return }
        _ = try? bridge.dispatch(
            op: "ratings_cache.delete_pin",
            payload: ["handleId": hid, "subjectKey": subjectKey]
        )
    }

    public func listPins() -> [RatingsCachePin] {
        let hid = lock.withLock { handleID }
        guard let hid, let bridge = try? ScenaCoreBridge.requireShared(),
              let data = try? bridge.dispatch(op: "ratings_cache.list_pins", payload: ["handleId": hid]),
              let rows = data["pins"] as? [[String: Any]] else {
            return []
        }
        return rows.compactMap { decodePin($0, fallbackKey: nil) }
    }

    // MARK: - ID Map

    public func getIDMap(normKey: String, now: Date = Date()) -> IDMapEntry? {
        let hid = lock.withLock { handleID }
        guard let hid, let bridge = try? ScenaCoreBridge.requireShared(),
              let data = try? bridge.dispatch(
                  op: "ratings_cache.get_id_map",
                  payload: [
                      "handleId": hid,
                      "normKey": normKey,
                      "nowEpoch": Int64(now.timeIntervalSince1970)
                  ]
              ),
              let row = data["entry"] as? [String: Any],
              let fetched = (row["fetchedAtEpoch"] as? NSNumber)?.int64Value,
              let expires = (row["expiresAtEpoch"] as? NSNumber)?.int64Value else {
            return nil
        }
        return IDMapEntry(
            normKey: (row["normKey"] as? String) ?? normKey,
            imdbID: row["imdbId"] as? String,
            tmdbID: (row["tmdbId"] as? NSNumber)?.intValue,
            source: (row["source"] as? String) ?? "imdb_suggest",
            confidence: (row["confidence"] as? NSNumber)?.doubleValue ?? 0,
            fetchedAt: Date(timeIntervalSince1970: TimeInterval(fetched)),
            expiresAt: Date(timeIntervalSince1970: TimeInterval(expires)),
            posterURL: row["posterUrl"] as? String
        )
    }

    public func saveIDMap(
        normKey: String,
        imdbID: String?,
        tmdbID: Int? = nil,
        source: String,
        confidence: Double,
        ttlSeconds: TimeInterval,
        now: Date = Date(),
        posterURL: String? = nil
    ) {
        let (hid, ro) = lock.withLock { (handleID, _isReadOnlyDueToNewerSchema) }
        guard let hid, !ro, let bridge = try? ScenaCoreBridge.requireShared() else { return }
        var payload: [String: Any] = [
            "handleId": hid,
            "normKey": normKey,
            "source": source,
            "confidence": confidence,
            "fetchedAtEpoch": Int64(now.timeIntervalSince1970),
            "expiresAtEpoch": Int64(now.addingTimeInterval(ttlSeconds).timeIntervalSince1970)
        ]
        if let v = imdbID { payload["imdbId"] = v }
        if let v = tmdbID { payload["tmdbId"] = v }
        if let safePoster = posterURL.flatMap({ MediaIdentityNormalizer.validatedHTTPSURL($0)?.absoluteString }) {
            payload["posterUrl"] = safePoster
        }
        _ = try? bridge.dispatch(op: "ratings_cache.put_id_map", payload: payload)
    }

    // MARK: - Douban Cache & Persistent 6h Circuit Breaker

    public func getDoubanCache(normKey: String, now: Date = Date()) -> DoubanCacheEntry? {
        let hid = lock.withLock { handleID }
        guard let hid, let bridge = try? ScenaCoreBridge.requireShared(),
              let data = try? bridge.dispatch(
                  op: "ratings_cache.get_douban",
                  payload: [
                      "handleId": hid,
                      "normKey": normKey,
                      "nowEpoch": Int64(now.timeIntervalSince1970)
                  ]
              ),
              let row = data["entry"] as? [String: Any],
              let fetched = (row["fetchedAtEpoch"] as? NSNumber)?.int64Value,
              let expires = (row["expiresAtEpoch"] as? NSNumber)?.int64Value else {
            return nil
        }
        return DoubanCacheEntry(
            normKey: (row["normKey"] as? String) ?? normKey,
            doubanID: row["doubanId"] as? String,
            title: row["title"] as? String,
            rating: (row["rating"] as? NSNumber)?.doubleValue,
            votes: (row["votes"] as? NSNumber)?.intValue,
            source: (row["source"] as? String) ?? "api",
            status: (row["status"] as? String) ?? "miss",
            fetchedAt: Date(timeIntervalSince1970: TimeInterval(fetched)),
            expiresAt: Date(timeIntervalSince1970: TimeInterval(expires))
        )
    }

    public func saveDoubanCache(
        normKey: String,
        doubanID: String?,
        title: String?,
        rating: Double?,
        votes: Int?,
        source: String,
        status: String,
        ttlSeconds: TimeInterval,
        now: Date = Date()
    ) {
        let (hid, ro) = lock.withLock { (handleID, _isReadOnlyDueToNewerSchema) }
        guard let hid, !ro, let bridge = try? ScenaCoreBridge.requireShared() else { return }
        var payload: [String: Any] = [
            "handleId": hid,
            "normKey": normKey,
            "source": source,
            "status": status,
            "fetchedAtEpoch": Int64(now.timeIntervalSince1970),
            "expiresAtEpoch": Int64(now.addingTimeInterval(ttlSeconds).timeIntervalSince1970)
        ]
        if let v = doubanID { payload["doubanId"] = v }
        if let v = title { payload["title"] = v }
        if let v = rating { payload["rating"] = v }
        if let v = votes { payload["votes"] = v }
        _ = try? bridge.dispatch(op: "ratings_cache.put_douban", payload: payload)
    }

    public func doubanBreakerUntil(now: Date = Date()) -> Date? {
        guard let entry = getDoubanCache(normKey: Self.doubanBreakerKey, now: now),
              entry.status == "blocked" else {
            return nil
        }
        return entry.expiresAt
    }

    public func tripDoubanBreaker(duration: TimeInterval = 6 * 3600, now: Date = Date()) -> Date {
        saveDoubanCache(
            normKey: Self.doubanBreakerKey,
            doubanID: nil,
            title: nil,
            rating: nil,
            votes: nil,
            source: "api",
            status: "blocked",
            ttlSeconds: duration,
            now: now
        )
        return now.addingTimeInterval(duration)
    }

    // MARK: - TMDb Cache

    public func getTMDbCache(cacheKey: String, now: Date = Date()) -> String? {
        let hid = lock.withLock { handleID }
        guard let hid, let bridge = try? ScenaCoreBridge.requireShared(),
              let data = try? bridge.dispatch(
                  op: "ratings_cache.get_tmdb",
                  payload: [
                      "handleId": hid,
                      "cacheKey": cacheKey,
                      "nowEpoch": Int64(now.timeIntervalSince1970)
                  ]
              ) else {
            return nil
        }
        return data["payloadJson"] as? String
    }

    public func saveTMDbCache(cacheKey: String, payloadJSON: String, ttlSeconds: TimeInterval, now: Date = Date()) {
        let (hid, ro) = lock.withLock { (handleID, _isReadOnlyDueToNewerSchema) }
        guard let hid, !ro, let bridge = try? ScenaCoreBridge.requireShared() else { return }
        let payload: [String: Any] = [
            "handleId": hid,
            "cacheKey": cacheKey,
            "payloadJson": payloadJSON,
            "fetchedAtEpoch": Int64(now.timeIntervalSince1970),
            "expiresAtEpoch": Int64(now.addingTimeInterval(ttlSeconds).timeIntervalSince1970)
        ]
        _ = try? bridge.dispatch(op: "ratings_cache.put_tmdb", payload: payload)
    }

    private func decodePin(_ row: [String: Any], fallbackKey: String?) -> RatingsCachePin? {
        guard let key = (row["subjectKey"] as? String) ?? fallbackKey,
              let lockedAt = (row["lockedAtEpoch"] as? NSNumber)?.int64Value else {
            return nil
        }
        return RatingsCachePin(
            subjectKey: key,
            imdbID: row["imdbId"] as? String,
            tmdbID: (row["tmdbId"] as? NSNumber)?.intValue,
            tmdbType: row["tmdbType"] as? String,
            doubanID: row["doubanId"] as? String,
            doubanScore: (row["doubanScore"] as? NSNumber)?.doubleValue,
            doubanVotes: (row["doubanVotes"] as? NSNumber)?.intValue,
            lockedAt: Date(timeIntervalSince1970: TimeInterval(lockedAt))
        )
    }
}
