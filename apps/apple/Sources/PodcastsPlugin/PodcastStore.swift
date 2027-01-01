import AppKit
import Foundation
import Observation
import RatingsCore
import ScenaDesignSystem

@MainActor
@Observable
public final class PodcastStore: NSObject {
    public let storageDirectory: URL
    public let stateFileURL: URL
    public let downloadsDirectory: URL

    public internal(set) var shows: [PodcastShow] = []
    public var selectedShowID: String?
    public var filter: PodcastEpisodeFilter = .all
    public var searchQuery: String = ""
    public private(set) var isRefreshing: Bool = false
    public private(set) var isSearching: Bool = false
    public private(set) var searchResults: [PodcastSearchResult] = []
    public var lastError: String?
    public var statusNotice: String?

    @ObservationIgnored
    public var onSyncEpisodeHistory: (@MainActor (PodcastEpisode, PodcastShow, Double, Double?, Bool) -> Void)?

    public static let allowHttpFeedsDefaultsKey = "podcasts.allowHttpFeeds"
    public var allowHttpPodcastFeeds: Bool = false {
        didSet {
            userDefaults.set(allowHttpPodcastFeeds, forKey: Self.allowHttpFeedsDefaultsKey)
        }
    }
    @ObservationIgnored
    private let userDefaults: UserDefaults
    @ObservationIgnored
    private let httpConfiguration: URLSessionConfiguration?
    @ObservationIgnored
    var downloadSession: URLSession?
    @ObservationIgnored
    var downloadDelegateProxy: PodcastDownloadDelegateProxy?
    @ObservationIgnored
    var activeDownloads: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored
    var downloadEpisodeIDByTaskID: [Int: String] = [:]
    @ObservationIgnored
    var didFailCorruptStateWithoutBackup = false
    @ObservationIgnored
    var previewShowIDs: Set<String> = []
    @ObservationIgnored
    private var searchGeneration: Int = 0
    @ObservationIgnored
    private var lastProgressSyncAtByEpisode: [String: Date] = [:]
    public static let progressSyncIntervalSeconds: TimeInterval = 5.0

    public static func defaultDirectory(appSupportDir: URL) -> URL {
        appSupportDir.appendingPathComponent("podcasts", isDirectory: true)
    }

    public init(
        storageDirectory: URL,
        urlSession: URLSession = .shared,
        userDefaults: UserDefaults = .standard
    ) {
        self.storageDirectory = storageDirectory
        self.stateFileURL = storageDirectory.appendingPathComponent("subscriptions.json")
        self.downloadsDirectory = storageDirectory.appendingPathComponent("downloads", isDirectory: true)
        self.httpConfiguration = (urlSession === URLSession.shared) ? nil : urlSession.configuration
        self.userDefaults = userDefaults
        self.allowHttpPodcastFeeds = userDefaults.bool(forKey: Self.allowHttpFeedsDefaultsKey)
        super.init()
        loadFromDisk()
    }

    public var selectedShow: PodcastShow? {
        if let selectedShowID, let match = shows.first(where: { $0.id == selectedShowID }) {
            return match
        }
        return shows.first
    }

    public var totalUnplayedCount: Int {
        shows.reduce(0) { $0 + $1.unplayedCount }
    }

    public var filteredEpisodesForSelectedShow: [PodcastEpisode] {
        guard let show = selectedShow else { return [] }
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return show.episodes.filter { ep in
            switch filter {
            case .all:
                break
            case .unplayed:
                if ep.isPlayed { return false }
            case .downloaded:
                if !ep.isDownloadedLocally { return false }
            }
            guard !query.isEmpty else { return true }
            return ep.title.localizedCaseInsensitiveContains(query)
                || ep.summary.localizedCaseInsensitiveContains(query)
        }
    }

    public func summaryRecords() -> [PodcastSummaryRecord] {
        shows.map {
            PodcastSummaryRecord(
                id: $0.id,
                title: $0.title,
                author: $0.author,
                feedURL: $0.feedURL,
                episodeCount: $0.episodes.count,
                unplayedCount: $0.unplayedCount
            )
        }
    }

    public func isSubscribed(feedURL: String) -> Bool {
        let key = feedURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return shows.contains { $0.feedURL.lowercased() == key }
    }

    @discardableResult
    public func subscribe(feedURL rawURL: String) async throws -> PodcastShow {
        let allowHTTP = allowHttpPodcastFeeds
        guard let url = PodcastFeedParser.validatedFeedURL(rawURL, allowHTTP: allowHTTP) else {
            throw PodcastFeedError.insecureScheme(rawURL)
        }
        lastError = nil
        let data = try await PodcastHTTPClient.fetchData(from: url, configuration: httpConfiguration, allowHTTP: allowHTTP)
        let parsed = try PodcastFeedParser.parse(data: data, feedURL: url.absoluteString, allowHTTP: allowHTTP)
        previewShowIDs.remove(parsed.id)
        upsertShow(parsed)
        selectedShowID = parsed.id
        statusNotice = ScenaLocalized.podcastsSubscribed(parsed.title)
        saveToDisk()
        return parsed
    }

