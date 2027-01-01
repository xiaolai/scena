import AppKit
import LibraryPlugin
import PodcastsPlugin
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import StreamingChannelsPlugin
import SwiftUI
import TubeWallPlugin
import WebChannelCore

/// Native macOS 26/27 `MenuBarExtra(.window)` mini-player popover unifying Cinema, Podcasts, Video Wall, and Web Channels.
public struct TrayPopoverView: View {
    @Bindable var app: AppModel
    var updater: SparkleUpdaterController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var isPopoverVisible = false

    public init(app: AppModel, updater: SparkleUpdaterController = SparkleUpdaterController()) {
        self.app = app
        self.updater = updater
    }

    private enum HeroKind {
        case cinemaOrPodcast
        case tubeWall
        case webChannel(WebChannelDescriptor, WebChannelSessionState)
        case idle
    }

    private var activeHeroKind: HeroKind {
        if app.session.isPlaying {
            return .cinemaOrPodcast
        }
        if app.tubeWallPlugin.isAnyTilePlaying {
            return .tubeWall
        }
        if let playingID = app.webChannelPool.playingChannelIDs.first(where: { app.isChannelVisible($0) }),
           let channel = app.visibleWebChannels.first(where: {
               $0.descriptor.id == playingID || $0.id == playingID
           }) {
            return .webChannel(channel.descriptor, app.webChannelPool.state(for: channel.descriptor))
        }
        if case .webChannel(let pluginID) = app.workspaceMode,
           app.isChannelVisible(pluginID),
           let desc = app.webChannelDescriptor(for: pluginID) {
            return .webChannel(desc, app.webChannelPool.state(for: desc))
        }
        if app.session.currentURL != nil && app.lastActivePlaybackSource == .cinema {
            return .cinemaOrPodcast
        }
        if case .webChannel(let lastID) = app.lastActivePlaybackSource,
           app.isChannelVisible(lastID),
           let channel = app.visibleWebChannels.first(where: {
               $0.descriptor.id == lastID || $0.id == lastID
           }) {
            return .webChannel(channel.descriptor, app.webChannelPool.state(for: channel.descriptor))
        }
        if app.session.currentURL != nil {
            return .cinemaOrPodcast
        }
        if app.workspaceMode == .stage(pluginID: TubeWallPlugin.pluginID) {
            return .tubeWall
        }
        return .idle
    }

    private var isWebChannelHero: Bool {
        if case .webChannel = activeHeroKind { return true }
        return false
    }

    private var canUseCinemaControls: Bool {
        if case .cinemaOrPodcast = activeHeroKind {
            return app.session.currentURL != nil
        }
        return false
    }

    private var canTogglePlayPause: Bool {
        switch activeHeroKind {
        case .cinemaOrPodcast:
            return app.session.currentURL != nil
        case .tubeWall:
            return app.tubeWallPlugin.controller.isAnyTilePlaying || !app.tubeWallPlugin.controller.visibleTiles.isEmpty
        case .webChannel(let descriptor, _):
            return app.webChannelPool.hasLiveWebView(for: descriptor.id)
        case .idle:
            return false
        }
    }

