// Run as an AppKit executable in a graphical session. The save callback is a
// test double so this exercises the window without requesting rights or touching pf.
import AppKit
import Combine
import ServiceManagement
import SwiftUI

enum Commands {
    static var check = try! String(contentsOfFile: "Scripts/check.sh", encoding: .utf8)
    static let peer = ""
    static let baseRules = try! String(contentsOfFile: "Guard/guard.pf", encoding: .utf8)
}

func descendants(_ view: NSView) -> [NSView] {
    [view] + view.subviews.flatMap(descendants)
}

let logHome = FileManager.default.temporaryDirectory.appendingPathComponent("vpn-ks-settings-" + UUID().uuidString)
try FileManager.default.createDirectory(at: logHome, withIntermediateDirectories: true)
setenv("CFFIXED_USER_HOME", logHome.path, 1)
precondition(DebugLog.fileURL.resolvingSymlinksInPath().path.hasPrefix(logHome.resolvingSymlinksInPath().path + "/"),
             "Debug logging tests must not touch the real journal.")
HiddenMode.install()
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
// A native alert sheet cannot stay invisible and activates the app, so hidden runs hand it to the test,
// whose buttons report their response through the same completion handler.
var pendingAlert: NSAlert?
final class AlertButtons: NSObject {
    let alert: NSAlert, done: (NSApplication.ModalResponse) -> Void
    init(_ alert: NSAlert, _ done: @escaping (NSApplication.ModalResponse) -> Void) { self.alert = alert; self.done = done }
    @objc func clicked(_ button: NSButton) {
        pendingAlert = nil
        done(NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + alert.buttons.firstIndex(of: button)!))
    }
}
var alertButtons: AlertButtons?
if HiddenMode.enabled {
    Presentation.activateApp = {}
    Presentation.showSheet = { alert, _, done in
        let target = AlertButtons(alert, done)
        alertButtons = target
        alert.buttons.forEach { $0.target = target; $0.action = #selector(AlertButtons.clicked(_:)) }
        pendingAlert = alert
    }
}
if CommandLine.arguments.count == 3 {
    let mode = CommandLine.arguments[2]
    precondition(mode == "light" || mode == "dark", "Screenshot appearance must be light or dark.")
    app.appearance = NSAppearance(named: mode == "dark" ? .darkAqua : .aqua)
}
let suite = "VPNKillSwitch.SettingsTests." + UUID().uuidString
let preferences = UserDefaults(suiteName: suite)!
let legacySuite = suite + ".legacy"
let legacyPreferences = UserDefaults(suiteName: legacySuite)!
let geoIPDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
defer {
    preferences.removePersistentDomain(forName: suite)
    legacyPreferences.removePersistentDomain(forName: legacySuite)
    try? FileManager.default.removeItem(at: geoIPDirectory)
    try? FileManager.default.removeItem(at: logHome)
    UserDefaults.standard.removeObject(forKey: "VPNKillSwitchDebugLogging")
}
var savedConfiguration: VPNConfiguration?
/// Stands in for `SMAppService.mainApp`, so the suite never reads or changes the user's login items.
final class FakeLoginItems {
    var status = LoginItemStatus.notRegistered
    var bundle = URL(fileURLWithPath: "/Applications/VPN Kill Switch Test.app")
    var statusAfterRegister = LoginItemStatus.enabled
    var registerError: Error?
    var unregisterError: Error?
    var calls: [String] = []
    var statusReads = 0
    var openedSystemSettings = 0
    var seam: LoginItems {
        LoginItems(status: { self.statusReads += 1; return self.status },
                   register: {
                       self.calls.append("register")
                       if let error = self.registerError { throw error }
                       self.status = self.statusAfterRegister
                   },
                   unregister: {
                       self.calls.append("unregister")
                       if let error = self.unregisterError { throw error }
                       self.status = .notRegistered
                   },
                   openSystemSettings: { self.openedSystemSettings += 1 },
                   bundleURL: { self.bundle })
    }
}
let loginItems = FakeLoginItems()
let geoIP = GeoIPStore(directory: geoIPDirectory)
var exceptionList = "192.168.0.0/16"
let settings = SettingsWindow(readConfiguration: { savedConfiguration }, installedClients: { [.happPlus] },
                              readExceptions: { exceptionList }, geoIP: geoIP, preferences: preferences,
                              loginItems: loginItems.seam)
settings.present()
HiddenMode.verify("after opening Settings")
let window = settings.window!
let content = window.contentView!
content.layoutSubtreeIfNeeded()
let tabs = descendants(content).compactMap { $0 as? NSTabView }.first!
let expectedPanes = ["General", "GeoIP"]
precondition(window.toolbar?.items.map(\.label) == expectedPanes,
             "Settings should offer two named toolbar panes.")
let toolbar = window.toolbar!
precondition(toolbar.items.allSatisfy { $0.image != nil })
precondition(toolbar.selectedItemIdentifier == toolbar.items[0].itemIdentifier)
func selectPane(_ index: Int) {
    let item = toolbar.items[index]
    precondition(NSApp.sendAction(item.action!, to: item.target, from: item))
    precondition(toolbar.selectedItemIdentifier == item.itemIdentifier)
    precondition(tabs.selectedTabViewItem?.label == expectedPanes[index])
}
func selectPaneWithKeyboard(_ index: Int) {
    let key = String(index + 1)
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                 timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                 characters: key, charactersIgnoringModifiers: key,
                                 isARepeat: false, keyCode: [18, 19][index])!
    precondition(window.performKeyEquivalent(with: event))
    precondition(toolbar.selectedItemIdentifier == toolbar.items[index].itemIdentifier)
    precondition(tabs.selectedTabViewItem?.label == expectedPanes[index])
}
let model = settings.profilesPane
let general = settings.generalPane
precondition(tabs.tabViewItems[0].view is NSHostingView<GeneralPane>)
precondition(tabs.tabViewItems.count == 2 && tabs.tabViewItems[1].view is NSHostingView<GeoIPPane>)
func waitUntil(line: UInt = #line, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(3)
    while !condition() && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    precondition(condition(), "The state should settle (line \(line)).")
}
/// Waits up to five seconds for a condition after real key or mouse events: a slow machine may not have dequeued them
/// or started the row check yet, so checking at once can read the state from before the event.
func expect(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String = "", line: UInt = #line) {
    let deadline = Date().addingTimeInterval(5)
    while !condition() && Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    guard !condition() else { return }
    let report = "\(message()) (line \(line))" + (expectDiagnostics.map { "\n    state: \($0())" } ?? "")
    FileHandle.standardError.write(Data("Wiring check failed: \(report)\n".utf8))
    expectFailures.append(report)
}
/// Typing that a row editor refused, with the model state just before it.
var typingRefusals: [String] = []
/// Failed wiring checks. They are collected so one run on a CI runner reports every difference, then fail the suite.
var expectFailures: [String] = []
/// Describes the window and model state when an `expect` fails, for failures that only happen on a CI runner.
var expectDiagnostics: (() -> String)?
func waitForSheet(_ open: Bool, line: UInt = #line) {
    waitUntil(line: line) { (window.attachedSheet != nil) == open }
}
// Diagnostics lives in General, the first pane, with the same switch and log file row as before.
let logFile = FileManager.default
precondition(!DebugLog.isEnabled && !general.debugLogging && !general.logExists)
general.setDebugLogging(true)
precondition(DebugLog.isEnabled && general.debugLogging && general.logExists && logFile.fileExists(atPath: DebugLog.fileURL.path))
general.setDebugLogging(false)
precondition(!DebugLog.isEnabled && !general.debugLogging && general.logExists)
try logFile.removeItem(at: DebugLog.fileURL)
general.refreshDiagnostics()
precondition(!general.logExists)
// The General pane hosts real switches: Open at Login first, Debug logging second.
let generalSwitches = { descendants(tabs.tabViewItems[0].view!).compactMap { $0 as? NSSwitch } }
func expectSwitches(line: UInt = #line) {
    waitUntil(line: line) {
        let switches = generalSwitches()
        return switches.count == 2 && switches[0].state == (general.opensAtLogin ? .on : .off)
            && switches[0].isEnabled == general.canToggle && switches[1].state == (general.debugLogging ? .on : .off)
    }
}
content.layoutSubtreeIfNeeded()
expectSwitches()
generalSwitches()[1].performClick(nil)
precondition(DebugLog.isEnabled && general.debugLogging, "The Debug logging switch should turn logging on.")
generalSwitches()[1].performClick(nil)
precondition(!DebugLog.isEnabled && !general.debugLogging)
try? logFile.removeItem(at: DebugLog.fileURL)
general.refreshDiagnostics()
// Open at Login reflects the fake login item: off by default, read when Settings opened.
precondition(loginItems.statusReads > 0 && loginItems.calls.isEmpty)
precondition(!general.opensAtLogin && general.canToggle && general.installed && general.loginError.isEmpty)
expectSwitches()
generalSwitches()[0].performClick(nil)
precondition(loginItems.calls == ["register"] && general.loginStatus == .enabled && general.opensAtLogin
             && general.loginError.isEmpty, "Turning the switch on registers the app.")
expectSwitches()
generalSwitches()[0].performClick(nil)
precondition(loginItems.calls == ["register", "unregister"] && general.loginStatus == .notRegistered
             && !general.opensAtLogin && general.loginError.isEmpty, "Turning the switch off unregisters the app.")
expectSwitches()
// Setting the state the switch already shows does nothing.
general.setOpenAtLogin(false)
precondition(loginItems.calls.count == 2)
// Unregistering an item that is already gone counts as success.
loginItems.status = .enabled
NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: app)
precondition(general.opensAtLogin, "The switch should follow a change made in System Settings.")
expectSwitches()
loginItems.unregisterError = NSError(domain: "SMAppServiceErrorDomain", code: Int(kSMErrorJobNotFound))
loginItems.status = .notRegistered
general.setOpenAtLogin(false)
precondition(loginItems.calls.last == "unregister" && !general.opensAtLogin && general.loginError.isEmpty)
loginItems.unregisterError = nil
// Registering an item that is already registered counts as success too.
loginItems.registerError = NSError(domain: "SMAppServiceErrorDomain", code: Int(kSMErrorAlreadyRegistered))
loginItems.status = .notRegistered
loginItems.statusAfterRegister = .enabled
general.setOpenAtLogin(true)
precondition(!general.opensAtLogin && general.loginError == "Open at Login did not turn on. Try again.",
             "If the item is still not registered after an \"already registered\" answer, the switch shows the real state.")
loginItems.status = .enabled
NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: app)
precondition(general.opensAtLogin && general.loginError.isEmpty, "A change made elsewhere replaces an earlier error.")
loginItems.registerError = nil
general.setOpenAtLogin(false)
precondition(!general.opensAtLogin)
// Waiting for approval: the switch stays on and the footer offers System Settings.
loginItems.statusAfterRegister = .requiresApproval
general.setOpenAtLogin(true)
precondition(general.opensAtLogin && general.needsApproval && general.loginError.isEmpty)
precondition(GeneralPaneModel.approvalHint == "Allow VPN Kill Switch in System Settings → General → Login Items.")
expectSwitches()
general.openLoginItems()
precondition(loginItems.openedSystemSettings == 1)
// Approval granted in System Settings while the app was in the background.
loginItems.status = .enabled
NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: app)
precondition(general.opensAtLogin && !general.needsApproval)
general.setOpenAtLogin(false)
loginItems.statusAfterRegister = .enabled
// Errors: the switch shows the real state and the footer says what failed.
loginItems.registerError = NSError(domain: "SMAppServiceErrorDomain", code: 1,
                                   userInfo: [NSLocalizedDescriptionKey: "Operation not permitted."])
general.setOpenAtLogin(true)
precondition(!general.opensAtLogin && general.loginError == "Could not turn on Open at Login: Operation not permitted.")
expectSwitches()
loginItems.registerError = nil
general.setOpenAtLogin(true)
precondition(general.opensAtLogin && general.loginError.isEmpty, "A successful attempt clears the error.")
loginItems.unregisterError = NSError(domain: "SMAppServiceErrorDomain", code: 1,
                                     userInfo: [NSLocalizedDescriptionKey: "Operation not permitted."])
