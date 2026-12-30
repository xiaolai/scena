import SwiftUI
import ScenaDesignSystem
import WebChannelCore

public struct WebChannelSettingsView: View {
    public let descriptor: WebChannelDescriptor
    @Bindable public var pool: WebChannelSessionPool

    @State private var userAgentDraft: String = ""
    @State private var showClearConfirmation = false
    @State private var profileSaveError: String?

    public init(descriptor: WebChannelDescriptor, pool: WebChannelSessionPool) {
        self.descriptor = descriptor
        self.pool = pool
    }

    private var profileLabel: String {
        let storeID = pool.effectiveDataStoreID(for: descriptor)
        if storeID == WebChannelDescriptor.sharedDefaultDataStoreID {
            return ScenaLocalized.webChannelProfileSharedDefault
        }
        if storeID == WebChannelDescriptor.sharedSecretDataStoreID {
            return ScenaLocalized.webChannelProfileSharedSecret
        }
        return ScenaLocalized.webChannelProfilePerChannel
    }

    public var body: some View {
        let sessionState = pool.state(for: descriptor)
        let effectiveID = pool.effectiveDataStoreID(for: descriptor)
        let isShared = pool.isUsingSharedStore(for: descriptor)
        let isSecret = pool.isChannelSecretProvider(descriptor.id) || pool.preferencesStore.isSecret(for: descriptor.id)
        Form {
            if descriptor.id == WebChannelCatalog.netflixID {
                Section {
                    Toggle(isOn: $pool.netflixPosterRatingsEnabled) {
                        VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                            Text(ScenaLocalized.netflixPosterRatings)
                            Text(isSecret ? ScenaLocalized.netflixPosterRatingsSecretHint : ScenaLocalized.netflixPosterRatingsHint)
                                .font(.system(size: ScenaTokens.FontSize.caption))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .disabled(isSecret)
                    .accessibilityIdentifier("netflixPosterRatings")
                } footer: {
                    if pool.netflixPosterRatingsEnabled && !isSecret {
                        Text(ScenaLocalized.netflixPosterInteractionHint)
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section(ScenaLocalized.webChannelChannelSection) {
                LabeledContent(ScenaLocalized.webChannelService, value: descriptor.name)
                LabeledContent(
                    ScenaLocalized.webChannelHomeURL,
                    value: descriptor.effectiveHomeURL(selectedRegionID: sessionState.activeRegionID)?.absoluteString
                        ?? descriptor.homeURL
                )
                LabeledContent(ScenaLocalized.webChannelProfileSection, value: profileLabel)
                LabeledContent(ScenaLocalized.webChannelIsolatedStoreID) {
                    Text(String(effectiveID.uuidString.prefix(13)) + "…")
                        .font(.system(size: ScenaTokens.FontSize.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .help(effectiveID.uuidString)
                }
            }

            if !isSecret {
                Section {
                    Toggle(
                        ScenaLocalized.webChannelUseIsolatedProfile,
                        isOn: Binding(
                            get: { pool.isUsingIsolatedProfile(for: descriptor.id) },
                            set: { nextValue in
                                profileSaveError = nil
                                if !pool.setUseIsolatedProfile(nextValue, for: descriptor) {
                                    profileSaveError = ScenaLocalized.settingsSecretSaveFailed(descriptor.name)
                                }
                            }
                        )
                    )
                    if let profileSaveError {
                        Text(profileSaveError)
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.red)
                    }
                } footer: {
                    Text(ScenaLocalized.webChannelUseIsolatedProfileHint)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                }
            }

            if descriptor.regionPresets.count > 1 {
                Section(ScenaLocalized.webChannelRegion) {
                    Picker(
                        ScenaLocalized.webChannelRegion,
                        selection: Binding(
                            get: { pool.activeRegionID(for: descriptor) ?? descriptor.regionPresets[0].id },
                            set: { pool.selectRegion($0, for: descriptor) }
                        )
                    ) {
                        ForEach(descriptor.regionPresets) { preset in
                            Text(preset.label).tag(preset.id)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }

            Section(ScenaLocalized.webChannelSessionAndPrivacy) {
                Text(
                    isShared
                        ? ScenaLocalized.webChannelSharedProfileClearHint(descriptor.name)
                        : ScenaLocalized.webChannelSessionIsolationHint(descriptor.name)
                )
                    .font(.system(size: ScenaTokens.FontSize.footnote))
                    .foregroundStyle(.secondary)

                HStack {
                    Button(ScenaLocalized.webChannelOpenInSafari) {
                        pool.openCurrentInSafari(for: descriptor)
                    }
                    Spacer()
                    Button(ScenaLocalized.webChannelSignOut, role: .destructive) {
                        showClearConfirmation = true
                    }
                }
            }

            Section {
                TextField(
                    ScenaLocalized.webChannelUserAgent,
                    text: $userAgentDraft,
                    prompt: Text(WebChannelDescriptor.defaultSafariUserAgent)
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: ScenaTokens.FontSize.caption, design: .monospaced))

                HStack {
                    Button(ScenaLocalized.webChannelUserAgentReset) {
                        userAgentDraft = ""
                        pool.resetUserAgent(for: descriptor)
                    }
                    Spacer()
                    Button(ScenaLocalized.webChannelSaveUserAgent) {
                        pool.setCustomUserAgent(userAgentDraft, for: descriptor)
                    }
                }
            } header: {
                Text(ScenaLocalized.webChannelSafariUserAgentHeader)
            } footer: {
                Text(ScenaLocalized.webChannelUserAgentHint)
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            userAgentDraft = pool.customUserAgentOverride(for: descriptor.id)
        }
        .confirmationDialog(
            ScenaLocalized.webChannelSignOutConfirmTitle,
            isPresented: $showClearConfirmation,
            titleVisibility: .visible
        ) {
            Button(ScenaLocalized.webChannelSignOutConfirmAction, role: .destructive) {
                Task {
                    await pool.clearSession(for: descriptor)
                }
            }
            Button(ScenaLocalized.openURLCancel, role: .cancel) {}
        } message: {
            Text(ScenaLocalized.webChannelSignOutSettingsMessage(descriptor.name))
        }
    }
}
