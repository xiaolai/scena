import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import StreamingChannelsPlugin
import SwiftUI
import TubeWallPlugin
import WebChannelCore

extension SettingsView {
    private var normalizedChannelQuery: String {
        channelSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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


    var channelsTab: some View {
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
                    Toggle(
                        isOn: Binding(
                            get: { app.allowBackgroundVideoAudio },
                            set: { app.allowBackgroundVideoAudio = $0 }
                        )
                    ) {
                        VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                            Text(ScenaLocalized.settingsWebChannelBackgroundAudio)
                            Text(ScenaLocalized.settingsWebChannelBackgroundAudioDesc)
                                .font(.system(size: ScenaTokens.FontSize.caption))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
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

    var badgeTitle: String {
        channel.isBuiltIn
            ? ScenaLocalized.pluginsBadgeBuiltIn
            : ScenaLocalized.pluginsBadgeExternal
    }

    var channelHost: String {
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