general.setOpenAtLogin(false)
precondition(general.opensAtLogin && general.loginError == "Could not turn off Open at Login: Operation not permitted.")
loginItems.unregisterError = nil
general.setOpenAtLogin(false)
precondition(!general.opensAtLogin && general.loginError.isEmpty)
loginItems.statusAfterRegister = .notFound
general.setOpenAtLogin(true)
precondition(!general.opensAtLogin && general.loginError == "macOS could not find VPN Kill Switch to open at login.")
NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: app)
precondition(!general.loginError.isEmpty, "An unchanged state keeps the error of the last attempt while Settings stays open.")
window.orderOut(nil)
settings.present()
precondition(!general.opensAtLogin && general.loginError.isEmpty, "Reopening Settings clears the error of an earlier attempt.")
loginItems.status = .notRegistered
loginItems.statusAfterRegister = .enabled
// Opening Settings reads the state again, even without an activation notice.
loginItems.status = .enabled
settings.present()
precondition(general.opensAtLogin && general.loginError.isEmpty)
// A hidden window does not read the login item when the app becomes active; opening it does.
window.orderOut(nil)
let readsWhileHidden = loginItems.statusReads
NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: app)
precondition(loginItems.statusReads == readsWhileHidden)
loginItems.status = .notRegistered
settings.present()
precondition(!general.opensAtLogin && loginItems.statusReads > readsWhileHidden)
// Outside Applications registering would record a path that can disappear, so the switch is disabled.
loginItems.bundle = URL(fileURLWithPath: "/Volumes/VPN Kill Switch/VPN Kill Switch Test.app")
NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: app)
precondition(!general.installed && !general.canToggle && !general.opensAtLogin)
precondition(GeneralPaneModel.moveHint == "Move VPN Kill Switch to the Applications folder to open it at login.")
expectSwitches()
let callsOutside = loginItems.calls.count
general.setOpenAtLogin(true)
generalSwitches()[0].performClick(nil)
precondition(loginItems.calls.count == callsOutside && !general.opensAtLogin, "A disabled switch registers nothing.")
// An item registered earlier can still be turned off from there.
loginItems.status = .enabled
NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: app)
precondition(general.canToggle && general.opensAtLogin)
expectSwitches()
general.setOpenAtLogin(false)
precondition(loginItems.calls.last == "unregister" && !general.opensAtLogin && !general.canToggle)
loginItems.bundle = URL(fileURLWithPath: "/Applications/VPN Kill Switch Test.app")
NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: app)
precondition(general.installed && general.canToggle)
let home = URL(fileURLWithPath: "/Users/you")
for (path, installed) in [("/Applications/VPN Kill Switch.app", true),
                          ("/Applications/Utilities/VPN Kill Switch.app", true),
                          ("/Users/you/Applications/VPN Kill Switch.app", true),
                          ("/Volumes/VPN Kill Switch/VPN Kill Switch.app", false),
                          ("/private/var/folders/x/T/AppTranslocation/0F1E/d/VPN Kill Switch.app", false),
                          ("/Users/you/Projects/vpn-kill-switch/build/VPN Kill Switch.app", false),
                          ("/Applications/../tmp/VPN Kill Switch.app", false),
                          ("/ApplicationsOld/VPN Kill Switch.app", false)] {
    precondition(LoginItems.isInstalled(URL(fileURLWithPath: path), home: home) == installed, "Location check for \(path)")
}
precondition(LoginItems.isAlreadyDone(NSError(domain: "SMAppServiceErrorDomain", code: Int(kSMErrorJobNotFound)), registering: false))
precondition(!LoginItems.isAlreadyDone(NSError(domain: "SMAppServiceErrorDomain", code: Int(kSMErrorJobNotFound)), registering: true))
precondition(!LoginItems.isAlreadyDone(NSError(domain: "SMAppServiceErrorDomain", code: 1), registering: false))
HiddenMode.verify("after the General pane checks")
selectPaneWithKeyboard(1)
selectPaneWithKeyboard(0)
selectPaneWithKeyboard(1)
// VPN Server and Exceptions moved into General, so Command-3 and Command-4 are no longer pane shortcuts.
for (key, code) in [("3", UInt16(20)), ("4", UInt16(21))] {
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                 windowNumber: window.windowNumber, context: nil, characters: key,
                                 charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
    precondition(!window.performKeyEquivalent(with: event) && tabs.selectedTabViewItem?.label == "GeoIP")
}
precondition(window.defaultButtonCell == nil)
let geo = settings.geoIPPane
precondition(!geo.installed && geo.sizeText.isEmpty && geo.updatedText.isEmpty,
             "Without a database there is no size or date to show.")
precondition(GeoIPPaneModel.emptyTitle == "No Database Installed")
precondition(GeoIPPaneModel.emptyHint == "Click Download Database to show country flags beside the external IPv4.")
if CommandLine.arguments.count >= 2 {
    try captureWindow(window, named: "geoip-empty")
}
// Exception reads and validations run on a background queue and answer on the
// main queue, so spin the run loop until the view is idle instead of sleeping.
func settle(_ view: ExceptionsView = settings.exceptions) {
    let deadline = Date().addingTimeInterval(10)
    while view.isChecking && Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    precondition(!view.isChecking, "The exception check should finish.")
}
func waitForGeoIPDownload() {
    let deadline = Date().addingTimeInterval(5)
    while geoIP.downloading && Date() < deadline {
        RunLoop.current.run(mode: .default, before: deadline)
    }
    precondition(!geoIP.downloading, "The injected download should finish.")
}
// The Exceptions pane is SwiftUI around AppKit row fields. `Pane` drives a hosted pane the way the user does:
// real field editors, key events and mouse events sent through the app's event loop, so local monitors see them.
enum PaneKey {
    case tab, backtab, ret, delete, escape
    var code: UInt16 {
        switch self {
        case .tab, .backtab: return 48
        case .ret: return 36
        case .delete: return 51
        case .escape: return 53
        }
    }
    var characters: String {
        switch self {
        case .tab: return "\t"
        case .backtab: return "\u{19}"
        case .ret: return "\r"
        case .delete: return "\u{7f}"
        case .escape: return "\u{1b}"
        }
    }
    var modifiers: NSEvent.ModifierFlags { self == .backtab ? .shift : [] }
}
/// Runs the real event loop for a while: queued events are dequeued and sent, timers, queues and SwiftUI updates run.
func spin(_ seconds: TimeInterval = 0.2) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if let event = NSApp.nextEvent(matching: .any, until: min(end, Date().addingTimeInterval(0.02)), inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
    }
}
var paneEventNumber = 1000
final class Pane {
    let view: ExceptionsView
    let window: NSWindow
    var model: ExceptionsModel { view.model }
    init(_ view: ExceptionsView, in window: NSWindow) {
        self.view = view
        self.window = window
    }
    var table: NSTableView { descendants(view.hostingView).compactMap { $0 as? NSTableView }.first! }
    /// Every row field in list order. The last one is the new-exception field. Empty until SwiftUI has built the list.
    var fields: [RowTextField] {
        guard let table = descendants(view.hostingView).compactMap({ $0 as? NSTableView }).first else { return [] }
        return RowEditing.fields(in: table).compactMap { $0 as? RowTextField }.sorted { table.row(for: $0) < table.row(for: $1) }
    }
    var rowFields: [RowTextField] { Array(fields.dropLast()) }
    var newField: RowTextField { fields.last! }
    var editor: NSTextView? { window.firstResponder as? NSTextView }
    var editingField: RowTextField? { editor?.delegate as? RowTextField }
    /// Waits until SwiftUI shows the model: one field per row plus the new-exception field, with the model's texts.
    func sync(line: UInt = #line) {
        waitUntil(line: line) {
            let rows = rowFields
            // Each field must also belong to its model row: after a reload SwiftUI may still show a cell whose field
            // reports edits for a row identity the model no longer has.
            return rows.count == model.rows.count && fields.count == model.rows.count + 1
                && zip(rows, model.rows).allSatisfy { $0.currentEditor() != nil || $0.stringValue == $1 }
                && rows.enumerated().allSatisfy { ($0.element.delegate as? RowField.Coordinator)?.row == $0.offset }
                && (newField.currentEditor() != nil || newField.stringValue == model.pendingInput)
        }
    }
    /// Starts editing a row, as a click on its text does.
    @discardableResult func edit(_ row: Int, line: UInt = #line) -> NSTextView {
        sync(line: line)
        window.makeFirstResponder(rowFields[row])
        // Leaving the previous editor starts a check. Editing resumes when it ends.
        waitUntil(line: line) { !self.model.isChecking }
        if editingField !== rowFields[row] { window.makeFirstResponder(rowFields[row]) }
        precondition(editingField === rowFields[row], "The row should be editing (line \(line)).")
        return editor!
    }
    func type(_ text: String, line: UInt = #line) {
        let editor = self.editor!
        let before = "canEdit=\(model.canEdit) checking=\(model.isChecking) busy=\(model.busy) "
            + "enabled=\(editingField?.isEnabled ?? false) editable=\(editor.isEditable)"
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        if editor.string != text {
            let report = "Typing was refused (line \(line)): \(before) text=\(editor.string)"
            FileHandle.standardError.write(Data("\(report)\n".utf8))
            typingRefusals.append(report)
        }
    }
    /// Types into the new-exception field.
    func enter(_ text: String, line: UInt = #line) {
        sync(line: line)
        window.makeFirstResponder(newField)
        precondition(editingField === newField, "The new-exception field should be editing (line \(line)).")
        type(text)
    }
    func keyEvent(_ key: PaneKey, _ type: NSEvent.EventType = .keyDown) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: key.modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: key.characters,
                         charactersIgnoringModifiers: key.characters, isARepeat: false, keyCode: key.code)!
    }
    func press(_ key: PaneKey) {
        NSApp.postEvent(keyEvent(key), atStart: false)
        NSApp.postEvent(keyEvent(key, .keyUp), atStart: false)
        drainPostedEvents()
    }
    /// Sends queued events until a marker posted after them comes out of the queue, then lets SwiftUI update. A fixed
    /// wait is not enough on a slow machine: events left in the queue would arrive during a later check.
    func drainPostedEvents(line: UInt = #line) {
        paneEventNumber += 1
        let marker = paneEventNumber
        NSApp.postEvent(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: 0, context: nil, subtype: 0x7E57, data1: marker, data2: 0)!,
                        atStart: false)
        let deadline = Date().addingTimeInterval(10)
        var drained = false
        while !drained && Date() < deadline {
            guard let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.05), inMode: .default,
                                              dequeue: true) else { continue }
            if event.type == .applicationDefined, event.subtype.rawValue == 0x7E57, event.data1 == marker {
                drained = true
            } else {
                NSApp.sendEvent(event)
            }
        }
        precondition(drained, "Posted events should be handled (line \(line)).")
        spin(0.1)
    }
    func click(at point: NSPoint, modifiers: NSEvent.ModifierFlags = []) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            paneEventNumber += 1
            NSApp.postEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, eventNumber: paneEventNumber, clickCount: 1,
                                               pressure: type == .leftMouseUp ? 0 : 1)!, atStart: false)
        }
        drainPostedEvents()
    }
    func center(of field: NSView) -> NSPoint {
        let frame = field.convert(field.bounds, to: nil)
        return NSPoint(x: frame.midX, y: frame.midY)
    }
    /// A point inside a row but left of its text: the selection margin the `List` keeps for itself.
    func margin(of row: Int) -> NSPoint {
        let rect = table.rect(ofRow: row)
        return table.convert(NSPoint(x: rect.minX + 12, y: rect.midY), to: nil)
    }
    /// A point of the pane that belongs to no row: below the form's last control.
    var blankPoint: NSPoint { NSPoint(x: 300, y: 4) }
}

DebugLog.isEnabled = true
var geoIPChanges = 0
settings.onGeoIPChange = { geoIPChanges += 1 }
precondition(geo.url == geoIP.source)
precondition(geo.canDownload && geo.fieldEnabled && !geo.canUpdate && geo.error.isEmpty && geo.progress.isEmpty)
geo.url = "http://insecure.example/database"
geo.download()
precondition(!geoIP.downloading && !geo.downloading && geo.error == "Enter an HTTPS database URL.",
             "An invalid URL is refused without a download.")
precondition(geoIPChanges == 1 && geo.canDownload && geo.fieldEnabled)

let installedSource = "https://example.invalid/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat"
// A V2Ray country record for DE with one IPv4 prefix, 192.0.2.0/24.
let database = Data([0x0a, 14, 0x0a, 2, 0x44, 0x45, 0x12, 8, 0x0a, 4, 192, 0, 2, 0, 0x10, 24])
geoIP.update(from: installedSource) { _ in database }
waitForGeoIPDownload()
precondition(geoIP.database?.country(for: "192.0.2.1") == "DE", "The downloaded database should answer lookups.")
precondition(geo.url == installedSource, "The field follows the store (\(geo.url)).")
precondition(geoIPChanges >= 3, "The menu flag should refresh when the database changes.")
precondition(geo.installed && GeoIPPaneModel.fileName == "geoip.dat" && geo.sizeText == ByteCountFormatter.string(fromByteCount: Int64(geoIP.byteCount), countStyle: .file)
             && geo.source == installedSource && geo.error.isEmpty,
             "The installed database shows its name, size and source.")
precondition(geo.updatedText == DateFormatter.localizedString(from: geoIP.updated!, dateStyle: .short, timeStyle: .short),
             "Last updated follows the user's date and time format (\(geo.updatedText)).")
precondition(geo.canDownload && geo.canUpdate && geo.fieldEnabled,
             "Download Database should be available when the installed URL is unchanged.")
if CommandLine.arguments.count >= 2 {
    try captureWindow(window, named: "geoip")
}

