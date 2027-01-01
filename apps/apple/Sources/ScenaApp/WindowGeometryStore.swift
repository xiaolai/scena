import AppKit
import Foundation
import SwiftUI

public struct PersistedWindowRect: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(_ rect: NSRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }

    public var nsRect: NSRect {
        NSRect(x: x, y: y, width: width, height: height)
    }
}

/// RAII token suppressing `WindowGeometryStore` writes while programmatic video aspect-fits run.
public final class WindowGeometrySuppressionToken: @unchecked Sendable {
    private let onRelease: () -> Void
    private let lock = NSLock()
    private var released = false

    init(onRelease: @escaping () -> Void) {
        self.onRelease = onRelease
    }

    public func release() {
        lock.lock()
        guard !released else {
            lock.unlock()
            return
        }
        released = true
        lock.unlock()
        onRelease()
    }

    deinit {
        release()
    }
}

/// Persists main window frame and Mini-Player origin with strict multi-display visibility clamping.
/// Guarantees windows never restore off-screen after monitor disconnects.
public final class WindowGeometryStore: @unchecked Sendable {
    public static let mainWindowKey = "windowGeometry.mainFrame"
    public static let miniPlayerKey = "windowGeometry.miniOrigin"
    public static let minVisibleWidth: CGFloat = 120
    public static let minVisibleHeight: CGFloat = 80

    private let defaults: UserDefaults
    private let suppressionLock = NSLock()
    private var suppressionDepth: Int = 0

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var isPersistenceSuppressed: Bool {
        suppressionLock.lock()
        defer { suppressionLock.unlock() }
        return suppressionDepth > 0
    }

    public func beginPersistenceSuppression() -> WindowGeometrySuppressionToken {
        suppressionLock.lock()
        suppressionDepth += 1
        suppressionLock.unlock()
        return WindowGeometrySuppressionToken { [weak self] in
            guard let self else { return }
            self.suppressionLock.lock()
            self.suppressionDepth = max(0, self.suppressionDepth - 1)
            self.suppressionLock.unlock()
        }
    }

    public func withPersistenceSuppressed<T>(_ body: () throws -> T) rethrows -> T {
        let token = beginPersistenceSuppression()
        defer { token.release() }
        return try body()
    }

    public static func clampedFrame(
        _ saved: NSRect,
        visibleScreens: [NSRect],
        mainScreenVisible: NSRect?,
        minSize: NSSize,
        fixedSize: NSSize? = nil
    ) -> NSRect {
        let fallbackScreen = mainScreenVisible ?? visibleScreens.first ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var targetSize = fixedSize ?? NSSize(
            width: max(minSize.width, saved.width.isFinite ? saved.width : minSize.width),
            height: max(minSize.height, saved.height.isFinite ? saved.height : minSize.height)
        )
        if fixedSize == nil {
            targetSize.width = min(targetSize.width, fallbackScreen.width)
            targetSize.height = min(targetSize.height, fallbackScreen.height)
        }
        let candidate = NSRect(origin: saved.origin, size: targetSize)
        guard candidate.origin.x.isFinite, candidate.origin.y.isFinite else {
            return centered(size: targetSize, in: fallbackScreen)
        }

        let screens = visibleScreens.isEmpty ? [fallbackScreen] : visibleScreens
        let hasSufficientIntersection = screens.contains { screen in
            let hit = candidate.intersection(screen)
            return !hit.isNull
                && hit.width >= min(Self.minVisibleWidth, candidate.width)
                && hit.height >= min(Self.minVisibleHeight, candidate.height)
        }
        if hasSufficientIntersection {
            return candidate
        }
        return centered(size: targetSize, in: fallbackScreen)
    }

    private static func centered(size: NSSize, in screen: NSRect) -> NSRect {
        let x = screen.midX - size.width / 2.0
        let y = screen.midY - size.height / 2.0
        return NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    public func saveMainFrame(_ frame: NSRect) {
        guard !isPersistenceSuppressed else { return }
        guard let data = try? JSONEncoder().encode(PersistedWindowRect(frame)) else { return }
        defaults.set(data, forKey: Self.mainWindowKey)
    }

    public func loadMainFrame(visibleScreens: [NSRect], mainScreenVisible: NSRect?, minSize: NSSize) -> NSRect? {
        guard let data = defaults.data(forKey: Self.mainWindowKey),
              let saved = try? JSONDecoder().decode(PersistedWindowRect.self, from: data) else {
            return nil
        }
        return Self.clampedFrame(
            saved.nsRect,
            visibleScreens: visibleScreens,
            mainScreenVisible: mainScreenVisible,
            minSize: minSize,
            fixedSize: nil
        )
    }

    public func saveMiniPlayerOrigin(_ origin: NSPoint, size: NSSize) {
        let rect = NSRect(origin: origin, size: size)
        guard let data = try? JSONEncoder().encode(PersistedWindowRect(rect)) else { return }
        defaults.set(data, forKey: Self.miniPlayerKey)
    }

    public func loadMiniPlayerFrame(visibleScreens: [NSRect], mainScreenVisible: NSRect?, fixedSize: NSSize) -> NSRect? {
        guard let data = defaults.data(forKey: Self.miniPlayerKey),
              let saved = try? JSONDecoder().decode(PersistedWindowRect.self, from: data) else {
            return nil
        }
        return Self.clampedFrame(
            saved.nsRect,
            visibleScreens: visibleScreens,
            mainScreenVisible: mainScreenVisible,
            minSize: fixedSize,
            fixedSize: fixedSize
        )
    }

    public func loadMiniPlayerResizableFrame(visibleScreens: [NSRect], mainScreenVisible: NSRect?, minSize: NSSize) -> NSRect? {
        guard let data = defaults.data(forKey: Self.miniPlayerKey),
              let saved = try? JSONDecoder().decode(PersistedWindowRect.self, from: data) else {
            return nil
        }
        return Self.clampedFrame(
            saved.nsRect,
            visibleScreens: visibleScreens,
            mainScreenVisible: mainScreenVisible,
            minSize: minSize,
            fixedSize: nil
        )
    }
}

/// Zero-visual-footprint SwiftUI bridge observing window move/resize via `NotificationCenter`
/// without replacing `NSWindow` or touching chrome styling.
struct WindowGeometryBridge: NSViewRepresentable {
    enum Kind {
        case main(minSize: NSSize)
        case miniPlayer(fixedSize: NSSize)
        case miniPlayerResizable(minSize: NSSize)
    }

