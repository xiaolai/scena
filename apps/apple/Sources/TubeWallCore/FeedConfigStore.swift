import Foundation
import RatingsCore

/// Delivery strategy for a scheduled TubeWall feed bucket.
public enum FeedDeliveryMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case offlineNightly
    case streamLive

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .offlineNightly: return "Offline Nightly"
        case .streamLive: return "Stream Live"
        }
    }
}

/// Generic feed or keyword bucket configuration (zero site-specific names).
public struct FeedItemConfig: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var name: String
    public var queryOrURL: String
    public var tags: [String]
    public var dailyCount: Int
    public var maxHeight: Int
    public var deliveryMode: FeedDeliveryMode
    public var keepDays: Int
    public var enabled: Bool
    public var lastFetchedAt: String?
    public var lastStatus: String?
    public var downloadedCount: Int?

    public init(
        id: UUID = UUID(),
        name: String,
        queryOrURL: String,
        tags: [String] = [],
        dailyCount: Int = 9,
        maxHeight: Int = 1080,
        deliveryMode: FeedDeliveryMode = .offlineNightly,
        keepDays: Int = 7,
        enabled: Bool = true,
        lastFetchedAt: String? = nil,
        lastStatus: String? = nil,
        downloadedCount: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.queryOrURL = queryOrURL
        self.tags = tags
        self.dailyCount = (dailyCount >= 16) ? 16 : 9
        self.maxHeight = (maxHeight <= 720) ? 720 : 1080
        self.deliveryMode = deliveryMode
        self.keepDays = max(1, keepDays)
        self.enabled = enabled
        self.lastFetchedAt = lastFetchedAt
        self.lastStatus = lastStatus
        self.downloadedCount = downloadedCount
    }
}

/// Root document persisted at `~/Library/Application Support/Scena/tubewall-feeds.json`.
public struct TubeWallFeedsDocument: Codable, Sendable, Equatable {
    public var version: Int
    public var feeds: [FeedItemConfig]
    public var scheduleHour: Int
    public var scheduleMinute: Int
    public var scheduleEnabled: Bool
    public var boostSimilarToFavorites: Bool
    public var trimWindowSeconds: Int

    public init(
        version: Int = 1,
        feeds: [FeedItemConfig] = [],
        scheduleHour: Int = 3,
        scheduleMinute: Int = 0,
        scheduleEnabled: Bool = false,
        boostSimilarToFavorites: Bool = true,
        trimWindowSeconds: Int = 30
    ) {
        self.version = version
        self.feeds = feeds
        self.scheduleHour = max(0, min(23, scheduleHour))
        self.scheduleMinute = max(0, min(59, scheduleMinute))
        self.scheduleEnabled = scheduleEnabled
        self.boostSimilarToFavorites = boostSimilarToFavorites
        self.trimWindowSeconds = (trimWindowSeconds >= 60) ? 60 : 30
    }
}

/// Optional external provider template discovered from `FeedProviders/*.json`.
public struct ExternalFeedProviderSpec: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let summary: String
    public let queryTemplate: String
    public let defaultCount: Int?
    public let defaultMaxHeight: Int?

    public init(
        id: String,
        name: String,
        summary: String,
        queryTemplate: String,
        defaultCount: Int? = nil,
        defaultMaxHeight: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.queryTemplate = queryTemplate
        self.defaultCount = defaultCount
        self.defaultMaxHeight = defaultMaxHeight
    }
}

/// Pure Foundation persistence store for TubeWall feeds and external provider templates.
public final class FeedConfigStore: Sendable {
    public let fileURL: URL
    public let providersDirectory: URL

    public static func defaultSupportDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["SCENA_SUPPORT_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("Scena", isDirectory: true)
    }

    public init(supportDirectory: URL = FeedConfigStore.defaultSupportDirectory()) {
        self.fileURL = supportDirectory.appendingPathComponent("tubewall-feeds.json")
        self.providersDirectory = supportDirectory.appendingPathComponent("FeedProviders", isDirectory: true)
    }

