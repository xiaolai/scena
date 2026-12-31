import Foundation

/// Disposable bulk IMDb ratings SQLite store (`imdb_ratings.sqlite`) built by streaming
/// `title.ratings.tsv.gz` inside Rust `scena_core` (zero direct SQLite3/zlib in Swift).
public final class IMDbRatingsDatabase: @unchecked Sendable {
    public static let defaultDatasetURL = URL(string: "https://datasets.imdbws.com/title.ratings.tsv.gz")!
    public static let fileName = "imdb_ratings.sqlite"
    public static let expectedHeader = "tconst\taverageRating\tnumVotes"
    public static let maxCompressedBytes: Int64 = 50 * 1024 * 1024
    public static let maxInflatedBytes: Int64 = 256 * 1024 * 1024
    public static let maxLineBytes = 4096
    public static let maxRows = 5_000_000
    public static let defaultMinRowFloor = 500_000
    public static let weeklyRefreshInterval: TimeInterval = 7 * 24 * 3600

    public struct BuildMetadata: Sendable {
        public let runDate: String?
        public let etag: String?
        public let lastModified: String?
        public let importedAt: Date

        public init(runDate: String?, etag: String?, lastModified: String?, importedAt: Date = Date()) {
            self.runDate = runDate
            self.etag = etag
            self.lastModified = lastModified
            self.importedAt = importedAt
        }
    }

    public let directory: URL
    public let dbURL: URL
    public let datasetURL: URL
    public let minRowFloor: Int
    private let session: URLSession
    private let lock = NSLock()
    private var inFlightRefresh: Task<IMDbRefreshResult, Error>?
    private var inFlightRefreshToken: UUID?

    public convenience init(
        appSupportDir: URL,
        datasetURL: URL = IMDbRatingsDatabase.defaultDatasetURL,
        minRowFloor: Int = IMDbRatingsDatabase.defaultMinRowFloor,
        session: URLSession = IMDbRatingsDatabase.makeDefaultSession()
    ) {
        self.init(
            directory: appSupportDir.appendingPathComponent("ratings", isDirectory: true),
            datasetURL: datasetURL,
            minRowFloor: minRowFloor,
            session: session
        )
    }

    public init(
        directory: URL,
        datasetURL: URL = IMDbRatingsDatabase.defaultDatasetURL,
        minRowFloor: Int = IMDbRatingsDatabase.defaultMinRowFloor,
        session: URLSession = IMDbRatingsDatabase.makeDefaultSession()
    ) {
        self.directory = directory
        self.dbURL = directory.appendingPathComponent(Self.fileName)
        self.datasetURL = datasetURL
        self.minRowFloor = minRowFloor
        self.session = session
    }

    deinit {
        _ = try? ScenaCoreBridge.shared?.dispatch(op: "ratings_imdb.close", payload: ["dbPath": dbURL.path])
    }