    let store: WindowGeometryStore
    let kind: Kind
    var onWindowAttached: ((NSWindow) -> Void)?
    var shouldPersistFrame: ((NSWindow) -> Bool)?

    init(
        store: WindowGeometryStore,
        kind: Kind,
        onWindowAttached: ((NSWindow) -> Void)? = nil,
        shouldPersistFrame: ((NSWindow) -> Bool)? = nil
    ) {
        self.store = store
        self.kind = kind
        self.onWindowAttached = onWindowAttached
        self.shouldPersistFrame = shouldPersistFrame
    }

    func makeNSView(context: Context) -> BridgeView {
        let view = BridgeView(store: store, kind: kind)
        view.onWindowAttached = onWindowAttached
        view.shouldPersistFrame = shouldPersistFrame
        return view
    }

    func updateNSView(_ nsView: BridgeView, context: Context) {
        nsView.kind = kind
        nsView.onWindowAttached = onWindowAttached
        nsView.shouldPersistFrame = shouldPersistFrame
    }

    final class BridgeView: NSView {
        let store: WindowGeometryStore
        var kind: Kind
        var onWindowAttached: ((NSWindow) -> Void)?
        var shouldPersistFrame: ((NSWindow) -> Bool)?
        private var restored = false
        private weak var observedWindow: NSWindow?
        private var pendingSaveTask: Task<Void, Never>?
        static let saveDebounceDuration: Duration = .milliseconds(250)

        init(store: WindowGeometryStore, kind: Kind) {
            self.store = store
            self.kind = kind
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        deinit {
            pendingSaveTask?.cancel()
            NotificationCenter.default.removeObserver(self)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            if case .main = kind {
                ScenaIconPresenceController.registerMainWindow(window)
            }
            if observedWindow !== window {
                NotificationCenter.default.removeObserver(self)
                observedWindow = window
                let center = NotificationCenter.default
                center.addObserver(self, selector: #selector(handleFrameChange(_:)), name: NSWindow.didMoveNotification, object: window)
                center.addObserver(self, selector: #selector(handleFrameChange(_:)), name: NSWindow.didResizeNotification, object: window)
                center.addObserver(self, selector: #selector(handleFrameChange(_:)), name: NSWindow.willCloseNotification, object: window)
            }
            if !restored {
                restored = true
                restore(window)
            }
            onWindowAttached?(window)
        }

        private func restore(_ window: NSWindow) {
            let screens = NSScreen.screens.map(\.visibleFrame)
            let mainVisible = NSScreen.main?.visibleFrame
            switch kind {
            case .main(let minSize):
                if !window.styleMask.contains(.fullScreen),
                   let frame = store.loadMainFrame(visibleScreens: screens, mainScreenVisible: mainVisible, minSize: minSize) {
                    window.setFrame(frame, display: true)
                }
            case .miniPlayer(let fixedSize):
                if let frame = store.loadMiniPlayerFrame(visibleScreens: screens, mainScreenVisible: mainVisible, fixedSize: fixedSize) {
                    window.setFrameOrigin(frame.origin)
                }
            case .miniPlayerResizable(let minSize):
                if let frame = store.loadMiniPlayerResizableFrame(visibleScreens: screens, mainScreenVisible: mainVisible, minSize: minSize) {
                    window.setFrame(frame, display: true)
                }
            }
        }

        @objc private func handleFrameChange(_ notification: Notification) {
            guard let window = observedWindow, !window.styleMask.contains(.fullScreen) else { return }
            if notification.name == NSWindow.willCloseNotification {
                pendingSaveTask?.cancel()
                pendingSaveTask = nil
                flushFrame(for: window)
                if case .main = kind {
                    ScenaIconPresenceController.unregisterMainWindow(window)
                }
                return
            }
            pendingSaveTask?.cancel()
            pendingSaveTask = Task { @MainActor [weak self, weak window] in
                do {
                    try await Task.sleep(for: Self.saveDebounceDuration)
                } catch {
                    return
                }
                guard let self, let window, !Task.isCancelled else { return }
                self.flushFrame(for: window)
            }
        }

        private func flushFrame(for window: NSWindow) {
            guard !window.styleMask.contains(.fullScreen) else { return }
            guard !store.isPersistenceSuppressed else { return }
            if let shouldPersistFrame, !shouldPersistFrame(window) { return }
            switch kind {
            case .main:
                store.saveMainFrame(window.frame)
            case .miniPlayer(let fixedSize):
                store.saveMiniPlayerOrigin(window.frame.origin, size: fixedSize)
            case .miniPlayerResizable:
                store.saveMiniPlayerOrigin(window.frame.origin, size: window.frame.size)
            }
        }
    }
}
