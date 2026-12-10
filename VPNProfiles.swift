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
    let alert = NSAlert()
    let name = NSTextField()
    let address = NSTextField()
    let port = NSTextField()
    let client = NSPopUpButton()
    let transport = NSSegmentedControl(labels: ["TCP", "UDP"], trackingMode: .selectOne, target: nil, action: nil)
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let original: ServerProfile?
    private let active: Bool
    private let duplicate: (ServerProfile) -> Bool

    init(profile: ServerProfile?, active: Bool, initialClient: VPNClient?, duplicate: @escaping (ServerProfile) -> Bool) {
        self.original = profile
        self.active = active
        self.duplicate = duplicate
        super.init()
        alert.messageText = profile == nil ? "Add VPN Profile" : "Edit VPN Profile"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        if profile != nil && !active { alert.addButton(withTitle: "Delete Profile").hasDestructiveAction = true }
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
        let grid = NSGridView(views: pairs.map { title, control in
            control.setAccessibilityLabel(title)
            return [NSTextField(labelWithString: title), control]
        } + [[NSGridCell.emptyContentView, hint]])
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).width = 250
        grid.columnSpacing = 10
        grid.rowSpacing = 8
        grid.rowAlignment = .firstBaseline
        update()
        grid.frame.size = NSSize(width: grid.fittingSize.width, height: grid.fittingSize.height + 20)
        alert.accessoryView = grid
        alert.window.initialFirstResponder = name
    }

    var value: ServerProfile? {
        let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let selected = VPNClient.allCases.first(where: { $0.name == client.titleOfSelectedItem }),
              let peer = Peer(address: address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                              port: port.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                              transport: Transport(segment: transport.selectedSegment).rawValue) else { return nil }
        return ServerProfile(id: original?.id ?? UUID(), name: title, client: selected, fields: ServerFields(peer))
    }

    func controlTextDidChange(_ notification: Notification) { update() }

    var editsActiveEndpoint: Bool {
        active && (value?.fields != original?.fields || value?.client != original?.client)
    }

    @objc func update() {
        let candidate = value
        let exists = candidate.map(duplicate) ?? false
        alert.buttons[0].isEnabled = candidate != nil && !exists
        alert.buttons[0].title = editsActiveEndpoint ? "Save and Apply" : "Save"
        hint.stringValue = exists ? "This server is already saved for this VPN client."
            : "Use the same IPv4 address in your VPN client. Keep its original TLS SNI or Host value."
    }
}

// Embeds native controls in table cells while preserving their intrinsic sizes.
final class ProfileTable: NSView, NSTableViewDataSource, NSTableViewDelegate {
    let table = NSTableView()
    let add = NSButton(title: "Add Profile…", target: nil, action: nil)
    var activate: ((ServerProfile) -> Void)?
    var edit: ((ServerProfile?) -> Void)?
    private let empty = NSTextField(labelWithString: "Add a VPN profile to save a server.")
    private var profiles: [ServerProfile] = []
    private var saved: VPNConfiguration?
    private var busy = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        let title = NSTextField(labelWithString: "VPN Profiles")
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        add.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        add.imagePosition = .imageLeading
        add.target = self
        add.action = #selector(addProfile)
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        table.style = .plain
        table.rowHeight = 28
        table.allowsColumnReordering = false
        table.selectionHighlightStyle = .none
        for (key, header, width) in [("active", "Active", 48), ("name", "Name", 120), ("endpoint", "IP : Port", 164),
                                     ("transport", "Transport", 76), ("edit", "", 58)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = header
            column.width = CGFloat(width)
            column.resizingMask = key == "name" ? [.autoresizingMask] : []
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.delegate = self
        table.dataSource = self
        scroll.documentView = table
        for view in [title, add, scroll, empty] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        empty.textColor = .secondaryLabelColor
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor), title.centerYAnchor.constraint(equalTo: add.centerYAnchor),
            add.trailingAnchor.constraint(equalTo: trailingAnchor), add.topAnchor.constraint(equalTo: topAnchor),
            scroll.topAnchor.constraint(equalTo: add.bottomAnchor, constant: 8), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

    func show(_ profiles: [ServerProfile], saved: VPNConfiguration?, busy: Bool) {
        self.profiles = profiles
        self.saved = saved
        self.busy = busy
        add.isEnabled = !busy
        empty.isHidden = !profiles.isEmpty
        table.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { profiles.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let profile = profiles[row]
        let control: NSControl
        switch tableColumn?.identifier.rawValue {
        case "active":
            let radio = NSButton(radioButtonWithTitle: "", target: self, action: #selector(selectProfile(_:)))
            radio.tag = row
            radio.state = profile.matches(saved) ? .on : .off
            radio.isEnabled = !busy && profile.fields.peer != nil
            radio.setAccessibilityLabel("Activate " + profile.name)
            control = radio
        case "edit":
            let button = NSButton(title: "Edit…", target: self, action: #selector(editProfile(_:)))
            button.tag = row
            button.isEnabled = !busy
            button.setAccessibilityLabel("Edit " + profile.name)
            control = button
        default:
            let value: String
            switch tableColumn?.identifier.rawValue {
            case "name": value = profile.name
            case "transport": value = profile.fields.transport.rawValue.uppercased()
            default: value = "\(profile.fields.address):\(profile.fields.port)"
            }
            let label = NSTextField(labelWithString: value)
            label.lineBreakMode = .byTruncatingTail
            label.toolTip = profile.client.name + " · " + value
            control = label
        }
        let cell = NSTableCellView()
        control.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(control)
        NSLayoutConstraint.activate([
            control.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            control.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor),
            control.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    @objc private func addProfile() { edit?(nil) }
    @objc private func editProfile(_ sender: NSButton) { edit?(profiles[sender.tag]) }
    @objc private func selectProfile(_ sender: NSButton) {
        let profile = profiles[sender.tag]
        sender.state = profile.matches(saved) ? .on : .off
        activate?(profile)
    }
}
