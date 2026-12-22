// Proof that both ends of a stream connection hold the same pairing key.
//
// The proof is an HMAC over the connection's TLS exporter value, so it only
// works on the connection it was made for. A relay has a different value on
// each side. EnginePatches/0002-viewer-auth.patch is the other end.
import CryptoKit
import Foundation
import Network

enum ViewerAuth {
    enum Channel: String { case pixel, pen, file }
    enum Role: String { case viewer, host }

    static let version: UInt8 = 1
    /// The engine closes with this code, and no text, when it wants a proof.
    static let refusal: UInt64 = 2
    private static let label = "EXPORTER-fastport-auth-v1"

    /// The key the engine and the viewer share. The pairing key itself never
    /// leaves the app.
    static func key(pairing: Data) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: pairing),
                               info: Data("fastport-viewer-auth-v1".utf8), outputByteCount: 32)
            .withUnsafeBytes { Data($0) }
    }

    static func proof(key: Data, role: Role, channel: Channel, exporter: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: input(role, channel, exporter), using: SymmetricKey(data: key)))
    }

    /// Constant-time comparison.
    static func isValid(_ proof: Data, key: Data, role: Role, channel: Channel, exporter: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: input(role, channel, exporter),
                                               using: SymmetricKey(data: key))
    }

    private static func input(_ role: Role, _ channel: Channel, _ exporter: Data) -> Data {
        Data("\(role.rawValue)|\(channel.rawValue)|".utf8) + exporter
    }

    /// Network.framework refuses an empty context, but TLS 1.3 defines no
    /// context and an empty one as the same value.
    static func exporter(of connection: NWConnection) -> Data? {
        guard let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
              let secret = label.withCString({
                  sec_protocol_metadata_create_secret(metadata.securityProtocolMetadata, strlen($0), $0, 32)
              }) else { return nil }
        let bytes = Data(secret as DispatchData)
        return bytes.count == 32 ? bytes : nil
    }

    static func datagram(proof: Data) -> Data {
        // Base64 needs no JSON escaping.
        Data([0x02]) + Data(#"{"ViewerAuth":{"v":\#(version),"mac":"\#(proof.base64EncodedString())"}}"#.utf8)
    }

    /// The host's proof in a control datagram, or nil for anything else.
    static func answer(in datagram: Data) -> Data? {
        guard datagram.first == 0x02,
              let object = try? JSONSerialization.jsonObject(with: datagram.dropFirst()) as? [String: [String: Any]],
              let mac = object["ViewerAuthResult"]?["mac"] as? String else { return nil }
        return Data(base64Encoded: mac)
    }

    /// Leads an attachment's payload.
    static func filePrefix(proof: Data) -> Data { Data("FPA1".utf8) + [version] + proof }

    static func wasRefused(_ connection: NWConnection) -> Bool {
        let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
        return metadata?.applicationError.code == refusal
    }

    /// Network.framework puts a new connection on an existing one to the same
    /// place when the options match, even one that is closing. It would share
    /// that one's exporter, and its datagrams go to the old connection. A name
    /// of its own prevents that. The Mac ignores it.
    static func separate(_ options: NWProtocolQUIC.Options, name: String? = nil) {
        sec_protocol_options_set_tls_server_name(options.securityProtocolOptions,
                                                 "\(name ?? "fastport")-\(UUID().uuidString.lowercased())")
    }

    /// Finds the derived key for a paired address. Set by apps that can pair.
    @MainActor static var pairedKey: (_ address: String) -> Data? = { _ in nil }
    /// Derived keys for every paired Mac, because a Mac's address can change.
    @MainActor static var pairedKeys: () -> [Data] = { [] }
    /// The Mac at this address proved a key that was saved for another one.
    @MainActor static var foundMac: (_ address: String, _ key: Data) -> Void = { _, _ in }
}

/// One connection's proof, repeated until the Mac answers with its own.
@MainActor
final class ViewerProof {
    /// `unanswered` is an engine that doesn't ask for proofs, or an older one.
    enum Outcome { case verified, unanswered, impostor }

    let key: Data
    private(set) var outcome: Outcome?
    private let connection: NWConnection
    private let channel: ViewerAuth.Channel
    private let exporter: Data
    private let settled: (Outcome) -> Void
    private var repeating: Task<Void, Never>?

    init?(key: Data, connection: NWConnection, channel: ViewerAuth.Channel, settled: @escaping (Outcome) -> Void) {
        guard let exporter = ViewerAuth.exporter(of: connection) else { return nil }
        (self.key, self.connection, self.channel, self.exporter, self.settled) = (key, connection, channel, exporter, settled)
        let packet = ViewerAuth.datagram(proof: ViewerAuth.proof(key: key, role: .viewer, channel: channel, exporter: exporter))
        connection.send(content: packet, completion: .idempotent)
        repeating = Task { [weak self] in
            for _ in 0..<12 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, self.outcome == nil else { return }
                self.connection.send(content: packet, completion: .idempotent)
            }
            self?.finish(.unanswered)
        }
    }

    func receive(_ answer: Data) {
        guard outcome == nil else { return }
        finish(ViewerAuth.isValid(answer, key: key, role: .host, channel: channel, exporter: exporter)
               ? .verified : .impostor)
    }

    /// The pen connection has no reader of its own.
    func listen() {
        guard outcome == nil else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_535) { [weak self] data, _, complete, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let answer = data.flatMap(ViewerAuth.answer(in:)) { self.receive(answer) }
                if error == nil, !complete || data?.isEmpty == false { self.listen() }
            }
        }
    }

    func cancel() {
        repeating?.cancel()
        repeating = nil
    }

    private func finish(_ value: Outcome) {
        cancel()
        guard outcome == nil else { return }
        outcome = value
        settled(value)
    }

    deinit { repeating?.cancel() }
}
