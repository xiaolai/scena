import CryptoKit
import Foundation
import os

/// Optional user-key TMDb client supporting v3 API key and v4 Bearer token stored in Keychain.
/// Never logs or exposes credentials in errors, caches, or URLs.
public final class TMDbClient: Sendable {
    public static let apiHost = "api.themoviedb.org"
    public static let imageHost = "image.tmdb.org"
    public static let defaultCacheCapBytes: Int64 = 256 * 1024 * 1024
    public static let watchProvidersCacheTTLSeconds: TimeInterval = 7 * 24 * 3600
    public static let maxRetryAfterSeconds: Double = 10.0
    public static let maxJSONResponseBytes = 2 * 1024 * 1024
    public static let maxImageResponseBytes = 10 * 1024 * 1024

    public let cacheDirectory: URL
    public let maxCacheBytes: Int64
    private let secretStore: any SecretStore
    private let secretAccount: String
    private let session: URLSession
    private let ratingsCacheStore: RatingsCacheStore?
    private let sleepHandler: @Sendable (Double) async -> Void
    private let statusLock = OSAllocatedUnfairLock<TMDbClientStatus>(initialState: .disabled)

    public init(
        appSupportDir: URL,
        secretStore: any SecretStore = KeychainSecretStore(service: KeychainSecretStore.tmdbService),
        secretAccount: String = KeychainSecretStore.defaultAccount,
        session: URLSession = TMDbClient.makeDefaultSession(),
        ratingsCacheStore: RatingsCacheStore? = nil,
        maxCacheBytes: Int64 = TMDbClient.defaultCacheCapBytes,
        sleepHandler: @escaping @Sendable (Double) async -> Void = { seconds in
            guard seconds > 0 else { return }
            try? await Task.sleep(for: .milliseconds(Int64((seconds * 1000).rounded())))
        }
    ) {
        self.cacheDirectory = appSupportDir.appendingPathComponent("metadata/tmdb", isDirectory: true)
        self.secretStore = secretStore
        self.secretAccount = secretAccount
        self.session = session
        self.ratingsCacheStore = ratingsCacheStore
        self.maxCacheBytes = maxCacheBytes
        self.sleepHandler = sleepHandler
        let hasKey = secretStore.get(account: secretAccount) != nil
        self.statusLock.withLock { $0 = hasKey ? .configured : .disabled }
    }

