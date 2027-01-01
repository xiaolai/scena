import AppKit
import ScenaDesignSystem
import ScenaEngine
import SwiftUI
import UniformTypeIdentifiers

public struct MiniPlayerView: View {
    @Bindable var app: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHovering = false
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var controlBarHeight: CGFloat = ScenaTokens.Space.none
    @State private var titlebarTopInset: CGFloat = ScenaTokens.Space.controlMd

    public init(app: AppModel) {
        self.app = app
    }

    private var resolvedWindowHeight: CGFloat {
        max(
            ScenaTokens.Space.miniMinHeight,
            ScenaTokens.Space.miniDefaultHeight - titlebarTopInset
        )
    }

    public var body: some View {
        let _ = app.languageRevision
        let session = app.session
        let showControls = isHovering || session.currentURL == nil
        let subtitleLift: CGFloat = showControls && session.currentURL != nil && controlBarHeight > 0
            ? controlBarHeight + ScenaTokens.Space.miniEdgeInset + ScenaTokens.Space.sm
            : ScenaTokens.Space.subtitleMiniBottomMargin

        ZStack(alignment: .bottom) {
            ScenaTokens.Palette.cinemaStage
                .ignoresSafeArea()

            if session.currentURL != nil {
                PlayerSurfaceView(
                    player: session.avPlayer,
                    activeBackendKind: session.activeBackendKind,
                    mpvBackend: session.mpvBackend,
                    singleClickPauseEnabled: app.singleClickPause,
                    videoTransform: session.videoTransform,
                    naturalAspectRatio: session.naturalVideoAspectRatio,
                    onSingleClick: {
                        app.togglePlayPauseWithOSD()
                    },
                    onDoubleClick: { _ in
                        expandToCinema()
                    },
                    onPlayPause: {
                        app.togglePlayPauseWithOSD()
                    },
                    onSkip: { delta in
                        app.skipWithOSD(by: delta)
                    }
                )
                .ignoresSafeArea()

                SubtitleOverlayView(
                    text: session.activeSubtitleText,
                    secondaryText: session.activeSecondaryCueText,
                    secondaryTopAnchored: app.secondarySubtitleTopAnchored,
                    compact: true,
                    bottomLift: subtitleLift,
                    appearance: app.subtitleAppearance
                )
            } else {
                Text(ScenaLocalized.emptyPlayerTitle)
                    .font(.system(size: ScenaTokens.FontSize.footnote))
                    .foregroundStyle(.secondary)
            }

            if showControls {
                AdaptiveGlassContainer(spacing: ScenaTokens.Space.xs) {
                    VStack(spacing: ScenaTokens.Space.none) {
                        HStack {
                            Spacer()
                            Button {
                                expandToCinema()
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: ScenaTokens.FontSize.caption, weight: .semibold))
                                    .frame(
                                        width: ScenaTokens.Space.miniTopButtonSize,
                                        height: ScenaTokens.Space.miniTopButtonSize
                                    )
                                    .contentShape(Circle())
                            }
                            .buttonBorderShape(.circle)
                            .controlSize(.small)
                            .adaptiveGlassButton()
                            .help(ScenaLocalized.actionExpandToCinema)
                            .accessibilityLabel(ScenaLocalized.actionExpandToCinema)
                        }
                        .padding(.top, ScenaTokens.Space.xs)
                        .padding(.trailing, ScenaTokens.Space.miniEdgeInset)

                        Spacer(minLength: ScenaTokens.Space.none)

                        if session.currentURL != nil {
                            bottomControlBar(session: session)
                                .onGeometryChange(for: CGFloat.self) { proxy in
                                    proxy.size.height
                                } action: { newHeight in
                                    controlBarHeight = newHeight
                                }
                                .padding(.horizontal, ScenaTokens.Space.miniEdgeInset)
                                .padding(.bottom, ScenaTokens.Space.miniEdgeInset)
                        }
                    }
                }
                .ignoresSafeArea(edges: .top)
                .transition(.opacity)
            }
        }
        .environment(\.colorScheme, .dark)
        .navigationTitle("")
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbarColorScheme(.dark, for: .windowToolbar)
        .background(
            CinemaTitlebarFadeBridge(
                fadesNativeTitlebar: !showControls && session.currentURL != nil,
                usesDarkStageAppearance: true,
                reduceMotion: reduceMotion
            )
        )
        .background(
            WindowGeometryBridge(
                store: app.windowGeometryStore,
                kind: .miniPlayerResizable(
                    minSize: NSSize(
                        width: ScenaTokens.Space.miniMinWidth,
                        height: ScenaTokens.Space.miniMinHeight
                    )
                )
            )
        )
        .animation(reduceMotion ? nil : ScenaTokens.Motion.subtleSnap, value: showControls)
        .onHover { hovering in
            isHovering = hovering
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            handleDrop(providers)
        }
        .onAppear {
            session.setTimeDisplayVisible(showControls && session.currentURL != nil, for: "mini-player")
        }
        .onChange(of: showControls) { _, visible in
            session.setTimeDisplayVisible(visible && session.currentURL != nil, for: "mini-player")
        }
        .onChange(of: session.currentURL) { _, url in
            session.setTimeDisplayVisible(showControls && url != nil, for: "mini-player")
        }
        .onDisappear {
            session.setTimeDisplayVisible(false, for: "mini-player")
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.safeAreaInsets.top
        } action: { newInset in
            if newInset >= ScenaTokens.Space.none && newInset <= ScenaTokens.Space.edgePeekZone && abs(newInset - titlebarTopInset) > 0.5 {
                titlebarTopInset = newInset
            }
        }
        .frame(
            minWidth: ScenaTokens.Space.miniMinWidth,
            idealWidth: ScenaTokens.Space.miniDefaultWidth,
            maxWidth: ScenaTokens.Space.hudMaxWidth,
            minHeight: ScenaTokens.Space.miniMinHeight,
            idealHeight: resolvedWindowHeight,
            maxHeight: ScenaTokens.Space.settingsMinHeight
        )
    }

    private func bottomControlBar(session: PlaybackSession) -> some View {
        VStack(spacing: ScenaTokens.Space.badgePadV) {
            MiniScrubberRow(
                session: session,
                isScrubbing: $isScrubbing,
                scrubValue: $scrubValue
            )

            HStack(spacing: ScenaTokens.Space.xs) {
                Button {
                    app.toggleMuteWithOSD()
                } label: {
                    Image(systemName: session.isMuted || session.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .frame(width: ScenaTokens.Space.miniControlSize, height: ScenaTokens.Space.miniControlSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(session.isMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute)
                .accessibilityLabel(session.isMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute)

                Spacer(minLength: ScenaTokens.Space.none)

                Button {
                    app.skipWithOSD(by: -10)
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium))
                        .frame(width: ScenaTokens.Space.miniControlSize, height: ScenaTokens.Space.miniControlSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(ScenaLocalized.actionSkipBack)
                .accessibilityLabel(ScenaLocalized.actionSkipBack)

                Button {
                    app.togglePlayPauseWithOSD()
                } label: {
                    Image(systemName: session.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: ScenaTokens.FontSize.title, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: ScenaTokens.Space.miniPlaySize, height: ScenaTokens.Space.miniPlaySize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(session.isPlaying ? ScenaLocalized.actionPause : ScenaLocalized.actionPlay)
                .accessibilityLabel(session.isPlaying ? ScenaLocalized.actionPause : ScenaLocalized.actionPlay)

                Button {
                    app.skipWithOSD(by: 10)
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium))
                        .frame(width: ScenaTokens.Space.miniControlSize, height: ScenaTokens.Space.miniControlSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(ScenaLocalized.actionSkipForward)
                .accessibilityLabel(ScenaLocalized.actionSkipForward)

                Spacer(minLength: ScenaTokens.Space.none)

                SubtitleMenuButton(app: app, controlSize: ScenaTokens.Space.miniControlSize)
            }
        }
        .padding(.horizontal, ScenaTokens.Space.miniControlBarPadH)
        .padding(.vertical, ScenaTokens.Space.miniControlBarPadV)
        .adaptiveGlass(in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.md))
    }

    private func expandToCinema() {
        app.selectCinema()
        openWindow(id: "main")
        NSApp?.activate(ignoringOtherApps: true)
        dismissWindow(id: "mini-player")
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        final class CollectedURLs: @unchecked Sendable {
            let lock = NSLock()
            var urls: [URL] = []
            func append(_ url: URL) {
                lock.lock()
                urls.append(url)
                lock.unlock()
            }
            func snapshot() -> [URL] {
                lock.lock()
                defer { lock.unlock() }
                return urls
            }
        }
        let bucket = CollectedURLs()
        var accepted = false
        let group = DispatchGroup()
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else {
                    url = item as? URL
                }
                if let url {
                    bucket.append(url)
                }
            }
        }
        guard accepted else { return false }
        group.notify(queue: .main) {
            app.openDroppedURLs(bucket.snapshot())
        }
        return true
    }
}

/// Leaf view isolating `session.currentTime` observation inside Mini-Player.
private struct MiniScrubberRow: View {
    @Bindable var session: PlaybackSession
    @Binding var isScrubbing: Bool
    @Binding var scrubValue: Double

    var body: some View {
        let isLive = session.duration <= 0
        let elapsed = isScrubbing ? scrubValue : session.currentTime
        let remaining = max(0, session.duration - elapsed)

        HStack(spacing: ScenaTokens.Space.xs) {
            Text(isLive ? "LIVE" : TimeFormatter.clockString(elapsed))
                .font(.system(size: ScenaTokens.FontSize.wallMicro).monospacedDigit())
                .foregroundStyle(isLive ? Color.red : .secondary)
                .frame(width: ScenaTokens.Space.miniTimeLabelWidth, alignment: .trailing)

            Slider(
                value: Binding(
                    get: { elapsed },
                    set: { newValue in
                        scrubValue = newValue
                        if !isScrubbing {
                            session.seek(to: newValue)
                        }
                    }
                ),
                in: 0...max(session.duration, 1),
                onEditingChanged: { editing in
                    isScrubbing = editing
                    if !editing {
                        session.seek(to: scrubValue)
                    }
                }
            )
            .disabled(isLive)
            .controlSize(.mini)
            .frame(height: ScenaTokens.Space.miniScrubberHeight)
            .accessibilityLabel(ScenaLocalized.a11yPlaybackPosition)
            .accessibilityValue(isLive ? ScenaLocalized.a11yLive : ScenaLocalized.a11yPlaybackProgress(TimeFormatter.clockString(elapsed), TimeFormatter.clockString(session.duration)))

            Text(isLive ? "--:--" : "-\(TimeFormatter.clockString(remaining))")
                .font(.system(size: ScenaTokens.FontSize.wallMicro).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: ScenaTokens.Space.miniTimeLabelWidth, alignment: .leading)
        }
    }
}
