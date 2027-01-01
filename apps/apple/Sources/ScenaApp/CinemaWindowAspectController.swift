import AppKit
import Foundation
import Observation
import RatingsCore
import ScenaDesignSystem
import ScenaEngine

public enum WindowAspectFitMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case off
    case onVideoStart
    case fitAndLock

    public var id: String { rawValue }

    public static func parse(_ raw: String?) -> WindowAspectFitMode {
        guard let raw else { return .onVideoStart }
        return WindowAspectFitMode(rawValue: raw) ?? .onVideoStart
    }

    public var displayName: String {
        switch self {
        case .off: return ScenaLocalized.settingsWindowAspectFitOff
        case .onVideoStart: return ScenaLocalized.settingsWindowAspectFitOnVideoStart
        case .fitAndLock: return ScenaLocalized.settingsWindowAspectFitAndLock
        }
    }
}

/// Forwards all `NSWindowDelegate` selectors to SwiftUI's existing delegate while adding
/// aspect-locked live resize clamping (`windowWillResize`) and manual-resize detection.
@MainActor
private final class WindowResizeDelegateProxy: NSObject, NSWindowDelegate {
    nonisolated(unsafe) weak var previousDelegate: (any NSWindowDelegate)?
    weak var controller: CinemaWindowAspectController?

    init(previousDelegate: (any NSWindowDelegate)?, controller: CinemaWindowAspectController) {
        self.previousDelegate = previousDelegate
        self.controller = controller
        super.init()
    }

    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) {
            return true
        }
        return previousDelegate?.responds(to: aSelector) ?? false
    }

    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let previousDelegate, previousDelegate.responds(to: aSelector) {
            return previousDelegate
        }
        return super.forwardingTarget(for: aSelector)
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        if let win = notification.object as? NSWindow {
            controller?.handleWillStartLiveResize(window: win)
        }
        previousDelegate?.windowWillStartLiveResize?(notification)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        if let win = notification.object as? NSWindow {
            controller?.handleDidEndLiveResize(window: win)
        }
        previousDelegate?.windowDidEndLiveResize?(notification)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        if let constrained = controller?.constrainLiveResize(window: sender, proposedSize: frameSize) {
            return constrained
        }
        return previousDelegate?.windowWillResize?(sender, to: frameSize) ?? frameSize
    }
}

/// Pure-SwiftUI-compatible controller managing Cinema window aspect-ratio fitting,
/// `browseFrame` vs ephemeral `videoFittedFrame`, dynamic `minSize`, column-toggle
/// width compensation, and `fitAndLock` live resize constraints via Rust `window.*` ops.
@MainActor
@Observable
public final class CinemaWindowAspectController {
    public static let animationDuration: TimeInterval = 0.18
    public static let defaultMaxFillFraction: Double = 0.88
    public static let defaultEpsilon: Double = 0.01
    public static let titlebarFallbackHeight: CGFloat = ScenaTokens.Space.toolbarHeight
    public static let resizeEdgeTolerance: CGFloat = 24

    public struct StateSnapshot: Equatable, Sendable {
        public let isCinema: Bool
        public let hasMedia: Bool
        public let isAudioOnly: Bool
        public let displayWidth: Int?
        public let displayHeight: Int?
        public let aspectMode: AspectMode
        public let quarterTurns: Int
        public let sidebarVisible: Bool
        public let inspectorVisible: Bool
        public let sidebarWidth: CGFloat
        public let inspectorWidth: CGFloat
        public let mode: WindowAspectFitMode
        public let restoreOnLeaveVideo: Bool
        public let mediaIdentity: String?

