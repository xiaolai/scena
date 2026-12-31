import AppKit
import CoreGraphics
import Foundation
import os
@testable import ScenaApp
import ScenaDesignSystem
@testable import StreamingChannelsPlugin
import Testing
import WebChannelCore

private func repoResourcesURL(filePath: String = #filePath) -> URL {
    URL(fileURLWithPath: filePath)
        .deletingLastPathComponent() // ScenaTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // apple
        .appendingPathComponent("Resources", isDirectory: true)
}

private func rgbaBytes(of image: CGImage) -> [UInt8] {
    let w = image.width
    let h = image.height
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: &bytes,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return bytes
}

private func regionAlphaDiff(_ a: [UInt8], _ b: [UInt8], width: Int, xRange: Range<Int>, yRange: Range<Int>) -> Int {
    var diff = 0
    for y in yRange {
        for x in xRange {
            let idx = (y * width + x) * 4 + 3
            if abs(Int(a[idx]) - Int(b[idx])) > 12 {
                diff += 1
            }
        }
    }
    return diff
}

@Suite("Icon Presence Policy & Renderer Tests")
struct IconPresenceTests {
    @Test("IconPresencePolicy gates animation on playback, Reduce Motion, and Low Power Mode")
    func policyMatrix() {
        let matrix: [(playing: Bool, reduce: Bool, lowPower: Bool, expectedAnimate: Bool, expectedSuppressed: Bool)] = [
            (false, false, false, false, false),
            (false, true, false, false, true),
            (false, false, true, false, true),
            (false, true, true, false, true),
            (true, false, false, true, false),
            (true, true, false, false, true),
            (true, false, true, false, true),
            (true, true, true, false, true)
        ]
        for row in matrix {
            let policy = IconPresencePolicy.resolve(
                isPlaying: row.playing,
                reduceMotion: row.reduce,
                lowPowerMode: row.lowPower
            )
            #expect(policy.shouldAnimate == row.expectedAnimate)
            #expect(policy.motionSuppressed == row.expectedSuppressed)
            #expect(policy.allowsDecorativeMotion == (!row.playing && !row.expectedSuppressed))
            #expect(policy.frameCount == 24)
            #expect(policy.frameIntervalMilliseconds == 80)
            if !row.expectedAnimate {
                #expect(policy.nextFrameIndex(after: 7) == 0)
            }
        }

        // All-source playback aggregation matrix (Cinema, TubeWall, WebChannel).
        for cinema in [false, true] {
            for tubeWall in [false, true] {
                for webChannel in [false, true] {
                    #expect(
                        IconPresencePolicy.aggregateIsPlaying(
                            cinemaPlaying: cinema,
                            tubeWallPlaying: tubeWall,
                            webChannelPlaying: webChannel
                        ) == (cinema || tubeWall || webChannel)
                    )
                }
            }
        }

