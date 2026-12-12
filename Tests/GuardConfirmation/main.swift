// Run in a graphical session. The confirmation returns a decision without requesting rights.
// With VPN_TESTS_HIDDEN=1 no alert is shown: a native modal alert cannot run invisibly (AppKit animates its
// window back to opaque and activates the app), so the same input goes through the same decision code on the
// alert's buttons and key handling, with the modal session replaced by GuardConfirmation.present.
import AppKit

HiddenMode.install()
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.finishLaunching()
HiddenMode.activate(app)

enum Input {
    case key(String, UInt16)
    case click(String)
}

func keyEvent(_ characters: String, keyCode: UInt16, windowNumber: Int) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                     timestamp: ProcessInfo.processInfo.systemUptime,
                     windowNumber: windowNumber, context: nil,
                     characters: characters, charactersIgnoringModifiers: characters,
                     isARepeat: false, keyCode: keyCode)!
}

final class Clicks: NSObject {
    var response: NSApplication.ModalResponse?
    var alert: NSAlert!
    @objc func clicked(_ button: NSButton) {
        response = NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + alert.buttons.firstIndex(of: button)!)
    }
}

// Stands in for the modal session: buttons report their response instead of ending it, and a key goes
// through the confirmation's own filter, then the alert window, as the event loop would deliver it.
func respondWithoutWindow(_ confirmation: GuardConfirmation, to input: Input) -> NSApplication.ModalResponse {
    let alert = confirmation.alert
    let clicks = Clicks()
    clicks.alert = alert
    alert.buttons.forEach { $0.target = clicks; $0.action = #selector(Clicks.clicked(_:)) }
    switch input {
    case .click(let title):
        alert.buttons.first { $0.title == title }!.performClick(nil)
    case .key(let characters, let keyCode):
        let event = keyEvent(characters, keyCode: keyCode, windowNumber: 0)
        if confirmation.filterKey(event) != nil { alert.window.sendEvent(event) }
    }
    guard let response = clicks.response else { preconditionFailure("The alert did not respond to the test input.") }
    return response
}

func drive<T>(_ confirmation: GuardConfirmation, _ input: Input, _ run: () -> T) -> T {
    if HiddenMode.enabled {
        let shown = GuardConfirmation.present
        GuardConfirmation.present = { respondWithoutWindow($0, to: input) }
        defer { GuardConfirmation.present = shown }
        return run()
    }
    let alert = confirmation.alert
    let respond = Timer(timeInterval: 0.1, repeats: false) { _ in
        switch input {
        case .click(let title):
            alert.buttons.first { $0.title == title }!.performClick(nil)
        case .key(let characters, let keyCode):
            app.postEvent(keyEvent(characters, keyCode: keyCode, windowNumber: alert.window.windowNumber), atStart: true)
        }
    }
    let timeout = Timer(timeInterval: 2, repeats: false) { _ in
        preconditionFailure("The alert did not respond to the test input.")
    }
    for timer in [respond, timeout] {
        RunLoop.current.add(timer, forMode: .modalPanel)
    }
    defer { timeout.invalidate() }
    return run()
}

func press(_ characters: String, keyCode: UInt16, in confirmation: GuardConfirmation) -> Bool {
    drive(confirmation, .key(characters, keyCode)) { confirmation.runModal() }
}

func click(_ title: String, in confirmation: GuardConfirmation) -> Bool {
    drive(confirmation, .click(title)) { confirmation.runModal() }
}

func installation() -> GuardConfirmation {
    GuardConfirmation(.install, clientName: "Shadowrocket")
}

func removal() -> GuardConfirmation {
    GuardConfirmation(.remove, clientName: nil)
}

precondition(!press("\r", keyCode: 36, in: removal()), "Return must cancel removal.")
precondition(!press("\u{1B}", keyCode: 53, in: removal()), "Escape must cancel removal.")
precondition(press("\r", keyCode: 36, in: installation()), "Return must confirm installation.")
precondition(!press("\u{1B}", keyCode: 53, in: installation()), "Escape must cancel installation.")
precondition(!click("Cancel", in: removal()), "Clicking Cancel must cancel removal.")
precondition(!click("Cancel", in: installation()), "Clicking Cancel must cancel installation.")
precondition(click("Remove Kill Switch", in: removal()), "Only explicit confirmation may proceed with removal.")
precondition(click("Install Kill Switch", in: installation()), "Clicking Install must confirm installation.")

let installAlert = installation().alert
let removeAlert = removal().alert
precondition(removeAlert.buttons.first { $0.title == "Remove Kill Switch" }!.hasDestructiveAction)
precondition(!installAlert.buttons.contains { $0.hasDestructiveAction })
precondition(installAlert.messageText == "Install Kill Switch?")
precondition(installAlert.informativeText == "Connect Shadowrocket first. Protection blocks internet access outside the VPN, even after a restart.")
precondition(removeAlert.messageText == "Remove Kill Switch?")
precondition(removeAlert.informativeText == "Removing the service and its rules lets this Mac go online without the VPN. Your VPN settings are kept for the next install.")

func drafted() -> GuardConfirmation {
    GuardConfirmation(.install, clientName: "Shadowrocket", unappliedDraftServer: "203.0.113.7:443/TCP")
}
func decide(_ title: String?, keyCode: UInt16 = 0, in confirmation: GuardConfirmation) -> GuardDecision {
    let input = title.map(Input.click) ?? .key(keyCode == 36 ? "\r" : "\u{1B}", keyCode)
    return drive(confirmation, input) { confirmation.runDecision() }
}

let draftAlert = drafted().alert
precondition(draftAlert.buttons.map(\.title) == ["Install Kill Switch", "Open Settings", "Cancel"])
precondition(draftAlert.informativeText.hasPrefix("Connect Shadowrocket first."))
precondition(draftAlert.informativeText.contains("Settings has unapplied changes for Shadowrocket. Installation will protect the applied VPN server 203.0.113.7:443/TCP."))
precondition(!draftAlert.informativeText.lowercased().contains("endpoint") && !draftAlert.informativeText.lowercased().contains("peer"))
precondition(installAlert.buttons.map(\.title) == ["Install Kill Switch", "Cancel"], "No draft keeps the original buttons.")
precondition(decide("Install Kill Switch", in: drafted()) == .accept)
precondition(decide("Open Settings", in: drafted()) == .openSettings)
precondition(decide("Cancel", in: drafted()) == .cancel)
precondition(decide(nil, keyCode: 36, in: drafted()) == .accept, "Return installs.")
precondition(decide(nil, keyCode: 53, in: drafted()) == .cancel, "Escape cancels.")
precondition(!GuardConfirmation(.remove, clientName: nil, unappliedDraftServer: "1.2.3.4:1/TCP").alert.buttons.contains { $0.title == "Open Settings" })
// The menu decides removal through runDecision too; it must keep the Escape and Return handling of runModal.
precondition(decide(nil, keyCode: 53, in: removal()) == .cancel, "Escape must cancel removal through runDecision.")
precondition(decide(nil, keyCode: 36, in: removal()) == .cancel, "Return must cancel removal through runDecision.")
precondition(decide("Remove Kill Switch", in: removal()) == .accept, "Explicit removal is accepted through runDecision.")

HiddenMode.verify("after the confirmation tests")
print("Install and remove confirmation tests passed" + HiddenMode.summary())
