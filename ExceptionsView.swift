import AppKit
import SwiftUI

/// What the Settings window and the app delegate hold for Exceptions: the model, which owns all behavior, the hosting
/// view that renders it (`ExceptionsPane`) and the sheet window that shows that view over Settings. This type only
/// forwards.
final class ExceptionsView {
    static let allIPv4Destination = ExceptionsModel.allIPv4Destination

    let model: ExceptionsModel
    let hostingView: NSHostingView<ExceptionsPane>
    /// Created on first use, so a test can also host `hostingView` in a window of its own.
    private(set) lazy var sheet: ExceptionsSheetWindow = {
        // The pane draws its own title, so the window's title bar is transparent and the content fills the sheet.
        let sheet = ExceptionsSheetWindow(contentRect: NSRect(origin: .zero, size: ExceptionsPane.size),
                                          styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        sheet.titlebarAppearsTransparent = true
        sheet.titleVisibility = .hidden
        sheet.isReleasedWhenClosed = false
        sheet.contentView = hostingView
        sheet.onCancel = { [weak model] in model?.cancel() }
        sheetLoaded = true
        return sheet
    }()

    /// False until the sheet exists. Until then the hosting view may live in a test's window, so nothing creates it.
    private var sheetLoaded = false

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
        model.onChange = { [weak self] in
            guard let self, self.sheetLoaded else { return }
            self.fitSheet()
        }
        model.resignRowEditor = { [weak hostingView] in RowEditing.end(in: hostingView?.window) }
    }

    /// Sizes the sheet to its rows, up to `maximumHeight` (by default what the window under it leaves free), keeping
    /// its top edge where it is so an attached sheet stays under the toolbar.
    func fitSheet(maximumHeight: CGFloat? = nil) {
        let limit = maximumHeight
            ?? sheet.sheetParent.map { $0.contentLayoutRect.height - ExceptionsPane.parentMargin }
            ?? ExceptionsPane.size.height
        let height = max(ExceptionsPane.minimumHeight, min(ExceptionsPane.idealHeight(for: model), limit))
        let frame = sheet.frame
        guard frame.height != height else { return }
        sheet.setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height),
                       display: true, animate: sheet.isVisible)
    }

    func refreshIfClean() { model.refreshIfClean() }
    func setBusy(_ value: Bool) { model.setBusy(value) }
    func finish(_ result: Admin.Result) { model.finish(result) }
}
