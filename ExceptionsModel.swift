import AppKit

/// The Exceptions state machine, with no view in it. A renderer (`ExceptionsPane`) shows the
/// published state and sends intents. All state is read and written on the main thread. Every checker process
/// runs on the dedicated serial `work` queue and answers on the main queue.
///
/// Each intent and each asynchronous answer is one batch: `objectWillChange` fires once before it, and `onChange`
/// runs once after it. A renderer that reads the properties from `onChange` always sees a consistent state.
final class ExceptionsModel: ObservableObject {
    static let allIPv4Destination = "0.0.0.0/0"
    static let emptyHint = "No exceptions. Localhost is always allowed."
    static let readWithAdministratorTitle = "Read with Administrator Access…"
    static let reloadTitle = "Reload"

    // MARK: Callbacks

    /// Receives the previous and the next list, newline-separated, when the user applies a valid change.
    var onApply: ((_ previous: String, _ next: String) -> Void)?
    /// Reads the saved list with administrator access and answers through the completion.
    var onReadProtected: ((_ completion: @escaping (Admin.Result) -> Void) -> Void)?
    /// The window that hosts the 0.0.0.0/0 confirmation sheet.
    var hostWindow: () -> NSWindow? = { nil }
    /// Asks the renderer to end the row editor that is open. The renderer answers with `endEditingRow`.
    var resignRowEditor: (() -> Void)?
    /// Runs after each batch of state changes.
    var onChange: (() -> Void)?
    /// Closes the editor sheet: after Cancel, and after a successful Apply.
    var onClose: (() -> Void)?

    // MARK: Published state

    /// The list on screen, including drafts being typed.
    private(set) var rows: [String] = []
    /// One stable identity per row, parallel to `rows`. A renderer uses it for list identity and selection.
    private(set) var rowIDs: [UUID] = []
    /// The last list read or applied. `nil` until the first read succeeds.
    private(set) var saved: [String]?
    /// The text of the new-exception field, as typed.
    private(set) var pendingInput = "" { didSet { inputRevision &+= 1 } }
    /// Changes with every write to `pendingInput`, even when the text ends where it started. Typing and clearing
    /// before the list renders again would otherwise look unchanged, and the field would keep the typed text.
    private(set) var inputRevision = 0
    /// The selected rows.
    private(set) var selection = IndexSet()
    private(set) var message = ""
    private(set) var messageIsError = false
    /// The row to select and edit after a draft was refused. It matters only when `focusRequests` changes.
    private(set) var focusRow: Int?
    private(set) var focusRequests = 0
    /// Counts additions. The renderer scrolls to the selected row when it changes.
    private(set) var revealRequests = 0
    /// Reads and validations in flight.
    private(set) var working = 0
    private(set) var busy = false
    private(set) var confirmingAllIPv4 = false
    private(set) var needsProtectedRead = false
    private(set) var needsReadRetry = false
    private(set) var needsConflictReload = false
    /// The row text when its editor opened. `nil` when no row editor is open.
    private(set) var originalRowText: String?

    var isChecking: Bool { working > 0 }
    var isEditingRow: Bool { originalRowText != nil }
    var trimmedInput: String { pendingInput.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canEdit: Bool { !operationBlocked && working == 0 && saved != nil }
    var canAdd: Bool { canEdit && !trimmedInput.isEmpty }
    var canRemove: Bool { canEdit && !selection.isEmpty }
    var canApply: Bool { canEdit && (rows != saved || !trimmedInput.isEmpty) }
    var showsReload: Bool { needsProtectedRead || needsReadRetry || needsConflictReload }
    var reloadTitle: String { needsProtectedRead ? Self.readWithAdministratorTitle : Self.reloadTitle }
    var canReload: Bool { !operationBlocked && working == 0 }
    var showsEmptyHint: Bool { saved != nil && rows.isEmpty }
    /// Cancel waits while a change is being applied or confirmed, so its outcome is not lost.
    var canCancel: Bool { !operationBlocked }

    private var operationBlocked: Bool { busy || confirmingAllIPv4 }

    // MARK: Private state

    private let read: () throws -> String
    private let validate: (String) throws -> String
    // Every checker process runs here, never on the main thread.
    private let work = DispatchQueue(label: "vpn-ks.exceptions.check", qos: .userInitiated)
    // Bumped by anything that can invalidate a pending result: typing, reload, add, remove.
    private var generation = 0
    private var applyWhenIdle = false
    private var batchDepth = 0

    private struct ReadError: Error {
        let exitCode: Int
        let message: String
    }

    // Use the same parser as the privileged service when previewing an entry.
    // This waits for the process, so call it only from the background `work` queue.
    private static func check(_ arguments: [String], script: String = Commands.check) throws -> String {
        let task = Process()
        let output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script, "vpn-ks"] + arguments
        task.standardOutput = output
        task.standardError = output
        try task.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard task.terminationStatus == 0 else {
            throw ReadError(exitCode: Int(task.terminationStatus), message: message)
        }
        return message
    }

