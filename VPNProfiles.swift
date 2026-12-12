import Foundation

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

    func duplicates(_ other: ServerProfile) -> Bool {
        id != other.id && client == other.client && fields.peer == other.fields.peer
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
