import AppKit
import CoreGraphics
import Darwin
import Foundation
import OpenGL
import os
import QuartzCore

/// Active libmpv rendering backend for macOS.
public enum MPVRenderBackendKind: String, Sendable, Equatable {
    case openGL = "opengl"
    case software = "sw"
    case none = "none"
}

/// Loads OpenGL symbols dynamically from macOS OpenGL.framework for `mpv_opengl_init_params`.
enum MPVGLProcLoader {
    private typealias GLGetIntegervFn = @convention(c) (UInt32, UnsafeMutablePointer<Int32>) -> Void

    private static let glDrawFramebufferBinding: UInt32 = 0x8CA6
    private static let glViewport: UInt32 = 0x0BA2

    private nonisolated(unsafe) static let frameworkHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY | RTLD_LOCAL)
    }()

    private static let getIntegervFn: GLGetIntegervFn? = {
        guard let handle = frameworkHandle, let sym = dlsym(handle, "glGetIntegerv") else {
            return nil
        }
        return unsafeBitCast(sym, to: GLGetIntegervFn.self)
    }()

    static let getProcAddress: MPVGetProcAddressFn = { _, name in
        guard let handle = MPVGLProcLoader.frameworkHandle else { return nil }
        return dlsym(handle, name)
    }

    static func currentDrawFramebuffer() -> Int32 {
        var fbo: Int32 = 0
        getIntegervFn?(glDrawFramebufferBinding, &fbo)
        return fbo
    }

    static func currentViewportSize() -> (width: Int32, height: Int32) {
        var vp: (Int32, Int32, Int32, Int32) = (0, 0, 0, 0)
        withUnsafeMutablePointer(to: &vp) { ptr in
            ptr.withMemoryRebound(to: Int32.self, capacity: 4) { ints in
                getIntegervFn?(glViewport, ints)
            }
        }
        return (vp.2, vp.3)
    }
}

/// Thread-safe callback box used for `mpv_render_context_set_update_callback` so libmpv's
/// background thread never dereferences a freed Swift object or acquires the render mutex.
private final class MPVRenderCallbackBox: @unchecked Sendable {
    private struct State {
        var active: Bool = true
        var pendingFrame: Bool = false
        var handler: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(handler: @escaping @Sendable () -> Void) {
        state.withLock { $0.handler = handler }
    }

    func fire() {
        let handler: (@Sendable () -> Void)? = state.withLock { st in
            guard st.active else { return nil }
            st.pendingFrame = true
            return st.handler
        }
        handler?()
    }

    func consumePendingFrame() -> Bool {
        state.withLock { st in
            let pending = st.pendingFrame
            st.pendingFrame = false
            return pending
        }
    }

    func markPendingFrame() {
        state.withLock { $0.pendingFrame = true }
    }

    func deactivate() {
        state.withLock { st in
            st.active = false
            st.pendingFrame = false
            st.handler = nil
        }
    }
}

private let mpvRenderUpdateThunk: LibMPVLoader.RenderUpdateCallbackFn = { rawCtx in
    guard let rawCtx else { return }
    let box = Unmanaged<MPVRenderCallbackBox>.fromOpaque(rawCtx).takeUnretainedValue()
    box.fire()
}

/// Thread-safe owner for a single `mpv_render_context` (OpenGL primary or SW fallback).
/// Guarantees:
/// 1. At most one `mpv_render_*` call runs at a time (`renderLock`).
/// 2. `mpv_render_context_set_update_callback(nil, nil)` + `mpv_render_context_free`
///    ALWAYS run (with the matching CGL context current for OpenGL) BEFORE
///    `mpv_terminate_destroy` destroys the mpv core.
public final class MPVRenderBridge: @unchecked Sendable {
    private struct ContextState {
        var loader: LibMPVLoader?
        var mpvHandle: OpaquePointer?
        var renderContext: OpaquePointer?
        var backendKind: MPVRenderBackendKind = .none
        var cglContext: CGLContextObj?
        var isHDRFloatContext: Bool = false
        var callbackBox: MPVRenderCallbackBox?
        var callbackOpaque: UnsafeMutableRawPointer?
        var forceSW: Bool = false
        var swBuffer: UnsafeMutableRawPointer?
        var swBufferBytes: Int = 0
        var swWidth: Int = 0
        var swHeight: Int = 0
        var swStride: Int = 0
        var didScheduleUpdate: Bool = false
        var pendingOpenGLFrame: Bool = false
        var pendingOpenGLRedraw: Bool = false
        var pendingSWRedraw: Bool = false
    }

