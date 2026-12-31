import Foundation

/// Honest, zero-bypass Douban ratings client.
/// - Default OFF (opt-in polite lookup only).
/// - Zero retries on 403/418/429, empty `[]`, network error, or CAPTCHA markers.
/// - Trips persistent 6-hour circuit breaker in `ratings_cache.sqlite`.
/// - Always emits a guaranteed 1-click `search.douban.com` fallback URL.
public actor DoubanRatingsClient {
    public static let defaultSuggestEndpoint = URL(string: "https://movie.douban.com/j/subject_suggest")!
    public static let hitTTLSeconds: TimeInterval = 30 * 24 * 3600
    public static let missTTLSeconds: TimeInterval = 24 * 3600
    public static let blockedTTLSeconds: TimeInterval = 6 * 3600
    public static let minSpacingSeconds: TimeInterval = 2.5
    public static let maxResponseBytes = 512 * 1024

    public static let captchaMarkers: [String] = [
        "sec.douban.com",
        "captcha",
        "异常请求",
        "<title>登录</title>"
    ]

    private let cacheStore: RatingsCacheStore
    private let secretStore: any SecretStore
    private let tokenAccount: String
    private let session: URLSession
    private let minSpacing: TimeInterval
    private let sleepHandler: @Sendable (TimeInterval) async -> Void
    private var isEnabled: Bool
    private var customEndpointURL: URL?
    private var lastRequestAt: Date?

    public init(
        cacheStore: RatingsCacheStore,
        secretStore: any SecretStore = KeychainSecretStore(service: KeychainSecretStore.doubanService),
        tokenAccount: String = KeychainSecretStore.doubanTokenAccount,
        isEnabled: Bool = false,
        customEndpointURL: URL? = nil,
        session: URLSession = DoubanRatingsClient.makeDefaultSession(),
        minSpacingSeconds: TimeInterval = DoubanRatingsClient.minSpacingSeconds,
        sleepHandler: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            guard seconds > 0 else { return }
            try? await Task.sleep(for: .milliseconds(Int64((seconds * 1000).rounded())))
        }
    ) {
        self.cacheStore = cacheStore
        self.secretStore = secretStore
        self.tokenAccount = tokenAccount
        self.isEnabled = isEnabled
        self.customEndpointURL = customEndpointURL.flatMap { MediaIdentityNormalizer.validatedHTTPSURL($0.absoluteString) }
        self.session = session
        self.minSpacing = max(0, minSpacingSeconds)
        self.sleepHandler = sleepHandler
    }

    public static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 6
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }

    public func updateConfiguration(isEnabled: Bool, customEndpointRaw: String?) {
        self.isEnabled = isEnabled
        if let raw = customEndpointRaw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            self.customEndpointURL = MediaIdentityNormalizer.validatedHTTPSURL(raw)
        } else {
            self.customEndpointURL = nil
        }
    }

    public func currentBreakerUntil(now: Date = Date()) -> Date? {
        cacheStore.doubanBreakerUntil(now: now)
    }

    public func lookup(
        normKey: String,
        title: String,
        originalTitle: String?,
        year: Int?,
        now: Date = Date()
    ) async -> DoubanLookupResult {
        let searchURL = RatingLinkValidator.doubanSearchURL(title: title, originalTitle: originalTitle)

        // 1. Check 30-day hit / 24h miss / 6h blocked cache first.
        if let cached = cacheStore.getDoubanCache(normKey: normKey, now: now) {
            switch cached.status {
            case "hit":
                return .hit(DoubanRatingRecord(
                    doubanID: cached.doubanID,
                    title: cached.title,
                    rating: cached.rating,
                    votes: cached.votes,
                    source: cached.source,
                    fetchedAt: cached.fetchedAt,
                    expiresAt: cached.expiresAt
                ))
            case "blocked":
                return .blocked(until: cached.expiresAt, searchURL: searchURL)
            default:
                return .miss(searchURL: searchURL)
            }
        }

        // 2. Respect opt-in default OFF — ZERO outbound network requests when disabled.
        guard isEnabled else {
            return .disabled(searchURL: searchURL)
        }

        // 3. Respect persistent 6-hour circuit breaker.
        if let until = cacheStore.doubanBreakerUntil(now: now) {
            return .blocked(until: until, searchURL: searchURL)
        }

        // 4. Build polite request URL (prefer CJK/original title when present).
        let queryText = Self.preferredQuery(title: title, originalTitle: originalTitle)
        guard !queryText.isEmpty, let requestURL = buildRequestURL(query: queryText) else {
            return .miss(searchURL: searchURL)
        }

        await waitForSpacing()

        let token = secretStore.get(account: tokenAccount)
        var request: URLRequest
        if let bridge = try? ScenaCoreBridge.requireShared() {
            var payload: [String: Any] = ["provider": "douban_suggest", "query": queryText]
            if let custom = customEndpointURL?.absoluteString { payload["doubanEndpoint"] = custom }
            if let token, !token.isEmpty { payload["doubanToken"] = token }
            if let built = try? bridge.dispatch(op: "ratings_http.build_request", payload: payload),
               let rawURL = built["url"] as? String,
               let builtURL = URL(string: rawURL),
               builtURL.scheme?.lowercased() == "https" {
                request = URLRequest(url: builtURL, timeoutInterval: 6)
                if let headers = built["headers"] as? [String: String] {
                    for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
                }
            } else {
                request = URLRequest(url: requestURL, timeoutInterval: 6)
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                if let token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            }
        } else {
            request = URLRequest(url: requestURL, timeoutInterval: 6)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        }

        // 5. Execute single request — ZERO retries on any error, empty `[]`, block status, or CAPTCHA HTML.
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            cacheStore.saveDoubanCache(
                normKey: normKey,
                doubanID: nil,
                title: nil,
                rating: nil,
                votes: nil,
                source: "api",
                status: "miss",
                ttlSeconds: Self.missTTLSeconds,
                now: now
            )
            return .miss(searchURL: searchURL)
        }

        guard let http = response as? HTTPURLResponse else {
            return .miss(searchURL: searchURL)
        }

        if http.statusCode == 403 || http.statusCode == 418 || http.statusCode == 429 {
            return tripBreaker(normKey: normKey, searchURL: searchURL, now: now)
        }

        guard http.statusCode == 200, data.count <= Self.maxResponseBytes else {
            cacheStore.saveDoubanCache(
                normKey: normKey,
                doubanID: nil,
                title: nil,
                rating: nil,
                votes: nil,
                source: "api",
                status: "miss",
                ttlSeconds: Self.missTTLSeconds,
                now: now
            )
            return .miss(searchURL: searchURL)
        }

        let bodyText = String(data: data, encoding: .utf8) ?? ""
        if Self.looksLikeBlockedOrCaptcha(bodyText) {
            return tripBreaker(normKey: normKey, searchURL: searchURL, now: now)
        }

        let trimmed = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "[]" {
            // Silent empty array on unauthenticated Douban client — treat as soft-block with 0 retries.
            return tripBreaker(normKey: normKey, searchURL: searchURL, now: now)
        }

        guard let parsed = Self.parseResponse(
            data: data,
            title: title,
            originalTitle: originalTitle,
            year: year
        ) else {
            cacheStore.saveDoubanCache(
                normKey: normKey,
                doubanID: nil,
                title: nil,
                rating: nil,
                votes: nil,
                source: "api",
                status: "miss",
                ttlSeconds: Self.missTTLSeconds,
                now: now
            )
            return .miss(searchURL: searchURL)
        }

        let expires = now.addingTimeInterval(Self.hitTTLSeconds)
        cacheStore.saveDoubanCache(
            normKey: normKey,
            doubanID: parsed.doubanID,
            title: parsed.title,
            rating: parsed.rating,
            votes: parsed.votes,
            source: "api",
            status: "hit",
            ttlSeconds: Self.hitTTLSeconds,
            now: now
        )
        return .hit(DoubanRatingRecord(
            doubanID: parsed.doubanID,
            title: parsed.title,
            rating: parsed.rating,
            votes: parsed.votes,
            source: "api",
            fetchedAt: now,
            expiresAt: expires
        ))
    }

    public static func looksLikeBlockedOrCaptcha(_ body: String) -> Bool {
        let lower = body.lowercased()
        return captchaMarkers.contains(where: { lower.contains($0.lowercased()) })
    }

    private func tripBreaker(normKey: String, searchURL: URL, now: Date) -> DoubanLookupResult {
        let until = cacheStore.tripDoubanBreaker(duration: Self.blockedTTLSeconds, now: now)
        cacheStore.saveDoubanCache(
            normKey: normKey,
            doubanID: nil,
            title: nil,
            rating: nil,
            votes: nil,
            source: "api",
            status: "blocked",
            ttlSeconds: Self.blockedTTLSeconds,
            now: now
        )
        return .blocked(until: until, searchURL: searchURL)
    }

    private func buildRequestURL(query: String) -> URL? {
        let base = customEndpointURL ?? Self.defaultSuggestEndpoint
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "q" }
        items.append(URLQueryItem(name: "q", value: query))
        components.queryItems = items
        return components.url
    }

    private func waitForSpacing() async {
        if let last = lastRequestAt, minSpacing > 0 {
            let elapsed = Date().timeIntervalSince(last)
            if elapsed < minSpacing {
                await sleepHandler(minSpacing - elapsed)
            }
        }
        lastRequestAt = Date()
    }

    private static func preferredQuery(title: String, originalTitle: String?) -> String {
        if MediaIdentityNormalizer.containsCJK(title) {
            return title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let orig = originalTitle, MediaIdentityNormalizer.containsCJK(orig) {
            return orig.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseResponse(
        data: Data,
        title: String,
        originalTitle: String?,
        year: Int?
    ) -> (doubanID: String?, title: String?, rating: Double?, votes: Int?)? {
        struct SuggestRow: Decodable {
            let id: String?
            let title: String?
            let sub_title: String?
            let year: String?
            let rating: Double?
            let votes: Int?
        }
        struct SearchEnvelope: Decodable {
            struct SubjectRating: Decodable { let average: Double? }
            struct Subject: Decodable {
                let id: String?
                let title: String?
                let original_title: String?
                let year: String?
                let rating: SubjectRating?
                let collect_count: Int?
            }
            let subjects: [Subject]?
        }

        let targets = Set(
            [title, originalTitle ?? ""]
                .map { MediaIdentityNormalizer.normalize($0) }
                .filter { !$0.isEmpty }
        )

        func matches(candTitle: String?, candOrig: String?, candYearRaw: String?) -> Bool {
            let normTitle = candTitle.map { MediaIdentityNormalizer.normalize($0) } ?? ""
            let normOrig = candOrig.map { MediaIdentityNormalizer.normalize($0) } ?? ""
            guard targets.contains(normTitle) || (!normOrig.isEmpty && targets.contains(normOrig)) else {
                return false
            }
            if let year, let raw = candYearRaw, let cy = Int(raw.prefix(4)), (1888...2200).contains(cy) {
                return abs(cy - year) <= 1
            }
            return true
        }

        if let body = String(data: data, encoding: .utf8),
           let bridge = try? ScenaCoreBridge.requireShared(),
           let parsed = try? bridge.dispatch(
            op: "ratings_http.parse_response",
            payload: ["provider": "douban_suggest", "body": body]
           ),
           let rows = parsed["items"] as? [[String: Any]] {
            if let hit = rows.first(where: {
                matches(
                    candTitle: $0["title"] as? String,
                    candOrig: $0["subTitle"] as? String,
                    candYearRaw: ($0["year"] as? NSNumber)?.stringValue ?? ($0["year"] as? String)
                )
            }) {
                let rawID = (hit["doubanId"] as? String)
                let validID = rawID.flatMap { MediaIdentityNormalizer.extractDoubanID(from: $0) }
                let rawRating = (hit["rating"] as? NSNumber)?.doubleValue
                let validRating = rawRating.flatMap { ($0.isFinite && (0...10).contains($0)) ? $0 : nil }
                return (validID, hit["title"] as? String, validRating, (hit["votes"] as? NSNumber)?.intValue)
            }
        }

        if let rows = try? JSONDecoder().decode([SuggestRow].self, from: data) {
            if let hit = rows.first(where: { matches(candTitle: $0.title, candOrig: $0.sub_title, candYearRaw: $0.year) }) {
                let validID = hit.id.flatMap { MediaIdentityNormalizer.extractDoubanID(from: $0) }
                let validRating = hit.rating.flatMap { ($0.isFinite && (0...10).contains($0)) ? $0 : nil }
                return (validID, hit.title, validRating, hit.votes)
            }
            return nil
        }

        if let envelope = try? JSONDecoder().decode(SearchEnvelope.self, from: data),
           let subjects = envelope.subjects {
            if let hit = subjects.first(where: { matches(candTitle: $0.title, candOrig: $0.original_title, candYearRaw: $0.year) }) {
                let validID = hit.id.flatMap { MediaIdentityNormalizer.extractDoubanID(from: $0) }
                let validRating = hit.rating?.average.flatMap { ($0.isFinite && (0...10).contains($0)) ? $0 : nil }
                return (validID, hit.title, validRating, hit.collect_count)
            }
        }
        return nil
    }
}
