import AppKit
import CryptoKit
import Foundation
import RatingsCore
import ScenaDesignSystem

extension PodcastStore {
    nonisolated public static let maxEpisodeDownloadBytes: Int64 = 512 * 1024 * 1024

    public static let curatedStarterFeeds: [CuratedPodcastStarter] = [
        CuratedPodcastStarter(
            id: "atp",
            title: "Accidental Tech Podcast",
            author: "Marco Arment, Casey Liss, John Siracusa",
            feedURL: "https://atp.fm/episodes?format=rss",
            category: "Technology"
        ),
        CuratedPodcastStarter(
            id: "talk-show",
            title: "The Talk Show",
            author: "John Gruber",
            feedURL: "https://daringfireball.net/thetalkshow/rss",
            category: "Apple"
        ),
        CuratedPodcastStarter(
            id: "upgrade",
            title: "Upgrade",
            author: "Myke Hurley & Jason Snell",
            feedURL: "https://www.relay.fm/upgrade/feed",
            category: "Technology"
        ),
        CuratedPodcastStarter(
            id: "syntax",
            title: "Syntax.fm",
            author: "Wes Bos & Scott Tolinski",
            feedURL: "https://feed.syntax.fm/",
            category: "Engineering"
        ),
        CuratedPodcastStarter(
            id: "changelog",
            title: "The Changelog",
            author: "Adam Stacoviak & Jerod Santo",
            feedURL: "https://changelog.com/podcast/feed",
            category: "Software"
        )
    ]

    public func downloadEpisode(episodeID: String) {
        guard activeDownloads[episodeID] == nil,
              let (ep, _) = lookupEpisode(id: episodeID),
              let url = PodcastFeedParser.validatedHTTPSURL(ep.audioURL) else {
            return
        }
        let session = ensureDownloadSession()
        let task = session.downloadTask(with: url)
        activeDownloads[episodeID] = task
        downloadEpisodeIDByTaskID[task.taskIdentifier] = episodeID
        mutateEpisode(id: episodeID) { item, _ in
            item.downloadState = .downloading(progress: 0)
        }
        task.resume()
    }

    public func cancelDownload(episodeID: String) {
        guard let task = activeDownloads.removeValue(forKey: episodeID) else { return }
        downloadEpisodeIDByTaskID.removeValue(forKey: task.taskIdentifier)
        task.cancel()
        mutateEpisode(id: episodeID) { item, _ in
            if case .downloading = item.downloadState {
                item.downloadState = .notDownloaded
            }
        }
    }

    public func deleteDownload(episodeID: String) {
        cancelDownload(episodeID: episodeID)
        mutateEpisode(id: episodeID) { item, _ in
            if let path = item.localFilePath, isPathInsideDownloadsDirectory(path) {
                try? FileManager.default.removeItem(atPath: path)
            }
            item.localFilePath = nil
            item.downloadState = .notDownloaded
        }
        saveToDisk()
    }

    public func shutdown() {
        for task in activeDownloads.values {
            task.cancel()
        }
        activeDownloads.removeAll()
        downloadEpisodeIDByTaskID.removeAll()
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
        downloadDelegateProxy = nil
    }

    func isPathInsideDownloadsDirectory(_ path: String) -> Bool {
        let root = downloadsDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let candidate = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return candidate.hasPrefix(prefix)
    }

