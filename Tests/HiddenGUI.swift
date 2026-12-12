// Shared by the AppKit suites. With VPN_TESTS_HIDDEN=1 every window the process orders onto the screen is
// transparent before it appears (frames and cacheDisplay still work), and the suites never activate the app.
import AppKit
import CoreGraphics
import ObjectiveC

enum HiddenMode {
    static let enabled = ProcessInfo.processInfo.environment["VPN_TESTS_HIDDEN"] == "1"
    private(set) static var hiddenOrders = 0
    private(set) static var checks = 0

    /// Call before the first window exists.
    static func install() {
        guard enabled else { return }
        let order = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.order(_:relativeTo:)))!
        let hidden = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.hiddenOrder(_:relativeTo:)))!
        method_exchangeImplementations(order, hidden)
        // orderFrontRegardless skips order(_:relativeTo:).
        let regardless = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.orderFrontRegardless))!
        method_exchangeImplementations(regardless, class_getInstanceMethod(NSWindow.self, #selector(NSWindow.hiddenOrderFrontRegardless))!)
    }

    static func activate(_ app: NSApplication) {
        if !enabled { app.activate(ignoringOtherApps: true) }
    }

    static func noteHiddenOrder() { hiddenOrders += 1 }

    /// Fails when anything is on screen with visible pixels, the app is active or it is the frontmost app.
    static func verify(_ moment: String) {
        guard enabled else { return }
        checks += 1
        let pid = ProcessInfo.processInfo.processIdentifier
        precondition(!NSApp.isActive, "The app became active \(moment).")
        precondition(NSWorkspace.shared.frontmostApplication?.processIdentifier != pid, "The app took focus \(moment).")
        precondition(NSApp.windows.allSatisfy { !$0.isVisible || $0.alphaValue == 0 }, "A window is opaque \(moment).")
        let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let seen = all.filter {
            ($0[kCGWindowOwnerPID as String] as? Int32) == pid && (($0[kCGWindowAlpha as String] as? Double) ?? 1) > 0
        }
        precondition(seen.isEmpty, "\(seen.count) window(s) visible on screen \(moment): \(seen)")
    }

    static func summary() -> String {
        enabled ? " (hidden mode: \(checks) checks, \(hiddenOrders) window orders made transparent, app never active)" : ""
    }
}

extension NSWindow {
    @objc fileprivate func hiddenOrder(_ place: NSWindow.OrderingMode, relativeTo other: Int) {
        alphaValue = 0
        ignoresMouseEvents = true
        HiddenMode.noteHiddenOrder()
        hiddenOrder(place, relativeTo: other)
    }

    @objc fileprivate func hiddenOrderFrontRegardless() {
        alphaValue = 0
        ignoresMouseEvents = true
        HiddenMode.noteHiddenOrder()
        hiddenOrderFrontRegardless()
    }
}
