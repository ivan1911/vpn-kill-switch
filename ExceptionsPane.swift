import AppKit
import SwiftUI

/// The Exceptions sheet: a grouped form around a list of editable destinations, with Cancel and Apply below it.
/// `ExceptionsModel` owns every rule and message. The view renders it, and the row fields report edit events to it
/// (see `RowField`). Escape is handled by the sheet window (`ExceptionsSheetWindow`), after the field editors.
struct ExceptionsPane: View {
    static let title = "Exceptions"
    static let hint = "These destinations bypass the VPN, even when disconnected. Localhost is always allowed."
    /// The sheet's width and its height before it fits its rows (`ExceptionsView.fitSheet`). The height fits under the
    /// Settings toolbar at the window's minimum content height (424 pt), so the sheet never hangs below the window.
    static let size = NSSize(width: 540, height: 392)
    /// What the sheet leaves free of the Settings content below it.
    static let parentMargin: CGFloat = 32
    static let minimumHeight: CGFloat = 260
    /// Title, the − + bar, the hint and the buttons around the list rows.
    private static let chromeHeight: CGFloat = 224

    /// The height that shows every row without scrolling, the new-exception row and the footer included.
    static func idealHeight(for model: ExceptionsModel) -> CGFloat {
        let rowCount = model.rows.count + 1 + (model.showsEmptyHint ? 1 : 0)
        return chromeHeight + CGFloat(rowCount) * rowHeight + (model.message.isEmpty ? 0 : 20)
    }
    static let newEntryPlaceholder = "IPv4, CIDR or 192.168.*"
    static let rowHeight: CGFloat = 37

    @ObservedObject var model: ExceptionsModel

    var body: some View {
        VStack(spacing: 0) {
            Text(Self.title)
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.top, .horizontal], 20)
            ScrollViewReader { proxy in
                form.onChange(of: model.revealRequests) { _ in
                    withAnimation { proxy.scrollTo(Self.barID, anchor: .bottom) }
                }
            }
            HStack {
                if model.showsReload {
                    Button(model.reloadTitle) { model.reload() }.disabled(!model.canReload)
                }
                Spacer()
                Button("Cancel") { model.cancel() }.disabled(!model.canCancel)
                Button("Apply") { model.apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canApply)
            }
            .padding(20)
        }
    }

    private static let barID = "exceptions-footer"

    private var form: some View {
        Form {
            Section {
                list
                HStack(spacing: 4) {
                    Button { model.remove(model.selection) } label: {
                        Image(systemName: "minus").frame(width: 20, height: 20)
                    }
                    .help("Remove selected exceptions")
                    .accessibilityLabel("Remove selected exceptions")
                    .disabled(!model.canRemove)
                    Button { model.add() } label: {
                        Image(systemName: "plus").frame(width: 20, height: 20)
                    }
                    .help("Add exception")
                    .accessibilityLabel("Add exception")
                    .disabled(!model.canAdd)
                    Spacer()
                }
                .buttonStyle(.borderless)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.hint)
                    if !model.message.isEmpty {
                        Text(model.message).foregroundStyle(model.messageIsError ? Color.red : Color.secondary)
                    }
                }
                .id(Self.barID)
            }
        }
        .formStyle(.grouped)
        // The sheet's material shows behind the title and the buttons; the form must not paint a second background.
        .scrollContentBackground(.hidden)
    }

    private var list: some View {
        let rowCount = model.rows.count + 1 + (model.showsEmptyHint ? 1 : 0)
        let insets = EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)
        return List(selection: selection) {
            if model.showsEmptyHint {
                Text(ExceptionsModel.emptyHint).foregroundStyle(.secondary).listRowInsets(insets)
            }
            ForEach(model.rowIDs, id: \.self) { id in
                RowField(model: model, target: .row(id), text: text(of: id), enabled: fieldsEnabled)
                    .listRowInsets(insets)
                    .tag(id as UUID?) // matches the optional selection binding
            }
            HStack(spacing: 8) {
                Text("New exception")
                RowField(model: model, target: .newEntry, text: model.pendingInput, enabled: fieldsEnabled,
                         revision: model.inputRevision)
            }
            .listRowInsets(insets)
        }
        .listStyle(.inset)
        .environment(\.defaultMinListRowHeight, Self.rowHeight)
        .scrollContentBackground(.hidden)
        .scrollDisabled(true)
        .frame(height: CGFloat(rowCount) * Self.rowHeight + 10)
        .padding(.horizontal, -10)
        .padding(.vertical, -10)
        .offset(y: -10)
        .background(ListClickRouter(focusRow: model.focusRow, focusRequests: model.focusRequests))
        .onDeleteCommand { if model.canRemove { model.remove(model.selection) } }
        .accessibilityLabel("Direct IPv4 destinations")
    }

    /// Rows stay editable while a check runs, so a refused Return keeps its editor. They lock when the model is
    /// busy or confirming, and before the first read.
    private var fieldsEnabled: Bool { model.saved != nil && !model.busy && !model.confirmingAllIPv4 }

    private func text(of id: UUID) -> String {
        model.rowIDs.firstIndex(of: id).map { model.rows[$0] } ?? ""
    }

    /// The list selects one row at a time: − and Delete remove that row.
    private var selection: Binding<UUID?> {
        Binding(
            get: { model.selection.first.flatMap { model.rowIDs.indices.contains($0) ? model.rowIDs[$0] : nil } },
            set: { id in model.select(id.flatMap { model.rowIDs.firstIndex(of: $0) }.map { IndexSet(integer: $0) } ?? []) }
        )
    }
}

