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

extension MainShellView {
    @ToolbarContentBuilder
    func contextualToolbarContent(chrome: TheaterChromeOutput) -> some ToolbarContent {
        let opacity = chrome.chromeOpacity
        let isInteractive = chrome.showsTopToolbarContent
        let items = app.activeToolbarItems
        let fadeAnim: Animation? = reduceMotion ? nil : ScenaTokens.Motion.lightsDownEase

        navigationToolbarItems(opacity: opacity, isInteractive: isInteractive, fadeAnim: fadeAnim)
        switch app.theaterRoute {
        case .library:
            if app.workspaceMode == .library {
                libraryToolbarItems(items: items, opacity: opacity, isInteractive: isInteractive, fadeAnim: fadeAnim)
            }
        case .podcasts:
            podcastsToolbarItems(items: items, opacity: opacity, isInteractive: isInteractive, fadeAnim: fadeAnim)
        case .cinema:
            cinemaToolbarItems(items: items, opacity: opacity, isInteractive: isInteractive, fadeAnim: fadeAnim)
        case .webChannel:
            webChannelToolbarItems(items: items, opacity: opacity, isInteractive: isInteractive, fadeAnim: fadeAnim)
        case .tubeWall:
            tubeWallToolbarItems(items: items, opacity: opacity, isInteractive: isInteractive, fadeAnim: fadeAnim)
        }
    }

    @ToolbarContentBuilder
    private func navigationToolbarItems(opacity: Double, isInteractive: Bool, fadeAnim: Animation?) -> some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button {
                app.navigateBack()
            } label: {
                Label(ScenaLocalized.webChannelBack, systemImage: "chevron.left")
            }
            .disabled(!app.canNavigateBack)
            .help(ScenaLocalized.webChannelBack)
            .accessibilityLabel(ScenaLocalized.webChannelBack)
            .opacity(opacity)
            .allowsHitTesting(isInteractive)
            .accessibilityHidden(!isInteractive)
            .animation(fadeAnim, value: opacity)

            Button {
                app.navigateForward()
            } label: {
                Label(ScenaLocalized.webChannelForward, systemImage: "chevron.right")
            }
            .disabled(!app.canNavigateForward)
            .help(ScenaLocalized.webChannelForward)
            .accessibilityLabel(ScenaLocalized.webChannelForward)
            .opacity(opacity)
            .allowsHitTesting(isInteractive)
            .accessibilityHidden(!isInteractive)
            .animation(fadeAnim, value: opacity)

