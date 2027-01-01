import AppKit
import Darwin
import Foundation
import Observation
import TubeWallCore
import ScenaDesignSystem
import ScenaPluginSDK

extension WallStageController {
    enum LaunchdSyncOutcome {
        case succeeded
        case failedRolledBack
        case failedUnloaded
    }

    public func saveFeedsConfig() {
        let previousDoc = feedConfigStore.load()
        do {
            try feedConfigStore.save(feedsDoc)
        } catch {
            showStatus(ScenaLocalized.wallStatusFeedSaveFailed(error.localizedDescription))
            return
        }
        if feedsDoc.scheduleEnabled {
            if launchctlRunner != nil || !allowLaunchctl {
                switch syncLaunchdSchedule(
                    enabled: true,
                    showFeedback: true,
                    shouldRebootstrapPreviousOnFailure: previousDoc.scheduleEnabled
                ) {
                case .succeeded:
                    break
                case .failedRolledBack:
                    feedsDoc = previousDoc
                    try? feedConfigStore.save(previousDoc)
                    return
                case .failedUnloaded:
                    feedsDoc = previousDoc
                    feedsDoc.scheduleEnabled = false
                    try? feedConfigStore.save(feedsDoc)
                    return
                }
            } else {
                scheduleAsyncLaunchdSync(
                    enabled: true,
                    targetDoc: feedsDoc,
                    previousDoc: previousDoc,
                    shouldRebootstrapPreviousOnFailure: previousDoc.scheduleEnabled,
                    showSuccessMessage: ScenaLocalized.wallStatusFeedSaved
                )
                return
            }
        }
        showStatus(ScenaLocalized.wallStatusFeedSaved)
    }

    public func addFeed(name: String = "New Topic Bucket", queryOrURL: String = "", tags: [String] = []) {
        let hasQuery = !queryOrURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        feedsDoc.feeds.append(
            FeedItemConfig(name: name, queryOrURL: queryOrURL, tags: tags, dailyCount: 9, maxHeight: 1080, enabled: hasQuery)
        )
        saveFeedsConfig()
    }

    public func removeFeed(id: UUID) {
        feedsDoc.feeds.removeAll { $0.id == id }
        saveFeedsConfig()
    }

    public func setLaunchdScheduleEnabled(_ enabled: Bool) {
        if enabled {
            let offlineEnabled = feedsDoc.feeds.filter { $0.enabled && $0.deliveryMode == .offlineNightly }
            for feed in offlineEnabled {
                do {
                    _ = try LaunchdPlistGenerator.validateQueryOrURL(feed.queryOrURL)
                } catch {
                    showStatus(ScenaLocalized.wallStatusInvalidFeed(feed.name, error.localizedDescription))
                    return
                }
            }
        }
        let previousDoc = feedsDoc
        feedsDoc.scheduleEnabled = enabled
        do {
            try feedConfigStore.save(feedsDoc)
        } catch {
            feedsDoc = previousDoc
            showStatus(ScenaLocalized.wallStatusFeedSaveFailed(error.localizedDescription))
            return
        }
        if launchctlRunner != nil || !allowLaunchctl {
            switch syncLaunchdSchedule(
                enabled: enabled,
                showFeedback: true,
                shouldRebootstrapPreviousOnFailure: previousDoc.scheduleEnabled
            ) {
            case .succeeded:
                break
            case .failedRolledBack:
                feedsDoc = previousDoc
                try? feedConfigStore.save(previousDoc)
            case .failedUnloaded:
                feedsDoc = previousDoc
                feedsDoc.scheduleEnabled = false
                try? feedConfigStore.save(feedsDoc)
            }
        } else {
            scheduleAsyncLaunchdSync(
                enabled: enabled,
                targetDoc: feedsDoc,
                previousDoc: previousDoc,
                shouldRebootstrapPreviousOnFailure: previousDoc.scheduleEnabled,
                showSuccessMessage: nil
            )
        }
    }