/// An AppKit text field for one list row, or for the new-exception row. A SwiftUI `TextField` inside a `List` has no
/// key view loop and cannot end an edit on Tab or on a click outside, so the field reports the edit events itself:
/// every rule stays in `ExceptionsModel`, and this type only translates events into its intents.
struct RowField: NSViewRepresentable {
    enum Target: Equatable {
        case row(UUID)
        case newEntry
    }

    let model: ExceptionsModel
    let target: Target
    let text: String
    let enabled: Bool
    /// For the new-exception field: the model's `inputRevision`, so each write to the input reaches the field.
    var revision = 0

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> RowTextField {
        let field = RowTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        switch target {
        case .row:
            field.setAccessibilityLabel("Exception address")
        case .newEntry:
            field.alignment = .right
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .right
            field.placeholderAttributedString = NSAttributedString(string: ExceptionsPane.newEntryPlaceholder, attributes: [
                .foregroundColor: NSColor.tertiaryLabelColor,
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
                .paragraphStyle: paragraph
            ])
            field.setAccessibilityLabel("New exception")
        }
        field.onFocus = { [weak coordinator = context.coordinator] in coordinator?.focused() }
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: RowTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        field.isEnabled = enabled
        if let editor = field.currentEditor() as? NSTextView {
            // A live row edit is never overwritten. The new-exception field follows the model even while it is
            // edited, because only the model empties it (after an add) or replaces it (after a reload).
            if target == .newEntry, editor.string != text { editor.string = text }
        } else if field.stringValue != text {
            field.stringValue = text
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: RowTextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? field.intrinsicContentSize.width, height: field.intrinsicContentSize.height)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: RowField

        init(_ parent: RowField) { self.parent = parent }

        private var model: ExceptionsModel { parent.model }
        var isNewEntry: Bool { parent.target == .newEntry }
        /// The model's index of this row, or `nil` for the new-exception field and for a row that is gone.
        var row: Int? {
            guard case .row(let id) = parent.target else { return nil }
            return model.rowIDs.firstIndex(of: id)
        }

        /// The field became first responder: a row field selects its row alone, as a click on it would.
        func focused() {
            if let row, model.selection != IndexSet(integer: row) { model.select(IndexSet(integer: row)) }
        }

        func control(_ control: NSControl, textShouldBeginEditing fieldEditor: NSText) -> Bool { model.canEdit }

        func controlTextDidBeginEditing(_ notification: Notification) {
            if let row { model.beginEditingRow(row) }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if let row { model.editRow(row, to: field.stringValue) } else if isNewEntry { model.setInput(field.stringValue) }
        }

        /// Focus loss, a click elsewhere or Tab: the model checks a changed row, keeps an invalid draft on screen.
        func controlTextDidEndEditing(_ notification: Notification) {
            if let row { model.endEditingRow(row) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                // Always consumed: otherwise Return would reach the default button and apply the list.
                if isNewEntry {
                    model.add()
                } else if let row {
                    model.commitRow(row, text: textView.string)
                }
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                // Escape belongs to the edit first: a row restores its text, the new-exception field clears.
                // Only with nothing to undo does it reach the sheet, which cancels. The field editor would otherwise
                // turn an unconsumed Escape into completion, so it is handed to the sheet here.
                if let row {
                    model.cancelRowEdit(row)
                    return true
                }
                guard isNewEntry else { return false }
                if model.clearInput() { return true }
                guard let sheet = control.window as? ExceptionsSheetWindow else { return false }
                sheet.cancelOperation(control)
                return true
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
                // A List has no key view loop, so Tab moves to the neighbouring row field itself. Leaving the field
                // ends its edit, which reaches `controlTextDidEndEditing`.
                guard let field = control as? NSTextField, let table = RowEditing.table(containing: field),
                      let window = field.window else { return false }
                let backwards = selector == #selector(NSResponder.insertBacktab(_:))
                if let next = RowEditing.neighbour(of: field, in: table, backwards: backwards) {
                    window.makeFirstResponder(next)
                } else if backwards {
                    RowEditing.end(in: window)
                } else {
                    return false
                }
                return true
            default:
                return false
            }
        }
    }
}

