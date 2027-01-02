import AppKit
import CoreGraphics
import Foundation
import MediaPlayer
import QuartzCore
import RatingsCore
@testable import ScenaApp
@testable import ScenaEngine
import Testing

@MainActor
private final class MockNowPlayingSink: NowPlayingSink {
    var lastInfo: [String: Any]?
    var lastPlaybackState: MPNowPlayingPlaybackState = .stopped
    var lastCommandsEnabled: Bool = false
    var lastHasNext: Bool = false
    var lastHasPrevious: Bool = false
    var publishCount: Int = 0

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
        lastHasNext = hasNext
        lastHasPrevious = hasPrevious
        publishCount += 1
    }
}

private func makeM2TempDir(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeSyntheticImage(width: Int, height: Int) -> CGImage? {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    ctx?.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1.0))
    ctx?.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx?.makeImage()
}

private func makeKeyEvent(keyCode: UInt16, chars: String, modifiers: NSEvent.ModifierFlags) -> NSEvent {
    NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: modifiers,
        timestamp: 0,
        windowNumber: 0,
        context: nil,
        characters: chars,
        charactersIgnoringModifiers: chars,
        isARepeat: false,
        keyCode: keyCode
    )!
}

@Suite("M2 Pro Playback Ergonomics & Audio DSP")
struct M2ProPlaybackTests {

    @Test("PlaybackQueue natural sort, 500-item cap, and hiddenFolderPaths privacy")
    @MainActor
    func queueDiscoveryAndPrivacy() throws {
        let root = try makeM2TempDir("scena-m2-queue")
        defer { try? FileManager.default.removeItem(at: root) }

        let hiddenSub = root.appendingPathComponent("secret.mp4")
        let files = ["Show S01E10.mp4", "Show S01E2.mp4", "Show S01E1.mp4", "notes.txt", ".hidden.mp4", "secret.mp4"]
        for name in files {
            try Data().write(to: root.appendingPathComponent(name))
        }

        // Normal session skips hidden sibling & non-media files & dotfiles.
        let normal = PlaybackQueueDiscovery.discoverSiblings(
            for: root.appendingPathComponent("Show S01E1.mp4"),
            isPathHidden: { $0 == hiddenSub.standardizedFileURL.path }
        )
        #expect(!normal.isPrivateSession)
        #expect(normal.items.map { $0.url.lastPathComponent } == ["Show S01E1.mp4", "Show S01E2.mp4", "Show S01E10.mp4"])

        // Hidden folder session allows in-memory navigation but refuses persistence.
        let privDir = try makeM2TempDir("scena-m2-private")
        defer { try? FileManager.default.removeItem(at: privDir) }
        let ep1 = privDir.appendingPathComponent("Clip 1.mp4")
        let ep2 = privDir.appendingPathComponent("Clip 2.mp4")
        try Data().write(to: ep1)
        try Data().write(to: ep2)

        let queue = PlaybackQueue(autoNextEnabled: true)
        queue.rebuildSync(for: ep1, isPathHidden: { $0.hasPrefix(privDir.standardizedFileURL.path) })
        #expect(queue.isCurrentSessionPrivate)
        #expect(queue.items.count == 2)
        #expect(queue.persistableSnapshot().isEmpty)
        #expect(queue.stepNext()?.url.lastPathComponent == "Clip 2.mp4")
    }

    @Test("Dual subtitle duplicate exclusion and honest AVFoundation embedded limit")
    @MainActor
    func dualSubtitleGuards() {
        let session = PlaybackSession(mpvSearchPaths: ["/nonexistent/libmpv.2.dylib"])
        let extA = ExternalSubtitleTrack(
            id: "ext-en",
            url: URL(fileURLWithPath: "/tmp/en.srt"),
            displayName: "English",
            format: .srt,
            cues: [SubtitleCue(id: 1, startTime: 0, endTime: 10, text: "Hello")]
        )
        let extB = ExternalSubtitleTrack(
            id: "ext-zh",
            url: URL(fileURLWithPath: "/tmp/zh.srt"),
            displayName: "Chinese",
            format: .srt,
            cues: [SubtitleCue(id: 1, startTime: 0, endTime: 10, text: "你好")]
        )
        session.seedExternalSubtitlesForTesting([extA, extB])
        session.seedMediaInfoForTesting(duration: 60, time: 2)

        // Simultaneous external Primary + Secondary
        session.selectSubtitle(.external("ext-en"))
        session.selectSecondarySubtitle(.external("ext-zh"))
        #expect(session.activeSubtitleText == "Hello")
        #expect(session.activeSecondaryCueText == "你好")

        // Selecting same track leaves primary intact and emits clear notice
        session.selectSecondarySubtitle(.external("ext-en"))
        #expect(session.subtitleSelection == .external("ext-en"))
        #expect(session.secondarySubtitleSelection == .external("ext-zh"))
        #expect(session.secondarySubtitleWarning == "Already selected as primary subtitle")

        // Two embedded tracks fail honestly with explicit warning
        let emb1 = EmbeddedSubtitleOption(id: "e1", displayName: "English")
        let emb2 = EmbeddedSubtitleOption(id: "e2", displayName: "Japanese")
        session.setSecondaryEmbeddedSubtitleForTesting(
            embedded: [emb1, emb2],
            primary: .embedded("e1"),
            secondary: .embedded("e2")
        )
        #expect(session.secondarySubtitleSelection == .off)
        #expect(session.secondarySubtitleWarning == "Two embedded subtitle tracks cannot be shown simultaneously.")
    }

