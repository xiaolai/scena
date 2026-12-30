import Foundation

public struct NetflixPosterQuery: Sendable, Hashable {
    public let id: String
    public let title: String
    public let year: Int?
    public let type: String?
    public let episode: Bool

    public init(id: String, title: String, year: Int? = nil, type: String? = nil, episode: Bool = false) {
        self.id = id
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.episode = episode
        self.type = episode ? "tv" : type
        // Only ID-less billboards supply a series year for disambiguation.
        // Episode cards and preview panels often display the latest season.
        self.year = self.type == "tv" && (!id.isEmpty || episode) ? nil : year
    }

    static func validID(_ id: String) -> Bool {
        (1...20).contains(id.utf8.count) && id.utf8.allSatisfy { (48...57).contains($0) }
    }

    var isValid: Bool {
        (id.isEmpty || Self.validID(id)) && title.utf8.count <= 1024 && title.count <= 256
            && !MediaIdentityNormalizer.normalize(title).isEmpty
            && (year.map { (1888...2200).contains($0) } ?? true)
            && (type == nil || type == "movie" || type == "tv")
    }
}

public struct NetflixPosterRating: Sendable, Equatable {
    public let score: Double
    public let votes: Int
    public let verified: Bool
    public let imdbID: String?
    public let matchedTitle: String?
    public let matchedYear: Int?
    public let userConfirmed: Bool
    public let stale: Bool

    public init(score: Double, votes: Int, verified: Bool, imdbID: String? = nil, matchedTitle: String? = nil,
                matchedYear: Int? = nil, userConfirmed: Bool = false, stale: Bool = false) {
        self.score = score
        self.votes = votes
        self.verified = verified
        self.imdbID = imdbID
        self.matchedTitle = matchedTitle
        self.matchedYear = matchedYear
        self.userConfirmed = userConfirmed
        self.stale = stale
    }
}

public enum NetflixPosterOutcome: Sendable, Equatable {
    case ready(NetflixPosterRating)
    case unavailable, unrated, missingIndex
    case retry(Int), limit(Int)
}

