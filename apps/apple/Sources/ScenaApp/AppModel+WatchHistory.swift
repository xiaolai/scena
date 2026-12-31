import Foundation
import LibraryPlugin
import Observation
import PodcastsPlugin
import RatingsCore
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import StreamingChannelsPlugin
import TubeWallCore
import TubeWallPlugin
import UniformTypeIdentifiers
import AppKit
import WebChannelCore
import WebKit

extension AppModel {
    // MARK: - Unified Watch History

    func beginLocalPlaybackMeta(for url: URL, sourceKind: WatchSourceKind = .local, sourcePluginID: String = LibraryPlugin.pluginID) {
        if sourcePluginID != PodcastsPlugin.pluginID {
            restoreNonPodcastPlaybackRateIfNeeded()
        }
        let canonical = WatchHistoryStore.canonicalizePath(url.path)
        let entryID = WatchHistoryStore.localEntryID(for: canonical)
        let title = url.deletingPathExtension().lastPathComponent
        let folderName = url.deletingLastPathComponent().lastPathComponent
        let meta = ActivePlaybackMeta(
            entryID: entryID,
            sourceKind: sourceKind,
            sourcePluginID: sourcePluginID,
            resumeTarget: canonical,
            title: title.isEmpty ? url.lastPathComponent : title,
            subtitle: folderName.isEmpty ? nil : folderName,
            remoteArtworkURL: nil,
            lastLoggedAt: Date()
        )
        activePlaybackMeta = meta
        guard watchHistoryStore.shouldRecord(localPath: canonical) else { return }
        watchHistoryStore.record(
            id: meta.entryID,
            sourcePluginID: meta.sourcePluginID,
            sourceKind: meta.sourceKind,
            title: meta.title,
            subtitle: meta.subtitle,
            resumeTarget: meta.resumeTarget,
            incrementPlayCount: true
        )
        scheduleLocalThumbnailIfNeeded(entryID: meta.entryID, fileURL: URL(fileURLWithPath: canonical), preferredSeconds: nil)
    }

    func beginRemotePlaybackMeta(
        originalURL: URL,
        title: String?,
        duration: Double?,
        thumbnailURL: String?,
        sourcePluginID: String
    ) {
        if sourcePluginID != PodcastsPlugin.pluginID {
            restoreNonPodcastPlaybackRateIfNeeded()
        }
        let entryID = WatchHistoryStore.urlEntryID(for: originalURL.absoluteString)
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle: String
        if let cleanTitle, !cleanTitle.isEmpty {
            resolvedTitle = cleanTitle
        } else {
            resolvedTitle = originalURL.host ?? originalURL.absoluteString
        }
        let meta = ActivePlaybackMeta(
            entryID: entryID,
            sourceKind: .url,
            sourcePluginID: sourcePluginID,
            resumeTarget: WatchHistoryStore.normalizeRemoteURL(originalURL.absoluteString) ?? originalURL.absoluteString,
            title: resolvedTitle,
            subtitle: originalURL.host,
            remoteArtworkURL: thumbnailURL,
            lastLoggedAt: Date()
        )
        activePlaybackMeta = meta
        watchHistoryStore.record(
            id: meta.entryID,
            sourcePluginID: meta.sourcePluginID,
            sourceKind: meta.sourceKind,
            title: meta.title,
            subtitle: meta.subtitle,
            resumeTarget: meta.resumeTarget,
            artworkPathOrURL: meta.remoteArtworkURL,
            positionSeconds: 0,
            durationSeconds: duration,
            incrementPlayCount: true
        )
    }

