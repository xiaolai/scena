import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import StreamingChannelsPlugin
import SwiftUI
import TubeWallPlugin
import WebChannelCore

extension SettingsView {
    private var normalizedPluginQuery: String {
        pluginSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }


    private func matchesPluginFilter(_ manifest: PluginManifest) -> Bool {
        let query = normalizedPluginQuery
        guard !query.isEmpty else { return true }
        return manifest.name.lowercased().contains(query)
            || manifest.id.lowercased().contains(query)
            || manifest.summary.lowercased().contains(query)
    }


    private var filteredCoreManifests: [PluginManifest] {
        app.pluginManager.registeredManifests.filter { matchesPluginFilter($0) }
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


    var pluginsTab: some View {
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

    var badgeTitle: String {
        manifest.kind == .inProcess
            ? ScenaLocalized.pluginsBadgeBuiltIn
            : ScenaLocalized.pluginsBadgeExternal
    }

    var channelHost: String? {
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
