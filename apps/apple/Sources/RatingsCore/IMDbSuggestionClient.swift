import Foundation

public protocol IMDbSuggestionClientProtocol: Sendable {
    func search(query: String) async throws -> [IMDbSuggestionCandidate]
    func resolve(
        title: String,
        originalTitle: String?,
        year: Int?,
        mediaType: RatingMediaType
    ) async -> IMDbSuggestionResolution
}

/// Client for IMDb's public suggestion autocomplete JSON endpoint (`v3.sg.media-imdb.com`).
/// Serialized with >= 1.0s spacing, 512 KB cap, 6s timeout, and strict anti-false-match scoring.
public actor IMDbSuggestionClient: IMDbSuggestionClientProtocol {
    public static let suggestionHost = "v3.sg.media-imdb.com"
    public static let maxResponseBytes = 512 * 1024
    public static let minSpacingSeconds: TimeInterval = 1.0
    public static let uniqueNoYearMaxRank = 20_000

    private static let moviePreferredQIDs: Set<String> = ["movie", "tvmovie"]
    private static let tvPreferredQIDs: Set<String> = ["tvseries", "tvminiseries"]
    private static let excludedQIDs: Set<String> = [
        "video", "short", "videogame", "podcastseries", "podcastepisode", "tvepisode", "tvspecial"
    ]

    private let session: URLSession
    private let minSpacing: TimeInterval
    private let sleepHandler: @Sendable (TimeInterval) async -> Void
    private var lastRequestAt: Date?

    public init(
        session: URLSession = IMDbSuggestionClient.makeDefaultSession(),
        minSpacingSeconds: TimeInterval = IMDbSuggestionClient.minSpacingSeconds,
        sleepHandler: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            guard seconds > 0 else { return }
            try? await Task.sleep(for: .milliseconds(Int64((seconds * 1000).rounded())))
        }
    ) {
        self.session = session
        self.minSpacing = max(0, minSpacingSeconds)
        self.sleepHandler = sleepHandler
    }

    public static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 8
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }

    public static func bucket(for query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let first = trimmed.unicodeScalars.first else { return "x" }
        let val = first.value
        if (val >= 0x61 && val <= 0x7A) || (val >= 0x30 && val <= 0x39) {
            return String(first)
        }
        return "x"
    }

    public static func buildURL(for query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let bridge = try? ScenaCoreBridge.requireShared(),
           let built = try? bridge.dispatch(
            op: "ratings_http.build_request",
            payload: ["provider": "imdb_suggestion", "query": trimmed]
           ),
           let raw = built["url"] as? String,
           let url = URL(string: raw),
           url.scheme?.lowercased() == "https",
           url.host?.lowercased() == suggestionHost {
            return url
        }
        let b = bucket(for: trimmed)
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%[]")
        let lowered = trimmed.lowercased()
        guard let encoded = lowered.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        let raw = "https://\(suggestionHost)/suggestion/\(b)/\(encoded).json"
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == suggestionHost else {
            return nil
        }
        return url
    }

    public func search(query: String) async throws -> [IMDbSuggestionCandidate] {
        guard let url = Self.buildURL(for: query) else { return [] }
        await waitForSpacing()

        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard data.count <= Self.maxResponseBytes else {
            throw RatingsError.responseTooLarge(data.count)
        }
        guard let http = response as? HTTPURLResponse else {
            throw RatingsError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw RatingsError.httpStatus(http.statusCode)
        }
        return try Self.parseCandidates(from: data)
    }

    public func resolve(
        title: String,
        originalTitle: String?,
        year: Int?,
        mediaType: RatingMediaType
    ) async -> IMDbSuggestionResolution {
        let queries = uniqueQueries(title: title, originalTitle: originalTitle)
        guard !queries.isEmpty else { return .notFound }

        var lastError: String?
        var deferredCJKCandidates: [(query: String, candidates: [IMDbSuggestionCandidate])] = []
        for query in queries {
            do {
                let candidates = try await search(query: query)
                let decision = Self.selectMatch(
                    candidates: candidates,
                    title: title,
                    originalTitle: originalTitle,
                    year: year,
                    mediaType: mediaType,
                    currentQuery: query,
                    allowCJKCrossScript: false
                )
                switch decision {
                case .matched, .ambiguous:
                    return decision
                case .notFound:
                    if MediaIdentityNormalizer.containsCJK(query) {
                        deferredCJKCandidates.append((query, candidates))
                    }
                    continue
                case .error(let msg):
                    lastError = msg
                }
            } catch {
                lastError = error.localizedDescription
            }
        }
        // Never substitute a fuzzy cross-script guess when an exact-title request failed transiently.
        if let lastError {
            return .error(lastError)
        }
        for (query, candidates) in deferredCJKCandidates {
            let fallback = Self.selectMatch(
                candidates: candidates,
                title: title,
                originalTitle: originalTitle,
                year: year,
                mediaType: mediaType,
                currentQuery: query,
                allowCJKCrossScript: true
            )
            switch fallback {
            case .matched, .ambiguous:
                return fallback
            case .notFound:
                continue
            case .error(let msg):
                lastError = msg
            }
        }
        if let lastError {
            return .error(lastError)
        }
        return .notFound
    }

    public static func selectMatch(
        candidates: [IMDbSuggestionCandidate],
        title: String,
        originalTitle: String?,
        year: Int?,
        mediaType: RatingMediaType,
        currentQuery: String? = nil,
        allowCJKCrossScript: Bool = true
    ) -> IMDbSuggestionResolution {
        var targetNorms: Set<String> = []
        let primaryNorm = MediaIdentityNormalizer.normalize(title)
        if !primaryNorm.isEmpty { targetNorms.insert(primaryNorm) }
        if let orig = originalTitle {
            let origNorm = MediaIdentityNormalizer.normalize(orig)
            if !origNorm.isEmpty { targetNorms.insert(origNorm) }
        }
        guard !targetNorms.isEmpty else { return .notFound }

        // Keep only exact normalized title matches with valid IMDb IDs.
        let exactTitleMatches = candidates.filter { cand in
            MediaIdentityNormalizer.isValidIMDbID(cand.id)
                && targetNorms.contains(MediaIdentityNormalizer.normalize(cand.title))
        }
        let preferredQIDs = mediaType == .movie ? moviePreferredQIDs : tvPreferredQIDs
        if exactTitleMatches.isEmpty {
            guard allowCJKCrossScript else { return .notFound }
            let queryIsCJK: Bool
            if let currentQuery {
                queryIsCJK = MediaIdentityNormalizer.containsCJK(currentQuery)
            } else {
                queryIsCJK = MediaIdentityNormalizer.containsCJK(title)
                    || (originalTitle.map(MediaIdentityNormalizer.containsCJK) ?? false)
            }
            guard queryIsCJK else { return .notFound }
            return selectCJKCrossScriptMatch(
                candidates: candidates,
                preferredQIDs: preferredQIDs,
                year: year
            )
        }

        let preferredMatches = exactTitleMatches.filter { cand in
            guard let qid = cand.qid?.lowercased() else { return false }
            return preferredQIDs.contains(qid)
        }

        let pool: [IMDbSuggestionCandidate]
        if !preferredMatches.isEmpty {
            pool = preferredMatches
        } else if let year {
            // Only fall back to excluded types if exact title + exact year AND no preferred match exists.
            pool = exactTitleMatches.filter { cand in
                guard let qid = cand.qid?.lowercased() else { return false }
                return cand.year == year && !qid.isEmpty
            }
            guard !pool.isEmpty else { return .notFound }
        } else {
            // Without a year, never auto-match excluded types (video, short, videoGame, etc.).
            let nonExcluded = exactTitleMatches.filter { cand in
                guard let qid = cand.qid?.lowercased() else { return false }
                return !excludedQIDs.contains(qid)
            }
            pool = nonExcluded
            guard !pool.isEmpty else { return .notFound }
        }

        if let year {
            let withinOne = pool.filter { cand in
                guard let candYear = cand.year else { return false }
                return abs(candYear - year) <= 1
            }
            if withinOne.isEmpty {
                // Multi-season TV pages (e.g. Netflix) display the latest season year
                // while IMDb indexes the series premiere year. Only relax for a single,
                // well-ranked exact-title TV series that premiered in or before `year`.
                if mediaType == .tv,
                   pool.count == 1,
                   let candYear = pool[0].year,
                   candYear <= year,
                   (pool[0].rank ?? Int.max) <= uniqueNoYearMaxRank {
                    return .matched(pool[0])
                }
                return .notFound
            }
            if withinOne.count == 1 {
                return .matched(withinOne[0])
            }
            let exactYear = withinOne.filter { $0.year == year }
            if exactYear.count == 1 {
                return .matched(exactYear[0])
            }
            return .ambiguous(exactYear.isEmpty ? withinOne : exactYear)
        } else {
            if pool.count == 1 {
                let candidate = pool[0]
                if let rank = candidate.rank, rank <= uniqueNoYearMaxRank {
                    return .matched(candidate)
                }
                return .ambiguous([candidate])
            }
            return .ambiguous(pool)
        }
    }

    /// Handles IMDb Suggestion's cross-script behavior where a CJK query (e.g. `流浪地球`)
    /// returns English-titled results (e.g. `The Wandering Earth`). Only called when exact matches are empty.
    private static func selectCJKCrossScriptMatch(
        candidates: [IMDbSuggestionCandidate],
        preferredQIDs: Set<String>,
        year: Int?
    ) -> IMDbSuggestionResolution {
        let preferred = candidates.filter { cand in
            MediaIdentityNormalizer.isValidIMDbID(cand.id)
                && cand.qid.map { preferredQIDs.contains($0.lowercased()) } == true
        }
        guard !preferred.isEmpty else { return .notFound }

        if let year {
            let withinOne = preferred.filter { cand in
                guard let candYear = cand.year else { return false }
                return abs(candYear - year) <= 1
            }
            guard !withinOne.isEmpty else { return .notFound }
            if withinOne.count == 1 {
                return .matched(withinOne[0])
            }
            let exactYear = withinOne.filter { $0.year == year }
            if exactYear.count == 1 {
                return .matched(exactYear[0])
            }
            return .ambiguous(exactYear.isEmpty ? withinOne : exactYear)
        }

        if preferred.count == 1 {
            let candidate = preferred[0]
            if let rank = candidate.rank, rank <= uniqueNoYearMaxRank {
                return .matched(candidate)
            }
            return .ambiguous(preferred)
        }
        if let first = preferred.first,
           candidates.first?.id == first.id,
           let rank = first.rank,
           rank <= uniqueNoYearMaxRank {
            return .matched(first)
        }
        return .ambiguous(preferred)
    }

    public static func parseCandidates(from data: Data) throws -> [IMDbSuggestionCandidate] {
        if let body = String(data: data, encoding: .utf8),
           let bridge = try? ScenaCoreBridge.requireShared(),
           let parsed = try? bridge.dispatch(
            op: "ratings_http.parse_response",
            payload: ["provider": "imdb_suggestion", "body": body]
           ),
           let rows = parsed["items"] as? [[String: Any]] {
            return rows.compactMap { row -> IMDbSuggestionCandidate? in
                guard let id = row["id"] as? String,
                      let validID = MediaIdentityNormalizer.extractIMDbID(from: id),
                      let title = (row["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !title.isEmpty else {
                    return nil
                }
                let safeImg = (row["imageUrl"] as? String)
                    .flatMap { MediaIdentityNormalizer.validatedHTTPSURL($0)?.absoluteString }
                let year = ((row["year"] as? NSNumber)?.intValue).flatMap { (1888...2200).contains($0) ? $0 : nil }
                return IMDbSuggestionCandidate(
                    id: validID,
                    title: title,
                    year: year,
                    qid: (row["qid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                    rank: (row["rank"] as? NSNumber)?.intValue,
                    stars: (row["stars"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                    imageURL: safeImg
                )
            }
        }
        struct Envelope: Decodable {
            struct ImageRow: Decodable { let imageUrl: String? }
            struct Row: Decodable {
                let id: String?
                let l: String?
                let qid: String?
                let rank: Int?
                let s: String?
                let y: Int?
                let i: ImageRow?
            }
            let d: [Row]?
        }
        let decoded = try JSONDecoder().decode(Envelope.self, from: data)
        return (decoded.d ?? []).compactMap { row in
            guard let id = row.id,
                  let validID = MediaIdentityNormalizer.extractIMDbID(from: id),
                  let title = row.l?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else {
                return nil
            }
            let safeImg = row.i?.imageUrl.flatMap { MediaIdentityNormalizer.validatedHTTPSURL($0)?.absoluteString }
            return IMDbSuggestionCandidate(
                id: validID,
                title: title,
                year: row.y.flatMap { (1888...2200).contains($0) ? $0 : nil },
                qid: row.qid?.trimmingCharacters(in: .whitespacesAndNewlines),
                rank: row.rank,
                stars: row.s?.trimmingCharacters(in: .whitespacesAndNewlines),
                imageURL: safeImg
            )
        }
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

    private func uniqueQueries(title: String, originalTitle: String?) -> [String] {
        var result: [String] = []
        let primary = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !primary.isEmpty { result.append(primary) }
        if let orig = originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !orig.isEmpty,
           orig.lowercased() != primary.lowercased() {
            result.append(orig)
        }
        return result
    }
}
