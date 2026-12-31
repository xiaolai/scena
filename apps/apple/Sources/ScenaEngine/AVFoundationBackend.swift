import AVFoundation
import Foundation

@MainActor
public final class AVFoundationBackend: MediaEngine {
    public let backendKind: BackendKind = .avFoundation
    public weak var delegate: MediaEngineDelegate?

    public let player = AVPlayer()
    public let audioDSPProcessor = AudioDSPProcessor()
    public var estimatedBitrateProvider: ((URL) -> Double?)?
    public private(set) var naturalVideoAspectRatio: Double?
    public private(set) var artworkData: Data?
    private var primaryAudioTrack: AVAssetTrack?
    private var audioDSPAvailable: Bool = false
    private var currentDSPSettings = AudioDSPSettings()
    public private(set) var fadeGain: Double = 1.0

    private nonisolated(unsafe) var timeObserverToken: Any?
    private nonisolated(unsafe) var endObserverToken: NSObjectProtocol?
    private nonisolated(unsafe) var failedObserverToken: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var externalPlaybackObservation: NSKeyValueObservation?
    private var loadTask: Task<Void, Never>?
    private var startupDeadlineTask: Task<Void, Never>?
    private var lastAccessLogEventCount: Int = 0
    private var lastEmittedBuffering: Bool = false
    private var currentRate: Double = 1.0
    private var currentURL: URL?
    private var audibleGroup: AVMediaSelectionGroup?
    private var audibleOptionMap: [String: AVMediaSelectionOption] = [:]
    private var legibleGroup: AVMediaSelectionGroup?
    private var legibleOptionMap: [String: AVMediaSelectionOption] = [:]
    private var audioTrackOptions: [AudioTrackOption] = []
    private var audioAssetTracksByOptionID: [String: AVAssetTrack] = [:]
    private var embeddedSubtitleOptions: [EmbeddedSubtitleOption] = []
    public private(set) var lastRequestedEmbeddedSubtitleID: String?
    public private(set) var embeddedSubtitleSelectCallCount: Int = 0
    var pendingStartAt: Double?
    var pendingAutoPlay: Bool = false
    private var isPendingSeekInFlight: Bool = false
    private var isSubtitleTrackingActive: Bool = false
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

    nonisolated public static func shouldEmitPlaying(timeControlStatus: AVPlayer.TimeControlStatus) -> Bool {
        timeControlStatus == .playing
    }

