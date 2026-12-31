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
    static func supportedOpenContentTypes() -> [UTType] {
        var types: [UTType] = [.movie, .audiovisualContent, .audio, .mpeg4Movie, .quickTimeMovie, .mp3, .mpeg4Audio, .wav, .aiff]
        for ext in ["flac", "m4b", "caf", "alac", "mkv", "webm", "avi", "flv", "wmv", "ogv", "m2ts", "ts"] {
            if let utType = UTType(filenameExtension: ext), !types.contains(utType) {
                types.append(utType)
            }
        }
        return types
    }

    public static func supportedSubtitleContentTypes() -> [UTType] {
        var types: [UTType] = []
        var seen = Set<String>()
        func appendUnique(_ type: UTType) {
            if seen.insert(type.identifier).inserted {
                types.append(type)
            }
        }
        for ext in ["srt", "vtt", "ass", "ssa"] {
            for utType in UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: nil) {
                appendUnique(utType)
            }
            if let fallback = UTType(filenameExtension: ext) {
                appendUnique(fallback)
            }
        }
        return types
    }

    public func promptOpenFile() {
        let panel = NSOpenPanel()
        let inTubeWall = (workspaceMode == .stage(pluginID: TubeWallPlugin.pluginID))
        panel.canChooseFiles = true
        panel.canChooseDirectories = inTubeWall
        panel.allowsMultipleSelection = !inTubeWall
        panel.allowedContentTypes = Self.supportedOpenContentTypes()
        panel.prompt = ScenaLocalized.actionOpen
        presentOpenPanel(panel, lockKey: "open-panel-file") { [weak self] response, urls in
            guard response == .OK, let self else { return }
            if inTubeWall, let first = urls.first {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir) && isDir.boolValue {
                    Task { @MainActor [weak self] in
                        await self?.tubeWallPlugin.controller.addManualFolderAsync(first)
                    }
                    return
                }
            }
            self.openDroppedURLs(urls)
        }
    }

    public func openDroppedURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var mediaFiles: [URL] = []
        var subtitles: [URL] = []
        var folders: [URL] = []
        var remotes: [URL] = []
        for url in urls {
            if url.scheme?.lowercased() == "scena" {
                _ = handleDeepLink(url)
                continue
            }
            if !url.isFileURL {
                if let remote = ExternalStdioPlugin.validatedHTTPURL(url.absoluteString) {
                    remotes.append(remote)
                }
                continue
            }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                folders.append(url)
            } else if SubtitleFormat.isSubtitleFile(url) {
                subtitles.append(url)
            } else {
                mediaFiles.append(url)
            }
        }

        if let folder = folders.first, mediaFiles.isEmpty && remotes.isEmpty {
            openURL(folder)
        } else if !mediaFiles.isEmpty || !remotes.isEmpty {
            let existing = mediaFiles.filter { FileManager.default.fileExists(atPath: $0.path) }
            if !mediaFiles.isEmpty && existing.isEmpty && remotes.isEmpty {
                missingFileEntry = nil
                missingFileName = mediaFiles.first?.lastPathComponent
                return
            }
            let sorted = existing.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            let combinedQueue = sorted + remotes
            if combinedQueue.count > 1 {
                cancelPendingURLResolution()
                if let firstLocal = sorted.first {
                    session.queue.setExplicitItems(combinedQueue, startAt: 0, hiddenFolderPaths: watchHistoryStore.hiddenFolderPaths)
                    session.open(url: firstLocal, autoPlay: true, preserveExplicitQueue: true)
                    beginLocalPlaybackMeta(for: firstLocal)
                    workspaceMode = .cinema
                    selectedSidebarID = Self.nowPlayingSidebarID
                    hudVisible = true
                } else if let firstRemote = remotes.first {
                    // Defer replacing the active queue until remote validation/resolution succeeds.
                    resolveURLTask = Task { @MainActor [weak self] in
                        await self?.openRemoteURL(
                            firstRemote.absoluteString,
                            closeSheetOnSuccess: true,
                            revealSheetOnError: true,
                            preserveExplicitQueue: true,
                            pendingExplicitQueue: combinedQueue
                        )
                    }
                }
            } else if let firstLocal = sorted.first {
                openURL(firstLocal)
            } else if let remote = remotes.first {
                resolveURLTask?.cancel()
                resolveURLTask = Task { @MainActor [weak self] in
                    await self?.openRemoteURL(remote.absoluteString, closeSheetOnSuccess: true, revealSheetOnError: true)
                }
            }
        }
        for sub in subtitles {
            loadSubtitle(url: sub)
        }
    }

    @discardableResult
    public func handleDeepLink(_ url: URL) -> Bool {
        let parsed: [String: Any]
        if let bridge = ScenaCoreBridge.shared,
           let res = try? bridge.dispatch(
               op: "deeplink.parse",
               payload: ["raw": url.absoluteString, "tabLayout": "apple"]
           ) {
            parsed = res
        } else {
            return false
        }
        guard (parsed["valid"] as? Bool) == true,
              let routeID = (parsed["rawRoute"] as? String)?.lowercased(),
              !routeID.isEmpty else {
            return false
        }

        switch routeID {
        case "main-shell", "library":
            guard pluginManager.isEnabled(LibraryPlugin.pluginID) else { return false }
            workspaceMode = .library
            selectedSidebarID = LibraryPlugin.allVideosSidebarID
            return true
        case "library-detail-sheet":
            guard pluginManager.isEnabled(LibraryPlugin.pluginID),
                  !libraryPlugin.store.folderURLs.isEmpty
            else { return false }
            if let first = libraryPlugin.store.visibleItems.first {
                workspaceMode = .library
                selectedSidebarID = LibraryPlugin.allVideosSidebarID
                libraryPlugin.store.pendingDeepLinkSheet = nil
                libraryPlugin.store.activeFixMatchItemID = nil
                libraryPlugin.store.activeDetailItemID = first.id
                return true
            }
            guard libraryPlugin.store.isScanning else { return false }
            workspaceMode = .library
            selectedSidebarID = LibraryPlugin.allVideosSidebarID
            libraryPlugin.store.activeFixMatchItemID = nil
            libraryPlugin.store.pendingDeepLinkSheet = .detail
            return true
        case "fix-match-sheet":
            guard pluginManager.isEnabled(LibraryPlugin.pluginID),
                  !libraryPlugin.store.folderURLs.isEmpty
            else { return false }
            if let first = libraryPlugin.store.visibleItems.first {
                workspaceMode = .library
                selectedSidebarID = LibraryPlugin.allVideosSidebarID
                libraryPlugin.store.pendingDeepLinkSheet = nil
                libraryPlugin.store.activeDetailItemID = nil
                libraryPlugin.store.activeFixMatchItemID = first.id
                return true
            }
            guard libraryPlugin.store.isScanning else { return false }
            workspaceMode = .library
            selectedSidebarID = LibraryPlugin.allVideosSidebarID
            libraryPlugin.store.activeDetailItemID = nil
            libraryPlugin.store.pendingDeepLinkSheet = .fixMatch
            return true
        case "podcasts":
            guard pluginManager.isEnabled(PodcastsPlugin.pluginID) else { return false }
            workspaceMode = .stage(pluginID: PodcastsPlugin.pluginID)
            selectedSidebarID = PodcastsPlugin.stageSidebarID
            return true
        case "add-podcast-feed-sheet":
            guard pluginManager.isEnabled(PodcastsPlugin.pluginID) else { return false }
            workspaceMode = .stage(pluginID: PodcastsPlugin.pluginID)
            selectedSidebarID = PodcastsPlugin.stageSidebarID
            isPodcastAddFeedSheetPresented = true
            return true
        case "tubewall":
            guard pluginManager.isEnabled(TubeWallPlugin.pluginID) else { return false }
            workspaceMode = .stage(pluginID: TubeWallPlugin.pluginID)
            selectedSidebarID = TubeWallPlugin.stageSidebarID
            return true
        case "wall-shortcuts":
            guard pluginManager.isEnabled(TubeWallPlugin.pluginID) else { return false }
            workspaceMode = .stage(pluginID: TubeWallPlugin.pluginID)
            selectedSidebarID = TubeWallPlugin.stageSidebarID
            tubeWallPlugin.controller.isShortcutsPopoverPresented = true
            return true
        case "wall-stream-url-sheet":
            guard pluginManager.isEnabled(TubeWallPlugin.pluginID) else { return false }
            workspaceMode = .stage(pluginID: TubeWallPlugin.pluginID)
            selectedSidebarID = TubeWallPlugin.stageSidebarID
            tubeWallPlugin.controller.isStreamSheetPresented = true
            return true
        case "open-url-sheet":
            workspaceMode = .library
            selectedSidebarID = LibraryPlugin.allVideosSidebarID
            promptOpenURL()
            return true
        case "settings-tab-1":
            selectedSettingsTab = .general
            shouldOpenSettingsOnLaunch = true
            return true
        case "settings-tab-2":
            selectedSettingsTab = .playback
            shouldOpenSettingsOnLaunch = true
            return true
        case "settings-tab-3":
            selectedSettingsTab = .channels
            shouldOpenSettingsOnLaunch = true
            return true
        case "settings-tab-channels":
            selectedSettingsTab = .channels
            shouldOpenSettingsOnLaunch = true
            return true
        case "settings-tab-plugins", "settings-tab-5":
            selectedSettingsTab = .plugins
            shouldOpenSettingsOnLaunch = true
            return true
        case "add-web-channel-sheet":
            selectedSettingsTab = .channels
            configuringWebChannelDescriptor = nil
            isAddWebChannelSheetPresented = true
            shouldOpenSettingsOnLaunch = true
            return true
        case "channel-configuration-sheet":
            guard !(isAddWebChannelSheetPresented && addWebChannelSheetHasDraft),
                  let firstChannel = webChannelsPlugin.catalogStore.orderedChannels.first?.descriptor else {
                return false
            }
            selectedSettingsTab = .channels
            isAddWebChannelSheetPresented = false
            configuringWebChannelDescriptor = firstChannel
            shouldOpenSettingsOnLaunch = true
            return true
        case "settings-tab-4":
            selectedSettingsTab = .videoWall
            shouldOpenSettingsOnLaunch = true
            return true
        case "settings-tab-ratings", "settings-tab-6":
            selectedSettingsTab = .ratings
            shouldOpenSettingsOnLaunch = true
            return true
        case "rename-collection-sheet":
            guard pluginManager.isEnabled(TubeWallPlugin.pluginID),
                  tubeWallPlugin.controller.pendingRenameCollection == nil,
                  let firstCollection = tubeWallPlugin.controller.knownCollections.first
            else { return false }
            selectedSettingsTab = .videoWall
            tubeWallPlugin.controller.pendingRenameCollection = firstCollection
            shouldOpenSettingsOnLaunch = true
            return true
        default:
            return false
        }
    }

    public func promptOpenURL(prefill: String = "") {
        openURLError = nil
        if !prefill.isEmpty {
            openURLDraft = prefill
        }
        isOpenURLSheetPresented = true
    }

    func cancelPendingURLResolution() {
        resolveURLTask?.cancel()
        resolveURLTask = nil
        resolveURLToken = nil
        isResolvingURL = false
        openURLError = nil
    }

    public func cancelOpenURLResolution() {
        cancelPendingURLResolution()
        isOpenURLSheetPresented = false
    }

    public func submitOpenURL(_ raw: String) {
        resolveURLTask?.cancel()
        resolveURLTask = Task { @MainActor [weak self] in
            await self?.openRemoteURL(raw, closeSheetOnSuccess: true)
        }
    }

    public func openRemoteURL(
        _ raw: String,
        closeSheetOnSuccess: Bool = true,
        startAt: Double? = nil,
        revealSheetOnError: Bool = false,
        preserveExplicitQueue: Bool = false,
        pendingExplicitQueue: [URL]? = nil
    ) async {
        let token = UUID()
        resolveURLToken = token
        defer {
            if resolveURLToken == token {
                isResolvingURL = false
                resolveURLTask = nil
                resolveURLToken = nil
            }
        }

        guard let url = ExternalStdioPlugin.validatedHTTPURL(raw) else {
            let message = "Enter a valid http:// or https:// URL."
            openURLError = message
            isResolvingURL = false
            if revealSheetOnError {
                isOpenURLSheetPresented = true
                showOSD(systemImage: "exclamationmark.triangle", text: message)
            } else if !closeSheetOnSuccess {
                session.engineDidEncounterError(message)
            }
            return
        }

        openURLDraft = url.absoluteString
        openURLError = nil
        isResolvingURL = true

        if XiaoyuzhouEpisodeResolver.episodeID(from: url) != nil {
            do {
                if let episode = try await XiaoyuzhouEpisodeResolver.resolve(url) {
                    guard !Task.isCancelled, resolveURLToken == token else { return }
                    if let pendingExplicitQueue, pendingExplicitQueue.count > 1 {
                        session.queue.setExplicitItems(pendingExplicitQueue, startAt: 0, hiddenFolderPaths: watchHistoryStore.hiddenFolderPaths)
                    }
                    session.open(
                        url: episode.audioURL,
                        autoPlay: true,
                        startAt: startAt,
                        displayTitle: episode.title,
                        preserveExplicitQueue: preserveExplicitQueue || (pendingExplicitQueue != nil)
                    )
                    beginRemotePlaybackMeta(
                        originalURL: url,
                        title: episode.title,
                        duration: nil,
                        thumbnailURL: episode.artworkURL?.absoluteString,
                        sourcePluginID: XiaoyuzhouEpisodeResolver.sourceID
                    )
                    workspaceMode = .cinema
                    selectedSidebarID = Self.nowPlayingSidebarID
                    hudVisible = true
                    statusMessage = episode.title ?? "Xiaoyuzhou"
                    if closeSheetOnSuccess {
                        isOpenURLSheetPresented = false
                    }
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, resolveURLToken == token else { return }
                openURLError = error.localizedDescription
                if revealSheetOnError {
                    isOpenURLSheetPresented = true
                    showOSD(systemImage: "exclamationmark.triangle", text: error.localizedDescription)
                } else if !closeSheetOnSuccess {
                    session.engineDidEncounterError(error.localizedDescription)
                }
                return
            }
        }

        if !pluginManager.urlResolverPlugins.isEmpty {
            do {
                if let resolvedOutcome = try await pluginManager.resolveURL(url, maxHeight: 1080) {
                    guard !Task.isCancelled, resolveURLToken == token else { return }
                    guard let streamURL = ExternalStdioPlugin.validatedHTTPURL(resolvedOutcome.resolved.streamURL) else {
                        let message = "Resolver returned an invalid stream URL."
                        openURLError = message
                        if revealSheetOnError {
                            isOpenURLSheetPresented = true
                            showOSD(systemImage: "exclamationmark.triangle", text: message)
                        } else if !closeSheetOnSuccess {
                            session.engineDidEncounterError(message)
                        }
                        return
                    }
                    if let pendingExplicitQueue, pendingExplicitQueue.count > 1 {
                        session.queue.setExplicitItems(pendingExplicitQueue, startAt: 0, hiddenFolderPaths: watchHistoryStore.hiddenFolderPaths)
                    }
                    session.open(
                        url: streamURL,
                        autoPlay: true,
                        startAt: startAt,
                        displayTitle: resolvedOutcome.resolved.title,
                        httpHeaders: resolvedOutcome.resolved.httpHeaders,
                        preserveExplicitQueue: preserveExplicitQueue || (pendingExplicitQueue != nil)
                    )
                    beginRemotePlaybackMeta(
                        originalURL: url,
                        title: resolvedOutcome.resolved.title,
                        duration: resolvedOutcome.resolved.duration,
                        thumbnailURL: resolvedOutcome.resolved.thumbnailURL,
                        sourcePluginID: resolvedOutcome.plugin.manifest.id
                    )
                    workspaceMode = .cinema
                    selectedSidebarID = Self.nowPlayingSidebarID
                    hudVisible = true
                    statusMessage = "Resolved via \(resolvedOutcome.plugin.manifest.name)"
                    if closeSheetOnSuccess {
                        isOpenURLSheetPresented = false
                    }
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, resolveURLToken == token else { return }
                openURLError = error.localizedDescription
                if revealSheetOnError {
                    isOpenURLSheetPresented = true
                    showOSD(systemImage: "exclamationmark.triangle", text: error.localizedDescription)
                } else if !closeSheetOnSuccess {
                    session.engineDidEncounterError(error.localizedDescription)
                }
                return
            }
        }

        guard !Task.isCancelled, resolveURLToken == token else { return }
        if let pendingExplicitQueue, pendingExplicitQueue.count > 1 {
            session.queue.setExplicitItems(pendingExplicitQueue, startAt: 0, hiddenFolderPaths: watchHistoryStore.hiddenFolderPaths)
        }
        session.open(url: url, autoPlay: true, startAt: startAt, preserveExplicitQueue: preserveExplicitQueue || (pendingExplicitQueue != nil))
        beginRemotePlaybackMeta(
            originalURL: url,
            title: nil,
            duration: nil,
            thumbnailURL: nil,
            sourcePluginID: "core.url"
        )
        workspaceMode = .cinema
        selectedSidebarID = Self.nowPlayingSidebarID
        hudVisible = true
        if closeSheetOnSuccess {
            isOpenURLSheetPresented = false
        }
    }

    public func openURL(_ url: URL, autoPlay: Bool = true) {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            if pluginManager.isEnabled(LibraryPlugin.pluginID) {
                libraryPlugin.store.addFolder(url)
                workspaceMode = .library
                selectedSidebarID = LibraryPlugin.sourceSidebarID(for: url.path)
            }
            return
        }
        if SubtitleFormat.isSubtitleFile(url) {
            loadSubtitle(url: url)
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            missingFileEntry = nil
            missingFileName = url.lastPathComponent
            statusMessage = ScenaLocalized.alertFileNotFoundTitle(url.lastPathComponent)
            return
        }
        cancelPendingURLResolution()
        session.open(url: url, autoPlay: autoPlay)
        beginLocalPlaybackMeta(for: url)
        workspaceMode = .cinema
        selectedSidebarID = Self.nowPlayingSidebarID
        hudVisible = true
    }

    public func loadSubtitle(url: URL) {
        do {
            let track = try session.loadExternalSubtitle(url: url)
            showOSD(systemImage: "captions.bubble.fill", text: "\(ScenaLocalized.subtitleLoaded): \(track.displayName)")
            statusMessage = "\(ScenaLocalized.subtitleLoaded): \(track.displayName)"
        } catch {
            let message = error.localizedDescription
            session.engineDidEncounterError(message)
            statusMessage = message
        }
    }

    public func promptLoadSubtitle() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let currentURL = session.currentURL, currentURL.isFileURL {
            panel.directoryURL = currentURL.deletingLastPathComponent()
        }
        let types = Self.supportedSubtitleContentTypes()
        if !types.isEmpty {
            panel.allowedContentTypes = types
        }
        panel.prompt = ScenaLocalized.panelLoad
        panel.message = ScenaLocalized.panelLoadSubtitleMessage
        presentOpenPanel(panel, lockKey: "open-panel-subtitle") { [weak self] response, urls in
            guard response == .OK, let url = urls.first else { return }
            self?.loadSubtitle(url: url)
        }
    }

    public func retryCurrentMedia() {
        guard let url = session.currentURL else { return }
        let resumeAt = session.currentTime > 1 ? session.currentTime : nil
        if url.isFileURL {
            session.open(url: url, autoPlay: true, startAt: resumeAt)
        } else {
            let retryTarget: String
            if let original = activePlaybackMeta?.resumeTarget,
               ExternalStdioPlugin.validatedHTTPURL(original) != nil {
                retryTarget = original
            } else {
                retryTarget = url.absoluteString
            }
            resolveURLTask?.cancel()
            resolveURLTask = Task { @MainActor [weak self] in
                await self?.openRemoteURL(retryTarget, closeSheetOnSuccess: false, startAt: resumeAt)
            }
        }
    }

    public func openCurrentMediaInDefaultApp() {
        guard let url = session.currentURL else { return }
        if url.isFileURL {
            NSWorkspace.shared.open(url)
        } else if let remote = ExternalStdioPlugin.validatedHTTPURL(url.absoluteString) {
            NSWorkspace.shared.open(remote)
        }
    }

}
