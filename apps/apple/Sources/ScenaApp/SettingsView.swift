import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import StreamingChannelsPlugin
import SwiftUI
import TubeWallPlugin
import WebChannelCore

private struct PluginFeedbackBanner: Equatable {
    let isError: Bool
    let message: String
}

private enum PendingRemovalTarget: Identifiable {
    case channel(DiscoveredWebChannel)
    case plugin(PluginManifest)

    var id: String {
        switch self {
        case .channel(let ch): return "channel:\(ch.id)"
        case .plugin(let manifest): return "plugin:\(manifest.id)"
        }
    }

    var displayName: String {
        switch self {
        case .channel(let ch): return ch.name
        case .plugin(let manifest): return manifest.name
        }
    }
}

public struct SettingsView: View {
    @Bindable var app: AppModel
    @Bindable var updater: SparkleUpdaterController
    @AppStorage("miniPlayerAlwaysOnTop") private var miniPlayerAlwaysOnTop: Bool = ScenaTokens.Defaults.miniPlayerAlwaysOnTop
    @State private var confirmClearHistory = false
    @State private var confirmResetSharedProfile = false
    @State private var channelSearchQuery = ""
    @State private var pluginSearchQuery = ""
    @State private var selectedChannelCategory: WebChannelCategory?
    @State private var pendingRemoval: PendingRemovalTarget?
    @State private var feedbackBanner: PluginFeedbackBanner?

    public init(app: AppModel, updater: SparkleUpdaterController = SparkleUpdaterController()) {
        self.app = app
        self.updater = updater
    }

    public var body: some View {
        let _ = app.languageRevision
        TabView(selection: $app.selectedSettingsTab) {
            generalTab
                .tabItem {
                    Label(ScenaLocalized.settingsGeneral, systemImage: "gearshape")
                }
                .tag(SettingsTab.general)

            playbackTab
                .tabItem {
                    Label(ScenaLocalized.settingsPlayback, systemImage: "play.circle")
                }
                .tag(SettingsTab.playback)

            channelsTab
                .tabItem {
                    Label(ScenaLocalized.settingsChannels, systemImage: "tv")
                }
                .tag(SettingsTab.channels)

            pluginsTab
                .tabItem {
                    Label(ScenaLocalized.settingsPlugins, systemImage: "puzzlepiece.extension")
                }
                .tag(SettingsTab.plugins)

            videoWallTab
                .tabItem {
                    Label(ScenaLocalized.settingsTubeWall, systemImage: "square.grid.3x3.fill")
                }
                .tag(SettingsTab.videoWall)

            ratingsTab
                .tabItem {
                    Label(ScenaLocalized.settingsTabRatings, systemImage: "star.circle")
                }
                .tag(SettingsTab.ratings)
        }
        .frame(
            minWidth: ScenaTokens.Space.settingsMinWidth,
            idealWidth: ScenaTokens.Space.settingsWidth,
            minHeight: ScenaTokens.Space.settingsMinHeight,
            idealHeight: ScenaTokens.Space.settingsIdealHeight,
            maxHeight: ScenaTokens.Space.settingsMaxHeight
        )
        .preferredColorScheme(app.appearanceMode.colorScheme)
    }

