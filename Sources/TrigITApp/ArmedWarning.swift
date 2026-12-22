// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

/// Questions asked while a show may be running. They are sheets, not modal
/// alerts, so timecode is followed and Songs fire while one is open.
@MainActor
enum ArmedWarning {
    private static var isShowing = false

    /// Asks, with Cancel as the default, and runs `action` if confirmed.
    static func ask(_ message: String, detail: String, confirm: String, then action: @escaping () -> Void) {
        show(message, detail: detail, buttons: ["Cancel", confirm]) { if $0 == .alertSecondButtonReturn { action() } }
    }

    static func tell(_ message: String, detail: String) {
        show(message, detail: detail, buttons: ["OK"]) { _ in }
    }

    private static func show(_ message: String, detail: String, buttons: [String],
                             then answer: @escaping (NSApplication.ModalResponse) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        guard !isShowing else { return }
        isShowing = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        for button in buttons { alert.addButton(withTitle: button) }
        guard var window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else {
            let response = alert.runModal()
            isShowing = false
            return answer(response)
        }
        // On top of a sheet that is already open: a second one on the same
        // window would wait, unseen, for the first to close.
        while let sheet = window.attachedSheet { window = sheet }
        alert.beginSheetModal(for: window) { response in
            isShowing = false
            answer(response)
        }
    }
}