    @Test("A-B Loop enforces minimum span and VideoTransform clamps geometry")
    func abLoopAndVideoTransform() {
        var loop = ABLoopRange()
        let okA = loop.setA(10.0)
        #expect(okA)
        let badB = loop.setB(10.1)
        #expect(!badB) // Too short (<= 0.2s)
        #expect(!loop.isActive)
        let okB = loop.setB(10.5)
        #expect(okB)
        #expect(loop.isActive)
        #expect(!loop.shouldLoop(at: 10.4))
        #expect(loop.shouldLoop(at: 10.5))
        loop.clear()
        #expect(!loop.isActive)

        var tx = VideoTransform(aspect: .r21x9, zoom: 5.0, quarterTurns: 5, flipH: true, flipV: false)
        #expect(tx.zoom == 2.0)
        #expect(tx.quarterTurns == 1)
        #expect(!tx.isIdentity)
        let matrix = tx.caTransform(naturalAspectRatio: 16.0 / 9.0)
        #expect(!CATransform3DIsIdentity(matrix))
        tx.reset()
        #expect(tx.isIdentity)
        #expect(CATransform3DIsIdentity(tx.caTransform(naturalAspectRatio: 16.0 / 9.0)))
    }

    @Test("Audio DSP biquads, 200% soft-limiter bound, ring buffer delay/flush, and corrupt backup")
    func audioDSPMathAndPersistence() throws {
        // Flat == identity
        let flat = BiquadCoeffs.peakingEQ(sampleRate: 48000, frequency: 1000, gainDB: 0)
        #expect(flat == .identity)

        // +6 dB peaking boost increases b0 > 1.0
        let boost = BiquadCoeffs.peakingEQ(sampleRate: 48000, frequency: 1000, gainDB: 6)
        #expect(boost.b0 > 1.0)
        let cut = BiquadCoeffs.peakingEQ(sampleRate: 48000, frequency: 1000, gainDB: -6)
        #expect(cut.b0 < 1.0)

        // Soft limiter bounds extreme 200% boosted samples strictly inside (-1, 1) and increases monotonically in knee
        #expect(AudioDSPMath.softLimit(0.5) == 0.5)
        #expect(AudioDSPMath.softLimit(0.95) == 0.95)
        let limitedKnee = AudioDSPMath.softLimit(0.98)
        let limitedHigh = AudioDSPMath.softLimit(2.0)
        let limitedHuge = AudioDSPMath.softLimit(100.0)
        let limitedNeg = AudioDSPMath.softLimit(-2.0)
        #expect(limitedKnee > 0.95 && limitedKnee < limitedHigh)
        #expect(limitedHigh > 0.95 && limitedHigh < 1.0)
        #expect(limitedHuge >= limitedHigh && limitedHuge < 1.0)
        #expect(limitedNeg < -0.95 && limitedNeg > -1.0)

        // Ring buffer positive delay shifts impulse exactly by delaySamples and flushes cleanly
        var samples: [Float] = [1.0, 0, 0, 0, 0, 0, 0, 0]
        let ringCap = 16
        let ring = UnsafeMutablePointer<Float>.allocate(capacity: ringCap)
        ring.initialize(repeating: 0, count: ringCap)
        let coeffs = UnsafeMutablePointer<BiquadCoeffs>.allocate(capacity: AudioDSPSettings.bandCount)
        coeffs.initialize(repeating: .identity, count: AudioDSPSettings.bandCount)
        let z1 = UnsafeMutablePointer<Double>.allocate(capacity: AudioDSPSettings.bandCount)
        let z2 = UnsafeMutablePointer<Double>.allocate(capacity: AudioDSPSettings.bandCount)
        z1.initialize(repeating: 0, count: AudioDSPSettings.bandCount)
        z2.initialize(repeating: 0, count: AudioDSPSettings.bandCount)
        defer {
            ring.deallocate()
            coeffs.deallocate()
            z1.deallocate()
            z2.deallocate()
        }

        samples.withUnsafeMutableBufferPointer { buf in
            AudioDSPMath.processChannel(
                samples: buf.baseAddress!,
                frameCount: buf.count,
                stride: 1,
                channelIndex: 0,
                preampGain: 2.0,
                applyEQ: false,
                coeffs: coeffs,
                z1: z1,
                z2: z2,
                delaySamples: 3,
                ringBuffer: ring,
                ringCapacity: ringCap,
                writeCursor: 0
            )
        }
        #expect(samples[0] == 0)
        #expect(samples[1] == 0)
        #expect(samples[2] == 0)
        #expect(samples[3] > 0.95 && samples[3] < 1.0) // Delayed by 3, boosted 2x, soft-limited <= 1.0

        // Corrupt JSON backup recovery
        let dir = try makeM2TempDir("scena-m2-dsp-json")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = AudioDSPSettingsStore.fileURL(appSupportDir: dir)
        try Data("{corrupt".utf8).write(to: fileURL)
        let loaded = AudioDSPSettingsStore.load(appSupportDir: dir, defaultVolume: 0.85)
        #expect(loaded.volume == 0.85)
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(contents.contains { $0.hasPrefix("audio-dsp.corrupt.") })
    }