/// Shares Scena's IMDb matcher and local index without triggering the toolbar's
/// optional providers. Only corroborated matches may populate a shared title key.
public actor NetflixPosterRatings {
    private struct Job {
        let query: NetflixPosterQuery
        var priority: Int
        var waiters: [UUID: CheckedContinuation<NetflixPosterOutcome, Never>]
        var worker: Task<Void, Never>?
    }

    private let service: RatingsService
    private let channelID: String?
    private let metadata: (@Sendable (String, Bool) async throws -> NetflixPosterMetadata?)?
    private let now: @Sendable () -> Date
    private lazy var store = NetflixPosterStore(directory: service.imdbDB.directory)
    private var recent: [NetflixPosterQuery: (value: NetflixPosterOutcome, expires: Date)] = [:]
    private var jobs: [Job] = []
    private var nextMetadata = ContinuousClock.now
    private var limitedUntil = Date.distantPast

    public init(service: RatingsService, channelID: String? = nil, now: @escaping @Sendable () -> Date = Date.init,
                metadata: (@Sendable (String, Bool) async throws -> NetflixPosterMetadata?)? = nil) {
        self.service = service
        self.channelID = channelID
        self.now = now
        self.metadata = metadata
    }

    public init(service: RatingsService, metadata: @escaping @Sendable (String) async -> NetflixPosterMetadata?) {
        self.init(service: service, metadata: { id, _ in await metadata(id) })
    }

    public static func parsedIMDbID(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if MediaIdentityNormalizer.isValidIMDbID(value) { return value.lowercased() }
        guard let url = URLComponents(string: value), url.scheme?.lowercased() == "https",
              ["imdb.com", "www.imdb.com", "m.imdb.com"].contains(url.host?.lowercased() ?? ""),
              url.port == nil || url.port == 443, url.user == nil, url.password == nil else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 2, parts[0] == "title",
              MediaIdentityNormalizer.isValidIMDbID(String(parts[1])) else { return nil }
        return String(parts[1]).lowercased()
    }

    public func override(for id: String) -> String? {
        store.corrections[id]
    }

    public func saveOverride(_ imdbID: String?, for id: String) throws {
        let parsed = imdbID.flatMap(Self.parsedIMDbID)
        guard NetflixPosterQuery.validID(id), imdbID == nil || parsed != nil else { throw RatingsError.invalidResponse }
        try store.setCorrection(parsed, for: id)
        // In-flight automatic matches must never overwrite a user correction.
        recent = recent.filter { $0.key.id != id }
        for index in jobs.indices.reversed() where jobs[index].query.id == id {
            discard(at: index)
        }
        startJobs()
    }

    /// Read-only fast path. An unrelated network job must not delay known scores.
    public func cached(_ queries: [NetflixPosterQuery]) -> [NetflixPosterRating?] {
        guard service.imdbDB.isAvailable else { return Array(repeating: nil, count: queries.count) }
        return queries.map { query in
            guard query.isValid, case .ready(let rating) = local(query) else { return nil }
            return rating
        }
    }

    public func lookup(id: String, title: String, year: Int?, type: String?) async -> NetflixPosterRating? {
        if case .ready(let rating) = await result(for: .init(id: id, title: title, year: year, type: type), priority: 0) {
            return rating
        }
        return nil
    }

    public func result(for query: NetflixPosterQuery, priority: Int = 0) async -> NetflixPosterOutcome {
        guard !Task.isCancelled, query.isValid else { return .unavailable }
        guard service.imdbDB.isAvailable else { return .missingIndex }
        if let known = local(query) {
            // cached(_:) can display an expired score while we refresh its title mapping.
            guard case .ready(let value) = known, value.stale else { return known }
        }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                if let index = jobs.firstIndex(where: { $0.query == query }) {
                    jobs[index].priority = max(priority, jobs[index].priority)
                    jobs[index].waiters[token] = waiter
                } else if jobs.count < 64 {
                    jobs.append(Job(query: query, priority: priority, waiters: [token: waiter]))
                    startJobs()
                } else {
                    waiter.resume(returning: .retry(2))
                }
            }
        } onCancel: {
            Task { await self.cancel(query, token: token) }
        }
    }

    public func reset() {
        for index in jobs.indices.reversed() { discard(at: index) }
        recent.removeAll()
    }

    private func discard(at index: Int) {
        let job = jobs.remove(at: index)
        job.worker?.cancel()
        for waiter in job.waiters.values { waiter.resume(returning: .retry(1)) }
    }

    private func cancel(_ query: NetflixPosterQuery, token: UUID) {
        guard let index = jobs.firstIndex(where: { $0.query == query }) else { return }
        jobs[index].waiters.removeValue(forKey: token)?.resume(returning: .retry(1))
        if jobs[index].waiters.isEmpty {
            discard(at: index)
            startJobs()
        }
    }

    private func startJobs() {
        while jobs.filter({ $0.worker != nil }).count < 2,
              let index = jobs.indices.filter({ jobs[$0].worker == nil }).max(by: { jobs[$0].priority < jobs[$1].priority }) {
            let query = jobs[index].query
            jobs[index].worker = Task(priority: .utility) {
                var outcome: NetflixPosterOutcome
                do {
                    outcome = try await resolve(query)
                } catch RatingsError.httpStatus(429) {
                    guard !Task.isCancelled else { return }
                    limitedUntil = now().addingTimeInterval(60)
                    outcome = .limit(60)
                } catch {
                    outcome = .retry(5)
                }
                guard !Task.isCancelled, let index = jobs.firstIndex(where: { $0.query == query }) else { return }
                switch outcome {
                case .retry, .limit:
                    if case .ready(let stale) = local(query) { outcome = .ready(stale) }
                case .unavailable, .unrated, .ready:
                    if recent.count >= 256, let oldest = recent.min(by: { $0.value.expires < $1.value.expires }) {
                        recent.removeValue(forKey: oldest.key)
                    }
                    recent[query] = (outcome, now().addingTimeInterval(300))
                case .missingIndex: break
                }
                let job = jobs.remove(at: index)
                for waiter in job.waiters.values { waiter.resume(returning: outcome) }
                startJobs()
            }
        }
    }

    private func local(_ query: NetflixPosterQuery) -> NetflixPosterOutcome? {
        if let id = store.corrections[query.id] {
            return score(id, verified: true, userConfirmed: true)
        }
        if let channelID {
            let subject = "web:\(channelID):\(MediaIdentityNormalizer.normalize(query.title))"
            if let pin = service.cacheStore.getPin(subjectKey: subject)?.imdbID,
               let id = MediaIdentityNormalizer.extractIMDbID(from: pin) {
                return score(id, verified: true, userConfirmed: true)
            }
        }
        // A toolbar result always supersedes an earlier miss or provisional badge.
        let shared = sharedMapping(title: query.title, year: query.year, type: query.type)?.result
        if let entry = store.identity(for: query),
           entry.verified || query.year == nil || entry.displayYear != nil,
           let mapping = service.cacheStore.getIDMap(normKey: entry.mapKey, now: .distantPast),
           let id = mapping.imdbID, MediaIdentityNormalizer.isValidIMDbID(id) {
            let stale = min(mapping.expiresAt, entry.expires) <= now()
            if case .ready(let native) = shared, !entry.verified || stale || native.imdbID != id { return .ready(native) }
            return score(id, verified: entry.verified, title: entry.title, year: entry.year, stale: stale)
        }
        if let shared { return shared }
        return recent[query].flatMap { $0.expires > now() ? $0.value : nil }
    }

    private func sharedMapping(title: String, year: Int?, type: String?)
        -> (result: NetflixPosterOutcome, mapping: IDMapEntry)? {
        guard let type, let year else { return nil }
        let key = MediaIdentityNormalizer.normalizedKey(kind: type, title: title, year: year)
        guard let mapping = service.cachedTitle(key, season: type == "tv", now: now()), mapping.confidence >= 0.9,
              let id = mapping.imdbID, MediaIdentityNormalizer.isValidIMDbID(id) else { return nil }
        // A season date is not necessarily the year shown on the IMDb title.
        let matchedYear = mapping.normKey == key ? year : nil
        return (score(id, verified: mapping.confidence == 1, title: title, year: matchedYear), mapping)
    }

    private func score(_ id: String, verified: Bool, title: String? = nil, year: Int? = nil,
                       userConfirmed: Bool = false, stale: Bool = false) -> NetflixPosterOutcome {
        guard let record = service.imdbDB.lookup(tconst: id), (0.1...10).contains(record.rating),
              record.votes > 0 else { return .unrated }
        return .ready(NetflixPosterRating(score: record.rating, votes: record.votes, verified: verified,
                                         imdbID: id, matchedTitle: title, matchedYear: year,
                                         userConfirmed: userConfirmed, stale: stale))
    }

    private func resolve(_ query: NetflixPosterQuery) async throws -> NetflixPosterOutcome {
        try Task.checkCancellation()
        let cooldown = limitedUntil.timeIntervalSince(now())
        if cooldown > 0 { return .limit(Int(ceil(cooldown))) }
        // A title card may omit its kind and a watch link may point to an
        // episode. Only Netflix supplies this missing identity information.
        let needsInfo = query.episode || query.type == nil || query.year == nil
            || MediaIdentityNormalizer.containsCJK(query.title)
        let info = needsInfo ? try await publicTitle(query) : nil
        guard !query.episode || info?.type == "tv",
              query.episode || info?.id == nil || info?.id == query.id,
              query.type == nil || info?.type == nil || query.type == info?.type,
              query.year == nil || info?.year == nil || query.year == info?.year else { return .unavailable }

        let title = info?.title ?? query.title
        let kind = info?.type ?? query.type
        let year = info?.type == "tv" ? info?.seasonYear : info?.year ?? query.year
        if let info, let kind, let year,
           let cached = sharedMapping(title: title, year: year, type: kind) {
            if case .ready(let rating) = cached.result {
                recordAlias(query, info: info, key: cached.mapping.normKey, type: kind, title: title, year: rating.matchedYear,
                            verified: rating.verified, expires: cached.mapping.expiresAt)
            }
            return cached.result
        }

        // Use the toolbar's selector directly. One search keeps the original
        // HTTP status available for the browse queue's rate-limit handling.
        let candidates = try await service.searchIMDbCandidates(query: title)
        try Task.checkCancellation()
        let normalized = MediaIdentityNormalizer.normalize(title)
        let type: RatingMediaType
        if let kind, let known = RatingMediaType(rawValue: kind) {
            type = known
        } else {
            // A bare label can only supply a kind when all exact hits agree.
            let types = Set(candidates.filter { MediaIdentityNormalizer.normalize($0.title) == normalized }
                .compactMap(\.titleType))
            guard types.count == 1, let only = types.first else { return .unavailable }
            type = only
        }
        let decision = IMDbSuggestionClient.selectMatch(
            candidates: candidates, title: title, originalTitle: info?.originalTitle,
            year: year, mediaType: type, currentQuery: title, allowCJKCrossScript: kind != nil && year != nil,
            yearMayBeSeason: type == .tv
        )
        // A faster detail or toolbar lookup may have completed in the meantime.
        if case .ready(let saved) = local(query), !saved.stale, saved.verified { return .ready(saved) }
        guard case .matched(let hit) = decision, hit.titleType == type else { return .unavailable }
        let exact = normalized == MediaIdentityNormalizer.normalize(hit.title)
        let verified = exact && ((year != nil && year == hit.year) || (type == .tv && info?.id != nil))
        let outcome = score(hit.id, verified: verified, title: hit.title, year: hit.year)
        if case .ready = outcome {
            remember(hit, verified: verified, for: query, info: info)
        }
        return outcome
    }

    private func remember(_ hit: IMDbSuggestionCandidate, verified: Bool, for query: NetflixPosterQuery,
                          info: NetflixPosterMetadata?) {
        guard let kind = hit.titleType?.rawValue else { return }
        // Do not preempt the native TMDb stage or share a guessed kind,
        // approximate year, or unverified translation with other channels.
        let displayYear = info?.seasonYear ?? info?.year ?? query.year
        let shared = service.tmdbClient?.lastKnownConfigured != true && verified && hit.year != nil
            && (info?.type ?? query.type) == kind && displayYear != nil && (kind == "tv" || displayYear == hit.year)
            && MediaIdentityNormalizer.normalize(info?.title ?? query.title) == MediaIdentityNormalizer.normalize(hit.title)
        guard shared || !query.id.isEmpty else { return }
        let timestamp = now()
        let ttl = verified ? RatingsService.hitTTLSeconds : RatingsService.missTTLSeconds
        var key = "netflix|\(query.id)"
        if shared {
            let canonical = MediaIdentityNormalizer.normalizedKey(kind: kind, title: hit.title, year: displayYear)
            let native = kind == "tv" ? RatingsService.seasonKey(canonical) : canonical
            if let existing = service.cacheStore.getIDMap(normKey: native, now: timestamp) {
                // A toolbar request completed while the card was loading.
                if existing.imdbID == hit.id {
                    recordAlias(query, info: info, key: native, type: kind, title: hit.title, year: hit.year,
                                verified: true, expires: existing.expiresAt)
                    return
                }
                guard !query.id.isEmpty else { return }
            } else { key = native }
        }
        service.cacheStore.saveIDMap(normKey: key, imdbID: hit.id, source: "imdb_suggest",
                                     confidence: verified ? 0.9 : 0.8, ttlSeconds: ttl,
                                     now: timestamp, posterURL: hit.imageURL)
        recordAlias(query, info: info, key: key, type: kind, title: hit.title, year: hit.year,
                    verified: verified, expires: timestamp.addingTimeInterval(ttl))
    }

    private func recordAlias(_ query: NetflixPosterQuery, info: NetflixPosterMetadata?, key: String,
                             type: String, title: String, year: Int?, verified: Bool, expires: Date) {
        guard !query.id.isEmpty else { return }
        let names = [query.title, title, info?.title, info?.originalTitle].compactMap { $0 }
        let canonicalID = info.flatMap { page -> String? in
            guard verified, page.type == type, type == "tv" || page.year != nil,
                  MediaIdentityNormalizer.normalize(page.title) == MediaIdentityNormalizer.normalize(title)
            else { return nil }
            return page.id
        }
        store.record(.init(mapKey: key, title: title, year: year, type: type, displayYear: info?.seasonYear ?? info?.year ?? query.year,
                           labels: names.map(MediaIdentityNormalizer.normalize),
                           verified: verified, canonicalID: canonicalID, expires: expires), for: query.id)
    }

    private func publicTitle(_ query: NetflixPosterQuery) async throws -> NetflixPosterMetadata? {
        guard !query.id.isEmpty, let metadata else { return nil }
        while nextMetadata > .now {
            try await Task.sleep(until: nextMetadata, clock: .continuous)
        }
        try Task.checkCancellation()
        if limitedUntil > now() { throw RatingsError.httpStatus(429) }
        nextMetadata = .now + .seconds(1)
        let value = try await metadata(query.id, query.episode)
        try Task.checkCancellation()
        return value
    }
}
