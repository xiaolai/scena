import LibraryPlugin
import PodcastsPlugin
import RatingsCore
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import StreamingChannelsPlugin
import SwiftUI
import TubeWallCore
import TubeWallPlugin
import UniformTypeIdentifiers
import WebChannelCore

/// Isolated sidebar view so pointer-idle ticks, HUD height changes, and Lights-Down
/// opacity fades in `MainShellView` never re-evaluate the sidebar `List` or channel badges.
struct ScenaSidebarView: View {
    @Bindable var app: AppModel
    let openWindow: OpenWindowAction

    private var sidebarSelectionBinding: Binding<String?> {
        Binding(
            get: { app.effectiveSidebarID },
            set: { app.handleSidebarSelection($0) }
        )
    }

    var body: some View {
        let grouped = app.groupedSidebarSections()

        List(selection: sidebarSelectionBinding) {
            Section(ScenaLocalized.navLibrarySection) {
                if app.session.currentURL != nil {
                    sidebarRow(
                        title: ScenaLocalized.navNowPlaying,
                        systemImage: "play.rectangle.fill",
                        isLivePlaying: app.session.isPlaying,
                        isMuted: app.session.isMuted,
                        onToggleMute: {
                            app.toggleMuteWithOSD()
                        },
                        badgeCount: nil
                    )
                    .tag(AppModel.nowPlayingSidebarID)
                    .contextMenu {
                        Section {
                            Button(app.session.isPlaying ? ScenaLocalized.actionPause : ScenaLocalized.actionPlay) {
                                app.togglePlayPauseWithOSD()
                            }
                            Button(app.session.isMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute) {
                                app.toggleMuteWithOSD()
                            }
                            Button(ScenaLocalized.navMiniPlayer) {
                                openWindow(id: "mini-player")
                            }
                            if let url = app.session.currentURL, url.isFileURL {
                                Button(ScenaLocalized.historyRevealInFinder) {
                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                }
                            }
                        }
                        Section {
                            Button(ScenaLocalized.actionCloseMedia, role: .destructive) {
                                app.session.close()
                            }
                        }
                    }
                }

                sidebarRow(
                    title: ScenaLocalized.navRecentlyWatched,
                    systemImage: "clock.arrow.circlepath",
                    isLivePlaying: false,
                    isMuted: false,
                    onToggleMute: nil,
                    badgeCount: app.visibleWatchHistoryEntries.isEmpty ? nil : app.visibleWatchHistoryEntries.count
                )
                .tag(AppModel.recentlyWatchedSidebarID)

                ForEach(grouped.libraryItems) { item in
                    watchStageRow(item)
                }
            }

            if grouped.showsVideoSection {
                Section(ScenaLocalized.navSectionVideo) {
                    ForEach(grouped.videoStageItems) { item in
                        watchStageRow(item)
                    }
                    ForEach(grouped.videoChannelItems) { item in
                        channelSidebarRow(item)
                    }
                }
            }

            if grouped.showsAudioSection {
                Section(ScenaLocalized.navSectionAudio) {
                    ForEach(grouped.audioStageItems) { item in
                        watchStageRow(item)
                    }
                    ForEach(grouped.audioChannelItems) { item in
                        channelSidebarRow(item)
                    }
                }
            }

            if grouped.showsReadingSection {
                Section(ScenaLocalized.navSectionReading) {
                    ForEach(grouped.readingChannelItems) { item in
                        channelSidebarRow(item)
                    }
                }
            }

            if grouped.showsOtherSection {
                Section(ScenaLocalized.navSectionOther) {
                    ForEach(grouped.otherChannelItems) { item in
                        channelSidebarRow(item)
                    }
                }
            }

            if grouped.showsSecretSection {
                Section(ScenaLocalized.navSectionSecret) {
                    ForEach(grouped.secretChannelItems) { item in
                        channelSidebarRow(item)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func watchStageRow(_ item: SidebarNavItem) -> some View {
        let isWall = (item.id == TubeWallPlugin.stageSidebarID)
        let isLib = (item.id == LibraryPlugin.allVideosSidebarID)
        return sidebarRow(
            title: item.title,
            systemImage: item.systemImage,
            isLivePlaying: isWall && app.tubeWallPlugin.isAnyTilePlaying,
            isMuted: isWall && app.tubeWallPlugin.controller.globalMuted,
            onToggleMute: isWall ? { app.tubeWallPlugin.controller.toggleGlobalMute() } : nil,
            badgeCount: item.badgeCount
        )
        .tag(item.id)
        .contextMenu {
            Button(ScenaLocalized.actionOpen) {
                app.handleSidebarSelection(item.id)
            }
            if isLib {
                Button(ScenaLocalized.toolbarRefresh) {
                    app.refreshLibrary()
                }
                .disabled(!app.canRefreshLibrary)
            } else if isWall {
                Button(ScenaLocalized.tubeWallNextCut) {
                    app.tubeWallPlugin.controller.triggerNextCut()
                }
                Button(app.tubeWallPlugin.controller.globalMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute) {
                    app.tubeWallPlugin.controller.toggleGlobalMute()
                }
            }
        }
    }

    private func channelSidebarRow(_ item: SidebarNavItem) -> some View {
        let channel = app.webChannelsPlugin.channel(forSidebarItemID: item.id)
        let descriptor = channel?.descriptor
        let channelID = channel.map { $0.descriptor.id }
        let pluginDir = channel?.directoryURL
        let channelSymbol = ChannelSymbolLoader.shared.symbol(
            forChannelID: channelID,
            homeURL: descriptor?.homeURL,
            pluginDirectoryURL: pluginDir
        )
        let isSelected = app.effectiveSidebarID == item.id
        let isChannelLive = channelID.map { app.webChannelPool.isChannelPlaying($0) } ?? false
        let isChannelMuted = channelID.map { app.webChannelPool.isChannelMuted($0) } ?? false
        let isPinned = channel.map { app.webChannelsPlugin.catalogStore.isChannelPinned($0.id) } ?? false
        return sidebarRow(
            title: item.title,
            systemImage: item.systemImage,
            channelSymbol: channelSymbol,
            isChannelRow: true,
            isSelected: isSelected,
            isLivePlaying: isChannelLive,
            isMuted: isChannelMuted,
            onToggleMute: channelID.map { id in { app.webChannelPool.toggleChannelMute(for: id) } },
            badgeCount: nil
        )
        .tag(item.id)
        .contextMenu {
            if let desc = descriptor, let channel {
                Section {
                    Button(ScenaLocalized.webChannelOpenInSafari) {
                        app.webChannelPool.openCurrentInSafari(for: desc)
                    }
                    Button(ScenaLocalized.webChannelCopyLink) {
                        app.webChannelPool.copyCurrentURL(for: desc)
                    }
                    Button(isChannelMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute) {
                        app.webChannelPool.toggleChannelMute(for: desc.id)
                    }
                    Button(isPinned ? ScenaLocalized.channelsUnpin : ScenaLocalized.channelsPin) {
                        app.webChannelsPlugin.catalogStore.togglePinChannel(channel.id)
                    }
                    if app.pluginManager.isEnabled(TubeWallPlugin.pluginID) {
                        Button(ScenaLocalized.webChannelSendToVideoWall) {
                            app.selectWebChannel(pluginID: channel.id)
                            app.sendActiveWebChannelToVideoWall()
                        }
                    }
                }
                Section {
                    Button(ScenaLocalized.webChannelSignOut, role: .destructive) {
                        app.webChannelPool.requestClearSession(for: desc.id)
                    }
                }
            }
        }
        .onAppear {
            ChannelSymbolLoader.shared.ensureExternalSymbolLoaded(for: pluginDir)
        }
        .onHover { hovering in
            guard let desc = descriptor, !app.isChannelSecret(desc.id) else { return }
            if hovering {
                app.webChannelPool.schedulePreconnect(for: desc)
            } else {
                app.webChannelPool.cancelPendingPreconnect(for: desc.id)
            }
        }
    }

    @ViewBuilder
    private func sidebarRow(
        title: String,
        systemImage: String,
        channelSymbol: ChannelSVGDocument? = nil,
        isChannelRow: Bool = false,
        isSelected: Bool = false,
        isLivePlaying: Bool,
        isMuted: Bool,
        onToggleMute: (() -> Void)?,
        badgeCount: Int?
    ) -> some View {
        let row = HStack(spacing: ScenaTokens.Space.sm) {
            Group {
                if isChannelRow {
                    ChannelIconBadge.sidebar(
                        symbol: channelSymbol,
                        systemImage: systemImage
                    )
                    .foregroundStyle(isSelected ? .primary : .secondary)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: ScenaTokens.FontSize.body, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(
                            width: ScenaTokens.Space.channelBadgeSidebar,
                            height: ScenaTokens.Space.channelBadgeSidebar
                        )
                        .accessibilityHidden(true)
                }
            }
            .frame(
                width: ScenaTokens.Space.channelBadgeSidebar,
                height: ScenaTokens.Space.channelBadgeSidebar
            )

            Text(title)
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: ScenaTokens.Space.none)
            if isLivePlaying {
                if let onToggleMute {
                    Button(action: onToggleMute) {
                        Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(isMuted ? Color.secondary : Color.accentColor)
                            .frame(width: ScenaTokens.Space.webControlHitSize, height: ScenaTokens.Space.webControlHitSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help(isMuted ? ScenaLocalized.navUnmuteSource : ScenaLocalized.navMuteSource)
                    .accessibilityLabel(isMuted ? ScenaLocalized.navUnmuteSource : ScenaLocalized.navMuteSource)
                } else {
                    Circle()
                        .fill(Color.accentColor.opacity(ScenaTokens.Opacity.liveDotActive))
                        .frame(
                            width: ScenaTokens.Space.curveMarkerDot,
                            height: ScenaTokens.Space.curveMarkerDot
                        )
                        .accessibilityLabel(ScenaLocalized.statusPlaying)
                }
            }
        }

        if let badgeCount, badgeCount > 0 {
            row.badge(badgeCount)
        } else {
            row
        }
    }
}
