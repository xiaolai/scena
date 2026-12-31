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
    public var activeRemoteArtworkURL: String? {
        activePlaybackMeta?.remoteArtworkURL
    }

    public var theaterRoute: TheaterRoute {
        switch workspaceMode {
        case .library, .recentlyWatched: return .library
        case .cinema: return .cinema
        case .stage(let pluginID):
            return pluginID == PodcastsPlugin.pluginID ? .podcasts : .tubeWall
        case .webChannel: return .webChannel
        }
    }

    public var canNavigateBack: Bool {
        if case .webChannel = workspaceMode, activeWebChannelState?.canGoBack == true {
            return true
        }
        return navigationHistory.backStack.contains(where: { !isUnavailableWorkspaceMode($0) })
    }

    public var canNavigateForward: Bool {
        if navigationHistory.forwardStack.contains(where: { !isUnavailableWorkspaceMode($0) }) {
            return true
        }
        if case .webChannel = workspaceMode, activeWebChannelState?.canGoForward == true {
            return true
        }
        return false
    }

    public func navigateBack() {
        if case .webChannel = workspaceMode,
           let descriptor = activeWebChannelDescriptor,
           activeWebChannelState?.canGoBack == true {
            webChannelPool.goBack(for: descriptor.id)
            return
        }
        while let target = navigationHistory.popBack(current: workspaceMode) {
            if isUnavailableWorkspaceMode(target) {
                continue
            }
            restoreHistoryRoute(target)
            return
        }
    }

    public func navigateForward() {
        while let target = navigationHistory.popForward(current: workspaceMode) {
            if isUnavailableWorkspaceMode(target) {
                continue
            }
            restoreHistoryRoute(target)
            return
        }
        if case .webChannel = workspaceMode,
           let descriptor = activeWebChannelDescriptor,
           activeWebChannelState?.canGoForward == true {
            webChannelPool.goForward(for: descriptor.id)
        }
    }

    func isHiddenSecretWorkspaceMode(_ mode: WorkspaceMode) -> Bool {
        if case .webChannel(let pluginID) = mode {
            return !isChannelVisible(pluginID)
        }
        return false
    }

    private func isUnavailableWorkspaceMode(_ mode: WorkspaceMode) -> Bool {
        switch mode {
        case .webChannel(let pluginID):
            return !isChannelVisible(pluginID)
                || !isWebChannelsMasterEnabled
                || webChannelsPlugin.catalogStore.channel(id: pluginID) == nil
                || !webChannelsPlugin.catalogStore.isChannelEnabled(pluginID)
        case .stage(let pluginID):
            return !pluginManager.isEnabled(pluginID)
        case .library:
            return !hasMediaSourcePlugin
        case .recentlyWatched, .cinema:
            return false
        }
    }

    private func restoreHistoryRoute(_ target: WorkspaceMode) {
        if isUnavailableWorkspaceMode(target) {
            return
        }
        isTraversingHistory = true
        defer { isTraversingHistory = false }
        pointerIdleSeconds = 0
        switch target {
        case .library, .recentlyWatched, .stage:
            if userSidebarOverride == false {
                userSidebarOverride = nil
            }
        case .cinema, .webChannel:
            break
        }
        workspaceMode = target
        selectedSidebarID = effectiveSidebarID
    }

    public var isAnyMediaPlaying: Bool {
        session.isPlaying || tubeWallPlugin.isAnyTilePlaying || webChannelPool.isAnyChannelPlaying
    }

    /// True when media should animate Dock/tray presence (excludes silent WebChannel autoplay previews).
    public var isAnyAudibleMediaPlaying: Bool {
        session.isPlaying || tubeWallPlugin.isAnyTilePlaying || webChannelPool.isAnyAudibleChannelPlaying
    }

    public var isActiveRoutePlaying: Bool {
        switch workspaceMode {
        case .library, .recentlyWatched:
            return false
        case .cinema:
            return session.isPlaying
        case .stage(let pluginID):
            return pluginID == TubeWallPlugin.pluginID ? tubeWallPlugin.isAnyTilePlaying : false
        case .webChannel(let pluginID):
            return webChannelPool.isChannelPlaying(pluginID)
        }
    }

    public var activeWebChannelDescriptor: WebChannelDescriptor? {
        activeWebChannel?.descriptor
    }

    public var activeWebChannelState: WebChannelSessionState? {
        guard let descriptor = activeWebChannelDescriptor else { return nil }
        return webChannelPool.state(for: descriptor)
    }

    public var isActiveWebWatchRoute: Bool {
        guard let descriptor = activeWebChannelDescriptor,
              let url = activeWebChannelState?.currentURL else { return false }
        return WebChannelWatchURLParser.pathMatchesAnyPattern(url: url, descriptor: descriptor)
    }

    public var canTogglePlayPauseActiveSource: Bool {
        if isAnyMediaPlaying { return true }
        switch workspaceMode {
        case .webChannel:
            return activeWebChannelDescriptor != nil
        case .cinema:
            return session.currentURL != nil
        case .stage(let pluginID) where pluginID == TubeWallPlugin.pluginID:
            return !tubeWallPlugin.controller.visibleTiles.isEmpty
        default:
            if case .webChannel = lastActivePlaybackSource { return true }
            return session.currentURL != nil
        }
    }

    public var playbackMenuState: PlaybackMenuState {
        PlaybackMenuState(
            isAnyPlaying: isAnyMediaPlaying,
            canTogglePlayPause: canTogglePlayPauseActiveSource,
            isActiveMuted: isActiveSourceMuted,
            hasCinemaMedia: session.currentURL != nil,
            primarySubtitleActive: session.subtitleSelection.isActive,
            secondarySubtitleActive: session.secondarySubtitleSelection.isActive
        )
    }

    public func setHUDInteractionLocked(_ locked: Bool, for reason: String) {
        if locked {
            hudInteractionLocks.insert(reason)
        } else {
            hudInteractionLocks.remove(reason)
        }
    }

    public var theaterChromeOutput: TheaterChromeOutput {
        let wallLocked = theaterRoute == .tubeWall && tubeWallPlugin.controller.shouldLockChromeVisible
        return TheaterChromePolicy.resolve(
            TheaterChromeInput(
                route: theaterRoute,
                isPlaying: isActiveRoutePlaying,
                isWebWatchRoute: isActiveWebWatchRoute,
                pointerAtTopEdge: pointerAtTopEdge,
                pointerIdleSeconds: pointerIdleSeconds,
                userSidebarOverride: userSidebarOverride,
                sidebarOpen: sidebarOpen,
                inspectorVisible: inspectorVisible,
                isHUDInteractionLocked: isHUDInteractionLocked || wallLocked,
                isWebFullscreen: theaterRoute == .webChannel && isWebChannelHTMLFullscreenActive
            )
        )
    }

    public var activeToolbarItems: [TheaterToolbarItem] {
        TheaterToolbarPolicy.items(
            for: theaterRoute,
            hasRegionPresets: (activeWebChannelDescriptor?.regionPresets.count ?? 0) > 1,
            canRefreshLibrary: canRefreshLibrary
        )
    }

    public var currentWindowTitle: String {
        switch workspaceMode {
        case .library:
            return ScenaLocalized.navLibrary
        case .recentlyWatched:
            return ScenaLocalized.navRecentlyWatched
        case .cinema:
            return session.currentURL != nil ? session.title : ScenaLocalized.navRecentlyWatched
        case .stage(let pluginID):
            if pluginID == TubeWallPlugin.pluginID {
                return ScenaLocalized.navTubeWall
            }
            if pluginID == PodcastsPlugin.pluginID {
                return ScenaLocalized.navPodcasts
            }
            return activeWorkspaceStagePlugin?.manifest.name ?? ScenaLocalized.navTubeWall
        case .webChannel:
            if let pageTitle = activeWebChannelState?.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines),
               !pageTitle.isEmpty {
                return pageTitle
            }
            return activeWebChannelDescriptor?.name ?? ScenaLocalized.appName
        }
    }

    public var activeURLResolverPlugin: (any ScenaPlugin)? {
        pluginManager.urlResolverPlugins.first
    }

    public var hasMediaSourcePlugin: Bool {
        !pluginManager.mediaSourcePlugins.isEmpty
    }

    public var hasSidebarPlugins: Bool {
        !pluginManager.mediaSourcePlugins.isEmpty
            || !pluginManager.workspaceStagePlugins.isEmpty
            || (isWebChannelsMasterEnabled && !webChannelsPlugin.enabledChannels.isEmpty)
    }

    public var isWebChannelsMasterEnabled: Bool {
        pluginManager.isEnabled(WebChannelsPlugin.pluginID)
    }

    public var activeSettingsTabs: [PluginSettingsTab] {
        pluginManager.settingsTabs
    }

    public var activeWorkspaceStagePlugin: (any ScenaPlugin)? {
        guard case .stage(let pluginID) = workspaceMode else { return nil }
        return pluginManager.workspaceStagePlugins.first { $0.manifest.id == pluginID }
    }

    public var activeWebChannel: DiscoveredWebChannel? {
        guard case .webChannel(let pluginID) = workspaceMode,
              isWebChannelsMasterEnabled,
              webChannelsPlugin.catalogStore.isChannelEnabled(pluginID),
              isChannelVisible(pluginID) else {
            return nil
        }
        return webChannelsPlugin.catalogStore.channel(id: pluginID)
    }

    public var usesDarkTitlebarChrome: Bool {
        if appearanceMode == .dark {
            return true
        }
        return usesDarkStageWindowAppearance
    }

    /// True strictly while viewing dark video stages (Cinema / Video Wall) so Light Mode renders dark-aqua titlebar chrome.
    public var usesDarkStageWindowAppearance: Bool {
        switch workspaceMode {
        case .stage(let pluginID):
            return pluginID == TubeWallPlugin.pluginID
        case .cinema:
            return true
        case .library, .recentlyWatched:
            return false
        case .webChannel:
            return isWebChannelHTMLFullscreenActive
        }
    }

    public var canRefreshLibrary: Bool {
        pluginManager.isEnabled(LibraryPlugin.pluginID) && !libraryPlugin.store.folderURLs.isEmpty
    }

    public var canReloadActiveRoute: Bool {
        switch workspaceMode {
        case .webChannel:
            return activeWebChannelDescriptor != nil
        case .library:
            return canRefreshLibrary
        case .recentlyWatched, .cinema, .stage:
            return false
        }
    }

    public func reloadActiveRoute() {
        switch workspaceMode {
        case .webChannel:
            if let descriptor = activeWebChannelDescriptor {
                webChannelPool.reloadOrStop(for: descriptor.id)
            }
        case .library:
            refreshLibrary()
        case .recentlyWatched, .cinema, .stage:
            break
        }
    }

    public var effectiveSidebarID: String? {
        if workspaceMode == .cinema {
            return session.currentURL != nil ? Self.nowPlayingSidebarID : Self.recentlyWatchedSidebarID
        }
        if workspaceMode == .recentlyWatched || !hasSidebarPlugins {
            return Self.recentlyWatchedSidebarID
        }
        if case .webChannel(let pluginID) = workspaceMode {
            if isWebChannelsMasterEnabled,
               webChannelsPlugin.catalogStore.isChannelEnabled(pluginID),
               webChannelsPlugin.catalogStore.channel(id: pluginID) != nil {
                return PluginManager.channelSidebarID(for: pluginID)
            }
        }
        if case .stage(let pluginID) = workspaceMode {
            if pluginManager.workspaceStagePlugins.contains(where: { $0.manifest.id == pluginID }) {
                if let candidate = pluginManager.sidebarSections
                    .flatMap(\.items)
                    .first(where: { $0.id == "\(pluginID).stage" })?.id {
                    return candidate
                }
                return "\(pluginID).stage"
            }
        }
        if pluginManager.isEnabled(LibraryPlugin.pluginID) {
            if libraryPlugin.store.selectedFilter == .continueWatching && libraryPlugin.store.selectedFolderPath == nil {
                return Self.continueWatchingSidebarID
            }
            return LibraryPlugin.allVideosSidebarID
        }
        return selectedSidebarID ?? pluginManager.sidebarSections.first?.items.first(where: { !$0.isAction })?.id
    }

    public var activeOverlayPlugins: [any ScenaPlugin] {
        pluginManager.overlayPlugins
    }

    public var activeInspectorPanes: [PluginInspectorPane] {
        pluginManager.inspectorPanes
    }


    public func selectCinema() {
        guard session.currentURL != nil else { return }
        userSidebarOverride = nil
        pointerIdleSeconds = 0
        workspaceMode = .cinema
        selectedSidebarID = Self.nowPlayingSidebarID
    }

    public func handleSidebarSelection(_ newID: String?) {
        guard let newID else { return }
        if newID == Self.nowPlayingSidebarID {
            selectCinema()
            return
        }
        if newID == Self.recentlyWatchedSidebarID {
            userSidebarOverride = nil
            pointerIdleSeconds = 0
            workspaceMode = .recentlyWatched
            selectedSidebarID = newID
            return
        }
        if let channel = webChannelsPlugin.channel(forSidebarItemID: newID) {
            guard isWebChannelsMasterEnabled, isChannelVisible(channel.id) else { return }
            userSidebarOverride = nil
            pointerAtTopEdge = false
            pointerIdleSeconds = 0
            workspaceMode = .webChannel(pluginID: channel.id)
            selectedSidebarID = newID
            return
        }
        if let stagePlugin = pluginManager.workspaceStagePlugin(forSidebarItemID: newID) {
            userSidebarOverride = nil
            pointerIdleSeconds = 0
            workspaceMode = .stage(pluginID: stagePlugin.manifest.id)
            selectedSidebarID = newID
            pluginManager.sidebarItem(id: newID)?.onSelect()
            return
        }
        if let item = pluginManager.sidebarItem(id: newID), !item.isAction {
            userSidebarOverride = nil
            pointerIdleSeconds = 0
            workspaceMode = .library
            selectedSidebarID = newID
            item.onSelect()
        }
    }

    public func toggleSidebar() {
        let nextVisible = !theaterChromeOutput.effectiveSidebarVisible
        if nextVisible {
            pointerIdleSeconds = 0
            if theaterRoute == .webChannel {
                pointerAtTopEdge = false
            }
        }
        if theaterRoute == .cinema {
            userSidebarOverride = nextVisible
        } else {
            sidebarOpen = nextVisible
            userSidebarOverride = nil
        }
    }

    public func syncSidebarVisibilityFromUser(_ visible: Bool) {
        if theaterRoute == .webChannel && isWebChannelHTMLFullscreenActive {
            return
        }
        if theaterRoute == .cinema {
            userSidebarOverride = visible
        } else {
            sidebarOpen = visible
            userSidebarOverride = nil
        }
    }

    public func updatePointerState(atTopEdge: Bool, idleSeconds: Double) {
        let playbackNow = isActiveRoutePlaying && theaterRoute != .webChannel
        if playbackNow != previousPlaybackActive {
            previousPlaybackActive = playbackNow
        }
        if pointerAtTopEdge != atTopEdge {
            pointerAtTopEdge = atTopEdge
        }
        if pointerIdleSeconds != idleSeconds {
            pointerIdleSeconds = idleSeconds
        }
    }

    public func shutdown() {
        isShutdown = true
        if let observer = webFullscreenExitObserver {
            NotificationCenter.default.removeObserver(observer)
            webFullscreenExitObserver = nil
        }
        exitWebChannelFullscreen()
        sleepTimer.cancel(restoreVolumeIfFading: true)
        audioRouteMonitor.stop()
        audioOutputDeviceManager.stop()
        powerAssertionController.release()
        nowPlayingController.teardown()
        watchHistoryStore.flush()
        webChannelPool.releaseAllSessions()
        podcastsPlugin.store.shutdown()
        tubeWallPlugin.deactivate()
        ChildProcessRegistry.terminateAll()
        if hasCreatedPreconnectSession {
            preconnectSession.invalidateAndCancel()
        }
    }

    public func toggleFullScreen(in window: NSWindow? = nil) {
        if let handler = fullScreenToggleHandler {
            handler(window)
            return
        }
        let target = window ?? NSApp?.keyWindow ?? NSApp?.mainWindow
        target?.toggleFullScreen(nil)
    }

    public func selectLibrary() {
        guard pluginManager.isEnabled(LibraryPlugin.pluginID) else { return }
        userSidebarOverride = nil
        pointerIdleSeconds = 0
        libraryPlugin.store.selectedFolderPath = nil
        libraryPlugin.store.selectedFilter = .allVideos
        workspaceMode = .library
        selectedSidebarID = LibraryPlugin.allVideosSidebarID
    }

    public func selectPodcasts() {
        guard pluginManager.isEnabled(PodcastsPlugin.pluginID) else { return }
        userSidebarOverride = nil
        pointerIdleSeconds = 0
        workspaceMode = .stage(pluginID: PodcastsPlugin.pluginID)
        selectedSidebarID = PodcastsPlugin.stageSidebarID
    }

    public func playPodcastEpisode(_ episode: PodcastEpisode, show: PodcastShow, preserveExplicitQueue: Bool = false) {
        guard let playbackURL = episode.resolvedPlaybackURL else { return }
        cancelPendingURLResolution()
        notifySourceStartedPlaying(.cinema)
        if !isPlayingPodcastEpisode {
            prePodcastPlaybackRate = session.rate
        }
        isPlayingPodcastEpisode = true
        if let preferred = show.preferredPlaybackRate {
            session.setRate(preferred)
        } else if let saved = prePodcastPlaybackRate {
            session.setRate(saved)
        }
        if !preserveExplicitQueue {
            let playable = show.episodes.compactMap { ep -> (PodcastEpisode, URL)? in
                guard let url = ep.resolvedPlaybackURL else { return nil }
                return (ep, url)
            }
            let queuePairs: [(PodcastEpisode, URL)]
            if let startIdx = playable.firstIndex(where: { $0.0.id == episode.id }) {
                let subsequent = Array(playable[(startIdx + 1)...])
                let unplayedSubsequent = subsequent.filter { !$0.0.isPlayed }
                queuePairs = [playable[startIdx]] + (unplayedSubsequent.isEmpty ? subsequent : unplayedSubsequent)
            } else {
                queuePairs = [(episode, playbackURL)]
            }
            let queueItems = queuePairs.map { ep, url in
                PlaybackQueueItem(id: ep.id, url: url, title: ep.title, duration: ep.duration, isPrivate: false)
            }
            session.queue.setExplicitItems(queueItems, startAt: 0)
        }
        let startAt = (!episode.isPlayed && episode.resumeSeconds > 2) ? episode.resumeSeconds : nil
        session.open(url: playbackURL, autoPlay: true, startAt: startAt, displayTitle: episode.title, preserveExplicitQueue: true)
        if playbackURL.isFileURL {
            beginLocalPlaybackMeta(for: playbackURL, sourceKind: .local, sourcePluginID: PodcastsPlugin.pluginID)
        } else if !watchHistoryStore.isHistoryPaused {
            beginRemotePlaybackMeta(
                originalURL: playbackURL,
                title: episode.title,
                duration: episode.duration,
                thumbnailURL: episode.artworkURL ?? show.artworkURL,
                sourcePluginID: PodcastsPlugin.pluginID
            )
        }
        workspaceMode = .cinema
        selectedSidebarID = Self.nowPlayingSidebarID
        hudVisible = true
        showOSD(systemImage: "dot.radiowaves.left.and.right", text: episode.title)
    }

    public func applyVoiceClarityEQPreset() {
        session.setEQEnabled(true)
        session.selectEQPreset(.dialogue)
        showOSD(systemImage: "waveform.badge.mic", text: ScenaLocalized.podcastsVoiceClarity)
    }

    public func selectTubeWall() {
        guard pluginManager.isEnabled(TubeWallPlugin.pluginID) else { return }
        userSidebarOverride = nil
        pointerIdleSeconds = 0
        workspaceMode = .stage(pluginID: TubeWallPlugin.pluginID)
        selectedSidebarID = TubeWallPlugin.stageSidebarID
        tubeWallPlugin.controller.refreshSources()
    }


    public func toggleInspector() {
        inspectorVisible.toggle()
    }

    public func showLibraryOrCinemaToggle() {
        guard hasMediaSourcePlugin else { return }
        workspaceMode = (workspaceMode == .library) ? .cinema : .library
        selectedSidebarID = effectiveSidebarID
    }

    static func shouldConsumeCocoaLaunchValue(after flag: String, nextArg: String) -> Bool {
        guard flag.hasPrefix("-Apple") || flag.hasPrefix("-NS") else { return false }
        if nextArg.hasPrefix("-") { return false }
        if nextArg.hasPrefix("/") || nextArg.hasPrefix("./") || nextArg.hasPrefix("../") || nextArg.hasPrefix("~/") {
            return false
        }
        return !FileManager.default.fileExists(atPath: nextArg)
    }

    func applyLaunchArguments(_ rawArgs: [String]) {
        isApplyingLaunchArguments = true
        defer {
            isApplyingLaunchArguments = false
            navigationHistory.reset()
        }
        var args: [String] = []
        args.reserveCapacity(rawArgs.count)
        for token in rawArgs {
            if token.hasPrefix("--"), let eqIdx = token.firstIndex(of: "=") {
                args.append(String(token[..<eqIdx]))
                args.append(String(token[token.index(after: eqIdx)...]))
            } else {
                args.append(token)
            }
        }
        var idx = 0
        var positional: [String] = []
        var pendingSubtitlePaths: [String] = []
        var pendingSecondarySubtitlePaths: [String] = []
        var pendingABLoop: (Double, Double)?
        var pendingSeekSeconds: Double?
        var startPaused = false
        while idx < args.count {
            let arg = args[idx]
            switch arg {
            case "--add-folder":
                if idx + 1 < args.count {
                    let folder = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
                    if pluginManager.isEnabled(LibraryPlugin.pluginID) {
                        libraryPlugin.store.addFolder(folder)
                    }
                    idx += 2
                    continue
                }
            case "--disable-plugin":
                if idx + 1 < args.count {
                    setPluginEnabled(args[idx + 1], enabled: false)
                    idx += 2
                    continue
                }
            case "--enable-plugin":
                if idx + 1 < args.count {
                    setPluginEnabled(args[idx + 1], enabled: true)
                    idx += 2
                    continue
                }
            case "--open-library":
                workspaceMode = .library
            case "--recently-watched":
                workspaceMode = .recentlyWatched
                selectedSidebarID = Self.recentlyWatchedSidebarID
            case "--add-hidden-folder":
                if idx + 1 < args.count {
                    addHiddenHistoryFolder(args[idx + 1])
                    idx += 2
                    continue
                }
            case "--open-file":
                if idx + 1 < args.count {
                    positional.append(args[idx + 1])
                    idx += 2
                    continue
                }
            case "--open-subtitle":
                if idx + 1 < args.count {
                    pendingSubtitlePaths.append(args[idx + 1])
                    idx += 2
                    continue
                }
            case "--open-secondary-subtitle":
                if idx + 1 < args.count {
                    pendingSecondarySubtitlePaths.append(args[idx + 1])
                    idx += 2
                    continue
                }
            case "--ab-loop":
                if idx + 1 < args.count {
                    let parts = args[idx + 1].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                    if parts.count == 2 {
                        pendingABLoop = (parts[0], parts[1])
                    }
                    idx += 2
                    continue
                }
            case "--seek":
                if idx + 1 < args.count, let secs = Double(args[idx + 1]), secs.isFinite, secs >= 0 {
                    pendingSeekSeconds = secs
                    idx += 2
                    continue
                }
            case "--show-inspector":
                shouldShowInspectorOnLaunch = true
            case "--inspector-tab":
                if idx + 1 < args.count {
                    let raw = args[idx + 1]
                    selectInspectorTab(matching: raw)
                    idx += 2
                    continue
                }
            case "--open-url-sheet":
                shouldOpenURLSheetOnLaunch = true
            case "--open-mini-player":
                shouldOpenMiniPlayerOnLaunch = true
            case "--open-tray-popover":
                shouldOpenTrayPopoverOnLaunch = true
            case "--podcasts":
                if pluginManager.isEnabled(PodcastsPlugin.pluginID) {
                    workspaceMode = .stage(pluginID: PodcastsPlugin.pluginID)
                    selectedSidebarID = PodcastsPlugin.stageSidebarID
                }
            case "--podcast-fixture":
                if idx + 1 < args.count {
                    let fixtureURL = URL(fileURLWithPath: args[idx + 1])
                    _ = try? podcastsPlugin.store.previewFixtureFeed(from: fixtureURL)
                    if pluginManager.isEnabled(PodcastsPlugin.pluginID) {
                        workspaceMode = .stage(pluginID: PodcastsPlugin.pluginID)
                        selectedSidebarID = PodcastsPlugin.stageSidebarID
                    }
                    idx += 2
                    continue
                }
            case "--paused":
                startPaused = true
            case "--video-wall", "--tubewall":
                if pluginManager.isEnabled(TubeWallPlugin.pluginID) {
                    workspaceMode = .stage(pluginID: TubeWallPlugin.pluginID)
                    selectedSidebarID = TubeWallPlugin.stageSidebarID
                }
            case "--tubewall-layout":
                if idx + 1 < args.count {
                    if let layout = WallLayoutStyle.parse(args[idx + 1]) {
                        tubeWallPlugin.controller.applyLayoutStyle(layout)
                    }
                    idx += 2
                    continue
                }
            case "--tubewall-director":
                if idx + 1 < args.count {
                    if let director = DirectorMode.parse(args[idx + 1]) {
                        tubeWallPlugin.controller.applyDirectorMode(director)
                    }
                    idx += 2
                    continue
                }
            case "--tubewall-source":
                if idx + 1 < args.count {
                    if let source = WallSourceMode.parse(args[idx + 1]) {
                        tubeWallPlugin.controller.applySourceMode(source)
                    }
                    idx += 2
                    continue
                }
            case "--netflix":
                if isWebChannelsMasterEnabled,
                   webChannelsPlugin.catalogStore.isChannelEnabled(WebChannelCatalog.netflixID),
                   isChannelVisible(WebChannelCatalog.netflixID) {
                    userSidebarOverride = nil
                    workspaceMode = .webChannel(pluginID: WebChannelCatalog.netflixID)
                    selectedSidebarID = PluginManager.channelSidebarID(for: WebChannelCatalog.netflixID)
                }
            case "--primevideo":
                if isWebChannelsMasterEnabled,
                   webChannelsPlugin.catalogStore.isChannelEnabled(WebChannelCatalog.primeVideoID),
                   isChannelVisible(WebChannelCatalog.primeVideoID) {
                    userSidebarOverride = nil
                    workspaceMode = .webChannel(pluginID: WebChannelCatalog.primeVideoID)
                    selectedSidebarID = PluginManager.channelSidebarID(for: WebChannelCatalog.primeVideoID)
                }
            case "--primevideo-region":
                if idx + 1 < args.count {
                    webChannelPool.selectRegion(args[idx + 1].lowercased(), for: WebChannelCatalog.primeVideo)
                    idx += 2
                    continue
                }
            case "--channel":
                if idx + 1 < args.count {
                    let query = args[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if isWebChannelsMasterEnabled,
                       let match = webChannelsPlugin.enabledChannels.first(where: {
                        $0.id.lowercased() == query ||
                            $0.name.lowercased() == query ||
                            $0.id.lowercased().hasSuffix(".\(query)")
                    }), !isChannelSecret(match.id) {
                        userSidebarOverride = nil
                        workspaceMode = .webChannel(pluginID: match.id)
                        selectedSidebarID = PluginManager.channelSidebarID(for: match.id)
                    }
                    idx += 2
                    continue
                }
            case "--appearance":
                if idx + 1 < args.count {
                    appearanceMode = ScenaAppearanceMode.parse(args[idx + 1])
                    idx += 2
                    continue
                }
            case "--language":
                if idx + 1 < args.count {
                    uiLanguage = UILanguageOption.parse(args[idx + 1])
                    idx += 2
                    continue
                }
            case "--open-settings", "--settings-tab":
                if idx + 1 < args.count {
                    let query = args[idx + 1]
                    pendingSettingsTabQuery = query
                    selectedSettingsTab = SettingsTab.resolve(query, pluginTabs: activeSettingsTabs)
                    shouldOpenSettingsOnLaunch = true
                    idx += 2
                    continue
                }
                shouldOpenSettingsOnLaunch = true
            default:
                if arg.hasPrefix("-Apple") || arg.hasPrefix("-NS") {
                    if idx + 1 < args.count && Self.shouldConsumeCocoaLaunchValue(after: arg, nextArg: args[idx + 1]) {
                        idx += 2
                        continue
                    }
                    idx += 1
                    continue
                }
                if !arg.hasPrefix("-") {
                    positional.append(arg)
                }
            }
            idx += 1
        }

        if let pending = pendingSettingsTabQuery {
            selectedSettingsTab = SettingsTab.resolve(pending, pluginTabs: activeSettingsTabs)
        }

        if let first = positional.first {
            if let remoteURL = ExternalStdioPlugin.validatedHTTPURL(first) {
                resolveURLTask?.cancel()
                resolveURLTask = Task { @MainActor [weak self] in
                    await self?.openRemoteURL(remoteURL.absoluteString, closeSheetOnSuccess: false)
                }
            } else {
                openURL(URL(fileURLWithPath: first), autoPlay: !startPaused)
            }
        } else if workspaceMode == .library && !hasMediaSourcePlugin {
            if let firstStage = pluginManager.workspaceStagePlugins.first {
                workspaceMode = .stage(pluginID: firstStage.manifest.id)
            } else if let firstChannel = visibleWebChannels.first {
                userSidebarOverride = false
                workspaceMode = .webChannel(pluginID: firstChannel.id)
            } else {
                workspaceMode = .cinema
            }
        }

        for subtitlePath in pendingSubtitlePaths {
            loadSubtitle(url: URL(fileURLWithPath: subtitlePath))
        }
        for secPath in pendingSecondarySubtitlePaths {
            _ = try? session.loadExternalSubtitle(url: URL(fileURLWithPath: secPath), asSecondary: true)
        }
        if let loop = pendingABLoop {
            session.setABLoop(a: loop.0, b: loop.1)
        }
        if let seekSecs = pendingSeekSeconds, session.currentURL != nil {
            session.seek(to: seekSecs)
        }
    }

    public func selectInspectorTab(matching query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered == "tracks" || lowered == "core.tracks" {
            selectedInspectorTabID = "core.tracks"
            pendingInspectorTabQuery = nil
            return
        }
        if let pane = activeInspectorPanes.first(where: {
            $0.id.lowercased() == lowered ||
                $0.pluginID.lowercased() == lowered ||
                $0.title.lowercased() == lowered ||
                $0.pluginID.lowercased().hasSuffix(".\(lowered)")
        }) {
            selectedInspectorTabID = pane.id
            pendingInspectorTabQuery = nil
            return
        }
        pendingInspectorTabQuery = lowered
    }

    public func resolvePendingInspectorTab() {
        guard let pending = pendingInspectorTabQuery else { return }
        selectInspectorTab(matching: pending)
    }
}