        public init(
            isCinema: Bool,
            hasMedia: Bool,
            isAudioOnly: Bool,
            displayWidth: Int?,
            displayHeight: Int?,
            aspectMode: AspectMode,
            quarterTurns: Int,
            sidebarVisible: Bool,
            inspectorVisible: Bool,
            sidebarWidth: CGFloat? = nil,
            inspectorWidth: CGFloat? = nil,
            mode: WindowAspectFitMode,
            restoreOnLeaveVideo: Bool,
            mediaIdentity: String?
        ) {
            self.isCinema = isCinema
            self.hasMedia = hasMedia
            self.isAudioOnly = isAudioOnly
            self.displayWidth = displayWidth
            self.displayHeight = displayHeight
            self.aspectMode = aspectMode
            self.quarterTurns = quarterTurns
            self.sidebarVisible = sidebarVisible
            self.inspectorVisible = inspectorVisible
            self.sidebarWidth = sidebarWidth ?? ScenaTokens.Space.sidebarIdealWidth
            self.inspectorWidth = inspectorWidth ?? ScenaTokens.Space.inspectorWidth
            self.mode = mode
            self.restoreOnLeaveVideo = restoreOnLeaveVideo
            self.mediaIdentity = mediaIdentity
        }

        public var isCinemaVideoActive: Bool {
            isCinema && hasMedia && !isAudioOnly
        }
    }

    public private(set) var browseFrame: NSRect?
    public private(set) var isShowingFittedVideoFrame: Bool = false
    public private(set) var userManuallyResizedThisItem: Bool = false
    public private(set) var preferredStageArea: Double?
    public private(set) var lastFittedRatio: Double?
    public private(set) var lastFittedMediaIdentity: String?
    public private(set) var isCompactStageMinAllowed: Bool = false