    @discardableResult
    public func loadFixtureFeed(from fileURL: URL) throws -> PodcastShow {
        let parsed = try previewFixtureFeed(from: fileURL)
        previewShowIDs.remove(parsed.id)
        saveToDisk()
        return parsed
    }

    /// Parses and stages a local RSS fixture in memory without persisting it to `subscriptions.json`.
    @discardableResult
    public func previewFixtureFeed(from fileURL: URL) throws -> PodcastShow {
        var parsed = try PodcastFeedParser.parseLocalFixture(fileURL: fileURL)
        if let existing = shows.first(where: { $0.id == parsed.id }),
           !previewShowIDs.contains(existing.id) {
            selectedShowID = existing.id
            lastError = nil
            return existing
        }
        parsed.isLocalFixture = true
        previewShowIDs.insert(parsed.id)
        upsertShow(parsed)
        selectedShowID = parsed.id
        lastError = nil
        statusNotice = ScenaLocalized.podcastsLoaded(parsed.title)
        return parsed
    }

    public func setPreferredPlaybackRate(_ rate: Double?, forShowID showID: String) {
        guard let idx = shows.firstIndex(where: { $0.id == showID }) else { return }
        shows[idx].preferredPlaybackRate = rate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        saveToDisk()
    }

    @discardableResult
    public func addAndRefreshParsedShow(_ show: PodcastShow) throws -> PodcastShow {
        previewShowIDs.remove(show.id)
        upsertShow(show)
        selectedShowID = show.id
        lastError = nil
        statusNotice = ScenaLocalized.podcastsSubscribed(show.title)
        saveToDisk()
        return show
    }

    public func addPlaceholderSubscription(title: String, feedURL: String, websiteURL: String? = nil) throws {
        guard let validURL = PodcastFeedParser.validatedHTTPSURL(feedURL)?.absoluteString else {
            throw PodcastFeedError.insecureScheme(feedURL)
        }
        guard !isSubscribed(feedURL: validURL) else { return }
        let show = PodcastShow(
            feedURL: validURL,
            title: title,
            websiteURL: websiteURL
        )
        shows.append(show)
        if selectedShowID == nil {
            selectedShowID = show.id
        }
        saveToDisk()
    }