    private let lock = NSRecursiveLock()
    private var state = ContextState()
    private let onFrameAvailable: @Sendable () -> Void
    private let onFrameRendered: @Sendable () -> Void
    private let onOpenGLInitFailure: @Sendable (String) -> Void
    private let onContextCreated: @Sendable () -> Void

    public var activeBackendKind: MPVRenderBackendKind {
        lock.lock()
        defer { lock.unlock() }
        return state.backendKind
    }

    public static let glRGBA8InternalFormat: Int32 = 0x8058
    public static let glRGBA16FInternalFormat: Int32 = 0x881A

    public static func fboInternalFormat(isHDRFloatContext: Bool) -> Int32 {
        isHDRFloatContext ? glRGBA16FInternalFormat : glRGBA8InternalFormat
    }

    static func pixelFormatUsesColorFloat(_ pf: CGLPixelFormatObj, virtualScreenCount: GLint = 1) -> Bool {
        let count = max(1, Int(virtualScreenCount))
        for vs in 0..<count {
            var isFloat: GLint = 0
            if CGLDescribePixelFormat(pf, GLint(vs), kCGLPFAColorFloat, &isFloat) == kCGLNoError, isFloat != 0 {
                return true
            }
        }
        return false
    }

    static func contextSupportsColorFloat(_ ctx: CGLContextObj) -> Bool {
        guard let pf = CGLGetPixelFormat(ctx) else { return false }
        var vs: GLint = 0
        let screen = (CGLGetVirtualScreen(ctx, &vs) == kCGLNoError) ? vs : 0
        var isFloat: GLint = 0
        return CGLDescribePixelFormat(pf, screen, kCGLPFAColorFloat, &isFloat) == kCGLNoError && isFloat != 0
    }

    public var isRenderReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state.renderContext != nil
    }

