import CryptoKit
import Foundation

/// The addresses a person approved for one paired Mac. It holds no key: keys
/// stay in the Keychain, one per address. See ViewerPairings.
struct PairedMac: Codable, Equatable, Sendable {
    struct Route: Codable, Equatable, Identifiable, Sendable {
        /// How the connection left this device when the address was verified.
        /// An address alone proves neither.
        enum Kind: String, Codable, Sendable { case local, vpn, other }

        var address: String
        var kind: Kind
        var verified: Date
        var id: String { address }
    }

    static let maximumRoutes = 4

    let id: String
    var routes: [Route]
    var automatic = true

    /// Each Mac makes its own key, so equal IDs mean the same pairing. Names,
    /// Bonjour records and addresses never decide which Mac this is.
    static func id(of key: Data) -> String {
        SHA256.hash(data: Data("fastport-mac-id-v1".utf8) + key).map { String(format: "%02x", $0) }.joined()
    }

    func route(_ address: String) -> Route? { routes.first { $0.address == address } }
}

@MainActor
final class PairedMacs {
    static let shared = PairedMacs(defaults: .standard)
    private static let key = "pairedMacs.v1"

    private(set) var macs: [PairedMac]
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let saved = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([PairedMac].self, from: $0) }
        macs = (saved ?? []).filter { mac in
            mac.id.utf8.count == 64 && (2...PairedMac.maximumRoutes).contains(mac.routes.count)
                && Set(mac.routes.map(\.address)).count == mac.routes.count
        }
    }

    var addresses: [String] { macs.flatMap(\.routes).map(\.address) }

    func mac(_ id: String) -> PairedMac? { macs.first { $0.id == id } }

    /// One address is just a paired address, with nothing to choose between.
    func save(_ mac: PairedMac) {
        macs.removeAll { $0.id == mac.id }
        if mac.routes.count > 1 { macs.append(mac) }
        persist()
    }

    func remove(_ id: String) {
        guard mac(id) != nil else { return }
        macs.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(macs) { defaults.set(data, forKey: Self.key) }
    }
}
