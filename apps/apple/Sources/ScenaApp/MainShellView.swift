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

public struct MainShellView: View {
    @Bindable var app: AppModel
    @Environment(\.openWindow) var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var pointerMonitor: TheaterPointerMonitor?
    @State private var keyboardMonitor: TheaterKeyboardMonitor?
    @State private var cinemaContextMenuBuilder: CinemaContextMenuBuilder?
    @State private var isSyncingVisibility = false
    @State private var pendingProgrammaticVisibility: NavigationSplitViewVisibility?
    @State private var syncFallbackTask: Task<Void, Never>?
    @State private var hudHeight: CGFloat = ScenaTokens.Space.none
    @State private var stageHeight: CGFloat = ScenaTokens.Space.windowDefaultHeight
    @State private var stageWidth: CGFloat = ScenaTokens.Space.windowDefaultWidth
    @Environment(\.dismissWindow) private var dismissWindow

    public init(app: AppModel) {
        self.app = app
    }

    public var body: some View {
        let _ = app.languageRevision
        let chrome = app.theaterChromeOutput

        let base = Group {
            if app.hasSidebarPlugins {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    ScenaSidebarView(app: app, openWindow: openWindow)
                        .navigationSplitViewColumnWidth(
                            min: ScenaTokens.Space.sidebarMinWidth,
                            ideal: ScenaTokens.Space.sidebarIdealWidth
                        )
                } detail: {
                    detailContent(chrome: chrome)
                        .navigationTitle(chrome.showsTopToolbarContent ? app.currentWindowTitle : "")
                }
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            } else {
                cinemaStage(chrome: chrome)
                    .navigationTitle(chrome.showsTopToolbarContent ? app.currentWindowTitle : "")
                    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            }
        }
        attachShellAlerts(base, chrome: chrome)
        .background(
            CinemaTitlebarFadeBridge(
                fadesNativeTitlebar: chrome.fadesNativeTitlebar,
                usesDarkStageAppearance: app.usesDarkStageWindowAppearance,
                reduceMotion: reduceMotion
            )
        )
        .background(
            WindowGeometryBridge(
                store: app.windowGeometryStore,
                kind: .main(
                    minSize: app.effectiveMainWindowMinSize
                ),
                onWindowAttached: { window in
                    app.windowAspectController.attach(window: window) {
                        reduceMotion
                    }
                    app.syncWindowAspectState()
                },
                shouldPersistFrame: { _ in
                    app.windowAspectController.shouldPersistCurrentMainFrame
                }
            )
        )
        .inspector(isPresented: $app.inspectorVisible) {
            InspectorContainerView(app: app)
                .inspectorColumnWidth(
                    min: ScenaTokens.Space.sidebarMinWidth,
                    ideal: ScenaTokens.Space.inspectorWidth
                )
        }
        .toolbar {
            contextualToolbarContent(chrome: chrome)
        }
        .toolbarColorScheme(app.usesDarkStageWindowAppearance ? .dark : nil, for: .windowToolbar)
        .preferredColorScheme(app.usesDarkStageWindowAppearance ? .dark : app.appearanceMode.colorScheme)
        .onDrop(of: [.fileURL, .url], isTargeted: nil) { providers in
            handleWindowDrop(providers)
        }
        .sheet(isPresented: $app.isOpenURLSheetPresented, onDismiss: {
            if app.isResolvingURL {
                app.cancelOpenURLResolution()
            }
        }) {
            OpenURLSheetView(app: app)
                .accessibilityIdentifier("open-url-sheet")
                .preferredColorScheme(app.appearanceMode.colorScheme)
        }
        .onChange(of: chrome.effectiveSidebarVisible) { _, shouldShow in
            applySidebarVisibility(shouldShow)
            app.syncWindowAspectState()
        }
        .onChange(of: app.inspectorVisible) { _, _ in
            app.syncWindowAspectState()
        }
        .onChange(of: app.workspaceMode) { _, _ in
            app.syncWindowAspectState()
        }
        .onChange(of: app.session.currentURL) { _, _ in
            app.syncWindowAspectState()
        }
        .onChange(of: app.session.isAudioOnly) { _, _ in
            app.syncWindowAspectState()
        }
        .onChange(of: app.session.videoTransform) { _, _ in
            app.syncWindowAspectState()
        }
        .onChange(of: app.session.videoDisplayDimensionsRevision) { _, _ in
            app.syncWindowAspectState()
        }
        .onChange(of: columnVisibility) { _, newValue in
            if isSyncingVisibility || newValue == pendingProgrammaticVisibility {
                if newValue == pendingProgrammaticVisibility {
                    pendingProgrammaticVisibility = nil
                    isSyncingVisibility = false
                    syncFallbackTask?.cancel()
                    syncFallbackTask = nil
                }
                return
            }
            app.syncSidebarVisibilityFromUser(newValue != .detailOnly)
        }
        .onChange(of: chrome.isLightsDown) { _, _ in
            syncPointerMonitor(chrome: app.theaterChromeOutput)
        }
        .onChange(of: chrome.chromeOpacity) { _, opacity in
            app.tubeWallPlugin.controller.chromeOpacity = opacity
        }
        .onChange(of: app.activeInspectorPanes.map(\.title)) { _, _ in
            app.resolvePendingInspectorTab()
        }
        .onChange(of: app.libraryPlugin.store.items.count) { _, _ in
            if app.pluginManager.isEnabled(TubeWallPlugin.pluginID),
               app.tubeWallPlugin.controller.isStageActive {
                app.tubeWallPlugin.controller.refreshSourcesInBackground()
            }
        }
        .onAppear {
            let monitor = TheaterPointerMonitor { atTopEdge, idleSeconds in
                app.updatePointerState(atTopEdge: atTopEdge, idleSeconds: idleSeconds)
            }
            pointerMonitor = monitor
            let keyMonitor = TheaterKeyboardMonitor(
                resolveScope: { window in
                    resolveKeyScope(for: window)
                },
                onAction: { action, window in
                    handleKeyboardAction(action, window: window)
                }
            )
            keyMonitor.start()
            keyboardMonitor = keyMonitor
            syncPointerMonitor(chrome: chrome)
            applySidebarVisibility(chrome.effectiveSidebarVisible, animated: false)
            cinemaContextMenuBuilder = CinemaContextMenuBuilder(app: app)
            app.tubeWallPlugin.controller.chromeOpacity = chrome.chromeOpacity
            app.webChannelPool.onOpenAuthPopupWindow = { popupID in
                openWindow(id: "web-auth-popup", value: popupID)
            }
        }
        .onDisappear {
            syncFallbackTask?.cancel()
            syncFallbackTask = nil
            pointerMonitor?.stop()
            pointerMonitor = nil
            keyboardMonitor?.stop()
            keyboardMonitor = nil
        }
        .onChange(of: app.shouldOpenSettingsOnLaunch) { _, shouldOpen in
            guard shouldOpen else { return }
            app.shouldOpenSettingsOnLaunch = false
            openSettings()
        }
        .task {
            ScenaAppDelegate.setOpenMainWindowFallback {
                openWindow(id: "main")
            }
            app.resolvePendingInspectorTab()
            if app.shouldShowInspectorOnLaunch {
                app.shouldShowInspectorOnLaunch = false
                try? await Task.sleep(for: .milliseconds(250))
                app.resolvePendingInspectorTab()
                app.inspectorVisible = true
            }
            if app.shouldOpenSettingsOnLaunch {
                app.shouldOpenSettingsOnLaunch = false
                openSettings()
            }
            if app.shouldOpenURLSheetOnLaunch {
                app.shouldOpenURLSheetOnLaunch = false
                try? await Task.sleep(for: .milliseconds(250))
                app.promptOpenURL()
            }
            if app.shouldOpenMiniPlayerOnLaunch {
                app.shouldOpenMiniPlayerOnLaunch = false
                try? await Task.sleep(for: .milliseconds(250))
                openWindow(id: "mini-player")
            }
            if app.shouldOpenTrayPopoverOnLaunch {
                app.shouldOpenTrayPopoverOnLaunch = false
                try? await Task.sleep(for: .milliseconds(250))
                openWindow(id: "tray-popover-preview")
            }
            app.preconnectLastUsedWebChannel()
        }
    }

    private func attachShellAlerts<Content: View>(_ content: Content, chrome: TheaterChromeOutput) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
                guard let closingWindow = note.object as? NSWindow,
                      closingWindow === ScenaIconPresenceController.preferredMainWindow(in: NSApp?.windows ?? []) else {
                    return
                }
                let hasVisibleMiniPlayer = (NSApp?.windows ?? []).contains { win in
                    win.isVisible && (win.identifier?.rawValue.contains("mini-player") == true || win.title == ScenaLocalized.navMiniPlayer)
                }
                app.handleMainWindowWillClose(hasVisibleMiniPlayer: hasVisibleMiniPlayer)
            }
            .alert(
                ScenaLocalized.alertFileNotFoundTitle(app.missingFileName ?? ""),
                isPresented: Binding(
                    get: { app.missingFileName != nil },
                    set: { if !$0 { app.missingFileName = nil; app.missingFileEntry = nil } }
                )
            ) {
                if let entry = app.missingFileEntry {
                    Button(ScenaLocalized.alertRemoveFromHistory, role: .destructive) {
                        app.removeHistoryEntry(id: entry.id)
                        app.missingFileEntry = nil
                        app.missingFileName = nil
                    }
                    Button(ScenaLocalized.alertLocate) {
                        app.missingFileEntry = nil
                        app.missingFileName = nil
                        app.locateMissingHistoryEntry(entry)
                    }
                }
                Button(ScenaLocalized.openURLCancel, role: .cancel) {
                    app.missingFileEntry = nil
                    app.missingFileName = nil
                }
            } message: {
                Text(ScenaLocalized.alertFileNotFoundMessage)
            }
            .alert(
                ScenaLocalized.alertMoveHeroTitle,
                isPresented: Binding(
                    get: { app.pendingTrashHeroTile != nil },
                    set: { if !$0 { app.pendingTrashHeroTile = nil } }
                ),
                presenting: app.pendingTrashHeroTile
            ) { tile in
                Button(ScenaLocalized.tubeWallMoveToTrash, role: .destructive) {
                    app.tubeWallPlugin.controller.moveTileToTrash(tile: tile)
                    app.pendingTrashHeroTile = nil
                }
                Button(ScenaLocalized.openURLCancel, role: .cancel) {
                    app.pendingTrashHeroTile = nil
                }
            } message: { tile in
                Text(ScenaLocalized.alertMoveHeroMessage(tile.displayTitle))
            }
    }

    private func syncPointerMonitor(chrome: TheaterChromeOutput) {
        pointerMonitor?.configure(isLightsDown: chrome.isLightsDown)
    }

    private func applySidebarVisibility(_ visible: Bool, animated: Bool = true) {
        let target: NavigationSplitViewVisibility = visible ? .all : .detailOnly
        guard columnVisibility != target else {
            pendingProgrammaticVisibility = nil
            isSyncingVisibility = false
            syncFallbackTask?.cancel()
            syncFallbackTask = nil
            return
        }
        syncFallbackTask?.cancel()
        pendingProgrammaticVisibility = target
        isSyncingVisibility = true
        if animated && !reduceMotion {
            withAnimation(ScenaTokens.Motion.lightsDownEase, completionCriteria: .logicallyComplete) {
                columnVisibility = target
            } completion: {
                if pendingProgrammaticVisibility == target {
                    pendingProgrammaticVisibility = nil
                    isSyncingVisibility = false
                }
                syncFallbackTask?.cancel()
                syncFallbackTask = nil
            }
        } else {
            columnVisibility = target
            syncFallbackTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                if pendingProgrammaticVisibility == target {
                    pendingProgrammaticVisibility = nil
                    isSyncingVisibility = false
                }
                syncFallbackTask = nil
            }
        }
    }


    @ViewBuilder
    private func detailContent(chrome: TheaterChromeOutput) -> some View {
        if let channel = app.activeWebChannel {
            let descriptor = channel.descriptor
            WebChannelStageView(
                descriptor: descriptor,
                pluginDirectoryURL: channel.directoryURL,
                isEdgeToEdge: chrome.isEdgeToEdge,
                pool: app.webChannelPool
            )
            .id(descriptor.id)
        } else if let stagePlugin = app.activeWorkspaceStagePlugin {
            if stagePlugin.manifest.id == TubeWallPlugin.pluginID {
                WallStageView(
                    controller: app.tubeWallPlugin.controller,
                    isAnyModalPresented: app.isOpenURLSheetPresented
                )
            } else if stagePlugin.manifest.id == PodcastsPlugin.pluginID {
                PodcastsStageView(
                    store: app.podcastsPlugin.store,
                    isAddFeedSheetPresented: $app.isPodcastAddFeedSheetPresented,
                    onPlayEpisode: { episode, show in
                        app.playPodcastEpisode(episode, show: show)
                    },
                    onApplyVoiceClarity: {
                        app.applyVoiceClarityEQPreset()
                    },
                    onSelectShowSpeed: { show, rate in
                        if let currentURL = app.session.currentURL,
                           let match = app.podcastsPlugin.store.findEpisode(byPlaybackURL: currentURL),
                           match.1.id == show.id {
                            app.session.setRate(rate ?? 1.0)
                        }
                    }
                )
            } else if let stageView = stagePlugin.makeWorkspaceStageView() {
                stageView
            }
        } else if app.workspaceMode == .recentlyWatched {
            RecentlyWatchedView(app: app)
        } else if app.workspaceMode == .library,
                  app.pluginManager.isEnabled(LibraryPlugin.pluginID) {
            let shelf: AnyView? = app.visibleWatchHistoryEntries.isEmpty
                ? nil
                : AnyView(WatchHistoryShelfView(app: app))
            LibraryMediaSourceView(store: app.libraryPlugin.store, topShelf: shelf)
        } else if app.workspaceMode == .library,
                  let sourcePlugin = app.pluginManager.mediaSourcePlugins.first,
                  let sourceView = sourcePlugin.makeMediaSourceView() {
            sourceView
        } else {
            cinemaStage(chrome: chrome)
        }
    }

    private func cinemaStage(chrome: TheaterChromeOutput) -> some View {
        let isHUDShown = chrome.chromeOpacity > 0.01 && app.session.currentURL != nil
        let subtitleLift: CGFloat = isHUDShown && hudHeight > 0
            ? hudHeight + ScenaTokens.Space.hudBottomOffset + ScenaTokens.Space.subtitleHudGap
            : ScenaTokens.Space.subtitleBottomMargin
        let fadeAnim: Animation? = reduceMotion ? nil : ScenaTokens.Motion.lightsDownEase

        return ZStack(alignment: .bottom) {
            ScenaTokens.Palette.cinemaStage
                .ignoresSafeArea()

            if app.session.currentURL != nil {
                if app.session.isAudioOnly {
                    AudioNowPlayingStageView(app: app)
                } else {
                    PlayerSurfaceView(
                        player: app.session.avPlayer,
                        activeBackendKind: app.session.activeBackendKind,
                        mpvBackend: app.session.mpvBackend,
                        singleClickPauseEnabled: app.singleClickPause,
                        videoTransform: app.session.videoTransform,
                        naturalAspectRatio: app.session.naturalVideoAspectRatio,
                        onSingleClick: {
                            app.togglePlayPauseWithOSD()
                        },
                        onDoubleClick: { window in
                            app.toggleFullScreen(in: window)
                        },
                        onPlayPause: {
                            app.togglePlayPauseWithOSD()
                        },
                        onSkip: { delta in
                            app.skipWithOSD(by: delta)
                        },
                        onFirstVideoFrameReady: {
                            app.session.markFirstVideoFrameRendered()
                        },
                        contextMenuBuilder: {
                            cinemaContextMenuBuilder?.buildMenu()
                        }
                    )
                    .ignoresSafeArea()

                    if !app.session.hasRenderedFirstVideoFrame {
                        cinemaStartupPosterOverlay()
                            .allowsHitTesting(false)
                            .ignoresSafeArea()
                            .transition(.opacity)
                    }

                    if app.session.isExternalPlaybackActive {
                        airPlayActiveStageCard(session: app.session)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
            } else {
                ContentUnavailableView {
                    Label(ScenaLocalized.emptyPlayerTitle, systemImage: "play.circle")
                } description: {
                    Text(ScenaLocalized.emptyPlayerSubtitle)
                } actions: {
                    Button(ScenaLocalized.actionOpenFile) {
                        app.promptOpenFile()
                    }
                    .adaptiveGlassButton(prominent: true)
                }
                .foregroundStyle(.secondary)
            }

            if app.session.currentURL != nil {
                if chrome.showsTopToolbarContent && !app.session.isAudioOnly {
                    VStack(spacing: ScenaTokens.Space.none) {
                        LinearGradient(
                            colors: [
                                ScenaTokens.Palette.cinemaStage.opacity(ScenaTokens.Opacity.hudScrimBottom),
                                ScenaTokens.Palette.cinemaStage.opacity(ScenaTokens.Opacity.miniScrimTop),
                                .clear
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: ScenaTokens.Space.toolbarHeight + ScenaTokens.Space.toolbarHeight)
                        .frame(maxWidth: .infinity)
                        Spacer(minLength: ScenaTokens.Space.none)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
                    .ignoresSafeArea(edges: .top)
                    .transition(.opacity)
                }

                if isHUDShown {
                    LinearGradient(
                        colors: [
                            .clear,
                            ScenaTokens.Palette.cinemaStage.opacity(ScenaTokens.Opacity.hudScrimBottom)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: ScenaTokens.Space.hudScrimHeight)
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
                    .ignoresSafeArea(edges: .bottom)
                    .transition(.opacity)
                }

                SubtitleOverlayView(
                    text: app.session.activeSubtitleText,
                    secondaryText: app.session.activeSecondaryCueText,
                    secondaryTopAnchored: app.secondarySubtitleTopAnchored,
                    compact: false,
                    bottomLift: isHUDShown && hudHeight > 0 ? subtitleLift : 0,
                    appearance: app.subtitleAppearance,
                    stageHeight: stageHeight,
                    topSafeInset: ScenaTokens.Space.toolbarHeight + ScenaTokens.Space.base
                )
            }

            PlaybackOSDView(message: app.osdMessage)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

            if app.session.shouldShowBufferingIndicator {
                let bufferingBottomLift: CGFloat = isHUDShown && hudHeight > 0
                    ? hudHeight + ScenaTokens.Space.hudBottomOffset + ScenaTokens.Space.md
                    : ScenaTokens.Space.lg
                HStack(spacing: ScenaTokens.Space.sm) {
                    ProgressView()
                        .controlSize(.small)
                    Text(bufferingStatusText)
                        .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, ScenaTokens.Space.md)
                .padding(.vertical, ScenaTokens.Space.sm)
                .adaptiveGlass(in: Capsule())
                .padding(.bottom, bufferingBottomLift)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if let errorText = app.session.statusError {
                VStack {
                    HStack(spacing: ScenaTokens.Space.md) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)

                        Text(errorText)
                            .font(.system(size: ScenaTokens.FontSize.footnote))
                            .foregroundStyle(.primary)
                            .lineLimit(2)

                        Spacer(minLength: ScenaTokens.Space.xs)

                        Button(ScenaLocalized.actionRetry) {
                            app.retryCurrentMedia()
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)

                        Button(ScenaLocalized.actionOpenInDefaultApp) {
                            app.openCurrentMediaInDefaultApp()
                        }
                        .adaptiveGlassButton()
                        .controlSize(.small)
                        .disabled(app.session.currentURL == nil)

                        Button(ScenaLocalized.actionDismiss) {
                            app.session.dismissError()
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                    }
                    .padding(.horizontal, ScenaTokens.Space.base)
                    .padding(.vertical, ScenaTokens.Space.sm)
                    .adaptiveGlass(in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.hud))
                    .frame(maxWidth: ScenaTokens.Space.errorPillMaxWidth)
                    .padding(.top, ScenaTokens.Space.lg)
                    .padding(.horizontal, ScenaTokens.Space.lg)
                    Spacer()
                }
            }

            if isHUDShown {
                let isCompactHUD = stageWidth < ScenaTokens.Space.cinemaCompactHudBreakpoint
                TransportHUDView(app: app, isVisible: isHUDShown, stageWidth: stageWidth) {
                    openWindow(id: "mini-player")
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newHeight in
                    hudHeight = newHeight
                }
                .padding(.horizontal, isCompactHUD ? ScenaTokens.Space.sm : ScenaTokens.Space.lg)
                .padding(.bottom, ScenaTokens.Space.hudBottomOffset)
                .transition(.opacity)
            }
        }
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { newSize in
            if newSize.height > 0 {
                stageHeight = newSize.height
            }
            if newSize.width > 0 {
                stageWidth = newSize.width
            }
        }
        .animation(fadeAnim, value: isHUDShown)
        .animation(reduceMotion ? nil : .easeOut(duration: ScenaTokens.Motion.baseSeconds), value: app.session.hasRenderedFirstVideoFrame)
        .animation(reduceMotion ? nil : ScenaTokens.Motion.subtleSnap, value: app.session.shouldShowBufferingIndicator)
        .onChange(of: isHUDShown) { _, shown in
            app.session.setTimeDisplayVisible(shown, for: "cinema-hud")
        }
        .environment(\.colorScheme, .dark)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var bufferingStatusText: String {
        let base = ScenaLocalized.inspectorChannelLoading
        guard let progress = app.session.bufferingProgress,
              progress.isFinite,
              progress >= 0,
              progress <= 1 else {
            return base
        }
        let pct = Int((progress * 100).rounded())
        return "\(base) \(pct)%"
    }

    @ViewBuilder
    private func cinemaStartupPosterOverlay() -> some View {
        if let data = app.session.artworkData, let nsImage = NSImage(data: data) {
            ZStack {
                ScenaTokens.Palette.cinemaStage
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                ScenaTokens.Palette.cinemaStage
                    .opacity(ScenaTokens.Opacity.wallScrim)
            }
        } else if let raw = app.activeRemoteArtworkURL,
                  let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" {
            ZStack {
                ScenaTokens.Palette.cinemaStage
                AsyncImage(url: url) { phase in
                    if case .success(let image) = phase {
                        image
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Color.clear
                    }
                }
                ScenaTokens.Palette.cinemaStage
                    .opacity(ScenaTokens.Opacity.wallScrim)
            }
        }
    }

    private func airPlayActiveStageCard(session: PlaybackSession) -> some View {
        VStack(spacing: ScenaTokens.Space.md) {
            Image(systemName: "airplayvideo")
                .font(.system(size: ScenaTokens.Space.controlLg, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)

            VStack(spacing: ScenaTokens.Space.xs) {
                Text(ScenaLocalized.airplayActiveTitle)
                    .font(.system(size: ScenaTokens.FontSize.title, weight: .semibold))
                    .foregroundStyle(.primary)

                Text(session.title)
                    .font(.system(size: ScenaTokens.FontSize.headline))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }

            if case .external = session.subtitleSelection {
                HStack(spacing: ScenaTokens.Space.xs) {
                    Image(systemName: "captions.bubble")
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .accessibilityHidden(true)
                    Text(ScenaLocalized.airplayExternalSubtitleNote)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, ScenaTokens.Space.md)
                .padding(.vertical, ScenaTokens.Space.rowPadV)
                .background(
                    Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                    in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.sm, style: .continuous)
                )
            }
        }
        .padding(.horizontal, ScenaTokens.Space.xl)
        .padding(.vertical, ScenaTokens.Space.lg)
        .adaptiveGlass(in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.lg, style: .continuous))
        .frame(maxWidth: ScenaTokens.Space.errorPillMaxWidth)
        .padding(.horizontal, ScenaTokens.Space.lg)
        .accessibilityElement(children: .combine)
    }

    private func resolveKeyScope(for window: NSWindow?) -> TheaterKeyScope {
        if let window {
            let identifier = window.identifier?.rawValue ?? ""
            if identifier.contains("mini-player") || window.title == ScenaLocalized.navMiniPlayer {
                return .miniPlayer
            }
            let lowerID = identifier.lowercased()
            let mainWin = ScenaIconPresenceController.preferredMainWindow(in: NSApp?.windows ?? [])
            let isMainWindow = (mainWin != nil && window === mainWin)
                || lowerID.contains("main")
            guard isMainWindow,
                  !lowerID.contains("settings"),
                  !lowerID.contains("keyboard-shortcuts"),
                  !lowerID.contains("web-auth-popup"),
                  !lowerID.contains("tray-popover-preview") else {
                return .none
            }
        }
        if app.workspaceMode == .cinema && app.session.currentURL != nil {
            return .cinema
        }
        if app.workspaceMode == .stage(pluginID: TubeWallPlugin.pluginID)
            && !app.isOpenURLSheetPresented
            && !app.tubeWallPlugin.controller.isStreamSheetPresented
            && !app.tubeWallPlugin.controller.isShortcutsPopoverPresented
            && app.pendingTrashHeroTile == nil
            && app.tubeWallPlugin.controller.pendingRenameCollection == nil {
            return .tubeWall
        }
        return .none
    }

    private func handleKeyboardAction(_ action: TheaterKeyboardMonitor.TheaterKeyAction, window: NSWindow?) -> Bool {
        switch action {
        case .togglePlayPause:
            if resolveKeyScope(for: window) == .miniPlayer {
                app.togglePlayPauseWithOSD()
            } else if app.workspaceMode == .stage(pluginID: TubeWallPlugin.pluginID) {
                app.tubeWallPlugin.controller.toggleHeroPlayPause()
            } else {
                app.togglePlayPauseWithOSD()
            }
            return true
        case .skip(let delta):
            app.skipWithOSD(by: delta)
            return true
        case .adjustVolume(let delta):
            app.adjustVolumeWithOSD(by: delta)
            return true
        case .toggleMute:
            app.toggleMuteWithOSD()
            return true
        case .toggleFullScreen:
            app.toggleFullScreen(in: window)
            return true
        case .escape:
            if window?.styleMask.contains(.fullScreen) == true {
                app.toggleFullScreen(in: window)
                return true
            }
            if resolveKeyScope(for: window) == .miniPlayer {
                dismissWindow(id: "mini-player")
                return true
            }
            if app.session.statusError != nil {
                app.session.dismissError()
                return true
            }
            return false
        case .adjustSpeed(let delta):
            app.adjustSpeedWithOSD(by: delta)
            return true
        case .adjustSubtitleDelay(let delta):
            app.adjustSubtitleOffsetWithOSD(by: delta)
            return true
        case .stepFrame(let count):
            app.stepFrameWithOSD(by: count)
            return true
        case .seekFraction(let fraction):
            app.seekFractionWithOSD(fraction)
            return true
        case .toggleSubtitles:
            app.toggleSubtitlesWithOSD()
            return true
        case .nextQueueItem:
            guard app.session.queue.hasNext else { return false }
            app.playNextInQueue()
            return true
        case .previousQueueItem:
            guard app.session.queue.hasPrevious else { return false }
            app.playPreviousInQueue()
            return true
        case .nextChapter:
            guard !app.session.chapters.isEmpty else { return false }
            app.nextChapterWithOSD()
            return true
        case .previousChapter:
            guard !app.session.chapters.isEmpty else { return false }
            app.previousChapterWithOSD()
            return true
        case .setLoopA:
            app.setLoopPointAWithOSD()
            return true
        case .setLoopB:
            app.setLoopPointBWithOSD()
            return true
        case .clearABLoop:
            app.clearABLoopWithOSD()
            return true
        case .fitWindowToVideo:
            app.fitWindowToVideoWithOSD(policy: .preserveArea, targetWindow: window)
            return true
        case .actualVideoSize:
            app.fitWindowToVideoWithOSD(policy: .scale1x, targetWindow: window)
            return true
        case .doubleVideoSize:
            app.fitWindowToVideoWithOSD(policy: .scale2x, targetWindow: window)
            return true
        case .toggleAutoCropBlackBars:
            app.toggleAutoCropBlackBarsWithOSD()
            return true
        case .wallNextCut:
            app.tubeWallPlugin.controller.triggerNextCut()
            return true
        case .wallToggleFavorite:
            if let hero = app.tubeWallPlugin.controller.visibleTiles.first(where: { $0.id == app.tubeWallPlugin.controller.heroTileID }) {
                app.tubeWallPlugin.controller.toggleFavorite(tile: hero)
                return true
            }
            return false
        case .wallBookmarkMoment:
            if let hero = app.tubeWallPlugin.controller.visibleTiles.first(where: { $0.id == app.tubeWallPlugin.controller.heroTileID }) {
                app.tubeWallPlugin.controller.bookmarkCurrentMoment(tile: hero)
                return true
            }
            return false
        case .wallUndoTrash:
            guard app.tubeWallPlugin.controller.undoRecord != nil else { return false }
            app.tubeWallPlugin.controller.undoLastTrash()
            return true
        case .wallRequestTrashHero:
            if let hero = app.tubeWallPlugin.controller.visibleTiles.first(where: { $0.id == app.tubeWallPlugin.controller.heroTileID }) {
                app.pendingTrashHeroTile = hero
                return true
            }
            return false
        }
    }

    private func handleWindowDrop(_ providers: [NSItemProvider]) -> Bool {
        final class CollectedURLs: @unchecked Sendable {
            let lock = NSLock()
            var urls: [URL] = []
            func append(_ url: URL) {
                lock.lock()
                urls.append(url)
                lock.unlock()
            }
            func snapshot() -> [URL] {
                lock.lock()
                defer { lock.unlock() }
                return urls
            }
        }
        let bucket = CollectedURLs()
        let group = DispatchGroup()
        var accepted = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else {
                        url = item as? URL
                    }
                    if let url { bucket.append(url) }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                accepted = true
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else {
                        url = item as? URL
                    }
                    if let url { bucket.append(url) }
                }
            }
        }
        guard accepted else { return false }
        group.notify(queue: .main) {
            app.openDroppedURLs(bucket.snapshot())
        }
        return true
    }
}
