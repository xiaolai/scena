import ScenaDesignSystem
import SwiftUI
import TubeWallCore

public struct TubeWallSettingsView: View {
    @Bindable var controller: WallStageController
    @State private var newCollectionName: String = ""
    @State private var renameDraft: String = ""

    public init(controller: WallStageController) {
        self.controller = controller
    }

    private var abbreviatedFeedsPath: String {
        let path = controller.feedConfigStore.fileURL.path
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    public var body: some View {
        Form {
            directorAndLayoutSection
            collectionsSection
            feedsAndScheduleSection
            favoritesAndTrimSection
        }
        .formStyle(.grouped)
        .sheet(
            isPresented: Binding(
                get: { controller.pendingRenameCollection != nil },
                set: { if !$0 { controller.pendingRenameCollection = nil } }
            )
        ) {
            RenameCollectionSheetView(
                draft: $renameDraft,
                onCancel: {
                    controller.pendingRenameCollection = nil
                    renameDraft = ""
                },
                onSave: { commitRename() }
            )
            .onChange(of: controller.pendingRenameCollection, initial: true) { _, target in
                renameDraft = target ?? ""
            }
        }
    }

    private func commitRename() {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let original = controller.pendingRenameCollection {
            controller.renameCollection(from: original, to: trimmed)
        }
        controller.pendingRenameCollection = nil
        renameDraft = ""
    }

    private var directorAndLayoutSection: some View {
        Section(ScenaLocalized.wallDirectorAndLayoutSection) {
            Picker(
                ScenaLocalized.wallDefaultLayout,
                selection: Binding(
                    get: { controller.layoutStyle },
                    set: { controller.applyLayoutStyle($0) }
                )
            ) {
                ForEach(WallLayoutStyle.allCases) { style in
                    Text(style.localizedDisplayName).tag(style)
                }
            }

            if controller.dualHeroWindow.availableDisplays.count >= 2 {
                Picker(
                    ScenaLocalized.wallTargetDisplay,
                    selection: Binding(
                        get: { controller.dualHeroWindow.preferredDisplayID ?? controller.dualHeroWindow.availableDisplays[1].id },
                        set: { controller.setPreferredHeroDisplay($0) }
                    )
                ) {
                    ForEach(controller.dualHeroWindow.availableDisplays) { display in
                        Text(display.name).tag(display.id)
                    }
                }
            }

            Picker(
                ScenaLocalized.wallDirectorMode,
                selection: Binding(
                    get: { controller.directorMode },
                    set: { controller.applyDirectorMode($0) }
                )
            ) {
                ForEach(DirectorMode.allCases) { mode in
                    Text(mode.localizedDisplayName).tag(mode)
                }
            }

            Picker(
                ScenaLocalized.wallDirectorPacing,
                selection: Binding(
                    get: { controller.activeDirectorPreset ?? .balanced },
                    set: { controller.applyDirectorPreset($0) }
                )
            ) {
                ForEach(DirectorPreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            .pickerStyle(.segmented)

            DisclosureGroup(ScenaLocalized.wallAdvanced) {
                LabeledContent(ScenaLocalized.wallMinHold) {
                    HStack(spacing: ScenaTokens.Space.sm) {
                        Slider(
                            value: Binding(
                                get: { controller.minHoldSec },
                                set: { controller.updateDirectorTiming(minHold: $0, maxHold: controller.maxHoldSec, cooldown: controller.cooldownSec) }
                            ),
                            in: 4...60,
                            step: 1
                        )
                        Text("\(Int(controller.minHoldSec))s")
                            .font(.system(size: ScenaTokens.FontSize.footnote).monospacedDigit())
                            .frame(width: ScenaTokens.Space.timeLabelWidth, alignment: .trailing)
                    }
                }

                LabeledContent(ScenaLocalized.wallMaxHold) {
                    HStack(spacing: ScenaTokens.Space.sm) {
                        Slider(
                            value: Binding(
                                get: { controller.maxHoldSec },
                                set: { controller.updateDirectorTiming(minHold: controller.minHoldSec, maxHold: $0, cooldown: controller.cooldownSec) }
                            ),
                            in: 12...120,
                            step: 1
                        )
                        Text("\(Int(controller.maxHoldSec))s")
                            .font(.system(size: ScenaTokens.FontSize.footnote).monospacedDigit())
                            .frame(width: ScenaTokens.Space.timeLabelWidth, alignment: .trailing)
                    }
                }

                LabeledContent(ScenaLocalized.wallCooldown) {
                    HStack(spacing: ScenaTokens.Space.sm) {
                        Slider(
                            value: Binding(
                                get: { controller.cooldownSec },
                                set: { controller.updateDirectorTiming(minHold: controller.minHoldSec, maxHold: controller.maxHoldSec, cooldown: $0) }
                            ),
                            in: 0...90,
                            step: 5
                        )
                        Text("\(Int(controller.cooldownSec))s")
                            .font(.system(size: ScenaTokens.FontSize.footnote).monospacedDigit())
                            .frame(width: ScenaTokens.Space.timeLabelWidth, alignment: .trailing)
                    }
                }

                Toggle(
                    ScenaLocalized.wallPreCueHighlights,
                    isOn: Binding(
                        get: { controller.preCueEnabled },
                        set: { _ in controller.togglePreCue() }
                    )
                )

                Toggle(
                    ScenaLocalized.wallAudioCrossfade,
                    isOn: Binding(
                        get: { controller.audioCrossfadeEnabled },
                        set: { _ in controller.toggleAudioCrossfade() }
                    )
                )
            }
        }
    }

    private var collectionsSection: some View {
        Section(ScenaLocalized.wallCollections) {
            ForEach(controller.knownCollections, id: \.self) { name in
                HStack(spacing: ScenaTokens.Space.sm) {
                    Image(systemName: "tag")
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(name)
                    Spacer()
                    Button(ScenaLocalized.wallRenameCollection) {
                        renameDraft = name
                        controller.pendingRenameCollection = name
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: ScenaTokens.FontSize.caption))

                    Button(role: .destructive) {
                        controller.deleteCollection(named: name)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("\(ScenaLocalized.wallDeleteCollection) \(name)")
                    .accessibilityLabel("\(ScenaLocalized.wallDeleteCollection) \(name)")
                }
            }

            HStack(spacing: ScenaTokens.Space.sm) {
                TextField(
                    ScenaLocalized.wallNewCollection,
                    text: $newCollectionName,
                    prompt: Text(ScenaLocalized.wallCollectionPrompt)
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    controller.createCollection(named: newCollectionName)
                    newCollectionName = ""
                }
                Button(ScenaLocalized.wallAddCollection) {
                    controller.createCollection(named: newCollectionName)
                    newCollectionName = ""
                }
                .disabled(newCollectionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private var feedsAndScheduleSection: some View {
        Section {
            if controller.feedsDoc.feeds.isEmpty {
                Text(ScenaLocalized.wallFeedsEmpty)
                    .font(.system(size: ScenaTokens.FontSize.footnote))
                    .foregroundStyle(.secondary)
            } else {
                ForEach($controller.feedsDoc.feeds) { $feed in
                    VStack(alignment: .leading, spacing: ScenaTokens.Space.sm) {
                        HStack(spacing: ScenaTokens.Space.sm) {
                            Toggle(ScenaLocalized.wallEnableFeed, isOn: $feed.enabled)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .onChange(of: feed.enabled) { _, _ in controller.saveFeedsConfig() }
                            TextField(ScenaLocalized.wallBucketName, text: $feed.name, prompt: Text(ScenaLocalized.wallBucketName))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { controller.saveFeedsConfig() }
                            Button(role: .destructive) {
                                controller.removeFeed(id: feed.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help(ScenaLocalized.wallRemoveFeed)
                            .accessibilityLabel(ScenaLocalized.wallRemoveFeed)
                        }

                        TextField(ScenaLocalized.wallQueryOrURL, text: $feed.queryOrURL, prompt: Text(ScenaLocalized.wallQueryOrURLPrompt))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { controller.saveFeedsConfig() }

                        HStack(spacing: ScenaTokens.Space.md) {
                            Picker(ScenaLocalized.wallCount, selection: $feed.dailyCount) {
                                Text(ScenaLocalized.wallVideosCount(9)).tag(9)
                                Text(ScenaLocalized.wallVideosCount(16)).tag(16)
                            }
                            .pickerStyle(.menu)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onChange(of: feed.dailyCount) { _, _ in controller.saveFeedsConfig() }

                            Picker(ScenaLocalized.wallResolution, selection: $feed.maxHeight) {
                                Text("720p").tag(720)
                                Text("1080p").tag(1080)
                            }
                            .pickerStyle(.menu)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onChange(of: feed.maxHeight) { _, _ in controller.saveFeedsConfig() }
                        }

                        HStack(spacing: ScenaTokens.Space.md) {
                            Picker(ScenaLocalized.wallMode, selection: $feed.deliveryMode) {
                                ForEach(FeedDeliveryMode.allCases) { mode in
                                    Text(mode.localizedDisplayName).tag(mode)
                                }
                            }
                            .pickerStyle(.menu)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onChange(of: feed.deliveryMode) { _, _ in controller.saveFeedsConfig() }

                            Picker(ScenaLocalized.wallKeep, selection: $feed.keepDays) {
                                Text(ScenaLocalized.wallDaysCount(7)).tag(7)
                                Text(ScenaLocalized.wallDaysCount(14)).tag(14)
                                Text(ScenaLocalized.wallDaysCount(30)).tag(30)
                            }
                            .pickerStyle(.menu)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onChange(of: feed.keepDays) { _, _ in controller.saveFeedsConfig() }
                        }
                    }
                    .padding(.vertical, ScenaTokens.Space.xs)
                }
            }

            if !controller.externalProviders.isEmpty {
                LabeledContent(ScenaLocalized.wallExternalProviders) {
                    Text(controller.externalProviders.map(\.name).joined(separator: ", "))
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(
                ScenaLocalized.tubeWallBoostSimilar,
                isOn: Binding(
                    get: { controller.feedsDoc.boostSimilarToFavorites },
                    set: { newValue in
                        controller.feedsDoc.boostSimilarToFavorites = newValue
                        controller.saveFeedsConfig()
                    }
                )
            )

            DisclosureGroup(ScenaLocalized.wallAdvanced) {
                Toggle(
                    ScenaLocalized.wallEnableLaunchdSchedule,
                    isOn: Binding(
                        get: { controller.feedsDoc.scheduleEnabled },
                        set: { controller.setLaunchdScheduleEnabled($0) }
                    )
                )

                LabeledContent(ScenaLocalized.wallScheduleTime) {
                    HStack(spacing: ScenaTokens.Space.sm) {
                        Picker(
                            ScenaLocalized.wallHour,
                            selection: Binding(
                                get: { controller.feedsDoc.scheduleHour },
                                set: { newHour in
                                    controller.feedsDoc.scheduleHour = newHour
                                    controller.saveFeedsConfig()
                                }
                            )
                        ) {
                            ForEach(0..<24, id: \.self) { h in
                                Text(String(format: "%02d", h)).tag(h)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()

                        Text(":")

                        Picker(
                            ScenaLocalized.wallMinute,
                            selection: Binding(
                                get: { controller.feedsDoc.scheduleMinute },
                                set: { newMin in
                                    controller.feedsDoc.scheduleMinute = newMin
                                    controller.saveFeedsConfig()
                                }
                            )
                        ) {
                            ForEach([0, 15, 30, 45], id: \.self) { m in
                                Text(String(format: "%02d", m)).tag(m)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }

            if let errorText = controller.lastFeedError {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(.red)
            }

            HStack(spacing: ScenaTokens.Space.sm) {
                Button(ScenaLocalized.wallAddFeedBucket) {
                    controller.addFeed()
                }
                Spacer()
                if controller.isFetchingFeeds {
                    ProgressView()
                        .controlSize(.small)
                } else if let fetchedAt = controller.lastFeedFetchAt {
                    Text(ScenaLocalized.wallUpdatedAt(fetchedAt.formatted(date: .omitted, time: .shortened)))
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                }
                Button(ScenaLocalized.tubeWallFetchNow) {
                    controller.fetchFeedsNow()
                }
                .disabled(controller.isFetchingFeeds)
            }
        } header: {
            Text(ScenaLocalized.wallFeedsAndScheduleSection)
        } footer: {
            Text(ScenaLocalized.wallFeedsFooter(abbreviatedFeedsPath))
                .font(.system(size: ScenaTokens.FontSize.caption))
                .foregroundStyle(.secondary)
        }
    }

    private var favoritesAndTrimSection: some View {
        Section(ScenaLocalized.wallFavoritesAndTrimSection) {
            LabeledContent(ScenaLocalized.wallFavoritesFolder) {
                HStack(spacing: ScenaTokens.Space.sm) {
                    Text(controller.favoritesDirPath)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button(ScenaLocalized.wallChoose) {
                        controller.promptChooseFavoritesFolder()
                    }
                }
            }

            Picker(
                ScenaLocalized.wallHighlightTrimWindow,
                selection: Binding(
                    get: { controller.feedsDoc.trimWindowSeconds },
                    set: { newValue in
                        controller.feedsDoc.trimWindowSeconds = newValue
                        controller.saveFeedsConfig()
                    }
                )
            ) {
                Text("±30s").tag(30)
                Text("±60s").tag(60)
            }
            .pickerStyle(.segmented)
        }
    }
}

private struct RenameCollectionSheetView: View {
    @Binding var draft: String
    let onCancel: () -> Void
    let onSave: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.md) {
            Text(ScenaLocalized.wallRenameCollection)
                .font(.system(size: ScenaTokens.FontSize.headline, weight: .semibold))
            TextField(ScenaLocalized.wallCollectionNamePlaceholder, text: $draft)
                .textFieldStyle(.roundedBorder)
                .onSubmit { onSave() }
            HStack {
                Spacer()
                Button(ScenaLocalized.openURLCancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(ScenaLocalized.wallSave, action: onSave)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(ScenaTokens.Space.lg)
        .frame(
            minWidth: ScenaTokens.Space.wallCollectionSheetWidth,
            idealWidth: ScenaTokens.Space.wallCollectionSheetWidth,
            minHeight: ScenaTokens.Space.wallCollectionSheetHeight,
            idealHeight: ScenaTokens.Space.wallCollectionSheetHeight
        )
    }
}

public extension WallLayoutStyle {
    var localizedDisplayName: String {
        switch self {
        case .grid: return ScenaLocalized.wallLayoutGrid
        case .grid1x2: return "1×2"
        case .grid2x2: return "2×2"
        case .grid2x3: return "2×3"
        case .stageRail: return ScenaLocalized.wallLayoutStageRail
        case .dualHero: return ScenaLocalized.wallLayoutDualHero
        case .spotlight: return ScenaLocalized.wallLayoutSpotlight
        }
    }
}

public extension DirectorMode {
    var localizedDisplayName: String {
        switch self {
        case .off: return ScenaLocalized.wallDirectorOff
        case .smartHeat: return ScenaLocalized.wallDirectorSmartHeat
        case .randomCruise: return ScenaLocalized.wallDirectorRandomCruise
        }
    }
}

public extension FeedDeliveryMode {
    var localizedDisplayName: String {
        switch self {
        case .offlineNightly: return ScenaLocalized.wallFeedOfflineNightly
        case .streamLive: return ScenaLocalized.wallFeedStreamLive
        }
    }
}
