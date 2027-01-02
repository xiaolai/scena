import AppKit
import Foundation
import RatingsCore
import ScenaDesignSystem
import ScenaEngine
import TubeWallPlugin

extension AppModel {
    func installNowPlayingHandlers() {
        var handlers = NowPlayingHandlers()
        handlers.onPlay = { [weak self] in
            self?.session.play()
        }
        handlers.onPause = { [weak self] in
            self?.session.pause()
        }
        handlers.onTogglePlayPause = { [weak self] in
            self?.session.togglePlayPause()
        }
        handlers.onSeek = { [weak self] time in
            self?.session.seek(to: time)
        }
        handlers.onSkip = { [weak self] delta in
            self?.skipWithOSD(by: delta)
        }
        handlers.onNextTrack = { [weak self] in
            self?.playNextInQueue()
        }
        handlers.onPreviousTrack = { [weak self] in
            self?.playPreviousInQueue()
        }
        handlers.onChangeRate = { [weak self] rate in
            self?.session.setRate(rate)
        }
        nowPlayingController.install(handlers: handlers)
    }

    public func syncNowPlaying() {
        let modeName: String
        switch workspaceMode {
        case .cinema:
            modeName = "cinema"
        case .library:
            modeName = "library"
        case .recentlyWatched:
            modeName = "recentlyWatched"
        case .stage(let pluginID) where pluginID == TubeWallPlugin.pluginID:
            modeName = "wall"
        case .stage:
            modeName = "stage"
        case .webChannel:
            modeName = "webChannel"
        }
        let activeWebID: String?
        if let descID = activeWebChannelDescriptor?.id {
            activeWebID = descID
        } else if case .webChannel(let pluginID) = workspaceMode {
            activeWebID = pluginID
        } else {
            activeWebID = webChannelPool.audiblePlayingChannelIDs.sorted().first
        }
        let request = ScenaArbitrateNowPlayingRequest(
            workspaceMode: modeName,
            cinemaHasItem: session.currentURL != nil,
            cinemaIsPlaying: session.isPlaying,
            webChannelAudiblePlaying: webChannelPool.isAnyAudibleChannelPlaying,
            activeWebChannelId: activeWebID,
            wallAudiblePlaying: tubeWallPlugin.controller.isAnyTilePlaying && !tubeWallPlugin.controller.globalMuted
        )
        let arbitration: ScenaArbitrateNowPlayingResponse
        do {
            arbitration = try ScenaCoreBridge.requireShared().arbitrateNowPlaying(request)
        } catch {
            arbitration = ScenaArbitrateNowPlayingResponse(
                owner: .none,
                ownerChannelId: nil,
                playbackState: .stopped,
                shouldClearNativeCenter: true
            )
        }
        guard let url = session.currentURL,
              !arbitration.shouldClearNativeCenter,
              arbitration.owner == .cinema else {
            nowPlayingController.sync(
                mediaURL: session.currentURL,
                metadata: nil,
                arbitration: arbitration,
                isPrivateSession: session.queue.isCurrentSessionPrivate
            )
            return
        }
        let meta = NowPlayingMetadata(
            title: session.title,
            artist: session.mediaInfo?.artist,
            album: session.mediaInfo?.album,
            artworkData: session.artworkData,
            duration: session.duration,
            elapsedTime: session.currentTime,
            playbackRate: session.rate,
            isPlaying: arbitration.playbackState == .playing,
            isAudioOnly: session.isAudioOnly,
            hasNext: session.queue.hasNext,
            hasPrevious: session.queue.hasPrevious
        )
        nowPlayingController.sync(
            mediaURL: url,
            metadata: meta,
            arbitration: arbitration,
            isPrivateSession: session.queue.isCurrentSessionPrivate
        )
    }

    public func setAutoNextEnabled(_ enabled: Bool) {
        session.queue.autoNextEnabled = enabled
        userDefaults.set(enabled, forKey: Self.autoNextEpisodeDefaultsKey)
    }

    public func playQueueItem(_ item: PlaybackQueueItem) {
        cancelPendingURLResolution()
        if let match = podcastsPlugin.store.findEpisode(byPlaybackURL: item.url) {
            _ = session.queue.selectItem(id: item.id)
            playPodcastEpisode(match.0, show: match.1, preserveExplicitQueue: true)
            return
        }
        restoreNonPodcastPlaybackRateIfNeeded()
        _ = session.queue.selectItem(id: item.id)
        if item.url.isFileURL {
            session.open(url: item.url, autoPlay: true, preserveExplicitQueue: true)
            beginLocalPlaybackMeta(for: item.url)
            workspaceMode = .cinema
            selectedSidebarID = Self.nowPlayingSidebarID
            hudVisible = true
            showOSD(systemImage: "play.fill", text: item.title)
        } else {
            openQueuedRemoteURL(item.url, title: item.title)
        }
    }