let downloadError = "Download failed. Check the URL and your connection."
geoIP.update(from: installedSource) { _ in
    throw NSError(domain: suite, code: 1, userInfo: [NSLocalizedDescriptionKey: downloadError])
}
precondition(geo.downloading && !geo.canDownload && !geo.canUpdate && !geo.fieldEnabled && geo.progress == "Downloading…" && geo.error.isEmpty)
geo.download()
geo.update()
precondition(geo.downloading, "A second download must not start while one runs.")
waitForGeoIPDownload()
precondition(geo.error == downloadError && geo.progress.isEmpty && !geo.downloading)
precondition(geoIP.database?.country(for: "192.0.2.1") == "DE" && geo.installed && geo.url == installedSource,
             "A failed update keeps the installed database.")
if CommandLine.arguments.count >= 2 {
    try captureWindow(window, named: "geoip-failed")
}
precondition(geo.canDownload && geo.canUpdate && geo.fieldEnabled)

// Typing survives store notifications.
geo.type("https://example.invalid/typed/geoip.dat")
geoIP.update(from: "http://insecure.example/x")
precondition(geo.url == "https://example.invalid/typed/geoip.dat", "An edited URL survives store changes.")
precondition(geoIP.source == installedSource && geo.url == "https://example.invalid/typed/geoip.dat")
let journal = try String(contentsOf: DebugLog.fileURL, encoding: .utf8)
for event in ["settings.geoip.select action=download", "settings.geoip.select action=update",
              "settings.geoip.skipped reason=invalid-url", "settings.geoip.skipped reason=busy",
              "settings.geoip.result outcome=failed"] {
    precondition(journal.contains(event), "The journal should contain \(event).")
}
DebugLog.isEnabled = false
settings.onGeoIPChange = nil

// The server list is the first section of General; every "set up a server" path opens General.
selectPane(1)
settings.present(tab: .general)
content.layoutSubtreeIfNeeded()
precondition(tabs.selectedTabViewItem?.label == "General" && model.rows.isEmpty)
precondition(content.frame.width == SettingsWindow.defaultContentSize.width
             && content.frame.height >= SettingsWindow.minimumContentHeight, "Settings keeps its width and minimum height.")
precondition(window.title == "General" && window.styleMask.contains(.resizable)
             && window.contentMaxSize.width == SettingsWindow.defaultContentSize.width,
             "Settings is titled by its pane and grows only taller.")
precondition(window.delegate?.windowShouldZoom?(window, toFrame: window.frame) == false, "Settings does not zoom.")
// AppKit keeps the window on screen, so a small display (a CI runner's, say) gets a shorter General.
let visibleHeight = window.screen?.visibleFrame.height ?? .greatestFiniteMagnitude
let generalHeight = min(SettingsWindow.defaultContentSize.height,
                        window.contentRect(forFrameRect: NSRect(x: 0, y: 0, width: window.frame.width, height: visibleHeight)).height)
func checkGeneralHeight(_ message: String) {
    precondition(abs(content.frame.height - generalHeight) <= 1,
                 "\(message) (content \(content.frame.height), expected \(generalHeight), visible screen height \(visibleHeight)).")
}
checkGeneralHeight("General opens at its default height, or as tall as the screen allows")
selectPane(1)
precondition(content.frame.height == SettingsWindow.minimumContentHeight && window.title == "GeoIP", "GeoIP is shorter.")
selectPane(0)
checkGeneralHeight("General gets its height back")
if CommandLine.arguments.count >= 2 {
    window.makeKeyAndOrderFront(nil)
    spin(0.3)
    try captureWindow(window, named: "general-servers-0")
}
// The server sheet hangs off General's page: it opens over the Settings window while General is the visible pane.
precondition(window.attachedSheet == nil)
model.beginAdd()
waitForSheet(true)
precondition(model.sheetTitle == "Add Server" && tabs.selectedTabViewItem?.label == "General")
HiddenMode.verify("while the sheet opened from General is up")
model.cancel()
waitForSheet(false)
let shadowrocketRule = "pass out quick inet proto tcp from any to 203.0.113.7 port 443 flags any no state"
let happPlusRule = "pass out quick inet proto udp from any to 198.51.100.123 port 8443 no state"
let legacy = VPNConfiguration(rules: shadowrocketRule)!
precondition(legacy.client == .shadowrocket && legacy.peer.label == "203.0.113.7:443/TCP")
precondition(legacy.endpoints[.happPlus] == nil)
let happPlusMetadata = """
# client: happ-plus
# endpoint shadowrocket: 203.0.113.7 443 tcp
# endpoint happ-plus: 198.51.100.123 8443 udp
"""
let badSeparator = happPlusMetadata.replacingOccurrences(of: "client: happ-plus", with: "client:\u{00a0}happ-plus")
precondition(VPNConfiguration(rules: badSeparator + "\n" + happPlusRule) == nil)
let bothConfigured = VPNConfiguration(rules: happPlusMetadata + "\n" + happPlusRule)!
precondition(bothConfigured.client == .happPlus && bothConfigured.peer.label == "198.51.100.123:8443/UDP")
precondition(bothConfigured.endpoints[.shadowrocket] == legacy.peer)
precondition(bothConfigured.applyCommand.hasSuffix("'--apply' '198.51.100.123' '8443' 'udp' 'happ-plus'"))
precondition(VPNConfiguration(rules: happPlusMetadata + "\n" + shadowrocketRule) == nil)
precondition(VPNConfiguration(rules: happPlusMetadata + "\n# client: happ-plus\n" + happPlusRule) == nil)
precondition(VPNConfiguration(rules: happPlusRule + "\n# endpoint happ-plus: 198.51.100.123 8443 udp") == nil)
precondition(VPNConfiguration(rules: happPlusRule + "\n# client: happ-plus") == nil)
precondition(VPNConfiguration(rules: shadowrocketRule + "\n# endpoint shadowrocket: 203.0.113.7 443 tcp") == nil)
precondition(VPNConfiguration(rules: shadowrocketRule + "\n#\tclient shadowrocket") == nil)
precondition(VPNConfiguration(rules: shadowrocketRule + "\n# endpoint") == nil)
precondition(Peer(address: "203.0.113.7\0.example", port: "443", transport: "tcp") == nil)

func activateProfile(_ row: Int) {
    precondition(model.canActivate(model.rows[row]))
    model.activate(model.rows[row])
}
func isActive(_ row: Int) -> Bool {
    model.isActive(model.rows[row])
}

func addProfile(name: String, ip: String, port: String, transport: Transport = .tcp, save: Bool = true) {
    model.beginAdd()
    waitForSheet(true)
    precondition(model.sheetTitle == "Add Server" && model.commitTitle == "Save" && !model.canCommit)
    precondition(model.draft?.client == .happPlus, "The only installed client should be preselected.")
    model.draft!.name = name
    model.draft!.address = ip
    model.draft!.port = port
    model.draft!.transport = transport
    precondition(model.canCommit == save)
    if save { model.commit() } else { model.cancel() }
    waitForSheet(false)
}

func editProfile(_ row: Int, _ change: (inout ProfileDraft) -> Void) {
    model.beginEdit(model.rows[row])
    waitForSheet(true)
    precondition(model.sheetTitle == "Edit “\(model.rows[row].name)”" && !model.canCommit)
    change(&model.draft!)
}
func commitEdit() {
    precondition(model.canCommit)
    model.commit()
    waitForSheet(false)
}

addProfile(name: "Invalid", ip: "127.0.0.1", port: "443", save: false)
addProfile(name: "Amsterdam", ip: "203.0.113.10", port: "443")
if CommandLine.arguments.count >= 2 { spin(0.3); try captureWindow(window, named: "general-servers-1") }
model.beginAdd()
waitForSheet(true)
model.draft!.name = "Duplicate"
model.draft!.address = "203.0.113.10"
model.draft!.port = "443"
precondition(model.isDuplicate && !model.canCommit && model.hint == "This server is already saved for this VPN client.")
HiddenMode.verify("while the add-server sheet is open")
if CommandLine.arguments.count >= 2 { try captureWindow(window.attachedSheet!, named: "server-add-duplicate") }
model.draft!.client = nil
precondition(!model.isDuplicate && !model.canCommit)
model.cancel()
waitForSheet(false)
addProfile(name: "Frankfurt", ip: "198.51.100.20", port: "8443")
addProfile(name: "Helsinki", ip: "192.0.2.30", port: "51820", transport: .udp)
precondition(model.rows.count == 3 && savedConfiguration == nil)
// With five servers the page scrolls; opening General again brings the server list back into view.
addProfile(name: "Oslo", ip: "192.0.2.40", port: "443")
addProfile(name: "Warsaw", ip: "192.0.2.50", port: "443")
content.layoutSubtreeIfNeeded()
spin(0.3)
let generalScroll = descendants(tabs.tabViewItems[0].view!).compactMap { $0 as? NSScrollView }.first!
let topOrigin = generalScroll.contentView.bounds.origin
if CommandLine.arguments.count >= 2 { try captureWindow(window, named: "general-servers-5") }
let documentHeight = generalScroll.documentView!.frame.height
precondition(documentHeight > generalScroll.contentView.bounds.height, "Five servers should make General scroll.")
let bottomY = generalScroll.documentView!.isFlipped ? documentHeight - generalScroll.contentView.bounds.height : 0
generalScroll.contentView.scroll(to: NSPoint(x: topOrigin.x, y: bottomY))
generalScroll.reflectScrolledClipView(generalScroll.contentView)
precondition(abs(generalScroll.contentView.bounds.origin.y - topOrigin.y) > 40, "The page should scroll down to Diagnostics.")
if CommandLine.arguments.count >= 2 { spin(0.3); try captureWindow(window, named: "general-servers-5-bottom") }
selectPane(1)
settings.present(tab: .general)
waitUntil { abs(generalScroll.contentView.bounds.origin.y - topOrigin.y) < 1 }
if CommandLine.arguments.count >= 2 { spin(0.3); try captureWindow(window, named: "general-servers-5-reopened") }
model.remove(model.rows[4])
model.remove(model.rows[3])
precondition(model.rows.map(\.name) == ["Amsterdam", "Frankfurt", "Helsinki"])
var pending: VPNConfiguration?
settings.onApply = { pending = $0 }
func finishSwitch(ok: Bool, cancelled: Bool = false) {
    let request = pending!
    if ok { savedConfiguration = request }
    settings.finish(Admin.Result(ok: ok, cancelled: cancelled, message: ""), configuration: request)
    pending = nil
}
activateProfile(0)
precondition(model.busy && !isActive(0))
model.beginAdd()
precondition(model.draft == nil, "Adding should be refused while an operation is running.")
finishSwitch(ok: true)
precondition(isActive(0))
for cancelled in [true, false] {
    activateProfile(1)
    finishSwitch(ok: false, cancelled: cancelled)
    precondition(isActive(0) && !isActive(1))
}
activateProfile(1)
finishSwitch(ok: true)
precondition(!isActive(0) && isActive(1))
editProfile(1) { $0.address = "198.51.100.21" }
precondition(model.editsActiveEndpoint && model.commitTitle == "Save and Apply")
precondition(settings.unappliedDraftServer(for: .happPlus) == "198.51.100.20:8443/TCP" && settings.unappliedDraftServer(for: .shadowrocket) == nil)
commitEdit()
precondition(pending?.peer.address == "198.51.100.21")
finishSwitch(ok: false)
precondition(isActive(1) && model.rows.count == 3 && model.rows[1].fields.address == "198.51.100.20")
precondition(settings.unappliedDraftServer(for: .happPlus) == nil)
activateProfile(0)
finishSwitch(ok: true)
let persisted = ServerProfiles(preferences: preferences, configuration: nil)
precondition(persisted.rows.map(\.name) == ["Amsterdam", "Frankfurt", "Helsinki"])
precondition(persisted.rows[1].fields.address == "198.51.100.20")
let legacyDraft = ["draft": ["address": "198.51.100.1", "port": "8080", "transport": "tcp"]]
legacyPreferences.set(try PropertyListSerialization.data(fromPropertyList: legacyDraft, format: .binary, options: 0),
                      forKey: "vpnServerFields.happ-plus")
