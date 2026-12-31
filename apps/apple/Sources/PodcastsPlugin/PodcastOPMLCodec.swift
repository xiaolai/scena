import Foundation
import RatingsCore

public struct OPMLSubscription: Sendable, Equatable {
    public let title: String
    public let feedURL: String
    public let websiteURL: String?

    public init(title: String, feedURL: String, websiteURL: String? = nil) {
        self.title = title
        self.feedURL = feedURL
        self.websiteURL = websiteURL
    }
}

public enum PodcastOPMLCodec {
    public static let maxOPMLBytes = 5 * 1024 * 1024

    public static func importSubscriptions(from data: Data) throws -> [OPMLSubscription] {
        guard data.count <= maxOPMLBytes else {
            throw PodcastFeedError.payloadTooLarge(data.count)
        }
        let bridge = try ScenaCoreBridge.requireShared()
        let res: [String: Any]
        do {
            res = try bridge.dispatch(
                op: "podcast.parse_opml",
                payload: ["dataBase64": data.base64EncodedString()]
            )
        } catch let err as ScenaCoreError {
            switch err.code {
            case "payloadTooLarge":
                throw PodcastFeedError.payloadTooLarge(data.count)
            case "forbiddenXMLDirective":
                throw PodcastFeedError.forbiddenXMLDirective
            default:
                throw PodcastFeedError.malformedXML(err.message)
            }
        }
        guard let rawSubs = res["subscriptions"] as? [[String: Any]] else {
            throw PodcastFeedError.malformedXML("Core returned invalid OPML JSON.")
        }
        return rawSubs.compactMap { entry in
            guard let title = entry["title"] as? String,
                  let feedURL = entry["feedURL"] as? String else {
                return nil
            }
            return OPMLSubscription(
                title: title,
                feedURL: feedURL,
                websiteURL: entry["websiteURL"] as? String
            )
        }
    }

    public static func importSubscriptions(from fileURL: URL) throws -> [OPMLSubscription] {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard size <= maxOPMLBytes else {
            throw PodcastFeedError.payloadTooLarge(size)
        }
        let data = try Data(contentsOf: fileURL)
        return try importSubscriptions(from: data)
    }

    public static func exportOPML(shows: [PodcastShow], title: String = "Scena Podcasts") -> String {
        var lines: [String] = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<opml version=\"2.0\">",
            "  <head>",
            "    <title>\(escapeXML(title))</title>",
            "  </head>",
            "  <body>"
        ]
        for show in shows {
            guard let feed = PodcastFeedParser.validatedHTTPSURL(show.feedURL)?.absoluteString else {
                continue
            }
            let escapedTitle = escapeXML(show.title)
            let escapedFeed = escapeXML(feed)
            var attrs = "type=\"rss\" text=\"\(escapedTitle)\" title=\"\(escapedTitle)\" xmlUrl=\"\(escapedFeed)\""
            if let site = show.websiteURL,
               let validSite = PodcastFeedParser.validatedHTTPSURL(site)?.absoluteString {
                attrs += " htmlUrl=\"\(escapeXML(validSite))\""
            }
            lines.append("    <outline \(attrs) />")
        }
        lines.append("  </body>")
        lines.append("</opml>")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func escapeXML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
