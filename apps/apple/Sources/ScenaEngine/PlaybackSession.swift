import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
public final class PlaybackSession {
    public internal(set) var currentURL: URL?
    public internal(set) var title: String = "No Media"
    var explicitDisplayTitle: String?
    public internal(set) var isPlaying: Bool = false
    public internal(set) var isExternalPlaybackActive: Bool = false
    public internal(set) var videoDisplayDimensionsRevision: Int = 0
    public internal(set) var autoCropBlackBarsEnabled: Bool = false
    public internal(set) var isSwitchingMedia: Bool = false
    public internal(set) var isBuffering: Bool = false
    public internal(set) var bufferingProgress: Double?
    public internal(set) var shouldShowBufferingIndicator: Bool = false
    public internal(set) var hasRenderedFirstVideoFrame: Bool = false
    public internal(set) var currentTime: Double = 0
    public internal(set) var duration: Double = 0
    public internal(set) var rate: Double
    public internal(set) var volume: Double
    public internal(set) var fadeGain: Double = 1.0
    public internal(set) var isMuted: Bool = false
    public var repeatMode: PlaybackRepeatMode {
        didSet {
            if queue.repeatMode != repeatMode {
                queue.repeatMode = repeatMode
            }
        }
    }
    /// Back-compatible wrapper mapping `true` <-> `.one` and `false` <-> `.off`.
    public var loopEnabled: Bool {
        get { repeatMode == .one }
        set { repeatMode = newValue ? .one : .off }
    }
    public internal(set) var selectedAudioOutputDeviceUID: String?
    public internal(set) var backendKind: BackendKind = .avFoundation
    /// Alias matching unified cross-platform API; backed by `@Observable` `backendKind`.
    public var activeBackendKind: BackendKind { backendKind }
    public internal(set) var mediaInfo: MediaInfo?
    public internal(set) var artworkData: Data?
    public internal(set) var tracks: [MediaTrack] = []
    public internal(set) var audioTracks: [AudioTrackOption] = []
    public internal(set) var embeddedSubtitles: [EmbeddedSubtitleOption] = []
    public internal(set) var externalSubtitles: [ExternalSubtitleTrack] = []
    public internal(set) var subtitleSelection: SubtitleSelection = .off
    public internal(set) var secondarySubtitleSelection: SubtitleSelection = .off
    public internal(set) var subtitleOffset: Double = 0
    public internal(set) var secondarySubtitleOffset: Double = 0
    public internal(set) var subtitleAppearance: SubtitleAppearance = .default
    public internal(set) var activeSubtitleText: String?
    public internal(set) var activeSecondaryCueText: String?
    public internal(set) var secondarySubtitleWarning: String?
    public internal(set) var chapters: [MediaChapter] = []
    public var videoTransform: VideoTransform = .identity
    public var abLoop: ABLoopRange = ABLoopRange()
    public internal(set) var audioDSPSettings: AudioDSPSettings
    public internal(set) var audioDSPAvailable: Bool = false
    public internal(set) var audioDSPUnavailableReason: String?
    public internal(set) var audioDelayWarning: String?
    public internal(set) var statusError: String?

    public let queue: PlaybackQueue
    public let scrubThumbnails: ScrubThumbnailProvider
    public let bandwidthMemory: BandwidthMemoryStore
    public let avBackend: AVFoundationBackend
    public let mpvBackend: LibMPVBackend
    var activeBackend: any MediaEngine
    struct PendingHandoffTrackRestore: Equatable {
        let audioLanguageCode: String?
        let audioIndex: Int?
        let subtitleLanguageCode: String?
        let subtitleIndex: Int?
        let subtitleWasForced: Bool
        let restoreSubtitleAsUserChoice: Bool
    }

