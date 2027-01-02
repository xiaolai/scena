import Foundation
import LibraryPlugin
import Observation
import os
@testable import StreamingChannelsPlugin
import Testing
import TubeWallPlugin
import ScenaDesignSystem
import ScenaPluginSDK
@testable import WebChannelCore
import WebKit

@Suite("WebChannelCore & StreamingChannelsPlugin Tests")
struct WebChannelTests {
    @Test("Deterministic store UUID via Rust core is stable, RFC 4122 v5-formatted, and distinct per channel")
    func deterministicUUIDAndSHA256() {
        let n1 = WebChannelDescriptor.deterministicStoreUUID(for: WebChannelCatalog.netflixID)
        let n2 = WebChannelDescriptor.deterministicStoreUUID(for: "COM.SCENAPLAYER.PLUGIN.NETFLIX")
        let p1 = WebChannelDescriptor.deterministicStoreUUID(for: WebChannelCatalog.primeVideoID)
        #expect(n1 == n2)
        #expect(n1 != p1)
        #expect(n1.uuidString.split(separator: "-")[2].hasPrefix("5"))
        let variantChar = n1.uuidString.split(separator: "-")[3].first!
        #expect(["8", "9", "A", "B"].contains(String(variantChar)))
    }

    @Test("WebChannelNavigationPolicy enforces https-only top-level, subdomain matching, SSO, external routing, and asset sandboxing")
    func navigationPolicyAndAssetSandboxing() throws {
        let netflix = WebChannelCatalog.netflix

        #expect(WebChannelNavigationPolicy.decide(url: URL(string: "https://www.netflix.com/browse")!, descriptor: netflix) == .allow)
        #expect(WebChannelNavigationPolicy.decide(url: URL(string: "https://assets.nflxvideo.net/video/1")!, descriptor: netflix) == .allow)
        #expect(WebChannelNavigationPolicy.decide(url: URL(string: "https://accounts.google.com/o/oauth2/auth")!, descriptor: netflix) == .allow)
        #expect(WebChannelNavigationPolicy.decide(url: URL(string: "about:blank")!, descriptor: netflix) == .allow)

        // Suffix spoof must not match netflix.com
        #expect(WebChannelNavigationPolicy.decide(url: URL(string: "https://notnetflix.com/login")!, descriptor: netflix) == .openExternally)
        #expect(WebChannelNavigationPolicy.decide(url: URL(string: "https://example.org/help")!, descriptor: netflix) == .openExternally)

        // Non-https top-level schemes are blocked fail-closed
        for raw in [
            "http://www.netflix.com/browse",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "data:text/html,<h1>hi</h1>",
            "blob:https://www.netflix.com/1234"
        ] {
            let decision = WebChannelNavigationPolicy.decide(url: URL(string: raw)!, descriptor: netflix, isMainFrame: true)
            if case .block = decision {
                // expected
            } else {
                Issue.record("Expected .block for \(raw), got \(decision)")
            }
        }

        // Subframe blob/https allowed; file blocked
        #expect(WebChannelNavigationPolicy.decide(url: URL(string: "blob:https://www.netflix.com/drm")!, descriptor: netflix, isMainFrame: false) == .allow)
        if case .block = WebChannelNavigationPolicy.decide(url: URL(string: "file:///etc/hosts")!, descriptor: netflix, isMainFrame: false) {
            // expected
        } else {
            Issue.record("Expected subframe file:// to be blocked")
        }

        // Prime Video region switching updates allowed hosts & home URL
        let prime = WebChannelCatalog.primeVideo
        #expect(prime.regionPresets.count == 5)
        #expect(prime.effectiveHomeURL(selectedRegionID: "global")?.absoluteString == "https://www.primevideo.com/")
        #expect(prime.effectiveHomeURL(selectedRegionID: "jp")?.absoluteString == "https://www.amazon.co.jp/gp/video")
        #expect(WebChannelNavigationPolicy.decide(url: URL(string: "https://www.amazon.co.jp/gp/video/detail")!, descriptor: prime, activeRegionID: "jp") == .allow)
        #expect(WebChannelNavigationPolicy.decide(url: URL(string: "https://www.amazon.de/gp/video")!, descriptor: prime, activeRegionID: "de") == .allow)
        #expect(WebChannelNavigationPolicy.decide(url: URL(string: "https://www.amazon.co.uk/gp/video")!, descriptor: prime, activeRegionID: "uk") == .allow)

        // Asset sandboxing blocks traversal & symlink escape
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("up2-web-asset-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let pluginDir = tmp.appendingPathComponent("Plugins/site", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginDir, withIntermediateDirectories: true)
        let outsideFile = tmp.appendingPathComponent("secret.js")
        try Data("console.log('nope')".utf8).write(to: outsideFile)
        let validCSS = pluginDir.appendingPathComponent("custom.css")
        try Data("body { background: black; }".utf8).write(to: validCSS)
        let escapeLink = pluginDir.appendingPathComponent("escape.js")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outsideFile)

        let resolvedCSS = try WebChannelNavigationPolicy.validatedAssetURL(relativePath: "custom.css", pluginDirectoryURL: pluginDir)
        #expect(resolvedCSS.lastPathComponent == "custom.css")

        #expect(throws: WebChannelValidationError.self) {
            try WebChannelNavigationPolicy.validatedAssetURL(relativePath: "../../secret.js", pluginDirectoryURL: pluginDir)
        }
        #expect(throws: WebChannelValidationError.self) {
            try WebChannelNavigationPolicy.validatedAssetURL(relativePath: outsideFile.path, pluginDirectoryURL: pluginDir)
        }
        #expect(throws: WebChannelValidationError.self) {
            try WebChannelNavigationPolicy.validatedAssetURL(relativePath: "escape.js", pluginDirectoryURL: pluginDir)
        }
    }

    @Test("WebChannelPreferencesStore persists region selection, User-Agent override, and reset")
    func preferencesPersistence() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("up2-web-pref-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fileURL = tmp.appendingPathComponent("web-channels.json")

        let store = WebChannelPreferencesStore(fileURL: fileURL)
        store.setRegionID("jp", for: WebChannelCatalog.primeVideoID)
        store.setCustomUserAgent("CustomSafari/26.0", for: WebChannelCatalog.netflixID)

        let reloaded = WebChannelPreferencesStore(fileURL: fileURL)
        #expect(reloaded.preference(for: WebChannelCatalog.primeVideoID).regionID == "jp")
        #expect(reloaded.preference(for: WebChannelCatalog.netflixID).customUserAgent == "CustomSafari/26.0")
        #expect(WebChannelCatalog.netflix.effectiveUserAgent(override: "CustomSafari/26.0") == "CustomSafari/26.0")
        #expect(WebChannelCatalog.netflix.effectiveUserAgent(override: "   ") == WebChannelDescriptor.defaultSafariUserAgent)

        reloaded.resetUserAgent(for: WebChannelCatalog.netflixID)
        let afterReset = WebChannelPreferencesStore(fileURL: fileURL)
        #expect(afterReset.preference(for: WebChannelCatalog.netflixID).customUserAgent == nil)
        #expect(afterReset.allPreferences()[WebChannelCatalog.netflixID] == nil)
    }

    @Test("ExternalPluginManifest decodes valid .webChannel manifests, preserves legacy compatibility, and fails closed on invalid configs")
    func externalManifestValidation() throws {
        // Legacy manifest without webChannel field continues decoding cleanly
        let legacyJSON = """
        {
          "id": "com.example.legacy",
          "name": "Legacy",
          "version": "1.0.0",
          "kind": "external-stdio",
          "capabilities": ["inspectorPane"],
          "executablePath": "bin/legacy"
        }
        """
        let legacy = try JSONDecoder().decode(PluginManifest.self, from: Data(legacyJSON.utf8))
        #expect(legacy.webChannel == nil)
        #expect(legacy.kind == .externalStdio)

        // Valid minimal external .webChannel manifest inherits id/name from top-level manifest
        let validJSON = """
        {
          "id": "com.example.plugin.disneyplus",
          "name": "Disney+",
          "version": "1.0.0",
          "capabilities": ["webChannel"],
          "webChannel": {
            "homeURL": "https://www.disneyplus.com/",
            "allowedHosts": ["disneyplus.com", "bamgrid.com"],
            "authHosts": ["disney.com"]
          }
        }
        """
        let valid = try PluginManager.decodeExternalManifest(data: Data(validJSON.utf8))
        #expect(valid.kind == .externalWebChannel)
        #expect(valid.capabilities == [.webChannel])
        #expect(valid.webChannel?.id == "com.example.plugin.disneyplus")
        #expect(valid.webChannel?.name == "Disney+")
        #expect(valid.webChannel?.isolatedDataStoreID == WebChannelDescriptor.deterministicStoreUUID(for: "com.example.plugin.disneyplus"))

        // Invalid http:// homeURL fails closed
        let httpJSON = """
        {
          "id": "com.example.bad.http",
          "name": "Bad HTTP",
          "version": "1.0.0",
          "capabilities": ["webChannel"],
          "webChannel": {
            "homeURL": "http://example.com/",
            "allowedHosts": ["example.com"]
          }
        }
        """
        #expect(throws: WebChannelValidationError.self) {
            try PluginManager.decodeExternalManifest(data: Data(httpJSON.utf8))
        }

        // Invalid file:// homeURL fails closed
        let fileJSON = """
        {
          "id": "com.example.bad.file",
          "name": "Bad File",
          "version": "1.0.0",
          "capabilities": ["webChannel"],
          "webChannel": {
            "homeURL": "file:///tmp/index.html",
            "allowedHosts": ["localhost"]
          }
        }
        """
        #expect(throws: WebChannelValidationError.self) {
            try PluginManager.decodeExternalManifest(data: Data(fileJSON.utf8))
        }

        // Empty allowedHosts fails closed
        let emptyHostsJSON = """
        {
          "id": "com.example.bad.hosts",
          "name": "Bad Hosts",
          "version": "1.0.0",
          "capabilities": ["webChannel"],
          "webChannel": {
            "homeURL": "https://example.com/",
            "allowedHosts": []
          }
        }
        """
        #expect(throws: WebChannelValidationError.self) {
            try PluginManager.decodeExternalManifest(data: Data(emptyHostsJSON.utf8))
        }

        // Missing webChannel object when capability declared fails closed
        let missingObjJSON = """
        {
          "id": "com.example.bad.missing",
          "name": "Missing",
          "version": "1.0.0",
          "capabilities": ["webChannel"]
        }
        """
        #expect(throws: ExternalManifestError.self) {
            try PluginManager.decodeExternalManifest(data: Data(missingObjJSON.utf8))
        }
    }

    @Test("Netflix, Prime Video, and external .webChannel plugins group under Streaming, upgrade cleanly, and disappear when disabled")
    @MainActor
    func streamingSidebarLifecycleAndUpgrade() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("up2-stream-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Simulate existing v2 user upgrading with legacy plugins-state.json omitting Netflix/Prime Video
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let legacyState = """
        {
          "enabledIds": ["com.scenaplayer.plugin.library", "com.scenaplayer.plugin.tubewall"],
          "disabledIds": []
        }
        """
        try Data(legacyState.utf8).write(to: tmp.appendingPathComponent("plugins-state.json"))

        // Drop a valid external 3rd-party streaming channel + an invalid one
        let disneyDir = tmp.appendingPathComponent("Plugins/disneyplus", isDirectory: true)
        try FileManager.default.createDirectory(at: disneyDir, withIntermediateDirectories: true)
        let disneyJSON = """
        {
          "id": "com.example.plugin.disneyplus",
          "name": "Disney+",
          "version": "1.0.0",
          "capabilities": ["webChannel"],
          "webChannel": {
            "homeURL": "https://www.disneyplus.com/",
            "allowedHosts": ["disneyplus.com", "bamgrid.com"],
            "systemImage": "sparkles.tv"
          }
        }
        """
        try Data(disneyJSON.utf8).write(to: disneyDir.appendingPathComponent("plugin.json"))

        let badDir = tmp.appendingPathComponent("Channels/badchannel", isDirectory: true)
        try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        let badJSON = """
        {
          "id": "com.example.plugin.bad",
          "name": "Bad",
          "version": "1.0.0",
          "capabilities": ["webChannel"],
          "webChannel": {
            "homeURL": "http://insecure.example.com/",
            "allowedHosts": ["insecure.example.com"]
          }
        }
        """
        try Data(badJSON.utf8).write(to: badDir.appendingPathComponent("plugin.json"))

        let pool = WebChannelSessionPool(
            preferencesStore: WebChannelPreferencesStore(fileURL: tmp.appendingPathComponent("web-channels.json"))
        )
        let webChannels = WebChannelsPlugin(appSupportDir: tmp, pool: pool)
        let manager = PluginManager(appSupportDir: tmp)
        manager.register(LibraryPlugin())
        manager.register(TubeWallPlugin())
        manager.register(webChannels)
        manager.discoverExternalPlugins()

        // Built-in Netflix & Prime Video auto-enabled via WebChannelsPlugin; invalid external plugin failed closed
        #expect(manager.isEnabled(WebChannelsPlugin.pluginID))
        #expect(webChannels.catalogStore.isChannelEnabled(WebChannelCatalog.netflixID))
        #expect(webChannels.catalogStore.isChannelEnabled(WebChannelCatalog.primeVideoID))
        #expect(webChannels.catalogStore.isChannelEnabled("com.example.plugin.disneyplus"))
        #expect(webChannels.catalogStore.channel(id: "com.example.plugin.bad") == nil)
        #expect(webChannels.catalogStore.channelErrors["channel.badchannel"] != nil)
        #expect(manager.registeredManifests.allSatisfy { $0.id == WebChannelsPlugin.pluginID || !$0.capabilities.contains(.webChannel) })

        // Lazy WKWebView creation: registering plugins must not spin up WebViews
        #expect(!pool.hasLiveWebView(for: WebChannelCatalog.netflixID))
        #expect(!pool.hasLiveWebView(for: WebChannelCatalog.primeVideoID))

        // All 3 enabled channels share ONE CHANNELS sidebar section
        let streamingSections = manager.sidebarSections.filter { $0.id == PluginManager.streamingSectionID }
        #expect(streamingSections.count == 1)
        #expect(streamingSections[0].title == "CHANNELS")
        #expect(streamingSections[0].items.map(\.title) == ["Netflix", "Prime Video", "Disney+"])
        #expect(webChannels.channel(forSidebarItemID: PluginManager.channelSidebarID(for: WebChannelCatalog.netflixID)) != nil)

        // Settings consolidation: web channels do not add standalone plugin settings tabs
        let tabPluginIDs = Set(manager.settingsTabs.map(\.pluginID))
        #expect(!tabPluginIDs.contains(WebChannelCatalog.netflixID))
        #expect(!tabPluginIDs.contains(WebChannelCatalog.primeVideoID))
        #expect(!tabPluginIDs.contains(WebChannelsPlugin.pluginID))

        // Disable Netflix only -> Streaming section stays with Prime Video & Disney+
        webChannels.setChannelEnabled(WebChannelCatalog.netflixID, enabled: false)
        let afterNetflixOff = manager.sidebarSections.first { $0.id == PluginManager.streamingSectionID }
        #expect(afterNetflixOff?.items.map(\.title) == ["Prime Video", "Disney+"])

        // Disable Prime Video & Disney+ -> Streaming section disappears completely
        webChannels.setChannelEnabled(WebChannelCatalog.primeVideoID, enabled: false)
        webChannels.setChannelEnabled("com.example.plugin.disneyplus", enabled: false)
        #expect(manager.sidebarSections.filter { $0.id == PluginManager.streamingSectionID }.isEmpty)

        // Reload respects persisted disabled state in channels-state.json
        let reloadedChannels = WebChannelsPlugin(appSupportDir: tmp, pool: pool)
        let reloaded = PluginManager(appSupportDir: tmp)
        reloaded.register(reloadedChannels)
        reloaded.discoverExternalPlugins()
        #expect(!reloadedChannels.catalogStore.isChannelEnabled(WebChannelCatalog.netflixID))
        #expect(!reloadedChannels.catalogStore.isChannelEnabled(WebChannelCatalog.primeVideoID))
        #expect(!reloadedChannels.catalogStore.isChannelEnabled("com.example.plugin.disneyplus"))
        #expect(reloaded.sidebarSections.filter { $0.id == PluginManager.streamingSectionID }.isEmpty)
    }

    @Test("WebChannelSessionPool polls media playback state while live and stops automatically when empty")
    @MainActor
    func sessionPoolPlaybackPollingLifecycle() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("up2-pool-poll-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let pool = WebChannelSessionPool(
            preferencesStore: WebChannelPreferencesStore(fileURL: tmp.appendingPathComponent("prefs.json"))
        )
        #expect(!pool.isAnyChannelPlaying)
        #expect(!pool.hasActivePlaybackPollTask)

        let simulatedState = OSAllocatedUnfairLock<WKMediaPlaybackState>(initialState: .none)
        let pollCount = OSAllocatedUnfairLock(initialState: 0)
        pool.playbackPollInterval = .milliseconds(25)
        pool.playbackStateProbe = { _ in
            pollCount.withLock { $0 += 1 }
            return simulatedState.withLock { $0 }
        }

        let descriptor = WebChannelDescriptor(
            id: "com.example.test.channel",
            name: "Test Channel",
            homeURL: "https://127.0.0.1/",
            allowedHosts: ["127.0.0.1"]
        )
        let webView = pool.webView(for: descriptor)
        webView.stopLoading()
        #expect(pool.hasActivePlaybackPollTask)

        // Observe false -> true transition cleanly via @Observable.
        let didObserveChange = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = pool.isAnyChannelPlaying
        } onChange: {
            didObserveChange.withLock { $0 = true }
        }

        simulatedState.withLock { $0 = .playing }
        for _ in 0..<20 where !pool.isAnyChannelPlaying {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(pool.isAnyChannelPlaying)
        #expect(pool.isChannelPlaying(descriptor.id))
        #expect(didObserveChange.withLock { $0 })
        #expect(pollCount.withLock { $0 } >= 1)

        // Transition back to paused -> false.
        simulatedState.withLock { $0 = .paused }
        for _ in 0..<20 where pool.isAnyChannelPlaying {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(!pool.isAnyChannelPlaying)
        #expect(!pool.isChannelPlaying(descriptor.id))

        // Releasing the last live WKWebView cancels polling immediately and halts idle ticks.
        pool.releaseSession(for: descriptor.id)
        #expect(!pool.hasActivePlaybackPollTask)
        #expect(!pool.isAnyChannelPlaying)
        let countAfterRelease = pollCount.withLock { $0 }
        try await Task.sleep(for: .milliseconds(90))
        #expect(pollCount.withLock { $0 } == countAfterRelease)
    }

    @Test("Built-in plugins default to enabled when omitted from enabledIds and migrate legacy IDs cleanly")
    @MainActor
    func builtInDefaultsAndLegacyMigration() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-builtin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        // Partial legacy state: omits library & tubewall completely, enables legacy netflix, disables legacy primevideo.
        let partialLegacy = """
        {
          "enabledIds": ["com.scena.plugin.netflix"],
          "disabledIds": ["com.scena.plugin.primevideo"]
        }
        """
        let stateURL = tmp.appendingPathComponent("plugins-state.json")
        try Data(partialLegacy.utf8).write(to: stateURL)

        let pool = WebChannelSessionPool(
            preferencesStore: WebChannelPreferencesStore(fileURL: tmp.appendingPathComponent("web-channels.json"))
        )
        let webChannels = WebChannelsPlugin(appSupportDir: tmp, pool: pool)
        let manager = PluginManager(appSupportDir: tmp)
        manager.register(LibraryPlugin())
        manager.register(TubeWallPlugin())
        manager.register(webChannels)

        #expect(manager.isEnabled(LibraryPlugin.pluginID))
        #expect(manager.isEnabled(TubeWallPlugin.pluginID))
        #expect(manager.isEnabled(WebChannelsPlugin.pluginID))
        #expect(webChannels.catalogStore.isChannelEnabled(WebChannelCatalog.netflixID))
        #expect(!webChannels.catalogStore.isChannelEnabled(WebChannelCatalog.primeVideoID))

        let persisted = try String(contentsOf: stateURL, encoding: .utf8)
        #expect(persisted.contains("com.scenaplayer.plugin.netflix"))
        #expect(persisted.contains("com.scenaplayer.plugin.primevideo"))
        #expect(!persisted.contains("com.scena.plugin."))
        let channelsStateData = try Data(contentsOf: tmp.appendingPathComponent("channels-state.json"))
        let channelsStateJSON = try JSONSerialization.jsonObject(with: channelsStateData) as? [String: Any]
        #expect((channelsStateJSON?["disabledIds"] as? [String])?.contains("com.scenaplayer.plugin.primevideo") == true)
        #expect(channelsStateJSON?["migratedFromPluginsState"] as? Bool == true)
    }

    @Test("WebChannelSessionPool uses applicationNameForUserAgent by default and honors explicit customUserAgent override")
    @MainActor
    func userAgentDefaultAndOverride() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-ua-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let pool = WebChannelSessionPool(
            preferencesStore: WebChannelPreferencesStore(fileURL: tmp.appendingPathComponent("web-channels.json"))
        )
        let descriptor = WebChannelDescriptor(
            id: "com.example.test.ua",
            name: "UA Channel",
            homeURL: "https://127.0.0.1/",
            allowedHosts: ["127.0.0.1"]
        )
        let webView = pool.webView(for: descriptor)
        webView.stopLoading()
        defer { pool.releaseSession(for: descriptor.id) }

        #expect(webView.configuration.applicationNameForUserAgent == WebChannelDescriptor.defaultSafariApplicationNameForUserAgent)
        #expect(webView.configuration.applicationNameForUserAgent == "Version/26.0 Safari/605.1.15")
        #expect((webView.customUserAgent ?? "").isEmpty)
        #expect(pool.explicitUserAgentOverride(for: descriptor) == nil)
        #expect(webView.underPageBackgroundColor == ScenaTokens.Palette.obsidianUnderPageNSColor)
        if webView.responds(to: NSSelectorFromString("drawsBackground")) {
            #expect((webView.value(forKey: "drawsBackground") as? Bool) == false)
        }

        pool.setCustomUserAgent("CustomScenaSafari/26.1", for: descriptor)
        #expect(webView.customUserAgent == "CustomScenaSafari/26.1")
        #expect(pool.explicitUserAgentOverride(for: descriptor) == "CustomScenaSafari/26.1")

        pool.resetUserAgent(for: descriptor)
        #expect((webView.customUserAgent ?? "").isEmpty)
        #expect(pool.explicitUserAgentOverride(for: descriptor) == nil)
        #expect(webView.configuration.applicationNameForUserAgent == "Version/26.0 Safari/605.1.15")
    }

    @Test("WebChannelCoordinator auto-reloads on crash up to cap, surfaces HTTP 4xx/5xx, and reports blocked main-frame redirects")
    @MainActor
    func coordinatorCrashAndHTTPErrorHandling() {
        let state = WebChannelSessionState(activeRegionID: nil)
        var notices: [String] = []
        let coordinator = WebChannelCoordinator(
            descriptor: WebChannelCatalog.netflix,
            state: state,
            onNotice: { notices.append($0) }
        )

        // Crash recovery reloads twice, then halts with clear error message.
        var reloads = 0
        #expect(coordinator.handleWebContentProcessTermination { reloads += 1 } == true)
        #expect(reloads == 1)
        #expect(state.webContentCrashCount == 1)
        #expect(state.lastError == nil)
        #expect(state.isLoading == true)

        #expect(coordinator.handleWebContentProcessTermination { reloads += 1 } == true)
        #expect(reloads == 2)
        #expect(state.webContentCrashCount == 2)
        #expect(state.lastError == nil)

        #expect(coordinator.handleWebContentProcessTermination { reloads += 1 } == false)
        #expect(reloads == 2)
        #expect(state.webContentCrashCount == 3)
        #expect(state.isLoading == false)
        #expect(state.lastError?.contains("repeated crashes") == true)
        #expect(state.lastError?.contains("Reload") == true)
        #expect(notices.count == 2)

        // Reset restores retry budget.
        coordinator.resetCrashRecoveryBudget()
        #expect(state.webContentCrashCount == 0)
        #expect(coordinator.handleWebContentProcessTermination { reloads += 1 } == true)
        #expect(reloads == 3)

        // HTTP 200 clears/stays clean; 401 on login page stays quiet; 403/500 surface diagnostic banner.
        state.lastError = nil
        coordinator.handleMainFrameHTTPResponse(statusCode: 200, url: URL(string: "https://www.netflix.com/browse"))
        #expect(state.lastHTTPStatusCode == 200)
        #expect(state.lastError == nil)

        coordinator.handleMainFrameHTTPResponse(statusCode: 401, url: URL(string: "https://www.netflix.com/login"))
        #expect(state.lastHTTPStatusCode == 401)
        #expect(state.lastError == nil)

        coordinator.handleMainFrameHTTPResponse(statusCode: 403, url: URL(string: "https://www.netflix.com/browse"))
        #expect(state.lastHTTPStatusCode == 403)
        #expect(state.lastError?.contains("HTTP 403") == true)
        #expect(state.lastError?.contains("Reload") == true)

        state.lastError = nil
        coordinator.handleMainFrameHTTPResponse(statusCode: 503, url: URL(string: "https://www.netflix.com/browse"))
        #expect(state.lastError?.contains("HTTP 503") == true)

        // Subframe block stays silent; main-frame redirect outside allowed hosts surfaces diagnostic banner.
        state.lastError = nil
        let subPolicy = coordinator.handleNavigationDecision(
            .block(reason: "Blocked subframe"),
            url: URL(string: "data:text/html,hi")!,
            isMainFrame: false,
            navigationType: .other
        )
        #expect(subPolicy == .cancel)
        #expect(state.lastError == nil)

        let redirectPolicy = coordinator.handleNavigationDecision(
            .openExternally,
            url: URL(string: "https://unapproved.example.net/auth")!,
            isMainFrame: true,
            navigationType: .other
        )
        #expect(redirectPolicy == .cancel)
        #expect(state.isLoading == false)
        #expect(state.lastError?.contains("unapproved.example.net") == true)
    }

    @Test("WebChannelWatchURLParser cleans titles, strips suffixes/counters, preserves rich subtitles and YouTube video IDs")
    @MainActor
    func watchURLParserRichTitleAndSubtitle() throws {
        let ytDesc = WebChannelDescriptor(
            id: "com.scenaplayer.plugin.youtube",
            name: "YouTube",
            homeURL: "https://www.youtube.com/",
            allowedHosts: ["youtube.com"],
            historyPatterns: ["/watch", "/shorts/", "/live/"]
        )
        let yt1 = try #require(WebChannelWatchURLParser.parse(
            url: URL(string: "https://www.youtube.com/watch?v=abc123XYZ&t=45s")!,
            pageTitle: "(3) Learning Swift Concurrency - YouTube",
            ogImageURL: "https://i.ytimg.com/vi/abc123XYZ/hqdefault.jpg",
            descriptor: ytDesc,
            subtitle: "Swift Channel"
        ))
        let yt2 = try #require(WebChannelWatchURLParser.parse(
            url: URL(string: "https://www.youtube.com/watch?v=other999")!,
            pageTitle: "Another Talk - YouTube",
            ogImageURL: nil,
            descriptor: ytDesc
        ))
        #expect(yt1.contentID == "watch_abc123XYZ")
        #expect(yt1.canonicalURL.absoluteString == "https://www.youtube.com/watch?v=abc123XYZ")
        #expect(yt1.contentID != yt2.contentID)
        #expect(yt1.title == "Learning Swift Concurrency")
        #expect(yt1.subtitle == "Swift Channel · YouTube")

        let biliDesc = WebChannelDescriptor(
            id: "com.scenaplayer.plugin.bilibili",
            name: "Bilibili",
            homeURL: "https://www.bilibili.com/",
            allowedHosts: ["bilibili.com"],
            historyPatterns: ["/video/", "/bangumi/play/"]
        )
        let bili = try #require(WebChannelWatchURLParser.parse(
            url: URL(string: "https://www.bilibili.com/video/BV1xx411c7mD?spm_id_from=333.999")!,
            pageTitle: "深入浅出 Swift_哔哩哔哩_bilibili",
            ogImageURL: "https://i0.hdslb.com/bfs/archive/demo.jpg",
            descriptor: biliDesc,
            subtitle: "Bilibili"
        ))
        #expect(bili.title == "深入浅出 Swift")
        #expect(bili.subtitle == nil)

        let nf = try #require(WebChannelWatchURLParser.parse(
            url: URL(string: "https://www.netflix.com/watch/80057281?trackId=123")!,
            pageTitle: "Watch Stranger Things — Netflix",
            ogImageURL: "https://occ-0-1.nflxso.net/st.jpg",
            descriptor: WebChannelCatalog.netflix,
            subtitle: "S1:E1 The Vanishing of Will Byers"
        ))
        #expect(nf.title == "Stranger Things")
        #expect(nf.subtitle == "S1:E1 The Vanishing of Will Byers · Netflix")

        // Subtitle already containing channelName must not duplicate it.
        #expect(WebChannelWatchURLParser.cleanSubtitle("Episode 2 · Netflix", channelName: "Netflix", title: "Show") == "Episode 2 · Netflix")
        #expect(WebChannelWatchURLParser.cleanSubtitle("Stranger Things", channelName: "Netflix", title: "Stranger Things") == nil)

        // watchHistoryMetadataJS safely JSON-encodes channel names with quotes.
        let js = WebChannelSessionPool.watchHistoryMetadataJS(channelName: "Bob's \"TV\"")
        #expect(js.contains("Bob's \\\"TV\\\""))
        #expect(js.contains("mediaSession"))
        #expect(js.contains("videoRect"))
    }

    @Test("Track B audit: subframe pause ignored, selector safety, and idle eviction")
    @MainActor
    func webChannelAuditRegressions() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-wch-audit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = WebChannelPreferencesStore(fileURL: tmp.appendingPathComponent("prefs.json"))
        let pool = WebChannelSessionPool(preferencesStore: store, observeSystemLifecycle: false)
        let desc = WebChannelCatalog.netflix
        let _ = pool.webView(for: desc, pluginDirectoryURL: nil)
        defer { pool.releaseAllSessions() }
        pool.markChannelActive(desc.id)

        // Main frame starts playing.
        pool.handleMediaScriptMessage(["event": "playing", "playing": true, "audible": true], for: desc.id, isMainFrame: true)
        #expect(pool.playingChannelIDs.contains(desc.id))

        // Subframe pause/ended (e.g. ad iframe) must NOT clear main-frame playing state.
        pool.handleMediaScriptMessage(["event": "pause", "playing": false], for: desc.id, isMainFrame: false)
        #expect(pool.playingChannelIDs.contains(desc.id))
        pool.handleMediaScriptMessage(["event": "ended", "playing": false], for: desc.id, isMainFrame: false)
        #expect(pool.playingChannelIDs.contains(desc.id))

        // Authoritative user mute: in-page unmute/volumechange MUST NOT clear mutedChannelIDs.
        pool.setChannelMuted(true, for: desc.id)
        #expect(pool.isChannelMuted(desc.id))
        pool.handleMediaScriptMessage([
            "event": "playing",
            "playing": true,
            "audible": true,
            "volumeChanged": true,
            "anyUnmuted": true
        ], for: desc.id, isMainFrame: true)
        #expect(pool.isChannelMuted(desc.id))
        pool.setChannelMuted(false, for: desc.id)
        #expect(!pool.isChannelMuted(desc.id))

        // Selector safety: includes Netflix data-uia exact selectors and rejects loose Play substring selector.
        let script = WebChannelSessionPool.mediaBridgeUserScript
        #expect(script.contains(#"button[data-uia="control-play-pause-play"]"#))
        #expect(script.contains(#"button[data-uia="control-play-pause-pause"]"#))
        #expect(!script.contains(#"aria-label*="Play" i"#))
        #expect(script.contains("autoplay|playlist|airplay|display|replay"))

        // Idle eviction evicts inactive, non-playing tabs older than 600s while keeping playing/active ones.
        pool.markChannelInactive(desc.id)
        pool.handleMediaScriptMessage(["event": "pause", "playing": false], for: desc.id, isMainFrame: true)
        pool.setLastActivatedAtForTesting(Date(timeIntervalSinceNow: -601), for: desc.id)
        #expect(pool.evictIdleSessions(olderThan: 600) == 1)
    }
}
