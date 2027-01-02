import AppKit
import Foundation
import Observation
import os
import ScenaDesignSystem
import SwiftUI
import WebChannelCore
import WebKit

extension WebChannelSessionPool {
    public func webView(
        for descriptor: WebChannelDescriptor,
        pluginDirectoryURL: URL? = nil
    ) -> WKWebView {
        descriptorsByID[descriptor.id] = descriptor
        let targetStoreID = effectiveDataStoreID(for: descriptor)
        let wasAlreadyActive = (activeChannelID == descriptor.id)
        activeChannelID = descriptor.id
        if let existing = sessionsByID[descriptor.id] {
            if existing.effectiveDataStoreID != targetStoreID {
                releaseSession(for: descriptor.id)
            } else {
                existing.descriptor = descriptor
                existing.coordinator.descriptor = descriptor
                if !wasAlreadyActive {
                    existing.lastActivatedAt = Date()
                }
                if let pluginDirectoryURL {
                    existing.pluginDirectoryURL = pluginDirectoryURL
                }
                var didReload = false
                if existing.state.needsReloadOnActivation {
                    existing.state.needsReloadOnActivation = false
                    existing.state.lastError = nil
                    existing.state.isLoading = true
                    existing.webView.reload()
                    didReload = true
                }
                if !wasAlreadyActive || didReload {
                    noteChannelActivity()
                }
                return existing.webView
            }
        }

        evictIfNeeded(for: descriptor.id)

        let sessionState = state(for: descriptor)
        let activeRegion = resolvedRegionID(for: descriptor)
        sessionState.activeRegionID = activeRegion
        sessionState.needsReloadOnActivation = false
        if let savedY = sessionState.savedScrollY, savedY > 0 {
            sessionState.pendingRestoreScrollY = savedY
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: targetStoreID)
        config.applicationNameForUserAgent = WebChannelDescriptor.defaultSafariApplicationNameForUserAgent
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = false
        config.allowsAirPlayForMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences.preferredContentMode = .desktop

        config.userContentController.addUserScript(
            WKUserScript(
                source: Self.initialMuteUserScript(muted: mutedChannelIDs.contains(descriptor.id)),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        config.userContentController.addUserScript(
            WKUserScript(
                source: Self.mediaBridgeUserScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        let effectiveDark = preferencesStore.preferDarkThemeOnWebChannels
        if let darkScript = Self.darkThemeBootstrapScript(for: descriptor, isDark: effectiveDark) {
            config.userContentController.addUserScript(
                WKUserScript(
                    source: darkScript,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            )
        }
        config.userContentController.add(
            WeakScriptMessageHandler(pool: self, channelID: descriptor.id),
            name: Self.mediaScriptMessageName
        )

        if let pluginDirectoryURL {
            injectOptionalPluginAssets(
                descriptor: descriptor,
                pluginDirectoryURL: pluginDirectoryURL,
                into: config.userContentController,
                state: sessionState
            )
        }

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = explicitUserAgentOverride(for: descriptor)
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = true
        Self.configureBackground(for: webView, isDark: effectiveDark)

        let coordinator = WebChannelCoordinator(
            descriptor: descriptor,
            state: sessionState,
            extraAllowedHostsProvider: { [weak self] channelID in
                self?.preferencesStore.extraAllowedHosts(for: channelID) ?? []
            },
            isVisibleProvider: { [weak self] in
                self?.activeChannelID == descriptor.id
            },
            isPlayingProvider: { [weak self] in
                self?.playingChannelIDs.contains(descriptor.id) ?? false
            },
            onNotice: { [weak self] message in
                self?.showTransientNotice(message, for: descriptor.id)
            },
            onDidCommit: { [weak self] _ in
                guard let self else { return }
                self.sessionsByID[descriptor.id]?.knownSubframes.removeAll()
                self.clearWebFullscreenIfNeeded(for: descriptor.id)
                self.silentPlaybackChannelIDs.remove(descriptor.id)
                self.pipOrExternalPlaybackChannelIDs.remove(descriptor.id)
                if self.playingChannelIDs.contains(descriptor.id) {
                    var remaining = self.playingChannelIDs
                    remaining.remove(descriptor.id)
                    self.setPlayingChannelIDs(remaining)
                }
            },
            onDidFinish: { [weak self] finishedWebView in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.mutedChannelIDs.contains(descriptor.id) {
                        self.evaluateMediaJS(Self.setMutedMediaJS(muted: true), for: descriptor.id)
                    }
                    await self.probeMediaIdentityIfNeeded(channelID: descriptor.id, webView: finishedWebView)
                }
            },
            onRouteExternalURL: { [weak self] url, sourceID in
                self?.onRouteExternalURL?(url, sourceID)
            },
            onCreateAuthPopup: { [weak self] configuration, desc, activeRegionID in
                self?.createAuthPopup(
                    configuration: configuration,
                    descriptor: desc,
                    activeRegionID: activeRegionID
                )
            }
        )
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator

        let cached = CachedWebChannelSession(
            descriptor: descriptor,
            pluginDirectoryURL: pluginDirectoryURL,
            effectiveDataStoreID: targetStoreID,
            webView: webView,
            coordinator: coordinator,
            state: sessionState,
            lastActivatedAt: Date()
        )
        attachObservers(to: cached)
        sessionsByID[descriptor.id] = cached
        ensureIdleEvictionLoop()
        noteChannelActivity()

        let initialURL = pendingLaunchURLByID.removeValue(forKey: descriptor.id)
            ?? sessionState.currentURL
            ?? descriptor.effectiveHomeURL(selectedRegionID: activeRegion)
        if let initialURL {
            sessionState.currentURL = initialURL
            if sessionState.pageTitle.isEmpty {
                sessionState.pageTitle = descriptor.name
            }
            webView.load(URLRequest(url: initialURL))
        }

        return webView
    }

    public func goBack(for channelID: String) {
        sessionsByID[channelID]?.webView.goBack()
    }

    public func goForward(for channelID: String) {
        sessionsByID[channelID]?.webView.goForward()
    }

    public func reloadOrStop(for channelID: String) {
        guard let session = sessionsByID[channelID] else { return }
        noteChannelActivity()
        if session.state.isLoading {
            session.webView.stopLoading()
        } else {
            session.coordinator.resetCrashRecoveryBudget()
            session.state.needsReloadOnActivation = false
            session.state.lastError = nil
            session.state.lastBlockedHost = nil
            session.state.lastBlockedURL = nil
            session.state.lastHTTPStatusCode = nil
            session.webView.reload()
        }
    }

    public func adjustZoom(by delta: Double, for channelID: String) {
        guard let session = sessionsByID[channelID] else { return }
        let next = max(0.5, min(2.5, (session.state.pageZoom + delta) * 100 / 100))
        let rounded = (next * 100).rounded() / 100
        session.state.pageZoom = rounded
        session.webView.pageZoom = rounded
        showTransientNotice(ScenaLocalized.webChannelZoom(Int((rounded * 100).rounded())), for: channelID)
    }

    public func resetZoom(for channelID: String) {
        guard let session = sessionsByID[channelID] else { return }
        session.state.pageZoom = 1.0
        session.webView.pageZoom = 1.0
        showTransientNotice(ScenaLocalized.webChannelZoom(100), for: channelID)
    }

    public func toggleFindBar(for channelID: String) {
        guard let state = statesByID[channelID] else { return }
        state.isFindBarVisible.toggle()
        if !state.isFindBarVisible {
            state.findDidMiss = false
        }
    }

    public func performFind(for channelID: String, backwards: Bool = false) {
        guard let session = sessionsByID[channelID] else { return }
        let query = session.state.findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            session.state.findDidMiss = false
            return
        }
        let state = session.state
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.caseSensitive = false
        config.wraps = true
        session.webView.find(query, configuration: config) { result in
            Task { @MainActor in
                state.findDidMiss = !result.matchFound
            }
        }
    }

    public func allowBlockedHostAndReload(for descriptor: WebChannelDescriptor) {
        guard let state = statesByID[descriptor.id],
              let host = state.lastBlockedHost else { return }
        preferencesStore.addExtraAllowedHost(host, for: descriptor.id)
        let targetURL = state.lastBlockedURL
        state.lastBlockedHost = nil
        state.lastBlockedURL = nil
        state.lastError = nil
        showTransientNotice(ScenaLocalized.webChannelAllowedHost(host), for: descriptor.id)
        if let targetURL {
            openURL(targetURL, for: descriptor)
        } else {
            reloadOrStop(for: descriptor.id)
        }
    }

    public func goHome(for descriptor: WebChannelDescriptor) {
        let regionID = resolvedRegionID(for: descriptor)
        guard let homeURL = descriptor.effectiveHomeURL(selectedRegionID: regionID) else { return }
        openURL(homeURL, for: descriptor)
    }

    /// Validates an HTTPS URL against channel navigation policy, ensures a session exists, and loads it in-app.
    @discardableResult
    public func navigate(channelID: String, to url: URL, descriptor: WebChannelDescriptor) -> Bool {
        guard channelID == descriptor.id,
              url.scheme?.lowercased() == "https" else {
            return false
        }
        let decision = WebChannelNavigationPolicy.decide(
            url: url,
            descriptor: descriptor,
            activeRegionID: resolvedRegionID(for: descriptor),
            isMainFrame: true,
            extraAllowedHosts: preferencesStore.extraAllowedHosts(for: descriptor.id)
        )
        guard decision == .allow else { return false }
        let sessionState = state(for: descriptor)
        sessionState.lastError = nil
        sessionState.lastBlockedHost = nil
        sessionState.lastBlockedURL = nil
        sessionState.lastHTTPStatusCode = nil
        sessionState.currentURL = url
        pendingLaunchURLByID[descriptor.id] = url
        let hadLiveSession = sessionsByID[descriptor.id] != nil
        let targetWebView = webView(for: descriptor)
        if hadLiveSession {
            pendingLaunchURLByID.removeValue(forKey: descriptor.id)
            sessionsByID[descriptor.id]?.coordinator.resetCrashRecoveryBudget()
            sessionsByID[descriptor.id]?.state.needsReloadOnActivation = false
            sessionsByID[descriptor.id]?.lastActivatedAt = Date()
            noteChannelActivity()
            targetWebView.load(URLRequest(url: url))
        }
        return true
    }

    @discardableResult
    public func openURL(_ url: URL, for descriptor: WebChannelDescriptor) -> Bool {
        let decision = WebChannelNavigationPolicy.decide(
            url: url,
            descriptor: descriptor,
            activeRegionID: resolvedRegionID(for: descriptor),
            isMainFrame: true,
            extraAllowedHosts: preferencesStore.extraAllowedHosts(for: descriptor.id)
        )
        guard decision == .allow else { return false }
        let sessionState = state(for: descriptor)
        sessionState.lastError = nil
        sessionState.lastBlockedHost = nil
        sessionState.lastBlockedURL = nil
        sessionState.lastHTTPStatusCode = nil
        if let session = sessionsByID[descriptor.id] {
            session.coordinator.resetCrashRecoveryBudget()
            session.state.needsReloadOnActivation = false
            session.lastActivatedAt = Date()
            noteChannelActivity()
            session.webView.load(URLRequest(url: url))
        } else {
            pendingLaunchURLByID[descriptor.id] = url
            sessionState.currentURL = url
        }
        return true
    }

    public func selectRegion(_ regionID: String, for descriptor: WebChannelDescriptor) {
        guard descriptor.regionPresets.contains(where: { $0.id == regionID }) else { return }
        preferencesStore.setRegionID(regionID, for: descriptor.id)
        let sessionState = state(for: descriptor)
        sessionState.activeRegionID = regionID
        sessionState.lastError = nil
        sessionState.lastBlockedHost = nil
        sessionState.lastBlockedURL = nil
        sessionState.lastHTTPStatusCode = nil

        if let session = sessionsByID[descriptor.id],
           let homeURL = descriptor.effectiveHomeURL(selectedRegionID: regionID) {
            session.coordinator.resetCrashRecoveryBudget()
            session.webView.load(URLRequest(url: homeURL))
        } else if let homeURL = descriptor.effectiveHomeURL(selectedRegionID: regionID) {
            sessionState.currentURL = homeURL
        }
    }

    public func setCustomUserAgent(_ userAgent: String?, for descriptor: WebChannelDescriptor) {
        preferencesStore.setCustomUserAgent(userAgent, for: descriptor.id)
        if let session = sessionsByID[descriptor.id] {
            session.webView.customUserAgent = explicitUserAgentOverride(for: descriptor)
        }
        showTransientNotice(ScenaLocalized.webChannelUpdatedUA(descriptor.name), for: descriptor.id)
    }

    public func resetUserAgent(for descriptor: WebChannelDescriptor) {
        preferencesStore.resetUserAgent(for: descriptor.id)
        if let session = sessionsByID[descriptor.id] {
            session.webView.customUserAgent = explicitUserAgentOverride(for: descriptor)
        }
        showTransientNotice(ScenaLocalized.webChannelResetUA, for: descriptor.id)
    }

    public func openCurrentInSafari(for descriptor: WebChannelDescriptor) {
        let sessionState = state(for: descriptor)
        let regionID = resolvedRegionID(for: descriptor)
        let targetURL = sessionState.currentURL ?? descriptor.effectiveHomeURL(selectedRegionID: regionID)
        guard let targetURL,
              WebChannelNavigationPolicy.validatedHTTPSURL(targetURL.absoluteString) != nil else {
            return
        }
        NSWorkspace.shared.open(targetURL)
    }

    public func copyCurrentURL(for descriptor: WebChannelDescriptor) {
        let sessionState = state(for: descriptor)
        let regionID = resolvedRegionID(for: descriptor)
        let targetURL = sessionState.currentURL ?? descriptor.effectiveHomeURL(selectedRegionID: regionID)
        guard let targetURL,
              WebChannelNavigationPolicy.validatedHTTPSURL(targetURL.absoluteString) != nil else {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(targetURL.absoluteString, forType: .string)
        showTransientNotice(ScenaLocalized.webChannelCopiedLink, for: descriptor.id)
    }

    public func clearSession(for descriptor: WebChannelDescriptor) async {
        closeAuthPopups(for: descriptor.id)
        let storeID = effectiveDataStoreID(for: descriptor)
        let store = WKWebsiteDataStore(forIdentifier: storeID)
        let allTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        let usesShared = (storeID == WebChannelDescriptor.sharedDefaultDataStoreID)
            || (storeID == WebChannelDescriptor.sharedSecretDataStoreID)
        if usesShared {
            // Scope shared-profile deletion strictly to primaryLinkHosts so clearing one channel
            // (e.g. IMDb) never wipes shared commerce/SSO hosts (e.g. amazon.com for Kindle/Prime Video).
            let channelHosts = Set(
                descriptor.primaryLinkHosts
                    .compactMap { WebChannelNavigationPolicy.normalizeHostPattern($0) }
            )
            let records = await withCheckedContinuation { (continuation: CheckedContinuation<[WKWebsiteDataRecord], Never>) in
                store.fetchDataRecords(ofTypes: allTypes) { fetched in
                    continuation.resume(returning: fetched)
                }
            }
            let matching = records.filter { record in
                let display = record.displayName.lowercased()
                return channelHosts.contains { pattern in
                    WebChannelNavigationPolicy.hostMatches(host: display, pattern: pattern)
                }
            }
            if !matching.isEmpty {
                await withCheckedContinuation { continuation in
                    store.removeData(ofTypes: allTypes, for: matching) {
                        continuation.resume()
                    }
                }
            }
        } else {
            await withCheckedContinuation { continuation in
                store.removeData(ofTypes: allTypes, modifiedSince: .distantPast) {
                    continuation.resume()
                }
            }
        }
        routeCoverCache.clear(channelID: descriptor.id)
        pendingLaunchURLByID.removeValue(forKey: descriptor.id)
        onClearChannelExternalState?(descriptor.id)
        let sessionState = state(for: descriptor)
        sessionState.lastError = nil
        sessionState.lastBlockedHost = nil
        sessionState.lastBlockedURL = nil
        sessionState.nowPlayingTitle = nil
        sessionState.nowPlayingArtist = nil
        sessionState.nowPlayingArtworkURL = nil
        sessionState.mediaCurrentTime = 0
        sessionState.mediaDuration = 0
        sessionState.mediaIdentity = nil
        sessionState.savedScrollY = nil
        sessionState.pendingRestoreScrollY = nil
        showTransientNotice(ScenaLocalized.webChannelClearedSession(descriptor.name), for: descriptor.id)
        goHome(for: descriptor)
    }

    public func resetSharedDefaultProfile() async {
        let store = WKWebsiteDataStore(forIdentifier: WebChannelDescriptor.sharedDefaultDataStoreID)
        let allTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        await withCheckedContinuation { continuation in
            store.removeData(ofTypes: allTypes, modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
        for (id, desc) in descriptorsByID where effectiveDataStoreID(for: desc) == WebChannelDescriptor.sharedDefaultDataStoreID {
            closeAuthPopups(for: id)
            routeCoverCache.clear(channelID: id)
            pendingLaunchURLByID.removeValue(forKey: id)
            onClearChannelExternalState?(id)
            if let st = statesByID[id] {
                st.nowPlayingTitle = nil
                st.nowPlayingArtist = nil
                st.nowPlayingArtworkURL = nil
                st.mediaCurrentTime = 0
                st.mediaDuration = 0
                st.mediaIdentity = nil
                st.savedScrollY = nil
                st.pendingRestoreScrollY = nil
            }
            if sessionsByID[id] != nil {
                goHome(for: desc)
            }
        }
    }

    public func hasLegacyPerChannelDataStores(
        knownIsolatedIDs: Set<UUID> = [],
        websiteDataStoreDirectoryURL: URL? = nil
    ) async -> Bool {
        let reserved: Set<UUID> = Set([
            WebChannelDescriptor.sharedDefaultDataStoreID,
            WebChannelDescriptor.sharedSecretDataStoreID
        ]).union(knownIsolatedIDs)
        let storeDirs: [URL]
        if let explicit = websiteDataStoreDirectoryURL {
            storeDirs = [explicit]
        } else {
            guard let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else {
                return false
            }
            var bundleIDs: [String] = []
            if let bid = Bundle.main.bundleIdentifier, !bid.isEmpty {
                bundleIDs.append(bid)
            }
            let webKitRoot = libraryURL.appendingPathComponent("WebKit", isDirectory: true)
            storeDirs = bundleIDs.map {
                webKitRoot.appendingPathComponent($0, isDirectory: true)
                    .appendingPathComponent("WebsiteDataStore", isDirectory: true)
            }
        }
        // Inspect WebKit UUID folders directly on disk rather than calling
        // WKWebsiteDataStore.fetchAllDataStoreIdentifiers, which SIGSEGVs on macOS 26/27
        // if invoked before WebKit's main RunLoop has been initialized (e.g. launching directly to Settings).
        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            for dir in storeDirs {
                guard let entries = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    continue
                }
                for entry in entries {
                    guard let uuid = UUID(uuidString: entry.lastPathComponent),
                          !reserved.contains(uuid) else {
                        continue
                    }
                    return true
                }
            }
            return false
        }.value
    }

    public func clearError(for channelID: String) {
        statesByID[channelID]?.lastError = nil
        statesByID[channelID]?.lastBlockedHost = nil
        statesByID[channelID]?.lastBlockedURL = nil
    }

    /// Pauses any playing web media and tears down the live `WKWebView` without erasing persistent cookies.
    public func releaseSession(for channelID: String) {
        statusClearTasks[channelID]?.cancel()
        statusClearTasks.removeValue(forKey: channelID)
        darkThemeCookieTasks[channelID]?.cancel()
        darkThemeCookieTasks.removeValue(forKey: channelID)
        delayedHistoryReprobeTasks.removeValue(forKey: channelID)?.cancel()
        reprobedURLByChannel.removeValue(forKey: channelID)
        delayedMediaIdentityReprobeTasks.removeValue(forKey: channelID)?.cancel()
        mediaIdentityReprobeStateByChannel.removeValue(forKey: channelID)
        inFlightProbeTasks.removeValue(forKey: channelID)?.task.cancel()
        lastHistoryProbeByChannel.removeValue(forKey: channelID)
        suspendedChannelIDs.remove(channelID)
        silentPlaybackChannelIDs.remove(channelID)
        pipOrExternalPlaybackChannelIDs.remove(channelID)
        if playingChannelIDs.contains(channelID) {
            var remaining = playingChannelIDs
            remaining.remove(channelID)
            setPlayingChannelIDs(remaining)
        }
        clearWebFullscreenIfNeeded(for: channelID)
        guard let session = sessionsByID.removeValue(forKey: channelID) else { return }
        closeAuthPopups(for: channelID)
        session.observations.forEach { $0.invalidate() }
        session.observations.removeAll()
        session.webView.pauseAllMediaPlayback()
        session.webView.evaluateJavaScript(Self.pauseAllMediaJS, completionHandler: nil)
        session.webView.configuration.userContentController.removeScriptMessageHandler(
            forName: Self.mediaScriptMessageName
        )
        session.webView.stopLoading()
        session.webView.navigationDelegate = nil
        session.webView.uiDelegate = nil
        session.webView.removeFromSuperview()
        session.state.isLoading = false
        session.state.hasCommittedNavigation = false
        session.state.estimatedProgress = 0
        session.state.canGoBack = false
        session.state.canGoForward = false
        if sessionsByID.isEmpty {
            stopPlaybackPolling()
            stopIdleEvictionLoop()
        } else {
            reconcilePlaybackPolling()
        }
    }

    public func releaseAllSessions() {
        activeChannelID = nil
        for id in Array(sessionsByID.keys) {
            releaseSession(for: id)
        }
        stopPlaybackPolling()
        stopIdleEvictionLoop()
    }


    public func showNotice(_ message: String, for channelID: String) {
        showTransientNotice(message, for: channelID)
    }

    func showTransientNotice(_ message: String, for channelID: String) {
        guard let state = statesByID[channelID] else { return }
        state.statusNotice = message
        statusClearTasks[channelID]?.cancel()
        statusClearTasks[channelID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.statesByID[channelID]?.statusNotice = nil
        }
    }

}
