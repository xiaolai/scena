import Foundation

extension PlaybackSession {
    public func loadExternalSubtitle(url: URL, asSecondary: Bool = false) throws -> ExternalSubtitleTrack {
        let track = try SubtitleParser.loadFile(at: url)
        if let idx = externalSubtitles.firstIndex(where: { $0.id == track.id }) {
            externalSubtitles[idx] = track
        } else {
            externalSubtitles.append(track)
        }
        if asSecondary {
            selectSecondarySubtitle(.external(track.id))
        } else {
            userDidSelectSubtitle = true
            selectSubtitle(.external(track.id), markUserChoice: true)
        }
        return track
    }

    private func selectActiveEmbeddedSubtitle(id: String?) {
        if backendKind == .libmpv {
            mpvBackend.selectEmbeddedSubtitle(id: id)
        } else {
            avBackend.selectEmbeddedSubtitle(id: id)
        }
    }

    private func selectActiveSecondaryEmbeddedSubtitle(id: String?) {
        if backendKind == .libmpv {
            mpvBackend.selectSecondaryEmbeddedSubtitle(id: id)
        } else {
            avBackend.selectEmbeddedSubtitle(id: id)
        }
    }

    public func applySubtitleAppearance(_ appearance: SubtitleAppearance, secondaryTopAnchored: Bool? = nil) {
        subtitleAppearance = appearance
        mpvBackend.applySubtitleAppearance(appearance, secondaryTopAnchored: secondaryTopAnchored)
    }

    public func selectSubtitle(_ selection: SubtitleSelection, markUserChoice: Bool = true) {
        if markUserChoice {
            userDidSelectSubtitle = true
        }
        secondarySubtitleWarning = nil
        switch selection {
        case .off:
            subtitleLoadGeneration += 1
            selectActiveEmbeddedSubtitle(id: nil)
            subtitleSelection = .off
            setActiveSubtitleTextIfChanged(nil)
        case .embedded(let id):
            subtitleLoadGeneration += 1
            guard embeddedSubtitles.contains(where: { $0.id == id }) else {
                selectActiveEmbeddedSubtitle(id: nil)
                subtitleSelection = .off
                setActiveSubtitleTextIfChanged(nil)
                return
            }
            // Mutual exclusion applies only to AVFoundation; libmpv supports dual embedded tracks via secondary-sid.
            if case .embedded(let secID) = secondarySubtitleSelection {
                if secID == id {
                    secondarySubtitleSelection = .off
                    if backendKind == .libmpv {
                        mpvBackend.selectSecondaryEmbeddedSubtitle(id: nil)
                    }
                    setActiveSecondaryCueTextIfChanged(nil)
                } else if backendKind != .libmpv {
                    secondarySubtitleSelection = .off
                    setActiveSecondaryCueTextIfChanged(nil)
                    secondarySubtitleWarning = "Two embedded subtitle tracks cannot be shown simultaneously."
                }
            }
            selectActiveEmbeddedSubtitle(id: id)
            subtitleSelection = .embedded(id)
            lastActiveSubtitleSelection = .embedded(id)
            setActiveSubtitleTextIfChanged(nil)
        case .external(let id):
            subtitleLoadGeneration += 1
            let loadGen = subtitleLoadGeneration
            guard let track = externalSubtitles.first(where: { $0.id == id }) else { return }
            if track.isLoaded {
                applyLoadedPrimaryExternalSubtitle(id: id)
                return
            }
            loadExternalSubtitleAsync(id: id, url: track.url, generation: loadGen, isSecondary: false)
            return
        }
        syncSubtitleTrackingFlag()
    }

