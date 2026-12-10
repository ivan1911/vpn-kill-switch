import AppKit

struct ServerFields: Codable, Equatable {
    var address = ""
    var port = ""
    var transport = Transport.tcp

    init() {}

    init(_ peer: Peer) {
        address = peer.address
        port = String(peer.port)
        transport = peer.transport
    }

    var peer: Peer? {
        Peer(address: address.trimmingCharacters(in: .whitespacesAndNewlines),
             port: port.trimmingCharacters(in: .whitespacesAndNewlines),
             transport: transport.rawValue)
    }
}

private struct LegacyServerFields: Decodable {
    let applied: ServerFields?
    let draft: ServerFields?
}

struct ServerProfile: Codable, Equatable {
    var id = UUID()
    var name: String
    var client: VPNClient
    var fields: ServerFields

    func matches(_ configuration: VPNConfiguration?) -> Bool {
        guard let configuration else { return false }
        return client == configuration.client && fields.peer == configuration.peer
    }
}

final class ServerProfiles {
    private let preferences: UserDefaults
    private let key = "vpnServerProfiles.v1"
    private(set) var rows: [ServerProfile] = []

    init(preferences: UserDefaults, configuration: VPNConfiguration?) {
        self.preferences = preferences
        if let data = preferences.data(forKey: key) {
            rows = (try? PropertyListDecoder().decode([ServerProfile].self, from: data)) ?? []
        } else {
            for client in VPNClient.allCases {
                let legacy = preferences.data(forKey: "vpnServerFields." + client.rawValue)
                    .flatMap { try? PropertyListDecoder().decode(LegacyServerFields.self, from: $0) }
                if let peer = configuration?.endpoints[client] { remember(client, ServerFields(peer)) }
                if let fields = legacy?.applied { remember(client, fields) }
                if let draft = legacy?.draft { remember(client, draft, suffix: " draft") }
            }
            persist()
        }
        observe(configuration)
    }

    // Only the applied machine configuration determines which radio button is on.
    func observe(_ configuration: VPNConfiguration?) {
        guard let configuration else { return }
        remember(configuration.client, ServerFields(configuration.peer))
    }

    private func remember(_ client: VPNClient, _ fields: ServerFields, suffix: String = "") {
        guard !rows.contains(where: {
            $0.client == client && ($0.fields == fields || (fields.peer != nil && $0.fields.peer == fields.peer))
        }) else { return }
        save(ServerProfile(name: client.name + suffix, client: client, fields: fields))
    }

    func save(_ profile: ServerProfile) {
        if let index = rows.firstIndex(where: { $0.id == profile.id }) {
            rows[index] = profile
        } else {
            rows.append(profile)
        }
        persist()
    }

    func remove(_ id: UUID) {
        rows.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        preferences.set(try! PropertyListEncoder().encode(rows), forKey: key)
    }
}

final class ProfileEditor: NSObject, NSTextFieldDelegate {
    let grid: NSGridView
    var onChange: (() -> Void)?
    let original: ServerProfile?
    var active: Bool
    var canSave: Bool { value.map { !duplicate($0) } ?? false }

    let name = NSTextField()
    let address = NSTextField()
    let port = NSTextField()
    let client = NSPopUpButton()
    let transport = NSSegmentedControl(labels: ["TCP", "UDP"], trackingMode: .selectOne, target: nil, action: nil)
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let id: UUID
    private let duplicate: (ServerProfile) -> Bool