    public var body: some View {
        let _ = app.languageRevision
        Group {
            if isPopoverVisible {
                popoverContent
            } else {
                Color.clear
                    .frame(width: ScenaTokens.Space.trayPopoverWidth, height: ScenaTokens.Space.trayControlSize)
            }
        }
        .onAppear {
            isPopoverVisible = true
        }
        .onDisappear {
            isPopoverVisible = false
        }
    }

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.md) {
            heroCard

            if canUseCinemaControls {
                TrayScrubberRow(session: app.session)
            }

            transportRow

            quickSwitchStrip

            let recent = Array(app.visibleWatchHistoryEntries.prefix(3))
            if !recent.isEmpty {
                recentSection(recent)
            }

            if let availableVersion = updater.availableUpdateVersion {
                Button {
                    updater.checkForUpdates()
                } label: {
                    HStack(spacing: ScenaTokens.Space.sm) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: ScenaTokens.FontSize.footnote, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                        Text(ScenaLocalized.updatesAvailable(availableVersion))
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: ScenaTokens.Space.none)
                    }
                    .padding(.horizontal, ScenaTokens.Space.sm)
                    .padding(.vertical, ScenaTokens.Space.xs)
                    .background(
                        Color.accentColor.opacity(ScenaTokens.Opacity.subtleFill),
                        in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.sm, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
            }

            Divider() // faber-allow: semantic-separator separate tray footer actions from playback & recents

            footerRow
        }
        .padding(ScenaTokens.Space.base)
        .frame(width: ScenaTokens.Space.trayPopoverWidth)
        .background(ScenaTokens.Palette.windowBackground)
        .preferredColorScheme(app.appearanceMode.colorScheme)
    }

    @ViewBuilder
    private var heroCard: some View {
        switch activeHeroKind {
        case .cinemaOrPodcast:
            let podcastMatch = app.session.currentURL.flatMap { app.podcastsPlugin.store.findEpisode(byPlaybackURL: $0) }
            HStack(spacing: ScenaTokens.Space.md) {
                if let artData = app.session.artworkData,
                   !artData.isEmpty,
                   let nsImage = NSImage(data: artData) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: ScenaTokens.Space.trayArtworkSize, height: ScenaTokens.Space.trayArtworkSize)
                        .clipShape(RoundedRectangle(cornerRadius: ScenaTokens.Radius.sm, style: .continuous))
                        .accessibilityLabel(podcastMatch?.0.title ?? app.session.title)
                } else if let artURL = podcastMatch?.0.artworkURL ?? podcastMatch?.1.artworkURL ?? app.activeRemoteArtworkURL,
                          let validURL = WebChannelNavigationPolicy.validatedHTTPSURL(artURL) {
                    AsyncImage(url: validURL) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().scaledToFill()
                        default:
                            heroPlaceholder(systemImage: podcastMatch != nil ? "dot.radiowaves.left.and.right" : "play.square")
                        }
                    }
                    .frame(width: ScenaTokens.Space.trayArtworkSize, height: ScenaTokens.Space.trayArtworkSize)
                    .clipShape(RoundedRectangle(cornerRadius: ScenaTokens.Radius.sm, style: .continuous))
                } else {
                    heroPlaceholder(systemImage: podcastMatch != nil ? "dot.radiowaves.left.and.right" : "play.square")
                }

                VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                    Text(podcastMatch?.0.title ?? app.session.title)
                        .font(.system(size: ScenaTokens.FontSize.body, weight: .semibold))
                        .lineLimit(1)
                    Text(podcastMatch?.1.title ?? app.session.mediaSummaryLabel)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: ScenaTokens.Space.none)
            }
            .padding(ScenaTokens.Space.sm)
            .background(
                Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.md, style: .continuous)
            )

        case .tubeWall:
            HStack(spacing: ScenaTokens.Space.md) {
                heroPlaceholder(systemImage: "square.grid.3x3.fill")
                VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                    Text(ScenaLocalized.navTubeWall)
                        .font(.system(size: ScenaTokens.FontSize.body, weight: .semibold))
                        .lineLimit(1)
                    Text(app.tubeWallPlugin.isAnyTilePlaying ? ScenaLocalized.statusPlaying : ScenaLocalized.statusPaused)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: ScenaTokens.Space.none)
            }
            .padding(ScenaTokens.Space.sm)
            .background(
                Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.md, style: .continuous)
            )

        case .webChannel(let descriptor, let state):
            let pluginDir = app.webChannelPluginDirectoryURL(for: descriptor.id)
            let symbol = ChannelSymbolLoader.shared.symbol(
                forChannelID: descriptor.id,
                homeURL: descriptor.homeURL,
                pluginDirectoryURL: pluginDir
            )
            let title = (state.nowPlayingTitle?.isEmpty == false ? state.nowPlayingTitle : nil)
                ?? (state.pageTitle.isEmpty ? descriptor.name : state.pageTitle)
            let subtitle = (state.nowPlayingArtist?.isEmpty == false ? state.nowPlayingArtist : nil)
                ?? descriptor.name
            HStack(spacing: ScenaTokens.Space.md) {
                if let art = state.nowPlayingArtworkURL,
                   let validURL = WebChannelNavigationPolicy.validatedHTTPSURL(art) {
                    AsyncImage(url: validURL) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().scaledToFill()
                        default:
                            ChannelIconBadge.history(symbol: symbol, systemImage: descriptor.systemImage)
                        }
                    }
                    .frame(width: ScenaTokens.Space.trayArtworkSize, height: ScenaTokens.Space.trayArtworkSize)
                    .clipShape(RoundedRectangle(cornerRadius: ScenaTokens.Radius.sm, style: .continuous))
                } else {
                    ChannelIconBadge.history(symbol: symbol, systemImage: descriptor.systemImage)
                        .frame(width: ScenaTokens.Space.trayArtworkSize, height: ScenaTokens.Space.trayArtworkSize)
                }

                VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                    Text(title)
                        .font(.system(size: ScenaTokens.FontSize.body, weight: .semibold))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: ScenaTokens.Space.none)
            }
            .padding(ScenaTokens.Space.sm)
            .background(
                Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.md, style: .continuous)
            )

        case .idle:
            HStack(spacing: ScenaTokens.Space.md) {
                heroPlaceholder(systemImage: "play.circle")
                VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                    Text(ScenaLocalized.trayNothingPlaying)
                        .font(.system(size: ScenaTokens.FontSize.body, weight: .semibold))
                    Text(ScenaLocalized.trayNothingPlayingHint)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: ScenaTokens.Space.none)
            }
            .padding(ScenaTokens.Space.sm)
            .background(
                Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.md, style: .continuous)
            )
        }
    }

    private func heroPlaceholder(systemImage: String) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: ScenaTokens.Radius.sm, style: .continuous)
                .fill(colorScheme == .dark ? Color.white.opacity(ScenaTokens.Opacity.subtleFill) : Color.primary.opacity(ScenaTokens.Opacity.subtleFill))
            Image(systemName: systemImage)
                .font(.system(size: ScenaTokens.FontSize.title, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(width: ScenaTokens.Space.trayArtworkSize, height: ScenaTokens.Space.trayArtworkSize)
        .accessibilityHidden(true)
    }

    private var transportRow: some View {
        VStack(spacing: ScenaTokens.Space.sm) {
            HStack(spacing: ScenaTokens.Space.sm) {
                Button {
                    if case .webChannel(let desc, _) = activeHeroKind {
                        app.webChannelPool.previousTrack(for: desc.id)
                    } else {
                        app.skipWithOSD(by: -10)
                    }
                } label: {
                    Image(systemName: isWebChannelHero ? "backward.end.fill" : "gobackward.10")
                        .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium))
                        .frame(width: ScenaTokens.Space.trayControlSize, height: ScenaTokens.Space.trayControlSize)
                }
                .buttonStyle(.borderless)
                .disabled(!canTogglePlayPause)
                .help(isWebChannelHero ? ScenaLocalized.trayPreviousTrack : ScenaLocalized.actionSkipBack)
                .accessibilityLabel(isWebChannelHero ? ScenaLocalized.trayPreviousTrack : ScenaLocalized.actionSkipBack)

                Spacer(minLength: ScenaTokens.Space.none)

                Button {
                    app.playPauseActiveSource()
                } label: {
                    Image(systemName: app.isAnyMediaPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: ScenaTokens.FontSize.hero, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: ScenaTokens.Space.trayPlaySize, height: ScenaTokens.Space.trayPlaySize)
                }
                .buttonStyle(.borderless)
                .disabled(!canTogglePlayPause)
                .help(app.isAnyMediaPlaying ? ScenaLocalized.actionPause : ScenaLocalized.actionPlay)
                .accessibilityLabel(app.isAnyMediaPlaying ? ScenaLocalized.actionPause : ScenaLocalized.actionPlay)

                Spacer(minLength: ScenaTokens.Space.none)

                Button {
                    if case .webChannel(let desc, _) = activeHeroKind {
                        app.webChannelPool.nextTrack(for: desc.id)
                    } else {
                        app.skipWithOSD(by: 10)
                    }
                } label: {
                    Image(systemName: isWebChannelHero ? "forward.end.fill" : "goforward.10")
                        .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium))
                        .frame(width: ScenaTokens.Space.trayControlSize, height: ScenaTokens.Space.trayControlSize)
                }
                .buttonStyle(.borderless)
                .disabled(!canTogglePlayPause)
                .help(isWebChannelHero ? ScenaLocalized.trayNextTrack : ScenaLocalized.actionSkipForward)
                .accessibilityLabel(isWebChannelHero ? ScenaLocalized.trayNextTrack : ScenaLocalized.actionSkipForward)

                Button {
                    app.toggleActiveSourceMute()
                } label: {
                    Image(systemName: app.isActiveSourceMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium))
                        .frame(width: ScenaTokens.Space.trayControlSize, height: ScenaTokens.Space.trayControlSize)
                }
                .buttonStyle(.borderless)
                .help(app.isActiveSourceMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute)
                .accessibilityLabel(app.isActiveSourceMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute)

                Button {
                    if canUseCinemaControls {
                        openWindow(id: "mini-player")
                        NSApp?.activate(ignoringOtherApps: true)
                    } else {
                        activateMainWindow()
                    }
                } label: {
                    Image(systemName: canUseCinemaControls ? "pip.enter" : "macwindow")
                        .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium))
                        .frame(width: ScenaTokens.Space.trayControlSize, height: ScenaTokens.Space.trayControlSize)
                }
                .buttonStyle(.borderless)
                .help(canUseCinemaControls ? ScenaLocalized.trayPopOutMiniPlayer : ScenaLocalized.trayOpenMainWindow)
                .accessibilityLabel(canUseCinemaControls ? ScenaLocalized.trayPopOutMiniPlayer : ScenaLocalized.trayOpenMainWindow)
            }

            if canUseCinemaControls {
                HStack(spacing: ScenaTokens.Space.sm) {
                    Slider(
                        value: Binding(
                            get: { app.session.isMuted ? 0 : app.session.volume },
                            set: { app.session.setVolume($0) }
                        ),
                        in: 0...(app.session.audioDSPAvailable ? AudioDSPSettings.maxVolume : 1.0)
                    )
                    .controlSize(.mini)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(ScenaLocalized.settingsVolume)
                    .accessibilityValue("\(Int(((app.session.isMuted ? 0 : app.session.volume) * 100).rounded()))%")

                    Button {
                        app.session.queue.setShuffleEnabled(!app.session.queue.shuffleEnabled)
                    } label: {
                        Image(systemName: "shuffle")
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                            .foregroundStyle(app.session.queue.shuffleEnabled ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(ScenaLocalized.queueShuffle)
                    .accessibilityLabel(ScenaLocalized.queueShuffle)
                    .accessibilityValue(app.session.queue.shuffleEnabled ? ScenaLocalized.a11yOn : ScenaLocalized.a11yOff)

                    Button {
                        _ = app.session.cycleRepeatMode()
                    } label: {
                        Image(systemName: app.session.repeatMode == .one ? "repeat.1" : "repeat")
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                            .foregroundStyle(app.session.repeatMode == .off ? Color.secondary : Color.accentColor)
                    }
                    .buttonStyle(.borderless)
                    .help(repeatModeLabel(app.session.repeatMode))
                    .accessibilityLabel(repeatModeLabel(app.session.repeatMode))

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
                        Image(systemName: app.sleepTimer.isActive ? "moon.zzz.fill" : "moon.zzz")
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                            .foregroundStyle(app.sleepTimer.isActive ? Color.accentColor : Color.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(ScenaLocalized.sleepTimerTitle)
                    .accessibilityLabel(ScenaLocalized.sleepTimerTitle)

                    Menu {
                        ForEach(PlaybackRatePreset.all, id: \.self) { preset in
                            Button {
                                app.session.setRate(preset)
                            } label: {
                                if abs(app.session.rate - preset) < 0.01 {
                                    Label(PlaybackRatePreset.label(for: preset), systemImage: "checkmark")
                                } else {
                                    Text(PlaybackRatePreset.label(for: preset))
                                }
                            }
                        }
                    } label: {
                        Text(PlaybackRatePreset.label(for: app.session.rate))
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium).monospacedDigit())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("\(ScenaLocalized.playbackSpeed) \(PlaybackRatePreset.label(for: app.session.rate))")

                    AirPlayRoutePickerButton(
                        player: app.session.avPlayer,
                        isAudioOnly: app.session.isAudioOnly,
                        controlSize: ScenaTokens.Space.miniControlSize,
                        normalColor: .secondaryLabelColor,
                        isEnabled: app.session.backendKind != .libmpv,
                        disabledTooltip: ScenaLocalized.playbackAirplayRequiresAVFoundation
                    )
                }
            }
        }
    }

    private func repeatModeLabel(_ mode: PlaybackRepeatMode) -> String {
        switch mode {
        case .off: return ScenaLocalized.queueRepeatOff
        case .all: return ScenaLocalized.queueRepeatAll
        case .one: return ScenaLocalized.queueRepeatOne
        }
    }

    private var quickSwitchStrip: some View {
        let columns = Array(
            repeating: GridItem(.flexible(minimum: ScenaTokens.Space.controlLg), spacing: ScenaTokens.Space.xs),
            count: 3
        )
        return VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
            Text(ScenaLocalized.trayQuickSwitch)
                .font(.system(size: ScenaTokens.FontSize.caption, weight: .semibold))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: columns, alignment: .leading, spacing: ScenaTokens.Space.xs) {
                if app.pluginManager.isEnabled(LibraryPlugin.pluginID) {
                    quickChip(title: ScenaLocalized.navLibrary, systemImage: "film.stack") {
                        app.selectLibrary()
                        activateMainWindow()
                    }
                }
                if app.pluginManager.isEnabled(PodcastsPlugin.pluginID) {
                    quickChip(title: ScenaLocalized.navPodcasts, systemImage: "dot.radiowaves.left.and.right") {
                        app.selectPodcasts()
                        activateMainWindow()
                    }
                }
                if app.pluginManager.isEnabled(TubeWallPlugin.pluginID) {
                    quickChip(title: ScenaLocalized.navTubeWall, systemImage: "square.grid.3x3.fill") {
                        app.selectTubeWall()
                        activateMainWindow()
                    }
                }
                ForEach(Array(app.visibleWebChannels.prefix(3)), id: \.id) { channel in
                    let descriptor = channel.descriptor
                    let channelID = descriptor.id
                    let name = descriptor.name
                    let image = descriptor.systemImage
                    let pluginDir = channel.directoryURL
                    let symbol = ChannelSymbolLoader.shared.symbol(
                        forChannelID: channelID,
                        homeURL: descriptor.homeURL,
                        pluginDirectoryURL: pluginDir
                    )
                    quickChannelChip(title: name, symbol: symbol, systemImage: image) {
                        app.selectWebChannel(pluginID: channel.id)
                        activateMainWindow()
                    }
                    .onAppear {
                        ChannelSymbolLoader.shared.ensureExternalSymbolLoaded(for: pluginDir)
                    }
                }
            }
        }
    }

    private func quickChannelChip(
        title: String,
        symbol: ChannelSVGDocument?,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: ScenaTokens.Space.xs) {
                ChannelIconBadge.sidebar(symbol: symbol, systemImage: systemImage)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, ScenaTokens.Space.sm)
            .padding(.vertical, ScenaTokens.Space.trayQuickChipPadV)
            .background(
                reduceTransparency
                    ? ScenaTokens.Palette.controlBackground
                    : Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                in: Capsule()
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    private func quickChip(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, ScenaTokens.Space.sm)
                .padding(.vertical, ScenaTokens.Space.trayQuickChipPadV)
                .background(
                    reduceTransparency
                        ? ScenaTokens.Palette.controlBackground
                        : Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                    in: Capsule()
                )
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }

    private func recentSection(_ items: [WatchHistoryEntry]) -> some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
            Text(ScenaLocalized.trayRecentlyWatched)
                .font(.system(size: ScenaTokens.FontSize.caption, weight: .semibold))
                .foregroundStyle(.secondary)

            ForEach(items) { entry in
                Button {
                    app.resumeHistoryEntry(entry)
                    activateMainWindow()
                } label: {
                    HStack(spacing: ScenaTokens.Space.sm) {
                        Image(systemName: entry.sourceKind == .webChannel ? "play.tv" : "clock")
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(entry.title)
                            .font(.system(size: ScenaTokens.FontSize.footnote))
                            .lineLimit(1)
                        Spacer(minLength: ScenaTokens.Space.xs)
                        Text(entry.localizedSourceBadgeLabel)
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var footerRow: some View {
        HStack(spacing: ScenaTokens.Space.xs) {
            TrayFooterIconButton(
                systemImage: "arrow.up.forward.app",
                tooltip: ScenaLocalized.trayShowWindow,
                action: activateMainWindow
            )

            TrayFooterIconButton(
                systemImage: "folder",
                tooltip: ScenaLocalized.trayOpenFile
            ) {
                activateMainWindow()
                app.promptOpenFile()
            }

            Spacer(minLength: ScenaTokens.Space.sm)

            TrayFooterIconButton(
                systemImage: "gearshape",
                tooltip: ScenaLocalized.traySettings
            ) {
                openSettings()
                NSApp?.activate(ignoringOtherApps: true)
            }

            TrayFooterIconButton(
                systemImage: "power",
                tooltip: ScenaLocalized.trayQuit,
                action: { ScenaAppDelegate.quitImmediately() }
            )
        }
    }

    private struct TrayFooterIconButton: View {
        let systemImage: String
        let tooltip: String
        let action: () -> Void
        @State private var isHovered = false

        var body: some View {
            Button(action: action) {
                Image(systemName: systemImage)
                    .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium))
                    .foregroundStyle(isHovered ? Color.primary : Color.secondary)
                    .frame(
                        width: ScenaTokens.Space.trayControlSize,
                        height: ScenaTokens.Space.trayControlSize
                    )
                    .background(
                        isHovered
                            ? Color.primary.opacity(ScenaTokens.Opacity.subtleFill)
                            : Color.clear,
                        in: Circle()
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.borderless)
            .onHover { isHovered = $0 }
            .help(tooltip)
            .accessibilityLabel(tooltip)
        }
    }

    private func activateMainWindow() {
        ScenaAppDelegate.cancelQuitProtectionArm()
        openWindow(id: "main")
        NSApp?.unhide(nil)
        NSApp?.activate(ignoringOtherApps: true)
        if let window = ScenaIconPresenceController.preferredMainWindow(in: NSApp?.windows ?? []) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
    }
}

/// Leaf view isolating `session.currentTime` observation so the popover burns 0% CPU when closed.
private struct TrayScrubberRow: View {
    @Bindable var session: PlaybackSession
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0

    var body: some View {
        let elapsed = isScrubbing ? scrubValue : session.currentTime
        let remaining = max(0, session.duration - elapsed)

        HStack(spacing: ScenaTokens.Space.xs) {
            Text(TimeFormatter.clockString(elapsed))
                .font(.system(size: ScenaTokens.FontSize.caption).monospacedDigit())
                .foregroundStyle(.secondary)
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
            .controlSize(.mini)
            .frame(height: ScenaTokens.Space.trayScrubberHeight)
            .accessibilityLabel(ScenaLocalized.a11yPlaybackPosition)
            .accessibilityValue(ScenaLocalized.a11yPlaybackProgress(TimeFormatter.clockString(elapsed), TimeFormatter.clockString(session.duration)))

            Text("-\(TimeFormatter.clockString(remaining))")
                .font(.system(size: ScenaTokens.FontSize.caption).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: ScenaTokens.Space.miniTimeLabelWidth, alignment: .leading)
        }
        .onAppear {
            session.setTimeDisplayVisible(true, for: "tray-popover")
        }
        .onDisappear {
            session.setTimeDisplayVisible(false, for: "tray-popover")
        }
    }
}