    public func load() -> TubeWallFeedsDocument {
        let bridge = try! ScenaCoreBridge.requireShared()
        guard let res = try? bridge.dispatch(op: "wall.feeds_load", payload: ["filePath": fileURL.path]),
              (res["exists"] as? Bool) == true,
              (res["corrupt"] as? Bool) != true,
              let docDict = res["document"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: docDict, options: []),
              let doc = try? JSONDecoder().decode(TubeWallFeedsDocument.self, from: data) else {
            return TubeWallFeedsDocument()
        }
        return doc
    }

    public func save(_ document: TubeWallFeedsDocument) throws {
        let bridge = try ScenaCoreBridge.requireShared()
        let data = try JSONEncoder().encode(document)
        guard let docDict = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw CocoaError(.fileWriteUnknown)
        }
        _ = try bridge.dispatch(
            op: "wall.feeds_save",
            payload: ["filePath": fileURL.path, "document": docDict, "dialect": "macos"]
        )
    }

    public func pruneOldFiles(
        in directory: URL,
        keepDays: Int,
        nowEpoch: Int64? = nil,
        dryRun: Bool = false,
        protectedPaths: [String] = []
    ) -> (deleted: [String], keptCount: Int, reclaimedBytes: Int64) {
        let bridge = try! ScenaCoreBridge.requireShared()
        var payload: [String: Any] = [
            "directory": directory.path,
            "keepDays": max(1, keepDays),
            "dryRun": dryRun,
            "protectedPaths": protectedPaths
        ]
        if let nowEpoch { payload["nowEpoch"] = NSNumber(value: nowEpoch) }
        guard let res = try? bridge.dispatch(op: "wall.feed_prune_old", payload: payload) else {
            return ([], 0, 0)
        }
        let deleted = (res["deleted"] as? [String]) ?? (res["plannedDelete"] as? [String]) ?? []
        let kept = (res["keptCount"] as? NSNumber)?.intValue ?? 0
        let reclaimed = (res["reclaimedBytes"] as? NSNumber)?.int64Value ?? 0
        return (deleted, kept, reclaimed)
    }

    @discardableResult
    public func recordFeedRun(
        feedID: UUID,
        lastStatus: String,
        downloadedCount: Int,
        lastFetchedAt: String? = nil
    ) -> Bool {
        let bridge = try! ScenaCoreBridge.requireShared()
        var payload: [String: Any] = [
            "filePath": fileURL.path,
            "feedId": feedID.uuidString,
            "lastStatus": lastStatus,
            "downloadedCount": max(0, downloadedCount),
            "dialect": "macos"
        ]
        if let lastFetchedAt { payload["lastFetchedAt"] = lastFetchedAt }
        guard let res = try? bridge.dispatch(op: "wall.feed_record_run", payload: payload) else {
            return false
        }
        return (res["updated"] as? Bool) == true
    }

    public func discoverExternalProviders() -> [ExternalFeedProviderSpec] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: providersDirectory.path),
              let urls = try? fm.contentsOfDirectory(
                at: providersDirectory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        return urls
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? JSONDecoder().decode(ExternalFeedProviderSpec.self, from: data)
            }
    }
}

/// Validation errors raised when a TubeWall feed query/URL is unsafe or empty.
public enum FeedValidationError: Error, LocalizedError, Equatable, Sendable {
    case emptyQuery
    case flagLikeQuery(String)

    public var errorDescription: String? {
        switch self {
        case .emptyQuery:
            return "Feed query or URL cannot be empty."
        case .flagLikeQuery(let raw):
            return "Feed query or URL '\(raw)' cannot start with '-'."
        }
    }
}

/// Generates clean macOS `launchd` plist XML for scheduled offline `yt-dlp` feeds.
public enum LaunchdPlistGenerator {
    public static let defaultLabel = "com.scenaplayer.tubewall.feeds"

