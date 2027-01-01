import AppKit
import ScenaDesignSystem
import ScenaEngine
import SwiftUI

struct TheaterCommands: Commands {
    let appModel: AppModel
    let updater: SparkleUpdaterController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        let _ = appModel.languageRevision
        CommandGroup(after: .appInfo) {
            Button(
                updater.availableUpdateVersion.map { ScenaLocalized.updatesAvailable($0) }
                    ?? ScenaLocalized.updatesCheckForUpdates
            ) {
                updater.checkForUpdates()
            }
            .disabled(!updater.canCheckForUpdates)
        }

        CommandGroup(replacing: .appTermination) {
            Button(ScenaLocalized.trayQuit) {
                let currentEvent = NSApp?.currentEvent
                if QuitProtectionPolicy.isKeyboardShortcutEvent(currentEvent, key: "q") {
                    guard !QuitProtectionPolicy.isKeyboardRepeatEvent(currentEvent) else { return }
                    ScenaAppDelegate.handleKeyboardQuit()
                } else {
                    ScenaAppDelegate.quitImmediately()
                }
            }
            .keyboardShortcut("q", modifiers: .command)
        }

        CommandGroup(replacing: .saveItem) {
            Button(ScenaLocalized.actionCloseWindow) {
                ScenaAppDelegate.handleCloseWindowCommand()
            }
            .keyboardShortcut("w", modifiers: .command)
        }

        CommandGroup(after: .newItem) {
            Button(ScenaLocalized.actionOpenFile) {
                appModel.promptOpenFile()
            }
            .keyboardShortcut("o", modifiers: .command)

            Button(ScenaLocalized.actionOpenURL) {
                appModel.promptOpenURL()
            }
            .keyboardShortcut("u", modifiers: .command)
        }

        CommandGroup(after: .toolbar) {
            Section {
                Button(ScenaLocalized.menuFitWindowToVideo) {
                    appModel.fitWindowToVideoWithOSD(policy: .preserveArea)
                }
                .disabled(appModel.session.currentURL == nil || appModel.session.isAudioOnly)

                Button(ScenaLocalized.menuActualVideoSize) {
                    appModel.fitWindowToVideoWithOSD(policy: .scale1x)
                }
                .keyboardShortcut("1", modifiers: [.command, .option])
                .disabled(appModel.session.currentURL == nil || appModel.session.isAudioOnly)

                Button(ScenaLocalized.menuDoubleVideoSize) {
                    appModel.fitWindowToVideoWithOSD(policy: .scale2x)
                }
                .keyboardShortcut("2", modifiers: [.command, .option])
                .disabled(appModel.session.currentURL == nil || appModel.session.isAudioOnly)

                Toggle(
                    ScenaLocalized.menuAutoCropBlackBars,
                    isOn: Binding(
                        get: { appModel.autoCropBlackBars },
                        set: { appModel.setAutoCropBlackBarsWithOSD($0) }
                    )
                )
            }
        }