let migrated = ServerProfiles(preferences: legacyPreferences, configuration: bothConfigured)
precondition(migrated.rows.count == 3 && migrated.rows.filter { $0.matches(bothConfigured) }.count == 1)
let old = migrated.rows.first { $0.matches(legacy) }!
migrated.remove(old.id)
precondition(ServerProfiles(preferences: legacyPreferences, configuration: bothConfigured).rows.count == 2)
savedConfiguration = legacy
settings.reloadIfClean()
precondition(isActive(3))
savedConfiguration = nil
settings.reloadIfClean()
precondition((0..<4).allSatisfy { !isActive($0) })
activateProfile(0)
finishSwitch(ok: true)
precondition(!model.canRemove(model.rows[0]) && model.canRemove(model.rows[3]))
model.remove(model.rows[0])
precondition(model.rows.count == 4 && isActive(0))
model.remove(model.rows[3])
precondition(model.rows.count == 3 && model.rows.map(\.name) == ["Amsterdam", "Frankfurt", "Helsinki"])
editProfile(0) { $0.name = "Amsterdam" }
precondition(!model.canRemoveEdited)
model.cancel()
waitForSheet(false)
editProfile(1) { _ in }
precondition(model.draft?.name == "Frankfurt" && savedConfiguration?.peer.address == "203.0.113.10")
precondition(model.canRemoveEdited && !model.editsActiveEndpoint)
model.draft!.address = "198.51.100.20"
precondition(!model.canCommit)
HiddenMode.verify("while the server details sheet is open")
if CommandLine.arguments.count >= 2 { try captureWindow(window.attachedSheet!, named: "server-details") }
model.draft!.port = "8444"
precondition(model.canCommit && model.commitTitle == "Save" && settings.unappliedDraftServer(for: .happPlus) == nil)
commitEdit()
precondition(pending == nil && savedConfiguration?.peer.address == "203.0.113.10")
precondition(ServerProfiles(preferences: preferences, configuration: nil).rows[1].fields.port == "8444")
activateProfile(1)
precondition(pending?.peer.port == 8444 && model.busy)
finishSwitch(ok: false, cancelled: true)
precondition(model.canActivate(model.rows[1]) && isActive(0))
activateProfile(1)
finishSwitch(ok: true)
precondition(!model.canActivate(model.rows[1]) && !model.canRemove(model.rows[1]) && isActive(1))
editProfile(1) { $0.port = "8445" }
precondition(model.commitTitle == "Save and Apply")
commitEdit()
finishSwitch(ok: false)
precondition(model.rows[1].fields.port == "8444" && savedConfiguration?.peer.port == 8444 && model.messageIsError)
editProfile(1) { $0.port = "8445" }
commitEdit()
finishSwitch(ok: true)
precondition(savedConfiguration?.peer.port == 8445 && model.rows[1].fields.port == "8445")
model.beginEdit(model.rows[1])
waitForSheet(true)
precondition(!model.canCommit)
model.cancel()
waitForSheet(false)
model.beginAdd()
waitForSheet(true)
settings.setBusy(true)
model.draft!.name = "Late"
model.draft!.address = "192.0.2.99"
model.draft!.port = "443"
precondition(model.canCommit)
model.commit()
waitForSheet(false)
precondition(model.rows.count == 3 && model.messageIsError
             && model.message == "Another operation is in progress. Reopen the server when it finishes.")
settings.setBusy(false)
activateProfile(0)
finishSwitch(ok: true)
// Exceptions is a sheet over General: Edit Exceptions… opens it from another pane, and it hosts the same editor.
selectPane(1)
settings.generalPane.editExceptions()
let exceptionsSheet = settings.exceptions.sheet
waitForSheet(true)
settle()
content.layoutSubtreeIfNeeded()
precondition(tabs.selectedTabViewItem?.label == "General" && window.attachedSheet === exceptionsSheet)
precondition(exceptionsSheet.contentView === settings.exceptions.hostingView
             && exceptionsSheet.frame.width == ExceptionsPane.size.width
             && exceptionsSheet.frame.height == max(ExceptionsPane.minimumHeight, min(ExceptionsPane.idealHeight(for: settings.exceptions.model),
                                                    window.contentLayoutRect.height - ExceptionsPane.parentMargin)),
             "The sheet fits its rows (\(exceptionsSheet.frame.size)).")
precondition(exceptionsSheet.frame.height < content.frame.height, "The sheet fits inside the Settings window.")
HiddenMode.verify("while the Exceptions sheet is open")
// SwiftUI may bridge the `.defaultAction` Apply into an AppKit default button (macOS 13–15) or keep it to itself.
// Either way the only default button is the sheet's Apply, and the Settings window has none.
precondition(exceptionsSheet.defaultButtonCell.map { $0.controlView?.isDescendant(of: settings.exceptions.hostingView) == true } ?? true,
             "The only default button of the Exceptions sheet is its Apply.")
precondition(window.defaultButtonCell == nil, "General has no default button.")
let ex = settings.exceptions.model
let sp = Pane(settings.exceptions, in: exceptionsSheet)
// An empty list shows its guidance and still accepts a new entry.
let emptyExceptions = ExceptionsView(read: { "" })
emptyExceptions.refreshIfClean()
settle(emptyExceptions)
precondition(emptyExceptions.model.showsEmptyHint && emptyExceptions.model.rows.isEmpty && emptyExceptions.model.canEdit,
             "An empty list should show guidance.")
let emptyHost = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 424), styleMask: [.titled], backing: .buffered, defer: false)
emptyHost.contentView = emptyExceptions.hostingView
emptyHost.makeKeyAndOrderFront(nil)
let emptyPane = Pane(emptyExceptions, in: emptyHost)
emptyPane.sync()
precondition(emptyPane.fields.count == 1 && emptyPane.newField.isEnabled, "Only the new-exception field is left.")
emptyHost.contentView = NSView()
emptyHost.close()
let realChecker = Commands.check
Commands.check = "echo 'The exception preferences are malformed.' >&2; exit 1"
let broken = ExceptionsView()
var unexpectedProtectedReads = 0
broken.onReadProtected = { _ in unexpectedProtectedReads += 1 }
broken.refreshIfClean()
settle(broken)
precondition(broken.model.messageIsError && broken.model.message.contains("malformed"))
precondition(broken.model.showsReload && broken.model.reloadTitle == "Reload" && broken.model.saved == nil)
broken.model.reload()
settle(broken)
precondition(unexpectedProtectedReads == 0 && broken.model.showsReload)
Commands.check = "echo 203.0.113.0/24"
broken.model.reload()
settle(broken)
precondition(!broken.model.showsReload && broken.model.rows == ["203.0.113.0/24"])
Commands.check = "echo 'Administrator access is needed to read exceptions.' >&2; exit 77"
let restricted = ExceptionsView()
var protectedReads = 0
restricted.onReadProtected = { completion in
    protectedReads += 1
    completion(Admin.Result(ok: true, cancelled: false, message: "192.168.0.0/16"))
}
restricted.refreshIfClean()
settle(restricted)
precondition(protectedReads == 0)
precondition(restricted.model.showsReload && restricted.model.reloadTitle == "Read with Administrator Access…")
restricted.model.reload()
settle(restricted)
precondition(!restricted.model.showsReload)
precondition(protectedReads == 1 && restricted.model.rows == ["192.168.0.0/16"])
Commands.check = realChecker
sp.sync()
precondition(ex.rows == ["192.168.0.0/16"] && ex.canEdit && !ex.canAdd && !ex.canRemove && !ex.canApply && !ex.showsReload)
precondition(sp.fields.count == 2 && sp.rowFields[0].stringValue == "192.168.0.0/16" && sp.newField.stringValue.isEmpty)
precondition(sp.newField.placeholderAttributedString?.string == "IPv4, CIDR or 192.168.*")
precondition(sp.rowFields[0].accessibilityLabel() == "Exception address" && sp.newField.accessibilityLabel() == "New exception")
precondition(!sp.rowFields[0].isBordered && !sp.rowFields[0].drawsBackground, "A row reads as plain text until it is edited.")
precondition(sp.rowFields[0].isEditable && sp.rowFields.allSatisfy(\.isEnabled) && sp.newField.isEnabled)
// In the active list a selected row is drawn in the accent color, and the row's text follows its cell's background style.
var styleAncestor: NSView? = sp.rowFields[0]
while let candidate = styleAncestor, !(candidate is NSTableCellView) { styleAncestor = candidate.superview }
let styleCell = styleAncestor as! NSTableCellView
precondition(sp.rowFields[0].textColor == .controlTextColor && !sp.rowFields[0].emphasizedRow)
styleCell.backgroundStyle = .emphasized
precondition(sp.rowFields[0].emphasizedRow && sp.rowFields[0].textColor == .alternateSelectedControlTextColor)
styleCell.backgroundStyle = .normal
precondition(!sp.rowFields[0].emphasizedRow && sp.rowFields[0].textColor == .controlTextColor)

// Focusing a row selects it and edits in place. A refused Return keeps the editor and the draft.
let firstEditor = sp.edit(0)
precondition(ex.selection == IndexSet(integer: 0) && sp.rowFields[0].drawsBackground, "The edited row shows an editing background.")
var editedRowAncestor = sp.rowFields[0].superview
while let view = editedRowAncestor, !(view is NSTableRowView) { editedRowAncestor = view.superview }
let editedRowView = editedRowAncestor as? NSTableRowView
precondition(editedRowView?.selectionHighlightStyle == NSTableView.SelectionHighlightStyle.none
    && sp.rowFields[0].focusRingType == .exterior, "An edited row shows a focus ring, not its selection highlight.")
sp.type("203.0.113.999")
precondition(ex.rows[0] == "203.0.113.999" && ex.isEditingRow && ex.canApply)
firstEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
settle()
precondition(exceptionsSheet.firstResponder === firstEditor && ex.messageIsError && ex.rows[0] == "203.0.113.999")
// Escape restores the text from when the editor opened and leaves the editor for the list.
firstEditor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
sp.sync()
precondition(ex.rows[0] == "192.168.0.0/16" && !ex.canApply && !ex.isEditingRow && ex.message.isEmpty)
precondition(sp.rowFields[0].stringValue == "192.168.0.0/16" && exceptionsSheet.firstResponder is NSTableView && !sp.rowFields[0].drawsBackground)
precondition(editedRowView?.selectionHighlightStyle != NSTableView.SelectionHighlightStyle.none
    && sp.rowFields[0].focusRingType == .none, "A row that is no longer edited gets its selection highlight back.")

// Return validates, normalizes and hands focus to the list.
let secondEditor = sp.edit(0)
sp.type("10.12.*")
secondEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
settle()
sp.sync()
precondition(ex.rows[0] == "10.12.0.0/16" && sp.rowFields[0].stringValue == "10.12.0.0/16" && exceptionsSheet.firstResponder is NSTableView)
precondition(exceptionList == "192.168.0.0/16" && ex.canApply)
let restoredEditor = sp.edit(0)
sp.type("192.168.*")
restoredEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
settle()
sp.sync()
precondition(ex.rows == ["192.168.0.0/16"] && !ex.canApply)

