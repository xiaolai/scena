import AppKit
import Foundation
import LibraryPlugin
import PodcastsPlugin
@testable import ScenaApp
import ScenaDesignSystem
import ScenaPluginSDK
import Testing
import TubeWallPlugin
import WebChannelCore

@Suite("Theater Chrome, Appearance & Contextual Toolbar Tests")
struct TheaterChromeTests {
    @Test("ScenaAppearanceMode defaults to dark and maps cleanly to ColorScheme")
    func appearanceModeDefaults() {
        #expect(ScenaAppearanceMode.defaultMode == .dark)
        #expect(ScenaAppearanceMode.dark.colorScheme == .dark)
        #expect(ScenaAppearanceMode.system.colorScheme == nil)
        #expect(ScenaAppearanceMode.light.colorScheme == .light)
        #expect(ScenaAppearanceMode.parse(nil) == .dark)
        #expect(ScenaAppearanceMode.parse("unknown") == .dark)
        #expect(ScenaAppearanceMode.parse("DARK") == .dark)
        #expect(ScenaAppearanceMode.parse("light") == .light)
        #expect(ScenaAppearanceMode.parse("system") == .system)
    }

    @Test("TheaterChromePolicy handles browse, Lights-Down collapse, idle fade, top-edge peek, and sidebar override")
    func lightsDownStateMachine() {
        // 1. Library always stays in browse chrome
        let libOut = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .library, isPlaying: true, pointerIdleSeconds: 10, sidebarOpen: true)
        )
        #expect(!libOut.isLightsDown)
        #expect(libOut.effectiveSidebarVisible)
        #expect(libOut.chromeOpacity == 1.0)
        #expect(!libOut.isEdgeToEdge)

        // 2. Cinema playing: collapses sidebar, keeps chrome visible < 2.0s idle, fades at >= 2.0s idle
        let cinemaActive = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerIdleSeconds: 0.5)
        )
        #expect(cinemaActive.isLightsDown)
        #expect(!cinemaActive.effectiveSidebarVisible)
        #expect(cinemaActive.chromeOpacity == 1.0)
        #expect(cinemaActive.isEdgeToEdge)

        let cinemaIdle = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerIdleSeconds: 2.0)
        )
        #expect(cinemaIdle.isLightsDown)
        #expect(!cinemaIdle.effectiveSidebarVisible)
        #expect(cinemaIdle.chromeOpacity == 0.0)
        #expect(!cinemaIdle.showsTopToolbarContent)

        // 3. Top-edge hover peeks toolbar cleanly without interrupting playback
        let cinemaPeek = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerAtTopEdge: true, pointerIdleSeconds: 8.0)
        )
        #expect(cinemaPeek.isLightsDown)
        #expect(!cinemaPeek.effectiveSidebarVisible)
        #expect(cinemaPeek.chromeOpacity == 1.0)
        #expect(cinemaPeek.showsTopToolbarContent)

        // 4. User Cmd+S override wins during Lights-Down and restores toolbar opacity
        let cinemaOverride = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerIdleSeconds: 8.0, userSidebarOverride: true)
        )
        #expect(cinemaOverride.effectiveSidebarVisible)
        #expect(cinemaOverride.chromeOpacity == 1.0)

        // 5. Cinema paused keeps sidebar collapsed by default and surfaces HUD immediately
        let cinemaPaused = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: false, pointerIdleSeconds: 8.0, sidebarOpen: true)
        )
        #expect(!cinemaPaused.isLightsDown)
        #expect(!cinemaPaused.effectiveSidebarVisible)
        #expect(cinemaPaused.isEdgeToEdge)
        #expect(cinemaPaused.chromeOpacity == 1.0)
        #expect(cinemaPaused.showsTopToolbarContent)

        // 5b. Cinema paused honors explicit userSidebarOverride = true
        let cinemaPausedOverride = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: false, pointerIdleSeconds: 8.0, userSidebarOverride: true, sidebarOpen: true)
        )
        #expect(cinemaPausedOverride.effectiveSidebarVisible)
        #expect(!cinemaPausedOverride.isEdgeToEdge)
        #expect(cinemaPausedOverride.chromeOpacity == 1.0)

        // 6. TubeWall preserves sidebarOpen regardless of playback; edge-to-edge whenever sidebar is hidden.
        let wallPlaying = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: true, pointerIdleSeconds: 3.0, sidebarOpen: false)
        )
        #expect(wallPlaying.isLightsDown)
        #expect(!wallPlaying.effectiveSidebarVisible)
        #expect(wallPlaying.isEdgeToEdge)
        #expect(wallPlaying.chromeOpacity == 0.0)

        let wallPlayingOpen = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: true, pointerIdleSeconds: 3.0, sidebarOpen: true)
        )
        #expect(wallPlayingOpen.isLightsDown)
        #expect(wallPlayingOpen.effectiveSidebarVisible)
        #expect(!wallPlayingOpen.isEdgeToEdge)
        #expect(wallPlayingOpen.chromeOpacity == 1.0)
        #expect(wallPlayingOpen.showsTopToolbarContent)
        #expect(!wallPlayingOpen.fadesNativeTitlebar)

        let wallPaused = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: false, pointerIdleSeconds: 3.0, sidebarOpen: true)
        )
        #expect(!wallPaused.isLightsDown)
        #expect(wallPaused.effectiveSidebarVisible)
        #expect(!wallPaused.isEdgeToEdge)
        #expect(wallPaused.chromeOpacity == 1.0)

        let wallPausedSidebarHidden = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: false, pointerIdleSeconds: 3.0, sidebarOpen: false)
        )
        #expect(!wallPausedSidebarHidden.isLightsDown)
        #expect(!wallPausedSidebarHidden.effectiveSidebarVisible)
        #expect(wallPausedSidebarHidden.isEdgeToEdge)
        #expect(wallPausedSidebarHidden.chromeOpacity == 1.0)

        // 7. WebChannel browse keeps chrome visible; watch route enters Lights-Down for opacity only without collapsing sidebar.
        #expect(!TheaterChromePolicy.isWebWatchURL(URL(string: "https://www.netflix.com/browse")))
        #expect(!TheaterChromePolicy.isWebWatchURL(URL(string: "https://www.primevideo.com/detail/0ABC")))
        #expect(TheaterChromePolicy.isWebWatchURL(URL(string: "https://www.netflix.com/watch/81234567")))
        #expect(TheaterChromePolicy.isWebWatchURL(URL(string: "https://www.example.com/player/42")))

        let webBrowse = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .webChannel, isPlaying: false, isWebWatchRoute: false, pointerIdleSeconds: 5.0, sidebarOpen: true)
        )
        #expect(!webBrowse.isLightsDown)
        #expect(webBrowse.effectiveSidebarVisible)
        #expect(!webBrowse.isEdgeToEdge)
        #expect(webBrowse.chromeOpacity == 1.0)
        #expect(webBrowse.showsTopToolbarContent)

        let webWatch = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .webChannel, isPlaying: true, isWebWatchRoute: true, pointerIdleSeconds: 8.0, sidebarOpen: false)
        )
        #expect(webWatch.isLightsDown)
        #expect(!webWatch.effectiveSidebarVisible)
        #expect(webWatch.isEdgeToEdge)
        #expect(webWatch.chromeOpacity == 0.0)
        #expect(!webWatch.showsTopToolbarContent)

        let webWatchPaused = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .webChannel, isPlaying: false, isWebWatchRoute: true, pointerIdleSeconds: 8.0, sidebarOpen: false)
        )
        #expect(!webWatchPaused.isLightsDown)
        #expect(!webWatchPaused.effectiveSidebarVisible)
        #expect(webWatchPaused.isEdgeToEdge)
        #expect(webWatchPaused.chromeOpacity == 1.0)
        #expect(webWatchPaused.showsTopToolbarContent)
        #expect(!webWatchPaused.fadesNativeTitlebar)

        let webWatchOpen = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .webChannel, isPlaying: true, isWebWatchRoute: true, pointerIdleSeconds: 8.0, sidebarOpen: true)
        )
        #expect(webWatchOpen.isLightsDown)
        #expect(webWatchOpen.effectiveSidebarVisible)
        #expect(!webWatchOpen.isEdgeToEdge)
        #expect(webWatchOpen.chromeOpacity == 1.0)
        #expect(webWatchOpen.showsTopToolbarContent)
        #expect(!webWatchOpen.fadesNativeTitlebar)

        let webWatchPeek = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .webChannel, isPlaying: true, isWebWatchRoute: true, pointerAtTopEdge: true, pointerIdleSeconds: 8.0)
        )
        #expect(webWatchPeek.isLightsDown)
        #expect(webWatchPeek.chromeOpacity == 1.0)
        #expect(webWatchPeek.showsTopToolbarContent)

        let webSidebarOpen = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .webChannel, isPlaying: false, userSidebarOverride: true, sidebarOpen: false)
        )
        #expect(!webSidebarOpen.isLightsDown)
        #expect(webSidebarOpen.effectiveSidebarVisible)
        #expect(!webSidebarOpen.isEdgeToEdge)
        #expect(webSidebarOpen.chromeOpacity == 1.0)
        #expect(webSidebarOpen.showsTopToolbarContent)

        // 7b. inspectorVisible locks chrome visible across Cinema, TubeWall, and Web watch routes
        let cinemaInspector = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerIdleSeconds: 10.0, inspectorVisible: true)
        )
        #expect(cinemaInspector.isLightsDown)
        #expect(cinemaInspector.chromeOpacity == 1.0)
        #expect(cinemaInspector.showsTopToolbarContent)
        #expect(!cinemaInspector.fadesNativeTitlebar)

        let wallInspector = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: true, pointerIdleSeconds: 10.0, inspectorVisible: true)
        )
        #expect(wallInspector.chromeOpacity == 1.0)
        #expect(!wallInspector.fadesNativeTitlebar)

        let webInspector = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .webChannel, isPlaying: true, isWebWatchRoute: true, pointerIdleSeconds: 10.0, inspectorVisible: true)
        )
        #expect(webInspector.chromeOpacity == 1.0)
        #expect(!webInspector.fadesNativeTitlebar)

        // 8. Top-edge peek hit zone math (48pt)
        #expect(TheaterChromePolicy.isPointerInTopEdgePeekZone(locationYInWindow: 680, windowHeight: 680))
        #expect(TheaterChromePolicy.isPointerInTopEdgePeekZone(locationYInWindow: 632, windowHeight: 680))
        #expect(!TheaterChromePolicy.isPointerInTopEdgePeekZone(locationYInWindow: 631, windowHeight: 680))
        #expect(!TheaterChromePolicy.isPointerInTopEdgePeekZone(locationYInWindow: 100, windowHeight: 0))
    }

    @Test("TheaterToolbarPolicy returns strictly contextual items with zero dead controls")
    func contextualToolbarMatrix() {
        let libEmpty = TheaterToolbarPolicy.items(for: .library, canRefreshLibrary: false)
        #expect(libEmpty == [.addFolder, .openFile, .openURL])

        let libFolders = TheaterToolbarPolicy.items(for: .library, canRefreshLibrary: true)
        #expect(libFolders == [.addFolder, .openFile, .openURL, .refreshLibrary])
        #expect(!libFolders.contains(.inspectorToggle))

        let cinema = TheaterToolbarPolicy.items(for: .cinema)
        #expect(cinema == [.inspectorToggle])
        #expect(!cinema.contains(.miniPlayer))
        #expect(!cinema.contains(.openFile))
        #expect(!cinema.contains(.addFolder))

        let netflix = TheaterToolbarPolicy.items(for: .webChannel, hasRegionPresets: false)
        #expect(netflix == [.webNavControls, .webOverflowMenu])
        #expect(!netflix.contains(.openFile))
        #expect(!netflix.contains(.addFolder))
        #expect(!netflix.contains(.inspectorToggle))

        let prime = TheaterToolbarPolicy.items(for: .webChannel, hasRegionPresets: true)
        #expect(prime == [.webNavControls, .webOverflowMenu])
        #expect(!prime.contains(.webRegionMenu))
        #expect(!prime.contains(.openFile))
        #expect(!prime.contains(.addFolder))
        #expect(!prime.contains(.inspectorToggle))

        let wall = TheaterToolbarPolicy.items(for: .tubeWall)
        #expect(wall == [.tubeWallOpenFolder, .tubeWallStreamURL, .tubeWallDirectorMenu])
        #expect(!wall.contains(.inspectorToggle))
    }

    @Test("AppModel honors calm 2-section sidebar, CLI --open-library + --disable-plugin fallback, and --appearance")
    @MainActor
    func appModelLaunchAndSidebarContract() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-chrome-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-chrome-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            arguments: ["scena", "--open-library", "--disable-plugin", LibraryPlugin.pluginID],
            appSupportDir: tmp,
            userDefaults: defaults
        )
        #expect(model.appearanceMode == .dark)
        #expect(model.webChannelPool.preferencesStore.fileURL.deletingLastPathComponent().standardizedFileURL == tmp.standardizedFileURL)
        #expect(model.workspaceMode == .stage(pluginID: PodcastsPlugin.pluginID))
        #expect(!model.pluginManager.isEnabled(LibraryPlugin.pluginID))

        let sections = model.pluginManager.sidebarSections
        #expect(sections.map(\.title) == ["Watch", "CHANNELS"])
        #expect(sections[0].items.map(\.title) == ["Podcasts", "Wall"])
        #expect(sections[1].items.map(\.title) == ["Netflix", "Prime Video"])

        let lightModel = AppModel(arguments: ["scena", "--appearance=light"], appSupportDir: tmp, userDefaults: defaults)
        #expect(lightModel.appearanceMode == .light)

        let darkModel = AppModel(arguments: ["scena", "--netflix", "--appearance", "dark"], appSupportDir: tmp, userDefaults: defaults)
        #expect(darkModel.appearanceMode == .dark)
        #expect(darkModel.theaterRoute == .webChannel)
        #expect(!darkModel.theaterChromeOutput.isLightsDown)
        #expect(darkModel.theaterChromeOutput.effectiveSidebarVisible)
        #expect(!darkModel.theaterChromeOutput.isEdgeToEdge)
        #expect(darkModel.theaterChromeOutput.showsTopToolbarContent)
        #expect(darkModel.theaterChromeOutput.chromeOpacity == 1.0)

        // Closing sidebar via toggleSidebar hides it; opening again restores it.
        darkModel.toggleSidebar()
        #expect(!darkModel.theaterChromeOutput.effectiveSidebarVisible)

        darkModel.toggleSidebar()
        #expect(darkModel.theaterChromeOutput.effectiveSidebarVisible)
        #expect(darkModel.sidebarOpen)
        darkModel.setPluginEnabled(LibraryPlugin.pluginID, enabled: true)
        darkModel.selectLibrary()
        #expect(darkModel.theaterChromeOutput.effectiveSidebarVisible)
        #expect(!darkModel.theaterChromeOutput.isEdgeToEdge)
        #expect(darkModel.theaterChromeOutput.showsTopToolbarContent)
        #expect(darkModel.theaterChromeOutput.chromeOpacity == 1.0)
    }

    @Test("AppModel.updatePointerState preserves userSidebarOverride == false when pausing Cinema")
    @MainActor
    func pausingCinemaPreservesCollapsedSidebar() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-pause-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-pause-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        model.workspaceMode = .cinema
        model.userSidebarOverride = false
        model.session.engineDidUpdatePlaying(true)
        model.updatePointerState(atTopEdge: false, idleSeconds: 0)
        #expect(!model.theaterChromeOutput.effectiveSidebarVisible)

        // Idle during playback fades HUD; pointer activity wakes it.
        model.updatePointerState(atTopEdge: false, idleSeconds: 3.0)
        #expect(model.theaterChromeOutput.chromeOpacity == 0.0)
        model.updatePointerState(atTopEdge: false, idleSeconds: 0)
        #expect(model.theaterChromeOutput.chromeOpacity == 1.0)

        // Re-assert userSidebarOverride = false during playback, then pause -> must NOT clear it.
        model.userSidebarOverride = false
        model.session.engineDidUpdatePlaying(false)
        model.updatePointerState(atTopEdge: false, idleSeconds: 5.0)
        #expect(model.userSidebarOverride == false)
        #expect(!model.theaterChromeOutput.effectiveSidebarVisible)
        #expect(model.theaterChromeOutput.chromeOpacity == 1.0)
        #expect(model.theaterChromeOutput.isEdgeToEdge)
    }

    @Test("TheaterChromeOutput.fadesNativeTitlebar is true strictly during idle edge-to-edge local playback")
    func fadesNativeTitlebarInvariant() {
        #expect(!TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .library, isPlaying: true, pointerIdleSeconds: 10.0)
        ).fadesNativeTitlebar)

        #expect(TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .webChannel, isPlaying: true, isWebWatchRoute: true, pointerIdleSeconds: 10.0, sidebarOpen: false)
        ).fadesNativeTitlebar)

        #expect(!TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .webChannel, isPlaying: true, isWebWatchRoute: true, pointerIdleSeconds: 10.0, sidebarOpen: true)
        ).fadesNativeTitlebar)

        #expect(!TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .webChannel, isPlaying: true, isWebWatchRoute: true, pointerIdleSeconds: 10.0, sidebarOpen: false, inspectorVisible: true)
        ).fadesNativeTitlebar)

        #expect(!TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: false, pointerIdleSeconds: 10.0)
        ).fadesNativeTitlebar)

        #expect(!TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerIdleSeconds: 1.99)
        ).fadesNativeTitlebar)

        #expect(!TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerAtTopEdge: true, pointerIdleSeconds: 10.0)
        ).fadesNativeTitlebar)

        #expect(!TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerIdleSeconds: 10.0, userSidebarOverride: true)
        ).fadesNativeTitlebar)

        #expect(!TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: false, pointerIdleSeconds: 10.0)
        ).fadesNativeTitlebar)

        #expect(!TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: true, pointerIdleSeconds: 1.5)
        ).fadesNativeTitlebar)

        #expect(!TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: true, pointerAtTopEdge: true, pointerIdleSeconds: 10.0)
        ).fadesNativeTitlebar)

        #expect(!TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: true, pointerIdleSeconds: 10.0, userSidebarOverride: true)
        ).fadesNativeTitlebar)

        #expect(TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerAtTopEdge: false, pointerIdleSeconds: 2.0)
        ).fadesNativeTitlebar)

        #expect(TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerAtTopEdge: false, pointerIdleSeconds: 5.0, userSidebarOverride: false)
        ).fadesNativeTitlebar)

        #expect(TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: true, pointerAtTopEdge: false, pointerIdleSeconds: 2.0, sidebarOpen: false)
        ).fadesNativeTitlebar)

        #expect(!TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: true, pointerAtTopEdge: false, pointerIdleSeconds: 2.0, sidebarOpen: true)
        ).fadesNativeTitlebar)

        // Regression (#3689): visible sidebar with nil userSidebarOverride never fades chrome or titlebar.
        // Note: on .cinema, sidebar defaults collapsed when userSidebarOverride == nil; fade is gated off whenever effectiveSidebarVisible == true.
        let cinemaVisibleDefault = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerIdleSeconds: 5.0, userSidebarOverride: true, sidebarOpen: true)
        )
        #expect(cinemaVisibleDefault.effectiveSidebarVisible)
        #expect(cinemaVisibleDefault.chromeOpacity == 1.0)
        #expect(cinemaVisibleDefault.showsTopToolbarContent)
        #expect(!cinemaVisibleDefault.fadesNativeTitlebar)

        let cinemaCollapsedDefault = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerIdleSeconds: 5.0, userSidebarOverride: nil, sidebarOpen: true)
        )
        #expect(!cinemaCollapsedDefault.effectiveSidebarVisible)
        #expect(cinemaCollapsedDefault.chromeOpacity == 0.0)
        #expect(!cinemaCollapsedDefault.showsTopToolbarContent)
        #expect(cinemaCollapsedDefault.fadesNativeTitlebar)

        let webVisibleDefault = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .webChannel, isPlaying: true, isWebWatchRoute: true, pointerIdleSeconds: 5.0, userSidebarOverride: nil, sidebarOpen: true)
        )
        #expect(webVisibleDefault.effectiveSidebarVisible)
        #expect(webVisibleDefault.chromeOpacity == 1.0)
        #expect(webVisibleDefault.showsTopToolbarContent)
        #expect(!webVisibleDefault.fadesNativeTitlebar)

        let wallVisibleDefault = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: true, pointerIdleSeconds: 5.0, userSidebarOverride: nil, sidebarOpen: true)
        )
        #expect(wallVisibleDefault.effectiveSidebarVisible)
        #expect(wallVisibleDefault.chromeOpacity == 1.0)
        #expect(wallVisibleDefault.showsTopToolbarContent)
        #expect(!wallVisibleDefault.fadesNativeTitlebar)

        #expect(TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: true, pointerAtTopEdge: false, pointerIdleSeconds: 5.0, userSidebarOverride: false)
        ).fadesNativeTitlebar)
    }

    @Test("Sidebar visibility and edge-to-edge layout are strictly invariant across isPlaying transitions on every route")
    @MainActor
    func sidebarInvariantAcrossPlaybackTransitions() {
        for sidebarOpen in [false, true] {
            let libPaused = TheaterChromePolicy.resolve(
                TheaterChromeInput(route: .library, isPlaying: false, pointerIdleSeconds: 8.0, sidebarOpen: sidebarOpen)
            )
            let libPlaying = TheaterChromePolicy.resolve(
                TheaterChromeInput(route: .library, isPlaying: true, pointerIdleSeconds: 8.0, sidebarOpen: sidebarOpen)
            )
            #expect(libPaused.isEdgeToEdge == libPlaying.isEdgeToEdge)

            let podPaused = TheaterChromePolicy.resolve(
                TheaterChromeInput(route: .podcasts, isPlaying: false, pointerIdleSeconds: 8.0, sidebarOpen: sidebarOpen)
            )
            let podPlaying = TheaterChromePolicy.resolve(
                TheaterChromeInput(route: .podcasts, isPlaying: true, pointerIdleSeconds: 8.0, sidebarOpen: sidebarOpen)
            )
            #expect(podPaused.isEdgeToEdge == podPlaying.isEdgeToEdge)

            for isWatch in [false, true] {
                let webPaused = TheaterChromePolicy.resolve(
                    TheaterChromeInput(route: .webChannel, isPlaying: false, isWebWatchRoute: isWatch, pointerIdleSeconds: 8.0, sidebarOpen: sidebarOpen)
                )
                let webPlaying = TheaterChromePolicy.resolve(
                    TheaterChromeInput(route: .webChannel, isPlaying: true, isWebWatchRoute: isWatch, pointerIdleSeconds: 8.0, sidebarOpen: sidebarOpen)
                )
                #expect(webPaused.effectiveSidebarVisible == sidebarOpen)
                #expect(webPlaying.effectiveSidebarVisible == sidebarOpen)
                #expect(webPaused.isEdgeToEdge == webPlaying.isEdgeToEdge)
                #expect(webPaused.isEdgeToEdge == (isWatch && !sidebarOpen))
            }
            let wallPaused = TheaterChromePolicy.resolve(
                TheaterChromeInput(route: .tubeWall, isPlaying: false, pointerIdleSeconds: 8.0, sidebarOpen: sidebarOpen)
            )
            let wallPlaying = TheaterChromePolicy.resolve(
                TheaterChromeInput(route: .tubeWall, isPlaying: true, pointerIdleSeconds: 8.0, sidebarOpen: sidebarOpen)
            )
            #expect(wallPaused.effectiveSidebarVisible == sidebarOpen)
            #expect(wallPlaying.effectiveSidebarVisible == sidebarOpen)
            #expect(wallPaused.isEdgeToEdge == wallPlaying.isEdgeToEdge)
        }

        for overrideVal: Bool? in [nil, true, false] {
            let expected = overrideVal ?? false
            let cinemaPaused = TheaterChromePolicy.resolve(
                TheaterChromeInput(route: .cinema, isPlaying: false, pointerIdleSeconds: 8.0, userSidebarOverride: overrideVal)
            )
            let cinemaPlaying = TheaterChromePolicy.resolve(
                TheaterChromeInput(route: .cinema, isPlaying: true, pointerIdleSeconds: 8.0, userSidebarOverride: overrideVal)
            )
            #expect(cinemaPaused.effectiveSidebarVisible == expected)
            #expect(cinemaPlaying.effectiveSidebarVisible == expected)
            #expect(cinemaPaused.isEdgeToEdge == cinemaPlaying.isEdgeToEdge)
        }

        // updatePointerState must NEVER wipe userSidebarOverride on playback start/resume.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-sidebar-inv-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-sidebar-inv-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        model.workspaceMode = .cinema
        model.userSidebarOverride = true
        model.session.engineDidUpdatePlaying(false)
        model.updatePointerState(atTopEdge: false, idleSeconds: 0)
        model.session.engineDidUpdatePlaying(true)
        model.updatePointerState(atTopEdge: false, idleSeconds: 5.0)
        #expect(model.userSidebarOverride == true)
        #expect(model.theaterChromeOutput.effectiveSidebarVisible == true)

        model.userSidebarOverride = false
        model.session.engineDidUpdatePlaying(false)
        model.updatePointerState(atTopEdge: false, idleSeconds: 0)
        model.session.engineDidUpdatePlaying(true)
        model.updatePointerState(atTopEdge: false, idleSeconds: 5.0)
        #expect(model.userSidebarOverride == false)
        #expect(model.theaterChromeOutput.effectiveSidebarVisible == false)

        // On non-cinema routes, toggleSidebar/syncSidebarVisibilityFromUser update sidebarOpen directly and clear userSidebarOverride.
        model.selectTubeWall()
        model.sidebarOpen = true
        model.toggleSidebar()
        #expect(model.sidebarOpen == false)
        #expect(model.userSidebarOverride == nil)
        model.syncSidebarVisibilityFromUser(true)
        #expect(model.sidebarOpen == true)
        #expect(model.userSidebarOverride == nil)
    }

    @Test("AppModel.reloadActiveRoute and canReloadActiveRoute follow active workspace route safely")
    @MainActor
    func reloadActiveRouteContract() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-reload-test-\(UUID().uuidString)", isDirectory: true)
        let mediaDir = tmp.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-reload-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(arguments: ["scena", "--open-library"], appSupportDir: tmp, userDefaults: defaults)
        #expect(!model.canReloadActiveRoute)
        model.reloadActiveRoute()

        model.libraryPlugin.store.addFolder(mediaDir)
        #expect(model.canReloadActiveRoute)
        model.reloadActiveRoute()

        model.workspaceMode = .recentlyWatched
        #expect(!model.canReloadActiveRoute)
        model.reloadActiveRoute()

        model.workspaceMode = .cinema
        #expect(!model.canReloadActiveRoute)
        model.reloadActiveRoute()

        model.selectTubeWall()
        #expect(!model.canReloadActiveRoute)
        model.reloadActiveRoute()

        model.selectWebChannel(pluginID: WebChannelCatalog.netflixID)
        #expect(model.canReloadActiveRoute)
        model.reloadActiveRoute()
    }

    @Test("NavigationHistoryStack deduplicates, enforces max 50, and prevents traversal loops")
    @MainActor
    func navigationHistoryStackAndWebChannelFallthrough() {
        var stack = NavigationHistoryStack<WorkspaceMode>(maxEntries: 50)
        #expect(!stack.canGoBack)
        #expect(!stack.canGoForward)

        // Consecutive identical routes deduplicate cleanly
        stack.recordTransition(from: .library, to: .library)
        #expect(!stack.canGoBack)

        stack.recordTransition(from: .library, to: .recentlyWatched)
        stack.recordTransition(from: .recentlyWatched, to: .stage(pluginID: "p"))
        #expect(stack.backStack.count == 2)
        #expect(stack.popBack(current: .stage(pluginID: "p")) == .recentlyWatched)
        #expect(stack.forwardStack == [.stage(pluginID: "p")])
        #expect(stack.popForward(current: .recentlyWatched) == .stage(pluginID: "p"))
        #expect(!stack.canGoForward)

        // Enforce max 50 cap
        for idx in 0..<70 {
            stack.recordTransition(
                from: .stage(pluginID: "s-\(idx)"),
                to: .stage(pluginID: "s-\(idx + 1)")
            )
        }
        #expect(stack.backStack.count == 50)

        // AppModel starts with empty stacks after launch args
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-nav-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-nav-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(arguments: ["scena", "--netflix"], appSupportDir: tmp, userDefaults: defaults)
        #expect(!model.canNavigateBack)
        #expect(!model.canNavigateForward)
        #expect(model.navigationHistory.backStack.isEmpty)
        #expect(model.navigationHistory.forwardStack.isEmpty)

        // Transition Netflix -> Podcasts -> Library
        model.selectPodcasts()
        #expect(model.canNavigateBack)
        model.selectLibrary()
        #expect(model.navigationHistory.backStack.count == 2)

        model.navigateBack()
        #expect(model.workspaceMode == .stage(pluginID: PodcastsPlugin.pluginID))
        #expect(model.selectedSidebarID == PodcastsPlugin.stageSidebarID)
        #expect(model.canNavigateForward)

        model.navigateBack()
        #expect(model.workspaceMode == .webChannel(pluginID: WebChannelCatalog.netflixID))
        #expect(model.navigationHistory.forwardStack.count == 2)

        // WebChannel history takes precedence on Back when canGoBack == true
        model.activeWebChannelState?.canGoBack = true
        #expect(model.canNavigateBack)
        model.navigateBack()
        #expect(model.workspaceMode == .webChannel(pluginID: WebChannelCatalog.netflixID))

        // Scena forward stack takes precedence over WebChannel forward when Scena forward is non-empty
        model.activeWebChannelState?.canGoForward = true
        model.navigateForward()
        #expect(model.workspaceMode == .stage(pluginID: PodcastsPlugin.pluginID))

        // Podcasts toolbar policy returns Add Feed + Refresh
        #expect(TheaterToolbarPolicy.items(for: .podcasts) == [.podcastsAddFeed, .podcastsRefresh])
    }

    @Test("N-22 fixed Cmd+1..9 shortcut slots never shift when Now Playing appears")
    @MainActor
    func stableSidebarShortcutSlots() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-slots-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-slots-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        let before = model.visibleSidebarShortcuts.map(\.sidebarID)
        #expect(before.first == AppModel.recentlyWatchedSidebarID)
        #expect(!before.contains(AppModel.nowPlayingSidebarID))

        model.session.open(url: URL(fileURLWithPath: "/tmp/does-not-exist-sample.mp4"), autoPlay: false)
        let after = model.visibleSidebarShortcuts.map(\.sidebarID)
        #expect(after == before)
    }

    @Test("Track B audit: TheaterKeyboardMonitor matches Cmd+Z by layout-independent character")
    @MainActor
    func layoutIndependentCmdZ() throws {
        // keyCode 16 (Y on QWERTY, Z on QWERTZ) with character "z" must trigger .wallUndoTrash.
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "z",
            charactersIgnoringModifiers: "z",
            isARepeat: false,
            keyCode: 16
        ))
        #expect(TheaterKeyboardMonitor.mapEvent(event, scope: .tubeWall) == .wallUndoTrash)
        #expect(TheaterKeyboardMonitor.mapEvent(event, scope: .cinema) == nil)
    }
}