    init(profile: ServerProfile?, active: Bool, initialClient: VPNClient?, duplicate: @escaping (ServerProfile) -> Bool) {
        self.original = profile
        self.active = active
        self.duplicate = duplicate
        id = profile?.id ?? UUID()
        grid = NSGridView()
        super.init()
        name.stringValue = profile?.name ?? ""
        name.placeholderString = "Profile name"
        address.placeholderString = "IPv4 address"
        port.placeholderString = "1–65535"
        address.stringValue = profile?.fields.address ?? ""
        port.stringValue = profile?.fields.port ?? ""
        transport.selectedSegment = profile?.fields.transport.segment ?? 0
        client.addItems(withTitles: ["Choose a VPN client"] + VPNClient.allCases.map(\.name))
        if let selected = profile?.client ?? initialClient { client.selectItem(withTitle: selected.name) }
        client.target = self
        client.action = #selector(update)
        transport.target = self
        transport.action = #selector(update)
        for field in [name, address, port] { field.delegate = self }
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .secondaryLabelColor
        hint.preferredMaxLayoutWidth = 250
        let pairs: [(String, NSControl)] = [("Name", name), ("VPN client", client), ("IPv4 address", address),
                                            ("Port", port), ("Transport", transport)]
        for (title, control) in pairs {
            control.setAccessibilityLabel(title)
            grid.addRow(with: [NSTextField(labelWithString: title), control])
        }
        grid.addRow(with: [NSGridCell.emptyContentView, hint])
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).width = 250
        grid.columnSpacing = 10
        grid.rowSpacing = 8
        grid.rowAlignment = .firstBaseline
        update()
    }

    func configureInlineLayout() {
        let divider = NSBox()
        divider.boxType = .separator
        divider.setAccessibilityElement(false)
        let separatorRow = grid.insertRow(at: 2, with: [divider, NSGridCell.emptyContentView])
        separatorRow.mergeCells(in: NSRange(location: 0, length: 2))
        separatorRow.height = 1
        grid.cell(for: divider)?.xPlacement = .fill
        address.toolTip = hint.stringValue
        let labelWidth: CGFloat = 80
        grid.column(at: 0).width = labelWidth
        grid.column(at: 1).width = NSGridView.sizedForContent
        name.widthAnchor.constraint(equalTo: grid.widthAnchor, constant: -labelWidth - grid.columnSpacing).isActive = true
        grid.rowSpacing = 10
        grid.cell(for: client)?.xPlacement = .fill
        grid.cell(for: port)?.xPlacement = .leading
        port.widthAnchor.constraint(equalToConstant: 80).isActive = true
    }

    func makeAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Add VPN Profile"
        let save = alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        onChange = { [weak self, weak save] in
            guard let self, let save else { return }
            save.isEnabled = self.canSave
        }
        update()
        grid.frame.size = NSSize(width: grid.fittingSize.width, height: grid.fittingSize.height + 20)
        alert.accessoryView = grid
        alert.window.initialFirstResponder = name
        return alert
    }

    var value: ServerProfile? {
        let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let selected = VPNClient.allCases.first(where: { $0.name == client.titleOfSelectedItem }),
              let peer = Peer(address: address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                              port: port.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                              transport: Transport(segment: transport.selectedSegment).rawValue) else { return nil }
        return ServerProfile(id: id, name: title, client: selected, fields: ServerFields(peer))
    }

    func controlTextDidChange(_ notification: Notification) { update() }

    var editsActiveEndpoint: Bool {
        active && (value?.fields != original?.fields || value?.client != original?.client)
    }

    @objc func update() {
        let candidate = value
        let exists = candidate.map(duplicate) ?? false
        hint.stringValue = exists ? "This server is already saved for this VPN client."
            : "Use the same IPv4 address in your VPN client. Keep its original TLS SNI or Host value."
        grid.row(at: grid.numberOfRows - 1).isHidden = original != nil && !exists
        onChange?()
    }
}

private final class ProfileSidebarRow: NSTableRowView {
    var showsDivider = false

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard showsDivider else { return }
        let height = 1 / (window?.backingScaleFactor ?? 1)
        let y = isFlipped ? bounds.maxY - height : bounds.minY
        NSColor.separatorColor.setFill()
        NSBezierPath(rect: NSRect(x: 8, y: y, width: max(0, bounds.width - 16), height: height)).fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
}