// The new-exception field adds with the plus button's intent or with Return. A duplicate and an invalid value do not add.
sp.enter("192.168.*")
precondition(ex.canAdd)
ex.add()
settle()
precondition(ex.rows.count == 1 && ex.message == "This destination is already listed.")
sp.enter("1.2.3.999")
ex.add()
settle()
precondition(ex.rows.count == 1 && ex.messageIsError)
sp.enter("198.51.100.15")
ex.add()
settle()
sp.sync()
precondition(ex.rows.count == 2 && ex.pendingInput.isEmpty && sp.newField.stringValue.isEmpty, "An added entry empties the field.")
precondition(ex.selection == IndexSet(integer: 1) && ex.canRemove)
ex.remove(ex.selection)
sp.sync()
precondition(ex.rows.count == 1 && sp.fields.count == 2)
sp.enter("203.0.113.8")
sp.editor!.doCommand(by: #selector(NSResponder.insertNewline(_:)))
settle()
sp.sync()
precondition(ex.rows.count == 2 && ex.pendingInput.isEmpty && !ex.canAdd && sp.newField.stringValue.isEmpty)
precondition(sp.fields.count == 3 && sp.rowFields[1].stringValue == "203.0.113.8/32")
// Opening Exceptions again while the sheet is up keeps the sheet and its drafts.
settings.presentExceptions()
settle()
sp.sync()
precondition(window.attachedSheet === exceptionsSheet && ex.rows.count == 2)
ex.select([])
precondition(!ex.canRemove)
ex.select(IndexSet(integer: 0))
ex.remove(ex.selection)
sp.sync()
var edits = 0
settings.exceptions.onApply = { previous, next in
    precondition(previous == "192.168.0.0/16" && next == "203.0.113.8/32")
    edits += 1
    if edits == 2 { exceptionList = next }
    settings.exceptions.finish(Admin.Result(ok: edits == 2, cancelled: edits == 1, message: ""))
}
precondition(ex.canApply)
ex.apply()
settle()
precondition(edits == 1 && ex.canApply && ex.message == "Changes canceled.")
ex.apply()
settle()
precondition(edits == 2 && !ex.canApply && ex.message == "Exceptions applied.")
// A successful apply closes the sheet, as Save does for a server, and General keeps its outcome until it opens again.
waitForSheet(false)
precondition(tabs.selectedTabViewItem?.label == "General")
settings.presentExceptions()
waitForSheet(true)
settle()
sp.sync()
precondition(ex.rows == ["203.0.113.8/32"] && ex.message.isEmpty, "Reopening reads the saved list again.")
ex.select(IndexSet(integer: 0))
ex.remove(ex.selection)
sp.sync()
precondition(ex.rows.isEmpty && ex.canApply && ex.showsEmptyHint && sp.fields.count == 1)
settings.exceptions.onApply = { previous, next in
    precondition(previous == exceptionList && next.isEmpty)
    settings.exceptions.finish(Admin.Result(ok: false, cancelled: false, message: "Exceptions changed elsewhere. Click Reload."))
}
ex.apply()
settle()
precondition(ex.rows.isEmpty && ex.canApply && ex.showsReload && ex.message == "Saved exceptions changed. Click Reload.")
settings.exceptions.onApply = { _, _ in
    settings.exceptions.finish(Admin.Result(ok: false, cancelled: true, message: ""))
}
ex.apply()
settle()
precondition(ex.showsReload, "Canceling a retry should preserve recovery from the previous conflict.")
settings.exceptions.onApply = { _, _ in
    settings.exceptions.finish(Admin.Result(ok: false, cancelled: false, message: "Another firewall operation is in progress."))
}
ex.apply()
settle()
precondition(ex.showsReload, "An unrelated failure should preserve recovery from the previous conflict.")
ex.reload()
settle()
sp.sync()
precondition(ex.rows == ["203.0.113.8/32"] && !ex.canApply && !ex.showsReload && sp.fields.count == 2)
// The busy lock from the app delegate: an open editor closes and is still checked, and the fields lock until unlocked.
sp.edit(0)
sp.type("10.20.*")
settings.setBusy(true)
settle()
precondition(ex.busy && !ex.isEditingRow && exceptionsSheet.firstResponder is NSTableView, "A busy pane closes its editor.")
waitUntil { !sp.rowFields[0].isEnabled && !sp.newField.isEnabled }
precondition(!ex.canEdit && !ex.canRemove && !ex.canAdd && !ex.canApply && !ex.canReload)
settings.setBusy(false)
waitUntil { sp.rowFields[0].isEnabled && sp.newField.isEnabled }
sp.sync()
precondition(ex.rows == ["10.20.0.0/16"], "Closing the editor on a busy pane still checks the draft.")
sp.edit(0)
sp.type("203.0.113.8")
sp.editor!.doCommand(by: #selector(NSResponder.insertNewline(_:)))
settle()
sp.sync()
precondition(ex.rows == ["203.0.113.8/32"] && !ex.canApply)
// Every field fits the pane and the rows share one left edge.
let paneBounds = settings.exceptions.hostingView.bounds
for field in sp.fields {
    let frame = settings.exceptions.hostingView.convert(field.bounds, from: field)
    precondition(paneBounds.contains(frame) && frame.width > 100, "Fields should fit the pane.")
}
// Apply a replacement directly from its editor. Invalid and duplicate drafts
// must never reach the privileged save callback.
var replacements = 0
settings.exceptions.onApply = { previous, next in
    precondition(previous == "203.0.113.8/32" && next == "10.0.0.0/8")
    replacements += 1
    exceptionList = next
    settings.exceptions.finish(Admin.Result(ok: true, cancelled: false, message: ""))
}
sp.enter("192.168.*")
ex.add()
settle()
sp.sync()
precondition(ex.rows == ["203.0.113.8/32", "192.168.0.0/16"])
sp.edit(0)
sp.type("192.168.*")
ex.apply()
settle()
waitUntil { sp.editingField === sp.rowFields[0] }
precondition(replacements == 0 && ex.rows.count == 2 && ex.message == "This destination is already listed.")
precondition(ex.selection == IndexSet(integer: 0) && sp.editor!.string == "192.168.*", "A refused draft is focused again with its text.")
sp.type("invalid")
ex.apply()
settle()
waitUntil { sp.editingField === sp.rowFields[0] }
precondition(replacements == 0 && ex.messageIsError && sp.editor!.string == "invalid")
sp.type("203.0.113.8")
sp.editor!.doCommand(by: #selector(NSResponder.insertNewline(_:)))
settle()
sp.sync()
ex.select(IndexSet(integer: 1))
ex.remove(ex.selection)
sp.sync()
precondition(ex.rows == ["203.0.113.8/32"])
sp.edit(0)
sp.type("10.*")
ex.apply()
settle()
precondition(replacements == 1 && !ex.canApply && exceptionsSheet.firstResponder is NSTableView)
waitForSheet(false)
settings.presentExceptions()
waitForSheet(true)
settle()
sp.sync()
precondition(sp.rowFields[0].stringValue == "10.0.0.0/8")

// Keys in the sheet. Escape belongs to an edit first: it restores a row or clears typed text, and only then cancels
// the sheet. Return in a row commits that row and never reaches Apply.
var sheetApplies = 0
settings.exceptions.onApply = { _, _ in sheetApplies += 1 }
sp.edit(0)
sp.type("10.9.9.9")
sp.press(.escape)
settle()
sp.sync()
precondition(window.attachedSheet === exceptionsSheet && ex.rows == ["10.0.0.0/8"] && !ex.isEditingRow,
             "Escape in a row cancels the edit and keeps the sheet.")
sp.edit(0)
sp.type("10.9.9.9")
sp.press(.ret)
settle()
sp.sync()
precondition(window.attachedSheet === exceptionsSheet && sheetApplies == 0 && ex.rows == ["10.9.9.9/32"] && ex.canApply,
             "Return in a row commits the row and does not apply.")
sp.enter("192.0.2.1")
sp.press(.escape)
sp.sync()
precondition(window.attachedSheet === exceptionsSheet && ex.pendingInput.isEmpty && sp.newField.stringValue.isEmpty,
             "Escape in the new-exception field clears it and keeps the sheet.")
precondition(ex.rows == ["10.9.9.9/32"], "Clearing the field keeps the row drafts.")
sp.press(.escape)
waitForSheet(false)
precondition(ex.rows == ["10.0.0.0/8"] && !ex.canApply && ex.message.isEmpty && sheetApplies == 0,
             "Escape with nothing to undo cancels the sheet and discards the drafts.")
// Cancel waits while a change is being applied, and works again afterwards.
settings.presentExceptions()
waitForSheet(true)
settle()
sp.sync()
settings.setBusy(true)
precondition(!ex.canCancel)
ex.cancel()
precondition(window.attachedSheet === exceptionsSheet, "Cancel is refused while busy.")
settings.setBusy(false)
sp.enter("192.0.2.1")
ex.cancel()
waitForSheet(false)
precondition(ex.pendingInput.isEmpty && ex.rows == ["10.0.0.0/8"])
// Escape with the list focused cancels the sheet too.
settings.presentExceptions()
waitForSheet(true)
settle()
sp.sync()
exceptionsSheet.makeFirstResponder(sp.table)
spin(0.3)
sp.press(.escape)
waitForSheet(false)
// The sheet cannot cover another sheet: with a server sheet open, Exceptions waits.
model.beginAdd()
waitForSheet(true)
settings.presentExceptions()
precondition(window.attachedSheet !== exceptionsSheet && model.draft != nil)
model.cancel()
waitForSheet(false)
settings.presentExceptions()
waitForSheet(true)
settle()
sp.sync()
precondition(window.attachedSheet === exceptionsSheet)
ex.cancel()
waitForSheet(false)

// Asynchronous validation. A gate holds the injected checker so the test can
// change the input while a check is in flight, then release it.
final class Gate {
    let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var threads: [Bool] = []
    var checkedOffMain: Bool { lock.lock(); defer { lock.unlock() }; return !threads.isEmpty && !threads.contains(true) }
    func record() { lock.lock(); threads.append(Thread.isMainThread); lock.unlock() }
}
let gate = Gate()
var gated = false
let asyncView = ExceptionsView(read: { "10.0.0.0/8" }, validate: { raw in
    gate.record()
    if gated { precondition(gate.semaphore.wait(timeout: .now() + 10) == .success) }
    if raw == "reject" { throw CocoaError(.fileReadUnknown) }
    return raw.hasSuffix(".*") ? raw.dropLast(2) + ".0.0/16" : raw + "/32"
})
let asyncHost = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 424), styleMask: [.titled], backing: .buffered, defer: false)
asyncHost.contentView = asyncView.hostingView
asyncHost.makeKeyAndOrderFront(nil)
let ap = Pane(asyncView, in: asyncHost)
let am = asyncView.model
asyncView.refreshIfClean()
precondition(asyncView.isChecking, "The initial read should run in the background.")
settle(asyncView)
ap.sync()
precondition(am.rows.count == 1 && ap.fields.count == 2)

// Add: the actions stay disabled while the check runs, and the row appears afterwards.
gated = true
ap.enter("192.168.*")
am.add()
precondition(asyncView.isChecking && !am.canAdd && !am.canApply && !am.canEdit)
precondition(am.rows.count == 1, "Nothing is added before the check answers.")
gate.semaphore.signal()
settle(asyncView)
ap.sync()
precondition(am.rows.count == 2 && ap.newField.stringValue.isEmpty && am.canApply)
precondition(gate.checkedOffMain, "The checker must not run on the main thread.")

// Reject: an invalid answer leaves the draft in place and reports the error.
ap.enter("reject")
am.add()
gate.semaphore.signal()
settle(asyncView)
precondition(am.rows.count == 2 && am.pendingInput == "reject" && ap.newField.stringValue == "reject")
precondition(am.message.hasPrefix("Enter an IPv4 address") && am.messageIsError)

// Stale add: the input changed while the check ran, so the old result is ignored.
ap.enter("172.16.1.1")
am.add()
precondition(asyncView.isChecking)
am.setInput("172.16.1.2")
waitUntil { ap.newField.stringValue == "172.16.1.2" && ap.editor?.string == "172.16.1.2" }
gate.semaphore.signal()
settle(asyncView)
precondition(am.rows.count == 2 && am.pendingInput == "172.16.1.2" && ap.newField.stringValue == "172.16.1.2",
             "A stale result must not replace newer input.")
am.setInput("")
ap.sync()

// Edit: leaving a row editor validates in the background and normalizes the row.
let editRow = ap.edit(0)
ap.type("10.1.*")
editRow.doCommand(by: #selector(NSResponder.insertNewline(_:)))
precondition(asyncView.isChecking)
gate.semaphore.signal()
settle(asyncView)
ap.sync()
precondition(ap.rowFields[0].stringValue == "10.1.0.0/16" && am.rows[0] == "10.1.0.0/16")

// Stale edit: typing again while the check runs keeps the newer text.
let staleRow = ap.edit(0)
ap.type("10.2.*")
staleRow.doCommand(by: #selector(NSResponder.insertNewline(_:)))
precondition(asyncView.isChecking)
ap.type("10.3.3.3")
gate.semaphore.signal()
settle(asyncView)
precondition(ap.rowFields[0].stringValue == "10.3.3.3" && am.rows[0] == "10.3.3.3",
             "A stale edit result must not overwrite the newer text.")
gated = false

// Rejected edit: the draft stays editable and Apply never reaches the callback.
var asyncApplied = 0
asyncView.onApply = { _, _ in asyncApplied += 1 }
ap.edit(0)
ap.type("reject")
am.apply()
settle(asyncView)
precondition(asyncApplied == 0 && !asyncView.isChecking)
precondition(am.message.hasPrefix("Enter an IPv4 address"))
asyncHost.contentView = NSView()
asyncHost.close()

let riskyExceptions = ExceptionsView(read: { "192.168.0.0/16" })
let riskyHost = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 424), styleMask: [.titled], backing: .buffered, defer: false)
riskyHost.contentView = riskyExceptions.hostingView
riskyHost.makeKeyAndOrderFront(nil)
let rp = Pane(riskyExceptions, in: riskyHost)
riskyExceptions.refreshIfClean()
settle(riskyExceptions)
rp.sync()
var riskySaves = 0
riskyExceptions.onApply = { _, next in
    precondition(next == "192.168.0.0/16\n0.0.0.0/0")
    riskySaves += 1
    riskyExceptions.finish(Admin.Result(ok: true, cancelled: false, message: ""))
}
rp.enter("0.0.0.0/0")
func answerRiskWarning(_ title: String) {
    let deadline = Date().addingTimeInterval(3)
    if HiddenMode.enabled {
        while pendingAlert == nil && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        guard let alert = pendingAlert else { preconditionFailure("Applying all IPv4 should show a warning sheet.") }
        precondition(riskySaves == 0, "The save should wait for confirmation.")
        HiddenMode.verify("while the risk warning is pending")
        alert.buttons.first { $0.title == title }!.performClick(nil)
        precondition(pendingAlert == nil)
        return
    }
    while riskyHost.attachedSheet == nil && Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    guard let sheet = riskyHost.attachedSheet else { preconditionFailure("Applying all IPv4 should show a warning sheet.") }
    precondition(riskySaves == 0, "The save should wait for confirmation.")
    let button = descendants(sheet.contentView!).compactMap { $0 as? NSButton }.first { $0.title == title }!
    button.performClick(nil)
    while riskyHost.attachedSheet != nil && Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    precondition(riskyHost.attachedSheet == nil)
}
precondition(riskyExceptions.model.canApply)
riskyExceptions.model.apply()
settle(riskyExceptions)
answerRiskWarning("Cancel")
precondition(riskySaves == 0 && riskyExceptions.model.canApply)
riskyExceptions.model.apply()
settle(riskyExceptions)
answerRiskWarning("Allow All IPv4")
precondition(riskySaves == 1 && !riskyExceptions.model.canApply)
riskyHost.contentView = NSView()
riskyHost.close()

// The row fields' edit-event wiring, driven with real key and mouse events. Ending an edit commits it, Return is
// consumed by the field and never reaches the default Apply, Tab moves between rows, Escape reverts, several
// selected rows are removed with Delete, and a click outside an editor ends that edit.
let wireView = ExceptionsView(read: { "10.0.0.0/8\n172.16.0.0/12\n192.168.0.0/16" }, validate: { raw in
    if raw.hasPrefix("bad") { throw CocoaError(.fileReadUnknown) }
    return raw.hasSuffix(".*") ? raw.dropLast(2) + ".0.0/16" : (raw.contains("/") ? raw : raw + "/32")
})
let wireHost = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 424), styleMask: [.titled], backing: .buffered, defer: false)
wireHost.contentView = wireView.hostingView
wireHost.makeKeyAndOrderFront(nil)
let wp = Pane(wireView, in: wireHost)
let wm = wireView.model
var wireApplies: [(String, String)] = []
wireView.onApply = { previous, next in
    wireApplies.append((previous, next))
    wireView.finish(Admin.Result(ok: false, cancelled: true, message: ""))
}
func wireReset() {
    wireHost.makeFirstResponder(nil)
    settle(wireView)
    wm.reload()
    settle(wireView)
    wp.sync()
    wireApplies = []
    precondition(wm.rows == ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"] && wp.fields.count == 4 && !wm.isEditingRow)
}
wireView.refreshIfClean()
settle(wireView)
wireReset()

// Reading an unchanged list keeps every row's identity, so the list does not rebuild its cells.
let idsBeforeReload = wm.rowIDs
wm.reload()
settle(wireView)
precondition(wm.rowIDs == idsBeforeReload, "A reload of the same list keeps the row identities.")
// Who changed the rows last, with the call stack, to find what undoes an edit on a CI runner.
var rowTrace: [String] = []
var lastTracedRows = wm.rows
wm.onChange = {
    guard wm.rows != lastTracedRows else { return }
    lastTracedRows = wm.rows
    rowTrace.append("rows=\(wm.rows) editing=\(wm.isEditingRow) checking=\(wm.isChecking)\n        "
        + Thread.callStackSymbols.dropFirst().prefix(16).joined(separator: "\n        "))
    if rowTrace.count > 4 { rowTrace.removeFirst() }
}
expectDiagnostics = {
    let responder = wireHost.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
    return "key=\(wireHost.isKeyWindow) keyWindow=\(NSApp.keyWindow?.title ?? "nil") main=\(wireHost.isMainWindow) "
        + "active=\(NSApp.isActive) responder=\(responder) editing=\(wp.editingField.map { wp.fields.firstIndex(of: $0) ?? -1 } ?? -2) "
        + "rows=\(wm.rows) selection=\(Array(wm.selection)) tableSelection=\(Array(wp.table.selectedRowIndexes)) message=\(wm.message) checking=\(wm.isChecking) "
        + "fields=\(wp.fields.map(\.stringValue)) windows=\(NSApp.windows.filter(\.isVisible).count) applies=\(wireApplies.count)"
        + "\n    last row changes:\n      " + rowTrace.joined(separator: "\n      ")
}
// 1. Ending an edit by Tab, Shift-Tab, moving focus or a click elsewhere checks the row and keeps an invalid draft.
let ways: [(String, () -> Void)] = [
    ("Tab", { wp.press(.tab) }),
    ("Shift-Tab", { wp.press(.backtab) }),
    ("focus on another row", { wireHost.makeFirstResponder(wp.rowFields[2]) }),
    ("focus on the new-exception field", { wireHost.makeFirstResponder(wp.newField) }),
    ("focus on the list", { wireHost.makeFirstResponder(wp.table) }),
    ("a click on inert pane space", { wp.click(at: wp.blankPoint) }),
    ("a resigned first responder", { wireHost.makeFirstResponder(nil) })
]
for (name, end) in ways {
    for (value, accepted) in [("10.1.2.3", true), ("bad", false)] {
        wireReset()
        wp.edit(1)
        wp.type(value)
        end()
        settle(wireView)
        wp.sync()
        if accepted {
            expect(wm.rows[1] == "10.1.2.3/32" && wm.message.isEmpty && wp.rowFields[1].stringValue == "10.1.2.3/32", "\(name): a valid edit is committed.")
        } else {
            expect(wm.rows[1] == "bad" && wm.messageIsError && wm.message.hasPrefix("Enter an IPv4 address"), "\(name): an invalid edit is refused.")
            expect(wp.rowFields[1].stringValue == "bad", "\(name): the refused draft stays on screen.")
        }
        expect(!wm.isEditingRow && wireApplies.isEmpty, "\(name): ending an edit applies nothing.")
    }
}
// Tab and Shift-Tab move the editor between rows and the new-exception field.
wireReset()
wp.edit(0)
wp.press(.tab)
expect(wp.editingField === wp.rowFields[1] && wm.selection == IndexSet(integer: 1), "Tab edits and selects the next row.")
wp.press(.tab)
wp.press(.tab)
expect(wp.editingField === wp.newField, "Tab ends in the new-exception field.")
wp.press(.backtab)
expect(wp.editingField === wp.rowFields[2], "Shift-Tab goes back.")
wp.press(.backtab)
wp.press(.backtab)
expect(wp.editingField === wp.rowFields[0] && wm.selection == IndexSet(integer: 0))

// 2. Return is consumed by a row field and never fires Apply. With nothing editing it does (the control).
wireReset()
wm.setInput("10.5.5.5")
expect(wm.canApply)
wireHost.makeFirstResponder(wp.table)
wp.press(.ret)
settle(wireView)
expect(wireApplies.count == 1 && wireApplies[0].1.hasSuffix("10.5.5.5/32"), "Return with nothing editing fires the default Apply.")
wireReset()
wp.edit(1)
wp.type("10.1.2.3")
wp.press(.ret)
settle(wireView)
wp.sync()
expect(wm.rows[1] == "10.1.2.3/32" && wp.editingField == nil && wireApplies.isEmpty, "A valid Return commits the row and does not apply.")
expect(wireHost.firstResponder is NSTableView, "The list takes focus after the commit.")
wireReset()
wp.edit(1)
wp.type("bad")
wp.press(.ret)
settle(wireView)
expect(wm.messageIsError && wp.editingField === wp.rowFields[1] && wp.editor!.string == "bad" && wireApplies.isEmpty,
             "A refused Return keeps the editor and does not apply.")
wireReset()
wp.edit(1)
wm.setInput("")
wp.press(.ret)
settle(wireView)
expect(wireApplies.isEmpty, "Return in an unchanged row does not apply.")
wireReset()
wp.enter("10.7.7.7")
wp.press(.ret)
settle(wireView)
wp.sync()
expect(wm.rows.count == 4 && wm.rows[3] == "10.7.7.7/32" && wireApplies.isEmpty, "Return in the new-exception field adds and does not apply.")

// 3. Escape restores the row and leaves the editor.
wireReset()
wp.edit(1)
wp.type("10.9.9.9")
wp.press(.escape)
settle(wireView)
wp.sync()
expect(wm.rows[1] == "172.16.0.0/12" && wm.message.isEmpty, "Escape restores the row.")
expect(wp.editingField == nil && wireHost.firstResponder is NSTableView, "Escape leaves the editor for the list.")

// 4. The list keeps one selected row, and its selection reaches the model. A click on a row's text selects that row
// and edits it. (A plain click on the list itself would only activate this never-active test window, so the list
// selection is set directly: selecting with the mouse is AppKit's own behaviour.)
wireReset()
expect(!wp.table.allowsMultipleSelection, "The list selects one row at a time.")
wp.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
expect(wm.selection == IndexSet(integer: 0) && wp.editingField == nil, "A row selected in the list reaches the model.")
wp.table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
expect(wm.selection == IndexSet(integer: 2) && wp.editingField == nil, "Selecting another row moves the selection.")
wp.click(at: wp.center(of: wp.rowFields[1]))
expect(wp.editingField === wp.rowFields[1] && wm.selection == IndexSet(integer: 1), "A click on a row's text edits and selects it.")
wp.press(.delete)
expect(wm.rows.count == 3, "Delete in an editor edits text and removes no row.")
// 5. Delete removes the selected row while the list is focused.
wireReset()
wireHost.makeFirstResponder(wp.table)
wp.table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
expect(wm.selection == IndexSet(integer: 2))
// SwiftUI routes Delete to `onDeleteCommand` only once it has seen the list take focus, which it notices a moment
// after the window's first responder changes. A person always pauses between focusing the list and pressing Delete.
spin(0.5)
wp.press(.delete)
settle(wireView)
wp.sync()
expect(wm.rows == ["10.0.0.0/8", "172.16.0.0/12"] && wm.selection.isEmpty, "Delete removes the selected row.")

// 6. Apply ends the open edit first, and continues only if the row was accepted.
wireReset()
wp.edit(0)
wp.type("10.8.*")
wm.apply()
settle(wireView)
expect(wireApplies.count == 1 && wireApplies[0].1 == "10.8.0.0/16\n172.16.0.0/12\n192.168.0.0/16", "Apply includes the row being edited.")
wireReset()
wp.edit(0)
wp.type("bad")
wm.apply()
settle(wireView)
waitUntil { wp.editingField === wp.rowFields[0] }
expect(wireApplies.isEmpty && wm.selection == IndexSet(integer: 0) && wp.editor!.string == "bad" && wm.messageIsError,
             "Apply stops at the invalid row, selects it and leaves it editable.")
wireHost.contentView = NSView()
wireHost.close()

// 7. Where AppKit owns the default button (SwiftUI bridges `.defaultAction` that way on macOS 13–15), Return in a row
// or the new-exception field still belongs to the field, and the default button answers Return again afterwards.
final class DefaultButtonProbe: NSObject {
    var presses = 0
    @objc func press(_ sender: Any?) { presses += 1 }
}
let probe = DefaultButtonProbe()
let probeView = ExceptionsView(read: { "10.0.0.0/8\n172.16.0.0/12" })
probeView.onApply = { _, _ in probeView.finish(Admin.Result(ok: false, cancelled: true, message: "")) }
let probeButton = NSButton(title: "Default", target: probe, action: #selector(DefaultButtonProbe.press(_:)))
probeButton.keyEquivalent = "\r"
let probeContent = NSView(frame: NSRect(x: 0, y: 0, width: 620, height: 424))
probeView.hostingView.frame = probeContent.bounds
probeView.hostingView.autoresizingMask = [.width, .height]
probeContent.addSubview(probeView.hostingView)
probeButton.frame = NSRect(x: 8, y: 8, width: 90, height: 24)
probeContent.addSubview(probeButton)
let probeHost = NSWindow(contentRect: probeContent.frame, styleMask: [.titled], backing: .buffered, defer: false)
probeHost.contentView = probeContent
probeHost.defaultButtonCell = probeButton.cell as? NSButtonCell
probeHost.makeKeyAndOrderFront(nil)
let pp = Pane(probeView, in: probeHost)
// A failure here must describe this window, not the earlier wiring window.
expectDiagnostics = {
    let cell = probeHost.defaultButtonCell
    let owner = cell == nil ? "none" : cell === probeButton.cell ? "probe" : String(describing: type(of: cell!.controlView ?? cell!))
    return "presses=\(probe.presses) defaultButton=\(owner) canApply=\(probeView.model.canApply) "
        + "checking=\(probeView.isChecking) rows=\(probeView.model.rows) responder=\(probeHost.firstResponder.map { String(describing: type(of: $0)) } ?? "nil") "
        + "key=\(probeHost.isKeyWindow)"
}
probeView.refreshIfClean()
settle(probeView)
pp.sync()
probeHost.makeFirstResponder(pp.table)
pp.press(.ret)
expect(probe.presses == 1, "Return with nothing editing reaches the AppKit default button (the control).")
pp.edit(1)
pp.type("10.1.2.3")
pp.press(.ret)
settle(probeView)
pp.sync()
expect(probe.presses == 1 && probeView.model.rows[1] == "10.1.2.3/32", "Return in a row commits it and skips the default button.")
pp.enter("10.7.7.7")
pp.press(.ret)
settle(probeView)
pp.sync()
expect(probe.presses == 1 && probeView.model.rows.last == "10.7.7.7/32", "Return in the new-exception field adds and skips the default button.")
probeHost.makeFirstResponder(pp.table)
// Discard the draft so Apply is off and cannot take Return itself.
probeView.model.reload()
settle(probeView)
pp.sync()
probeHost.makeFirstResponder(pp.table)
pp.press(.ret)
expect(!probeView.model.canApply && probe.presses == 2, "After the edit the default button answers Return again.")
probeHost.contentView = NSView()
probeHost.close()
expectDiagnostics = nil
precondition(expectFailures.isEmpty, "\(expectFailures.count) wiring checks failed:\n" + expectFailures.joined(separator: "\n"))


// A long list scrolls inside the form. Adding a row scrolls the new row and the actions into view, and a refused
// draft on a row that is scrolled away is scrolled into view and focused.
let tallView = ExceptionsView(read: { (1...14).map { "10.\($0).0.0/16" }.joined(separator: "\n") }, validate: { raw in
    if raw.hasPrefix("bad") { throw CocoaError(.fileReadUnknown) }
    return raw + "/32"
})
let tallHost = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 424), styleMask: [.titled], backing: .buffered, defer: false)
tallHost.contentView = tallView.hostingView
tallHost.makeKeyAndOrderFront(nil)
let tp = Pane(tallView, in: tallHost)
let tm = tallView.model
tallView.refreshIfClean()
settle(tallView)
waitUntil { tp.fields.count >= 5 }
let tallScroll = descendants(tallView.hostingView).compactMap { $0 as? NSScrollView }.first { $0 !== tp.table.enclosingScrollView }!
let tallTop = tallScroll.documentVisibleRect.origin.y
tm.setInput("1.2.3.4")
tm.add()
settle(tallView)
waitUntil { tallScroll.documentVisibleRect.origin.y != tallTop }
precondition(tm.rows.count == 15 && tm.selection == IndexSet(integer: 14))
tallScroll.contentView.scroll(to: NSPoint(x: 0, y: tallTop))
tallScroll.reflectScrolledClipView(tallScroll.contentView)
tm.editRow(12, to: "bad row")
tallView.onApply = { _, _ in preconditionFailure("A refused draft must not be applied.") }
tm.apply()
settle(tallView)
waitUntil { tp.editingField != nil && tp.editingField === tp.fields.first { $0.stringValue == "bad row" } }
precondition(tm.selection == IndexSet(integer: 12) && tallScroll.documentVisibleRect.origin.y != tallTop,
             "The refused row is selected, focused and scrolled into view.")
