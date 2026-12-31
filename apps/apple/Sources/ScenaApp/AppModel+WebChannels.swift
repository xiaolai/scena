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
    public func selectWebChannel(pluginID: String) {
        guard isWebChannelsMasterEnabled,
              webChannelsPlugin.catalogStore.channel(id: pluginID) != nil,
              webChannelsPlugin.catalogStore.isChannelEnabled(pluginID) else { return }
        if isChannelSecret(pluginID) && !isSecretModeRevealed {
            return
        }
        userSidebarOverride = nil
        pointerAtTopEdge = false
        pointerIdleSeconds = 0
        workspaceMode = .webChannel(pluginID: pluginID)
        selectedSidebarID = PluginManager.channelSidebarID(for: pluginID)
    }

    public func handleWebFullscreenChanged(channelID: String, isFullscreen: Bool) {
        if isFullscreen {
            isWebChannelHTMLFullscreenActive = true
            let targetWindow = webChannelPool.loadedWebView(for: channelID)?.window
                ?? ScenaIconPresenceController.preferredMainWindow(in: NSApp?.windows ?? [])
            webFullscreenWindow = targetWindow
            if let targetWindow, !targetWindow.styleMask.contains(.fullScreen) {
                didEnterWindowFullScreenForWebChannel = true
                toggleFullScreen(in: targetWindow)
            } else {
                didEnterWindowFullScreenForWebChannel = false
            }
            return
        }

        let shouldExitWindow = didEnterWindowFullScreenForWebChannel
        let targetWindow = webFullscreenWindow
        isWebChannelHTMLFullscreenActive = false
        didEnterWindowFullScreenForWebChannel = false
        webFullscreenWindow = nil
        if shouldExitWindow, let targetWindow, targetWindow.styleMask.contains(.fullScreen) {
            toggleFullScreen(in: targetWindow)
        }
    }

    public func handleWindowDidExitFullScreen(_ window: NSWindow?) {
        guard isWebChannelHTMLFullscreenActive
            || didEnterWindowFullScreenForWebChannel
            || webFullscreenWindow != nil else {
            return
        }
        if let tracked = webFullscreenWindow, let window, window !== tracked {
            return
        }
        let activeFSChannel = webChannelPool.activeWebFullscreenChannelID
        isWebChannelHTMLFullscreenActive = false
        didEnterWindowFullScreenForWebChannel = false
        webFullscreenWindow = nil
        if let activeFSChannel {
            webChannelPool.exitWebFullscreenFromHost(for: activeFSChannel)
        }
    }

    public func exitWebChannelFullscreen() {
        let shouldExitWindow = didEnterWindowFullScreenForWebChannel
        let targetWindow = webFullscreenWindow
        let activeFSChannel = webChannelPool.activeWebFullscreenChannelID
        isWebChannelHTMLFullscreenActive = false
        didEnterWindowFullScreenForWebChannel = false
        webFullscreenWindow = nil
        if let activeFSChannel {
            webChannelPool.exitWebFullscreenFromHost(for: activeFSChannel)
        }
        if shouldExitWindow, let targetWindow, targetWindow.styleMask.contains(.fullScreen) {
            toggleFullScreen(in: targetWindow)
        }
    }

    public func isChannelSecret(_ pluginOrChannelID: String) -> Bool {
        _ = secretChannelRevision
        if webChannelPool.preferencesStore.isSecret(for: pluginOrChannelID) {
            return true
        }
        if let descID = webChannelDescriptor(for: pluginOrChannelID)?.id,
           descID != pluginOrChannelID,
           webChannelPool.preferencesStore.isSecret(for: descID) {
            return true
        }
        if let owner = webChannelsPlugin.catalogStore.channel(id: pluginOrChannelID),
           owner.id != pluginOrChannelID,
           webChannelPool.preferencesStore.isSecret(for: owner.id) {
            return true
        }
        return false
    }

    public func isChannelVisible(_ pluginOrChannelID: String) -> Bool {
        !isChannelSecret(pluginOrChannelID) || isSecretModeRevealed
    }

    public var visibleWebChannels: [DiscoveredWebChannel] {
        _ = secretChannelRevision
        _ = pluginManager.revision
        guard isWebChannelsMasterEnabled else { return [] }
        return webChannelsPlugin.enabledChannels.filter { isChannelVisible($0.id) }
    }

    public var visibleWatchHistoryEntries: [WatchHistoryEntry] {
        _ = secretChannelRevision
        return watchHistoryStore.entries.filter { entry in
            guard entry.sourceKind == .webChannel else { return true }
            return isChannelVisible(entry.sourcePluginID)
        }
    }

    @discardableResult
    public func setChannelSecret(_ isSecret: Bool, for pluginID: String) -> Bool {
        let descriptor = webChannelDescriptor(for: pluginID)
        let descriptorID = descriptor?.id
        let previousPluginSecret = webChannelPool.preferencesStore.isSecret(for: pluginID)
        let previousDescSecret = descriptorID.map { webChannelPool.preferencesStore.isSecret(for: $0) }
        guard webChannelPool.preferencesStore.setSecret(isSecret, for: pluginID) else {
            return false
        }
        if let descriptorID, descriptorID != pluginID {
            if !webChannelPool.preferencesStore.setSecret(isSecret, for: descriptorID) {
                _ = webChannelPool.preferencesStore.setSecret(previousPluginSecret, for: pluginID)
                if let previousDescSecret {
                    _ = webChannelPool.preferencesStore.setSecret(previousDescSecret, for: descriptorID)
                }
                return false
            }
        }
        secretChannelRevision += 1
        if let descriptor {
            webChannelPool.releaseSessionIfStoreChanged(for: descriptor)
        }
        if isSecret {
            clearWebChannelRatingsAndAvailability(for: pluginID)
            if let descriptorID, descriptorID != pluginID {
                clearWebChannelRatingsAndAvailability(for: descriptorID)
            }
            if !isSecretModeRevealed {
                purgeHiddenSecretState(pluginID: pluginID, descriptorID: descriptorID)
            }
        }
        return true
    }

    public func refreshLegacyChannelProfilesFlag() async {
        let explicitIsolated = Set(
            webChannelsPlugin.catalogStore.channels.compactMap { channel -> UUID? in
                guard webChannelPool.isUsingIsolatedProfile(for: channel.descriptor.id) else {
                    return nil
                }
                return channel.descriptor.isolatedDataStoreID
            }
        )
        hasLegacyChannelProfiles = await webChannelPool.hasLegacyPerChannelDataStores(knownIsolatedIDs: explicitIsolated)
    }

    public func resetSharedDefaultProfile() async {
        await webChannelPool.resetSharedDefaultProfile()
    }

    public var secretWebChannels: [DiscoveredWebChannel] {
        _ = secretChannelRevision
        return webChannelsPlugin.catalogStore.orderedChannels.filter { isChannelSecret($0.id) }
    }

    public func toggleSecretModeRevealed() {
        if isSecretModeRevealed {
            isSecretModeRevealed = false
            for channel in secretWebChannels {
                purgeHiddenSecretState(pluginID: channel.id, descriptorID: channel.descriptor.id)
            }
            navigationHistory.removeAll { isHiddenSecretWorkspaceMode($0) }
            if case .webChannel(let activeID) = workspaceMode, isChannelSecret(activeID) {
                workspaceMode = .recentlyWatched
                selectedSidebarID = Self.recentlyWatchedSidebarID
            }
            showOSD(systemImage: "lock.fill", text: ScenaLocalized.osdSecretPluginsHidden)
        } else {
            isSecretModeRevealed = true
            let secrets = secretWebChannels
            if secrets.count == 1 {
                selectWebChannel(pluginID: secrets[0].id)
            }
            showOSD(systemImage: "lock.open.fill", text: ScenaLocalized.osdSecretPluginsRevealed)
        }
    }

    private func purgeHiddenSecretState(pluginID: String, descriptorID: String?) {
        let ids = Set([pluginID, descriptorID].compactMap { $0 })
        for id in ids {
            webChannelPool.releaseSession(for: id)
            clearWebChannelRatingsAndAvailability(for: id)
        }
        for channel in webChannelsPlugin.catalogStore.channels where ids.contains(channel.id) || ids.contains(channel.descriptor.id) {
            let state = webChannelPool.state(for: channel.descriptor)
            state.nowPlayingTitle = nil
            state.nowPlayingArtist = nil
            state.nowPlayingArtworkURL = nil
            state.pageTitle = ""
            state.mediaIdentity = nil
        }
        if case .webChannel(let lastID) = lastActivePlaybackSource, ids.contains(lastID) {
            lastActivePlaybackSource = nil
        }
        navigationHistory.removeAll { mode in
            if case .webChannel(let id) = mode {
                return ids.contains(id)
            }
            return false
        }
        if case .webChannel(let activeID) = workspaceMode, ids.contains(activeID) {
            workspaceMode = .recentlyWatched
            selectedSidebarID = Self.recentlyWatchedSidebarID
        }
    }

    @discardableResult
    public func routeExternalWebChannelURL(_ url: URL, from sourceChannelID: String) -> String? {
        guard isWebChannelsMasterEnabled, url.scheme?.lowercased() == "https" else { return nil }
        var bestMatch: (channel: DiscoveredWebChannel, matchLength: Int)?
        for channel in webChannelsPlugin.enabledChannels {
            let descriptor = channel.descriptor
            guard channel.id != sourceChannelID,
                  descriptor.id != sourceChannelID else {
                continue
            }
            if isChannelSecret(channel.id) && !isSecretModeRevealed {
                continue
            }
            guard let matchedHost = descriptor.longestMatchingPrimaryLinkHost(for: url) else {
                continue
            }
            if bestMatch == nil || matchedHost.count > bestMatch!.matchLength {
                bestMatch = (channel: channel, matchLength: matchedHost.count)
            }
        }
        guard let winner = bestMatch else { return nil }
        guard webChannelPool.openURL(url, for: winner.channel.descriptor) else { return nil }
        selectWebChannel(pluginID: winner.channel.id)
        webChannelPool.showNotice(ScenaLocalized.webChannelOpenedIn(winner.channel.descriptor.name), for: winner.channel.descriptor.id)
        return winner.channel.descriptor.name
    }

    public func preconnectLastUsedWebChannel() {
        guard isWebChannelsMasterEnabled,
              let lastID = userDefaults.string(forKey: Self.lastUsedWebChannelDefaultsKey),
              webChannelsPlugin.catalogStore.isChannelEnabled(lastID),
              !isChannelSecret(lastID),
              let descriptor = webChannelDescriptor(for: lastID) else {
            return
        }
        webChannelPool.preconnect(to: descriptor)
    }

    public func preconnectNextRemoteURL(_ url: URL) {
        guard !session.queue.isCurrentSessionPrivate,
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else {
            return
        }
        let now = Date()
        if let last = preconnectHostCooldowns[host],
           now.timeIntervalSince(last) < Self.preconnectHostCooldownSeconds {
            return
        }
        preconnectHostCooldowns[host] = now

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let sharedSession = preconnectSession
        Task.detached(priority: .utility) {
            // Warms OS DNS + URLSession/AVFoundation TLS session tickets; libmpv uses FFmpeg sockets.
            if let (bytes, response) = try? await sharedSession.bytes(for: request) {
                if let http = response as? HTTPURLResponse,
                   let lenStr = http.value(forHTTPHeaderField: "Content-Length"),
                   let len = Int64(lenStr), len > 0 {
                    bytes.task.cancel()
                    return
                }
                do {
                    for try await _ in bytes {
                        bytes.task.cancel()
                        break
                    }
                } catch {
                    bytes.task.cancel()
                }
            }
        }
    }

    public func categoryForChannelSidebarID(_ sidebarID: String) -> WebChannelCategory {
        guard let channel = webChannelsPlugin.catalogStore.channels.first(where: {
            PluginManager.channelSidebarID(for: $0.id) == sidebarID
        }) else {
            return .custom
        }
        return channel.descriptor.resolvedCategory
    }

    public func isSecretChannelSidebarID(_ sidebarID: String) -> Bool {
        _ = secretChannelRevision
        guard let channel = webChannelsPlugin.catalogStore.channels.first(where: {
            PluginManager.channelSidebarID(for: $0.id) == sidebarID
        }) else {
            return false
        }
        return isChannelSecret(channel.id)
    }

    public func groupedSidebarSections() -> SidebarGroupedSections {
        let watchPlugins = pluginManager.sidebarSections
            .first(where: { $0.id == PluginManager.watchSectionID })?.items ?? []
        let channelItems = pluginManager.sidebarSections
            .first(where: { $0.id == PluginManager.streamingSectionID })?.items ?? []
        return SidebarGroupedSections(
            watchPlugins: watchPlugins,
            channelItems: channelItems,
            categoryForChannelSidebarID: { categoryForChannelSidebarID($0) },
            isSecretChannelSidebarID: { isSecretChannelSidebarID($0) },
            isSecretModeRevealed: isSecretModeRevealed
        )
    }

    public var visibleSidebarShortcuts: [SidebarShortcutTarget] {
        let ordered = groupedSidebarSections()
            .orderedShortcutEntries(recentlyEnjoyedTitle: ScenaLocalized.navRecentlyWatched)
        return Array(ordered.prefix(9)).enumerated().map { idx, entry in
            SidebarShortcutTarget(slot: idx + 1, sidebarID: entry.id, title: entry.title)
        }
    }


    public func promptAddLibraryFolder() {
        guard pluginManager.isEnabled(LibraryPlugin.pluginID) else { return }
        let beforeCount = libraryPlugin.store.folderURLs.count
        let beforeSelected = libraryPlugin.store.selectedFolderPath
        libraryPlugin.store.promptAddFolder()
        if libraryPlugin.store.folderURLs.count > beforeCount || libraryPlugin.store.selectedFolderPath != beforeSelected {
            workspaceMode = .library
            selectedSidebarID = effectiveSidebarID
        }
    }

    public func refreshLibrary() {
        guard canRefreshLibrary else { return }
        libraryPlugin.store.rescan()
    }

    public func setPluginEnabled(_ id: String, enabled: Bool) {
        if pluginManager.plugin(id: id) != nil {
            pluginManager.setPluginEnabled(id, enabled: enabled)
            reconcileWorkspaceAfterPluginChange()
            return
        }
        if webChannelsPlugin.catalogStore.channel(id: id) != nil {
            setChannelEnabled(id, enabled: enabled)
            return
        }
        pluginManager.setPluginEnabled(id, enabled: enabled)
        reconcileWorkspaceAfterPluginChange()
    }

    public func setChannelEnabled(_ id: String, enabled: Bool) {
        webChannelsPlugin.setChannelEnabled(id, enabled: enabled)
        reconcileWorkspaceAfterPluginChange()
    }

    public func webChannelDescriptor(for pluginID: String) -> WebChannelDescriptor? {
        webChannelsPlugin.catalogStore.descriptor(for: pluginID)
    }

    public func webChannelPluginDirectoryURL(for pluginID: String) -> URL? {
        webChannelsPlugin.catalogStore.directoryURL(for: pluginID)
    }

    @discardableResult
    public func addExternalWebChannel(
        name: String,
        homeURL: String,
        systemImage: String = WebChannelDescriptor.defaultSystemImage,
        allowedHosts: [String] = [],
        authHosts: [String] = [],
        historyPatterns: [String] = [],
        summary: String? = nil,
        isSecret: Bool = false
    ) throws -> DiscoveredWebChannel {
        let channel = try webChannelsPlugin.catalogStore.addChannel(
            name: name,
            homeURL: homeURL,
            systemImage: systemImage,
            allowedHosts: allowedHosts,
            authHosts: authHosts,
            historyPatterns: historyPatterns,
            summary: summary
        )
        if isSecret {
            guard setChannelSecret(true, for: channel.id) else {
                try? webChannelsPlugin.removeChannel(id: channel.id)
                throw NSError(
                    domain: "com.scenaplayer.app",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: ScenaLocalized.settingsSecretSaveFailed(name)]
                )
            }
            if !isSecretModeRevealed {
                showOSD(systemImage: "lock.fill", text: ScenaLocalized.osdSecretPluginAddedLocked)
            }
        }
        return channel
    }

    @discardableResult
    public func importChannel(from url: URL) throws -> DiscoveredWebChannel {
        try webChannelsPlugin.catalogStore.importChannel(from: url)
    }

    public func importChannelOrPlugin(from url: URL) throws -> (name: String, id: String, redirectedToChannels: Bool) {
        if WebChannelCatalogStore.isWebChannelManifestURL(url) {
            let channel = try webChannelsPlugin.catalogStore.importChannel(from: url)
            return (name: channel.name, id: channel.id, redirectedToChannels: true)
        }
        let manifest = try pluginManager.importExternalPlugin(from: url)
        webChannelsPlugin.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
            .union(pluginManager.registeredManifests.map(\.id))
        return (name: manifest.name, id: manifest.id, redirectedToChannels: false)
    }

    @discardableResult
    public func importExternalPlugin(from url: URL) throws -> PluginManifest {
        let manifest = try pluginManager.importExternalPlugin(from: url)
        webChannelsPlugin.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
            .union(pluginManager.registeredManifests.map(\.id))
        return manifest
    }

    public func removeWebChannel(id: String) throws {
        try webChannelsPlugin.removeChannel(id: id)
        reconcileWorkspaceAfterPluginChange()
    }

    public func removeExternalPlugin(id: String) throws {
        if pluginManager.plugin(id: id) != nil {
            try pluginManager.removeExternalPlugin(id: id)
            webChannelsPlugin.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
                .union(pluginManager.registeredManifests.map(\.id))
            reconcileWorkspaceAfterPluginChange()
            return
        }
        if webChannelsPlugin.catalogStore.channel(id: id) != nil {
            try webChannelsPlugin.removeChannel(id: id)
            reconcileWorkspaceAfterPluginChange()
            return
        }
        try pluginManager.removeExternalPlugin(id: id)
        reconcileWorkspaceAfterPluginChange()
    }

    public func reloadWebChannels() {
        webChannelsPlugin.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
            .union(pluginManager.registeredManifests.map(\.id))
        webChannelsPlugin.reloadChannels()
        ChannelSymbolLoader.shared.invalidateExternalSymbols()
        reconcileWorkspaceAfterPluginChange()
    }

    public func reloadExternalPlugins() {
        pluginManager.reloadExternalPlugins()
        webChannelsPlugin.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
            .union(pluginManager.registeredManifests.map(\.id))
        webChannelsPlugin.reloadChannels()
        ChannelSymbolLoader.shared.invalidateExternalSymbols()
        reconcileWorkspaceAfterPluginChange()
    }

    public func promptImportExternalPlugin(
        completion: @escaping @MainActor (Result<PluginManifest, Error>) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json, .folder]
        panel.prompt = ScenaLocalized.pluginsImportPrompt
        panel.message = ScenaLocalized.pluginsImportMessage
        presentOpenPanel(panel, lockKey: "open-panel-import-plugin") { [weak self] response, urls in
            guard response == .OK, let url = urls.first, let self else { return }
            completion(Result { try self.importExternalPlugin(from: url) })
        }
    }

    public func promptImportChannelOrPlugin(
        completion: @escaping @MainActor (Result<(name: String, id: String, redirectedToChannels: Bool), Error>) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json, .folder]
        panel.prompt = ScenaLocalized.pluginsImportPrompt
        panel.message = ScenaLocalized.pluginsImportMessage
        presentOpenPanel(panel, lockKey: "open-panel-import-plugin") { [weak self] response, urls in
            guard response == .OK, let url = urls.first, let self else { return }
            completion(Result { try self.importChannelOrPlugin(from: url) })
        }
    }

    public func promptImportChannel(
        completion: @escaping @MainActor (Result<DiscoveredWebChannel, Error>) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json, .folder]
        panel.prompt = ScenaLocalized.pluginsImportPrompt
        panel.message = ScenaLocalized.pluginsImportMessage
        presentOpenPanel(panel, lockKey: "open-panel-import-channel") { [weak self] response, urls in
            guard response == .OK, let url = urls.first, let self else { return }
            completion(Result { try self.importChannel(from: url) })
        }
    }

    private func reconcileWorkspaceAfterPluginChange() {
        isTraversingHistory = true
        defer { isTraversingHistory = false }
        if !hasMediaSourcePlugin && workspaceMode == .library {
            if let firstStage = pluginManager.workspaceStagePlugins.first {
                workspaceMode = .stage(pluginID: firstStage.manifest.id)
            } else if let firstChannel = visibleWebChannels.first {
                workspaceMode = .webChannel(pluginID: firstChannel.id)
            } else {
                workspaceMode = .cinema
            }
        }
        if case .stage(let activeID) = workspaceMode,
           !pluginManager.workspaceStagePlugins.contains(where: { $0.manifest.id == activeID }) {
            workspaceMode = hasMediaSourcePlugin ? .library : .cinema
        }
        if case .webChannel(let activeID) = workspaceMode,
           !visibleWebChannels.contains(where: { $0.id == activeID }) {
            if hasMediaSourcePlugin {
                workspaceMode = .library
            } else if let firstChannel = visibleWebChannels.first {
                workspaceMode = .webChannel(pluginID: firstChannel.id)
            } else if let firstStage = pluginManager.workspaceStagePlugins.first {
                workspaceMode = .stage(pluginID: firstStage.manifest.id)
            } else {
                workspaceMode = .cinema
            }
        }
        selectedSidebarID = effectiveSidebarID
        let validIDs = Set(["core.tracks"] + activeInspectorPanes.map(\.id))
        if !validIDs.contains(selectedInspectorTabID) {
            selectedInspectorTabID = "core.tracks"
        }
    }

}