    public init() {
        player.actionAtItemEnd = .none
        player.allowsExternalPlayback = true
        // Note: AVPlayer.usesExternalPlaybackWhileExternalScreenIsActive is unavailable on macOS SDK.
        installPeriodicObserver()
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, let url = self.currentURL else { return }
                // A pause may have happened while this callback was queued.
                let status = self.player.timeControlStatus
                let playing = Self.shouldEmitPlaying(timeControlStatus: status)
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
        currentDSPSettings.volume = safeVolume
        audioDSPProcessor.detach()
        primaryAudioTrack = nil
        audioDSPAvailable = false
        naturalVideoAspectRatio = nil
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

        endObserverToken = Self.observeEndOfItem(item: item) { [weak self] in
            Task { @MainActor in
                self?.delegate?.engineDidReachEnd()
            }
        }
        failedObserverToken = Self.observeFailedItem(item: item) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === item else { return }
                let statusCode = item.errorLog()?.events.last?.errorStatusCode
                let outcome = Self.evaluateItemStatus(.failed, error: error, httpStatusCode: statusCode.flatMap { $0 != 0 ? abs($0) : nil })
                self.startupDeadlineTask?.cancel()
                self.startupDeadlineTask = nil
                self.clearBufferingFlag()
                self.delegate?.engineDidUpdatePlaying(false)
                if case .failed(let message) = outcome {
                    if self.currentURL?.isFileURL == true {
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

        if pendingStartAt != nil {
            handlePendingStartItemStatus(item, status: status)
            return
        }

        let statusCode = item.errorLog()?.events.last?.errorStatusCode
        let outcome = Self.evaluateItemStatus(
            status,
            error: item.error,
            httpStatusCode: statusCode.flatMap { $0 != 0 ? abs($0) : nil }
        )
        if case .failed(let message) = outcome {
            startupDeadlineTask?.cancel()
            startupDeadlineTask = nil
            clearBufferingFlag()
            delegate?.engineDidUpdatePlaying(false)
            if currentURL?.isFileURL == true {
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
        let outcome = Self.evaluateItemStatus(
            status,
            error: item.error,
            httpStatusCode: statusCode.flatMap { $0 != 0 ? abs($0) : nil }
        )
        guard outcome == .ready else {
            pendingAutoPlay = false
            delegate?.engineDidUpdatePlaying(false)
            if case .failed(let message) = outcome {
                if currentURL?.isFileURL == true {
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
        player.isMuted = isMuted
    }

    public func selectAudioTrack(id: String) {
        guard let item = player.currentItem,
              let group = audibleGroup,
              let option = audibleOptionMap[id] else {
            return
        }
        item.select(option, in: group)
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

    private func clearSelectionCaches() {
        audibleGroup = nil
        audibleOptionMap.removeAll()
        audioAssetTracksByOptionID.removeAll()
        legibleGroup = nil
        legibleOptionMap.removeAll()
        audioTrackOptions.removeAll()
        embeddedSubtitleOptions.removeAll()
    }

    private func currentSelectedEmbeddedSubtitleID(for item: AVPlayerItem) -> String? {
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
        artworkData = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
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

    private func inspectAsset(asset: AVURLAsset, url: URL) async {
        do {
            let durationTime = try await asset.load(.duration)
            let durationSeconds = durationTime.seconds.isFinite ? max(0, durationTime.seconds) : 0
            let avTracks = try await asset.load(.tracks)

            var parsedTracks: [MediaTrack] = []
            var width: Int?
            var height: Int?
            var videoTrackCount = 0
            var playableVideoTrackCount = 0
            var undecodableVideoCodecs: [String] = []
            var audioCount = 0
            var subtitleCount = 0
            var firstAudioCodecLabel: String?
            var firstAudioTrack: AVAssetTrack?

            for (index, track) in avTracks.enumerated() {
                let mediaType = track.mediaType
                let language = try? await track.load(.languageCode)
                let naturalSize = try? await track.load(.naturalSize)
                let preferredTransform = (try? await track.load(.preferredTransform)) ?? .identity
                let formatDescriptions = (try? await track.load(.formatDescriptions)) ?? []

                let codec: String? = formatDescriptions.first.map { desc in
                    let subType = CMFormatDescriptionGetMediaSubType(desc)
                    return Self.fourCCString(subType)
                }

                let kind: MediaTrackKind
                let title: String
                let formattedLanguage = TrackLanguageFormatter.languageName(for: language)
                let formattedCodec = TrackLanguageFormatter.codecLabel(for: codec)
                switch mediaType {
                case .video:
                    kind = .video
                    videoTrackCount += 1
                    let trackPlayable = (try? await track.load(.isPlayable)) ?? true
                    if trackPlayable {
                        playableVideoTrackCount += 1
                    } else if let codecLabel = formattedCodec ?? codec {
                        undecodableVideoCodecs.append(codecLabel)
                    }
                    if let naturalSize {
                        let transformed = naturalSize.applying(preferredTransform)
                        width = Int(abs(transformed.width).rounded())
                        height = Int(abs(transformed.height).rounded())
                    }
                    if let tier = TrackLanguageFormatter.resolutionTier(width: width, height: height) {
                        title = formattedCodec.map { "\(tier) · \($0)" } ?? tier
                    } else {
                        title = formattedCodec ?? "Video \(index + 1)"
                    }
                case .audio:
                    kind = .audio
                    if firstAudioTrack == nil {
                        firstAudioTrack = track
                    }
                    if firstAudioCodecLabel == nil {
                        firstAudioCodecLabel = formattedCodec
                    }
                    if let formattedLanguage {
                        title = formattedLanguage
                    } else if audioCount == 0 {
                        title = formattedCodec.map { "Default Audio (\($0))" } ?? "Default Audio"
                    } else {
                        title = formattedCodec.map { "Track \(audioCount + 1) (\($0))" } ?? "Track \(audioCount + 1)"
                    }
                    audioCount += 1
                case .subtitle, .closedCaption, .text:
                    kind = .subtitle
                    title = formattedLanguage ?? "Subtitle \(subtitleCount + 1)"
                    subtitleCount += 1
                default:
                    kind = .other
                    title = "Track \(index + 1)"
                }

                parsedTracks.append(
                    MediaTrack(
                        id: "\(track.trackID)",
                        kind: kind,
                        title: title,
                        language: language,
                        codec: formattedCodec,
                        isDefault: index == 0
                    )
                )
            }

            let loadedAudibleGroup = try? await asset.loadMediaSelectionGroup(for: .audible)
            let loadedLegibleGroup = try? await asset.loadMediaSelectionGroup(for: .legible)
            let loadedChapters = await Self.loadChapters(from: asset, duration: durationSeconds)
            let hasProtectedContent = (try? await asset.load(.hasProtectedContent)) ?? false
            let commonMetadata = (try? await asset.load(.commonMetadata)) ?? []
            var metaTitle: String?
            var metaArtist: String?
            var metaAlbum: String?
            var metaArtwork: Data?
            for metaItem in commonMetadata {
                guard let key = metaItem.commonKey else { continue }
                switch key {
                case .commonKeyTitle:
                    if metaTitle == nil {
                        metaTitle = (try? await metaItem.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                case .commonKeyArtist:
                    if metaArtist == nil {
                        metaArtist = (try? await metaItem.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                case .commonKeyAlbumName:
                    if metaAlbum == nil {
                        metaAlbum = (try? await metaItem.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                case .commonKeyArtwork:
                    if metaArtwork == nil {
                        metaArtwork = try? await metaItem.load(.dataValue)
                    }
                default:
                    break
                }
            }
            var audioSampleRateHz: Double?
            var audioChannels: Int?
            var audioBitRateBps: Double?
            if let firstAudioTrack {
                let est = try? await firstAudioTrack.load(.estimatedDataRate)
                if let est, est.isFinite, est > 0 { audioBitRateBps = Double(est) }
                let fmts = (try? await firstAudioTrack.load(.formatDescriptions)) ?? []
                if let desc = fmts.first, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
                    if asbd.pointee.mSampleRate.isFinite, asbd.pointee.mSampleRate > 0 {
                        audioSampleRateHz = asbd.pointee.mSampleRate
                    }
                    if asbd.pointee.mChannelsPerFrame > 0 {
                        audioChannels = Int(asbd.pointee.mChannelsPerFrame)
                    }
                }
            }

            guard !Task.isCancelled, currentURL == url else { return }

            let hasUndecodableVideoOnly = videoTrackCount > 0 && playableVideoTrackCount == 0
            let undecodableCodecDesc = undecodableVideoCodecs.isEmpty
                ? "unknown codec"
                : undecodableVideoCodecs.joined(separator: ", ")

            if let w = width, let h = height, w > 0, h > 0 {
                naturalVideoAspectRatio = Double(w) / Double(h)
            }
            artworkData = metaArtwork
            primaryAudioTrack = firstAudioTrack
            let canTapAudio = !hasUndecodableVideoOnly && AudioDSPProcessor.isTappableURL(url) && firstAudioTrack != nil && !hasProtectedContent
            audioDSPAvailable = canTapAudio
            if canTapAudio, let item = player.currentItem, let audioTrack = firstAudioTrack, !currentDSPSettings.isBypassed {
                audioDSPProcessor.attachIfNeeded(to: item, audioTrack: audioTrack)
            }

            let fileSize: Int64? = url.isFileURL
                ? (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                : nil
            let fallbackContainer = url.pathExtension.isEmpty && !url.isFileURL ? "STREAM" : url.pathExtension.uppercased()
            let resolvedTitle = (metaTitle?.isEmpty == false) ? metaTitle! : Self.fallbackTitle(for: url)
            let info = MediaInfo(
                url: url,
                title: resolvedTitle,
                container: fallbackContainer,
                duration: durationSeconds,
                resolutionWidth: width,
                resolutionHeight: height,
                fileSizeBytes: fileSize,
                artist: (metaArtist?.isEmpty == false) ? metaArtist : nil,
                album: (metaAlbum?.isEmpty == false) ? metaAlbum : nil,
                sampleRateHz: audioSampleRateHz,
                bitRateBps: audioBitRateBps,
                channelCount: audioChannels,
                audioCodec: firstAudioCodecLabel
            )

            populateSelectionGroups(
                audible: loadedAudibleGroup,
                legible: loadedLegibleGroup,
                currentItem: player.currentItem,
                defaultAudioCodecLabel: firstAudioCodecLabel,
                assetAudioTracks: avTracks.filter { $0.mediaType == .audio }
            )

            delegate?.engineDidUpdateDuration(durationSeconds)
            delegate?.engineDidUpdateMetadata(info: info, tracks: parsedTracks)
            delegate?.engineDidUpdateChapters(loadedChapters)
            delegate?.engineDidUpdateAudioDSPAvailability(
                available: canTapAudio,
                reason: canTapAudio ? nil : "Audio DSP unavailable for this stream"
            )
            let activeEmbeddedID = player.currentItem.flatMap { currentSelectedEmbeddedSubtitleID(for: $0) }
            delegate?.engineDidUpdateTrackOptions(
                audio: audioTrackOptions,
                embeddedSubtitles: embeddedSubtitleOptions,
                activeEmbeddedSubtitleID: activeEmbeddedID
            )
            if hasUndecodableVideoOnly {
                delegate?.engineDidDetectUndecodableVideo(codec: undecodableCodecDesc)
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, currentURL == url else { return }
            delegate?.engineDidEncounterError("Failed to inspect media: \(error.localizedDescription)")
        }
    }

    private func populateSelectionGroups(
        audible: AVMediaSelectionGroup?,
        legible: AVMediaSelectionGroup?,
        currentItem: AVPlayerItem?,
        defaultAudioCodecLabel: String? = nil,
        assetAudioTracks: [AVAssetTrack] = []
    ) {
        clearSelectionCaches()
        audibleGroup = audible
        legibleGroup = legible

        if let audible {
            let selectedAudio = currentItem?.currentMediaSelection.selectedMediaOption(in: audible)
            for (index, option) in audible.options.enumerated() {
                let rawTag = option.extendedLanguageTag ?? option.locale?.identifier
                let displayName = Self.formattedOptionName(
                    option,
                    rawTag: rawTag,
                    fallbackPrefix: "Track",
                    index: index,
                    defaultAudioCodecLabel: index == 0 ? defaultAudioCodecLabel : nil
                )
                let id = "\(index):\(rawTag ?? "und"):\(displayName)"
                audibleOptionMap[id] = option
                if index < assetAudioTracks.count {
                    audioAssetTracksByOptionID[id] = assetAudioTracks[index]
                }
                audioTrackOptions.append(
                    AudioTrackOption(
                        id: id,
                        displayName: displayName,
                        languageCode: TrackLanguageFormatter.normalizedLanguageTag(rawTag),
                        isSelected: option == selectedAudio || (selectedAudio == nil && option == audible.defaultOption)
                    )
                )
            }
        }

        if let legible {
            for (index, option) in legible.options.enumerated() {
                let rawTag = option.extendedLanguageTag ?? option.locale?.identifier
                let isForced = option.hasMediaCharacteristic(.containsOnlyForcedSubtitles)
                let isSDH = option.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility)
                    || option.hasMediaCharacteristic(.transcribesSpokenDialogForAccessibility)
                var baseName = Self.formattedOptionName(option, rawTag: rawTag, fallbackPrefix: "Subtitle", index: index)
                var qualifiers: [String] = []
                if isForced && !baseName.localizedCaseInsensitiveContains("forced") {
                    qualifiers.append("Forced")
                }
                if isSDH && !baseName.localizedCaseInsensitiveContains("sdh") && !baseName.localizedCaseInsensitiveContains("cc") {
                    qualifiers.append("SDH")
                }
                if !qualifiers.isEmpty {
                    baseName = "\(baseName) · \(qualifiers.joined(separator: " "))"
                }
                let id = "\(index):\(rawTag ?? "und"):\(baseName)"
                legibleOptionMap[id] = option
                embeddedSubtitleOptions.append(
                    EmbeddedSubtitleOption(
                        id: id,
                        displayName: baseName,
                        languageCode: TrackLanguageFormatter.normalizedLanguageTag(rawTag),
                        isDefault: option == legible.defaultOption,
                        isForced: isForced
                    )
                )
            }
        }
    }

    private static func formattedOptionName(
        _ option: AVMediaSelectionOption,
        rawTag: String?,
        fallbackPrefix: String,
        index: Int,
        defaultAudioCodecLabel: String? = nil
    ) -> String {
        if let formattedLang = TrackLanguageFormatter.languageName(for: rawTag) {
            return formattedLang
        }
        let optionName = option.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !optionName.isEmpty {
            let lowered = optionName.lowercased()
            if lowered != "und" && lowered != "unknown" && lowered != "undetermined" && !lowered.contains("unknown language") {
                return optionName
            }
        }
        if fallbackPrefix == "Track" && index == 0 {
            return defaultAudioCodecLabel.map { "Default Audio (\($0))" } ?? "Default Audio"
        }
        return "\(fallbackPrefix) \(index + 1)"
    }

    private static func fallbackTitle(for url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        if !stem.isEmpty && stem != "/" {
            return stem
        }
        return url.host ?? url.absoluteString
    }

    private static func loadChapters(from asset: AVURLAsset, duration: Double) async -> [MediaChapter] {
        let preferred = Locale.preferredLanguages.isEmpty ? ["en"] : Locale.preferredLanguages
        guard let groups = try? await asset.loadChapterMetadataGroups(
            bestMatchingPreferredLanguages: preferred
        ), !groups.isEmpty else {
            return []
        }
        var chapters: [MediaChapter] = []
        chapters.reserveCapacity(groups.count)
        for (idx, group) in groups.enumerated() {
            let start = max(0, group.timeRange.start.seconds.isFinite ? group.timeRange.start.seconds : 0)
            let rawDuration = group.timeRange.duration.seconds
            let end: Double
            if rawDuration.isFinite, rawDuration > 0 {
                end = start + rawDuration
            } else if idx + 1 < groups.count {
                let nextStart = groups[idx + 1].timeRange.start.seconds
                end = nextStart.isFinite ? max(start, nextStart) : duration
            } else {
                end = max(start, duration)
            }
            let titleItems = AVMetadataItem.metadataItems(
                from: group.items,
                filteredByIdentifier: .commonIdentifierTitle
            )
            var title = "Chapter \(idx + 1)"
            if let item = titleItems.first, let value = try? await item.load(.stringValue) {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    title = trimmed
                }
            }
            chapters.append(MediaChapter(id: idx, title: title, startTime: start, endTime: end))
        }
        return chapters
    }

    public func setAudioOutputDevice(uid: String?) {
        let normalized = (uid?.isEmpty == false) ? uid : nil
        player.audioOutputDeviceUniqueID = normalized
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "unknown"
    }

    nonisolated private static func addPeriodicObserver(
        to player: AVPlayer,
        interval: CMTime,
        onTick: @escaping @Sendable (Double, Bool) -> Void
    ) -> Any {
        player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            let seconds = time.seconds.isFinite ? max(0, time.seconds) : 0
            let isPlaying = Self.shouldEmitPlaying(timeControlStatus: player.timeControlStatus)
            onTick(seconds, isPlaying)
        }
    }

    nonisolated private static func observeEndOfItem(
        item: AVPlayerItem,
        onEnd: @escaping @Sendable () -> Void
    ) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            onEnd()
        }
    }

    nonisolated private static func observeFailedItem(
        item: AVPlayerItem,
        onFailure: @escaping @Sendable (Error?) -> Void
    ) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { notification in
            let err = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            onFailure(err)
        }
    }
}
