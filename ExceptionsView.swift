import AppKit
import SwiftUI

/// What the Settings window and the app delegate hold for the Exceptions tab: the model, which owns all behavior,
/// and the hosting view that renders it (`ExceptionsPane`). This type only forwards.
final class ExceptionsView {
    static let allIPv4Destination = ExceptionsModel.allIPv4Destination

    let model: ExceptionsModel
    let hostingView: NSHostingView<ExceptionsPane>

    var onApply: ((_ previous: String, _ next: String) -> Void)? {
        get { model.onApply }
        set { model.onApply = newValue }
    }
    var onReadProtected: ((_ completion: @escaping (Admin.Result) -> Void) -> Void)? {
        get { model.onReadProtected }
        set { model.onReadProtected = newValue }
    }
    var isChecking: Bool { model.isChecking }

    init(read: (() throws -> String)? = nil, validate: ((String) throws -> String)? = nil) {
        model = ExceptionsModel(read: read, validate: validate)
        hostingView = NSHostingView(rootView: ExceptionsPane(model: model))
        hostingView.sizingOptions = []
        model.hostWindow = { [weak hostingView] in hostingView?.window }
        model.resignRowEditor = { [weak hostingView] in RowEditing.end(in: hostingView?.window) }
    }

    func refreshIfClean() { model.refreshIfClean() }
    func setBusy(_ value: Bool) { model.setBusy(value) }
    func finish(_ result: Admin.Result) { model.finish(result) }
}