    public func selectSecondarySubtitle(_ selection: SubtitleSelection) {
        secondarySubtitleWarning = nil
        switch selection {
        case .off:
            secondarySubtitleLoadGeneration += 1
            if case .embedded = secondarySubtitleSelection {
                selectActiveSecondaryEmbeddedSubtitle(id: nil)
            }
            secondarySubtitleSelection = .off
            setActiveSecondaryCueTextIfChanged(nil)
        case .embedded(let id):
            secondarySubtitleLoadGeneration += 1
            guard embeddedSubtitles.contains(where: { $0.id == id }) else {
                secondarySubtitleSelection = .off
                if backendKind == .libmpv {
                    mpvBackend.selectSecondaryEmbeddedSubtitle(id: nil)
                }
                setActiveSecondaryCueTextIfChanged(nil)
                return
            }
            if subtitleSelection == .embedded(id) {
                secondarySubtitleWarning = "Already selected as primary subtitle"
                return
            }
            if case .embedded = subtitleSelection, backendKind != .libmpv {
                secondarySubtitleSelection = .off
                setActiveSecondaryCueTextIfChanged(nil)
                secondarySubtitleWarning = "Two embedded subtitle tracks cannot be shown simultaneously."
                syncSubtitleTrackingFlag()
                return
            }
            selectActiveSecondaryEmbeddedSubtitle(id: id)
            secondarySubtitleSelection = .embedded(id)
            setActiveSecondaryCueTextIfChanged(nil)
        case .external(let id):
            secondarySubtitleLoadGeneration += 1
            let loadGen = secondarySubtitleLoadGeneration
            guard let track = externalSubtitles.first(where: { $0.id == id }) else { return }
            if track.isLoaded {
                applyLoadedSecondaryExternalSubtitle(id: id)
                return
            }
            loadExternalSubtitleAsync(id: id, url: track.url, generation: loadGen, isSecondary: true)
            return
        }
        syncSubtitleTrackingFlag()
    }

    private func applyLoadedPrimaryExternalSubtitle(id: String) {
        if secondarySubtitleSelection == .external(id) {
            secondarySubtitleSelection = .off
            setActiveSecondaryCueTextIfChanged(nil)
        }
        if case .embedded = secondarySubtitleSelection, backendKind != .libmpv {
            // Preserve active embedded secondary track when external primary finishes loading asynchronously.
        } else {
            selectActiveEmbeddedSubtitle(id: nil)
        }
        subtitleSelection = .external(id)
        lastActiveSubtitleSelection = .external(id)
        refreshActiveSubtitleText()
        syncSubtitleTrackingFlag()
    }

    private func applyLoadedSecondaryExternalSubtitle(id: String) {
        if subtitleSelection == .external(id) {
            secondarySubtitleWarning = "Already selected as primary subtitle"
            return
        }
        if case .embedded = secondarySubtitleSelection {
            selectActiveSecondaryEmbeddedSubtitle(id: nil)
        }
        secondarySubtitleSelection = .external(id)
        refreshActiveSubtitleText()
        syncSubtitleTrackingFlag()
    }