    init(read: (() throws -> String)? = nil, validate: ((String) throws -> String)? = nil) {
        self.read = read ?? { try Self.check(["--list-direct"]) }
        self.validate = validate ?? {
            try Self.check([$0], script: "printf '%s\\n' \"$1\" | /bin/sh -c " + Admin.quote(Commands.check) + " _ --validate-direct -")
        }
    }

    /// Groups changes so observers hear about them once, after the outermost one.
    private func update(_ body: () -> Void) {
        if batchDepth == 0 { objectWillChange.send() }
        batchDepth += 1
        body()
        batchDepth -= 1
        if batchDepth == 0 { onChange?() }
    }

    private func post(_ text: String, error: Bool = false) {
        message = text
        messageIsError = error
    }

    // MARK: Intents

    /// The user typed in the new-exception field.
    func setInput(_ text: String) {
        update {
            generation += 1
            pendingInput = text
        }
    }

    /// The renderer's selection changed.
    func select(_ rows: IndexSet) {
        guard rows != selection else { return }
        update { selection = rows }
    }

    /// Reads the saved list when nothing unsaved or in flight would be lost.
    func refreshIfClean() {
        if !operationBlocked && working == 0 && originalRowText == nil
            && (saved == nil || (saved == rows && trimmedInput.isEmpty)) {
            loadList(authorize: false)
        }
    }

    /// The Reload button. In the protected-read state the same button asks for administrator access.
    func reload() { loadList(authorize: needsProtectedRead) }

    func setBusy(_ value: Bool) {
        update {
            if value { endRowEditing() }
            busy = value
        }
    }

    /// Adds the pending input after it passes the checker.
    func add() {
        guard !operationBlocked, working == 0, saved != nil else { return }
        update { appendInput() }
    }

    func remove(_ indexes: IndexSet) {
        guard !operationBlocked, working == 0, saved != nil else { return }
        update {
            endRowEditing()
            generation += 1
            for i in indexes.reversed() where rows.indices.contains(i) {
                rows.remove(at: i)
                rowIDs.remove(at: i)
            }
            selection = []
            post("")
        }
    }

    /// The user typed in a row's editor.
    func editRow(_ row: Int, to text: String) {
        update {
            generation += 1
            if rows.indices.contains(row) { rows[row] = text }
        }
    }

    func beginEditingRow(_ row: Int) {
        if rows.indices.contains(row) { originalRowText = rows[row] }
    }

    /// The row editor closed. A changed row is checked and normalized in the background.
    func endEditingRow(_ row: Int) {
        update {
            defer { originalRowText = nil }
            if rows.indices.contains(row), let original = originalRowText, rows[row] != original {
                let raw = rows[row]
                validated(raw, replacing: row) { [weak self] value in
                    guard let self, self.rows.indices.contains(row), self.rows[row] == raw else { return }
                    self.rows[row] = value
                }
            }
        }
    }

    /// Return in a row editor: check `raw` and, if it is accepted, close the editor on the normalized value.
    func commitRow(_ row: Int, text raw: String) {
        guard rows.indices.contains(row) else { return }
        update {
            validated(raw, replacing: row) { [weak self] value in
                guard let self, self.rows.indices.contains(row), self.rows[row] == raw else { return }
                self.settleRow(row, on: value)
            }
        }
    }

    /// Escape in a row editor: restore the text from when it opened.
    func cancelRowEdit(_ row: Int) {
        guard rows.indices.contains(row) else { return }
        update {
            generation += 1
            post("")
            settleRow(row, on: originalRowText ?? rows[row])
        }
    }