    public func revealDownloadInFinder(episodeID: String) {
        guard let (ep, _) = lookupEpisode(id: episodeID),
              let path = ep.localFilePath,
              FileManager.default.fileExists(atPath: path) else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func ensureDownloadSession() -> URLSession {
        if let existing = downloadSession {
            return existing
        }
        let proxy = PodcastDownloadDelegateProxy(store: self)
        downloadDelegateProxy = proxy
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 15 * 60
        let created = URLSession(configuration: config, delegate: proxy, delegateQueue: nil)
        downloadSession = created
        return created
    }

    func safeDownloadDestination(for episode: PodcastEpisode) -> URL {
        if let existing = episode.localFilePath,
           !existing.isEmpty,
           isPathInsideDownloadsDirectory(existing),
           FileManager.default.fileExists(atPath: existing) {
            return URL(fileURLWithPath: existing)
        }
        let remoteExt = URL(string: episode.audioURL)?.pathExtension.lowercased() ?? ""
        let ext = ["mp3", "m4a", "aac", "ogg", "wav"].contains(remoteExt) ? remoteExt : "mp3"
        let digest = SHA256.hash(data: Data(episode.id.utf8))
        let hexPrefix = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return downloadsDirectory.appendingPathComponent("episode-\(hexPrefix).\(ext)")
    }
}

final class PodcastDownloadDelegateProxy: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private weak var store: PodcastStore?
    private let lock = NSLock()
    private var explicitErrorsByTaskID: [Int: Error] = [:]
    private var lastReportedPercentByTaskID: [Int: Int] = [:]

