import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import StreamingChannelsPlugin
import SwiftUI
import TubeWallPlugin
import WebChannelCore

struct PluginFeedbackBanner: Equatable {
    let isError: Bool
    let message: String
}

enum PendingRemovalTarget: Identifiable {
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
    @State var confirmResetSharedProfile = false
    @State var channelSearchQuery = ""
    @State var pluginSearchQuery = ""
    @State var selectedChannelCategory: WebChannelCategory?
    @State var pendingRemoval: PendingRemovalTarget?
    @State var feedbackBanner: PluginFeedbackBanner?
    @State private var toolStatuses: [CompanionToolStatus] = []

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

    var abbreviatedSupportPath: String {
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
            Section(ScenaLocalized.settingsWindowAspectFit) {
                VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
                    Picker(
                        ScenaLocalized.settingsWindowAspectFit,
                        selection: Binding(
                            get: { app.windowAspectFitMode },
                            set: { app.windowAspectFitMode = $0 }
                        )
                    ) {
                        ForEach(WindowAspectFitMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    Text(ScenaLocalized.settingsWindowAspectFitDesc)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Toggle(
                    ScenaLocalized.settingsRestoreWindowOnLeaveVideo,
                    isOn: Binding(
                        get: { app.restoreWindowOnLeaveVideo },
                        set: { app.restoreWindowOnLeaveVideo = $0 }
                    )
                )

                Toggle(
                    isOn: Binding(
                        get: { app.autoCropBlackBars },
                        set: { app.autoCropBlackBars = $0 }
                    )
                ) {
                    VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                        Text(ScenaLocalized.settingsAutoCropBlackBars)
                        Text(ScenaLocalized.settingsAutoCropBlackBarsDesc)
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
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
            Section(ScenaLocalized.settingsToolsHealthTitle) {
                ForEach(toolStatuses) { status in
                    LabeledContent(toolDisplayName(for: status.id)) {
                        Text(status.available ? (status.version.map { "\(ScenaLocalized.settingsToolsHealthAvailable) (\($0))" } ?? ScenaLocalized.settingsToolsHealthAvailable) : ScenaLocalized.settingsToolsHealthMissing)
                            .foregroundStyle(status.available ? Color.secondary : Color.orange)
                    }
                }
                HStack {
                    Spacer()
                    Button(ScenaLocalized.settingsToolsHealthRefresh) {
                        toolStatuses = CompanionToolsHealth.probeAll(supportDirectory: app.pluginManager.appSupportDir)
                    }
                    .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
        .contentMargins(.bottom, ScenaTokens.Space.lg, for: .scrollContent)
        .onAppear {
            if toolStatuses.isEmpty {
                toolStatuses = CompanionToolsHealth.probeAll(supportDirectory: app.pluginManager.appSupportDir)
            }
        }
    }

    private func toolDisplayName(for id: String) -> String {
        switch id {
        case "libmpv": return ScenaLocalized.settingsToolsHealthLibmpv
        case "ffmpeg": return ScenaLocalized.settingsToolsHealthFfmpeg
        case "yt-dlp": return ScenaLocalized.settingsToolsHealthYtDlp
        case "imdb": return ScenaLocalized.settingsToolsHealthImdb
        default: return id
        }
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


    @ViewBuilder
    var feedbackBannerView: some View {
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

    func handleImportChannel() {
        app.promptImportChannel { result in
            switch result {
            case .success(let channel):
                feedbackBanner = PluginFeedbackBanner(isError: false, message: ScenaLocalized.settingsImportedItem(channel.name))
            case .failure(let error):
                feedbackBanner = PluginFeedbackBanner(isError: true, message: error.localizedDescription)
            }
        }
    }

    func handleImportPlugin() {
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

    func performRemoval(_ target: PendingRemovalTarget) {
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

