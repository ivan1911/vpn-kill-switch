import AppKit
import SwiftUI

struct ProfileDraft: Equatable {
    let original: ServerProfile?
    private let id: UUID
    var name: String
    var client: VPNClient?
    var address: String
    var port: String
    var transport: Transport

    init(original: ServerProfile? = nil, initialClient: VPNClient? = nil) {
        self.original = original
        id = original?.id ?? UUID()
        name = original?.name ?? ""
        client = original?.client ?? initialClient
        address = original?.fields.address ?? ""
        port = original?.fields.port ?? ""
        transport = original?.fields.transport ?? .tcp
    }

    var value: ServerProfile? {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let client,
              let peer = Peer(address: address.trimmingCharacters(in: .whitespacesAndNewlines),
                              port: port.trimmingCharacters(in: .whitespacesAndNewlines),
                              transport: transport.rawValue) else { return nil }
        return ServerProfile(id: id, name: title, client: client, fields: ServerFields(peer))
    }
}

final class ProfilesPaneModel: ObservableObject {
    @Published private(set) var rows: [ServerProfile] = []
    @Published private(set) var applied: VPNConfiguration?
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published private(set) var messageIsError = false
    @Published private(set) var debugLogging = false
    @Published private(set) var logExists = false
    @Published var draft: ProfileDraft?
    @Published var removal: ServerProfile?
    @Published var confirmsEditedRemoval = false
    var initialClient: VPNClient?
    var onActivate: ((ServerProfile) -> Void)?
    var onRemove: ((ServerProfile) -> Void)?
    var onCommit: ((ProfileDraft) -> Void)?

    func show(rows: [ServerProfile], applied: VPNConfiguration?, busy: Bool, initialClient: VPNClient?) {
        self.rows = rows
        self.applied = applied
        self.busy = busy
        self.initialClient = initialClient
    }

    func show(message: String, isError: Bool) {
        self.message = message
        messageIsError = isError
    }

    func isActive(_ profile: ServerProfile) -> Bool { profile.matches(applied) }

    func canActivate(_ profile: ServerProfile) -> Bool {
        !busy && !isActive(profile) && profile.fields.peer != nil
    }

    func canRemove(_ profile: ServerProfile) -> Bool { !busy && !isActive(profile) }

    func activate(_ profile: ServerProfile) { onActivate?(profile) }

    func remove(_ profile: ServerProfile) { onRemove?(profile) }

    func beginAdd() {
        guard draft == nil, !busy else { return }
        draft = ProfileDraft(initialClient: initialClient)
    }

    func beginEdit(_ profile: ServerProfile) {
        guard draft == nil, !busy else { return }
        draft = ProfileDraft(original: profile)
    }

    func cancel() { draft = nil }

    func commit() {
        guard canCommit, let draft else { return }
        self.draft = nil
        onCommit?(draft)
    }

    func removeEditedProfile() {
        guard canRemoveEdited, let original = draft?.original else { return }
        draft = nil
        onRemove?(original)
    }

    var isDuplicate: Bool {
        draft?.value.map { candidate in rows.contains { candidate.duplicates($0) } } ?? false
    }

    var editsActiveEndpoint: Bool {
        guard let draft, let original = draft.original, isActive(original), let value = draft.value else { return false }
        return value.fields != original.fields || value.client != original.client
    }

    var canCommit: Bool {
        guard let draft, let value = draft.value, !isDuplicate else { return false }
        return value != draft.original
    }

    var canRemoveEdited: Bool {
        draft?.original.map(canRemove) ?? false
    }

    var commitTitle: String { editsActiveEndpoint ? "Save and Apply" : "Save" }

    var sheetTitle: String {
        draft?.original.map { "Edit “\($0.name)”" } ?? "Add Server"
    }

    var hint: String? {
        if isDuplicate { return "This server is already saved for this VPN client." }
        return draft?.original == nil
            ? "Use the same IPv4 address in your VPN client. Keep its original TLS SNI or Host value." : nil
    }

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

struct ProfilesPane: View {
    @ObservedObject var model: ProfilesPaneModel

