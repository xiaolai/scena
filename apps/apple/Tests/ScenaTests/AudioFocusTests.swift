import AppKit
import Foundation
@testable import ScenaApp
import ScenaEngine
@testable import StreamingChannelsPlugin
import Testing
import WebChannelCore
import WebKit

@Suite("Audio Focus, Keyboard Guard & Single-Click Debounce Tests")
struct AudioFocusTests {
    @Test("Switching sources pauses previous source when autoPauseAudioFocus is true and respects false")
    @MainActor
    func audioFocusSwitching() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-focus-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-focus-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        #expect(model.autoPauseAudioFocus == true)
        #expect(model.singleClickPause == true)

        // Simulate Cinema playing, then WebChannel starting -> Cinema must pause
        model.session.engineDidUpdatePlaying(true)
        #expect(model.session.isPlaying)
        model.notifySourceStartedPlaying(.webChannel(WebChannelCatalog.netflixID))
        #expect(!model.session.isPlaying)

        // Simulate Cinema playing, then TubeWall starting -> Cinema must pause
        model.session.engineDidUpdatePlaying(true)
        #expect(model.session.isPlaying)
        model.notifySourceStartedPlaying(.tubeWall)
        #expect(!model.session.isPlaying)

        // Simulate WebChannel playing, then Cinema starting -> WebChannel must clear from playingChannelIDs
        model.webChannelPool.setPlayingChannelIDs([WebChannelCatalog.netflixID])
        model.notifySourceStartedPlaying(.cinema)
        #expect(!model.webChannelPool.isChannelPlaying(WebChannelCatalog.netflixID))

        // Turn off autoPauseAudioFocus -> switching sources must NOT pause Cinema
        model.autoPauseAudioFocus = false
        #expect(defaults.bool(forKey: AppModel.autoPauseAudioFocusDefaultsKey) == false)

        model.session.engineDidUpdatePlaying(true)
        model.notifySourceStartedPlaying(.tubeWall)
        #expect(model.session.isPlaying)