    init(store: PodcastStore) {
        self.store = store
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let target = request.url,
              PodcastFeedParser.validatedHTTPSURL(target.absoluteString) != nil else {
            let raw = request.url?.absoluteString ?? ""
            lock.lock()
            explicitErrorsByTaskID[task.taskIdentifier] = PodcastHTTPError.insecureRedirect(raw)
            lock.unlock()
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let taskID = downloadTask.taskIdentifier
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode >= 400 {
            lock.lock()
            if explicitErrorsByTaskID[taskID] == nil {
                explicitErrorsByTaskID[taskID] = PodcastHTTPError.httpError(http.statusCode)
            }
            lock.unlock()
            downloadTask.cancel()
            return
        }
        let maxBytes = PodcastStore.maxEpisodeDownloadBytes
        if totalBytesWritten > maxBytes || totalBytesExpectedToWrite > maxBytes {
            let observed = max(totalBytesWritten, totalBytesExpectedToWrite)
            lock.lock()
            if explicitErrorsByTaskID[taskID] == nil {
                explicitErrorsByTaskID[taskID] = PodcastHTTPError.payloadTooLarge(Int(clamping: observed))
            }
            lock.unlock()
            downloadTask.cancel()
            return
        }
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = max(0, min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        let percent = Int((progress * 100).rounded(.down))
        let shouldReport: Bool
        lock.lock()
        if let last = lastReportedPercentByTaskID[taskID], percent < 100, percent - last < 1 {
            shouldReport = false
        } else {
            lastReportedPercentByTaskID[taskID] = percent
            shouldReport = true
        }
        lock.unlock()
        guard shouldReport else { return }
        Task { @MainActor [weak store] in
            guard let store, let epID = store.downloadEpisodeIDByTaskID[taskID] else { return }
            store.mutateEpisode(id: epID) { item, _ in
                item.downloadState = .downloading(progress: progress)
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskID = downloadTask.taskIdentifier
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode >= 400 {
            let message = "HTTP \(http.statusCode)"
            lock.lock()
            explicitErrorsByTaskID[taskID] = PodcastHTTPError.httpError(http.statusCode)
            lastReportedPercentByTaskID.removeValue(forKey: taskID)
            lock.unlock()
            Task { @MainActor [weak store] in
                guard let store, let epID = store.downloadEpisodeIDByTaskID.removeValue(forKey: taskID) else { return }
                store.activeDownloads.removeValue(forKey: epID)
                store.mutateEpisode(id: epID) { item, _ in
                    item.downloadState = .failed(message: message)
                }
            }
            return
        }
        if let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value,
           size > PodcastStore.maxEpisodeDownloadBytes {
            let err = PodcastHTTPError.payloadTooLarge(Int(clamping: size))
            lock.lock()
            explicitErrorsByTaskID[taskID] = err
            lastReportedPercentByTaskID.removeValue(forKey: taskID)
            lock.unlock()
            Task { @MainActor [weak store] in
                guard let store, let epID = store.downloadEpisodeIDByTaskID.removeValue(forKey: taskID) else { return }
                store.activeDownloads.removeValue(forKey: epID)
                store.mutateEpisode(id: epID) { item, _ in
                    item.downloadState = .failed(message: err.localizedDescription)
                }
            }
            return
        }
        lock.lock()
        lastReportedPercentByTaskID.removeValue(forKey: taskID)
        lock.unlock()
        let tmpCopy = FileManager.default.temporaryDirectory.appendingPathComponent("scena-pod-\(UUID().uuidString)")
        do {
            try FileManager.default.copyItem(at: location, to: tmpCopy)
        } catch {
            Task { @MainActor [weak store] in
                guard let store, let epID = store.downloadEpisodeIDByTaskID.removeValue(forKey: taskID) else { return }
                store.activeDownloads.removeValue(forKey: epID)
                store.mutateEpisode(id: epID) { item, _ in
                    item.downloadState = .failed(message: error.localizedDescription)
                }
            }
            return
        }

        Task { @MainActor [weak store] in
            guard let store, let epID = store.downloadEpisodeIDByTaskID.removeValue(forKey: taskID) else {
                try? FileManager.default.removeItem(at: tmpCopy)
                return
            }
            store.activeDownloads.removeValue(forKey: epID)
            guard let (ep, _) = store.lookupEpisode(id: epID) else {
                try? FileManager.default.removeItem(at: tmpCopy)
                return
            }
            let dest = store.safeDownloadDestination(for: ep)
            guard store.isPathInsideDownloadsDirectory(dest.path) else {
                try? FileManager.default.removeItem(at: tmpCopy)
                store.mutateEpisode(id: epID) { item, _ in
                    item.downloadState = .failed(message: "Invalid download destination.")
                }
                return
            }
            do {
                try FileManager.default.createDirectory(at: store.downloadsDirectory, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.moveItem(at: tmpCopy, to: dest)
                store.mutateEpisode(id: epID) { item, _ in
                    item.localFilePath = dest.path
                    item.downloadState = .downloaded
                }
                store.saveToDisk()
            } catch {
                try? FileManager.default.removeItem(at: tmpCopy)
                store.mutateEpisode(id: epID) { item, _ in
                    item.downloadState = .failed(message: error.localizedDescription)
                }
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let taskID = task.taskIdentifier
        lock.lock()
        let explicit = explicitErrorsByTaskID.removeValue(forKey: taskID)
        lastReportedPercentByTaskID.removeValue(forKey: taskID)
        lock.unlock()

        let effectiveError: Error?
        if let explicit {
            effectiveError = explicit
        } else if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            effectiveError = error
        } else {
            return
        }
        guard let effectiveError else { return }
        Task { @MainActor [weak store] in
            guard let store, let epID = store.downloadEpisodeIDByTaskID.removeValue(forKey: taskID) else { return }
            store.activeDownloads.removeValue(forKey: epID)
            store.mutateEpisode(id: epID) { item, _ in
                item.downloadState = .failed(message: effectiveError.localizedDescription)
            }
        }
    }
}

extension PodcastStore {
    public func saveToDisk() {
        guard !didFailCorruptStateWithoutBackup else { return }
        do {
            try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let persistedShows = shows.filter { !previewShowIDs.contains($0.id) }
            let encoded = try encoder.encode(persistedShows)
            let showsJSON = (try JSONSerialization.jsonObject(with: encoded, options: [])) as? [Any] ?? []
            let bridge = try ScenaCoreBridge.requireShared()
            _ = try bridge.dispatch(
                op: "podcast_store.save",
                payload: [
                    "filePath": stateFileURL.path,
                    "document": ["schemaVersion": 1, "shows": showsJSON]
                ]
            )
        } catch {
            lastError = ScenaLocalized.podcastsSaveFailed(error.localizedDescription)
        }
    }

    func preserveCorruptFile(at url: URL) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let stamp = Int(Date().timeIntervalSince1970)
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        let backupName = ext.isEmpty
            ? "\(stem).corrupt.\(stamp)"
            : "\(stem).corrupt.\(stamp).\(ext)"
        let backupURL = url.deletingLastPathComponent().appendingPathComponent(backupName)
        do {
            try fm.copyItem(at: url, to: backupURL)
            return backupURL
        } catch {
            return nil
        }
    }

    func upsertShow(_ incoming: PodcastShow) {
        var seenIncoming = Set<String>()
        let uniqueIncomingEpisodes = incoming.episodes.filter { seenIncoming.insert($0.guid).inserted }
        if let idx = shows.firstIndex(where: { $0.id == incoming.id || $0.feedURL.lowercased() == incoming.feedURL.lowercased() }) {
            let existing = shows[idx]
            let existingByGUID = Dictionary(
                existing.episodes.map { ($0.guid, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let incomingByGUID = Dictionary(
                uniqueIncomingEpisodes.map { ($0.guid, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            var mergedEpisodes: [PodcastEpisode]
            if let bridge = try? ScenaCoreBridge.requireShared(),
               let res = try? bridge.dispatch(
                op: "podcast_store.merge_episodes",
                payload: [
                    "existing": existing.episodes.map { ep -> [String: Any] in
                        var row: [String: Any] = [
                            "id": ep.id,
                            "guid": ep.guid,
                            "title": ep.title,
                            "audioURL": ep.audioURL,
                            "isPlayed": ep.isPlayed,
                            "playbackPosition": ep.resumeSeconds,
                            "pubDateEpoch": Int64((ep.pubDate?.timeIntervalSince1970 ?? 0).rounded())
                        ]
                        if let local = ep.localFilePath { row["localFilePath"] = local }
                        return row
                    },
                    "incoming": uniqueIncomingEpisodes.map { ep -> [String: Any] in
                        [
                            "id": ep.id,
                            "guid": ep.guid,
                            "title": ep.title,
                            "audioURL": ep.audioURL,
                            "isPlayed": ep.isPlayed,
                            "playbackPosition": ep.resumeSeconds,
                            "pubDateEpoch": Int64((ep.pubDate?.timeIntervalSince1970 ?? 0).rounded())
                        ]
                    },
                    "keepOrphaned": true
                ]
               ),
               let mergedRows = res["episodes"] as? [[String: Any]] {
                mergedEpisodes = mergedRows.compactMap { row -> PodcastEpisode? in
                    guard let guid = row["guid"] as? String else { return nil }
                    if let inc = incomingByGUID[guid] {
                        var copy = inc
                        if let prev = existingByGUID[guid] {
                            copy.localFilePath = (row["localFilePath"] as? String) ?? prev.localFilePath
                            copy.downloadState = prev.downloadState
                            copy.resumeSeconds = (row["playbackPosition"] as? NSNumber)?.doubleValue ?? prev.resumeSeconds
                            copy.isPlayed = (row["isPlayed"] as? Bool) ?? prev.isPlayed
                        }
                        return copy
                    }
                    if let prev = existingByGUID[guid], (prev.isDownloadedLocally || prev.localFilePath != nil) {
                        return prev
                    }
                    return nil
                }
            } else {
                mergedEpisodes = uniqueIncomingEpisodes.map { ep -> PodcastEpisode in
                    guard let prev = existingByGUID[ep.guid] else { return ep }
                    var copy = ep
                    copy.localFilePath = prev.localFilePath
                    copy.downloadState = prev.downloadState
                    copy.resumeSeconds = prev.resumeSeconds
                    copy.isPlayed = prev.isPlayed
                    return copy
                }
                mergedEpisodes.append(contentsOf: existing.episodes.filter { !seenIncoming.contains($0.guid) && ($0.isDownloadedLocally || $0.localFilePath != nil) })
            }
            var updated = incoming
            updated.episodes = mergedEpisodes
            updated.preferredPlaybackRate = incoming.preferredPlaybackRate ?? existing.preferredPlaybackRate
            updated.isLocalFixture = incoming.isLocalFixture || existing.isLocalFixture
            shows[idx] = updated
        } else {
            var updated = incoming
            updated.episodes = uniqueIncomingEpisodes
            shows.append(updated)
        }
    }
}