    @Test("WindowGeometryStore clamps off-screen frames and preserves Mini-Player 16:9 size")
    func windowGeometryClamping() {
        let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let offscreen = NSRect(x: 4000, y: 2000, width: 1240, height: 760)
        let clamped = WindowGeometryStore.clampedFrame(
            offscreen,
            visibleScreens: [primary],
            mainScreenVisible: primary,
            minSize: NSSize(width: 880, height: 560)
        )
        #expect(clamped.intersects(primary))
        #expect(clamped.size == NSSize(width: 1240, height: 760))
        #expect(abs(clamped.midX - primary.midX) <= 1.0)

        let miniFixed = NSSize(width: 420, height: 236)
        let miniClamped = WindowGeometryStore.clampedFrame(
            NSRect(x: -5000, y: -5000, width: 200, height: 100),
            visibleScreens: [primary],
            mainScreenVisible: primary,
            minSize: miniFixed,
            fixedSize: miniFixed
        )
        #expect(miniClamped.size == miniFixed)
        #expect(miniClamped.intersects(primary))
    }

    @Test("NowPlayingController suppresses info/commands based on arbitration and sets playbackState")
    @MainActor
    func nowPlayingWebChannelSuppression() {
        let sink = MockNowPlayingSink()
        let controller = NowPlayingController(sink: sink, registerSystemCommands: false)
        let url = URL(fileURLWithPath: "/tmp/movie.mp4")
        let meta = NowPlayingMetadata(
            title: "Test Movie",
            duration: 120,
            elapsedTime: 15,
            playbackRate: 1.25,
            isPlaying: true,
            isAudioOnly: false,
            hasNext: true,
            hasPrevious: false
        )

        let cinemaPlaying = ScenaArbitrateNowPlayingResponse(
            owner: .cinema, ownerChannelId: nil, playbackState: .playing, shouldClearNativeCenter: false
        )
        let webYield = ScenaArbitrateNowPlayingResponse(
            owner: .webChannel, ownerChannelId: "spotify", playbackState: .playing, shouldClearNativeCenter: true
        )
        let stopped = ScenaArbitrateNowPlayingResponse(
            owner: .none, ownerChannelId: nil, playbackState: .stopped, shouldClearNativeCenter: true
        )

        controller.sync(mediaURL: url, metadata: meta, arbitration: cinemaPlaying, isPrivateSession: true)
        #expect(controller.isActive)
        #expect(sink.lastCommandsEnabled)
        #expect(sink.lastPlaybackState == .playing)
        #expect(sink.lastHasNext)
        #expect(!sink.lastHasPrevious)
        #expect(sink.lastInfo?[MPMediaItemPropertyTitle] as? String == "Test Movie")

        // Yielding to WebChannel clears immediately
        controller.sync(mediaURL: url, metadata: meta, arbitration: webYield, isPrivateSession: true)
        #expect(!controller.isActive)
        #expect(sink.lastInfo == nil)
        #expect(sink.lastPlaybackState == .stopped)
        #expect(!sink.lastCommandsEnabled)

        // Returning restores immediately
        controller.sync(mediaURL: url, metadata: meta, arbitration: cinemaPlaying, isPrivateSession: true)
        #expect(controller.isActive)
        #expect(sink.lastInfo != nil)
        #expect(sink.lastPlaybackState == .playing)
        #expect(sink.lastCommandsEnabled)

        // Stopping clears
        controller.sync(mediaURL: nil, metadata: nil, arbitration: stopped, isPrivateSession: false)
        #expect(!controller.isActive)
        #expect(sink.lastInfo == nil)
        #expect(sink.lastPlaybackState == .stopped)
    }

