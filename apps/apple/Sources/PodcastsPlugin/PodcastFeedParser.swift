import Foundation
import RatingsCore

public enum PodcastFeedError: Error, LocalizedError, Equatable, Sendable {
    case invalidFeedURL(String)
    case insecureScheme(String)
    case payloadTooLarge(Int)
    case forbiddenXMLDirective
    case malformedXML(String)
    case missingChannel

    public var errorDescription: String? {
        switch self {
        case .invalidFeedURL(let raw):
            return "Invalid podcast feed URL: '\(raw)'."
        case .insecureScheme(let raw):
            return "Podcast feeds and media URLs must use https:// ('\(raw)')."
        case .payloadTooLarge(let size):
            return "Podcast feed exceeds the 5 MB limit (\(size) bytes)."
        case .forbiddenXMLDirective:
            return "Podcast XML contains forbidden DOCTYPE or ENTITY declarations."
        case .malformedXML(let detail):
            return "Failed to parse podcast XML: \(detail)."
        case .missingChannel:
            return "Podcast RSS feed is missing a <channel> element."
        }
    }
}

public enum PodcastFeedParser {
    public static let maxFeedBytes = 5 * 1024 * 1024

    /// Validates an HTTPS feed URL (rejects `http://`, `file://`, and empty hosts).
    public static func validatedHTTPSURL(_ raw: String) -> URL? {
        validatedFeedURL(raw, allowHTTP: false)
    }

    /// Validates a podcast feed URL, optionally allowing unencrypted `http://` when the user opts in.
    public static func validatedFeedURL(_ raw: String, allowHTTP: Bool) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || (allowHTTP && scheme == "http"),
              let host = components.host,
              !host.isEmpty,
              let url = components.url else {
            return nil
        }
        return url
    }

    /// Parses RSS 2.0 + `itunes:*` podcast feed XML with strict XXE protection and a 5 MB cap.
    /// Production feeds enforce HTTPS-only enclosure/artwork URLs unless `allowHTTP` is opted in;
    /// local fixture loading explicitly opts into `allowLocalFileURLs: true` for deterministic offline testing.
    public static func parse(
        data: Data,
        feedURL: String,
        allowLocalFileURLs: Bool = false,
        allowHTTP: Bool = false
    ) throws -> PodcastShow {
        guard data.count <= maxFeedBytes else {
            throw PodcastFeedError.payloadTooLarge(data.count)
        }
        let bridge = try ScenaCoreBridge.requireShared()
        let res: [String: Any]
        do {
            res = try bridge.dispatch(
                op: "podcast.parse_feed",
                payload: [
                    "dataBase64": data.base64EncodedString(),
                    "feedURL": feedURL,
                    "allowLocalFileURLs": allowLocalFileURLs,
                    "allowHttpFeeds": allowHTTP
                ]
            )
        } catch let err as ScenaCoreError {
            switch err.code {
            case "payloadTooLarge":
                throw PodcastFeedError.payloadTooLarge(data.count)
            case "invalidFeedURL":
                throw PodcastFeedError.invalidFeedURL(feedURL)
            case "insecureScheme":
                throw PodcastFeedError.insecureScheme(feedURL)
            case "forbiddenXMLDirective":
                throw PodcastFeedError.forbiddenXMLDirective
            case "missingChannel":
                throw PodcastFeedError.missingChannel
            default:
                throw PodcastFeedError.malformedXML(err.message)
            }
        }
        guard let id = res["id"] as? String,
              let resolvedFeedURL = res["feedURL"] as? String,
              let title = res["title"] as? String,
              let rawEpisodes = res["episodes"] as? [[String: Any]] else {
            throw PodcastFeedError.malformedXML("Core returned invalid podcast show JSON.")
        }
        let episodes: [PodcastEpisode] = rawEpisodes.compactMap { ep in
            guard let epID = ep["id"] as? String,
                  let showID = ep["showID"] as? String,
                  let guid = ep["guid"] as? String,
                  let epTitle = ep["title"] as? String,
                  let audioURL = ep["audioURL"] as? String else {
                return nil
            }
            let pubDate = (ep["pubDateEpoch"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            let duration = (ep["duration"] as? NSNumber)?.doubleValue
            let rawChapters = ep["chapters"] as? [[String: Any]]
            let parsedChapters: [PodcastChapter]? = rawChapters?.compactMap { ch in
                guard let start = ch["start"] as? String,
                      let chTitle = ch["title"] as? String else {
                    return nil
                }
                return PodcastChapter(
                    start: start,
                    startSeconds: (ch["startSeconds"] as? NSNumber)?.doubleValue,
                    title: chTitle,
                    href: ch["href"] as? String,
                    image: ch["image"] as? String
                )
            }
            return PodcastEpisode(
                id: epID,
                showID: showID,
                guid: guid,
                title: epTitle,
                summary: (ep["summary"] as? String) ?? "",
                pubDate: pubDate,
                duration: duration,
                audioURL: audioURL,
                artworkURL: ep["artworkURL"] as? String,
                showNotes: ep["showNotes"] as? String,
                linkURL: ep["linkURL"] as? String,
                chapters: (parsedChapters?.isEmpty == false) ? parsedChapters : nil,
                chaptersURL: ep["chaptersURL"] as? String,
                chaptersType: ep["chaptersType"] as? String
            )
        }
        return PodcastShow(
            id: id,
            feedURL: resolvedFeedURL,
            title: title,
            author: (res["author"] as? String) ?? "",
            summary: (res["summary"] as? String) ?? "",
            artworkURL: res["artworkURL"] as? String,
            websiteURL: res["websiteURL"] as? String,
            lastRefreshedAt: Date(),
            episodes: episodes
        )
    }

    /// Explicit local fixture loader permitting `file://` URLs strictly for offline tests and previews.
    public static func parseLocalFixture(fileURL: URL) throws -> PodcastShow {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard size <= maxFeedBytes else {
            throw PodcastFeedError.payloadTooLarge(size)
        }
        let data = try Data(contentsOf: fileURL)
        return try parse(data: data, feedURL: fileURL.absoluteString, allowLocalFileURLs: true)
    }
}
