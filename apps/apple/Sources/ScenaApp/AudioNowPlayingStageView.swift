import AppKit
import PodcastsPlugin
import ScenaDesignSystem
import ScenaEngine
import SwiftUI
import WebChannelCore

/// Dedicated native Audio-Only Now Playing Stage for local MP3/M4A/FLAC/M4B files and Podcasts episodes.
public struct AudioNowPlayingStageView: View {
    @Bindable var app: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    public init(app: AppModel) {
        self.app = app
    }

    private var podcastMatch: (PodcastEpisode, PodcastShow)? {
        app.session.currentURL.flatMap { app.podcastsPlugin.store.findEpisode(byPlaybackURL: $0) }
    }

    private var embeddedArtworkImage: NSImage? {
        guard let data = app.session.artworkData, !data.isEmpty else { return nil }
        return NSImage(data: data)
    }

    private var displayTitle: String {
        podcastMatch?.0.title ?? app.session.title
    }

    private var displaySubtitle: String {
        if let show = podcastMatch?.1 {
            return show.author.isEmpty ? show.title : "\(show.title) · \(show.author)"
        }
        let info = app.session.mediaInfo
        let parts = [info?.artist, info?.album].compactMap { value -> String? in
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        return parts.joined(separator: " · ")
    }

    public var body: some View {
        ZStack {
            ambientBackdrop
                .ignoresSafeArea()

            VStack(spacing: ScenaTokens.Space.lg) {
                artworkCard

                VStack(spacing: ScenaTokens.Space.xs) {
                    Text(displayTitle)
                        .font(.system(size: ScenaTokens.FontSize.hero, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)

                    if !displaySubtitle.isEmpty {
                        Text(displaySubtitle)
                            .font(.system(size: ScenaTokens.FontSize.headline))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, ScenaTokens.Space.xl)

                if let spec = app.session.mediaInfo?.audioSpecLabel {
                    Text(spec)
                        .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, ScenaTokens.Space.md)
                        .padding(.vertical, ScenaTokens.Space.badgePadV)
                        .background(
                            Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                            in: Capsule()
                        )
                }

                HStack(spacing: ScenaTokens.Space.sm) {
                    if !app.session.chapters.isEmpty {
                        Button {
                            app.selectedInspectorTabID = "core.tracks"
                            app.inspectorVisible = true
                        } label: {
                            Label(ScenaLocalized.chaptersSectionTitle, systemImage: "list.bullet")
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)
                    }

                    Button {
                        app.applyVoiceClarityEQPreset()
                    } label: {
                        Label(ScenaLocalized.podcastsVoiceClarity, systemImage: "waveform.badge.mic")
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)

                    Button {
                        app.selectedInspectorTabID = "core.tracks"
                        app.inspectorVisible = true
                    } label: {
                        Label(ScenaLocalized.audioDSPSection, systemImage: "slider.vertical.3")
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)

                    Button {
                        app.session.queue.setShuffleEnabled(!app.session.queue.shuffleEnabled)
                    } label: {
                        Image(systemName: "shuffle")
                            .foregroundStyle(app.session.queue.shuffleEnabled ? Color.accentColor : Color.primary)
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)
                    .help(ScenaLocalized.queueShuffle)
                    .accessibilityLabel(ScenaLocalized.queueShuffle)
                    .accessibilityValue(app.session.queue.shuffleEnabled ? ScenaLocalized.a11yOn : ScenaLocalized.a11yOff)

                    Button {
                        _ = app.session.cycleRepeatMode()
                    } label: {
                        Image(systemName: app.session.repeatMode == .one ? "repeat.1" : "repeat")
                            .foregroundStyle(app.session.repeatMode == .off ? Color.primary : Color.accentColor)
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)
                    .help(ScenaLocalized.queueRepeat)
                    .accessibilityLabel(ScenaLocalized.queueRepeat)

                    Menu {
                        ForEach(SleepTimerPreset.menuPresets) { preset in
                            Button {
                                app.setSleepTimerPreset(preset)
                            } label: {
                                if app.sleepTimer.activePreset == preset {
                                    Label(app.sleepTimerOSDLabel(for: preset), systemImage: "checkmark")
                                } else {
                                    Text(app.sleepTimerOSDLabel(for: preset))
                                }
                            }
                        }
                    } label: {
                        Label(
                            app.sleepTimer.isActive ? app.sleepTimerOSDLabel(for: app.sleepTimer.activePreset) : ScenaLocalized.sleepTimerTitle,
                            systemImage: app.sleepTimer.isActive ? "moon.zzz.fill" : "moon.zzz"
                        )
                    }
                    .adaptiveGlassButton()
                    .controlSize(.small)
                    .accessibilityLabel(ScenaLocalized.sleepTimerTitle)

                    AirPlayRoutePickerButton(
                        player: app.session.avPlayer,
                        isAudioOnly: true,
                        controlSize: ScenaTokens.Space.wallDualBadgeHeight,
                        isEnabled: app.session.backendKind != .libmpv,
                        disabledTooltip: ScenaLocalized.playbackAirplayRequiresAVFoundation
                    )
                }
            }
            .padding(.bottom, ScenaTokens.Space.hudScrimHeight)
            .frame(maxWidth: ScenaTokens.Space.errorPillMaxWidth)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var ambientBackdrop: some View {
        if let nsImage = embeddedArtworkImage {
            ZStack {
                ScenaTokens.Palette.cinemaStage
                if !reduceMotion && !reduceTransparency {
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: ScenaTokens.Space.edgePeekZone)
                        .opacity(ScenaTokens.Opacity.curveFill)
                }
            }
        } else {
            ScenaTokens.Palette.cinemaStage
        }
    }

    @ViewBuilder
    private var artworkCard: some View {
        let size = ScenaTokens.Space.historyCardWidth
        Group {
            if let nsImage = embeddedArtworkImage {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFill()
            } else if let artURL = podcastMatch?.0.artworkURL ?? podcastMatch?.1.artworkURL ?? app.activeRemoteArtworkURL,
                      let validURL = WebChannelNavigationPolicy.validatedHTTPSURL(artURL) {
                AsyncImage(url: validURL) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        fallbackGlyph
                    }
                }
            } else {
                fallbackGlyph
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: ScenaTokens.Radius.lg, style: .continuous))
        .shadow(radius: ScenaTokens.Shadow.md)
        .overlay(
            RoundedRectangle(cornerRadius: ScenaTokens.Radius.lg, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(ScenaTokens.Opacity.cardStroke) : Color.primary.opacity(ScenaTokens.Opacity.cardStroke),
                    lineWidth: ScenaTokens.Space.strokeHairline
                )
        )
    }

    private var fallbackGlyph: some View {
        ZStack {
            RoundedRectangle(cornerRadius: ScenaTokens.Radius.lg, style: .continuous)
                .fill(Color.white.opacity(ScenaTokens.Opacity.subtleFill))
            Image(systemName: podcastMatch != nil ? "dot.radiowaves.left.and.right" : "music.note")
                .font(.system(size: ScenaTokens.Space.controlLg, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .accessibilityHidden(true)
    }
}
