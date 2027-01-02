import AppKit
import AVFoundation
import Foundation
import LibraryPlugin
import RatingsCore
@testable import ScenaApp
import ScenaDesignSystem
@testable import ScenaEngine
import ScenaPluginSDK
import Testing
import WebChannelCore

private final class MockPowerAssertionBackend: PowerAssertionBackend {
    final class Token {}
    var begins: [(options: ProcessInfo.ActivityOptions, reason: String)] = []
    var endCount = 0

    func beginActivity(options: ProcessInfo.ActivityOptions, reason: String) -> AnyObject {
        begins.append((options, reason))
        return Token()
    }

    func endActivity(_ token: AnyObject) {
        endCount += 1
    }
}

private struct MockRouteReader: AudioOutputRouteReading {
    let initial: AudioOutputRouteSnapshot
    func currentOutputRoute() -> AudioOutputRouteSnapshot { initial }
}

@Suite("Wave 2 Product Hardening Tests")
struct Wave2HardeningTests {
    @Test("PlaybackPowerAssertionController acquires video/audio options accurately and releases exactly once")
    @MainActor
    func powerAssertionLifecycle() {
        let backend = MockPowerAssertionBackend()
        let controller = PlaybackPowerAssertionController(backend: backend)

        #expect(PlaybackPowerAssertionController.resolveLevel(
            cinemaPlaying: false, cinemaAudioOnly: false, tubeWallPlaying: false, playingWebChannelIsAudioOnly: nil
        ) == .none)
        #expect(PlaybackPowerAssertionController.resolveLevel(
            cinemaPlaying: true, cinemaAudioOnly: false, tubeWallPlaying: false, playingWebChannelIsAudioOnly: nil
        ) == .video)
        #expect(PlaybackPowerAssertionController.resolveLevel(
            cinemaPlaying: true, cinemaAudioOnly: true, tubeWallPlaying: false, playingWebChannelIsAudioOnly: nil
        ) == .audioOnly)
        #expect(PlaybackPowerAssertionController.resolveLevel(
            cinemaPlaying: false, cinemaAudioOnly: false, tubeWallPlaying: true, playingWebChannelIsAudioOnly: nil
        ) == .video)
        #expect(PlaybackPowerAssertionController.resolveLevel(
            cinemaPlaying: false, cinemaAudioOnly: false, tubeWallPlaying: false, playingWebChannelIsAudioOnly: true
        ) == .audioOnly)

        controller.update(level: .video)
        #expect(backend.begins.count == 1)
        #expect(backend.begins[0].options == [.idleDisplaySleepDisabled, .idleSystemSleepDisabled])
        controller.update(level: .video)
        #expect(backend.begins.count == 1)

        controller.update(level: .audioOnly)
        #expect(backend.endCount == 1)
        #expect(backend.begins.count == 2)
        #expect(backend.begins[1].options == [.idleSystemSleepDisabled])

        controller.release()
        controller.release()
        #expect(backend.endCount == 2)
        #expect(controller.currentLevel == .none)
    }

    @Test("WindowClosePolicy and PlaybackMenuState encode exact P0 close & menu hygiene rules")
    func windowCloseAndMenuState() {
        #expect(WindowClosePolicy.resolve(isAudioOnly: false, isPrivateSession: false, hasMiniPlayer: false)
            == WindowCloseDecision(pauseCinema: true, pauseTubeWall: true, pauseVideoWebChannels: true))
        #expect(WindowClosePolicy.resolve(isAudioOnly: true, isPrivateSession: false, hasMiniPlayer: false)
            == WindowCloseDecision(pauseCinema: false, pauseTubeWall: true, pauseVideoWebChannels: true))
        #expect(WindowClosePolicy.resolve(isAudioOnly: true, isPrivateSession: true, hasMiniPlayer: false)
            == WindowCloseDecision(pauseCinema: true, pauseTubeWall: true, pauseVideoWebChannels: true))
        #expect(WindowClosePolicy.resolve(isAudioOnly: false, isPrivateSession: false, hasMiniPlayer: true)
            == WindowCloseDecision(pauseCinema: false, pauseTubeWall: true, pauseVideoWebChannels: true))

        let menu = PlaybackMenuState(
            isAnyPlaying: true,
            canTogglePlayPause: true,
            isActiveMuted: true,
            hasCinemaMedia: false,
            primarySubtitleActive: false,
            secondarySubtitleActive: true
        )
        #expect(menu.playPauseTitle == "Pause")
        #expect(menu.muteTitle == "Unmute")
        #expect(!menu.hasCinemaMedia)
        #expect(menu.canAdjustSubtitleDelay)
    }

    @Test("Missing local file preserves active playback and surfaces recovery entry")
    @MainActor
    func missingFilePreservesActiveSession() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-missing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let existing = tmp.appendingPathComponent("live.mp4")
        try Data("video".utf8).write(to: existing)
        let missing = tmp.appendingPathComponent("deleted.mp4")

        let suiteName = "scena-missing-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        model.openURL(existing, autoPlay: false)
        #expect(model.session.currentURL == existing)

        let entry = WatchHistoryEntry(
            id: WatchHistoryStore.localEntryID(for: missing.path),
            sourcePluginID: LibraryPlugin.pluginID,
            sourceKind: .local,
            title: "Deleted",
            resumeTarget: missing.path
        )
        model.resumeHistoryEntry(entry)
        #expect(model.session.currentURL == existing)
        #expect(model.missingFileEntry?.id == entry.id)
        #expect(model.missingFileName == "deleted.mp4")

        model.openURL(missing, autoPlay: false)
        #expect(model.session.currentURL == existing)
    }

    @Test("LibMPVBackend supports rendering, fails cleanly when dylib missing, and AVFoundationBackend reports failures")
    @MainActor
    func backendHonestyAndFailureHelpers() {
        #expect(LibMPVBackend.supportsVideoRendering)
        #expect(PlaybackFormatSupport.playableExtensions.contains("mkv"))
        #expect(PlaybackFormatSupport.playableExtensions.contains("webm"))
        #expect(LibraryStore.supportedExtensions.contains("mkv"))
        #expect(LibraryStore.supportedExtensions.contains("webm"))
        #expect(PlaybackFormatSupport.avFoundationExtensions.contains("flac"))
        #expect(PlaybackFormatSupport.avFoundationExtensions.contains("m4b"))
        #expect(PlaybackFormatSupport.avFoundationExtensions.contains("alac"))

        let missingMPV = LibMPVBackend(searchPaths: ["/nonexistent/libmpv.2.dylib"])
        final class CaptureDelegate: MediaEngineDelegate {
            var errorText: String?
            var playing: Bool?
            func engineDidUpdateTime(_ seconds: Double) {}
            func engineDidUpdateDuration(_ seconds: Double) {}
            func engineDidUpdatePlaying(_ isPlaying: Bool) { playing = isPlaying }
            func engineDidUpdateMetadata(info: MediaInfo, tracks: [MediaTrack]) {}
            func engineDidUpdateTrackOptions(audio: [AudioTrackOption], embeddedSubtitles: [EmbeddedSubtitleOption], activeEmbeddedSubtitleID: String?) {}
            func engineDidUpdateChapters(_ chapters: [MediaChapter]) {}
            func engineDidUpdateAudioDSPAvailability(available: Bool, reason: String?) {}
            func engineDidReachEnd() {}
            func engineDidEncounterError(_ message: String) { errorText = message }
        }
        let delegate = CaptureDelegate()
        missingMPV.delegate = delegate
        missingMPV.load(url: URL(fileURLWithPath: "/tmp/sample.mkv"), autoPlay: true, rate: 1, volume: 1, isMuted: false)
        #expect(delegate.playing == false)
        #expect(delegate.errorText?.contains("brew install mpv") == true)
        #expect(delegate.errorText?.contains("Open in Default App") == true)

        #expect(AVFoundationBackend.evaluateItemStatus(.unknown, error: nil) == .pending)
        #expect(AVFoundationBackend.evaluateItemStatus(.readyToPlay, error: nil) == .ready)
        let failed = AVFoundationBackend.evaluateItemStatus(.failed, error: nil, httpStatusCode: 404)
        #expect(failed == .failed("HTTP 404: Stream error"))
        #expect(!AVFoundationBackend.shouldEmitPlaying(timeControlStatus: .waitingToPlayAtSpecifiedRate))
        #expect(!AVFoundationBackend.shouldEmitPlaying(timeControlStatus: .paused))
        #expect(AVFoundationBackend.shouldEmitPlaying(timeControlStatus: .playing))
    }

    @Test("AudioRouteMonitor pauses when Bluetooth drops to built-in speakers via Rust policy")
    @MainActor
    func audioRouteMonitorTransitions() {
        let btToBuiltIn = AudioRouteTransitionPolicy.evaluate(
            previous: AudioOutputRouteSnapshot(uid: "bt-1", transport: .bluetooth),
            current: AudioOutputRouteSnapshot(uid: "builtin", transport: .builtIn)
        )
        #expect(btToBuiltIn.shouldAutoPause)
        let builtInToBt = AudioRouteTransitionPolicy.evaluate(
            previous: AudioOutputRouteSnapshot(uid: "builtin", transport: .builtIn),
            current: AudioOutputRouteSnapshot(uid: "bt-1", transport: .bluetooth)
        )
        #expect(!builtInToBt.shouldAutoPause)
        let builtInStay = AudioRouteTransitionPolicy.evaluate(
            previous: AudioOutputRouteSnapshot(uid: "builtin", transport: .builtIn),
            current: AudioOutputRouteSnapshot(uid: "builtin", transport: .builtIn)
        )
        #expect(!builtInStay.shouldAutoPause)

        var pausedCount = 0
        let monitor = AudioRouteMonitor(
            reader: MockRouteReader(initial: AudioOutputRouteSnapshot(uid: "bt-1", transport: .bluetooth))
        ) { decision in
            if decision.commands.contains(.autoPauseAll) {
                pausedCount += 1
            }
        }
        monitor.evaluateRouteChange(nextRoute: AudioOutputRouteSnapshot(uid: "bt-1", transport: .bluetooth))
        #expect(pausedCount == 0)
        monitor.evaluateRouteChange(nextRoute: AudioOutputRouteSnapshot(uid: "builtin", transport: .builtIn))
        #expect(pausedCount == 1)
        monitor.evaluateRouteChange(nextRoute: AudioOutputRouteSnapshot(uid: "bt-1", transport: .bluetooth))
        #expect(pausedCount == 1)
    }

    @Test("TubeWall keyboard scope maps bare keys & Cmd+Opt+Delete while respecting text responder pass-through")
    @MainActor
    func tubeWallKeyboardScope() throws {
        #expect(TheaterKeyboardMonitor.shouldPassThroughToResponder(NSTextField()))
        let trashEvt = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command, .option],
                timestamp: 0, windowNumber: 0, context: nil,
                characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51
            )
        )
        #expect(TheaterKeyboardMonitor.mapEvent(trashEvt, scope: .tubeWall) == .wallRequestTrashHero)
        #expect(TheaterKeyboardMonitor.mapEvent(trashEvt, scope: .cinema) == nil)
        #expect(TheaterKeyboardMonitor.mapEvent(trashEvt, scope: .none) == nil)

        let nEvt = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil,
                characters: "n", charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45
            )
        )
        #expect(TheaterKeyboardMonitor.mapEvent(nEvt, scope: .tubeWall) == .wallNextCut)
    }

    @Test("Declarative pathMatchesAnyPattern covers all 31 bundled channel manifests and skips .music and .reading")
    func allChannelWatchPatterns() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let channelsDir = repoRoot.appendingPathComponent("plugins/streaming/channels", isDirectory: true)
        let dirs = try FileManager.default.contentsOfDirectory(
            at: channelsDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        var checked = 0
        for dir in dirs {
            let manifestURL = dir.appendingPathComponent("plugin.json")
            guard FileManager.default.fileExists(atPath: manifestURL.path) else { continue }
            let manifest = try PluginManager.decodeExternalManifest(
                data: Data(contentsOf: manifestURL),
                pluginDirectoryURL: dir
            )
            guard let rawDesc = manifest.webChannel else { continue }
            let desc = rawDesc.resolved(fallbackID: manifest.id, fallbackName: manifest.name)
            checked += 1

            let home = try #require(URL(string: desc.homeURL))
            #expect(!WebChannelWatchURLParser.pathMatchesAnyPattern(url: home, descriptor: desc), "\(desc.id) home must not match watch route")
            if let firstPattern = desc.historyPatterns.first(where: { $0.hasPrefix("/") }) {
                let needsSeparator = !firstPattern.hasSuffix("/")
                    && !firstPattern.hasSuffix("_")
                    && !firstPattern.hasSuffix("-")
                    && firstPattern != "/title/tt"
                let suffix = needsSeparator ? "/12345" : "12345"
                let sample = try #require(URL(string: desc.homeURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + firstPattern + suffix))
                let matched = WebChannelWatchURLParser.pathMatchesAnyPattern(url: sample, descriptor: desc)
                if desc.resolvedCategory == .music || desc.resolvedCategory == .reading {
                    #expect(!matched, "Non-video channel \(desc.id) must skip Lights-Down")
                } else {
                    #expect(matched, "Video channel \(desc.id) sample \(sample) must match watch route")
                }
            }
        }
        #expect(checked == 29)
        // Plus built-in Netflix and Prime Video
        #expect(WebChannelWatchURLParser.pathMatchesAnyPattern(
            url: URL(string: "https://www.netflix.com/watch/812345")!,
            descriptor: WebChannelCatalog.netflix
        ))
        #expect(WebChannelWatchURLParser.pathMatchesAnyPattern(
            url: URL(string: "https://www.primevideo.com/detail/B01234")!,
            descriptor: WebChannelCatalog.primeVideo
        ))
    }

    @Test("PlaybackQueue.setExplicitItems keeps multi-file order cleanly")
    @MainActor
    func explicitMultiFileQueue() {
        let queue = PlaybackQueue()
        let a = URL(fileURLWithPath: "/tmp/ep1.mp4")
        let b = URL(fileURLWithPath: "/tmp/ep2.mp4")
        let c = URL(fileURLWithPath: "/tmp/ep3.mp4")
        queue.setExplicitItems([a, b, c], startAt: 0)
        #expect(queue.items.map(\.url) == [a, b, c])
        #expect(queue.currentIndex == 0)
        #expect(queue.nextItem?.url == b)
        #expect(queue.stepNext()?.url == b)
        #expect(queue.hasPrevious)
        #expect(queue.hasNext)
    }

    @Test("TheaterChromeInput.isHUDInteractionLocked prevents idle fade mid-scrub")
    func hudInteractionLockPreventsFade() {
        let unlocked = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerIdleSeconds: 5.0, isHUDInteractionLocked: false)
        )
        #expect(unlocked.chromeOpacity == 0.0)
        let locked = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: true, pointerIdleSeconds: 5.0, isHUDInteractionLocked: true)
        )
        #expect(locked.chromeOpacity == 1.0)
        #expect(locked.showsTopToolbarContent)
    }

    @Test("QuitProtectionPolicy guards double Cmd+Q, respects expiry, allows menu quit, and validates shortcut events")
    @MainActor
    func quitProtectionPolicyAndShortcutDetection() {
        var policy = QuitProtectionPolicy(windowSeconds: 1.5)
        #expect(!policy.isArmed(at: 10.0))

        // First press hides to tray and arms the 1.5s window.
        #expect(policy.handleKeyboardQuit(now: 10.0) == .hideToTrayAndArm(windowSeconds: 1.5))
        #expect(policy.isArmed(at: 11.0))
        #expect(policy.isArmed(at: 11.5))
        #expect(!policy.isArmed(at: 11.51))

        // Second press within 1.5s quits and disarms.
        #expect(policy.handleKeyboardQuit(now: 11.2) == .quitNow)
        #expect(!policy.isArmed(at: 11.2))

        // Press after window expiry re-arms instead of quitting.
        #expect(policy.handleKeyboardQuit(now: 20.0) == .hideToTrayAndArm(windowSeconds: 1.5))
        #expect(policy.handleKeyboardQuit(now: 21.6) == .hideToTrayAndArm(windowSeconds: 1.5))
        #expect(policy.isArmed(at: 22.0))

        // Reset clears arming (e.g. window reopened).
        policy.reset()
        #expect(!policy.isArmed(at: 22.0))
        #expect(policy.handleKeyboardQuit(now: 22.1) == .hideToTrayAndArm(windowSeconds: 1.5))

        // Menu quit always quits immediately and clears arming.
        #expect(policy.handleMenuQuit() == .quitNow)
        #expect(!policy.isArmed(at: 22.2))

        // Shortcut event filter accepts only Cmd+Q keyDown and rejects mouse / wrong modifiers / wrong key.
        #expect(QuitProtectionPolicy.isKeyboardShortcutEvent(type: .keyDown, modifiers: .command, charactersIgnoringModifiers: "q", key: "q"))
        #expect(QuitProtectionPolicy.isKeyboardShortcutEvent(type: .keyDown, modifiers: [.command, .numericPad], charactersIgnoringModifiers: "Q", key: "q"))
        #expect(!QuitProtectionPolicy.isKeyboardShortcutEvent(type: .leftMouseUp, modifiers: .command, charactersIgnoringModifiers: "q", key: "q"))
        #expect(!QuitProtectionPolicy.isKeyboardShortcutEvent(type: .keyDown, modifiers: [.command, .shift], charactersIgnoringModifiers: "q", key: "q"))
        #expect(!QuitProtectionPolicy.isKeyboardShortcutEvent(type: .keyDown, modifiers: [.command, .option], charactersIgnoringModifiers: "q", key: "q"))
        #expect(!QuitProtectionPolicy.isKeyboardShortcutEvent(type: .keyDown, modifiers: [.control], charactersIgnoringModifiers: "q", key: "q"))
        #expect(!QuitProtectionPolicy.isKeyboardShortcutEvent(type: .keyDown, modifiers: .command, charactersIgnoringModifiers: "w", key: "q"))
        #expect(!QuitProtectionPolicy.isKeyboardShortcutEvent(type: .keyDown, modifiers: .command, charactersIgnoringModifiers: nil, key: "q"))

        // Real NSEvent regression test: mouse events MUST NOT access charactersIgnoringModifiers / isARepeat.
        let mouseEvent = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        )
        #expect(!QuitProtectionPolicy.isKeyboardShortcutEvent(mouseEvent, key: "q"))
        #expect(!QuitProtectionPolicy.isKeyboardRepeatEvent(mouseEvent))
        #expect(!QuitProtectionPolicy.isKeyboardShortcutEvent(nil, key: "q"))
        #expect(!QuitProtectionPolicy.isKeyboardRepeatEvent(nil))

        let cmdQDown = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "q",
            charactersIgnoringModifiers: "q",
            isARepeat: false,
            keyCode: 12
        )
        let cmdQRepeat = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "q",
            charactersIgnoringModifiers: "q",
            isARepeat: true,
            keyCode: 12
        )
        #expect(QuitProtectionPolicy.isKeyboardShortcutEvent(cmdQDown, key: "q"))
        #expect(!QuitProtectionPolicy.isKeyboardRepeatEvent(cmdQDown))
        #expect(QuitProtectionPolicy.isKeyboardShortcutEvent(cmdQRepeat, key: "q"))
        #expect(QuitProtectionPolicy.isKeyboardRepeatEvent(cmdQRepeat))

        // Floating Mini Player must be treated as a standard Scena window (still excluding NSPanel).
        let mini = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        mini.identifier = NSUserInterfaceItemIdentifier("mini-player")
        mini.level = .floating
        #expect(ScenaAppDelegate.isStandardScenaWindow(mini))

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        #expect(!ScenaAppDelegate.isStandardScenaWindow(panel))
    }

    @Test("UpdateFeedConfiguration validates HTTPS feed URL, 32-byte Ed25519 key, and disables in dev/tests")
    @MainActor
    func sparkleFeedValidationAndHeadlessSafety() {
        let validKey = "vY8CN1wHqhQWc3B16IUr/5DTXJjU4+GY4Moaw6aHN3M="
        let validInfo: [String: Any] = [
            "SUFeedURL": "https://github.com/xiaolai/scena/releases/latest/download/appcast.xml",
            "SUPublicEDKey": validKey
        ]

        let parsed = UpdateFeedConfiguration.validate(
            infoDictionary: validInfo,
            isBundledApp: true,
            isRunningTests: false
        )
        #expect(parsed?.feedURL.absoluteString == "https://github.com/xiaolai/scena/releases/latest/download/appcast.xml")
        #expect(parsed?.publicEDKey == validKey)

        // HTTP rejected
        var httpInfo = validInfo
        httpInfo["SUFeedURL"] = "http://github.com/xiaolai/scena/releases/latest/download/appcast.xml"
        #expect(UpdateFeedConfiguration.validate(infoDictionary: httpInfo, isBundledApp: true, isRunningTests: false) == nil)

        // Missing host rejected
        var hostlessInfo = validInfo
        hostlessInfo["SUFeedURL"] = "https:///appcast.xml"
        #expect(UpdateFeedConfiguration.validate(infoDictionary: hostlessInfo, isBundledApp: true, isRunningTests: false) == nil)

        // Short / invalid / whitespace-padded key rejected
        for badKey in ["", "not-base64!!!", Data(repeating: 1, count: 16).base64EncodedString(), " \(validKey) "] {
            var badInfo = validInfo
            badInfo["SUPublicEDKey"] = badKey
            #expect(UpdateFeedConfiguration.validate(infoDictionary: badInfo, isBundledApp: true, isRunningTests: false) == nil)
        }

        // Non-bundled or test runs stay disabled
        #expect(UpdateFeedConfiguration.validate(infoDictionary: validInfo, isBundledApp: false, isRunningTests: false) == nil)
        #expect(UpdateFeedConfiguration.validate(infoDictionary: validInfo, isBundledApp: true, isRunningTests: true) == nil)
        #expect(UpdateFeedConfiguration.validate(infoDictionary: nil, isBundledApp: true, isRunningTests: false) == nil)

        // SparkleUpdaterController remains safely disabled under swift test
        let updater = SparkleUpdaterController()
        updater.startIfConfigured()
        #expect(!updater.isEnabled)
        #expect(!updater.canCheckForUpdates)
        #expect(updater.availableUpdateVersion == nil)
        #expect(updater.supportsGentleScheduledUpdateReminders)
        updater.checkForUpdates()
    }

    @Test
    func streamStartupPolicyAndBandwidthMemory() {
        let localURL = URL(fileURLWithPath: "/tmp/movie.mp4")
        let localPlan = StreamStartupPolicy.resolve(url: localURL, isShortForm: false, estimatedBitrateBps: 20_000_000)
        #expect(localPlan.profile == .localFile)
        #expect(!localPlan.waitToMinimizeStalling)
        #expect(localPlan.initialCachePauseWaitSeconds == 0)
        #expect(localPlan.preferredForwardBufferSeconds == 0)
        #expect(!localPlan.mpvCacheEnabled)
        #expect(localPlan.mpvHLSBitrate == "max")
        let localProps = Dictionary(uniqueKeysWithValues: LibMPVBackend.startupProperties(for: localPlan))
        #expect(localProps["cache"] == "no")
        #expect(localProps["cache-pause-initial"] == "no")

        let remoteURL = URL(string: "https://cdn.example.com/stream.m3u8")!
        let shortCold = StreamStartupPolicy.resolve(url: remoteURL, isShortForm: true, estimatedBitrateBps: nil)
        #expect(shortCold.profile == .remoteShortForm)
        #expect(!shortCold.waitToMinimizeStalling)
        #expect(shortCold.initialCachePauseWaitSeconds == 0)
        #expect(shortCold.preferredForwardBufferSeconds == 2.0)
        #expect(shortCold.mpvCacheEnabled)
        #expect(shortCold.mpvHLSBitrate == "max")

        let shortWarmFloor = StreamStartupPolicy.resolve(url: remoteURL, isShortForm: true, estimatedBitrateBps: 500_000)
        #expect(shortWarmFloor.mpvHLSBitrate == "2500000")
        let shortWarmMid = StreamStartupPolicy.resolve(url: remoteURL, isShortForm: true, estimatedBitrateBps: 10_000_000)
        #expect(shortWarmMid.mpvHLSBitrate == "7000000")
        let shortWarmCap = StreamStartupPolicy.resolve(url: remoteURL, isShortForm: true, estimatedBitrateBps: 100_000_000)
        #expect(shortWarmCap.mpvHLSBitrate == "35000000")

        let longCold = StreamStartupPolicy.resolve(url: remoteURL, isShortForm: false, estimatedBitrateBps: nil)
        #expect(longCold.profile == .remoteLongForm)
        #expect(longCold.waitToMinimizeStalling)
        #expect(longCold.initialCachePauseWaitSeconds == StreamStartupPolicy.startupWaitCapSeconds)
        #expect(longCold.preferredForwardBufferSeconds == 6.0)
        #expect(longCold.mpvHLSBitrate == "max")

        let longMid = StreamStartupPolicy.resolve(url: remoteURL, isShortForm: false, estimatedBitrateBps: 10_000_000)
        #expect(longMid.mpvHLSBitrate == "7000000")

        let longHigh = StreamStartupPolicy.resolve(url: remoteURL, isShortForm: false, estimatedBitrateBps: 20_000_000)
        #expect(longHigh.mpvHLSBitrate == "max")
        let longProps = Dictionary(uniqueKeysWithValues: LibMPVBackend.startupProperties(for: longHigh))
        #expect(longProps["cache"] == "yes")
        #expect(longProps["cache-secs"] == "15")
        #expect(longProps["demuxer-readahead-secs"] == "10")
        #expect(longProps["demuxer-max-bytes"] == "64MiB")
        #expect(longProps["cache-pause"] == "yes")
        #expect(longProps["cache-pause-initial"] == "yes")
        #expect(longProps["cache-pause-wait"] == "1.2")
        #expect(longProps["hls-bitrate"] == "max")

        // Steady-state throttled cache-speed filtering + wall-clock 1.2s deadline release
        #expect(!StreamStartupPolicy.shouldRecordCacheSpeedSample(pausedForCache: false, hasObservedBufferState: true, bufferPercent: 100, bitsPerSecond: 5_000_000))
        #expect(!StreamStartupPolicy.shouldRecordCacheSpeedSample(pausedForCache: false, hasObservedBufferState: false, bufferPercent: 0, bitsPerSecond: 5_000_000))
        #expect(StreamStartupPolicy.shouldRecordCacheSpeedSample(pausedForCache: true, hasObservedBufferState: true, bufferPercent: 100, bitsPerSecond: 5_000_000))
        #expect(StreamStartupPolicy.shouldRecordCacheSpeedSample(pausedForCache: false, hasObservedBufferState: true, bufferPercent: 70, bitsPerSecond: 5_000_000))

        #expect(!StreamStartupPolicy.shouldReleaseStartupBufferWait(elapsedSeconds: 0.8, isRemote: true, didEmitFirstFrame: false, pausedForCache: true, alreadyReleased: false))
        #expect(StreamStartupPolicy.shouldReleaseStartupBufferWait(elapsedSeconds: 1.2, isRemote: true, didEmitFirstFrame: false, pausedForCache: true, alreadyReleased: false))
        #expect(!StreamStartupPolicy.shouldReleaseStartupBufferWait(elapsedSeconds: 1.5, isRemote: true, didEmitFirstFrame: true, pausedForCache: false, alreadyReleased: false))
        #expect(!StreamStartupPolicy.shouldReleaseStartupBufferWait(elapsedSeconds: 1.5, isRemote: true, didEmitFirstFrame: false, pausedForCache: true, alreadyReleased: true))
        let releaseProps = Dictionary(uniqueKeysWithValues: LibMPVBackend.startupDeadlineReleaseProperties)
        #expect(releaseProps["cache-pause-wait"] == "0")
        #expect(releaseProps["cache-pause-initial"] == "no")

        let suiteName = "scena.tests.bandwidth.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = BandwidthMemoryStore(userDefaults: defaults, storageKey: "bw.test")
        let t0: TimeInterval = 1_700_000_000

        // Reject invalid and private samples
        for bad in [0.0, -500.0, .nan, .infinity, 2_500_000_000.0] {
            store.recordSample(host: "cdn.example.com", bitsPerSecond: bad, now: t0, isPrivate: false)
        }
        store.recordSample(host: "cdn.example.com", bitsPerSecond: 50_000_000, now: t0, isPrivate: true)
        #expect(store.estimatedBitrateBps(for: "cdn.example.com", now: t0) == nil)

        // EWMA convergence + throttled persistence + host vs global differentiation
        store.recordSample(host: "CDN.Example.COM", bitsPerSecond: 10_000_000, now: t0, isPrivate: false)
        store.recordSample(host: "cdn.example.com", bitsPerSecond: 20_000_000, now: t0 + 2, isPrivate: false)
        #expect(store.persistWriteCount == 1)
        store.flush(now: t0 + 3)
        #expect(store.persistWriteCount == 2)
        let hostEst = store.estimatedBitrateBps(for: "cdn.example.com", now: t0 + 20)
        #expect(hostEst != nil)
        #expect(abs((hostEst ?? 0) - 13_000_000) < 1.0)
        store.recordSample(host: "beta.example.org", bitsPerSecond: 30_000_000, now: t0 + 10, isPrivate: false)
        #expect(abs((store.estimatedBitrateBps(for: "beta.example.org", now: t0 + 20) ?? 0) - 30_000_000) < 1.0)
        let expectedGlobal = 0.30 * 30_000_000 + 0.70 * 13_000_000
        let globalFallback = store.estimatedBitrateBps(for: "unknown.example.net", now: t0 + 20)
        #expect(globalFallback != nil)
        #expect(abs((globalFallback ?? 0) - expectedGlobal) < 1.0)

        // Persistence round-trip via UserDefaults
        let reloaded = BandwidthMemoryStore(userDefaults: defaults, storageKey: "bw.test")
        #expect(abs((reloaded.estimatedBitrateBps(for: "cdn.example.com", now: t0 + 30) ?? 0) - 13_000_000) < 1.0)

        // 24h TTL expiry: expired host falls back to fresh global, then both expire
        let afterHostTTL = reloaded.estimatedBitrateBps(for: "cdn.example.com", now: t0 + 2 + 86_400)
        #expect(afterHostTTL != nil)
        #expect(abs((afterHostTTL ?? 0) - expectedGlobal) < 1.0)
        #expect(reloaded.estimatedBitrateBps(for: "cdn.example.com", now: t0 + 10 + 86_400) == nil)
        #expect(reloaded.estimatedBitrateBps(for: "unknown.example.net", now: t0 + 10 + 86_400) == nil)
    }

    @Test
    @MainActor
    func playbackSessionBufferingDebounceFirstFrameAndPreconnect() async throws {
        let suiteName = "scena.tests.session.bw.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = BandwidthMemoryStore(userDefaults: defaults, storageKey: "bw.session")
        let session = PlaybackSession(bandwidthMemory: store)

        // First-frame reset & reveal: time fallback must NOT dismiss poster while buffering
        let videoURL = URL(string: "https://media.example.com/a.mp4")!
        let nextURL = URL(string: "https://media.example.com/b.mp4")!
        session.queue.setExplicitItems([videoURL, nextURL], startAt: 0)
        session.open(url: videoURL, autoPlay: false, preserveExplicitQueue: true)
        #expect(!session.hasRenderedFirstVideoFrame)
        session.engineDidUpdateBuffering(isBuffering: true, progress: 0.3)
        session.engineDidUpdatePlaying(true)
        session.engineDidUpdateTime(0.25)
        #expect(!session.hasRenderedFirstVideoFrame)
        session.engineDidUpdateBuffering(isBuffering: false, progress: nil)
        session.engineDidUpdateTime(0.25)
        #expect(session.hasRenderedFirstVideoFrame)

        // Stop active fake-domain AVFoundation load before async debounce sleeps so DNS errors never race the timer assertions.
        session.avBackend.stop()

        // Terminal playback error clears buffering indicator immediately
        session.engineDidUpdateBuffering(isBuffering: true, progress: 0.5)
        try await Task.sleep(for: .milliseconds(480))
        #expect(session.shouldShowBufferingIndicator)
        session.engineDidEncounterError("HTTP 500")
        #expect(!session.isBuffering)
        #expect(!session.shouldShowBufferingIndicator)
        #expect(session.bufferingProgress == nil)

        // Re-open resets first-frame flag and explicit mark reveals it
        session.open(url: videoURL, autoPlay: false, preserveExplicitQueue: true)
        #expect(!session.hasRenderedFirstVideoFrame)
        session.markFirstVideoFrameRendered()
        #expect(session.hasRenderedFirstVideoFrame)
        session.avBackend.stop()

        // Short (<200ms) buffering blip never flashes indicator
        session.engineDidUpdateBuffering(isBuffering: true, progress: 0.2)
        try await Task.sleep(for: .milliseconds(120))
        #expect(!session.shouldShowBufferingIndicator)
        session.engineDidUpdateBuffering(isBuffering: false, progress: nil)
        try await Task.sleep(for: .milliseconds(360))
        #expect(!session.shouldShowBufferingIndicator)

        // Sustained (>=450ms) buffering flips indicator true; clearing resets immediately
        session.engineDidUpdateBuffering(isBuffering: true, progress: 0.42)
        try await Task.sleep(for: .milliseconds(480))
        #expect(session.shouldShowBufferingIndicator)
        #expect(session.bufferingProgress == 0.42)
        session.engineDidUpdateBuffering(isBuffering: false, progress: nil)
        #expect(!session.shouldShowBufferingIndicator)
        #expect(session.bufferingProgress == nil)

        // Next-queue remote preconnect fires once within last 30s
        var preconnected: [URL] = []
        session.onPreconnectNextRemoteURL = { url in
            preconnected.append(url)
        }
        session.seedMediaInfoForTesting(duration: 100.0, time: 0.0)
        session.engineDidUpdateTime(60.0)
        #expect(preconnected.isEmpty)
        session.engineDidUpdateTime(72.0)
        #expect(preconnected == [nextURL])
        session.engineDidUpdateTime(85.0)
        #expect(preconnected.count == 1)

        // Private queue uses a distinct URL and fresh session so dedup never masks the privacy guard.
        let privateSession = PlaybackSession(bandwidthMemory: store)
        let privateNextURL = URL(string: "https://media.example.com/private-next.mp4")!
        privateSession.queue.setExplicitItems([URL(fileURLWithPath: "/private/secret.mp4"), privateNextURL], startAt: 0, hiddenFolderPaths: ["/private"])
        preconnected.removeAll()
        privateSession.onPreconnectNextRemoteURL = { url in
            preconnected.append(url)
        }
        privateSession.seedMediaInfoForTesting(duration: 100.0, time: 0.0)
        privateSession.engineDidUpdateTime(80.0)
        #expect(preconnected.isEmpty)
        privateSession.engineDidObserveThroughput(bitsPerSecond: 40_000_000, host: "private.example.com")
        #expect(store.estimatedBitrateBps(for: "private.example.com") == nil)
        privateSession.close()
        session.close()
    }

    @Test
    @MainActor
    func appModelDroppedRemoteQueueTriggersPreconnectAndStaleFrameGuard() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-drop-queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suiteName = "scena.tests.appmodel.drop.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let app = AppModel(arguments: ["scena"], appSupportDir: dir, userDefaults: defaults)
        var preconnected: [URL] = []
        app.session.onPreconnectNextRemoteURL = { url in
            preconnected.append(url)
        }

        let remote1 = URL(string: "https://one.example.com/stream.m3u8")!
        let remote2 = URL(string: "https://two.example.com/stream.m3u8")!
        app.openDroppedURLs([remote1, remote2])
        try await Task.sleep(for: .milliseconds(50))
        // Distinct queue item IDs even when URL paths match.
        #expect(app.session.queue.items.count == 2)
        #expect(app.session.queue.nextItem?.url == remote2)
        app.session.seedMediaInfoForTesting(duration: 120.0, time: 0.0)
        app.session.engineDidUpdateTime(95.0)
        #expect(preconnected == [remote2])

        // Invalid dropped remote URL leaves existing queue intact
        await app.openRemoteURL("ftp://invalid.example.com/bad", closeSheetOnSuccess: false, preserveExplicitQueue: true, pendingExplicitQueue: [URL(string: "ftp://invalid.example.com/bad")!, remote1])
        #expect(app.session.queue.items.count == 2)
        #expect(app.session.queue.nextItem?.url == remote2)

        // Mixed local + remote queue keeps the trailing remote URL queued for preconnect.
        preconnected.removeAll()
        let localFile = dir.appendingPathComponent("ep1.mp4")
        FileManager.default.createFile(atPath: localFile.path, contents: Data())
        app.openDroppedURLs([localFile, remote2])
        #expect(app.session.queue.items.count == 2)
        #expect(app.session.queue.currentItem?.url == localFile.standardizedFileURL)
        #expect(app.session.queue.nextItem?.url == remote2)
        app.session.seedMediaInfoForTesting(duration: 100.0, time: 0.0)
        app.session.engineDidUpdateTime(75.0)
        #expect(preconnected == [remote2])

        // Stale AVPlayerLayer.isReadyForDisplay callback guard.
        let itemA = AVPlayerItem(url: localFile)
        let itemB = AVPlayerItem(url: remote1)
        #expect(!PlayerLayerContainerView.shouldNotifyFirstVideoFrame(
            isReadyForDisplay: true,
            backendKind: .avFoundation,
            expectedItem: itemA,
            currentItem: itemB,
            expectedGeneration: 1,
            currentGeneration: 1
        ))
        #expect(!PlayerLayerContainerView.shouldNotifyFirstVideoFrame(
            isReadyForDisplay: true,
            backendKind: .avFoundation,
            expectedItem: itemA,
            currentItem: itemA,
            expectedGeneration: 1,
            currentGeneration: 2
        ))
        #expect(PlayerLayerContainerView.shouldNotifyFirstVideoFrame(
            isReadyForDisplay: true,
            backendKind: .avFoundation,
            expectedItem: itemB,
            currentItem: itemB,
            expectedGeneration: 2,
            currentGeneration: 2
        ))
        app.shutdown()
    }
}
