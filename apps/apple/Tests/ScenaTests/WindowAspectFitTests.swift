import AppKit
import Foundation
import RatingsCore
@testable import ScenaApp
import ScenaDesignSystem
@testable import ScenaEngine
import Testing

@Suite("Wave 2 Window Aspect Fit & Auto-Crop Tests")
struct WindowAspectFitTests {
    private func makeKeyEvent(
        keyCode: UInt16,
        chars: String,
        modifiers: NSEvent.ModifierFlags = []
    ) -> NSEvent {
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

    @Test("ScenaCoreBridge round-trips window.fit_video_aspect across policies, rotation, crop, fill, and epsilon")
    func coreBridgeFitVideoAspect() throws {
        let bridge = try ScenaCoreBridge.requireShared()

        // 16:9 from square window preserving area
        let fitReq = ScenaFitVideoAspectRequest(
            videoDw: 1920,
            videoDh: 1080,
            currentWindowRect: ScenaWindowRect(x: 400, y: 100, width: 800, height: 800),
            workAreaRect: ScenaWindowRect(x: 0, y: 0, width: 1920, height: 1080),
            minStageSize: ScenaWindowSize(
                width: Double(ScenaTokens.Space.cinemaStageMinWidth),
                height: Double(ScenaTokens.Space.cinemaStageMinHeight)
            )
        )
        let fitRes = try bridge.fitVideoAspect(fitReq)
        #expect(fitRes.shouldResize)
        #expect(fitRes.reason == "fitted")
        let actualRatio = fitRes.targetStageSize.width / fitRes.targetStageSize.height
        #expect(abs(actualRatio - (16.0 / 9.0)) < 0.01)

        // Fill mode skips resize
        let fillReq = ScenaFitVideoAspectRequest(
            videoDw: 1920,
            videoDh: 800,
            aspectOverride: "fill",
            currentWindowRect: ScenaWindowRect(x: 200, y: 100, width: 1280, height: 720),
            workAreaRect: ScenaWindowRect(x: 0, y: 0, width: 1920, height: 1080),
            minStageSize: ScenaWindowSize(width: 380, height: 240)
        )
        let fillRes = try bridge.fitVideoAspect(fillReq)
        #expect(!fillRes.shouldResize)
        #expect(fillRes.reason == "fill_mode")

        // ABR epsilon skips tiny change unless forced
        let epsReq = ScenaFitVideoAspectRequest(
            videoDw: 1920,
            videoDh: 1080,
            currentWindowRect: ScenaWindowRect(x: 200, y: 100, width: 1280, height: 720),
            workAreaRect: ScenaWindowRect(x: 0, y: 0, width: 1920, height: 1080),
            minStageSize: ScenaWindowSize(width: 380, height: 240),
            lastFittedRatio: 1.77,
            epsilon: 0.01,
            force: false
        )
        let epsRes = try bridge.fitVideoAspect(epsReq)
        #expect(!epsRes.shouldResize)
        #expect(epsRes.reason == "within_epsilon")

        // Rotation 90° turns 16:9 into portrait 9:16 using relaxed minWidth 380
        let rotReq = ScenaFitVideoAspectRequest(
            videoDw: 1920,
            videoDh: 1080,
            rotationDeg: 90,
            currentWindowRect: ScenaWindowRect(x: 400, y: 200, width: 640, height: 640),
            workAreaRect: ScenaWindowRect(x: -1920, y: 0, width: 1920, height: 1080),
            minStageSize: ScenaWindowSize(width: 380, height: 240),
            sizingPolicy: .preserveArea,
            force: true
        )
        let rotRes = try bridge.fitVideoAspect(rotReq)
        #expect(rotRes.shouldResize)
        #expect(rotRes.effectiveRatio < 1.0)
        #expect(rotRes.targetWindowRect.x >= -1920)
        #expect(rotRes.targetWindowRect.x + rotRes.targetWindowRect.width <= 0)

        // Chrome + OS border insets preserved in outer window rect for 1x
        let scale1xReq = ScenaFitVideoAspectRequest(
            videoDw: 640,
            videoDh: 360,
            currentWindowRect: ScenaWindowRect(x: 100, y: 100, width: 900, height: 700),
            chromeInsets: ScenaWindowInsets(left: 248, right: 0, top: 0, bottom: 0),
            osBorderInsets: ScenaWindowSize(width: 0, height: 28),
            workAreaRect: ScenaWindowRect(x: 0, y: 0, width: 1920, height: 1080),
            minStageSize: ScenaWindowSize(width: 380, height: 240),
            sizingPolicy: .scale1x,
            force: true
        )
        let scale1xRes = try bridge.fitVideoAspect(scale1xReq)
        #expect(scale1xRes.targetStageSize.width == 640)
        #expect(scale1xRes.targetStageSize.height == 360)
        #expect(scale1xRes.targetWindowRect.width == 888)
        #expect(scale1xRes.targetWindowRect.height == 388)
    }

    @Test("ScenaCoreBridge round-trips window.constrain_resize preserving anchor edge")
    func coreBridgeConstrainResize() throws {
        let bridge = try ScenaCoreBridge.requireShared()
        let anchor = ScenaWindowRect(x: 200, y: 200, width: 1000, height: 500)
        let req = ScenaConstrainResizeRequest(
            proposedWindowRect: ScenaWindowRect(x: 200, y: 200, width: 800, height: 700),
            draggedEdge: .right,
            effectiveRatio: 2.0,
            chromeInsets: ScenaWindowInsets(left: 0, right: 0, top: 0, bottom: 0),
            osBorderInsets: ScenaWindowSize(width: 0, height: 28),
            workAreaRect: ScenaWindowRect(x: 0, y: 0, width: 1920, height: 1080),
            minStageSize: ScenaWindowSize(width: 380, height: 240),
            anchorWindowRect: anchor
        )
        let res = try bridge.constrainWindowResize(req)
        #expect(res.constrainedWindowRect.x == anchor.x)
        #expect(res.stageSize.width == 800)
        #expect(res.stageSize.height == 400)
        #expect(res.constrainedWindowRect.height == 428)
        #expect(!res.clampedByMinBounds)
    }

    @Test("WindowGeometryStore suppression token prevents fitted frames from overwriting browseFrame")
    func geometryStoreSuppressionToken() {
        let suite = "com.scenaplayer.tests.window-fit-geom.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = WindowGeometryStore(defaults: defaults)
        let screen = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let browseFrame = NSRect(x: 120, y: 120, width: 1240, height: 760)
        let fittedFrame = NSRect(x: 400, y: 100, width: 420, height: 740)

        store.saveMainFrame(browseFrame)
        let outer = store.beginPersistenceSuppression()
        #expect(store.isPersistenceSuppressed)
        store.saveMainFrame(fittedFrame)

        store.withPersistenceSuppressed {
            #expect(store.isPersistenceSuppressed)
            store.saveMainFrame(NSRect(x: 50, y: 50, width: 380, height: 675))
        }
        // Still suppressed until outer token releases.
        #expect(store.isPersistenceSuppressed)
        store.saveMainFrame(fittedFrame)

        outer.release()
        #expect(!store.isPersistenceSuppressed)

        let loaded = store.loadMainFrame(
            visibleScreens: [screen],
            mainScreenVisible: screen,
            minSize: NSSize(width: 880, height: 560)
        )
        #expect(loaded == browseFrame)

        // Writes resume after token release.
        let updatedBrowse = NSRect(x: 150, y: 140, width: 1280, height: 800)
        store.saveMainFrame(updatedBrowse)
        let reloaded = store.loadMainFrame(
            visibleScreens: [screen],
            mainScreenVisible: screen,
            minSize: NSSize(width: 880, height: 560)
        )
        #expect(reloaded == updatedBrowse)
    }

    @Test("Browse-frame restore clamps across disconnected and negative-coordinate monitors")
    @MainActor
    func browseFrameClampingAndHelpers() {
        let laptop = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let externalLeft = NSRect(x: -1920, y: 0, width: 1920, height: 1080)
        let minBrowse = NSSize(
            width: ScenaTokens.Space.windowMinWidth,
            height: ScenaTokens.Space.windowMinHeight
        )

        // Off-screen frame from disconnected display centers inside active display.
        let offscreen = NSRect(x: 3200, y: 200, width: 1200, height: 760)
        let restored = CinemaWindowAspectController.clampedBrowseFrame(
            offscreen,
            visibleScreens: [laptop],
            currentScreenWorkArea: laptop,
            minSize: minBrowse
        )
        #expect(laptop.contains(restored))
        #expect(restored.size == offscreen.size)

        // Frame on negative-coordinate secondary monitor stays clamped cleanly inside it.
        let secondaryFrame = NSRect(x: -2000, y: 100, width: 1600, height: 900)
        let clampedSecondary = CinemaWindowAspectController.clampedBrowseFrame(
            secondaryFrame,
            visibleScreens: [laptop, externalLeft],
            currentScreenWorkArea: externalLeft,
            minSize: minBrowse
        )
        #expect(externalLeft.contains(clampedSecondary))

        // Relaxed minSize only when Cinema video active and sidebar collapsed.
        let relaxed = CinemaWindowAspectController.minimumStageSize(isCinemaVideoActive: true, sidebarVisible: false)
        #expect(relaxed.width == Double(ScenaTokens.Space.cinemaStageMinWidth))
        #expect(relaxed.height == Double(ScenaTokens.Space.cinemaStageMinHeight))
        let browseMinSidebarOpen = CinemaWindowAspectController.minimumStageSize(isCinemaVideoActive: true, sidebarVisible: true)
        #expect(browseMinSidebarOpen.width == Double(ScenaTokens.Space.windowMinWidth))
        #expect(browseMinSidebarOpen.height == Double(ScenaTokens.Space.windowMinHeight))
        let browseMinLibrary = CinemaWindowAspectController.minimumStageSize(isCinemaVideoActive: false, sidebarVisible: false)
        #expect(browseMinLibrary.width == Double(ScenaTokens.Space.windowMinWidth))

        // Column toggle widens/shrinks window clamped to screen.
        let expanded = CinemaWindowAspectController.adjustedWindowRectForColumnToggle(
            currentFrame: NSRect(x: 300, y: 100, width: 960, height: 540),
            deltaWidth: 248,
            workArea: laptop
        )
        #expect(expanded.width == 1208)
        #expect(laptop.contains(expanded))

        // Auto-fit guards
        #expect(!CinemaWindowAspectController.shouldAutoFit(mode: .onVideoStart, isCinema: true, hasMedia: true, isAudioOnly: true, isFullScreen: false, aspectMode: .fit, userManuallyResizedThisItem: false, force: false))
        #expect(!CinemaWindowAspectController.shouldAutoFit(mode: .onVideoStart, isCinema: true, hasMedia: true, isAudioOnly: false, isFullScreen: true, aspectMode: .fit, userManuallyResizedThisItem: false, force: true))
        #expect(!CinemaWindowAspectController.shouldAutoFit(mode: .onVideoStart, isCinema: true, hasMedia: true, isAudioOnly: false, isFullScreen: false, aspectMode: .fill, userManuallyResizedThisItem: false, force: false))
        #expect(!CinemaWindowAspectController.shouldAutoFit(mode: .onVideoStart, isCinema: true, hasMedia: true, isAudioOnly: false, isFullScreen: false, aspectMode: .fit, userManuallyResizedThisItem: true, force: false))
        #expect(CinemaWindowAspectController.shouldAutoFit(mode: .off, isCinema: true, hasMedia: true, isAudioOnly: false, isFullScreen: false, aspectMode: .fit, userManuallyResizedThisItem: true, force: true))

        // Dragged edge detection
        let anchor = NSRect(x: 100, y: 100, width: 800, height: 500)
        #expect(CinemaWindowAspectController.detectDraggedEdge(pointerLocation: NSPoint(x: 900, y: 350), anchorRect: anchor) == .right)
        #expect(CinemaWindowAspectController.detectDraggedEdge(pointerLocation: NSPoint(x: 100, y: 600), anchorRect: anchor) == .topLeft)
        #expect(CinemaWindowAspectController.detectDraggedEdge(pointerLocation: NSPoint(x: 500, y: 100), anchorRect: anchor) == .bottom)

        // Mini-player audio collapse & portrait fit bounds
        let audioFrame = CinemaWindowAspectController.miniPlayerAudioFrame(
            currentFrame: NSRect(x: 100, y: 100, width: 600, height: 480),
            workArea: laptop
        )
        #expect(audioFrame.width == ScenaTokens.Space.miniDefaultWidth)
        #expect(audioFrame.height == ScenaTokens.Space.miniMinHeight)

        let portraitMini = CinemaWindowAspectController.miniPlayerFittedFrame(
            displayWidth: 1080,
            displayHeight: 1920,
            currentFrame: NSRect(x: 200, y: 200, width: 420, height: 236),
            osBorderInsets: ScenaWindowSize(width: 0, height: 0),
            workArea: laptop
        )
        #expect(portraitMini != nil)
        if let portraitMini {
            #expect(portraitMini.width >= ScenaTokens.Space.miniMinWidth)
            #expect(portraitMini.height <= ScenaTokens.Space.settingsMinHeight)
            #expect(portraitMini.height > portraitMini.width)
        }
    }

    @Test("CropDetectStabilityFilter enforces 5-frame agreement, 2px tolerance, and 40% min area")
    func cropDetectStabilityFilter() {
        var filter = CropDetectStabilityFilter()
        let letterbox = VideoCropRect(x: 0, y: 140, width: 1920, height: 800)
        let jittered = VideoCropRect(x: 0, y: 142, width: 1920, height: 798)
        let jumped = VideoCropRect(x: 0, y: 160, width: 1920, height: 760)
        let tiny = VideoCropRect(x: 500, y: 400, width: 400, height: 300) // ~5.8% area

        #expect(CropDetectStabilityFilter.parseCropString("1920:800:0:140") == letterbox)
        #expect(letterbox.mpvCropString == "1920x800+0+140")
        let parsedJSON = CropDetectStabilityFilter.parseMetadataJSON(
            #"{"lavfi.cropdetect.x":"0","lavfi.cropdetect.y":"140","lavfi.cropdetect.w":"1920","lavfi.cropdetect.h":"800"}"#
        )
        #expect(parsedJSON == letterbox)

        // First 4 matching frames (within 2px tolerance) do not commit yet.
        #expect(filter.ingest(rect: letterbox, frameWidth: 1920, frameHeight: 1080) == nil)
        #expect(filter.ingest(rect: jittered, frameWidth: 1920, frameHeight: 1080) == nil)
        #expect(filter.ingest(rect: letterbox, frameWidth: 1920, frameHeight: 1080) == nil)
        #expect(filter.ingest(rect: jittered, frameWidth: 1920, frameHeight: 1080) == nil)
        // Frame 5 commits!
        #expect(filter.ingest(rect: letterbox, frameWidth: 1920, frameHeight: 1080) == letterbox)
        #expect(filter.activeCropRect == letterbox)

        // Repeat within 2px does not re-emit.
        #expect(filter.ingest(rect: jittered, frameWidth: 1920, frameHeight: 1080) == nil)

        // < 40% active area is rejected and resets candidate count.
        #expect(filter.ingest(rect: tiny, frameWidth: 1920, frameHeight: 1080) == nil)
        #expect(filter.consecutiveMatchCount == 0)

        // Sudden > 2px jump starts a new 5-frame confirmation run.
        for _ in 0..<4 {
            #expect(filter.ingest(rect: jumped, frameWidth: 1920, frameHeight: 1080) == nil)
        }
        #expect(filter.ingest(rect: jumped, frameWidth: 1920, frameHeight: 1080) == jumped)

        let full = VideoCropRect(x: 0, y: 0, width: 1920, height: 1080)
        #expect(full.isFullFrame(frameWidth: 1920, frameHeight: 1080))
        #expect(!letterbox.isFullFrame(frameWidth: 1920, frameHeight: 1080))
    }

    @Test("Window-fit keyboard shortcuts map cleanly with zero conflicts")
    @MainActor
    func shortcutMappings() {
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 3, chars: "F", modifiers: .shift), scope: .cinema) == .fitWindowToVideo)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 3, chars: "F", modifiers: .shift), scope: .miniPlayer) == .fitWindowToVideo)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 3, chars: "F", modifiers: .shift), scope: .tubeWall) == nil)

        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 8, chars: "C", modifiers: .shift), scope: .cinema) == .toggleAutoCropBlackBars)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 8, chars: "C", modifiers: .shift), scope: .miniPlayer) == nil)

        // A-B loop clear moved to Shift+X so Shift+C has zero conflict.
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 7, chars: "X", modifiers: .shift), scope: .cinema) == .clearABLoop)

        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 18, chars: "1", modifiers: [.command, .option]), scope: .cinema) == .actualVideoSize)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 19, chars: "2", modifiers: [.command, .option]), scope: .cinema) == .doubleVideoSize)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 18, chars: "1", modifiers: [.command, .option]), scope: .miniPlayer) == .actualVideoSize)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 19, chars: "2", modifiers: [.command, .option]), scope: .miniPlayer) == .doubleVideoSize)
        #expect(TheaterKeyboardMonitor.mapEvent(makeKeyEvent(keyCode: 18, chars: "1", modifiers: [.command, .option]), scope: .tubeWall) == nil)
    }

    @Test("AppModel persists Wave 2 window-fit preferences with Spina defaults")
    @MainActor
    func appModelPreferencePersistence() {
        let suite = "com.scenaplayer.tests.window-fit-prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-winfit-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tmpDir)
        }

        let app1 = AppModel(arguments: ["scena"], appSupportDir: tmpDir, userDefaults: defaults)
        #expect(app1.windowAspectFitMode == .onVideoStart)
        #expect(app1.restoreWindowOnLeaveVideo)
        #expect(!app1.autoCropBlackBars)

        app1.windowAspectFitMode = .fitAndLock
        app1.restoreWindowOnLeaveVideo = false
        app1.autoCropBlackBars = true
        #expect(app1.session.autoCropBlackBarsEnabled)

        let app2 = AppModel(arguments: ["scena"], appSupportDir: tmpDir, userDefaults: defaults)
        #expect(app2.windowAspectFitMode == .fitAndLock)
        #expect(!app2.restoreWindowOnLeaveVideo)
        #expect(app2.autoCropBlackBars)
        #expect(app2.session.autoCropBlackBarsEnabled)

        // Ensure all Wave 2 localized accessors resolve cleanly.
        #expect(!ScenaLocalized.settingsWindowAspectFit.isEmpty)
        #expect(!ScenaLocalized.settingsWindowAspectFitAndLock.isEmpty)
        #expect(!ScenaLocalized.settingsAutoCropBlackBarsDesc.isEmpty)
        #expect(!ScenaLocalized.menuFitWindowToVideo.isEmpty)
        #expect(!ScenaLocalized.osdWindowFitted.isEmpty)
        #expect(!ScenaLocalized.osdAutoCropOn.isEmpty)
        #expect(!ScenaLocalized.osdAutoCropOff.isEmpty)
        #expect(!ScenaLocalized.shortcutsActualVideoSize.isEmpty)
        #expect(!ScenaLocalized.shortcutsDoubleVideoSize.isEmpty)
    }
}
