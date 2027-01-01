import Foundation

public enum PodcastDownloadState: Codable, Sendable, Equatable {
    case notDownloaded
    case downloading(progress: Double)
    case downloaded
    case failed(message: String)

    public var isDownloaded: Bool {
        if case .downloaded = self { return true }
        return false
    }

    public var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }

    public var progressValue: Double? {
        if case .downloading(let progress) = self { return progress }
        return nil
    }
}

public enum PodcastEpisodeFilter: String, CaseIterable, Sendable, Identifiable {
    case all
    case unplayed
    case downloaded

    public var id: String { rawValue }
}

public struct PodcastChapter: Codable, Sendable, Equatable, Identifiable {
    public let start: String
    public let startSeconds: Double?
    public let title: String
    public let href: String?
    public let image: String?

    public var id: String { "\(start)::\(title)" }

    public init(
        start: String,
        startSeconds: Double? = nil,
        title: String,
        href: String? = nil,
        image: String? = nil
    ) {
        self.start = start
        self.startSeconds = startSeconds
        self.title = title
        self.href = href
        self.image = image
    }
}

public struct PodcastEpisode: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let showID: String
    public let guid: String
    public var title: String
    public var summary: String
    public var pubDate: Date?
    public var duration: Double?
    public var audioURL: String
    public var artworkURL: String?
    public var localFilePath: String?
    public var downloadState: PodcastDownloadState
    public var resumeSeconds: Double
    public var isPlayed: Bool
    public var showNotes: String?
    public var linkURL: String?
    public var chapters: [PodcastChapter]?
    public var chaptersURL: String?
    public var chaptersType: String?

    public init(
        id: String? = nil,
        showID: String,
        guid: String,
        title: String,
        summary: String = "",
        pubDate: Date? = nil,
        duration: Double? = nil,
        audioURL: String,
        artworkURL: String? = nil,
        localFilePath: String? = nil,
        downloadState: PodcastDownloadState = .notDownloaded,
        resumeSeconds: Double = 0,
        isPlayed: Bool = false,
        showNotes: String? = nil,
        linkURL: String? = nil,
        chapters: [PodcastChapter]? = nil,
        chaptersURL: String? = nil,
        chaptersType: String? = nil
    ) {
        self.id = id ?? Self.makeID(showID: showID, guid: guid)
        self.showID = showID
        self.guid = guid
        self.title = title
        self.summary = summary
        self.pubDate = pubDate
        self.duration = duration
        self.audioURL = audioURL
        self.artworkURL = artworkURL
        self.localFilePath = localFilePath
        self.downloadState = downloadState
        self.resumeSeconds = resumeSeconds.isFinite && resumeSeconds > 0 ? resumeSeconds : 0
        self.isPlayed = isPlayed
        self.showNotes = showNotes
        self.linkURL = linkURL
        self.chapters = chapters
        self.chaptersURL = chaptersURL
        self.chaptersType = chaptersType
    }

    public static func makeID(showID: String, guid: String) -> String {
        "\(showID)::\(guid)"
    }

    public var resolvedPlaybackURL: URL? {
        if let localFilePath,
           !localFilePath.isEmpty,
           FileManager.default.fileExists(atPath: localFilePath) {
            return URL(fileURLWithPath: localFilePath)
        }
        return URL(string: audioURL)
    }

    public var isDownloadedLocally: Bool {
        guard let localFilePath, !localFilePath.isEmpty else { return false }
        return downloadState.isDownloaded && FileManager.default.fileExists(atPath: localFilePath)
    }

    public var resolvedShowNotes: String {
        if let showNotes, !showNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return showNotes
        }
        return summary
    }

    public var resolvedShareLinkURL: String {
        if let linkURL, PodcastFeedParser.validatedHTTPSURL(linkURL) != nil {
            return linkURL
        }
        return audioURL
    }

    public var downloadedFileSizeBytes: Int64? {
        guard isDownloadedLocally,
              let localFilePath,
              let attrs = try? FileManager.default.attributesOfItem(atPath: localFilePath),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size >= 0 else {
            return nil
        }
        return size
    }
}