    var mediaGeneration: Int = 0
    var mpvFallbackGeneration: Int?
    var pendingHandoffTrackRestore: PendingHandoffTrackRestore?
    var isMPVAvailableOverride: Bool?
    var isMPVAvailable: Bool { isMPVAvailableOverride ?? mpvBackend.availability.available }
    var mpvHandoffObserverForTesting: ((Bool) -> Void)?
    var audioTrackRestoreObserverForTesting: ((String) -> Void)?
    var lastRequestedAutoPlay: Bool = false
    var lastRequestedHTTPHeaders: [String: String]?
    var subtitleLoadGeneration: Int = 0
    var secondarySubtitleLoadGeneration: Int = 0
    var sidecarDiscoveryTask: Task<Void, Never>?
    var bufferingDelayTask: Task<Void, Never>?
    var lastPreconnectedKey: String?
    var discoveredSidecars: [DiscoveredSubtitle] = []
    var didFinishTrackInspection: Bool = false
    var didFinishSidecarDiscovery: Bool = false
    var initialActiveEmbeddedSubtitleID: String?
    var userDidSelectSubtitle: Bool = false
    var lastActiveSubtitleSelection: SubtitleSelection?
    var preciseCurrentTime: Double = 0
    var visibleTimeConsumers: Set<String> = []
    var hasTimeConsumerTracking: Bool = false

    public var isTimeDisplayVisible: Bool {
        !hasTimeConsumerTracking || !visibleTimeConsumers.isEmpty
    }

    public func setTimeDisplayVisible(_ visible: Bool, for consumerID: String) {
        hasTimeConsumerTracking = true
        let wasVisible = !visibleTimeConsumers.isEmpty
        if visible {
            visibleTimeConsumers.insert(consumerID)
        } else {
            visibleTimeConsumers.remove(consumerID)
        }
        if visible && !wasVisible && currentTime != preciseCurrentTime {
            currentTime = preciseCurrentTime
        }
    }

    public var onMediaChanged: ((URL?) -> Void)?
    public var onPositionSample: ((URL, Double, Double) -> Void)?
    public var onWillPlay: (() -> Void)?
    public var onPlayingChanged: ((Bool) -> Void)?
    public var onBeforeMediaSwitch: ((URL, Double, Double) -> Void)?
    public var onQueueJump: ((PlaybackQueueItem) -> Void)?
    public var onPreconnectNextRemoteURL: ((URL) -> Void)?
    public var onNowPlayingStateChanged: (() -> Void)?
    public var onVideoDisplayDimensionsChanged: (() -> Void)?
    public var onAudioDSPSettingsChanged: ((AudioDSPSettings) -> Void)?
    public var onUserVolumeChanged: (() -> Void)?
    public var onShouldStopAtEnd: (() -> Bool)?
    public var hiddenFolderPathsProvider: () -> [String] = { [] }

    public var avPlayer: AVPlayer {
        avBackend.player
    }

    public var backendName: String {
        backendKind.rawValue
    }

    public var mediaSummaryLabel: String {
        TrackLanguageFormatter.mediaSummaryLabel(
            info: mediaInfo,
            tracks: tracks,
            fallbackBackendLabel: backendName
        )
    }

    public var hasAnySubtitles: Bool {
        !embeddedSubtitles.isEmpty || !externalSubtitles.isEmpty
    }

    public var activeSubtitleDisplayName: String? {
        switch subtitleSelection {
        case .off:
            return nil
        case .embedded(let id):
            return embeddedSubtitles.first(where: { $0.id == id })?.displayName
        case .external(let id):
            return externalSubtitles.first(where: { $0.id == id })?.displayName
        }
    }

    public var formattedSubtitleOffset: String {
        if abs(subtitleOffset) < 0.005 {
            return "0.0s"
        }
        return String(format: "%+.1fs", subtitleOffset)
    }

    public var formattedSecondarySubtitleOffset: String {
        if abs(secondarySubtitleOffset) < 0.005 {
            return "0.0s"
        }
        return String(format: "%+.1fs", secondarySubtitleOffset)
    }

    public var activeChapter: MediaChapter? {
        chapters.last(where: { preciseCurrentTime >= $0.startTime })
    }

    public func chapter(at time: Double) -> MediaChapter? {
        chapters.first(where: { $0.contains(time: time) }) ?? chapters.last(where: { time >= $0.startTime })
    }

    public var naturalVideoAspectRatio: Double? {
        (backendKind == .libmpv) ? mpvBackend.naturalVideoAspectRatio : avBackend.naturalVideoAspectRatio
    }

    public var effectiveDisplayDimensions: (width: Int, height: Int)? {
        (backendKind == .libmpv) ? mpvBackend.effectiveDisplayDimensions : avBackend.effectiveDisplayDimensions
    }