    public var isHDRFloatContext: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state.isHDRFloatContext
    }

    public static func shouldForceSoftwareRender(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        let raw = environment["SCENA_FORCE_SW_RENDER"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw == "1" || raw?.lowercased() == "true"
    }

    public init(
        onFrameAvailable: @escaping @Sendable () -> Void,
        onFrameRendered: @escaping @Sendable () -> Void = {},
        onOpenGLInitFailure: @escaping @Sendable (String) -> Void,
        onContextCreated: @escaping @Sendable () -> Void = {}
    ) {
        self.onFrameAvailable = onFrameAvailable
        self.onFrameRendered = onFrameRendered
        self.onOpenGLInitFailure = onOpenGLInitFailure
        self.onContextCreated = onContextCreated
    }

    deinit {
        detach()
        freeSWBuffer()
    }

    /// Associates a live `mpv_handle` with this bridge. Does NOT create a GL context yet;
    /// OpenGL contexts are created inside `CAOpenGLLayer.draw` where CGL is current.
    public func bind(loader: LibMPVLoader, mpvHandle: OpaquePointer, forceSW: Bool) {
        lock.lock()
        defer { lock.unlock() }
        detachLocked()
        state.loader = loader
        state.mpvHandle = mpvHandle
        state.forceSW = forceSW
    }

    public func hasBoundHandle() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return state.loader != nil && state.mpvHandle != nil
    }

    public func hasPendingOrNeedsOpenGLInit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard state.loader != nil, state.mpvHandle != nil, !state.forceSW else {
            return false
        }
        if state.renderContext == nil {
            return true
        }
        guard state.backendKind == .openGL, let ctx = state.renderContext, let loader = state.loader else {
            return false
        }
        if state.pendingOpenGLFrame {
            return true
        }
        let callbackPending = state.callbackBox?.consumePendingFrame() == true
        let flags = loader.renderContextUpdateFn(ctx)
        if (flags & MPVRenderUpdateFlag.frame) != 0 {
            state.pendingOpenGLFrame = true
            return true
        }
        if callbackPending {
            state.pendingOpenGLRedraw = true
            return true
        }
        return state.pendingOpenGLRedraw
    }

    public func markNeedsRedraw() {
        lock.lock()
        state.pendingOpenGLRedraw = true
        state.pendingSWRedraw = true
        state.callbackBox?.markPendingFrame()
        lock.unlock()
    }

    /// Ensures the `MPV_RENDER_API_TYPE_OPENGL` context is initialized for `cglContext` (must be current)
    /// and renders the current video frame into the currently bound Core Animation FBO.
    public func drawOpenGL(
        cglContext: CGLContextObj,
        fallbackWidth: Int32,
        fallbackHeight: Int32,
        reportSwap: Bool = true,
        isHDRFloat: Bool? = nil
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let loader = state.loader, let mpv = state.mpvHandle, !state.forceSW else {
            return false
        }

        let resolvedHDRFloat = isHDRFloat ?? Self.contextSupportsColorFloat(cglContext)

        if state.renderContext == nil {
            if !createOpenGLContextLocked(
                loader: loader,
                mpv: mpv,
                cglContext: cglContext,
                isHDRFloat: resolvedHDRFloat
            ) {
                return false
            }
        }

        guard state.backendKind == .openGL,
              state.cglContext == cglContext,
              let renderCtx = state.renderContext else {
            return false
        }

        state.isHDRFloatContext = resolvedHDRFloat
        let updateFlags = loader.renderContextUpdateFn(renderCtx)
        let latchedFrame = state.pendingOpenGLFrame
        state.pendingOpenGLFrame = false
        state.pendingOpenGLRedraw = false
        state.pendingSWRedraw = false
        let hasNewFrame = latchedFrame || (updateFlags & MPVRenderUpdateFlag.frame) != 0
        let currentFBO = MPVGLProcLoader.currentDrawFramebuffer()
        let vp = MPVGLProcLoader.currentViewportSize()
        let width = vp.width > 0 ? vp.width : max(1, fallbackWidth)
        let height = vp.height > 0 ? vp.height : max(1, fallbackHeight)
        let internalFormat = Self.fboInternalFormat(isHDRFloatContext: resolvedHDRFloat)

        var fbo = MPVOpenGLFBO(fbo: currentFBO, w: width, h: height, internalFormat: internalFormat)
        var flipY: Int32 = 1
        var blockForTarget: Int32 = 0

        let rc: Int32 = withUnsafeMutablePointer(to: &fbo) { fboPtr in
            withUnsafeMutablePointer(to: &flipY) { flipPtr in
                withUnsafeMutablePointer(to: &blockForTarget) { blockPtr in
                    var params: [MPVRenderParam] = [
                        MPVRenderParam(type: MPVRenderParamType.openGLFBO, data: UnsafeMutableRawPointer(fboPtr)),
                        MPVRenderParam(type: MPVRenderParamType.flipY, data: UnsafeMutableRawPointer(flipPtr)),
                        MPVRenderParam(type: MPVRenderParamType.blockForTargetTime, data: UnsafeMutableRawPointer(blockPtr)),
                        MPVRenderParam(type: MPVRenderParamType.invalid, data: nil)
                    ]
                    return params.withUnsafeMutableBufferPointer { buf in
                        loader.renderContextRenderFn(renderCtx, UnsafeMutableRawPointer(buf.baseAddress))
                    }
                }
            }
        }
        if reportSwap {
            loader.renderContextReportSwapFn(renderCtx)
        }
        if rc >= 0 && hasNewFrame {
            let renderedCB = onFrameRendered
            DispatchQueue.main.async {
                renderedCB()
            }
        }
        return rc >= 0
    }

    public func reportSwap() {
        lock.lock()
        defer { lock.unlock() }
        guard let loader = state.loader,
              let renderCtx = state.renderContext,
              state.backendKind == .openGL else {
            return
        }
        loader.renderContextReportSwapFn(renderCtx)
    }

    private func createOpenGLContextLocked(
        loader: LibMPVLoader,
        mpv: OpaquePointer,
        cglContext: CGLContextObj,
        isHDRFloat: Bool
    ) -> Bool {
        var created: OpaquePointer?
        var initParams = MPVOpenGLInitParams(
            getProcAddress: MPVGLProcLoader.getProcAddress,
            getProcAddressCtx: nil
        )
        let rc: Int32 = MPVRenderAPIType.openGL.withCString { apiCStr in
            withUnsafeMutablePointer(to: &initParams) { initPtr in
                var params: [MPVRenderParam] = [
                    MPVRenderParam(type: MPVRenderParamType.apiType, data: UnsafeMutableRawPointer(mutating: apiCStr)),
                    MPVRenderParam(type: MPVRenderParamType.openGLInitParams, data: UnsafeMutableRawPointer(initPtr)),
                    MPVRenderParam(type: MPVRenderParamType.invalid, data: nil)
                ]
                return params.withUnsafeMutableBufferPointer { buf in
                    loader.renderContextCreateFn(&created, mpv, UnsafeMutableRawPointer(buf.baseAddress))
                }
            }
        }
        guard rc >= 0, let renderCtx = created else {
            let reason = "mpv_render_context_create(opengl): \(loader.errorDescription(rc)) (\(rc))"
            state.forceSW = true
            let failCallback = onOpenGLInitFailure
            DispatchQueue.main.async {
                failCallback(reason)
            }
            return false
        }

        state.renderContext = renderCtx
        state.backendKind = .openGL
        state.cglContext = cglContext
        state.isHDRFloatContext = isHDRFloat
        installUpdateCallbackLocked(loader: loader, renderCtx: renderCtx)
        let createdCB = onContextCreated
        DispatchQueue.main.async {
            createdCB()
        }
        return true
    }

    /// Pure state transition helper used by unit tests to verify the `canDraw` -> `drawOpenGL` frame latch.
    static func latchOpenGLFrameFlag(currentLatched: Bool, updateFlags: UInt64) -> Bool {
        currentLatched || (updateFlags & MPVRenderUpdateFlag.frame) != 0
    }

    static func consumeOpenGLFrameFlag(currentLatched: Bool, updateFlags: UInt64) -> (hasNewFrame: Bool, nextLatched: Bool) {
        let hasNew = currentLatched || (updateFlags & MPVRenderUpdateFlag.frame) != 0
        return (hasNew, false)
    }

    /// Creates the `MPV_RENDER_API_TYPE_SW` context if no render context exists yet.
    /// Returns `false` if an OpenGL context is currently active or creation fails.
    @discardableResult
    public func ensureSoftwareContext() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let loader = state.loader, let mpv = state.mpvHandle else {
            return false
        }
        if let _ = state.renderContext {
            return state.backendKind == .software
        }
        return createSoftwareContextLocked(loader: loader, mpv: mpv)
    }

    private func createSoftwareContextLocked(loader: LibMPVLoader, mpv: OpaquePointer) -> Bool {
        var created: OpaquePointer?
        let rc: Int32 = MPVRenderAPIType.sw.withCString { apiCStr in
            var params: [MPVRenderParam] = [
                MPVRenderParam(type: MPVRenderParamType.apiType, data: UnsafeMutableRawPointer(mutating: apiCStr)),
                MPVRenderParam(type: MPVRenderParamType.invalid, data: nil)
            ]
            return params.withUnsafeMutableBufferPointer { buf in
                loader.renderContextCreateFn(&created, mpv, UnsafeMutableRawPointer(buf.baseAddress))
            }
        }
        guard rc >= 0, let renderCtx = created else {
            return false
        }
        state.renderContext = renderCtx
        state.backendKind = .software
        state.cglContext = nil
        state.isHDRFloatContext = false
        installUpdateCallbackLocked(loader: loader, renderCtx: renderCtx)
        let createdCB = onContextCreated
        DispatchQueue.main.async {
            createdCB()
        }
        return true
    }

    /// Renders a single frame into a 64-byte-aligned BGRA buffer and returns an immutable `CGImage`.
    /// Uses `noneSkipFirst | byteOrder32Little` so `[B, G, R, A/0]` never darkens on uninitialized alpha bytes.
    public func renderSoftwareFrame(width: Int, height: Int, drainUpdate: Bool = true, requireUpdateFrame: Bool = false) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }

        guard let loader = state.loader, let mpv = state.mpvHandle else {
            return nil
        }
        if state.renderContext == nil {
            guard createSoftwareContextLocked(loader: loader, mpv: mpv) else {
                return nil
            }
        }
        guard state.backendKind == .software, let renderCtx = state.renderContext else {
            return nil
        }

        var hasNewFrame = false
        let forcedSWRedraw = state.pendingSWRedraw
        state.pendingSWRedraw = false
        if drainUpdate {
            let callbackPending = state.callbackBox?.consumePendingFrame() == true
            let updateFlags = loader.renderContextUpdateFn(renderCtx)
            hasNewFrame = (updateFlags & MPVRenderUpdateFlag.frame) != 0
            if requireUpdateFrame && !hasNewFrame && !forcedSWRedraw && !callbackPending {
                return nil
            }
        } else if requireUpdateFrame && !forcedSWRedraw {
            return nil
        }

        let alignedStride = ((width * 4 + 63) / 64) * 64
        let neededBytes = alignedStride * height
        if state.swBuffer == nil || state.swBufferBytes < neededBytes {
            freeSWBufferLocked()
            var allocated: UnsafeMutableRawPointer?
            let err = posix_memalign(&allocated, 64, neededBytes)
            guard err == 0, let ptr = allocated else { return nil }
            state.swBuffer = ptr
            state.swBufferBytes = neededBytes
        }
        state.swWidth = width
        state.swHeight = height
        state.swStride = alignedStride
        guard let dstPtr = state.swBuffer else { return nil }
        memset(dstPtr, 0, neededBytes)

        var sizePair: (Int32, Int32) = (Int32(width), Int32(height))
        var strideValue: Int = alignedStride
        var blockForTarget: Int32 = 0

        let rc: Int32 = "bgra".withCString { fmtCStr in
            withUnsafeMutablePointer(to: &sizePair) { sizePtr in
                withUnsafeMutablePointer(to: &strideValue) { stridePtr in
                    withUnsafeMutablePointer(to: &blockForTarget) { blockPtr in
                        var params: [MPVRenderParam] = [
                            MPVRenderParam(type: MPVRenderParamType.swSize, data: UnsafeMutableRawPointer(sizePtr)),
                            MPVRenderParam(type: MPVRenderParamType.swFormat, data: UnsafeMutableRawPointer(mutating: fmtCStr)),
                            MPVRenderParam(type: MPVRenderParamType.swStride, data: UnsafeMutableRawPointer(stridePtr)),
                            MPVRenderParam(type: MPVRenderParamType.swPointer, data: dstPtr),
                            MPVRenderParam(type: MPVRenderParamType.blockForTargetTime, data: UnsafeMutableRawPointer(blockPtr)),
                            MPVRenderParam(type: MPVRenderParamType.invalid, data: nil)
                        ]
                        return params.withUnsafeMutableBufferPointer { buf in
                            loader.renderContextRenderFn(renderCtx, UnsafeMutableRawPointer(buf.baseAddress))
                        }
                    }
                }
            }
        }
        guard rc >= 0 else { return nil }
        if hasNewFrame {
            let renderedCB = onFrameRendered
            DispatchQueue.main.async {
                renderedCB()
            }
        }

        let copied = Data(bytes: dstPtr, count: neededBytes)
        guard let provider = CGDataProvider(data: copied as CFData) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: alignedStride,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    public func consumePendingFrame() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return state.callbackBox?.consumePendingFrame() ?? false
    }

    public func forceSoftwareMode() {
        lock.lock()
        defer { lock.unlock() }
        if state.backendKind == .openGL {
            detachRenderContextLocked()
        }
        state.forceSW = true
    }

    public func detachOpenGLContext(matching cglContext: CGLContextObj) {
        lock.lock()
        defer { lock.unlock() }
        if state.backendKind == .openGL, state.cglContext == cglContext {
            detachRenderContextLocked()
        }
    }

    /// Frees only the active `mpv_render_context` (leaving the bound `mpv_handle` alive so
    /// a new surface owner can attach). Safe to call repeatedly.
    public func detachRenderContext() {
        lock.lock()
        defer { lock.unlock() }
        detachRenderContextLocked()
    }

    /// Frees the active `mpv_render_context` AND clears the bound `mpv_handle`.
    /// MUST be called before `mpv_terminate_destroy`.
    public func detach() {
        lock.lock()
        defer { lock.unlock() }
        detachLocked()
    }

    private func detachLocked() {
        detachRenderContextLocked()
        state.loader = nil
        state.mpvHandle = nil
    }

    private func detachRenderContextLocked() {
        let renderCtx = state.renderContext
        let loader = state.loader
        let kind = state.backendKind
        let cglCtx = state.cglContext
        let box = state.callbackBox
        let opaque = state.callbackOpaque

        state.renderContext = nil
        state.backendKind = .none
        state.cglContext = nil
        state.isHDRFloatContext = false
        state.callbackBox = nil
        state.callbackOpaque = nil
        state.pendingOpenGLFrame = false
        state.pendingOpenGLRedraw = false
        state.pendingSWRedraw = false

        box?.deactivate()

        if let renderCtx, let loader {
            let prevCGL = (kind == .openGL) ? CGLGetCurrentContext() : nil
            if kind == .openGL, let cglCtx {
                CGLSetCurrentContext(cglCtx)
            }
            loader.renderContextSetUpdateCallbackFn(renderCtx, nil, nil)
            loader.renderContextFreeFn(renderCtx)
            if kind == .openGL {
                CGLSetCurrentContext(prevCGL)
            }
        }

        if let opaque {
            Unmanaged<MPVRenderCallbackBox>.fromOpaque(opaque).release()
        }
    }

    private func installUpdateCallbackLocked(loader: LibMPVLoader, renderCtx: OpaquePointer) {
        let callback = onFrameAvailable
        let box = MPVRenderCallbackBox(handler: callback)
        let opaque = Unmanaged.passRetained(box).toOpaque()
        state.callbackBox = box
        state.callbackOpaque = opaque
        loader.renderContextSetUpdateCallbackFn(renderCtx, mpvRenderUpdateThunk, opaque)
    }

    private func freeSWBuffer() {
        lock.lock()
        defer { lock.unlock() }
        freeSWBufferLocked()
    }

    private func freeSWBufferLocked() {
        if let ptr = state.swBuffer {
            free(ptr)
            state.swBuffer = nil
            state.swBufferBytes = 0
        }
    }
}