    public func unsubscribe(showID: String) {
        if let show = shows.first(where: { $0.id == showID }) {
            for ep in show.episodes {
                cancelDownload(episodeID: ep.id)
                if let path = ep.localFilePath, isPathInsideDownloadsDirectory(path) {
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
        }
        previewShowIDs.remove(showID)
        shows.removeAll { $0.id == showID }
        if selectedShowID == showID {
            selectedShowID = shows.first?.id
        }
        saveToDisk()
    }

    private struct PodcastRefreshFailure: Error, Sendable {
        let message: String
    }

    private struct SendableSessionConfig: @unchecked Sendable {
        let configuration: URLSessionConfiguration?
    }

    public func refreshAll() async {
        guard !shows.isEmpty, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        lastError = nil
        let allowHTTP = allowHttpPodcastFeeds
        let configBox = SendableSessionConfig(configuration: httpConfiguration?.copy() as? URLSessionConfiguration)
        let targets = shows.compactMap { show -> (title: String, url: URL)? in
            guard let url = PodcastFeedParser.validatedFeedURL(show.feedURL, allowHTTP: allowHTTP) else {
                return nil
            }
            return (show.title, url)
        }
        let outcomes = await withTaskGroup(of: Result<PodcastShow, PodcastRefreshFailure>.self) { group in
            for target in targets {
                group.addTask {
                    do {
                        let data = try await PodcastHTTPClient.fetchData(
                            from: target.url,
                            configuration: configBox.configuration,
                            allowHTTP: allowHTTP
                        )
                        let updated = try PodcastFeedParser.parse(
                            data: data,
                            feedURL: target.url.absoluteString,
                            allowHTTP: allowHTTP
                        )
                        return .success(updated)
                    } catch {
                        return .failure(PodcastRefreshFailure(message: "\(target.title): \(error.localizedDescription)"))
                    }
                }
            }
            var collected: [Result<PodcastShow, PodcastRefreshFailure>] = []
            for await result in group {
                collected.append(result)
            }
            return collected
        }
        var failures: [String] = []
        for outcome in outcomes {
            switch outcome {
            case .success(let updated):
                upsertShow(updated)
            case .failure(let failure):
                failures.append(failure.message)
            }
        }
        if !failures.isEmpty {
            lastError = failures.count == 1 ? failures[0] : failures.joined(separator: "; ")
        }
        saveToDisk()
    }

    public func refresh(showID: String) async {
        let allowHTTP = allowHttpPodcastFeeds
        guard let show = shows.first(where: { $0.id == showID }),
              let url = PodcastFeedParser.validatedFeedURL(show.feedURL, allowHTTP: allowHTTP) else {
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let data = try await PodcastHTTPClient.fetchData(from: url, configuration: httpConfiguration, allowHTTP: allowHTTP)
            let updated = try PodcastFeedParser.parse(data: data, feedURL: url.absoluteString, allowHTTP: allowHTTP)
            upsertShow(updated)
            lastError = nil
            saveToDisk()
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func searchITunes(query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchGeneration += 1
        let gen = searchGeneration
        guard !trimmed.isEmpty else {
            searchResults = []
            isSearching = false
            return
        }
        isSearching = true
        defer {
            if searchGeneration == gen {
                isSearching = false
            }
        }
        var components = URLComponents(string: "https://itunes.apple.com/search")
        components?.queryItems = [
            URLQueryItem(name: "media", value: "podcast"),
            URLQueryItem(name: "limit", value: "15"),
            URLQueryItem(name: "term", value: trimmed)
        ]
        guard let url = components?.url else { return }

        struct ITunesResponse: Decodable {
            struct Item: Decodable {
                let collectionId: Int?
                let collectionName: String?
                let artistName: String?
                let feedUrl: String?
                let artworkUrl600: String?
                let artworkUrl100: String?
                let primaryGenreName: String?
            }
            let results: [Item]
        }

        do {
            let data = try await PodcastHTTPClient.fetchData(from: url, configuration: httpConfiguration)
            guard searchGeneration == gen else { return }
            let decoded = try JSONDecoder().decode(ITunesResponse.self, from: data)
            searchResults = decoded.results.compactMap { item in
                guard let feed = item.feedUrl,
                      let validFeed = PodcastFeedParser.validatedHTTPSURL(feed)?.absoluteString else {
                    return nil
                }
                let artwork = (item.artworkUrl600 ?? item.artworkUrl100)
                    .flatMap { PodcastFeedParser.validatedHTTPSURL($0)?.absoluteString }
                return PodcastSearchResult(
                    id: item.collectionId.map(String.init) ?? validFeed,
                    title: item.collectionName ?? validFeed,
                    author: item.artistName ?? "",
                    feedURL: validFeed,
                    artworkURL: artwork,
                    genre: item.primaryGenreName
                )
            }
            lastError = nil
        } catch {
            guard searchGeneration == gen else { return }
            lastError = error.localizedDescription
        }
    }

    @discardableResult
    public func importOPML(from fileURL: URL) throws -> Int {
        let subs = try PodcastOPMLCodec.importSubscriptions(from: fileURL)
        var added = 0
        for sub in subs {
            if !isSubscribed(feedURL: sub.feedURL) {
                try addPlaceholderSubscription(title: sub.title, feedURL: sub.feedURL, websiteURL: sub.websiteURL)
                added += 1
            }
        }
        statusNotice = ScenaLocalized.podcastsImported(added)
        return added
    }

    public func exportOPMLString() -> String {
        PodcastOPMLCodec.exportOPML(shows: shows)
    }

    public func markEpisodePlayed(_ played: Bool, episodeID: String) {
        mutateEpisode(id: episodeID) { ep, _ in
            ep.isPlayed = played
            if played {
                ep.resumeSeconds = 0
            }
        }
        saveToDisk()
    }

    public func updateEpisodeProgress(episodeID: String, seconds: Double, duration: Double?, forceSyncHistory: Bool = false, now: Date = Date()) {
        guard seconds.isFinite else { return }
        var matchedEpisode: PodcastEpisode?
        var matchedShow: PodcastShow?
        var becamePlayed = false
        mutateEpisode(id: episodeID) { ep, show in
            let wasPlayed = ep.isPlayed
            let safeDur = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? ep.duration
            var epDict: [String: Any] = [
                "id": ep.id,
                "isPlayed": ep.isPlayed,
                "playbackPosition": ep.resumeSeconds
            ]
            if let safeDur { epDict["duration"] = safeDur }
            if let bridge = try? ScenaCoreBridge.requireShared() {
                var payload: [String: Any] = [
                    "episode": epDict,
                    "positionSeconds": seconds,
                    "playedThresholdRatio": 0.95,
                    "playedTailSeconds": 0.0
                ]
                if let safeDur { payload["durationSeconds"] = safeDur }
                if let res = try? bridge.dispatch(op: "podcast_store.update_progress", payload: payload) {
                    let nextPlayed = (res["isPlayed"] as? Bool) ?? ep.isPlayed
                    let nextPos = (res["positionSeconds"] as? NSNumber)?.doubleValue ?? max(0, seconds)
                    ep.duration = (res["durationSeconds"] as? NSNumber)?.doubleValue ?? safeDur
                    ep.isPlayed = nextPlayed
                    ep.resumeSeconds = nextPlayed ? 0 : nextPos
                    if !wasPlayed && nextPlayed { becamePlayed = true }
                    matchedEpisode = ep
                    matchedShow = show
                    return
                }
            }
            ep.duration = safeDur
            if let safeDur, seconds >= safeDur * 0.95 {
                ep.isPlayed = true
                ep.resumeSeconds = 0
                if !wasPlayed { becamePlayed = true }
            } else if seconds >= 0 {
                ep.resumeSeconds = seconds
            }
            matchedEpisode = ep
            matchedShow = show
        }
        let shouldForce = forceSyncHistory || becamePlayed
        let lastSyncAt = lastProgressSyncAtByEpisode[episodeID]
        let intervalElapsed = lastSyncAt.map { now.timeIntervalSince($0) >= Self.progressSyncIntervalSeconds } ?? true
        if shouldForce || intervalElapsed {
            lastProgressSyncAtByEpisode[episodeID] = now
            if let ep = matchedEpisode, let show = matchedShow {
                onSyncEpisodeHistory?(ep, show, seconds, duration, shouldForce)
            }
        }
        if shouldForce {
            saveToDisk()
        }
    }

    public func findEpisode(byPlaybackURL url: URL) -> (PodcastEpisode, PodcastShow)? {
        let target = url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
        for show in shows {
            for ep in show.episodes {
                if url.isFileURL, let local = ep.localFilePath,
                   URL(fileURLWithPath: local).standardizedFileURL.path == target {
                    return (ep, show)
                }
                if ep.audioURL == target {
                    return (ep, show)
                }
            }
        }
        return nil
    }

    func lookupEpisode(id: String) -> (PodcastEpisode, PodcastShow)? {
        for show in shows {
            if let ep = show.episodes.first(where: { $0.id == id }) {
                return (ep, show)
            }
        }
        return nil
    }

    func mutateEpisode(id: String, _ mutate: (inout PodcastEpisode, PodcastShow) -> Void) {
        for sIdx in shows.indices {
            if let eIdx = shows[sIdx].episodes.firstIndex(where: { $0.id == id }) {
                let showSnapshot = shows[sIdx]
                mutate(&shows[sIdx].episodes[eIdx], showSnapshot)
                return
            }
        }
    }

    public func loadFromDisk() {
        guard let bridge = try? ScenaCoreBridge.requireShared(),
              let res = try? bridge.dispatch(op: "podcast_store.load", payload: ["filePath": stateFileURL.path]) else {
            shows = []
            didFailCorruptStateWithoutBackup = false
            return
        }
        guard (res["exists"] as? Bool) == true else {
            shows = []
            didFailCorruptStateWithoutBackup = false
            return
        }
        if (res["corrupt"] as? Bool) == true {
            let backupPath = res["backupPath"] as? String
            didFailCorruptStateWithoutBackup = (backupPath == nil)
            lastError = backupPath != nil
                ? ScenaLocalized.podcastsCorruptRecovered
                : ScenaLocalized.podcastsCorruptBackupFailed
            shows = []
            return
        }
        do {
            let doc = (res["document"] as? [String: Any]) ?? [:]
            let rawShows = (doc["shows"] as? [Any]) ?? []
            let data = try JSONSerialization.data(withJSONObject: rawShows, options: [])
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var decoded = try decoder.decode([PodcastShow].self, from: data)
            for sIdx in decoded.indices {
                for eIdx in decoded[sIdx].episodes.indices {
                    if case .downloading = decoded[sIdx].episodes[eIdx].downloadState {
                        decoded[sIdx].episodes[eIdx].downloadState = .notDownloaded
                    }
                }
            }
            shows = decoded
            selectedShowID = shows.first?.id
            didFailCorruptStateWithoutBackup = false
        } catch {
            let backup = preserveCorruptFile(at: stateFileURL)
            didFailCorruptStateWithoutBackup = (backup == nil)
            lastError = backup != nil
                ? ScenaLocalized.podcastsCorruptRecovered
                : ScenaLocalized.podcastsCorruptBackupFailed
            shows = []
        }
    }
}