tallHost.contentView = NSView()
tallHost.close()

// The Exceptions model, driven directly through its intents. The SwiftUI pane only sends these.
func settleModel(_ exModel: ExceptionsModel) {
    let deadline = Date().addingTimeInterval(10)
    while exModel.isChecking && Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    precondition(!exModel.isChecking, "The exModel's check should finish.")
}
final class ModelThreads {
    private let lock = NSLock()
    private var reads: [Bool] = [], checks: [Bool] = []
    func read() { lock.lock(); reads.append(Thread.isMainThread); lock.unlock() }
    func check() { lock.lock(); checks.append(Thread.isMainThread); lock.unlock() }
    var offMain: Bool { lock.lock(); defer { lock.unlock() }; return !reads.isEmpty && !checks.isEmpty && !reads.contains(true) && !checks.contains(true) }
}
let modelThreads = ModelThreads()
let modelGate = Gate()
var modelGated = false
var modelReadCount = 0
var modelReadResult: Result<String, Error> = .success("10.0.0.0/8\n172.16.0.0/12")
let exModel = ExceptionsModel(read: {
    modelThreads.read()
    modelReadCount += 1
    return try modelReadResult.get()
}, validate: { raw in
    modelThreads.check()
    if modelGated { precondition(modelGate.semaphore.wait(timeout: .now() + 10) == .success) }
    if raw == "reject" { throw CocoaError(.fileReadUnknown) }
    if raw == "loop" { return "" }
    return raw.hasSuffix(".*") ? raw.dropLast(2) + ".0.0/16" : (raw.contains("/") ? raw : raw + "/32")
})
var modelChanges = 0, modelAnnouncements = 0, modelResigns = 0, modelEditing = 0
exModel.onChange = { modelChanges += 1 }
let modelObserver = exModel.objectWillChange.sink { modelAnnouncements += 1 }
// The renderer's side of a row editor: closing it reports the end of editing.
exModel.resignRowEditor = { modelResigns += 1; exModel.endEditingRow(modelEditing) }
func modelBegin(_ row: Int) { modelEditing = row; exModel.beginEditingRow(row) }
let modelHost = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
exModel.hostWindow = { modelHost }

