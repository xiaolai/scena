import Foundation
import QuartzCore

extension LibMPVBackend {
    // MARK: - Helpers & Pure Builders (Unit-Testable)

    func scheduleStartupDeadlineIfNeeded(url: URL, generation: UInt64) {
        startupDeadlineTask?.cancel()
        startupDeadlineTask = nil
        guard !url.isFileURL else { return }
        let waitCap = StreamStartupPolicy.startupWaitCapSeconds
        startupDeadlineTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(waitCap))
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  let loader = self.loader,
                  let handle = self.mpvHandle else {
                return
            }
            self.releaseStartupBufferWaitIfNeeded(loader: loader, handle: handle, generation: generation)
        }
    }

    func releaseStartupBufferWaitIfNeeded(loader: LibMPVLoader, handle: OpaquePointer, generation: UInt64) {
        guard loadGeneration == generation,
              let url = currentURL,
              StreamStartupPolicy.shouldReleaseStartupBufferWait(
                elapsedSeconds: StreamStartupPolicy.startupWaitCapSeconds,
                isRemote: !url.isFileURL,
                didEmitFirstFrame: didEmitFirstFrameForGeneration == generation,
                pausedForCache: lastObservedBuffering,
                alreadyReleased: didReleaseStartupWaitForGeneration == generation
              ) else {
            return
        }
        didReleaseStartupWaitForGeneration = generation
        startupDeadlineTask = nil
        for (propName, propValue) in Self.startupDeadlineReleaseProperties {
            _ = loader.setPropertyString(handle, name: propName, value: propValue)
        }
    }

    nonisolated public static let startupDeadlineReleaseProperties: [(String, String)] = [
        ("cache-pause-wait", "0"),
        ("cache-pause-initial", "no")
    ]

    nonisolated public static func startupProperties(for plan: StreamStartupPlan) -> [(String, String)] {
        if !plan.mpvCacheEnabled {
            return [
                ("cache", "no"),
                ("cache-pause-initial", "no")
            ]
        }
        let waitStr = String(format: "%.1f", max(0, plan.initialCachePauseWaitSeconds))
        return [
            ("cache", "yes"),
            ("cache-secs", "15"),
            ("demuxer-readahead-secs", "10"),
            ("demuxer-max-bytes", "64MiB"),
            ("cache-pause", "yes"),
            ("cache-pause-initial", "yes"),
            ("cache-pause-wait", waitStr),
            ("hls-bitrate", plan.mpvHLSBitrate)
        ]
    }

    nonisolated public static func loadFileCommandArgs(apiVersion: UInt, target: String, startAt: Double) -> [String] {
        guard startAt.isFinite, startAt > 0.05 else {
            return ["loadfile", target, "replace"]
        }
        let startOpt = String(format: "start=%.3f", startAt)
        if apiVersion >= LibMPVLoader.loadfileIndexAPIVersion {
            return ["loadfile", target, "replace", "-1", startOpt]
        }
        return ["loadfile", target, "replace", startOpt]
    }

    nonisolated public static func buildLavfiFilter(for settings: AudioDSPSettings) -> String {
        var parts: [String] = []
        if settings.eqEnabled {
            for idx in 0..<min(AudioDSPSettings.bandCount, settings.eqBandsDB.count) {
                let gain = AudioDSPSettings.clampGainDB(settings.eqBandsDB[idx])
                if abs(gain) >= 0.05 {
                    let freq = AudioDSPSettings.bandFrequencies[idx]
                    let freqStr = (freq.rounded() == freq) ? "\(Int(freq))" : String(format: "%.2f", freq)
                    parts.append("equalizer=f=\(freqStr):t=q:w=1.414:g=\(String(format: "%.1f", gain))")
                }
            }
        }
        if settings.eqPreset == .lateNight {
            parts.append("acompressor=threshold=-20dB:ratio=4:attack=5:release=100")
        }
        guard !parts.isEmpty else { return "" }
        return "lavfi=[\(parts.joined(separator: ","))]"
    }

    func effectiveVolumePercent() -> Double {
        max(0.0, min(200.0, currentDSPSettings.volume * currentFadeGain * 100.0))
    }

    func applyDSPToHandle(loader: LibMPVLoader, handle: OpaquePointer) {
        _ = loader.setPropertyDouble(handle, name: "volume", value: effectiveVolumePercent())
        _ = loader.setPropertyDouble(handle, name: "audio-delay", value: Double(currentDSPSettings.delayMs) / 1000.0)
        _ = loader.setPropertyString(handle, name: "af", value: Self.buildLavfiFilter(for: currentDSPSettings))
    }

    nonisolated public static func subtitleProperties(
        for appearance: SubtitleAppearance,
        secondaryTopAnchored: Bool = true
    ) -> [(String, String)] {
        let font: String = switch appearance.fontFamily {
        case .system: "SF Pro Text"
        case .pingFangSC: "PingFang SC"
        case .hiraginoSans: "Hiragino Sans"
        case .rounded: "SF Pro Rounded"
        case .serif: "New York"
        case .monospaced: "SF Mono"
        }
        let fontSize = max(14, min(72, Int(appearance.fontSize.rounded())))
        let color: String = switch appearance.textColor {
        case .white: "#F8FAFC"
        case .cinemaYellow: "#F5D142"
        case .cyan: "#38BDF8"
        }
        let subPos: Int = switch appearance.verticalPosition {
        case .top: max(2, min(40, Int((appearance.verticalMarginPercent + 4).rounded())))
        case .lower: 98
        case .bottom: max(60, min(98, Int((100 - appearance.verticalMarginPercent).rounded())))
        }
        let secPos = secondaryTopAnchored ? 5 : max(50, subPos - 10)
        let bold = (appearance.fontWeight == .semibold || appearance.fontWeight == .bold) ? "yes" : "no"
        let (backColor, borderSize, borderStyle): (String, String, String) = switch appearance.backdropStyle {
        case .highContrastBox: ("#F2000000", "2.0", "opaque-box")
        case .translucentPill: ("#B0090B10", "1.5", "opaque-box")
        case .cinemaShadow: ("#00000000", "2.0", "outline-and-shadow")
        }
        return [
            ("sub-font", font),
            ("sub-font-size", String(fontSize)),
            ("sub-color", color),
            ("sub-back-color", backColor),
            ("sub-border-size", borderSize),
            ("sub-border-style", borderStyle),
            ("sub-pos", String(subPos)),
            ("secondary-sub-pos", String(secPos)),
            ("sub-bold", bold)
        ]
    }

    func applySubtitleAppearanceToHandle(
        loader: LibMPVLoader,
        handle: OpaquePointer,
        appearance: SubtitleAppearance
    ) {
        for (prop, value) in Self.subtitleProperties(
            for: appearance,
            secondaryTopAnchored: currentSecondaryTopAnchored
        ) {
            _ = loader.setPropertyString(handle, name: prop, value: value)
        }
    }

    func applySubtitlePropertiesToHandle(loader: LibMPVLoader, handle: OpaquePointer) {
        _ = loader.setPropertyDouble(handle, name: "sub-delay", value: currentSubtitleDelaySeconds)
        applySubtitleAppearanceToHandle(loader: loader, handle: handle, appearance: currentSubtitleAppearance)
        if let secID = activeSecondaryEmbeddedSubtitleID {
            _ = loader.setPropertyString(handle, name: "secondary-sid", value: secID)
        }
    }

    func applyAudioOutputDeviceToHandle(loader: LibMPVLoader, handle: OpaquePointer, uid: String?) {
        guard let uid, !uid.isEmpty else {
            _ = loader.setPropertyString(handle, name: "audio-device", value: "auto")
            return
        }
        if let rawJSON = loader.getPropertyString(handle, name: "audio-device-list"),
           let data = rawJSON.data(using: .utf8),
           let entries = try? JSONDecoder().decode([MPVAudioDeviceEntry].self, from: data),
           let match = entries.first(where: { $0.name == uid || $0.name.hasSuffix("/\(uid)") }) {
            _ = loader.setPropertyString(handle, name: "audio-device", value: match.name)
            return
        }
        _ = loader.setPropertyString(handle, name: "audio-device", value: "coreaudio/\(uid)")
    }

    // MARK: - Event Loop

    /// Synchronously drains queued `mpv_wait_event(0)` events on `@MainActor`.
    public func drainEvents() {
        wakeupBox?.markDrainComplete()
        guard let loader, let expectedHandle = mpvHandle else { return }
        let expectedGen = loadGeneration

        var needsReschedule = false
        for idx in 0..<512 {
            guard mpvHandle == expectedHandle, loadGeneration == expectedGen else {
                return
            }
            guard let evPtr = loader.waitEventFn(expectedHandle, 0) else { break }
            let ev = evPtr.assumingMemoryBound(to: MPVEvent.self).pointee
            if ev.eventID == MPVEventID.none {
                break
            }
            handleEvent(ev, loader: loader, handle: expectedHandle)
            guard mpvHandle == expectedHandle, loadGeneration == expectedGen else {
                return
            }
            if idx == 511 {
                needsReschedule = true
            }
        }
        if needsReschedule, mpvHandle == expectedHandle, loadGeneration == expectedGen {
            DispatchQueue.main.async { [weak self] in
                self?.drainEvents()
            }
        }
    }

    func handleEvent(_ ev: MPVEvent, loader: LibMPVLoader, handle: OpaquePointer) {
        switch ev.eventID {
        case MPVEventID.fileLoaded:
            hasFileLoaded = true
            isEOFFlag = false
            didEmitEOFForCurrentLoad = false
            if didCreateRenderContextAfterLoad {
                let hasVideoTrack = currentTracks.contains(where: { $0.kind == .video })
                let voConfigured = loader.getPropertyFlag(handle, name: "vo-configured") ?? false
                if !voConfigured && (hasVideoTrack || (loader.getPropertyInt64(handle, name: "vid") ?? 0) > 0) {
                    restoreVideoTrackIfNeeded(loader: loader, handle: handle)
                } else {
                    didCreateRenderContextAfterLoad = false
                }
            }
            if let dur = loader.getPropertyDouble(handle, name: "duration"), dur.isFinite, dur > 0 {
                lastKnownDuration = dur
                delegate?.engineDidUpdateDuration(dur)
            }
            if let paused = loader.getPropertyFlag(handle, name: "pause") {
                isPausedFlag = paused
            }
            refreshTrackList(loader: loader, handle: handle)
            refreshChapterList(loader: loader, handle: handle)
            refreshAudioParams(loader: loader, handle: handle)
            refreshVideoOutDimensions(loader: loader, handle: handle)
            if autoCropBlackBarsEnabled {
                attachCropDetectFilterIfNeeded(loader: loader, handle: handle)
            }
            syncPlayingState()
            if isSWFallbackActive && attachedSWLayer != nil {
                scheduleSoftwareFrameRender()
            }

        case MPVEventID.endFile:
            guard let dataPtr = ev.data else { return }
            let endFile = dataPtr.assumingMemoryBound(to: MPVEventEndFile.self).pointee
            switch endFile.reason {
            case MPVEndFileReason.error:
                hasFileLoaded = false
                let detail = loader.errorDescription(endFile.error)
                let msg = "libmpv failed to play media: \(detail)"
                lastError = msg
                isPlayingState = false
                delegate?.engineDidUpdatePlaying(false)
                delegate?.engineDidEncounterError(msg)
            case MPVEndFileReason.eof:
                if !didEmitEOFForCurrentLoad {
                    didEmitEOFForCurrentLoad = true
                    isEOFFlag = true
                    syncPlayingState()
                    delegate?.engineDidReachEnd()
                }
            default:
                break
            }

        case MPVEventID.propertyChange:
            guard let dataPtr = ev.data else { return }
            let prop = dataPtr.assumingMemoryBound(to: MPVEventProperty.self).pointee
            guard let namePtr = prop.name else { return }
            let propName = String(cString: namePtr)
            handlePropertyChange(name: propName, prop: prop, loader: loader, handle: handle)

        case MPVEventID.playbackRestart:
            if let paused = loader.getPropertyFlag(handle, name: "pause") {
                isPausedFlag = paused
            }
            refreshVideoOutDimensions(loader: loader, handle: handle)
            syncPlayingState()

        default:
            break
        }
    }

    func handlePropertyChange(
        name: String,
        prop: MPVEventProperty,
        loader: LibMPVLoader,
        handle: OpaquePointer
    ) {
        switch name {
        case "time-pos":
            guard prop.format == MPVFormat.double, let ptr = prop.data else { return }
            let val = ptr.assumingMemoryBound(to: Double.self).pointee
            if val.isFinite, val >= 0 {
                lastKnownTime = val
                delegate?.engineDidUpdateTime(val)
                if autoCropBlackBarsEnabled {
                    pollCropDetectMetadata(loader: loader, handle: handle)
                }
            }

        case "duration":
            guard prop.format == MPVFormat.double, let ptr = prop.data else { return }
            let val = ptr.assumingMemoryBound(to: Double.self).pointee
            if val.isFinite, val >= 0 {
                lastKnownDuration = val
                delegate?.engineDidUpdateDuration(val)
                emitCurrentMetadata()
            }

        case "pause":
            guard prop.format == MPVFormat.flag, let ptr = prop.data else { return }
            isPausedFlag = ptr.assumingMemoryBound(to: Int32.self).pointee != 0
            syncPlayingState()

        case "eof-reached":
            guard prop.format == MPVFormat.flag, let ptr = prop.data else { return }
            let reached = ptr.assumingMemoryBound(to: Int32.self).pointee != 0
            let prev = isEOFFlag
            isEOFFlag = reached
            if reached && !prev && !didEmitEOFForCurrentLoad {
                didEmitEOFForCurrentLoad = true
                syncPlayingState()
                delegate?.engineDidReachEnd()
            } else if !reached {
                didEmitEOFForCurrentLoad = false
                syncPlayingState()
            }

        case "track-list":
            refreshTrackList(loader: loader, handle: handle)
            if hasFileLoaded, didCreateRenderContextAfterLoad,
               currentTracks.contains(where: { $0.kind == .video }),
               !(loader.getPropertyFlag(handle, name: "vo-configured") ?? false) {
                restoreVideoTrackIfNeeded(loader: loader, handle: handle)
            }

        case "chapter-list":
            refreshChapterList(loader: loader, handle: handle)

        case "audio-params":
            refreshAudioParams(loader: loader, handle: handle)

        case "video-out-params/dw", "video-out-params/dh":
            refreshVideoOutDimensions(loader: loader, handle: handle)

        case "paused-for-cache":
            guard prop.format == MPVFormat.flag, let ptr = prop.data,
                  let url = currentURL, !url.isFileURL else { return }
            let paused = ptr.assumingMemoryBound(to: Int32.self).pointee != 0
            lastObservedBuffering = paused
            if !paused && didEmitFirstFrameForGeneration == loadGeneration {
                startupDeadlineTask?.cancel()
                startupDeadlineTask = nil
            }
            delegate?.engineDidUpdateBuffering(isBuffering: paused, progress: paused ? lastObservedBufferProgress : nil)

        case "cache-buffering-state":
            guard let ptr = prop.data, let url = currentURL, !url.isFileURL else { return }
            let rawPct: Double
            if prop.format == MPVFormat.int64 {
                rawPct = Double(ptr.assumingMemoryBound(to: Int64.self).pointee)
            } else if prop.format == MPVFormat.double {
                rawPct = ptr.assumingMemoryBound(to: Double.self).pointee
            } else {
                return
            }
            guard rawPct.isFinite else { return }
            let clampedPct = max(0, min(100, Int(rawPct.rounded())))
            hasObservedBufferState = true
            lastObservedBufferPercent = clampedPct
            let normalized = max(0.0, min(1.0, rawPct / 100.0))
            lastObservedBufferProgress = normalized
            if lastObservedBuffering || rawPct < 100.0 {
                delegate?.engineDidUpdateBuffering(isBuffering: lastObservedBuffering, progress: normalized)
            }

        case "cache-speed":
            guard let ptr = prop.data, let url = currentURL, !url.isFileURL else { return }
            let bytesPerSec: Double
            if prop.format == MPVFormat.int64 {
                bytesPerSec = Double(ptr.assumingMemoryBound(to: Int64.self).pointee)
            } else if prop.format == MPVFormat.double {
                bytesPerSec = ptr.assumingMemoryBound(to: Double.self).pointee
            } else {
                return
            }
            let bitsPerSec = bytesPerSec * 8.0
            if StreamStartupPolicy.shouldRecordCacheSpeedSample(
                pausedForCache: lastObservedBuffering,
                hasObservedBufferState: hasObservedBufferState,
                bufferPercent: lastObservedBufferPercent,
                bitsPerSecond: bitsPerSec
            ) {
                delegate?.engineDidObserveThroughput(bitsPerSecond: bitsPerSec, host: url.host)
            }

        default:
            break
        }
    }

    func syncPlayingState() {
        let next = hasFileLoaded && !isPausedFlag && !isEOFFlag
        if isPlayingState != next {
            isPlayingState = next
            delegate?.engineDidUpdatePlaying(next)
        }
    }

    func refreshTrackList(loader: LibMPVLoader, handle: OpaquePointer) {
        guard let json = loader.getPropertyString(handle, name: "track-list"),
              let data = json.data(using: .utf8),
              let rawTracks = try? JSONDecoder().decode([MPVTrackEntry].self, from: data) else {
            return
        }

        var parsedTracks: [MediaTrack] = []
        var audioOpts: [AudioTrackOption] = []
        var subOpts: [EmbeddedSubtitleOption] = []
        var activeSubID: String?
        var width: Int?
        var height: Int?
        var par: Double?
        var firstAudioCodec: String?

        for entry in rawTracks {
            let formattedLang = TrackLanguageFormatter.languageName(for: entry.lang)
            let formattedCodec = TrackLanguageFormatter.codecLabel(for: entry.codec) ?? entry.codec?.uppercased()

            switch entry.type {
            case "video":
                if width == nil, let w = entry.demuxW, let h = entry.demuxH, w > 0, h > 0 {
                    width = w
                    height = h
                    par = entry.demuxPAR
                }
                let title: String
                if let tier = TrackLanguageFormatter.resolutionTier(width: entry.demuxW, height: entry.demuxH) {
                    title = formattedCodec.map { "\(tier) · \($0)" } ?? tier
                } else {
                    title = entry.title ?? formattedCodec ?? "Video \(entry.id)"
                }
                parsedTracks.append(
                    MediaTrack(
                        id: "v:\(entry.id)",
                        kind: .video,
                        title: title,
                        language: entry.lang,
                        codec: formattedCodec,
                        isDefault: entry.isDefault ?? false
                    )
                )

            case "audio":
                if firstAudioCodec == nil {
                    firstAudioCodec = formattedCodec
                }
                let displayName: String
                if let t = entry.title, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    displayName = formattedLang.map { "\($0) · \(t)" } ?? t
                } else if let formattedLang {
                    displayName = formattedLang
                } else if audioOpts.isEmpty {
                    displayName = formattedCodec.map { "Default Audio (\($0))" } ?? "Default Audio"
                } else {
                    displayName = formattedCodec.map { "Track \(audioOpts.count + 1) (\($0))" } ?? "Track \(audioOpts.count + 1)"
                }
                let idStr = "\(entry.id)"
                audioOpts.append(
                    AudioTrackOption(
                        id: idStr,
                        displayName: displayName,
                        languageCode: TrackLanguageFormatter.normalizedLanguageTag(entry.lang),
                        isSelected: entry.selected ?? false
                    )
                )
                parsedTracks.append(
                    MediaTrack(
                        id: "a:\(entry.id)",
                        kind: .audio,
                        title: displayName,
                        language: entry.lang,
                        codec: formattedCodec,
                        isDefault: entry.isDefault ?? false
                    )
                )

            case "sub":
                if entry.external == true {
                    continue
                }
                var displayName = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if displayName.isEmpty {
                    displayName = formattedLang ?? "Subtitle \(subOpts.count + 1)"
                }
                if entry.forced == true && !displayName.localizedCaseInsensitiveContains("forced") {
                    displayName = "\(displayName) · Forced"
                }
                let idStr = "\(entry.id)"
                if entry.selected == true {
                    activeSubID = idStr
                }
                subOpts.append(
                    EmbeddedSubtitleOption(
                        id: idStr,
                        displayName: displayName,
                        languageCode: TrackLanguageFormatter.normalizedLanguageTag(entry.lang),
                        isDefault: entry.isDefault ?? false,
                        isForced: entry.forced ?? false
                    )
                )
                parsedTracks.append(
                    MediaTrack(
                        id: "s:\(entry.id)",
                        kind: .subtitle,
                        title: displayName,
                        language: entry.lang,
                        codec: formattedCodec,
                        isDefault: entry.isDefault ?? false
                    )
                )

            default:
                break
            }
        }

        sourceDemuxWidth = width
        sourceDemuxHeight = height
        if effectiveDisplayDimensions == nil {
            currentVideoWidth = width
            currentVideoHeight = height
            if let w = width, let h = height, w > 0, h > 0 {
                let safePAR = (par.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? 1.0
                naturalVideoAspectRatio = (Double(w) * safePAR) / Double(h)
            }
        }
        if let firstAudioCodec {
            currentAudioCodec = firstAudioCodec
        }
        currentTracks = parsedTracks
        audioTrackOptions = audioOpts
        embeddedSubtitleOptions = subOpts
        activeEmbeddedSubtitleID = activeSubID
        emitCurrentMetadata()

        if hasFileLoaded || !rawTracks.isEmpty {
            didReportInitialTracks = true
            delegate?.engineDidUpdateTrackOptions(
                audio: audioTrackOptions,
                embeddedSubtitles: embeddedSubtitleOptions,
                activeEmbeddedSubtitleID: activeSubID
            )
        }
    }

    func refreshChapterList(loader: LibMPVLoader, handle: OpaquePointer) {
        guard let json = loader.getPropertyString(handle, name: "chapter-list"),
              let data = json.data(using: .utf8),
              let raw = try? JSONDecoder().decode([MPVChapterEntry].self, from: data) else {
            return
        }
        var chapters: [MediaChapter] = []
        chapters.reserveCapacity(raw.count)
        for (idx, item) in raw.enumerated() {
            let start = max(0, item.time ?? 0)
            let end: Double
            if idx + 1 < raw.count, let nextTime = raw[idx + 1].time, nextTime.isFinite {
                end = max(start, nextTime)
            } else {
                end = max(start, lastKnownDuration)
            }
            let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            chapters.append(
                MediaChapter(
                    id: idx,
                    title: (title?.isEmpty == false) ? title! : "Chapter \(idx + 1)",
                    startTime: start,
                    endTime: end
                )
            )
        }
        delegate?.engineDidUpdateChapters(chapters)
    }

    func refreshAudioParams(loader: LibMPVLoader, handle: OpaquePointer) {
        guard let json = loader.getPropertyString(handle, name: "audio-params"),
              let data = json.data(using: .utf8),
              let params = try? JSONDecoder().decode(MPVAudioParamsEntry.self, from: data) else {
            return
        }
        if let sr = params.samplerate, sr > 0 {
            currentAudioSampleRate = Double(sr)
        }
        if let ch = params.channelCount, ch > 0 {
            currentAudioChannels = ch
        }
        emitCurrentMetadata()
    }

    // MARK: - Display Dimensions & Auto-Crop

    public func setAutoCropBlackBars(_ enabled: Bool) {
        guard autoCropBlackBarsEnabled != enabled || (!enabled && isCropDetectFilterAttached) else {
            return
        }
        autoCropBlackBarsEnabled = enabled
        guard let loader, let handle = mpvHandle else {
            if !enabled {
                cropDetectFilter.reset()
                autoCropActiveRect = nil
                isCropDetectFilterAttached = false
                isApplyCropFilterAttached = false
            }
            return
        }
        if enabled {
            if hasFileLoaded {
                attachCropDetectFilterIfNeeded(loader: loader, handle: handle)
            }
        } else {
            detachCropDetectFilterAndClearCrop(loader: loader, handle: handle, pumpReconfig: true)
            refreshVideoOutDimensions(loader: loader, handle: handle)
        }
    }

    static let applyCropFilterLabel = "scena_apply_crop"

    func attachCropDetectFilterIfNeeded(loader: LibMPVLoader, handle: OpaquePointer) {
        guard autoCropBlackBarsEnabled, !isCropDetectFilterAttached else { return }
        cropDetectFilter.reset()
        lastCropPollUptime = 0
        let rc = loader.command(handle, ["vf", "add", CropDetectStabilityFilter.labeledFilterSpec])
        if rc >= 0 {
            isCropDetectFilterAttached = true
        }
    }

    func detachCropDetectFilterAndClearCrop(loader: LibMPVLoader, handle: OpaquePointer, pumpReconfig: Bool = true) {
        if isApplyCropFilterAttached {
            _ = loader.command(handle, ["vf", "remove", "@\(Self.applyCropFilterLabel)"])
            isApplyCropFilterAttached = false
        }
        if isCropDetectFilterAttached {
            _ = loader.command(handle, ["vf", "remove", "@\(CropDetectStabilityFilter.filterLabel)"])
            isCropDetectFilterAttached = false
        }
        _ = loader.setPropertyString(handle, name: "video-crop", value: "")
        cropDetectFilter.reset()
        autoCropActiveRect = nil
        lastCropPollUptime = 0
        if pumpReconfig {
            startCropReconfigPump(expectedDimensions: nil)
        }
    }

    func pumpSingleCropReconfigFrame() {
        if !isUsingSoftwareFallback, let glLayer = attachedGLLayer {
            renderBridge.markNeedsRedraw()
            glLayer.setNeedsDisplay()
            glLayer.display()
            return
        }
        if isUsingSoftwareFallback {
            let scale = max(1.0, attachedSWLayer?.contentsScale ?? 1.0)
            let w = Int(((attachedSWLayer?.bounds.width ?? 0) * scale).rounded())
            let h = Int(((attachedSWLayer?.bounds.height ?? 0) * scale).rounded())
            let targetW = max(64, min(3840, w > 0 ? w : (currentVideoWidth ?? 640)))
            let targetH = max(64, min(2160, h > 0 ? h : (currentVideoHeight ?? 360)))
            let img = renderBridge.renderSoftwareFrame(
                width: targetW,
                height: targetH,
                drainUpdate: true,
                requireUpdateFrame: false
            )
            if let img, let swLayer = attachedSWLayer {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                swLayer.contentsGravity = lastVideoAspectFitMode ? .resizeAspect : .resizeAspectFill
                swLayer.contents = img
                CATransaction.commit()
            }
        }
    }

    func startCropReconfigPump(expectedDimensions: (width: Int, height: Int)?) {
        cropReconfigPumpTask?.cancel()
        cropReconfigPumpTask = nil
        guard let loader, let handle = mpvHandle, hasFileLoaded, renderBridge.isRenderReady else {
            return
        }
        let expectedGen = loadGeneration
        pumpSingleCropReconfigFrame()
        refreshVideoOutDimensions(loader: loader, handle: handle)
        if let expected = expectedDimensions,
           let cur = effectiveDisplayDimensions,
           abs(cur.width - expected.width) <= 2,
           abs(cur.height - expected.height) <= 2 {
            return
        }
        cropReconfigPumpTask = Task { @MainActor [weak self] in
            for _ in 0..<20 {
                do {
                    try await Task.sleep(for: .milliseconds(80))
                } catch {
                    return
                }
                guard let self,
                      !Task.isCancelled,
                      self.loadGeneration == expectedGen,
                      self.hasFileLoaded,
                      self.renderBridge.isRenderReady,
                      let liveLoader = self.loader,
                      let liveHandle = self.mpvHandle else {
                    return
                }
                self.pumpSingleCropReconfigFrame()
                self.refreshVideoOutDimensions(loader: liveLoader, handle: liveHandle)
                if let expected = expectedDimensions,
                   let cur = self.effectiveDisplayDimensions,
                   abs(cur.width - expected.width) <= 2,
                   abs(cur.height - expected.height) <= 2 {
                    self.cropReconfigPumpTask = nil
                    return
                }
            }
            self?.cropReconfigPumpTask = nil
        }
    }

    func pollCropDetectMetadata(loader: LibMPVLoader, handle: OpaquePointer) {
        guard autoCropBlackBarsEnabled, isCropDetectFilterAttached else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard (now - lastCropPollUptime) >= 0.08 else { return }
        lastCropPollUptime = now

        guard let rawJSON = loader.getPropertyString(handle, name: "vf-metadata/\(CropDetectStabilityFilter.filterLabel)"),
              let detected = CropDetectStabilityFilter.parseMetadataJSON(rawJSON) else {
            return
        }
        let frameW = Int(loader.getPropertyInt64(handle, name: "video-params/w") ?? Int64(sourceDemuxWidth ?? 0))
        let frameH = Int(loader.getPropertyInt64(handle, name: "video-params/h") ?? Int64(sourceDemuxHeight ?? 0))
        guard let stabilized = cropDetectFilter.ingest(rect: detected, frameWidth: frameW, frameHeight: frameH) else {
            return
        }
        let isFull = stabilized.isFullFrame(frameWidth: frameW, frameHeight: frameH)
        autoCropActiveRect = isFull ? nil : stabilized
        let expectedDims: (width: Int, height: Int)? = isFull ? nil : (width: stabilized.width, height: stabilized.height)
        let expectedGen = loadGeneration
        // Apply crop via a labeled lavfi filter placed downstream of cropdetect rather than
        // mutating `video-crop` directly (which stalls vo/libmpv reconfig under videotoolbox-copy
        // in libmpv 0.42), and defer off drainEvents() so mpv finishes event dispatch cleanly.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.loadGeneration == expectedGen,
                  self.hasFileLoaded,
                  self.autoCropBlackBarsEnabled,
                  let liveLoader = self.loader,
                  let liveHandle = self.mpvHandle else { return }
            if self.isApplyCropFilterAttached {
                _ = liveLoader.command(liveHandle, ["vf", "remove", "@\(Self.applyCropFilterLabel)"])
                self.isApplyCropFilterAttached = false
            }
            if !isFull {
                let spec = "@\(Self.applyCropFilterLabel):\(stabilized.lavfiCropFilterSpec)"
                if liveLoader.command(liveHandle, ["vf", "add", spec]) >= 0 {
                    self.isApplyCropFilterAttached = true
                }
            }
            self.startCropReconfigPump(expectedDimensions: expectedDims)
        }
    }

    func refreshVideoOutDimensions(loader: LibMPVLoader, handle: OpaquePointer) {
        let rawW = loader.getPropertyInt64(handle, name: "video-out-params/dw")
            ?? loader.getPropertyDouble(handle, name: "video-out-params/dw").map { Int64($0.rounded()) }
        let rawH = loader.getPropertyInt64(handle, name: "video-out-params/dh")
            ?? loader.getPropertyDouble(handle, name: "video-out-params/dh").map { Int64($0.rounded()) }
        guard let w64 = rawW, let h64 = rawH, w64 > 0, h64 > 0 else {
            return
        }
        let dw = Int(w64)
        let dh = Int(h64)
        effectiveDisplayDimensions = (width: dw, height: dh)
        currentVideoWidth = dw
        currentVideoHeight = dh
        naturalVideoAspectRatio = Double(dw) / Double(dh)
        if let prev = lastEmittedDisplayDimensions, prev.width == dw, prev.height == dh {
            return
        }
        lastEmittedDisplayDimensions = (width: dw, height: dh)
        emitCurrentMetadata()
        delegate?.engineDidUpdateVideoDisplayDimensions(width: dw, height: dh)
    }

    func emitCurrentMetadata() {
        guard let url = currentURL else { return }
        let ext = url.pathExtension.uppercased()
        let fileSize = url.isFileURL
            ? (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            : nil
        let info = MediaInfo(
            url: url,
            title: Self.fallbackTitle(for: url),
            container: ext.isEmpty && !url.isFileURL ? "STREAM" : ext,
            duration: lastKnownDuration,
            resolutionWidth: currentVideoWidth,
            resolutionHeight: currentVideoHeight,
            fileSizeBytes: fileSize,
            sampleRateHz: currentAudioSampleRate,
            channelCount: currentAudioChannels,
            audioCodec: currentAudioCodec
        )
        currentMediaInfo = info
        delegate?.engineDidUpdateMetadata(info: info, tracks: currentTracks)
    }

    static func fallbackTitle(for url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        if !stem.isEmpty && stem != "/" {
            return stem
        }
        return url.host ?? url.absoluteString
    }
}

private struct MPVTrackEntry: Decodable {
    let id: Int
    let type: String
    let codec: String?
    let lang: String?
    let title: String?
    let selected: Bool?
    let isDefault: Bool?
    let forced: Bool?
    let external: Bool?
    let demuxW: Int?
    let demuxH: Int?
    let demuxPAR: Double?

    enum CodingKeys: String, CodingKey {
        case id, type, codec, lang, title, selected, forced, external
        case isDefault = "default"
        case demuxW = "demux-w"
        case demuxH = "demux-h"
        case demuxPAR = "demux-par"
    }
}

private struct MPVChapterEntry: Decodable {
    let title: String?
    let time: Double?
}

private struct MPVAudioParamsEntry: Decodable {
    let samplerate: Int?
    let channelCount: Int?

    enum CodingKeys: String, CodingKey {
        case samplerate
        case channelCount = "channel-count"
    }
}

private struct MPVAudioDeviceEntry: Decodable {
    let name: String
}
