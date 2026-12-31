import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore

extension LibMPVBackend {
    // MARK: - Surface Lifecycle

    /// Attaches a `PlayerLayerContainerView` surface pair (GPU `MPVVideoLayer` + SW `CALayer`).
    /// Safe to call before or after `load(...)`. Tracks owner identity so a closing view never
    /// clobbers a newly attached owner (e.g. Cinema <-> Mini-Player handoff).
    public func isSurfaceAttached(owner: AnyObject) -> Bool {
        attachedOwner === owner && activeSurfaceToken != 0
    }

    @discardableResult
    public func attachSurface(
        glLayer: MPVVideoLayer,
        softwareLayer: CALayer,
        owner: AnyObject,
        aspectFill: Bool = false,
        forceSoftware: Bool = false
    ) -> UInt64 {
        if forceSoftware {
            isSWFallbackActive = true
        }
        let sameOwner = (attachedOwner === owner && activeSurfaceToken != 0 && attachedGLLayer === glLayer && attachedSWLayer === softwareLayer)
        lastVideoAspectFitMode = !aspectFill
        if sameOwner {
            syncLayerVisibilityAndGravity()
            return activeSurfaceToken
        }

        if let prevGL = attachedGLLayer {
            prevGL.bridge = nil
            prevGL.onOpenGLUnavailable = nil
            if let prevSW = attachedSWLayer {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                prevSW.contents = nil
                CATransaction.commit()
            }
            renderBridge.detachRenderContext()
        }

        surfaceOwnershipGeneration &+= 1
        activeSurfaceToken = surfaceOwnershipGeneration
        videoRestoreAttempts = 0
        attachedOwner = owner
        attachedGLLayer = glLayer
        attachedSWLayer = softwareLayer

        glLayer.bridge = renderBridge
        let weakBox = weakSelfBox
        glLayer.onOpenGLUnavailable = { reason in
            weakBox.value?.fallbackToSoftwareRendering(reason: reason)
        }

        syncLayerVisibilityAndGravity()

        if let loader, let handle = mpvHandle {
            syncSWFallbackFlagWithRenderBridge()
            let forceSW = MPVRenderBridge.shouldForceSoftwareRender() || isSWFallbackActive
            if !renderBridge.hasBoundHandle() {
                renderBridge.bind(loader: loader, mpvHandle: handle, forceSW: forceSW)
            }
            if forceSW {
                isSWFallbackActive = true
                if renderBridge.ensureSoftwareContext() {
                    logActiveRenderBackend(.software)
                }
                syncLayerVisibilityAndGravity()
                flushPendingLoadIfNeeded()
                if hasFileLoaded {
                    restoreVideoTrackIfNeeded(loader: loader, handle: handle)
                }
                scheduleSoftwareFrameRender()
            } else {
                renderBridge.markNeedsRedraw()
                glLayer.setNeedsDisplay()
            }
        }
        return activeSurfaceToken
    }

    func syncSWFallbackFlagWithRenderBridge() {
        switch renderBridge.activeBackendKind {
        case .software:
            isSWFallbackActive = true
        case .openGL:
            isSWFallbackActive = false
        case .none:
            break
        }
    }

