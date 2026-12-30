import Foundation
import RatingsCore
import Testing
import zlib

private final class PosterSecrets: SecretStore, Sendable {
    private let store = InMemorySecretStore(initial: ["fixture": "enabled"])
    func get(account: String) -> String? {
        guard store.get(account: account) != nil else {
            Issue.record("Browsing should not read provider credentials")
            return nil
        }
        try? store.delete(account: account)
        return "fixture"
    }
    func set(_ value: String, account: String) throws {}
    func delete(account: String) throws {}
}

private actor PosterSuggestions: IMDbSuggestionClientProtocol {
    private(set) var queries: [String] = []
    private var nextError: Error?
    private var paused = false
    private var blockFirst = false

    func holdFirst(_ value: Bool) { blockFirst = value }

    func failOnce(_ error: Error) { nextError = error }
    func pause(_ value: Bool) { paused = value }

    func search(query: String) async throws -> [IMDbSuggestionCandidate] {
        queries.append(query)
        let first = queries.count == 1
        while paused || (first && blockFirst) { try await Task.sleep(for: .milliseconds(5)) }
        if let error = nextError {
            nextError = nil
            throw error
        }
        switch query {
        case "神秘河", "神秘河流", "Mystic River":
            return [.init(id: "tt0327056", title: "Mystic River", year: 2003, qid: "movie", rank: 201)]
        case "Example":
            return [.init(id: "tt1160419", title: "Example", year: 2021, qid: "movie", rank: 8)]
        case "Dune":
            return [
                .init(id: "tt1160419", title: "Dune", year: 2021, qid: "movie", rank: 8),
                .init(id: "tt0087182", title: "Dune", year: 1984, qid: "movie", rank: 36)
            ]
        case "Arcane":
            return [.init(id: "tt11126994", title: "Arcane", year: 2021, qid: "tvSeries", rank: 100)]
        case "黑镜", "Black Mirror":
            return [.init(id: "tt2085059", title: "Black Mirror", year: 2011, qid: "tvSeries", rank: 163)]
        case "纸牌屋", "House of Cards":
            return [
                .init(id: "tt0098825", title: "House of Cards", year: 1990, endYear: 1990, qid: "tvMiniSeries", rank: 1),
                .init(id: "tt1856010", title: "House of Cards", year: 2013, endYear: 2018, qid: "tvSeries", rank: 1273)
            ]
        case "无耻之徒", "Shameless (U.S.)":
            return [
                .init(id: "tt0377260", title: "Shameless", year: 2004, endYear: 2013, qid: "tvSeries", rank: 1),
                .init(id: "tt1586680", title: "Shameless", year: 2011, endYear: 2021, qid: "tvSeries", rank: 409)
            ]
        case "钢之炼金术师FA":
            return [
                .init(id: "tt0421357", title: "Fullmetal Alchemist", year: 2003, qid: "tvSeries", rank: 1),
                .init(id: "tt1355642", title: "Fullmetal Alchemist: Brotherhood", year: 2009, qid: "tvSeries", rank: 2)
            ]
        case "Twin":
            return [
                .init(id: "tt1160419", title: "Twin", year: 2021, qid: "movie", rank: 1),
                .init(id: "tt11126994", title: "Twin", year: 2021, qid: "tvSeries", rank: 2)
            ]
        case "Voyage 2", "Voyage II":
            return [.init(id: "tt1160419", title: "Voyage II", year: 2021, qid: "movie", rank: 1)]
        case "Signal":
            return [
                .init(id: "tt1160419", title: "Signal", year: 2021, qid: "tvSeries", rank: 1, stars: "Casey Lee, Jo Tang"),
                .init(id: "tt11126994", title: "Signal", year: 2020, qid: "tvSeries", rank: 2)
            ]
        case "Waiting":
            try await Task.sleep(for: .seconds(5))
            return []
        case "Wrong title":
            return [.init(id: "tt1160419", title: "Dune", year: 2021, qid: "movie", rank: 1)]
        case "Game":
            return [.init(id: "tt1160419", title: "Game", year: 2021, qid: "videoGame", rank: 1)]
        default:
            return []
        }
    }

    func resolve(title: String, originalTitle: String?, year: Int?, mediaType: RatingMediaType) async -> IMDbSuggestionResolution {
        do {
            let candidates = try await search(query: title)
            return IMDbSuggestionClient.selectMatch(candidates: candidates, title: title, originalTitle: originalTitle,
                                                    year: year, mediaType: mediaType)
        } catch { return .error(error.localizedDescription) }
    }
}

