import AppKit
import CoreGraphics
import Foundation
import ImageIO
import os
import QuartzCore

/// Thread-safe coalesced wakeup box for `mpv_set_wakeup_callback`.
final class MPVWakeupCallbackBox: @unchecked Sendable {
    private struct State {
        var active: Bool = true
        var scheduled: Bool = false
        var handler: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(handler: @escaping @Sendable () -> Void) {
        state.withLock { $0.handler = handler }
    }

    func fire() {
        let handler: (@Sendable () -> Void)? = state.withLock { st in
            guard st.active, !st.scheduled else { return nil }
            st.scheduled = true
            return st.handler
        }
        handler?()
    }

    func markDrainComplete() {
        state.withLock { $0.scheduled = false }
    }

    func deactivate() {
        state.withLock { st in
            st.active = false
            st.scheduled = false
            st.handler = nil
        }
    }
}

/// Weak `@MainActor` reference box so `@Sendable` render bridge closures stay Swift 6 strict-concurrency clean.
final class MPVBackendWeakBox: @unchecked Sendable {
    @MainActor weak var value: LibMPVBackend?
}

private let mpvWakeupThunk: LibMPVLoader.WakeupCallbackFn = { rawCtx in
    guard let rawCtx else { return }
    let box = Unmanaged<MPVWakeupCallbackBox>.fromOpaque(rawCtx).takeUnretainedValue()
    box.fire()
}

/// Full dynamic `libmpv` playback engine for macOS with `CAOpenGLLayer` GPU primary rendering
/// (`MPV_RENDER_API_TYPE_OPENGL`) and automatic `MPV_RENDER_API_TYPE_SW` fallback.
@MainActor
public final class LibMPVBackend: MediaEngine {
    nonisolated public static let supportsVideoRendering = true
    nonisolated public static let surfaceDetachedNotification = Notification.Name("ScenaLibMPVSurfaceDetached")
    public let backendKind: BackendKind = .libmpv
    public weak var delegate: MediaEngineDelegate?
    public var estimatedBitrateProvider: ((URL) -> Double?)?

    let searchPaths: [String]
    var loader: LibMPVLoader?
    var cachedAvailability: LibMPVAvailability?
    var didProbe: Bool = false
    nonisolated(unsafe) var mpvHandle: OpaquePointer?
    var wakeupBox: MPVWakeupCallbackBox?
    nonisolated(unsafe) var wakeupOpaque: UnsafeMutableRawPointer?

    struct PendingLoad {
        let url: URL
        var startAt: Double
        var autoPlay: Bool
        let httpHeaders: [String: String]?
        let generation: UInt64
    }

    let renderBridge: MPVRenderBridge
    let weakSelfBox = MPVBackendWeakBox()
    weak var attachedOwner: AnyObject?
    weak var attachedGLLayer: MPVVideoLayer?
    weak var attachedSWLayer: CALayer?
    var surfaceOwnershipGeneration: UInt64 = 0
    public internal(set) var activeSurfaceToken: UInt64 = 0
    var loadGeneration: UInt64 = 0
    var didEmitFirstFrameForGeneration: UInt64 = 0
    var lastObservedBuffering: Bool = false
    var hasObservedBufferState: Bool = false
    var lastObservedBufferPercent: Int = 0
    var lastObservedBufferProgress: Double?
    var startupDeadlineTask: Task<Void, Never>?
    var didReleaseStartupWaitForGeneration: UInt64 = 0
    var pendingLoad: PendingLoad?
    var pendingLoadFallbackTask: Task<Void, Never>?
    var isSWFallbackActive: Bool = false
    var swRenderScheduled: Bool = false
    var lastVideoAspectFitMode: Bool = true

    public internal(set) var naturalVideoAspectRatio: Double?
    public internal(set) var effectiveDisplayDimensions: (width: Int, height: Int)?
    public internal(set) var autoCropActiveRect: VideoCropRect?
    public internal(set) var autoCropBlackBarsEnabled: Bool = false
    public internal(set) var artworkData: Data?
    public internal(set) var lastKnownTime: Double = 0
    public internal(set) var lastKnownDuration: Double = 0
    public internal(set) var isPlayingState: Bool = false
    public internal(set) var lastError: String?