    public var autoCropActiveRect: VideoCropRect? {
        (backendKind == .libmpv) ? mpvBackend.autoCropActiveRect : nil
    }

    public func setAutoCropBlackBars(_ enabled: Bool) {
        autoCropBlackBarsEnabled = enabled
        mpvBackend.setAutoCropBlackBars(enabled)
    }

    public var isAudioOnly: Bool {
        guard let url = currentURL else { return false }
        if tracks.contains(where: { $0.kind == .video }) {
            return false
        }
        return tracks.contains(where: { $0.kind == .audio })
            || PlaybackFormatSupport.isAudioOnlyExtension(url.pathExtension)
    }

    public var progress: Double {
        guard duration > 0 else { return 0 }
        return max(0, min(1, currentTime / duration))
    }

    public init(
        defaultRate: Double = 1.0,
        defaultVolume: Double = 0.85,
        defaultLoop: Bool = false,
        defaultAutoNext: Bool = true,
        initialAudioDSP: AudioDSPSettings? = nil,
        mpvSearchPaths: [String] = LibMPVLoader.defaultSearchPaths(),
        bandwidthMemory: BandwidthMemoryStore = BandwidthMemoryStore()
    ) {
        let clampedRate = PlaybackRatePreset.clamp(defaultRate)
        let dsp = initialAudioDSP ?? AudioDSPSettings(volume: defaultVolume)
        self.rate = clampedRate
        self.volume = dsp.volume
        self.audioDSPSettings = dsp
        let initialRepeat: PlaybackRepeatMode = defaultLoop ? .one : .off
        self.repeatMode = initialRepeat
        self.queue = PlaybackQueue(autoNextEnabled: defaultAutoNext, repeatMode: initialRepeat)
        self.scrubThumbnails = ScrubThumbnailProvider()
        self.bandwidthMemory = bandwidthMemory
        self.avBackend = AVFoundationBackend()
        self.mpvBackend = LibMPVBackend(searchPaths: mpvSearchPaths)
        self.activeBackend = avBackend

        self.avBackend.estimatedBitrateProvider = { [weak self] url in
            self?.bandwidthMemory.estimatedBitrateBps(for: url.host)
        }
        self.mpvBackend.estimatedBitrateProvider = { [weak self] url in
            self?.bandwidthMemory.estimatedBitrateBps(for: url.host)
        }
        self.avBackend.applyAudioDSPSettings(dsp)
        self.avBackend.delegate = self
        self.mpvBackend.delegate = self
    }