    private var abbreviatedSupportPath: String {
        let path = app.pluginManager.appSupportDir.path
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private var generalTab: some View {
        Form {
            Section(ScenaLocalized.settingsAppearance) {
                Picker(
                    ScenaLocalized.settingsAppearance,
                    selection: Binding(
                        get: { app.appearanceMode },
                        set: { app.appearanceMode = $0 }
                    )
                ) {
                    ForEach(ScenaAppearanceMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                Picker(
                    ScenaLocalized.settingsLanguage,
                    selection: Binding(
                        get: { app.uiLanguage },
                        set: { app.uiLanguage = $0 }
                    )
                ) {
                    ForEach(UILanguageOption.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                Text(ScenaLocalized.settingsLanguageRestartHint)
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(.secondary)
            }
            Section(ScenaLocalized.settingsApplication) {
                LabeledContent(ScenaLocalized.settingsName, value: ScenaLocalized.appName)
                LabeledContent(ScenaLocalized.settingsVersion, value: ScenaVersion.number)
                LabeledContent(ScenaLocalized.settingsSupportFolder) {
                    HStack(spacing: ScenaTokens.Space.sm) {
                        Text(abbreviatedSupportPath)
                            .font(.system(size: ScenaTokens.FontSize.caption).monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button(ScenaLocalized.settingsRevealSupportFolder) {
                            NSWorkspace.shared.open(app.pluginManager.appSupportDir)
                        }
                        .controlSize(.small)
                    }
                }
            }
            Section(ScenaLocalized.updatesSectionTitle) {
                Toggle(ScenaLocalized.updatesAutoCheck, isOn: $updater.automaticallyChecksForUpdates)
                    .disabled(!updater.isEnabled)
                Toggle(ScenaLocalized.updatesAutoDownload, isOn: $updater.automaticallyDownloadsUpdates)
                    .disabled(!updater.isEnabled || !updater.automaticallyChecksForUpdates)
                HStack(spacing: ScenaTokens.Space.sm) {
                    Button(ScenaLocalized.updatesCheckForUpdates) {
                        updater.checkForUpdates()
                    }
                    .controlSize(.small)
                    .disabled(!updater.canCheckForUpdates)
                    if let available = updater.availableUpdateVersion {
                        Text(ScenaLocalized.updatesAvailable(available))
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(Color.accentColor)
                    } else if !updater.isEnabled {
                        Text(ScenaLocalized.updatesDisabledInDev)
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            Section(ScenaLocalized.settingsPresenceAndMiniPlayer) {
                Toggle(ScenaLocalized.settingsKeepMiniOnTop, isOn: $miniPlayerAlwaysOnTop)
                Toggle(
                    ScenaLocalized.settingsShowMenuBarIcon,
                    isOn: Binding(
                        get: { app.showMenuBarIcon },
                        set: { app.showMenuBarIcon = $0 }
                    )
                )
                Toggle(
                    isOn: Binding(
                        get: { app.closeToTray },
                        set: { app.closeToTray = $0 }
                    )
                ) {
                    VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                        Text(ScenaLocalized.settingsCloseToTray)
                        Text(ScenaLocalized.settingsCloseToTrayDesc)
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
                    Picker(
                        ScenaLocalized.settingsTrayAnimationStyle,
                        selection: Binding(
                            get: { app.trayAnimationStyle },
                            set: { app.trayAnimationStyle = $0 }
                        )
                    ) {
                        Text(ScenaLocalized.settingsTrayAnimationBuildEcho).tag(TrayAnimationStyle.buildEcho)
                        Text(ScenaLocalized.settingsTrayAnimationDepthShimmer).tag(TrayAnimationStyle.depthShimmer)
                        Text(ScenaLocalized.settingsTrayAnimationOff).tag(TrayAnimationStyle.off)
                    }
                    Text(ScenaLocalized.settingsTrayAnimationStyleDescription)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                }
            }
            Section(ScenaLocalized.settingsWatchHistory) {
                Toggle(
                    ScenaLocalized.settingsPauseHistory,
                    isOn: Binding(
                        get: { app.watchHistoryStore.isHistoryPaused },
                        set: { app.watchHistoryStore.setHistoryPaused($0) }
                    )
                )

                VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
                    HStack {
                        Text(ScenaLocalized.settingsHiddenFolders)
                            .font(.system(size: ScenaTokens.FontSize.footnote, weight: .semibold))
                        Spacer()
                        Button {
                            app.promptAddHiddenFolder()
                        } label: {
                            Label(ScenaLocalized.settingsAddHiddenFolder, systemImage: "plus")
                        }
                        .controlSize(.small)
                    }

                    if app.watchHistoryStore.hiddenFolderPaths.isEmpty {
                        Text(ScenaLocalized.settingsHiddenFoldersEmpty)
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(app.watchHistoryStore.hiddenFolderPaths, id: \.self) { folderPath in
                            HStack(spacing: ScenaTokens.Space.sm) {
                                Image(systemName: "eye.slash")
                                    .font(.system(size: ScenaTokens.FontSize.caption))
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: ScenaTokens.Space.none) {
                                    Text(URL(fileURLWithPath: folderPath).lastPathComponent)
                                        .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium))
                                        .lineLimit(1)
                                    Text(folderPath)
                                        .font(.system(size: ScenaTokens.FontSize.caption).monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Button {
                                    app.watchHistoryStore.removeHiddenFolder(folderPath)
                                    app.libraryPlugin.store.rescan()
                                    app.tubeWallPlugin.controller.refreshSources()
                                } label: {
                                    Label(ScenaLocalized.settingsRemoveHiddenFolder, systemImage: "minus.circle")
                                        .labelStyle(.iconOnly)
                                }
                                .buttonStyle(.borderless)
                                .help(ScenaLocalized.settingsRemoveHiddenFolder)
                                .accessibilityLabel("\(ScenaLocalized.settingsRemoveHiddenFolder) \(URL(fileURLWithPath: folderPath).lastPathComponent)")
                            }
                        }
                    }
                }

                HStack {
                    Button(ScenaLocalized.settingsClearHistory, role: .destructive) {
                        confirmClearHistory = true
                    }
                    .controlSize(.small)
                    .disabled(app.visibleWatchHistoryEntries.isEmpty)
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
        .contentMargins(.bottom, ScenaTokens.Space.lg, for: .scrollContent)
        .alert(ScenaLocalized.settingsClearHistoryConfirmTitle, isPresented: $confirmClearHistory) {
            Button(ScenaLocalized.settingsClearHistoryAction, role: .destructive) {
                WatchHistoryThumbnailCache.shared.clear()
                app.clearAllWatchHistory()
                app.libraryPlugin.store.refreshFromHost()
            }
            Button(ScenaLocalized.openURLCancel, role: .cancel) {}
        } message: {
            Text(ScenaLocalized.settingsClearHistoryConfirmMessage)
        }
    }

    private var playbackTab: some View {
        let mpv = app.session.mpvBackend.availability
        return Form {
            Section(ScenaLocalized.settingsDefaults) {
                Picker(
                    ScenaLocalized.playbackSpeed,
                    selection: Binding(
                        get: { app.defaultPlaybackRate },
                        set: { app.defaultPlaybackRate = $0 }
                    )
                ) {
                    ForEach(PlaybackRatePreset.all, id: \.self) { preset in
                        Text(PlaybackRatePreset.label(for: preset)).tag(preset)
                    }
                }

                Toggle(
                    ScenaLocalized.settingsLoopPlayback,
                    isOn: Binding(
                        get: { app.defaultLoopEnabled },
                        set: { app.defaultLoopEnabled = $0 }
                    )
                )
                Toggle(
                    ScenaLocalized.queueAutoNext,
                    isOn: Binding(
                        get: { app.session.queue.autoNextEnabled },
                        set: { app.setAutoNextEnabled($0) }
                    )
                )
                Toggle(
                    ScenaLocalized.subtitleSecondaryTopAnchored,
                    isOn: Binding(
                        get: { app.secondarySubtitleTopAnchored },
                        set: { app.secondarySubtitleTopAnchored = $0 }
                    )
                )
                Toggle(
                    ScenaLocalized.screenshotIncludeSubtitles,
                    isOn: Binding(
                        get: { app.screenshotIncludeSubtitles },
                        set: { app.screenshotIncludeSubtitles = $0 }
                    )
                )
                Toggle(
                    ScenaLocalized.settingsAutoPauseAudioFocus,
                    isOn: Binding(
                        get: { app.autoPauseAudioFocus },
                        set: { app.autoPauseAudioFocus = $0 }
                    )
                )
                Toggle(
                    ScenaLocalized.settingsAutoPauseOnOutputDisconnect,
                    isOn: Binding(
                        get: { app.autoPauseOnOutputDisconnect },
                        set: { app.autoPauseOnOutputDisconnect = $0 }
                    )
                )
                Toggle(
                    ScenaLocalized.settingsSingleClickPause,
                    isOn: Binding(
                        get: { app.singleClickPause },
                        set: { app.singleClickPause = $0 }
                    )
                )
            }
            Section(ScenaLocalized.audioDSPSection) {
                AudioDSPControlsView(
                    session: app.session,
                    compact: false,
                    outputDeviceManager: app.audioOutputDeviceManager,
                    onSelectOutputDevice: { app.selectAudioOutputDevice(uid: $0) }
                )
            }
            subtitleStudioSection
            Section(ScenaLocalized.settingsBackends) {
                LabeledContent("AVFoundation", value: ScenaLocalized.settingsBackendAVFoundationReady)
                DisclosureGroup(ScenaLocalized.wallAdvanced) {
                    LabeledContent(
                        "libmpv",
                        value: mpv.available
                            ? ScenaLocalized.settingsBackendLibmpvPreview
                            : ScenaLocalized.settingsBackendNotFound
                    )
                    if let path = mpv.loadedPath {
                        LabeledContent(ScenaLocalized.settingsBackendLibmpvPath, value: path)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .contentMargins(.bottom, ScenaTokens.Space.lg, for: .scrollContent)
    }

    private var subtitleStudioSection: some View {
        let appearance = app.subtitleAppearance
        let previewFontSize = CGFloat(appearance.fontSize * 0.56)
        let previewMarginRatio = CGFloat(appearance.verticalMarginPercent / 100.0)
        let previewAlignment: Alignment = appearance.verticalPosition == .top ? .top : .bottom
        let previewTopPad: CGFloat = appearance.verticalPosition == .top
            ? max(ScenaTokens.Space.sm, ScenaTokens.Space.subtitlePreviewHeight * previewMarginRatio)
            : ScenaTokens.Space.none
        let previewBottomPad: CGFloat = appearance.verticalPosition == .top
            ? ScenaTokens.Space.none
            : max(
                ScenaTokens.Space.sm,
                ScenaTokens.Space.subtitlePreviewHeight * (appearance.verticalPosition == .lower ? previewMarginRatio * 0.5 : previewMarginRatio)
            )

        return Section(ScenaLocalized.subtitleSettingsSection) {
            ZStack(alignment: previewAlignment) {
                LinearGradient(
                    colors: [
                        ScenaTokens.Palette.cinemaSubText,
                        ScenaTokens.Palette.cinemaSurface.opacity(ScenaTokens.Opacity.wallScrim),
                        ScenaTokens.Palette.cinemaSurface
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                SubtitleStyledText(
                    text: ScenaLocalized.subtitlePreviewSample,
                    fontSize: max(ScenaTokens.FontSize.footnote, min(ScenaTokens.FontSize.hero, previewFontSize)),
                    appearance: appearance,
                    backdrop: appearance.backdropStyle,
                    compact: false
                )
                .lineLimit(2)
                .minimumScaleFactor(0.55)
                .padding(.horizontal, ScenaTokens.Space.base)
                .padding(.top, previewTopPad)
                .padding(.bottom, previewBottomPad)
            }
            .frame(maxWidth: .infinity)
            .frame(height: ScenaTokens.Space.subtitlePreviewHeight)
            .clipShape(RoundedRectangle(cornerRadius: ScenaTokens.Radius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: ScenaTokens.Radius.md, style: .continuous)
                    .strokeBorder(
                        ScenaTokens.Palette.separator.opacity(ScenaTokens.Opacity.cardStroke),
                        lineWidth: ScenaTokens.Space.strokeHairline
                    )
            )
            .accessibilityLabel(ScenaLocalized.subtitlePreview)

            HStack(spacing: ScenaTokens.Space.xs) {
                Text(ScenaLocalized.subtitleSizePresets)
                    .foregroundStyle(.primary)
                Spacer()
                ForEach(SubtitleSizePreset.allCases) { preset in
                    let isSelected = appearance.matchingSizePreset == preset
                    Button(preset.displayName) {
                        app.subtitleAppearance.fontSize = preset.pointSize
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .tint(isSelected ? Color.accentColor : nil)
                }
            }

            LabeledContent(ScenaLocalized.subtitleSize) {
                HStack(spacing: ScenaTokens.Space.sm) {
                    Slider(
                        value: Binding(
                            get: { app.subtitleAppearance.fontSize },
                            set: { app.subtitleAppearance.fontSize = $0 }
                        ),
                        in: SubtitleAppearance.minFontSize...SubtitleAppearance.maxFontSize,
                        step: 1
                    )
                    Text("\(Int(app.subtitleAppearance.fontSize))pt")
                        .font(.system(size: ScenaTokens.FontSize.footnote).monospacedDigit())
                        .frame(width: ScenaTokens.Space.timeLabelWidth, alignment: .trailing)
                }
            }

            Picker(
                ScenaLocalized.subtitleFontFamily,
                selection: Binding(
                    get: { app.subtitleAppearance.fontFamily },
                    set: { app.subtitleAppearance.fontFamily = $0 }
                )
            ) {
                ForEach(SubtitleFontFamily.allCases) { family in
                    Text(family.displayName).tag(family)
                }
            }

            Picker(
                ScenaLocalized.subtitleFontWeight,
                selection: Binding(
                    get: { app.subtitleAppearance.fontWeight },
                    set: { app.subtitleAppearance.fontWeight = $0 }
                )
            ) {
                ForEach(SubtitleFontWeight.allCases) { weight in
                    Text(weight.displayName).tag(weight)
                }
            }

            Picker(
                ScenaLocalized.subtitleTextColor,
                selection: Binding(
                    get: { app.subtitleAppearance.textColor },
                    set: { app.subtitleAppearance.textColor = $0 }
                )
            ) {
                ForEach(SubtitleTextColor.allCases) { color in
                    Text(color.displayName).tag(color)
                }
            }

            Picker(
                ScenaLocalized.subtitleBackdrop,
                selection: Binding(
                    get: { app.subtitleAppearance.backdropStyle },
                    set: { app.subtitleAppearance.backdropStyle = $0 }
                )
            ) {
                ForEach(SubtitleBackdropStyle.allCases) { style in
                    Text(style.displayName).tag(style)
                }
            }

            Picker(
                ScenaLocalized.subtitleVerticalPosition,
                selection: Binding(
                    get: { app.subtitleAppearance.verticalPosition },
                    set: { app.subtitleAppearance.verticalPosition = $0 }
                )
            ) {
                ForEach(SubtitleVerticalPosition.allCases) { position in
                    Text(position.displayName).tag(position)
                }
            }

            LabeledContent(ScenaLocalized.subtitleVerticalMargin) {
                HStack(spacing: ScenaTokens.Space.sm) {
                    Slider(
                        value: Binding(
                            get: { app.subtitleAppearance.verticalMarginPercent },
                            set: { app.subtitleAppearance.verticalMarginPercent = $0 }
                        ),
                        in: SubtitleAppearance.minVerticalMarginPercent...SubtitleAppearance.maxVerticalMarginPercent,
                        step: 1
                    )
                    Text("\(Int(app.subtitleAppearance.verticalMarginPercent))%")
                        .font(.system(size: ScenaTokens.FontSize.footnote).monospacedDigit())
                        .frame(width: ScenaTokens.Space.timeLabelWidth, alignment: .trailing)
                }
            }

            HStack {
                Spacer()
                Button(ScenaLocalized.subtitleResetStyle) {
                    app.resetSubtitleAppearance()
                }
                .controlSize(.small)
            }
        }
    }

    private var ratingsTab: some View {
        Form {
            LibraryRatingsSettingsSection(app: app, store: app.libraryPlugin.store)
        }
        .formStyle(.grouped)
        .contentMargins(.bottom, ScenaTokens.Space.lg, for: .scrollContent)
    }

    @ViewBuilder
    private var videoWallTab: some View {
        if app.pluginManager.isEnabled(TubeWallPlugin.pluginID) {
            TubeWallSettingsView(controller: app.tubeWallPlugin.controller)
        } else {
            ContentUnavailableView {
                Label(ScenaLocalized.settingsTubeWall, systemImage: "square.grid.3x3")
            } description: {
                Text(ScenaLocalized.settingsEnableVideoWallHint)
            } actions: {
                Button(ScenaLocalized.settingsEnableVideoWall) {
                    app.setPluginEnabled(TubeWallPlugin.pluginID, enabled: true)
                }
                .adaptiveGlassButton(prominent: true)
            }
        }
    }

    private var normalizedChannelQuery: String {
        channelSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var normalizedPluginQuery: String {
        pluginSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func matchesChannelFilter(_ channel: DiscoveredWebChannel) -> Bool {
        let query = normalizedChannelQuery
        guard !query.isEmpty else { return true }
        let descriptor = channel.descriptor
        return channel.name.lowercased().contains(query)
            || channel.id.lowercased().contains(query)
            || channel.summary.lowercased().contains(query)
            || descriptor.homeURL.lowercased().contains(query)
            || (URL(string: descriptor.homeURL)?.host?.lowercased().contains(query) == true)
            || descriptor.allowedHosts.contains(where: { $0.lowercased().contains(query) })
    }

    private func matchesPluginFilter(_ manifest: PluginManifest) -> Bool {
        let query = normalizedPluginQuery
        guard !query.isEmpty else { return true }
        return manifest.name.lowercased().contains(query)
            || manifest.id.lowercased().contains(query)
            || manifest.summary.lowercased().contains(query)
    }

    private var filteredChannels: [DiscoveredWebChannel] {
        app.webChannelsPlugin.catalogStore.orderedChannels.filter { channel in
            if let cat = selectedChannelCategory, channel.descriptor.resolvedCategory != cat {
                return false
            }
            return matchesChannelFilter(channel)
        }
    }

    private func categoryDisplayName(_ category: WebChannelCategory) -> String {
        switch category {
        case .international: return ScenaLocalized.channelsCategoryInternational
        case .cn: return ScenaLocalized.channelsCategoryCN
        case .music: return ScenaLocalized.channelsCategoryMusic
        case .reading: return ScenaLocalized.channelsCategoryReading
        case .custom: return ScenaLocalized.channelsCategoryCustom
        }
    }

    private var filteredCoreManifests: [PluginManifest] {
        app.pluginManager.registeredManifests.filter { matchesPluginFilter($0) }
    }

    private var channelErrorEntries: [(key: String, message: String)] {
        app.webChannelsPlugin.catalogStore.channelErrors
            .sorted { $0.key < $1.key }
            .filter { entry in
                let query = normalizedChannelQuery
                guard !query.isEmpty else { return true }
                return entry.key.lowercased().contains(query) || entry.value.lowercased().contains(query)
            }
            .map { (key: $0.key, message: $0.value) }
    }

    private var discoveryErrorEntries: [(key: String, message: String)] {
        app.pluginManager.pluginErrors
            .filter { $0.key.hasPrefix("external.") }
            .sorted { $0.key < $1.key }
            .filter { entry in
                let query = normalizedPluginQuery
                guard !query.isEmpty else { return true }
                return entry.key.lowercased().contains(query) || entry.value.lowercased().contains(query)
            }
            .map { (key: $0.key, message: $0.value) }
    }

    private var channelsTab: some View {
        let channels = filteredChannels
        let channelErrors = channelErrorEntries
        let masterEnabled = app.isWebChannelsMasterEnabled

        return VStack(spacing: ScenaTokens.Space.none) {
            channelsHeader

            Form {
                Section {
                    Toggle(
                        isOn: Binding(
                            get: { app.isWebChannelsMasterEnabled },
                            set: { app.setPluginEnabled(WebChannelsPlugin.pluginID, enabled: $0) }
                        )
                    ) {
                        VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                            Text(ScenaLocalized.settingsWebChannelsMasterToggle)
                            Text(ScenaLocalized.settingsWebChannelsMasterDescription)
                                .font(.system(size: ScenaTokens.FontSize.caption))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if !masterEnabled {
                        Label(ScenaLocalized.settingsWebChannelsDisabledBanner, systemImage: "pause.circle")
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Toggle(
                        ScenaLocalized.settingsPreferDarkThemeOnWebChannels,
                        isOn: Binding(
                            get: { app.preferDarkThemeOnWebChannels },
                            set: { app.preferDarkThemeOnWebChannels = $0 }
                        )
                    )
                    if app.hasLegacyChannelProfiles {
                        Label(ScenaLocalized.settingsLegacyProfilesNotice, systemImage: "info.circle")
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Spacer()
                        Button(ScenaLocalized.settingsResetSharedProfile, role: .destructive) {
                            confirmResetSharedProfile = true
                        }
                        .controlSize(.small)
                    }
                }

                if !channels.isEmpty {
                    let channelIDs = channels.map(\.id)
                    Section("\(ScenaLocalized.pluginsSectionChannels) (\(channels.count))") {
                        ForEach(Array(channels.enumerated()), id: \.element.id) { idx, channel in
                            let isOn = Binding(
                                get: { app.webChannelsPlugin.catalogStore.isChannelEnabled(channel.id) },
                                set: { app.setChannelEnabled(channel.id, enabled: $0) }
                            )
                            let descriptor = channel.descriptor
                            let isPinned = app.webChannelsPlugin.catalogStore.isChannelPinned(channel.id)
                            let isSecretBinding = Binding(
                                get: { app.isChannelSecret(channel.id) },
                                set: { nextValue in
                                    if !app.setChannelSecret(nextValue, for: channel.id) {
                                        feedbackBanner = PluginFeedbackBanner(
                                            isError: true,
                                            message: ScenaLocalized.settingsSecretSaveFailed(channel.name)
                                        )
                                    }
                                }
                            )
                            let channelSymbol = ChannelSymbolLoader.shared.symbol(
                                forChannelID: descriptor.id,
                                homeURL: descriptor.homeURL,
                                pluginDirectoryURL: channel.directoryURL
                            )
                            ChannelRowView(
                                channel: channel,
                                categoryLabel: categoryDisplayName(descriptor.resolvedCategory),
                                channelSymbol: channelSymbol,
                                isRemovable: app.webChannelsPlugin.catalogStore.isRemovableChannel(channel.id),
                                isPinned: isPinned,
                                isSecret: isSecretBinding,
                                canMoveUp: idx > 0,
                                canMoveDown: idx < channels.count - 1,
                                isEnabled: isOn,
                                onTogglePin: { app.webChannelsPlugin.catalogStore.togglePinChannel(channel.id) },
                                onMoveUp: { app.webChannelsPlugin.catalogStore.moveChannel(id: channel.id, offset: -1) },
                                onMoveDown: { app.webChannelsPlugin.catalogStore.moveChannel(id: channel.id, offset: 1) },
                                onConfigure: { app.configuringWebChannelDescriptor = descriptor },
                                onRemove: { pendingRemoval = .channel(channel) }
                            )
                            .disabled(!masterEnabled)
                            .opacity(masterEnabled ? ScenaTokens.Opacity.chromeVisible : ScenaTokens.Opacity.wallScrim)
                            .onAppear {
                                ChannelSymbolLoader.shared.ensureExternalSymbolLoaded(for: channel.directoryURL)
                            }
                        }
                        .onMove { source, destination in
                            app.webChannelsPlugin.catalogStore.reorderChannels(from: source, to: destination, within: channelIDs)
                        }
                    }
                }

                if channels.isEmpty && channelErrors.isEmpty {
                    Section {
                        Text(ScenaLocalized.pluginsNoMatches)
                            .font(.system(size: ScenaTokens.FontSize.footnote))
                            .foregroundStyle(.secondary)
                    }
                }

                if !channelErrors.isEmpty {
                    Section(ScenaLocalized.pluginsDiscoveryErrors) {
                        ForEach(channelErrors, id: \.key) { entry in
                            VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                                Text(entry.key)
                                    .font(.system(size: ScenaTokens.FontSize.footnote, weight: .semibold).monospaced())
                                Label(entry.message, systemImage: "exclamationmark.triangle.fill")
                                    .font(.system(size: ScenaTokens.FontSize.caption))
                                    .foregroundStyle(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, ScenaTokens.Space.xs)
                        }
                    }
                }

                Section {
                    Text(ScenaLocalized.settingsChannelsFooter(abbreviatedSupportPath))
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .formStyle(.grouped)
            .contentMargins(.bottom, ScenaTokens.Space.lg, for: .scrollContent)
        }
        .background {
            Color.clear
                .sheet(isPresented: $app.isAddWebChannelSheetPresented) {
                    AddWebChannelSheet(app: app) { added in
                        feedbackBanner = PluginFeedbackBanner(isError: false, message: ScenaLocalized.settingsAddedChannel(added.name))
                    }
                    .preferredColorScheme(app.appearanceMode.colorScheme)
                }
        }
        .background {
            Color.clear
                .sheet(item: $app.configuringWebChannelDescriptor) { descriptor in
                    ChannelConfigurationSheet(descriptor: descriptor, pool: app.webChannelPool)
                        .preferredColorScheme(app.appearanceMode.colorScheme)
                }
        }
        .background {
            Color.clear
                .confirmationDialog(
                    ScenaLocalized.pluginsRemoveConfirmTitle,
                    isPresented: Binding(
                        get: { pendingRemoval != nil },
                        set: { if !$0 { pendingRemoval = nil } }
                    ),
                    titleVisibility: .visible,
                    presenting: pendingRemoval
                ) { target in
                    Button(ScenaLocalized.pluginsRemoveConfirmAction, role: .destructive) {
                        performRemoval(target)
                    }
                    Button(ScenaLocalized.openURLCancel, role: .cancel) {}
                } message: { target in
                    Text(ScenaLocalized.settingsRemovePluginMessage(target.displayName, abbreviatedSupportPath))
                }
        }
        .background {
            Color.clear
                .confirmationDialog(
                    ScenaLocalized.settingsResetSharedProfileConfirmTitle,
                    isPresented: $confirmResetSharedProfile,
                    titleVisibility: .visible
                ) {
                    Button(ScenaLocalized.settingsResetSharedProfileAction, role: .destructive) {
                        Task { @MainActor in
                            await app.resetSharedDefaultProfile()
                            feedbackBanner = PluginFeedbackBanner(
                                isError: false,
                                message: ScenaLocalized.settingsResetSharedProfileDone
                            )
                        }
                    }
                    Button(ScenaLocalized.openURLCancel, role: .cancel) {}
                } message: {
                    Text(ScenaLocalized.settingsResetSharedProfileConfirmMessage)
                }
        }
        .task {
            await app.refreshLegacyChannelProfilesFlag()
        }
    }

    private var pluginsTab: some View {
        let corePlugins = filteredCoreManifests
        let discoveryErrors = discoveryErrorEntries

        return VStack(spacing: ScenaTokens.Space.none) {
            pluginsHeader

            Form {
                if !corePlugins.isEmpty {
                    Section("\(ScenaLocalized.pluginsSectionCore) (\(corePlugins.count))") {
                        ForEach(corePlugins) { manifest in
                            let isOn = Binding(
                                get: { app.pluginManager.isEnabled(manifest.id) },
                                set: { app.setPluginEnabled(manifest.id, enabled: $0) }
                            )
                            PluginRowView(
                                manifest: manifest,
                                channelDescriptor: nil,
                                isRemovable: app.pluginManager.isRemovableExternalPlugin(manifest.id),
                                isEnabled: isOn,
                                errorMessage: app.pluginManager.pluginErrors[manifest.id],
                                onConfigure: nil,
                                onRemove: { pendingRemoval = .plugin(manifest) }
                            )
                        }
                    }
                }

                if corePlugins.isEmpty && discoveryErrors.isEmpty {
                    Section {
                        Text(ScenaLocalized.pluginsNoMatches)
                            .font(.system(size: ScenaTokens.FontSize.footnote))
                            .foregroundStyle(.secondary)
                    }
                }

                if !discoveryErrors.isEmpty {
                    Section(ScenaLocalized.pluginsDiscoveryErrors) {
                        ForEach(discoveryErrors, id: \.key) { entry in
                            VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                                Text(entry.key)
                                    .font(.system(size: ScenaTokens.FontSize.footnote, weight: .semibold).monospaced())
                                Label(entry.message, systemImage: "exclamationmark.triangle.fill")
                                    .font(.system(size: ScenaTokens.FontSize.caption))
                                    .foregroundStyle(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, ScenaTokens.Space.xs)
                        }
                    }
                }

                Section {
                    Text(ScenaLocalized.settingsPluginsFooter(abbreviatedSupportPath))
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .formStyle(.grouped)
            .contentMargins(.bottom, ScenaTokens.Space.lg, for: .scrollContent)
        }
        .confirmationDialog(
            ScenaLocalized.pluginsRemoveConfirmTitle,
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingRemoval
        ) { target in
            Button(ScenaLocalized.pluginsRemoveConfirmAction, role: .destructive) {
                performRemoval(target)
            }
            Button(ScenaLocalized.openURLCancel, role: .cancel) {}
        } message: { target in
            Text(ScenaLocalized.settingsRemovePluginMessage(target.displayName, abbreviatedSupportPath))
        }
    }

    private var channelsHeader: some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.sm) {
            HStack(spacing: ScenaTokens.Space.sm) {
                Menu {
                    Section {
                        Button {
                            app.isAddWebChannelSheetPresented = true
                        } label: {
                            Label(ScenaLocalized.pluginsAddChannel, systemImage: "plus.square")
                        }

                        Button {
                            handleImportChannel()
                        } label: {
                            Label(ScenaLocalized.pluginsImport, systemImage: "square.and.arrow.down")
                        }
                    }

                    Section {
                        Button {
                            app.webChannelsPlugin.revealChannelsFolder()
                        } label: {
                            Label(ScenaLocalized.actionRevealPlugins, systemImage: "folder")
                        }
                    }
                } label: {
                    Label(ScenaLocalized.pluginsAddOrImport, systemImage: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(ScenaLocalized.pluginsAddChannel)
                .accessibilityLabel(ScenaLocalized.pluginsAddOrImport)

                Button {
                    app.reloadWebChannels()
                    feedbackBanner = PluginFeedbackBanner(isError: false, message: ScenaLocalized.settingsReloadedChannelsFromDisk)
                } label: {
                    Label(ScenaLocalized.pluginsReload, systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(ScenaLocalized.pluginsReload)
                .accessibilityLabel(ScenaLocalized.pluginsReload)

                HStack(spacing: ScenaTokens.Space.xs) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: ScenaTokens.FontSize.footnote))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    TextField(ScenaLocalized.pluginsSearchPlaceholder, text: $channelSearchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: ScenaTokens.FontSize.body))
                        .accessibilityLabel(ScenaLocalized.pluginsSearchPlaceholder)

                    if !channelSearchQuery.isEmpty {
                        Button {
                            channelSearchQuery = ""
                        } label: {
                            Label(ScenaLocalized.pluginsClearSearch, systemImage: "xmark.circle.fill")
                                .labelStyle(.iconOnly)
                                .font(.system(size: ScenaTokens.FontSize.footnote))
                                .foregroundStyle(.secondary)
                                .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .help(ScenaLocalized.pluginsClearSearch)
                        .accessibilityLabel(ScenaLocalized.pluginsClearSearch)
                    }
                }
                .padding(.horizontal, ScenaTokens.Space.sm)
                .frame(height: ScenaTokens.Space.controlSm)
                .background(
                    Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                    in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.sm)
                )

                Picker(ScenaLocalized.pluginsCategory, selection: $selectedChannelCategory) {
                    Text(ScenaLocalized.channelsCategoryAll).tag(WebChannelCategory?.none)
                    ForEach(WebChannelCategory.allCases) { category in
                        Text(categoryDisplayName(category)).tag(WebChannelCategory?.some(category))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel(ScenaLocalized.pluginsCategory)
            }

            feedbackBannerView
        }
        .padding(.horizontal, ScenaTokens.Space.lg)
        .padding(.vertical, ScenaTokens.Space.md)
    }

    private var pluginsHeader: some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.sm) {
            HStack(spacing: ScenaTokens.Space.sm) {
                Menu {
                    Section {
                        Button {
                            handleImportPlugin()
                        } label: {
                            Label(ScenaLocalized.pluginsImport, systemImage: "square.and.arrow.down")
                        }
                    }

                    Section {
                        Button {
                            app.pluginManager.revealPluginsFolder()
                        } label: {
                            Label(ScenaLocalized.actionRevealPlugins, systemImage: "folder")
                        }
                    }
                } label: {
                    Label(ScenaLocalized.pluginsImport, systemImage: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(ScenaLocalized.pluginsImport)
                .accessibilityLabel(ScenaLocalized.pluginsImport)

                Button {
                    app.reloadExternalPlugins()
                    feedbackBanner = PluginFeedbackBanner(isError: false, message: ScenaLocalized.settingsReloadedPluginsFromDisk)
                } label: {
                    Label(ScenaLocalized.pluginsReload, systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(ScenaLocalized.pluginsReload)
                .accessibilityLabel(ScenaLocalized.pluginsReload)

                HStack(spacing: ScenaTokens.Space.xs) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: ScenaTokens.FontSize.footnote))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    TextField(ScenaLocalized.pluginsSearchPlaceholder, text: $pluginSearchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: ScenaTokens.FontSize.body))
                        .accessibilityLabel(ScenaLocalized.pluginsSearchPlaceholder)

                    if !pluginSearchQuery.isEmpty {
                        Button {
                            pluginSearchQuery = ""
                        } label: {
                            Label(ScenaLocalized.pluginsClearSearch, systemImage: "xmark.circle.fill")
                                .labelStyle(.iconOnly)
                                .font(.system(size: ScenaTokens.FontSize.footnote))
                                .foregroundStyle(.secondary)
                                .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .help(ScenaLocalized.pluginsClearSearch)
                        .accessibilityLabel(ScenaLocalized.pluginsClearSearch)
                    }
                }
                .padding(.horizontal, ScenaTokens.Space.sm)
                .frame(height: ScenaTokens.Space.controlSm)
                .background(
                    Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                    in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.sm)
                )
            }

            feedbackBannerView
        }
        .padding(.horizontal, ScenaTokens.Space.lg)
        .padding(.vertical, ScenaTokens.Space.md)
    }

    @ViewBuilder
    private var feedbackBannerView: some View {
        if let banner = feedbackBanner {
            HStack(spacing: ScenaTokens.Space.sm) {
                Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.system(size: ScenaTokens.FontSize.footnote))
                    .foregroundStyle(banner.isError ? Color.red : Color.green)
                    .accessibilityHidden(true)

                Text(banner.message)
                    .font(.system(size: ScenaTokens.FontSize.footnote))
                    .foregroundStyle(banner.isError ? Color.red : Color.primary)
                    .lineLimit(2)

                Spacer()

                Button {
                    feedbackBanner = nil
                } label: {
                    Label(ScenaLocalized.pluginsDismissBanner, systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(ScenaLocalized.pluginsDismissBanner)
                .accessibilityLabel(ScenaLocalized.pluginsDismissBanner)
            }
            .padding(.horizontal, ScenaTokens.Space.sm)
            .padding(.vertical, ScenaTokens.Space.xs)
            .background(
                (banner.isError ? Color.red : Color.accentColor).opacity(ScenaTokens.Opacity.subtleFill),
                in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.sm)
            )
        }
    }

    private func handleImportChannel() {
        app.promptImportChannel { result in
            switch result {
            case .success(let channel):
                feedbackBanner = PluginFeedbackBanner(isError: false, message: ScenaLocalized.settingsImportedItem(channel.name))
            case .failure(let error):
                feedbackBanner = PluginFeedbackBanner(isError: true, message: error.localizedDescription)
            }
        }
    }

    private func handleImportPlugin() {
        app.promptImportChannelOrPlugin { result in
            switch result {
            case .success(let outcome):
                if outcome.redirectedToChannels {
                    feedbackBanner = PluginFeedbackBanner(
                        isError: false,
                        message: ScenaLocalized.settingsImportedChannelRedirect(outcome.name)
                    )
                } else {
                    feedbackBanner = PluginFeedbackBanner(isError: false, message: ScenaLocalized.settingsImportedItem(outcome.name))
                }
            case .failure(let error):
                feedbackBanner = PluginFeedbackBanner(isError: true, message: error.localizedDescription)
            }
        }
    }

    private func performRemoval(_ target: PendingRemovalTarget) {
        do {
            switch target {
            case .channel(let ch):
                try app.removeWebChannel(id: ch.id)
                feedbackBanner = PluginFeedbackBanner(isError: false, message: ScenaLocalized.settingsRemovedItem(ch.name))
            case .plugin(let manifest):
                try app.removeExternalPlugin(id: manifest.id)
                feedbackBanner = PluginFeedbackBanner(isError: false, message: ScenaLocalized.settingsRemovedItem(manifest.name))
            }
        } catch {
            feedbackBanner = PluginFeedbackBanner(isError: true, message: error.localizedDescription)
        }
    }
}

private struct ChannelRowView: View {
    let channel: DiscoveredWebChannel
    let categoryLabel: String
    var channelSymbol: ChannelSVGDocument? = nil
    let isRemovable: Bool
    let isPinned: Bool
    let isSecret: Binding<Bool>
    let canMoveUp: Bool
    let canMoveDown: Bool
    @Binding var isEnabled: Bool
    let onTogglePin: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onConfigure: () -> Void
    let onRemove: () -> Void

    private var badgeTitle: String {
        channel.isBuiltIn
            ? ScenaLocalized.pluginsBadgeBuiltIn
            : ScenaLocalized.pluginsBadgeExternal
    }

    private var channelHost: String {
        URL(string: channel.descriptor.homeURL)?.host ?? channel.descriptor.homeURL
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
            HStack(alignment: .center, spacing: ScenaTokens.Space.md) {
                ChannelIconBadge.settings(
                    symbol: channelSymbol,
                    systemImage: channel.descriptor.systemImage
                )
                .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                    HStack(spacing: ScenaTokens.Space.sm) {
                        Text(channel.name)
                            .font(.system(size: ScenaTokens.FontSize.headline, weight: .semibold))
                        if isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: ScenaTokens.FontSize.caption))
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(ScenaLocalized.channelsPinnedSection)
                        }
                        Text("v\(channel.version)")
                            .font(.system(size: ScenaTokens.FontSize.caption).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(badgeTitle)
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                            .foregroundStyle(channel.isBuiltIn ? Color.secondary : Color.accentColor)
                            .padding(.horizontal, ScenaTokens.Space.badgePadH)
                            .padding(.vertical, ScenaTokens.Space.badgePadV)
                            .background(
                                (channel.isBuiltIn ? Color.primary : Color.accentColor)
                                    .opacity(ScenaTokens.Opacity.subtleFill),
                                in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.xs)
                            )
                    }

                    Text("\(channelHost) · \(categoryLabel)")
                        .font(.system(size: ScenaTokens.FontSize.footnote))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                HStack(spacing: ScenaTokens.Space.sm) {
                    Toggle(ScenaLocalized.settingsSecretPlugin, isOn: isSecret)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .accessibilityLabel("\(ScenaLocalized.settingsSecretPlugin) \(channel.name)")
                    Button(ScenaLocalized.pluginsConfigureShort, action: onConfigure)
                        .controlSize(.small)
                        .help(ScenaLocalized.pluginsConfigure)
                        .accessibilityLabel("\(ScenaLocalized.pluginsConfigure) \(channel.name)")
                    Toggle(channel.name, isOn: $isEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }
        }
        .padding(.vertical, ScenaTokens.Space.xs)
        .contextMenu {
            Section {
                Button(action: onTogglePin) {
                    Label(
                        isPinned ? ScenaLocalized.channelsUnpin : ScenaLocalized.channelsPin,
                        systemImage: isPinned ? "pin.slash" : "pin"
                    )
                }
                Button(action: onMoveUp) {
                    Label(ScenaLocalized.channelsMoveUp, systemImage: "arrow.up")
                }
                .disabled(!canMoveUp)
                Button(action: onMoveDown) {
                    Label(ScenaLocalized.channelsMoveDown, systemImage: "arrow.down")
                }
                .disabled(!canMoveDown)
            }
            Section {
                Button(action: onConfigure) {
                    Label(ScenaLocalized.pluginsConfigure, systemImage: "slider.horizontal.3")
                }
            }
            if isRemovable {
                Section {
                    Button(role: .destructive, action: onRemove) {
                        Label(ScenaLocalized.pluginsRemove, systemImage: "trash")
                    }
                }
            }
        }
    }
}

private struct ChannelConfigurationSheet: View {
    let descriptor: WebChannelDescriptor
    @Bindable var pool: WebChannelSessionPool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: ScenaTokens.Space.none) {
            HStack(spacing: ScenaTokens.Space.sm) {
                let sheetSymbol = ChannelSymbolLoader.shared.symbol(
                    forChannelID: descriptor.id,
                    homeURL: descriptor.homeURL
                )
                ChannelIconBadge.settings(
                    symbol: sheetSymbol,
                    systemImage: descriptor.systemImage
                )
                .foregroundStyle(Color.accentColor)
                Text(descriptor.name)
                    .font(.system(size: ScenaTokens.FontSize.headline, weight: .semibold))
                Spacer()
                Button(ScenaLocalized.pluginsDone) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, ScenaTokens.Space.lg)
            .padding(.vertical, ScenaTokens.Space.md)

            WebChannelSettingsView(descriptor: descriptor, pool: pool)
        }
        .frame(
            minWidth: ScenaTokens.Space.channelSettingsSheetWidth,
            idealWidth: ScenaTokens.Space.channelSettingsSheetWidth,
            minHeight: ScenaTokens.Space.channelSettingsSheetHeight,
            idealHeight: ScenaTokens.Space.channelSettingsSheetHeight
        )
    }
}

private struct PluginRowView: View {
    let manifest: PluginManifest
    let channelDescriptor: WebChannelDescriptor?
    var categoryLabel: String? = nil
    var channelSymbol: ChannelSVGDocument? = nil
    let isRemovable: Bool
    var isPinned: Bool = false
    var isSecret: Binding<Bool>? = nil
    var canMoveUp: Bool = false
    var canMoveDown: Bool = false
    @Binding var isEnabled: Bool
    let errorMessage: String?
    var onTogglePin: (() -> Void)? = nil
    var onMoveUp: (() -> Void)? = nil
    var onMoveDown: (() -> Void)? = nil
    let onConfigure: (() -> Void)?
    let onRemove: () -> Void

    private var rowSymbol: String {
        channelDescriptor?.systemImage
            ?? manifest.capabilities.first?.systemImage
            ?? "puzzlepiece.extension"
    }

    private var badgeTitle: String {
        manifest.kind == .inProcess
            ? ScenaLocalized.pluginsBadgeBuiltIn
            : ScenaLocalized.pluginsBadgeExternal
    }

    private var channelHost: String? {
        guard let channelDescriptor else { return nil }
        return URL(string: channelDescriptor.homeURL)?.host
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
            HStack(alignment: .center, spacing: ScenaTokens.Space.md) {
                ChannelIconBadge.settings(
                    symbol: channelSymbol,
                    systemImage: rowSymbol
                )
                .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                    HStack(spacing: ScenaTokens.Space.sm) {
                        Text(manifest.name)
                            .font(.system(size: ScenaTokens.FontSize.headline, weight: .semibold))
                        if isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: ScenaTokens.FontSize.caption))
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(ScenaLocalized.channelsPinnedSection)
                        }
                        Text("v\(manifest.version)")
                            .font(.system(size: ScenaTokens.FontSize.caption).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(badgeTitle)
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                            .foregroundStyle(manifest.kind == .inProcess ? Color.secondary : Color.accentColor)
                            .padding(.horizontal, ScenaTokens.Space.badgePadH)
                            .padding(.vertical, ScenaTokens.Space.badgePadV)
                            .background(
                                (manifest.kind == .inProcess ? Color.primary : Color.accentColor)
                                    .opacity(ScenaTokens.Opacity.subtleFill),
                                in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.xs)
                            )
                    }

                    if let channelHost {
                        Text(categoryLabel.map { "\(channelHost) · \($0)" } ?? channelHost)
                            .font(.system(size: ScenaTokens.FontSize.footnote))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(manifest.summary)
                            .font(.system(size: ScenaTokens.FontSize.footnote))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer()

                HStack(spacing: ScenaTokens.Space.sm) {
                    if let isSecret {
                        Toggle(ScenaLocalized.settingsSecretPlugin, isOn: isSecret)
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                            .accessibilityLabel("\(ScenaLocalized.settingsSecretPlugin) \(manifest.name)")
                    }
                    if let onConfigure {
                        Button(ScenaLocalized.pluginsConfigureShort, action: onConfigure)
                            .controlSize(.small)
                            .help(ScenaLocalized.pluginsConfigure)
                            .accessibilityLabel("\(ScenaLocalized.pluginsConfigure) \(manifest.name)")
                    }

                    Toggle(manifest.name, isOn: $isEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }

            if channelDescriptor == nil {
                HStack(spacing: ScenaTokens.Space.xs) {
                    ForEach(manifest.capabilities) { capability in
                        Label(capability.displayName, systemImage: capability.systemImage)
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, ScenaTokens.Space.badgePadH)
                            .padding(.vertical, ScenaTokens.Space.badgePadV)
                            .background(
                                Color.accentColor.opacity(ScenaTokens.Opacity.badgeFill),
                                in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.xs)
                            )
                    }
                }
                .padding(.leading, ScenaTokens.Space.settingsRowContentIndent)
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(.red)
                    .padding(.leading, ScenaTokens.Space.settingsRowContentIndent)
            }
        }
        .padding(.vertical, ScenaTokens.Space.xs)
        .contextMenu {
            Section {
                if let onTogglePin {
                    Button(action: onTogglePin) {
                        Label(
                            isPinned ? ScenaLocalized.channelsUnpin : ScenaLocalized.channelsPin,
                            systemImage: isPinned ? "pin.slash" : "pin"
                        )
                    }
                }
                if let onMoveUp {
                    Button(action: onMoveUp) {
                        Label(ScenaLocalized.channelsMoveUp, systemImage: "arrow.up")
                    }
                    .disabled(!canMoveUp)
                }
                if let onMoveDown {
                    Button(action: onMoveDown) {
                        Label(ScenaLocalized.channelsMoveDown, systemImage: "arrow.down")
                    }
                    .disabled(!canMoveDown)
                }
            }
            if let onConfigure {
                Section {
                    Button(action: onConfigure) {
                        Label(ScenaLocalized.pluginsConfigure, systemImage: "slider.horizontal.3")
                    }
                }
            }
            if isRemovable {
                Section {
                    Button(role: .destructive, action: onRemove) {
                        Label(ScenaLocalized.pluginsRemove, systemImage: "trash")
                    }
                }
            }
        }
    }
}