    public static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }

    public var isConfigured: Bool {
        secretStore.get(account: secretAccount) != nil
    }

    public var status: TMDbClientStatus {
        guard isConfigured else {
            statusLock.withLock { $0 = .disabled }
            return .disabled
        }
        return statusLock.withLock { $0 }
    }

    public func refreshConfiguredStatus() {
        let hasKey = isConfigured
        statusLock.withLock { current in
            if !hasKey {
                current = .disabled
            } else if current == .disabled {
                current = .configured
            }
        }
    }

    public func resetStatusAfterKeyChange() {
        statusLock.withLock { $0 = isConfigured ? .configured : .disabled }
    }

    public func search(
        query: String,
        year: Int? = nil,
        type: TMDbMediaType,
        language: TMDbLanguage = .fromSystemLocale()
    ) async throws -> [TMDbSearchCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard let key = secretStore.get(account: secretAccount) else {
            statusLock.withLock { $0 = .disabled }
            throw TMDbError.missingKey
        }

        var queryItems = [
            URLQueryItem(name: "query", value: trimmed),
            URLQueryItem(name: "language", value: language.rawValue),
            URLQueryItem(name: "include_adult", value: "false")
        ]
        if let year {
            queryItems.append(URLQueryItem(name: type == .movie ? "year" : "first_air_date_year", value: String(year)))
        }
        let cacheKey = "search_\(type.rawValue)_\(language.rawValue)_\(year ?? 0)_\(trimmed.lowercased())"
        var reqPayload: [String: Any] = [
            "provider": "tmdb_search",
            "query": trimmed,
            "mediaType": type.rawValue,
            "language": language.rawValue,
            "apiKeyOrToken": key
        ]
        if let year { reqPayload["year"] = year }
        let data = try await fetchJSON(
            requestPayload: reqPayload,
            fallbackPath: "/3/search/\(type.rawValue)",
            fallbackQueryItems: queryItems,
            apiKeyOrToken: key,
            cacheKey: cacheKey
        )
        if let body = String(data: data, encoding: .utf8),
           let bridge = try? ScenaCoreBridge.requireShared(),
           let parsed = try? bridge.dispatch(
            op: "ratings_http.parse_response",
            payload: ["provider": "tmdb_search", "mediaType": type.rawValue, "body": body]
           ),
           let rows = parsed["items"] as? [[String: Any]] {
            return rows.compactMap { row -> TMDbSearchCandidate? in
                guard let id = (row["id"] as? NSNumber)?.intValue else { return nil }
                return TMDbSearchCandidate(
                    id: id,
                    mediaType: type,
                    title: ((row["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    originalTitle: row["originalTitle"] as? String,
                    year: (row["year"] as? NSNumber)?.intValue,
                    overview: (row["overview"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                    posterPath: Self.sanitizedImagePath(row["posterPath"] as? String),
                    backdropPath: Self.sanitizedImagePath(row["backdropPath"] as? String),
                    voteAverage: (row["voteAverage"] as? NSNumber)?.doubleValue
                )
            }
        }
        let decoded = try JSONDecoder().decode(TMDbSearchEnvelope.self, from: data)
        return decoded.results.map { row in
            TMDbSearchCandidate(
                id: row.id,
                mediaType: type,
                title: (row.title ?? row.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                originalTitle: (row.original_title ?? row.original_name),
                year: Self.extractYear(row.release_date ?? row.first_air_date),
                overview: row.overview?.trimmingCharacters(in: .whitespacesAndNewlines),
                posterPath: Self.sanitizedImagePath(row.poster_path),
                backdropPath: Self.sanitizedImagePath(row.backdrop_path),
                voteAverage: row.vote_average
            )
        }
    }

    public func details(
        id: Int,
        type: TMDbMediaType,
        language: TMDbLanguage = .fromSystemLocale()
    ) async throws -> TMDbMediaDetail {
        guard let key = secretStore.get(account: secretAccount) else {
            statusLock.withLock { $0 = .disabled }
            throw TMDbError.missingKey
        }

        let queryItems = [
            URLQueryItem(name: "language", value: language.rawValue),
            URLQueryItem(name: "append_to_response", value: "credits,external_ids")
        ]
        let cacheKey = "detail_\(type.rawValue)_\(id)_\(language.rawValue)"
        let reqPayload: [String: Any] = [
            "provider": "tmdb_details",
            "tmdbId": id,
            "mediaType": type.rawValue,
            "language": language.rawValue,
            "apiKeyOrToken": key
        ]
        let data = try await fetchJSON(
            requestPayload: reqPayload,
            fallbackPath: "/3/\(type.rawValue)/\(id)",
            fallbackQueryItems: queryItems,
            apiKeyOrToken: key,
            cacheKey: cacheKey
        )
        if let body = String(data: data, encoding: .utf8),
           let bridge = try? ScenaCoreBridge.requireShared(),
           let parsed = try? bridge.dispatch(
            op: "ratings_http.parse_response",
            payload: ["provider": "tmdb_details", "mediaType": type.rawValue, "body": body]
           ),
           let detail = parsed["detail"] as? [String: Any],
           let detailID = (detail["id"] as? NSNumber)?.intValue {
            let castRows = (detail["cast"] as? [[String: Any]]) ?? []
            let cast = castRows.compactMap { m -> TMDbCastMember? in
                guard let name = (m["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                    return nil
                }
                let character = (m["character"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return TMDbCastMember(name: name, character: character?.isEmpty == true ? nil : character)
            }
            return TMDbMediaDetail(
                id: detailID,
                mediaType: type,
                title: ((detail["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                originalTitle: detail["originalTitle"] as? String,
                year: (detail["year"] as? NSNumber)?.intValue,
                runtimeMinutes: (detail["runtimeMinutes"] as? NSNumber)?.intValue,
                overview: (detail["overview"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                genres: (detail["genres"] as? [String]) ?? [],
                cast: cast,
                imdbID: detail["imdbId"] as? String,
                posterPath: Self.sanitizedImagePath(detail["posterPath"] as? String),
                backdropPath: Self.sanitizedImagePath(detail["backdropPath"] as? String),
                voteAverage: (detail["voteAverage"] as? NSNumber)?.doubleValue,
                voteCount: (detail["voteCount"] as? NSNumber)?.intValue
            )
        }
        let row = try JSONDecoder().decode(TMDbDetailEnvelope.self, from: data)
        let runtime = row.runtime ?? row.episode_run_time?.first
        let cast = (row.credits?.cast ?? [])
            .prefix(15)
            .compactMap { member -> TMDbCastMember? in
                let name = member.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return nil }
                let character = member.character?.trimmingCharacters(in: .whitespacesAndNewlines)
                return TMDbCastMember(name: name, character: character?.isEmpty == true ? nil : character)
            }
        let imdbID = row.external_ids?.imdb_id.flatMap { MediaIdentityNormalizer.extractIMDbID(from: $0) }
        return TMDbMediaDetail(
            id: row.id,
            mediaType: type,
            title: (row.title ?? row.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            originalTitle: row.original_title ?? row.original_name,
            year: Self.extractYear(row.release_date ?? row.first_air_date),
            runtimeMinutes: runtime,
            overview: row.overview?.trimmingCharacters(in: .whitespacesAndNewlines),
            genres: (row.genres ?? []).map(\.name).filter { !$0.isEmpty },
            cast: cast,
            imdbID: imdbID,
            posterPath: Self.sanitizedImagePath(row.poster_path),
            backdropPath: Self.sanitizedImagePath(row.backdrop_path),
            voteAverage: row.vote_average,
            voteCount: row.vote_count
        )
    }

    /// Fetches official streaming/rent/buy watch providers for a title (7-day cached).
    public func fetchWatchProviders(
        tmdbID: Int,
        mediaType: TMDbMediaType,
        region: String = StreamingProviderMapper.defaultRegionCode()
    ) async throws -> TMDbWatchProvidersRegion? {
        guard let key = secretStore.get(account: secretAccount) else {
            statusLock.withLock { $0 = .disabled }
            throw TMDbError.missingKey
        }
        let targetRegion = StreamingProviderMapper.sanitizedRegionCode(region)
        let cacheKey = "watch_providers_\(mediaType.rawValue)_\(tmdbID)"
        let data: Data
        if let sqliteJSON = ratingsCacheStore?.getTMDbCache(cacheKey: cacheKey),
           let sqliteData = sqliteJSON.data(using: .utf8) {
            data = sqliteData
            statusLock.withLock { $0 = .configured }
        } else {
            data = try await fetchJSON(
                requestPayload: [
                    "provider": "tmdb_watch_providers",
                    "tmdbId": tmdbID,
                    "mediaType": mediaType.rawValue,
                    "apiKeyOrToken": key
                ],
                fallbackPath: "/3/\(mediaType.rawValue)/\(tmdbID)/watch/providers",
                fallbackQueryItems: [],
                apiKeyOrToken: key,
                cacheKey: cacheKey,
                ttlSeconds: Self.watchProvidersCacheTTLSeconds
            )
            if let text = String(data: data, encoding: .utf8) {
                ratingsCacheStore?.saveTMDbCache(
                    cacheKey: cacheKey,
                    payloadJSON: text,
                    ttlSeconds: Self.watchProvidersCacheTTLSeconds
                )
            }
        }
        if let body = String(data: data, encoding: .utf8),
           let bridge = try? ScenaCoreBridge.requireShared(),
           let parsed = try? bridge.dispatch(
            op: "ratings_http.parse_response",
            payload: ["provider": "tmdb_watch_providers", "region": targetRegion, "body": body]
           ) {
            guard let regionCode = parsed["regionCode"] as? String else { return nil }
            func mapCoreRows(_ rows: Any?) -> [TMDbWatchProviderEntry] {
                ((rows as? [[String: Any]]) ?? []).compactMap { row in
                    guard let name = (row["providerName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !name.isEmpty else { return nil }
                    return TMDbWatchProviderEntry(
                        providerID: (row["providerId"] as? NSNumber)?.intValue ?? 0,
                        providerName: name,
                        logoPath: Self.sanitizedImagePath(row["logoPath"] as? String)
                    )
                }
            }
            return TMDbWatchProvidersRegion(
                regionCode: regionCode,
                link: (parsed["link"] as? String).flatMap { MediaIdentityNormalizer.validatedHTTPSURL($0) },
                flatrate: mapCoreRows(parsed["flatrate"]),
                free: mapCoreRows(parsed["free"]),
                ads: mapCoreRows(parsed["ads"]),
                rent: mapCoreRows(parsed["rent"]),
                buy: mapCoreRows(parsed["buy"])
            )
        }
        let decoded = try JSONDecoder().decode(TMDbWatchProvidersEnvelope.self, from: data)
        let selectedKey: String
        let regionRow: TMDbWatchProvidersEnvelope.RegionRow
        if let exact = decoded.results[targetRegion] {
            selectedKey = targetRegion
            regionRow = exact
        } else if let fallback = decoded.results["US"] {
            selectedKey = "US"
            regionRow = fallback
        } else {
            return nil
        }
        func mapRows(_ rows: [TMDbWatchProvidersEnvelope.ProviderRow]?) -> [TMDbWatchProviderEntry] {
            (rows ?? []).map {
                TMDbWatchProviderEntry(
                    providerID: $0.provider_id,
                    providerName: $0.provider_name.trimmingCharacters(in: .whitespacesAndNewlines),
                    logoPath: Self.sanitizedImagePath($0.logo_path)
                )
            }.filter { !$0.providerName.isEmpty }
        }
        return TMDbWatchProvidersRegion(
            regionCode: selectedKey,
            link: regionRow.link.flatMap { MediaIdentityNormalizer.validatedHTTPSURL($0) },
            flatrate: mapRows(regionRow.flatrate),
            free: mapRows(regionRow.free),
            ads: mapRows(regionRow.ads),
            rent: mapRows(regionRow.rent),
            buy: mapRows(regionRow.buy)
        )
    }

    /// Downloads and caches a poster (`w500`) or backdrop (`w1280`) image atomically.
    public func fetchImage(path rawPath: String, tmdbID: Int, isBackdrop: Bool) async throws -> URL {
        guard let safePath = Self.sanitizedImagePath(rawPath) else {
            throw TMDbError.invalidImagePath
        }
        let size = isBackdrop ? "w1280" : "w500"
        let folderName = isBackdrop ? "backdrops" : "posters"
        let targetURL = cacheDirectory
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent("\(tmdbID)_\(size).jpg")
        if FileManager.default.fileExists(atPath: targetURL.path) {
            touchModificationDate(targetURL)
            return targetURL
        }

        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.imageHost
        components.path = "/t/p/\(size)\(safePath)"
        guard let url = components.url, url.host == Self.imageHost, url.scheme == "https" else {
            throw TMDbError.insecureURL
        }
        let request = URLRequest(url: url, timeoutInterval: 15)
        let (data, response) = try await performWithRetry(request: request, maxBytes: Self.maxImageResponseBytes)
        guard let http = response as? HTTPURLResponse else {
            throw TMDbError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw TMDbError.httpStatus(http.statusCode)
        }
        try writeAtomicCacheFile(data: data, to: targetURL)
        return targetURL
    }

    public func cacheSizeBytes() -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: cacheDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if vals?.isRegularFile == true {
                total += Int64(vals?.fileSize ?? 0)
            }
        }
        return total
    }

    public func purgeCache() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cacheDirectory.path) else { return }
        try fm.removeItem(at: cacheDirectory)
    }

    static func isBearerToken(_ credential: String) -> Bool {
        credential.hasPrefix("eyJ") || (credential.count > 40 && credential.contains("."))
    }

    private func fetchJSON(
        requestPayload: [String: Any],
        fallbackPath: String,
        fallbackQueryItems: [URLQueryItem],
        apiKeyOrToken: String,
        cacheKey: String,
        ttlSeconds: TimeInterval? = nil
    ) async throws -> Data {
        let jsonFile = cacheFileURL(folder: "json", key: cacheKey, ext: "json")
        if let cached = try? Data(contentsOf: jsonFile), !cached.isEmpty {
            let isFresh: Bool
            if let ttlSeconds {
                let attrs = try? FileManager.default.attributesOfItem(atPath: jsonFile.path)
                let modified = attrs?[.modificationDate] as? Date ?? .distantPast
                isFresh = Date().timeIntervalSince(modified) < ttlSeconds
            } else {
                isFresh = true
            }
            if isFresh {
                if ttlSeconds == nil {
                    touchModificationDate(jsonFile)
                }
                statusLock.withLock { $0 = .configured }
                return cached
            }
        }

        let builtRequest: URLRequest
        if let bridge = try? ScenaCoreBridge.requireShared(),
           let built = try? bridge.dispatch(op: "ratings_http.build_request", payload: requestPayload),
           let rawURL = (built["url"] as? String)?.replacingOccurrences(of: "credits%2Cexternal_ids", with: "credits,external_ids"),
           let url = URL(string: rawURL),
           url.scheme == "https",
           url.host == Self.apiHost {
            let timeout = ((built["timeoutMs"] as? NSNumber)?.doubleValue ?? 12000) / 1000.0
            var req = URLRequest(url: url, timeoutInterval: timeout)
            req.httpMethod = (built["method"] as? String) ?? "GET"
            if let headers = built["headers"] as? [String: String] {
                for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            }
            if req.value(forHTTPHeaderField: "Authorization") == nil && Self.isBearerToken(apiKeyOrToken) {
                req.setValue("Bearer \(apiKeyOrToken)", forHTTPHeaderField: "Authorization")
            }
            builtRequest = req
        } else {
            var components = URLComponents()
            components.scheme = "https"
            components.host = Self.apiHost
            components.path = fallbackPath
            var items = fallbackQueryItems
            let useBearer = Self.isBearerToken(apiKeyOrToken)
            if !useBearer {
                items.append(URLQueryItem(name: "api_key", value: apiKeyOrToken))
            }
            components.queryItems = items
            guard let url = components.url, url.scheme == "https", url.host == Self.apiHost else {
                throw TMDbError.insecureURL
            }
            var req = URLRequest(url: url, timeoutInterval: 12)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if useBearer {
                req.setValue("Bearer \(apiKeyOrToken)", forHTTPHeaderField: "Authorization")
            }
            builtRequest = req
        }

        let (data, response) = try await performWithRetry(request: builtRequest, maxBytes: Self.maxJSONResponseBytes)
        guard let http = response as? HTTPURLResponse else {
            throw TMDbError.invalidResponse
        }
        switch http.statusCode {
        case 200...299:
            statusLock.withLock { $0 = .configured }
            try? writeAtomicCacheFile(data: data, to: jsonFile)
            return data
        case 401:
            statusLock.withLock { $0 = .invalidKey }
            throw TMDbError.invalidKey
        case 429:
            statusLock.withLock { $0 = .rateLimited }
            let retryAfter = Self.parseRetryAfter(http)
            throw TMDbError.rateLimited(retryAfterSeconds: retryAfter)
        default:
            statusLock.withLock { $0 = .error("HTTP \(http.statusCode)") }
            throw TMDbError.httpStatus(http.statusCode)
        }
    }

    private func performWithRetry(request: URLRequest, maxBytes: Int) async throws -> (Data, URLResponse) {
        for attempt in 0...1 {
            let (data, response) = try await session.data(for: request)
            guard data.count <= maxBytes else {
                throw TMDbError.responseTooLarge(data.count)
            }
            guard let http = response as? HTTPURLResponse else {
                throw TMDbError.invalidResponse
            }
            if http.statusCode == 429 && attempt == 0 {
                let wait = min(Self.maxRetryAfterSeconds, max(0, Self.parseRetryAfter(http) ?? 1.0))
                await sleepHandler(wait)
                continue
            }
            return (data, response)
        }
        throw TMDbError.invalidResponse
    }

    private static func parseRetryAfter(_ response: HTTPURLResponse) -> Double? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = Double(raw),
              seconds.isFinite,
              seconds >= 0 else {
            return nil
        }
        return min(maxRetryAfterSeconds, seconds)
    }

    private func cacheFileURL(folder: String, key: String, ext: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return cacheDirectory
            .appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent("\(digest).\(ext)")
    }

    private func writeAtomicCacheFile(data: Data, to fileURL: URL) throws {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
        pruneCacheIfNeeded()
    }

    private func touchModificationDate(_ fileURL: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
    }

    private func pruneCacheIfNeeded() {
        let fm = FileManager.default
        guard maxCacheBytes > 0,
              let enumerator = fm.enumerator(
                at: cacheDirectory,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
              ) else { return }

        var entries: [(url: URL, size: Int64, modified: Date)] = []
        var totalSize: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            let size = Int64(vals.fileSize ?? 0)
            totalSize += size
            entries.append((fileURL, size, vals.contentModificationDate ?? .distantPast))
        }
        guard totalSize > maxCacheBytes else { return }
        for entry in entries.sorted(by: { $0.modified < $1.modified }) {
            try? fm.removeItem(at: entry.url)
            totalSize -= entry.size
            if totalSize <= maxCacheBytes { break }
        }
    }

    private static func sanitizedImagePath(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.hasPrefix("/"),
              !trimmed.contains(".."),
              !trimmed.contains("://"),
              !trimmed.contains("?"),
              !trimmed.contains("#") else {
            return nil
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-"))
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        return trimmed
    }

    private static func extractYear(_ raw: String?) -> Int? {
        guard let raw, raw.count >= 4, let year = Int(raw.prefix(4)), (1888...2200).contains(year) else {
            return nil
        }
        return year
    }
}