    public func open(
        url: URL,
        autoPlay: Bool = true,
        startAt: Double? = nil,
        displayTitle: String? = nil,
        httpHeaders: [String: String]? = nil,
        preserveExplicitQueue: Bool = false
    ) {
        statusError = nil
        if let previousURL = currentURL {
            onBeforeMediaSwitch?(previousURL, preciseCurrentTime, duration)
        }
        let supportsMPVHandoffURL = url.isFileURL || url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https"
        let targetBackend: BackendKind
        if audioDSPSettings.delayMs < 0 && supportsMPVHandoffURL && isMPVAvailable {
            targetBackend = .libmpv
        } else {
            targetBackend = PlaybackFormatSupport.preferredBackend(for: url)
        }
        if activeBackend.backendKind != targetBackend {
            activeBackend.stop()
        }
        backendKind = targetBackend
        activeBackend = (targetBackend == .libmpv) ? mpvBackend : avBackend

        let cleanedTitle = displayTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle: String
        if let cleanedTitle, !cleanedTitle.isEmpty {
            resolvedTitle = cleanedTitle
            explicitDisplayTitle = cleanedTitle
        } else {
            let stem = url.deletingPathExtension().lastPathComponent
            resolvedTitle = (!stem.isEmpty && stem != "/") ? stem : (url.host ?? url.absoluteString)
            explicitDisplayTitle = nil
        }

        let effectiveStartAt: Double?
        if let startAt, startAt.isFinite, startAt > 1 {
            effectiveStartAt = startAt
        } else {
            effectiveStartAt = nil
        }
        resetSubtitleAndTrackState()
        clearBufferingState()
        hasRenderedFirstVideoFrame = PlaybackFormatSupport.isAudioOnlyExtension(url.pathExtension)
        lastPreconnectedKey = nil
        chapters = []
        abLoop.clear()
        audioDSPAvailable = false
        audioDSPUnavailableReason = nil
        mediaGeneration += 1
        let generation = mediaGeneration
        mpvFallbackGeneration = nil
        pendingHandoffTrackRestore = nil
        lastRequestedAutoPlay = autoPlay
        lastRequestedHTTPHeaders = httpHeaders

        currentURL = url
        title = resolvedTitle
        artworkData = nil
        preciseCurrentTime = effectiveStartAt ?? 0
        currentTime = preciseCurrentTime
        duration = 0
        tracks = []
        let containerLabel = url.pathExtension.isEmpty && !url.isFileURL ? "STREAM" : url.pathExtension.uppercased()
        let fileSize: Int64? = url.isFileURL
            ? (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            : nil
        mediaInfo = MediaInfo(
            url: url,
            title: resolvedTitle,
            container: containerLabel,
            duration: 0,
            fileSizeBytes: fileSize
        )

        if autoPlay {
            onWillPlay?()
        }
        isSwitchingMedia = true
        defer { isSwitchingMedia = false }
        if targetBackend == .libmpv {
            mpvBackend.applyAudioDSPSettings(audioDSPSettings)
            mpvBackend.applySubtitleAppearance(subtitleAppearance)
            mpvBackend.setSubtitleDelay(subtitleOffset)
            mpvBackend.setAudioOutputDevice(uid: selectedAudioOutputDeviceUID)
            mpvBackend.setFadeGain(fadeGain)
            mpvBackend.setAutoCropBlackBars(autoCropBlackBarsEnabled)
            audioDelayWarning = nil
        } else {
            avBackend.setAudioOutputDevice(uid: selectedAudioOutputDeviceUID)
            updateNegativeAudioDelayConstraint(for: audioDSPSettings.delayMs, allowHandoff: false)
        }
        activeBackend.load(
            url: url,
            autoPlay: autoPlay,
            rate: rate,
            volume: volume,
            isMuted: isMuted,
            httpHeaders: httpHeaders,
            startAt: effectiveStartAt
        )
        if url.isFileURL {
            startSidecarDiscovery(for: url, generation: generation)
            if !preserveExplicitQueue {
                queue.rebuild(for: url, hiddenFolderPaths: hiddenFolderPathsProvider())
            }
            Task { await scrubThumbnails.prepare(url: url, duration: 0) }
        } else {
            didFinishSidecarDiscovery = true
            if !preserveExplicitQueue {
                queue.clear()
            }
            Task { await scrubThumbnails.reset() }
        }
        onMediaChanged?(url)
        onNowPlayingStateChanged?()
    }

    public func close() {
        if let previousURL = currentURL {
            onBeforeMediaSwitch?(previousURL, preciseCurrentTime, duration)
        }
        mediaGeneration += 1
        mpvFallbackGeneration = nil
        pendingHandoffTrackRestore = nil
        lastRequestedAutoPlay = false
        lastRequestedHTTPHeaders = nil
        resetSubtitleAndTrackState()
        clearBufferingState()
        hasRenderedFirstVideoFrame = false
        lastPreconnectedKey = nil
        chapters = []
        abLoop.clear()
        videoTransform.reset()
        audioDSPAvailable = false
        audioDSPUnavailableReason = nil
        queue.clear()
        Task { await scrubThumbnails.reset() }
        bandwidthMemory.flush()
        activeBackend.stop()
        currentURL = nil
        explicitDisplayTitle = nil
        title = "No Media"
        mediaInfo = nil
        artworkData = nil
        tracks = []
        preciseCurrentTime = 0
        currentTime = 0
        duration = 0
        isPlaying = false
        isExternalPlaybackActive = false
        statusError = nil
        onPlayingChanged?(false)
        onMediaChanged?(nil)
        onNowPlayingStateChanged?()
    }

    public func play() {
        guard currentURL != nil else { return }
        lastRequestedAutoPlay = true
        onWillPlay?()
        activeBackend.play(rate: rate)
    }

    public func pause() {
        lastRequestedAutoPlay = false
        activeBackend.pause()
    }

    public func togglePlayPause() {
        guard currentURL != nil else { return }
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let upper = duration > 0 ? duration : max(seconds, 0)
        let clamped = max(0, min(upper, seconds))
        preciseCurrentTime = clamped
        currentTime = clamped
        activeBackend.seek(to: clamped)
        refreshActiveSubtitleText()
        onNowPlayingStateChanged?()
    }

    public func skip(by delta: Double) {
        guard delta.isFinite else { return }
        seek(to: preciseCurrentTime + delta)
    }

    public func stepFrame(by count: Int) {
        guard currentURL != nil else { return }
        if backendKind == .libmpv {
            mpvBackend.stepFrame(by: count)
        } else {
            avBackend.stepFrame(by: count)
        }
        refreshActiveSubtitleText()
    }

    public func dismissError() {
        statusError = nil
    }

    public func markFirstVideoFrameRendered() {
        guard !hasRenderedFirstVideoFrame else { return }
        hasRenderedFirstVideoFrame = true
    }

    func clearBufferingState() {
        bufferingDelayTask?.cancel()
        bufferingDelayTask = nil
        if isBuffering {
            isBuffering = false
        }
        if bufferingProgress != nil {
            bufferingProgress = nil
        }
        if shouldShowBufferingIndicator {
            shouldShowBufferingIndicator = false
        }
    }

    public func setRate(_ newRate: Double) {
        guard newRate.isFinite else { return }
        let clamped = PlaybackRatePreset.clamp(newRate)
        rate = clamped
        activeBackend.setRate(clamped)
        onNowPlayingStateChanged?()
    }

    public func setVolume(_ newVolume: Double) {
        guard newVolume.isFinite else { return }
        let clamped = AudioDSPSettings.clampVolume(newVolume)
        volume = clamped
        audioDSPSettings.volume = clamped
        if fadeGain < 1.0 {
            fadeGain = 1.0
            avBackend.setFadeGain(1.0)
            mpvBackend.setFadeGain(1.0)
        }
        if clamped > 0 && isMuted {
            isMuted = false
            activeBackend.setMuted(false)
        }
        avBackend.applyAudioDSPSettings(audioDSPSettings)
        if backendKind != .avFoundation {
            mpvBackend.setVolume(clamped)
        }
        onUserVolumeChanged?()
        onAudioDSPSettingsChanged?(audioDSPSettings)
    }

    /// Applies a transient, non-persisted volume multiplier (e.g. sleep timer fade-out)
    /// without mutating `volume` or writing `AudioDSPSettings` to disk.
    public func setFadeGain(_ gain: Double) {
        guard gain.isFinite else { return }
        let clamped = max(0.0, min(1.0, gain))
        fadeGain = clamped
        avBackend.setFadeGain(clamped)
        if backendKind != .avFoundation {
            mpvBackend.setFadeGain(clamped)
        }
    }

    public func toggleMute() {
        isMuted.toggle()
        activeBackend.setMuted(isMuted)
    }

    public func toggleLoop() {
        loopEnabled.toggle()
    }

    @discardableResult
    public func cycleRepeatMode() -> PlaybackRepeatMode {
        repeatMode = repeatMode.next
        return repeatMode
    }
}

extension PlaybackSession: MediaEngineDelegate {
    public func engineDidUpdateTime(_ time: Double) {
        guard time.isFinite else { return }
        let clamped = max(0, time)
        preciseCurrentTime = clamped
        if abLoop.shouldLoop(at: clamped), let pointA = abLoop.pointA {
            seek(to: pointA)
            return
        }
        if isTimeDisplayVisible {
            currentTime = clamped
        }
        if !hasRenderedFirstVideoFrame && isPlaying && !isBuffering && clamped > 0.15 {
            markFirstVideoFrameRendered()
        }
        maybePreconnectNextQueueRemoteItem(currentPosition: clamped)
        refreshActiveSubtitleText()
        if let url = currentURL, duration > 0 {
            onPositionSample?(url, clamped, duration)
        }
    }

