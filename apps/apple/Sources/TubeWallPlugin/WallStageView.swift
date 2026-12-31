import SwiftUI
import TubeWallCore
import ScenaDesignSystem

public struct WallStageView: View {
    @Bindable var controller: WallStageController
    let isAnyModalPresented: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    public init(controller: WallStageController, isAnyModalPresented: Bool = false) {
        self.controller = controller
        self.isAnyModalPresented = isAnyModalPresented
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            ScenaTokens.Palette.cinemaStage
                .ignoresSafeArea(edges: .top)

            VStack(spacing: ScenaTokens.Space.none) {
                if controller.sourceMode == .favorites || controller.sourceMode == .bestMoments || controller.activeFilter != .all {
                    filterChipStrip
                }

                if controller.visibleTiles.isEmpty {
                    emptyState
                } else {
                    persistentWallCanvas
                        .padding(.bottom, ScenaTokens.Space.wallCanvasBottomClearance)
                }
            }

            if let undo = controller.undoRecord {
                undoTrashToast(undo)
                    .padding(.bottom, ScenaTokens.Space.wallToastOffset)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let msg = controller.statusMessage, controller.undoRecord == nil {
                Text(msg)
                    .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, ScenaTokens.Space.wallToastPadH)
                    .padding(.vertical, ScenaTokens.Space.sm)
                    .adaptiveGlass(in: Capsule())
                    .padding(.bottom, ScenaTokens.Space.wallToastOffset)
            }

            bottomLiquidGlassHUD
                .padding(.horizontal, ScenaTokens.Space.base)
                .padding(.bottom, ScenaTokens.Space.wallHudBottomOffset)
                .opacity(
                    (controller.visibleTiles.isEmpty || controller.shouldLockChromeVisible)
                        ? ScenaTokens.Opacity.chromeVisible
                        : controller.chromeOpacity
                )
                .allowsHitTesting(
                    controller.visibleTiles.isEmpty
                        || controller.shouldLockChromeVisible
                        || controller.chromeOpacity > 0.01
                )
                .animation(reduceMotion ? nil : ScenaTokens.Motion.lightsDownEase, value: controller.chromeOpacity)
                .animation(reduceMotion ? nil : ScenaTokens.Motion.subtleSnap, value: controller.shouldLockChromeVisible)
        }
        .environment(\.colorScheme, .dark)
        .onAppear {
            controller.setStageActive(true)
        }
        .onDisappear {
            controller.setStageActive(false)
        }
        .onKeyPress(.escape) {
            if controller.isShortcutsPopoverPresented {
                controller.isShortcutsPopoverPresented = false
                return .handled
            }
            if controller.isStreamSheetPresented {
                controller.cancelStreamSheet()
                return .handled
            }
            if isAnyModalPresented {
                return .ignored
            }
            if controller.dualHeroWindow.isPresenting {
                controller.dualHeroWindow.close()
                controller.applyLayoutStyle(.grid)
                return .handled
            }
            if controller.layoutStyle == .dualHero || controller.layoutStyle == .spotlight {
                controller.applyLayoutStyle(.grid)
                return .handled
            }
            controller.hideAndMuteForEscape()
            return .handled
        }
        .onKeyPress("r") {
            guard !isAnyModalPresented, !controller.isStreamSheetPresented else { return .ignored }
            controller.randomizeTileOrder()
            return .handled
        }
        .sheet(isPresented: $controller.isStreamSheetPresented, onDismiss: {
            controller.handleStreamSheetDismissed()
        }) {
            WallStreamURLSheetView(controller: controller)
                .frame(
                    minWidth: ScenaTokens.Space.wallStreamSheetWidth,
                    idealWidth: ScenaTokens.Space.wallStreamSheetWidth,
                    minHeight: ScenaTokens.Space.wallStreamSheetHeight,
                    idealHeight: ScenaTokens.Space.wallStreamSheetHeight
                )
                .accessibilityIdentifier("wall-stream-url-sheet")
                .preferredColorScheme(colorScheme)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(ScenaLocalized.tubeWallEmptyTitle, systemImage: "square.grid.3x3")
        } description: {
            Text(ScenaLocalized.tubeWallEmptySubtitle)
        } actions: {
            HStack(spacing: ScenaTokens.Space.sm) {
                Button(ScenaLocalized.tubeWallOpenFolder) {
                    controller.promptOpenFolder()
                }
                .adaptiveGlassButton(prominent: true)

                Button(ScenaLocalized.tubeWallStreamURL) {
                    controller.presentStreamSheet()
                }
                .adaptiveGlassButton()
            }
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var filterChipStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: ScenaTokens.Space.xs) {
                ForEach(controller.availableFilterChips) { chip in
                    let isSelected = (controller.activeFilter == chip)
                    Button {
                        controller.setFilter(chip)
                    } label: {
                        Text(chip.label)
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, ScenaTokens.Space.wallFilterChipPadH)
                            .frame(height: ScenaTokens.Space.wallFilterChipHeight)
                            .background(
                                isSelected
                                    ? Color.accentColor
                                    : Color.white.opacity(ScenaTokens.Opacity.wallChipFill),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, ScenaTokens.Space.wallGutter)
            .padding(.vertical, ScenaTokens.Space.sm)
        }
        .background(ScenaTokens.Palette.cinemaStage)
    }

