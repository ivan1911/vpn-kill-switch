import AppKit

private final class LinkButton: NSButton {
    override var isEnabled: Bool {
        didSet {
            if isEnabled != oldValue { window?.invalidateCursorRects(for: self) }
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled { addCursorRect(visibleRect, cursor: .pointingHand) }
    }
}

private final class SettingsPaneWindow: NSWindow {
    var selectPane: ((Int) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           let key = event.charactersIgnoringModifiers, let number = Int(key), (1...3).contains(number),
           let selectPane {
            selectPane(number - 1)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class SettingsWindow: NSWindowController, NSTextFieldDelegate, NSTabViewDelegate, NSWindowDelegate, NSToolbarDelegate {
    enum Tab: String, CaseIterable {
        case server, exceptions, geoIP

        var title: String {
            switch self {
            case .server: return "VPN Server"
            case .exceptions: return "Exceptions"
            case .geoIP: return "GeoIP"
            }
        }

        var symbol: String {
            switch self {
            case .server: return "server.rack"
            case .exceptions: return "list.bullet.rectangle"
            case .geoIP: return "globe"
            }
        }

        var toolbarIdentifier: NSToolbarItem.Identifier { NSToolbarItem.Identifier(rawValue) }
    }

    let exceptions: ExceptionsView
    let geoIP: GeoIPStore
    var onGeoIPChange: (() -> Void)?
    private let databaseURL = NSTextField()
    private let databaseName = NSTextField(labelWithString: "")
    private let databaseSize = NSTextField(labelWithString: "")
    private let databaseSource = NSTextField(wrappingLabelWithString: "")
    private let reloadDatabase = NSButton(title: "Update Installed Database", target: nil, action: nil)
    private var editedDatabaseURL = false
    private let databaseStatus = NSTextField(wrappingLabelWithString: "")
    private let databaseWarning = NSImageView()
    private let databaseError = NSTextField(wrappingLabelWithString: "")
    private let databaseDate = NSTextField(labelWithString: "")
    private let download = NSButton(title: "Download Database", target: nil, action: nil)
    private var databaseWasDownloading = false
    private let tabs = NSTabView()
    private let diagnosticsDetails = NSStackView()
    private let debugLogging = NSButton(checkboxWithTitle: "Debug Logging", target: nil, action: nil)
    private let showLog = LinkButton(title: "Show in Finder", target: nil, action: nil)
    private let logPath = NSTextField(wrappingLabelWithString: DebugLog.fileURL.path)
    private let profiles: ServerProfiles
    private let profileDetails = ProfileDetails()
    private var editor: ProfileEditor?
    private var pendingProfile: ServerProfile?
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private let readConfiguration: () -> VPNConfiguration?
    private let installedClients: () -> [VPNClient]
    private var availableClients: [VPNClient] = []
    private var saved: VPNConfiguration?
    private var isSaving: Bool { pendingProfile != nil }
    private var operationBusy = false
    var onApply: ((VPNConfiguration) -> Void)?

    init(readConfiguration: @escaping () -> VPNConfiguration? = { VPNConfiguration.configured() },
         installedClients: @escaping () -> [VPNClient] = { VPNClient.allCases.filter(\.isInstalled) },
         readExceptions: (() throws -> String)? = nil,
         geoIP: GeoIPStore = GeoIPStore(),
         preferences: UserDefaults = .standard) {
        self.exceptions = ExceptionsView(read: readExceptions)
        self.geoIP = geoIP
        self.readConfiguration = readConfiguration
        self.installedClients = installedClients
        self.profiles = ServerProfiles(preferences: preferences, configuration: readConfiguration())
        let window = SettingsPaneWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 382),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "VPN Kill Switch Settings"
        window.isReleasedWhenClosed = false
        window.delegate = self
        let toolbar = NSToolbar(identifier: "VPNKillSwitch.SettingsPanes")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        window.toolbarStyle = .preference
        window.toolbar = toolbar
        window.setContentSize(NSSize(width: 620, height: 382))
        window.center()
        window.setFrameAutosaveName("VPNKillSwitch.Settings")
        window.selectPane = { [weak self] index in self?.select(Tab.allCases[index]) }

        tabs.tabViewType = .noTabsNoBorder
        addTab(.server, serverView())
        addTab(.exceptions, exceptions)
        addTab(.geoIP, databaseView(), initialFirstResponder: databaseURL)
        geoIP.onChange = { [weak self] in
            guard let self else { return }
            if self.databaseWasDownloading && !self.geoIP.downloading {
                DebugLog.write("settings.geoip.result outcome=\(self.geoIP.message.isEmpty ? "succeeded" : "failed")")
            }
            self.databaseWasDownloading = self.geoIP.downloading
            self.updateDatabaseControls()
            self.onGeoIPChange?()
        }
        updateDatabaseControls()
        window.defaultButtonCell = nil
        toolbar.selectedItemIdentifier = Tab.server.toolbarIdentifier
        tabs.delegate = self
        tabs.translatesAutoresizingMaskIntoConstraints = false
        let content = window.contentView!
        content.addSubview(tabs)
        NSLayoutConstraint.activate([
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            tabs.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            tabs.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12)
        ])
        loadSavedConfiguration()
    }

    required init?(coder: NSCoder) { fatalError("Use init()") }

    func present(tab: Tab? = nil) {
        guard let window else { return }
        if !window.isVisible && !isSaving {
            loadSavedConfiguration()
        }
        if let tab { select(tab) }
        let selected = (tabs.selectedTabViewItem?.identifier as? String).flatMap(Tab.init(rawValue:))
        if selected == .exceptions { exceptions.refreshIfClean() }
        DebugLog.write("settings.open tab=\(selected?.rawValue ?? "unknown")")
        updateDiagnostics()
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }

    private func select(_ tab: Tab) {
        tabs.selectTabViewItem(withIdentifier: tab.rawValue)
    }

    @objc private func selectToolbarPane(_ sender: NSToolbarItem) {
        if let tab = Tab(rawValue: sender.itemIdentifier.rawValue) { select(tab) }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Tab.allCases.map(\.toolbarIdentifier)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = Tab(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = tab.title
        item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
        item.target = self
        item.action = #selector(selectToolbarPane)
        return item
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard let identifier = tabViewItem?.identifier as? String, let tab = Tab(rawValue: identifier) else { return }
        window?.toolbar?.selectedItemIdentifier = tab.toolbarIdentifier
        window?.initialFirstResponder = tabViewItem?.initialFirstResponder
        switch tab {
        case .server: window?.defaultButtonCell = nil
        case .exceptions: window?.defaultButtonCell = exceptions.apply.cell as? NSButtonCell
        case .geoIP: window?.defaultButtonCell = nil
        }
        guard window?.isVisible == true else { return }
        if tab == .exceptions { exceptions.refreshIfClean() }
        DebugLog.write("settings.tab selected=\(tab.rawValue)")
    }

    func windowWillClose(_ notification: Notification) {
        DebugLog.write("settings.close")
    }

    func windowDidMiniaturize(_ notification: Notification) {
        DebugLog.write("settings.minimize")
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        DebugLog.write("settings.restore")
    }

    func setBusy(_ busy: Bool) {
        guard busy != operationBusy else { return }
        operationBusy = busy
        exceptions.setBusy(busy)
        updateControls()
    }

    func finish(_ result: Admin.Result, configuration: VPNConfiguration) {
        DebugLog.write("settings.apply.result client=\(configuration.client.rawValue) outcome=\(result.cancelled ? "cancelled" : result.ok ? "succeeded" : "failed")")
        let pending = pendingProfile
        pendingProfile = nil
        let actual = readConfiguration() ?? (result.ok ? configuration : saved)
        if result.ok, let pending, pending.matches(actual) {
            profiles.save(pending)
            message("Active profile: " + pending.name)
        } else if result.ok {
            message("The applied server changed. Check the active profile.", error: true)
        } else {
            message(result.cancelled ? "Switch canceled." : "Could not apply VPN settings.", error: !result.cancelled)
        }
        saved = actual
        profiles.observe(saved)
        updateControls()
    }

    func reloadIfClean() { reloadIfClean(readConfiguration()) }

    func reloadIfClean(_ configuration: VPNConfiguration?) {
        guard !isSaving, configuration != saved else { return }
        saved = configuration
        profiles.observe(saved)
        message("")
        updateControls()
    }

    func unappliedDraftServer(for client: VPNClient) -> String? {
        guard let saved, saved.client == client else { return nil }
        let current = editor ?? profileDetails.editor
        guard current?.editsActiveEndpoint == true else { return nil }
        return saved.peer.label
    }

    private func loadSavedConfiguration() {
        availableClients = installedClients()
        saved = readConfiguration()
        profiles.observe(saved)
        updateControls()
    }

    private func addTab(_ id: Tab, _ view: NSView, initialFirstResponder: NSView? = nil) {
        let tab = NSTabViewItem(identifier: id.rawValue)
        tab.label = id.title
        tab.view = view
        tab.initialFirstResponder = initialFirstResponder
        tabs.addTabViewItem(tab)
    }

    private func serverView() -> NSView {
        let view = NSView()
        profileDetails.makeEditor = { [weak self] in self?.makeEditor($0) }
        profileDetails.onActivate = { [weak self] in self?.activate($0) }
        profileDetails.onAdd = { [weak self] in self?.addProfile() }
        profileDetails.onRemove = { [weak self] original in
            guard let self else { return }
            self.reloadIfClean()
            guard !self.isSaving, !self.operationBusy, !original.matches(self.saved) else { return }
            self.profiles.remove(original.id)
            self.message("")
            self.updateControls()
        }
        profileDetails.onSave = { [weak self] original, candidate in
            guard let self else { return }
            let wasActive = original.matches(self.saved)
            self.reloadIfClean()
            guard !self.isSaving, !self.operationBusy, self.profiles.rows.contains(original),
                  original.matches(self.saved) == wasActive else { return }
            self.saveProfile(candidate, editingActive: wasActive)
        }
        let diagnostics = diagnosticsView()
        feedback.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        feedback.maximumNumberOfLines = 2
        let panel = NSBox()
        panel.boxType = .custom
        panel.titlePosition = .noTitle
        panel.cornerRadius = 9
        panel.borderColor = .separatorColor
        panel.fillColor = .controlBackgroundColor
        panel.contentViewMargins = .zero
        panel.contentView = profileDetails
        for child in [panel, diagnostics, feedback] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: view.topAnchor, constant: 4),
            panel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            diagnostics.topAnchor.constraint(equalTo: panel.bottomAnchor, constant: 8),
            diagnostics.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            diagnostics.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            feedback.leadingAnchor.constraint(equalTo: diagnostics.leadingAnchor),
            feedback.trailingAnchor.constraint(equalTo: diagnostics.trailingAnchor),
            feedback.topAnchor.constraint(equalTo: diagnostics.bottomAnchor, constant: 4),
            feedback.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4)
        ])
        return view
    }

    private func makeEditor(_ original: ServerProfile?) -> ProfileEditor {
        let initialClient = saved?.client ?? (availableClients.count == 1 ? availableClients.first : nil)
        return ProfileEditor(profile: original, active: original?.matches(saved) == true, initialClient: initialClient) { [weak self] candidate in
            self?.profiles.rows.contains {
                $0.id != candidate.id && $0.client == candidate.client && $0.fields.peer == candidate.fields.peer
            } ?? false
        }
    }

    private func addProfile() {
        guard let window, editor == nil, !operationBusy, !isSaving else { return }
        let editor = makeEditor(nil)
        self.editor = editor
        editor.makeAlert().beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.editor = nil
            guard !self.operationBusy, !self.isSaving else {
                self.message("Another operation is in progress. Reopen the profile when it finishes.", error: true)
                return
            }
            self.reloadIfClean()
            if response == .alertFirstButtonReturn, let candidate = editor.value, editor.canSave {
                self.saveProfile(candidate, editingActive: false)
            }
        }
    }

    private func saveProfile(_ profile: ServerProfile, editingActive: Bool) {
        if editingActive && !profile.matches(saved) {
            activate(profile)
        } else {
            profiles.save(profile)
            message("Profile saved.")
            updateControls(selecting: profile.id)
        }
    }

    private func activate(_ profile: ServerProfile) {
        guard !operationBusy, !isSaving, let onApply, let peer = profile.fields.peer,
              !profile.matches(saved) else { return }
        pendingProfile = profile
        message("Applying " + profile.name + "…")
        updateControls()
        onApply(VPNConfiguration(client: profile.client, peer: peer, preserving: saved))
    }

    static func positionActionButton(_ button: NSButton, in pane: NSView) {
        button.bezelStyle = .rounded
        button.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            button.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -20),
            button.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -14)
        ])
    }

    private func addActionRow(to view: NSView, below content: NSView, status: NSTextField, button: NSButton) {
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.maximumNumberOfLines = 3
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for control in [status, button] as [NSView] {
            control.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(control)
        }
        Self.positionActionButton(button, in: view)
        NSLayoutConstraint.activate([
            status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            status.trailingAnchor.constraint(equalTo: button.leadingAnchor, constant: -12),
            status.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            status.topAnchor.constraint(greaterThanOrEqualTo: content.bottomAnchor, constant: 8)
        ])
    }

    private func databaseView() -> NSView {
        let view = NSView()
        let card = NSBox()
        card.boxType = .custom
        card.cornerRadius = 10
        card.fillColor = .controlBackgroundColor
        card.borderColor = .separatorColor
        card.contentViewMargins = NSSize(width: 12, height: 10)
        databaseName.font = .systemFont(ofSize: 15, weight: .semibold)
        databaseSize.textColor = .secondaryLabelColor
        let heading = NSStackView(views: [databaseName, databaseSize])
        heading.spacing = 8
        databaseSource.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        databaseSource.lineBreakMode = .byCharWrapping
        databaseSource.maximumNumberOfLines = 2
        databaseSource.isSelectable = true
        databaseDate.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        reloadDatabase.bezelStyle = .rounded
        reloadDatabase.setContentHuggingPriority(.required, for: .horizontal)
        reloadDatabase.target = self
        reloadDatabase.action = #selector(refreshInstalledDatabase)
        let pane = card.contentView!
        for control in [heading, databaseSource, databaseDate, reloadDatabase] as [NSView] {
            control.translatesAutoresizingMaskIntoConstraints = false
            pane.addSubview(control)
        }
        databaseSource.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        databaseSource.preferredMaxLayoutWidth = 350
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            heading.topAnchor.constraint(equalTo: pane.topAnchor),
            databaseSource.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            databaseSource.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            databaseSource.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 4),
            databaseDate.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            databaseDate.topAnchor.constraint(equalTo: databaseSource.bottomAnchor, constant: 4),
            reloadDatabase.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            reloadDatabase.centerYAnchor.constraint(equalTo: databaseDate.centerYAnchor)
        ])
        let label = NSTextField(labelWithString: "Database URL")
        databaseURL.stringValue = geoIP.source
        databaseURL.setAccessibilityLabel("Database URL")
        databaseURL.cell?.wraps = false
        databaseURL.cell?.isScrollable = true
        databaseURL.delegate = self
        databaseURL.target = self
        databaseURL.action = #selector(downloadDatabase)
        databaseDate.textColor = .secondaryLabelColor
        databaseStatus.textColor = .secondaryLabelColor
        databaseWarning.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        databaseWarning.contentTintColor = .systemOrange
        databaseWarning.setAccessibilityElement(false)
        databaseWarning.translatesAutoresizingMaskIntoConstraints = false
        databaseError.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        databaseError.maximumNumberOfLines = 3
        databaseError.lineBreakMode = .byTruncatingTail
        databaseError.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        databaseError.translatesAutoresizingMaskIntoConstraints = false
        download.target = self
        download.action = #selector(downloadDatabase)
        let stack = NSStackView(views: [card, label, databaseURL])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(14, after: card)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        view.addSubview(databaseWarning)
        view.addSubview(databaseError)
        addActionRow(to: view, below: stack, status: databaseStatus, button: download)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            card.widthAnchor.constraint(equalTo: stack.widthAnchor),
            card.heightAnchor.constraint(equalToConstant: 94),
            databaseURL.widthAnchor.constraint(equalTo: stack.widthAnchor),
            databaseError.topAnchor.constraint(equalTo: databaseURL.bottomAnchor, constant: 6),
            databaseWarning.leadingAnchor.constraint(equalTo: databaseURL.leadingAnchor),
            databaseWarning.topAnchor.constraint(equalTo: databaseError.topAnchor),
            databaseWarning.widthAnchor.constraint(equalToConstant: 14),
            databaseWarning.heightAnchor.constraint(equalToConstant: 14),
            databaseError.leadingAnchor.constraint(equalTo: databaseWarning.trailingAnchor, constant: 6),
            databaseError.trailingAnchor.constraint(equalTo: databaseURL.trailingAnchor),
            databaseError.bottomAnchor.constraint(lessThanOrEqualTo: download.topAnchor, constant: -8)
        ])
        return view
    }

    @objc private func refreshInstalledDatabase() {
        updateDatabase(from: geoIP.source, action: "update")
    }

    @objc private func downloadDatabase() {
        updateDatabase(from: databaseURL.stringValue, action: "download")
    }

    private func updateDatabase(from source: String, action: String) {
        DebugLog.write("settings.geoip.select action=\(action)")
        guard !geoIP.downloading else {
            DebugLog.write("settings.geoip.skipped reason=busy")
            return
        }
        geoIP.update(from: source)
        if !geoIP.downloading { DebugLog.write("settings.geoip.skipped reason=invalid-url") }
    }

    private func updateDatabaseControls() {
        let installed = geoIP.database != nil
        if !editedDatabaseURL { databaseURL.stringValue = geoIP.source }
        databaseURL.isEnabled = !geoIP.downloading
        download.isEnabled = !geoIP.downloading
        reloadDatabase.isHidden = !installed
        reloadDatabase.isEnabled = !geoIP.downloading
        databaseName.stringValue = installed ? "geoip.dat" : "No Database Installed"
        databaseSize.isHidden = !installed
        databaseSize.stringValue = installed ? String(format: "%.2f MB", Double(geoIP.byteCount) / 1_000_000) : ""
        databaseSource.stringValue = installed ? geoIP.source : "Click Download Database to show country flags beside the external IPv4."
        databaseSource.toolTip = installed ? geoIP.source : nil
        if let date = geoIP.updated {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "dd.MM.yyyy HH:mm"
            databaseDate.stringValue = "Last Updated: " + format.string(from: date)
        } else {
            databaseDate.stringValue = ""
        }
        let progress = geoIP.downloading ? geoIP.message : ""
        let error = geoIP.downloading ? "" : geoIP.message
        databaseStatus.stringValue = progress
        databaseStatus.toolTip = progress.isEmpty ? nil : progress
        databaseError.stringValue = error
        databaseError.toolTip = error.isEmpty ? nil : error
        databaseWarning.isHidden = error.isEmpty
        databaseError.isHidden = error.isEmpty
    }

    private func diagnosticsView() -> NSView {
        let heading = NSButton(title: "Diagnostics", target: self, action: #selector(toggleDiagnostics(_:)))
        heading.setButtonType(.pushOnPushOff)
        heading.isBordered = false
        heading.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        heading.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        heading.imagePosition = .imageLeading
        heading.setAccessibilityLabel("Diagnostics")
        debugLogging.target = self
        debugLogging.action = #selector(changeDebugLogging)
        debugLogging.toolTip = "Record diagnostic events locally."
        showLog.target = self
        showLog.action = #selector(revealDebugLog)
        showLog.isBordered = false
        showLog.contentTintColor = .linkColor
        showLog.toolTip = DebugLog.fileURL.path
        updateDiagnostics()
        let row = NSStackView(views: [debugLogging, showLog])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 12
        logPath.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        logPath.textColor = .secondaryLabelColor
        logPath.lineBreakMode = .byCharWrapping
        logPath.isSelectable = true
        logPath.setAccessibilityLabel("Debug log path")
        diagnosticsDetails.orientation = .vertical
        diagnosticsDetails.alignment = .leading
        diagnosticsDetails.spacing = 5
        diagnosticsDetails.addArrangedSubview(row)
        diagnosticsDetails.addArrangedSubview(logPath)
        diagnosticsDetails.isHidden = true
        let stack = NSStackView(views: [heading, diagnosticsDetails])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        return stack
    }

    @objc private func toggleDiagnostics(_ sender: NSButton) {
        diagnosticsDetails.isHidden = sender.state != .on
        sender.image = NSImage(systemSymbolName: diagnosticsDetails.isHidden ? "chevron.right" : "chevron.down", accessibilityDescription: nil)
    }

    @objc private func changeDebugLogging() {
        DebugLog.isEnabled = debugLogging.state == .on
        updateDiagnostics()
    }

    private func updateDiagnostics() {
        debugLogging.state = DebugLog.isEnabled ? .on : .off
        showLog.isEnabled = FileManager.default.fileExists(atPath: DebugLog.fileURL.path)
    }

    @objc private func revealDebugLog() {
        updateDiagnostics()
        guard showLog.isEnabled else { return }
        NSWorkspace.shared.activateFileViewerSelecting([DebugLog.fileURL])
    }

    private func message(_ text: String, error: Bool = false) {
        feedback.stringValue = text
        feedback.toolTip = text.isEmpty ? nil : text
        feedback.textColor = error ? .systemRed : .secondaryLabelColor
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === databaseURL {
            editedDatabaseURL = true
            updateDatabaseControls()
        }
    }

    private func updateControls(selecting id: UUID? = nil) {
        profileDetails.show(profiles.rows, saved: saved, busy: operationBusy || isSaving, selecting: id)
    }

}

enum AboutPanel {
    static func present() {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["VPNBuildIdentifier"] as? String ?? info["CFBundleShortVersionString"] as? String ?? "—"
        let credits = NSMutableAttributedString(
            string: "Uses the macOS firewall to block internet access outside your selected VPN. Supports Shadowrocket and Happ Plus. Protection stays on when you quit the app.\n\n",
            attributes: [.foregroundColor: NSColor.labelColor]
        )
        credits.append(NSAttributedString(string: "Open Guide", attributes: [
            .link: URL(string: "https://github.com/ivan1911/vpn-kill-switch#readme")!
        ]))
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        credits.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: credits.length))
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "VPN Kill Switch",
            .applicationVersion: version,
            .credits: credits
        ]
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            options[.applicationIcon] = icon
        }
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: options)
    }
}