    private func maybePreconnectNextQueueRemoteItem(currentPosition: Double) {
        guard duration > 0,
              (duration - currentPosition) <= StreamStartupPolicy.nextQueuePreconnectLeadSeconds,
              !queue.isCurrentSessionPrivate,
              queue.hasNext,
              let nextURL = queue.nextItem?.url,
              let scheme = nextURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return
        }
        let key = "\(mediaGeneration)|\(nextURL.absoluteString)"
        guard lastPreconnectedKey != key else { return }
        lastPreconnectedKey = key
        onPreconnectNextRemoteURL?(nextURL)
    }

    public func engineDidUpdateDuration(_ duration: Double) {
        guard duration.isFinite else { return }
        let safe = max(0, duration)
        self.duration = safe
        if let url = currentURL, safe > 0 {
            queue.updateDuration(safe, for: url)
            Task { await scrubThumbnails.updateDuration(safe) }
        }
        onNowPlayingStateChanged?()
    }

    public func engineDidUpdatePlaying(_ isPlaying: Bool) {
        let changed = self.isPlaying != isPlaying
        self.isPlaying = isPlaying
        if !isPlaying && currentTime != preciseCurrentTime {
            currentTime = preciseCurrentTime
        }
        if changed {
            onPlayingChanged?(isPlaying)
            onNowPlayingStateChanged?()
        }
    }

