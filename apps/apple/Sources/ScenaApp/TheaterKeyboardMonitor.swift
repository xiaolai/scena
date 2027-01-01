import AppKit
import Foundation
import WebKit

public enum TheaterKeyScope: Equatable, Sendable {
    case none
    case cinema
    case miniPlayer
    case tubeWall
}

/// Single scoped local `.keyDown` monitor for Cinema & Mini-Player playback shortcuts.
/// Skips sheets, modals, text inputs (`NSTextView`/`NSTextField`), `WKWebView`, and CJK IME composition.
@MainActor
final class TheaterKeyboardMonitor {
    private var monitorToken: Any?
    private let resolveScope: @MainActor (NSWindow?) -> TheaterKeyScope
    private let onAction: @MainActor (TheaterKeyAction, NSWindow?) -> Bool

    enum TheaterKeyAction: Equatable {
        case togglePlayPause
        case skip(Double)
        case adjustVolume(Double)
        case toggleMute
        case toggleFullScreen
        case escape
        case adjustSpeed(Double)
        case adjustSubtitleDelay(Double)
        case stepFrame(Int)
        case seekFraction(Double)
        case toggleSubtitles
        case nextQueueItem
        case previousQueueItem
        case nextChapter
        case previousChapter
        case setLoopA
        case setLoopB
        case clearABLoop
        case fitWindowToVideo
        case actualVideoSize
        case doubleVideoSize
        case toggleAutoCropBlackBars
        case wallNextCut
        case wallToggleFavorite
        case wallBookmarkMoment
        case wallUndoTrash
        case wallRequestTrashHero
    }

    init(
        resolveScope: @escaping @MainActor (NSWindow?) -> TheaterKeyScope,
        onAction: @escaping @MainActor (TheaterKeyAction, NSWindow?) -> Bool
    ) {
        self.resolveScope = resolveScope
        self.onAction = onAction
    }

