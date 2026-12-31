import AppKit
import Foundation
@testable import ScenaApp
import ScenaDesignSystem
@testable import StreamingChannelsPlugin
import Testing
import TubeWallPlugin
import WebChannelCore

@Suite("5-Tab Settings Split & Web Channel Async/Allow-Host Tests")
struct SettingsConsolidationTests {
    @Test("SettingsTab has exactly 6 tabs with Channels and Ratings separated and resolves legacy CLI queries")
    func settingsTabsAndLegacyMapping() {
        #expect(SettingsTab.allCases == [.general, .playback, .channels, .plugins, .videoWall, .ratings])
        #expect(SettingsTab.resolve("general") == .general)
        #expect(SettingsTab.resolve("playback") == .playback)
        #expect(SettingsTab.resolve("channels") == .channels)
        #expect(SettingsTab.resolve("netflix") == .channels)
        #expect(SettingsTab.resolve("primevideo") == .channels)
        #expect(SettingsTab.resolve("plugins") == .plugins)
        #expect(SettingsTab.resolve("tubewall") == .videoWall)
        #expect(SettingsTab.resolve("video-wall") == .videoWall)
        #expect(SettingsTab.resolve("videowall") == .videoWall)
        #expect(SettingsTab.resolve("ratings") == .ratings)
        #expect(SettingsTab.resolve("imdb") == .ratings)
        #expect(SettingsTab.resolve("douban") == .ratings)
        #expect(SettingsTab.resolve("tmdb") == .ratings)
    }

    @Test("AppModel supports --video-wall primary CLI flag, --tubewall alias, and live pageTitle")
    @MainActor
    func cliAndWindowTitle() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-w2-cli-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-w2-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(arguments: ["scena", "--video-wall"], appSupportDir: tmp, userDefaults: defaults)
        #expect(model.workspaceMode == .stage(pluginID: TubeWallPlugin.pluginID))
        #expect(model.currentWindowTitle == "Wall")
        #expect(model.showMenuBarIcon == true)
        #expect(model.closeToTray == true)
        #expect(model.dockAnimationEnabled == true)
        #expect(model.trayAnimationStyle == .buildEcho)

        model.closeToTray = false
        let reloadedClosePref = AppModel(arguments: ["scena", "--settings-tab", "ratings"], appSupportDir: tmp, userDefaults: defaults)
        #expect(reloadedClosePref.closeToTray == false)
        #expect(reloadedClosePref.selectedSettingsTab == .ratings)

        // Explicit legacy UserDefaults opt-out migrates to .off when trayAnimationStyle is absent.
        defaults.set(false, forKey: AppModel.dockAnimationEnabledDefaultsKey)
        let optedOutModel = AppModel(arguments: ["scena", "--video-wall"], appSupportDir: tmp, userDefaults: defaults)
        #expect(optedOutModel.dockAnimationEnabled == false)
        #expect(optedOutModel.trayAnimationStyle == .off)

        // Explicit trayAnimationStyle persists and overrides legacy boolean.
        optedOutModel.trayAnimationStyle = .depthShimmer
        #expect(optedOutModel.dockAnimationEnabled == true)
        let shimmerModel = AppModel(arguments: ["scena", "--video-wall"], appSupportDir: tmp, userDefaults: defaults)
        #expect(shimmerModel.trayAnimationStyle == .depthShimmer)
        #expect(shimmerModel.dockAnimationEnabled == true)

        let legacyModel = AppModel(arguments: ["scena", "--tubewall"], appSupportDir: tmp, userDefaults: defaults)
        #expect(legacyModel.workspaceMode == .stage(pluginID: TubeWallPlugin.pluginID))

        model.selectWebChannel(pluginID: WebChannelCatalog.netflixID)
        #expect(model.currentWindowTitle == "Netflix")
        let state = model.webChannelPool.state(for: WebChannelCatalog.netflix)
        state.pageTitle = "Breaking Bad — Netflix"
        #expect(model.currentWindowTitle == "Breaking Bad — Netflix")
    }

    @Test("WebChannelSessionPool persists allow-host overrides and JS dialog helper fails safe without window")
    @MainActor
    func webChannelAllowHostAndAsyncDialogFallback() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-w2-web-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let prefsURL = tmp.appendingPathComponent("web-channels.json")
        let store = WebChannelPreferencesStore(fileURL: prefsURL)
        let pool = WebChannelSessionPool(preferencesStore: store)

        let blockedURL = URL(string: "https://cdn.helper.example.com/stream")!
        #expect(
            WebChannelNavigationPolicy.decide(
                url: blockedURL,
                descriptor: WebChannelCatalog.netflix,
                extraAllowedHosts: store.extraAllowedHosts(for: WebChannelCatalog.netflixID)
            ) == .openExternally
        )

        let state = pool.state(for: WebChannelCatalog.netflix)
        state.lastBlockedHost = "cdn.helper.example.com"
        state.lastBlockedURL = blockedURL
        pool.allowBlockedHostAndReload(for: WebChannelCatalog.netflix)

        // Reload preferences store from disk to verify persistence
        let reloadedStore = WebChannelPreferencesStore(fileURL: prefsURL)
        #expect(reloadedStore.extraAllowedHosts(for: WebChannelCatalog.netflixID) == ["cdn.helper.example.com"])
        #expect(
            WebChannelNavigationPolicy.decide(
                url: blockedURL,
                descriptor: WebChannelCatalog.netflix,
                extraAllowedHosts: reloadedStore.extraAllowedHosts(for: WebChannelCatalog.netflixID)
            ) == .allow
        )

        // Nil-window alert helper completes immediately without blocking runloop
        var responseReceived: NSApplication.ModalResponse?
        WebChannelCoordinator.presentAlertSheet(alert: NSAlert(), in: nil) { resp in
            responseReceived = resp
        }
        #expect(responseReceived == .alertSecondButtonReturn)
    }
}
