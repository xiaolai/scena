import Foundation
import RatingsCore

public struct LibrarySeasonGroup: Identifiable, Sendable, Equatable {
    public let id: String
    public let seasonNumber: Int
    public let episodes: [LibraryVideoItem]

    public var totalCount: Int { episodes.count }
    public var watchedCount: Int { episodes.reduce(0) { $0 + ($1.isCompleted ? 1 : 0) } }
    public var unwatchedCount: Int { totalCount - watchedCount }
    public var nextUnwatchedEpisode: LibraryVideoItem? {
        episodes.first(where: { !$0.isCompleted })
    }
}

public struct LibraryTVShowGroup: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let originalTitle: String?
    public let yearRange: String?
    public let posterURL: URL?
    public let backdropURL: URL?
    public let genres: [String]
    public let overview: String?
    public let cast: [NFOCastMember]
    public let seasons: [LibrarySeasonGroup]
    public let totalEpisodes: Int
    public let watchedEpisodes: Int
    public let unwatchedEpisodes: Int
    public let preferredRating: LibraryRatingBadge?
    public let nextUpEpisode: LibraryVideoItem?
    public let representativeItem: LibraryVideoItem
    public let lastWatchedAt: Date?
    public let latestModifiedAt: Date

    public var isAllWatched: Bool {
        totalEpisodes > 0 && unwatchedEpisodes == 0
    }
}

/// Pure grouping engine delegating Movies, TV Shows (Show -> Season -> Episode),
/// and Audio bucketing to Rust core `library.group_items`.
public enum LibraryGrouping {
    private static func dispatchGrouping(_ items: [LibraryVideoItem]) -> [String: Any]? {
        guard let bridge = try? ScenaCoreBridge.requireShared() else { return nil }
        let iso = ISO8601DateFormatter()
        let payloadItems: [[String: Any]] = items.map { item in
            var row: [String: Any] = [
                "id": item.id,
                "path": item.url.path,
                "title": item.displayTitle,
                "mediaKind": item.mediaKind == .audio ? "audio" : "video",
                "parsedKind": item.parsedKind.rawValue,
                "isCompleted": item.isCompleted,
                "isInProgress": item.isInProgress
            ]
            if let showTitle = item.showTitle { row["showTitle"] = showTitle }
            if let showKey = item.showKey { row["showKey"] = showKey }
            if let year = item.year { row["year"] = year }
            if let season = item.season { row["season"] = season }
            if let episode = item.episode { row["episode"] = episode }
            if let tmdbID = item.tmdbID { row["tmdbId"] = tmdbID }
            if let imdbID = item.imdbID { row["imdbId"] = imdbID }
            if let lastWatched = item.lastWatchedAt { row["lastWatchedAt"] = iso.string(from: lastWatched) }
            row["modifiedAt"] = iso.string(from: item.modifiedAt)
            return row
        }
        return try? bridge.dispatch(op: "library.group_items", payload: ["items": payloadItems])
    }

    public static func movies(from items: [LibraryVideoItem]) -> [LibraryVideoItem] {
        guard !items.isEmpty else { return [] }
        guard let res = dispatchGrouping(items),
              let raw = res["movies"] as? [[String: Any]] else {
            return items.filter { $0.mediaKind == .video && $0.parsedKind != .episode }
        }
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return raw.compactMap { ($0["id"] as? String).flatMap { byID[$0] } }
    }

    public static func audio(from items: [LibraryVideoItem]) -> [LibraryVideoItem] {
        guard !items.isEmpty else { return [] }
        guard let res = dispatchGrouping(items),
              let raw = res["audio"] as? [[String: Any]] else {
            return items.filter { $0.mediaKind == .audio }
        }
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return raw.compactMap { ($0["id"] as? String).flatMap { byID[$0] } }
    }

    public static func tvShows(from items: [LibraryVideoItem]) -> [LibraryTVShowGroup] {
        guard !items.isEmpty else { return [] }
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard let res = dispatchGrouping(items),
              let rawShows = res["shows"] as? [[String: Any]] else {
            return []
        }
        return rawShows.compactMap { showRow -> LibraryTVShowGroup? in
            guard let key = showRow["id"] as? String,
                  let rawSeasons = showRow["seasons"] as? [[String: Any]] else {
                return nil
            }
            let seasons: [LibrarySeasonGroup] = rawSeasons.compactMap { seasonRow in
                guard let seasonID = seasonRow["id"] as? String,
                      let seasonNum = (seasonRow["seasonNumber"] as? NSNumber)?.intValue,
                      let rawEps = seasonRow["episodes"] as? [[String: Any]] else {
                    return nil
                }
                let eps = rawEps.compactMap { ($0["id"] as? String).flatMap { byID[$0] } }
                guard !eps.isEmpty else { return nil }
                return LibrarySeasonGroup(id: seasonID, seasonNumber: seasonNum, episodes: eps)
            }
            let orderedEpisodes = seasons.flatMap(\.episodes)
            guard !orderedEpisodes.isEmpty else { return nil }
            let nextUpID = showRow["nextUpEpisodeId"] as? String
            let nextUp = nextUpID.flatMap { byID[$0] }
            let total = (showRow["totalEpisodes"] as? NSNumber)?.intValue ?? orderedEpisodes.count
            let watched = (showRow["watchedEpisodes"] as? NSNumber)?.intValue ?? orderedEpisodes.filter(\.isCompleted).count
            let unwatched = (showRow["unwatchedEpisodes"] as? NSNumber)?.intValue ?? max(0, total - watched)
            let representative = orderedEpisodes.first(where: { $0.posterURL != nil })
                ?? orderedEpisodes.first(where: { $0.backdropURL != nil })
                ?? orderedEpisodes[0]
            let title = (showRow["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? representative.displayTitle
            let yearRange = showRow["yearRange"] as? String
            return LibraryTVShowGroup(
                id: key,
                title: title,
                originalTitle: orderedEpisodes.compactMap(\.originalTitle).first(where: { !$0.isEmpty }),
                yearRange: yearRange,
                posterURL: orderedEpisodes.compactMap(\.posterURL).first,
                backdropURL: orderedEpisodes.compactMap(\.backdropURL).first,
                genres: orderedEpisodes.first(where: { !$0.genres.isEmpty })?.genres ?? [],
                overview: orderedEpisodes.compactMap(\.overview).first(where: { !$0.isEmpty }),
                cast: orderedEpisodes.first(where: { !$0.cast.isEmpty })?.cast ?? [],
                seasons: seasons,
                totalEpisodes: total,
                watchedEpisodes: watched,
                unwatchedEpisodes: unwatched,
                preferredRating: orderedEpisodes.compactMap(\.preferredRating).first,
                nextUpEpisode: nextUp,
                representativeItem: representative,
                lastWatchedAt: orderedEpisodes.compactMap(\.lastWatchedAt).max(),
                latestModifiedAt: orderedEpisodes.map(\.modifiedAt).max() ?? .distantPast
            )
        }
    }

    public static func canonicalShowKey(for item: LibraryVideoItem) -> String {
        if let tmdbID = item.tmdbID {
            return "tv:tmdb:\(tmdbID)"
        }
        if let imdbID = item.imdbID {
            return "tv:imdb:\(imdbID.lowercased())"
        }
        if let showKey = item.showKey, !showKey.isEmpty {
            return showKey
        }
        let name = item.showTitle ?? item.displayTitle
        return MediaIdentityNormalizer.normalizedKey(kind: "tv", title: name, year: item.year)
    }
}
