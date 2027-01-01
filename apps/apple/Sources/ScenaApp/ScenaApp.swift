import AppKit
import Foundation
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import StreamingChannelsPlugin
import SwiftUI
import WebChannelCore

@main
enum ScenaMain {
    @MainActor
    static func main() {
        if let exitCode = CLIRunner.runIfRequested(arguments: CommandLine.arguments) {
            exit(exitCode)
        }
        ScenaSwiftUIApp.main()
    }
}

@MainActor
private final class QuitProtectionHUDPanel: NSPanel {
    private let label: NSTextField

    init() {
        self.label = NSTextField(labelWithString: ScenaLocalized.quitProtectionHudHint)
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: ScenaTokens.FontSize.body, weight: .medium)
        label.textColor = .labelColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: ScenaTokens.Space.lg),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -ScenaTokens.Space.lg),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: ScenaTokens.Space.md),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -ScenaTokens.Space.md)
        ])

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = ScenaTokens.Radius.lg
            glass.style = .regular
            glass.contentView = container
            contentView = glass
        } else {
            let effect = NSVisualEffectView()
            effect.material = .hudWindow
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = ScenaTokens.Radius.lg
            effect.layer?.cornerCurve = .continuous
            effect.layer?.masksToBounds = true
            effect.layer?.borderWidth = 1
            effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(ScenaTokens.Opacity.hairline).cgColor
            effect.addSubview(container)
            NSLayoutConstraint.activate([
                container.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
                container.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
                container.topAnchor.constraint(equalTo: effect.topAnchor),
                container.bottomAnchor.constraint(equalTo: effect.bottomAnchor)
            ])
            contentView = effect
        }
    }

    func show(hint: String) {
        label.stringValue = hint
        if let contentView {
            contentView.layoutSubtreeIfNeeded()
            let size = contentView.fittingSize
            let targetScreen = ScenaIconPresenceController.preferredMainWindow(in: NSApp?.windows ?? [])?.screen
                ?? NSScreen.main
                ?? NSScreen.screens.first
            if let screen = targetScreen {
                let vf = screen.visibleFrame
                let origin = NSPoint(
                    x: vf.midX - size.width / 2,
                    y: vf.minY + ScenaTokens.Space.xl * 5
                )
                setFrame(NSRect(origin: origin, size: size), display: true)
            } else {
                setContentSize(size)
            }
        }
        orderFrontRegardless()
    }

    func dismiss() {
        orderOut(nil)
    }
}

@MainActor
final class ScenaAppDelegate: NSObject, NSApplicationDelegate {
    private static weak var boundModel: AppModel?
    private static weak var sharedDelegate: ScenaAppDelegate?
    private static var openMainWindowFallback: (() -> Void)?
    lazy var iconPresence = ScenaIconPresenceController()
    let updater = SparkleUpdaterController()
    var trayIconState: TrayIconState { iconPresence.trayIconState }
    private var quitProtection = QuitProtectionPolicy()
    private var quitArmGeneration: UInt64 = 0
    private var quitArmTask: Task<Void, Never>?
    private var quitHUDPanel: QuitProtectionHUDPanel?
    private var pendingFullScreenHideIDs: Set<ObjectIdentifier> = []
    private var fullScreenExitObservers: [ObjectIdentifier: NSObjectProtocol] = [:]

    override init() {
        super.init()
        Self.sharedDelegate = self
    }

    static func bind(_ model: AppModel) {
        boundModel = model
        sharedDelegate?.iconPresence.bind(appModel: model)
    }

    static func setOpenMainWindowFallback(_ handler: @escaping () -> Void) {
        openMainWindowFallback = handler
        sharedDelegate?.iconPresence.setOpenMainWindowFallback(handler)
    }

    static func isMiniPlayerWindow(_ window: NSWindow) -> Bool {
        let id = window.identifier?.rawValue.lowercased() ?? ""
        return id.contains("mini-player") || window.title == ScenaLocalized.navMiniPlayer
    }