            if app.theaterRoute == .webChannel,
               let descriptor = app.activeWebChannelDescriptor,
               let state = app.activeWebChannelState {
                Button {
                    app.webChannelPool.reloadOrStop(for: descriptor.id)
                } label: {
                    Label(
                        state.isLoading ? ScenaLocalized.toolbarStop : ScenaLocalized.webChannelReload,
                        systemImage: state.isLoading ? "xmark" : "arrow.clockwise"
                    )
                }
                .help(state.isLoading ? ScenaLocalized.webChannelStop : ScenaLocalized.webChannelReload)
                .accessibilityLabel(state.isLoading ? ScenaLocalized.webChannelStop : ScenaLocalized.webChannelReload)
                .opacity(opacity)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                .animation(fadeAnim, value: opacity)
            }
        }
    }

    @ToolbarContentBuilder
    private func podcastsToolbarItems(items: [TheaterToolbarItem], opacity: Double, isInteractive: Bool, fadeAnim: Animation?) -> some ToolbarContent {
        if items.contains(.podcastsAddFeed) {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    app.isPodcastAddFeedSheetPresented = true
                } label: {
                    Label(ScenaLocalized.toolbarAddFeed, systemImage: "plus")
                }
                .help(ScenaLocalized.podcastsAddFeed)
                .accessibilityLabel(ScenaLocalized.podcastsAddFeed)
                .opacity(opacity)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                .animation(fadeAnim, value: opacity)
            }
        }

        if items.contains(.podcastsRefresh) {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await app.podcastsPlugin.store.refreshAll() }
                } label: {
                    Label(ScenaLocalized.toolbarRefresh, systemImage: "arrow.clockwise")
                }
                .disabled(app.podcastsPlugin.store.shows.isEmpty || app.podcastsPlugin.store.isRefreshing)
                .help(ScenaLocalized.podcastsRefreshAll)
                .accessibilityLabel(ScenaLocalized.podcastsRefreshAll)
                .opacity(opacity)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                .animation(fadeAnim, value: opacity)
            }
        }
    }

    @ToolbarContentBuilder
    private func webChannelToolbarItems(items: [TheaterToolbarItem], opacity: Double, isInteractive: Bool, fadeAnim: Animation?) -> some ToolbarContent {
        if let rating = app.activeWebChannelRating {
            let imdbEntry = rating.orderedEntries.first(where: { $0.source == .imdb && !$0.isSearchFallback })
            let doubanEntry = app.showDoubanInToolbar
                ? rating.orderedEntries.first(where: { $0.source == .douban })
                : nil
            if (imdbEntry?.url != nil) || (doubanEntry?.url != nil) {
                ToolbarItemGroup(placement: .primaryAction) {
                    if let imdb = imdbEntry, let imdbURL = imdb.url {
                        Button {
                            app.openRatingURL(imdbURL)
                        } label: {
                            Label {
                                Text(ScenaLocalized.ratingsIMDbShort)
                            } icon: {
                                toolbarRatingIcon(symbolKey: "imdb", fallbackSystemImage: "film", score: imdb.value)
                            }
                        }
                        .help(toolbarRatingTooltip(name: ScenaLocalized.ratingsIMDbShort, entry: imdb))
                        .accessibilityLabel(toolbarRatingTooltip(name: ScenaLocalized.ratingsIMDbShort, entry: imdb))
                        .opacity(opacity)
                        .allowsHitTesting(isInteractive)
                        .accessibilityHidden(!isInteractive)
                        .animation(fadeAnim, value: opacity)
                    }
                    if let douban = doubanEntry, let doubanURL = douban.url {
                        let baseName = douban.isSearchFallback
                            ? ScenaLocalized.ratingsSearchOnDouban
                            : ScenaLocalized.ratingsDoubanShort
                        Button {
                            app.openRatingURL(doubanURL)
                        } label: {
                            Label {
                                Text(ScenaLocalized.ratingsDoubanShort)
                            } icon: {
                                toolbarRatingIcon(symbolKey: "douban", fallbackSystemImage: "star.circle", score: douban.value)
                            }
                        }
                        .help(toolbarRatingTooltip(name: baseName, entry: douban))
                        .accessibilityLabel(toolbarRatingTooltip(name: baseName, entry: douban))
                        .opacity(opacity)
                        .allowsHitTesting(isInteractive)
                        .accessibilityHidden(!isInteractive)
                        .animation(fadeAnim, value: opacity)
                    }
                }
                if #available(macOS 26, *) {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                }
            }
        }
        if items.contains(.webOverflowMenu), let descriptor = app.activeWebChannelDescriptor, let state = app.activeWebChannelState {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if descriptor.regionPresets.count > 1 {
                        let activePreset = descriptor.activeRegion(selectedID: state.activeRegionID)
                        Section {
                            Menu {
                                ForEach(descriptor.regionPresets) { preset in
                                    Button {
                                        app.webChannelPool.selectRegion(preset.id, for: descriptor)
                                    } label: {
                                        if preset.id == activePreset?.id {
                                            Label(preset.label, systemImage: "checkmark")
                                        } else {
                                            Text(preset.label)
                                        }
                                    }
                                }
                            } label: {
                                Label(
                                    "\(ScenaLocalized.webChannelRegion): \(activePreset?.id.uppercased() ?? "")",
                                    systemImage: "globe"
                                )
                            }
                        }
                    }

                    Section {
                        Button {
                            app.sendActiveWebChannelToVideoWall()
                        } label: {
                            Label(ScenaLocalized.webChannelSendToVideoWall, systemImage: "square.grid.3x3")
                        }
                        .disabled(!app.pluginManager.isEnabled(TubeWallPlugin.pluginID))

                        Button {
                            app.webChannelPool.openCurrentInSafari(for: descriptor)
                        } label: {
                            Label(ScenaLocalized.webChannelOpenInSafari, systemImage: "safari")
                        }

                        Button {
                            app.webChannelPool.reloadOrStop(for: descriptor.id)
                        } label: {
                            Label(
                                state.isLoading ? ScenaLocalized.webChannelStop : ScenaLocalized.webChannelReload,
                                systemImage: state.isLoading ? "xmark" : "arrow.clockwise"
                            )
                        }

                        Button {
                            app.webChannelPool.copyCurrentURL(for: descriptor)
                        } label: {
                            Label(ScenaLocalized.webChannelCopyLink, systemImage: "doc.on.doc")
                        }

                        Button {
                            app.webChannelPool.goHome(for: descriptor)
                        } label: {
                            Label(ScenaLocalized.webChannelHome, systemImage: "house")
                        }
                    }

                    Section {
                        Button(role: .destructive) {
                            app.webChannelPool.requestClearSession(for: descriptor.id)
                        } label: {
                            Label(ScenaLocalized.webChannelSignOut, systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                } label: {
                    Label(ScenaLocalized.toolbarMore, systemImage: "ellipsis")
                }
                .menuIndicator(.hidden)
                .help(ScenaLocalized.webChannelMore)
                .accessibilityLabel(ScenaLocalized.webChannelMore)
                .opacity(opacity)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                .animation(fadeAnim, value: opacity)
            }
        }
    }

    @ViewBuilder
    private func toolbarRatingIcon(symbolKey: String, fallbackSystemImage: String, score: Double?) -> some View {
        HStack(spacing: ScenaTokens.Space.xs) {
            if let image = ChannelSymbolLoader.shared.templateImage(named: symbolKey, side: ScenaTokens.Space.faviconSize) {
                Image(nsImage: image)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: ScenaTokens.Space.faviconSize, height: ScenaTokens.Space.faviconSize)
            } else {
                Image(systemName: fallbackSystemImage)
            }
            if let score {
                Text(String(format: "%.1f", score))
                    .font(.system(size: ScenaTokens.FontSize.caption, weight: .semibold).monospacedDigit())
            }
        }
    }

    private func toolbarRatingTooltip(name: String, entry: RatingDisplayEntry) -> String {
        guard let value = entry.value else { return name }
        let formatted = String(format: "%.1f", value)
        if let votes = RatingPillItem.formattedVotes(entry.votes) {
            return "\(name) \(formatted) (\(votes))"
        }
        return "\(name) \(formatted)"
    }

    @ToolbarContentBuilder
    private func libraryToolbarItems(items: [TheaterToolbarItem], opacity: Double, isInteractive: Bool, fadeAnim: Animation?) -> some ToolbarContent {
        if items.contains(.addFolder) {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    app.promptAddLibraryFolder()
                } label: {
                    Label(ScenaLocalized.toolbarAddFolder, systemImage: "folder.badge.plus")
                }
                .help(ScenaLocalized.actionAddFolder)
                .accessibilityLabel(ScenaLocalized.actionAddFolder)
                .opacity(opacity)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                .animation(fadeAnim, value: opacity)
            }
        }

        if items.contains(.openFile) {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    app.promptOpenFile()
                } label: {
                    Label(ScenaLocalized.toolbarOpenFile, systemImage: "doc.badge.plus")
                }
                .help(ScenaLocalized.actionOpenFile)
                .accessibilityLabel(ScenaLocalized.actionOpenFile)
                .opacity(opacity)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                .animation(fadeAnim, value: opacity)
            }
        }

        if items.contains(.openURL) {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    app.promptOpenURL()
                } label: {
                    Label(ScenaLocalized.toolbarOpenURL, systemImage: "link.badge.plus")
                }
                .help(ScenaLocalized.actionOpenURL)
                .accessibilityLabel(ScenaLocalized.actionOpenURL)
                .opacity(opacity)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                .animation(fadeAnim, value: opacity)
            }
        }

        if items.contains(.refreshLibrary) {
            if #available(macOS 26, *) {
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    app.refreshLibrary()
                } label: {
                    Label(ScenaLocalized.toolbarRefresh, systemImage: "arrow.clockwise")
                }
                .help(ScenaLocalized.toolbarRefreshLibrary)
                .accessibilityLabel(ScenaLocalized.toolbarRefreshLibrary)
                .opacity(opacity)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                .animation(fadeAnim, value: opacity)
            }
        }
    }

    @ToolbarContentBuilder
    private func tubeWallToolbarItems(items: [TheaterToolbarItem], opacity: Double, isInteractive: Bool, fadeAnim: Animation?) -> some ToolbarContent {
        if items.contains(.tubeWallOpenFolder) {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    app.tubeWallPlugin.controller.promptOpenFolder()
                } label: {
                    Label(ScenaLocalized.toolbarOpenFolder, systemImage: "folder.badge.plus")
                }
                .help(ScenaLocalized.tubeWallOpenFolder)
                .accessibilityLabel(ScenaLocalized.tubeWallOpenFolder)
                .opacity(opacity)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                .animation(fadeAnim, value: opacity)
            }
        }

        if items.contains(.tubeWallStreamURL) {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    app.tubeWallPlugin.controller.isStreamSheetPresented = true
                } label: {
                    Label(ScenaLocalized.toolbarStreamURL, systemImage: "globe")
                }
                .help(ScenaLocalized.tubeWallStreamURL)
                .accessibilityLabel(ScenaLocalized.tubeWallStreamURL)
                .opacity(opacity)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                .animation(fadeAnim, value: opacity)
            }
        }

        if items.contains(.tubeWallDirectorMenu) {
            let wall = app.tubeWallPlugin.controller
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Section(ScenaLocalized.tubeWallDirector) {
                        ForEach(DirectorMode.allCases) { mode in
                            Button {
                                wall.applyDirectorMode(mode)
                            } label: {
                                if wall.directorMode == mode {
                                    Label(mode.localizedDisplayName, systemImage: "checkmark")
                                } else {
                                    Text(mode.localizedDisplayName)
                                }
                            }
                        }
                    }

                    Section {
                        Button {
                            wall.togglePreCue()
                        } label: {
                            Label(
                                ScenaLocalized.tubeWallPreCue,
                                systemImage: wall.preCueEnabled ? "checkmark.circle.fill" : "bolt.slash"
                            )
                        }

                        Button {
                            wall.triggerNextCut()
                        } label: {
                            Label("\(ScenaLocalized.tubeWallNextCut) (N)", systemImage: "forward.end.fill")
                        }
                    }

                    Section(ScenaLocalized.tubeWallLayout) {
                        ForEach(WallLayoutStyle.allCases) { style in
                            Button {
                                wall.applyLayoutStyle(style)
                            } label: {
                                if wall.layoutStyle == style {
                                    Label(style.localizedDisplayName, systemImage: "checkmark")
                                } else {
                                    Label(style.localizedDisplayName, systemImage: style.systemImage)
                                }
                            }
                        }
                    }
                } label: {
                    Label(ScenaLocalized.tubeWallDirector, systemImage: "wand.and.stars")
                }
                .menuIndicator(.hidden)
                .help(ScenaLocalized.tubeWallDirector)
                .accessibilityLabel(ScenaLocalized.tubeWallDirector)
                .opacity(opacity)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                .animation(fadeAnim, value: opacity)
            }
        }
    }

    @ToolbarContentBuilder
    private func cinemaToolbarItems(items: [TheaterToolbarItem], opacity: Double, isInteractive: Bool, fadeAnim: Animation?) -> some ToolbarContent {
        if items.contains(.inspectorToggle) {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    app.toggleInspector()
                } label: {
                    Label(ScenaLocalized.navInspector, systemImage: "sidebar.trailing")
                }
                .help(ScenaLocalized.navInspector)
                .accessibilityLabel(ScenaLocalized.navInspector)
                .opacity(opacity)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                .animation(fadeAnim, value: opacity)
            }
        }
    }

}
