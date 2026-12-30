import AVFoundation
import AppKit
import Foundation
import LibraryPlugin
import os
@testable import ScenaApp
import ScenaDesignSystem
@testable import ScenaEngine
import ScenaPluginSDK
@testable import StreamingChannelsPlugin
import Testing
@testable import TubeWallCore
@testable import TubeWallPlugin
@testable import WebChannelCore
import WebKit

private func makePerfTempDir(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite("Performance, Resource Efficiency & Crash-Avoidance Hardening Tests")
struct PerformanceHardeningTests {
    @Test("SubtitleParser rejects 500 MB sparse .srt in under 50ms without reading payload")
    func rejectsOversizedSubtitleFast() throws {
        let dir = try makePerfTempDir("scena-sub-oom")
        defer { try? FileManager.default.removeItem(at: dir) }

        let spoofedURL = dir.appendingPathComponent("huge.srt")
        FileManager.default.createFile(atPath: spoofedURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: spoofedURL)
        try handle.truncate(atOffset: 500 * 1024 * 1024)
        try handle.close()

        let start = ContinuousClock.now
        var caughtError: SubtitleParserError?
        do {
            _ = try SubtitleParser.loadFile(at: spoofedURL)
        } catch let error as SubtitleParserError {
            caughtError = error
        }
        let elapsed = start.duration(to: ContinuousClock.now)

        #expect(elapsed < .milliseconds(50))
        if case .fileTooLarge(let actual, let maxAllowed) = caughtError {
            #expect(actual == 500 * 1024 * 1024)
            #expect(maxAllowed == SubtitleParser.maxSubtitleBytes)
        } else {
            Issue.record("Expected SubtitleParserError.fileTooLarge, got \(String(describing: caughtError))")
        }
    }

    @Test("SubtitleParser decodes UTF-8, BOM, UTF-16, and rejects binary payloads without copying [UInt8]")
    func decodeTextInPlaceRoundTrip() throws {
        let utf8 = "1\n00:00:01,000 --> 00:00:02,000\nHello world\n"
        #expect(try SubtitleParser.decodeText(from: Data(utf8.utf8)) == utf8)

        var bomData = Data([0xEF, 0xBB, 0xBF])
        bomData.append(contentsOf: utf8.utf8)
        #expect(try SubtitleParser.decodeText(from: bomData) == utf8)

        let utf16 = try #require(utf8.data(using: .utf16LittleEndian))
        var utf16BOM = Data([0xFF, 0xFE])
        utf16BOM.append(utf16)
        #expect(try SubtitleParser.decodeText(from: utf16BOM) == utf8)
        #expect(try SubtitleParser.decodeText(from: utf16) == utf8)

        let binary = Data([0x00, 0x01, 0x02, 0x03, 0xFF, 0xFE, 0x00])
        #expect(throws: SubtitleParserError.self) {
            try SubtitleParser.decodeText(from: binary)
        }
    }

    @Test("PlaybackSession discovers sidecars lazily, parses only autoLoadCandidate eagerly, and loads others on demand")
    @MainActor
    func lazySidecarDiscovery() async throws {
        let dir = try makePerfTempDir("scena-lazy-sub")
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("movie.mp4")
        try Data("fake-video".utf8).write(to: videoURL)
        let srt = "1\n00:00:00,000 --> 00:00:05,000\nLine\n"
        let enURL = dir.appendingPathComponent("movie.en.srt")
        let frURL = dir.appendingPathComponent("movie.fr.srt")
        let deURL = dir.appendingPathComponent("movie.de.srt")
        try Data(srt.utf8).write(to: enURL)
        try Data(srt.replacingOccurrences(of: "Line", with: "Bonjour").utf8).write(to: frURL)
        try Data(srt.replacingOccurrences(of: "Line", with: "Hallo").utf8).write(to: deURL)

        let session = PlaybackSession()
        defer { session.close() }
        session.open(url: videoURL, autoPlay: false)
        for _ in 0..<40 where session.externalSubtitles.count < 3 {
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(session.externalSubtitles.count == 3)
        let loadedCount = session.externalSubtitles.filter(\.isLoaded).count
        let unloaded = session.externalSubtitles.filter { !$0.isLoaded }
        #expect(loadedCount == 1)
        #expect(unloaded.count == 2)

        // Selecting an unloaded sidecar parses it off-main on demand and switches AVFoundation cadence to 0.15s.
        let target = try #require(unloaded.first)
        session.selectSubtitle(.external(target.id))
        for _ in 0..<40 where session.externalSubtitles.first(where: { $0.id == target.id })?.isLoaded != true {
            try await Task.sleep(for: .milliseconds(25))
        }
        let refreshed = try #require(session.externalSubtitles.first(where: { $0.id == target.id }))
        #expect(refreshed.isLoaded)
        #expect(!refreshed.cues.isEmpty)
        #expect(session.avBackend.periodicObserverIntervalSeconds == 0.15)

        session.selectSubtitle(.off)
        #expect(session.avBackend.periodicObserverIntervalSeconds == 0.25)
    }

    @Test("PlaybackSession and AVFoundationBackend guard NaN/Infinity inputs and emit onPlayingChanged(false) on reach end")
    @MainActor
    func finiteGuardsAndReachEnd() {
        let session = PlaybackSession()
        defer { session.close() }
        session.engineDidUpdateDuration(120)
        session.seek(to: 30)
        #expect(session.currentTime == 30)

        session.seek(to: .nan)
        #expect(session.currentTime == 30)
        session.seek(to: .infinity)
        #expect(session.currentTime == 30)
        session.skip(by: .nan)
        #expect(session.currentTime == 30)
        session.setRate(.nan)
        #expect(session.rate == 1.0)
        session.setVolume(.infinity)
        #expect(session.volume == 0.85)

        session.avBackend.seek(to: .nan)
        session.avBackend.seek(to: -.infinity)
        session.avBackend.setRate(.nan)
        session.avBackend.setVolume(.nan)

        var playingEvents: [Bool] = []
        session.onPlayingChanged = { playingEvents.append($0) }
        session.engineDidUpdatePlaying(true)
        #expect(session.isPlaying)
        session.loopEnabled = false
        session.engineDidReachEnd()
        #expect(!session.isPlaying)
        #expect(playingEvents == [true, false])
    }

    @Test("WebChannelSessionPool enforces LRU cap of 3, pauses hidden video channels, exempts playing audio/PiP channels, and snapshots url/scrollY")
    @MainActor
    func webChannelLRUEvictionAndSnapshot() throws {
        let dir = try makePerfTempDir("scena-web-lru")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pool = WebChannelSessionPool(
            preferencesStore: WebChannelPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json")),
            maxLiveWebViews: 3,
            observeSystemLifecycle: false,
            userDefaults: try #require(UserDefaults(suiteName: dir.lastPathComponent))
        )
        defer { pool.releaseAllSessions() }

        func makeDescriptor(_ idx: Int, category: String? = nil, mediaKind: WebChannelMediaKind = .movieOrTV) -> WebChannelDescriptor {
            WebChannelDescriptor(
                id: "com.example.ch\(idx)",
                name: "Channel \(idx)",
                homeURL: "https://example\(idx).com/",
                allowedHosts: ["example\(idx).com"],
                category: category,
                recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                    mediaKind: mediaKind,
                    coverAspect: .landscape,
                    drmProtected: false,
                    coverStrategies: []
                )
            )
        }

        let audioDesc = makeDescriptor(1, category: WebChannelCategory.music.rawValue, mediaKind: .podcast)
        let videoDesc = makeDescriptor(2, mediaKind: .movieOrTV)
        let pipVideoDesc = makeDescriptor(3, mediaKind: .video)
        let incomingDesc = makeDescriptor(4, mediaKind: .movieOrTV)

        let base = Date(timeIntervalSince1970: 1_000)
        let w1 = pool.webView(for: audioDesc); w1.stopLoading()
        let w2 = pool.webView(for: videoDesc); w2.stopLoading()
        let w3 = pool.webView(for: pipVideoDesc); w3.stopLoading()
        #expect(pool.liveWebViewCount == 3)

        // Snapshot URL + scrollY on audio, video, and PiP video channels.
        pool.openURL(URL(string: "https://example1.com/show/1")!, for: audioDesc); w1.stopLoading()
        pool.recordScrollSnapshot(420, for: audioDesc.id)
        pool.openURL(URL(string: "https://example2.com/browse")!, for: videoDesc); w2.stopLoading()
        pool.recordScrollSnapshot(840, for: videoDesc.id)
        pool.setLastActivatedAtForTesting(base.addingTimeInterval(1), for: audioDesc.id)
        pool.setLastActivatedAtForTesting(base.addingTimeInterval(2), for: videoDesc.id)
        pool.setLastActivatedAtForTesting(base.addingTimeInterval(3), for: pipVideoDesc.id)

        pool.setPlayingChannelIDs([audioDesc.id, videoDesc.id, pipVideoDesc.id])
        pool.setPiPOrExternalPlaybackForTesting(true, for: pipVideoDesc.id)

        // Deactivating an audio channel keeps it playing & exempt; deactivating a non-PiP video channel pauses it; PiP video stays playing.
        pool.markChannelInactive(audioDesc.id)
        pool.markChannelInactive(videoDesc.id)
        pool.markChannelInactive(pipVideoDesc.id)
        #expect(pool.isChannelPlaying(audioDesc.id))
        #expect(!pool.isChannelPlaying(videoDesc.id))
        #expect(pool.isChannelPlaying(pipVideoDesc.id))

        // Opening channel 4 must keep playing audio + PiP video and evict the paused video channel while preserving URL + scrollY.
        let w4 = pool.webView(for: incomingDesc); w4.stopLoading()
        #expect(pool.liveWebViewCount == 3)
        #expect(pool.hasLiveWebView(for: audioDesc.id))
        #expect(!pool.hasLiveWebView(for: videoDesc.id))
        #expect(pool.hasLiveWebView(for: pipVideoDesc.id))
        #expect(pool.hasLiveWebView(for: incomingDesc.id))

        let evictedState = pool.state(for: videoDesc)
        #expect(evictedState.currentURL?.absoluteString == "https://example2.com/browse")
        #expect(evictedState.pendingRestoreScrollY == 840)

        // Revisiting videoDesc lazily recreates it with its snapshotted URL and scrollY pending restoration.
        let w2Reloaded = pool.webView(for: videoDesc); w2Reloaded.stopLoading()
        #expect(pool.liveWebViewCount == 3)
        #expect(pool.hasLiveWebView(for: videoDesc.id))
        #expect(pool.state(for: videoDesc).pendingRestoreScrollY == 840)
    }

    @Test("ExternalStdioPlugin caches inspectMedia for duration <= 0 and keys by normalized duration")
    @MainActor
    func externalStdioInspectCachesZeroDuration() async throws {
        let dir = try makePerfTempDir("scena-inspect-zero-dur")
        defer { try? FileManager.default.removeItem(at: dir) }

        let countFile = dir.appendingPathComponent("calls.txt")
        let mediaURL = dir.appendingPathComponent("clip.mp4")
        try Data("video".utf8).write(to: mediaURL)

        let scriptURL = dir.appendingPathComponent("plugin.py")
        let script = """
        #!/usr/bin/env python3
        import json, sys
        req = json.loads(sys.stdin.readline())
        dur = req.get("params", {}).get("duration", 0)
        with open(\(String(reflecting: countFile.path)), "a", encoding="utf-8") as f:
            f.write(f"{dur}\\n")
        resp = {
            "jsonrpc": "2.0",
            "id": req["id"],
            "result": {
                "overlay": {"kind": "timelineCurve", "points": [0.2, 0.8 if dur == 0 else 0.9]},
                "inspector": None
            }
        }
        sys.stdout.write(json.dumps(resp) + "\\n")
        sys.stdout.flush()
        """
        try Data(script.utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let manifest = PluginManifest(
            id: "com.example.zero-dur-cache",
            name: "ZeroDurCache",
            version: "1.0.0",
            summary: "Caches zero-duration media inspect calls",
            kind: .externalStdio,
            capabilities: [.playerOverlay],
            executablePath: "plugin.py"
        )
        let manifestURL = dir.appendingPathComponent("plugin.json")
        let plugin = ExternalStdioPlugin(manifest: manifest, manifestURL: manifestURL, pluginDirectoryURL: dir)

        let first = await plugin.inspectMedia(url: mediaURL, duration: 0)
        let second = await plugin.inspectMedia(url: mediaURL, duration: 0)
        let withDuration = await plugin.inspectMedia(url: mediaURL, duration: 100)
        #expect(first?.overlay?.points == [0.2, 0.8])
        #expect(second?.overlay?.points == [0.2, 0.8])
        #expect(withDuration?.overlay?.points == [0.2, 0.9])
        let callLines = try String(contentsOf: countFile, encoding: .utf8)
            .split(separator: "\n")
        #expect(callLines.count == 2)
    }

    @Test("Keeping pages open preserves live documents beyond the channel limit and supports opting out")
    @MainActor
    func keepChannelPagesOpen() async throws {
        let dir = try makePerfTempDir("scena-keep-pages")
        let name = dir.lastPathComponent
        let defaults = try #require(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: dir)
        }
        func makePool() -> WebChannelSessionPool {
            WebChannelSessionPool(
                preferencesStore: WebChannelPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json")),
                maxLiveWebViews: 4, observeSystemLifecycle: false, userDefaults: defaults
            )
        }
        let pool = makePool()
        defer { pool.releaseAllSessions() }
        #expect(!pool.keepChannelPagesOpen)
        pool.keepChannelPagesOpen = true
        #expect(makePool().keepChannelPagesOpen)
        let channels = (1...6).map {
            WebChannelDescriptor(id: "com.test.ch\($0)", name: "Channel \($0)", homeURL: "about:blank", allowedHosts: [])
        }
        let first = channels[0]
        let original = pool.webView(for: first)
        original.frame = CGRect(x: 0, y: 0, width: 800, height: 500)
        func waitForPage(_ condition: String) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while true {
                let result = try? await original.evaluateJavaScript(condition)
                if result as? Bool == true { return }
                try #require(ContinuousClock.now < deadline, "Timed out waiting for \(condition)")
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        original.loadHTMLString("<input id='search'><div style='height:2000px'></div>", baseURL: nil)
        try await waitForPage("document.readyState === 'complete' && !!document.getElementById('search')")
        _ = try await original.evaluateJavaScript("""
            document.getElementById('search').value = 'unfinished search';
            window.scrollTo(0, 420);
            window.edited = true;
            """)
        pool.markChannelInactive(first.id)
        for channel in channels.dropFirst() {
            _ = pool.webView(for: channel)
            pool.markChannelInactive(channel.id)
        }
        pool.setPlayingChannelIDs([channels[1].id])
        pool.setPlayingChannelIDs([])
        pool.handleMemoryPressureWarning()
        #expect(pool.liveWebViewCount == 6)
        pool.markChannelActive(first.id)
        let revisited = pool.webView(for: first)
        try #require(revisited === original)
        let value = try await revisited.evaluateJavaScript("document.getElementById('search').value")
        #expect(value as? String == "unfinished search")
        let scrollY = try await revisited.evaluateJavaScript("window.scrollY")
        #expect(scrollY as? Int == 420)
        pool.reloadOrStop(for: first.id)
        try await waitForPage("document.readyState === 'complete' && window.edited === undefined")

        pool.keepChannelPagesOpen = false
        #expect(!makePool().keepChannelPagesOpen)
        #expect(pool.liveWebViewCount == 4)
        #expect(pool.hasLiveWebView(for: first.id))
        pool.keepChannelPagesOpen = true
        pool.handleMemoryPressureCritical()
        #expect(pool.liveWebViewIDs == [first.id])
        pool.releaseSession(for: first.id)
        #expect(pool.liveWebViewCount == 0)
    }

    @Test("WebChannelSessionPool pauses delayed/post-PiP hidden video and enforces strict cap under all-exempt saturation")
    @MainActor
    func webChannelHiddenVideoAndAllExemptCap() throws {
        let dir = try makePerfTempDir("scena-web-p1")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pool = WebChannelSessionPool(
            preferencesStore: WebChannelPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json")),
            maxLiveWebViews: 3,
            observeSystemLifecycle: false,
            userDefaults: try #require(UserDefaults(suiteName: dir.lastPathComponent))
        )
        defer { pool.releaseAllSessions() }

        func makeDescriptor(_ idx: Int, category: String? = nil, mediaKind: WebChannelMediaKind = .movieOrTV) -> WebChannelDescriptor {
            WebChannelDescriptor(
                id: "com.example.p1.\(idx)",
                name: "Ch \(idx)",
                homeURL: "https://p1-\(idx).example.com/",
                allowedHosts: ["p1-\(idx).example.com"],
                category: category,
                recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                    mediaKind: mediaKind,
                    coverAspect: .landscape,
                    drmProtected: false,
                    coverStrategies: []
                )
            )
        }

        // S2 P1-01: delayed play after deactivation & hidden exit from PiP/external playback both pause & exclude from playingChannelIDs.
        let hiddenVideo = makeDescriptor(10, mediaKind: .movieOrTV)
        let activeOther = makeDescriptor(11, mediaKind: .movieOrTV)
        _ = pool.webView(for: hiddenVideo)
        _ = pool.webView(for: activeOther)
        pool.markChannelActive(activeOther.id)
        pool.handleMediaScriptMessage(["event": "play", "playing": true, "pipOrExternal": false], for: hiddenVideo.id)
        #expect(!pool.isChannelPlaying(hiddenVideo.id))

        pool.setPiPOrExternalPlaybackForTesting(true, for: hiddenVideo.id)
        pool.handleMediaScriptMessage(["event": "playing", "playing": true, "pipOrExternal": true], for: hiddenVideo.id)
        #expect(pool.isChannelPlaying(hiddenVideo.id))
        pool.handleMediaScriptMessage(["event": "leavepictureinpicture", "playing": true, "pipOrExternal": false], for: hiddenVideo.id)
        #expect(!pool.isChannelPlaying(hiddenVideo.id))
        #expect(!pool.pipOrExternalPlaybackChannelIDs.contains(hiddenVideo.id))

        pool.releaseAllSessions()

        // S2 P1-02: all-exempt saturation (3 playing audio channels on cap 3) must pause & evict oldest non-active LRU when opening a 4th.
        let a1 = makeDescriptor(1, category: WebChannelCategory.music.rawValue, mediaKind: .music)
        let a2 = makeDescriptor(2, category: WebChannelCategory.music.rawValue, mediaKind: .podcast)
        let a3 = makeDescriptor(3, category: WebChannelCategory.music.rawValue, mediaKind: .audiobook)
        let incoming = makeDescriptor(4, mediaKind: .movieOrTV)

        let base = Date(timeIntervalSince1970: 2_000)
        _ = pool.webView(for: a1)
        _ = pool.webView(for: a2)
        _ = pool.webView(for: a3)
        pool.openURL(URL(string: "https://p1-1.example.com/track/1")!, for: a1)
        pool.recordScrollSnapshot(150, for: a1.id)
        pool.setLastActivatedAtForTesting(base.addingTimeInterval(1), for: a1.id)
        pool.setLastActivatedAtForTesting(base.addingTimeInterval(2), for: a2.id)
        pool.setLastActivatedAtForTesting(base.addingTimeInterval(3), for: a3.id)
        pool.markChannelActive(a3.id)
        pool.setPlayingChannelIDs([a1.id, a2.id, a3.id])

        _ = pool.webView(for: incoming)
        #expect(pool.liveWebViewCount == 3)
        #expect(!pool.hasLiveWebView(for: a1.id))
        #expect(!pool.isChannelPlaying(a1.id))
        #expect(pool.state(for: a1).pendingRestoreScrollY == 150)
        #expect(pool.hasLiveWebView(for: a2.id))
        #expect(pool.hasLiveWebView(for: a3.id))
        #expect(pool.hasLiveWebView(for: incoming.id))
    }

    @Test("WallStageController prunes hidden tiles immediately and stream mode cancels pending local refresh")
    @MainActor
    func wallHiddenPruneAndStreamPreemption() async throws {
        let dir = try makePerfTempDir("scena-wall-p1")
        let hiddenDir = dir.appendingPathComponent("Secret", isDirectory: true)
        let visibleDir = dir.appendingPathComponent("Public", isDirectory: true)
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: visibleDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let secretURL = hiddenDir.appendingPathComponent("hidden.mp4")
        let publicURL = visibleDir.appendingPathComponent("public.mp4")
        try Data("a".utf8).write(to: secretURL)
        try Data("b".utf8).write(to: publicURL)

        let hideSecret = OSAllocatedUnfairLock(initialState: false)
        let hiddenPrefix = hiddenDir.standardizedFileURL.path
        let manager = PluginManager(
            appSupportDir: dir,
            actions: PluginHostActions(
                isPathHidden: { path in
                    hideSecret.withLock { $0 } && path.hasPrefix(hiddenPrefix)
                }
            )
        )
        let wall = TubeWallPlugin(
            favoritesRootDirectory: dir.appendingPathComponent("WallTube"),
            tasteProfileURL: dir.appendingPathComponent("taste.json"),
            feedSupportDirectory: dir
        )
        manager.register(wall)
        wall.controller.addManualFolder(hiddenDir)
        wall.controller.addManualFolder(visibleDir)
        for _ in 0..<40 where wall.controller.visibleTiles.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(wall.controller.visibleTiles.count == 2)

        // S1 P1-04: newly hidden folder is torn down synchronously on refreshSourcesInBackground / setStageActive.
        hideSecret.withLock { $0 = true }
        wall.controller.setStageActive(true)
        #expect(!wall.controller.visibleTiles.contains(where: { $0.url.standardizedFileURL == secretURL.standardizedFileURL }))

        // S1 P1-02: enqueueLocalVideoAndFocus promotes requested hero once async refresh completes.
        let focusDir = dir.appendingPathComponent("Focus", isDirectory: true)
        try FileManager.default.createDirectory(at: focusDir, withIntermediateDirectories: true)
        let focusTarget = focusDir.appendingPathComponent("z_focus.mp4").standardizedFileURL
        try Data("c".utf8).write(to: focusTarget)
        wall.controller.enqueueLocalVideoAndFocus(focusTarget)
        for _ in 0..<40 where wall.controller.heroTileID != focusTarget.path {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(wall.controller.heroTileID == focusTarget.path)

        // S1 P1-02: enqueueLocalVideoAndFocus switches page and promotes the 17th+ video beyond page 0.
        let pageDir = dir.appendingPathComponent("Paged17", isDirectory: true)
        try FileManager.default.createDirectory(at: pageDir, withIntermediateDirectories: true)
        var lastFocusTarget: URL!
        for idx in 1...17 {
            let fileURL = pageDir.appendingPathComponent(String(format: "clip_%02d.mp4", idx)).standardizedFileURL
            try Data("v".utf8).write(to: fileURL)
            if idx == 17 { lastFocusTarget = fileURL }
        }
        wall.controller.enqueueLocalVideoAndFocus(lastFocusTarget)
        for _ in 0..<40 where wall.controller.heroTileID != lastFocusTarget.path {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(wall.controller.currentPage >= 1)
        #expect(wall.controller.visibleTiles.contains(where: { $0.id == lastFocusTarget.path }))
        #expect(wall.controller.heroTileID == lastFocusTarget.path)

        // S1 P1-03: enqueueStreamURL preempts an in-flight local refresh so stream wall stays active.
        wall.controller.refreshSourcesInBackground()
        wall.controller.enqueueStreamURL(URL(string: "https://stream.example.org/live.mp4")!, title: "Live")
        try await Task.sleep(for: .milliseconds(150))
        #expect(wall.controller.sourceMode == .streamURL)
        #expect(wall.controller.visibleTiles.map(\.id) == ["https://stream.example.org/live.mp4"])
        wall.controller.detach()
    }

    @Test("WallTileController cancelled fade-out never overwrites unmute and PlaybackSession keeps embedded secondary")
    @MainActor
    func wallFadeCancelAndEmbeddedSecondaryPreserved() async throws {
        let dir = try makePerfTempDir("scena-fade-sub-p1")
        defer { try? FileManager.default.removeItem(at: dir) }
        let mediaURL = dir.appendingPathComponent("tile.mp4")
        let extSub = dir.appendingPathComponent("en.srt")
        try Data("stub".utf8).write(to: mediaURL)
        try Data("1\n00:00:00,000 --> 00:00:05,000\nHello\n".utf8).write(to: extSub)

        // S1 P1-06: unmuting mid-fade cancels fadeTask and stays unmuted at volume 1.0.
        let tile = WallTileController(id: "fade-1", url: mediaURL)
        defer { tile.teardown() }
        tile.transitionVolume(to: 1.0, muted: false, crossfadeEnabled: false)
        tile.transitionVolume(to: 0.0, muted: true, crossfadeEnabled: true, durationSeconds: 0.12)
        try await Task.sleep(for: .milliseconds(25))
        tile.setMuted(false)
        try await Task.sleep(for: .milliseconds(180))
        #expect(!tile.isMuted)
        #expect(tile.player.volume > 0.9)

        // S1 P1-07: loading an unloaded external primary subtitle preserves active embedded secondary.
        let session = PlaybackSession()
        defer { session.close() }
        session.setSecondaryEmbeddedSubtitleForTesting(
            embedded: [EmbeddedSubtitleOption(id: "e1", displayName: "ZH", languageCode: "zh")],
            primary: .off,
            secondary: .embedded("e1")
        )
        session.seedExternalSubtitlesForTesting([
            ExternalSubtitleTrack(id: "ext-en", url: extSub, displayName: "EN", languageCode: "en", format: .srt, cues: [], isLoaded: false)
        ])
        session.selectSubtitle(.external("ext-en"))
        for _ in 0..<40 where session.subtitleSelection != .external("ext-en") {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(session.subtitleSelection == .external("ext-en"))
        #expect(session.secondarySubtitleSelection == .embedded("e1"))
    }

    @Test("WallTileController detaches periodic observer when idle or inactive")
    @MainActor
    func wallTileObserverLifecycle() throws {
        let dir = try makePerfTempDir("scena-wall-observer")
        defer { try? FileManager.default.removeItem(at: dir) }
        let mediaURL = dir.appendingPathComponent("tile.mp4")
        try Data("stub".utf8).write(to: mediaURL)

        let tile = WallTileController(id: "t1", url: mediaURL)
        defer { tile.teardown() }

        #expect(!tile.hasActiveTimeObserver)
        tile.isHovered = true
        #expect(tile.hasActiveTimeObserver)
        tile.setStageActive(false)
        #expect(!tile.hasActiveTimeObserver)
        tile.setStageActive(true)
        #expect(tile.hasActiveTimeObserver)
        tile.isHovered = false
        #expect(!tile.hasActiveTimeObserver)
    }

    @Test("PlaybackSession subtitle load generation ignores stale selection")
    @MainActor
    func playbackSessionStaleSubtitleSelection() async throws {
        let dir = try makePerfTempDir("scena-sub-gen")
        defer { try? FileManager.default.removeItem(at: dir) }
        let subA = dir.appendingPathComponent("a.srt")
        let subB = dir.appendingPathComponent("b.srt")
        try Data("1\n00:00:00,000 --> 00:00:05,000\nAlpha\n".utf8).write(to: subA)
        try Data("1\n00:00:00,000 --> 00:00:05,000\nBeta\n".utf8).write(to: subB)

        let session = PlaybackSession()
        defer { session.close() }
        session.seedExternalSubtitlesForTesting([
            ExternalSubtitleTrack(id: "ext-a", url: subA, displayName: "A", languageCode: "en", format: .srt, cues: [], isLoaded: false),
            ExternalSubtitleTrack(id: "ext-b", url: subB, displayName: "B", languageCode: "en", format: .srt, cues: [], isLoaded: false)
        ])

        session.selectSubtitle(.external("ext-a"))
        session.selectSubtitle(.external("ext-b"))
        for _ in 0..<40 where session.subtitleSelection != .external("ext-b") {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(session.subtitleSelection == .external("ext-b"))
    }

    @Test("WebChannelSessionPool clears in-flight probe on timeout and coordinator defers hidden crash + decays retry budget")
    @MainActor
    func webChannelProbeTimeoutAndCoordinatorRecovery() async throws {
        let dir = try makePerfTempDir("scena-web-probe")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pool = WebChannelSessionPool(
            preferencesStore: WebChannelPreferencesStore(fileURL: dir.appendingPathComponent("prefs.json")),
            observeSystemLifecycle: false
        )
        defer { pool.releaseAllSessions() }

        let probeCalls = OSAllocatedUnfairLock(initialState: 0)
        pool.playbackProbeTimeout = .milliseconds(40)
        pool.playbackPollInterval = .seconds(10)
        pool.playbackStateProbe = { _ in
            let n = probeCalls.withLock { c -> Int in
                c += 1
                return c
            }
            if n == 1 {
                try? await Task.sleep(for: .seconds(5))
            }
            return .playing
        }

        let d = WebChannelDescriptor(id: "com.example.hang", name: "Hang", homeURL: "https://example.com/", allowedHosts: ["example.com"])
        let wv = pool.webView(for: d); wv.stopLoading()

        // First probe hangs and times out; second probe MUST run instead of staying stuck forever.
        let first = await pool.pollPlayingChannelIDsOnce()
        #expect(first.isEmpty)
        let second = await pool.pollPlayingChannelIDsOnce()
        #expect(second == [d.id])
        #expect(probeCalls.withLock { $0 } == 2)

        // Hidden non-playing coordinator defers reload on WebContent termination.
        let hiddenState = WebChannelSessionState()
        var reloadCount = 0
        let hiddenCoordinator = WebChannelCoordinator(
            descriptor: d,
            state: hiddenState,
            isVisibleProvider: { false },
            isPlayingProvider: { false },
            onNotice: { _ in }
        )
        #expect(!hiddenCoordinator.handleWebContentProcessTermination { reloadCount += 1 })
        #expect(reloadCount == 0)
        #expect(hiddenState.needsReloadOnActivation)

        // Visible coordinator decays crash count after 60s of healthy uptime.
        let visibleState = WebChannelSessionState()
        let visibleCoordinator = WebChannelCoordinator(
            descriptor: d,
            state: visibleState,
            isVisibleProvider: { true },
            isPlayingProvider: { false },
            onNotice: { _ in }
        )
        let t0 = Date(timeIntervalSince1970: 10_000)
        #expect(visibleCoordinator.handleWebContentProcessTermination(now: t0) { reloadCount += 1 })
        #expect(visibleCoordinator.handleWebContentProcessTermination(now: t0.addingTimeInterval(5)) { reloadCount += 1 })
        #expect(visibleCoordinator.webContentCrashRecoveryCount == 2)
        visibleCoordinator.noteHealthyLoad(at: t0.addingTimeInterval(10))
        #expect(visibleCoordinator.handleWebContentProcessTermination(now: t0.addingTimeInterval(75)) { reloadCount += 1 })
        #expect(visibleCoordinator.webContentCrashRecoveryCount == 1)
    }

    @Test("Corrupt JSON files are preserved as .corrupt backups instead of silently wiped")
    @MainActor
    func corruptJSONBackupPreservation() throws {
        let dir = try makePerfTempDir("scena-corrupt-backup")
        defer { try? FileManager.default.removeItem(at: dir) }

        let corruptPayload = Data("{not-valid-json".utf8)

        // 1. FavoritesStore
        let favDir = dir.appendingPathComponent("WallTube", isDirectory: true)
        try FileManager.default.createDirectory(at: favDir, withIntermediateDirectories: true)
        try corruptPayload.write(to: favDir.appendingPathComponent("favorites-meta.json"))
        _ = FavoritesStore(rootDirectory: favDir)
        let favFiles = try FileManager.default.contentsOfDirectory(atPath: favDir.path)
        #expect(favFiles.contains(where: { $0.contains("favorites-meta.corrupt.") && $0.hasSuffix(".json") }))

        // 2. WebChannelPreferencesStore
        let webPrefURL = dir.appendingPathComponent("web-channels.json")
        try corruptPayload.write(to: webPrefURL)
        _ = WebChannelPreferencesStore(fileURL: webPrefURL)
        let rootFilesAfterWeb = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(rootFilesAfterWeb.contains(where: { $0.contains("web-channels.corrupt.") && $0.hasSuffix(".json") }))

        // 3. PluginManager
        let pmDir = dir.appendingPathComponent("pm", isDirectory: true)
        try FileManager.default.createDirectory(at: pmDir, withIntermediateDirectories: true)
        try corruptPayload.write(to: pmDir.appendingPathComponent("plugins-state.json"))
        let pm = PluginManager(appSupportDir: pmDir)
        let pmFiles = try FileManager.default.contentsOfDirectory(atPath: pmDir.path)
        #expect(pmFiles.contains(where: { $0.contains("plugins-state.corrupt.") && $0.hasSuffix(".json") }))
        #expect(pm.pluginErrors["com.scenaplayer.host.state"] != nil)

        // 4. FeedConfigStore & TasteProfileStore
        try corruptPayload.write(to: dir.appendingPathComponent("tubewall-feeds.json"))
        try corruptPayload.write(to: dir.appendingPathComponent("taste-profile.json"))
        _ = FeedConfigStore(supportDirectory: dir).load()
        _ = TasteProfileStore(fileURL: dir.appendingPathComponent("taste-profile.json"))
        let allRootFiles = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(allRootFiles.contains(where: { $0.contains("tubewall-feeds.corrupt.") }))
        #expect(allRootFiles.contains(where: { $0.contains("taste-profile.corrupt.") }))
    }

    @Test("WallStageController tears down tiles after inactive grace and caps non-hero tile profile")
    @MainActor
    func wallInactiveTeardownAndTileProfile() async throws {
        let dir = try makePerfTempDir("scena-wall-perf")
        let mediaDir = dir.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data("a".utf8).write(to: mediaDir.appendingPathComponent("one.mp4"))
        try Data("b".utf8).write(to: mediaDir.appendingPathComponent("two.mp4"))

        let wall = WallStageController(
            favoritesRootDirectory: dir.appendingPathComponent("WallTube"),
            tasteProfileURL: dir.appendingPathComponent("taste.json"),
            feedSupportDirectory: dir,
            allowLaunchctl: false
        )
        wall.inactiveTeardownGrace = .milliseconds(60)
        wall.addManualFolder(mediaDir)
        wall.setStageActive(true)
        for _ in 0..<40 where wall.liveTileCount < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(wall.liveTileCount == 2)

        let hero = try #require(wall.visibleTiles.first(where: { $0.id == wall.heroTileID }))
        let nonHero = try #require(wall.visibleTiles.first(where: { $0.id != wall.heroTileID }))
        #expect(hero.isHero)
        #expect(hero.periodicObserverIntervalSeconds == 0.5)
        #expect(hero.player.preventsDisplaySleepDuringVideoPlayback)
        #expect(!nonHero.isHero)
        #expect(nonHero.periodicObserverIntervalSeconds == 1.0)
        #expect(!nonHero.player.preventsDisplaySleepDuringVideoPlayback)

        // Inactive grace cancels if re-activated quickly.
        wall.setStageActive(false)
        try await Task.sleep(for: .milliseconds(25))
        wall.setStageActive(true)
        try await Task.sleep(for: .milliseconds(80))
        #expect(wall.liveTileCount == 2)

        // Staying inactive past grace tears down all decoders/tiles cleanly.
        wall.setStageActive(false)
        for _ in 0..<20 where wall.liveTileCount > 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(wall.liveTileCount == 0)
        #expect(wall.visibleTiles.isEmpty)
    }

    @Test("LibraryStore bounds thumbnail NSCache")
    @MainActor
    func boundedCaches() {
        let store = LibraryStore()
        #expect(store.thumbnailCacheCountLimit == 128)
        #expect(store.thumbnailCacheTotalCostLimit == 64 * 1024 * 1024)
    }

    @Test("ScenaIconRenderer decodes lazily and releases cached frames cleanly")
    @MainActor
    func iconRendererLazyLoadAndRelease() {
        let resourcesURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources", isDirectory: true)
        let renderer = ScenaIconRenderer(resourcesURL: resourcesURL)
        #expect(!renderer.hasLoadedFrames)
        let fallback = renderer.staticTrayFallbackImage()
        #expect(fallback.isTemplate)
        #expect(!renderer.hasLoadedFrames)

        _ = renderer.dockFrames()
        #expect(renderer.hasLoadedFrames)
        renderer.releaseCachedFrames()
        #expect(!renderer.hasLoadedFrames)
    }

    @Test("PlaybackSession updates activeSubtitleText while time display is hidden without churning currentTime")
    @MainActor
    func hiddenTimeDisplayKeepsSubtitlesWithoutChurn() throws {
        let dir = try makePerfTempDir("scena-hidden-time")
        defer { try? FileManager.default.removeItem(at: dir) }

        let srtURL = dir.appendingPathComponent("test.srt")
        let srt = """
        1
        00:00:00,000 --> 00:00:02,000
        Cue One

        2
        00:00:02,000 --> 00:00:04,000
        Cue Two
        """
        try Data(srt.utf8).write(to: srtURL)

        let session = PlaybackSession()
        defer { session.close() }
        let track = try session.loadExternalSubtitle(url: srtURL)
        session.selectSubtitle(.external(track.id))
        session.engineDidUpdateDuration(10)
        session.setTimeDisplayVisible(false, for: "cinema-hud")
        #expect(!session.isTimeDisplayVisible)

        let timeMutations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = session.currentTime
        } onChange: {
            timeMutations.withLock { $0 += 1 }
        }

        for sample in [0.4, 0.8, 1.2, 1.6, 2.3] {
            session.engineDidUpdateTime(sample)
        }
        #expect(timeMutations.withLock { $0 } == 0)
        #expect(session.currentTime == 0)
        #expect(session.activeSubtitleText == "Cue Two")

        session.setTimeDisplayVisible(true, for: "cinema-hud")
        #expect(session.isTimeDisplayVisible)
        #expect(session.currentTime == 2.3)
        #expect(timeMutations.withLock { $0 } == 1)
    }

    @Test("LibraryStore throttles sub-2s updates and WatchHistoryEntry badges TubeWall as Video Wall")
    @MainActor
    func libraryThrottleAndVideoWallBadge() async throws {
        let entry = WatchHistoryEntry(
            id: "wall:test",
            sourcePluginID: TubeWallPlugin.pluginID,
            sourceKind: .tubeWall,
            title: "Demo",
            resumeTarget: "/tmp/demo.mp4"
        )
        #expect(entry.sourceBadgeLabel == "Video Wall")

        let dir = try makePerfTempDir("scena-lib-throttle")
        defer { try? FileManager.default.removeItem(at: dir) }
        let videoURL = dir.appendingPathComponent("sample.mp4")
        try Data("fake-mp4".utf8).write(to: videoURL)

        let store = LibraryStore()
        store.addFolder(dir)
        for _ in 0..<40 where store.items.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.items.count == 1)

        func trackItemMutation(_ body: () -> Void) -> Bool {
            let changed = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                _ = store.items
            } onChange: {
                changed.withLock { $0 = true }
            }
            body()
            return changed.withLock { $0 }
        }

        // Initial start updates even for sub-2s delta because lastWatchedAt is nil.
        #expect(trackItemMutation {
            store.updatePlaybackPosition(url: videoURL, time: 0.25, duration: 100)
        })
        #expect(store.items[0].lastPosition == 0.25)

        // Sub-2s ticks must NOT mutate store.items (no SwiftUI invalidation storm).
        for tick in [0.5, 1.0, 1.5, 1.9, 2.2] {
            #expect(!trackItemMutation {
                store.updatePlaybackPosition(url: videoURL, time: tick, duration: 100)
            })
        }
        #expect(store.items[0].lastPosition == 0.25)

        // Delta >= 2.0s mutates store.items once.
        #expect(trackItemMutation {
            store.updatePlaybackPosition(url: videoURL, time: 2.25, duration: 100)
        })
        #expect(store.items[0].lastPosition == 2.25)

        // Pause flush (force: true) pushes sub-2s delta immediately.
        #expect(trackItemMutation {
            store.updatePlaybackPosition(url: videoURL, time: 3.1, duration: 100, force: true)
        })
        #expect(store.items[0].lastPosition == 3.1)

        // Completion transition (>= 95%) updates even for sub-2s delta.
        #expect(trackItemMutation {
            store.updatePlaybackPosition(url: videoURL, time: 94.0, duration: 100)
        })
        #expect(!store.items[0].isCompleted)
        #expect(trackItemMutation {
            store.updatePlaybackPosition(url: videoURL, time: 95.5, duration: 100)
        })
        #expect(store.items[0].isCompleted)
    }
}
