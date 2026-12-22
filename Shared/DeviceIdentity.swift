import CryptoKit
import Foundation
import Security

/// Tells paired viewers apart. They all hold the same pairing key and choose
/// their own names, so neither says which device this is.
struct DeviceIdentity: Sendable {
    private let key: Curve25519.Signing.PrivateKey

    init() { key = .init() }
    init?(_ data: Data) {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else { return nil }
        self.key = key
    }

    var id: String { DeviceProof.id(key.publicKey.rawRepresentation) }

    /// Bound to one TLS session, one stream and one message.
    func proof(name: String, message: UUID, stream: String, session: Data) -> DeviceProof? {
        let name = DeviceProof.clean(name)
        guard !name.isEmpty, let signature = try? key.signature(
            for: DeviceProof.signed(name: name, message: message, stream: stream, session: session)) else { return nil }
        return DeviceProof(name: name, key: key.publicKey.rawRepresentation, signature: signature)
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecUseDataProtectionKeychain as String: true,
         kSecAttrService as String: "com.joshiee.fastport.device.v1",
         kSecAttrAccount as String: "signing"]
    }

    /// This device's own key, created on first use. Nil while the Keychain is
    /// locked: a second key would make this look like another device.
    static func saved() -> Self? {
        var result: CFTypeRef?
        let wanted = query.merging([kSecReturnData as String: true]) { _, new in new }
        switch SecItemCopyMatching(wanted as CFDictionary, &result) {
        case errSecSuccess: return (result as? Data).flatMap(Self.init)
        case errSecItemNotFound:
            let created = Self()
            let values: [String: Any] = [
                kSecValueData as String: created.key.rawRepresentation,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
            let status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
            return status == errSecSuccess ? created : nil
        default: return nil
        }
    }
}

struct DeviceProof: Codable, Equatable, Sendable {
    /// Chosen by the device. For people to read, never to decide by.
    var name: String
    var key: Data
    var signature: Data

    /// The device, or nil if this was altered or made for another link.
    func device(message: UUID, stream: String, session: Data) -> String? {
        guard !name.isEmpty, name == Self.clean(name),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              key.isValidSignature(signature, for: Self.signed(name: name, message: message, stream: stream,
                                                               session: session)) else { return nil }
        return Self.id(self.key)
    }

    static func id(_ key: Data) -> String {
        SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
    }

    /// Enough for a person to match two screens. The Mac compares whole IDs.
    static func code(_ device: String) -> String { String(device.prefix(6)).uppercased() }

    /// One line without anything invisible, so a name can't rewrite the
    /// sentence around it.
    static func clean(_ name: String) -> String {
        let visible = name.unicodeScalars.filter {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: false
            default: true
            }
        }
        return String(String(String.UnicodeScalarView(visible)).trimmingCharacters(in: .whitespaces).prefix(40))
            .trimmingCharacters(in: .whitespaces)
    }

    /// The name goes last. Everything before it has a fixed length.
    fileprivate static func signed(name: String, message: UUID, stream: String, session: Data) -> Data {
        Data("fastport-device-v1|\(message.uuidString)|\(SHA256.hash(data: Data(stream.utf8)).hex)|".utf8)
            + SHA256.hash(data: session) + Data(name.utf8)
    }
}

private extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