    func scheduleAsyncLaunchdSync(
        enabled: Bool,
        targetDoc: TubeWallFeedsDocument,
        previousDoc: TubeWallFeedsDocument,
        shouldRebootstrapPreviousOnFailure: Bool,
        showSuccessMessage: String?,
        onFailure: (@MainActor (LaunchdSyncOutcome) -> Void)? = nil
    ) {
        launchdSyncGeneration += 1
        let gen = launchdSyncGeneration
        let plistURL = launchdPlistURL
        let feedsOutputDir = favoritesStore.rootDirectory.appendingPathComponent("Feeds", isDirectory: true)
        let feedsConfigPath = feedConfigStore.fileURL.path
        Task { @MainActor [weak self] in
            let outcome = await withCheckedContinuation { continuation in
                Self.subprocessQueue.async {
                    let result = Self.performLaunchdSyncOffMain(
                        enabled: enabled,
                        targetDoc: targetDoc,
                        plistURL: plistURL,
                        feedsOutputDir: feedsOutputDir,
                        feedsConfigPath: feedsConfigPath,
                        shouldRebootstrapPreviousOnFailure: shouldRebootstrapPreviousOnFailure
                    )
                    continuation.resume(returning: result)
                }
            }
            guard let self, self.launchdSyncGeneration == gen else { return }
            switch outcome.kind {
            case .succeeded:
                self.showStatus(showSuccessMessage ?? outcome.message)
            case .failedRolledBack:
                if let onFailure {
                    onFailure(.failedRolledBack)
                } else {
                    self.feedsDoc = previousDoc
                    try? self.feedConfigStore.save(previousDoc)
                }
                self.showStatus(outcome.message)
            case .failedUnloaded:
                if let onFailure {
                    onFailure(.failedUnloaded)
                } else {
                    self.feedsDoc = previousDoc
                    self.feedsDoc.scheduleEnabled = false
                    try? self.feedConfigStore.save(self.feedsDoc)
                }
                self.showStatus(outcome.message)
            }
        }
    }

    nonisolated private static func performLaunchdSyncOffMain(
        enabled: Bool,
        targetDoc: TubeWallFeedsDocument,
        plistURL: URL,
        feedsOutputDir: URL,
        feedsConfigPath: String,
        shouldRebootstrapPreviousOnFailure: Bool
    ) -> (kind: LaunchdSyncOutcome, message: String) {
        let fm = FileManager.default
        let uid = getuid()
        let domainTarget = "gui/\(uid)"
        let serviceTarget = "\(domainTarget)/\(LaunchdPlistGenerator.defaultLabel)"

        if enabled {
            let offlineEnabled = targetDoc.feeds.filter { $0.enabled && $0.deliveryMode == .offlineNightly }
            for feed in offlineEnabled {
                if (try? LaunchdPlistGenerator.validateQueryOrURL(feed.queryOrURL)) == nil {
                    return (.failedRolledBack, ScenaLocalized.wallStatusScheduleInvalidQuery(feed.name))
                }
            }
            let xml = LaunchdPlistGenerator.generatePlistXML(
                document: targetDoc,
                feedsConfigPath: feedsConfigPath,
                outputDirectoryPath: feedsOutputDir.path
            )
            let hadPreviousPlist = fm.fileExists(atPath: plistURL.path)
            let previousData = try? Data(contentsOf: plistURL)
            do {
                try fm.createDirectory(at: feedsOutputDir, withIntermediateDirectories: true)
                try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(xml.utf8).write(to: plistURL, options: .atomic)
                _ = runLaunchctl(arguments: ["bootout", serviceTarget])
                let bootstrapStatus = runLaunchctl(arguments: ["bootstrap", domainTarget, plistURL.path])
                if bootstrapStatus != 0 {
                    var recoveryFailed = false
                    var recoveryStatus: Int32 = 0
                    if hadPreviousPlist, let previousData {
                        try? previousData.write(to: plistURL, options: .atomic)
                        if shouldRebootstrapPreviousOnFailure {
                            recoveryStatus = runLaunchctl(arguments: ["bootstrap", domainTarget, plistURL.path])
                            recoveryFailed = (recoveryStatus != 0)
                            if recoveryFailed {
                                try? fm.removeItem(at: plistURL)
                            }
                        }
                    } else {
                        try? fm.removeItem(at: plistURL)
                    }
                    if recoveryFailed {
                        return (.failedUnloaded, ScenaLocalized.wallStatusLaunchAgentRecoveryFailed(bootstrapStatus, recoveryStatus))
                    }
                    return (.failedRolledBack, ScenaLocalized.wallStatusLaunchAgentLoadFailed(bootstrapStatus))
                }
                return (.succeeded, ScenaLocalized.wallStatusLaunchAgentScheduled(String(format: "%02d:%02d", targetDoc.scheduleHour, targetDoc.scheduleMinute)))
            } catch {
                return (.failedRolledBack, ScenaLocalized.wallStatusLaunchAgentWriteFailed(error.localizedDescription))
            }
        } else {
            let bootoutStatus = runLaunchctl(arguments: ["bootout", serviceTarget])
            if bootoutStatus != 0 && bootoutStatus != 3 && bootoutStatus != 113 {
                return (.failedRolledBack, ScenaLocalized.wallStatusLaunchAgentUnloadFailed(bootoutStatus))
            }
            if fm.fileExists(atPath: plistURL.path) {
                do {
                    try fm.removeItem(at: plistURL)
                } catch {
                    return (.failedRolledBack, ScenaLocalized.wallStatusLaunchAgentRemoveFailed(error.localizedDescription))
                }
            }
            return (.succeeded, ScenaLocalized.wallStatusScheduledFeedsDisabled)
        }
    }