    public func removeQueueItem(id: String) {
        let wasCurrent = (session.queue.currentItem?.id == id)
        let wasPlaying = session.isPlaying
        guard session.queue.remove(id: id) != nil else { return }
        if wasCurrent {
            if let replacement = session.queue.currentItem {
                cancelPendingURLResolution()
                restoreNonPodcastPlaybackRateIfNeeded()
                if replacement.url.isFileURL {
                    session.open(url: replacement.url, autoPlay: wasPlaying, preserveExplicitQueue: true)
                    beginLocalPlaybackMeta(for: replacement.url)
                } else {
                    openQueuedRemoteURL(replacement.url, title: replacement.title)
                }
            } else {
                session.close()
            }
        }
    }

    private func openQueuedRemoteURL(_ url: URL, title: String) {
        Task { @MainActor [weak self] in
            await self?.openRemoteURL(
                url.absoluteString,
                closeSheetOnSuccess: false,
                revealSheetOnError: false,
                preserveExplicitQueue: true
            )
        }
        showOSD(systemImage: "play.fill", text: title)
    }

    public func playNextInQueue() {
        guard let next = session.queue.stepNext() else { return }
        playQueueItem(next)
    }

    public func playPreviousInQueue() {
        guard let prev = session.queue.stepPrevious() else { return }
        playQueueItem(prev)
    }

    public func previousChapterWithOSD() {
        guard let ch = session.previousChapter() else { return }
        showOSD(systemImage: "backward.end.fill", text: ch.title)
    }

    public func nextChapterWithOSD() {
        guard let ch = session.nextChapter() else { return }
        showOSD(systemImage: "forward.end.fill", text: ch.title)
    }

    public func setLoopPointAWithOSD() {
        if session.setLoopPointA(), let a = session.abLoop.pointA {
            showOSD(systemImage: "repeat", text: "A: \(TimeFormatter.clockString(a))")
        }
    }

    public func setLoopPointBWithOSD() {
        if session.setLoopPointB(), let b = session.abLoop.pointB {
            showOSD(systemImage: "repeat", text: "B: \(TimeFormatter.clockString(b))")
        } else {
            showOSD(systemImage: "exclamationmark.circle", text: ScenaLocalized.abLoopTooShort)
        }
    }

    public func clearABLoopWithOSD() {
        session.clearABLoop()
        showOSD(systemImage: "repeat", text: ScenaLocalized.abLoopClear)
    }

    public func captureFrameScreenshot(copyToClipboard: Bool) {
        guard let url = session.currentURL else { return }
        let title = session.title
        let timestamp = session.currentTime
        var subtitleLines: [String] = []
        if screenshotIncludeSubtitles {
            if let sec = session.activeSecondaryCueText, !sec.isEmpty {
                subtitleLines.append(sec)
            }
            if let pri = session.activeSubtitleText, !pri.isEmpty {
                subtitleLines.append(pri)
            }
        }
        let appearanceSnapshot = subtitleAppearance
        let isMPV = (session.activeBackendKind == .libmpv)
        let capturedMPVFrame: CGImage? = isMPV ? session.mpvBackend.captureCurrentFrame() : nil
        Task { @MainActor [weak self] in
            do {
                let result: FrameScreenshotResult
                if isMPV {
                    guard let capturedMPVFrame else {
                        throw FrameScreenshotError.frameDecodeFailed("libmpv did not return a video frame.")
                    }
                    result = try FrameScreenshotExporter.capture(
                        image: capturedMPVFrame,
                        title: title,
                        at: timestamp,
                        saveToDisk: !copyToClipboard,
                        subtitleLines: subtitleLines,
                        appearance: appearanceSnapshot
                    )
                } else {
                    result = try await FrameScreenshotExporter.capture(
                        url: url,
                        title: title,
                        at: timestamp,
                        saveToDisk: !copyToClipboard,
                        subtitleLines: subtitleLines,
                        appearance: appearanceSnapshot
                    )
                }
                guard let self else { return }
                if copyToClipboard {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setData(result.pngData, forType: .png)
                    self.showOSD(systemImage: "doc.on.clipboard", text: ScenaLocalized.screenshotCopied)
                } else {
                    self.showOSD(systemImage: "camera.fill", text: ScenaLocalized.screenshotSaved)
                    if let outURL = result.url {
                        self.statusMessage = outURL.lastPathComponent
                    }
                }
            } catch {
                self?.showOSD(systemImage: "exclamationmark.triangle.fill", text: ScenaLocalized.osdScreenshotFailed)
                self?.statusMessage = error.localizedDescription
            }
        }
    }
}