    public func engineDidUpdateMetadata(info: MediaInfo, tracks: [MediaTrack]) {
        if let explicitDisplayTitle {
            self.mediaInfo = MediaInfo(
                url: info.url,
                title: explicitDisplayTitle,
                container: info.container,
                duration: info.duration > 0 ? info.duration : self.duration,
                resolutionWidth: info.resolutionWidth,
                resolutionHeight: info.resolutionHeight,
                fileSizeBytes: info.fileSizeBytes,
                artist: info.artist,
                album: info.album,
                sampleRateHz: info.sampleRateHz,
                bitRateBps: info.bitRateBps,
                channelCount: info.channelCount,
                audioCodec: info.audioCodec
            )
            self.title = explicitDisplayTitle
        } else {
            self.mediaInfo = info
            if !info.title.isEmpty {
                self.title = info.title
            }
        }
        self.artworkData = (backendKind == .libmpv) ? mpvBackend.artworkData : avBackend.artworkData
        self.tracks = tracks
        if info.duration > 0 {
            self.duration = info.duration
        }
        onNowPlayingStateChanged?()
    }

    public func engineDidUpdateTrackOptions(
        audio: [AudioTrackOption],
        embeddedSubtitles: [EmbeddedSubtitleOption],
        activeEmbeddedSubtitleID: String?
    ) {
        self.audioTracks = audio
        self.embeddedSubtitles = embeddedSubtitles
        let shouldAutoLoad = !didFinishTrackInspection
        if shouldAutoLoad {
            didFinishTrackInspection = true
            initialActiveEmbeddedSubtitleID = activeEmbeddedSubtitleID
        }
        if let restore = pendingHandoffTrackRestore, !audio.isEmpty || !embeddedSubtitles.isEmpty {
            pendingHandoffTrackRestore = nil
            if let matchedAudio = Self.matchAudioTrack(
                in: audio,
                languageCode: restore.audioLanguageCode,
                index: restore.audioIndex
            ), !matchedAudio.isSelected {
                audioTrackRestoreObserverForTesting?(matchedAudio.id)
                selectAudioTrack(matchedAudio.id)
            }
            if let subIndex = restore.subtitleIndex,
               let matchedSub = Self.matchEmbeddedSubtitle(
                   in: embeddedSubtitles,
                   languageCode: restore.subtitleLanguageCode,
                   index: subIndex,
                   isForced: restore.subtitleWasForced
               ) {
                selectSubtitle(.embedded(matchedSub.id), markUserChoice: restore.restoreSubtitleAsUserChoice)
            }
        }
        if shouldAutoLoad {
            applyAutoLoadSubtitleIfNeeded()
        }
    }

    public func engineDidUpdateChapters(_ chapters: [MediaChapter]) {
        self.chapters = chapters
    }

    public func engineDidUpdateAudioDSPAvailability(available: Bool, reason: String?) {
        self.audioDSPAvailable = available
        self.audioDSPUnavailableReason = reason
    }

    public func engineDidUpdateExternalPlayback(_ isActive: Bool) {
        guard self.isExternalPlaybackActive != isActive else { return }
        self.isExternalPlaybackActive = isActive
    }

    public func engineDidUpdateVideoDisplayDimensions(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        videoDisplayDimensionsRevision &+= 1
        onVideoDisplayDimensionsChanged?()
    }