    func start() {
        guard monitorToken == nil else { return }
        monitorToken = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                self?.handle(event: event) ?? false
            }
            return consumed ? nil : event
        }
    }

    func stop() {
        if let token = monitorToken {
            NSEvent.removeMonitor(token)
            monitorToken = nil
        }
    }

    func handle(event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // Never intercept unexpected Option/Control combos (allow Cmd+Opt+Delete on .tubeWall).
        if mods.contains(.control) {
            return false
        }
        if mods.contains(.option) && mods != [.command, .option] {
            return false
        }
        if mods.contains(.command) && mods.contains(.shift) {
            return false
        }

        // Skip while any modal dialog is active
        if NSApp?.modalWindow != nil {
            return false
        }

        let targetWindow = event.window ?? NSApp?.keyWindow ?? NSApp?.mainWindow
        guard let window = targetWindow else { return false }

        // Skip sheets and windows hosting an active sheet
        if window.sheetParent != nil || window.attachedSheet != nil {
            return false
        }

        // Skip text editing, WKWebView content, and active CJK IME marked text
        if Self.shouldPassThroughToResponder(window.firstResponder) {
            return false
        }

        // Preserve Space activation on focused interactive controls and lists.
        if event.keyCode == 49, Self.shouldPassThroughSpace(to: window.firstResponder) {
            return false
        }

        let scope = resolveScope(window)
        guard scope != .none else { return false }

        guard let action = Self.mapEvent(event, scope: scope) else {
            return false
        }
        return onAction(action, window)
    }

    static func shouldPassThroughSpace(to responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        return responder is NSButton
            || responder is NSControl
            || responder is NSTableView
            || responder is NSOutlineView
    }

    static func shouldPassThroughToResponder(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        if responder is NSTextView || responder is NSTextField {
            return true
        }
        if (responder as? NSTextInputClient)?.hasMarkedText() == true {
            return true
        }
        if let view = responder as? NSView {
            var current: NSView? = view
            while let node = current {
                if node is WKWebView || NSStringFromClass(type(of: node)).contains("WKWebView") {
                    return true
                }
                if node is NSTextView || node is NSTextField {
                    return true
                }
                current = node.superview
            }
        }
        return false
    }

    static func mapEvent(_ event: NSEvent, scope: TheaterKeyScope) -> TheaterKeyAction? {
        guard scope != .none else { return nil }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        if mods == .command {
            if scope == .cinema {
                switch event.keyCode {
                case 123: return .previousQueueItem // Cmd+Left
                case 124: return .nextQueueItem     // Cmd+Right
                default: return nil
                }
            }
            if scope == .tubeWall {
                if event.charactersIgnoringModifiers?.lowercased() == "z" { return .wallUndoTrash } // Cmd+Z
                return nil
            }
            return nil
        }

        if mods == [.command, .option] {
            if scope == .tubeWall {
                if event.keyCode == 51 || event.keyCode == 117 { // Cmd+Opt+Delete
                    return .wallRequestTrashHero
                }
                return nil
            }
            if scope == .cinema || scope == .miniPlayer {
                let char = event.charactersIgnoringModifiers
                if event.keyCode == 18 || char == "1" { return .actualVideoSize } // Cmd+Opt+1
                if event.keyCode == 19 || char == "2" { return .doubleVideoSize } // Cmd+Opt+2
            }
            return nil
        }

        if mods == .shift {
            guard scope == .cinema || scope == .miniPlayer else { return nil }
            let lowerChar = event.charactersIgnoringModifiers?.lowercased()
            if event.keyCode == 3 || lowerChar == "f" {
                return .fitWindowToVideo // Shift+F
            }
            guard scope == .cinema else { return nil }
            switch event.keyCode {
            case 33: return .previousChapter // Shift+[
            case 30: return .nextChapter     // Shift+]
            default: break
            }
            guard let chars = lowerChar, chars.count == 1 else {
                return nil
            }
            switch chars {
            case "a": return .setLoopA
            case "b": return .setLoopB
            case "c": return .toggleAutoCropBlackBars
            case "x": return .clearABLoop
            case "[", "{": return .previousChapter
            case "]", "}": return .nextChapter
            default: return nil
            }
        }

        guard mods.isEmpty else { return nil }

        switch event.keyCode {
        case 49: // Space
            return .togglePlayPause
        case 123: // Left Arrow
            return scope == .tubeWall ? nil : .skip(-10)
        case 124: // Right Arrow
            return scope == .tubeWall ? nil : .skip(10)
        case 126: // Up Arrow
            return scope == .tubeWall ? nil : .adjustVolume(0.05)
        case 125: // Down Arrow
            return scope == .tubeWall ? nil : .adjustVolume(-0.05)
        case 53: // Escape
            return scope == .tubeWall ? nil : .escape
        default:
            break
        }

        guard let chars = event.charactersIgnoringModifiers?.lowercased(), chars.count == 1 else {
            return nil
        }

        switch scope {
        case .none:
            return nil
        case .miniPlayer:
            switch chars {
            case "m": return .toggleMute
            case "[": return .adjustSpeed(-0.25)
            case "]": return .adjustSpeed(0.25)
            case "s": return .toggleSubtitles
            case "0", "1", "2", "3", "4", "5", "6", "7", "8", "9":
                if let digit = Int(chars) {
                    return .seekFraction(Double(digit) * 0.1)
                }
                return nil
            default: return nil
            }
        case .tubeWall:
            switch chars {
            case "n": return .wallNextCut
            case "l": return .wallToggleFavorite
            case "b": return .wallBookmarkMoment
            default: return nil
            }
        case .cinema:
            switch chars {
            case "k": return .togglePlayPause
            case "j": return .skip(-10)
            case "l": return .skip(10)
            case "m": return .toggleMute
            case "f": return .toggleFullScreen
            case "[": return .adjustSpeed(-0.25)
            case "]": return .adjustSpeed(0.25)
            case ",": return .stepFrame(-1)
            case ".": return .stepFrame(1)
            case "s": return .toggleSubtitles
            case "g": return .adjustSubtitleDelay(-0.1)
            case "h": return .adjustSubtitleDelay(0.1)
            case "0", "1", "2", "3", "4", "5", "6", "7", "8", "9":
                if let digit = Int(chars) {
                    return .seekFraction(Double(digit) * 0.1)
                }
                return nil
            default:
                return nil
            }
        }
    }
}
