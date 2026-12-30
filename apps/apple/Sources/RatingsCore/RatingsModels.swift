import Foundation

public enum RatingMediaType: String, Codable, Sendable, Equatable {
    case movie
    case tv
}

public enum RatingSource: String, Codable, Sendable, Equatable {
    case imdb
    case douban
    case tmdb
}

public struct IMDbRatingRecord: Codable, Sendable, Equatable {
    public let tconst: String
    public let rating: Double
    public let votes: Int

    public init(tconst: String, rating: Double, votes: Int) {
        self.tconst = tconst
        self.rating = rating
        self.votes = votes
    }
}

public struct IMDbDatabaseStatus: Codable, Sendable, Equatable {
    public let exists: Bool
    public let dbPath: String
    public let rowCount: Int
    public let runDate: String?
    public let etag: String?
    public let lastModified: String?
    public let importedAt: Date?
    public let lastCheckedAt: Date?
    public let fileSizeBytes: Int64

    public init(
        exists: Bool,
        dbPath: String,
        rowCount: Int,
        runDate: String? = nil,
        etag: String? = nil,
        lastModified: String? = nil,
        importedAt: Date? = nil,
        lastCheckedAt: Date? = nil,
        fileSizeBytes: Int64 = 0
    ) {
        self.exists = exists
        self.dbPath = dbPath
        self.rowCount = rowCount
        self.runDate = runDate
        self.etag = etag
        self.lastModified = lastModified
        self.importedAt = importedAt
        self.lastCheckedAt = lastCheckedAt
        self.fileSizeBytes = fileSizeBytes
    }
}

public enum IMDbRefreshStatus: String, Codable, Sendable, Equatable {
    case updated
    case upToDate = "up_to_date"
}

public struct IMDbRefreshResult: Codable, Sendable, Equatable {
    public let status: IMDbRefreshStatus
    public let runDate: String?
    public let rowCount: Int
    public let bytesDownloaded: Int64
    public let elapsedMs: Int
    public let dbPath: String

    public init(
        status: IMDbRefreshStatus,
        runDate: String?,
        rowCount: Int,
        bytesDownloaded: Int64,
        elapsedMs: Int,
        dbPath: String
    ) {
        self.status = status
        self.runDate = runDate
        self.rowCount = rowCount
        self.bytesDownloaded = bytesDownloaded
        self.elapsedMs = elapsedMs
        self.dbPath = dbPath
    }
}

public struct IMDbSuggestionCandidate: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let year: Int?
    public let endYear: Int?
    public let qid: String?
    public let rank: Int?
    public let stars: String?
    public let imageURL: String?

    public init(
        id: String,
        title: String,
        year: Int?,
        endYear: Int? = nil,
        qid: String?,
        rank: Int?,
        stars: String? = nil,
        imageURL: String? = nil
    ) {
        self.id = id
        self.title = title
        self.year = year
        self.endYear = endYear
        self.qid = qid
        self.rank = rank
        self.stars = stars
        self.imageURL = imageURL
    }
}

public enum IMDbSuggestionResolution: Sendable, Equatable {
    case matched(IMDbSuggestionCandidate)
    case ambiguous([IMDbSuggestionCandidate])
    case notFound
    case error(String)
}

public struct DoubanRatingRecord: Codable, Sendable, Equatable {
    public let doubanID: String?
    public let title: String?
    public let rating: Double?
    public let votes: Int?
    public let source: String
    public let fetchedAt: Date
    public let expiresAt: Date

    public init(
        doubanID: String?,
        title: String?,
        rating: Double?,
        votes: Int?,
        source: String,
        fetchedAt: Date,
        expiresAt: Date
    ) {
        self.doubanID = doubanID
        self.title = title
        self.rating = rating
        self.votes = votes
        self.source = source
        self.fetchedAt = fetchedAt
        self.expiresAt = expiresAt
    }
}

public enum DoubanLookupStatus: String, Codable, Sendable, Equatable {
    case hit
    case miss
    case blocked
    case disabled
}

public enum DoubanLookupResult: Sendable, Equatable {
    case hit(DoubanRatingRecord)
    case miss(searchURL: URL)
    case blocked(until: Date, searchURL: URL)
    case disabled(searchURL: URL)
}

public struct RatingsCachePin: Codable, Sendable, Equatable {
    public let subjectKey: String
    public let imdbID: String?
    public let tmdbID: Int?
    public let tmdbType: String?
    public let doubanID: String?
    public let doubanScore: Double?
    public let doubanVotes: Int?
    public let lockedAt: Date

    public init(
        subjectKey: String,
        imdbID: String? = nil,
        tmdbID: Int? = nil,
        tmdbType: String? = nil,
        doubanID: String? = nil,
        doubanScore: Double? = nil,
        doubanVotes: Int? = nil,
        lockedAt: Date = Date()
    ) {
        self.subjectKey = subjectKey
        self.imdbID = imdbID
        self.tmdbID = tmdbID
        self.tmdbType = tmdbType
        self.doubanID = doubanID
        self.doubanScore = doubanScore
        self.doubanVotes = doubanVotes
        self.lockedAt = lockedAt
    }
}

public struct RatingsQuery: Sendable, Equatable {
    public let subjectKey: String?
    public let title: String
    public let originalTitle: String?
    public let year: Int?
    public let mediaType: RatingMediaType
    public let nfoIMDbID: String?
    public let nfoIMDbRating: Double?
    public let nfoIMDbVotes: Int?
    public let nfoDoubanID: String?
    public let nfoDoubanRating: Double?
    public let nfoDoubanVotes: Int?
    public let isCNChannel: Bool