    public func engineDidUpdateBuffering(isBuffering: Bool, progress: Double?) {
        let clampedProgress = progress.flatMap { $0.isFinite ? max(0.0, min(1.0, $0)) : nil }
        if isBuffering {
            self.bufferingProgress = clampedProgress
            guard !self.isBuffering else { return }
            self.isBuffering = true
            bufferingDelayTask?.cancel()
            let delayMs = StreamStartupPolicy.spinnerDelayMilliseconds
            let expectedGen = mediaGeneration
            bufferingDelayTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
                guard let self,
                      !Task.isCancelled,
                      self.mediaGeneration == expectedGen,
                      self.isBuffering else {
                    return
                }
                self.shouldShowBufferingIndicator = true
            }
        } else {
            clearBufferingState()
        }
    }

    public func engineDidRenderFirstFrame() {
        markFirstVideoFrameRendered()
    }

    public func engineDidObserveThroughput(bitsPerSecond: Double, host: String?) {
        bandwidthMemory.recordSample(
            host: host,
            bitsPerSecond: bitsPerSecond,
            isPrivate: queue.isCurrentSessionPrivate
        )
    }

    public func engineDidReachEnd() {
        bandwidthMemory.flush()
        if onShouldStopAtEnd?() == true {
            pause()
            isPlaying = false
            if currentTime != preciseCurrentTime {
                currentTime = preciseCurrentTime
            }
            onPlayingChanged?(false)
            onNowPlayingStateChanged?()
        } else if repeatMode == .one {
            seek(to: 0)
            play()
        } else if abLoop.isActive, let pointA = abLoop.pointA {
            seek(to: pointA)
            play()
        } else if queue.autoNextEnabled, let next = queue.stepNext(wrap: repeatMode == .all) {
            onQueueJump?(next)
        } else {
            isPlaying = false
            if currentTime != preciseCurrentTime {
                currentTime = preciseCurrentTime
            }
            onPlayingChanged?(false)
            onNowPlayingStateChanged?()
        }
    }

    static func shouldAutoPlayOnHandoff(
        isPlaying: Bool,
        lastRequestedAutoPlay: Bool,
        hasRenderedFirstVideoFrame: Bool
    ) -> Bool {
        isPlaying || (lastRequestedAutoPlay && !hasRenderedFirstVideoFrame)
    }

    private static func normalizedTrackLanguage(_ code: String?) -> String? {
        guard let trimmed = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty,
              trimmed != "und" else {
            return nil
        }
        return trimmed
    }

    private static func trackLanguageBaseMatches(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBase = lhs.split(separator: "-", maxSplits: 1).first.map(String.init) ?? lhs
        let rhsBase = rhs.split(separator: "-", maxSplits: 1).first.map(String.init) ?? rhs
        return !lhsBase.isEmpty && lhsBase == rhsBase
    }

    static func matchAudioTrack(
        in tracks: [AudioTrackOption],
        languageCode: String?,
        index: Int?
    ) -> AudioTrackOption? {
        if let targetLang = normalizedTrackLanguage(languageCode) {
            let exact = tracks.enumerated().filter { normalizedTrackLanguage($0.element.languageCode) == targetLang }
            let base = exact.isEmpty ? tracks.enumerated().filter {
                guard let lang = normalizedTrackLanguage($0.element.languageCode) else { return false }
                return trackLanguageBaseMatches(lang, targetLang)
            } : exact
            if let index, let sameIndex = base.first(where: { $0.offset == index }) {
                return sameIndex.element
            }
            if let first = base.first {
                return first.element
            }
        }
        if let index, tracks.indices.contains(index) {
            return tracks[index]
        }
        return nil
    }

    static func matchEmbeddedSubtitle(
        in tracks: [EmbeddedSubtitleOption],
        languageCode: String?,
        index: Int,
        isForced: Bool
    ) -> EmbeddedSubtitleOption? {
        if let targetLang = normalizedTrackLanguage(languageCode) {
            let exact = tracks.enumerated().filter { normalizedTrackLanguage($0.element.languageCode) == targetLang }
            let base = exact.isEmpty ? tracks.enumerated().filter {
                guard let lang = normalizedTrackLanguage($0.element.languageCode) else { return false }
                return trackLanguageBaseMatches(lang, targetLang)
            } : exact
            let forcedFiltered = base.filter { $0.element.isForced == isForced }
            let preferred = forcedFiltered.isEmpty ? base : forcedFiltered
            if let sameIndex = preferred.first(where: { $0.offset == index }) {
                return sameIndex.element
            }
            if let first = preferred.first {
                return first.element
            }
        }
        if tracks.indices.contains(index) {
            return tracks[index]
        }
        return nil
    }

    func handoffToLibMPV() -> Bool {
        guard backendKind == .avFoundation,
              let url = currentURL,
              url.isFileURL || url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https",
              mpvFallbackGeneration != mediaGeneration,
              isMPVAvailable else {
            return false
        }

        mpvFallbackGeneration = mediaGeneration
        let resumeTime = preciseCurrentTime
        let shouldAutoPlay = Self.shouldAutoPlayOnHandoff(
            isPlaying: isPlaying,
            lastRequestedAutoPlay: lastRequestedAutoPlay,
            hasRenderedFirstVideoFrame: hasRenderedFirstVideoFrame
        )
        let savedHeaders = lastRequestedHTTPHeaders
        let savedAudioIndex = audioTracks.firstIndex(where: { $0.isSelected })
        let savedAudioLang = savedAudioIndex.flatMap { audioTracks[$0].languageCode }
        var savedSubIndex: Int?
        var savedSubLang: String?
        var savedSubForced = false
        if case .embedded(let embID) = subtitleSelection,
           let embIdx = embeddedSubtitles.firstIndex(where: { $0.id == embID }) {
            savedSubIndex = embIdx
            savedSubLang = embeddedSubtitles[embIdx].languageCode
            savedSubForced = embeddedSubtitles[embIdx].isForced
        }
        pendingHandoffTrackRestore = (savedAudioIndex != nil || savedSubIndex != nil)
            ? PendingHandoffTrackRestore(
                audioLanguageCode: savedAudioLang,
                audioIndex: savedAudioIndex,
                subtitleLanguageCode: savedSubLang,
                subtitleIndex: savedSubIndex,
                subtitleWasForced: savedSubForced,
                restoreSubtitleAsUserChoice: userDidSelectSubtitle
            )
            : nil

        avBackend.stop()
        clearBufferingState()
        hasRenderedFirstVideoFrame = false
        statusError = nil
        audioDelayWarning = nil
        backendKind = .libmpv
        activeBackend = mpvBackend
        didFinishTrackInspection = false
        initialActiveEmbeddedSubtitleID = nil
        if case .embedded = subtitleSelection {
            subtitleSelection = .off
            setActiveSubtitleTextIfChanged(nil)
        }
        if case .embedded = lastActiveSubtitleSelection {
            lastActiveSubtitleSelection = nil
        }
        if case .embedded = secondarySubtitleSelection {
            secondarySubtitleSelection = .off
            setActiveSecondaryCueTextIfChanged(nil)
        }
        mpvBackend.applyAudioDSPSettings(audioDSPSettings)
        mpvBackend.applySubtitleAppearance(subtitleAppearance)
        mpvBackend.setSubtitleDelay(subtitleOffset)
        mpvBackend.setAudioOutputDevice(uid: selectedAudioOutputDeviceUID)
        mpvBackend.setFadeGain(fadeGain)
        mpvBackend.setAutoCropBlackBars(autoCropBlackBarsEnabled)
        mpvHandoffObserverForTesting?(shouldAutoPlay)
        mpvBackend.load(
            url: url,
            autoPlay: shouldAutoPlay,
            rate: rate,
            volume: volume,
            isMuted: isMuted,
            httpHeaders: savedHeaders,
            startAt: resumeTime > 1 ? resumeTime : nil
        )
        onNowPlayingStateChanged?()
        return true
    }

    public func engineDidDetectUndecodableVideo(codec: String) {
        if handoffToLibMPV() {
            return
        }
        guard backendKind == .avFoundation,
              let url = currentURL,
              url.isFileURL || url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https",
              mpvFallbackGeneration != mediaGeneration else {
            return
        }
        statusError = "Video track cannot be decoded by AVFoundation (\(codec)). Install libmpv via 'brew install mpv' to play it in-app, or use Open in Default App."
    }

    public func engineDidEncounterError(_ message: String) {
        clearBufferingState()
        statusError = message
    }
}
