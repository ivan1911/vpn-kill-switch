import AppKit

enum GuardDecision: Equatable {
    case accept, openSettings, cancel
}

struct GuardConfirmation {
    static let openSettingsTitle = "Open Settings"

    let alert = NSAlert()
    private let acceptedResponse: NSApplication.ModalResponse
    private let hasSettingsButton: Bool

    init(_ action: KillSwitchAction, clientName: String?, unappliedDraftServer: String? = nil) {
        alert.messageText = action.rawValue + "?"
        let draftNotice = action == .install && clientName != nil ? unappliedDraftServer : nil
        hasSettingsButton = draftNotice != nil
        if action == .install, let clientName {
            alert.informativeText = "Connect \(clientName) first. Protection blocks internet access outside the VPN, even after a restart."
            if let draftNotice {
                alert.informativeText += "\n\nSettings has unapplied changes for \(clientName). Installation will protect the applied VPN server \(draftNotice)."
            }
        } else {
            alert.informativeText = "Removing the service and its rules lets this Mac go online without the VPN. Your VPN settings are kept for the next install."
        }
        switch action {
        case .install:
            alert.addButton(withTitle: action.rawValue)
            if draftNotice != nil { alert.addButton(withTitle: Self.openSettingsTitle) }
            alert.addButton(withTitle: "Cancel")
            acceptedResponse = .alertFirstButtonReturn
        case .remove:
            let cancel = alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: action.rawValue).hasDestructiveAction = true
            cancel.keyEquivalent = "\r"
            acceptedResponse = .alertSecondButtonReturn
        }
    }

    func runDecision() -> GuardDecision {
        let response = run()
        if response == acceptedResponse { return .accept }
        if hasSettingsButton, response == .alertSecondButtonReturn { return .openSettings }
        return .cancel
    }

    func runModal() -> Bool {
        run() == acceptedResponse
    }

    private func run() -> NSApplication.ModalResponse {
        guard acceptedResponse == .alertSecondButtonReturn else { return alert.runModal() }

        // Cancel already uses Return here. Keep Escape available for dismissal.
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window === alert.window, event.charactersIgnoringModifiers == "\u{1B}",
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
            alert.buttons[0].performClick(nil)
            return nil
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        return alert.runModal()
    }
}