    @discardableResult
    func syncLaunchdSchedule(
        enabled: Bool,
        showFeedback: Bool,
        shouldRebootstrapPreviousOnFailure: Bool = false
    ) -> LaunchdSyncOutcome {
        let plistURL = launchdPlistURL
        let fm = FileManager.default
        let uid = getuid()
        let domainTarget = "gui/\(uid)"
        let serviceTarget = "\(domainTarget)/\(LaunchdPlistGenerator.defaultLabel)"

        if enabled {
            let offlineEnabled = feedsDoc.feeds.filter { $0.enabled && $0.deliveryMode == .offlineNightly }
            for feed in offlineEnabled {
                if (try? LaunchdPlistGenerator.validateQueryOrURL(feed.queryOrURL)) == nil {
                    if showFeedback {
                        showStatus(ScenaLocalized.wallStatusScheduleInvalidQuery(feed.name))
                    }
                    return .failedRolledBack
                }
            }
            let feedsOutputDir = favoritesStore.rootDirectory.appendingPathComponent("Feeds", isDirectory: true)
            let xml = LaunchdPlistGenerator.generatePlistXML(
                document: feedsDoc,
                feedsConfigPath: feedConfigStore.fileURL.path,
                outputDirectoryPath: feedsOutputDir.path
            )
            let hadPreviousPlist = fm.fileExists(atPath: plistURL.path)
            let previousData = try? Data(contentsOf: plistURL)
            do {
                try fm.createDirectory(at: feedsOutputDir, withIntermediateDirectories: true)
                try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(xml.utf8).write(to: plistURL, options: .atomic)

                var bootstrapStatus: Int32 = 0
                if let runner = launchctlRunner {
                    _ = runner(["bootout", serviceTarget])
                    bootstrapStatus = runner(["bootstrap", domainTarget, plistURL.path])
                } else if allowLaunchctl {
                    _ = Self.runLaunchctl(arguments: ["bootout", serviceTarget])
                    bootstrapStatus = Self.runLaunchctl(arguments: ["bootstrap", domainTarget, plistURL.path])
                }
                if bootstrapStatus != 0 {
                    var recoveryFailed = false
                    var recoveryStatus: Int32 = 0
                    if hadPreviousPlist, let previousData {
                        try? previousData.write(to: plistURL, options: .atomic)
                        if shouldRebootstrapPreviousOnFailure {
                            if let runner = launchctlRunner {
                                recoveryStatus = runner(["bootstrap", domainTarget, plistURL.path])
                            } else if allowLaunchctl {
                                recoveryStatus = Self.runLaunchctl(arguments: ["bootstrap", domainTarget, plistURL.path])
                            }
                            recoveryFailed = (recoveryStatus != 0)
                            if recoveryFailed {
                                try? fm.removeItem(at: plistURL)
                            }
                        }
                    } else {
                        try? fm.removeItem(at: plistURL)
                    }
                    if showFeedback {
                        if recoveryFailed {
                            showStatus(ScenaLocalized.wallStatusLaunchAgentRecoveryFailed(bootstrapStatus, recoveryStatus))
                        } else {
                            showStatus(ScenaLocalized.wallStatusLaunchAgentLoadFailed(bootstrapStatus))
                        }
                    }
                    return recoveryFailed ? .failedUnloaded : .failedRolledBack
                }
                if showFeedback {
                    showStatus(ScenaLocalized.wallStatusLaunchAgentScheduled(String(format: "%02d:%02d", feedsDoc.scheduleHour, feedsDoc.scheduleMinute)))
                }
                return .succeeded
            } catch {
                if showFeedback {
                    showStatus(ScenaLocalized.wallStatusLaunchAgentWriteFailed(error.localizedDescription))
                }
                return .failedRolledBack
            }
        } else {
            var bootoutStatus: Int32 = 0
            if let runner = launchctlRunner {
                bootoutStatus = runner(["bootout", serviceTarget])
            } else if allowLaunchctl {
                bootoutStatus = Self.runLaunchctl(arguments: ["bootout", serviceTarget])
            }
            // launchctl returns 3 (ESRCH) or 113 when the service is already unloaded.
            if bootoutStatus != 0 && bootoutStatus != 3 && bootoutStatus != 113 {
                if showFeedback {
                    showStatus(ScenaLocalized.wallStatusLaunchAgentUnloadFailed(bootoutStatus))
                }
                return .failedRolledBack
            }
            if fm.fileExists(atPath: plistURL.path) {
                do {
                    try fm.removeItem(at: plistURL)
                } catch {
                    if showFeedback {
                        showStatus(ScenaLocalized.wallStatusLaunchAgentRemoveFailed(error.localizedDescription))
                    }
                    return .failedRolledBack
                }
            }
            if showFeedback {
                showStatus(ScenaLocalized.wallStatusScheduledFeedsDisabled)
            }
            return .succeeded
        }
    }