    public static func defaultPlistURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(defaultLabel).plist")
    }

    public static func validateQueryOrURL(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw FeedValidationError.emptyQuery
        }
        guard !trimmed.hasPrefix("-") else {
            throw FeedValidationError.flagLikeQuery(trimmed)
        }
        return trimmed
    }

    public static func ytDlpArguments(for feed: FeedItemConfig, outputDirectoryPath: String) throws -> [String] {
        let validated = try validateQueryOrURL(feed.queryOrURL)
        var effectiveQuery = validated
        var effectiveCount = feed.dailyCount
        if let regex = try? NSRegularExpression(pattern: #"^ytsearch(\d+):(.*)$"#, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: validated, range: NSRange(validated.startIndex..., in: validated)),
           let countRange = Range(match.range(at: 1), in: validated),
           let restRange = Range(match.range(at: 2), in: validated),
           let parsedCount = Int(validated[countRange]) {
            effectiveCount = parsedCount
            effectiveQuery = String(validated[restRange])
        }
        let bridge = try ScenaCoreBridge.requireShared()
        let res = try bridge.dispatch(
            op: "wall.feed_build_args",
            payload: [
                "queryOrURL": effectiveQuery,
                "outputDir": outputDirectoryPath,
                "maxHeight": feed.maxHeight,
                "dailyCount": effectiveCount,
                "feedId": feed.id.uuidString
            ]
        )
        guard let args = res["args"] as? [String], !args.isEmpty else {
            throw FeedValidationError.emptyQuery
        }
        return args
    }

    public static func generatePlistXML(
        label: String = defaultLabel,
        document: TubeWallFeedsDocument,
        feedsConfigPath: String,
        outputDirectoryPath: String,
        ytDlpExecutablePath: String = "/opt/homebrew/bin/yt-dlp",
        scriptPath: String? = nil
    ) -> String {
        let args: [String]
        if let scriptPath, !scriptPath.isEmpty {
            args = [scriptPath, "--config", feedsConfigPath, "--output", outputDirectoryPath, "--yt-dlp", ytDlpExecutablePath]
        } else {
            let shellLoop = """
            yt="$1"; out="$2"; shift 2
            mkdir -p "$out"
            while [ "$#" -ge 3 ]; do
              count="$1"; height="$2"; query="$3"; shift 3
              "$yt" --no-overwrites --write-info-json --max-downloads "$count" -P "$out" -f "bv*[height<=${height}]+ba/b[height<=${height}]/b" -- "$query"
            done
            """
            var built = ["/bin/sh", "-c", shellLoop, "tubewall-feeds", ytDlpExecutablePath, outputDirectoryPath]
            for feed in document.feeds where feed.enabled && feed.deliveryMode == .offlineNightly {
                guard let validated = try? validateQueryOrURL(feed.queryOrURL) else {
                    continue
                }
                built.append(String(feed.dailyCount))
                built.append(String(feed.maxHeight))
                built.append(validated)
            }
            args = built
        }

        let argLines = args.map { "        <string>\(xmlEscape($0))</string>" }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(xmlEscape(label))</string>
            <key>ProgramArguments</key>
            <array>
        \(argLines)
            </array>
            <key>StartCalendarInterval</key>
            <dict>
                <key>Hour</key>
                <integer>\(document.scheduleHour)</integer>
                <key>Minute</key>
                <integer>\(document.scheduleMinute)</integer>
            </dict>
            <key>RunAtLoad</key>
            <false/>
            <key>StandardOutPath</key>
            <string>\(xmlEscape(outputDirectoryPath))/feeds.out.log</string>
            <key>StandardErrorPath</key>
            <string>\(xmlEscape(outputDirectoryPath))/feeds.err.log</string>
        </dict>
        </plist>
        """
    }

    private static func xmlEscape(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
