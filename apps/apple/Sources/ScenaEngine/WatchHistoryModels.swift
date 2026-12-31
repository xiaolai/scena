import CryptoKit
import Foundation
import RatingsCore

public enum WatchSourceKind: String, Codable, Sendable, CaseIterable {
    case local
    case url
    case tubeWall
    case webChannel
}

public struct WatchHistoryEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let sourcePluginID: String
    public let sourceKind: WatchSourceKind
    public var title: String
    public var subtitle: String?
    public var resumeTarget: String
    public var artworkPathOrURL: String?
    public var coverAspect: String?
    public var coverProvenance: String?
    public var positionSeconds: Double?
    public var durationSeconds: Double?
    public var lastWatchedAt: Date
    public var playCount: Int
    public var isCompleted: Bool

    public init(
        id: String,
        sourcePluginID: String,
        sourceKind: WatchSourceKind,
        title: String,
        subtitle: String? = nil,
        resumeTarget: String,
        artworkPathOrURL: String? = nil,
        coverAspect: String? = nil,
        coverProvenance: String? = nil,
        positionSeconds: Double? = nil,
        durationSeconds: Double? = nil,
        lastWatchedAt: Date = Date(),
        playCount: Int = 1,
        isCompleted: Bool = false
    ) {
        self.id = id
        self.sourcePluginID = sourcePluginID
        self.sourceKind = sourceKind
        self.title = title
        self.subtitle = subtitle
        self.resumeTarget = resumeTarget
        self.artworkPathOrURL = artworkPathOrURL
        self.coverAspect = coverAspect
        self.coverProvenance = coverProvenance
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.lastWatchedAt = lastWatchedAt
        self.playCount = max(1, playCount)
        self.isCompleted = isCompleted
    }

    public var progress: Double? {
        guard let pos = positionSeconds, let dur = durationSeconds,
              pos.isFinite, dur.isFinite, dur > 0 else {
            return nil
        }
        return max(0, min(1, pos / dur))
    }

    public var isLocalFile: Bool {
        if id.hasPrefix("file:") { return true }
        switch sourceKind {
        case .local:
            return true
        case .tubeWall:
            return resumeTarget.hasPrefix("/")
        case .url, .webChannel:
            return false
        }
    }

    public var sourceBadgeLabel: String {
        switch sourceKind {
        case .local:
            return "Local"
        case .url:
            return "Stream"
        case .tubeWall:
            return "Wall"
        case .webChannel:
            if let subtitle, !subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let tail = subtitle.components(separatedBy: " · ").last?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !tail.isEmpty {
                    return tail
                }
                return subtitle
            }
            if sourcePluginID.lowercased().contains("netflix") { return "Netflix" }
            if sourcePluginID.lowercased().contains("prime") { return "Prime" }
            return sourcePluginID.split(separator: ".").last.map { String($0).capitalized } ?? "Channel"
        }
    }

    public var remoteArtworkURL: URL? {
        guard let raw = artworkPathOrURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty else {
            return nil
        }
        return components.url
    }

    public var localThumbnailFilename: String? {
        guard let raw = artworkPathOrURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.contains("/"),
              !raw.contains("\\"),
              !raw.contains(".."),
              !raw.lowercased().hasPrefix("http://"),
              !raw.lowercased().hasPrefix("https://") else {
            return nil
        }
        return raw
    }
}

public struct WatchHistoryDocument: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var isHistoryPaused: Bool
    public var hiddenFolderPaths: [String]
    public var entries: [WatchHistoryEntry]

    public init(
        schemaVersion: Int = 1,
        isHistoryPaused: Bool = false,
        hiddenFolderPaths: [String] = [],
        entries: [WatchHistoryEntry] = []
    ) {
        self.schemaVersion = schemaVersion
        self.isHistoryPaused = isHistoryPaused
        self.hiddenFolderPaths = hiddenFolderPaths
        self.entries = entries
    }
}

public extension WatchHistoryStore {
    private static let trackingQueryKeys: Set<String> = [
        "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content",
        "fbclid", "gclid", "mc_cid", "mc_eid", "ref", "ref_"
    ]

    static func canonicalizePath(_ rawPath: String) -> String {
        let bridge = try! ScenaCoreBridge.requireShared()
        guard let res = try? bridge.dispatch(
            op: "watch_history.canonical_entry_id",
            payload: ["kind": "local", "path": rawPath]
        ),
        let canonical = res["canonicalPath"] as? String else {
            fatalError("watch_history.canonical_entry_id failed in Rust core for path '\(rawPath)'")
        }
        return canonical
    }

    static func isPath(_ candidatePath: String, insideFolder folderPath: String) -> Bool {
        guard let bridge = try? ScenaCoreBridge.requireShared(),
              let res = try? bridge.dispatch(
                  op: "watch_history.is_path_hidden",
                  payload: ["path": candidatePath, "hiddenFolders": [folderPath]]
              ),
              let hidden = res["hidden"] as? Bool else {
            return true
        }
        return hidden
    }

    static func localEntryID(for path: String) -> String {
        let bridge = try! ScenaCoreBridge.requireShared()
        guard let res = try? bridge.dispatch(
            op: "watch_history.canonical_entry_id",
            payload: ["kind": "local", "path": path]
        ),
        let entryID = res["entryId"] as? String else {
            fatalError("watch_history.canonical_entry_id failed in Rust core for local path '\(path)'")
        }
        return entryID
    }

