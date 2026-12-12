import AppKit
import SwiftUI

/// State of the General pane beyond the servers and Exceptions, which `ProfilesPaneModel` and `ExceptionsModel` own.
/// `SettingsWindow` reads the login item and fills in the Open at Login part; the Diagnostics part reads the debug
/// journal directly.
final class GeneralPaneModel: ObservableObject {
    static let approvalHint = "Allow VPN Kill Switch in System Settings → General → Login Items."
    static let moveHint = "Move VPN Kill Switch to the Applications folder to open it at login."

    @Published private(set) var loginStatus = LoginItemStatus.notRegistered
    /// False when registering from the app's current location would record a path that can disappear.
    @Published private(set) var installed = true
    @Published private(set) var loginError = ""
    @Published private(set) var debugLogging = false
    @Published private(set) var logExists = false
    var onSetOpenAtLogin: ((Bool) -> Void)?
    var onOpenLoginItems: (() -> Void)?
    var onEditExceptions: (() -> Void)?

    /// The switch is on while the app is registered, including while it waits for approval.
    var opensAtLogin: Bool { loginStatus == .enabled || loginStatus == .requiresApproval }
    /// Outside Applications the switch can still turn an existing registration off.
    var canToggle: Bool { installed || opensAtLogin }
    var needsApproval: Bool { loginStatus == .requiresApproval }
    /// Without an error or a hint, Startup has no footer, so its spacing matches the other sections.
    var showsLoginFooter: Bool { !loginError.isEmpty || needsApproval || !installed }

    func show(loginStatus: LoginItemStatus, installed: Bool, error: String) {
        self.loginStatus = loginStatus
        self.installed = installed
        loginError = error
    }

    func setOpenAtLogin(_ on: Bool) {
        guard on != opensAtLogin, canToggle else { return }
        onSetOpenAtLogin?(on)
    }

    func openLoginItems() { onOpenLoginItems?() }

    func editExceptions() { onEditExceptions?() }

    func refreshDiagnostics() {
        debugLogging = DebugLog.isEnabled
        logExists = FileManager.default.fileExists(atPath: DebugLog.fileURL.path)
    }

    func setDebugLogging(_ enabled: Bool) {
        DebugLog.isEnabled = enabled
        refreshDiagnostics()
    }

    func revealLog() {
        refreshDiagnostics()
        guard logExists else { return }
        NSWorkspace.shared.activateFileViewerSelecting([DebugLog.fileURL])
    }
}

struct GeneralPane: View {
    @ObservedObject var model: GeneralPaneModel
    let servers: ProfilesPaneModel
    let exceptions: ExceptionsModel

    var body: some View {
        Form {
            ServerSection(model: servers)
            ExceptionsSection(model: exceptions, edit: model.editExceptions)
            Section {
                Toggle(isOn: Binding(get: { model.opensAtLogin }, set: model.setOpenAtLogin)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Open at Login")
                        Text("Shows VPN Kill Switch in the menu bar after you log in. Protection works without it.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .disabled(!model.canToggle)
            } header: {
                Text("Startup")
            } footer: {
                if model.showsLoginFooter { loginFooter }
            }
            Section("Diagnostics") {
                Toggle(isOn: Binding(get: { model.debugLogging }, set: model.setDebugLogging)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Debug logging")
                        Text("Records events to a local file.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                HStack {
                    Text("Log file")
                    Text(DebugLog.fileURL.path)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    Button("Show in Finder") { model.revealLog() }.disabled(!model.logExists)
                }
            }
        }
        .formStyle(.grouped)
        .modifier(ServerPresentations(model: servers))
        .onAppear { model.refreshDiagnostics() }
    }

    private var loginFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !model.loginError.isEmpty {
                Label(model.loginError, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.red)
            }
            if model.needsApproval {
                HStack(alignment: .firstTextBaseline) {
                    Text(GeneralPaneModel.approvalHint)
                    Spacer()
                    Button("Open System Settings") { model.openLoginItems() }
                }
            } else if !model.installed && model.loginError.isEmpty {
                Text(GeneralPaneModel.moveHint)
            }
        }
    }
}
