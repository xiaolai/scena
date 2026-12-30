import AppKit
import RatingsCore
import ScenaDesignSystem
import WebKit

/// Keep IMDb IDs typed by the user in the native sheet, outside the Netflix page.
@MainActor
final class NetflixMatchEditor: NSObject, NSTextFieldDelegate {
    enum Choice: Equatable {
        case cancel, automatic, save(String)
    }

    private let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    private let alert = NSAlert()

    func controlTextDidChange(_ notification: Notification) {
        validate()
    }

    private func validate() {
        alert.buttons.first?.isEnabled = NetflixPosterRatings.parsedIMDbID(field.stringValue) != nil
    }

    static func present(view: WKWebView, title: String, current: String?, hasOverride: Bool) async -> Choice {
        guard let window = view.window, window.attachedSheet == nil else { return .cancel }
        let editor = NetflixMatchEditor()
        let alert = editor.alert
        alert.messageText = ScenaLocalized.netflixPosterEdit
        alert.informativeText = title + "\n\n" + ScenaLocalized.netflixPosterCorrectionHint
        alert.addButton(withTitle: ScenaLocalized.netflixPosterSave)
        alert.addButton(withTitle: ScenaLocalized.panelCancel).keyEquivalent = "\u{1b}"
        if hasOverride { alert.addButton(withTitle: ScenaLocalized.netflixPosterAutomatic) }
        editor.field.placeholderString = ScenaLocalized.libraryFixMatchIMDbID
        editor.field.setAccessibilityLabel(ScenaLocalized.libraryFixMatchIMDbID)
        editor.field.stringValue = current ?? ""
        editor.field.delegate = editor
        alert.accessoryView = editor.field
        alert.window.initialFirstResponder = editor.field
        editor.validate()
        let response = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor in
                if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .cancel) }
            }
        }
        switch response {
        case .alertFirstButtonReturn:
            guard let value = NetflixPosterRatings.parsedIMDbID(editor.field.stringValue) else { return .cancel }
            return .save(value)
        case .alertThirdButtonReturn where hasOverride: return .automatic
        default: return .cancel
        }
    }
}
