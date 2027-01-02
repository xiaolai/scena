import AVFoundation
import Foundation
import Observation
import TubeWallCore
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK

/// Owns one persistent single-item `AVQueuePlayer` for a wall tile with `.AVPlayerItemDidPlayToEndTime` looping
/// and TN3177 muted `.audio` track gating. Keyed by tile ID inside a persistent `ZStack` so layout morphs never reload playback.
@MainActor
@Observable
public final class WallTileController: Identifiable {
    public let id: String
    public let url: URL
    public let displayTitle: String
    public let player: AVQueuePlayer
    public var metadata: SidecarMetadata
    public var activityOverlay: ExternalTimelineOverlay?

    public var currentTime: Double = 0
    public var duration: Double = 0
    public var isPlaying: Bool = true {
        didSet {
            if oldValue != isPlaying {
                onPlaybackStateChanged?()
            }
        }
    }
    public var isMuted: Bool = true
    public var rate: Double = 1.0
    public var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                if isHovered {
                    syncCurrentTimeFromPlayer()
                }
                updateTimeObserverState()
            }
        }
    }
    public private(set) var isHero: Bool = false
    public private(set) var isStageActive: Bool = true
    public private(set) var loadError: String?

    @ObservationIgnored
    var onPlaybackStateChanged: (() -> Void)?
    @ObservationIgnored
    private var enabledAudioTrackIDs: Set<CMPersistentTrackID>?
    @ObservationIgnored
    private var pendingStartWhenReady: Bool = false
    @ObservationIgnored
    private var loadGeneration: Int = 0
    private let httpHeaders: [String: String]?
    private var timeObserverToken: Any?
    private var itemStatusObservation: NSKeyValueObservation?
    private var didPlayToEndObserver: NSObjectProtocol?
    private var failedToEndObserver: NSObjectProtocol?
    private var durationTask: Task<Void, Never>?
    private var fadeTask: Task<Void, Never>?
    private var isTornDown: Bool = false

    public init(
        id: String,
        url: URL,
        displayTitle: String? = nil,
        httpHeaders: [String: String]? = nil,
        metadata: SidecarMetadata = .empty
    ) {
        self.id = id
        self.url = url
        self.httpHeaders = httpHeaders
        self.displayTitle = displayTitle ?? metadata.title ?? url.deletingPathExtension().lastPathComponent
        self.metadata = metadata
        self.duration = metadata.duration ?? 0

        let queuePlayer = AVQueuePlayer()
        queuePlayer.actionAtItemEnd = .none
        queuePlayer.isMuted = true
        queuePlayer.volume = 0
        queuePlayer.allowsExternalPlayback = false
        self.player = queuePlayer

        let asset = Self.makeAsset(url: url, httpHeaders: httpHeaders)
        installItem(from: asset)
        applyHeroProfile(isHero: false)
        loadDuration(from: asset, generation: loadGeneration)
    }

    isolated deinit {
        teardown()
    }

    private static func makeAsset(url: URL, httpHeaders: [String: String]?) -> AVURLAsset {
        ScenaAVAssetFactory.makeAsset(url: url, httpHeaders: httpHeaders)
    }

    private func installItem(from asset: AVURLAsset) {
        removeItemObservers()
        enabledAudioTrackIDs = nil
        pendingStartWhenReady = false
        let item = AVPlayerItem(asset: asset)
        applyProfile(to: item, isHero: isHero)
        player.removeAllItems()
        player.insert(item, after: nil)
        attachItemObservers(item: item)
    }

    private func removeItemObservers() {
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        if let didPlayToEndObserver {
            NotificationCenter.default.removeObserver(didPlayToEndObserver)
            self.didPlayToEndObserver = nil
        }
        if let failedToEndObserver {
            NotificationCenter.default.removeObserver(failedToEndObserver)
            self.failedToEndObserver = nil
        }
    }

    private func attachItemObservers(item: AVPlayerItem) {
        let targetGeneration = loadGeneration
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let status = observed.status
            let message = observed.error?.localizedDescription ?? ScenaLocalized.wallTileLoadFailed
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown, self.loadGeneration == targetGeneration else { return }
                switch status {
                case .readyToPlay:
                    if self.fadeTask == nil || !self.isMuted {
                        self.syncAudioTrackEnabled(!self.isMuted)
                    }
                    if self.pendingStartWhenReady {
                        self.pendingStartWhenReady = false
                        if self.isPlaying {
                            self.player.playImmediately(atRate: Float(self.rate))
                        }
                    }
                case .failed:
                    self.pendingStartWhenReady = false
                    self.recordLoadFailure(message)
                default:
                    break
                }
            }
        }
        didPlayToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleItemDidPlayToEnd(generation: targetGeneration)
            }
        }
        failedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let failedItem = notification.object as? AVPlayerItem
            let message = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
                ?? failedItem?.error?.localizedDescription
                ?? ScenaLocalized.wallTileLoadFailed
            MainActor.assumeIsolated {
                guard let self, !self.isTornDown, self.loadGeneration == targetGeneration else { return }
                self.recordLoadFailure(message)
            }
        }
    }

    private func handleItemDidPlayToEnd(generation: Int) {
        guard !isTornDown, loadGeneration == generation else { return }
        if fadeTask == nil || !isMuted {
            syncAudioTrackEnabled(!isMuted)
        }
        guard isPlaying else {
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            return
        }
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard finished else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown, self.loadGeneration == generation, self.isPlaying else { return }
                if self.fadeTask == nil || !self.isMuted {
                    self.syncAudioTrackEnabled(!self.isMuted)
                }
                self.player.playImmediately(atRate: Float(self.rate))
            }
        }
    }

    private func syncAudioTrackEnabled(_ enabled: Bool) {
        guard let item = player.currentItem else { return }
        let audioTracks = item.tracks.compactMap { track -> (track: AVPlayerItemTrack, trackID: CMPersistentTrackID)? in
            guard let assetTrack = track.assetTrack, assetTrack.mediaType == .audio else { return nil }
            return (track, assetTrack.trackID)
        }
        guard !audioTracks.isEmpty else { return }

        if enabled {
            // Only restore previously active track IDs so alternate/Spatial Audio tracks stay untouched.
            guard let savedIDs = enabledAudioTrackIDs else { return }
            for entry in audioTracks {
                let shouldEnable = savedIDs.contains(entry.trackID)
                if entry.track.isEnabled != shouldEnable {
                    entry.track.isEnabled = shouldEnable
                }
            }
            enabledAudioTrackIDs = nil
            return
        }

        if enabledAudioTrackIDs == nil {
            let activeIDs = Set(audioTracks.filter { $0.track.isEnabled }.map(\.trackID))
            if !activeIDs.isEmpty {
                enabledAudioTrackIDs = activeIDs
            } else if let firstID = audioTracks.first?.trackID {
                enabledAudioTrackIDs = [firstID]
            }
        }
        for entry in audioTracks where entry.track.isEnabled {
            entry.track.isEnabled = false
        }
    }

    func recordLoadFailure(_ message: String) {
        guard !isTornDown else { return }
        pendingStartWhenReady = false
        loadError = message
        isPlaying = false
        player.pause()
    }

    public func retry() {
        guard !isTornDown else { return }
        fadeTask?.cancel()
        fadeTask = nil
        durationTask?.cancel()
        durationTask = nil
        loadGeneration += 1
        loadError = nil
        let asset = Self.makeAsset(url: url, httpHeaders: httpHeaders)
        installItem(from: asset)
        applyHeroProfile(isHero: isHero)
        loadDuration(from: asset, generation: loadGeneration)
        start()
    }

    public func setIsHero(_ nextIsHero: Bool) {
        guard !isTornDown, isHero != nextIsHero else { return }
        isHero = nextIsHero
        applyHeroProfile(isHero: nextIsHero)
        updateTimeObserverState()
    }

    public func setStageActive(_ active: Bool) {
        guard !isTornDown, isStageActive != active else { return }
        isStageActive = active
        if active && isHovered {
            syncCurrentTimeFromPlayer()
        }
        updateTimeObserverState()
    }

    private func applyProfile(to item: AVPlayerItem, isHero: Bool) {
        let forwardBuffer: TimeInterval = isHero ? 8 : 2
        let maxResolution: CGSize = isHero ? .zero : CGSize(width: 960, height: 540)
        item.preferredForwardBufferDuration = forwardBuffer
        item.preferredMaximumResolution = maxResolution
    }

    private func applyHeroProfile(isHero: Bool) {
        player.preventsDisplaySleepDuringVideoPlayback = isHero
        for item in player.items() {
            applyProfile(to: item, isHero: isHero)
        }
    }

    public func latestPlaybackTime() -> Double {
        let seconds = player.currentTime().seconds
        if seconds.isFinite && seconds >= 0 {
            return seconds
        }
        return currentTime
    }

    private func syncCurrentTimeFromPlayer() {
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds >= 0 else { return }
        currentTime = seconds
    }

    public func start() {
        guard !isTornDown else { return }
        isPlaying = true
        beginPlaybackRespectingMutedTrackGate()
        updateTimeObserverState()
    }

    public func togglePlayPause() {
        guard !isTornDown else { return }
        if isPlaying {
            pendingStartWhenReady = false
            player.pause()
            isPlaying = false
        } else {
            isPlaying = true
            beginPlaybackRespectingMutedTrackGate()
        }
    }

    private func beginPlaybackRespectingMutedTrackGate() {
        if isMuted {
            player.allowsExternalPlayback = false
            if let item = player.currentItem, item.status == .readyToPlay || !item.tracks.isEmpty {
                pendingStartWhenReady = false
                syncAudioTrackEnabled(false)
                player.playImmediately(atRate: Float(rate))
            } else {
                pendingStartWhenReady = true
            }
            return
        }
        pendingStartWhenReady = false
        player.allowsExternalPlayback = true
        syncAudioTrackEnabled(true)
        player.playImmediately(atRate: Float(rate))
    }

    public func seek(to seconds: Double, tolerant: Bool = false) {
        guard !isTornDown, seconds.isFinite else { return }
        let upper = duration > 0 ? duration : max(0, seconds)
        let clamped = max(0, min(upper, seconds))
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        let tolerance = tolerant ? CMTime(seconds: 1, preferredTimescale: 600) : .zero
        currentTime = clamped
        player.seek(to: cm, toleranceBefore: tolerance, toleranceAfter: tolerance)
    }

    public func skip(by delta: Double) {
        guard delta.isFinite else { return }
        seek(to: latestPlaybackTime() + delta)
    }

    public func setRate(_ newRate: Double) {
        guard newRate.isFinite else { return }
        let clamped = max(0.5, min(2.0, newRate))
        rate = clamped
        if isPlaying {
            player.rate = Float(clamped)
        }
    }

    public func setMuted(_ muted: Bool) {
        let wasFading = fadeTask != nil
        fadeTask?.cancel()
        fadeTask = nil
        isMuted = muted
        player.allowsExternalPlayback = !muted
        if !muted {
            syncAudioTrackEnabled(true)
            player.isMuted = false
            if wasFading || player.volume <= 0.01 {
                player.volume = 1
            }
        } else {
            player.isMuted = true
            syncAudioTrackEnabled(false)
        }
    }

    public func toggleMute() {
        setMuted(!isMuted)
    }

    /// Smoothly ramps `AVPlayer.volume` over `crossfadeDuration` seconds (400ms default).
    /// Defers `.audio` track disable until *after* mute crossfade completes (TN3177).
    public func transitionVolume(
        to target: Float,
        muted: Bool,
        crossfadeEnabled: Bool,
        durationSeconds: Double = ScenaTokens.Motion.wallCrossfadeSeconds
    ) {
        fadeTask?.cancel()
        fadeTask = nil
        let clampedTarget = max(0, min(1, target))
        let wantsMute = muted || clampedTarget <= 0.001

        if !crossfadeEnabled || durationSeconds <= 0 {
            isMuted = wantsMute
            player.allowsExternalPlayback = !wantsMute
            if !wantsMute {
                syncAudioTrackEnabled(true)
                player.isMuted = false
                player.volume = clampedTarget
            } else {
                player.volume = 0
                player.isMuted = true
                syncAudioTrackEnabled(false)
            }
            return
        }

        let startVolume = player.isMuted ? Float(0) : player.volume
        let finalVolume = wantsMute ? Float(0) : clampedTarget
        isMuted = wantsMute

        if abs(startVolume - finalVolume) < 0.01 {
            player.allowsExternalPlayback = !wantsMute
            if !wantsMute {
                syncAudioTrackEnabled(true)
                player.isMuted = false
                player.volume = finalVolume
            } else {
                player.volume = 0
                player.isMuted = true
                syncAudioTrackEnabled(false)
            }
            return
        }

        // Enable audio track & unmute immediately when ramping UP; mute & disable strictly on completion when ramping DOWN.
        if !wantsMute {
            player.allowsExternalPlayback = true
            syncAudioTrackEnabled(true)
            player.isMuted = false
        }

        let steps = 16
        let delay = Duration.seconds(durationSeconds / Double(steps))

        fadeTask = Task { @MainActor [weak self] in
            for step in 1...steps {
                guard let self, !Task.isCancelled, !self.isTornDown else { return }
                let t = Float(step) / Float(steps)
                let eased = t * t * (3 - 2 * t)
                self.player.volume = startVolume + (finalVolume - startVolume) * eased
                try? await Task.sleep(for: delay)
            }
            guard let self, !Task.isCancelled, !self.isTornDown else { return }
            self.fadeTask = nil
            let targetMuted = self.isMuted
            self.player.volume = targetMuted ? 0 : clampedTarget
            self.player.isMuted = targetMuted
            self.player.allowsExternalPlayback = !targetMuted
            self.syncAudioTrackEnabled(!targetMuted)
        }
    }

    public func peakTimes() -> [Double] {
        guard let markers = activityOverlay?.markers else { return [] }
        return markers.map(\.time).filter { $0.isFinite && $0 >= 0 }
    }

    public func activitySample() -> ActivityCurveSample? {
        guard let overlay = activityOverlay, overlay.points.count >= 2 else { return nil }
        return ActivityCurveSample(points: overlay.points, peakTimes: peakTimes())
    }

    public func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        loadGeneration += 1
        fadeTask?.cancel()
        fadeTask = nil
        durationTask?.cancel()
        durationTask = nil
        removeItemObservers()
        removeTimeObserver()
        enabledAudioTrackIDs = nil
        pendingStartWhenReady = false
        player.pause()
        player.removeAllItems()
        isPlaying = false
    }

    private func loadDuration(from asset: AVURLAsset, generation: Int) {
        durationTask = Task { [weak self] in
            guard let dur = try? await asset.load(.duration), dur.seconds.isFinite, dur.seconds > 0 else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.isTornDown, self.loadGeneration == generation else { return }
                self.duration = dur.seconds
            }
        }
    }

    var periodicObserverIntervalSeconds: Double {
        isHero ? 0.5 : 1.0
    }

    var hasActiveTimeObserver: Bool {
        timeObserverToken != nil
    }

    private func removeTimeObserver() {
        if let existing = timeObserverToken {
            player.removeTimeObserver(existing)
            timeObserverToken = nil
        }
    }

    private func updateTimeObserverState() {
        let shouldObserve = !isTornDown && isStageActive && isHovered
        guard shouldObserve else {
            removeTimeObserver()
            return
        }
        if timeObserverToken != nil {
            removeTimeObserver()
        }
        let observer = Self.makePeriodicObserver(
            player: player,
            intervalSeconds: periodicObserverIntervalSeconds
        ) { [weak self] seconds in
            guard let self, !self.isTornDown else { return }
            self.currentTime = seconds
        }
        timeObserverToken = observer
    }

    nonisolated private static func makePeriodicObserver(
        player: AVQueuePlayer,
        intervalSeconds: Double,
        onTick: @escaping @MainActor (Double) -> Void
    ) -> Any {
        let interval = CMTime(seconds: intervalSeconds, preferredTimescale: 600)
        return player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            let seconds = time.seconds
            guard seconds.isFinite else { return }
            MainActor.assumeIsolated {
                onTick(max(0, seconds))
            }
        }
    }
}