/// Hardware-accelerated `CAOpenGLLayer` hosting `MPV_RENDER_API_TYPE_OPENGL` (OpenGL 3.2 Core).
/// Falls back cleanly to `MPV_RENDER_API_TYPE_SW` (`CALayer.contents = CGImage`) if CGL fails
/// or `SCENA_FORCE_SW_RENDER=1`.
public final class MPVVideoLayer: CAOpenGLLayer {
    public static let hdrFloatPixelFormatAttributes: [CGLPixelFormatAttribute] = [
        kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
        kCGLPFAAccelerated,
        kCGLPFAColorFloat,
        kCGLPFAColorSize, CGLPixelFormatAttribute(64),
        kCGLPFAAlphaSize, CGLPixelFormatAttribute(16),
        kCGLPFADepthSize, CGLPixelFormatAttribute(0),
        kCGLPFADoubleBuffer,
        kCGLPFAAllowOfflineRenderers,
        CGLPixelFormatAttribute(0)
    ]

    public static let sdrAcceleratedPixelFormatAttributes: [CGLPixelFormatAttribute] = [
        kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
        kCGLPFAAccelerated,
        kCGLPFAColorSize, CGLPixelFormatAttribute(24),
        kCGLPFAAlphaSize, CGLPixelFormatAttribute(8),
        kCGLPFADepthSize, CGLPixelFormatAttribute(0),
        kCGLPFADoubleBuffer,
        kCGLPFAAllowOfflineRenderers,
        CGLPixelFormatAttribute(0)
    ]