// Before the first read nothing can be edited or applied.
precondition(exModel.saved == nil && !exModel.canEdit && !exModel.canAdd && !exModel.canApply && !exModel.showsEmptyHint && !exModel.showsReload)
precondition(exModel.message.isEmpty && !exModel.messageIsError && !exModel.isChecking)
exModel.add()
exModel.apply()
precondition(!exModel.isChecking && exModel.rows.isEmpty, "Add and Apply do nothing before the first read.")

// The first read runs in the background and shows the list.
exModel.refreshIfClean()
precondition(exModel.isChecking && !exModel.canEdit && !exModel.canReload && modelChanges > 0 && modelAnnouncements > 0)
exModel.refreshIfClean()
settleModel(exModel)
precondition(modelReadCount == 1, "A read in flight is not repeated.")
precondition(exModel.rows == ["10.0.0.0/8", "172.16.0.0/12"] && exModel.saved == exModel.rows)
precondition(exModel.canEdit && !exModel.canAdd && !exModel.canRemove && !exModel.canApply && exModel.canReload && !exModel.showsReload)
precondition(exModel.message.isEmpty && !exModel.showsEmptyHint)

// A clean list refreshes again. Typed input or an edited row blocks the refresh.
exModel.refreshIfClean()
settleModel(exModel)
precondition(modelReadCount == 2)
exModel.setInput("1.1.1.1")
precondition(exModel.canAdd && exModel.canApply)
exModel.refreshIfClean()
precondition(!exModel.isChecking && modelReadCount == 2, "Typed input blocks a refresh.")
exModel.setInput("   ")
precondition(!exModel.canAdd && !exModel.canApply && exModel.pendingInput == "   ", "Blank input counts as empty.")
exModel.setInput("")
exModel.editRow(0, to: "10.0.0.0/9")
precondition(exModel.canApply && exModel.rows[0] == "10.0.0.0/9")
exModel.refreshIfClean()
precondition(!exModel.isChecking && modelReadCount == 2, "An edited row blocks a refresh.")
exModel.editRow(0, to: "10.0.0.0/8")
precondition(!exModel.canApply)