        model.notifySourceStartedPlaying(.webChannel(WebChannelCatalog.primeVideoID))
        #expect(model.session.isPlaying)
    }

    @Test("WebChannelSessionPool toggles and persists mutedChannelIDs across session release and reload")
    @MainActor
    func webChannelMuteTracking() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-mute-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let prefsURL = tmp.appendingPathComponent("prefs.json")
        let store = WebChannelPreferencesStore(fileURL: prefsURL)
        let pool = WebChannelSessionPool(preferencesStore: store, observeSystemLifecycle: false)

        #expect(!pool.isChannelMuted(WebChannelCatalog.netflixID))
        pool.toggleChannelMute(for: WebChannelCatalog.netflixID)
        #expect(pool.isChannelMuted(WebChannelCatalog.netflixID))
        #expect(store.isMuted(for: WebChannelCatalog.netflixID))
        pool.setChannelMuted(false, for: WebChannelCatalog.netflixID)
        #expect(!pool.isChannelMuted(WebChannelCatalog.netflixID))
        #expect(!store.isMuted(for: WebChannelCatalog.netflixID))
        pool.setChannelMuted(true, for: WebChannelCatalog.netflixID)
        pool.releaseSession(for: WebChannelCatalog.netflixID)
        #expect(pool.isChannelMuted(WebChannelCatalog.netflixID))

        let reloadedStore = WebChannelPreferencesStore(fileURL: prefsURL)
        let reloadedPool = WebChannelSessionPool(preferencesStore: reloadedStore, observeSystemLifecycle: false)
        #expect(reloadedPool.isChannelMuted(WebChannelCatalog.netflixID))
    }

    @Test("TheaterKeyboardMonitor skips text inputs/WKWebView and maps Cinema & Mini-Player shortcuts")
    @MainActor
    func keyboardMonitorMappingAndGuards() throws {
        #expect(TheaterKeyboardMonitor.shouldPassThroughToResponder(NSTextView()))
        #expect(TheaterKeyboardMonitor.shouldPassThroughToResponder(NSTextField()))
        #expect(TheaterKeyboardMonitor.shouldPassThroughToResponder(WKWebView()))
        #expect(!TheaterKeyboardMonitor.shouldPassThroughToResponder(NSView()))

        let spaceEvent = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: " ",
                charactersIgnoringModifiers: " ",
                isARepeat: false,
                keyCode: 49
            )
        )
        #expect(TheaterKeyboardMonitor.mapEvent(spaceEvent, scope: .cinema) == .togglePlayPause)
        #expect(TheaterKeyboardMonitor.mapEvent(spaceEvent, scope: .miniPlayer) == .togglePlayPause)
        #expect(TheaterKeyboardMonitor.mapEvent(spaceEvent, scope: .none) == nil)

        let sEvent = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "s",
                charactersIgnoringModifiers: "s",
                isARepeat: false,
                keyCode: 1
            )
        )
        #expect(TheaterKeyboardMonitor.mapEvent(sEvent, scope: .cinema) == .toggleSubtitles)
        #expect(TheaterKeyboardMonitor.mapEvent(sEvent, scope: .miniPlayer) == .toggleSubtitles)

        let digitEvent = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "5",
                charactersIgnoringModifiers: "5",
                isARepeat: false,
                keyCode: 23
            )
        )
        #expect(TheaterKeyboardMonitor.mapEvent(digitEvent, scope: .cinema) == .seekFraction(0.5))

        let commaEvent = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: ",",
                charactersIgnoringModifiers: ",",
                isARepeat: false,
                keyCode: 43
            )
        )
        #expect(TheaterKeyboardMonitor.mapEvent(commaEvent, scope: .cinema) == .stepFrame(-1))

        let bracketEvent = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "]",
                charactersIgnoringModifiers: "]",
                isARepeat: false,
                keyCode: 30
            )
        )
        #expect(TheaterKeyboardMonitor.mapEvent(bracketEvent, scope: .cinema) == .adjustSpeed(0.25))

        let upEvent = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: 126
            )
        )
        #expect(TheaterKeyboardMonitor.mapEvent(upEvent, scope: .cinema) == .adjustVolume(0.05))
        #expect(TheaterKeyboardMonitor.mapEvent(upEvent, scope: .miniPlayer) == .adjustVolume(0.05))
    }

    @Test("PlayerLayerContainerView bounds single-click debounce and cancels on double-click")
    @MainActor
    func singleClickDebounce() async throws {
        #expect(PlayerLayerContainerView.singleClickDebounceInterval(systemDoubleClickInterval: 0.5) == 0.25)
        #expect(PlayerLayerContainerView.singleClickDebounceInterval(systemDoubleClickInterval: 0.15) == 0.15)

        let view = PlayerLayerContainerView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        var singleClicks = 0
        var doubleClicks = 0
        view.singleClickPauseEnabled = true
        view.onSingleClick = { singleClicks += 1 }
        view.onDoubleClick = { _ in doubleClicks += 1 }

        let click1 = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 10, y: 10),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
        let click2 = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 10, y: 10),
                modifierFlags: [],
                timestamp: 0.05,
                windowNumber: 0,
                context: nil,
                eventNumber: 2,
                clickCount: 2,
                pressure: 1
            )
        )

        // Single followed immediately by double-click cancels single-click
        view.mouseDown(with: click1)
        view.mouseDown(with: click2)
        try await Task.sleep(for: .milliseconds(320))
        #expect(doubleClicks == 1)
        #expect(singleClicks == 0)

        // Standalone single-click fires after debounce
        view.mouseDown(with: click1)
        try await Task.sleep(for: .milliseconds(320))
        #expect(singleClicks == 1)

        // Disabled single-click pause suppresses callback
        view.singleClickPauseEnabled = false
        view.mouseDown(with: click1)
        try await Task.sleep(for: .milliseconds(320))
        #expect(singleClicks == 1)
    }

    @Test("WebChannel script messages pause Cinema/TubeWall/siblings, update media metadata, and guide playPauseActiveSource")
    @MainActor
    func webChannelScriptMessageAudioFocusAndMetadata() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-jsfocus-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-jsfocus-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        let spotifyID = "com.scenaplayer.plugin.spotify"
        let spotifyDesc = WebChannelDescriptor(
            id: spotifyID,
            name: "Spotify",
            homeURL: "https://open.spotify.com/",
            allowedHosts: ["spotify.com"]
        )
        let spotifyState = model.webChannelPool.state(for: spotifyDesc)
        let netflixDesc = WebChannelCatalog.netflix
        _ = model.webChannelPool.state(for: netflixDesc)

        // Cinema playing + sibling Netflix playing -> foreground Spotify user "play" message pauses both immediately
        model.session.engineDidUpdatePlaying(true)
        model.webChannelPool.setPlayingChannelIDs([netflixDesc.id])
        model.webChannelPool.markChannelActive(spotifyID)
        model.webChannelPool.handleMediaScriptMessage([
            "event": "play",
            "playing": true,
            "title": "Midnight City",
            "artist": "M83",
            "artwork": "https://i.scdn.co/image/cover.jpg",
            "currentTime": 42.5,
            "duration": 243.0
        ], for: spotifyID)

        #expect(!model.session.isPlaying)
        #expect(!model.webChannelPool.isChannelPlaying(netflixDesc.id))
        #expect(model.webChannelPool.isChannelPlaying(spotifyID))
        #expect(model.lastActivePlaybackSource == .webChannel(spotifyID))
        #expect(spotifyState.nowPlayingTitle == "Midnight City")
        #expect(spotifyState.nowPlayingArtist == "M83")
        #expect(spotifyState.nowPlayingArtworkURL == "https://i.scdn.co/image/cover.jpg")
        #expect(spotifyState.mediaCurrentTime == 42.5)
        #expect(spotifyState.mediaDuration == 243.0)

        // Non-HTTPS artwork URL is rejected
        model.webChannelPool.handleMediaScriptMessage([
            "event": "playing",
            "playing": true,
            "artwork": "http://insecure.example.com/art.jpg"
        ], for: spotifyID)
        #expect(spotifyState.nowPlayingArtworkURL == "https://i.scdn.co/image/cover.jpg")

        // JS "pause" clears playingChannelIDs
        model.webChannelPool.handleMediaScriptMessage([
            "event": "pause",
            "playing": false
        ], for: spotifyID)
        #expect(!model.webChannelPool.isChannelPlaying(spotifyID))

        // Viewing a WebChannel while stale Cinema URL is loaded must NOT resume Cinema on playPauseActiveSource()
        model.session.open(url: URL(fileURLWithPath: "/tmp/nonexistent-stale.mp4"), autoPlay: false)
        model.session.pause()
        model.selectWebChannel(pluginID: netflixDesc.id)
        model.playPauseActiveSource()
        #expect(!model.session.isPlaying)

        // Synchronous pre-pause when Cinema starts playing via session.play()
        model.webChannelPool.setPlayingChannelIDs([spotifyID])
        model.session.play()
        #expect(!model.webChannelPool.isChannelPlaying(spotifyID))
        #expect(model.lastActivePlaybackSource == .cinema)
    }
}