        let playing = IconPresencePolicy.resolve(isPlaying: true, reduceMotion: false, lowPowerMode: false)
        var idx = 0
        for step in 1..<24 {
            idx = playing.nextFrameIndex(after: idx)
            #expect(idx == step)
        }
        #expect(playing.nextFrameIndex(after: 23) == 0)
        #expect(IconPresencePolicy.advancingFrameIndex(after: -1, frameCount: 24) == 0)
        #expect(IconPresencePolicy.advancingFrameIndex(after: 99, frameCount: 24) == 0)
        #expect(IconPresencePolicy.advancingFrameIndex(after: 0, frameCount: 0) == 0)
    }

    @Test("Sprite strip slices cleanly into 24 equal frames and rejects mismatched widths")
    @MainActor
    func spriteStripSlicing() throws {
        let renderer = ScenaIconRenderer(resourcesURL: repoResourcesURL())
        let frames = renderer.slicedFrames()
        #expect(frames.count == 24)
        #expect(frames.allSatisfy { $0.width == 256 && $0.height == 256 })

        let first = try #require(frames.first)
        #expect(ScenaIconRenderer.sliceFrames(from: first, frameCount: 24).isEmpty)
        #expect(ScenaIconRenderer.sliceFrames(from: first, frameCount: 0).isEmpty)
        #expect(ScenaIconRenderer.sliceFrames(from: first, frameCount: 3).isEmpty)
    }

    @Test("Dock squircle tiles render valid transparent-corner Midnight Indigo plates from frame strip")
    @MainActor
    func dockTileRendering() throws {
        let renderer = ScenaIconRenderer(resourcesURL: repoResourcesURL())
        let dockImages = renderer.dockFrames()
        let dockCGs = renderer.dockCGFrames()
        #expect(dockImages.count == 24)
        #expect(dockCGs.count == 24)
        #expect(dockImages.allSatisfy { !$0.isTemplate && $0.size == NSSize(width: 128, height: 128) })
        #expect(renderer.dockIdleImage() === dockImages[0])

        let f0 = rgbaBytes(of: dockCGs[0])
        let f6 = rgbaBytes(of: dockCGs[6])
        let w = dockCGs[0].width

        // Outer canvas corners outside the continuous-corner squircle must be completely transparent.
        for (x, y) in [(0, 0), (w - 1, 0), (0, w - 1), (w - 1, w - 1), (26, 26), (w - 27, 26)] {
            #expect(f0[(y * w + x) * 4 + 3] == 0)
        }

        // Top and bottom interior plate pixels match Midnight Indigo #1E2459 -> #0B1024 (within rounding).
        let topIdx = (34 * w + w / 2) * 4
        let botIdx = (220 * w + w / 2) * 4
        #expect(f0[topIdx + 3] == 255)
        #expect(f0[botIdx + 3] == 255)
        #expect(abs(Int(f0[topIdx]) - 30) <= 6)
        #expect(abs(Int(f0[topIdx + 1]) - 36) <= 6)
        #expect(abs(Int(f0[topIdx + 2]) - 89) <= 6)
        #expect(abs(Int(f0[botIdx]) - 11) <= 6)
        #expect(abs(Int(f0[botIdx + 1]) - 16) <= 6)
        #expect(abs(Int(f0[botIdx + 2]) - 36) <= 6)

        // Compare pixel variance across animation phase.
        func whiteDiff(_ a: [UInt8], _ b: [UInt8], xRange: Range<Int>, yRange: Range<Int>) -> Int {
            var count = 0
            for y in yRange {
                for x in xRange {
                    let i = (y * w + x) * 4
                    if abs(Int(a[i]) - Int(b[i])) > 40 { count += 1 }
                }
            }
            return count
        }
        #expect(whiteDiff(f0, f6, xRange: 32..<224, yRange: 32..<224) > 200)
    }

    @Test("Tray template frames for Build & Echo and Depth Shimmer are monochrome 1:1 4-bar S masks")
    @MainActor
    func trayTemplateRendering() {
        let renderer = ScenaIconRenderer(resourcesURL: repoResourcesURL())
        let buildEchoFrames = renderer.trayFrames(for: .buildEcho)
        let buildEchoCGs = renderer.trayCGFrames(for: .buildEcho)
        let shimmerFrames = renderer.trayFrames(for: .depthShimmer)
        let shimmerCGs = renderer.trayCGFrames(for: .depthShimmer)
        #expect(renderer.trayFrames(for: .off).isEmpty)
        #expect(buildEchoFrames.count == 24)
        #expect(buildEchoCGs.count == 24)
        #expect(shimmerFrames.count == 24)
        #expect(shimmerCGs.count == 24)
        #expect(renderer.trayFrames() == buildEchoFrames)
        #expect(buildEchoFrames.allSatisfy { $0.isTemplate && $0.size == NSSize(width: 18, height: 18) })
        #expect(shimmerFrames.allSatisfy { $0.isTemplate && $0.size == NSSize(width: 18, height: 18) })
        #expect(buildEchoCGs.allSatisfy { $0.width == 36 && $0.height == 36 })
        #expect(shimmerCGs.allSatisfy { $0.width == 36 && $0.height == 36 })
        #expect(renderer.trayIdleImage() === buildEchoFrames[0])

        let b0 = rgbaBytes(of: buildEchoCGs[0])
        let s0 = rgbaBytes(of: shimmerCGs[0])
        // Frame 0 of both styles is identical full B1 Solid Crisp 4-bar S.
        #expect(b0 == s0)

        // Monochrome black mask: every visible pixel carries zero RGB color tint.
        for i in stride(from: 0, to: b0.count, by: 4) where b0[i + 3] > 0 {
            #expect(b0[i] == 0 && b0[i + 1] == 0 && b0[i + 2] == 0)
        }

        // Outer border pixels remain transparent at 1:1 36x36 Retina draw scale.
        for sample in [b0, rgbaBytes(of: buildEchoCGs[6]), rgbaBytes(of: shimmerCGs[6])] {
            for i in 0..<36 {
                #expect(sample[i * 4 + 3] == 0)
                #expect(sample[(35 * 36 + i) * 4 + 3] == 0)
                #expect(sample[(i * 36) * 4 + 3] == 0)
                #expect(sample[(i * 36 + 35) * 4 + 3] == 0)
            }
        }

        // Both styles visibly animate with multiple distinct alpha states across the 24-frame cycle.
        let buildEchoUnique = Set(buildEchoCGs.map { rgbaBytes(of: $0) })
        let shimmerUnique = Set(shimmerCGs.map { rgbaBytes(of: $0) })
        #expect(buildEchoUnique.count >= 8)
        #expect(shimmerUnique.count >= 8)
        #expect(regionAlphaDiff(b0, rgbaBytes(of: buildEchoCGs[6]), width: 36, xRange: 0..<36, yRange: 0..<36) > 20)
        #expect(regionAlphaDiff(s0, rgbaBytes(of: shimmerCGs[6]), width: 36, xRange: 0..<36, yRange: 0..<36) > 20)
    }

    @Test("Diagnostics report healthy bundle state and missing resources fail gracefully")
    @MainActor
    func diagnosticsAndMissingResources() throws {
        let renderer = ScenaIconRenderer(resourcesURL: repoResourcesURL())
        let healthy = renderer.diagnostics(reduceMotion: false, lowPowerMode: false)
        #expect(healthy.valid)
        #expect(healthy.slicedFrameCount == 24)
        #expect(healthy.dockIdleMatchesFrameZero)
        #expect(healthy.trayIdleMatchesFrameZero)
        #expect(healthy.trayIsTemplate)
        #expect(healthy.wouldAnimateWhenPlaying)

        let suppressed = renderer.diagnostics(reduceMotion: true, lowPowerMode: false)
        #expect(!suppressed.wouldAnimateWhenPlaying)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("up2-icon-export-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let exported = try renderer.exportPreviewFrames(to: tmp)
        #expect(exported.count == 9)
        for url in exported {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }

        let missing = ScenaIconRenderer(resourcesURL: tmp.appendingPathComponent("missing"))
        let diag = missing.diagnostics(reduceMotion: false, lowPowerMode: false)
        #expect(!diag.valid)
        #expect(diag.slicedFrameCount == 0)
        #expect(missing.trayIdleImage().isTemplate)
        #expect(missing.dockIdleImage() == nil)

        // Symlinked CLI invocation resolves back to Contents/Resources inside the .app bundle.
        let fakeApp = tmp.appendingPathComponent("Fake.app/Contents", isDirectory: true)
        let fakeMacOS = fakeApp.appendingPathComponent("MacOS", isDirectory: true)
        let fakeResources = fakeApp.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeMacOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeResources, withIntermediateDirectories: true)
        let realBin = fakeMacOS.appendingPathComponent("scena")
        try Data("#!/bin/sh\n".utf8).write(to: realBin)
        let realSprite = repoResourcesURL().appendingPathComponent(ScenaIconRenderer.spriteFileName)
        try FileManager.default.copyItem(at: realSprite, to: fakeResources.appendingPathComponent(ScenaIconRenderer.spriteFileName))
        let binDir = tmp.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let symlink = binDir.appendingPathComponent("scena")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: realBin)
        let resolved = ScenaIconRenderer.defaultResourcesURL(bundleResourceURL: binDir, executableURL: symlink)
        #expect(resolved?.standardizedFileURL.path == fakeResources.standardizedFileURL.path)
    }

    @Test("Decorative pulse completes 1 full 24-frame roll, promotes seamlessly to sustained, and honors motion gates")
    func decorativePulseAndSeamlessPromotion() {
        let idle = IconPresencePolicy.resolve(isPlaying: false, reduceMotion: false, lowPowerMode: false)
        let playing = IconPresencePolicy.resolve(isPlaying: true, reduceMotion: false, lowPowerMode: false)
        let reduceMotionIdle = IconPresencePolicy.resolve(isPlaying: false, reduceMotion: true, lowPowerMode: false)
        let lowPowerIdle = IconPresencePolicy.resolve(isPlaying: false, reduceMotion: false, lowPowerMode: true)
        let reduceMotionPlaying = IconPresencePolicy.resolve(isPlaying: true, reduceMotion: true, lowPowerMode: false)
        let lowPowerPlaying = IconPresencePolicy.resolve(isPlaying: true, reduceMotion: false, lowPowerMode: true)

        // 1. Bounded 24-frame decorative pulse starts on frame 1, visits 1...23, and settles back onto 0.
        var state = IconPresenceMotionState()
        let initialRun = state.reconcile(policy: idle)
        #expect(!initialRun)
        #expect(state.mode == .none)
        #expect(state.frameIndex == 0)

        let startedPulse = state.triggerDecorativePulse(policy: idle)
        #expect(startedPulse)
        #expect(state.mode == .decorative)
        #expect(state.frameIndex == 1)

        // Unrelated idle reconcile must not prematurely cancel the active decorative roll.
        let keptPulse = state.reconcile(policy: idle)
        #expect(keptPulse)
        #expect(state.mode == .decorative)
        #expect(state.frameIndex == 1)

        // Duplicate trigger while animating is ignored.
        let duplicatePulse = state.triggerDecorativePulse(policy: idle)
        #expect(!duplicatePulse)

        var visited = [state.frameIndex]
        for expected in 2..<24 {
            let keepGoing = state.advanceTick()
            #expect(keepGoing)
            #expect(state.mode == .decorative)
            #expect(state.frameIndex == expected)
            visited.append(state.frameIndex)
        }
        #expect(visited == Array(1..<24))

        // Final tick wraps back to 0, stops animation, and settles cleanly in .none.
        let afterFinalTick = state.advanceTick()
        #expect(!afterFinalTick)
        #expect(state.mode == .none)
        #expect(state.frameIndex == 0)
        #expect(!state.isAnimating)

        // 2. Seamless promotion mid-pulse preserves frameIndex and loops past 23 -> 0 without stopping.
        let startedSecondPulse = state.triggerDecorativePulse(policy: idle)
        #expect(startedSecondPulse)
        for _ in 1..<11 {
            let ticked = state.advanceTick()
            #expect(ticked)
        }
        #expect(state.mode == .decorative)
        #expect(state.frameIndex == 11)

        let promoted = state.reconcile(policy: playing)
        #expect(promoted)
        #expect(state.mode == .sustained)
        #expect(state.frameIndex == 11)
        let ignoredWhileSustained = state.triggerDecorativePulse(policy: playing)
        #expect(!ignoredWhileSustained)

        let advancedAfterPromo = state.advanceTick()
        #expect(advancedAfterPromo)
        #expect(state.frameIndex == 12)
        for _ in 12..<24 {
            let keepSustained = state.advanceTick()
            #expect(keepSustained)
            #expect(state.mode == .sustained)
        }
        #expect(state.frameIndex == 0)
        let wrappedSustained = state.advanceTick()
        #expect(wrappedSustained)
        #expect(state.frameIndex == 1)
        #expect(state.mode == .sustained)

        // Stopping playback settles cleanly back to frame 0.
        let stoppedAfterPlayback = state.reconcile(policy: idle)
        #expect(!stoppedAfterPlayback)
        #expect(state.mode == .none)
        #expect(state.frameIndex == 0)

        // 3. Reduce Motion and Low Power Mode suppress both decorative and sustained motion (at start and mid-pulse).
        for gatedIdle in [reduceMotionIdle, lowPowerIdle] {
            var gated = IconPresenceMotionState()
            let blockedStart = gated.triggerDecorativePulse(policy: gatedIdle)
            #expect(!blockedStart)
            #expect(gated.mode == .none)
            #expect(gated.frameIndex == 0)

            let startedAllowed = gated.triggerDecorativePulse(policy: idle)
            #expect(startedAllowed)
            let tickedAllowed = gated.advanceTick()
            #expect(tickedAllowed)
            let stoppedMidPulse = gated.reconcile(policy: gatedIdle)
            #expect(!stoppedMidPulse)
            #expect(gated.mode == .none)
            #expect(gated.frameIndex == 0)
        }
        for gatedPlaying in [reduceMotionPlaying, lowPowerPlaying] {
            var gated = IconPresenceMotionState()
            let blockedPlay = gated.reconcile(policy: gatedPlaying)
            #expect(!blockedPlay)
            #expect(gated.mode == .none)
            #expect(gated.frameIndex == 0)

            let startedPlay = gated.reconcile(policy: playing)
            #expect(startedPlay)
            let tickedPlay = gated.advanceTick()
            #expect(tickedPlay)
            let stoppedMidPlay = gated.reconcile(policy: gatedPlaying)
            #expect(!stoppedMidPlay)
            #expect(gated.mode == .none)
            #expect(gated.frameIndex == 0)
        }
    }

    @Test("ScenaIconPresenceController uses static reel tray template without NSStatusItem and excludes tray preview window")
    @MainActor
    func trayIconStateAndPreferredMainWindow() throws {
        let resourcesURL = repoResourcesURL()
        let checkRenderer = ScenaIconRenderer(resourcesURL: resourcesURL)
        #expect(!checkRenderer.hasLoadedFrames)
        let reelTray = checkRenderer.staticReelTrayImage()
        #expect(!checkRenderer.hasLoadedFrames)
        #expect(reelTray.isTemplate)
        #expect(reelTray.size == NSSize(width: 18, height: 18))
        #expect(reelTray !== checkRenderer.staticTrayFallbackImage())
        #expect(checkRenderer.staticReelTrayImage() === reelTray)

        let expectedFrame0 = try #require(checkRenderer.trayCGFrames().first)
        var reelRect = CGRect(origin: .zero, size: reelTray.size)
        let reelCG = try #require(reelTray.cgImage(forProposedRect: &reelRect, context: nil, hints: nil))
        #expect(reelCG.width == 36 && reelCG.height == 36)
        #expect(rgbaBytes(of: reelCG) == rgbaBytes(of: expectedFrame0))

        // Missing resources fall back to staticTrayFallbackImage().
        let missingRenderer = ScenaIconRenderer(resourcesURL: nil)
        #expect(missingRenderer.staticReelTrayImage() === missingRenderer.staticTrayFallbackImage())

        let controller = ScenaIconPresenceController(resourcesURL: resourcesURL)
        let idleImage = controller.trayIconState.trayImage
        #expect(idleImage.isTemplate)
        #expect(idleImage.size == NSSize(width: 18, height: 18))
        var idleRect = CGRect(origin: .zero, size: idleImage.size)
        let idleCG = try #require(idleImage.cgImage(forProposedRect: &idleRect, context: nil, hints: nil))
        #expect(idleCG.width == 36 && idleCG.height == 36)
        #expect(rgbaBytes(of: idleCG) == rgbaBytes(of: expectedFrame0))
        #expect(!controller.trayIconState.isPlaying)
        #expect(controller.trayIconState.statusText == ScenaLocalized.statusReady)

        controller.reconcile(isPlaying: true, reduceMotion: false, lowPowerMode: false)
        let playingImage = controller.trayIconState.trayImage
        #expect(playingImage.isTemplate)
        #expect(playingImage.size == NSSize(width: 18, height: 18))
        var playingRect = CGRect(origin: .zero, size: playingImage.size)
        let playingCG = try #require(playingImage.cgImage(forProposedRect: &playingRect, context: nil, hints: nil))
        #expect(playingCG.width == 36 && playingCG.height == 36)
        #expect(rgbaBytes(of: playingCG) == rgbaBytes(of: expectedFrame0))
        #expect(controller.trayIconState.isPlaying)
        #expect(controller.trayIconState.statusText == ScenaLocalized.statusPlaying)

        controller.reconcile(isPlaying: false, reduceMotion: false, lowPowerMode: false)
        #expect(controller.trayIconState.trayImage === idleImage)
        #expect(!controller.trayIconState.isPlaying)
        #expect(controller.trayIconState.statusText == ScenaLocalized.statusReady)
        controller.teardown()

        let preview = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        preview.identifier = NSUserInterfaceItemIdentifier("tray-popover-preview")
        preview.title = "Tray Preview"
        let main = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        main.title = ScenaLocalized.appName
        #expect(ScenaIconPresenceController.preferredMainWindow(in: [preview]) == nil)
        #expect(ScenaIconPresenceController.preferredMainWindow(in: [preview, main]) === main)
    }

    @Test("Playing animates strictly tray-only, switches styles live, stops on .off, and keeps Dock icon nil")
    @MainActor
    func trayImageStaticAcrossDockAnimationTicks() async throws {
        let resourcesURL = repoResourcesURL()
        let checkRenderer = ScenaIconRenderer(resourcesURL: resourcesURL)
        #expect(!checkRenderer.hasLoadedFrames)
        let checkReel = checkRenderer.staticReelTrayImage()
        #expect(!checkRenderer.hasLoadedFrames)
        #expect(checkReel !== checkRenderer.staticTrayFallbackImage())
        let expectedFrame0 = try #require(checkRenderer.trayCGFrames().first)

        let controller = ScenaIconPresenceController(resourcesURL: resourcesURL)
        defer { controller.teardown() }

        let idleTray = controller.trayIconState.trayImage
        #expect(idleTray.isTemplate)
        #expect(idleTray.size == NSSize(width: 18, height: 18))
        var idleRect = CGRect(origin: .zero, size: idleTray.size)
        let idleCG = try #require(idleTray.cgImage(forProposedRect: &idleRect, context: nil, hints: nil))
        #expect(idleCG.width == 36 && idleCG.height == 36)
        #expect(rgbaBytes(of: idleCG) == rgbaBytes(of: expectedFrame0))

        // Bind a real AppModel with dockAnimationEnabled=true and an audible playing source so
        // NSApplication.didHideNotification exercises the real syncFromSystem() path.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-icon-hide-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-icon-hide-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let app = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        app.trayAnimationStyle = .buildEcho
        let desc = WebChannelCatalog.netflix
        let _ = app.webChannelPool.webView(for: desc, pluginDirectoryURL: nil)
        defer { app.webChannelPool.releaseAllSessions() }
        app.webChannelPool.playbackStateProbe = { _ in .playing }
        app.webChannelPool.mediaActivityProbe = { _ in .init(playing: true, videoPlaying: true, audible: true) }
        app.webChannelPool.markChannelActive(desc.id)
        app.webChannelPool.handleMediaScriptMessage([
            "event": "playing",
            "playing": true,
            "audible": true
        ], for: desc.id)
        #expect(app.isAnyAudibleMediaPlaying)

        let trayImageDidMutate = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = controller.trayIconState.trayImage
        } onChange: {
            trayImageDidMutate.withLock { $0 = true }
        }

        let _ = NSApplication.shared
        controller.start(appModel: app)

        // Post didHideNotification and wait for the queued MainActor observer task to execute.
        NotificationCenter.default.post(name: NSApplication.didHideNotification, object: NSApp)
        try? await Task.sleep(for: .milliseconds(100))
        let systemSuppressed = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            || ProcessInfo.processInfo.isLowPowerModeEnabled
        #expect(controller.currentPolicy.motionSuppressed == systemSuppressed)
        if !systemSuppressed {
            #expect(controller.isAnimating)
        } else {
            // Fall back to explicit unsuppressed reconcile if test runner enforces Reduce Motion / Low Power.
            controller.reconcile(isPlaying: true, reduceMotion: false, lowPowerMode: false)
        }

        var seenTrayIDs: Set<ObjectIdentifier> = [ObjectIdentifier(controller.trayIconState.trayImage)]
        var duplicateReconciled = false
        for _ in 0..<80 {
            // Strictly tray-only: Dock icon override MUST remain nil on every tick.
            #expect(controller.currentDockImage == nil)
            let tray = controller.trayIconState.trayImage
            #expect(tray.isTemplate)
            #expect(tray.size == NSSize(width: 18, height: 18))
            var trayRect = CGRect(origin: .zero, size: tray.size)
            let trayCG = try #require(tray.cgImage(forProposedRect: &trayRect, context: nil, hints: nil))
            #expect(trayCG.width == 36 && trayCG.height == 36)
            seenTrayIDs.insert(ObjectIdentifier(tray))

            if seenTrayIDs.count >= 2 && !duplicateReconciled {
                let beforeDup = controller.trayIconState.trayImage
                controller.reconcile(isPlaying: true, reduceMotion: false, lowPowerMode: false)
                #expect(controller.trayIconState.trayImage === beforeDup)
                duplicateReconciled = true
            }
            if seenTrayIDs.count >= 4 && duplicateReconciled {
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }

        #expect(seenTrayIDs.count >= 4)
        #expect(duplicateReconciled)
        #expect(trayImageDidMutate.withLock { $0 })
        #expect(controller.currentDockImage == nil)

        // Live switch to Depth Shimmer swaps active style without overriding the Dock icon.
        app.trayAnimationStyle = .depthShimmer
        try? await Task.sleep(for: .milliseconds(120))
        #expect(controller.activeTrayStyle == .depthShimmer)
        #expect(controller.currentDockImage == nil)
        if !systemSuppressed {
            #expect(controller.isAnimating)
        }

        // Switching to .off stops animation immediately and restores static B1 Solid Crisp frame 0.
        app.trayAnimationStyle = .off
        try? await Task.sleep(for: .milliseconds(80))
        #expect(!controller.isAnimating)
        #expect(controller.currentDockImage == nil)
        #expect(controller.trayIconState.trayImage === idleTray)

        // Restore .buildEcho and pause playback cleanly.
        app.trayAnimationStyle = .buildEcho
        try? await Task.sleep(for: .milliseconds(80))
        if !systemSuppressed {
            #expect(controller.isAnimating)
        }

        // Pause playback and transition back to idle restores static reel frame 0 and clears Dock override.
        app.webChannelPool.handleMediaScriptMessage([
            "event": "pause",
            "playing": false
        ], for: desc.id)
        controller.reconcile(isPlaying: false, reduceMotion: false, lowPowerMode: false)
        #expect(controller.trayIconState.trayImage === idleTray)
        #expect(controller.currentTrayImage === idleTray)
        #expect(controller.currentDockImage == nil)
    }

    @Test("ScenaIconPresenceController suspends icon animation during fullscreen and resumes afterward")
    @MainActor
    func suspendsIconAnimationDuringFullScreen() async throws {
        #expect(ScenaIconPresenceController.hasActiveFullScreenWindow(in: [], presentationOptions: [.fullScreen]))
        #expect(!ScenaIconPresenceController.hasActiveFullScreenWindow(in: [], presentationOptions: []))

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-icon-fs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-icon-fs-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let app = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        app.trayAnimationStyle = .buildEcho
        let desc = WebChannelCatalog.netflix
        let _ = app.webChannelPool.webView(for: desc, pluginDirectoryURL: nil)
        defer { app.webChannelPool.releaseAllSessions() }
        app.webChannelPool.playbackStateProbe = { _ in .playing }
        app.webChannelPool.mediaActivityProbe = { _ in .init(playing: true, videoPlaying: true, audible: true) }
        app.webChannelPool.markChannelActive(desc.id)
        app.webChannelPool.handleMediaScriptMessage([
            "event": "playing",
            "playing": true,
            "audible": true
        ], for: desc.id)

        let controller = ScenaIconPresenceController(resourcesURL: repoResourcesURL())
        defer { controller.teardown() }
        let _ = NSApplication.shared
        controller.start(appModel: app)

        let systemSuppressed = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            || ProcessInfo.processInfo.isLowPowerModeEnabled
        controller.handleFullScreenStateChange(true)
        #expect(controller.currentPolicy.motionSuppressed)
        #expect(!controller.isAnimating)
        #expect(controller.currentDockImage == nil)

        controller.handleFullScreenStateChange(false)
        #expect(controller.currentPolicy.motionSuppressed == systemSuppressed)
        if !systemSuppressed {
            #expect(controller.isAnimating)
        }

        // Auxiliary window closing mid-fullscreen-transition must NOT clear fullscreen suspension.
        let mainWin = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let auxWin = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        let mainID = ObjectIdentifier(mainWin)
        let auxID = ObjectIdentifier(auxWin)
        controller.handleWillEnterFullScreen(windowID: mainID)
        #expect(controller.currentPolicy.motionSuppressed)
        controller.handleWindowWillClose(windowID: auxID, hadFullScreenStyle: false, windows: [mainWin, auxWin])
        #expect(controller.currentPolicy.motionSuppressed)

        // Direct fullscreen enter timeout helper clears fullscreen suspension cleanly.
        controller.handleFullScreenEnterTimeout(windowID: mainID, windows: [mainWin])
        #expect(controller.currentPolicy.motionSuppressed == systemSuppressed)

        // Real async timeout fires and clears fullscreen suspension when didEnterFullScreen never arrives.
        controller.handleWillEnterFullScreen(windowID: mainID, timeout: .milliseconds(30))
        #expect(controller.isAnyWindowFullScreen)
        #expect(controller.currentPolicy.motionSuppressed)
        for _ in 0..<40 {
            if !controller.isAnyWindowFullScreen && controller.currentPolicy.motionSuppressed == systemSuppressed {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!controller.isAnyWindowFullScreen)
        #expect(controller.currentPolicy.motionSuppressed == systemSuppressed)

        // Closing the window that was entering fullscreen clears fullscreen suspension.
        controller.handleWillEnterFullScreen(windowID: mainID)
        #expect(controller.currentPolicy.motionSuppressed)
        controller.handleWindowWillClose(windowID: mainID, hadFullScreenStyle: false, windows: [mainWin])
        #expect(controller.currentPolicy.motionSuppressed == systemSuppressed)
    }

    @Test("B-06: Hiding menu bar icon skips tray frame rendering and keeps Dock icon static nil")
    @MainActor
    func zeroTrayUpdatesWhenMenuBarIconHidden() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-icon-hidden-tray-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-icon-hidden-tray-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let app = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        app.showMenuBarIcon = false
        app.trayAnimationStyle = .buildEcho
        let desc = WebChannelCatalog.netflix
        let _ = app.webChannelPool.webView(for: desc, pluginDirectoryURL: nil)
        defer { app.webChannelPool.releaseAllSessions() }
        app.webChannelPool.playbackStateProbe = { _ in .playing }
        app.webChannelPool.mediaActivityProbe = { _ in .init(playing: true, videoPlaying: true, audible: true) }
        app.webChannelPool.markChannelActive(desc.id)
        app.webChannelPool.handleMediaScriptMessage([
            "event": "playing",
            "playing": true,
            "audible": true
        ], for: desc.id)

        let controller = ScenaIconPresenceController(resourcesURL: repoResourcesURL())
        defer { controller.teardown() }

        let trayImageDidMutate = OSAllocatedUnfairLock(initialState: false)
        let trayMetaDidMutate = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = controller.trayIconState.trayImage
        } onChange: {
            trayImageDidMutate.withLock { $0 = true }
        }
        withObservationTracking {
            _ = controller.trayIconState.isPlaying
            _ = controller.trayIconState.statusText
        } onChange: {
            trayMetaDidMutate.withLock { $0 = true }
        }

        let _ = NSApplication.shared
        controller.start(appModel: app)
        controller.reconcile(isPlaying: true, reduceMotion: false, lowPowerMode: false)
        try await Task.sleep(for: .milliseconds(120))

        #expect(controller.currentDockImage == nil)
        #expect(!controller.hasLoadedTrayFrames)
        #expect(controller.currentTrayImage == nil)
        #expect(!trayImageDidMutate.withLock { $0 })
        #expect(!trayMetaDidMutate.withLock { $0 })

        // Re-enabling menu bar icon mid-playback lazily loads tray frames and catches up cleanly.
        app.showMenuBarIcon = true
        controller.reconcile(isPlaying: true, reduceMotion: false, lowPowerMode: false)
        #expect(controller.hasLoadedTrayFrames)
        #expect(controller.currentTrayImage != nil)
        #expect(controller.currentDockImage == nil)
        #expect(controller.trayIconState.isPlaying)
        #expect(controller.trayIconState.statusText == ScenaLocalized.statusPlaying)

        // Static/idle ticks with tray animation disabled produce zero redundant trayImage writes.
        app.trayAnimationStyle = .off
        controller.reconcile(isPlaying: false, reduceMotion: true, lowPowerMode: false)
        let staticWriteFlag = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = controller.trayIconState.trayImage
        } onChange: {
            staticWriteFlag.withLock { $0 = true }
        }
        controller.reconcile(isPlaying: false, reduceMotion: true, lowPowerMode: false)
        controller.reconcile(isPlaying: true, reduceMotion: true, lowPowerMode: false)
        #expect(!staticWriteFlag.withLock { $0 })
        #expect(controller.currentDockImage == nil)
    }
}