    public func detachSurface(owner: AnyObject, token: UInt64? = nil) {
        if let token, token != activeSurfaceToken {
            return
        }
        guard attachedOwner == nil || attachedOwner === owner else { return }
        attachedGLLayer?.bridge = nil
        attachedGLLayer?.onOpenGLUnavailable = nil
        if let sw = attachedSWLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sw.contents = nil
            CATransaction.commit()
        }
        attachedOwner = nil
        attachedGLLayer = nil
        attachedSWLayer = nil
        activeSurfaceToken = 0
        videoRestoreAttempts = 0
        renderBridge.detachRenderContext()
        NotificationCenter.default.post(name: Self.surfaceDetachedNotification, object: self)
    }

    public func updateSurfaceAspectFill(_ aspectFill: Bool) {
        lastVideoAspectFitMode = !aspectFill
        syncLayerVisibilityAndGravity()
        if isSWFallbackActive {
            scheduleSoftwareFrameRender()
        } else {
            renderBridge.markNeedsRedraw()
            attachedGLLayer?.setNeedsDisplay()
        }
    }

    public func notifySurfaceDidResize(size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        swDrawResizeFallback = size
        if isSWFallbackActive {
            scheduleSoftwareFrameRender()
        } else {
            renderBridge.markNeedsRedraw()
            attachedGLLayer?.setNeedsDisplay()
        }
    }

    func syncLayerVisibilityAndGravity() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let gl = attachedGLLayer {
            gl.isHidden = isSWFallbackActive
        }
        if let sw = attachedSWLayer {
            sw.isHidden = !isSWFallbackActive
            sw.contentsGravity = lastVideoAspectFitMode ? .resizeAspect : .resizeAspectFill
        }
        CATransaction.commit()
    }

    func fallbackToSoftwareRendering(reason: String) {
        guard !isSWFallbackActive else { return }
        isSWFallbackActive = true
        renderBridge.forceSoftwareMode()
        if let loader, let handle = mpvHandle {
            if !renderBridge.hasBoundHandle() {
                renderBridge.bind(loader: loader, mpvHandle: handle, forceSW: true)
            }
            _ = renderBridge.ensureSoftwareContext()
            logActiveRenderBackend(.software)
            flushPendingLoadIfNeeded()
            if hasFileLoaded {
                restoreVideoTrackIfNeeded(loader: loader, handle: handle)
            }
        }
        syncLayerVisibilityAndGravity()
        scheduleSoftwareFrameRender()
        _ = reason
    }

    func logActiveRenderBackend(_ kind: MPVRenderBackendKind) {
        guard ProcessInfo.processInfo.environment["SCENA_MPV_LOG_BACKEND"] == "1" else { return }
        fputs("[ScenaMPV] activeRenderBackend=\(kind.rawValue)\n", stderr)
        fflush(stderr)
    }

    func handleRenderFrameAvailable() {
        if isSWFallbackActive {
            scheduleSoftwareFrameRender()
        } else if let gl = attachedGLLayer {
            gl.setNeedsDisplay()
        }
    }

    func emitFirstFrameIfNeeded() {
        guard hasFileLoaded, loadGeneration > 0, didEmitFirstFrameForGeneration != loadGeneration else {
            return
        }
        didEmitFirstFrameForGeneration = loadGeneration
        if !lastObservedBuffering {
            startupDeadlineTask?.cancel()
            startupDeadlineTask = nil
        }
        delegate?.engineDidRenderFirstFrame()
    }

    func scheduleSoftwareFrameRender() {
        guard isSWFallbackActive, !swRenderScheduled, attachedSWLayer != nil else { return }
        swRenderScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.swRenderScheduled = false
            self.renderAttachedSoftwareLayer()
        }
    }

    func renderAttachedSoftwareLayer() {
        guard isSWFallbackActive, let swLayer = attachedSWLayer, mpvHandle != nil else { return }
        let scale = max(1.0, swLayer.contentsScale)
        let rawSize = swLayer.bounds.size.width > 1 && swLayer.bounds.size.height > 1
            ? swLayer.bounds.size
            : swDrawResizeFallback
        let width = max(64, min(3840, Int((rawSize.width * scale).rounded())))
        let height = max(64, min(2160, Int((rawSize.height * scale).rounded())))
        guard let image = renderBridge.renderSoftwareFrame(width: width, height: height, requireUpdateFrame: true) else {
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        swLayer.contentsGravity = lastVideoAspectFitMode ? .resizeAspect : .resizeAspectFill
        swLayer.contents = image
        CATransaction.commit()
    }

    func isAttachedWindowVisibleToCompositor() -> Bool {
        guard let view = attachedOwner as? NSView else {
            return attachedOwner != nil
        }
        guard let window = view.window else {
            return false
        }
        return window.isVisible
            && !window.isMiniaturized
            && window.occlusionState.contains(.visible)
    }

    nonisolated static func shouldFlushPendingLoadWithoutOpenGLContext(
        hasAttachedOwner: Bool,
        isWindowVisible: Bool,
        isAppHidden: Bool,
        elapsedSeconds: Double
    ) -> Bool {
        if !hasAttachedOwner { return true }
        if isAppHidden || !isWindowVisible { return true }
        return elapsedSeconds >= 3.0
    }

    /// Captures the current clean video frame (without subtitles) from libmpv via `screenshot-to-file`.
    public func captureCurrentFrame() -> CGImage? {
        guard let loader, let handle = mpvHandle, hasFileLoaded else { return nil }
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-mpv-shot-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        let rc = loader.command(handle, ["screenshot-to-file", tmpURL.path, "video"])
        guard rc >= 0,
              let src = CGImageSourceCreateWithURL(tmpURL as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        return cg
    }

    /// Headless software frame capture helper (used by automated tests & offscreen fallback).
    /// Creates an offscreen `MPV_RENDER_API_TYPE_SW` context if no render context is active yet.
    public func renderSoftwareFrame(width: Int, height: Int) -> CGImage? {
        guard let loader, let handle = mpvHandle else { return nil }
        let hadContext = renderBridge.isRenderReady
        if !renderBridge.hasBoundHandle() {
            renderBridge.bind(loader: loader, mpvHandle: handle, forceSW: true)
        }
        if !hadContext {
            guard renderBridge.ensureSoftwareContext() else { return nil }
            syncSWFallbackFlagWithRenderBridge()
            logActiveRenderBackend(.software)
            flushPendingLoadIfNeeded()
            if hasFileLoaded {
                restoreVideoTrackIfNeeded(loader: loader, handle: handle)
            }
        } else {
            syncSWFallbackFlagWithRenderBridge()
            flushPendingLoadIfNeeded()
        }
        let image = renderBridge.renderSoftwareFrame(width: width, height: height, requireUpdateFrame: true)
        return image
    }

    func handleRenderContextCreated() {
        syncSWFallbackFlagWithRenderBridge()
        syncLayerVisibilityAndGravity()
        let kind = renderBridge.activeBackendKind
        if kind != .none {
            logActiveRenderBackend(kind)
        }
        guard let loader, let handle = mpvHandle, currentURL != nil else { return }
        if pendingLoad != nil {
            flushPendingLoadIfNeeded()
            return
        }
        if hasFileLoaded {
            restoreVideoTrackIfNeeded(loader: loader, handle: handle)
        } else {
            didCreateRenderContextAfterLoad = true
        }
    }

    func restoreVideoTrackIfNeeded(loader: LibMPVLoader, handle: OpaquePointer) {
        // libmpv disables or fails to open vo=libmpv when no render context is active yet
        // or after mpv_render_context_free runs (render.h).
        guard !isRestoringVideoOutput,
              renderBridge.isRenderReady,
              videoRestoreAttempts < 2 else {
            return
        }
        let currentVid = loader.getPropertyInt64(handle, name: "vid") ?? 0
        let voConfigured = loader.getPropertyFlag(handle, name: "vo-configured") ?? false
        if currentVid > 0 && voConfigured {
            return
        }
        videoRestoreAttempts += 1
        didCreateRenderContextAfterLoad = false
        isRestoringVideoOutput = true
        defer { isRestoringVideoOutput = false }

        _ = loader.setPropertyString(handle, name: "vid", value: "no")
        _ = loader.setPropertyString(handle, name: "vid", value: "auto")
        if (loader.getPropertyInt64(handle, name: "vid") ?? 0) > 0,
           (loader.getPropertyFlag(handle, name: "vo-configured") ?? false) {
            return
        }
        guard let url = currentURL else { return }
        let target = url.isFileURL ? url.path : url.absoluteString
        let savedTime = loader.getPropertyDouble(handle, name: "time-pos") ?? lastKnownTime
        let savedPaused = loader.getPropertyFlag(handle, name: "pause") ?? isPausedFlag
        didEmitEOFForCurrentLoad = false
        let args = Self.loadFileCommandArgs(apiVersion: loader.clientAPIVersionRaw, target: target, startAt: savedTime)
        _ = loader.command(handle, args)
        _ = loader.setPropertyFlag(handle, name: "pause", value: savedPaused)
    }

}
