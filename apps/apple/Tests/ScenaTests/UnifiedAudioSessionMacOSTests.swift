import CoreAudio
import Foundation
import MediaPlayer
import RatingsCore
@testable import ScenaApp
@testable import ScenaEngine
@testable import StreamingChannelsPlugin
import Testing
import WebChannelCore
import WebKit

private struct StaticRouteReader: AudioOutputRouteReading {
    let snapshot: AudioOutputRouteSnapshot
    func currentOutputRoute() -> AudioOutputRouteSnapshot { snapshot }
}

@MainActor
private final class RecordingNowPlayingSink: NowPlayingSink {
    var lastInfo: [String: Any]?
    var lastPlaybackState: MPNowPlayingPlaybackState = .stopped
    var lastCommandsEnabled = false

    func publish(
        info: [String: Any]?,
        playbackState: MPNowPlayingPlaybackState,
        commandsEnabled: Bool,
        hasNext: Bool,
        hasPrevious: Bool
    ) {
        lastInfo = info
        lastPlaybackState = playbackState
        lastCommandsEnabled = commandsEnabled
    }
}

@Suite("Unified Audio Session Wave 2 (macOS) Tests")
struct UnifiedAudioSessionMacOSTests {
    @Test("CoreAudio transport classifier maps every transport precisely into ScenaAudioTransport")
    func transportClassification() {
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeBluetooth) == .bluetooth)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeBluetoothLE) == .bluetooth)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeDisplayPort) == .display)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeHDMI) == .display)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeThunderbolt) == .display)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeUSB) == .usb)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeBuiltIn) == .builtIn)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeVirtual) == .virtual)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeAggregate) == .virtual)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(0x3F3F_3F3F) == .unknown)
    }

    @Test("AudioRouteMonitor delegates Bluetooth -> Display, serviceRestarted, and stale override to Rust core")
    @MainActor
    func routeChangeEvaluation() {
        var decisions: [ScenaEvaluateRouteChangeResponse] = []
        final class ContextBox: @unchecked Sendable {
            var value: AudioRouteEvaluationContext
            init(_ value: AudioRouteEvaluationContext) { self.value = value }
        }
        let ctxBox = ContextBox(AudioRouteEvaluationContext(
            selectedDeviceUID: "airpods-uid",
            isAnyMediaPlaying: true,
            activeWebChannelPlaying: true,
            usingLibmpv: true
        ))
        let monitor = AudioRouteMonitor(
            reader: StaticRouteReader(snapshot: AudioOutputRouteSnapshot(uid: "airpods-uid", transport: .bluetooth)),
            contextProvider: { ctxBox.value },
            onRouteDecision: { decisions.append($0) }
        )

        // Mac Studio AirPods -> Studio Display Speakers with stale override
        let btToDisplay = monitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "studio-display-uid", transport: .display),
            eventKind: .defaultChanged
        )
        #expect(btToDisplay.shouldAutoPause)
        #expect(btToDisplay.reason == "bluetooth_disconnected_to_other")
        #expect(btToDisplay.commands.contains(.autoPauseAll))
        #expect(btToDisplay.commands.contains(.clearStaleDeviceOverride))
        #expect(btToDisplay.commands.contains(.resyncWebAudio))

        // coreaudiod restart recovery
        ctxBox.value.selectedDeviceUID = nil
        let restart = monitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "studio-display-uid", transport: .display),
            eventKind: .serviceRestarted
        )
        #expect(!restart.shouldAutoPause)
        #expect(restart.commands.contains(.reregisterListeners))
        #expect(restart.commands.contains(.reloadMpvAo))
        #expect(restart.commands.contains(.resyncWebAudio))
        #expect(decisions.count == 2)
    }

    @Test("NowPlaying arbitration yields paused Cinema to playing background Spotify and Wall and sets playbackState")
    @MainActor
    func nowPlayingArbitration() throws {
        let bridge = try ScenaCoreBridge.requireShared()
        let sink = RecordingNowPlayingSink()
        let controller = NowPlayingController(sink: sink, registerSystemCommands: false)
        let movieURL = URL(fileURLWithPath: "/tmp/cinema-movie.mp4")
        let movieMeta = NowPlayingMetadata(
            title: "Cinema Feature",
            duration: 5400,
            elapsedTime: 120,
            playbackRate: 1.0,
            isPlaying: false,
            isAudioOnly: false,
            hasNext: false,
            hasPrevious: false
        )

        // Paused Cinema vs playing background Spotify -> WebChannel wins & clears native center
        let bgSpotify = try bridge.arbitrateNowPlaying(
            ScenaArbitrateNowPlayingRequest(
                workspaceMode: "library",
                cinemaHasItem: true,
                cinemaIsPlaying: false,
                webChannelAudiblePlaying: true,
                activeWebChannelId: "com.scenaplayer.plugin.spotify",
                wallAudiblePlaying: false
            )
        )
        #expect(bgSpotify.owner == .webChannel)
        #expect(bgSpotify.ownerChannelId == "com.scenaplayer.plugin.spotify")
        #expect(bgSpotify.playbackState == .playing)
        #expect(bgSpotify.shouldClearNativeCenter)
        controller.sync(mediaURL: movieURL, metadata: movieMeta, arbitration: bgSpotify, isPrivateSession: false)
        #expect(!controller.isActive)
        #expect(sink.lastInfo == nil)
        #expect(sink.lastPlaybackState == .stopped)

        // Paused Cinema vs playing audible Wall -> Wall wins & clears native center
        let bgWall = try bridge.arbitrateNowPlaying(
            ScenaArbitrateNowPlayingRequest(
                workspaceMode: "library",
                cinemaHasItem: true,
                cinemaIsPlaying: false,
                webChannelAudiblePlaying: false,
                activeWebChannelId: nil,
                wallAudiblePlaying: true
            )
        )
        #expect(bgWall.owner == .wall)
        #expect(bgWall.shouldClearNativeCenter)
        controller.sync(mediaURL: movieURL, metadata: movieMeta, arbitration: bgWall, isPrivateSession: false)
        #expect(!controller.isActive)
        #expect(sink.lastPlaybackState == .stopped)

        // Idle with nothing playing or loaded -> none / stopped
        let idle = try bridge.arbitrateNowPlaying(
            ScenaArbitrateNowPlayingRequest(
                workspaceMode: "library",
                cinemaHasItem: false,
                cinemaIsPlaying: false,
                webChannelAudiblePlaying: false,
                activeWebChannelId: nil,
                wallAudiblePlaying: false
            )
        )
        #expect(idle.owner == .none)
        #expect(idle.playbackState == .stopped)
        #expect(idle.shouldClearNativeCenter)

        // Paused Cinema in Cinema mode with nothing else audible -> paused state
        let pausedCinema = try bridge.arbitrateNowPlaying(
            ScenaArbitrateNowPlayingRequest(
                workspaceMode: "cinema",
                cinemaHasItem: true,
                cinemaIsPlaying: false,
                webChannelAudiblePlaying: false,
                activeWebChannelId: nil,
                wallAudiblePlaying: false
            )
        )
        #expect(pausedCinema.owner == .cinema)
        #expect(pausedCinema.playbackState == .paused)
        #expect(!pausedCinema.shouldClearNativeCenter)
        controller.sync(mediaURL: movieURL, metadata: movieMeta, arbitration: pausedCinema, isPrivateSession: true)
        #expect(controller.isActive)
        #expect(sink.lastPlaybackState == .paused)
    }

    @Test("WebChannel mute authority blocks site volumechange, restores 0->1 on unmute, guards resync, and suspends fast switch-away")
    @MainActor
    func webChannelMuteAuthorityAndFastSuspension() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-uas-web-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let prefsURL = tmp.appendingPathComponent("web-channels.json")
        let store = WebChannelPreferencesStore(fileURL: prefsURL)
        let pool = WebChannelSessionPool(preferencesStore: store, observeSystemLifecycle: false)
        var evaluated: [(String, String)] = []
        pool.mediaJSEvaluator = { webView, script, _ in
            evaluated.append((webView.url?.absoluteString ?? "about:blank", script))
        }

        let videoDesc = WebChannelCatalog.netflix
        let spotifyDesc = WebChannelDescriptor(
            id: "com.scenaplayer.plugin.spotify",
            name: "Spotify",
            homeURL: "https://open.spotify.com/",
            allowedHosts: ["spotify.com"]
        )
        #expect(!WebChannelSessionPool.isAudioPlaybackChannel(videoDesc))
        #expect(WebChannelSessionPool.isAudioPlaybackChannel(spotifyDesc))

        let wv = pool.webView(for: videoDesc)
        wv.stopLoading()
        defer { pool.releaseAllSessions() }

        // User mutes Netflix -> persisted in WebChannelPreferencesStore and atDocumentStart script initialized
        pool.setChannelMuted(true, for: videoDesc.id)
        #expect(pool.isChannelMuted(videoDesc.id))
        #expect(store.mutedChannelIDs.contains(videoDesc.id))
        #expect(WebChannelSessionPool.initialMuteUserScript(muted: true).contains("__scenaInitialMuted = true"))
        #expect(WebChannelSessionPool.mediaBridgeUserScript.contains("createMediaElementSource"))
        #expect(WebChannelSessionPool.mediaBridgeUserScript.contains("__scenaResyncingVolume"))

        // Site volumechange attempting to unmute MUST NOT clear user mute and MUST re-enforce mute
        evaluated.removeAll()
        pool.handleMediaScriptMessage([
            "event": "volumechange",
            "volumeChanged": true,
            "muted": false,
            "volume": 1.0,
            "anyUnmuted": true
        ], for: videoDesc.id)
        #expect(pool.isChannelMuted(videoDesc.id))
        #expect(store.isMuted(for: videoDesc.id))
        #expect(evaluated.contains { $0.1.contains("setMuted(true)") })

        // User unmutes -> emits enforceMute(false), ensureNonZeroVolume(1.0), and guarded resyncVolume
        evaluated.removeAll()
        pool.setChannelMuted(false, for: videoDesc.id)
        #expect(!pool.isChannelMuted(videoDesc.id))
        #expect(!store.isMuted(for: videoDesc.id))
        #expect(evaluated.contains { $0.1.contains("setMuted(false)") })
        #expect(evaluated.contains { $0.1.contains("ensureNonZeroVolume(1.000)") })
        #expect(evaluated.contains { $0.1.contains("resyncVolume()") })

        // Fast switch-away BEFORE playingChannelIDs poll populates MUST still suspend video WebChannel
        #expect(pool.playingChannelIDs.isEmpty)
        pool.markChannelInactive(videoDesc.id)
        #expect(pool.suspendedChannelIDs.contains(videoDesc.id))

        // Re-activating unsuspends immediately
        pool.markChannelActive(videoDesc.id)
        #expect(!pool.suspendedChannelIDs.contains(videoDesc.id))

        // resyncAudioForRouteChange nudges playing unmuted channels only
        evaluated.removeAll()
        pool.setPlayingChannelIDs([videoDesc.id])
        pool.resyncAudioForRouteChange()
        #expect(evaluated.contains { $0.1.contains("resyncVolume()") })
        #expect(evaluated.contains { $0.1.contains("resumeAudioContexts()") })

        // Reloading preferences from disk preserves muted channel IDs
        pool.setChannelMuted(true, for: spotifyDesc.id)
        let reloaded = WebChannelPreferencesStore(fileURL: prefsURL)
        #expect(reloaded.isMuted(for: spotifyDesc.id))
    }

    @Test("AudioDSP parity: >8-channel bypass, .lateNight compression attenuation, and negative delay signal on AVFoundation")
    @MainActor
    func audioDSPParity() {
        #expect(!AudioDSPMath.shouldBypassForChannelCount(2))
        #expect(!AudioDSPMath.shouldBypassForChannelCount(8))
        #expect(AudioDSPMath.shouldBypassForChannelCount(10))
        #expect(AudioDSPMath.shouldBypassForChannelCount(12))

        // .lateNight marks isBypassed == false even with EQ toggle off
        let lateNight = AudioDSPSettings(volume: 1.0, delayMs: 0, eqEnabled: false, eqPreset: .lateNight)
        #expect(lateNight.hasLateNightCompressor)
        #expect(!lateNight.isBypassed)

        // Loud signal (-6 dBFS = 0.5) is attenuated; quiet signal (-26 dBFS = 0.05) passes unattenuated
        let coeffs = UnsafeMutablePointer<BiquadCoeffs>.allocate(capacity: AudioDSPSettings.bandCount)
        coeffs.initialize(repeating: .identity, count: AudioDSPSettings.bandCount)
        let z1 = UnsafeMutablePointer<Double>.allocate(capacity: AudioDSPSettings.bandCount)
        let z2 = UnsafeMutablePointer<Double>.allocate(capacity: AudioDSPSettings.bandCount)
        let compEnv = UnsafeMutablePointer<Float>.allocate(capacity: 1)
        z1.initialize(repeating: 0, count: AudioDSPSettings.bandCount)
        z2.initialize(repeating: 0, count: AudioDSPSettings.bandCount)
        defer {
            coeffs.deallocate()
            z1.deallocate()
            z2.deallocate()
            compEnv.deallocate()
        }

        let attack = AudioDSPMath.compressorCoeff(sampleRate: 48_000, timeMs: AudioDSPMath.compressorAttackMs)
        let release = AudioDSPMath.compressorCoeff(sampleRate: 48_000, timeMs: AudioDSPMath.compressorReleaseMs)

        compEnv[0] = 0
        var loud = [Float](repeating: 0.5, count: 4096)
        loud.withUnsafeMutableBufferPointer { buf in
            AudioDSPMath.processChannel(
                samples: buf.baseAddress!,
                frameCount: buf.count,
                stride: 1,
                channelIndex: 0,
                preampGain: 1.0,
                applyEQ: false,
                coeffs: coeffs,
                z1: z1,
                z2: z2,
                delaySamples: 0,
                ringBuffer: nil,
                ringCapacity: 0,
                writeCursor: 0,
                applyCompressor: true,
                compAttackCoeff: attack,
                compReleaseCoeff: release,
                compEnv: compEnv
            )
        }
        // 0.5 is +14 dB above -20 dB threshold; 4:1 ratio attenuates by 10.5 dB -> ~0.149
        #expect(loud.last! < 0.25)
        #expect(loud.last! > 0.10)

        compEnv[0] = 0
        var quiet = [Float](repeating: 0.05, count: 2048)
        quiet.withUnsafeMutableBufferPointer { buf in
            AudioDSPMath.processChannel(
                samples: buf.baseAddress!,
                frameCount: buf.count,
                stride: 1,
                channelIndex: 0,
                preampGain: 1.0,
                applyEQ: false,
                coeffs: coeffs,
                z1: z1,
                z2: z2,
                delaySamples: 0,
                ringBuffer: nil,
                ringCapacity: 0,
                writeCursor: 0,
                applyCompressor: true,
                compAttackCoeff: attack,
                compReleaseCoeff: release,
                compEnv: compEnv
            )
        }
        #expect(abs(quiet.last! - 0.05) < 0.0001)

        // Negative audio delay on AVFoundation preserves delayMs and signals explicitly (never silently clamps to 0)
        let session = PlaybackSession(mpvSearchPaths: ["/nonexistent/libmpv.2.dylib"])
        #expect(session.backendKind == .avFoundation)
        session.setAudioDelayMs(-250)
        #expect(session.audioDSPSettings.delayMs == -250)
        #expect(session.audioDelayWarning?.contains("-250 ms") == true)
        session.setAudioDelayMs(0)
        #expect(session.audioDelayWarning == nil)
    }
}