    @ObservationIgnored private let geometryStore: WindowGeometryStore
    @ObservationIgnored private let bridgeProvider: () -> ScenaCoreBridge?
    @ObservationIgnored private weak var mainWindow: NSWindow?
    @ObservationIgnored private var delegateProxy: WindowResizeDelegateProxy?
    @ObservationIgnored private var lastSnapshot: StateSnapshot?
    @ObservationIgnored private var activeSuppressionToken: WindowGeometrySuppressionToken?
    @ObservationIgnored private var suppressionReleaseTask: Task<Void, Never>?
    @ObservationIgnored private var liveResizeAnchorRect: NSRect?
    @ObservationIgnored private var liveResizeDraggedEdge: ScenaDraggedEdge = .auto
    @ObservationIgnored private var isProgrammaticAnimating: Bool = false
    @ObservationIgnored private var reduceMotionProvider: () -> Bool = {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    public init(
        geometryStore: WindowGeometryStore,
        bridgeProvider: @escaping () -> ScenaCoreBridge? = { ScenaCoreBridge.shared }
    ) {
        self.geometryStore = geometryStore
        self.bridgeProvider = bridgeProvider
    }

    isolated deinit {
        suppressionReleaseTask?.cancel()
        detachWindow()
    }

    // MARK: - Window Attachment

    public func attach(window: NSWindow, reduceMotionProvider: (() -> Bool)? = nil) {
        if let reduceMotionProvider {
            self.reduceMotionProvider = reduceMotionProvider
        }
        guard mainWindow !== window else { return }
        detachWindow()
        mainWindow = window
        let existingDelegate = window.delegate
        if let existingProxy = existingDelegate as? WindowResizeDelegateProxy, existingProxy.controller === self {
            delegateProxy = existingProxy
        } else {
            let proxy = WindowResizeDelegateProxy(previousDelegate: existingDelegate, controller: self)
            delegateProxy = proxy
            window.delegate = proxy
        }
        if browseFrame == nil, !window.styleMask.contains(.fullScreen) {
            browseFrame = window.frame
        }
        if let snapshot = lastSnapshot {
            syncWindowMinSize(for: snapshot, on: window)
        }
    }

    public func detachWindow() {
        if let window = mainWindow, let proxy = delegateProxy, window.delegate === proxy {
            window.delegate = proxy.previousDelegate
        }
        delegateProxy = nil
        mainWindow = nil
        liveResizeAnchorRect = nil
    }

    public var shouldPersistCurrentMainFrame: Bool {
        !isShowingFittedVideoFrame && !isProgrammaticAnimating && !geometryStore.isPersistenceSuppressed
    }

    // MARK: - State Reconciliation

    public func updateState(_ snapshot: StateSnapshot) {
        let previous = lastSnapshot
        lastSnapshot = snapshot
        let nextCompactMin = snapshot.isCinemaVideoActive && !snapshot.sidebarVisible
        if isCompactStageMinAllowed != nextCompactMin {
            isCompactStageMinAllowed = nextCompactMin
        }

        guard let window = mainWindow else {
            handleLogicalStateTransitions(from: previous, to: snapshot, window: nil)
            return
        }

        let isFullScreen = window.styleMask.contains(.fullScreen)
        syncWindowMinSize(for: snapshot, on: window)

        let wasCinemaVideo = previous?.isCinemaVideoActive ?? false
        let isCinemaVideo = snapshot.isCinemaVideoActive

        if !wasCinemaVideo && isCinemaVideo {
            if !isFullScreen && !isShowingFittedVideoFrame {
                captureBrowseFrame(window.frame)
            }
            userManuallyResizedThisItem = false
            lastFittedRatio = nil
        }

        if snapshot.mediaIdentity != previous?.mediaIdentity {
            userManuallyResizedThisItem = false
            lastFittedRatio = nil
            lastFittedMediaIdentity = snapshot.mediaIdentity
        }

        if wasCinemaVideo && !isCinemaVideo {
            handleLeavingVideo(snapshot: snapshot, window: window, isFullScreen: isFullScreen)
            return
        }

        // Adjust outer window width on sidebar/inspector toggle during active video playback
        // so the video picture area is preserved instead of squeezed.
        if let previous, wasCinemaVideo && isCinemaVideo && !isFullScreen {
            var deltaWidth: CGFloat = 0
            if previous.sidebarVisible != snapshot.sidebarVisible {
                deltaWidth += snapshot.sidebarVisible ? snapshot.sidebarWidth : -snapshot.sidebarWidth
            }
            if previous.inspectorVisible != snapshot.inspectorVisible {
                deltaWidth += snapshot.inspectorVisible ? snapshot.inspectorWidth : -snapshot.inspectorWidth
            }
            if abs(deltaWidth) > 0.5, let screen = activeScreenWorkArea(for: window) {
                let rawAdjusted = Self.adjustedWindowRectForColumnToggle(
                    currentFrame: window.frame,
                    deltaWidth: deltaWidth,
                    workArea: screen
                )
                let minSize = window.minSize
                let clampedW = min(screen.width, max(minSize.width, rawAdjusted.width))
                let clampedH = min(screen.height, max(minSize.height, rawAdjusted.height))
                let clampedX = min(max(rawAdjusted.origin.x, screen.minX), screen.maxX - clampedW)
                let clampedY = min(max(rawAdjusted.origin.y, screen.minY), screen.maxY - clampedH)
                let adjusted = NSRect(x: clampedX.rounded(), y: clampedY.rounded(), width: clampedW.rounded(), height: clampedH.rounded())
                applyProgrammaticFrame(adjusted, on: window, keepsFittedState: isShowingFittedVideoFrame)
            }
        }

        guard isCinemaVideo, !isFullScreen else { return }

        if snapshot.mode != .off,
           let dw = snapshot.displayWidth,
           let dh = snapshot.displayHeight,
           dw > 0, dh > 0 {
            let needsAspectFit = previous?.isCinemaVideoActive != true
                || previous?.mediaIdentity != snapshot.mediaIdentity
                || previous?.displayWidth != snapshot.displayWidth
                || previous?.displayHeight != snapshot.displayHeight
                || previous?.aspectMode != snapshot.aspectMode
                || previous?.quarterTurns != snapshot.quarterTurns
                || (previous?.mode == .off && snapshot.mode != .off)
            if needsAspectFit {
                _ = performFit(snapshot: snapshot, policy: .preserveArea, force: false, on: window)
            }
        }
    }

    private func handleLogicalStateTransitions(from previous: StateSnapshot?, to snapshot: StateSnapshot, window: NSWindow?) {
        let wasCinemaVideo = previous?.isCinemaVideoActive ?? false
        if !wasCinemaVideo && snapshot.isCinemaVideoActive {
            userManuallyResizedThisItem = false
            lastFittedRatio = nil
        }
        if snapshot.mediaIdentity != previous?.mediaIdentity {
            userManuallyResizedThisItem = false
            lastFittedRatio = nil
            lastFittedMediaIdentity = snapshot.mediaIdentity
        }
        if wasCinemaVideo && !snapshot.isCinemaVideoActive {
            isShowingFittedVideoFrame = false
            lastFittedRatio = nil
            userManuallyResizedThisItem = false
        }
        _ = window
    }

    private func handleLeavingVideo(snapshot: StateSnapshot, window: NSWindow, isFullScreen: Bool) {
        let shouldRestore = snapshot.restoreOnLeaveVideo && isShowingFittedVideoFrame && !isFullScreen
        let frameToRestore = browseFrame
        isShowingFittedVideoFrame = false
        userManuallyResizedThisItem = false
        lastFittedRatio = nil

        if shouldRestore, let saved = frameToRestore {
            let screens = NSScreen.screens.map(\.visibleFrame)
            let targetScreen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            let minSize = NSSize(
                width: ScenaTokens.Space.windowMinWidth,
                height: ScenaTokens.Space.windowMinHeight
            )
            let clamped = Self.clampedBrowseFrame(
                saved,
                visibleScreens: screens,
                currentScreenWorkArea: targetScreen,
                minSize: minSize
            )
            applyProgrammaticFrame(clamped, on: window, keepsFittedState: false)
        }
    }

    // MARK: - Explicit Actions

    @discardableResult
    public func fitWindowToVideo(policy: ScenaSizingPolicy, snapshot: StateSnapshot) -> Bool {
        lastSnapshot = snapshot
        guard let window = mainWindow, !window.styleMask.contains(.fullScreen) else { return false }
        if !isShowingFittedVideoFrame {
            captureBrowseFrame(window.frame)
        }
        userManuallyResizedThisItem = false
        return performFit(snapshot: snapshot, policy: policy, force: true, on: window)
    }

    @discardableResult
    private func performFit(
        snapshot: StateSnapshot,
        policy: ScenaSizingPolicy,
        force: Bool,
        on window: NSWindow
    ) -> Bool {
        guard Self.shouldAutoFit(
            mode: snapshot.mode,
            isCinema: snapshot.isCinema,
            hasMedia: snapshot.hasMedia,
            isAudioOnly: snapshot.isAudioOnly,
            isFullScreen: window.styleMask.contains(.fullScreen),
            aspectMode: snapshot.aspectMode,
            userManuallyResizedThisItem: userManuallyResizedThisItem,
            force: force
        ) else {
            return false
        }
        guard let dw = snapshot.displayWidth,
              let dh = snapshot.displayHeight,
              dw > 0, dh > 0,
              let workArea = activeScreenWorkArea(for: window),
              let bridge = bridgeProvider() else {
            return false
        }

        let currentFrame = window.frame
        let contentRect = window.contentRect(forFrameRect: currentFrame)
        let titlebarHeight = max(0, currentFrame.height - contentRect.height)
        let chromeInsets = Self.computeChromeInsets(
            sidebarVisible: snapshot.sidebarVisible,
            sidebarWidth: snapshot.sidebarWidth,
            inspectorVisible: snapshot.inspectorVisible,
            inspectorWidth: snapshot.inspectorWidth,
            titlebarHeight: 0
        )
        let osBorderInsets = ScenaWindowSize(width: 0, height: Double(titlebarHeight))
        let minStage = Self.minimumStageSize(
            isCinemaVideoActive: snapshot.isCinemaVideoActive,
            sidebarVisible: snapshot.sidebarVisible
        )
        let maxFill: Double = (policy == .maxFit) ? 1.0 : Self.defaultMaxFillFraction
        let request = ScenaFitVideoAspectRequest(
            videoDw: Double(dw),
            videoDh: Double(dh),
            rotationDeg: snapshot.quarterTurns * 90,
            aspectOverride: force && snapshot.aspectMode == .fill ? nil : Self.aspectOverrideString(for: snapshot.aspectMode),
            cropRect: nil,
            currentWindowRect: Self.toWindowRect(currentFrame),
            chromeInsets: chromeInsets,
            osBorderInsets: osBorderInsets,
            workAreaRect: Self.toWindowRect(workArea),
            minStageSize: minStage,
            maxStageSize: nil,
            maxFillFraction: maxFill,
            sizingPolicy: policy,
            preferredStageArea: policy == .preserveArea ? preferredStageArea : nil,
            lastFittedRatio: force ? nil : lastFittedRatio,
            epsilon: Self.defaultEpsilon,
            force: force
        )
        guard let response = try? bridge.fitVideoAspect(request) else {
            return false
        }
        guard response.shouldResize else {
            return false
        }
        lastFittedRatio = response.effectiveRatio
        let targetRect = Self.toNSRect(response.targetWindowRect)
        applyProgrammaticFrame(targetRect, on: window, keepsFittedState: true)
        return true
    }

    // MARK: - Live Resize Delegation

    func handleWillStartLiveResize(window: NSWindow) {
        liveResizeAnchorRect = window.frame
        liveResizeDraggedEdge = Self.detectDraggedEdge(
            pointerLocation: NSEvent.mouseLocation,
            anchorRect: window.frame,
            cornerMargin: Self.resizeEdgeTolerance
        )
    }

    func handleDidEndLiveResize(window: NSWindow) {
        let anchor = liveResizeAnchorRect
        liveResizeAnchorRect = nil
        liveResizeDraggedEdge = .auto
        guard let snapshot = lastSnapshot,
              snapshot.isCinemaVideoActive,
              !window.styleMask.contains(.fullScreen),
              !isProgrammaticAnimating else {
            if let snapshot = lastSnapshot, !snapshot.isCinemaVideoActive, !window.styleMask.contains(.fullScreen) {
                captureBrowseFrame(window.frame)
            }
            return
        }
        let endFrame = window.frame
        if let anchor,
           abs(endFrame.width - anchor.width) < 1 && abs(endFrame.height - anchor.height) < 1 {
            return
        }
        userManuallyResizedThisItem = true
        let contentRect = window.contentRect(forFrameRect: endFrame)
        let chromeInsets = Self.computeChromeInsets(
            sidebarVisible: snapshot.sidebarVisible,
            sidebarWidth: snapshot.sidebarWidth,
            inspectorVisible: snapshot.inspectorVisible,
            inspectorWidth: snapshot.inspectorWidth,
            titlebarHeight: 0
        )
        let stageW = max(1.0, Double(contentRect.width) - chromeInsets.left - chromeInsets.right)
        let stageH = max(1.0, Double(contentRect.height) - chromeInsets.top - chromeInsets.bottom)
        preferredStageArea = stageW * stageH
    }

    func constrainLiveResize(window: NSWindow, proposedSize: NSSize) -> NSSize? {
        guard !isProgrammaticAnimating,
              let snapshot = lastSnapshot,
              snapshot.mode == .fitAndLock,
              snapshot.isCinemaVideoActive,
              snapshot.aspectMode != .fill,
              !window.styleMask.contains(.fullScreen),
              let ratio = effectiveRatio(for: snapshot),
              ratio.isFinite,
              ratio > 0,
              let workArea = activeScreenWorkArea(for: window),
              let bridge = bridgeProvider() else {
            return nil
        }

        let currentFrame = window.frame
        let anchor = liveResizeAnchorRect ?? currentFrame
        let contentRect = window.contentRect(forFrameRect: currentFrame)
        let titlebarHeight = max(0, currentFrame.height - contentRect.height)
        let chromeInsets = Self.computeChromeInsets(
            sidebarVisible: snapshot.sidebarVisible,
            sidebarWidth: snapshot.sidebarWidth,
            inspectorVisible: snapshot.inspectorVisible,
            inspectorWidth: snapshot.inspectorWidth,
            titlebarHeight: 0
        )
        let osBorderInsets = ScenaWindowSize(width: 0, height: Double(titlebarHeight))
        let minStage = Self.minimumStageSize(
            isCinemaVideoActive: snapshot.isCinemaVideoActive,
            sidebarVisible: snapshot.sidebarVisible
        )
        let proposedRect = ScenaWindowRect(
            x: Double(currentFrame.origin.x),
            y: Double(currentFrame.origin.y),
            width: Double(proposedSize.width),
            height: Double(proposedSize.height)
        )
        let req = ScenaConstrainResizeRequest(
            proposedWindowRect: proposedRect,
            draggedEdge: liveResizeDraggedEdge,
            effectiveRatio: ratio,
            chromeInsets: chromeInsets,
            osBorderInsets: osBorderInsets,
            workAreaRect: Self.toWindowRect(workArea),
            minStageSize: minStage,
            maxStageSize: nil,
            anchorWindowRect: Self.toWindowRect(anchor)
        )
        guard let resp = try? bridge.constrainWindowResize(req) else {
            return nil
        }
        return NSSize(
            width: resp.constrainedWindowRect.width,
            height: resp.constrainedWindowRect.height
        )
    }

    // MARK: - Helpers

    public func captureBrowseFrame(_ frame: NSRect) {
        browseFrame = frame
        geometryStore.saveMainFrame(frame)
    }

    private func syncWindowMinSize(for snapshot: StateSnapshot, on window: NSWindow) {
        let minStage = Self.minimumStageSize(
            isCinemaVideoActive: snapshot.isCinemaVideoActive,
            sidebarVisible: snapshot.sidebarVisible
        )
        let targetMin = NSSize(width: minStage.width, height: minStage.height)
        if window.minSize != targetMin {
            window.minSize = targetMin
        }
    }

    private func applyProgrammaticFrame(_ targetRect: NSRect, on window: NSWindow, keepsFittedState: Bool) {
        suppressionReleaseTask?.cancel()
        if activeSuppressionToken == nil {
            activeSuppressionToken = geometryStore.beginPersistenceSuppression()
        }
        isProgrammaticAnimating = true
        isShowingFittedVideoFrame = keepsFittedState

        let shouldAnimate = !reduceMotionProvider()
        if shouldAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.animationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().setFrame(targetRect, display: true)
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleSuppressionRelease()
                }
            }
        } else {
            window.setFrame(targetRect, display: true)
            scheduleSuppressionRelease()
        }
    }

    private func scheduleSuppressionRelease() {
        suppressionReleaseTask?.cancel()
        suppressionReleaseTask = Task { @MainActor [weak self] in
            // Outlive WindowGeometryBridge's 250ms debounce so programmatic frames never overwrite browseFrame.
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled else { return }
            self.isProgrammaticAnimating = false
            self.activeSuppressionToken?.release()
            self.activeSuppressionToken = nil
            self.suppressionReleaseTask = nil
        }
    }

    private func activeScreenWorkArea(for window: NSWindow) -> NSRect? {
        window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame
    }

    private func effectiveRatio(for snapshot: StateSnapshot) -> Double? {
        if let overrideRatio = snapshot.aspectMode.targetRatio {
            return overrideRatio
        }
        if let fitted = lastFittedRatio, fitted.isFinite, fitted > 0 {
            return fitted
        }
        guard let dw = snapshot.displayWidth, let dh = snapshot.displayHeight, dw > 0, dh > 0 else {
            return nil
        }
        let rot = ((snapshot.quarterTurns * 90) % 360 + 360) % 360
        if rot == 90 || rot == 270 {
            return Double(dh) / Double(dw)
        }
        return Double(dw) / Double(dh)
    }

    // MARK: - Pure Static Helpers (Unit-Testable)

    public static func minimumStageSize(isCinemaVideoActive: Bool, sidebarVisible: Bool) -> ScenaWindowSize {
        if isCinemaVideoActive && !sidebarVisible {
            return ScenaWindowSize(
                width: Double(ScenaTokens.Space.cinemaStageMinWidth),
                height: Double(ScenaTokens.Space.cinemaStageMinHeight)
            )
        }
        return ScenaWindowSize(
            width: Double(ScenaTokens.Space.windowMinWidth),
            height: Double(ScenaTokens.Space.windowMinHeight)
        )
    }

    public static func computeChromeInsets(
        sidebarVisible: Bool,
        sidebarWidth: CGFloat,
        inspectorVisible: Bool,
        inspectorWidth: CGFloat,
        titlebarHeight: CGFloat
    ) -> ScenaWindowInsets {
        ScenaWindowInsets(
            left: sidebarVisible ? Double(max(0, sidebarWidth)) : 0,
            right: inspectorVisible ? Double(max(0, inspectorWidth)) : 0,
            top: Double(max(0, titlebarHeight)),
            bottom: 0
        )
    }

    public static func computeOSBorderInsets(frameRect: NSRect, contentRect: NSRect) -> ScenaWindowSize {
        ScenaWindowSize(
            width: Double(max(0, frameRect.width - contentRect.width)),
            height: Double(max(0, frameRect.height - contentRect.height))
        )
    }

    public static func shouldAutoFit(
        mode: WindowAspectFitMode,
        isCinema: Bool,
        hasMedia: Bool,
        isAudioOnly: Bool,
        isFullScreen: Bool,
        aspectMode: AspectMode,
        userManuallyResizedThisItem: Bool,
        force: Bool
    ) -> Bool {
        if isFullScreen || !isCinema || !hasMedia || isAudioOnly {
            return false
        }
        if force {
            return true
        }
        guard mode != .off, aspectMode != .fill, !userManuallyResizedThisItem else {
            return false
        }
        return true
    }

    public static func aspectOverrideString(for mode: AspectMode) -> String? {
        switch mode {
        case .fit: return nil
        case .fill: return "fill"
        case .r16x9: return "16:9"
        case .r4x3: return "4:3"
        case .r21x9: return "21:9"
        case .r235x1: return "2.35:1"
        }
    }

    public static func adjustedWindowRectForColumnToggle(
        currentFrame: NSRect,
        deltaWidth: CGFloat,
        workArea: NSRect
    ) -> NSRect {
        let newWidth = min(workArea.width, max(1, currentFrame.width + deltaWidth))
        let widthChange = newWidth - currentFrame.width
        var newX = currentFrame.origin.x - (widthChange * 0.5)
        let maxX = workArea.maxX - newWidth
        newX = min(max(newX, workArea.minX), maxX)
        let newHeight = min(currentFrame.height, workArea.height)
        let newY = min(max(currentFrame.origin.y, workArea.minY), workArea.maxY - newHeight)
        return NSRect(x: newX.rounded(), y: newY.rounded(), width: newWidth.rounded(), height: newHeight.rounded())
    }

    public static func clampedBrowseFrame(
        _ frame: NSRect,
        visibleScreens: [NSRect],
        currentScreenWorkArea: NSRect?,
        minSize: NSSize
    ) -> NSRect {
        let fallback = currentScreenWorkArea ?? visibleScreens.first ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let base = WindowGeometryStore.clampedFrame(
            frame,
            visibleScreens: visibleScreens,
            mainScreenVisible: fallback,
            minSize: minSize,
            fixedSize: nil
        )
        let targetScreen = visibleScreens.first(where: { $0.intersects(base) }) ?? fallback
        let w = min(base.width, targetScreen.width)
        let h = min(base.height, targetScreen.height)
        let x = min(max(base.origin.x, targetScreen.minX), targetScreen.maxX - w)
        let y = min(max(base.origin.y, targetScreen.minY), targetScreen.maxY - h)
        return NSRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
    }

    public static func detectDraggedEdge(
        pointerLocation: NSPoint,
        anchorRect: NSRect,
        cornerMargin: CGFloat = resizeEdgeTolerance
    ) -> ScenaDraggedEdge {
        let nearLeft = abs(pointerLocation.x - anchorRect.minX) <= cornerMargin
        let nearRight = abs(pointerLocation.x - anchorRect.maxX) <= cornerMargin
        let nearBottom = abs(pointerLocation.y - anchorRect.minY) <= cornerMargin
        let nearTop = abs(pointerLocation.y - anchorRect.maxY) <= cornerMargin
        if nearLeft && nearTop { return .topLeft }
        if nearRight && nearTop { return .topRight }
        if nearLeft && nearBottom { return .bottomLeft }
        if nearRight && nearBottom { return .bottomRight }
        if nearLeft { return .left }
        if nearRight { return .right }
        if nearTop { return .top }
        if nearBottom { return .bottom }
        return .auto
    }

    public static func miniPlayerFittedFrame(
        displayWidth: Int,
        displayHeight: Int,
        rotationDeg: Int = 0,
        aspectOverride: String? = nil,
        currentFrame: NSRect,
        osBorderInsets: ScenaWindowSize,
        workArea: NSRect,
        bridge: ScenaCoreBridge? = ScenaCoreBridge.shared
    ) -> NSRect? {
        guard displayWidth > 0, displayHeight > 0, let bridge else { return nil }
        let req = ScenaFitVideoAspectRequest(
            videoDw: Double(displayWidth),
            videoDh: Double(displayHeight),
            rotationDeg: rotationDeg,
            aspectOverride: aspectOverride,
            currentWindowRect: toWindowRect(currentFrame),
            chromeInsets: .zero,
            osBorderInsets: osBorderInsets,
            workAreaRect: toWindowRect(workArea),
            minStageSize: ScenaWindowSize(
                width: Double(ScenaTokens.Space.miniMinWidth),
                height: Double(ScenaTokens.Space.miniMinHeight)
            ),
            maxStageSize: ScenaWindowSize(
                width: Double(ScenaTokens.Space.hudMaxWidth),
                height: Double(ScenaTokens.Space.settingsMinHeight)
            ),
            maxFillFraction: 1.0,
            sizingPolicy: .preserveArea,
            force: false
        )
        guard let resp = try? bridge.fitVideoAspect(req), resp.shouldResize else { return nil }
        return toNSRect(resp.targetWindowRect)
    }

    public static func miniPlayerAudioFrame(currentFrame: NSRect, workArea: NSRect) -> NSRect {
        let w = min(ScenaTokens.Space.miniDefaultWidth, workArea.width)
        let h = min(ScenaTokens.Space.miniMinHeight, workArea.height)
        let rawX = currentFrame.midX - w * 0.5
        let rawY = currentFrame.midY - h * 0.5
        let x = min(max(rawX, workArea.minX), workArea.maxX - w)
        let y = min(max(rawY, workArea.minY), workArea.maxY - h)
        return NSRect(x: x.rounded(), y: y.rounded(), width: w.rounded(), height: h.rounded())
    }

    public static func toWindowRect(_ rect: NSRect) -> ScenaWindowRect {
        ScenaWindowRect(
            x: Double(rect.origin.x),
            y: Double(rect.origin.y),
            width: Double(rect.size.width),
            height: Double(rect.size.height)
        )
    }

    public static func toNSRect(_ rect: ScenaWindowRect) -> NSRect {
        NSRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }
}
