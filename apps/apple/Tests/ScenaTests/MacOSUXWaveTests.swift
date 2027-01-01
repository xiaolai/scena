import Foundation
import os
@testable import ScenaApp
import ScenaDesignSystem
@testable import ScenaPluginSDK
@testable import StreamingChannelsPlugin
import Testing
@testable import TubeWallPlugin
@testable import WebChannelCore
import WebKit

@Suite("Scena macOS UX & Reliability Wave (#3613)")
struct MacOSUXWaveTests {
    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suite = "com.scenaplayer.tests.uxwave.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private static func makeExternalWebChannelPlugin(
        in pluginsDir: URL,
        slug: String,
        id: String,
        name: String,
        homeURL: String,
        allowedHosts: [String],
        authHosts: [String] = [],
        historyPatterns: [String] = ["/watch/"],
        darkTheme: [String: Any]? = nil
    ) throws {
        let dir = pluginsDir.appendingPathComponent(slug, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var wc: [String: Any] = [
            "systemImage": "film",
            "homeURL": homeURL,
            "allowedHosts": allowedHosts,
            "authHosts": authHosts,
            "historyPatterns": historyPatterns
        ]
        if let darkTheme {
            wc["darkTheme"] = darkTheme
        }
        let manifest: [String: Any] = [
            "id": id,
            "name": name,
            "version": "1.0.0",
            "summary": "Test channel \(name)",
            "capabilities": ["webChannel"],
            "permissions": ["network.outbound"],
            "webChannel": wc
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
        try data.write(to: dir.appendingPathComponent("plugin.json"))
    }

    // MARK: - Item 1: Auto-Enable Website Dark Theme

    @Test("Dark theme manifest decoding, validation, bootstrap script generation, and preferences persistence")
    @MainActor
    func darkThemeScriptAndManifest() throws {
        let dir = try Self.makeTempDir("scena-dark-theme")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ytJSON = """
        {
          "id": "com.scenaplayer.plugin.youtube",
          "name": "YouTube",
          "homeURL": "https://www.youtube.com/",
          "allowedHosts": ["youtube.com"],
          "darkTheme": {
            "colorScheme": "dark",
            "cookies": [
              { "name": "PREF", "value": "f6=400", "mergeSeparator": "&", "skipIfContains": ["f6="] }
            ]
          }
        }
        """
        let yt = try JSONDecoder().decode(WebChannelDescriptor.self, from: Data(ytJSON.utf8)).validated()
        #expect(yt.darkTheme?.colorScheme == "dark")
        #expect(yt.darkTheme?.cookies.first?.name == "PREF")
        #expect(yt.darkTheme?.cookies.first?.value == "f6=400")
        #expect(yt.darkTheme?.cookies.first?.skipIfContains == ["f6="])

        let script = try #require(WebChannelSessionPool.darkThemeBootstrapScript(for: yt, isDark: true))
        #expect(script.contains("color-scheme"))
        #expect(script.contains("style.colorScheme = 'dark'"))
        #expect(script.contains("PREF"))
        #expect(script.contains("f6=400"))
        #expect(!script.contains("invert("))
        #expect(WebChannelSessionPool.darkThemeBootstrapScript(for: yt, isDark: false) == nil)

        // Twitch localStorage hint
        let twitch = WebChannelDescriptor(
            id: "com.scenaplayer.plugin.twitch",
            name: "Twitch",
            homeURL: "https://www.twitch.tv/",
            allowedHosts: ["twitch.tv"],
            darkTheme: WebChannelDarkThemeConfig(colorScheme: "dark", localStorage: ["twilight.theme": "1"])
        )
        let twitchScript = try #require(WebChannelSessionPool.darkThemeBootstrapScript(for: twitch, isDark: true))
        #expect(twitchScript.contains("twilight.theme"))
        #expect(twitchScript.contains("getItem(key) === null"))

        // Invalid colorScheme and cookie semicolon injection rejected
        let badScheme = WebChannelDescriptor(
            id: "bad.scheme",
            name: "Bad",
            homeURL: "https://example.com/",
            allowedHosts: ["example.com"],
            darkTheme: WebChannelDarkThemeConfig(colorScheme: "sepia")
        )
        #expect(throws: WebChannelValidationError.self) { try badScheme.validated() }

        let badCookie = WebChannelDescriptor(
            id: "bad.cookie",
            name: "Bad",
            homeURL: "https://example.com/",
            allowedHosts: ["example.com"],
            darkTheme: WebChannelDarkThemeConfig(cookies: [WebChannelDarkThemeCookieHint(name: "PREF", value: "a;evil=1")])
        )
        #expect(throws: WebChannelValidationError.self) { try badCookie.validated() }

        // Preference defaults ON and persists OFF, while reading legacy flat dictionaries as default ON.
        let prefsURL = dir.appendingPathComponent("web-channels.json")
        let legacyJSON = #"{"com.example":{"regionID":"jp"}}"#
        try Data(legacyJSON.utf8).write(to: prefsURL)
        let legacyLoaded = WebChannelPreferencesStore(fileURL: prefsURL)
        #expect(legacyLoaded.preferDarkThemeOnWebChannels == true)
        #expect(legacyLoaded.preference(for: "com.example").regionID == "jp")

        legacyLoaded.preferDarkThemeOnWebChannels = false
        let reloaded = WebChannelPreferencesStore(fileURL: prefsURL)
        #expect(reloaded.preferDarkThemeOnWebChannels == false)
    }

    @Test("B-23: Live preferDarkThemeOnWebChannels toggle dispatches cookie store updates and JS storage/scheme scripts")
    @MainActor
    func liveDarkThemeToggleUpdatesCookiesAndScripts() async throws {
        let dir = try Self.makeTempDir("scena-live-dark-theme")
        defer { try? FileManager.default.removeItem(at: dir) }

        let prefs = WebChannelPreferencesStore(fileURL: dir.appendingPathComponent("web-channels.json"))
        prefs.preferDarkThemeOnWebChannels = false
        let pool = WebChannelSessionPool(preferencesStore: prefs, observeSystemLifecycle: false)
        defer { pool.releaseAllSessions() }

        let desc = WebChannelDescriptor(
            id: "com.scenaplayer.plugin.live-dark",
            name: "Live Dark",
            homeURL: "https://www.youtube.com/",
            allowedHosts: ["youtube.com"],
            darkTheme: WebChannelDarkThemeConfig(
                colorScheme: "dark",
                cookies: [
                    WebChannelDarkThemeCookieHint(
                        name: "PREF",
                        value: "f6=400",
                        mergeSeparator: "&",
                        skipIfContains: ["f6="]
                    )
                ],
                localStorage: ["twilight.theme": "1"]
            )
        )
        let _ = pool.webView(for: desc, pluginDirectoryURL: nil)

        var evaluatedScripts: [String] = []
        pool.darkThemeScriptEvaluator = { _, script in
            evaluatedScripts.append(script)
        }

        let storeCookies = OSAllocatedUnfairLock(initialState: [HTTPCookie]())
        let existingBase = try #require(HTTPCookie(properties: [
            .name: "PREF",
            .value: "tz=UTC",
            .domain: ".youtube.com",
            .path: "/",
            .secure: "TRUE"
        ]))
        storeCookies.withLock { $0 = [existingBase] }

        var recordedMutations: [[WebChannelSessionPool.DarkThemeCookieMutation]] = []
        pool.darkThemeCookieFetch = { _ in
            storeCookies.withLock { $0 }
        }
        pool.darkThemeCookieApply = { _, mutations in
            recordedMutations.append(mutations)
            storeCookies.withLock { cookies in
                for mutation in mutations {
                    cookies.removeAll { $0.name == mutation.cookie.name && $0.domain == mutation.cookie.domain && $0.path == mutation.cookie.path }
                    if mutation.action == .set {
                        cookies.append(mutation.cookie)
                    }
                }
            }
        }

        // Toggle ON live: immediately runs bootstrap JS (localStorage + color-scheme) and merges dark cookie.
        pool.preferDarkThemeOnWebChannels = true
        for _ in 0..<40 where recordedMutations.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(evaluatedScripts.count == 1)
        #expect(evaluatedScripts[0].contains("style.colorScheme = 'dark'"))
        #expect(evaluatedScripts[0].contains("data-scena-color-scheme"))
        #expect(evaluatedScripts[0].contains("twilight.theme"))
        #expect(recordedMutations.count == 1)
        #expect(recordedMutations[0].first?.action == .set)
        #expect(recordedMutations[0].first?.cookie.name == "PREF")
        #expect(recordedMutations[0].first?.cookie.value == "tz=UTC&f6=400")
        #expect(recordedMutations[0].first?.cookie.domain == ".youtube.com")

        // Toggle OFF live: immediately runs cleanup JS and un-merges dark cookie back to tz=UTC.
        pool.preferDarkThemeOnWebChannels = false
        for _ in 0..<40 where recordedMutations.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(evaluatedScripts.count == 2)
        #expect(evaluatedScripts[1].contains("removeChild(meta)"))
        #expect(evaluatedScripts[1].contains("twilight.theme"))
        #expect(evaluatedScripts[1].contains("removeItem(key)"))
        #expect(recordedMutations.count == 2)
        #expect(recordedMutations[1].first?.action == .set)
        #expect(recordedMutations[1].first?.cookie.name == "PREF")
        #expect(recordedMutations[1].first?.cookie.value == "tz=UTC")

        // Exact standalone dark cookie deletes cleanly on OFF; user-selected f6=800 is untouched on both ON and OFF.
        let standalone = try #require(HTTPCookie(properties: [
            .name: "PREF",
            .value: "f6=400",
            .domain: "www.youtube.com",
            .path: "/",
            .secure: "TRUE"
        ]))
        let offDelete = WebChannelSessionPool.resolveDarkThemeCookieMutations(
            for: desc,
            targetURL: URL(string: "https://www.youtube.com/watch?v=abc"),
            existingCookies: [standalone],
            enabled: false
        )
        #expect(offDelete.count == 1)
        #expect(offDelete[0].action == .delete)
        #expect(offDelete[0].cookie.name == "PREF")

        let userLight = try #require(HTTPCookie(properties: [
            .name: "PREF",
            .value: "f6=800&hl=en",
            .domain: ".youtube.com",
            .path: "/",
            .secure: "TRUE"
        ]))
        #expect(WebChannelSessionPool.resolveDarkThemeCookieMutations(
            for: desc,
            targetURL: URL(string: "https://www.youtube.com/"),
            existingCookies: [userLight],
            enabled: true
        ).isEmpty)
        #expect(WebChannelSessionPool.resolveDarkThemeCookieMutations(
            for: desc,
            targetURL: URL(string: "https://www.youtube.com/"),
            existingCookies: [userLight],
            enabled: false
        ).isEmpty)

        // Substring collision guard: f6=4000 must NOT be mutated when cleaning up f6=400.
        let prefixCollision = try #require(HTTPCookie(properties: [
            .name: "PREF",
            .value: "tz=UTC&f6=4000",
            .domain: ".youtube.com",
            .path: "/",
            .secure: "TRUE"
        ]))
        #expect(WebChannelSessionPool.resolveDarkThemeCookieMutations(
            for: desc,
            targetURL: URL(string: "https://www.youtube.com/"),
            existingCookies: [prefixCollision],
            enabled: false
        ).isEmpty)

        // Rapid ON -> OFF cancels stale fetch so OFF wins.
        let onFetchStarted = OSAllocatedUnfairLock(initialState: false)
        var applySeq: [String] = []
        pool.darkThemeCookieFetch = { _ in
            if !onFetchStarted.withLock({ let was = $0; $0 = true; return was }) {
                try? await Task.sleep(for: .milliseconds(80))
                return []
            }
            return [standalone]
        }
        pool.darkThemeCookieApply = { _, mutations in
            applySeq.append(mutations.map { $0.action == .set ? "set" : "delete" }.joined(separator: ","))
        }
        pool.preferDarkThemeOnWebChannels = true
        pool.preferDarkThemeOnWebChannels = false
        for _ in 0..<40 where applySeq.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(120))
        #expect(applySeq == ["delete"])
    }

    // MARK: - Item 2 & Item 3: Cross-Plugin Link Routing & IMDb Google OAuth

    @Test("Cross-plugin link routing handles Mini4K -> IMDb, disabled fallback, OAuth safety, and amazon.com exclusion")
    @MainActor
    func crossPluginLinkRoutingAndAuthHosts() throws {
        let dir = try Self.makeTempDir("scena-link-routing")
        defer { try? FileManager.default.removeItem(at: dir) }
        let pluginsDir = dir.appendingPathComponent("Plugins", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginsDir, withIntermediateDirectories: true)

        try Self.makeExternalWebChannelPlugin(
            in: pluginsDir,
            slug: "mini4k",
            id: "com.scenaplayer.plugin.mini4k",
            name: "Mini4K",
            homeURL: "https://mini4k.io/",
            allowedHosts: ["mini4k.io"]
        )
        try Self.makeExternalWebChannelPlugin(
            in: pluginsDir,
            slug: "imdb",
            id: "com.scenaplayer.plugin.imdb",
            name: "IMDb",
            homeURL: "https://www.imdb.com/",
            allowedHosts: ["imdb.com", "www.imdb.com", "amazon.com", "cloudfront.net"],
            authHosts: ["signin.imdb.com", "ap.imdb.com", "m.imdb.com", "eu.account.amazon.com"]
        )
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let app = AppModel(arguments: ["scena"], appSupportDir: dir, userDefaults: defaults)
        defer { app.shutdown() }

        let imdbDesc = try #require(app.webChannelDescriptor(for: "com.scenaplayer.plugin.imdb"))
        #expect(imdbDesc.primaryLinkHosts.contains("imdb.com"))
        #expect(!imdbDesc.primaryLinkHosts.contains("amazon.com"))
        #expect(!imdbDesc.primaryLinkHosts.contains("cloudfront.net"))

        // Start on Mini4K, route IMDb title link -> switches to IMDb & pushes Mini4K onto history stack.
        app.selectWebChannel(pluginID: "com.scenaplayer.plugin.mini4k")
        let imdbTitleURL = URL(string: "https://www.imdb.com/title/tt1375666/")!
        let routed = app.routeExternalWebChannelURL(imdbTitleURL, from: "com.scenaplayer.plugin.mini4k")
        #expect(routed == "IMDb")
        #expect(app.workspaceMode == .webChannel(pluginID: "com.scenaplayer.plugin.imdb"))
        #expect(app.webChannelPool.state(for: imdbDesc).currentURL == imdbTitleURL)
        #expect(app.canNavigateBack)
        app.navigateBack()
        #expect(app.workspaceMode == .webChannel(pluginID: "com.scenaplayer.plugin.mini4k"))

        // Never hijacks OAuth URLs or unrelated amazon.com links.
        #expect(app.routeExternalWebChannelURL(URL(string: "https://accounts.google.com/o/oauth2/auth")!, from: "com.scenaplayer.plugin.mini4k") == nil)
        #expect(app.routeExternalWebChannelURL(URL(string: "https://signin.imdb.com/oauth")!, from: "com.scenaplayer.plugin.mini4k") == nil)
        #expect(app.routeExternalWebChannelURL(URL(string: "https://www.imdb.com/ap/signin")!, from: "com.scenaplayer.plugin.mini4k") == nil)
        #expect(app.routeExternalWebChannelURL(URL(string: "https://www.amazon.com/dp/B012345678")!, from: "com.scenaplayer.plugin.mini4k") == nil)
        #expect(imdbDesc.longestMatchingPrimaryLinkHost(for: URL(string: "https://signin.imdb.com/oauth")!) == nil)

        // When IMDb is disabled, routing falls back (returns nil).
        app.setPluginEnabled("com.scenaplayer.plugin.imdb", enabled: false)
        app.selectWebChannel(pluginID: "com.scenaplayer.plugin.mini4k")
        #expect(app.routeExternalWebChannelURL(imdbTitleURL, from: "com.scenaplayer.plugin.mini4k") == nil)

        // Expanded commonAuthHosts & auth popup detection (normal imdb title _blank stays inline).
        for host in [
            "accounts.google.com", "accounts.youtube.com", "apis.google.com",
            "gds.google.com", "consent.google.com", "myaccount.google.com",
            "ssl.gstatic.com", "gstatic.com", "appleid.apple.com",
            "idmsa.apple.com", "login.microsoftonline.com", "login.live.com"
        ] {
            #expect(WebChannelNavigationPolicy.commonAuthHosts.contains(host))
        }
        #expect(WebChannelNavigationPolicy.isAuthPopupRequest(url: URL(string: "about:blank")!, descriptor: imdbDesc))
        #expect(WebChannelNavigationPolicy.isAuthPopupRequest(url: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!, descriptor: imdbDesc))
        #expect(WebChannelNavigationPolicy.isAuthPopupRequest(url: URL(string: "https://signin.imdb.com/oauth")!, descriptor: imdbDesc))
        #expect(WebChannelNavigationPolicy.isAuthPopupRequest(url: URL(string: "https://eu.account.amazon.com/ap/signin")!, descriptor: imdbDesc))
        #expect(!WebChannelNavigationPolicy.isAuthPopupRequest(url: imdbTitleURL, descriptor: imdbDesc))

        // Coordinator handleCreateWebViewDecision routes target="_blank" links via routeExternal without external open.
        var noticed: String?
        var openedExternal = false
        let state = WebChannelSessionState()
        let coordinator = WebChannelCoordinator(
            descriptor: imdbDesc,
            state: state,
            onNotice: { noticed = $0 }
        )
        let ok = coordinator.handleCreateWebViewDecision(
            .openExternally,
            url: imdbTitleURL,
            navigationType: .linkActivated,
            loadInPlace: {},
            openExternal: { _ in openedExternal = true },
            routeExternal: { _ in "IMDb" }
        )
        #expect(ok)
        #expect(!openedExternal)
        #expect(noticed == "Opened in IMDb")
    }

    // MARK: - Item 4: RAM-Adaptive Pool & Preconnect Cooldown

    @Test("RAM-adaptive maxLiveWebViews, memory pressure trimming, and preconnect deduplication")
    @MainActor
    func ramAdaptivePoolAndPreconnect() async throws {
        #expect(WebChannelSessionPool.maxLiveWebViews(forPhysicalMemoryBytes: 8 * 1_073_741_824) == 3)
        #expect(WebChannelSessionPool.maxLiveWebViews(forPhysicalMemoryBytes: 16 * 1_073_741_824) == 3)
        #expect(WebChannelSessionPool.maxLiveWebViews(forPhysicalMemoryBytes: 16 * 1_073_741_824 + 536_870_912) == 3)
        #expect(WebChannelSessionPool.maxLiveWebViews(forPhysicalMemoryBytes: 24 * 1_073_741_824) == 4)
        #expect(WebChannelSessionPool.maxLiveWebViews(forPhysicalMemoryBytes: 32 * 1_073_741_824) == 4)

        let dir = try Self.makeTempDir("scena-preconnect")
        defer { try? FileManager.default.removeItem(at: dir) }
        let pool = WebChannelSessionPool(
            preferencesStore: WebChannelPreferencesStore(fileURL: dir.appendingPathComponent("web-channels.json")),
            observeSystemLifecycle: false
        )
        var preconnectedURLs: [URL] = []
        pool.preconnectHandler = { url in
            preconnectedURLs.append(url)
        }
        let desc = WebChannelDescriptor(
            id: "com.test.fast",
            name: "Fast",
            homeURL: "https://fast.example.com/",
            allowedHosts: ["fast.example.com"]
        )
        let now = Date()
        pool.preconnect(to: desc, now: now)
        pool.preconnect(to: desc, now: now.addingTimeInterval(5))
        try await Task.sleep(for: .milliseconds(50))
        #expect(preconnectedURLs.count == 1)

        // Cooldown expired allows next warmup.
        pool.preconnect(to: desc, now: now.addingTimeInterval(WebChannelSessionPool.preconnectCooldownSeconds + 1))
        try await Task.sleep(for: .milliseconds(50))
        #expect(preconnectedURLs.count == 2)

        // Memory pressure trims idle non-active WebViews while preserving the active channel.
        let activeDesc = WebChannelDescriptor(id: "com.test.active", name: "Active", homeURL: "https://active.example.com/", allowedHosts: ["active.example.com"])
        let idleDesc = WebChannelDescriptor(id: "com.test.idle", name: "Idle", homeURL: "https://idle.example.com/", allowedHosts: ["idle.example.com"])
        _ = pool.webView(for: idleDesc)
        _ = pool.webView(for: activeDesc)
        #expect(pool.hasLiveWebView(for: idleDesc.id))
        #expect(pool.hasLiveWebView(for: activeDesc.id))
        pool.handleMemoryPressureCritical()
        #expect(!pool.hasLiveWebView(for: idleDesc.id))
        #expect(pool.hasLiveWebView(for: activeDesc.id))

        // Cooldown check is independent from in-flight guard (blocked even after prior call finished).
        pool.preconnect(to: desc, now: now.addingTimeInterval(WebChannelSessionPool.preconnectCooldownSeconds + 10))
        try await Task.sleep(for: .milliseconds(50))
        #expect(preconnectedURLs.count == 2)
    }

    // MARK: - Item 5: Video Wall Recursive Scan & Feedback + HUD Pin

    @Test("WallStageController scans nested folders with depth/skip reporting and persists Pin Controls")
    @MainActor
    func tubeWallScanAndPin() throws {
        let dir = try Self.makeTempDir("scena-wall-scan")
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("Movies", isDirectory: true)
        let nested = root.appendingPathComponent("Season1/Ep1", isDirectory: true)
        let hidden = root.appendingPathComponent(".hidden", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)

        try Data("mp4".utf8).write(to: nested.appendingPathComponent("clip.mp4"))
        try Data("mkv".utf8).write(to: root.appendingPathComponent("other.mkv"))
        try Data("hidden".utf8).write(to: hidden.appendingPathComponent("secret.mp4"))

        // Symlink escaping root must be skipped.
        let outside = dir.appendingPathComponent("outside.mp4")
        try Data("out".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.mp4"), withDestinationURL: outside)

        let report = WallStageController.scanFolderReport(root)
        #expect(report.playableURLs.map(\.lastPathComponent) == ["clip.mp4"])
        #expect(report.skippedVideoCount == 1)

        let settingsDir = dir.appendingPathComponent("plugin-settings", isDirectory: true)
        let controller = WallStageController(
            favoritesRootDirectory: dir.appendingPathComponent("Favs"),
            tasteProfileURL: dir.appendingPathComponent("taste.json"),
            feedSupportDirectory: dir,
            allowLaunchctl: false
        )
        let hostContext = PluginHostContext(
            pluginID: "com.scenaplayer.plugin.tubewall",
            settingsDirectoryURL: settingsDir,
            snapshotProvider: { PlaybackSnapshot() },
            actions: PluginHostActions()
        )
        controller.attach(context: hostContext)
        controller.setFilter(.hasBookmarks)
        controller.addManualFolder(root)
        #expect(controller.activeFilter == .all)
        #expect(controller.statusMessage == "Loaded 1 video from Movies")

        let mkvOnly = dir.appendingPathComponent("MKVOnly", isDirectory: true)
        try FileManager.default.createDirectory(at: mkvOnly, withIntermediateDirectories: true)
        try Data("mkv".utf8).write(to: mkvOnly.appendingPathComponent("a.mkv"))
        try Data("webm".utf8).write(to: mkvOnly.appendingPathComponent("b.webm"))
        controller.addManualFolder(mkvOnly)
        #expect(controller.statusMessage?.contains("No MP4/MOV/M4V videos in MKVOnly") == true)
        #expect(controller.statusMessage?.contains("2 other video files") == true)

        // Truncated scan reports honestly.
        #expect(WallStageController.maxScanEntries == 20_000)
        let truncatedReport = WallStageController.scanFolderReport(root, maxDepth: 4, maxEntries: 1)
        #expect(truncatedReport.truncated)

        // Pin/hover locks chrome visible and persists across reload.
        controller.isControlsPinned = false
        controller.isControlsHovered = false
        #expect(!controller.shouldLockChromeVisible)
        controller.toggleControlsPinned()
        #expect(controller.isControlsPinned)
        #expect(controller.shouldLockChromeVisible)

        let reloaded = WallStageController(
            favoritesRootDirectory: dir.appendingPathComponent("Favs"),
            tasteProfileURL: dir.appendingPathComponent("taste.json"),
            feedSupportDirectory: dir,
            allowLaunchctl: false
        )
        reloaded.attach(context: hostContext)
        #expect(reloaded.isControlsPinned)

        controller.toggleControlsPinned()
        controller.isControlsHovered = true
        #expect(controller.shouldLockChromeVisible)
    }

    // MARK: - Item 6: Secret Plugins + ⌘⌥⇧H

    @Test("Secret plugins start hidden, auto-open on single reveal, exclude shortcuts/routing/history, and release on hide")
    @MainActor
    func secretPluginsLifecycle() throws {
        let dir = try Self.makeTempDir("scena-secret-plugins")
        defer { try? FileManager.default.removeItem(at: dir) }
        let pluginsDir = dir.appendingPathComponent("Plugins", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginsDir, withIntermediateDirectories: true)

        try Self.makeExternalWebChannelPlugin(
            in: pluginsDir,
            slug: "public-site",
            id: "com.scenaplayer.plugin.publicsite",
            name: "Public Site",
            homeURL: "https://public.example.com/",
            allowedHosts: ["public.example.com"]
        )
        try Self.makeExternalWebChannelPlugin(
            in: pluginsDir,
            slug: "vault-site",
            id: "com.scenaplayer.plugin.vaultsite",
            name: "Vault Site",
            homeURL: "https://vault.example.com/",
            allowedHosts: ["vault.example.com"],
            historyPatterns: ["/watch/"]
        )

        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let app = AppModel(arguments: ["scena"], appSupportDir: dir, userDefaults: defaults)
        defer { app.shutdown() }

        app.setChannelSecret(true, for: "com.scenaplayer.plugin.vaultsite")
        #expect(!app.isSecretModeRevealed)
        #expect(app.isChannelSecret("com.scenaplayer.plugin.vaultsite"))

        // Hidden: omitted from sidebar, shortcuts, and cross-plugin routing.
        let hiddenGrouped = app.groupedSidebarSections()
        #expect(!hiddenGrouped.showsSecretSection)
        #expect(!hiddenGrouped.otherChannelItems.contains { $0.id.contains("vaultsite") })
        #expect(!app.visibleSidebarShortcuts.contains { $0.sidebarID.contains("vaultsite") })
        #expect(app.routeExternalWebChannelURL(URL(string: "https://vault.example.com/watch/1")!, from: "com.scenaplayer.plugin.publicsite") == nil)

        // Reveal: since exactly 1 secret plugin exists, opens it immediately and shows Secret section.
        app.toggleSecretModeRevealed()
        #expect(app.isSecretModeRevealed)
        #expect(app.workspaceMode == .webChannel(pluginID: "com.scenaplayer.plugin.vaultsite"))
        let revealedGrouped = app.groupedSidebarSections()
        #expect(revealedGrouped.showsSecretSection)
        #expect(revealedGrouped.secretChannelItems.count == 1)
        #expect(!app.visibleSidebarShortcuts.contains { $0.sidebarID.contains("vaultsite") })

        // Even while revealed, watch history event MUST NOT be recorded for secret plugins.
        let secretItem = ParsedWebChannelWatchItem(
            pluginID: "com.scenaplayer.plugin.vaultsite",
            contentID: "vid-1",
            canonicalURL: URL(string: "https://vault.example.com/watch/1")!,
            title: "Private Clip",
            channelName: "Vault Site",
            artworkURL: nil
        )
        app.webChannelPool.onWatchHistoryEvent?(secretItem)
        #expect(app.watchHistoryStore.entries.isEmpty)

        // Create live session, set hero/history/ratings state, then hide -> purges everything cleanly.
        let secretDesc = try #require(app.webChannelDescriptor(for: "com.scenaplayer.plugin.vaultsite"))
        let secretState = app.webChannelPool.state(for: secretDesc)
        secretState.nowPlayingTitle = "Secret Title"
        secretState.pageTitle = "Secret Page"
        _ = app.webChannelPool.webView(for: secretDesc)
        #expect(app.webChannelPool.hasLiveWebView(for: secretDesc.id))
        app.notifySourceStartedPlaying(.webChannel(secretDesc.id))
        #expect(app.lastActivePlaybackSource == .webChannel(secretDesc.id))

        app.workspaceMode = .library
        app.selectWebChannel(pluginID: "com.scenaplayer.plugin.vaultsite")
        app.workspaceMode = .recentlyWatched
        app.webChannelRatingLookupKeys["com.scenaplayer.plugin.vaultsite"] = "stale-key"

        app.toggleSecretModeRevealed()
        #expect(!app.isSecretModeRevealed)
        #expect(!app.webChannelPool.hasLiveWebView(for: secretDesc.id))
        #expect(app.lastActivePlaybackSource == nil)
        #expect(secretState.nowPlayingTitle == nil)
        #expect(secretState.pageTitle.isEmpty)
        #expect(app.webChannelRatingLookupKeys["com.scenaplayer.plugin.vaultsite"] == nil)
        #expect(!app.groupedSidebarSections().showsSecretSection)
        #expect(!app.visibleWebChannels.contains { $0.id == "com.scenaplayer.plugin.vaultsite" })

        // Back skips hidden secret entries straight to Library.
        app.navigateBack()
        #expect(app.workspaceMode == .library)

        // Launch flags (--netflix, --primevideo, --channel) refuse hidden secret channels.
        let nfDefaults = Self.makeIsolatedDefaults()
        defer { nfDefaults.defaults.removePersistentDomain(forName: nfDefaults.suiteName) }
        let secretPrefs = WebChannelPreferencesStore(fileURL: dir.appendingPathComponent("web-channels.json"))
        #expect(secretPrefs.setSecret(true, for: WebChannelCatalog.netflixID))
        let appHiddenLaunch = AppModel(arguments: ["scena", "--netflix"], appSupportDir: dir, userDefaults: nfDefaults.defaults)
        defer { appHiddenLaunch.shutdown() }
        #expect(appHiddenLaunch.workspaceMode != .webChannel(pluginID: WebChannelCatalog.netflixID))

        // Write failure in setSecret rolls back in-memory state instead of silently lying.
        let dirAsFile = dir.appendingPathComponent("unwritable-prefs.json", isDirectory: true)
        try FileManager.default.createDirectory(at: dirAsFile, withIntermediateDirectories: true)
        let badStore = WebChannelPreferencesStore(fileURL: dirAsFile)
        let saved = badStore.setSecret(true, for: "com.example.secret")
        #expect(!saved)
        #expect(!badStore.isSecret(for: "com.example.secret"))
    }

    // MARK: - P0 Regression: Background / Silent WebChannel Audio Focus Steal

    @Test("Muted/silent previews and non-active background channels never steal audio focus from active Apple TV+")
    @MainActor
    func audioFocusProtectsActiveChannel() throws {
        let dir = try Self.makeTempDir("scena-audio-focus-p0")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let appleTVID = "com.scenaplayer.plugin.appletv"
        let bgID = "com.scenaplayer.plugin.imdb"
        let app = AppModel(arguments: ["scena"], appSupportDir: dir, userDefaults: defaults)
        defer { app.shutdown() }

        let pool = app.webChannelPool
        let appleTVDesc = WebChannelDescriptor(
            id: appleTVID,
            name: "Apple TV+",
            homeURL: "https://tv.apple.com/",
            allowedHosts: ["tv.apple.com"]
        )
        let bgDesc = WebChannelDescriptor(
            id: bgID,
            name: "IMDb",
            homeURL: "https://www.imdb.com/",
            allowedHosts: ["imdb.com"]
        )
        let fgID = "com.scenaplayer.plugin.youtube"
        let fgDesc = WebChannelDescriptor(
            id: fgID,
            name: "YouTube",
            homeURL: "https://www.youtube.com/",
            allowedHosts: ["youtube.com"]
        )
        _ = pool.webView(for: appleTVDesc)
        _ = pool.webView(for: bgDesc)

        var focusEvents: [String] = []
        pool.onChannelStartedPlaying = { channelID in
            focusEvents.append(channelID)
            app.notifySourceStartedPlaying(.webChannel(channelID))
        }

        // Foreground Apple TV+ starts playing audibly.
        pool.markChannelActive(appleTVID)
        pool.handleMediaScriptMessage(["event": "play", "playing": true, "audible": true], for: appleTVID)
        #expect(focusEvents == [appleTVID])
        #expect(pool.isChannelPlaying(appleTVID))
        #expect(pool.audiblePlayingChannelIDs.contains(appleTVID))

        // 1. Muted/silent background channel starting playback must NEVER fire focus or pause Apple TV+.
        pool.handleMediaScriptMessage(["event": "play", "playing": true, "audible": false], for: bgID)
        #expect(focusEvents == [appleTVID])
        #expect(pool.isChannelPlaying(appleTVID))

        // 2. Non-active background channel reporting audible playback must NEVER steal focus or pause Apple TV+.
        pool.handleMediaScriptMessage(["event": "playing", "playing": true, "audible": true], for: bgID)
        #expect(focusEvents == [appleTVID])
        #expect(pool.isChannelPlaying(appleTVID))

        // 3. Foreground channel transitioning silent -> audible MUST still trigger focus.
        _ = pool.webView(for: fgDesc)
        pool.markChannelActive(fgID)
        pool.handleMediaScriptMessage(["event": "play", "playing": true, "audible": false], for: fgID)
        #expect(focusEvents == [appleTVID])
        #expect(pool.isChannelPlaying(appleTVID))

        pool.handleMediaScriptMessage(["event": "playing", "playing": true, "audible": true], for: fgID)
        #expect(focusEvents == [appleTVID, fgID])
        #expect(!pool.isChannelPlaying(appleTVID))
        #expect(pool.isChannelPlaying(fgID))

        // 4. Muting then unmuting foreground channel while playing triggers focus on unmute transition.
        pool.setChannelMuted(true, for: fgID)
        #expect(!pool.audiblePlayingChannelIDs.contains(fgID))
        pool.setChannelMuted(false, for: fgID)
        #expect(focusEvents == [appleTVID, fgID, fgID])
    }

    // MARK: - Wave A Hardening Regressions

    @Test("Poll-loop background playback never steals focus from foreground Cinema when activeChannelID is nil")
    @MainActor
    func pollLoopCannotStealFocusFromCinema() throws {
        let dir = try Self.makeTempDir("scena-poll-focus")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let app = AppModel(arguments: ["scena"], appSupportDir: dir, userDefaults: defaults)
        defer { app.shutdown() }
        let pool = app.webChannelPool

        let bgDesc = WebChannelDescriptor(
            id: "com.scenaplayer.plugin.bgvideo",
            name: "BG Video",
            homeURL: "https://bg.example.org/",
            allowedHosts: ["bg.example.org"]
        )
        _ = pool.webView(for: bgDesc)
        pool.clearActiveChannel()
        app.session.engineDidUpdatePlaying(true)

        var focusEvents: [String] = []
        pool.onChannelStartedPlaying = { id in
            focusEvents.append(id)
            app.notifySourceStartedPlaying(.webChannel(id))
        }

        // Poll-loop style update (allowFocusWhenNoActiveChannel: false) must NEVER pause Cinema.
        pool.setPlayingChannelIDs([bgDesc.id], allowFocusWhenNoActiveChannel: false)
        #expect(focusEvents.isEmpty)
        #expect(app.session.isPlaying)

        // Background 'play' and 'playing' script messages while Cinema is foreground must both suppress focus theft.
        pool.handleMediaScriptMessage(["event": "play", "playing": true, "audible": true], for: bgDesc.id)
        #expect(focusEvents.isEmpty)
        #expect(app.session.isPlaying)

        pool.handleMediaScriptMessage(["event": "playing", "playing": true, "audible": true], for: bgDesc.id)
        #expect(focusEvents.isEmpty)
        #expect(app.session.isPlaying)

        // mediaBridgeUserScript must not force audible=true solely from mediaSession.playbackState === 'playing'.
        #expect(!WebChannelSessionPool.mediaBridgeUserScript.contains("else if (mediaSessionPlaying) {\n                    audible = true;"))
    }

    @Test("Unified Shared Profile routes default/secret/isolated stores cleanly and rolls back on write failure")
    @MainActor
    func unifiedSharedProfileRoutingAndRollback() throws {
        let dir = try Self.makeTempDir("scena-shared-profile")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let app = AppModel(arguments: ["scena"], appSupportDir: dir, userDefaults: defaults)
        defer { app.shutdown() }
        let pool = app.webChannelPool

        let descA = WebChannelDescriptor(
            id: "com.example.chanA",
            name: "Chan A",
            homeURL: "https://a.example.org/",
            allowedHosts: ["a.example.org"]
        )
        let descB = WebChannelDescriptor(
            id: "com.example.chanB",
            name: "Chan B",
            homeURL: "https://b.example.org/",
            allowedHosts: ["b.example.org"]
        )

        let wvA = pool.webView(for: descA)
        wvA.stopLoading()
        let wvB = pool.webView(for: descB)
        wvB.stopLoading()
        #expect(wvA.configuration.websiteDataStore.identifier == WebChannelDescriptor.sharedDefaultDataStoreID)
        #expect(wvB.configuration.websiteDataStore.identifier == WebChannelDescriptor.sharedDefaultDataStoreID)

        // Marking secret routes automatically to the shared secret store (distinct from Default).
        #expect(pool.preferencesStore.setSecret(true, for: descB.id))
        pool.releaseSessionIfStoreChanged(for: descB)
        let wvBSecret = pool.webView(for: descB)
        wvBSecret.stopLoading()
        #expect(wvBSecret.configuration.websiteDataStore.identifier == WebChannelDescriptor.sharedSecretDataStoreID)
        #expect(WebChannelDescriptor.sharedSecretDataStoreID != WebChannelDescriptor.sharedDefaultDataStoreID)

        // Opting into isolated profile overrides to deterministic per-channel UUID.
        #expect(pool.setUseIsolatedProfile(true, for: descA))
        let wvAIsolated = pool.webView(for: descA)
        wvAIsolated.stopLoading()
        #expect(wvAIsolated.configuration.websiteDataStore.identifier == descA.isolatedDataStoreID)

        // Write failure rolls back useIsolatedProfile cleanly.
        let badFile = dir.appendingPathComponent("bad-prefs.json", isDirectory: true)
        try FileManager.default.createDirectory(at: badFile, withIntermediateDirectories: true)
        let badPrefs = WebChannelPreferencesStore(fileURL: badFile)
        #expect(!badPrefs.setUseIsolatedProfile(true, for: "com.example.x"))
        #expect(!badPrefs.useIsolatedProfile(for: "com.example.x"))

        // Reserved shared profile UUIDs must be rejected by both descriptor validation and PluginManager import.
        let reservedDesc = WebChannelDescriptor(
            id: "com.example.reserved",
            name: "Reserved",
            homeURL: "https://reserved.example.org/",
            allowedHosts: ["reserved.example.org"],
            isolatedDataStoreID: WebChannelDescriptor.sharedDefaultDataStoreID
        )
        #expect(throws: WebChannelValidationError.reservedDataStoreID(WebChannelDescriptor.sharedDefaultDataStoreID)) {
            _ = try reservedDesc.validated()
        }
        let secretReservedDesc = WebChannelDescriptor(
            id: "com.example.reserved2",
            name: "Reserved2",
            homeURL: "https://reserved2.example.org/",
            allowedHosts: ["reserved2.example.org"],
            isolatedDataStoreID: WebChannelDescriptor.sharedSecretDataStoreID
        )
        #expect(throws: WebChannelValidationError.reservedDataStoreID(WebChannelDescriptor.sharedSecretDataStoreID)) {
            _ = try secretReservedDesc.validated()
        }
        let staging = dir.appendingPathComponent("reserved-import.json")
        try Data("""
        {
          "id": "com.example.plugin.badstore",
          "name": "Bad Store",
          "version": "1.0.0",
          "capabilities": ["webChannel"],
          "webChannel": {
            "homeURL": "https://bad.example.org/",
            "allowedHosts": ["bad.example.org"],
            "isolatedDataStoreID": "\(WebChannelDescriptor.sharedDefaultDataStoreID.uuidString)"
          }
        }
        """.utf8).write(to: staging)
        #expect(throws: Error.self) {
            try app.pluginManager.importExternalPlugin(from: staging)
        }
    }

    @Test("hasLegacyPerChannelDataStores inspects disk UUID folders without initializing WebKit")
    @MainActor
    func hasLegacyPerChannelDataStoresDiskCheck() async throws {
        let dir = try Self.makeTempDir("scena-legacy-stores")
        defer { try? FileManager.default.removeItem(at: dir) }
        let pool = WebChannelSessionPool(
            preferencesStore: WebChannelPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json"))
        )
        let defaultDir = dir.appendingPathComponent(WebChannelDescriptor.sharedDefaultDataStoreID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
        #expect(!(await pool.hasLegacyPerChannelDataStores(websiteDataStoreDirectoryURL: dir)))

        let legacyID = UUID()
        let legacyDir = dir.appendingPathComponent(legacyID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        #expect(await pool.hasLegacyPerChannelDataStores(websiteDataStoreDirectoryURL: dir))
        #expect(!(await pool.hasLegacyPerChannelDataStores(knownIsolatedIDs: [legacyID], websiteDataStoreDirectoryURL: dir)))
    }

    @Test("Auth popup prefixes, data: subframes, and eviction protection for active auth popups")
    @MainActor
    func authPopupExpansionAndEvictionProtection() throws {
        let dir = try Self.makeTempDir("scena-auth-wave-a")
        defer { try? FileManager.default.removeItem(at: dir) }

        let desc = WebChannelDescriptor(
            id: "com.example.sso",
            name: "SSO Channel",
            homeURL: "https://sso-demo.example.org/",
            allowedHosts: ["sso-demo.example.org"],
            authHosts: ["sso-demo.example.org", "weixin.qq.com", "qq.com"]
        )
        #expect(WebChannelNavigationPolicy.commonAuthHosts.contains("oauth2.googleapis.com"))
        #expect(WebChannelNavigationPolicy.isAuthPathOrSubdomain(URL(string: "https://open.weixin.qq.com/connect/qrconnect")!))
        #expect(WebChannelNavigationPolicy.isAuthPathOrSubdomain(URL(string: "https://ptlogin2.qq.com/xlogin")!))
        #expect(WebChannelNavigationPolicy.isAuthPopupRequest(url: URL(string: "https://oauth2.googleapis.com/token")!, descriptor: desc))

        // Both subframe and main-frame data: navigations are blocked (Wave 1 security hardening).
        if case .block = WebChannelNavigationPolicy.decide(url: URL(string: "data:text/html,hi")!, descriptor: desc, isMainFrame: false) {
            // expected
        } else {
            Issue.record("Expected subframe data: navigation to be blocked")
        }
        if case .block = WebChannelNavigationPolicy.decide(url: URL(string: "data:text/html,hi")!, descriptor: desc, isMainFrame: true) {
            // expected
        } else {
            Issue.record("Expected top-level data: navigation to be blocked")
        }

        // Dark theme host scoping & cleanup script & auto scheme.
        let yt = WebChannelDescriptor(
            id: "com.example.yt",
            name: "YouTube",
            homeURL: "https://www.youtube.com/",
            allowedHosts: ["youtube.com"],
            darkTheme: WebChannelDarkThemeConfig(
                colorScheme: "dark",
                cookies: [WebChannelDarkThemeCookieHint(name: "PREF", value: "f6=400", mergeSeparator: "&", skipIfContains: ["f6="])],
                localStorage: ["twilight.theme": "1"]
            )
        )
        let bootstrap = try #require(WebChannelSessionPool.darkThemeBootstrapScript(for: yt, isDark: true))
        #expect(bootstrap.contains("isPrimaryChannelHost()"))
        #expect(bootstrap.contains("existingVal.includes('f6=')"))
        let cleanup = WebChannelSessionPool.darkThemeCleanupScript(for: yt)
        #expect(cleanup.contains("data-scena-color-scheme"))
        #expect(cleanup.contains("twilight.theme"))
        #expect(cleanup.contains("isPrimary"))

        let autoDesc = WebChannelDescriptor(
            id: "com.example.auto",
            name: "Auto",
            homeURL: "https://auto.example.org/",
            allowedHosts: ["auto.example.org"],
            darkTheme: WebChannelDarkThemeConfig(colorScheme: "auto")
        )
        #expect(WebChannelSessionPool.darkThemeBootstrapScript(for: autoDesc, isDark: true) == nil)
    }

    @Test("TubeWall skips packages, flags maxDepth truncation, rejects empty folders, and syncs mute/error state")
    @MainActor
    func tubeWallWaveAHardening() throws {
        let dir = try Self.makeTempDir("scena-wall-wave-a")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Create a .app package containing an .mp4 (must be skipped) and a folder exceeding maxDepth.
        let pkg = dir.appendingPathComponent("FakeApp.app", isDirectory: true)
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        try Data("mp4".utf8).write(to: pkg.appendingPathComponent("inside.mp4"))

        let deep = dir.appendingPathComponent("L1/L2", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("mp4".utf8).write(to: deep.appendingPathComponent("deep.mp4"))

        let depthLimited = WallStageController.scanFolderReport(dir, maxDepth: 1, maxEntries: 20_000)
        #expect(depthLimited.playableURLs.isEmpty)
        #expect(depthLimited.truncated)

        let emptyDir = dir.appendingPathComponent("EmptyFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        let controller = WallStageController(
            favoritesRootDirectory: dir.appendingPathComponent("Favs"),
            tasteProfileURL: dir.appendingPathComponent("taste.json"),
            feedSupportDirectory: dir,
            allowLaunchctl: false
        )
        controller.addManualFolder(emptyDir)
        #expect(!controller.manualFolderURLs.contains(emptyDir.standardizedFileURL))

        let tile = WallTileController(id: "t1", url: dir.appendingPathComponent("missing.mp4"))
        tile.recordLoadFailure("Decode failed")
        #expect(tile.loadError == "Decode failed")
        #expect(!tile.isPlaying)
        tile.retry()
        #expect(tile.loadError == nil)

        tile.transitionVolume(to: 0.8, muted: false, crossfadeEnabled: false)
        #expect(!tile.isMuted)
        tile.transitionVolume(to: 0.0, muted: true, crossfadeEnabled: true, durationSeconds: 0.02)
        #expect(tile.isMuted)
        tile.teardown()

        // Adding 17 streams must keep stream #17 on page 0 and focused as heroTileID.
        for idx in 1...17 {
            let url = URL(string: "https://stream.example.org/video-\(idx).mp4")!
            controller.enqueueStreamURL(url, title: "Stream \(idx)")
        }
        let latestID = "https://stream.example.org/video-17.mp4"
        #expect(controller.currentPage == 0)
        #expect(controller.heroTileID == latestID)
        #expect(controller.visibleTiles.first?.id == latestID)
        for t in controller.visibleTiles { t.teardown() }
    }

    @Test("Playback defaults persist, secret history stays hidden, and secret add shows locked OSD")
    @MainActor
    func playbackDefaultsAndSecretHardening() throws {
        let dir = try Self.makeTempDir("scena-secret-defaults")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = Self.makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let app1 = AppModel(arguments: ["scena"], appSupportDir: dir, userDefaults: defaults)
        app1.defaultPlaybackRate = 1.5
        app1.defaultLoopEnabled = true
        let added = try app1.addExternalWebChannel(
            name: "HiddenVault",
            homeURL: "https://vault.example.org/",
            isSecret: true
        )
        #expect(app1.isChannelSecret(added.id))
        #expect(app1.osdMessage?.text == ScenaLocalized.osdSecretPluginAddedLocked)

        // Hidden secret channel history entry must not appear in visibleWatchHistoryEntries.
        app1.watchHistoryStore.record(
            id: "secret-entry",
            sourcePluginID: added.id,
            sourceKind: .webChannel,
            title: "Secret Video",
            subtitle: "HiddenVault",
            resumeTarget: "https://vault.example.org/watch/1",
            artworkPathOrURL: nil,
            positionSeconds: nil,
            durationSeconds: nil
        )
        app1.watchHistoryStore.record(
            id: "public-entry",
            sourcePluginID: "core.local",
            sourceKind: .local,
            title: "Public Video",
            subtitle: nil,
            resumeTarget: "/tmp/public.mp4",
            artworkPathOrURL: nil,
            positionSeconds: nil,
            durationSeconds: nil
        )
        #expect(app1.visibleWatchHistoryEntries.map(\.id) == ["public-entry"])
        app1.handleSidebarSelection(PluginManager.channelSidebarID(for: added.id))
        #expect(app1.activeWebChannel == nil)
        app1.shutdown()

        // Relaunch restores persisted defaultPlaybackRate and defaultLoopEnabled.
        let app2 = AppModel(arguments: ["scena"], appSupportDir: dir, userDefaults: defaults)
        defer { app2.shutdown() }
        #expect(app2.defaultPlaybackRate == 1.5)
        #expect(app2.defaultLoopEnabled == true)
        #expect(app2.session.rate == 1.5)
        #expect(app2.session.loopEnabled == true)
    }

    @Test("Real-seam ExternalStdioPlugin spawns scena-ytdlp via posix_spawn, passes proxy/PATH, and PluginManager prunes/rewrites state")
    @MainActor
    func realSeamYTDLPAndPluginManagerPersistence() async throws {
        let dir = try Self.makeTempDir("scena-real-seam")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. sanitizedEnvironment preserves proxy vars and appends Homebrew bins to PATH.
        let env = ExternalStdioPlugin.sanitizedEnvironment(
            pluginID: "com.test.ytdlp",
            sourceEnvironment: [
                "PATH": "/usr/bin:/bin",
                "HTTPS_PROXY": "http://proxy.invalid:7890",
                "no_proxy": "localhost"
            ]
        )
        #expect(env["HTTPS_PROXY"] == "http://proxy.invalid:7890")
        #expect(env["no_proxy"] == "localhost")
        #expect(env["PATH"]?.contains("/opt/homebrew/bin") == true)
        #expect(env["PATH"]?.contains("/usr/local/bin") == true)

        // 2. Real-seam media.inspect round-trip spawning the actual plugins/yt-dlp/bin/scena-ytdlp executable.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // ScenaTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .deletingLastPathComponent() // apps
            .deletingLastPathComponent() // repo root
        let ytdlpDir = repoRoot.appendingPathComponent("plugins/yt-dlp", isDirectory: true)
        let manifestURL = ytdlpDir.appendingPathComponent("plugin.json")
        let manifestData = try Data(contentsOf: manifestURL)
        let manifest = try PluginManager.decodeExternalManifest(data: manifestData, pluginDirectoryURL: ytdlpDir)
        let plugin = ExternalStdioPlugin(
            manifest: manifest,
            manifestURL: manifestURL,
            pluginDirectoryURL: ytdlpDir,
            timeout: 5.0
        )

        let mediaURL = dir.appendingPathComponent("demo.mp4")
        let sidecarURL = dir.appendingPathComponent("demo.info.json")
        try Data("fake-mp4".utf8).write(to: mediaURL)
        try Data("""
        {
          "title": "Real Seam Test",
          "uploader": "Scena QA",
          "duration": 60.0,
          "chapters": [{"start_time": 0, "title": "Intro"}, {"start_time": 30, "title": "Main"}],
          "heatmap": [
            {"start_time": 0, "end_time": 20, "value": 0.2},
            {"start_time": 20, "end_time": 40, "value": 0.9},
            {"start_time": 40, "end_time": 60, "value": 0.3}
          ]
        }
        """.utf8).write(to: sidecarURL)

        let inspected = try #require(await plugin.inspectMedia(url: mediaURL, duration: 60.0))
        #expect(inspected.overlay?.kind == "timelineCurve")
        #expect(inspected.inspector?.sections?.contains(where: { $0.title == "Chapters" }) == true)

        // 3. Corrupt plugins-state.json is backed up once and rewritten cleanly on recovery.
        let pmDir = dir.appendingPathComponent("pm-corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: pmDir, withIntermediateDirectories: true)
        let stateURL = pmDir.appendingPathComponent("plugins-state.json")
        try Data("{not json".utf8).write(to: stateURL)

        _ = PluginManager(appSupportDir: pmDir)
        let backupsAfterFirst = try FileManager.default.contentsOfDirectory(atPath: pmDir.path)
            .filter { $0.contains(".corrupt") }
        #expect(backupsAfterFirst.count == 1)
        _ = PluginManager(appSupportDir: pmDir)
        let backupsAfterSecond = try FileManager.default.contentsOfDirectory(atPath: pmDir.path)
            .filter { $0.contains(".corrupt") }
        #expect(backupsAfterSecond.count == 1)

        // 4. removeChannel prunes pinnedChannelIDs and channelOrder.
        let store = WebChannelCatalogStore(appSupportDir: pmDir)
        store.ensureDirectories()
        let added = try store.addChannel(name: "TempChan", homeURL: "https://temp.example.org/")
        store.togglePinChannel(added.id)
        #expect(store.isChannelPinned(added.id))
        try store.removeChannel(id: added.id)
        #expect(!store.isChannelPinned(added.id))
    }
}