        CommandMenu(ScenaLocalized.menuNavigate) {
            Section {
                Button(ScenaLocalized.trayShowWindow) {
                    ScenaAppDelegate.cancelQuitProtectionArm()
                    openWindow(id: "main")
                    NSApp?.unhide(nil)
                    NSApp?.activate(ignoringOtherApps: true)
                    if let win = ScenaIconPresenceController.preferredMainWindow(in: NSApp?.windows ?? []) {
                        if win.isMiniaturized { win.deminiaturize(nil) }
                        win.makeKeyAndOrderFront(nil)
                    }
                }
                .keyboardShortcut("0", modifiers: [.shift, .command])

                Button(ScenaLocalized.navToggleSidebar) {
                    appModel.toggleSidebar()
                }
                .keyboardShortcut("s", modifiers: [.option, .command])

                Button(ScenaLocalized.navInspector) {
                    appModel.toggleInspector()
                }
                .keyboardShortcut("i", modifiers: .command)

                Button(appModel.isSecretModeRevealed ? ScenaLocalized.navHideSecretPlugins : ScenaLocalized.navRevealSecretPlugins) {
                    appModel.toggleSecretModeRevealed()
                }
                .keyboardShortcut("h", modifiers: [.command, .option, .shift])

                Button(ScenaLocalized.webChannelReload) {
                    appModel.reloadActiveRoute()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!appModel.canReloadActiveRoute)

                Button(ScenaLocalized.navNowPlaying) {
                    appModel.selectCinema()
                }
                .keyboardShortcut("p", modifiers: [.shift, .command])
                .disabled(appModel.session.currentURL == nil)
            }

            Section {
                let shortcuts = appModel.visibleSidebarShortcuts
                ForEach(1...9, id: \.self) { slot in
                    let target = shortcuts.first(where: { $0.slot == slot })
                    Button(target?.title ?? ScenaLocalized.menuSlot(slot)) {
                        if let target {
                            appModel.handleSidebarSelection(target.sidebarID)
                        }
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(slot)")), modifiers: .command)
                    .disabled(target == nil)
                }

                Button(ScenaLocalized.webChannelBack) {
                    appModel.navigateBack()
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!appModel.canNavigateBack)

                Button(ScenaLocalized.webChannelForward) {
                    appModel.navigateForward()
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!appModel.canNavigateForward)

                Button(ScenaLocalized.menuFindInPage) {
                    if appModel.theaterRoute == .webChannel, let id = appModel.activeWebChannelDescriptor?.id {
                        appModel.webChannelPool.toggleFindBar(for: id)
                    } else {
                        NotificationCenter.default.post(name: Notification.Name("ScenaFocusSearch"), object: nil)
                    }
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(appModel.theaterRoute != .webChannel && appModel.workspaceMode != .library && appModel.workspaceMode != .recentlyWatched)
            }

            if appModel.theaterRoute == .webChannel {
                Section {
                    Button(ScenaLocalized.menuZoomIn) {
                        if let id = appModel.activeWebChannelDescriptor?.id {
                            appModel.webChannelPool.adjustZoom(by: 0.1, for: id)
                        }
                    }
                    .keyboardShortcut("=", modifiers: .command)

                    Button(ScenaLocalized.menuZoomOut) {
                        if let id = appModel.activeWebChannelDescriptor?.id {
                            appModel.webChannelPool.adjustZoom(by: -0.1, for: id)
                        }
                    }
                    .keyboardShortcut("-", modifiers: .command)

                    Button(ScenaLocalized.menuActualSize) {
                        if let id = appModel.activeWebChannelDescriptor?.id {
                            appModel.webChannelPool.resetZoom(for: id)
                        }
                    }
                    .keyboardShortcut("0", modifiers: .command)

                    Button(ScenaLocalized.webChannelCopyLink) {
                        if let desc = appModel.activeWebChannelDescriptor {
                            appModel.webChannelPool.copyCurrentURL(for: desc)
                        }
                    }
                    .keyboardShortcut("l", modifiers: .command)
                }
            }
        }

        CommandMenu(ScenaLocalized.menuPlayback) {
            let menuState = appModel.playbackMenuState
            Section {
                Button(menuState.playPauseTitle) {
                    appModel.playPauseActiveSource()
                }
                .disabled(!menuState.canTogglePlayPause)

                Button(menuState.muteTitle) {
                    appModel.toggleActiveSourceMute()
                }

                Button(ScenaLocalized.actionSkipBack) {
                    appModel.skipWithOSD(by: -10)
                }
                .disabled(!menuState.hasCinemaMedia)

                Button(ScenaLocalized.actionSkipForward) {
                    appModel.skipWithOSD(by: 10)
                }
                .disabled(!menuState.hasCinemaMedia)

                Button(ScenaLocalized.playbackFrameBack) {
                    appModel.stepFrameWithOSD(by: -1)
                }
                .disabled(!menuState.hasCinemaMedia)

                Button(ScenaLocalized.playbackFrameForward) {
                    appModel.stepFrameWithOSD(by: 1)
                }
                .disabled(!menuState.hasCinemaMedia)

                Menu(ScenaLocalized.playbackSpeed) {
                    ForEach(PlaybackRatePreset.all, id: \.self) { preset in
                        Button {
                            appModel.session.setRate(preset)
                            appModel.showOSD(systemImage: "speedometer", text: PlaybackRatePreset.label(for: preset))
                        } label: {
                            if abs(appModel.session.rate - preset) < 0.01 {
                                Label(PlaybackRatePreset.label(for: preset), systemImage: "checkmark")
                            } else {
                                Text(PlaybackRatePreset.label(for: preset))
                            }
                        }
                    }
                }
                .disabled(!menuState.hasCinemaMedia)
            }

            Section {
                Menu(ScenaLocalized.audioOutputDevice) {
                    Section {
                        Button {
                            appModel.selectAudioOutputDevice(uid: nil)
                        } label: {
                            if appModel.audioOutputDeviceManager.selectedDeviceUID == nil {
                                Label(ScenaLocalized.audioOutputSystemDefault, systemImage: "checkmark")
                            } else {
                                Text(ScenaLocalized.audioOutputSystemDefault)
                            }
                        }
                    }
                    if !appModel.audioOutputDeviceManager.devices.isEmpty {
                        Section {
                            ForEach(appModel.audioOutputDeviceManager.devices) { device in
                                Button {
                                    appModel.selectAudioOutputDevice(uid: device.uid)
                                } label: {
                                    if appModel.audioOutputDeviceManager.selectedDeviceUID == device.uid {
                                        Label(device.name, systemImage: "checkmark")
                                    } else {
                                        Text(device.name)
                                    }
                                }
                            }
                        }
                    }
                    Section {
                        Text(ScenaLocalized.audioOutputWebChannelNote)
                    }
                }
            }

            Section {
                Menu(ScenaLocalized.audioMenuTitle) {
                    if appModel.session.audioTracks.isEmpty {
                        Text(ScenaLocalized.audioNone)
                    } else {
                        ForEach(appModel.session.audioTracks) { track in
                            Button {
                                appModel.session.selectAudioTrack(track.id)
                            } label: {
                                if track.isSelected {
                                    Label(track.displayName, systemImage: "checkmark")
                                } else {
                                    Text(track.displayName)
                                }
                            }
                        }
                    }
                }
                .disabled(!menuState.hasCinemaMedia)

                Menu(ScenaLocalized.subtitleMenuTitle) {
                    Section {
                        Menu(ScenaLocalized.subtitlePrimarySection) {
                            Button {
                                appModel.session.selectSubtitle(.off)
                                appModel.showOSD(systemImage: "captions.bubble", text: ScenaLocalized.osdSubtitlesOff)
                            } label: {
                                if appModel.session.subtitleSelection == .off {
                                    Label(ScenaLocalized.subtitleOff, systemImage: "checkmark")
                                } else {
                                    Text(ScenaLocalized.subtitleOff)
                                }
                            }

                            if !appModel.session.embeddedSubtitles.isEmpty {
                                Section(ScenaLocalized.subtitleEmbeddedSection) {
                                    ForEach(appModel.session.embeddedSubtitles) { track in
                                        Button {
                                            appModel.session.selectSubtitle(.embedded(track.id))
                                            appModel.showOSD(systemImage: "captions.bubble.fill", text: track.displayName)
                                        } label: {
                                            if appModel.session.subtitleSelection == .embedded(track.id) {
                                                Label(track.displayName, systemImage: "checkmark")
                                            } else {
                                                Text(track.displayName)
                                            }
                                        }
                                    }
                                }
                            }

                            if !appModel.session.externalSubtitles.isEmpty {
                                Section(ScenaLocalized.subtitleExternalSection) {
                                    ForEach(appModel.session.externalSubtitles) { track in
                                        Button {
                                            appModel.session.selectSubtitle(.external(track.id))
                                            appModel.showOSD(systemImage: "captions.bubble.fill", text: track.displayName)
                                        } label: {
                                            if appModel.session.subtitleSelection == .external(track.id) {
                                                Label(track.displayName, systemImage: "checkmark")
                                            } else {
                                                Text(track.displayName)
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        Menu(ScenaLocalized.subtitleSecondarySection) {
                            Section {
                                Button {
                                    appModel.session.selectSecondarySubtitle(.off)
                                } label: {
                                    if appModel.session.secondarySubtitleSelection == .off {
                                        Label(ScenaLocalized.subtitleOff, systemImage: "checkmark")
                                    } else {
                                        Text(ScenaLocalized.subtitleOff)
                                    }
                                }

                                if !appModel.session.embeddedSubtitles.isEmpty {
                                    Section(ScenaLocalized.subtitleEmbeddedSection) {
                                        ForEach(appModel.session.embeddedSubtitles) { track in
                                            Button {
                                                appModel.session.selectSecondarySubtitle(.embedded(track.id))
                                            } label: {
                                                if appModel.session.secondarySubtitleSelection == .embedded(track.id) {
                                                    Label(track.displayName, systemImage: "checkmark")
                                                } else {
                                                    Text(track.displayName)
                                                }
                                            }
                                        }
                                    }
                                }

                                if !appModel.session.externalSubtitles.isEmpty {
                                    Section(ScenaLocalized.subtitleExternalSection) {
                                        ForEach(appModel.session.externalSubtitles) { track in
                                            Button {
                                                appModel.session.selectSecondarySubtitle(.external(track.id))
                                            } label: {
                                                if appModel.session.secondarySubtitleSelection == .external(track.id) {
                                                    Label(track.displayName, systemImage: "checkmark")
                                                } else {
                                                    Text(track.displayName)
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            if let warning = appModel.session.secondarySubtitleWarning {
                                Section {
                                    Text(warning)
                                }
                            }
                        }
                    }

                    Section {
                        Button(ScenaLocalized.subtitleLoadFile) {
                            appModel.promptLoadSubtitle()
                        }
                        .disabled(appModel.session.currentURL == nil)
                    }

                    Section {
                        Button(ScenaLocalized.subtitleDelayMinus) {
                            appModel.adjustSubtitleOffsetWithOSD(by: -0.5)
                        }
                        .disabled(!menuState.canAdjustSubtitleDelay)

                        Button(ScenaLocalized.subtitleDelayPlus) {
                            appModel.adjustSubtitleOffsetWithOSD(by: 0.5)
                        }
                        .disabled(!menuState.canAdjustSubtitleDelay)

                        Button(ScenaLocalized.subtitleDelayReset) {
                            appModel.resetSubtitleOffsetWithOSD()
                        }
                        .disabled(abs(appModel.session.subtitleOffset) < 0.005)

                        Menu(ScenaLocalized.subtitleSecondaryOffsetLabel) {
                            Button(ScenaLocalized.subtitleDelayMinus) {
                                appModel.adjustSecondarySubtitleOffsetWithOSD(by: -0.5)
                            }
                            Button(ScenaLocalized.subtitleDelayPlus) {
                                appModel.adjustSecondarySubtitleOffsetWithOSD(by: 0.5)
                            }
                            Button(ScenaLocalized.subtitleDelayReset) {
                                appModel.resetSecondarySubtitleOffsetWithOSD()
                            }
                            .disabled(abs(appModel.session.secondarySubtitleOffset) < 0.005)
                        }
                        .disabled(!appModel.session.secondarySubtitleSelection.isActive)
                    }

                    Section {
                        Button(ScenaLocalized.subtitleSmallerText) {
                            appModel.adjustSubtitleFontSize(by: -2)
                        }
                        .keyboardShortcut("-", modifiers: [.command, .option])

                        Button(ScenaLocalized.subtitleLargerText) {
                            appModel.adjustSubtitleFontSize(by: 2)
                        }
                        .keyboardShortcut("=", modifiers: [.command, .option])

                        Button(ScenaLocalized.subtitleResetSize) {
                            appModel.resetSubtitleFontSize()
                        }
                    }

                    Section {
                        Button(ScenaLocalized.subtitleOpenSettings) {
                            appModel.selectedSettingsTab = .playback
                            openSettings()
                        }
                    }
                }
                .disabled(!menuState.hasCinemaMedia)

                Button(ScenaLocalized.subtitleLoadFile) {
                    appModel.promptLoadSubtitle()
                }
                .keyboardShortcut("t", modifiers: [.shift, .command])
                .disabled(appModel.session.currentURL == nil)
            }

            Section {
                Button(ScenaLocalized.queuePrevious) {
                    appModel.playPreviousInQueue()
                }
                .disabled(!appModel.session.queue.hasPrevious)

                Button(ScenaLocalized.queueNext) {
                    appModel.playNextInQueue()
                }
                .disabled(!appModel.session.queue.hasNext)

                Button(ScenaLocalized.chaptersPrevious) {
                    appModel.previousChapterWithOSD()
                }
                .disabled(appModel.session.chapters.isEmpty)

                Button(ScenaLocalized.chaptersNext) {
                    appModel.nextChapterWithOSD()
                }
                .disabled(appModel.session.chapters.isEmpty)

                Menu(ScenaLocalized.abLoopSectionTitle) {
                    Button(ScenaLocalized.abLoopSetA) {
                        appModel.setLoopPointAWithOSD()
                    }
                    Button(ScenaLocalized.abLoopSetB) {
                        appModel.setLoopPointBWithOSD()
                    }
                    .disabled(appModel.session.abLoop.pointA == nil)
                    Button(ScenaLocalized.abLoopClear) {
                        appModel.clearABLoopWithOSD()
                    }
                    .disabled(appModel.session.abLoop.pointA == nil && appModel.session.abLoop.pointB == nil)
                }
                .disabled(appModel.session.currentURL == nil)

                Menu(ScenaLocalized.transformSectionTitle) {
                    Section {
                        ForEach(AspectMode.allCases) { mode in
                            Button {
                                appModel.session.videoTransform.aspect = mode
                            } label: {
                                if appModel.session.videoTransform.aspect == mode {
                                    Label(mode.displayName, systemImage: "checkmark")
                                } else {
                                    Text(mode.displayName)
                                }
                            }
                        }
                    }
                    Section {
                        Button(ScenaLocalized.transformRotate) {
                            appModel.session.rotateVideoClockwise()
                        }
                        Button(ScenaLocalized.transformFlipH) {
                            appModel.session.videoTransform.flipH.toggle()
                        }
                        Button(ScenaLocalized.transformFlipV) {
                            appModel.session.videoTransform.flipV.toggle()
                        }
                    }
                    Section {
                        Button(ScenaLocalized.transformReset) {
                            appModel.session.resetVideoTransform()
                        }
                        .disabled(appModel.session.videoTransform.isIdentity)
                    }
                }
                .disabled(appModel.session.currentURL == nil)

                Button(ScenaLocalized.screenshotSave) {
                    appModel.captureFrameScreenshot(copyToClipboard: false)
                }
                .keyboardShortcut("s", modifiers: [.shift, .command])
                .disabled(appModel.session.currentURL?.isFileURL != true || appModel.session.isAudioOnly)

                Button(ScenaLocalized.screenshotCopy) {
                    appModel.captureFrameScreenshot(copyToClipboard: true)
                }
                .keyboardShortcut("s", modifiers: [.control, .shift, .command])
                .disabled(appModel.session.currentURL?.isFileURL != true || appModel.session.isAudioOnly)
            }

            Section {
                Menu(ScenaLocalized.queueRepeat) {
                    ForEach(PlaybackRepeatMode.allCases) { mode in
                        Button {
                            appModel.session.repeatMode = mode
                        } label: {
                            let label: String = switch mode {
                            case .off: ScenaLocalized.queueRepeatOff
                            case .all: ScenaLocalized.queueRepeatAll
                            case .one: ScenaLocalized.queueRepeatOne
                            }
                            if appModel.session.repeatMode == mode {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                }

                Toggle(
                    ScenaLocalized.queueShuffle,
                    isOn: Binding(
                        get: { appModel.session.queue.shuffleEnabled },
                        set: { appModel.session.queue.setShuffleEnabled($0) }
                    )
                )

                Menu(ScenaLocalized.sleepTimerTitle) {
                    ForEach(SleepTimerPreset.menuPresets) { preset in
                        Button {
                            appModel.setSleepTimerPreset(preset)
                        } label: {
                            if appModel.sleepTimer.activePreset == preset {
                                Label(appModel.sleepTimerOSDLabel(for: preset), systemImage: "checkmark")
                            } else {
                                Text(appModel.sleepTimerOSDLabel(for: preset))
                            }
                        }
                    }
                }
            }

            Section {
                Button(ScenaLocalized.navMiniPlayer) {
                    openWindow(id: "mini-player")
                }
                .keyboardShortcut("m", modifiers: [.shift, .command])
            }
        }

        CommandGroup(before: .windowList) {
            Section {
                Button(ScenaLocalized.trayShowWindow) {
                    ScenaAppDelegate.cancelQuitProtectionArm()
                    openWindow(id: "main")
                    NSApp?.unhide(nil)
                    NSApp?.activate(ignoringOtherApps: true)
                    if let win = ScenaIconPresenceController.preferredMainWindow(in: NSApp?.windows ?? []) {
                        if win.isMiniaturized { win.deminiaturize(nil) }
                        win.makeKeyAndOrderFront(nil)
                    }
                }
                Button(ScenaLocalized.navMiniPlayer) {
                    openWindow(id: "mini-player")
                }
            }
        }

        CommandGroup(replacing: .help) {
            Button(ScenaLocalized.shortcutsMenuItem) {
                openWindow(id: "keyboard-shortcuts")
            }
            .keyboardShortcut("/", modifiers: .command)
        }
    }
}