    public static let sdrFallbackPixelFormatAttributes: [CGLPixelFormatAttribute] = [
        kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
        kCGLPFAColorSize, CGLPixelFormatAttribute(24),
        kCGLPFAAlphaSize, CGLPixelFormatAttribute(8),
        kCGLPFADepthSize, CGLPixelFormatAttribute(0),
        kCGLPFADoubleBuffer,
        CGLPixelFormatAttribute(0)
    ]

    public weak var bridge: MPVRenderBridge?
    public var onOpenGLUnavailable: (@Sendable @MainActor (String) -> Void)?
    private let hdrStateLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    public var isHDRFloatPixelFormat: Bool {
        hdrStateLock.withLock { $0 }
    }

    public override init() {
        super.init()
        configureDefaults()
    }

    public override init(layer: Any) {
        super.init(layer: layer)
        if let other = layer as? MPVVideoLayer {
            self.bridge = other.bridge
            self.onOpenGLUnavailable = other.onOpenGLUnavailable
            let otherIsHDR = other.isHDRFloatPixelFormat
            self.hdrStateLock.withLock { $0 = otherIsHDR }
        }
        configureDefaults()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureDefaults() {
        isAsynchronous = false
        needsDisplayOnBoundsChange = true
        isOpaque = true
        backgroundColor = NSColor.black.cgColor
        anchorPoint = CGPoint(x: 0.5, y: 0.5)
        if #available(macOS 10.11, *) {
            wantsExtendedDynamicRangeContent = true
        }
    }

