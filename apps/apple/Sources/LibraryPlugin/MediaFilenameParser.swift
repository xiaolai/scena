import Foundation
import RatingsCore

public enum MediaItemKind: String, Codable, Sendable, Equatable {
    case movie
    case episode
    case audio
    case unknown
}

public struct ParsedMediaFilename: Sendable, Equatable {
    public let kind: MediaItemKind
    public let title: String
    public let year: Int?
    public let season: Int?
    public let episode: Int?
    public let episodeEnd: Int?
    public let episodeTitle: String?
    public let sourceTags: [String]

    public init(
        kind: MediaItemKind,
        title: String,
        year: Int? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        episodeEnd: Int? = nil,
        episodeTitle: String? = nil,
        sourceTags: [String] = []
    ) {
        self.kind = kind
        self.title = title
        self.year = year
        self.season = season
        self.episode = episode
        self.episodeEnd = episodeEnd
        self.episodeTitle = episodeTitle
        self.sourceTags = sourceTags
    }
}

/// Pure, deterministic filename parser backed exclusively by Rust `media.parse_filename`.
public enum MediaFilenameParser {
    public static let audioExtensions: Set<String> = [
        "mp3", "m4a", "flac", "wav", "aiff", "m4b", "caf", "alac", "aac", "ogg", "opus"
    ]

    public static func parse(
        fileURL: URL,
        currentYear: Int = Calendar(identifier: .gregorian).component(.year, from: Date())
    ) -> ParsedMediaFilename {
        let bridge = try! ScenaCoreBridge.requireShared()
        do {
            let res = try bridge.dispatch(
                op: "media.parse_filename",
                payload: ["path": fileURL.path, "currentYear": currentYear]
            )
            if let rawKind = res["kind"] as? String,
               let kind = MediaItemKind(rawValue: rawKind),
               let title = res["title"] as? String {
                return ParsedMediaFilename(
                    kind: kind,
                    title: title,
                    year: (res["year"] as? NSNumber)?.intValue,
                    season: (res["season"] as? NSNumber)?.intValue,
                    episode: (res["episode"] as? NSNumber)?.intValue,
                    episodeEnd: (res["episodeEnd"] as? NSNumber)?.intValue,
                    episodeTitle: res["episodeTitle"] as? String,
                    sourceTags: (res["sourceTags"] as? [String]) ?? []
                )
            }
        } catch {
            fputs("[MediaFilenameParser] media.parse_filename failed: \(error.localizedDescription)\n", stderr)
        }
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.pathExtension.lowercased()
        return ParsedMediaFilename(kind: audioExtensions.contains(ext) ? .audio : .unknown, title: stem)
    }
}
