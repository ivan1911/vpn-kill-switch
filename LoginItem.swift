import Foundation
import ServiceManagement

/// What macOS reports for the app's login item.
enum LoginItemStatus: String {
    case enabled, notRegistered, requiresApproval, notFound
}

/// The thin seam around `SMAppService.mainApp`. The app uses `mainApp`; the Settings suite passes a fake,
/// so a test run never reads or changes the user's real login items.
struct LoginItems {
    var status: () -> LoginItemStatus
    var register: () throws -> Void
    var unregister: () throws -> Void
    var openSystemSettings: () -> Void
    /// Where the running app bundle lives. Registering records this copy of the app.
    var bundleURL: () -> URL

    static let mainApp = LoginItems(
        status: {
            switch SMAppService.mainApp.status {
            case .enabled: return .enabled
            case .requiresApproval: return .requiresApproval
            case .notFound: return .notFound
            case .notRegistered: return .notRegistered
            @unknown default: return .notFound
            }
        },
        register: { try SMAppService.mainApp.register() },
        unregister: { try SMAppService.mainApp.unregister() },
        openSystemSettings: { SMAppService.openSystemSettingsLoginItems() },
        bundleURL: { Bundle.main.bundleURL }
    )

    /// True when the app runs from /Applications or ~/Applications. A copy on a disk image, a translocated copy
    /// or a development build elsewhere would record a path that can disappear, so the switch stays off there.
    static func isInstalled(_ bundle: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let path = bundle.resolvingSymlinksInPath().standardizedFileURL.path
        let folders = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.path + "/" }
        return !path.contains("/AppTranslocation/") && folders.contains { path.hasPrefix($0) }
    }

    /// `register()` when the item is already registered and `unregister()` when it is already gone
    /// change nothing the user asked for, so they count as success.
    static func isAlreadyDone(_ error: Error, registering: Bool) -> Bool {
        let code = (error as NSError).code
        return registering ? code == Int(kSMErrorAlreadyRegistered) : code == Int(kSMErrorJobNotFound)
    }
}