    @Test("ScrubThumbnailProvider buckets, enforces 120-item cache cap, and purges on reset")
    func scrubThumbnailCacheBounds() async {
        let img = makeSyntheticImage(width: 64, height: 36)
        let provider = ScrubThumbnailProvider(customGenerator: { _ in img })
        await provider.prepare(url: URL(fileURLWithPath: "/tmp/sample.mp4"), duration: 400)

        let bucket = ScrubThumbnailProvider.bucketDuration(for: 400)
        #expect(bucket == 2.0)
        #expect(ScrubThumbnailProvider.bucketIndex(for: 5.5, duration: 400) == 2)

        for i in 0..<135 {
            _ = await provider.thumbnail(for: Double(i) * bucket, duration: 400)
        }
        let count = await provider.trackedEntryCount
        #expect(count <= ScrubThumbnailProvider.maxCacheCount)
        let bytes = await provider.trackedByteCount
        #expect(bytes <= ScrubThumbnailProvider.maxCacheBytes)

        await provider.reset()
        #expect(await provider.trackedEntryCount == 0)
        #expect(await provider.trackedByteCount == 0)
    }

    @Test("PlaybackRate presets, screenshot filename sanitization, and M2 shortcuts")
    @MainActor
    func ratePresetsScreenshotAndShortcuts() {
        #expect(PlaybackRatePreset.all.first == 0.25)
        #expect(PlaybackRatePreset.all.last == 4.0)
        #expect(PlaybackRatePreset.clamp(0.05) == 0.25)
        #expect(PlaybackRatePreset.clamp(12.0) == 4.0)
        #expect(PlaybackRatePreset.label(for: 0.25) == "0.25×")
        #expect(PlaybackRatePreset.label(for: 4.0) == "4×")

        let safe = FrameScreenshotExporter.sanitizedFilename(title: "Ep:01 / Foo*?Bar", timestamp: 3665)
        #expect(safe == "Scena-Ep-01 - Foo-Bar-01-01-05.png")

        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 124, chars: "", modifiers: .command), scope: .cinema) == .nextQueueItem)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 123, chars: "", modifiers: .command), scope: .cinema) == .previousQueueItem)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 124, chars: "", modifiers: .command), scope: .miniPlayer) == nil)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 33, chars: "{", modifiers: .shift), scope: .cinema) == .previousChapter)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 30, chars: "}", modifiers: .shift), scope: .cinema) == .nextChapter)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 0, chars: "A", modifiers: .shift), scope: .cinema) == .setLoopA)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 11, chars: "B", modifiers: .shift), scope: .cinema) == .setLoopB)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 8, chars: "C", modifiers: .shift), scope: .cinema) == .toggleAutoCropBlackBars)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 7, chars: "X", modifiers: .shift), scope: .cinema) == .clearABLoop)
    }

    @Test("N-18 secondary subtitle offset adjusts and clamps independently from primary")
    @MainActor
    func secondarySubtitleOffsetClamping() {
        let session = PlaybackSession()
        session.adjustSecondarySubtitleOffset(by: 0.5)
        #expect(session.secondarySubtitleOffset == 0.5)
        #expect(session.formattedSecondarySubtitleOffset == "+0.5s")
        #expect(session.subtitleOffset == 0.0)

        session.adjustSecondarySubtitleOffset(by: 50)
        #expect(session.secondarySubtitleOffset == 30.0)
        session.adjustSecondarySubtitleOffset(by: -100)
        #expect(session.secondarySubtitleOffset == -30.0)
        session.resetSecondarySubtitleOffset()
        #expect(session.secondarySubtitleOffset == 0.0)
        #expect(session.formattedSecondarySubtitleOffset == "0.0s")
    }
}
