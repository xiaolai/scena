import AVFoundation
import Foundation

extension AVFoundationBackend {
    func inspectAsset(asset: AVURLAsset, url: URL) async {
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
                effectiveDisplayDimensions = (width: w, height: h)
                delegate?.engineDidUpdateVideoDisplayDimensions(width: w, height: h)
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

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "unknown"
    }

    nonisolated static func addPeriodicObserver(
        to player: AVPlayer,
        interval: CMTime,
        onTick: @escaping @Sendable (Double, Bool) -> Void
    ) -> Any {
        player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            let seconds = time.seconds.isFinite ? max(0, time.seconds) : 0
            let isPlaying = player.rate != 0 || player.timeControlStatus == .playing
            onTick(seconds, isPlaying)
        }
    }

    nonisolated static func observeEndOfItem(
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

    nonisolated static func observeFailedItem(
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
