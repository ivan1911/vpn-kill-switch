import AppKit
import SwiftUI

/// Mirrors `GeoIPStore` for the GeoIP pane and forwards the pane's commands. The store keeps all download logic.
final class GeoIPPaneModel: ObservableObject {
    static let emptyTitle = "No Database Installed"
    static let emptyHint = "Click Download Database to show country flags beside the external IPv4."
    static let fileName = "geoip.dat"

    @Published private(set) var installed = false
    @Published private(set) var sizeText = ""
    @Published private(set) var source = ""
    @Published private(set) var updatedText = ""
    @Published private(set) var downloading = false
    @Published private(set) var message = ""
    @Published private(set) var focusRequests = 0
    @Published var url = ""
    /// Set once the user types, so store changes no longer overwrite the field.
    private(set) var editedURL = false
    var onDownload: ((String) -> Void)?
    var onUpdate: (() -> Void)?

    private static let dateFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "dd.MM.yyyy HH:mm"
        return format
    }()

    var progress: String { downloading ? message : "" }
    var error: String { downloading ? "" : message }
    var fieldEnabled: Bool { !downloading }
    var canDownload: Bool { !downloading }
    var canUpdate: Bool { installed && !downloading }

    func show(_ store: GeoIPStore) {
        installed = store.database != nil
        sizeText = installed ? String(format: "%.2f MB", Double(store.byteCount) / 1_000_000) : ""
        source = store.source
        updatedText = store.updated.map(Self.dateFormat.string(from:)) ?? ""
        downloading = store.downloading
        message = store.message
        if !editedURL { url = store.source }
    }

    /// The text field's setter: marks the field as edited by the user.
    func type(_ text: String) {
        guard text != url else { return }
        editedURL = true
        url = text
    }

    func download() { onDownload?(url) }

    func update() { onUpdate?() }

    func focusURLField() { focusRequests += 1 }
}

struct GeoIPPane: View {
    @ObservedObject var model: GeoIPPaneModel
    @FocusState private var urlFocused: Bool

    var body: some View {
        Form {
            Section("Database") {
                if model.installed {
                    LabeledContent(GeoIPPaneModel.fileName) {
                        Text(model.sizeText).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Source")
                        Text(model.source)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(model.source)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    if !model.updatedText.isEmpty {
                        LabeledContent("Last Updated") {
                            Text(model.updatedText).foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Update Installed Database") { model.update() }.disabled(!model.canUpdate)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(GeoIPPaneModel.emptyTitle)
                        Text(GeoIPPaneModel.emptyHint).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                TextField("Database URL", text: Binding(get: { model.url }, set: model.type))
                    .focused($urlFocused)
                    .disabled(!model.fieldEnabled)
                    .multilineTextAlignment(.trailing)
                    .onSubmit { model.download() }
                    .accessibilityLabel("Database URL")
            } header: {
                Text("Download")
            } footer: {
                HStack(alignment: .firstTextBaseline) {
                    if model.downloading {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(model.progress).foregroundStyle(.secondary)
                        }
                    } else if !model.error.isEmpty {
                        Label(model.error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.red)
                    }
                    Spacer()
                    Button("Download Database") { model.download() }.disabled(!model.canDownload)
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.focusRequests) { _ in urlFocused = true }
    }
}