    public static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 120
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }

    public var isAvailable: Bool {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return false }
        return status().exists
    }

    /// Sub-millisecond B-tree primary key lookup for `tconst` (e.g. `tt1375666`).
    public func lookup(tconst: String) -> IMDbRatingRecord? {
        guard let clean = MediaIdentityNormalizer.extractIMDbID(from: tconst),
              let bridge = ScenaCoreBridge.shared,
              FileManager.default.fileExists(atPath: dbURL.path) else {
            return nil
        }
        guard let data = try? bridge.dispatch(
            op: "ratings_imdb.lookup",
            payload: ["dbPath": dbURL.path, "tconst": clean]
        ),
              let found = data["found"] as? Bool, found,
              let rec = data["record"] as? [String: Any],
              let rating = (rec["rating"] as? NSNumber)?.doubleValue,
              let votes = (rec["votes"] as? NSNumber)?.intValue else {
            return nil
        }
        return IMDbRatingRecord(tconst: (rec["tconst"] as? String) ?? clean, rating: rating, votes: votes)
    }

    public func status() -> IMDbDatabaseStatus {
        guard FileManager.default.fileExists(atPath: dbURL.path),
              let bridge = ScenaCoreBridge.shared,
              let data = try? bridge.dispatch(op: "ratings_imdb.status", payload: ["dbPath": dbURL.path]),
              let exists = data["exists"] as? Bool, exists else {
            return IMDbDatabaseStatus(exists: false, dbPath: dbURL.path, rowCount: 0)
        }
        let formatter = ISO8601DateFormatter()
        let rowCount = (data["rowCount"] as? NSNumber)?.intValue ?? 0
        let fileSize = (data["fileSizeBytes"] as? NSNumber)?.int64Value ?? 0
        return IMDbDatabaseStatus(
            exists: true,
            dbPath: (data["dbPath"] as? String) ?? dbURL.path,
            rowCount: rowCount,
            runDate: data["runDate"] as? String,
            etag: data["etag"] as? String,
            lastModified: data["lastModified"] as? String,
            importedAt: (data["importedAt"] as? String).flatMap { formatter.date(from: $0) },
            lastCheckedAt: (data["lastCheckedAt"] as? String).flatMap { formatter.date(from: $0) },
            fileSizeBytes: fileSize
        )
    }

    /// True only when user opted in AND a DB already exists AND last import/check is older than 7 days.
    public func shouldAutoRefresh(enabled: Bool, now: Date = Date()) -> Bool {
        guard enabled else { return false }
        let st = status()
        guard st.exists else { return false }
        if let bridge = ScenaCoreBridge.shared {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            var payload: [String: Any] = [
                "action": "weekly_refresh_due",
                "exists": st.exists,
                "nowEpoch": Int64(now.timeIntervalSince1970)
            ]
            if let last = st.lastCheckedAt { payload["lastCheckedIso"] = iso.string(from: last) }
            if let imp = st.importedAt { payload["importedAtIso"] = iso.string(from: imp) }
            if let res = try? bridge.dispatch(op: "ratings_match.score_candidates", payload: payload),
               let due = res["due"] as? Bool {
                return due
            }
        }
        guard let anchor = [st.lastCheckedAt, st.importedAt].compactMap({ $0 }).max() else {
            return true
        }
        return now.timeIntervalSince(anchor) >= Self.weeklyRefreshInterval
    }

    public func refresh(force: Bool = false) async throws -> IMDbRefreshResult {
        let task: Task<IMDbRefreshResult, Error> = lock.withLock {
            if let existing = inFlightRefresh {
                return existing
            }
            let token = UUID()
            let created = Task { [self] () throws -> IMDbRefreshResult in
                defer {
                    self.lock.withLock {
                        if self.inFlightRefreshToken == token {
                            self.inFlightRefresh = nil
                            self.inFlightRefreshToken = nil
                        }
                    }
                }
                return try await self.performRefresh(force: force)
            }
            inFlightRefresh = created
            inFlightRefreshToken = token
            return created
        }
        return try await task.value
    }

    private func performRefresh(force: Bool) async throws -> IMDbRefreshResult {
        guard datasetURL.scheme?.lowercased() == "https",
              let host = datasetURL.host,
              !host.isEmpty else {
            throw RatingsError.insecureURL(datasetURL.absoluteString)
        }
        let started = ContinuousClock.now
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let token = UUID().uuidString
        let downloadURL = directory.appendingPathComponent("imdb_ratings.download.\(token).tmp")
        let buildURL = directory.appendingPathComponent("imdb_ratings.build.\(token).sqlite")
        defer {
            try? fm.removeItem(at: downloadURL)
            for suffix in ["", "-wal", "-shm"] {
                try? fm.removeItem(atPath: buildURL.path + suffix)
            }
        }

        var request = URLRequest(url: datasetURL, timeoutInterval: 60)
        if !force, let etag = status().etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let downloader = StreamingFileDownloader(destinationURL: downloadURL, maxBytes: Self.maxCompressedBytes)
        let (http, bytesDownloaded) = try await downloader.download(request: request, session: session)

        if http.statusCode == 304 {
            let st = status()
            updateLastChecked(Date())
            return IMDbRefreshResult(
                status: .upToDate,
                runDate: st.runDate,
                rowCount: st.rowCount,
                bytesDownloaded: 0,
                elapsedMs: elapsedMilliseconds(since: started),
                dbPath: dbURL.path
            )
        }
        guard http.statusCode == 200 else {
            throw RatingsError.httpStatus(http.statusCode)
        }

        let meta = BuildMetadata(
            runDate: http.value(forHTTPHeaderField: "x-amz-meta-run-date"),
            etag: http.value(forHTTPHeaderField: "ETag"),
            lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
            importedAt: Date()
        )
        let rowCount = try Self.buildDatabaseFromGzip(
            gzURL: downloadURL,
            outputSQLiteURL: buildURL,
            metadata: meta,
            minRowFloor: minRowFloor
        )
        try swapDatabaseAtomically(buildURL: buildURL)
        return IMDbRefreshResult(
            status: .updated,
            runDate: meta.runDate,
            rowCount: rowCount,
            bytesDownloaded: bytesDownloaded,
            elapsedMs: elapsedMilliseconds(since: started),
            dbPath: dbURL.path
        )
    }

    public static func buildDatabaseFromGzip(
        gzURL: URL,
        outputSQLiteURL: URL,
        metadata: BuildMetadata,
        minRowFloor: Int = defaultMinRowFloor
    ) throws -> Int {
        try IMDbRatingsImporter.buildDatabaseFromGzip(
            gzURL: gzURL,
            outputSQLiteURL: outputSQLiteURL,
            metadata: metadata,
            minRowFloor: minRowFloor
        )
    }

    private func swapDatabaseAtomically(buildURL: URL) throws {
        try lock.withLock {
            _ = try? ScenaCoreBridge.shared?.dispatch(op: "ratings_imdb.close", payload: ["dbPath": dbURL.path])
            let fm = FileManager.default
            if fm.fileExists(atPath: dbURL.path) {
                _ = try fm.replaceItemAt(dbURL, withItemAt: buildURL)
            } else {
                try fm.moveItem(at: buildURL, to: dbURL)
            }
        }
    }

    private func updateLastChecked(_ date: Date) {
        lock.withLock {
            guard let bridge = ScenaCoreBridge.shared else { return }
            let stamp = ISO8601DateFormatter().string(from: date)
            _ = try? bridge.dispatch(
                op: "ratings_imdb.update_last_checked",
                payload: ["dbPath": dbURL.path, "timestamp": stamp]
            )
        }
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}