    nonisolated private static func runLaunchctl(arguments: [String]) -> Int32 {
        let result = runBoundedSubprocess(
            executableURL: URL(fileURLWithPath: "/bin/launchctl"),
            arguments: arguments,
            timeout: 10
        )
        return result.timedOut ? -1 : result.exitCode
    }

    public func fetchFeedsNow() {
        let enabledFeeds = feedsDoc.feeds.filter { $0.enabled && $0.deliveryMode == .offlineNightly }
        guard !enabledFeeds.isEmpty else {
            lastFeedError = ScenaLocalized.wallStatusNoEnabledOfflineFeeds
            showStatus(ScenaLocalized.wallStatusNoEnabledOfflineFeeds)
            return
        }
        var validatedFeedArgs: [(id: UUID, args: [String])] = []
        let outDir = favoritesStore.rootDirectory.appendingPathComponent("Feeds", isDirectory: true)
        for feed in enabledFeeds {
            do {
                let args = try LaunchdPlistGenerator.ytDlpArguments(for: feed, outputDirectoryPath: outDir.path)
                validatedFeedArgs.append((feed.id, args))
            } catch {
                let msg = ScenaLocalized.wallStatusInvalidFeed(feed.name, error.localizedDescription)
                lastFeedError = msg
                showStatus(msg)
                return
            }
        }
        let ytdlpPath = ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
        guard let ytdlpPath else {
            lastFeedError = ScenaLocalized.wallStatusYtDlpNotInstalled
            showStatus(ScenaLocalized.wallStatusYtDlpNotInstalled)
            return
        }
        lastFeedError = nil
        isFetchingFeeds = true
        let feedArgsSnapshot = validatedFeedArgs
        let keepDays = enabledFeeds.map(\.keepDays).min() ?? 7
        let store = feedConfigStore
        showStatus(ScenaLocalized.wallStatusFetchingFeeds(feedArgsSnapshot.count))

        Task { @MainActor [weak self] in
            let succeeded = await withCheckedContinuation { continuation in
                Self.subprocessQueue.async {
                    var okCount = 0
                    try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                    for entry in feedArgsSnapshot {
                        let result = Self.runBoundedSubprocess(
                            executableURL: URL(fileURLWithPath: ytdlpPath),
                            arguments: entry.args,
                            timeout: 300
                        )
                        let ok = !result.timedOut && result.exitCode == 0
                        if ok { okCount += 1 }
                        _ = store.recordFeedRun(
                            feedID: entry.id,
                            lastStatus: ok ? "ok" : (result.timedOut ? "timeout" : "exit:\(result.exitCode)"),
                            downloadedCount: ok ? 1 : 0
                        )
                    }
                    _ = store.pruneOldFiles(in: outDir, keepDays: keepDays, dryRun: false)
                    continuation.resume(returning: okCount)
                }
            }
            guard let self else { return }
            self.isFetchingFeeds = false
            self.lastFeedFetchAt = Date()
            if succeeded < feedArgsSnapshot.count {
                self.lastFeedError = "Fetched \(succeeded) of \(feedArgsSnapshot.count) feeds. Check feed queries or network."
            } else {
                self.lastFeedError = nil
            }
            if succeeded > 0 {
                await self.addManualFolderAsync(outDir)
            }
            self.showStatus(ScenaLocalized.wallStatusFeedFetchFinished(succeeded, feedArgsSnapshot.count))
        }
    }

