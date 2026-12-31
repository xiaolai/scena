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
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let url = components.url else {
            return nil
        }
        return url
    }

    /// Parses RSS 2.0 + `itunes:*` podcast feed XML with strict XXE protection and a 5 MB cap.
    /// Production feeds enforce HTTPS-only enclosure/artwork URLs; local fixture loading explicitly
    /// opts into `allowLocalFileURLs: true` for deterministic offline testing.
    public static func parse(
        data: Data,
        feedURL: String,
        allowLocalFileURLs: Bool = false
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
                    "allowLocalFileURLs": allowLocalFileURLs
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
                linkURL: ep["linkURL"] as? String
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

    private static let dateFormatterLock = NSLock()
    private static let rfc2822Formatters: [DateFormatter] = {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEE, d MMM yyyy HH:mm:ss zzz",
            "dd MMM yyyy HH:mm:ss Z",
            "yyyy-MM-dd'T'HH:mm:ssZ",
            "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        ]
        return formats.map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            return formatter
        }
    }()
    private nonisolated(unsafe) static let isoFractionalFormatter: ISO8601DateFormatter = {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso
    }()
    private nonisolated(unsafe) static let isoBasicFormatter: ISO8601DateFormatter = {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        return iso
    }()

    public static func parseDuration(_ raw: String?) -> Double? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if let direct = Double(trimmed), direct.isFinite, direct >= 0 {
            return direct
        }
        let parts = trimmed.split(separator: ":").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard !parts.isEmpty, parts.count <= 3, parts.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            return nil
        }
        switch parts.count {
        case 1:
            return parts[0]
        case 2:
            return parts[0] * 60 + parts[1]
        case 3:
            return parts[0] * 3600 + parts[1] * 60 + parts[2]
        default:
            return nil
        }
    }

    public static func parseRFC2822Date(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        for formatter in rfc2822Formatters {
            if let date = formatter.date(from: trimmed) {
                return date
            }
        }
        if let date = isoFractionalFormatter.date(from: trimmed) { return date }
        return isoBasicFormatter.date(from: trimmed)
    }

    private static let scriptStyleRegex = try? NSRegularExpression(
        pattern: "<(script|style)\\b[^>]*>[\\s\\S]*?</\\1>",
        options: [.caseInsensitive]
    )
    private static let breakTagRegex = try? NSRegularExpression(
        pattern: "<br\\s*/?>|</(?:p|div|li|h[1-6]|tr)>",
        options: [.caseInsensitive]
    )
    private static let listItemTagRegex = try? NSRegularExpression(
        pattern: "<li\\b[^>]*>",
        options: [.caseInsensitive]
    )
    private static let htmlTagRegex = try? NSRegularExpression(pattern: "<[^>]+>", options: [])
    private static let numericEntityRegex = try? NSRegularExpression(pattern: "&#(x?[0-9A-Fa-f]+);", options: [])
    private static let whitespaceRegex = try? NSRegularExpression(pattern: "\\s+", options: [])

    public static func stripHTML(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var output = removeScriptsAndTags(raw, preserveBreaks: false)
        output = decodeHTMLEntities(output)
        if let wsRegex = whitespaceRegex {
            output = wsRegex.stringByReplacingMatches(
                in: output,
                range: NSRange(output.startIndex..., in: output),
                withTemplate: " "
            )
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func stripHTMLPreservingParagraphs(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var output = removeScriptsAndTags(raw, preserveBreaks: true)
        output = decodeHTMLEntities(output)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = output.components(separatedBy: "\n").map { line -> String in
            let collapsed = line.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
            return collapsed.trimmingCharacters(in: .whitespaces)
        }
        var result: [String] = []
        var emptyStreak = 0
        for line in lines {
            if line.isEmpty {
                emptyStreak += 1
                if !result.isEmpty && emptyStreak <= 1 {
                    result.append("")
                }
            } else {
                emptyStreak = 0
                result.append(line)
            }
        }
        return result.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func removeScriptsAndTags(_ raw: String, preserveBreaks: Bool) -> String {
        var output = raw
        if let scriptStyleRegex {
            output = scriptStyleRegex.stringByReplacingMatches(
                in: output,
                range: NSRange(output.startIndex..., in: output),
                withTemplate: ""
            )
        }
        if preserveBreaks {
            if let listItemTagRegex {
                output = listItemTagRegex.stringByReplacingMatches(
                    in: output,
                    range: NSRange(output.startIndex..., in: output),
                    withTemplate: "• "
                )
            }
            if let breakTagRegex {
                output = breakTagRegex.stringByReplacingMatches(
                    in: output,
                    range: NSRange(output.startIndex..., in: output),
                    withTemplate: "\n"
                )
            }
        }
        if let htmlTagRegex {
            output = htmlTagRegex.stringByReplacingMatches(
                in: output,
                range: NSRange(output.startIndex..., in: output),
                withTemplate: preserveBreaks ? "" : " "
            )
        }
        return output
    }

    private static func decodeHTMLEntities(_ raw: String) -> String {
        var output = raw
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
        if let numericEntityRegex {
            let matches = numericEntityRegex.matches(in: output, range: NSRange(output.startIndex..., in: output)).reversed()
            for match in matches {
                guard let fullRange = Range(match.range, in: output),
                      let codeRange = Range(match.range(at: 1), in: output) else { continue }
                let token = String(output[codeRange])
                let scalarValue: UInt32?
                if token.lowercased().hasPrefix("x") {
                    scalarValue = UInt32(token.dropFirst(), radix: 16)
                } else {
                    scalarValue = UInt32(token, radix: 10)
                }
                if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
                    output.replaceSubrange(fullRange, with: String(Character(scalar)))
                }
            }
        }
        return output.replacingOccurrences(of: "&amp;", with: "&")
    }
}
