import Foundation
@testable import ScenaApp
import ScenaEngine
@testable import StreamingChannelsPlugin
import Testing
import WebChannelCore
import WebKit

@MainActor
@Suite("Display sleep follows the last playing video")
struct PlaybackSleepTests {
    @Test("The live power observer follows pause, resume, audio, PiP and Netflix navigation")
    func powerChangesWithinChannel() async throws {
        let name = "ScenaPower-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let app = AppModel(arguments: ["scena"], appSupportDir: dir, userDefaults: defaults)
        defer {
            app.shutdown()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: dir)
        }
        func expectLevel(_ expected: PlaybackPowerAssertionLevel, at location: SourceLocation = #_sourceLocation) async throws {
            let deadline = ContinuousClock.now + .seconds(1)
            while app.powerAssertionController.currentLevel != expected && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(app.powerAssertionController.currentLevel == expected, sourceLocation: location)
        }
        let pool = app.webChannelPool
        let id = WebChannelCatalog.netflixID
        let state = pool.state(for: WebChannelCatalog.netflix)
        pool.markChannelActive(id)
        state.currentURL = URL(string: "https://www.netflix.com/watch/123")
        let playing: [String: Any] = ["event": "playing", "playing": true, "videoPlaying": true, "audible": false]
        pool.handleMediaScriptMessage(playing, for: id)
        try await expectLevel(.video)
        pool.handleMediaScriptMessage(["event": "pause", "playing": false], for: id)
        try await expectLevel(.none)
        pool.handleMediaScriptMessage(playing, for: id)
        try await expectLevel(.video)
        pool.handleMediaScriptMessage(["event": "pause", "playing": true, "videoPlaying": false], for: id)
        try await expectLevel(.audioOnly)
        pool.handleMediaScriptMessage(playing, for: id)
        try await expectLevel(.video)
        state.currentURL = URL(string: "https://www.netflix.com/browse/genre/42")
        try await expectLevel(.none)
        pool.handleMediaScriptMessage(playing.merging(["pipOrExternal": true]) { _, new in new }, for: id)
        try await expectLevel(.video)
        pool.handleMediaScriptMessage(["event": "ended", "playing": false], for: id)
        try await expectLevel(.none)

        app.session.engineDidUpdatePlaying(true)
        try await expectLevel(.video)
        app.session.pause()
        try await expectLevel(.none)
    }

    @Test("Newer play and pause events beat an in-flight WebKit poll, including embedded players")
    func playbackPollRace() async throws {
        let key = UUID()
        let channel = WebChannelDescriptor(id: "test.\(key)", name: "Fixture", homeURL: "about:blank",
                                           allowedHosts: ["example.com"], isolatedDataStoreID: key)
        let id = channel.id
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("scena-poll-\(key).json")
        let prefs = WebChannelPreferencesStore(fileURL: path)
        try #require(prefs.setUseIsolatedProfile(true, for: id))
        let pool = WebChannelSessionPool(preferencesStore: prefs, observeSystemLifecycle: false)
        pool.playbackPollInterval = .seconds(60)
        let view = pool.webView(for: channel)
        view.stopLoading()
        defer {
            pool.beforeFinalPollFilterForTesting = nil
            pool.releaseAllSessions()
            WKWebsiteDataStore.remove(forIdentifier: key) { _ in }
            try? FileManager.default.removeItem(at: path)
        }
        let play: [String: Any] = ["event": "playing", "playing": true, "videoPlaying": true, "audible": true]
        let pause: [String: Any] = ["event": "pause", "playing": false]
        pool.handleMediaScriptMessage(play, for: id)
        pool.playbackStateProbe = { _ in .playing }
        pool.mediaActivityProbe = { _ in .init(playing: true, videoPlaying: true, audible: false) }
        pool.beforeFinalPollFilterForTesting = { pool.handleMediaScriptMessage(pause, for: id) }
        #expect(await pool.pollPlayingChannelIDsOnce().isEmpty)
        pool.playbackStateProbe = { _ in .paused }
        pool.beforeFinalPollFilterForTesting = { pool.handleMediaScriptMessage(play, for: id) }
        #expect(await pool.pollPlayingChannelIDsOnce() == [id])
        pool.beforeFinalPollFilterForTesting = nil
        pool.handleMediaScriptMessage(play, for: id, isMainFrame: false)
        pool.handleMediaScriptMessage(pause, for: id)
        #expect(pool.playingChannelsAreAudioOnly == false)
        pool.playbackStateProbe = { _ in .playing }
        pool.mediaActivityProbe = { _ in .init(playing: false, videoPlaying: false, audible: false) }
        pool.setPlayingChannelIDs(await pool.pollPlayingChannelIDsOnce())
        #expect(pool.isAnyAudibleChannelPlaying)
        #expect(pool.playingChannelsAreAudioOnly == false)
        pool.handleMediaScriptMessage(pause, for: id, isMainFrame: false)
        #expect(pool.playingChannelIDs.isEmpty)
        pool.handleMediaScriptMessage(["event": "playing", "playing": true, "videoPlaying": false, "audible": false], for: id)
        pool.handleMediaScriptMessage(play, for: id, isMainFrame: false)
        #expect(pool.playingChannelsAreAudioOnly == false)
        pool.handleMediaScriptMessage(pause, for: id, isMainFrame: false)
        #expect(pool.playingChannelsAreAudioOnly == true)
        #expect(!pool.isAnyAudibleChannelPlaying)
        pool.handleMediaScriptMessage(pause, for: id)
        #expect(await pool.pollPlayingChannelIDsOnce().isEmpty)
    }

    @Test("Live DOM state overrides stale play hints, detached videos and background previews")
    func liveVideoSnapshot() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(
            source: WebChannelSessionPool.mediaBridgeUserScript, injectionTime: .atDocumentStart, forMainFrameOnly: false
        ))
        let view = WKWebView(frame: .zero, configuration: config)
        view.loadHTMLString("<video id='preview'></video><main class='watch-video'><video id='titleVideo'></video></main><audio></audio>",
                            baseURL: URL(string: "https://www.netflix.com/watch/123"))
        let deadline = ContinuousClock.now + .seconds(5)
        while try await view.evaluateJavaScript("!!document.querySelector('audio')") as? Bool != true {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(30))
        }
        let result = try await view.callAsyncJavaScript("""
            const media = window.__scenaMedia;
            const video = document.querySelector('#titleVideo');
            const audio = document.querySelector('audio');
            const preview = document.querySelector('#preview');
            const play = (el, value) => Object.defineProperty(el, 'paused', {value: !value, configurable: true});
            play(preview, true);
            play(video, true);
            video.muted = true;
            video.dispatchEvent(new Event('playing'));
            const active = media.snapshot().videoPlaying;
            play(video, false);
            if (navigator.mediaSession) navigator.mediaSession.playbackState = 'playing';
            const paused = media.snapshot().playing;
            Object.defineProperty(document, 'pictureInPictureElement', {value: video, configurable: true});
            const pausedPiP = media.snapshot().videoPlaying;
            delete document.pictureInPictureElement;
            play(audio, true);
            const audioOnly = media.activity();
            play(video, true);
            const resumed = media.activity().videoPlaying;
            preview.remove();
            video.remove();
            return [active, paused, pausedPiP, audioOnly.playing, audioOnly.videoPlaying, resumed, media.snapshot().videoPlaying];
            """, contentWorld: .page)
        #expect(result as? [Bool] == [true, false, false, true, false, true, false])
    }
}