/// The text field of a row. It knows when it is being edited, to draw an editing background and a focus ring in place
/// of its row's selection highlight.
final class RowTextField: NSTextField {
    var onFocus: (() -> Void)?
    /// The row is selected and the list is active, so AppKit draws it in the accent color and its text must be light.
    private(set) var emphasizedRow = false { didSet { refreshStyle() } }
    private var editing = false { didSet { refreshStyle() } }
    private var backgroundStyleObservation: NSKeyValueObservation?
    /// The list row this field sits in. While the field is edited its accent highlight is hidden, so the editor reads
    /// as a field with a thin focus ring rather than a white box inside a thick blue frame.
    private weak var rowView: NSTableRowView?

    override var isEnabled: Bool {
        didSet { refreshStyle() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        backgroundStyleObservation = nil
        guard window != nil else { return }
        var ancestor = superview
        while let candidate = ancestor, !(candidate is NSTableCellView) { ancestor = candidate.superview }
        // The list row tells its cell how its background looks. Follow it, as `NSTableCellView.textField` does.
        guard let cell = ancestor as? NSTableCellView else { return }
        rowView = cell.superview as? NSTableRowView
        backgroundStyleObservation = cell.observe(\.backgroundStyle, options: [.initial, .new]) { [weak self] cell, _ in
            self?.emphasizedRow = cell.backgroundStyle == .emphasized
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            editing = true
            onFocus?()
        }
        return accepted
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        editing = false
    }

    private func refreshStyle() {
        drawsBackground = editing
        backgroundColor = .textBackgroundColor
        focusRingType = editing ? .exterior : .none
        if let rowView, let table = rowView.superview as? NSTableView ?? RowEditing.table(containing: rowView) {
            let style: NSTableView.SelectionHighlightStyle = editing ? .none : table.selectionHighlightStyle
            if rowView.selectionHighlightStyle != style {
                rowView.selectionHighlightStyle = style
                rowView.needsDisplay = true
            }
        }
        if !isEnabled {
            textColor = .disabledControlTextColor
        } else if editing {
            textColor = .controlTextColor
        } else {
            textColor = emphasizedRow ? .alternateSelectedControlTextColor : .controlTextColor
        }
    }
}

/// How the rows find each other and the list table behind the SwiftUI `List`.
enum RowEditing {
    /// The row or new-exception field whose editor is the window's first responder.
    static func activeField(in window: NSWindow) -> NSTextField? {
        guard let editor = window.firstResponder as? NSTextView, let field = editor.delegate as? NSTextField,
              field.delegate is RowField.Coordinator else { return nil }
        return field
    }

    static func table(containing view: NSView) -> NSTableView? {
        var current: NSView? = view
        while let candidate = current, !(candidate is NSTableView) { current = candidate.superview }
        return current as? NSTableView
    }

    static func fields(in view: NSView) -> [NSTextField] {
        var found: [NSTextField] = []
        if let field = view as? NSTextField, field.delegate is RowField.Coordinator { found.append(field) }
        for subview in view.subviews { found += fields(in: subview) }
        return found
    }

    static func neighbour(of field: NSTextField, in table: NSTableView, backwards: Bool) -> NSTextField? {
        var row = table.row(for: field) + (backwards ? -1 : 1)
        while table.numberOfRows > row, row >= 0 {
            if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true),
               let next = fields(in: cell).first(where: \.isEnabled) { return next }
            row += backwards ? -1 : 1
        }
        return nil
    }

    /// Ends the open row editor and hands focus to the list, so Delete and Return keep their list meaning.
    static func end(in window: NSWindow?) {
        guard let window, let field = activeField(in: window) else { return }
        if let table = table(containing: field), window.makeFirstResponder(table) { return }
        window.makeFirstResponder(nil)
    }
}

/// One local mouse-down monitor for the pane. AppKit does not end an edit when a click lands on inert pane space,
/// and a SwiftUI list row takes a click for selection before its text field sees it, so both are routed here.
struct ListClickRouter: NSViewRepresentable {
    let focusRow: Int?
    /// The model's focus request counter. It is an input so SwiftUI updates this view when a request arrives.
    let focusRequests: Int