    public init(
        subjectKey: String? = nil,
        title: String,
        originalTitle: String? = nil,
        year: Int? = nil,
        mediaType: RatingMediaType = .movie,
        nfoIMDbID: String? = nil,
        nfoIMDbRating: Double? = nil,
        nfoIMDbVotes: Int? = nil,
        nfoDoubanID: String? = nil,
        nfoDoubanRating: Double? = nil,
        nfoDoubanVotes: Int? = nil,
        isCNChannel: Bool = false
    ) {
        self.subjectKey = subjectKey
        self.title = title
        self.originalTitle = originalTitle
        self.year = year
        self.mediaType = mediaType
        self.nfoIMDbID = nfoIMDbID
        self.nfoIMDbRating = nfoIMDbRating
        self.nfoIMDbVotes = nfoIMDbVotes
        self.nfoDoubanID = nfoDoubanID
        self.nfoDoubanRating = nfoDoubanRating
        self.nfoDoubanVotes = nfoDoubanVotes
        self.isCNChannel = isCNChannel
    }
}

public struct RatingDisplayEntry: Codable, Sendable, Equatable, Identifiable {
    public let source: RatingSource
    public let label: String
    public let value: Double?
    public let votes: Int?
    public let url: URL?
    public let isSearchFallback: Bool

    public var id: String { "\(source.rawValue)-\(isSearchFallback ? "search" : "score")" }

    public init(
        source: RatingSource,
        label: String,
        value: Double?,
        votes: Int?,
        url: URL?,
        isSearchFallback: Bool
    ) {
        self.source = source
        self.label = label
        self.value = value
        self.votes = votes
        self.url = RatingLinkValidator.validatedURL(url)
        self.isSearchFallback = isSearchFallback
    }
}

public enum RatingsLookupStatus: String, Codable, Sendable, Equatable {
    case ok
    case indexMissing = "index_missing"
    case notFound = "not_found"
    case ambiguous
}

public struct RatingDisplayPayload: Codable, Sendable, Equatable {
    public let status: RatingsLookupStatus
    public let title: String
    public let year: Int?
    public let mediaType: RatingMediaType
    public let imdbID: String?
    public let imdbRating: Double?
    public let imdbVotes: Int?
    public let imdbURL: URL?
    public let doubanID: String?
    public let doubanRating: Double?
    public let doubanVotes: Int?
    public let doubanURL: URL?
    public let doubanSearchURL: URL
    public let doubanStatus: DoubanLookupStatus
    public let ordering: RatingOrdering
    public let imdbIndexPresent: Bool
    public let resolutionSource: String?
    public let ambiguousCandidates: [IMDbSuggestionCandidate]
    public let posterURL: URL?

    public init(
        status: RatingsLookupStatus,
        title: String,
        year: Int?,
        mediaType: RatingMediaType,
        imdbID: String?,
        imdbRating: Double?,
        imdbVotes: Int?,
        imdbURL: URL?,
        doubanID: String?,
        doubanRating: Double?,
        doubanVotes: Int?,
        doubanURL: URL?,
        doubanSearchURL: URL,
        doubanStatus: DoubanLookupStatus,
        ordering: RatingOrdering,
        imdbIndexPresent: Bool,
        resolutionSource: String?,
        ambiguousCandidates: [IMDbSuggestionCandidate] = [],
        posterURL: URL? = nil
    ) {
        self.status = status
        self.title = title
        self.year = year
        self.mediaType = mediaType
        self.imdbID = imdbID
        self.imdbRating = imdbRating
        self.imdbVotes = imdbVotes
        self.imdbURL = RatingLinkValidator.validatedURL(imdbURL)
        self.doubanID = doubanID
        self.doubanRating = doubanRating
        self.doubanVotes = doubanVotes
        self.doubanURL = RatingLinkValidator.validatedURL(doubanURL)
        self.doubanSearchURL = RatingLinkValidator.validatedURL(doubanSearchURL)
            ?? RatingLinkValidator.doubanSearchURL(title: title)
        self.doubanStatus = doubanStatus
        self.ordering = ordering
        self.imdbIndexPresent = imdbIndexPresent
        self.resolutionSource = resolutionSource
        self.ambiguousCandidates = ambiguousCandidates
        self.posterURL = posterURL.flatMap { MediaIdentityNormalizer.validatedHTTPSURL($0.absoluteString) }
    }

    public var orderedEntries: [RatingDisplayEntry] {
        var imdbEntry: RatingDisplayEntry?
        if let rating = imdbRating {
            imdbEntry = RatingDisplayEntry(
                source: .imdb,
                label: "IMDb \(String(format: "%.1f", rating))",
                value: rating,
                votes: imdbVotes,
                url: imdbURL ?? imdbID.flatMap { RatingLinkValidator.imdbTitleURL(id: $0) },
                isSearchFallback: false
            )
        }
        let doubanEntry: RatingDisplayEntry
        if let rating = doubanRating {
            doubanEntry = RatingDisplayEntry(
                source: .douban,
                label: "豆瓣 \(String(format: "%.1f", rating))",
                value: rating,
                votes: doubanVotes,
                url: doubanURL ?? doubanID.flatMap { RatingLinkValidator.doubanSubjectURL(id: $0) } ?? doubanSearchURL,
                isSearchFallback: false
            )
        } else {
            doubanEntry = RatingDisplayEntry(
                source: .douban,
                label: "豆瓣 ↗",
                value: nil,
                votes: nil,
                url: doubanURL ?? doubanID.flatMap { RatingLinkValidator.doubanSubjectURL(id: $0) } ?? doubanSearchURL,
                isSearchFallback: true
            )
        }

        switch ordering {
        case .doubanFirst:
            return imdbEntry.map { [doubanEntry, $0] } ?? [doubanEntry]
        case .imdbFirst:
            return imdbEntry.map { [$0, doubanEntry] } ?? [doubanEntry]
        }
    }
}
