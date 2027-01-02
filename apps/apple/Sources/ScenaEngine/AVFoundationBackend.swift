import AVFoundation
import Foundation

@MainActor
public final class AVFoundationBackend: MediaEngine {
    public let backendKind: BackendKind = .avFoundation
    public weak var delegate: MediaEngineDelegate?

    public let player = AVPlayer()
    public let audioDSPProcessor = AudioDSPProcessor()
    public var estimatedBitrateProvider: ((URL) -> Double?)?
    public internal(set) var naturalVideoAspectRatio: Double?
    public internal(set) var effectiveDisplayDimensions: (width: Int, height: Int)?
    public internal(set) var artworkData: Data?
    var primaryAudioTrack: AVAssetTrack?
    var audioDSPAvailable: Bool = false
    var currentDSPSettings = AudioDSPSettings()
    public internal(set) var fadeGain: Double = 1.0

    nonisolated(unsafe) var timeObserverToken: Any?
    nonisolated(unsafe) var endObserverToken: NSObjectProtocol?
    nonisolated(unsafe) var failedObserverToken: NSObjectProtocol?
    var statusObservation: NSKeyValueObservation?
    var timeControlObservation: NSKeyValueObservation?
    var externalPlaybackObservation: NSKeyValueObservation?
    var loadTask: Task<Void, Never>?
    var startupDeadlineTask: Task<Void, Never>?
    var lastAccessLogEventCount: Int = 0
    var lastEmittedBuffering: Bool = false
    var currentRate: Double = 1.0
    var currentMuted: Bool = false
    var enabledAudioTrackIDs: Set<CMPersistentTrackID>?
    var currentURL: URL?
    var audibleGroup: AVMediaSelectionGroup?
    var audibleOptionMap: [String: AVMediaSelectionOption] = [:]
    var legibleGroup: AVMediaSelectionGroup?
    var legibleOptionMap: [String: AVMediaSelectionOption] = [:]
    var audioTrackOptions: [AudioTrackOption] = []
    var audioAssetTracksByOptionID: [String: AVAssetTrack] = [:]
    var embeddedSubtitleOptions: [EmbeddedSubtitleOption] = []
    public internal(set) var lastRequestedEmbeddedSubtitleID: String?
    public internal(set) var embeddedSubtitleSelectCallCount: Int = 0
    var pendingStartAt: Double?
    var pendingAutoPlay: Bool = false
    var isPendingSeekInFlight: Bool = false
    var isSubtitleTrackingActive: Bool = false
    var playbackCommandGeneration: Int = 0

    public enum ItemStatusOutcome: Equatable, Sendable {
        case pending
        case ready
        case failed(String)
    }

    public static func evaluateItemStatus(
        _ status: AVPlayerItem.Status,
        error: Error?,
        httpStatusCode: Int? = nil
    ) -> ItemStatusOutcome {
        switch status {
        case .readyToPlay:
            return .ready
        case .failed:
            if let httpStatusCode, httpStatusCode >= 400 {
                let detail = error?.localizedDescription ?? "Stream error"
                return .failed("HTTP \(httpStatusCode): \(detail)")
            }
            return .failed(error?.localizedDescription ?? "Media item failed to load.")
        case .unknown:
            return .pending
        @unknown default:
            return .pending
        }
    }

    nonisolated public static func shouldFallbackToLibMPV(for url: URL?, httpStatusCode: Int?) -> Bool {
        guard let url else { return false }
        let scheme = url.scheme?.lowercased()
        let supported = url.isFileURL || scheme == "http" || scheme == "https"
        guard supported else { return false }
        if let httpStatusCode, httpStatusCode >= 400 {
            return false
        }
        return true
    }

    nonisolated public static func shouldEmitPlaying(timeControlStatus: AVPlayer.TimeControlStatus) -> Bool {
        timeControlStatus == .playing
    }