    var body: some View {
        Form {
            Section {
                if model.rows.isEmpty {
                    Text("Add a server to get started.").foregroundStyle(.secondary)
                }
                ForEach(model.rows, id: \.id) { ProfileRow(model: model, profile: $0) }
            } header: {
                Text("Server")
            } footer: {
                HStack(alignment: .firstTextBaseline) {
                    if model.message.isEmpty {
                        Text("Internet traffic is allowed only through the checked server.")
                    } else {
                        Text(model.message).foregroundStyle(model.messageIsError ? Color.red : Color.secondary)
                    }
                    Spacer()
                    Button("Add Server…") { model.beginAdd() }.disabled(model.busy)
                }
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
        .onAppear { model.refreshDiagnostics() }
        .sheet(isPresented: Binding(get: { model.draft != nil }, set: { if !$0 { model.cancel() } })) {
            ProfileSheet(model: model)
        }
        .confirmationDialog("Remove “\(model.removal?.name ?? "")”?",
                            isPresented: Binding(get: { model.removal != nil }, set: { if !$0 { model.removal = nil } }),
                            titleVisibility: .visible, presenting: model.removal) { profile in
            Button("Remove", role: .destructive) { model.remove(profile) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

private struct ProfileRow: View {
    @ObservedObject var model: ProfilesPaneModel
    let profile: ServerProfile

    var body: some View {
        let active = model.isActive(profile)
        HStack(spacing: 8) {
            Image(systemName: "checkmark")
                .fontWeight(.semibold)
                .foregroundStyle(Color.accentColor)
                .opacity(active ? 1 : 0)
                .frame(width: 14)
                .accessibilityHidden(!active)
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name)
                Text("\(profile.client.name) · \(profile.fields.address):\(profile.fields.port) · \(profile.fields.transport.rawValue.uppercased())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer()
            if active { Text("In use").foregroundStyle(.secondary) }
            Menu {
                Button("Use This Server") { model.activate(profile) }.disabled(!model.canActivate(profile))
                Button("Edit…") { model.beginEdit(profile) }.disabled(model.busy)
                Divider()
                Button("Remove Server…") { model.removal = profile }.disabled(!model.canRemove(profile))
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Server actions")
        }
    }
}

private struct ProfileSheet: View {
    @ObservedObject var model: ProfilesPaneModel
    @FocusState private var nameFocused: Bool

    private var draft: Binding<ProfileDraft> {
        Binding(get: { model.draft ?? ProfileDraft() }, set: { if model.draft != nil { model.draft = $0 } })
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(model.sheetTitle)
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.top, .horizontal], 20)
            Form {
                Section {
                    TextField("Name", text: draft.name, prompt: Text("Server name"))
                        .focused($nameFocused)
                    Picker("VPN client", selection: draft.client) {
                        Text("Choose a VPN client").tag(VPNClient?.none)
                        ForEach(VPNClient.allCases, id: \.self) { Text($0.name).tag(VPNClient?.some($0)) }
                    }
                    TextField("IPv4 address", text: draft.address, prompt: Text("IPv4 address"))
                    TextField("Port", text: draft.port, prompt: Text("1–65535"))
                    Picker("Transport", selection: draft.transport) {
                        Text("TCP").tag(Transport.tcp)
                        Text("UDP").tag(Transport.udp)
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    if let hint = model.hint { Text(hint) }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .multilineTextAlignment(.trailing)
            HStack {
                if model.canRemoveEdited {
                    Button("Remove Server…") { model.confirmsEditedRemoval = true }
                }
                Spacer()
                Button("Cancel") { model.cancel() }.keyboardShortcut(.cancelAction)
                Button(model.commitTitle) { model.commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canCommit)
            }
            .padding(20)
        }
        .frame(width: 440)
        .onAppear { nameFocused = true }
        .confirmationDialog("Remove “\(model.draft?.original?.name ?? "")”?", isPresented: $model.confirmsEditedRemoval,
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) { model.removeEditedProfile() }
            Button("Cancel", role: .cancel) {}
        }
    }
}
