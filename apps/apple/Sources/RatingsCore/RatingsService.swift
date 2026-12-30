import Foundation

/// Single-flight orchestrator resolving universal IMDb + Douban ratings with strict precedence:
/// `user_pins` > `.nfo` > `id_map`/`douban_cache` > TMDb `external_ids.imdb_id` > `IMDbSuggestionClient`
/// > local `< 1 ms` `imdb_ratings.sqlite`.
public actor RatingsService {
    public static let hitTTLSeconds: TimeInterval = 30 * 24 * 3600
    public static let missTTLSeconds: TimeInterval = 24 * 3600

    public let imdbDB: IMDbRatingsDatabase
    public let cacheStore: RatingsCacheStore
    public let suggestionClient: any IMDbSuggestionClientProtocol
    public let doubanClient: DoubanRatingsClient
    public nonisolated let tmdbClient: TMDbClient?

    private var inFlight: [String: Task<RatingDisplayPayload, Never>] = [:]

    public init(
        imdbDB: IMDbRatingsDatabase,
        cacheStore: RatingsCacheStore,
        suggestionClient: any IMDbSuggestionClientProtocol = IMDbSuggestionClient(),
        doubanClient: DoubanRatingsClient? = nil,
        tmdbClient: TMDbClient? = nil
    ) {
        self.imdbDB = imdbDB
        self.cacheStore = cacheStore
        self.suggestionClient = suggestionClient
        self.doubanClient = doubanClient ?? DoubanRatingsClient(cacheStore: cacheStore)
        self.tmdbClient = tmdbClient
    }

    public init(
        appSupportDir: URL,
        tmdbClient: TMDbClient? = nil,
        doubanEnabled: Bool = false,
        doubanEndpoint: URL? = nil,
        doubanSecretStore: any SecretStore = KeychainSecretStore(service: KeychainSecretStore.doubanService)
    ) {
        let dir = appSupportDir.appendingPathComponent("ratings", isDirectory: true)
        let db = IMDbRatingsDatabase(directory: dir)
        let cache = RatingsCacheStore(directory: dir)
        let douban = DoubanRatingsClient(
            cacheStore: cache,
            secretStore: doubanSecretStore,
            isEnabled: doubanEnabled,
            customEndpointURL: doubanEndpoint
        )
        self.init(imdbDB: db, cacheStore: cache, doubanClient: douban, tmdbClient: tmdbClient)
    }

    public func configureDouban(isEnabled: Bool, customEndpointRaw: String?) async {
        await doubanClient.updateConfiguration(isEnabled: isEnabled, customEndpointRaw: customEndpointRaw)
    }

    public func doubanBreakerUntil() async -> Date? {
        await doubanClient.currentBreakerUntil()
    }

    public func imdbStatus() -> IMDbDatabaseStatus {
        imdbDB.status()
    }

    public func refreshIMDb(force: Bool = false) async throws -> IMDbRefreshResult {
        try await imdbDB.refresh(force: force)
    }

    public func refreshIMDbIfAutoDue(enabled: Bool) async throws -> IMDbRefreshResult? {
        guard imdbDB.shouldAutoRefresh(enabled: enabled) else { return nil }
        return try await imdbDB.refresh(force: false)
    }

    public func savePin(_ pin: RatingsCachePin) {
        cacheStore.savePin(pin)
    }

    public func getPin(subjectKey: String) -> RatingsCachePin? {
        cacheStore.getPin(subjectKey: subjectKey)
    }

    public func deletePin(subjectKey: String) {
        cacheStore.deletePin(subjectKey: subjectKey)
    }

    public func searchIMDbCandidates(query: String) async throws -> [IMDbSuggestionCandidate] {
        try await suggestionClient.search(query: query)
    }

    public func lookupIMDbRecord(tconst: String) -> IMDbRatingRecord? {
        imdbDB.lookup(tconst: tconst)
    }

    public func resolveWatchAvailability(
        title: String,
        originalTitle: String? = nil,
        year: Int?,
        mediaType: RatingMediaType,
        tmdbID: Int? = nil,
        region: String = StreamingProviderMapper.defaultRegionCode()
    ) async -> WatchAvailabilityResult? {
        guard let tmdbClient, tmdbClient.isConfigured else { return nil }
        let tmdbType: TMDbMediaType = mediaType == .tv ? .tv : .movie
        let normKey = MediaIdentityNormalizer.normalizedKey(kind: mediaType.rawValue, title: title, year: year)
        var resolvedTMDbID = tmdbID ?? cacheStore.getIDMap(normKey: normKey)?.tmdbID
        if resolvedTMDbID == nil,
           let candidates = try? await tmdbClient.search(query: title, year: year, type: tmdbType) {
            let query = RatingsQuery(title: title, originalTitle: originalTitle, year: year, mediaType: mediaType)
            if let best = Self.selectExactTMDbCandidate(candidates, query: query) {
                resolvedTMDbID = best.id
                let now = Date()
                let cached = cacheStore.getIDMap(normKey: normKey, now: now)
                let ttl: TimeInterval
                if cached?.imdbID != nil {
                    ttl = Self.hitTTLSeconds
                } else if let cached {
                    ttl = max(1, cached.expiresAt.timeIntervalSince(now))
                } else {
                    ttl = Self.missTTLSeconds
                }
                cacheStore.saveIDMap(
                    normKey: normKey,
                    imdbID: cached?.imdbID,
                    tmdbID: best.id,
                    source: cached?.source ?? "tmdb",
                    confidence: cached?.confidence ?? 0.95,
                    ttlSeconds: ttl,
                    now: now,
                    posterURL: cached?.posterURL
                )
            }
        }
        guard let targetID = resolvedTMDbID,
              let regionData = try? await tmdbClient.fetchWatchProviders(tmdbID: targetID, mediaType: tmdbType, region: region) else {
            return nil
        }
        return regionData.toAvailabilityResult(title: title)
    }

    /// Resolves ratings with single-flight deduplication across concurrent UI/CLI callers.
    public func resolve(_ query: RatingsQuery, includePoster: Bool = false,
                        yearMayBeSeason: Bool = false) async -> RatingDisplayPayload {
        let season = yearMayBeSeason && query.mediaType == .tv && query.year != nil
        let dedupKey = [
            season ? "season" : "premiere",
            query.subjectKey ?? "",
            query.mediaType.rawValue,
            MediaIdentityNormalizer.normalize(query.title),
            MediaIdentityNormalizer.normalize(query.originalTitle ?? ""),
            query.year.map(String.init) ?? "0",
            query.nfoIMDbID ?? "",
            query.nfoIMDbRating.map { String($0) } ?? "",
            query.nfoIMDbVotes.map(String.init) ?? "",
            query.nfoDoubanID ?? "",
            query.nfoDoubanRating.map { String($0) } ?? "",
            query.nfoDoubanVotes.map(String.init) ?? "",
            query.isCNChannel ? "cn" : "intl",
            includePoster ? "poster" : "no-poster"
        ].joined(separator: "|")
        if let existing = inFlight[dedupKey] {
            return await existing.value
        }
        let task = Task { [weak self] () -> RatingDisplayPayload in
            guard let self else {
                return Self.fallbackPayload(for: query, indexPresent: false)
            }
            return await self.performResolve(query, includePoster: includePoster, season: season)
        }
        inFlight[dedupKey] = task
        let result = await task.value
        inFlight.removeValue(forKey: dedupKey)
        return result
    }

    static func seasonKey(_ normKey: String) -> String { "season|" + normKey }

    nonisolated func cachedTitle(_ key: String, season: Bool, now: Date) -> IDMapEntry? {
        if season, let result = cacheStore.getIDMap(normKey: Self.seasonKey(key), now: now) { return result }
        let existing = cacheStore.getIDMap(normKey: key, now: now)
        return season && existing?.imdbID == nil ? nil : existing
    }

    private func suggestion(for query: RatingsQuery, season: Bool) async -> IMDbSuggestionResolution {
        guard season else {
            return await suggestionClient.resolve(title: query.title, originalTitle: query.originalTitle,
                                                  year: query.year, mediaType: query.mediaType)
        }
        do {
            let rows = try await suggestionClient.search(query: query.title)
            return IMDbSuggestionClient.selectMatch(candidates: rows, title: query.title,
                                                     originalTitle: query.originalTitle, year: query.year,
                                                     mediaType: .tv, yearMayBeSeason: true)
        } catch {
            return .error(error.localizedDescription)
        }
    }

    private func performResolve(_ query: RatingsQuery, includePoster: Bool, season: Bool) async -> RatingDisplayPayload {
        let now = Date()
        let normKey = MediaIdentityNormalizer.normalizedKey(
            kind: query.mediaType.rawValue,
            title: query.title,
            year: query.year
        )
        // Season dates and premiere dates describe different identities. Reuse
        // existing hits, but never let a cached premiere miss veto a season lookup.
        let idKey = season ? Self.seasonKey(normKey) : normKey
        let ordering = RatingOrdering.resolve(
            title: query.title,
            originalTitle: query.originalTitle,
            isCNChannel: query.isCNChannel
        )
        let searchURL = RatingLinkValidator.doubanSearchURL(title: query.title, originalTitle: query.originalTitle)
        let indexPresent = imdbDB.isAvailable

        // 1. User pin override (highest priority)
        let pin = query.subjectKey.flatMap { cacheStore.getPin(subjectKey: $0) }

        var imdbID: String?
        var imdbSource: String?
        var posterURL: URL?
        var ambiguousCandidates: [IMDbSuggestionCandidate] = []

        if let pinnedIMDb = pin?.imdbID.flatMap({ MediaIdentityNormalizer.extractIMDbID(from: $0) }) {
            imdbID = pinnedIMDb
            imdbSource = "pin"
        } else if let nfoIMDb = query.nfoIMDbID.flatMap({ MediaIdentityNormalizer.extractIMDbID(from: $0) }) {
            imdbID = nfoIMDb
            imdbSource = "nfo"
        } else if let cached = cachedTitle(normKey, season: season, now: now) {
            if let mapped = cached.imdbID.flatMap({ MediaIdentityNormalizer.extractIMDbID(from: $0) }) {
                imdbID = mapped
                imdbSource = "cache:\(cached.source)"
                if let cachedPoster = cached.posterURL.flatMap({ MediaIdentityNormalizer.validatedHTTPSURL($0) }) {
                    posterURL = cachedPoster
                } else if includePoster {
                    let resolution = await suggestion(for: query, season: season)
                    let matchedCandidate: IMDbSuggestionCandidate?
                    switch resolution {
                    case .matched(let candidate) where candidate.id == mapped:
                        matchedCandidate = candidate
                    case .ambiguous(let list):
                        matchedCandidate = list.first { $0.id == mapped }
                    default:
                        matchedCandidate = nil
                    }
                    if let safePoster = matchedCandidate?.imageURL.flatMap({ MediaIdentityNormalizer.validatedHTTPSURL($0) }) {
                        posterURL = safePoster
                        cacheStore.saveIDMap(
                            normKey: idKey,
                            imdbID: mapped,
                            tmdbID: cached.tmdbID,
                            source: cached.source,
                            confidence: cached.confidence,
                            ttlSeconds: max(1, cached.expiresAt.timeIntervalSince(now)),
                            now: now,
                            posterURL: safePoster.absoluteString
                        )
                    }
                }
            } else {
                // Negative cache hit (24h miss) — do not re-query suggestion API.
                imdbSource = "cache:miss"
            }
        } else {
            // 4. Optional TMDb lookup when user Keychain key is configured
            if let tmdbClient, tmdbClient.isConfigured {
                let tmdbType: TMDbMediaType = query.mediaType == .tv ? .tv : .movie
                if let pinnedTMDbID = pin?.tmdbID,
                   let detail = try? await tmdbClient.details(id: pinnedTMDbID, type: tmdbType),
                   let extIMDb = detail.imdbID {
                    imdbID = extIMDb
                    imdbSource = "tmdb"
                    cacheStore.saveIDMap(
                        normKey: idKey,
                        imdbID: extIMDb,
                        tmdbID: detail.id,
                        source: "tmdb",
                        confidence: 1.0,
                        ttlSeconds: Self.hitTTLSeconds,
                        now: now
                    )
                } else if let candidates = try? await tmdbClient.search(
                    query: query.title,
                    year: query.year,
                    type: tmdbType
                ),
                let best = Self.selectExactTMDbCandidate(candidates, query: query),
                let detail = try? await tmdbClient.details(id: best.id, type: tmdbType),
                let extIMDb = detail.imdbID {
                    imdbID = extIMDb
                    imdbSource = "tmdb"
                    cacheStore.saveIDMap(
                        normKey: idKey,
                        imdbID: extIMDb,
                        tmdbID: detail.id,
                        source: "tmdb",
                        confidence: 0.95,
                        ttlSeconds: Self.hitTTLSeconds,
                        now: now
                    )
                }
            }

            // 5. Public IMDb Suggestion JSON fallback (strict anti-false-match scoring)
            if imdbID == nil {
                let resolution = await suggestion(for: query, season: season)
                switch resolution {
                case .matched(let candidate):
                    imdbID = candidate.id
                    imdbSource = "imdb_suggest"
                    let safePoster = candidate.imageURL.flatMap { MediaIdentityNormalizer.validatedHTTPSURL($0) }
                    posterURL = safePoster
                    cacheStore.saveIDMap(
                        normKey: idKey,
                        imdbID: candidate.id,
                        tmdbID: nil,
                        source: "imdb_suggest",
                        confidence: 0.9,
                        ttlSeconds: Self.hitTTLSeconds,
                        now: now,
                        posterURL: safePoster?.absoluteString
                    )
                case .ambiguous(let candidates):
                    ambiguousCandidates = candidates
                    imdbSource = "ambiguous"
                case .notFound:
                    cacheStore.saveIDMap(
                        normKey: idKey,
                        imdbID: nil,
                        tmdbID: nil,
                        source: "imdb_suggest",
                        confidence: 0,
                        ttlSeconds: Self.missTTLSeconds,
                        now: now
                    )
                    imdbSource = "not_found"
                case .error:
                    imdbSource = "suggest_error"
                }
            }
        }

        // 6. Local `< 1 ms` imdb_ratings.sqlite lookup, falling back to `.nfo` rating if DB absent/missing row.
        var imdbRating: Double?
        var imdbVotes: Int?
        var resolutionSource = imdbSource
        if let id = imdbID, let record = imdbDB.lookup(tconst: id) {
            imdbRating = record.rating
            imdbVotes = record.votes
            resolutionSource = imdbSource.map { "\($0)+sqlite" } ?? "sqlite"
        } else if let nfoRating = query.nfoIMDbRating, nfoRating.isFinite, (0...10).contains(nfoRating) {
            imdbRating = nfoRating
            imdbVotes = query.nfoIMDbVotes
            resolutionSource = imdbSource.map { "\($0)+nfo" } ?? "nfo"
        }

        // 7. Douban resolution: user_pins > .nfo > cache > opt-in polite lookup (0 retries, 6h breaker).
        var doubanID = pin?.doubanID.flatMap { MediaIdentityNormalizer.extractDoubanID(from: $0) }
            ?? query.nfoDoubanID.flatMap { MediaIdentityNormalizer.extractDoubanID(from: $0) }
        var doubanRating: Double?
        var doubanVotes: Int?
        var doubanStatus: DoubanLookupStatus = .disabled

        if let pinnedScore = pin?.doubanScore, pinnedScore.isFinite, (0...10).contains(pinnedScore) {
            doubanRating = pinnedScore
            doubanVotes = pin?.doubanVotes
            doubanStatus = .hit
        } else if let nfoScore = query.nfoDoubanRating, nfoScore.isFinite, (0...10).contains(nfoScore) {
            doubanRating = nfoScore
            doubanVotes = query.nfoDoubanVotes
            doubanStatus = .hit
        } else {
            let doubanResult = await doubanClient.lookup(
                normKey: normKey,
                title: query.title,
                originalTitle: query.originalTitle,
                year: query.year,
                now: now
            )
            switch doubanResult {
            case .hit(let record):
                doubanID = doubanID ?? record.doubanID
                doubanRating = record.rating
                doubanVotes = record.votes
                doubanStatus = .hit
            case .miss:
                doubanStatus = .miss
            case .blocked:
                doubanStatus = .blocked
            case .disabled:
                doubanStatus = .disabled
            }
        }

        let finalStatus: RatingsLookupStatus
        if !ambiguousCandidates.isEmpty && imdbRating == nil && doubanRating == nil {
            finalStatus = .ambiguous
        } else if imdbRating != nil || doubanRating != nil {
            finalStatus = .ok
        } else if !indexPresent {
            finalStatus = .indexMissing
        } else {
            finalStatus = .notFound
        }

        return RatingDisplayPayload(
            status: finalStatus,
            title: query.title,
            year: query.year,
            mediaType: query.mediaType,
            imdbID: imdbID,
            imdbRating: imdbRating,
            imdbVotes: imdbVotes,
            imdbURL: imdbID.flatMap { RatingLinkValidator.imdbTitleURL(id: $0) },
            doubanID: doubanID,
            doubanRating: doubanRating,
            doubanVotes: doubanVotes,
            doubanURL: doubanID.flatMap { RatingLinkValidator.doubanSubjectURL(id: $0) },
            doubanSearchURL: searchURL,
            doubanStatus: doubanStatus,
            ordering: ordering,
            imdbIndexPresent: indexPresent,
            resolutionSource: resolutionSource,
            ambiguousCandidates: ambiguousCandidates,
            posterURL: posterURL
        )
    }

    private static func selectExactTMDbCandidate(
        _ candidates: [TMDbSearchCandidate],
        query: RatingsQuery
    ) -> TMDbSearchCandidate? {
        let targets = Set(
            [query.title, query.originalTitle ?? ""]
                .map { MediaIdentityNormalizer.normalize($0) }
                .filter { !$0.isEmpty }
        )
        let exact = candidates.filter { cand in
            let nt = MediaIdentityNormalizer.normalize(cand.title)
            let no = cand.originalTitle.map { MediaIdentityNormalizer.normalize($0) } ?? ""
            guard targets.contains(nt) || (!no.isEmpty && targets.contains(no)) else { return false }
            if let year = query.year {
                guard let cy = cand.year else { return false }
                return abs(cy - year) <= 1
            }
            return true
        }
        return exact.count == 1 ? exact[0] : nil
    }

    private static func fallbackPayload(for query: RatingsQuery, indexPresent: Bool) -> RatingDisplayPayload {
        RatingDisplayPayload(
            status: indexPresent ? .notFound : .indexMissing,
            title: query.title,
            year: query.year,
            mediaType: query.mediaType,
            imdbID: nil,
            imdbRating: nil,
            imdbVotes: nil,
            imdbURL: nil,
            doubanID: nil,
            doubanRating: nil,
            doubanVotes: nil,
            doubanURL: nil,
            doubanSearchURL: RatingLinkValidator.doubanSearchURL(title: query.title, originalTitle: query.originalTitle),
            doubanStatus: .disabled,
            ordering: RatingOrdering.resolve(
                title: query.title,
                originalTitle: query.originalTitle,
                isCNChannel: query.isCNChannel
            ),
            imdbIndexPresent: indexPresent,
            resolutionSource: nil
        )
    }
}
