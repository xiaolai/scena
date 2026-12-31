import Foundation
import RatingsCore

public enum NFORootKind: String, Codable, Sendable, Equatable {
    case movie
    case tvshow
    case episodedetails
}

public struct NFORatingEntry: Codable, Sendable, Equatable {
    public let source: String
    public let value: Double
    public let votes: Int?
    public let isDefault: Bool

    public init(source: String, value: Double, votes: Int? = nil, isDefault: Bool = false) {
        self.source = source
        self.value = value
        self.votes = votes
        self.isDefault = isDefault
    }
}

public struct NFOCastMember: Codable, Sendable, Equatable {
    public let name: String
    public let role: String?

    public init(name: String, role: String? = nil) {
        self.name = name
        self.role = role
    }
}

public struct NFOMetadata: Codable, Sendable, Equatable {
    public let rootKind: NFORootKind
    public let title: String?
    public let originalTitle: String?
    public let year: Int?
    public let plot: String?
    public let legacyRating: Double?
    public let ratings: [NFORatingEntry]
    public let imdbID: String?
    public let tmdbID: Int?
    public let doubanID: String?
    public let genres: [String]
    public let cast: [NFOCastMember]
    public let season: Int?
    public let episode: Int?
    public let runtimeMinutes: Int?
    public let thumbURLs: [URL]
    public let fanartURLs: [URL]

    public func mergingShowDefaults(from show: NFOMetadata) -> NFOMetadata {
        NFOMetadata(
            rootKind: rootKind,
            title: title ?? show.title,
            originalTitle: originalTitle ?? show.originalTitle,
            year: year ?? show.year,
            plot: plot ?? show.plot,
            legacyRating: legacyRating ?? show.legacyRating,
            ratings: ratings.isEmpty ? show.ratings : ratings,
            imdbID: imdbID ?? show.imdbID,
            tmdbID: tmdbID ?? show.tmdbID,
            doubanID: doubanID ?? show.doubanID,
            genres: genres.isEmpty ? show.genres : genres,
            cast: cast.isEmpty ? show.cast : cast,
            season: season,
            episode: episode,
            runtimeMinutes: runtimeMinutes ?? show.runtimeMinutes,
            thumbURLs: thumbURLs.isEmpty ? show.thumbURLs : thumbURLs,
            fanartURLs: fanartURLs.isEmpty ? show.fanartURLs : fanartURLs
        )
    }
}

public enum NFOParserError: Error, LocalizedError, Equatable, Sendable {
    case payloadTooLarge(Int)
    case forbiddenXMLDirective
    case malformedXML(String)
    case unsupportedRoot(String)

    public var errorDescription: String? {
        switch self {
        case .payloadTooLarge(let count):
            return "NFO file exceeds the 2 MB safety limit (\(count) bytes)."
        case .forbiddenXMLDirective:
            return "NFO XML contains forbidden DOCTYPE or ENTITY declarations."
        case .malformedXML(let detail):
            return "Failed to parse NFO XML: \(detail)."
        case .unsupportedRoot(let root):
            return "Unsupported NFO root element: <\(root)>."
        }
    }
}

/// XXE-hardened Kodi/Emby `.nfo` XML parser supporting `<movie>`, `<tvshow>`, and `<episodedetails>`.
public enum NFOMetadataParser {
    public static let maxNFOBytes = 2 * 1024 * 1024
    public static let maxCastCount = 30

    public static func parse(data: Data) throws -> NFOMetadata {
        guard data.count <= maxNFOBytes else {
            throw NFOParserError.payloadTooLarge(data.count)
        }
        let bridge = try ScenaCoreBridge.requireShared()
        let res: [String: Any]
        do {
            res = try bridge.dispatch(
                op: "media.parse_nfo",
                payload: ["dataBase64": data.base64EncodedString()]
            )
        } catch let err as ScenaCoreError {
            switch err.code {
            case "payloadTooLarge":
                throw NFOParserError.payloadTooLarge(data.count)
            case "forbiddenXMLDirective":
                throw NFOParserError.forbiddenXMLDirective
            case "unsupportedRoot":
                throw NFOParserError.unsupportedRoot(extractTagName(from: err.message) ?? "none")
            default:
                throw NFOParserError.malformedXML(err.message)
            }
        }
        let jsonData = try JSONSerialization.data(withJSONObject: res, options: [])
        do {
            return try JSONDecoder().decode(NFOMetadata.self, from: jsonData)
        } catch {
            throw NFOParserError.malformedXML(error.localizedDescription)
        }
    }

    private static func extractTagName(from message: String) -> String? {
        guard let open = message.firstIndex(of: "<"),
              let close = message[message.index(after: open)...].firstIndex(of: ">") else {
            return nil
        }
        return String(message[message.index(after: open)..<close])
    }

    public static func parseFile(at fileURL: URL, libraryRoot: URL) throws -> NFOMetadata? {
        guard let safeURL = SidecarArtworkResolver.canonicalContainedFile(fileURL, inside: libraryRoot) else {
            return nil
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: safeURL.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard size <= maxNFOBytes else {
            throw NFOParserError.payloadTooLarge(size)
        }
        let data = try Data(contentsOf: safeURL)
        return try parse(data: data)
    }

    /// Looks up `.nfo` metadata following Kodi/Emby precedence, strictly contained inside `libraryRoot`.
    /// Returns both optional episode/movie metadata and optional show-level `tvshow.nfo` metadata.
    public static func lookupNFO(
        for mediaURL: URL,
        kind: MediaItemKind,
        libraryRoot: URL
    ) -> (item: NFOMetadata?, show: NFOMetadata?) {
        let dir = mediaURL.deletingLastPathComponent()
        let stem = mediaURL.deletingPathExtension().lastPathComponent
        let stemNFO = dir.appendingPathComponent("\(stem).nfo")
        let itemDirect = (try? parseFile(at: stemNFO, libraryRoot: libraryRoot)) ?? nil

        switch kind {
        case .movie:
            if let itemDirect { return (itemDirect, nil) }
            let movieNFO = dir.appendingPathComponent("movie.nfo")
            let fallback = (try? parseFile(at: movieNFO, libraryRoot: libraryRoot)) ?? nil
            return (fallback, nil)

        case .episode:
            let sameDirShow = (try? parseFile(at: dir.appendingPathComponent("tvshow.nfo"), libraryRoot: libraryRoot)) ?? nil
            let parentDir = dir.deletingLastPathComponent()
            let parentShow = sameDirShow ?? ((try? parseFile(at: parentDir.appendingPathComponent("tvshow.nfo"), libraryRoot: libraryRoot)) ?? nil)
            return (itemDirect, parentShow)

        case .audio, .unknown:
            return (itemDirect, nil)
        }
    }
}