    func makeNSView(context: Context) -> RouterView { RouterView(handledFocus: focusRequests) }

    func updateNSView(_ view: RouterView, context: Context) { view.focus(row: focusRow, requests: focusRequests) }

    final class RouterView: NSView {
        private var monitor: Any?
        private var handledFocus: Int

        init(handledFocus: Int) {
            self.handledFocus = handledFocus
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("Use init(handledFocus:)") }

        /// Applies a "select and edit this row" request from the model, which asks for it after a refused draft.
        func focus(row: Int?, requests: Int) {
            guard requests != handledFocus else { return }
            handledFocus = requests
            guard let row else { return }
            // A busy Mac can take a while to fill a scrolled-in cell, so keep trying for about two seconds.
            DispatchQueue.main.async { [weak self] in self?.focusRow(row, attempts: 100) }
        }

        private var table: NSTableView? {
            var host: NSView? = superview
            while let candidate = host, !(candidate is NSHostingView<ExceptionsPane>) { host = candidate.superview }
            guard let host else { return nil }
            var queue = [host]
            while !queue.isEmpty {
                let view = queue.removeFirst()
                if let table = view as? NSTableView { return table }
                queue += view.subviews
            }
            return nil
        }

        private func focusRow(_ row: Int, attempts: Int) {
            guard let table, row < table.numberOfRows else { return }
            table.scrollToVisible(table.rect(ofRow: row))
            // A row that was scrolled away may not have its field yet: SwiftUI fills a new cell a moment later. A reused
            // cell can also still hold another row's field until SwiftUI updates it, so the field must belong to `row`.
            guard let field = table.view(atColumn: 0, row: row, makeIfNecessary: true).flatMap({ RowEditing.fields(in: $0).first }),
                  field.window != nil, (field.delegate as? RowField.Coordinator)?.row == row else {
                if attempts > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.focusRow(row, attempts: attempts - 1) }
                }
                return
            }
            // An editor that is already open is only reselected: selectText would end that edit and validate again.
            if let editor = field.currentEditor() { editor.selectAll(nil) } else { field.selectText(nil) }
        }

        override func viewDidMoveToWindow() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                self?.route(event) ?? event
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

        func route(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window, let root = window.contentView else { return event }
            let hit = root.superview?.hitTest(event.locationInWindow)
            // 1. A click outside the field being edited ends that edit first.
            if let editing = RowEditing.activeField(in: window), hit?.isDescendant(of: editing) != true,
               hit !== window.firstResponder {
                window.makeFirstResponder(nil)
            }
            // 2. A single click on a row's text selects that row and edits it.
            guard event.clickCount == 1, let field = rowField(under: event.locationInWindow, hit: hit), field.isEnabled,
                  let coordinator = field.delegate as? RowField.Coordinator else { return event }
            if let row = coordinator.row { coordinator.parent.model.select(IndexSet(integer: row)) }
            window.makeFirstResponder(field)
            return nil
        }

        private func rowField(under point: NSPoint, hit: NSView?) -> NSTextField? {
            guard let hit, let table = RowEditing.table(containing: hit) else { return nil }
            let row = table.row(at: table.convert(point, from: nil))
            guard row >= 0, let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) else { return nil }
            return RowEditing.fields(in: cell).first { $0.convert($0.bounds, to: nil).contains(point) }
        }
    }
}

/// General's Exceptions section: what exceptions are and the button that opens the editor sheet. It lists no entries.
/// After an apply closes the sheet, its outcome stays here until the sheet opens again.
struct ExceptionsSection: View {
    static let summary = "Destinations allowed outside the VPN, like a home printer."

    @ObservedObject var model: ExceptionsModel
    let edit: () -> Void

    var body: some View {
        Section {
            HStack(alignment: .firstTextBaseline) {
                Text(Self.summary)
                Spacer()
                Button("Edit Exceptions…", action: edit)
            }
        } header: {
            Text("Exceptions")
        } footer: {
            if !model.message.isEmpty {
                Text(model.message).foregroundStyle(model.messageIsError ? Color.red : Color.secondary)
            }
        }
    }
}

/// The window of the Exceptions sheet. Escape cancels the sheet unless a row or the new-exception field is being
/// edited: then the field handles it first (see `RowField.Coordinator`) and hands it here only with nothing to undo.
final class ExceptionsSheetWindow: NSWindow {
    var onCancel: (() -> Void)?

    override func cancelOperation(_ sender: Any?) { onCancel?() }

    /// The list does not pass Escape up the responder chain, so a plain Escape is taken before it reaches the list.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
           RowEditing.activeField(in: self) == nil {
            cancelOperation(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