    static func isStandardScenaWindow(_ window: NSWindow) -> Bool {
        guard !(window is NSPanel) else {
            return false
        }
        let isMiniPlayer = isMiniPlayerWindow(window)
        guard (window.level == .normal || (isMiniPlayer && window.level == .floating)),
              window.styleMask.contains(.titled),
              (window.canBecomeMain || window.canBecomeKey) else {
            return false
        }
        let id = window.identifier?.rawValue.lowercased() ?? ""
        if id.contains("tray-popover-preview") {
            return false
        }
        if isMiniPlayer {
            return true
        }
        if window === ScenaIconPresenceController.preferredMainWindow(in: NSApp?.windows ?? []) {
            return true
        }
        let allowedTokens = ["main", "mini-player", "settings", "keyboard-shortcuts", "web-auth-popup"]
        return allowedTokens.contains(where: { id.contains($0) })
            || window.title == ScenaLocalized.appName
            || window.title == ScenaLocalized.shortcutsTitle
    }

    private func visibleStandardWindows(excluding excluded: NSWindow? = nil) -> [NSWindow] {
        (NSApp?.windows ?? []).filter { win in
            win !== excluded
                && win.isVisible
                && !pendingFullScreenHideIDs.contains(ObjectIdentifier(win))
                && Self.isStandardScenaWindow(win)
        }
    }

    private func hideStandardWindow(_ window: NSWindow) {
        let winID = ObjectIdentifier(window)
        if window.styleMask.contains(.fullScreen) {
            pendingFullScreenHideIDs.insert(winID)
            if fullScreenExitObservers[winID] == nil {
                let observer = NotificationCenter.default.addObserver(
                    forName: NSWindow.didExitFullScreenNotification,
                    object: window,
                    queue: .main
                ) { [weak self, weak window] _ in
                    Task { @MainActor [weak self, weak window] in
                        guard let self else { return }
                        if let obs = self.fullScreenExitObservers.removeValue(forKey: winID) {
                            NotificationCenter.default.removeObserver(obs)
                        }
                        guard self.pendingFullScreenHideIDs.remove(winID) != nil,
                              let window else {
                            return
                        }
                        window.orderOut(nil)
                        if self.pendingFullScreenHideIDs.isEmpty,
                           self.visibleStandardWindows().isEmpty,
                           self.quitArmTask == nil,
                           !self.quitProtection.isArmed(at: ProcessInfo.processInfo.systemUptime) {
                            NSApp?.hide(nil)
                        }
                    }
                }
                fullScreenExitObservers[winID] = observer
            }
            window.toggleFullScreen(nil)
        } else {
            window.orderOut(nil)
        }
    }

    private func cancelArm() {
        quitArmGeneration &+= 1
        quitArmTask?.cancel()
        quitArmTask = nil
        quitProtection.reset()
        quitHUDPanel?.dismiss()
        pendingFullScreenHideIDs.removeAll()
        for (_, obs) in fullScreenExitObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        fullScreenExitObservers.removeAll()
    }

    static func cancelQuitProtectionArm() {
        sharedDelegate?.cancelArm()
    }

    static func quitImmediately() {
        _ = sharedDelegate?.quitProtection.handleMenuQuit()
        sharedDelegate?.cancelArm()
        NSApp?.terminate(nil)
    }

    static func handleKeyboardQuit() {
        sharedDelegate?.performKeyboardQuit()
    }