    /// Cancel or Escape in the sheet: unapplied drafts are discarded, then the sheet closes.
    func cancel() {
        guard canCancel else { return }
        // Any open editor, the new-exception field's too, closes first: an editor left open would keep its text
        // on screen after the model empties it.
        resignRowEditor?()
        update {
            applyWhenIdle = false
            if let saved {
                // Same identities for unchanged rows, an empty input and no message, as after a fresh read.
                showList(saved.joined(separator: "\n"))
            } else {
                generation += 1
                endRowEditing()
                pendingInput = ""
                selection = []
                post("")
            }
        }
        onClose?()
    }

    /// Escape in the new-exception field: typed text is cleared first, so a second Escape closes the sheet.
    /// Answers whether there was text to clear.
    func clearInput() -> Bool {
        guard !pendingInput.isEmpty else { return false }
        update {
            generation += 1
            pendingInput = ""
        }
        return true
    }

    /// Applies the list. It waits for checks in flight, then checks every changed row, asks to confirm
    /// 0.0.0.0/0, and hands the previous and next list to `onApply`.
    func apply() {
        guard !operationBlocked, saved != nil, onApply != nil else { return }
        update {
            endRowEditing()
            // Leaving a row editor starts its own check. Apply continues once it finishes.
            if working > 0 { applyWhenIdle = true; return }
            if trimmedInput.isEmpty { validateChangedRows() } else { appendInput { [weak self] in self?.validateChangedRows() } }
        }
    }

    /// The outcome of the apply callback.
    func finish(_ result: Admin.Result) {
        defer { if result.ok { onClose?() } }
        update {
            let conflict = Admin.Failure(.exceptions, result: result)?.requiresReload == true
            if result.ok {
                saved = rows
                needsConflictReload = false
            } else if conflict {
                needsConflictReload = true
            }
            let lastLine = result.message.split(separator: "\n").last.map(String.init)
            setBusy(false)
            if result.ok {
                post(lastLine ?? "Exceptions applied.")
            } else if result.cancelled {
                post("Changes canceled.")
            } else {
                post(conflict ? "Saved exceptions changed. Click Reload." : "Could not apply exceptions.", error: true)
            }
        }
    }

    // MARK: Reading

    private func loadList(authorize: Bool) {
        guard !operationBlocked, working == 0 else { return }
        update { working += 1 }
        let read = self.read
        work.async { [weak self] in
            let result = Result { try read() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.update {
                    self.working -= 1
                    switch result {
                    case .success(let list): self.showList(list)
                    case .failure(let error): self.readFailed(error, authorize: authorize)
                    }
                }
            }
        }
    }

    private func readFailed(_ error: Error, authorize: Bool) {
        let failure = error as? ReadError
        needsProtectedRead = failure?.exitCode == 77 || (error as? CocoaError)?.code == .fileReadNoPermission
        needsReadRetry = !needsProtectedRead
        if !needsProtectedRead {
            post(failure.flatMap { Admin.exceptionReadExplanation($0.message) }
                    ?? "Could not read saved exceptions. Check the file and click Reload.", error: true)
        } else if authorize, let onReadProtected {
            setBusy(true)
            onReadProtected { [weak self] result in
                guard let self else { return }
                self.update {
                    self.setBusy(false)
                    if result.ok {
                        self.showList(result.message)
                    } else if result.cancelled {
                        self.post("Read canceled.")
                    } else if let explanation = Admin.exceptionReadExplanation(result.message) {
                        self.needsProtectedRead = false
                        self.needsReadRetry = true
                        self.post(explanation, error: true)
                    } else {
                        self.post("Could not read exceptions.", error: true)
                    }
                }
            }
        } else {
            post("Administrator access is needed to read exceptions.", error: true)
        }
    }

    private func showList(_ result: String) {
        generation += 1
        endRowEditing()
        // A row that is still in the list keeps its identity, so the list does not rebuild its cell: a field that is
        // rebuilt while the user types would report the edit for a row that no longer exists.
        var reusable: [String: [UUID]] = [:]
        for (text, id) in zip(rows, rowIDs) { reusable[text, default: []].append(id) }
        rows = result.split(separator: "\n").map(String.init)
        rowIDs = rows.map { text in reusable[text]?.isEmpty == false ? reusable[text]!.removeFirst() : UUID() }
        saved = rows
        needsProtectedRead = false
        needsReadRetry = false
        needsConflictReload = false
        pendingInput = ""
        selection = []
        post("")
    }