@Suite("Netflix poster IMDb resolution")
struct NetflixPosterResolverTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let client = PosterSuggestions()

    private func makeService(withIndex: Bool = true) throws -> RatingsService {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let db = IMDbRatingsDatabase(directory: directory)
        if withIndex {
            let gzURL = directory.appendingPathComponent("ratings.tsv.gz")
            let gzip = try #require(gzopen(gzURL.path, "wb"))
            let rows = Array(("tconst\taverageRating\tnumVotes\ntt1160419\t8.0\t900000\ntt11126994\t9.0\t458700\n"
                + "tt0327056\t7.9\t539611\ntt1355642\t9.1\t264453\ntt0421357\t8.5\t191011\n"
                + "tt2085059\t8.7\t757901\ntt1856010\t8.6\t566662\ntt1586680\t8.5\t342677\n"
                + "tt0098825\t8.5\t16036\ntt0377260\t8.0\t21243\n").utf8)
            let written = rows.withUnsafeBytes { gzwrite(gzip, $0.baseAddress, UInt32($0.count)) }
            gzclose(gzip)
            try #require(written == rows.count)
            _ = try IMDbRatingsDatabase.buildDatabaseFromGzip(
                gzURL: gzURL, outputSQLiteURL: db.dbURL,
                metadata: .init(runDate: nil, etag: nil, lastModified: nil), minRowFloor: 2
            )
        }
        return RatingsService(imdbDB: db, cacheStore: RatingsCacheStore(directory: directory), suggestionClient: client)
    }

    @Test("Coalesces requests and shares only exact typed matches with the toolbar")
    func coalescing() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let resolver = NetflixPosterRatings(service: service)
        async let first = resolver.lookup(id: "1", title: "Arcane", year: nil, type: nil)
        async let duplicate = resolver.lookup(id: "1", title: "Arcane", year: nil, type: nil)
        let results = await [first, duplicate]
        let provisional = NetflixPosterRating(score: 9.0, votes: 458_700, verified: false,
                                              imdbID: "tt11126994", matchedTitle: "Arcane", matchedYear: 2021)
        #expect(results == [provisional, provisional])
        #expect(await resolver.lookup(id: "1", title: "Arcane", year: nil, type: nil) == provisional)
        for _ in 0..<2 {
            #expect(await resolver.lookup(id: "2", title: "Dune", year: nil, type: nil) == nil)
        }
        #expect(await client.queries == ["Arcane", "Dune"])
        let exact = await resolver.lookup(id: "2", title: "Dune", year: 2021, type: "movie")
        #expect(exact == NetflixPosterRating(score: 8.0, votes: 900_000, verified: true,
                                            imdbID: "tt1160419", matchedTitle: "Dune", matchedYear: 2021))
        let cache = await service.cacheStore
        #expect(cache.getIDMap(normKey: "movie|dune|2021")?.imdbID == "tt1160419")
        #expect(cache.getIDMap(normKey: "tv|arcane|0") == nil)
        #expect(cache.getIDMap(normKey: "movie|dune|0") == nil)
        let native = await service.resolve(.init(title: "Dune", year: 2021, mediaType: .movie))
        #expect(native.imdbID == exact?.imdbID && native.imdbVotes == exact?.votes && native.imdbRating == exact?.score)
        #expect(await client.queries == ["Arcane", "Dune", "Dune"])
    }

    @Test("Title-only cards never request a made-up Netflix ID")
    func titleOnly() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = NetflixPosterRatings(service: try makeService()) { _ in
            Issue.record("An ID-less card cannot request public Netflix metadata")
            return nil
        }
        #expect(await resolver.lookup(id: "", title: "Arcane", year: nil, type: nil)?.verified == false)
        #expect(await resolver.lookup(id: "", title: "双城之战", year: nil, type: nil) == nil)
    }

    @Test("Rejects year, category and title conflicts, games, missing rows and invalid input")
    func mismatches() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = NetflixPosterRatings(service: try makeService())
        #expect(await resolver.lookup(id: "42", title: "Dune", year: 2023, type: "movie") == nil)
        #expect(await resolver.lookup(id: "42", title: "Dune", year: 1984, type: "movie") == nil)
        #expect(await resolver.lookup(id: "42", title: "Dune", year: 2021, type: "tv") == nil)
        #expect(await resolver.lookup(id: "42", title: "Wrong title", year: 2021, type: nil) == nil)
        #expect(await resolver.lookup(id: "42", title: "Game", year: 2021, type: nil) == nil)
        #expect(await resolver.lookup(id: "/watch/1", title: "Arcane", year: nil, type: nil) == nil)
        #expect(await resolver.lookup(id: "1", title: "Arcane", year: nil, type: "video") == nil)
        #expect(await client.queries.count == 5)
    }

    @Test("An exact series title can use its confirmed Netflix identity without cast evidence")
    func localized() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = NetflixPosterRatings(service: try makeService()) { id in
            NetflixPosterMetadata(title: "Arcane", year: nil, type: "tv", id: id == "11" ? id : nil)
        }
        let confirmed = await resolver.lookup(id: "11", title: "双城之战", year: nil, type: nil)
        #expect(confirmed?.verified == true)
        let tentative = await resolver.lookup(id: "12", title: "双城之战", year: nil, type: nil)
        #expect(tentative?.verified == false)
        #expect(await resolver.lookup(id: "13", title: "双城之战", year: nil, type: "movie") == nil)
        #expect(await client.queries == ["Arcane", "Arcane"])
    }

    @Test("ID-less banners use exactly the native year selection, including same-name series")
    func seriesBannerParity() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let resolver = NetflixPosterRatings(service: service)
        let title = "钢之炼金术师FA"
        for year in [2009, 2010, 2003, 2025] {
            let badge = await resolver.lookup(id: "", title: title, year: year, type: "tv")
            let toolbar = await service.resolve(.init(title: title, year: year, mediaType: .tv), yearMayBeSeason: true)
            #expect(badge?.imdbID == toolbar.imdbID)
            #expect(badge?.score == toolbar.imdbRating && badge?.votes == toolbar.imdbVotes)
            if year == 2025 { #expect(badge == nil) }
            else { #expect(badge?.imdbID == (year == 2003 ? "tt0421357" : "tt1355642")) }
        }
    }

    @Test("Season dates recover old toolbar misses and connect Netflix posters, banners and Details")
    func seasonDates() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let cache = await service.cacheStore
        let samples = [
            ("黑镜", "70264888", "Black Mirror", 2025, "tt2085059", 2011),
            ("纸牌屋", "70178217", "House of Cards", 2018, "tt1856010", 2013),
            ("无耻之徒", "70184207", "Shameless (U.S.)", 2020, "tt1586680", 2011)
        ]
        let posters = NetflixPosterRatings(service: service) { id in
            guard let sample = samples.first(where: { $0.1 == id }) else { return nil }
            return .init(title: sample.2, year: nil, type: "tv", seasonYear: sample.3, id: id)
        }
        for (label, id, _, season, expected, premiere) in samples {
            let key = "tv|\(label)|\(season)"
            cache.saveIDMap(normKey: key, imdbID: nil, source: "imdb_suggest", confidence: 0, ttlSeconds: 86400)
            let q = RatingsQuery(title: label, year: season, mediaType: .tv)
            let banner = NetflixPosterQuery(id: "", title: label, year: season, type: "tv")
            let direct = try #require(await posters.lookup(id: "", title: label, year: season, type: "tv"))
            #expect(direct.imdbID == expected && direct.matchedYear == premiere)
            let card = try #require(await posters.lookup(id: id, title: label, year: nil, type: nil))
            #expect(card.imdbID == expected && card.matchedYear == premiere)
            let detail = await service.resolve(q, yearMayBeSeason: true)
            #expect(detail.imdbID == expected && detail.imdbVotes == card.votes && detail.imdbRating == card.score)
            #expect(await service.resolve(q).imdbID == nil)
            let count = await client.queries.count
            let reopened = NetflixPosterRatings(service: service)
            #expect(await reopened.cached([banner])[0]?.imdbID == expected)
            #expect(await service.resolve(q, yearMayBeSeason: true).imdbID == expected)
            #expect(await client.queries.count == count)
        }
    }

    @Test("Overlapping remakes stay ambiguous, and an out-of-run year never picks the highest-ranked title")
    func remakeDates() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        for (title, year, expected) in [
            ("House of Cards", 1990, "tt0098825"), ("House of Cards", 2018, "tt1856010"),
            ("无耻之徒", 2009, "tt0377260"), ("无耻之徒", 2020, "tt1586680")
        ] {
            let detail = await service.resolve(.init(title: title, year: year, mediaType: .tv), yearMayBeSeason: true)
            #expect(detail.imdbID == expected)
        }
        for (title, year) in [("无耻之徒", 2012), ("House of Cards", 2009), ("纸牌屋", 2024), ("黑镜", 2007)] {
            let detail = await service.resolve(.init(title: title, year: year, mediaType: .tv), yearMayBeSeason: true)
            #expect(detail.imdbID == nil)
        }
        let movie = await service.resolve(.init(title: "Dune", year: 2025, mediaType: .movie), yearMayBeSeason: true)
        #expect(movie.imdbID == nil)
    }

    @Test("A failed season search can retry, and native pins still outrank a matched season")
    func seasonRetryAndPin() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let q = RatingsQuery(subjectKey: "show", title: "黑镜", year: 2025, mediaType: .tv)
        await client.failOnce(RatingsError.httpStatus(429))
        #expect(await service.resolve(q, yearMayBeSeason: true).imdbID == nil)
        #expect(await service.resolve(q, yearMayBeSeason: true).imdbID == "tt2085059")
        await service.savePin(.init(subjectKey: "show", imdbID: "tt1160419"))
        #expect(await service.resolve(q, yearMayBeSeason: true).imdbID == "tt1160419")
        #expect(await client.queries == ["黑镜", "黑镜"])
    }

    @Test("Only an official alternate title can match a differently numbered sequel")
    func officialSpelling() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let resolver = NetflixPosterRatings(service: service) { id in
            .init(title: "Voyage 2", year: 2021, type: "movie", originalTitle: "Voyage II", id: id)
        }
        #expect(await resolver.lookup(id: "", title: "Voyage 2", year: 2021, type: "movie") == nil)
        #expect(await resolver.lookup(id: "52", title: "Voyage 2", year: nil, type: nil)?.imdbID == "tt1160419")
        #expect(await client.queries == ["Voyage 2", "Voyage 2"])
    }

    @Test("Ambiguous titles never use cast, popularity or a guessed media type to select a winner")
    func ambiguousTitles() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = NetflixPosterRatings(service: try makeService())
        #expect(await resolver.lookup(id: "78", title: "Signal", year: nil, type: "tv") == nil)
        #expect(await resolver.lookup(id: "79", title: "Twin", year: 2021, type: nil) == nil)
        #expect(await resolver.lookup(id: "79", title: "Twin", year: 2021, type: "movie")?.imdbID == "tt1160419")
        #expect(await client.queries == ["Signal", "Twin", "Twin"])
    }

    @Test("Unrelated title IDs and episodes without a parent series cannot supply matches")
    func mismatchedMetadata() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = NetflixPosterRatings(service: try makeService(), metadata: { _, episode in
            episode ? nil : .init(title: "Dune", year: 2021, type: "movie", id: "888")
        })
        #expect(await resolver.lookup(id: "777", title: "沙丘", year: nil, type: nil) == nil)
        #expect(await resolver.result(for: .init(id: "777", title: "Arcane", episode: true)) == .unavailable)
        #expect(await client.queries.isEmpty)
    }

    @Test("Old automatic matches are ignored while manual corrections remain authoritative")
    func oldCache() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let cache = await service.cacheStore
        cache.saveIDMap(normKey: "netflix|222", imdbID: "tt1160419", source: "imdb_suggest", confidence: 0.9, ttlSeconds: 3600)
        let old = #"{"222":{"mapKey":"netflix|222","title":"Dune","year":2021,"type":"movie","labels":["arcane"],"verified":true,"expires":3600000000}}"#
        try Data(old.utf8).write(to: directory.appendingPathComponent("netflix-poster-aliases-v1.json"))
        try Data(#"{"223":"tt0327056"}"#.utf8).write(to: directory.appendingPathComponent("netflix-poster-corrections-v1.json"))
        let resolver = NetflixPosterRatings(service: service)
        let hits = await resolver.cached([.init(id: "222", title: "Arcane"), .init(id: "223", title: "Arcane")])
        #expect(hits[0] == nil && hits[1]?.imdbID == "tt0327056" && hits[1]?.userConfirmed == true)
        #expect(await resolver.lookup(id: "222", title: "Arcane", year: nil, type: nil)?.imdbID == "tt11126994")
    }

    @Test("Only reads a reliable existing title map and local scores when available")
    func usesExistingMap() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let cache = await service.cacheStore
        cache.saveIDMap(normKey: "movie|沙丘|2021", imdbID: "tt1160419", source: "tmdb",
                        confidence: 1, ttlSeconds: 3600)
        let resolver = NetflixPosterRatings(service: service) { _ in
            Issue.record("Existing local mapping should precede metadata requests")
            return nil
        }
        let rating = await resolver.lookup(id: "1", title: "沙丘", year: 2021, type: "movie")
        #expect(rating?.score == 8)
        #expect(await client.queries.isEmpty)
    }

    @Test("Mystic River displays before Details and is verified when the same title gains a Netflix ID")
    func localizedBillboard() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let resolver = NetflixPosterRatings(service: service) { id in
            #expect(id == "60031232")
            return .init(title: "Mystic River", year: 2003, type: "movie", id: id)
        }
        let banner = NetflixPosterQuery(id: "", title: "神秘河", year: 2003, type: "movie")
        let first = await resolver.result(for: banner)
        #expect(first == .ready(.init(score: 7.9, votes: 539611, verified: false, imdbID: "tt0327056",
                                      matchedTitle: "Mystic River", matchedYear: 2003)))
        let detail = await resolver.lookup(id: "60031232", title: "神秘河", year: 2003, type: "movie")
        #expect(detail?.verified == true && detail?.imdbID == "tt0327056")
        let hits = await resolver.cached([banner, .init(id: "", title: "神秘河", year: 2010, type: "movie")])
        #expect(hits[0] == detail && hits[1] == nil)
        #expect(await client.queries == ["神秘河", "Mystic River"])
    }

    @Test("A new toolbar match supersedes a cached banner miss without repeating the search")
    func newToolbarMatch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let resolver = NetflixPosterRatings(service: service)
        let banner = NetflixPosterQuery(id: "", title: "沙丘", year: 2021, type: "movie")
        #expect(await resolver.result(for: banner) == .unavailable)
        let cache = await service.cacheStore
        cache.saveIDMap(normKey: "movie|沙丘|2021", imdbID: "tt1160419", source: "imdb_suggest",
                        confidence: 0.9, ttlSeconds: 3600)
        let updated = await resolver.cached([banner])
        #expect(updated[0]?.imdbID == "tt1160419")
        #expect(await client.queries == ["沙丘"])
    }

    @Test("A browse miss cannot suppress a later native lookup or a user pin")
    func toolbarAfterMiss() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let resolver = NetflixPosterRatings(service: service, channelID: "netflix")
        let query = NetflixPosterQuery(id: "", title: "Dune", year: 2021, type: "movie")
        await client.failOnce(URLError(.timedOut))
        #expect(await resolver.result(for: query) == .retry(5))
        let missing = NetflixPosterQuery(id: "", title: "Wrong title", year: 2021, type: "movie")
        #expect(await resolver.result(for: missing) == .unavailable)
        let cache = await service.cacheStore
        #expect(cache.getIDMap(normKey: "movie|wrong title|2021") == nil)
        #expect(cache.getIDMap(normKey: "movie|dune|2021") == nil)
        let toolbar = await service.resolve(.init(title: "Dune", year: 2021, mediaType: .movie))
        #expect(toolbar.imdbID == "tt1160419")
        let results = await resolver.cached([query])
        #expect(results[0]?.imdbID == toolbar.imdbID)
        await service.savePin(.init(subjectKey: "web:netflix:wrong title", imdbID: "tt0327056"))
        let pinned = await resolver.cached([missing])
        #expect(pinned[0]?.imdbID == "tt0327056" && pinned[0]?.userConfirmed == true)
        #expect(await client.queries == ["Dune", "Wrong title", "Dune"])
    }

    @Test("A translated poster retains its native title key and sees the next toolbar update")
    func nativeAlias() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let cache = await service.cacheStore
        cache.saveIDMap(normKey: "movie|dune|2021", imdbID: "tt1160419", source: "tmdb",
                        confidence: 1, ttlSeconds: 3600)
        let resolver = NetflixPosterRatings(service: service) { id in
            .init(title: "Dune", year: 2021, type: "movie", id: id)
        }
        let query = NetflixPosterQuery(id: "224", title: "沙丘")
        #expect(await resolver.lookup(id: query.id, title: query.title, year: nil, type: nil)?.score == 8)
        let reopened = NetflixPosterRatings(service: service)
        #expect(await reopened.cached([query])[0]?.imdbID == "tt1160419")
        cache.saveIDMap(normKey: "movie|dune|2021", imdbID: "tt0327056", source: "tmdb",
                        confidence: 1, ttlSeconds: 3600)
        #expect(await reopened.cached([query])[0]?.imdbID == "tt0327056")
        #expect(await client.queries.isEmpty)
    }

    @Test("An optional provider keeps its toolbar priority without a credential read per card")
    func configuredProvider() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = try makeService()
        // TMDb reads its configuration once during initialization.
        let tmdb = TMDbClient(appSupportDir: directory, secretStore: PosterSecrets(), secretAccount: "fixture")
        let cache = await base.cacheStore
        let service = RatingsService(imdbDB: await base.imdbDB, cacheStore: cache, suggestionClient: client, tmdbClient: tmdb)
        let resolver = NetflixPosterRatings(service: service)
        let rating = await resolver.lookup(id: "135", title: "Dune", year: 2021, type: "movie")
        #expect(rating?.imdbID == "tt1160419")
        #expect(cache.getIDMap(normKey: "movie|dune|2021") == nil)
        #expect(cache.getIDMap(normKey: "netflix|135")?.imdbID == rating?.imdbID)
        #expect(await client.queries == ["Dune"])
    }

    @Test("A missing IMDb index suppresses all poster network requests")
    func missingIndex() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = NetflixPosterRatings(service: try makeService(withIndex: false)) { _ in
            Issue.record("Missing local index should suppress metadata requests")
            return nil
        }
        #expect(await resolver.lookup(id: "1", title: "沙丘", year: 2021, type: nil) == nil)
        #expect(await client.queries.isEmpty)
    }

    @Test("Cancel and reset discard in-flight results without poisoning a new session")
    func cancellation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = NetflixPosterRatings(service: try makeService())
        let current = Task { await resolver.lookup(id: "1", title: "Waiting", year: nil, type: nil) }
        let deadline = ContinuousClock.now + .seconds(2)
        while await client.queries.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        try #require(await client.queries == ["Waiting"])
        let other = Task { await resolver.lookup(id: "2", title: "Arcane", year: nil, type: nil) }
        other.cancel()
        #expect(await other.value == nil)
        await resolver.reset()
        #expect(await current.value == nil)
        let result = await resolver.lookup(id: "2", title: "Arcane", year: 2021, type: "tv")
        #expect(result?.score == 9)
        #expect(await client.queries == ["Waiting", "Arcane"])
    }

    @Test("Corrections are validated, scoped to one Netflix ID and reversible across launches")
    func corrections() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let first = NetflixPosterRatings(service: service)
        let query = NetflixPosterQuery(id: "40", title: "Arcane")
        try await first.saveOverride("https://www.imdb.com/title/tt1160419/?ref_=example", for: query.id)
        let reopened = NetflixPosterRatings(service: service)
        #expect(await reopened.override(for: query.id) == "tt1160419")
        let ratings = await reopened.cached([query, .init(id: "41", title: "Arcane")])
        #expect(ratings[0]?.userConfirmed == true && ratings[0]?.score == 8)
        #expect(ratings[1] == nil)
        #expect(await client.queries.isEmpty)
        try await reopened.saveOverride(nil, for: query.id)
        let automatic = NetflixPosterRatings(service: service)
        #expect(await automatic.override(for: query.id) == nil)
        guard case .ready(let restored) = await automatic.result(for: query) else {
            Issue.record("Failed to restore the automatic match")
            return
        }
        #expect(!restored.userConfirmed && restored.imdbID == "tt11126994")
        await #expect(throws: RatingsError.invalidResponse) { try await automatic.saveOverride("tt11126994", for: "") }
        await #expect(throws: RatingsError.invalidResponse) { try await automatic.saveOverride("nm1234567", for: "40") }
    }

    @Test("Corrections accept only IMDb IDs or HTTPS title links")
    func correctionInput() {
        #expect(NetflixPosterRatings.parsedIMDbID("  TT1234567 ") == "tt1234567")
        #expect(NetflixPosterRatings.parsedIMDbID("https://m.imdb.com/title/tt1234567/") == "tt1234567")
        for text in ["tt123", "tt1234567891234", "http://imdb.com/title/tt1234567",
                     "https://imdb.com/name/tt1234567", "https://www.imdb.com.evil.test/title/tt1234567",
                     "https://user@imdb.com/title/tt1234567", "https://imdb.com:999/title/tt1234567"] {
            #expect(NetflixPosterRatings.parsedIMDbID(text) == nil)
        }
    }

    @Test("A user correction cancels a queued automatic match for the same Netflix ID")
    func editDuringLookup() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = NetflixPosterRatings(service: try makeService())
        let query = NetflixPosterQuery(id: "1", title: "Waiting")
        let old = Task { await resolver.result(for: query) }
        let deadline = ContinuousClock.now + .seconds(2)
        while await client.queries.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        try #require(await client.queries == ["Waiting"])
        try await resolver.saveOverride("tt1160419", for: query.id)
        #expect(await old.value == .retry(1))
        let hit = await resolver.cached([query])
        #expect(hit[0]?.userConfirmed == true)
    }

    @Test("A stable title identity survives a relaunch and a changed movie year cannot borrow it")
    func persistentCache() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let query = NetflixPosterQuery(id: "135", title: "Dune", year: 2021, type: "movie")
        let first = NetflixPosterRatings(service: service)
        _ = await first.result(for: query)
        let second = NetflixPosterRatings(service: service)
        let hits = await second.cached([
            .init(id: "135", title: "Dune"),
            .init(id: "", title: "Dune", year: 2021, type: "movie"),
            .init(id: "135", title: "Dune", year: 1984, type: "movie"),
            .init(id: "135", title: "Other title"),
            .init(id: "135", title: "Dune", type: "tv"),
            .init(id: "", title: "Dune")
        ])
        #expect(hits.map { $0?.imdbID } == ["tt1160419", "tt1160419", nil, nil, nil, nil])
        #expect(await client.queries == ["Dune"])
    }

    @Test("A verified canonical movie skips alias requests and survives a language change")
    func translatedMovie() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let first = NetflixPosterRatings(service: service) { id in
            .init(title: "Dune", year: 2021, type: "movie", originalTitle: "Duna", id: id)
        }
        _ = await first.result(for: .init(id: "44", title: "沙丘"))
        let second = NetflixPosterRatings(service: service)
        let hits = await second.cached([
            .init(id: "44", title: "Дюна"),
            .init(id: "44", title: "Дюна", year: 1984),
            .init(id: "44", title: "Дюна", type: "tv"),
            .init(id: "", title: "Дюна", year: 2021, type: "movie"),
            .init(id: "45", title: "Дюна")
        ])
        #expect(hits.map { $0?.imdbID } == ["tt1160419", nil, nil, nil, nil])
        #expect(await client.queries == ["Dune"])
    }

    @Test("Expired cached IMDb IDs still supply local scores while a refresh is offline")
    func staleCache() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let query = NetflixPosterQuery(id: "25", title: "Arcane")
        let previous = NetflixPosterRatings(service: service, now: { Date(timeIntervalSince1970: 900_000_000) })
        _ = await previous.result(for: query)
        let current = NetflixPosterRatings(service: service)
        let cache = await current.cached([query])
        #expect(cache[0]?.stale == true && cache[0]?.score == 9)
        await client.failOnce(URLError(.notConnectedToInternet))
        guard case .ready(let stale) = await current.result(for: query),
              case .ready(let fresh) = await current.result(for: query) else {
            Issue.record("The existing score should remain visible through a transient failure")
            return
        }
        #expect(stale.stale && !fresh.stale && stale.score == fresh.score)
        #expect(await client.queries.count == 3)
    }

    @Test("No match, no local score, temporary failures and provider limits remain distinct")
    func lookupOutcomes() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = NetflixPosterRatings(service: try makeService())
        #expect(await resolver.result(for: .init(id: "1", title: "Wrong title")) == .unavailable)
        #expect(await resolver.result(for: .init(id: "2", title: "Dune", year: 1984, type: "movie")) == .unrated)
        let query = NetflixPosterQuery(id: "3", title: "Arcane")
        await client.failOnce(URLError(.timedOut))
        #expect(await resolver.result(for: query) == .retry(5))
        #expect(await resolver.lookup(id: "3", title: "Arcane", year: nil, type: nil)?.score == 9)
        await client.failOnce(RatingsError.httpStatus(429))
        #expect(await resolver.result(for: .init(id: "4", title: "Limit")) == .limit(60))
        #expect(await resolver.result(for: .init(id: "5", title: "Not requested")) == .limit(60))
        #expect(await client.queries.last == "Limit")
        let hit = await resolver.cached([query])
        #expect(hit[0]?.score == 9)
    }

    @Test("A canonical episode resolves to its series and ignores later season years")
    func seriesEpisodes() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let first = NetflixPosterRatings(service: service, metadata: { id, episode in
            #expect(id == "303" && episode)
            return .init(title: "Arcane", year: nil, type: "tv", id: "202")
        })
        let episode = NetflixPosterQuery(id: "303", title: "双城之战", year: 2025, episode: true)
        #expect(episode.year == nil && episode.type == "tv")
        _ = await first.result(for: episode)
        let second = NetflixPosterRatings(service: service)
        let hits = await second.cached([episode, .init(id: "202", title: "Arcane", year: 2025, type: "tv"),
                                        .init(id: "303", title: "Chapter One", episode: true),
                                        .init(id: "202", title: "アーケイン", type: "tv")])
        #expect(hits.allSatisfy { $0?.verified == true && $0?.matchedYear == 2021 })
        #expect(await client.queries == ["Arcane"])
    }

    @Test("A pending foreground lookup precedes background cards, cached scores bypass both slots")
    func priority() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = NetflixPosterRatings(service: try makeService())
        let cached = NetflixPosterQuery(id: "1", title: "Arcane")
        _ = await resolver.result(for: cached)
        await client.pause(true)
        let blocked = [2, 3].map { i in
            Task { await resolver.result(for: .init(id: String(i), title: i == 2 ? "Cloud" : "Ocean")) }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while await client.queries.count < 3, ContinuousClock.now < deadline { await Task.yield() }
        let back = Task { await resolver.result(for: .init(id: "4", title: "Background"), priority: 1) }
        let front = Task { await resolver.result(for: .init(id: "5", title: "Foreground"), priority: 10) }
        let hits = await resolver.cached([cached])
        try await Task.sleep(for: .milliseconds(30))
        blocked[0].cancel()
        let queued = ContinuousClock.now + .seconds(2)
        while await client.queries.count < 4, ContinuousClock.now < queued { await Task.yield() }
        await client.pause(false)
        #expect(hits[0]?.score == 9)
        for job in blocked { _ = await job.value }
        _ = await back.value
        _ = await front.value
        let order = await client.queries
        #expect(Array(order.suffix(2)) == ["Foreground", "Background"])
    }

    @Test("A slow title-only reply cannot downgrade a previously verified hover result")
    func hoverWins() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let resolver = NetflixPosterRatings(service: service)
        let query = NetflixPosterQuery(id: "70", title: "Example")
        await client.holdFirst(true)
        let slow = Task { await resolver.result(for: query) }
        let deadline = ContinuousClock.now + .seconds(2)
        while await client.queries.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        let detail = await resolver.result(for: .init(id: "70", title: "Example", year: 2021, type: "movie"))
        await client.holdFirst(false)
        let result = await slow.value
        #expect(result == detail)
        let reopened = NetflixPosterRatings(service: service)
        let saved = await reopened.cached([query])
        #expect(saved[0]?.verified == true)
    }

    @Test("Invalid correction data survives failed changes, and saved decisions stay in memory")
    func invalidCorrections() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolver = NetflixPosterRatings(service: try makeService())
        let file = directory.appendingPathComponent("netflix-poster-corrections-v1.json")
        try await resolver.saveOverride("tt1160419", for: "60")
        for original in ["not JSON", #"{"60":"tt1160419","61":"bad"}"#] {
            try Data(original.utf8).write(to: file)
            await #expect(throws: (any Error).self) { try await resolver.saveOverride("tt11126994", for: "62") }
            #expect(try String(contentsOf: file, encoding: .utf8) == original)
            #expect(await resolver.override(for: "60") == "tt1160419")
            #expect(await resolver.override(for: "62") == nil)
        }
    }

    @Test("New directories are created and failed correction writes do not report success")
    func correctionDirectory() async throws {
        let nested = directory.appendingPathComponent("new")
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = try makeService()
        let custom = RatingsService(imdbDB: .init(directory: nested), cacheStore: await service.cacheStore)
        let resolver = NetflixPosterRatings(service: custom)
        try await resolver.saveOverride("tt1160419", for: "60")
        let reopened = NetflixPosterRatings(service: custom)
        #expect(await reopened.override(for: "60") == "tt1160419")
        try FileManager.default.moveItem(at: nested, to: directory.appendingPathComponent("backup"))
        try Data("not a directory".utf8).write(to: nested)
        await #expect(throws: (any Error).self) { try await resolver.saveOverride(nil, for: "60") }
        #expect(await resolver.override(for: "60") == "tt1160419")
    }
}
