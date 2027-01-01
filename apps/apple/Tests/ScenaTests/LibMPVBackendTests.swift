import AVFoundation
import CoreGraphics
import Foundation
import OpenGL
import QuartzCore
import Testing
@testable import ScenaEngine

@Suite("LibMPV Universal Codec Backend & ABI")
struct LibMPVBackendTests {
    private static func findFFmpeg() -> String? {
        ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first {
            FileManager.default.isExecutableFile(atPath: $0)
        }
    }

    private static func runFFmpeg(_ ffmpeg: String, args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpeg)
        proc.arguments = ["-y", "-v", "error"] + args
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
    }

    private static func countNonBlackPixels(in image: CGImage) -> Int {
        let w = image.width
        let h = image.height
        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return 0
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var nonBlack = 0
        var i = 0
        while i + 3 < rgba.count {
            if rgba[i] > 16 || rgba[i + 1] > 16 || rgba[i + 2] > 16 {
                nonBlack += 1
            }
            i += 4
        }
        return nonBlack
    }

    @Test("ABI struct sizes and offsets match libmpv 2.x C headers on 64-bit Darwin")
    func abiLayoutMatchesHeaders() {
        #expect(MemoryLayout<MPVEvent>.stride == 24)
        #expect(MemoryLayout<MPVEvent>.offset(of: \.eventID) == 0)
        #expect(MemoryLayout<MPVEvent>.offset(of: \.error) == 4)
        #expect(MemoryLayout<MPVEvent>.offset(of: \.replyUserdata) == 8)
        #expect(MemoryLayout<MPVEvent>.offset(of: \.data) == 16)

        #expect(MemoryLayout<MPVEventProperty>.stride == 24)
        #expect(MemoryLayout<MPVEventProperty>.offset(of: \.name) == 0)
        #expect(MemoryLayout<MPVEventProperty>.offset(of: \.format) == 8)
        #expect(MemoryLayout<MPVEventProperty>.offset(of: \.data) == 16)

        #expect(MemoryLayout<MPVEventEndFile>.stride == 32)
        #expect(MemoryLayout<MPVEventEndFile>.offset(of: \.reason) == 0)
        #expect(MemoryLayout<MPVEventEndFile>.offset(of: \.error) == 4)
        #expect(MemoryLayout<MPVEventEndFile>.offset(of: \.playlistEntryID) == 8)
        #expect(MemoryLayout<MPVEventEndFile>.offset(of: \.playlistInsertID) == 16)
        #expect(MemoryLayout<MPVEventEndFile>.offset(of: \.playlistInsertNumEntries) == 24)

        #expect(MemoryLayout<MPVRenderParam>.stride == 16)
        #expect(MemoryLayout<MPVRenderParam>.offset(of: \.type) == 0)
        #expect(MemoryLayout<MPVRenderParam>.offset(of: \.data) == 8)

        #expect(MemoryLayout<MPVOpenGLInitParams>.stride == 16)
        #expect(MemoryLayout<MPVOpenGLInitParams>.offset(of: \.getProcAddress) == 0)
        #expect(MemoryLayout<MPVOpenGLInitParams>.offset(of: \.getProcAddressCtx) == 8)

        #expect(MemoryLayout<MPVOpenGLFBO>.stride == 16)
        #expect(MemoryLayout<MPVOpenGLFBO>.offset(of: \.fbo) == 0)
        #expect(MemoryLayout<MPVOpenGLFBO>.offset(of: \.w) == 4)
        #expect(MemoryLayout<MPVOpenGLFBO>.offset(of: \.h) == 8)
        #expect(MemoryLayout<MPVOpenGLFBO>.offset(of: \.internalFormat) == 12)
    }

    @Test("loadfile args handle mpv <0.38 and >=0.38 API versions, and DSP filter builds lavfi cleanly")
    func helpersAndDSPFilter() {
        #expect(LibMPVBackend.loadFileCommandArgs(apiVersion: (2 << 16) | 6, target: "/a.mkv", startAt: 0) == ["loadfile", "/a.mkv", "replace"])
        #expect(LibMPVBackend.loadFileCommandArgs(apiVersion: (2 << 16) | 6, target: "/a.mkv", startAt: 12.5) == ["loadfile", "/a.mkv", "replace", "-1", "start=12.500"])
        #expect(LibMPVBackend.loadFileCommandArgs(apiVersion: (2 << 16) | 2, target: "/a.mkv", startAt: 12.5) == ["loadfile", "/a.mkv", "replace", "start=12.500"])

        var dsp = AudioDSPSettings(volume: 1.5, delayMs: 150, eqEnabled: true, eqPreset: .lateNight)
        dsp.eqBandsDB = AudioEQPreset.lateNight.gainsDB
        let af = LibMPVBackend.buildLavfiFilter(for: dsp)
        #expect(af.hasPrefix("lavfi=["))
        #expect(af.contains("equalizer="))
        #expect(af.contains("acompressor="))

        let flat = AudioDSPSettings(volume: 1.0, delayMs: 0, eqEnabled: false, eqPreset: .flat)
        #expect(LibMPVBackend.buildLavfiFilter(for: flat) == "")
    }

    @Test("defaultSearchPaths honors SCENA_LIBMPV_DYLIB and includes Homebrew and /usr/local")
    func searchPathsIncludeEnvOverride() {
        let paths = LibMPVLoader.defaultSearchPaths(
            executableURL: URL(fileURLWithPath: "/Applications/Scena.app/Contents/MacOS/scena"),
            environment: ["SCENA_LIBMPV_DYLIB": "/custom/libmpv.2.dylib"]
        )
        #expect(paths.first == "/custom/libmpv.2.dylib")
        #expect(paths.contains("/Applications/Scena.app/Contents/Frameworks/libmpv.2.dylib"))
        #expect(paths.contains("/opt/homebrew/lib/libmpv.2.dylib"))
        #expect(paths.contains("/usr/local/lib/libmpv.2.dylib"))
    }

    @Test("End-to-end libmpv loads MKV (HEVC+AAC) and WebM (VP9+Opus) and renders non-black SW frames")
    @MainActor
    func loadsAndRendersMKVAndWebM() async throws {
        guard LibMPVLoader.probe().available, let ffmpeg = Self.findFFmpeg() else {
            return
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-mpv-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mkvURL = dir.appendingPathComponent("test.mkv")
        let webmURL = dir.appendingPathComponent("test.webm")

        try Self.runFFmpeg(ffmpeg, args: [
            "-f", "lavfi", "-i", "testsrc=size=320x180:rate=24:duration=1.5",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=1.5",
            "-c:v", "libx265", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest",
            mkvURL.path
        ])
        try Self.runFFmpeg(ffmpeg, args: [
            "-f", "lavfi", "-i", "testsrc=size=320x180:rate=24:duration=1.5",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=1.5",
            "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-pix_fmt", "yuv420p",
            "-c:a", "libopus", "-shortest",
            webmURL.path
        ])

        final class Capture: MediaEngineDelegate {
            var duration: Double = 0
            var tracks: [MediaTrack] = []
            var error: String?
            func engineDidUpdateTime(_ time: Double) {}
            func engineDidUpdateDuration(_ duration: Double) { self.duration = duration }
            func engineDidUpdatePlaying(_ isPlaying: Bool) {}
            func engineDidUpdateMetadata(info: MediaInfo, tracks: [MediaTrack]) {
                self.tracks = tracks
                if info.duration > 0 { self.duration = info.duration }
            }
            func engineDidReachEnd() {}
            func engineDidEncounterError(_ message: String) { self.error = message }
        }

        for mediaURL in [mkvURL, webmURL] {
            let backend = LibMPVBackend()
            let capture = Capture()
            backend.delegate = capture
            backend.load(url: mediaURL, autoPlay: false, rate: 1.0, volume: 0.5, isMuted: true)

            var rendered: CGImage?
            for _ in 0..<40 {
                backend.drainEvents()
                if rendered == nil {
                    if let img = backend.renderSoftwareFrame(width: 320, height: 180),
                       Self.countNonBlackPixels(in: img) > 5000 {
                        rendered = img
                    }
                }
                if capture.duration > 0.5 && !capture.tracks.isEmpty && rendered != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }

            #expect(capture.error == nil)
            #expect(capture.duration > 0.5)
            #expect(capture.tracks.contains(where: { $0.kind == .video }))
            #expect(capture.tracks.contains(where: { $0.kind == .audio }))
            #expect(rendered != nil)
            #expect(backend.activeRenderBackend == .software)
            #expect(backend.isRenderReady)
            backend.stop()
            #expect(!backend.isRenderReady)
        }
    }

    @Test("PlaybackSession auto-falls back AVFoundation -> libmpv on VP9-in-MP4 and survives rapid teardown")
    @MainActor
    func autoFallbackVP9InMP4AndRapidTeardown() async throws {
        guard LibMPVLoader.probe().available, let ffmpeg = Self.findFFmpeg() else {
            return
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-vp9-mp4-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let vp9MP4 = dir.appendingPathComponent("vp9.mp4")
        try Self.runFFmpeg(ffmpeg, args: [
            "-f", "lavfi", "-i", "smptebars=size=320x180:rate=24:duration=1.5",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=1.5",
            "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest", "-movflags", "+faststart",
            vp9MP4.path
        ])

        let rawAsset = AVURLAsset(url: vp9MP4)
        let rawVideoTracks = (try? await rawAsset.load(.tracks))?.filter { $0.mediaType == .video } ?? []
        let vp9PlayableBeforeOpen: Bool
        if let vt = rawVideoTracks.first {
            vp9PlayableBeforeOpen = (try? await vt.load(.isPlayable)) ?? false
        } else {
            vp9PlayableBeforeOpen = false
        }

        let session = PlaybackSession()
        session.open(url: vp9MP4, autoPlay: false)

        if !vp9PlayableBeforeOpen {
            var fellBack = false
            for _ in 0..<50 {
                session.mpvBackend.drainEvents()
                if session.activeBackendKind == .libmpv && session.duration > 0.5 {
                    fellBack = true
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(fellBack)
            #expect(session.activeBackendKind == .libmpv)
            #expect(session.statusError == nil)
        } else {
            // Earlier libmpv VideoToolbox decode in the same process registers macOS supplemental VP9 decoding.
            // Verify healthy native playback AND deterministically exercise the fallback state machine.
            for _ in 0..<80 {
                if session.duration > 0.5 { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(session.statusError == nil)
            #expect(session.duration > 0.5)
            session.engineDidDetectUndecodableVideo(codec: "VP9")
            var switched = false
            for _ in 0..<50 {
                session.mpvBackend.drainEvents()
                if session.activeBackendKind == .libmpv && session.duration > 0.5 {
                    switched = true
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(switched)
            #expect(session.activeBackendKind == .libmpv)
            #expect(session.statusError == nil)
        }

        // Rapid open -> switch -> close cycles must not crash or hang.
        let mkv = dir.appendingPathComponent("rapid.mkv")
        try Self.runFFmpeg(ffmpeg, args: [
            "-f", "lavfi", "-i", "color=c=red:s=160x90:r=15:d=0.5",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            mkv.path
        ])
        for _ in 0..<5 {
            session.open(url: mkv, autoPlay: true)
            _ = session.mpvBackend.renderSoftwareFrame(width: 160, height: 90)
            session.open(url: vp9MP4, autoPlay: false)
            session.close()
        }
        #expect(session.currentURL == nil)
        #expect(!session.mpvBackend.isRenderReady)
    }

    @Test("PlaybackSession reports brew install mpv when fallback is triggered without libmpv")
    @MainActor
    func fallbackReportsMissingLibMPVActionably() {
        let session = PlaybackSession(mpvSearchPaths: ["/nonexistent/libmpv.2.dylib"])
        session.open(url: URL(fileURLWithPath: "/tmp/unplayable.mp4"), autoPlay: false)
        session.engineDidDetectUndecodableVideo(codec: "VP9")
        #expect(session.activeBackendKind == .avFoundation)
        #expect(session.statusError?.contains("VP9") == true)
        #expect(session.statusError?.contains("brew install mpv") == true)
        session.close()
    }

    @Test("P0 regression: back-to-back MKV -> MKV auto-next inside drainEvents never reuses freed handle")
    @MainActor
    func autoNextBackToBackMKVNoUseAfterFree() async throws {
        guard LibMPVLoader.probe().available, let ffmpeg = Self.findFFmpeg() else {
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-autonext-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let clip1 = dir.appendingPathComponent("clip1.mkv")
        let clip2 = dir.appendingPathComponent("clip2.mkv")
        for (url, color) in [(clip1, "blue"), (clip2, "green")] {
            try Self.runFFmpeg(ffmpeg, args: [
                "-f", "lavfi", "-i", "color=c=\(color):s=160x90:r=24:d=0.6",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=0.6",
                "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest",
                url.path
            ])
        }

        final class AutoNextDelegate: MediaEngineDelegate {
            weak var backend: LibMPVBackend?
            var nextURL: URL?
            var eofCount = 0
            var duration: Double = 0
            var error: String?
            func engineDidUpdateTime(_ time: Double) {}
            func engineDidUpdateDuration(_ duration: Double) { self.duration = duration }
            func engineDidUpdatePlaying(_ isPlaying: Bool) {}
            func engineDidUpdateMetadata(info: MediaInfo, tracks: [MediaTrack]) {
                if info.duration > 0 { self.duration = info.duration }
            }
            func engineDidReachEnd() {
                eofCount += 1
                if let next = nextURL {
                    nextURL = nil
                    duration = 0
                    backend?.load(url: next, autoPlay: false, rate: 1.0, volume: 0.0, isMuted: true)
                }
            }
            func engineDidEncounterError(_ message: String) { error = message }
        }

        let backend = LibMPVBackend()
        let delegate = AutoNextDelegate()
        delegate.backend = backend
        delegate.nextURL = clip2
        backend.delegate = delegate

        backend.load(url: clip1, autoPlay: true, rate: 2.0, volume: 0.0, isMuted: true, startAt: 0.25)
        _ = backend.renderSoftwareFrame(width: 160, height: 90)

        var renderedSecond: CGImage?
        for _ in 0..<80 {
            backend.drainEvents()
            if delegate.eofCount == 1 {
                if let img = backend.renderSoftwareFrame(width: 160, height: 90),
                   Self.countNonBlackPixels(in: img) > 5000 {
                    renderedSecond = img
                }
                if delegate.duration > 0.3 && renderedSecond != nil {
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }

        #expect(delegate.error == nil)
        #expect(delegate.eofCount == 1)
        #expect(delegate.duration > 0.3)
        #expect(renderedSecond != nil)
        backend.stop()
    }

    @Test("P1 regression: video loadfile stays pending until SW/GL render context attaches")
    @MainActor
    func pendingVideoLoadWaitsForRenderContext() async throws {
        guard LibMPVLoader.probe().available, let ffmpeg = Self.findFFmpeg() else {
            return
        }
        guard !MPVRenderBridge.shouldForceSoftwareRender() else {
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-pending-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mkv = dir.appendingPathComponent("deferred.mkv")
        try Self.runFFmpeg(ffmpeg, args: [
            "-f", "lavfi", "-i", "testsrc=size=320x180:rate=24:duration=1.0",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            mkv.path
        ])

        final class Capture: MediaEngineDelegate {
            var duration: Double = 0
            var error: String?
            func engineDidUpdateTime(_ time: Double) {}
            func engineDidUpdateDuration(_ duration: Double) { self.duration = duration }
            func engineDidUpdatePlaying(_ isPlaying: Bool) {}
            func engineDidUpdateMetadata(info: MediaInfo, tracks: [MediaTrack]) {
                if info.duration > 0 { self.duration = info.duration }
            }
            func engineDidReachEnd() {}
            func engineDidEncounterError(_ message: String) { error = message }
        }

        let backend = LibMPVBackend()
        let capture = Capture()
        backend.delegate = capture
        backend.load(url: mkv, autoPlay: false, rate: 1.0, volume: 0.0, isMuted: true)

        #expect(backend.hasPendingLoad)
        #expect(!backend.isRenderReady)
        try await Task.sleep(for: .milliseconds(150))
        #expect(backend.hasPendingLoad)

        _ = backend.renderSoftwareFrame(width: 320, height: 180)
        #expect(!backend.hasPendingLoad)
        #expect(backend.isRenderReady)

        var rendered: CGImage?
        for _ in 0..<40 {
            backend.drainEvents()
            if let img = backend.renderSoftwareFrame(width: 320, height: 180),
               Self.countNonBlackPixels(in: img) > 5000 {
                rendered = img
            }
            if capture.duration > 0.5 && rendered != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(capture.error == nil)
        #expect(capture.duration > 0.5)
        #expect(rendered != nil)
        backend.stop()
    }

    @Test("P1 regression: 6 surface ownership handoffs reset restore budget and ignore stale detaches")
    @MainActor
    func surfaceOwnershipTransfersResetRestoreBudgetAndIgnoreStaleDetach() async throws {
        guard LibMPVLoader.probe().available, let ffmpeg = Self.findFFmpeg() else {
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-handoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mkv = dir.appendingPathComponent("handoff.mkv")
        try Self.runFFmpeg(ffmpeg, args: [
            "-f", "lavfi", "-i", "testsrc=size=320x180:rate=24:duration=2.0",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            mkv.path
        ])

        final class Owner {
            let gl = MPVVideoLayer()
            let sw = CALayer()
        }

        let backend = LibMPVBackend()
        let ownerA = Owner()
        let ownerB = Owner()
        let token0 = backend.attachSurface(glLayer: ownerA.gl, softwareLayer: ownerA.sw, owner: ownerA, forceSoftware: true)
        #expect(token0 > 0)
        backend.load(url: mkv, autoPlay: false, rate: 1.0, volume: 0.0, isMuted: true)

        // Wait for initial frame before handoffs
        var sawInitial = false
        for _ in 0..<100 {
            backend.drainEvents()
            if let img = backend.renderSoftwareFrame(width: 320, height: 180),
               Self.countNonBlackPixels(in: img) > 5000 {
                sawInitial = true
                break
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        #expect(sawInitial)

        var prevOwner = ownerA
        var prevToken = token0
        for step in 1...6 {
            let nextOwner = (step % 2 == 1) ? ownerB : ownerA
            let nextToken = backend.attachSurface(glLayer: nextOwner.gl, softwareLayer: nextOwner.sw, owner: nextOwner, forceSoftware: true)
            #expect(nextToken > prevToken)
            // Stale detach from previous owner MUST be ignored.
            backend.detachSurface(owner: prevOwner, token: prevToken)
            #expect(backend.hasActiveSurfaceOwner())
            #expect(backend.isSurfaceAttached(owner: nextOwner))
            #expect(backend.activeSurfaceToken == nextToken)

            var rendered = false
            for _ in 0..<60 {
                backend.drainEvents()
                if let img = backend.renderSoftwareFrame(width: 320, height: 180),
                   Self.countNonBlackPixels(in: img) > 5000 {
                    rendered = true
                    break
                }
                try await Task.sleep(for: .milliseconds(80))
            }
            #expect(rendered)
            prevOwner = nextOwner
            prevToken = nextToken
        }

        backend.detachSurface(owner: prevOwner, token: prevToken)
        #expect(!backend.hasActiveSurfaceOwner())
        backend.stop()
    }

    @Test("Round 2 P1 regression: delayed surface attach after 1s timeout keeps isSWFallbackActive and layer visibility consistent")
    @MainActor
    func delayedSurfaceAttachAfterTimeoutMatchesSWBackend() async throws {
        guard LibMPVLoader.probe().available, let ffmpeg = Self.findFFmpeg() else {
            return
        }
        guard !MPVRenderBridge.shouldForceSoftwareRender() else {
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-delay-attach-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mkv = dir.appendingPathComponent("delayed.mkv")
        try Self.runFFmpeg(ffmpeg, args: [
            "-f", "lavfi", "-i", "testsrc=size=320x180:rate=24:duration=1.0",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            mkv.path
        ])

        final class Owner {
            let gl = MPVVideoLayer()
            let sw = CALayer()
        }

        let backend = LibMPVBackend()
        backend.load(url: mkv, autoPlay: false, rate: 1.0, volume: 0.0, isMuted: true)
        #expect(backend.hasPendingLoad)

        // Wait past the 1s headless timeout with no surface attached.
        try await Task.sleep(for: .milliseconds(1250))
        #expect(!backend.hasPendingLoad)
        #expect(backend.activeRenderBackend == .software)
        #expect(backend.isUsingSoftwareFallback)

        // Attach a GL surface afterward; it MUST keep SW layer visible & GL layer hidden.
        let owner = Owner()
        owner.sw.bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
        backend.attachSurface(glLayer: owner.gl, softwareLayer: owner.sw, owner: owner)
        #expect(backend.activeRenderBackend == .software)
        #expect(backend.isUsingSoftwareFallback)
        #expect(owner.gl.isHidden)
        #expect(!owner.sw.isHidden)

        var rendered: CGImage?
        for _ in 0..<80 {
            backend.drainEvents()
            if let img = backend.renderSoftwareFrame(width: 320, height: 180),
               Self.countNonBlackPixels(in: img) > 5000 {
                rendered = img
                break
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        #expect(rendered != nil)
        backend.stop()
    }

    @Test("Round 2 P1 regression: attached-but-unready GL surface past 1s keeps pendingLoad until context/fallback")
    @MainActor
    func attachedUnreadyGLSurfaceDoesNotFlushPrematurely() async throws {
        guard LibMPVLoader.probe().available, let ffmpeg = Self.findFFmpeg() else {
            return
        }
        guard !MPVRenderBridge.shouldForceSoftwareRender() else {
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-unready-gl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mkv = dir.appendingPathComponent("unready.mkv")
        try Self.runFFmpeg(ffmpeg, args: [
            "-f", "lavfi", "-i", "testsrc=size=320x180:rate=24:duration=1.0",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            mkv.path
        ])

        final class Owner {
            let gl = MPVVideoLayer()
            let sw = CALayer()
        }

        let backend = LibMPVBackend()
        let owner = Owner()
        backend.attachSurface(glLayer: owner.gl, softwareLayer: owner.sw, owner: owner)
        backend.load(url: mkv, autoPlay: false, rate: 1.0, volume: 0.0, isMuted: true)

        #expect(backend.hasPendingLoad)
        #expect(!backend.isRenderReady)

        // Wait past the 1s timeout without calling GL draw().
        try await Task.sleep(for: .milliseconds(1250))
        #expect(backend.hasPendingLoad)
        #expect(!backend.isRenderReady)
        #expect(!backend.isUsingSoftwareFallback)

        // Simulate true GL failure -> explicit SW fallback flushes pendingLoad & shows SW layer.
        owner.gl.onOpenGLUnavailable?("simulated CGL failure")
        #expect(!backend.hasPendingLoad)
        #expect(backend.isRenderReady)
        #expect(backend.activeRenderBackend == .software)
        #expect(backend.isUsingSoftwareFallback)
        #expect(owner.gl.isHidden)
        #expect(!owner.sw.isHidden)

        var rendered: CGImage?
        for _ in 0..<80 {
            backend.drainEvents()
            if let img = backend.renderSoftwareFrame(width: 320, height: 180),
               Self.countNonBlackPixels(in: img) > 5000 {
                rendered = img
                break
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        #expect(rendered != nil)
        backend.stop()
    }

    @Test("Track B audit: OpenGL frame latch, occluded pendingLoad policy, secondary sub routing, and clean warning")
    @MainActor
    func trackBAuditRegressions() {
        // 1. OpenGL frame flag latched in canDraw is preserved until drawOpenGL consumes it.
        let latched = MPVRenderBridge.latchOpenGLFrameFlag(currentLatched: false, updateFlags: MPVRenderUpdateFlag.frame)
        #expect(latched)
        let stillLatched = MPVRenderBridge.latchOpenGLFrameFlag(currentLatched: latched, updateFlags: 0)
        #expect(stillLatched)
        let consumed = MPVRenderBridge.consumeOpenGLFrameFlag(currentLatched: stillLatched, updateFlags: 0)
        #expect(consumed.hasNewFrame)
        #expect(!consumed.nextLatched)
        let nextDraw = MPVRenderBridge.consumeOpenGLFrameFlag(currentLatched: consumed.nextLatched, updateFlags: 0)
        #expect(!nextDraw.hasNewFrame)

        // 2. Occluded / minimized / hidden window or 3s timeout flushes deferred pendingLoad.
        #expect(LibMPVBackend.shouldFlushPendingLoadWithoutOpenGLContext(hasAttachedOwner: false, isWindowVisible: false, isAppHidden: false, elapsedSeconds: 1.0))
        #expect(LibMPVBackend.shouldFlushPendingLoadWithoutOpenGLContext(hasAttachedOwner: true, isWindowVisible: false, isAppHidden: false, elapsedSeconds: 1.0))
        #expect(LibMPVBackend.shouldFlushPendingLoadWithoutOpenGLContext(hasAttachedOwner: true, isWindowVisible: true, isAppHidden: true, elapsedSeconds: 1.0))
        #expect(!LibMPVBackend.shouldFlushPendingLoadWithoutOpenGLContext(hasAttachedOwner: true, isWindowVisible: true, isAppHidden: false, elapsedSeconds: 1.0))
        #expect(LibMPVBackend.shouldFlushPendingLoadWithoutOpenGLContext(hasAttachedOwner: true, isWindowVisible: true, isAppHidden: false, elapsedSeconds: 3.0))

        // 3. No internal '(M3)' string leak in secondary subtitle warning, and secondary sub routes cleanly.
        let session = PlaybackSession(mpvSearchPaths: ["/nonexistent/libmpv.2.dylib"])
        session.setSecondaryEmbeddedSubtitleForTesting(
            embedded: [
                EmbeddedSubtitleOption(id: "1", displayName: "English", languageCode: "en"),
                EmbeddedSubtitleOption(id: "2", displayName: "Chinese", languageCode: "zh")
            ],
            primary: .embedded("1"),
            secondary: .embedded("2")
        )
        #expect(session.secondarySubtitleWarning != nil)
        #expect(session.secondarySubtitleWarning?.contains("(M3)") == false)
        #expect(session.secondarySubtitleWarning?.contains("M3") == false)

        // 4. Mini-Player detach posts surfaceDetachedNotification for Cinema reclaim.
        let backend = LibMPVBackend()
        let gl = MPVVideoLayer()
        let sw = CALayer()
        final class StubOwner {}
        let owner = StubOwner()
        var didNotify = false
        let token = NotificationCenter.default.addObserver(
            forName: LibMPVBackend.surfaceDetachedNotification,
            object: backend,
            queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                didNotify = true
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let ownership = backend.attachSurface(glLayer: gl, softwareLayer: sw, owner: owner)
        #expect(backend.hasActiveSurfaceOwner())
        backend.detachSurface(owner: owner, token: ownership)
        #expect(!backend.hasActiveSurfaceOwner())
        #expect(didNotify)
        session.close()
    }

    @Test("D04: EDR layer config, 16-bit float CGL pixel format fallback, GL_RGBA16F FBO, and HDR mpv options")
    @MainActor
    func hdrEDRPipelineConfiguration() {
        let layer = MPVVideoLayer()
        #expect(layer.wantsExtendedDynamicRangeContent)
        let copy = MPVVideoLayer(layer: layer)
        #expect(copy.wantsExtendedDynamicRangeContent)
        #expect(!layer.isHDRFloatPixelFormat)

        // Float candidate requests 16-bit float RGBA (64-bit color, 16-bit alpha).
        let floatAttrs = MPVVideoLayer.hdrFloatPixelFormatAttributes
        #expect(floatAttrs.contains(kCGLPFAColorFloat))
        if let colorIdx = floatAttrs.firstIndex(of: kCGLPFAColorSize) {
            #expect(floatAttrs[colorIdx + 1] == CGLPixelFormatAttribute(64))
        } else {
            Issue.record("Missing kCGLPFAColorSize in HDR float attributes")
        }
        if let alphaIdx = floatAttrs.firstIndex(of: kCGLPFAAlphaSize) {
            #expect(floatAttrs[alphaIdx + 1] == CGLPixelFormatAttribute(16))
        } else {
            Issue.record("Missing kCGLPFAAlphaSize in HDR float attributes")
        }

        // Tier 1 success with verified float sets isHDRFloat = true.
        var attempts = 0
        let hdrResult = MPVVideoLayer.choosePixelFormat(
            attempt: { attrs in
                attempts += 1
                return attrs.contains(kCGLPFAColorFloat) ? (kCGLNoError, "float-pf") : (kCGLBadAttribute, nil)
            },
            verifyFloat: { $0 == "float-pf" }
        )
        #expect(attempts == 1)
        #expect(hdrResult.pixelFormat == "float-pf")
        #expect(hdrResult.isHDRFloat)

        // Tier 1 success that fails float verification reports isHDRFloat = false honestly.
        let unverifiedFloat = MPVVideoLayer.choosePixelFormat(
            attempt: { _ in (kCGLNoError, "nonfloat-pf") },
            verifyFloat: { _ in false }
        )
        #expect(unverifiedFloat.pixelFormat == "nonfloat-pf")
        #expect(!unverifiedFloat.isHDRFloat)

        // Tier 1 rejected -> falls back cleanly to SDR accelerated (8-bit RGBA).
        var seenAttrs: [[CGLPixelFormatAttribute]] = []
        let sdrAccel = MPVVideoLayer.choosePixelFormat(attempt: { attrs -> (CGLError, String?) in
            seenAttrs.append(attrs)
            if attrs.contains(kCGLPFAColorFloat) {
                return (kCGLBadAttribute, nil)
            }
            return (kCGLNoError, "sdr-accel")
        })
        #expect(seenAttrs.count == 2)
        #expect(sdrAccel.pixelFormat == "sdr-accel")
        #expect(!sdrAccel.isHDRFloat)
        #expect(seenAttrs[1].contains(kCGLPFAAccelerated))

        // Tier 1 & 2 rejected -> falls back to non-accelerated SDR fallback.
        let sdrFallback = MPVVideoLayer.choosePixelFormat(attempt: { attrs -> (CGLError, String?) in
            if attrs.contains(kCGLPFAColorFloat) || attrs.contains(kCGLPFAAccelerated) {
                return (kCGLBadAttribute, nil)
            }
            return (kCGLNoError, "sdr-fallback")
        })
        #expect(sdrFallback.pixelFormat == "sdr-fallback")
        #expect(!sdrFallback.isHDRFloat)

        // All tiers rejected -> nil with lastError preserved.
        let allFailed: (pixelFormat: String?, isHDRFloat: Bool, lastError: CGLError) =
            MPVVideoLayer.choosePixelFormat(attempt: { _ in (kCGLBadPixelFormat, nil) })
        #expect(allFailed.pixelFormat == nil)
        #expect(!allFailed.isHDRFloat)
        #expect(allFailed.lastError == kCGLBadPixelFormat)

        // FBO internal format selects GL_RGBA16F (0x881A) vs GL_RGBA8 (0x8058).
        #expect(MPVRenderBridge.fboInternalFormat(isHDRFloatContext: true) == 0x881A)
        #expect(MPVRenderBridge.fboInternalFormat(isHDRFloatContext: false) == 0x8058)

        // Default mpv options enable HDR colorspace hint & peak computation.
        let opts = Dictionary(uniqueKeysWithValues: LibMPVBackend.defaultMPVOptions)
        #expect(opts["target-colorspace-hint"] == "yes")
        #expect(opts["hdr-compute-peak"] == "yes")

        // Backend exposes read-only HDR/EDR state properties tied to attached layer & context.
        let backend = LibMPVBackend()
        #expect(!backend.isHDRFloatContext)
        #expect(!backend.isExtendedDynamicRangeEnabled)
        final class StubOwner {}
        let owner = StubOwner()
        let sw = CALayer()
        let token = backend.attachSurface(glLayer: layer, softwareLayer: sw, owner: owner)
        #expect(backend.isExtendedDynamicRangeEnabled)
        #expect(!backend.isHDRFloatContext)
        backend.detachSurface(owner: owner, token: token)
        #expect(!backend.isExtendedDynamicRangeEnabled)
        #expect(!backend.isHDRFloatContext)
    }

    @Test("Crop reconfig nudge forces one unconditional SW render pass even without MPV_RENDER_UPDATE_FRAME")
    @MainActor
    func markNeedsRedrawForcesSingleSoftwareReconfigPass() async throws {
        guard LibMPVLoader.probe().available, let ffmpeg = Self.findFFmpeg() else {
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-crop-nudge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mkv = dir.appendingPathComponent("crop.mkv")
        try Self.runFFmpeg(ffmpeg, args: [
            "-f", "lavfi", "-i", "testsrc=size=320x180:rate=24:duration=2.0",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            mkv.path
        ])

        final class Owner {
            let gl = MPVVideoLayer()
            let sw = CALayer()
        }

        let backend = LibMPVBackend()
        let owner = Owner()
        let token = backend.attachSurface(glLayer: owner.gl, softwareLayer: owner.sw, owner: owner, forceSoftware: true)
        backend.load(url: mkv, autoPlay: false, rate: 1.0, volume: 0.0, isMuted: true)

        var sawInitial = false
        for _ in 0..<80 {
            backend.drainEvents()
            if let img = backend.renderSoftwareFrame(width: 320, height: 180),
               Self.countNonBlackPixels(in: img) > 5000 {
                sawInitial = true
                break
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        #expect(sawInitial)

        // Drain any trailing update flag so requireUpdateFrame: true returns nil.
        _ = backend.renderBridge.renderSoftwareFrame(width: 320, height: 180, drainUpdate: true, requireUpdateFrame: true)
        backend.renderBridge.markNeedsRedraw()
        let nudged = backend.renderBridge.renderSoftwareFrame(width: 320, height: 180, drainUpdate: false, requireUpdateFrame: true)
        #expect(nudged != nil)
        // Flag is one-shot; subsequent drainUpdate: false with requireUpdateFrame: true skips cleanly.
        let skipped = backend.renderBridge.renderSoftwareFrame(width: 320, height: 180, drainUpdate: false, requireUpdateFrame: true)
        #expect(skipped == nil)

        backend.detachSurface(owner: owner, token: token)
        backend.stop()
    }

    @Test("PlaybackSession auto-crop resizes letterboxed 16:9 MKV to 1280x536 without stalling")
    @MainActor
    func playbackSessionAutoCropResizesLetterboxedMKVWithoutStall() async throws {
        guard LibMPVLoader.probe().available, let ffmpeg = Self.findFFmpeg() else {
            return
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-autocrop-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mkv = dir.appendingPathComponent("letterboxed.mkv")
        try Self.runFFmpeg(ffmpeg, args: [
            "-f", "lavfi", "-i", "smptebars=size=1280x536:rate=24:duration=4.0",
            "-vf", "pad=1280:720:0:92:black",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            mkv.path
        ])

        final class Owner {
            let gl = MPVVideoLayer()
            let sw = CALayer()
        }

        let session = PlaybackSession()
        session.setAutoCropBlackBars(true)
        let owner = Owner()
        owner.sw.bounds = CGRect(x: 0, y: 0, width: 640, height: 360)
        let token = session.mpvBackend.attachSurface(
            glLayer: owner.gl,
            softwareLayer: owner.sw,
            owner: owner,
            forceSoftware: true
        )
        session.open(url: mkv, autoPlay: true)
        var matchedCrop = false
        for _ in 0..<40 {
            session.mpvBackend.drainEvents()
            if let dims = session.effectiveDisplayDimensions,
               dims.width == 1280,
               dims.height == 536,
               session.currentTime > 1.2 {
                matchedCrop = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(matchedCrop)
        #expect(session.effectiveDisplayDimensions?.width == 1280)
        #expect(session.effectiveDisplayDimensions?.height == 536)
        #expect(session.currentTime > 1.2)

        session.mpvBackend.detachSurface(owner: owner, token: token)
        session.mpvBackend.stop()
    }
}