    static func normalizeRemoteURL(_ rawURL: String) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        components.scheme = scheme
        components.host = host
        components.fragment = nil
        if let queryItems = components.queryItems {
            let kept = queryItems
                .filter { !trackingQueryKeys.contains($0.name.lowercased()) }
                .sorted {
                    if $0.name != $1.name { return $0.name < $1.name }
                    return ($0.value ?? "") < ($1.value ?? "")
                }
            components.queryItems = kept.isEmpty ? nil : kept
        }
        return components.url?.absoluteString
    }

    static func urlEntryID(for rawURL: String) -> String {
        let bridge = try! ScenaCoreBridge.requireShared()
        guard let res = try? bridge.dispatch(
            op: "watch_history.canonical_entry_id",
            payload: ["kind": "url", "url": rawURL]
        ),
        let entryID = res["entryId"] as? String else {
            fatalError("watch_history.canonical_entry_id failed in Rust core for url '\(rawURL)'")
        }
        return entryID
    }

    static func channelEntryID(pluginID: String, contentID: String) -> String {
        let bridge = try! ScenaCoreBridge.requireShared()
        guard let res = try? bridge.dispatch(
            op: "watch_history.canonical_entry_id",
            payload: ["kind": "channel", "pluginId": pluginID, "contentId": contentID]
        ),
        let entryID = res["entryId"] as? String else {
            fatalError("watch_history.canonical_entry_id failed in Rust core for channel '\(pluginID):\(contentID)'")
        }
        return entryID
    }

    static func thumbnailFilename(for entryID: String) -> String {
        let digest = SHA256.hash(data: Data(entryID.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex).png"
    }

    static func officialPosterFilename(for entryID: String) -> String {
        "poster_\(thumbnailFilename(for: entryID))"
    }

    /// Trust ordering for cover upgrades:
    /// `official_poster > url_template >= media_session > json_ld >= og_image > dom_selector > snapshot`.
    static func coverProvenanceRank(_ provenance: String?) -> Int {
        let bridge = try! ScenaCoreBridge.requireShared()
        var payload: [String: Any] = ["isIncoming": false]
        if let provenance { payload["provenance"] = provenance }
        guard let res = try? bridge.dispatch(op: "watch_history.provenance_rank", payload: payload),
              let rank = (res["rank"] as? NSNumber)?.intValue else {
            fatalError("watch_history.provenance_rank failed in Rust core for provenance")
        }
        return rank
    }

    /// Computes effective stored provenance rank, protecting legacy `poster_*.png` files written
    /// before `coverProvenance` existed as `official_poster`.
    static func effectiveCoverProvenanceRank(for entry: WatchHistoryEntry) -> Int {
        let bridge = try! ScenaCoreBridge.requireShared()
        var payload: [String: Any] = ["isIncoming": false]
        if let provenance = entry.coverProvenance { payload["provenance"] = provenance }
        if let artwork = entry.artworkPathOrURL { payload["artworkPathOrURL"] = artwork }
        guard let res = try? bridge.dispatch(op: "watch_history.provenance_rank", payload: payload),
              let rank = (res["rank"] as? NSNumber)?.intValue else {
            fatalError("watch_history.provenance_rank failed in Rust core for stored entry '\(entry.id)'")
        }
        return rank
    }

    /// Computes incoming provenance rank, treating untyped (`nil`) writes as `snapshot` so a later
    /// generic frame can never overwrite a higher-ranked saved cover.
    static func incomingCoverProvenanceRank(_ provenance: String?) -> Int {
        let bridge = try! ScenaCoreBridge.requireShared()
        var payload: [String: Any] = ["isIncoming": true]
        if let provenance { payload["provenance"] = provenance }
        guard let res = try? bridge.dispatch(op: "watch_history.provenance_rank", payload: payload),
              let rank = (res["rank"] as? NSNumber)?.intValue else {
            fatalError("watch_history.provenance_rank failed in Rust core for incoming provenance")
        }
        return rank
    }

    static func isGenericWebChannelTitle(
        _ title: String,
        channelName: String?,
        sourcePluginID: String,
        resumeTarget: String
    ) -> Bool {
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return true }
        let compactTitle = normalized.filter { $0.isLetter || $0.isNumber }
        if ["watch", "home", "loading", "untitled"].contains(normalized) {
            return true
        }
        if normalized == sourcePluginID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            return true
        }
        if let tail = sourcePluginID.split(separator: ".").last?.lowercased(), !tail.isEmpty {
            if normalized == tail || compactTitle == tail.filter({ $0.isLetter || $0.isNumber }) {
                return true
            }
        }
        if let rawChannel = channelName?.trimmingCharacters(in: .whitespacesAndNewlines), !rawChannel.isEmpty {
            let lowerChannel = rawChannel.lowercased()
            if normalized == lowerChannel { return true }
            if let suffix = rawChannel.components(separatedBy: " · ").last?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !suffix.isEmpty,
               (normalized == suffix || compactTitle == suffix.filter({ $0.isLetter || $0.isNumber })) {
                return true
            }
        }
        let targetLower = resumeTarget.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == targetLower { return true }
        if let host = URLComponents(string: resumeTarget)?.host?.lowercased(), !host.isEmpty {
            var candidates = Set([host])
            for prefix in ["www.", "open.", "music.", "tv.", "m."] where host.hasPrefix(prefix) {
                candidates.insert(String(host.dropFirst(prefix.count)))
            }
            if candidates.contains(normalized) {
                return true
            }
        }
        return false
    }

    static func shouldPreserveExistingSubtitle(existing: String?, incoming: String?) -> Bool {
        guard let existing, existing.contains(" · "),
              let incoming = incoming?.trimmingCharacters(in: .whitespacesAndNewlines),
              !incoming.isEmpty,
              !incoming.contains(" · ") else {
            return false
        }
        return existing.lowercased().hasSuffix(" · \(incoming.lowercased())")
    }
}