    func recordActivePlaybackProgress(url: URL, time: Double, duration: Double, force: Bool) {
        let now = Date()
        if let meta = activePlaybackMeta {
            if !force && now.timeIntervalSince(meta.lastLoggedAt) < 5.0 {
                return
            }
            let isLocalMeta = meta.sourceKind == .local || (meta.sourceKind == .tubeWall && meta.resumeTarget.hasPrefix("/"))
            if isLocalMeta {
                guard url.isFileURL,
                      WatchHistoryStore.canonicalizePath(url.path) == meta.resumeTarget else {
                    return
                }
            } else if url.isFileURL {
                return
            }
            activePlaybackMeta?.lastLoggedAt = now
            let localPath = isLocalMeta ? meta.resumeTarget : nil
            guard watchHistoryStore.shouldRecord(localPath: localPath) else { return }
            let resolvedTitle = (session.currentURL != nil && !session.title.isEmpty) ? session.title : meta.title
            watchHistoryStore.record(
                id: meta.entryID,
                sourcePluginID: meta.sourcePluginID,
                sourceKind: meta.sourceKind,
                title: resolvedTitle,
                subtitle: meta.subtitle,
                resumeTarget: meta.resumeTarget,
                artworkPathOrURL: meta.remoteArtworkURL,
                positionSeconds: time,
                durationSeconds: duration > 0 ? duration : nil,
                watchedAt: now,
                incrementPlayCount: false,
                persistAsync: !force
            )
            if let localPath {
                scheduleLocalThumbnailIfNeeded(
                    entryID: meta.entryID,
                    fileURL: URL(fileURLWithPath: localPath),
                    preferredSeconds: time
                )
            }
        } else if url.isFileURL && !session.isSwitchingMedia && !force {
            beginLocalPlaybackMeta(for: url)
        }
    }

    func recordTubeWallHeroWatch(url: URL, title: String, position: Double, duration: Double) {
        if url.isFileURL {
            let canonical = WatchHistoryStore.canonicalizePath(url.path)
            guard watchHistoryStore.shouldRecord(localPath: canonical) else { return }
            let entryID = WatchHistoryStore.localEntryID(for: canonical)
            let isNew = watchHistoryStore.entry(id: entryID) == nil
            watchHistoryStore.record(
                id: entryID,
                sourcePluginID: TubeWallPlugin.pluginID,
                sourceKind: .tubeWall,
                title: title,
                subtitle: ScenaLocalized.historyTubeWallSource,
                resumeTarget: canonical,
                positionSeconds: position,
                durationSeconds: duration > 0 ? duration : nil,
                incrementPlayCount: isNew
            )
            scheduleLocalThumbnailIfNeeded(entryID: entryID, fileURL: URL(fileURLWithPath: canonical), preferredSeconds: position)
        } else {
            let entryID = WatchHistoryStore.urlEntryID(for: url.absoluteString)
            let isNew = watchHistoryStore.entry(id: entryID) == nil
            watchHistoryStore.record(
                id: entryID,
                sourcePluginID: TubeWallPlugin.pluginID,
                sourceKind: .tubeWall,
                title: title,
                subtitle: url.host ?? ScenaLocalized.historyTubeWallSource,
                resumeTarget: url.absoluteString,
                positionSeconds: position,
                durationSeconds: duration > 0 ? duration : nil,
                incrementPlayCount: isNew
            )
        }
    }

    private func scheduleLocalThumbnailIfNeeded(entryID: String, fileURL: URL, preferredSeconds: Double?) {
        guard watchHistoryStore.shouldRecord(localPath: fileURL.path) else { return }
        if let existing = watchHistoryStore.entry(id: entryID),
           watchHistoryStore.cachedThumbnailURL(for: existing) != nil {
            return
        }
        guard !inFlightHistoryThumbs.contains(entryID) else { return }
        inFlightHistoryThumbs.insert(entryID)
        let path = fileURL.path
        let isAudio = WatchHistoryThumbnailer.audioArtworkExtensions.contains(fileURL.pathExtension.lowercased())
        let provenance = isAudio ? "embedded_artwork" : "snapshot"
        let aspect: String? = isAudio ? WebChannelCoverAspect.square.rawValue : nil
        Task { @MainActor [weak self] in
            defer { self?.inFlightHistoryThumbs.remove(entryID) }
            guard let self, self.watchHistoryStore.shouldRecord(localPath: path) else { return }
            if let png = await WatchHistoryThumbnailer.generatePNGData(url: fileURL, preferredSeconds: preferredSeconds) {
                self.watchHistoryStore.saveThumbnailPNG(
                    png,
                    forEntryID: entryID,
                    localPath: path,
                    coverAspect: aspect,
                    coverProvenance: provenance
                )
            }
        }
    }