    private var persistentWallCanvas: some View {
        GeometryReader { proxy in
            let frames = controller.currentFrameRects(canvasSize: proxy.size)
            let morphAnimation: Animation? = reduceMotion ? nil : ScenaTokens.Motion.wallMorphSpring

            ZStack(alignment: .topLeading) {
                ForEach(controller.visibleTiles) { tile in
                    if let tileFrame = frames[tile.id] {
                        let rec = controller.favoriteRecord(for: tile)
                        WallTileView(
                            tile: tile,
                            isHero: tileFrame.isHero,
                            tileCount: controller.visibleTiles.count,
                            anticipation: controller.anticipation,
                            isFavorite: controller.isFavorite(tile),
                            isSuperFavorite: rec?.isSuperFavorite == true,
                            collections: rec?.collections ?? [],
                            knownCollections: controller.knownCollections,
                            bookmarks: rec?.bookmarks ?? [],
                            cornerRadius: CGFloat(tileFrame.cornerRadius),
                            tileWidth: CGFloat(tileFrame.rect.width),
                            onPromoteHero: {
                                controller.promoteHero(id: tile.id, isManual: true)
                            },
                            onToggleFavorite: {
                                controller.toggleFavorite(tile: tile)
                            },
                            onToggleSuperFavorite: {
                                controller.toggleSuperFavorite(tile: tile)
                            },
                            onToggleCollection: { name in
                                controller.toggleCollection(tile: tile, name: name)
                            },
                            onBookmarkMoment: {
                                controller.bookmarkCurrentMoment(tile: tile)
                            },
                            onTrimClip: {
                                controller.trimHighlightClip(tile: tile)
                            },
                            onMoveToTrash: {
                                controller.moveTileToTrash(tile: tile)
                            }
                        )
                        .id(tile.id)
                        .frame(
                            width: max(1, CGFloat(tileFrame.rect.width)),
                            height: max(1, CGFloat(tileFrame.rect.height))
                        )
                        .position(
                            x: CGFloat(tileFrame.rect.midX),
                            y: CGFloat(tileFrame.rect.midY)
                        )
                        .zIndex(tileFrame.zIndex)
                        .opacity(controller.layoutStyle == .spotlight && !tileFrame.isHero ? 0 : 1)
                    }
                }
            }
            .animation(morphAnimation, value: controller.layoutStyle)
            .animation(morphAnimation, value: controller.heroTileID)
            .animation(morphAnimation, value: controller.visibleTiles.map(\.id))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var bottomLiquidGlassHUD: some View {
        AdaptiveGlassContainer(spacing: ScenaTokens.Space.sm) {
            HStack(spacing: ScenaTokens.Space.sm) {
                Picker(
                    "Layout",
                    selection: Binding(
                        get: { controller.layoutStyle },
                        set: { controller.applyLayoutStyle($0) }
                    )
                ) {
                    ForEach([WallLayoutStyle.grid, .grid1x2, .grid2x2, .grid2x3, .stageRail, .dualHero]) { style in
                        Image(systemName: style.systemImage)
                            .help(style.displayName)
                            .accessibilityLabel(style.displayName)
                            .tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Divider() // faber-allow: semantic-separator separate layout picker from source menu
                    .frame(height: ScenaTokens.Space.wallHudDividerHeight)

                Menu {
                    Section {
                        ForEach([WallSourceMode.libraryFolders, .favorites, .bestMoments]) { mode in
                            Button {
                                controller.applySourceMode(mode)
                            } label: {
                                if controller.sourceMode == mode {
                                    Label(mode.displayName, systemImage: "checkmark")
                                } else {
                                    Label(mode.displayName, systemImage: mode.systemImage)
                                }
                            }
                        }
                    }
                    Section {
                        Button {
                            controller.presentStreamSheet()
                        } label: {
                            Label(ScenaLocalized.tubeWallStreamURL, systemImage: "globe")
                        }
                    }
                } label: {
                    Label(controller.sourceMode.displayName, systemImage: controller.sourceMode.systemImage)
                        .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Divider() // faber-allow: semantic-separator separate source menu from transport actions
                    .frame(height: ScenaTokens.Space.wallHudDividerHeight)

                Button {
                    controller.triggerNextCut()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("\(ScenaLocalized.tubeWallNextCut) (N)")
                .accessibilityLabel(ScenaLocalized.tubeWallNextCut)

                Button {
                    controller.seekHeroToFirstPeak()
                } label: {
                    Image(systemName: "flame.fill")
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(ScenaLocalized.wallStartFirstPeak)
                .accessibilityLabel(ScenaLocalized.wallStartFirstPeak)

                Button {
                    controller.seekHeroToRandomHeatPoint()
                } label: {
                    Image(systemName: "dice")
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(ScenaLocalized.wallRandomHeatPoint)
                .accessibilityLabel(ScenaLocalized.wallRandomHeatPoint)

                Button {
                    controller.randomizeTileOrder()
                } label: {
                    Image(systemName: "shuffle")
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Randomize tile order (R)")
                .accessibilityLabel("Randomize tile order")

                Button {
                    controller.toggleGlobalMute()
                } label: {
                    Image(systemName: controller.globalMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(controller.globalMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute)
                .accessibilityLabel(controller.globalMuted ? ScenaLocalized.actionUnmute : ScenaLocalized.actionMute)

                Button {
                    controller.toggleControlsPinned()
                } label: {
                    Image(systemName: controller.isControlsPinned ? "pin.fill" : "pin")
                        .foregroundStyle(controller.isControlsPinned ? Color.accentColor : Color.primary)
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(controller.isControlsPinned ? ScenaLocalized.wallUnpinControls : ScenaLocalized.wallPinControls)
                .accessibilityLabel(controller.isControlsPinned ? ScenaLocalized.wallUnpinControls : ScenaLocalized.wallPinControls)
                .accessibilityValue(controller.isControlsPinned ? ScenaLocalized.wallPinStatePinned : ScenaLocalized.wallPinStateUnpinned)

                if controller.layoutStyle == .dualHero {
                    Label(
                        controller.dualHeroWindow.hasSecondaryDisplay
                            ? ScenaLocalized.tubeWallDualDisplayActive
                            : ScenaLocalized.wallDualDisplaySingle,
                        systemImage: "display.2"
                    )
                    .font(.system(size: ScenaTokens.FontSize.wallMicro, weight: .medium))
                    .foregroundStyle(controller.dualHeroWindow.hasSecondaryDisplay ? Color.accentColor : .secondary)
                    .lineLimit(1)
                    .frame(height: ScenaTokens.Space.wallDualBadgeHeight)
                }

                Button {
                    controller.isShortcutsPopoverPresented.toggle()
                } label: {
                    Image(systemName: "questionmark.circle")
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(ScenaLocalized.wallShortcuts)
                .accessibilityLabel(ScenaLocalized.wallShortcuts)
                .popover(isPresented: $controller.isShortcutsPopoverPresented, arrowEdge: .top) {
                    VStack(alignment: .leading, spacing: ScenaTokens.Space.sm) {
                        Text(ScenaLocalized.wallShortcuts)
                            .font(.system(size: ScenaTokens.FontSize.headline, weight: .medium))
                        shortcutRow("Space", ScenaLocalized.wallShortcutPlayPauseHero)
                        shortcutRow("N", ScenaLocalized.tubeWallNextCut)
                        shortcutRow("L", ScenaLocalized.tubeWallFavorite)
                        shortcutRow("B", ScenaLocalized.tubeWallBookmarkMoment)
                        shortcutRow("R", "Randomize tile order")
                        shortcutRow("⌘Z", ScenaLocalized.tubeWallUndoTrash)
                        shortcutRow("⌘⌥⌫", ScenaLocalized.tubeWallMoveToTrash)
                        shortcutRow("Esc", ScenaLocalized.wallShortcutExitHeroDisplay)
                    }
                    .padding(ScenaTokens.Space.base)
                    .frame(
                        width: ScenaTokens.Space.wallShortcutsPopoverWidth,
                        height: ScenaTokens.Space.wallShortcutsPopoverHeight
                    )
                    .accessibilityIdentifier("shortcuts-popover")
                }
            }
            .padding(.horizontal, ScenaTokens.Space.md)
            .padding(.vertical, ScenaTokens.Space.sm)
            .adaptiveGlass(in: Capsule())
            .frame(maxWidth: ScenaTokens.Space.wallHudMaxWidth)
            .onHover { hovering in
                controller.isControlsHovered = hovering
            }
        }
    }

    private func undoTrashToast(_ record: TrashUndoRecord) -> some View {
        HStack(spacing: ScenaTokens.Space.md) {
            Image(systemName: "trash")
                .foregroundStyle(.secondary)
            Text("\(ScenaLocalized.tubeWallMovedToTrash): \(record.originalURL.lastPathComponent)")
                .font(.system(size: ScenaTokens.FontSize.footnote))
                .lineLimit(1)
            Button("\(ScenaLocalized.tubeWallUndoTrash) (⌘Z)") {
                controller.undoLastTrash()
            }
            .adaptiveGlassButton(prominent: true)
            Button {
                controller.dismissUndoToast()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: ScenaTokens.FontSize.caption))
            }
            .buttonStyle(.borderless)
            .help(ScenaLocalized.actionDismiss)
            .accessibilityLabel(ScenaLocalized.actionDismiss)
        }
        .padding(.horizontal, ScenaTokens.Space.wallToastPadH)
        .padding(.vertical, ScenaTokens.Space.wallToastPadV)
        .adaptiveGlass(in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.wallToast))
        .shadow(radius: ScenaTokens.Shadow.md)
    }

    private func shortcutRow(_ key: String, _ label: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: ScenaTokens.FontSize.footnote))
                .foregroundStyle(.secondary)
            Spacer()
            Text(key)
                .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium).monospaced())
                .padding(.horizontal, ScenaTokens.Space.badgePadH)
                .padding(.vertical, ScenaTokens.Space.badgePadV)
                .background(
                    Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                    in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.xs)
                )
        }
    }
}

private struct WallStreamURLSheetView: View {
    @Bindable var controller: WallStageController
    @FocusState private var isStreamFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.base) {
            Text(ScenaLocalized.tubeWallStreamURL)
                .font(.system(size: ScenaTokens.FontSize.title, weight: .semibold))

            Text(ScenaLocalized.wallStreamURLHelper)
                .font(.system(size: ScenaTokens.FontSize.caption))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField(ScenaLocalized.wallStreamURLPlaceholder, text: $controller.streamURLDraft)
                .textFieldStyle(.roundedBorder)
                .focused($isStreamFieldFocused)
                .onSubmit {
                    guard !controller.streamURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          !controller.isResolvingStream else { return }
                    controller.submitStreamURL(controller.streamURLDraft)
                }

            if let err = controller.streamErrorMessage {
                Text(err)
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(.red)
            }

            HStack {
                if controller.isResolvingStream {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Button(ScenaLocalized.openURLCancel) {
                    controller.cancelStreamSheet()
                }
                .keyboardShortcut(.cancelAction)

                Button(ScenaLocalized.openURLOpen) {
                    controller.submitStreamURL(controller.streamURLDraft)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(
                    controller.isResolvingStream
                        || controller.streamURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(ScenaTokens.Space.lg)
        .onAppear {
            if !controller.isResolvingStream {
                controller.streamErrorMessage = nil
            }
            isStreamFieldFocused = true
        }
    }
}
