// SavedHosts.swift — persistent host list with unicast reachability.
// Bonjour can't discover VPN peers. Remember resolved addresses and probe
// the host's discovery responder at pixel port + 2 when the picker refreshes.

import Foundation
import Combine
import Network

public struct SavedHost: Codable, Identifiable, Equatable, Sendable {
    public var name: String
    public var host: String
    public var pixelPort: UInt16
    public var penPort: UInt16
    public var nickname: String?
    public var id: String { "\(host):\(pixelPort)" }
    public var displayName: String { nickname ?? (name.isEmpty ? host : name) }

    // Do not wrap the last two possible ports back to 0 or 1.
    var discoveryPort: NWEndpoint.Port? {
        guard pixelPort > 0, pixelPort <= UInt16.max - 2 else { return nil }
        return NWEndpoint.Port(rawValue: pixelPort + 2)
    }

    static func label(_ value: String) -> String? {
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty, !result.contains("FP1|"),
              result.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return String(result.prefix(64))
    }
}

@MainActor
public final class SavedHostsStore: ObservableObject {
    public static let shared = SavedHostsStore()

    @Published public private(set) var hosts: [SavedHost] = []
    /// A missed discovery reply does not mean a stream cannot connect.
    @Published public private(set) var online: [String: Bool] = [:]

    private static let key = "savedHosts.v1"
    private nonisolated static let probeMagic = Data("flux-discover-v1".utf8)
    private let defaults: UserDefaults
    private var probes: [String: NWConnection] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([SavedHost].self, from: data) {
            hosts = decoded.filter { !$0.host.isEmpty && $0.pixelPort != 0 && $0.penPort != 0 }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(hosts) { defaults.set(data, forKey: Self.key) }
    }

    /// Keep the discoverable machine name separate from the person's label.
    /// Nickname changes leave the saved identity and shortcut parameters intact.
    public func add(name: String, host: String, pixelPort: UInt16, penPort: UInt16,
                    nickname: String? = nil, connected: Bool = true) {
        guard !host.isEmpty, pixelPort > 0, penPort > 0 else { return }
        var entry = SavedHost(name: name, host: host, pixelPort: pixelPort, penPort: penPort)
        let existing = hosts.first { $0.id == entry.id }
        if let existing, !existing.name.isEmpty, entry.name.isEmpty || entry.name == entry.host {
            entry.name = existing.name
        }
        entry.nickname = nickname.map { SavedHost.label($0) } ?? existing?.nickname
        cancelProbe(entry.id)
        hosts.removeAll { $0.id == entry.id }
        hosts.insert(entry, at: 0)
        while hosts.count > 8 {
            cancelProbe(hosts.removeLast().id)
        }
        if connected { online[entry.id] = true }
        persist()
    }

    public func rename(_ host: SavedHost, to name: String) {
        guard let index = hosts.firstIndex(where: { $0.id == host.id }) else { return }
        hosts[index].nickname = SavedHost.label(name)
        persist()
    }

    public func remove(_ host: SavedHost) {
        hosts.removeAll { $0.id == host.id }
        cancelProbe(host.id)
        persist()
    }

    private func cancelProbe(_ id: String) {
        probes.removeValue(forKey: id)?.cancel()
        online[id] = nil
    }

    public func refresh() {
        for host in hosts { probe(host) }
    }

    private func probe(_ saved: SavedHost) {
        let id = saved.id
        cancelProbe(id)
        guard let port = saved.discoveryPort else { return }
        let connection = NWConnection(host: .init(saved.host), port: port, using: .udp)
        probes[id] = connection
        // Timeouts and replies can race. Serialize completion on the main
        // actor and ignore callbacks for removed, reconnected or refreshed rows.
        let finish: @Sendable (Bool, String?) -> Void = { [weak self, weak connection] reachable, name in
            Task { @MainActor in
                guard let self, let connection, self.probes[id] === connection,
                      let index = self.hosts.firstIndex(where: { $0.id == id }) else { return }
                self.probes[id] = nil
                connection.cancel()
                self.online[id] = reachable
                if let name, let label = SavedHost.label(name), self.hosts[index].name != label {
                    self.hosts[index].name = label
                    self.persist()
                }
            }
        }
        connection.start(queue: .global(qos: .utility))
        connection.send(content: Self.probeMagic, completion: .contentProcessed { error in
            if error != nil { finish(false, nil) }
        })
        connection.receiveMessage { data, _, _, _ in
            guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { finish(false, nil); return }
            finish(true, object["name"] as? String)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { finish(false, nil) }
    }
}
