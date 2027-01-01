import AppKit
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import SwiftUI

public struct TransportHUDView: View {
    @Bindable var app: AppModel
    let isVisible: Bool
    let stageWidth: CGFloat?
    let onToggleMiniPlayer: () -> Void

    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var frozenTime: Double = 0
    @State private var isFullScreen = false

    public init(
        app: AppModel,
        isVisible: Bool = true,
        stageWidth: CGFloat? = nil,
        onToggleMiniPlayer: @escaping () -> Void
    ) {
        self.app = app
        self.isVisible = isVisible
        self.stageWidth = stageWidth
        self.onToggleMiniPlayer = onToggleMiniPlayer
    }

    public var body: some View {
        let session = app.session
        let isCompact = (stageWidth ?? ScenaTokens.Space.windowDefaultWidth) < ScenaTokens.Space.cinemaCompactHudBreakpoint
        let overlays = app.activeOverlayPlugins.compactMap { $0.makePlayerOverlayView() }

        VStack(spacing: ScenaTokens.Space.xs) {
            if !overlays.isEmpty {
                VStack(spacing: ScenaTokens.Space.xs) {
                    ForEach(Array(overlays.enumerated()), id: \.offset) { _, overlay in
                        overlay
                    }
                }
                .padding(.horizontal, isCompact ? ScenaTokens.Space.xs : ScenaTokens.Space.md)
            }

            if isVisible {
                CinemaScrubberRow(
                    session: session,
                    isCompact: isCompact,
                    isScrubbing: $isScrubbing,
                    scrubValue: $scrubValue
                )
            } else {
                CinemaFrozenScrubberRow(
                    frozenTime: frozenTime,
                    duration: session.duration,
                    isCompact: isCompact
                )
            }

            if isCompact {
                compactTransportRow(session: session)
            } else {
                // Balanced 3-slot row keeps hero Play/Pause dead-center down to 880pt window width.
                HStack(spacing: ScenaTokens.Space.sm) {
                    leadingMetadataSlot(session: session)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    centerTransportCluster(session: session)
                        .layoutPriority(1)

                    trailingControlsCluster(session: session)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, isCompact ? ScenaTokens.Space.md : ScenaTokens.Space.base)
        .padding(.vertical, isCompact ? ScenaTokens.Space.sm : ScenaTokens.Space.md)
        .adaptiveGlass(in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.hud))
        .frame(maxWidth: ScenaTokens.Space.hudMaxWidth)
        .onAppear {
            let target = NSApp?.keyWindow ?? NSApp?.mainWindow
            isFullScreen = target?.styleMask.contains(.fullScreen) ?? false
            frozenTime = session.currentTime
            session.setTimeDisplayVisible(isVisible, for: "cinema-hud")
        }
        .onChange(of: isVisible) { _, nextVisible in
            frozenTime = isScrubbing ? scrubValue : session.currentTime
            session.setTimeDisplayVisible(nextVisible, for: "cinema-hud")
        }
        .onChange(of: isScrubbing) { _, scrubbing in
            app.setHUDInteractionLocked(scrubbing, for: "scrubber")
        }
        .onHover { hovering in
            app.setHUDInteractionLocked(hovering, for: "hud-hover")
        }
        .onDisappear {
            app.setHUDInteractionLocked(false, for: "scrubber")
            app.setHUDInteractionLocked(false, for: "hud-hover")
            session.setTimeDisplayVisible(false, for: "cinema-hud")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            guard let win = note.object as? NSWindow, win === NSApp?.keyWindow || win === NSApp?.mainWindow else { return }
            isFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            guard let win = note.object as? NSWindow, win === NSApp?.keyWindow || win === NSApp?.mainWindow else { return }
            isFullScreen = false
        }
    }

    private func leadingMetadataSlot(session: PlaybackSession) -> some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.none) {
            Text(session.title)
                .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(session.mediaSummaryLabel)
                .font(.system(size: ScenaTokens.FontSize.caption))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func centerTransportCluster(session: PlaybackSession) -> some View {
        HStack(spacing: ScenaTokens.Space.xs) {
            Button {
                app.skipWithOSD(by: -10)
            } label: {
                Image(systemName: "gobackward.10")
                    .font(.system(size: ScenaTokens.FontSize.headline, weight: .medium))
                    .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
            }
            .buttonStyle(.borderless)
            .contentShape(Rectangle())
            .help(ScenaLocalized.actionSkipBack)
            .accessibilityLabel(ScenaLocalized.actionSkipBack)

            Button {
                app.togglePlayPauseWithOSD()
            } label: {
                Image(systemName: session.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: ScenaTokens.FontSize.hero, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: ScenaTokens.Space.controlLg, height: ScenaTokens.Space.controlMd)
            }
            .buttonStyle(.borderless)
            .contentShape(Rectangle())
            .help(session.isPlaying ? ScenaLocalized.actionPause : ScenaLocalized.actionPlay)
            .accessibilityLabel(session.isPlaying ? ScenaLocalized.actionPause : ScenaLocalized.actionPlay)

            Button {
                app.skipWithOSD(by: 10)
            } label: {
                Image(systemName: "goforward.10")
                    .font(.system(size: ScenaTokens.FontSize.headline, weight: .medium))
                    .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
            }
            .buttonStyle(.borderless)
            .contentShape(Rectangle())
            .help(ScenaLocalized.actionSkipForward)
            .accessibilityLabel(ScenaLocalized.actionSkipForward)
        }
    }

    private func trailingControlsCluster(session: PlaybackSession) -> some View {
        HStack(spacing: ScenaTokens.Space.none) {
            if session.audioTracks.count > 1 {
                Menu {
                    ForEach(session.audioTracks) { track in
                        Button {
                            session.selectAudioTrack(track.id)
                        } label: {
                            if track.isSelected {
                                Label(track.displayName, systemImage: "checkmark")
                            } else {
                                Text(track.displayName)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "waveform")
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(ScenaLocalized.audioMenuTitle)
                .accessibilityLabel(ScenaLocalized.audioMenuTitle)
            }

            SubtitleMenuButton(app: app, controlSize: ScenaTokens.Space.controlSm)

            Menu {
                ForEach(PlaybackRatePreset.all, id: \.self) { preset in
                    Button {
                        session.setRate(preset)
                        app.showOSD(systemImage: "speedometer", text: PlaybackRatePreset.label(for: preset))
                    } label: {
                        if abs(session.rate - preset) < 0.01 {
                            Label(PlaybackRatePreset.label(for: preset), systemImage: "checkmark")
                        } else {
                            Text(PlaybackRatePreset.label(for: preset))
                        }
                    }
                }
            } label: {
                Text(PlaybackRatePreset.label(for: session.rate))
                    .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium).monospacedDigit())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(ScenaLocalized.playbackSpeed)
            .accessibilityLabel("\(ScenaLocalized.playbackSpeed) \(PlaybackRatePreset.label(for: session.rate))")

            Button {
                _ = session.cycleRepeatMode()
            } label: {
                Image(systemName: session.repeatMode == .one ? "repeat.1" : "repeat")
                    .foregroundStyle(session.repeatMode == .off ? Color.primary : Color.accentColor)
                    .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
            }
            .buttonStyle(.borderless)
            .contentShape(Rectangle())
            .help(repeatModeAccessibilityLabel(session.repeatMode))
            .accessibilityLabel(repeatModeAccessibilityLabel(session.repeatMode))

            Button {
                app.toggleMuteWithOSD()
            } label: {
                Image(systemName: session.isMuted || session.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
            }
            .buttonStyle(.borderless)
            .contentShape(Rectangle())
            .help(session.isMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute)
            .accessibilityLabel(session.isMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute)

            Slider(
                value: Binding(
                    get: { session.isMuted ? 0 : session.volume },
                    set: { session.setVolume($0) }
                ),
                in: 0...(session.audioDSPAvailable ? AudioDSPSettings.maxVolume : 1.0)
            )
            .tint(session.volume > 1.001 && !session.isMuted ? ScenaTokens.Palette.anticipationAmber : Color.accentColor)
            .controlSize(.mini)
            .frame(width: ScenaTokens.Space.volumeSliderWidth)
            .help("\(Int(((session.isMuted ? 0 : session.volume) * 100).rounded()))%")
            .accessibilityLabel(ScenaLocalized.settingsVolume)
            .accessibilityValue("\(Int(((session.isMuted ? 0 : session.volume) * 100).rounded()))%")

            AirPlayRoutePickerButton(
                player: session.avPlayer,
                isAudioOnly: session.isAudioOnly,
                controlSize: ScenaTokens.Space.controlSm,
                isEnabled: session.backendKind != .libmpv,
                disabledTooltip: ScenaLocalized.playbackAirplayRequiresAVFoundation
            )

            Button(action: onToggleMiniPlayer) {
                Image(systemName: "pip.enter")
                    .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
            }
            .buttonStyle(.borderless)
            .contentShape(Rectangle())
            .help(ScenaLocalized.navMiniPlayer)
            .accessibilityLabel(ScenaLocalized.navMiniPlayer)

            Button {
                app.toggleFullScreen()
            } label: {
                Image(systemName: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
            }
            .buttonStyle(.borderless)
            .contentShape(Rectangle())
            .help(isFullScreen ? ScenaLocalized.actionExitFullScreen : ScenaLocalized.actionEnterFullScreen)
            .accessibilityLabel(isFullScreen ? ScenaLocalized.actionExitFullScreen : ScenaLocalized.actionEnterFullScreen)
        }
    }
    private func compactTransportRow(session: PlaybackSession) -> some View {
        HStack(spacing: ScenaTokens.Space.xs) {
            SubtitleMenuButton(app: app, controlSize: ScenaTokens.Space.miniControlSize)
                .frame(maxWidth: .infinity, alignment: .leading)

            centerTransportCluster(session: session)
                .layoutPriority(1)

            HStack(spacing: ScenaTokens.Space.badgePadV) {
                Button {
                    app.toggleMuteWithOSD()
                } label: {
                    Image(systemName: session.isMuted || session.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: ScenaTokens.Space.miniControlSize, height: ScenaTokens.Space.miniControlSize)
                }
                .buttonStyle(.borderless)
                .contentShape(Rectangle())
                .help(session.isMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute)
                .accessibilityLabel(session.isMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute)

                Menu {
                    Menu(ScenaLocalized.playbackSpeed) {
                        ForEach(PlaybackRatePreset.all, id: \.self) { preset in
                            Button {
                                session.setRate(preset)
                                app.showOSD(systemImage: "speedometer", text: PlaybackRatePreset.label(for: preset))
                            } label: {
                                if abs(session.rate - preset) < 0.01 {
                                    Label(PlaybackRatePreset.label(for: preset), systemImage: "checkmark")
                                } else {
                                    Text(PlaybackRatePreset.label(for: preset))
                                }
                            }
                        }
                    }

                    if session.audioTracks.count > 1 {
                        Menu(ScenaLocalized.audioMenuTitle) {
                            ForEach(session.audioTracks) { track in
                                Button {
                                    session.selectAudioTrack(track.id)
                                } label: {
                                    if track.isSelected {
                                        Label(track.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(track.displayName)
                                    }
                                }
                            }
                        }
                    }

                    Button {
                        _ = session.cycleRepeatMode()
                    } label: {
                        Text(repeatModeAccessibilityLabel(session.repeatMode))
                    }

                    Divider() // faber-allow: semantic-separator separate playback and window actions in compact overflow menu

                    Button(ScenaLocalized.menuFitWindowToVideo) {
                        app.fitWindowToVideoWithOSD(policy: .preserveArea)
                    }
                    .disabled(session.isAudioOnly)

                    Toggle(
                        ScenaLocalized.menuAutoCropBlackBars,
                        isOn: Binding(
                            get: { app.autoCropBlackBars },
                            set: { app.setAutoCropBlackBarsWithOSD($0) }
                        )
                    )

                    Button(ScenaLocalized.navMiniPlayer, action: onToggleMiniPlayer)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(width: ScenaTokens.Space.miniControlSize, height: ScenaTokens.Space.miniControlSize)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(ScenaLocalized.menuPlayback)

                Button {
                    app.toggleFullScreen()
                } label: {
                    Image(systemName: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .frame(width: ScenaTokens.Space.miniControlSize, height: ScenaTokens.Space.miniControlSize)
                }
                .buttonStyle(.borderless)
                .contentShape(Rectangle())
                .help(isFullScreen ? ScenaLocalized.actionExitFullScreen : ScenaLocalized.actionEnterFullScreen)
                .accessibilityLabel(isFullScreen ? ScenaLocalized.actionExitFullScreen : ScenaLocalized.actionEnterFullScreen)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func repeatModeAccessibilityLabel(_ mode: PlaybackRepeatMode) -> String {
        switch mode {
        case .off: return ScenaLocalized.queueRepeatOff
        case .all: return ScenaLocalized.queueRepeatAll
        case .one: return ScenaLocalized.queueRepeatOne
        }
    }
}

/// Leaf view that isolates `session.currentTime` observation so playback ticks never invalidate the full HUD.
/// Renders chapter ticks, A–B loop range markers, and a debounced `160×90` Liquid Glass hover scrub preview bubble.
/// Only mounted while `isVisible == true` — zero idle CPU cost when HUD is hidden.
private struct CinemaScrubberRow: View {
    @Bindable var session: PlaybackSession
    let isCompact: Bool
    @Binding var isScrubbing: Bool
    @Binding var scrubValue: Double

    @State private var hoverFraction: Double?
    @State private var hoverBucket: Int?
    @State private var hoverImage: CGImage?
    @State private var hoverTask: Task<Void, Never>?

    var body: some View {
        let isLive = session.duration <= 0
        let safeDuration = max(session.duration, 1)
        let labelWidth = isCompact ? ScenaTokens.Space.miniTimeLabelWidth : ScenaTokens.Space.timeLabelWidth

        HStack(spacing: isCompact ? ScenaTokens.Space.xs : ScenaTokens.Space.sm) {
            Text(isLive ? "LIVE" : TimeFormatter.clockString(isScrubbing ? scrubValue : session.currentTime))
                .font(.system(size: isCompact ? ScenaTokens.FontSize.wallMicro : ScenaTokens.FontSize.footnote).monospacedDigit())
                .foregroundStyle(isLive ? Color.red : .secondary)
                .frame(width: labelWidth, alignment: .trailing)

            GeometryReader { proxy in
                let trackWidth = max(1, proxy.size.width)
                let sliderRange = safeDuration

                ZStack(alignment: .leading) {
                    // A–B loop translucent range highlight & A/B markers
                    if let pointA = session.abLoop.pointA, session.duration > 0 {
                        let fracA = max(0, min(1, pointA / safeDuration))
                        let markerHalf = ScenaTokens.Space.abMarkerWidth / 2
                        let xA = fracA * trackWidth
                        let markerOffsetA = xA - markerHalf
                        if let pointB = session.abLoop.pointB, pointB > pointA {
                            let fracB = max(0, min(1, pointB / safeDuration))
                            let xB = fracB * trackWidth
                            let markerOffsetB = xB - markerHalf
                            let loopWidth = max(ScenaTokens.Space.strokeCurve, xB - xA)
                            RoundedRectangle(cornerRadius: ScenaTokens.Radius.xs)
                                .fill(ScenaTokens.Palette.abLoopRange)
                                .frame(width: loopWidth, height: ScenaTokens.Space.abRangeHeight)
                                .offset(x: xA)
                                .allowsHitTesting(false)

                            Rectangle()
                                .fill(Color.accentColor)
                                .frame(width: ScenaTokens.Space.abMarkerWidth, height: ScenaTokens.Space.chapterTickHeight)
                                .offset(x: markerOffsetB)
                                .allowsHitTesting(false)
                        }
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: ScenaTokens.Space.abMarkerWidth, height: ScenaTokens.Space.chapterTickHeight)
                            .offset(x: markerOffsetA)
                            .allowsHitTesting(false)
                    }

                    // Chapter 1pt ticks
                    if session.duration > 0 && !session.chapters.isEmpty {
                        ForEach(session.chapters) { chapter in
                            let frac = max(0, min(1, chapter.startTime / safeDuration))
                            if frac > 0.005 && frac < 0.995 {
                                Rectangle()
                                    .fill(Color.primary.opacity(ScenaTokens.Opacity.miniScrimTop))
                                    .frame(width: ScenaTokens.Space.chapterTickWidth, height: ScenaTokens.Space.chapterTickHeight)
                                    .offset(x: frac * trackWidth)
                                    .allowsHitTesting(false)
                            }
                        }
                    }

                    Slider(
                        value: Binding(
                            get: { isScrubbing ? scrubValue : session.currentTime },
                            set: { newValue in
                                scrubValue = newValue
                                if !isScrubbing {
                                    session.seek(to: newValue)
                                }
                            }
                        ),
                        in: 0...sliderRange,
                        onEditingChanged: { editing in
                            isScrubbing = editing
                            if !editing {
                                session.seek(to: scrubValue)
                            }
                        }
                    )
                    .disabled(isLive)
                    .controlSize(.small)
                    .accessibilityLabel(ScenaLocalized.a11yPlaybackPosition)
                    .accessibilityValue(isLive ? ScenaLocalized.a11yLive : ScenaLocalized.a11yPlaybackProgress(TimeFormatter.clockString(isScrubbing ? scrubValue : session.currentTime), TimeFormatter.clockString(session.duration)))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard session.duration > 0, session.currentURL?.isFileURL == true else {
                        clearHover()
                        return
                    }
                    switch phase {
                    case .active(let location):
                        let frac = max(0, min(1, Double(location.x / trackWidth)))
                        hoverFraction = frac
                        scheduleThumbnailFetch(at: frac * session.duration, duration: session.duration)
                    case .ended:
                        clearHover()
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let frac = hoverFraction, session.duration > 0 {
                        let bubbleW = ScenaTokens.Space.scrubPreviewWidth
                        let bubbleH = ScenaTokens.Space.scrubPreviewHeight
                        let hoverTime = frac * session.duration
                        let rawX = CGFloat(frac) * trackWidth - bubbleW / 2
                        let clampedX = max(0, min(trackWidth - bubbleW, rawX))
                        let offsetY = -(bubbleH + ScenaTokens.Space.xl + ScenaTokens.Space.scrubPreviewOffsetY)
                        let chapterTitle = session.chapter(at: hoverTime)?.title

                        ScrubPreviewBubble(
                            image: hoverImage,
                            timestamp: hoverTime,
                            chapterTitle: chapterTitle
                        )
                        .frame(width: bubbleW)
                        .offset(
                            x: clampedX,
                            y: offsetY
                        )
                        .allowsHitTesting(false)
                    }
                }
            }
            .frame(height: ScenaTokens.Space.scrubberHeight)

            Text(isLive ? "--:--" : TimeFormatter.clockString(session.duration))
                .font(.system(size: isCompact ? ScenaTokens.FontSize.wallMicro : ScenaTokens.FontSize.footnote).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: labelWidth, alignment: .leading)
        }
        .onDisappear {
            clearHover()
        }
    }

    private func scheduleThumbnailFetch(at time: Double, duration: Double) {
        let bucket = ScrubThumbnailProvider.bucketIndex(for: time, duration: duration)
        guard bucket != hoverBucket else { return }
        hoverBucket = bucket
        hoverTask?.cancel()
        hoverTask = Task { @MainActor in
            if let cached = await session.scrubThumbnails.cachedThumbnail(for: time, duration: duration) {
                guard !Task.isCancelled, hoverBucket == bucket else { return }
                hoverImage = cached
                return
            }
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled, hoverBucket == bucket else { return }
            let fetched = await session.scrubThumbnails.thumbnail(for: time, duration: duration)
            guard !Task.isCancelled, hoverBucket == bucket else { return }
            hoverImage = fetched
        }
    }

    private func clearHover() {
        hoverTask?.cancel()
        hoverTask = nil
        hoverFraction = nil
        hoverBucket = nil
        hoverImage = nil
    }
}

private struct ScrubPreviewBubble: View {
    let image: CGImage?
    let timestamp: Double
    let chapterTitle: String?

    var body: some View {
        VStack(spacing: ScenaTokens.Space.badgePadV) {
            ZStack {
                ScenaTokens.Palette.cinemaStage
                if let image {
                    Image(decorative: image, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "film")
                        .font(.system(size: ScenaTokens.FontSize.headline))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: ScenaTokens.Space.scrubPreviewWidth, height: ScenaTokens.Space.scrubPreviewHeight)
            .clipShape(RoundedRectangle(cornerRadius: ScenaTokens.Radius.scrubBubble, style: .continuous))

            VStack(spacing: ScenaTokens.Space.none) {
                Text(TimeFormatter.clockString(timestamp))
                    .font(.system(size: ScenaTokens.FontSize.caption, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                if let chapterTitle, !chapterTitle.isEmpty {
                    Text(chapterTitle)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, ScenaTokens.Space.xs)
            .padding(.bottom, ScenaTokens.Space.badgePadV)
        }
        .adaptiveGlass(in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.scrubBubble, style: .continuous))
    }
}

/// Static placeholder mounted while Lights-Down chrome is hidden (`opacity < 0.01`).
/// Avoids subscribing to `session.currentTime` or forcing CoreGraphics compositing offscreen.
private struct CinemaFrozenScrubberRow: View {
    let frozenTime: Double
    let duration: Double
    let isCompact: Bool

    var body: some View {
        let labelWidth = isCompact ? ScenaTokens.Space.miniTimeLabelWidth : ScenaTokens.Space.timeLabelWidth
        HStack(spacing: isCompact ? ScenaTokens.Space.xs : ScenaTokens.Space.sm) {
            Text(TimeFormatter.clockString(frozenTime))
                .font(.system(size: isCompact ? ScenaTokens.FontSize.wallMicro : ScenaTokens.FontSize.footnote).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: labelWidth, alignment: .trailing)

            Color.clear
                .frame(height: ScenaTokens.Space.scrubberHeight)
                .accessibilityHidden(true)

            Text(TimeFormatter.clockString(duration))
                .font(.system(size: isCompact ? ScenaTokens.FontSize.wallMicro : ScenaTokens.FontSize.footnote).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: labelWidth, alignment: .leading)
        }
    }
}

/// Shared `[CC]` menu used by both Cinema TransportHUD and Mini-Player.
public struct SubtitleMenuButton: View {
    @Bindable var app: AppModel
    let controlSize: CGFloat
    @Environment(\.openSettings) private var openSettings

    public init(app: AppModel, controlSize: CGFloat) {
        self.app = app
        self.controlSize = controlSize
    }

    public var body: some View {
        let session = app.session
        let isActive = session.subtitleSelection.isActive || session.secondarySubtitleSelection.isActive

        Menu {
            Menu(ScenaLocalized.subtitlePrimarySection) {
                Button {
                    session.selectSubtitle(.off)
                    app.showOSD(systemImage: "captions.bubble", text: ScenaLocalized.osdSubtitlesOff)
                } label: {
                    if session.subtitleSelection == .off {
                        Label(ScenaLocalized.subtitleOff, systemImage: "checkmark")
                    } else {
                        Text(ScenaLocalized.subtitleOff)
                    }
                }

                if !session.embeddedSubtitles.isEmpty {
                    Section(ScenaLocalized.subtitleEmbeddedSection) {
                        ForEach(session.embeddedSubtitles) { track in
                            Button {
                                session.selectSubtitle(.embedded(track.id))
                                app.showOSD(systemImage: "captions.bubble.fill", text: track.displayName)
                            } label: {
                                if session.subtitleSelection == .embedded(track.id) {
                                    Label(track.displayName, systemImage: "checkmark")
                                } else {
                                    Text(track.displayName)
                                }
                            }
                        }
                    }
                }

                if !session.externalSubtitles.isEmpty {
                    Section(ScenaLocalized.subtitleExternalSection) {
                        ForEach(session.externalSubtitles) { track in
                            Button {
                                session.selectSubtitle(.external(track.id))
                                app.showOSD(systemImage: "captions.bubble.fill", text: track.displayName)
                            } label: {
                                if session.subtitleSelection == .external(track.id) {
                                    Label(track.displayName, systemImage: "checkmark")
                                } else {
                                    Text(track.displayName)
                                }
                            }
                        }
                    }
                }
            }

            Menu(ScenaLocalized.subtitleSecondarySection) {
                Button {
                    session.selectSecondarySubtitle(.off)
                } label: {
                    if session.secondarySubtitleSelection == .off {
                        Label(ScenaLocalized.subtitleOff, systemImage: "checkmark")
                    } else {
                        Text(ScenaLocalized.subtitleOff)
                    }
                }

                if !session.embeddedSubtitles.isEmpty {
                    Section(ScenaLocalized.subtitleEmbeddedSection) {
                        ForEach(session.embeddedSubtitles) { track in
                            Button {
                                session.selectSecondarySubtitle(.embedded(track.id))
                            } label: {
                                if session.secondarySubtitleSelection == .embedded(track.id) {
                                    Label(track.displayName, systemImage: "checkmark")
                                } else {
                                    Text(track.displayName)
                                }
                            }
                        }
                    }
                }

                if !session.externalSubtitles.isEmpty {
                    Section(ScenaLocalized.subtitleExternalSection) {
                        ForEach(session.externalSubtitles) { track in
                            Button {
                                session.selectSecondarySubtitle(.external(track.id))
                            } label: {
                                if session.secondarySubtitleSelection == .external(track.id) {
                                    Label(track.displayName, systemImage: "checkmark")
                                } else {
                                    Text(track.displayName)
                                }
                            }
                        }
                    }
                }

                if let warning = session.secondarySubtitleWarning {
                    Section {
                        Text(warning)
                    }
                }
            }

            Section {
                Button(ScenaLocalized.subtitleLoadFile) {
                    app.promptLoadSubtitle()
                }
            }

            Section("\(ScenaLocalized.subtitleOffsetLabel): \(session.formattedSubtitleOffset)") {
                Button(ScenaLocalized.subtitleDelayMinus) {
                    app.adjustSubtitleOffsetWithOSD(by: -0.5)
                }
                .disabled(!isActive)

                Button(ScenaLocalized.subtitleDelayPlus) {
                    app.adjustSubtitleOffsetWithOSD(by: 0.5)
                }
                .disabled(!isActive)

                Button(ScenaLocalized.subtitleDelayReset) {
                    app.resetSubtitleOffsetWithOSD()
                }
                .disabled(abs(session.subtitleOffset) < 0.005)
            }

            Section("\(ScenaLocalized.subtitleSize): \(Int(app.subtitleAppearance.fontSize))pt") {
                Button(ScenaLocalized.subtitleSmallerText) {
                    app.adjustSubtitleFontSize(by: -2)
                }

                Button(ScenaLocalized.subtitleLargerText) {
                    app.adjustSubtitleFontSize(by: 2)
                }

                Button(ScenaLocalized.subtitleResetSize) {
                    app.resetSubtitleFontSize()
                }
            }

            Section {
                Button(ScenaLocalized.subtitleOpenSettings) {
                    app.selectedSettingsTab = .playback
                    openSettings()
                }
            }
        } label: {
            Image(systemName: isActive ? "captions.bubble.fill" : "captions.bubble")
                .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                .frame(width: controlSize, height: controlSize)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(ScenaLocalized.subtitleMenuTitle)
        .accessibilityLabel(ScenaLocalized.subtitleMenuTitle)
    }
}