    // MARK: Checking entries

    private func endRowEditing() {
        if originalRowText != nil { resignRowEditor?() }
    }

    private func settleRow(_ row: Int, on value: String) {
        rows[row] = value
        originalRowText = value
        resignRowEditor?()
    }

    /// Checks an entry on the background queue. `accepted` runs on the main queue with the
    /// normalized value; `rejected` runs when the entry is refused. Neither runs when the
    /// input changed while the check was running.
    private func validated(_ raw: String, replacing row: Int? = nil, rejected: (() -> Void)? = nil,
                           accepted: @escaping (String) -> Void) {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, input.range(of: #"\A[0-9a-z.:*/]+\z"#, options: .regularExpression) != nil else {
            post("Enter an IPv4 address, an aligned CIDR or a trailing wildcard.", error: true)
            rejected?()
            return
        }
        let token = generation
        working += 1
        let check = validate
        work.async { [weak self] in
            let result = Result { try check(input) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.update {
                    self.working -= 1
                    defer { self.resumeApply() }
                    guard token == self.generation else { return }
                    guard case .success(let value) = result else {
                        self.post("Enter an IPv4 address, an aligned CIDR or a trailing wildcard.", error: true)
                        rejected?()
                        return
                    }
                    guard !value.isEmpty else { self.post("Loopback is already allowed."); rejected?(); return }
                    guard !self.rows.indices.contains(where: { $0 != row && self.rows[$0] == value }) else {
                        self.post("This destination is already listed.")
                        rejected?()
                        return
                    }
                    self.post(value == Self.allIPv4Destination ? "This allows all IPv4 traffic outside the VPN." : "")
                    accepted(value)
                }
            }
        }
    }

    private func appendInput(then next: (() -> Void)? = nil) {
        endRowEditing()
        let raw = trimmedInput
        validated(raw) { [weak self] value in
            guard let self, self.trimmedInput == raw else { return }
            self.generation += 1
            self.rows.append(value)
            self.rowIDs.append(UUID())
            self.selection = IndexSet(integer: self.rows.count - 1)
            self.revealRequests += 1
            self.pendingInput = ""
            next?()
        }
    }

    private func resumeApply() {
        guard applyWhenIdle, working == 0 else { return }
        applyWhenIdle = false
        apply()
    }

    // Focus can leave an invalid draft visible for correction. Never send a
    // partial list or silently collapse duplicate destinations on Apply.
    private func validateChangedRows(from start: Int = 0) {
        guard let saved, saved != rows, let onApply else { return }
        guard let row = rows.indices.dropFirst(start).first(where: { !saved.contains(rows[$0]) }) else {
            guard Set(rows).count == rows.count else {
                post("This destination is already listed.")
                return
            }
            if rows.contains(Self.allIPv4Destination) {
                confirmAllIPv4 { [weak self] in self?.applyRows(saved: saved, using: onApply) }
            } else {
                applyRows(saved: saved, using: onApply)
            }
            return
        }
        let raw = rows[row]
        validated(raw, replacing: row, rejected: { [weak self] in
            guard let self, self.rows.indices.contains(row) else { return }
            self.selection = IndexSet(integer: row)
            self.focusRow = row
            self.focusRequests += 1
        }, accepted: { [weak self] value in
            guard let self, self.rows.indices.contains(row), self.rows[row] == raw else { return }
            self.rows[row] = value
            self.validateChangedRows(from: row + 1)
        })
    }

    private func confirmAllIPv4(confirmed: @escaping () -> Void) {
        guard let window = hostWindow() else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.icon = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Warning")
        alert.messageText = "Allow all IPv4 traffic outside the VPN?"
        alert.informativeText = "The 0.0.0.0/0 exception lets all IPv4 traffic bypass the VPN, even when disconnected."
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Allow All IPv4").keyEquivalent = ""
        confirmingAllIPv4 = true
        Presentation.showSheet(alert, window) { [weak self] response in
            guard let self else { return }
            self.update {
                self.confirmingAllIPv4 = false
                if response == .alertSecondButtonReturn && !self.busy { confirmed() }
            }
        }
    }

    private func applyRows(saved: [String], using onApply: (String, String) -> Void) {
        setBusy(true)
        post("Applying…")
        onApply(saved.joined(separator: "\n"), rows.joined(separator: "\n"))
    }
}