public struct PodcastShow: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var feedURL: String
    public var title: String
    public var author: String
    public var summary: String
    public var artworkURL: String?
    public var websiteURL: String?
    public var lastRefreshedAt: Date?
    public var episodes: [PodcastEpisode]
    public var preferredPlaybackRate: Double?
    public var isLocalFixture: Bool

    public init(
        id: String? = nil,
        feedURL: String,
        title: String,
        author: String = "",
        summary: String = "",
        artworkURL: String? = nil,
        websiteURL: String? = nil,
        lastRefreshedAt: Date? = nil,
        episodes: [PodcastEpisode] = [],
        preferredPlaybackRate: Double? = nil,
        isLocalFixture: Bool = false
    ) {
        let normalizedFeed = feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = id ?? Self.makeID(feedURL: normalizedFeed)
        self.feedURL = normalizedFeed
        self.title = title
        self.author = author
        self.summary = summary
        self.artworkURL = artworkURL
        self.websiteURL = websiteURL
        self.lastRefreshedAt = lastRefreshedAt
        self.episodes = episodes
        self.preferredPlaybackRate = preferredPlaybackRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.isLocalFixture = isLocalFixture
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        feedURL = try c.decode(String.self, forKey: .feedURL)
        title = try c.decode(String.self, forKey: .title)
        author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        artworkURL = try c.decodeIfPresent(String.self, forKey: .artworkURL)
        websiteURL = try c.decodeIfPresent(String.self, forKey: .websiteURL)
        lastRefreshedAt = try c.decodeIfPresent(Date.self, forKey: .lastRefreshedAt)
        episodes = try c.decodeIfPresent([PodcastEpisode].self, forKey: .episodes) ?? []
        let rawRate = try c.decodeIfPresent(Double.self, forKey: .preferredPlaybackRate)
        preferredPlaybackRate = rawRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        isLocalFixture = try c.decodeIfPresent(Bool.self, forKey: .isLocalFixture) ?? false
    }

    public static func makeID(feedURL: String) -> String {
        let lowered = feedURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Deterministic compact FNV-1a 64-bit hex ID so no extra crypto deps are needed.
        var hash: UInt64 = 14695981039346656037
        for byte in lowered.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "pod-%016llx", hash)
    }

    public var unplayedCount: Int {
        episodes.filter { !$0.isPlayed }.count
    }
}

public struct PodcastSearchResult: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let author: String
    public let feedURL: String
    public let artworkURL: String?
    public let genre: String?

    public init(
        id: String,
        title: String,
        author: String,
        feedURL: String,
        artworkURL: String? = nil,
        genre: String? = nil
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.feedURL = feedURL
        self.artworkURL = artworkURL
        self.genre = genre
    }
}

public struct CuratedPodcastStarter: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let author: String
    public let feedURL: String
    public let category: String

    public init(id: String, title: String, author: String, feedURL: String, category: String) {
        self.id = id
        self.title = title
        self.author = author
        self.feedURL = feedURL
        self.category = category
    }
}

public struct PodcastSummaryRecord: Codable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let author: String
    public let feedURL: String
    public let episodeCount: Int
    public let unplayedCount: Int

    public init(
        id: String,
        title: String,
        author: String,
        feedURL: String,
        episodeCount: Int,
        unplayedCount: Int
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.feedURL = feedURL
        self.episodeCount = episodeCount
        self.unplayedCount = unplayedCount
    }
}

public enum PodcastTimeFormatter {
    public static func formatDuration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else { return "" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    public static func formatDate(_ date: Date?) -> String {
        guard let date else { return "" }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    public static func formatFileSize(_ bytes: Int64?) -> String {
        guard let bytes, bytes >= 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
