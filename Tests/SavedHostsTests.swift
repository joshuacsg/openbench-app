// Ephemeral defaults and a loopback-only stand-in for the discovery responder.
import Foundation
import Network

@main
@MainActor
enum SavedHostsTests {
    struct Timeout: Error {}

    private static func wait(for condition: @MainActor () -> Bool) async throws {
        let stop = ContinuousClock.now.advanced(by: .seconds(4))
        while !condition() {
            if ContinuousClock.now >= stop { throw Timeout() }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    static func main() async throws {
        let suite = "SavedHostsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = #"[{"host":"127.0.0.1","name":"Desktop","pixelPort":65535,"penPort":9001}]"#
        defaults.set(Data(old.utf8), forKey: "savedHosts.v1")
        let store = SavedHostsStore(defaults: defaults)
        precondition(store.hosts.count == 1 && store.hosts[0].nickname == nil)
        let legacy = store.hosts[0]
        precondition(legacy.discoveryPort == nil)
        store.rename(legacy, to: "  Home  ")
        precondition(store.hosts.first?.displayName == "Home" && store.hosts.first?.id == legacy.id)
        store.rename(legacy, to: "  ")
        precondition(store.hosts.first?.displayName == "Desktop")
        precondition(SavedHost.label("FP1|placeholder") == nil)
        precondition(SavedHost.label("two\nlines") == nil)
        precondition(SavedHost.label(String(repeating: "α", count: 100))?.count == 64)

        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receiveMessage { bytes, _, _, _ in
                precondition(bytes == Data("flux-discover-v1".utf8))
                let message = Data(#"{"name":"Mac Studio"}"#.utf8)
                connection.send(content: message, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .main)
        try await wait { listener.port != nil && listener.port != .any }
        let port = listener.port!.rawValue - 2
        store.add(name: "127.0.0.1", host: "127.0.0.1", pixelPort: port, penPort: 9001,
                  nickname: "Design desk", connected: false)
        let initial = store.hosts[0]
        precondition(store.online[initial.id] == nil)
        store.refresh()
        try await wait { store.online[initial.id] == true }
        precondition(store.hosts[0].name == "Mac Studio" && store.hosts[0].displayName == "Design desk")
        store.add(name: "127.0.0.1", host: "127.0.0.1", pixelPort: port, penPort: 9001)
        let restored = SavedHostsStore(defaults: defaults)
        precondition(restored.hosts == store.hosts && restored.hosts[0].displayName == "Design desk")
        precondition(restored.hosts[0].name == "Mac Studio" && restored.hosts.count == 2)

        store.refresh()
        store.remove(initial)
        try await Task.sleep(for: .milliseconds(75))
        precondition(store.online[initial.id] == nil && store.hosts == [legacy])
        for n in 1...12 {
            store.add(name: "Machine \(n)", host: "example-\(n).invalid", pixelPort: 9000, penPort: 9001)
        }
        precondition(store.hosts.count == 8 && store.online.count == 8 && store.hosts.first?.name == "Machine 12")
        print("Saved names, legacy data, loopback discovery, late replies and capacity passed")
    }
}