    private func performKeyboardQuit() {
        let now = ProcessInfo.processInfo.systemUptime
        switch quitProtection.handleKeyboardQuit(now: now) {
        case .quitNow:
            cancelArm()
            NSApp?.terminate(nil)

        case .hideToTrayAndArm(let windowSeconds):
            // 1. Hide all visible standard Scena windows (never touching menu bar or HUD panels).
            let windowsToHide = visibleStandardWindows()
            for win in windowsToHide {
                hideStandardWindow(win)
            }
            // 2. Pause video while allowing audio/music/podcasts to keep playing in the tray.
            Self.boundModel?.handleMainWindowWillClose(hasVisibleMiniPlayer: false)
            // 3. Do NOT call NSApp.hide(nil) yet so a rapid 2nd Cmd+Q hits Scena.
            if quitHUDPanel == nil {
                quitHUDPanel = QuitProtectionHUDPanel()
            }
            let hudHint = (Self.boundModel?.showMenuBarIcon == false)
                ? ScenaLocalized.quitProtectionHudHintNoTray
                : ScenaLocalized.quitProtectionHudHint
            quitHUDPanel?.show(hint: hudHint)
            // 4. Arm expiry task; hide cleanly to yield focus only if no standard window is visible.
            quitArmTask?.cancel()
            quitArmGeneration &+= 1
            let generation = quitArmGeneration
            let sleepMs = max(1, Int((windowSeconds * 1000).rounded()))
            quitArmTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(sleepMs))
                } catch {
                    return
                }
                guard let self, self.quitArmGeneration == generation else { return }
                self.quitHUDPanel?.dismiss()
                self.quitProtection.reset()
                self.quitArmTask = nil
                if self.visibleStandardWindows().isEmpty, self.pendingFullScreenHideIDs.isEmpty {
                    NSApp?.hide(nil)
                }
            }
        }
    }

    static func handleCloseWindowCommand() {
        guard let keyWindow = NSApp?.keyWindow else { return }
        let windows = NSApp?.windows ?? []
        let mainWindow = ScenaIconPresenceController.preferredMainWindow(in: windows)
        if keyWindow === mainWindow {
            if boundModel?.closeToTray == false {
                keyWindow.performClose(nil)
                return
            }
            let hasVisibleMiniPlayer = windows.contains { win in
                win !== keyWindow && win.isVisible && (sharedDelegate == nil ? isStandardScenaWindow(win) : true) && isMiniPlayerWindow(win)
            }
            let wasFullScreen = keyWindow.styleMask.contains(.fullScreen)
            let hasOtherVisible = sharedDelegate?.visibleStandardWindows(excluding: keyWindow).isEmpty == false
            sharedDelegate?.hideStandardWindow(keyWindow)
            boundModel?.handleMainWindowWillClose(hasVisibleMiniPlayer: hasVisibleMiniPlayer)
            if !wasFullScreen && !hasOtherVisible {
                NSApp?.hide(nil)
            }
        } else {
            keyWindow.performClose(nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let fallback = Self.openMainWindowFallback {
            iconPresence.setOpenMainWindowFallback(fallback)
        }
        // Start Dock icon presence on the next runloop cycle and open the Window scene via its SwiftUI
        // menu item if macOS suppresses default presentation due to space-separated CLI flag arguments.
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            self.iconPresence.start(appModel: Self.boundModel)
            self.updater.startIfConfigured()
            for delayMs in [150, 350] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                if ScenaIconPresenceController.preferredMainWindow(in: NSApp.windows) != nil {
                    self.iconPresence.showMainWindow()
                    return
                }
            }
            if let openItem = NSApp.mainMenu?.items
                .compactMap(\.submenu)
                .flatMap(\.items)
                .first(where: { $0.title == ScenaLocalized.appName || ($0.keyEquivalent == "n" && $0.keyEquivalentModifierMask.contains(.command)) }),
               let action = openItem.action {
                NSApp.sendAction(action, to: openItem.target, from: openItem)
            }
            try? await Task.sleep(for: .milliseconds(150))
            self.iconPresence.showMainWindow()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(Self.boundModel?.closeToTray ?? true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Self.cancelQuitProtectionArm()
        iconPresence.handleApplicationReopen(hasVisibleWindows: flag)
        return true
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        guard let model = Self.boundModel else { return }
        model.openDroppedURLs(urls)
        iconPresence.showMainWindow()
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancelArm()
        Self.boundModel?.shutdown()
        ChildProcessRegistry.terminateAll()
        iconPresence.teardown()
    }
}

struct ScenaSwiftUIApp: App {
    @NSApplicationDelegateAdaptor(ScenaAppDelegate.self) private var appDelegate
    @State private var appModel: AppModel
    @AppStorage("miniPlayerAlwaysOnTop") private var miniPlayerAlwaysOnTop: Bool = ScenaTokens.Defaults.miniPlayerAlwaysOnTop

    init() {
        let model = AppModel()
        _appModel = State(initialValue: model)
        ScenaAppDelegate.bind(model)
    }

    var body: some Scene {
        Window(ScenaLocalized.appName, id: "main") {
            let minSize = appModel.effectiveMainWindowMinSize
            MainShellView(app: appModel)
                .environment(\.locale, appModel.uiLanguage.locale)
                .frame(
                    minWidth: minSize.width,
                    minHeight: minSize.height
                )
        }
        .defaultLaunchBehavior(.presented)
        .defaultSize(
            width: ScenaTokens.Space.windowDefaultWidth,
            height: ScenaTokens.Space.windowDefaultHeight
        )
        .windowToolbarStyle(.unified)
        .commands {
            TheaterCommands(appModel: appModel, updater: appDelegate.updater)
        }

        Window(ScenaLocalized.navMiniPlayer, id: "mini-player") {
            MiniPlayerView(app: appModel)
                .environment(\.locale, appModel.uiLanguage.locale)
                .preferredColorScheme(appModel.appearanceMode.colorScheme)
        }
        .windowToolbarStyle(.unifiedCompact)
        .windowBackgroundDragBehavior(.enabled)
        .defaultSize(
            width: ScenaTokens.Space.miniDefaultWidth,
            height: ScenaTokens.Space.miniDefaultHeight
        )
        .windowResizability(.contentMinSize)
        .windowLevel(miniPlayerAlwaysOnTop ? .floating : .normal)

        Settings {
            SettingsView(app: appModel, updater: appDelegate.updater)
                .environment(\.locale, appModel.uiLanguage.locale)
        }

        Window(ScenaLocalized.windowTrayPreview, id: "tray-popover-preview") {
            TrayPopoverView(app: appModel, updater: appDelegate.updater)
                .environment(\.locale, appModel.uiLanguage.locale)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)

        Window(ScenaLocalized.shortcutsTitle, id: "keyboard-shortcuts") {
            KeyboardShortcutsSheetView(languageRevision: appModel.languageRevision)
                .environment(\.locale, appModel.uiLanguage.locale)
                .preferredColorScheme(appModel.appearanceMode.colorScheme)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)

        WindowGroup(ScenaLocalized.appName, id: "web-auth-popup", for: UUID.self) { $popupID in
            if let popupID, let popup = appModel.webChannelPool.authPopup(id: popupID) {
                WebChannelAuthPopupView(popup: popup) {
                    appModel.webChannelPool.closeAuthPopup(id: popupID)
                }
                .preferredColorScheme(appModel.appearanceMode.colorScheme)
            } else {
                Color.clear
                    .frame(
                        width: ScenaTokens.Space.channelSettingsSheetWidth,
                        height: ScenaTokens.Space.channelSettingsSheetHeight
                    )
            }
        }
        .defaultSize(
            width: ScenaTokens.Space.channelSettingsSheetWidth,
            height: ScenaTokens.Space.settingsMinHeight
        )
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        MenuBarExtra(isInserted: $appModel.showMenuBarIcon) {
            TrayPopoverView(app: appModel, updater: appDelegate.updater)
                .environment(\.locale, appModel.uiLanguage.locale)
        } label: {
            TrayMenuBarLabel(trayIconState: appDelegate.trayIconState)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Isolated leaf label observing only `trayIconState.trayImage` so AppModel churn never invalidates `MenuBarExtra`.
private struct TrayMenuBarLabel: View {
    let trayIconState: TrayIconState

    var body: some View {
        Image(nsImage: trayIconState.trayImage)
            .accessibilityLabel(ScenaLocalized.appName)
    }
}