// Add: nothing changes until the background check answers, and the controls lock meanwhile.
modelGated = true
exModel.setInput("192.168.*")
let revealsBefore = exModel.revealRequests
exModel.add()
precondition(exModel.isChecking && !exModel.canEdit && !exModel.canAdd && !exModel.canApply)
precondition(exModel.rows.count == 2 && exModel.pendingInput == "192.168.*")
exModel.add()
precondition(exModel.working == 1, "Add during a check is ignored.")
modelGate.semaphore.signal()
settleModel(exModel)
precondition(exModel.rows == ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"] && exModel.pendingInput.isEmpty)
precondition(exModel.selection == IndexSet(integer: 2) && exModel.revealRequests == revealsBefore + 1)
precondition(exModel.canEdit && exModel.canApply && exModel.canRemove && exModel.message.isEmpty)
precondition(modelThreads.offMain, "The reads and checks must not run on the main thread.")

// Invalid, loopback and duplicate entries keep the draft and say why.
modelGated = false
exModel.setInput("reject")
exModel.add()
settleModel(exModel)
precondition(exModel.rows.count == 3 && exModel.pendingInput == "reject")
precondition(exModel.message == "Enter an IPv4 address, an aligned CIDR or a trailing wildcard." && exModel.messageIsError)
exModel.setInput("bad entry!")
exModel.add()
precondition(!exModel.isChecking && exModel.messageIsError, "Characters outside the allowed set are refused without a check.")
exModel.setInput("loop")
exModel.add()
settleModel(exModel)
precondition(exModel.message == "Loopback is already allowed." && !exModel.messageIsError && exModel.rows.count == 3)
exModel.setInput("10.0.0.0/8")
exModel.add()
settleModel(exModel)
precondition(exModel.message == "This destination is already listed." && !exModel.messageIsError && exModel.rows.count == 3)
exModel.setInput("")

// Stale add: the input changed while the check ran, so the old answer is dropped.
modelGated = true
exModel.setInput("172.16.1.1")
exModel.add()
precondition(exModel.isChecking)
exModel.setInput("172.16.1.2")
modelGate.semaphore.signal()
settleModel(exModel)
precondition(exModel.rows.count == 3 && exModel.pendingInput == "172.16.1.2", "A stale result must not replace newer input.")
// A stale rejection stays silent: only the generation token keeps its message off the screen.
let quietMessage = exModel.message
exModel.setInput("reject")
exModel.add()
precondition(exModel.isChecking)
exModel.setInput("172.16.1.3")
modelGate.semaphore.signal()
settleModel(exModel)
precondition(exModel.message == quietMessage && exModel.pendingInput == "172.16.1.3", "A stale answer must not post a message.")
modelGated = false
exModel.setInput("")

// Remove several rows at once.
exModel.select(IndexSet([0, 2]))
precondition(exModel.canRemove)
exModel.remove(exModel.selection)
precondition(exModel.rows == ["172.16.0.0/12"] && exModel.selection.isEmpty && !exModel.canRemove && exModel.canApply)
exModel.select(IndexSet(integer: 0))
exModel.remove(IndexSet(integer: 0))
precondition(exModel.rows.isEmpty && exModel.showsEmptyHint && ExceptionsModel.emptyHint == "No exceptions. Localhost is always allowed.")

// Apply the empty list. The previous and next list leave through onApply, and the pane locks until it finishes.
var modelApplied: [(String, String)] = []
exModel.onApply = { previous, next in modelApplied.append((previous, next)) }
exModel.apply()
precondition(exModel.busy && exModel.message == "Applying…" && !exModel.canEdit && !exModel.canReload && !exModel.canApply)
precondition(modelApplied.count == 1 && modelApplied[0].0 == "10.0.0.0/8\n172.16.0.0/12" && modelApplied[0].1.isEmpty)
exModel.apply()
precondition(modelApplied.count == 1, "Apply during an apply is ignored.")
exModel.refreshIfClean()
precondition(!exModel.isChecking, "The busy lock blocks a refresh.")
exModel.setBusy(false)
precondition(!exModel.busy && exModel.canEdit)
exModel.finish(Admin.Result(ok: true, cancelled: false, message: "Saved 0 exceptions.\nThe firewall now allows nothing else."))
precondition(exModel.saved == [] && exModel.message == "The firewall now allows nothing else." && !exModel.messageIsError)
exModel.refreshIfClean()
settleModel(exModel)
precondition(exModel.rows == ["10.0.0.0/8", "172.16.0.0/12"] && exModel.saved == exModel.rows)

// In-place edit: Return validates, normalizes and closes the editor.
modelBegin(0)
precondition(exModel.isEditingRow && exModel.originalRowText == "10.0.0.0/8")
exModel.editRow(0, to: "10.1.*")
let resignsBefore = modelResigns
exModel.commitRow(0, text: "10.1.*")
precondition(exModel.isChecking)
settleModel(exModel)
precondition(exModel.rows[0] == "10.1.0.0/16" && modelResigns == resignsBefore + 1 && exModel.canApply)
modelBegin(0)
exModel.editRow(0, to: "10.1.0.0/16")
precondition(exModel.isEditingRow)
exModel.endEditingRow(0)
precondition(!exModel.isEditingRow && !exModel.isChecking, "An unchanged row needs no check.")
// Escape restores the text from when the editor opened.
modelBegin(0)
exModel.editRow(0, to: "garbage")
exModel.cancelRowEdit(0)
precondition(exModel.rows[0] == "10.1.0.0/16" && exModel.message.isEmpty)
// Closing the editor on a changed row checks it and normalizes it.
modelBegin(1)
exModel.editRow(1, to: "172.20.*")
exModel.endEditingRow(1)
precondition(exModel.isChecking && !exModel.isEditingRow)
settleModel(exModel)
precondition(exModel.rows[1] == "172.20.0.0/16")
// A duplicate edit is refused with the duplicate message and the draft stays.
modelBegin(1)
exModel.editRow(1, to: "10.1.0.0/16")
exModel.commitRow(1, text: "10.1.0.0/16")
settleModel(exModel)
precondition(exModel.message == "This destination is already listed." && exModel.rows[1] == "10.1.0.0/16")
// Stale edit: typing again while the check runs keeps the newer text.
modelGated = true
exModel.editRow(1, to: "10.2.*")
exModel.commitRow(1, text: "10.2.*")
precondition(exModel.isChecking)
exModel.editRow(1, to: "10.3.3.3")
modelGate.semaphore.signal()
settleModel(exModel)
precondition(exModel.rows[1] == "10.3.3.3", "A stale edit result must not overwrite the newer text.")
modelGated = false
exModel.editRow(1, to: "172.20.0.0/16")

// Apply checks every changed row. A refused draft is focused for correction and never reaches onApply.
modelApplied = []
exModel.editRow(1, to: "reject")
let focusesBefore = exModel.focusRequests
exModel.apply()
settleModel(exModel)
precondition(modelApplied.isEmpty && !exModel.busy)
precondition(exModel.focusRow == 1 && exModel.focusRequests == focusesBefore + 1 && exModel.selection == IndexSet(integer: 1))
precondition(exModel.message == "Enter an IPv4 address, an aligned CIDR or a trailing wildcard." && exModel.messageIsError)
exModel.editRow(1, to: "10.1.0.0/16")
exModel.apply()
settleModel(exModel)
precondition(modelApplied.isEmpty && exModel.message == "This destination is already listed.")
exModel.editRow(1, to: "172.16.*")
exModel.apply()
settleModel(exModel)
precondition(modelApplied.count == 1 && modelApplied[0].0 == "10.0.0.0/8\n172.16.0.0/12")
precondition(modelApplied[0].1 == "10.1.0.0/16\n172.16.0.0/16" && exModel.busy)
exModel.finish(Admin.Result(ok: true, cancelled: false, message: ""))
precondition(exModel.message == "Exceptions applied." && !exModel.messageIsError && !exModel.canApply)

// Apply waits for a check in flight: closing the row editor starts one.
modelApplied = []
modelBegin(0)
exModel.editRow(0, to: "10.9.*")
modelGated = true
exModel.apply()
precondition(exModel.isChecking && modelApplied.isEmpty, "Apply waits for the row check.")
modelGate.semaphore.signal()
modelGate.semaphore.signal()  // the second check, which Apply starts when the first ends
settleModel(exModel)
precondition(modelApplied.count == 1 && modelApplied[0].1 == "10.9.0.0/16\n172.16.0.0/16", "Apply continues once the check ends.")
modelGated = false

// Failure outcomes and the conflict reload state.
exModel.finish(Admin.Result(ok: false, cancelled: true, message: ""))
precondition(exModel.message == "Changes canceled." && !exModel.messageIsError && !exModel.showsReload && exModel.canEdit && exModel.canApply)
exModel.finish(Admin.Result(ok: false, cancelled: false, message: "Another firewall operation is in progress."))
precondition(exModel.message == "Could not apply exceptions." && exModel.messageIsError && !exModel.showsReload)
exModel.finish(Admin.Result(ok: false, cancelled: false, message: "Exceptions changed elsewhere. Click Reload."))
precondition(exModel.message == "Saved exceptions changed. Click Reload." && exModel.messageIsError)
precondition(exModel.showsReload && exModel.reloadTitle == "Reload" && exModel.canReload)
exModel.finish(Admin.Result(ok: false, cancelled: true, message: ""))
precondition(exModel.showsReload, "Canceling a retry keeps the recovery from the earlier conflict.")
exModel.finish(Admin.Result(ok: false, cancelled: false, message: "Another firewall operation is in progress."))
precondition(exModel.showsReload, "An unrelated failure keeps the recovery from the earlier conflict.")
modelReadResult = .success("203.0.113.0/24")
exModel.reload()
settleModel(exModel)
precondition(exModel.rows == ["203.0.113.0/24"] && !exModel.showsReload && !exModel.canApply && exModel.message.isEmpty)

// A malformed list offers a retry. Reload tries again and never asks for administrator access.
var modelProtectedCalls = 0
exModel.onReadProtected = { _ in modelProtectedCalls += 1 }
modelReadResult = .failure(CocoaError(.fileReadCorruptFile))
exModel.reload()
settleModel(exModel)
precondition(exModel.showsReload && exModel.reloadTitle == "Reload" && exModel.rows == ["203.0.113.0/24"])
precondition(exModel.message == "Could not read saved exceptions. Check the file and click Reload." && exModel.messageIsError)
exModel.reload()
settleModel(exModel)
precondition(modelProtectedCalls == 0 && exModel.showsReload)
modelReadResult = .success("")
exModel.reload()
settleModel(exModel)
precondition(!exModel.showsReload && exModel.rows.isEmpty && exModel.showsEmptyHint && exModel.message.isEmpty)

// A protected list: without a callback the message says so. The button asks for administrator access.
let denied = ExceptionsModel(read: { throw CocoaError(.fileReadNoPermission) })
denied.refreshIfClean()
settleModel(denied)
precondition(denied.saved == nil && !denied.canEdit && denied.showsReload && !denied.showsEmptyHint)
precondition(denied.reloadTitle == "Read with Administrator Access…" && denied.canReload)
precondition(denied.message == "Administrator access is needed to read exceptions." && denied.messageIsError)
var deniedCompletion: ((Admin.Result) -> Void)?
denied.onReadProtected = { deniedCompletion = $0 }
denied.reload()
settleModel(denied)
precondition(denied.busy && !denied.canReload && deniedCompletion != nil, "The protected read locks the pane while it waits.")
deniedCompletion?(Admin.Result(ok: false, cancelled: true, message: ""))
precondition(!denied.busy && denied.message == "Read canceled." && !denied.messageIsError)
precondition(denied.showsReload && denied.reloadTitle == "Read with Administrator Access…")
denied.reload()
settleModel(denied)
deniedCompletion?(Admin.Result(ok: false, cancelled: false, message: "The exception preferences are malformed."))
precondition(!denied.busy && denied.messageIsError && denied.message.hasPrefix("The exception preferences are malformed."))
precondition(denied.showsReload && denied.reloadTitle == "Reload", "A readable failure turns the button into a plain retry.")
denied.refreshIfClean()
settleModel(denied)
denied.reload()
settleModel(denied)
deniedCompletion?(Admin.Result(ok: false, cancelled: false, message: "no reason"))
precondition(denied.message == "Could not read exceptions." && denied.messageIsError)
denied.reload()
settleModel(denied)
deniedCompletion?(Admin.Result(ok: true, cancelled: false, message: "192.168.0.0/16\n10.0.0.0/8"))
precondition(denied.rows == ["192.168.0.0/16", "10.0.0.0/8"] && denied.saved == denied.rows && denied.canEdit)
precondition(!denied.showsReload && denied.message.isEmpty && !denied.busy)

// 0.0.0.0/0 asks first. Cancel keeps the list unsent, Allow sends it.
let realShowSheet = Presentation.showSheet
var sheetAlert: NSAlert?
var sheetDone: ((NSApplication.ModalResponse) -> Void)?
Presentation.showSheet = { alert, window, done in
    precondition(window === modelHost)
    sheetAlert = alert
    sheetDone = done
}
let risky = ExceptionsModel(read: { "192.168.0.0/16" }, validate: { $0 })
risky.hostWindow = { modelHost }
var riskyApplied: [(String, String)] = []
risky.onApply = { riskyApplied.append(($0, $1)) }
risky.refreshIfClean()
settleModel(risky)
risky.setInput("0.0.0.0/0")
risky.apply()
settleModel(risky)
precondition(risky.message == "This allows all IPv4 traffic outside the VPN." && !risky.messageIsError)
guard let warning = sheetAlert, let answer = sheetDone else { preconditionFailure("0.0.0.0/0 should ask for confirmation.") }
precondition(warning.alertStyle == .warning && warning.messageText == "Allow all IPv4 traffic outside the VPN?")
precondition(warning.informativeText == "The 0.0.0.0/0 exception lets all IPv4 traffic bypass the VPN, even when disconnected.")
precondition(warning.buttons.map(\.title) == ["Cancel", "Allow All IPv4"] && warning.buttons[0].keyEquivalent == "\u{1b}")
precondition(riskyApplied.isEmpty && !risky.canEdit && !risky.canApply && !risky.canReload && !risky.busy, "The sheet locks the pane.")
risky.apply()
precondition(sheetAlert === warning && riskyApplied.isEmpty, "Apply during the sheet is ignored.")
answer(.alertFirstButtonReturn)
precondition(riskyApplied.isEmpty && risky.canEdit && risky.canApply && !risky.busy)
sheetAlert = nil
risky.apply()
settleModel(risky)
precondition(sheetAlert != nil && riskyApplied.isEmpty)
sheetDone?(.alertSecondButtonReturn)
precondition(riskyApplied.count == 1 && riskyApplied[0].0 == "192.168.0.0/16" && riskyApplied[0].1 == "192.168.0.0/16\n0.0.0.0/0")
precondition(risky.busy && risky.message == "Applying…")
risky.finish(Admin.Result(ok: true, cancelled: false, message: ""))
precondition(risky.saved == ["192.168.0.0/16", "0.0.0.0/0"] && !risky.canApply)
Presentation.showSheet = realShowSheet
precondition(modelChanges > 50 && modelAnnouncements == modelChanges, "Every batch announces itself once and reports a change once.")
_ = modelObserver
modelHost.close()

func captureWindow(_ window: NSWindow, named name: String) throws {
    let frame = window.contentView!.superview!
    frame.layoutSubtreeIfNeeded()
    window.display()
    let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)!
    frame.cacheDisplay(in: frame.bounds, to: bitmap)
    let data = bitmap.representation(using: .png, properties: [:])!
    try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(name + ".png"))
}

if CommandLine.arguments.count >= 2 {
    HiddenMode.activate(app)
    window.makeKeyAndOrderFront(nil)
    selectPane(0)
        // Each footer state of Open at Login, then the default state for the plain capture.
        let states: [(String, LoginItemStatus, Error?, String)] = [
            ("general-approval", .requiresApproval, nil, "/Applications/VPN Kill Switch.app"),
            ("general-error", .enabled, NSError(domain: "SMAppServiceErrorDomain", code: 1,
                                                 userInfo: [NSLocalizedDescriptionKey: "Operation not permitted."]),
             "/Applications/VPN Kill Switch.app"),
            ("general-outside", .notRegistered, nil, "/Volumes/VPN Kill Switch/VPN Kill Switch.app")
        ]
        for (shot, status, error, bundle) in states {
            window.orderOut(nil)
            settings.present(tab: .general)
            loginItems.status = .notRegistered
            loginItems.bundle = URL(fileURLWithPath: "/Applications/VPN Kill Switch.app")
            settings.refreshLoginItem()
            loginItems.statusAfterRegister = status
            loginItems.registerError = error
            if bundle.hasPrefix("/Applications") { general.setOpenAtLogin(true) }
            loginItems.bundle = URL(fileURLWithPath: bundle)
            settings.refreshLoginItem()
            spin(0.3)
            try captureWindow(window, named: shot)
        }
        loginItems.registerError = nil
        loginItems.statusAfterRegister = .enabled
        loginItems.status = .notRegistered
        loginItems.bundle = URL(fileURLWithPath: "/Applications/VPN Kill Switch.app")
        window.orderOut(nil)
        settings.present(tab: .general)
        precondition(!general.opensAtLogin && general.loginError.isEmpty && general.installed)
        spin(0.3)
    try captureWindow(window, named: "general")
    // The Exceptions sheet: captured on its own window, and over General.
    exceptionList = ""
    settings.presentExceptions()
    waitForSheet(true)
    settle()
    sp.sync()
    spin(0.3)
    precondition(ex.rows.isEmpty && ex.showsEmptyHint && sp.fields.count == 1, "The empty screenshot must show the empty list.")
    try captureWindow(exceptionsSheet, named: "exceptions-empty")
    exceptionList = "192.168.0.0/16\n10.0.0.0/8\n203.0.113.8/32"
    settings.exceptions.refreshIfClean()
    settle()
    sp.sync()
    spin(0.3)
    try captureWindow(exceptionsSheet, named: "exceptions")
    try captureWindow(window, named: "general-exceptions-sheet")
    ex.select(IndexSet(integer: 1))
    spin(0.3)
    try captureWindow(exceptionsSheet, named: "exceptions-selected")
    ex.select([])
    spin(0.3)
    sp.edit(0)
    sp.type("203.0.113.999")
    sp.editor!.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    settle()
    spin(0.3)
    precondition(ex.messageIsError && sp.editingField === sp.rowFields[0])
    try captureWindow(exceptionsSheet, named: "exceptions-editing")
    sp.editor!.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    settle()
    sp.sync()
    ex.cancel()
    waitForSheet(false)
    selectPane(1)
}
let selectedPaneBeforeAbout = toolbar.selectedItemIdentifier
let knownWindows = app.windows
AboutPanel.present()
let about = app.windows.first { candidate in
    candidate.isVisible && !knownWindows.contains { $0 === candidate }
}!
let aboutText = descendants(about.contentView!).compactMap { $0 as? NSTextView }
precondition(aboutText.contains { view in
    guard let text = view.textStorage else { return false }
    let location = (text.string as NSString).range(of: "Open Guide").location
    guard location != NSNotFound else { return false }
    return (text.attribute(.link, at: location, effectiveRange: nil) as? URL)?.absoluteString
        == "https://github.com/ivan1911/vpn-kill-switch#readme"
}, "About should expose the guide link in its own window.")
precondition(window.isVisible && toolbar.selectedItemIdentifier == selectedPaneBeforeAbout)
HiddenMode.verify("while About is open")
if CommandLine.arguments.count >= 2 {
    try captureWindow(about, named: "about")
}
about.close()
window.close()
HiddenMode.verify("after closing the windows")
print("Passed Open at Login, diagnostics, profile editing, migration, persistence, switching, failure recovery, Exceptions and GeoIP settings." + HiddenMode.summary())