    public init() {
        player.actionAtItemEnd = .none
        player.allowsExternalPlayback = true
        // Note: AVPlayer.usesExternalPlaybackWhileExternalScreenIsActive is unavailable on macOS SDK.
        installPeriodicObserver()
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] avPlayer, _ in
            let status = avPlayer.timeControlStatus
            let playing = Self.shouldEmitPlaying(timeControlStatus: status)
            Task { @MainActor [weak self] in
                guard let self, let url = self.currentURL else { return }
                if status == .playing {
                    self.startupDeadlineTask?.cancel()
                    self.startupDeadlineTask = nil
                }
                self.delegate?.engineDidUpdatePlaying(playing)
                if !url.isFileURL {
                    let buffering = (status == .waitingToPlayAtSpecifiedRate)
                    if buffering != self.lastEmittedBuffering {
                        self.lastEmittedBuffering = buffering
                        self.delegate?.engineDidUpdateBuffering(isBuffering: buffering, progress: nil)
                    }
                }
            }
        }
        externalPlaybackObservation = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] avPlayer, _ in
            let isActive = avPlayer.isExternalPlaybackActive
            Task { @MainActor [weak self] in
                self?.delegate?.engineDidUpdateExternalPlayback(isActive)
            }
        }
    }

    deinit {
        startupDeadlineTask?.cancel()
        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        externalPlaybackObservation?.invalidate()
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
        }
        if let endToken = endObserverToken {
            NotificationCenter.default.removeObserver(endToken)
        }
        if let failedToken = failedObserverToken {
            NotificationCenter.default.removeObserver(failedToken)
        }
    }

    public func load(
        url: URL,
        autoPlay: Bool,
        rate: Double,
        volume: Double,
        isMuted: Bool,
        httpHeaders: [String: String]? = nil,
        startAt: Double? = nil
    ) {
        loadTask?.cancel()
        startupDeadlineTask?.cancel()
        startupDeadlineTask = nil
        lastAccessLogEventCount = 0
        if lastEmittedBuffering {
            lastEmittedBuffering = false
            delegate?.engineDidUpdateBuffering(isBuffering: false, progress: nil)
        }
        statusObservation?.invalidate()
        statusObservation = nil
        pendingStartAt = nil
        pendingAutoPlay = false
        isPendingSeekInFlight = false
        playbackCommandGeneration += 1
        if let endToken = endObserverToken {
            NotificationCenter.default.removeObserver(endToken)
            endObserverToken = nil
        }
        if let failedToken = failedObserverToken {
            NotificationCenter.default.removeObserver(failedToken)
            failedObserverToken = nil
        }
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }

        let safeRate = PlaybackRatePreset.clamp(rate)
        let safeVolume = AudioDSPSettings.clampVolume(volume)
        currentURL = url
        currentRate = safeRate
        currentMuted = isMuted
        enabledAudioTrackIDs = nil
        currentDSPSettings.volume = safeVolume
        audioDSPProcessor.detach()
        primaryAudioTrack = nil
        audioDSPAvailable = false
        naturalVideoAspectRatio = nil
        effectiveDisplayDimensions = nil
        artworkData = nil
        clearSelectionCaches()

        let asset = ScenaAVAssetFactory.makeAsset(url: url, httpHeaders: httpHeaders)
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .spectral
        let startupPlan = StreamStartupPolicy.resolve(
            url: url,
            isShortForm: false,
            estimatedBitrateBps: estimatedBitrateProvider?(url)
        )
        player.automaticallyWaitsToMinimizeStalling = startupPlan.waitToMinimizeStalling
        item.preferredForwardBufferDuration = startupPlan.preferredForwardBufferSeconds
        if !url.isFileURL {
            item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
        }
        player.replaceCurrentItem(with: item)
        player.volume = currentDSPSettings.playerVolume
        player.isMuted = isMuted
        syncAudioTrackEnabled(!isMuted)

        endObserverToken = Self.observeEndOfItem(item: item) { [weak self] in
            Task { @MainActor in
                self?.delegate?.engineDidReachEnd()
            }
        }
        failedObserverToken = Self.observeFailedItem(item: item) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === item else { return }
                let statusCode = item.errorLog()?.events.last?.errorStatusCode
                let normalizedStatusCode = statusCode.flatMap { $0 != 0 ? abs($0) : nil }
                let outcome = Self.evaluateItemStatus(.failed, error: error, httpStatusCode: normalizedStatusCode)
                self.startupDeadlineTask?.cancel()
                self.startupDeadlineTask = nil
                self.clearBufferingFlag()
                self.delegate?.engineDidUpdatePlaying(false)
                if case .failed(let message) = outcome {
                    if Self.shouldFallbackToLibMPV(for: self.currentURL, httpStatusCode: normalizedStatusCode) {
                        self.delegate?.engineDidDetectUndecodableVideo(codec: message)
                    } else {
                        self.delegate?.engineDidEncounterError(message)
                    }
                }
            }
        }

        // Always observe item status so HTTP 404/corrupt loads fail loudly even when startAt == nil.
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self, weak item] observedItem, _ in
            guard let item, observedItem === item else { return }
            let status = observedItem.status
            guard status == .readyToPlay || status == .failed else { return }
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, self.player.currentItem === item else { return }
                self.handleItemStatusChange(item, status: status)
            }
        }

        if let startAt, startAt.isFinite, startAt > 0 {
            let clamped = max(0, startAt)
            pendingStartAt = clamped
            pendingAutoPlay = autoPlay
            player.pause()
            delegate?.engineDidUpdatePlaying(false)
        } else if autoPlay {
            startPlayback(for: item, url: url, rate: safeRate)
        } else {
            player.pause()
            delegate?.engineDidUpdatePlaying(false)
        }

        let targetURL = url
        if timeObserverToken == nil {
            installPeriodicObserver()
        }
        loadTask = Task { [weak self] in
            await self?.inspectAsset(asset: asset, url: targetURL)
        }
    }

    func handleItemStatusChange(_ item: AVPlayerItem, status: AVPlayerItem.Status) {
        statusObservation?.invalidate()
        statusObservation = nil

        if status == .readyToPlay {
            syncAudioTrackEnabled(!currentMuted)
        }

        if pendingStartAt != nil {
            handlePendingStartItemStatus(item, status: status)
            return
        }

        let statusCode = item.errorLog()?.events.last?.errorStatusCode
        let normalizedStatusCode = statusCode.flatMap { $0 != 0 ? abs($0) : nil }
        let outcome = Self.evaluateItemStatus(
            status,
            error: item.error,
            httpStatusCode: normalizedStatusCode
        )
        if case .failed(let message) = outcome {
            startupDeadlineTask?.cancel()
            startupDeadlineTask = nil
            clearBufferingFlag()
            delegate?.engineDidUpdatePlaying(false)
            if Self.shouldFallbackToLibMPV(for: currentURL, httpStatusCode: normalizedStatusCode) {
                delegate?.engineDidDetectUndecodableVideo(codec: message)
            } else {
                delegate?.engineDidEncounterError(message)
            }
        }
    }

    func handlePendingStartItemStatus(_ item: AVPlayerItem, status: AVPlayerItem.Status) {
        statusObservation?.invalidate()
        statusObservation = nil
        guard let targetStartAt = pendingStartAt else { return }
        pendingStartAt = nil

        let statusCode = item.errorLog()?.events.last?.errorStatusCode
        let normalizedStatusCode = statusCode.flatMap { $0 != 0 ? abs($0) : nil }
        let outcome = Self.evaluateItemStatus(
            status,
            error: item.error,
            httpStatusCode: normalizedStatusCode
        )
        guard outcome == .ready else {
            pendingAutoPlay = false
            delegate?.engineDidUpdatePlaying(false)
            if case .failed(let message) = outcome {
                if Self.shouldFallbackToLibMPV(for: currentURL, httpStatusCode: normalizedStatusCode) {
                    delegate?.engineDidDetectUndecodableVideo(codec: message)
                } else {
                    delegate?.engineDidEncounterError(message)
                }
            }
            return
        }

        isPendingSeekInFlight = true
        let seekGen = playbackCommandGeneration
        let target = CMTime(seconds: targetStartAt, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] finished in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, self.player.currentItem === item else { return }
                self.completeSeek(targetSeconds: targetStartAt, finished: finished, generation: seekGen)
            }
        }
    }

    func completeSeek(targetSeconds: Double, finished: Bool, generation: Int) {
        guard generation == playbackCommandGeneration else { return }
        isPendingSeekInFlight = false
        let shouldAutoPlay = pendingAutoPlay
        pendingAutoPlay = false
        if finished {
            delegate?.engineDidUpdateTime(targetSeconds)
        }
        if shouldAutoPlay {
            if let url = currentURL, let item = player.currentItem {
                startPlayback(for: item, url: url, rate: currentRate)
            } else {
                player.playImmediately(atRate: Float(currentRate))
            }
        }
    }

    private func startPlayback(for item: AVPlayerItem, url: URL, rate: Double) {
        let safeRate = Float(PlaybackRatePreset.clamp(rate))
        startupDeadlineTask?.cancel()
        startupDeadlineTask = nil
        if url.isFileURL {
            player.playImmediately(atRate: safeRate)
            return
        }
        player.rate = safeRate
        let waitCap = StreamStartupPolicy.startupWaitCapSeconds
        startupDeadlineTask = Task { @MainActor [weak self, weak item] in
            do {
                try await Task.sleep(for: .seconds(waitCap))
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  let item,
                  self.player.currentItem === item,
                  self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                  item.status == .readyToPlay,
                  !item.loadedTimeRanges.isEmpty else {
                return
            }
            self.startupDeadlineTask = nil
            self.player.playImmediately(atRate: safeRate)
        }
    }

    private func clearBufferingFlag() {
        if lastEmittedBuffering {
            lastEmittedBuffering = false
            delegate?.engineDidUpdateBuffering(isBuffering: false, progress: nil)
        }
    }

    public func play(rate: Double) {
        let safeRate = rate.isFinite ? max(0.1, rate) : currentRate
        currentRate = safeRate
        if pendingStartAt != nil || isPendingSeekInFlight {
            pendingAutoPlay = true
            return
        }
        playbackCommandGeneration += 1
        player.playImmediately(atRate: Float(safeRate))
    }

    public func pause() {
        playbackCommandGeneration += 1
        startupDeadlineTask?.cancel()
        startupDeadlineTask = nil
        pendingAutoPlay = false
        isPendingSeekInFlight = false
        player.pause()
        clearBufferingFlag()
        delegate?.engineDidUpdatePlaying(false)
    }

    public func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let clamped = max(0, seconds)
        if pendingStartAt != nil {
            pendingStartAt = clamped
            return
        }
        let shouldResume = isPendingSeekInFlight ? pendingAutoPlay : false
        playbackCommandGeneration += 1
        let seekGen = playbackCommandGeneration
        isPendingSeekInFlight = shouldResume
        pendingAutoPlay = shouldResume
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        audioDSPProcessor.flushDelayBuffer()
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if shouldResume {
                    self.completeSeek(targetSeconds: clamped, finished: finished, generation: seekGen)
                } else if finished, self.playbackCommandGeneration == seekGen {
                    self.delegate?.engineDidUpdateTime(clamped)
                }
            }
        }
    }

    public func setRate(_ rate: Double) {
        guard rate.isFinite else { return }
        let clamped = PlaybackRatePreset.clamp(rate)
        currentRate = clamped
        if player.timeControlStatus == .playing || player.rate != 0 {
            player.rate = Float(clamped)
        }
    }

    public func setVolume(_ volume: Double) {
        guard volume.isFinite else { return }
        currentDSPSettings.volume = AudioDSPSettings.clampVolume(volume)
        player.volume = effectivePlayerVolume()
        if audioDSPAvailable {
            audioDSPProcessor.updateSettings(currentDSPSettings, item: player.currentItem, audioTrack: primaryAudioTrack)
        }
    }

    public func setFadeGain(_ gain: Double) {
        guard gain.isFinite else { return }
        fadeGain = max(0.0, min(1.0, gain))
        player.volume = effectivePlayerVolume()
    }

    private func effectivePlayerVolume() -> Float {
        currentDSPSettings.playerVolume * Float(fadeGain)
    }

    public func applyAudioDSPSettings(_ settings: AudioDSPSettings) {
        currentDSPSettings = settings
        player.volume = effectivePlayerVolume()
        if audioDSPAvailable {
            audioDSPProcessor.updateSettings(settings, item: player.currentItem, audioTrack: primaryAudioTrack)
        }
    }

    public func setMuted(_ isMuted: Bool) {
        currentMuted = isMuted
        player.isMuted = isMuted
        syncAudioTrackEnabled(!isMuted)
    }

    nonisolated static func resolveAudioTrackEnabledUpdates(
        tracks: [(trackID: CMPersistentTrackID, isEnabled: Bool)],
        enabled: Bool,
        savedIDs: Set<CMPersistentTrackID>?
    ) -> (updates: [CMPersistentTrackID: Bool], nextSavedIDs: Set<CMPersistentTrackID>?) {
        guard !tracks.isEmpty else { return ([:], savedIDs) }

        if enabled {
            // Only restore previously active track IDs so alternate/commentary tracks stay untouched.
            guard let savedIDs else { return ([:], nil) }
            var updates: [CMPersistentTrackID: Bool] = [:]
            for entry in tracks {
                let shouldEnable = savedIDs.contains(entry.trackID)
                if entry.isEnabled != shouldEnable {
                    updates[entry.trackID] = shouldEnable
                }
            }
            return (updates, nil)
        }

        let nextSaved: Set<CMPersistentTrackID>
        if let savedIDs {
            nextSaved = savedIDs
        } else {
            let activeIDs = Set(tracks.filter(\.isEnabled).map(\.trackID))
            if !activeIDs.isEmpty {
                nextSaved = activeIDs
            } else if let firstID = tracks.first?.trackID {
                nextSaved = [firstID]
            } else {
                nextSaved = []
            }
        }
        var updates: [CMPersistentTrackID: Bool] = [:]
        for entry in tracks where entry.isEnabled {
            updates[entry.trackID] = false
        }
        return (updates, nextSaved)
    }

    func syncAudioTrackEnabled(_ enabled: Bool) {
        guard let item = player.currentItem else { return }
        let audioTracks = item.tracks.compactMap { track -> (track: AVPlayerItemTrack, trackID: CMPersistentTrackID)? in
            guard let assetTrack = track.assetTrack, assetTrack.mediaType == .audio else { return nil }
            return (track, assetTrack.trackID)
        }
        guard !audioTracks.isEmpty else { return }

        let resolution = Self.resolveAudioTrackEnabledUpdates(
            tracks: audioTracks.map { ($0.trackID, $0.track.isEnabled) },
            enabled: enabled,
            savedIDs: enabledAudioTrackIDs
        )
        enabledAudioTrackIDs = resolution.nextSavedIDs
        for entry in audioTracks {
            if let shouldEnable = resolution.updates[entry.trackID], entry.track.isEnabled != shouldEnable {
                entry.track.isEnabled = shouldEnable
            }
        }
    }

    public func selectAudioTrack(id: String) {
        guard let item = player.currentItem,
              let group = audibleGroup,
              let option = audibleOptionMap[id] else {
            return
        }
        item.select(option, in: group)
        enabledAudioTrackIDs = nil
        if currentMuted {
            syncAudioTrackEnabled(false)
        }
        if audioDSPAvailable {
            let matchedTrack = audioAssetTracksByOptionID[id]
                ?? item.tracks.first(where: { $0.isEnabled && $0.assetTrack?.mediaType == .audio })?.assetTrack
            if let matchedTrack {
                primaryAudioTrack = matchedTrack
                audioDSPProcessor.rebind(to: item, audioTrack: matchedTrack)
            }
        }
        audioTrackOptions = audioTrackOptions.map { existing in
            AudioTrackOption(
                id: existing.id,
                displayName: existing.displayName,
                languageCode: existing.languageCode,
                isSelected: existing.id == id
            )
        }
        let activeEmbeddedID = currentSelectedEmbeddedSubtitleID(for: item)
        delegate?.engineDidUpdateTrackOptions(
            audio: audioTrackOptions,
            embeddedSubtitles: embeddedSubtitleOptions,
            activeEmbeddedSubtitleID: activeEmbeddedID
        )
    }

    public func selectEmbeddedSubtitle(id: String?) {
        lastRequestedEmbeddedSubtitleID = id
        embeddedSubtitleSelectCallCount += 1
        guard let item = player.currentItem, let group = legibleGroup else { return }
        if let id, let option = legibleOptionMap[id] {
            item.select(option, in: group)
        } else {
            item.select(nil, in: group)
        }
    }

    public func stepFrame(by count: Int) {
        guard count != 0 else { return }
        pause()
        guard let item = player.currentItem else { return }
        if count > 0 && !item.canStepForward {
            return
        }
        if count < 0 && !item.canStepBackward {
            return
        }
        item.step(byCount: count)
        let seconds = player.currentTime().seconds
        if seconds.isFinite {
            delegate?.engineDidUpdateTime(max(0, seconds))
        }
    }

    func clearSelectionCaches() {
        audibleGroup = nil
        audibleOptionMap.removeAll()
        audioAssetTracksByOptionID.removeAll()
        legibleGroup = nil
        legibleOptionMap.removeAll()
        audioTrackOptions.removeAll()
        embeddedSubtitleOptions.removeAll()
    }

    func currentSelectedEmbeddedSubtitleID(for item: AVPlayerItem) -> String? {
        guard let group = legibleGroup,
              let selected = item.currentMediaSelection.selectedMediaOption(in: group) else {
            return nil
        }
        return legibleOptionMap.first(where: { $0.value == selected })?.key
    }

    public func stop() {
        loadTask?.cancel()
        loadTask = nil
        startupDeadlineTask?.cancel()
        startupDeadlineTask = nil
        lastAccessLogEventCount = 0
        clearBufferingFlag()
        statusObservation?.invalidate()
        statusObservation = nil
        pendingStartAt = nil
        pendingAutoPlay = false
        isPendingSeekInFlight = false
        playbackCommandGeneration += 1
        if let endToken = endObserverToken {
            NotificationCenter.default.removeObserver(endToken)
            endObserverToken = nil
        }
        if let failedToken = failedObserverToken {
            NotificationCenter.default.removeObserver(failedToken)
            failedObserverToken = nil
        }
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        audioDSPProcessor.flushDelayBuffer()
        audioDSPProcessor.detach()
        primaryAudioTrack = nil
        audioDSPAvailable = false
        naturalVideoAspectRatio = nil
        effectiveDisplayDimensions = nil
        artworkData = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        enabledAudioTrackIDs = nil
        currentURL = nil
        clearSelectionCaches()
        delegate?.engineDidUpdatePlaying(false)
        delegate?.engineDidUpdateTime(0)
        delegate?.engineDidUpdateDuration(0)
        delegate?.engineDidUpdateChapters([])
        delegate?.engineDidUpdateAudioDSPAvailability(available: false, reason: nil)
        delegate?.engineDidUpdateExternalPlayback(false)
        delegate?.engineDidUpdateTrackOptions(audio: [], embeddedSubtitles: [], activeEmbeddedSubtitleID: nil)
    }

    func handlePeriodicTick(seconds: Double, playing: Bool) {
        guard pendingStartAt == nil, !isPendingSeekInFlight else { return }
        delegate?.engineDidUpdateTime(seconds)
        delegate?.engineDidUpdatePlaying(playing)
        if let url = currentURL,
           !url.isFileURL,
           let events = player.currentItem?.accessLog()?.events,
           events.count != lastAccessLogEventCount {
            lastAccessLogEventCount = events.count
            if let bps = events.last?.observedBitrate, bps.isFinite, bps > 0 {
                delegate?.engineDidObserveThroughput(bitsPerSecond: bps, host: url.host)
            }
        }
    }

    public func setSubtitleTrackingActive(_ active: Bool) {
        guard isSubtitleTrackingActive != active else { return }
        isSubtitleTrackingActive = active
        if timeObserverToken != nil || currentURL != nil {
            installPeriodicObserver()
        }
    }

    var periodicObserverIntervalSeconds: Double {
        isSubtitleTrackingActive ? 0.15 : 0.25
    }

    private func installPeriodicObserver() {
        if let existing = timeObserverToken {
            player.removeTimeObserver(existing)
            timeObserverToken = nil
        }
        let interval = CMTime(seconds: periodicObserverIntervalSeconds, preferredTimescale: 600)
        timeObserverToken = Self.addPeriodicObserver(
            to: player,
            interval: interval
        ) { [weak self] seconds, playing in
            MainActor.assumeIsolated {
                self?.handlePeriodicTick(seconds: seconds, playing: playing)
            }
        }
    }

    public func setAudioOutputDevice(uid: String?) {
        let normalized = (uid?.isEmpty == false) ? uid : nil
        player.audioOutputDeviceUniqueID = normalized
    }

}
