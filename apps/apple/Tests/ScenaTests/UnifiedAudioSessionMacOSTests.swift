import CoreAudio
import CoreMedia
import Foundation
import JavaScriptCore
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

private final class MutableOutputDeviceLister: AudioOutputDeviceListing, @unchecked Sendable {
    var devices: [AudioOutputDevice]
    var defaultUID: String?

    init(devices: [AudioOutputDevice], defaultUID: String? = nil) {
        self.devices = devices
        self.defaultUID = defaultUID
    }

    func outputDevices() -> [AudioOutputDevice] { devices }
    func defaultOutputDeviceUID() -> String? { defaultUID }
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
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeAirPlay) == .airPlay)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeBuiltIn) == .builtIn)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeVirtual) == .virtual)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeAggregate) == .virtual)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(kAudioDeviceTransportTypeAutoAggregate) == .virtual)
        #expect(CoreAudioOutputDeviceLister.classifyTransport(0x3F3F_3F3F) == .unknown)
    }

    @Test("AudioRouteMonitor delegates Bluetooth -> Display, serviceRestarted, stale override, preserved DAC, and AirPlay -> builtIn to Rust core")
    @MainActor
    func routeChangeEvaluation() throws {
        var decisions: [ScenaEvaluateRouteChangeResponse] = []
        final class ContextBox: @unchecked Sendable {
            var value: AudioRouteEvaluationContext
            init(_ value: AudioRouteEvaluationContext) { self.value = value }
        }
        let ctxBox = ContextBox(AudioRouteEvaluationContext(
            selectedDeviceUID: "airpods-uid",
            selectedDeviceStillPresent: false,
            isAnyMediaPlaying: true,
            activeWebChannelPlaying: true,
            usingLibmpv: true
        ))
        let monitor = AudioRouteMonitor(
            reader: StaticRouteReader(snapshot: AudioOutputRouteSnapshot(uid: "airpods-uid", transport: .bluetooth)),
            contextProvider: { ctxBox.value },
            onRouteDecision: { decisions.append($0) }
        )

        // Mac Studio AirPods -> Studio Display Speakers when selected device is no longer present
        let btToDisplay = monitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "studio-display-uid", transport: .display),
            eventKind: .defaultChanged
        )
        #expect(btToDisplay.shouldAutoPause)
        #expect(btToDisplay.reason == "selected_device_unavailable")
        #expect(btToDisplay.commands.contains(.autoPauseAll))
        #expect(btToDisplay.commands.contains(.clearStaleDeviceOverride))
        #expect(btToDisplay.commands.contains(.resyncWebAudio))

        // coreaudiod restart recovery
        ctxBox.value.selectedDeviceUID = nil
        ctxBox.value.selectedDeviceStillPresent = nil
        let restart = monitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "studio-display-uid", transport: .display),
            eventKind: .serviceRestarted
        )
        #expect(!restart.shouldAutoPause)
        #expect(restart.commands.contains(.reregisterListeners))
        #expect(restart.commands.contains(.reloadMpvAo))
        #expect(restart.commands.contains(.resyncWebAudio))

        // AirPlay -> BuiltIn with System Default selected MUST auto-pause
        ctxBox.value.activeWebChannelPlaying = false
        _ = monitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "airplay-living-room", transport: .airPlay),
            eventKind: .defaultChanged
        )
        let airPlayToBuiltIn = monitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "builtin-speakers", transport: .builtIn),
            eventKind: .defaultChanged
        )
        #expect(airPlayToBuiltIn.shouldAutoPause)
        #expect(airPlayToBuiltIn.reason == "external_disconnected_to_builtin")
        #expect(airPlayToBuiltIn.commands.contains(.autoPauseAll))

        // Explicit USB DAC stays selected when system default switches to Bluetooth while DAC remains present
        let lister = MutableOutputDeviceLister(devices: [
            AudioOutputDevice(uid: "usb-dac", name: "USB DAC", transport: .usb, isDefault: true),
            AudioOutputDevice(uid: "bt-headphones", name: "Headphones", transport: .bluetooth, isDefault: false)
        ])
        let deviceManager = AudioOutputDeviceManager(lister: lister)
        #expect(deviceManager.selectDevice(uid: "usb-dac"))
        #expect(deviceManager.isDevicePresentLive(uid: "usb-dac"))
        let dacMonitor = AudioRouteMonitor(
            reader: StaticRouteReader(snapshot: AudioOutputRouteSnapshot(uid: "usb-dac", transport: .usb)),
            contextProvider: {
                let selected = deviceManager.selectedDeviceUID
                return AudioRouteEvaluationContext(
                    selectedDeviceUID: selected,
                    selectedDeviceStillPresent: selected.map { deviceManager.isDevicePresentLive(uid: $0) },
                    isAnyMediaPlaying: true,
                    activeWebChannelPlaying: false,
                    usingLibmpv: false
                )
            },
            onRouteDecision: { _ in }
        )
        let keptDAC = dacMonitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "bt-headphones", transport: .bluetooth),
            eventKind: .defaultChanged
        )
        #expect(!keptDAC.shouldAutoPause)
        #expect(keptDAC.reason == "default_device_changed_ignored_explicit_output")
        #expect(!keptDAC.commands.contains(.clearStaleDeviceOverride))

        // Unplugging the selected DAC before cached refresh still detects absence live
        lister.devices = [
            AudioOutputDevice(uid: "bt-headphones", name: "Headphones", transport: .bluetooth, isDefault: true)
        ]
        #expect(!deviceManager.isDevicePresentLive(uid: "usb-dac"))
        let unpluggedDAC = dacMonitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "builtin-speakers", transport: .builtIn),
            eventKind: .defaultChanged
        )
        #expect(unpluggedDAC.shouldAutoPause)
        #expect(unpluggedDAC.commands.contains(.clearStaleDeviceOverride))

        // Verify camelCase JSON wire key for selectedDeviceStillPresent
        let req = ScenaEvaluateRouteChangeRequest(
            selectedDeviceUid: "usb-dac",
            selectedDeviceStillPresent: true,
            eventKind: .defaultChanged
        )
        let encoded = try JSONEncoder().encode(req)
        let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(json["selectedDeviceStillPresent"] as? Bool == true)
        #expect(decisions.count == 4)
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
        pool.pipOrExternalProbe = { _, completion in completion(false) }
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

    @Test("AVFoundationBackend unmuted sync leaves alternate audio tracks untouched and only restores saved IDs after mute")
    func avFoundationSyncAudioTrackEnabledPreservesAlternateTracks() {
        let initial: [(trackID: CMPersistentTrackID, isEnabled: Bool)] = [(1, true), (2, false)]

        // Normal unmuted load/ready/unmute with nothing saved must not enable alternate tracks
        let unmutedLoad = AVFoundationBackend.resolveAudioTrackEnabledUpdates(
            tracks: initial,
            enabled: true,
            savedIDs: nil
        )
        #expect(unmutedLoad.updates.isEmpty)
        #expect(unmutedLoad.nextSavedIDs == nil)

        // Mute saves only currently enabled tracks and disables them
        let muted = AVFoundationBackend.resolveAudioTrackEnabledUpdates(
            tracks: initial,
            enabled: false,
            savedIDs: nil
        )
        #expect(muted.nextSavedIDs == [1])
        #expect(muted.updates == [1: false])

        // Unmute restores saved track 1 while keeping alternate track 2 disabled
        let unmutedAfterMute = AVFoundationBackend.resolveAudioTrackEnabledUpdates(
            tracks: [(1, false), (2, false)],
            enabled: true,
            savedIDs: muted.nextSavedIDs
        )
        #expect(unmutedAfterMute.updates == [1: true])
        #expect(unmutedAfterMute.nextSavedIDs == nil)

        // Muting when all tracks are already disabled saves the first track ID
        let mutedFromDisabled = AVFoundationBackend.resolveAudioTrackEnabledUpdates(
            tracks: [(10, false), (20, false)],
            enabled: false,
            savedIDs: nil
        )
        #expect(mutedFromDisabled.nextSavedIDs == [10])
    }

    @Test("AudioDSPState resets compressor envelope on Late Night enable-state transitions including rapid double-toggle")
    func audioDSPCompressorResetsEnvelopeOnToggle() {
        let lateNight = AudioDSPSettings(volume: 1.0, delayMs: 0, eqEnabled: false, eqPreset: .lateNight)
        let flat = AudioDSPSettings(volume: 1.0, delayMs: 0, eqEnabled: false, eqPreset: .flat)
        let dspState = AudioDSPState(initialSettings: lateNight)
        let rt = dspState.rt

        var loud = [Float](repeating: 0.9, count: 4096)
        loud.withUnsafeMutableBufferPointer { buf in
            AudioDSPMath.processChannel(
                samples: buf.baseAddress!,
                frameCount: buf.count,
                stride: 1,
                channelIndex: 0,
                preampGain: 1.0,
                applyEQ: false,
                coeffs: rt.pointee.coeffsA,
                z1: rt.pointee.z1,
                z2: rt.pointee.z2,
                delaySamples: 0,
                ringBuffer: nil,
                ringCapacity: 0,
                writeCursor: 0,
                applyCompressor: rt.pointee.activeApplyCompressor,
                compAttackCoeff: rt.pointee.activeCompAttackCoeff,
                compReleaseCoeff: rt.pointee.activeCompReleaseCoeff,
                compEnv: rt.pointee.compEnv
            )
        }
        #expect(rt.pointee.compEnv[0] > 0.5)

        // Disable Late Night -> sync clears compEnv
        dspState.applySettings(flat)
        syncAudioDSPRTSnapshot(rt)
        #expect(!rt.pointee.activeApplyCompressor)
        #expect(rt.pointee.compEnv[0] == 0)

        // Re-enable Late Night -> quiet dialogue passes unattenuated
        dspState.applySettings(lateNight)
        syncAudioDSPRTSnapshot(rt)
        #expect(rt.pointee.activeApplyCompressor)
        var quiet = [Float](repeating: 0.05, count: 256)
        quiet.withUnsafeMutableBufferPointer { buf in
            AudioDSPMath.processChannel(
                samples: buf.baseAddress!,
                frameCount: buf.count,
                stride: 1,
                channelIndex: 0,
                preampGain: 1.0,
                applyEQ: false,
                coeffs: rt.pointee.coeffsA,
                z1: rt.pointee.z1,
                z2: rt.pointee.z2,
                delaySamples: 0,
                ringBuffer: nil,
                ringCapacity: 0,
                writeCursor: 0,
                applyCompressor: rt.pointee.activeApplyCompressor,
                compAttackCoeff: rt.pointee.activeCompAttackCoeff,
                compReleaseCoeff: rt.pointee.activeCompReleaseCoeff,
                compEnv: rt.pointee.compEnv
            )
        }
        #expect(abs(quiet[0] - 0.05) < 0.0001)

        // Rapid ON -> OFF -> ON between render callbacks still zeroes stale envelope
        rt.pointee.compEnv[0] = 0.73
        dspState.applySettings(flat)
        dspState.applySettings(lateNight)
        syncAudioDSPRTSnapshot(rt)
        #expect(rt.pointee.compEnv[0] == 0)
    }

    @Test("WebChannel subframe deduplication replaces detached frames, keeps simultaneous embeds distinct, and enforces mute on idle iframes")
    @MainActor
    func webChannelSubframeDeduplicationAndMuteEnforcement() {
        #expect(WebChannelSessionPool.mediaBridgeUserScript.contains("frameToken: scenaFrameToken"))

        var entries: [KnownSubframeEntry<String>] = []
        // Simultaneous same-URL/same-origin embeds with distinct frame tokens stay distinct
        #expect(WebChannelSessionPool.upsertKnownSubframe(
            KnownSubframeEntry(token: "tok-a", urlKey: "https://player.example/embed", originKey: "https://player.example:443", frameInfo: "frameA1"),
            into: &entries
        ))
        #expect(WebChannelSessionPool.upsertKnownSubframe(
            KnownSubframeEntry(token: "tok-b", urlKey: "https://player.example/embed", originKey: "https://player.example:443", frameInfo: "frameB1"),
            into: &entries
        ))
        #expect(entries.map(\.frameInfo) == ["frameA1", "frameB1"])

        // Same token refreshes WKFrameInfo in place and moves it to the end
        #expect(!WebChannelSessionPool.upsertKnownSubframe(
            KnownSubframeEntry(token: "tok-a", urlKey: "https://player.example/embed", originKey: "https://player.example:443", frameInfo: "frameA2"),
            into: &entries
        ))
        #expect(entries.map(\.frameInfo) == ["frameB1", "frameA2"])

        // Token-less replacement evicts detached frame instead of discarding replacement
        var legacyEntries: [KnownSubframeEntry<String>] = []
        #expect(WebChannelSessionPool.upsertKnownSubframe(
            KnownSubframeEntry(token: nil, urlKey: "https://player.example/embed", originKey: "https://player.example:443", frameInfo: "detached"),
            into: &legacyEntries
        ))
        #expect(WebChannelSessionPool.upsertKnownSubframe(
            KnownSubframeEntry(token: nil, urlKey: "https://player.example/embed", originKey: "https://player.example:443", frameInfo: "replacement"),
            into: &legacyEntries
        ))
        #expect(legacyEntries.map(\.frameInfo) == ["replacement"])

        // Cap-16 retains newest active frames
        for i in 0..<20 {
            WebChannelSessionPool.upsertKnownSubframe(
                KnownSubframeEntry(token: "tok-\(i)", urlKey: "https://player.example/\(i)", originKey: "https://player.example:443", frameInfo: "f\(i)"),
                into: &entries,
                maxCount: 16
            )
        }
        #expect(entries.count == 16)
        #expect(entries.last?.frameInfo == "f19")

        // Immediate mute policy for idle cross-origin iframes on muted channels
        #expect(WebChannelSessionPool.shouldImmediatelyMuteSubframe(
            channelIsMuted: true, isNewOrReplaced: true, isPlaying: true, audibleField: nil, anyUnmutedField: nil
        ))
        #expect(WebChannelSessionPool.shouldImmediatelyMuteSubframe(
            channelIsMuted: true, isNewOrReplaced: false, isPlaying: true, audibleField: true, anyUnmutedField: nil
        ))
        #expect(WebChannelSessionPool.shouldImmediatelyMuteSubframe(
            channelIsMuted: true, isNewOrReplaced: false, isPlaying: false, audibleField: nil, anyUnmutedField: true
        ))
        #expect(!WebChannelSessionPool.shouldImmediatelyMuteSubframe(
            channelIsMuted: true, isNewOrReplaced: false, isPlaying: false, audibleField: nil, anyUnmutedField: false
        ))
        #expect(!WebChannelSessionPool.shouldImmediatelyMuteSubframe(
            channelIsMuted: false, isNewOrReplaced: true, isPlaying: true, audibleField: true, anyUnmutedField: true
        ))
    }

    @Test("WebChannel deactivation protects uncached/paused PiP, ignores stale probes, and falls back safely on core failure")
    @MainActor
    func webChannelDeactivationProtectsPiPAndFallsBackOnCoreError() {
        let js = WebChannelSessionPool.hasActivePiPOrExternalJS
        #expect(js.contains("hasActivePiPOrExternalPlayback"))
        #expect(js.contains("pictureInPictureElement"))
        #expect(js.contains("webkitPresentationMode"))
        #expect(js.contains("webkitCurrentPlaybackTargetIsWireless"))

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-uas-pip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = WebChannelPreferencesStore(fileURL: tmp.appendingPathComponent("web-channels.json"))
        let pool = WebChannelSessionPool(preferencesStore: store, observeSystemLifecycle: false)
        let videoDesc = WebChannelCatalog.netflix
        let audioDesc = WebChannelDescriptor(
            id: "com.scenaplayer.plugin.spotify",
            name: "Spotify",
            homeURL: "https://open.spotify.com/",
            allowedHosts: ["spotify.com"]
        )
        let vw = pool.webView(for: videoDesc); vw.stopLoading()
        let aw = pool.webView(for: audioDesc); aw.stopLoading()
        defer { pool.releaseAllSessions() }

        // 1. Playing video in PiP before 16ms debounce notification reached Swift must NOT pause or suspend
        pool.pipOrExternalProbe = { _, completion in completion(true) }
        pool.markChannelActive(videoDesc.id)
        pool.setPlayingChannelIDs([videoDesc.id])
        pool.markChannelInactive(videoDesc.id)
        #expect(pool.pipOrExternalPlaybackChannelIDs.contains(videoDesc.id))
        #expect(pool.playingChannelIDs.contains(videoDesc.id))
        #expect(!pool.suspendedChannelIDs.contains(videoDesc.id))

        // 2. Paused video in PiP (cached exemption cleared on pause) must stay unsuspended without faking playing
        pool.setPlayingChannelIDs([])
        pool.markChannelActive(videoDesc.id)
        pool.markChannelInactive(videoDesc.id)
        #expect(pool.pipOrExternalPlaybackChannelIDs.contains(videoDesc.id))
        #expect(!pool.playingChannelIDs.contains(videoDesc.id))
        #expect(!pool.suspendedChannelIDs.contains(videoDesc.id))

        // 3. Stale probe returning after channel reactivation must be discarded
        pool.setPlayingChannelIDs([])
        var pendingCompletion: (@MainActor (Bool) -> Void)?
        pool.pipOrExternalProbe = { _, completion in pendingCompletion = completion }
        pool.markChannelActive(videoDesc.id)
        pool.markChannelInactive(videoDesc.id)
        pool.markChannelActive(videoDesc.id)
        pendingCompletion?(false)
        #expect(!pool.suspendedChannelIDs.contains(videoDesc.id))

        // 4. Core transition throwing (e.g. older dylib returning unknownOp) falls back to pausing & suspending video
        pool.setPiPOrExternalPlaybackForTesting(false, for: videoDesc.id)
        pool.pipOrExternalProbe = { _, completion in completion(false) }
        pool.audioSessionTransitionDispatcher = { _ in throw ScenaCoreError(code: "unknownOp", message: "unsupported") }
        pool.markChannelActive(videoDesc.id)
        pool.setPlayingChannelIDs([videoDesc.id])
        pool.markChannelInactive(videoDesc.id)
        #expect(!pool.playingChannelIDs.contains(videoDesc.id))
        #expect(pool.suspendedChannelIDs.contains(videoDesc.id))

        // Audio channel stays unaffected by core failure fallback on deactivation
        pool.markChannelActive(audioDesc.id)
        pool.setPlayingChannelIDs([audioDesc.id])
        pool.markChannelInactive(audioDesc.id)
        #expect(pool.playingChannelIDs.contains(audioDesc.id))
        #expect(!pool.suspendedChannelIDs.contains(audioDesc.id))

        // Explicit empty commands from core MUST NOT trigger fallback suspension
        pool.suspendedChannelIDs.removeAll()
        pool.setPiPOrExternalPlaybackForTesting(false, for: videoDesc.id)
        pool.audioSessionTransitionDispatcher = { req in
            ScenaAudioSessionTransitionResponse(state: req.state, commands: [])
        }
        pool.markChannelActive(videoDesc.id)
        pool.setPlayingChannelIDs([videoDesc.id])
        pool.markChannelInactive(videoDesc.id)
        #expect(!pool.suspendedChannelIDs.contains(videoDesc.id))
    }

    @Test("A1: AudioSessionDriver snapshots playing WebChannels before autoPauseAll and skips muted channels on resyncWebAudio")
    @MainActor
    func a1AutoPauseFollowedByResyncWebAudio() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-uas-a1-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suite = "scena.uas.a1.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let app = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        defer { app.shutdown() }
        app.autoPauseOnOutputDisconnect = true

        let unmutedDesc = WebChannelCatalog.netflix
        let mutedDesc = WebChannelDescriptor(
            id: "com.scenaplayer.plugin.spotify",
            name: "Spotify",
            homeURL: "https://open.spotify.com/",
            allowedHosts: ["spotify.com"]
        )
        let unmutedWV = app.webChannelPool.webView(for: unmutedDesc)
        unmutedWV.stopLoading()
        let mutedWV = app.webChannelPool.webView(for: mutedDesc)
        mutedWV.stopLoading()
        let idByWebView: [ObjectIdentifier: String] = [
            ObjectIdentifier(unmutedWV): unmutedDesc.id,
            ObjectIdentifier(mutedWV): mutedDesc.id
        ]
        var evaluated: [(String, String)] = []
        app.webChannelPool.mediaJSEvaluator = { webView, script, _ in
            evaluated.append((idByWebView[ObjectIdentifier(webView)] ?? "unknown", script))
        }

        app.webChannelPool.setChannelMuted(true, for: mutedDesc.id)
        app.webChannelPool.setPlayingChannelIDs([unmutedDesc.id, mutedDesc.id])
        evaluated.removeAll()

        let driver = AudioSessionDriver(model: app)
        driver.execute(
            routeCommands: [.autoPauseAll, .resyncWebAudio],
            reason: "bluetooth_disconnected_to_other"
        )

        #expect(app.webChannelPool.playingChannelIDs.isEmpty)
        let unmutedScripts = evaluated.filter { $0.0 == unmutedDesc.id }.map(\.1)
        let mutedScripts = evaluated.filter { $0.0 == mutedDesc.id }.map(\.1)
        #expect(unmutedScripts.contains { $0.contains("resyncVolume()") })
        #expect(unmutedScripts.contains { $0.contains("resumeAudioContexts()") })
        #expect(!mutedScripts.contains { $0.contains("resyncVolume()") })
        #expect(!mutedScripts.contains { $0.contains("resumeAudioContexts()") })
    }

    @Test("A2: Audible Wall pauses on default-route disconnect without clearing Cinema override, and serviceRestarted evaluates route delta")
    @MainActor
    func a2WallWithCinemaOverrideAndServiceRestartRouteChange() {
        final class ContextBox: @unchecked Sendable {
            var value: AudioRouteEvaluationContext
            init(_ value: AudioRouteEvaluationContext) { self.value = value }
        }

        // 1. Wall playing audibly on system default while Cinema keeps an explicit connected USB DAC override
        let ctxBox = ContextBox(AudioRouteEvaluationContext(
            selectedDeviceUID: "usb-dac",
            selectedDeviceStillPresent: true,
            isAnyMediaPlaying: true,
            activeWebChannelPlaying: false,
            wallAudiblePlaying: true,
            usingLibmpv: false
        ))
        let wallMonitor = AudioRouteMonitor(
            reader: StaticRouteReader(snapshot: AudioOutputRouteSnapshot(uid: "airpods-uid", transport: .bluetooth)),
            contextProvider: { ctxBox.value },
            onRouteDecision: { _ in }
        )
        let btDisconnectForWall = wallMonitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "builtin-speakers", transport: .builtIn),
            eventKind: .defaultChanged
        )
        #expect(btDisconnectForWall.shouldAutoPause)
        #expect(btDisconnectForWall.commands == [.autoPauseAll])
        #expect(!btDisconnectForWall.commands.contains(.clearStaleDeviceOverride))

        // Verify AudioSessionDriver does not clear Cinema's persisted explicit output override
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-uas-a2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suite = "scena.uas.a2.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        defer { app.shutdown() }
        defaults.set("usb-dac", forKey: AppModel.audioOutputDeviceUIDDefaultsKey)
        AudioSessionDriver(model: app).execute(routeCommands: btDisconnectForWall.commands, reason: btDisconnectForWall.reason)
        #expect(defaults.string(forKey: AppModel.audioOutputDeviceUIDDefaultsKey) == "usb-dac")

        // When Wall is muted/inactive, explicit Cinema override still ignores system default switch
        ctxBox.value.wallAudiblePlaying = false
        let ignored = wallMonitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "studio-display", transport: .display),
            eventKind: .defaultChanged
        )
        #expect(!ignored.shouldAutoPause)
        #expect(ignored.reason == "default_device_changed_ignored_explicit_output")
        #expect(ignored.commands == [.noop])

        // 2. serviceRestarted with simultaneous Bluetooth -> builtIn transition evaluates defaultChanged before updating baseline
        let restartCtx = ContextBox(AudioRouteEvaluationContext(
            selectedDeviceUID: nil,
            selectedDeviceStillPresent: nil,
            isAnyMediaPlaying: true,
            activeWebChannelPlaying: true,
            wallAudiblePlaying: false,
            usingLibmpv: true
        ))
        let restartMonitor = AudioRouteMonitor(
            reader: StaticRouteReader(snapshot: AudioOutputRouteSnapshot(uid: "airpods-uid", transport: .bluetooth)),
            contextProvider: { restartCtx.value },
            onRouteDecision: { _ in }
        )
        let restartWithDelta = restartMonitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "builtin-speakers", transport: .builtIn),
            eventKind: .serviceRestarted
        )
        #expect(restartWithDelta.shouldAutoPause)
        #expect(restartWithDelta.commands.contains(.autoPauseAll))
        #expect(restartWithDelta.commands.contains(.reregisterListeners))
        #expect(restartWithDelta.commands.contains(.reloadMpvAo))
        #expect(restartWithDelta.commands.contains(.resyncWebAudio))

        // Baseline advanced after evaluation, so subsequent defaultChanged is no_route_change
        let afterRestart = restartMonitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "builtin-speakers", transport: .builtIn),
            eventKind: .defaultChanged
        )
        #expect(!afterRestart.shouldAutoPause)
        #expect(afterRestart.reason == "no_route_change")

        // Identical route on serviceRestarted does not auto-pause
        let steadyRestart = restartMonitor.evaluateRouteChange(
            nextRoute: AudioOutputRouteSnapshot(uid: "builtin-speakers", transport: .builtIn),
            eventKind: .serviceRestarted
        )
        #expect(!steadyRestart.shouldAutoPause)
        #expect(steadyRestart.reason == "audio_service_restarted")
        #expect(!steadyRestart.commands.contains(.autoPauseAll))
        #expect(steadyRestart.commands.contains(.reregisterListeners))
    }

    @Test("A3: Negative-delay handoff preserves frame-step pause and tracks, and negative delay opens libmpv directly")
    @MainActor
    func a3NegativeDelayHandoffAndDirectOpen() {
        let mp4URL = URL(fileURLWithPath: "/tmp/scena-uas-a3.mp4")

        // #06: Frame-step-paused playback (isPlaying=false, lastRequestedAutoPlay=true, first frame rendered) stays paused
        #expect(!PlaybackSession.shouldAutoPlayOnHandoff(isPlaying: false, lastRequestedAutoPlay: true, hasRenderedFirstVideoFrame: true))
        #expect(PlaybackSession.shouldAutoPlayOnHandoff(isPlaying: false, lastRequestedAutoPlay: true, hasRenderedFirstVideoFrame: false))
        #expect(PlaybackSession.shouldAutoPlayOnHandoff(isPlaying: true, lastRequestedAutoPlay: false, hasRenderedFirstVideoFrame: true))

        let pausedSession = PlaybackSession(mpvSearchPaths: ["/nonexistent/libmpv.2.dylib"])
        pausedSession.isMPVAvailableOverride = true
        pausedSession.open(url: mp4URL, autoPlay: true)
        pausedSession.markFirstVideoFrameRendered()
        pausedSession.isPlaying = false
        var observedHandoffAutoPlay: Bool?
        pausedSession.mpvHandoffObserverForTesting = { observedHandoffAutoPlay = $0 }
        #expect(pausedSession.handoffToLibMPV())
        #expect(pausedSession.backendKind == .libmpv)
        #expect(observedHandoffAutoPlay == false)

        // #05: Audio track + embedded subtitle survive handoff; incompatible AVF IDs are cleared immediately
        let trackSession = PlaybackSession(mpvSearchPaths: ["/nonexistent/libmpv.2.dylib"])
        trackSession.isMPVAvailableOverride = true
        trackSession.open(url: mp4URL, autoPlay: false)
        trackSession.audioTracks = [
            AudioTrackOption(id: "0:en:English", displayName: "English", languageCode: "en", isSelected: false),
            AudioTrackOption(id: "1:ja:Japanese", displayName: "Japanese", languageCode: "ja", isSelected: true)
        ]
        trackSession.embeddedSubtitles = [
            EmbeddedSubtitleOption(id: "0:en:English", displayName: "English", languageCode: "en", isDefault: true, isForced: false),
            EmbeddedSubtitleOption(id: "1:zh-Hans:Chinese", displayName: "Chinese", languageCode: "zh-hans", isDefault: false, isForced: false)
        ]
        trackSession.subtitleSelection = .embedded("1:zh-Hans:Chinese")
        trackSession.lastActiveSubtitleSelection = .embedded("1:zh-Hans:Chinese")
        trackSession.secondarySubtitleSelection = .embedded("0:en:English")
        trackSession.userDidSelectSubtitle = true
        var restoredAudioID: String?
        trackSession.audioTrackRestoreObserverForTesting = { restoredAudioID = $0 }

        #expect(trackSession.handoffToLibMPV())
        #expect(trackSession.subtitleSelection == .off)
        #expect(trackSession.lastActiveSubtitleSelection == nil)
        #expect(trackSession.secondarySubtitleSelection == .off)

        trackSession.engineDidUpdateTrackOptions(
            audio: [
                AudioTrackOption(id: "1", displayName: "Japanese", languageCode: "ja", isSelected: false),
                AudioTrackOption(id: "2", displayName: "English", languageCode: "en", isSelected: true)
            ],
            embeddedSubtitles: [
                EmbeddedSubtitleOption(id: "1", displayName: "English", languageCode: "en", isDefault: true, isForced: false),
                EmbeddedSubtitleOption(id: "2", displayName: "Chinese", languageCode: "zh-hans", isDefault: false, isForced: false)
            ],
            activeEmbeddedSubtitleID: "1"
        )
        #expect(restoredAudioID == "1")
        #expect(trackSession.subtitleSelection == .embedded("2"))
        #expect(trackSession.userDidSelectSubtitle)

        // Non-matching libmpv subtitle list leaves subtitleSelection .off instead of keeping stale AVF ID
        let unmatchedSession = PlaybackSession(mpvSearchPaths: ["/nonexistent/libmpv.2.dylib"])
        unmatchedSession.isMPVAvailableOverride = true
        unmatchedSession.open(url: mp4URL, autoPlay: false)
        unmatchedSession.embeddedSubtitles = [
            EmbeddedSubtitleOption(id: "0:fr:French", displayName: "French", languageCode: "fr", isDefault: false, isForced: false)
        ]
        unmatchedSession.subtitleSelection = .embedded("0:fr:French")
        unmatchedSession.userDidSelectSubtitle = true
        #expect(unmatchedSession.handoffToLibMPV())
        #expect(unmatchedSession.subtitleSelection == .off)
        unmatchedSession.engineDidUpdateTrackOptions(
            audio: [],
            embeddedSubtitles: [],
            activeEmbeddedSubtitleID: nil
        )
        #expect(unmatchedSession.subtitleSelection == .off)

        // #07: Opening MP4 with saved negative delay chooses libmpv directly when available
        let negDelayDSP = AudioDSPSettings(volume: 0.85, delayMs: -250)
        let directMPV = PlaybackSession(initialAudioDSP: negDelayDSP, mpvSearchPaths: ["/nonexistent/libmpv.2.dylib"])
        directMPV.isMPVAvailableOverride = true
        directMPV.open(url: mp4URL, autoPlay: false)
        #expect(directMPV.backendKind == .libmpv)
        #expect(directMPV.audioDelayWarning == nil)

        let fallbackAVF = PlaybackSession(initialAudioDSP: negDelayDSP, mpvSearchPaths: ["/nonexistent/libmpv.2.dylib"])
        fallbackAVF.isMPVAvailableOverride = false
        fallbackAVF.open(url: mp4URL, autoPlay: false)
        #expect(fallbackAVF.backendKind == .avFoundation)
        #expect(fallbackAVF.audioDelayWarning?.contains("-250 ms") == true)
    }

    @Test("A4: New unmuted subframe unmutes on first play and resyncVolume nudges at 1% volume in both fallback and bridge JS")
    @MainActor
    func a4SubframeUnmuteAndOnePercentVolumeResync() throws {
        // #11: Unmute action only for new/replaced playing subframes when channel is unmuted
        #expect(WebChannelSessionPool.shouldImmediatelyUnmuteSubframe(channelIsMuted: false, isNewOrReplaced: true, isPlaying: true))
        #expect(!WebChannelSessionPool.shouldImmediatelyUnmuteSubframe(channelIsMuted: true, isNewOrReplaced: true, isPlaying: true))
        #expect(!WebChannelSessionPool.shouldImmediatelyUnmuteSubframe(channelIsMuted: false, isNewOrReplaced: false, isPlaying: true))
        #expect(!WebChannelSessionPool.shouldImmediatelyUnmuteSubframe(channelIsMuted: false, isNewOrReplaced: true, isPlaying: false))

        // #14: Execute real fallback resyncVolumeJS and installed bridge resyncVolume() in JavaScriptCore
        let fallbackCtx = try #require(JSContext())
        fallbackCtx.evaluateScript("""
        var writes = [];
        var el = { muted: false, _v: 0.01, get volume() { return this._v; }, set volume(x) { writes.push(Number(x.toFixed(4))); this._v = x; } };
        var window = {};
        var document = { querySelectorAll: function() { return [el]; } };
        """)
        fallbackCtx.evaluateScript(WebChannelSessionPool.resyncVolumeJS)
        #expect((fallbackCtx.evaluateScript("writes").toArray() as? [Double]) == [0.011, 0.01])

        fallbackCtx.evaluateScript("writes = []; el._v = 0.5;")
        fallbackCtx.evaluateScript(WebChannelSessionPool.resyncVolumeJS)
        #expect((fallbackCtx.evaluateScript("writes").toArray() as? [Double]) == [0.499, 0.5])

        fallbackCtx.evaluateScript("writes = []; el._v = 0.0;")
        fallbackCtx.evaluateScript(WebChannelSessionPool.resyncVolumeJS)
        #expect((fallbackCtx.evaluateScript("writes").toArray() as? [Double]) == [])

        let bridgeCtx = try #require(JSContext())
        bridgeCtx.evaluateScript("""
        var writes = [];
        var el = { tagName: 'VIDEO', muted: false, paused: false, ended: false, _v: 0.01, get volume() { return this._v; }, set volume(x) { writes.push(Number(x.toFixed(4))); this._v = x; } };
        var window = { __scenaInitialMuted: false, __scenaResyncingVolume: false, addEventListener: function() {}, self: null, top: null };
        window.self = window; window.top = window;
        var document = { querySelectorAll: function(sel) { return sel.indexOf('iframe') >= 0 ? [] : [el]; }, addEventListener: function() {} };
        var navigator = {};
        var HTMLMediaElement = function() {}; HTMLMediaElement.prototype = { play: function() {}, pause: function() {} };
        """)
        bridgeCtx.evaluateScript(WebChannelSessionPool.mediaBridgeUserScript)
        bridgeCtx.evaluateScript("window.__scenaMedia.resyncVolume();")
        #expect((bridgeCtx.evaluateScript("writes").toArray() as? [Double]) == [0.011, 0.01])

        bridgeCtx.evaluateScript("writes = []; el._v = 0.5; window.__scenaMedia.resyncVolume();")
        #expect((bridgeCtx.evaluateScript("writes").toArray() as? [Double]) == [0.499, 0.5])
    }
}