    var currentURL: URL?
    var currentRate: Double = 1.0
    var currentDSPSettings = AudioDSPSettings()
    var currentFadeGain: Double = 1.0
    var currentMuted: Bool = false
    var currentAudioDeviceUID: String?
    var currentHTTPHeaders: [String: String]?
    var isPausedFlag: Bool = true
    var isEOFFlag: Bool = false
    var hasFileLoaded: Bool = false
    var didEmitEOFForCurrentLoad: Bool = false
    var didReportInitialTracks: Bool = false
    var currentMediaInfo: MediaInfo?
    var currentTracks: [MediaTrack] = []
    var audioTrackOptions: [AudioTrackOption] = []
    var embeddedSubtitleOptions: [EmbeddedSubtitleOption] = []
    var activeEmbeddedSubtitleID: String?
    var activeSecondaryEmbeddedSubtitleID: String?
    var currentSubtitleDelaySeconds: Double = 0
    var currentSubtitleAppearance: SubtitleAppearance = .default
    var currentSecondaryTopAnchored: Bool = true
    var currentAudioSampleRate: Double?
    var currentAudioChannels: Int?
    var currentAudioCodec: String?
    var currentVideoWidth: Int?
    var currentVideoHeight: Int?
    var sourceDemuxWidth: Int?
    var sourceDemuxHeight: Int?
    var cropDetectFilter = CropDetectStabilityFilter()
    var isCropDetectFilterAttached: Bool = false
    var isApplyCropFilterAttached: Bool = false
    var lastCropPollUptime: TimeInterval = 0
    var cropReconfigPumpTask: Task<Void, Never>?
    var lastEmittedDisplayDimensions: (width: Int, height: Int)?
    var isRestoringVideoOutput: Bool = false
    var videoRestoreAttempts: Int = 0
    var didCreateRenderContextAfterLoad: Bool = false
    var swDrawResizeFallback = CGSize(width: 640, height: 360)

    static let defaultMPVOptions: [(String, String)] = [
        ("vo", "libmpv"),
        ("hwdec", "videotoolbox-copy,videotoolbox,auto-safe"),
        ("tone-mapping", "bt.2446a"),
        ("target-colorspace-hint", "yes"),
        ("hdr-compute-peak", "yes"),
        ("icc-profile-auto", "yes"),
        ("keep-open", "yes"),
        ("volume-max", "200"),
        ("sub-auto", "no"),
        ("audio-pitch-correction", "yes"),
        ("terminal", "no"),
        ("msg-level", "all=warn")
    ]

    public var availability: LibMPVAvailability {
        loadIfNeeded().1
    }

    public var activeRenderBackend: MPVRenderBackendKind {
        renderBridge.activeBackendKind
    }

    public var isRenderReady: Bool {
        renderBridge.isRenderReady
    }

    public var isHDRFloatContext: Bool {
        renderBridge.isHDRFloatContext
    }

    public var isExtendedDynamicRangeEnabled: Bool {
        guard let gl = attachedGLLayer else { return false }
        if #available(macOS 10.11, *) {
            return gl.wantsExtendedDynamicRangeContent
        }
        return false
    }

    public var isUsingSoftwareFallback: Bool {
        isSWFallbackActive
    }

    public var hasPendingLoad: Bool {
        pendingLoad != nil
    }

    public func hasActiveSurfaceOwner() -> Bool {
        attachedOwner != nil && activeSurfaceToken != 0
    }

    public init(searchPaths: [String] = LibMPVLoader.defaultSearchPaths()) {
        self.searchPaths = searchPaths
        self.isSWFallbackActive = MPVRenderBridge.shouldForceSoftwareRender()
        let box = weakSelfBox
        self.renderBridge = MPVRenderBridge(
            onFrameAvailable: {
                DispatchQueue.main.async {
                    box.value?.handleRenderFrameAvailable()
                }
            },
            onFrameRendered: {
                DispatchQueue.main.async {
                    box.value?.emitFirstFrameIfNeeded()
                }
            },
            onOpenGLInitFailure: { reason in
                DispatchQueue.main.async {
                    box.value?.fallbackToSoftwareRendering(reason: reason)
                }
            },
            onContextCreated: {
                DispatchQueue.main.async {
                    box.value?.handleRenderContextCreated()
                }
            }
        )
        box.value = self
    }