    nonisolated static func uniqueOutputURL(directory: URL, baseName: String, ext: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent("\(baseName).\(ext)")
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)-\(suffix).\(ext)")
            suffix += 1
        }
        return candidate
    }

    nonisolated static func runBoundedSubprocess(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval,
        maxStdoutBytes: Int = 256 * 1024,
        maxStderrBytes: Int = 64 * 1024
    ) -> (exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool) {
        final class BoundedChunkBuffer: @unchecked Sendable {
            let lock = NSLock()
            private let limit: Int
            var data = Data()
            init(limit: Int) { self.limit = limit }
            func append(_ chunk: Data) {
                guard !chunk.isEmpty else { return }
                lock.lock()
                defer { lock.unlock() }
                let room = limit - data.count
                if room > 0 { data.append(chunk.prefix(room)) }
            }
            func snapshot() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return data
            }
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        do {
            try process.run()
        } catch {
            try? stdoutHandle.close()
            try? stderrHandle.close()
            return (-1, Data(), Data(error.localizedDescription.utf8), false)
        }

        let childPID = process.processIdentifier
        let ownsProcessGroup = (childPID > 0) && ((setpgid(childPID, childPID) == 0) || (getpgid(childPID) == childPID))
        if ownsProcessGroup {
            ChildProcessRegistry.register(pgid: childPID)
        }
        defer {
            if ownsProcessGroup {
                ChildProcessRegistry.unregister(pgid: childPID)
            }
        }

        let stdoutBuf = BoundedChunkBuffer(limit: maxStdoutBytes)
        let stderrBuf = BoundedChunkBuffer(limit: maxStderrBytes)
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        subprocessQueue.async {
            defer {
                try? stdoutHandle.close()
                ioGroup.leave()
            }
            while true {
                do {
                    guard let chunk = try stdoutHandle.read(upToCount: pipeReadChunkBytes), !chunk.isEmpty else {
                        break
                    }
                    stdoutBuf.append(chunk)
                } catch {
                    break
                }
            }
        }
        ioGroup.enter()
        subprocessQueue.async {
            defer {
                try? stderrHandle.close()
                ioGroup.leave()
            }
            while true {
                do {
                    guard let chunk = try stderrHandle.read(upToCount: pipeReadChunkBytes), !chunk.isEmpty else {
                        break
                    }
                    stderrBuf.append(chunk)
                } catch {
                    break
                }
            }
        }

        let timedOut = (done.wait(timeout: .now() + timeout) == .timedOut)
        if timedOut {
            let hostPID = getpid()
            let hostPGID = getpgrp()
            let canSignalGroup = ownsProcessGroup && childPID > 0 && childPID != hostPID && childPID != hostPGID && getpgid(childPID) == childPID
            if canSignalGroup {
                _ = kill(-childPID, SIGTERM)
            } else {
                process.terminate()
            }
            if done.wait(timeout: .now() + 0.5) == .timedOut {
                if canSignalGroup {
                    _ = kill(-childPID, SIGKILL)
                } else if childPID > 0 && childPID != hostPID {
                    _ = kill(childPID, SIGKILL)
                }
                _ = done.wait(timeout: .now() + 0.5)
            } else if canSignalGroup {
                _ = kill(-childPID, SIGKILL)
            }
        }
        _ = ioGroup.wait(timeout: .now() + 1.0)
        return (process.terminationStatus, stdoutBuf.snapshot(), stderrBuf.snapshot(), timedOut)
    }

}