    private func loadExternalSubtitleAsync(id: String, url: URL, generation: Int, isSecondary: Bool) {
        let mediaGen = mediaGeneration
        Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<ExternalSubtitleTrack, Error>
            do {
                result = .success(try SubtitleParser.loadFile(at: url))
            } catch {
                result = .failure(error)
            }
            await MainActor.run { [weak self] in
                guard let self, self.mediaGeneration == mediaGen else { return }
                let expectedGen = isSecondary ? self.secondarySubtitleLoadGeneration : self.subtitleLoadGeneration
                guard expectedGen == generation else { return }
                switch result {
                case .success(let loaded):
                    guard let idx = self.externalSubtitles.firstIndex(where: { $0.id == id }) else { return }
                    self.externalSubtitles[idx] = loaded
                    if isSecondary {
                        self.applyLoadedSecondaryExternalSubtitle(id: id)
                    } else {
                        self.applyLoadedPrimaryExternalSubtitle(id: id)
                    }
                case .failure(let error):
                    self.statusError = error.localizedDescription
                }
            }
        }
    }

    private func syncSubtitleTrackingFlag() {
        var needsTick = false
        if case .external = subtitleSelection { needsTick = true }
        if case .external = secondarySubtitleSelection { needsTick = true }
        avBackend.setSubtitleTrackingActive(needsTick)
    }

    @discardableResult
    public func toggleSubtitles() -> SubtitleSelection {
        if subtitleSelection.isActive {
            lastActiveSubtitleSelection = subtitleSelection
            selectSubtitle(.off)
            return .off
        }
        if let last = lastActiveSubtitleSelection {
            switch last {
            case .external(let id) where externalSubtitles.contains(where: { $0.id == id }):
                selectSubtitle(.external(id))
                return .external(id)
            case .embedded(let id) where embeddedSubtitles.contains(where: { $0.id == id }):
                selectSubtitle(.embedded(id))
                return .embedded(id)
            default:
                break
            }
        }
        if let firstExt = externalSubtitles.first {
            selectSubtitle(.external(firstExt.id))
            return .external(firstExt.id)
        }
        if let firstEmb = embeddedSubtitles.first {
            selectSubtitle(.embedded(firstEmb.id))
            return .embedded(firstEmb.id)
        }
        return .off
    }

    public func selectAudioTrack(_ id: String) {
        if backendKind == .libmpv {
            mpvBackend.selectAudioTrack(id: id)
        } else {
            avBackend.selectAudioTrack(id: id)
        }
    }

    public func setAudioOutputDevice(uid: String?) {
        let normalized = (uid?.isEmpty == false) ? uid : nil
        selectedAudioOutputDeviceUID = normalized
        if backendKind == .libmpv {
            mpvBackend.setAudioOutputDevice(uid: normalized)
        } else {
            avBackend.setAudioOutputDevice(uid: normalized)
        }
    }

    public func reloadAudioOutput() {
        if backendKind == .libmpv {
            mpvBackend.reloadAudioOutput()
        } else {
            avBackend.setAudioOutputDevice(uid: selectedAudioOutputDeviceUID)
        }
    }

    public func adjustSubtitleOffset(by delta: Double) {
        let clamped = max(-30.0, min(30.0, subtitleOffset + delta))
        subtitleOffset = (clamped * 100).rounded() / 100
        if backendKind == .libmpv {
            mpvBackend.setSubtitleDelay(subtitleOffset)
        }
        refreshActiveSubtitleText()
    }

    public func resetSubtitleOffset() {
        subtitleOffset = 0
        if backendKind == .libmpv {
            mpvBackend.setSubtitleDelay(0)
        }
        refreshActiveSubtitleText()
    }

    public func adjustSecondarySubtitleOffset(by delta: Double) {
        let clamped = max(-30.0, min(30.0, secondarySubtitleOffset + delta))
        secondarySubtitleOffset = (clamped * 100).rounded() / 100
        refreshActiveSubtitleText()
    }

    public func resetSecondarySubtitleOffset() {
        secondarySubtitleOffset = 0
        refreshActiveSubtitleText()
    }

    public func seekToChapter(_ chapter: MediaChapter) {
        seek(to: chapter.startTime)
    }

    @discardableResult
    public func previousChapter() -> MediaChapter? {
        guard !chapters.isEmpty else { return nil }
        let now = preciseCurrentTime
        if let idx = chapters.lastIndex(where: { now >= $0.startTime }) {
            let current = chapters[idx]
            if now - current.startTime > 3.0 || idx == 0 {
                seek(to: current.startTime)
                return current
            }
            let prev = chapters[idx - 1]
            seek(to: prev.startTime)
            return prev
        }
        seek(to: chapters[0].startTime)
        return chapters[0]
    }

    @discardableResult
    public func nextChapter() -> MediaChapter? {
        guard !chapters.isEmpty else { return nil }
        let now = preciseCurrentTime
        if let next = chapters.first(where: { $0.startTime > now + 0.1 }) {
            seek(to: next.startTime)
            return next
        }
        return nil
    }

    @discardableResult
    public func setLoopPointA() -> Bool {
        abLoop.setA(preciseCurrentTime)
    }

    @discardableResult
    public func setLoopPointB() -> Bool {
        abLoop.setB(preciseCurrentTime)
    }

    public func setABLoop(a: Double, b: Double) {
        abLoop = ABLoopRange(pointA: a, pointB: b)
    }

    public func clearABLoop() {
        abLoop.clear()
    }

    public func resetVideoTransform() {
        videoTransform.reset()
    }

    public func rotateVideoClockwise() {
        videoTransform.rotateClockwise()
    }

    private func applyAudioDSPToActiveBackend() {
        avBackend.applyAudioDSPSettings(audioDSPSettings)
        if backendKind == .libmpv {
            mpvBackend.applyAudioDSPSettings(audioDSPSettings)
        }
    }

    func updateNegativeAudioDelayConstraint(for delayMs: Int, allowHandoff: Bool) {
        guard delayMs < 0 && backendKind == .avFoundation else {
            audioDelayWarning = nil
            return
        }
        if allowHandoff && handoffToLibMPV() {
            audioDelayWarning = nil
            return
        }
        audioDelayWarning = "Negative audio delay (\(delayMs) ms) requires libmpv; AVFoundation cannot shift audio earlier than video."
    }

    public func setAudioDelayMs(_ ms: Int) {
        let clamped = AudioDSPSettings.clampDelayMs(ms)
        audioDSPSettings.delayMs = clamped
        updateNegativeAudioDelayConstraint(for: clamped, allowHandoff: true)
        applyAudioDSPToActiveBackend()
        onAudioDSPSettingsChanged?(audioDSPSettings)
    }

    public func adjustAudioDelay(by deltaMs: Int) {
        setAudioDelayMs(audioDSPSettings.delayMs + deltaMs)
    }

    public func setEQEnabled(_ enabled: Bool) {
        audioDSPSettings.eqEnabled = enabled
        applyAudioDSPToActiveBackend()
        onAudioDSPSettingsChanged?(audioDSPSettings)
    }

    public func selectEQPreset(_ preset: AudioEQPreset) {
        audioDSPSettings.eqPreset = preset
        if preset != .custom {
            audioDSPSettings.eqBandsDB = preset.gainsDB
        }
        applyAudioDSPToActiveBackend()
        onAudioDSPSettingsChanged?(audioDSPSettings)
    }

    public func setEQBand(index: Int, gainDB: Double) {
        guard audioDSPSettings.eqBandsDB.indices.contains(index) else { return }
        audioDSPSettings.eqBandsDB[index] = AudioDSPSettings.clampGainDB(gainDB)
        audioDSPSettings.eqPreset = .custom
        if !audioDSPSettings.eqEnabled {
            audioDSPSettings.eqEnabled = true
        }
        applyAudioDSPToActiveBackend()
        onAudioDSPSettingsChanged?(audioDSPSettings)
    }

    public func resetAudioDSP() {
        audioDSPSettings.delayMs = 0
        audioDelayWarning = nil
        audioDSPSettings.eqEnabled = false
        audioDSPSettings.eqPreset = .flat
        audioDSPSettings.eqBandsDB = AudioEQPreset.flat.gainsDB
        if audioDSPSettings.volume > 1.0 {
            audioDSPSettings.volume = 1.0
            volume = 1.0
        }
        applyAudioDSPToActiveBackend()
        onAudioDSPSettingsChanged?(audioDSPSettings)
    }

    public func setSecondaryEmbeddedSubtitleForTesting(
        embedded: [EmbeddedSubtitleOption],
        primary: SubtitleSelection,
        secondary: SubtitleSelection
    ) {
        self.embeddedSubtitles = embedded
        self.subtitleSelection = primary
        self.selectSecondarySubtitle(secondary)
    }

    public func seedExternalSubtitlesForTesting(_ tracks: [ExternalSubtitleTrack]) {
        self.externalSubtitles = tracks
    }

    public func seedChaptersForTesting(_ next: [MediaChapter]) {
        self.chapters = next
    }

    public func seedMediaInfoForTesting(duration: Double, time: Double) {
        self.duration = duration
        self.preciseCurrentTime = time
        self.currentTime = time
    }

    public func setExternalPlaybackActiveForTesting(_ active: Bool) {
        engineDidUpdateExternalPlayback(active)
    }

    func resetSubtitleAndTrackState() {
        sidecarDiscoveryTask?.cancel()
        sidecarDiscoveryTask = nil
        subtitleLoadGeneration += 1
        secondarySubtitleLoadGeneration += 1
        audioTracks = []
        embeddedSubtitles = []
        externalSubtitles = []
        discoveredSidecars = []
        didFinishTrackInspection = false
        didFinishSidecarDiscovery = false
        initialActiveEmbeddedSubtitleID = nil
        userDidSelectSubtitle = false
        lastActiveSubtitleSelection = nil
        subtitleSelection = .off
        secondarySubtitleSelection = .off
        subtitleOffset = 0
        secondarySubtitleOffset = 0
        secondarySubtitleWarning = nil
        mpvBackend.setSubtitleDelay(0)
        mpvBackend.selectSecondaryEmbeddedSubtitle(id: nil)
        avBackend.setSubtitleTrackingActive(false)
        setActiveSubtitleTextIfChanged(nil)
        setActiveSecondaryCueTextIfChanged(nil)
    }

    func startSidecarDiscovery(for videoURL: URL, generation: Int) {
        sidecarDiscoveryTask?.cancel()
        sidecarDiscoveryTask = Task { @MainActor [weak self] in
            let results = await Task.detached(priority: .utility) { () -> ([DiscoveredSubtitle], ExternalSubtitleTrack?) in
                let found = SubtitleDiscovery.discover(for: videoURL)
                guard let candidate = SubtitleDiscovery.autoLoadCandidate(from: found) else {
                    return (found, nil)
                }
                let parsed = try? SubtitleParser.loadFile(at: candidate.url)
                return (found, parsed)
            }.value

            guard let self, !Task.isCancelled, self.mediaGeneration == generation else { return }
            self.discoveredSidecars = results.0
            let parsedCandidate = results.1
            for item in results.0 {
                if self.externalSubtitles.contains(where: { $0.id == item.id }) {
                    continue
                }
                if let parsedCandidate, parsedCandidate.id == item.id {
                    self.externalSubtitles.append(parsedCandidate)
                } else {
                    self.externalSubtitles.append(
                        ExternalSubtitleTrack(
                            id: item.id,
                            url: item.url,
                            displayName: item.displayName,
                            languageCode: item.languageCode,
                            format: item.format,
                            cues: [],
                            isLoaded: false
                        )
                    )
                }
            }
            self.didFinishSidecarDiscovery = true
            self.applyAutoLoadSubtitleIfNeeded()
        }
    }

    func applyAutoLoadSubtitleIfNeeded() {
        guard didFinishTrackInspection,
              didFinishSidecarDiscovery,
              !userDidSelectSubtitle,
              subtitleSelection == .off else {
            return
        }
        if let embeddedID = initialActiveEmbeddedSubtitleID,
           embeddedSubtitles.contains(where: { $0.id == embeddedID }) {
            // Respect active embedded legible track; do not auto-load sidecar (zero double subtitles).
            subtitleSelection = .embedded(embeddedID)
            lastActiveSubtitleSelection = .embedded(embeddedID)
            setActiveSubtitleTextIfChanged(nil)
            return
        }
        guard let candidate = SubtitleDiscovery.autoLoadCandidate(from: discoveredSidecars),
              externalSubtitles.contains(where: { $0.id == candidate.id }) else {
            return
        }
        selectSubtitle(.external(candidate.id), markUserChoice: false)
    }

    func refreshActiveSubtitleText() {
        if case .external(let id) = subtitleSelection,
           let track = externalSubtitles.first(where: { $0.id == id }) {
            setActiveSubtitleTextIfChanged(track.cueText(at: preciseCurrentTime, offset: subtitleOffset))
        } else {
            setActiveSubtitleTextIfChanged(nil)
        }
        if case .external(let secID) = secondarySubtitleSelection,
           let secTrack = externalSubtitles.first(where: { $0.id == secID }) {
            setActiveSecondaryCueTextIfChanged(secTrack.cueText(at: preciseCurrentTime, offset: secondarySubtitleOffset))
        } else {
            setActiveSecondaryCueTextIfChanged(nil)
        }
    }

    func setActiveSubtitleTextIfChanged(_ next: String?) {
        if activeSubtitleText != next {
            activeSubtitleText = next
        }
    }

    func setActiveSecondaryCueTextIfChanged(_ next: String?) {
        if activeSecondaryCueText != next {
            activeSecondaryCueText = next
        }
    }

}