    static func choosePixelFormat<PF>(
        attempt: ([CGLPixelFormatAttribute]) -> (CGLError, PF?),
        verifyFloat: (PF) -> Bool = { _ in true }
    ) -> (pixelFormat: PF?, isHDRFloat: Bool, lastError: CGLError) {
        let candidates: [(attrs: [CGLPixelFormatAttribute], requestsFloat: Bool)] = [
            (hdrFloatPixelFormatAttributes, true),
            (sdrAcceleratedPixelFormatAttributes, false),
            (sdrFallbackPixelFormatAttributes, false)
        ]
        var lastError = kCGLNoError
        for candidate in candidates {
            let (err, pf) = attempt(candidate.attrs)
            lastError = err
            if err == kCGLNoError, let pf {
                let isFloat = candidate.requestsFloat && verifyFloat(pf)
                return (pf, isFloat, kCGLNoError)
            }
        }
        return (nil, false, lastError)
    }

    public override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        var virtualScreens: GLint = 0
        let result = Self.choosePixelFormat(
            attempt: { attrs in
                var pixelFormat: CGLPixelFormatObj?
                var vs: GLint = 0
                let err = attrs.withUnsafeBufferPointer { buf in
                    CGLChoosePixelFormat(buf.baseAddress!, &pixelFormat, &vs)
                }
                if err == kCGLNoError, pixelFormat != nil {
                    virtualScreens = vs
                }
                return (err, pixelFormat)
            },
            verifyFloat: { pf in
                MPVRenderBridge.pixelFormatUsesColorFloat(pf, virtualScreenCount: virtualScreens)
            }
        )
        let isHDRFloat = result.isHDRFloat
        hdrStateLock.withLock { $0 = isHDRFloat }
        if let pf = result.pixelFormat {
            return pf
        }
        let reason = "CGLChoosePixelFormat failed (\(result.lastError.rawValue))"
        if let callback = onOpenGLUnavailable {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    callback(reason)
                }
            }
        }
        return super.copyCGLPixelFormat(forDisplayMask: mask)
    }

    public override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        return super.copyCGLContext(forPixelFormat: pf)
    }

    public override func canDraw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) -> Bool {
        guard let bridge else { return false }
        return bridge.hasPendingOrNeedsOpenGLInit()
    }

    public override func draw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) {
        guard let bridge else {
            super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
            return
        }
        let scale = max(1.0, contentsScale)
        let w = Int32((bounds.width * scale).rounded())
        let h = Int32((bounds.height * scale).rounded())
        let isFloat = MPVRenderBridge.contextSupportsColorFloat(ctx)
        let rendered = bridge.drawOpenGL(
            cglContext: ctx,
            fallbackWidth: w,
            fallbackHeight: h,
            reportSwap: false,
            isHDRFloat: isFloat
        )
        super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
        if rendered {
            bridge.reportSwap()
        }
    }

    public override func releaseCGLContext(_ ctx: CGLContextObj) {
        bridge?.detachOpenGLContext(matching: ctx)
        super.releaseCGLContext(ctx)
    }
}