final class ProfileDetails: NSView, NSTableViewDataSource, NSTableViewDelegate {
    let list = NSTableView()
    let save = NSButton(title: "Save", target: nil, action: nil)
    let activate = NSButton(title: "Make Active", target: nil, action: nil)
    let add = NSButton(title: "+", target: nil, action: nil)
    let remove = NSButton(title: "−", target: nil, action: nil)
    private let formArea = NSView()
    private let empty = NSTextField(labelWithString: "Add a VPN profile to get started.")
    private var rows: [ServerProfile] = []
    private var applied: VPNConfiguration?
    private var busy = false
    private var refreshing = false
    private(set) var editor: ProfileEditor?
    private var drafts: [UUID: ProfileEditor] = [:]
    var makeEditor: ((ServerProfile) -> ProfileEditor?)?
    var onSave: ((ServerProfile, ServerProfile) -> Void)?
    var onActivate: ((ServerProfile) -> Void)?
    var onRemove: ((ServerProfile) -> Void)?
    var onAdd: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let header = NSTextField(labelWithString: "VPN Profiles")
        header.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        list.addTableColumn(NSTableColumn(identifier: .init("profile")))
        list.headerView = nil
        list.style = .plain
        list.intercellSpacing = NSSize(width: 4, height: 2)
        list.rowHeight = 40
        list.backgroundColor = .clear
        list.allowsEmptySelection = false
        list.delegate = self
        list.dataSource = self
        list.setAccessibilityLabel("VPN profiles")
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = list
        for (button, action, label) in [(add, #selector(addProfile), "Add profile"),
                                         (remove, #selector(removeProfile), "Remove profile"),
                                         (save, #selector(saveProfile), "Save profile"),
                                         (activate, #selector(activateProfile), "Make profile active")] {
            button.target = self
            button.action = action
            button.setAccessibilityLabel(label)
        }
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        remove.image = NSImage(systemSymbolName: "minus", accessibilityDescription: nil)
        for button in [add, remove] {
            button.imagePosition = .imageOnly
            button.bezelStyle = .rounded
            button.widthAnchor.constraint(equalToConstant: 28).isActive = true
        }
        add.toolTip = "Add profile"
        remove.toolTip = "Remove selected profile"
        let sidebarButtons = NSStackView(views: [add, remove])
        sidebarButtons.spacing = 4
        let actions = NSStackView(views: [save, activate])
        actions.spacing = 8
        let divider = NSBox()
        divider.boxType = .separator
        let footerLine = NSBox()
        footerLine.boxType = .separator
        empty.textColor = .secondaryLabelColor
        for child in [header, scroll, sidebarButtons, divider, formArea, empty, actions, footerLine] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            scroll.widthAnchor.constraint(equalToConstant: 166),
            scroll.bottomAnchor.constraint(equalTo: footerLine.topAnchor, constant: -8),
            sidebarButtons.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            sidebarButtons.centerYAnchor.constraint(equalTo: actions.centerYAnchor),
            divider.leadingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: 8),
            divider.widthAnchor.constraint(equalToConstant: 1), divider.topAnchor.constraint(equalTo: topAnchor),
            divider.bottomAnchor.constraint(equalTo: footerLine.topAnchor),
            formArea.leadingAnchor.constraint(equalTo: divider.trailingAnchor, constant: 16),
            formArea.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            formArea.topAnchor.constraint(equalTo: header.topAnchor),
            formArea.bottomAnchor.constraint(equalTo: footerLine.topAnchor, constant: -8),
            empty.centerXAnchor.constraint(equalTo: formArea.centerXAnchor), empty.centerYAnchor.constraint(equalTo: formArea.centerYAnchor),
            actions.trailingAnchor.constraint(equalTo: formArea.trailingAnchor), actions.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            footerLine.leadingAnchor.constraint(equalTo: leadingAnchor), footerLine.trailingAnchor.constraint(equalTo: trailingAnchor),
            footerLine.heightAnchor.constraint(equalToConstant: 1), footerLine.bottomAnchor.constraint(equalTo: actions.topAnchor, constant: -8)
        ])
    }

    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    func show(_ profiles: [ServerProfile], saved: VPNConfiguration?, busy: Bool, selecting id: UUID? = nil) {
        let selected = id ?? editor?.original?.id
        rows = profiles
        applied = saved
        self.busy = busy
        drafts = drafts.filter { key, form in profiles.contains { $0.id == key && $0 == form.original } }
        let index = profiles.firstIndex { $0.id == selected } ?? profiles.firstIndex { $0.matches(saved) } ?? 0
        refreshing = true
        list.reloadData()
        if profiles.indices.contains(index) { list.selectRowIndexes([index], byExtendingSelection: false) }
        refreshing = false
        displaySelection()
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowView = ProfileSidebarRow()
        rowView.showsDivider = row + 1 < rows.count
        return rowView
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let profile = rows[row]
        let active = profile.matches(applied)
        let icon = NSImageView()
        icon.image = active ? NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Active") : nil
        icon.contentTintColor = .systemGreen
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let title = NSTextField(labelWithString: profile.name)
        title.lineBreakMode = .byTruncatingTail
        let heading = NSStackView(views: [title])
        if active {
            let status = NSTextField(labelWithString: "Active")
            status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            status.textColor = .secondaryLabelColor
            status.setContentCompressionResistancePriority(.required, for: .horizontal)
            heading.addArrangedSubview(status)
        }
        heading.alignment = .firstBaseline
        heading.spacing = 4
        let labels = NSStackView(views: [heading])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 0
        let socket = "\(profile.fields.address):\(profile.fields.port)"
        let subtitle = NSTextField(labelWithString: socket)
        subtitle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail
        labels.addArrangedSubview(subtitle)
        title.toolTip = active ? profile.name + " (Active)" : profile.name
        let rowView = NSStackView()
        rowView.alignment = .centerY
        rowView.spacing = 5
        rowView.distribution = .gravityAreas
        rowView.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 4)
        rowView.setViews([icon, labels], in: .leading)
        if list.selectedRow == row {
            heading.arrangedSubviews.compactMap { $0 as? NSTextField }.forEach { $0.textColor = .alternateSelectedControlTextColor }
            subtitle.textColor = .alternateSelectedControlTextColor
        }
        return rowView
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !refreshing { displaySelection() }
    }

    private func displaySelection() {
        let visible = list.rows(in: list.visibleRect)
        if visible.length > 0 {
            list.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<NSMaxRange(visible)), columnIndexes: [0])
        }
        let selected = rows.indices.contains(list.selectedRow) ? rows[list.selectedRow] : nil
        if editor?.original != selected {
            if let editor, let original = editor.original, rows.contains(original), editor.value != original {
                drafts[original.id] = editor
            }
            editor?.grid.removeFromSuperview()
            editor = selected.flatMap { profile in
                if let draft = drafts.removeValue(forKey: profile.id) { return draft }
                let form = makeEditor?(profile)
                form?.configureInlineLayout()
                return form
            }
            if let editor {
                editor.onChange = { [weak self] in self?.updateButtons() }
                let grid = editor.grid
                grid.translatesAutoresizingMaskIntoConstraints = false
                formArea.addSubview(grid)
                NSLayoutConstraint.activate([grid.leadingAnchor.constraint(equalTo: formArea.leadingAnchor),
                                             grid.trailingAnchor.constraint(equalTo: formArea.trailingAnchor),
                                             grid.topAnchor.constraint(equalTo: formArea.topAnchor)])
            }
        }
        editor?.active = selected?.matches(applied) == true
        empty.isHidden = selected != nil
        list.isEnabled = !busy
        add.isEnabled = !busy
        if let editor {
            for control in [editor.name, editor.client, editor.address, editor.port, editor.transport] as [NSControl] {
                control.isEnabled = !busy
            }
            editor.update()
        }
        updateButtons()
    }

    private func updateButtons() {
        let changed = editor?.value != editor?.original
        save.isEnabled = !busy && changed && editor?.canSave == true
        save.title = editor?.editsActiveEndpoint == true ? "Save and Apply" : "Save"
        activate.isEnabled = !busy && !changed && editor?.canSave == true && editor?.active == false
        activate.toolTip = changed ? "Save your edits before activating this profile." : nil
        remove.isEnabled = !busy && editor?.active == false
    }

    @objc private func addProfile() { onAdd?() }
    @objc private func removeProfile() { if let original = editor?.original { onRemove?(original) } }
    @objc private func activateProfile() { if let original = editor?.original { onActivate?(original) } }
    @objc private func saveProfile() {
        if let original = editor?.original, let value = editor?.value, editor?.canSave == true {
            onSave?(original, value)
        }
    }
}