    deinit {
        renderBridge.detach()
        if let wakeupBox {
            wakeupBox.deactivate()
        }
        if let loader, let handle = mpvHandle {
            loader.setWakeupCallbackFn(handle, nil, nil)
            loader.terminateDestroyFn(handle)
        }
        if let wakeupOpaque {
            Unmanaged<MPVWakeupCallbackBox>.fromOpaque(wakeupOpaque).release()
        }
    }

    @discardableResult
    private func loadIfNeeded() -> (LibMPVLoader?, LibMPVAvailability) {
        if didProbe, let cachedAvailability {
            return (loader, cachedAvailability)
        }
        didProbe = true
        let result = LibMPVLoader.loadWithAvailability(searchPaths: searchPaths)
        self.loader = result.loader
        self.cachedAvailability = result.availability
        return result
    }

    // MARK: - MediaEngine Protocol

    public func load(
        url: URL,
        autoPlay: Bool,
        rate: Double,
        volume: Double,
        isMuted: Bool,
        httpHeaders: [String: String]? = nil,
        startAt: Double? = nil
    ) {
        stop()

        let ext = url.pathExtension.lowercased()
        let label = ext.isEmpty ? "this format" : ".\(ext)"
        let (loaded, avail) = loadIfNeeded()
        guard let loader = loaded, avail.available else {
            let info = MediaInfo(
                url: url,
                title: Self.fallbackTitle(for: url),
                container: ext.uppercased(),
                duration: 0,
                fileSizeBytes: url.isFileURL
                    ? (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                    : nil
            )
            let msg = "Install libmpv via 'brew install mpv' to play \(label) in-app, or use Open in Default App."
            lastError = msg
            delegate?.engineDidUpdateMetadata(info: info, tracks: [])
            delegate?.engineDidUpdatePlaying(false)
            delegate?.engineDidEncounterError(msg)
            return
        }

        guard let handle = loader.createFn() else {
            let msg = "Failed to allocate libmpv instance for \(label)."
            lastError = msg
            delegate?.engineDidUpdatePlaying(false)
            delegate?.engineDidEncounterError(msg)
            return
        }

        for (k, v) in Self.defaultMPVOptions {
            _ = loader.setOption(handle, name: k, value: v)
        }

        let initRC = loader.initializeFn(handle)
        guard initRC >= 0 else {
            loader.terminateDestroyFn(handle)
            let msg = "Failed to initialize libmpv: \(loader.errorDescription(initRC))"
            lastError = msg
            delegate?.engineDidUpdatePlaying(false)
            delegate?.engineDidEncounterError(msg)
            return
        }

        mpvHandle = handle
        loadGeneration &+= 1
        let activeGen = loadGeneration
        currentURL = url
        currentRate = PlaybackRatePreset.clamp(rate)
        currentDSPSettings.volume = AudioDSPSettings.clampVolume(volume)
        currentMuted = isMuted
        currentHTTPHeaders = httpHeaders
        isPausedFlag = !autoPlay
        isEOFFlag = false
        hasFileLoaded = false
        didEmitEOFForCurrentLoad = false
        didReportInitialTracks = false
        videoRestoreAttempts = 0
        didCreateRenderContextAfterLoad = false
        lastError = nil
        lastKnownTime = max(0, startAt ?? 0)
        lastKnownDuration = 0
        naturalVideoAspectRatio = nil
        effectiveDisplayDimensions = nil
        autoCropActiveRect = nil
        artworkData = nil
        currentVideoWidth = nil
        currentVideoHeight = nil
        sourceDemuxWidth = nil
        sourceDemuxHeight = nil
        cropDetectFilter.reset()
        isCropDetectFilterAttached = false
        isApplyCropFilterAttached = false
        lastCropPollUptime = 0
        lastEmittedDisplayDimensions = nil
        currentAudioSampleRate = nil
        currentAudioChannels = nil
        currentAudioCodec = nil
        audioTrackOptions = []
        embeddedSubtitleOptions = []
        activeEmbeddedSubtitleID = nil
        activeSecondaryEmbeddedSubtitleID = nil
        currentTracks = []

        let info = MediaInfo(
            url: url,
            title: Self.fallbackTitle(for: url),
            container: url.pathExtension.isEmpty && !url.isFileURL ? "STREAM" : ext.uppercased(),
            duration: 0,
            fileSizeBytes: url.isFileURL
                ? (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                : nil
        )
        currentMediaInfo = info

        let wakeBox = MPVWakeupCallbackBox { [weak self] in
            DispatchQueue.main.async {
                self?.drainEvents()
            }
        }
        let wakeOpaque = Unmanaged.passRetained(wakeBox).toOpaque()
        wakeupBox = wakeBox
        wakeupOpaque = wakeOpaque
        loader.setWakeupCallbackFn(handle, mpvWakeupThunk, wakeOpaque)

        loader.observeProperty(handle, name: "time-pos", format: MPVFormat.double)
        loader.observeProperty(handle, name: "duration", format: MPVFormat.double)
        loader.observeProperty(handle, name: "pause", format: MPVFormat.flag)
        loader.observeProperty(handle, name: "eof-reached", format: MPVFormat.flag)
        loader.observeProperty(handle, name: "track-list", format: MPVFormat.none)
        loader.observeProperty(handle, name: "chapter-list", format: MPVFormat.none)
        loader.observeProperty(handle, name: "audio-params", format: MPVFormat.none)
        loader.observeProperty(handle, name: "video-out-params/dw", format: MPVFormat.int64)
        loader.observeProperty(handle, name: "video-out-params/dh", format: MPVFormat.int64)
        loader.observeProperty(handle, name: "paused-for-cache", format: MPVFormat.flag)
        loader.observeProperty(handle, name: "cache-buffering-state", format: MPVFormat.int64)
        loader.observeProperty(handle, name: "cache-speed", format: MPVFormat.int64)

        if let httpHeaders, !httpHeaders.isEmpty, !url.isFileURL {
            let formatted = httpHeaders.map { "\($0.key): \($0.value)" }.joined(separator: ",")
            _ = loader.setPropertyString(handle, name: "http-header-fields", value: formatted)
        } else {
            _ = loader.setPropertyString(handle, name: "http-header-fields", value: "")
        }

        _ = loader.setPropertyDouble(handle, name: "speed", value: currentRate)
        _ = loader.setPropertyFlag(handle, name: "mute", value: isMuted)
        _ = loader.setPropertyFlag(handle, name: "pause", value: !autoPlay)
        applyDSPToHandle(loader: loader, handle: handle)
        applySubtitlePropertiesToHandle(loader: loader, handle: handle)
        if let currentAudioDeviceUID {
            applyAudioOutputDeviceToHandle(loader: loader, handle: handle, uid: currentAudioDeviceUID)
        }

        // Bind render bridge BEFORE loadfile so vo=libmpv never races ahead of GL/SW context creation.
        let forceSW = MPVRenderBridge.shouldForceSoftwareRender() || isSWFallbackActive
        isSWFallbackActive = forceSW
        renderBridge.bind(loader: loader, mpvHandle: handle, forceSW: forceSW)
        if attachedOwner != nil {
            syncLayerVisibilityAndGravity()
        }
        if forceSW {
            _ = renderBridge.ensureSoftwareContext()
            logActiveRenderBackend(.software)
        } else if attachedOwner != nil {
            renderBridge.markNeedsRedraw()
            attachedGLLayer?.setNeedsDisplay()
        }

        let isAudioOnly = PlaybackFormatSupport.isAudioOnlyExtension(ext)
        pendingLoad = PendingLoad(
            url: url,
            startAt: startAt ?? 0,
            autoPlay: autoPlay,
            httpHeaders: httpHeaders,
            generation: activeGen
        )
        if isAudioOnly || renderBridge.isRenderReady {
            flushPendingLoadIfNeeded()
        } else {
            pendingLoadFallbackTask?.cancel()
            pendingLoadFallbackTask = Task { @MainActor [weak self] in
                // Recheck occlusion/hidden state quickly at 1s; if visible GL still hasn't drawn by 3s,
                // transition explicitly to SW so pendingLoad never stalls forever.
                for step in 1...3 {
                    do {
                        try await Task.sleep(for: .seconds(1.0))
                    } catch {
                        return
                    }
                    guard let self,
                          !Task.isCancelled,
                          self.loadGeneration == activeGen,
                          self.pendingLoad != nil else {
                        return
                    }
                    if self.renderBridge.isRenderReady {
                        self.syncSWFallbackFlagWithRenderBridge()
                        self.flushPendingLoadIfNeeded()
                        return
                    }
                    let isVisible = self.isAttachedWindowVisibleToCompositor()
                    let isHidden = NSApp?.isHidden ?? false
                    let shouldFlush = Self.shouldFlushPendingLoadWithoutOpenGLContext(
                        hasAttachedOwner: self.attachedOwner != nil,
                        isWindowVisible: isVisible,
                        isAppHidden: isHidden,
                        elapsedSeconds: Double(step)
                    )
                    guard shouldFlush else { continue }
                    self.isSWFallbackActive = true
                    guard self.renderBridge.ensureSoftwareContext() else { return }
                    self.syncSWFallbackFlagWithRenderBridge()
                    self.syncLayerVisibilityAndGravity()
                    self.logActiveRenderBackend(.software)
                    self.flushPendingLoadIfNeeded()
                    return
                }
            }
        }

        delegate?.engineDidUpdateMetadata(info: info, tracks: [])
        delegate?.engineDidUpdateAudioDSPAvailability(available: true, reason: nil)
        delegate?.engineDidUpdatePlaying(false)
    }

    func flushPendingLoadIfNeeded() {
        guard let pending = pendingLoad,
              pending.generation == loadGeneration,
              let loader,
              let handle = mpvHandle else {
            return
        }
        pendingLoad = nil
        pendingLoadFallbackTask?.cancel()
        pendingLoadFallbackTask = nil

        if let httpHeaders = pending.httpHeaders, !httpHeaders.isEmpty, !pending.url.isFileURL {
            let formatted = httpHeaders.map { "\($0.key): \($0.value)" }.joined(separator: ",")
            _ = loader.setPropertyString(handle, name: "http-header-fields", value: formatted)
        } else {
            _ = loader.setPropertyString(handle, name: "http-header-fields", value: "")
        }
        _ = loader.setPropertyDouble(handle, name: "speed", value: currentRate)
        _ = loader.setPropertyFlag(handle, name: "mute", value: currentMuted)
        _ = loader.setPropertyFlag(handle, name: "pause", value: !pending.autoPlay)
        isPausedFlag = !pending.autoPlay
        lastKnownTime = max(0, pending.startAt)

        let ext = pending.url.pathExtension.lowercased()
        let label = ext.isEmpty ? "this format" : ".\(ext)"
        let startupPlan = StreamStartupPolicy.resolve(
            url: pending.url,
            isShortForm: false,
            estimatedBitrateBps: estimatedBitrateProvider?(pending.url)
        )
        hasObservedBufferState = false
        lastObservedBufferPercent = 0
        lastObservedBuffering = false
        lastObservedBufferProgress = nil
        for (propName, propValue) in Self.startupProperties(for: startupPlan) {
            // Ignore unsupported option codes silently on older libmpv builds so loadfile never fails.
            _ = loader.setPropertyString(handle, name: propName, value: propValue)
        }
        scheduleStartupDeadlineIfNeeded(url: pending.url, generation: pending.generation)
        let target = pending.url.isFileURL ? pending.url.path : pending.url.absoluteString
        let args = Self.loadFileCommandArgs(apiVersion: loader.clientAPIVersionRaw, target: target, startAt: pending.startAt)
        let cmdRC = loader.commandAsync(handle, args)
        if cmdRC < 0 {
            let msg = "Failed to load \(label): \(loader.errorDescription(cmdRC))"
            lastError = msg
            delegate?.engineDidUpdatePlaying(false)
            delegate?.engineDidEncounterError(msg)
        }
    }

    public func play(rate: Double) {
        currentRate = PlaybackRatePreset.clamp(rate)
        isPausedFlag = false
        if pendingLoad != nil {
            pendingLoad?.autoPlay = true
        }
        guard let loader, let handle = mpvHandle else { return }
        _ = loader.setPropertyDouble(handle, name: "speed", value: currentRate)
        if isEOFFlag {
            isEOFFlag = false
            didEmitEOFForCurrentLoad = false
            if pendingLoad != nil {
                pendingLoad?.startAt = 0
            } else {
                _ = loader.commandAsync(handle, ["seek", "0", "absolute"])
            }
        }
        _ = loader.setPropertyFlag(handle, name: "pause", value: false)
        syncPlayingState()
    }

    public func pause() {
        isPausedFlag = true
        if pendingLoad != nil {
            pendingLoad?.autoPlay = false
        }
        guard let loader, let handle = mpvHandle else { return }
        _ = loader.setPropertyFlag(handle, name: "pause", value: true)
        syncPlayingState()
    }

    public func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let clamped = max(0, seconds)
        lastKnownTime = clamped
        if pendingLoad != nil {
            pendingLoad?.startAt = clamped
            delegate?.engineDidUpdateTime(clamped)
            return
        }
        if lastKnownDuration > 0 && clamped < max(0, lastKnownDuration - 0.5) {
            isEOFFlag = false
            didEmitEOFForCurrentLoad = false
        }
        guard let loader, let handle = mpvHandle else { return }
        _ = loader.commandAsync(handle, ["seek", String(format: "%.3f", clamped), "absolute"])
        delegate?.engineDidUpdateTime(clamped)
    }

    public func setRate(_ rate: Double) {
        guard rate.isFinite else { return }
        let clamped = PlaybackRatePreset.clamp(rate)
        currentRate = clamped
        guard let loader, let handle = mpvHandle else { return }
        _ = loader.setPropertyDouble(handle, name: "speed", value: clamped)
    }

    public func setVolume(_ volume: Double) {
        guard volume.isFinite else { return }
        currentDSPSettings.volume = AudioDSPSettings.clampVolume(volume)
        guard let loader, let handle = mpvHandle else { return }
        _ = loader.setPropertyDouble(handle, name: "volume", value: effectiveVolumePercent())
    }

    public func setFadeGain(_ gain: Double) {
        guard gain.isFinite else { return }
        currentFadeGain = max(0.0, min(1.0, gain))
        guard let loader, let handle = mpvHandle else { return }
        _ = loader.setPropertyDouble(handle, name: "volume", value: effectiveVolumePercent())
    }

    public func setMuted(_ isMuted: Bool) {
        currentMuted = isMuted
        guard let loader, let handle = mpvHandle else { return }
        _ = loader.setPropertyFlag(handle, name: "mute", value: isMuted)
    }

    public func stepFrame(by count: Int) {
        guard count != 0, let loader, let handle = mpvHandle else { return }
        isPausedFlag = true
        let cmd = count > 0 ? "frame-step" : "frame-back-step"
        let steps = min(abs(count), 10)
        for _ in 0..<steps {
            _ = loader.command(handle, [cmd])
        }
        if let pos = loader.getPropertyDouble(handle, name: "time-pos"), pos.isFinite {
            lastKnownTime = max(0, pos)
            delegate?.engineDidUpdateTime(lastKnownTime)
        }
        syncPlayingState()
    }

    public func selectAudioTrack(id: String) {
        guard let loader, let handle = mpvHandle else { return }
        _ = loader.setPropertyString(handle, name: "aid", value: id)
        audioTrackOptions = audioTrackOptions.map { existing in
            AudioTrackOption(
                id: existing.id,
                displayName: existing.displayName,
                languageCode: existing.languageCode,
                isSelected: existing.id == id
            )
        }
        delegate?.engineDidUpdateTrackOptions(
            audio: audioTrackOptions,
            embeddedSubtitles: embeddedSubtitleOptions,
            activeEmbeddedSubtitleID: activeEmbeddedSubtitleID
        )
    }

    public func selectEmbeddedSubtitle(id: String?) {
        activeEmbeddedSubtitleID = id
        guard let loader, let handle = mpvHandle else { return }
        _ = loader.setPropertyString(handle, name: "sid", value: id ?? "no")
    }

    public func selectSecondaryEmbeddedSubtitle(id: String?) {
        activeSecondaryEmbeddedSubtitleID = id
        guard let loader, let handle = mpvHandle else { return }
        _ = loader.setPropertyString(handle, name: "secondary-sid", value: id ?? "no")
    }

    public func setSubtitleDelay(_ seconds: Double) {
        guard seconds.isFinite else { return }
        currentSubtitleDelaySeconds = max(-30.0, min(30.0, seconds))
        guard let loader, let handle = mpvHandle else { return }
        _ = loader.setPropertyDouble(handle, name: "sub-delay", value: currentSubtitleDelaySeconds)
    }

    public func applySubtitleAppearance(_ appearance: SubtitleAppearance, secondaryTopAnchored: Bool? = nil) {
        currentSubtitleAppearance = appearance
        if let secondaryTopAnchored {
            currentSecondaryTopAnchored = secondaryTopAnchored
        }
        guard let loader, let handle = mpvHandle else { return }
        applySubtitleAppearanceToHandle(loader: loader, handle: handle, appearance: appearance)
    }

    public func applyAudioDSPSettings(_ settings: AudioDSPSettings) {
        currentDSPSettings = settings
        guard let loader, let handle = mpvHandle else { return }
        applyDSPToHandle(loader: loader, handle: handle)
    }

    public func setAudioOutputDevice(uid: String?) {
        let normalized = (uid?.isEmpty == false) ? uid : nil
        currentAudioDeviceUID = normalized
        guard let loader, let handle = mpvHandle else { return }
        applyAudioOutputDeviceToHandle(loader: loader, handle: handle, uid: normalized)
    }

    public func reloadAudioOutput() {
        guard let loader, let handle = mpvHandle else { return }
        applyAudioOutputDeviceToHandle(loader: loader, handle: handle, uid: currentAudioDeviceUID)
        _ = loader.commandAsync(handle, ["ao-reload"])
    }

    public func stop() {
        loadGeneration &+= 1
        startupDeadlineTask?.cancel()
        startupDeadlineTask = nil
        pendingLoadFallbackTask?.cancel()
        pendingLoadFallbackTask = nil
        cropReconfigPumpTask?.cancel()
        cropReconfigPumpTask = nil
        pendingLoad = nil

        // Order invariant (render.h): ALWAYS free render context before mpv_terminate_destroy.
        renderBridge.detach()

        if let box = wakeupBox {
            box.deactivate()
            wakeupBox = nil
        }
        if let loader, let handle = mpvHandle {
            detachCropDetectFilterAndClearCrop(loader: loader, handle: handle, pumpReconfig: false)
            loader.setWakeupCallbackFn(handle, nil, nil)
            loader.terminateDestroyFn(handle)
            mpvHandle = nil
        }
        if let opaque = wakeupOpaque {
            Unmanaged<MPVWakeupCallbackBox>.fromOpaque(opaque).release()
            wakeupOpaque = nil
        }
        if let sw = attachedSWLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sw.contents = nil
            CATransaction.commit()
        }

        currentURL = nil
        hasFileLoaded = false
        isPausedFlag = true
        isEOFFlag = false
        didEmitEOFForCurrentLoad = false
        didReportInitialTracks = false
        videoRestoreAttempts = 0
        didCreateRenderContextAfterLoad = false
        isPlayingState = false
        lastKnownTime = 0
        lastKnownDuration = 0
        naturalVideoAspectRatio = nil
        effectiveDisplayDimensions = nil
        autoCropActiveRect = nil
        currentVideoWidth = nil
        currentVideoHeight = nil
        sourceDemuxWidth = nil
        sourceDemuxHeight = nil
        cropDetectFilter.reset()
        isCropDetectFilterAttached = false
        isApplyCropFilterAttached = false
        lastCropPollUptime = 0
        lastEmittedDisplayDimensions = nil
        artworkData = nil
        currentTracks = []
        audioTrackOptions = []
        embeddedSubtitleOptions = []
        activeEmbeddedSubtitleID = nil
        activeSecondaryEmbeddedSubtitleID = nil
        currentMediaInfo = nil
        hasObservedBufferState = false
        lastObservedBufferPercent = 0
        if lastObservedBuffering || lastObservedBufferProgress != nil {
            lastObservedBuffering = false
            lastObservedBufferProgress = nil
            delegate?.engineDidUpdateBuffering(isBuffering: false, progress: nil)
        }
        delegate?.engineDidUpdatePlaying(false)
    }

}