    func scheduleWebChannelThumbnailIfNeeded(
        item: ParsedWebChannelWatchItem,
        videoRect: CGRect?,
        webView: WKWebView
    ) {
        guard !watchHistoryStore.isHistoryPaused, !isChannelSecret(item.pluginID) else { return }
        let entryID = WatchHistoryStore.channelEntryID(pluginID: item.pluginID, contentID: item.contentID)
        guard let existing = watchHistoryStore.entry(id: entryID),
              !inFlightHistoryThumbs.contains(entryID) else {
            return
        }
        let descriptor = webChannelDescriptor(for: item.pluginID)
        let config = descriptor?.resolvedRecentlyEnjoyed
        let aspect = config?.coverAspect ?? .landscape
        let existingHasCachedThumb = watchHistoryStore.cachedThumbnailURL(for: existing) != nil
        let existingRank = WatchHistoryStore.effectiveCoverProvenanceRank(for: existing)
        let sourceURL = webView.url ?? item.canonicalURL
        let templateURL: URL? = {
            guard let config, config.coverStrategies.contains(.urlTemplate) else { return nil }
            return WebChannelCoverResolver.resolveTemplateCoverURL(for: sourceURL, templates: config.coverURLTemplates)
                ?? WebChannelCoverResolver.resolveTemplateCoverURL(for: item.canonicalURL, templates: config.coverURLTemplates)
        }()
        let domArtworkURL = item.artworkURL.flatMap { WebChannelNavigationPolicy.validatedHTTPSURL($0) }
        let domProvenance = item.artworkStrategy ?? "og_image"

        var candidates: [(url: URL, provenance: String)] = []
        if let templateURL {
            candidates.append((url: templateURL, provenance: "url_template"))
        }
        if let domArtworkURL, domArtworkURL != templateURL {
            candidates.append((url: domArtworkURL, provenance: domProvenance))
        }

        let bestCandidateRank = candidates.map { WatchHistoryStore.coverProvenanceRank($0.provenance) }.max() ?? 0
        if existingHasCachedThumb && (existingRank >= WatchHistoryStore.coverProvenanceRank("url_template") || bestCandidateRank <= existingRank) {
            return
        }

        let referer = descriptor.flatMap { desc -> URL? in
            let activeRegion = webChannelPool.state(for: desc).activeRegionID
            return WebChannelCoverResolver.refererURL(
                for: desc,
                policy: desc.resolvedRecentlyEnjoyed.refererPolicy,
                selectedRegionID: activeRegion
            )
        }
        let allowsSnapshot = WebChannelCoverResolver.allowsWebViewSnapshot(for: descriptor, url: sourceURL)
            && WebChannelCoverResolver.allowsWebViewSnapshot(for: descriptor, url: item.canonicalURL)
        let maxBounds = Self.thumbnailBounds(for: aspect)

        inFlightHistoryThumbs.insert(entryID)
        Task { @MainActor [weak self, weak webView] in
            defer { self?.inFlightHistoryThumbs.remove(entryID) }
            guard let self, !self.watchHistoryStore.isHistoryPaused else { return }

            // Path 1: Declarative urlTemplate / extracted HTTPS artwork ordered by contract priority.
            for candidate in candidates {
                let candidateRank = WatchHistoryStore.coverProvenanceRank(candidate.provenance)
                if existingHasCachedThumb && candidateRank <= existingRank {
                    continue
                }
                if let rawData = await WebHistoryPosterFetcher.fetchImageData(from: candidate.url, referer: referer) {
                    let png = await Task.detached(priority: .utility) { () -> Data? in
                        guard let cg = WebHistoryThumbnailValidator.decodeCGImage(from: rawData),
                              WebHistoryThumbnailValidator.isUsableThumbnail(cg) else {
                            return nil
                        }
                        return WebHistoryThumbnailValidator.encodeResizedPNG(
                            cg,
                            maxWidth: maxBounds.width,
                            maxHeight: maxBounds.height
                        )
                    }.value
                    if let png {
                        self.watchHistoryStore.saveThumbnailPNG(
                            png,
                            forEntryID: entryID,
                            localPath: nil,
                            coverAspect: aspect.rawValue,
                            coverProvenance: candidate.provenance
                        )
                        return
                    }
                }
            }

            // Path 2: Live WKWebView snapshot cropped to the playing <video> rect (strictly when contract allows).
            guard !existingHasCachedThumb,
                  allowsSnapshot,
                  let webView,
                  webView.window != nil,
                  !webView.isHidden,
                  webView.bounds.width >= 32,
                  webView.bounds.height >= 32 else {
                return
            }
            let configSnapshot = WKSnapshotConfiguration()
            if let rawRect = videoRect {
                let zoom = CGFloat(max(0.5, webView.pageZoom))
                let scaled = CGRect(
                    x: rawRect.origin.x * zoom,
                    y: rawRect.origin.y * zoom,
                    width: rawRect.size.width * zoom,
                    height: rawRect.size.height * zoom
                )
                let clamped = scaled.intersection(webView.bounds)
                if !clamped.isNull && clamped.width >= 64 && clamped.height >= 36 {
                    configSnapshot.rect = clamped
                } else {
                    configSnapshot.rect = webView.bounds
                }
            } else {
                configSnapshot.rect = webView.bounds
            }
            configSnapshot.snapshotWidth = NSNumber(value: WebHistoryThumbnailValidator.defaultMaxWidth)
            configSnapshot.afterScreenUpdates = false

            let snapshotImage: NSImage? = await withCheckedContinuation { continuation in
                webView.takeSnapshot(with: configSnapshot) { image, _ in
                    continuation.resume(returning: image)
                }
            }
            guard let snapshotImage else { return }
            var proposedRect = CGRect(origin: .zero, size: snapshotImage.size)
            guard let cgImage = snapshotImage.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
                return
            }
            let png = await Task.detached(priority: .utility) { () -> Data? in
                guard WebHistoryThumbnailValidator.isUsableThumbnail(cgImage) else {
                    return nil
                }
                return WebHistoryThumbnailValidator.encodeResizedPNG(cgImage)
            }.value
            if let png {
                self.watchHistoryStore.saveThumbnailPNG(
                    png,
                    forEntryID: entryID,
                    localPath: nil,
                    coverAspect: aspect.rawValue,
                    coverProvenance: "snapshot"
                )
            }
        }
    }

    static func thumbnailBounds(for aspect: WebChannelCoverAspect) -> (width: Int, height: Int) {
        switch aspect {
        case .landscape:
            return (WebHistoryThumbnailValidator.defaultMaxWidth, WebHistoryThumbnailValidator.defaultMaxHeight)
        case .poster:
            return (400, 600)
        case .square:
            return (480, 480)
        }
    }

    public func resumeHistoryEntry(_ entry: WatchHistoryEntry) {
        switch entry.sourceKind {
        case .webChannel:
            guard isChannelVisible(entry.sourcePluginID) else { return }
            guard let url = WebChannelNavigationPolicy.validatedHTTPSURL(entry.resumeTarget) else { return }
            let targetLower = entry.sourcePluginID.lowercased()
            if let channel = visibleWebChannels.first(where: {
                $0.id.lowercased() == targetLower || $0.descriptor.id.lowercased() == targetLower
            }) {
                selectWebChannel(pluginID: channel.id)
                _ = webChannelPool.openURL(url, for: channel.descriptor)
            } else {
                NSWorkspace.shared.open(url)
            }
        case .url:
            let startAt = entry.isCompleted ? nil : entry.positionSeconds
            resolveURLTask?.cancel()
            resolveURLTask = Task { @MainActor [weak self] in
                await self?.openRemoteURL(entry.resumeTarget, closeSheetOnSuccess: false, startAt: startAt)
            }
        case .local, .tubeWall:
            if entry.isLocalFile {
                guard FileManager.default.fileExists(atPath: entry.resumeTarget) else {
                    missingFileEntry = entry
                    missingFileName = URL(fileURLWithPath: entry.resumeTarget).lastPathComponent
                    statusMessage = ScenaLocalized.alertFileNotFoundTitle(URL(fileURLWithPath: entry.resumeTarget).lastPathComponent)
                    return
                }
                cancelPendingURLResolution()
                let url = URL(fileURLWithPath: entry.resumeTarget)
                let startAt = entry.isCompleted ? nil : entry.positionSeconds
                session.open(url: url, autoPlay: true, startAt: startAt)
                beginLocalPlaybackMeta(for: url, sourceKind: entry.sourceKind, sourcePluginID: entry.sourcePluginID)
                workspaceMode = .cinema
                selectedSidebarID = Self.nowPlayingSidebarID
                hudVisible = true
            } else {
                resolveURLTask?.cancel()
                resolveURLTask = Task { @MainActor [weak self] in
                    await self?.openRemoteURL(entry.resumeTarget, closeSheetOnSuccess: false, startAt: entry.positionSeconds)
                }
            }
        }
    }

    public func addHiddenHistoryFolder(_ folderPath: String) {
        let purgedIDs = watchHistoryStore.addHiddenFolder(folderPath)
        for id in purgedIDs {
            clearHistoryAttemptCache(forEntryID: id)
        }
    }

    public func hideFolderFromHistory(for entry: WatchHistoryEntry) {
        guard entry.isLocalFile else { return }
        let folderPath = URL(fileURLWithPath: entry.resumeTarget).deletingLastPathComponent().path
        addHiddenHistoryFolder(folderPath)
        libraryPlugin.store.refreshHiddenPrivacy()
        tubeWallPlugin.controller.refreshSources()
    }

    public func openLocalVideoInVideoWall(_ url: URL) {
        guard pluginManager.isEnabled(TubeWallPlugin.pluginID) else { return }
        selectTubeWall()
        tubeWallPlugin.controller.enqueueLocalVideoAndFocus(url)
    }

    public func sendActiveWebChannelToVideoWall() {
        guard let descriptor = activeWebChannelDescriptor,
              let url = activeWebChannelState?.currentURL ?? descriptor.effectiveHomeURL(selectedRegionID: activeWebChannelState?.activeRegionID),
              pluginManager.isEnabled(TubeWallPlugin.pluginID) else {
            return
        }
        selectTubeWall()
        tubeWallPlugin.controller.submitStreamURL(url.absoluteString)
    }

    public func revealHistoryEntryInFinder(_ entry: WatchHistoryEntry) {
        guard entry.isLocalFile else { return }
        let url = URL(fileURLWithPath: entry.resumeTarget)
        guard FileManager.default.fileExists(atPath: url.path) else {
            missingFileEntry = entry
            missingFileName = url.lastPathComponent
            statusMessage = ScenaLocalized.alertFileNotFoundTitle(url.lastPathComponent)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @MainActor
    func presentOpenPanel(
        _ panel: NSOpenPanel,
        lockKey: String,
        completion: @escaping @MainActor (NSApplication.ModalResponse, [URL]) -> Void
    ) {
        // Lock HUD synchronously before dispatching onto the next main-queue turn so
        // Lights-Down auto-hide cannot race with SwiftUI Menu / NSMenu dismissal.
        setHUDInteractionLocked(true, for: lockKey)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let finish: @MainActor (NSApplication.ModalResponse, [URL]) -> Void = { [weak self] response, urls in
                self?.setHUDInteractionLocked(false, for: lockKey)
                completion(response, urls)
            }
            if let presenter = self.openPanelPresenter {
                presenter(panel, finish)
                return
            }
            NSApp?.activate(ignoringOtherApps: true)
            if let hostWindow = NSApp?.keyWindow ?? NSApp?.mainWindow,
               hostWindow.attachedSheet == nil {
                panel.beginSheetModal(for: hostWindow) { response in
                    let urls = panel.urls
                    Task { @MainActor in
                        finish(response, urls)
                    }
                }
            } else {
                let response = panel.runModal()
                finish(response, panel.urls)
            }
        }
    }

    public func promptAddHiddenFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = ScenaLocalized.panelHideFolder
        panel.message = ScenaLocalized.panelHideFolderMessage
        presentOpenPanel(panel, lockKey: "open-panel-hidden-folder") { [weak self] response, urls in
            guard response == .OK, let url = urls.first, let self else { return }
            self.addHiddenHistoryFolder(url.path)
            self.libraryPlugin.store.refreshHiddenPrivacy()
            self.tubeWallPlugin.controller.refreshSources()
        }
    }

    public func locateMissingHistoryEntry(_ entry: WatchHistoryEntry) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = Self.supportedOpenContentTypes()
        panel.prompt = ScenaLocalized.panelLocate
        presentOpenPanel(panel, lockKey: "open-panel-locate-missing") { [weak self] response, urls in
            guard response == .OK, let url = urls.first, let self else { return }
            self.removeHistoryEntry(id: entry.id)
            self.openURL(url)
        }
    }

}
