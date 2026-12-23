// Opt-in companion channel. Both ends get the same random key out of band.
// No keys, audio, menu commands or activation messages use the legacy data channel.
import Foundation
import CryptoKit
import Network
import Security

struct CompanionKey: Equatable, Sendable {
    let data: Data
    static let byteCount = 32

    init?(_ data: Data) {
        guard data.count == Self.byteCount else { return nil }
        self.data = data
    }

    static func generate() -> Self? {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) == errSecSuccess else { return nil }
        return Self(Data(bytes))
    }

    /// Intentionally not a URL. It must never be routed through a browser or a deep link.
    func code(address: String) -> String {
        "FP1|\(address)|\(data.base64EncodedString())"
    }

    static func parse(_ code: String) -> (address: String, key: Self)? {
        guard code.utf8.count <= 144 else { return nil }
        let parts = code.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[0] == "FP1",
              let bytes = Data(base64Encoded: parts[2]), let key = Self(bytes),
              parts[1].isEmpty || IPv4Address(parts[1]) != nil else { return nil }
        return (parts[1], key)
    }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecUseDataProtectionKeychain as String: true,
         kSecAttrService as String: "com.joshiee.fastport.companion.v1",
         kSecAttrAccount as String: account]
    }

    static func load(account: String) -> Self? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let bytes = result as? Data else { return nil }
        return Self(bytes)
    }

    func save(account: String) -> Bool {
        let q = Self.query(account)
        let values = [kSecValueData as String: data as Any,
                      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let result = SecItemUpdate(q as CFDictionary, values as CFDictionary)
        if result == errSecSuccess { return true }
        guard result == errSecItemNotFound else { return false }
        return SecItemAdd(q.merging(values) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }

    /// `load` can't tell a deleted key from a locked Keychain.
    static func presence(account: String) -> KeyPresence {
        switch SecItemCopyMatching(query(account) as CFDictionary, nil) {
        case errSecSuccess: .present
        case errSecItemNotFound: .absent
        default: .unavailable
        }
    }

    @discardableResult
    static func remove(account: String) -> Bool {
        let result = SecItemDelete(query(account) as CFDictionary)
        return result == errSecSuccess || result == errSecItemNotFound
    }
}

enum KeyPresence: Sendable { case absent, present, unavailable }

struct CompanionStatus: Codable, Equatable, Sendable {
    // A queued status for the previous stream must never authorize input
    // after a display restart. The host supplies this only once attached.
    var streamFingerprint: String?
    var bundleID = ""
    var appName = ""
    var textFocused = false
    var accessibility = false
    var supportsDisplay = false
    var displayID: UInt32?
    var supportsQuiet = false
    var supportsMicrophone = false
    var listening = false
    var quiet = false
    var microphone = false
    var defaultInput = false
    /// Optional capabilities by name. Absent on hosts that predate them. An
    /// unknown packet closes an older link, so send only what is listed here.
    var features: [String]?
}

enum CompanionIssue: String, Codable, Sendable {
    case differentStream, commandUnavailable, windowUnavailable, displayUnavailable
    case audioUnavailable, microphoneUnavailable, permissionRequired, busy
}

enum CompanionMessage: Codable, Equatable, Sendable {
    case heartbeat
    case attach(fingerprint: String)
    case pause
    case status(CompanionStatus)
    case listCommands
    case commands(bundleID: String, paths: [[String]])
    case runMenu(bundleID: String, path: [String])
    case moveWindow(displayID: UInt32?)
    case resize(longEdge: Int, aspect: Double)
    case restore
    case listen(enabled: Bool, quiet: Bool)
    case microphone(enabled: Bool, useAsDefault: Bool)
    case issue(CompanionIssue)
    case clipboard(id: UUID, text: String)
    case clipboardReceipt(id: UUID, copied: Bool)
    case pcm(Data)
    /// One extension point for optional capabilities. Each has its own name,
    /// payload type and pair of handlers. See HostFeature and ViewerCompanion.
    case feature(name: String, payload: Data)

    static let maximumSize = 128 * 1024
    static let maximumFeaturePayload = 64 * 1024

    /// The viewer's first feature packet in each attachment. Build 29 and older
    /// viewers close the link on any feature packet and never send this, so the
    /// Mac must stay silent until it arrives.
    static let featureHello = "features.v1"

    static func validFeature(_ name: String, _ payload: Data) -> Bool {
        (1...40).contains(name.utf8.count) && payload.count <= maximumFeaturePayload
            && name.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }
    }

    /// Four-byte big-endian size, then a packet kind. Keep audio off the Codable path.
    func frame() -> Data? {
        var payload: Data
        if case .pcm(let samples) = self {
            guard Self.validAudio(samples) else { return nil }
            payload = Data([1]) + samples
        } else {
            if case .feature(let name, let bytes) = self, !Self.validFeature(name, bytes) { return nil }
            guard let encoded = try? JSONEncoder().encode(self) else { return nil }
            payload = Data([0]) + encoded
        }
        guard payload.count <= Self.maximumSize else { return nil }
        var length = UInt32(payload.count).bigEndian
        return withUnsafeBytes(of: &length) { Data($0) } + payload
    }

    static func decode(_ payload: Data) -> Self? {
        guard payload.count <= maximumSize else { return nil }
        let body = payload.dropFirst()
        switch payload.first {
        case 0:
            guard let message = try? JSONDecoder().decode(Self.self, from: body) else { return nil }
            if case .pcm = message { return nil }
            if case .feature(let name, let bytes) = message, !validFeature(name, bytes) { return nil }
            return message
        case 1:
            guard validAudio(body) else { return nil }
            return .pcm(Data(body))
        default: return nil
        }
    }

    static func validAudio(_ data: Data) -> Bool {
        !data.isEmpty && data.count <= 4_800 && data.count.isMultiple(of: 2)
    }

    static func validFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func fingerprint(pem: String) -> String? {
        let lines = pem.split(whereSeparator: \.isNewline)
        guard lines.first == "-----BEGIN CERTIFICATE-----", lines.last == "-----END CERTIFICATE-----",
              let bytes = Data(base64Encoded: lines.dropFirst().dropLast().joined()),
              SecCertificateCreateWithData(nil, bytes as CFData) != nil else { return nil }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

/// A single, ordered, mutually authenticated control stream with bounded audio backlog.
/// All callbacks, including close, execute on the main queue. No retry of actions.
@MainActor
final class CompanionLink {
    static let port: NWEndpoint.Port = 9003
    private static let suite = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!

    static func parameters(key: CompanionKey) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        // Network.framework supports pre-shared keys with TLS 1.2 over TCP.
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(security, suite)
        let bytes = key.data.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("fastport-link-v1".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(security, bytes as __DispatchData, identity as __DispatchData)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        return NWParameters(tls: tls, tcp: tcp)
    }

    private let connection: NWConnection
    private var timer: Task<Void, Never>?
    private var lastContact = ContinuousClock.now
    private var closed = false
    private var outstanding = 0
    private var pendingAudio = 0
    private(set) var ready = false
    /// Why the network ended it. nil if this end closed it, or nothing answered.
    private(set) var failure: NWError?

    var onReady: (() -> Void)?
    var onMessage: ((CompanionMessage) -> Void)?
    var onClose: (() -> Void)?

    init(_ connection: NWConnection) { self.connection = connection }

    /// The same 32 bytes at both ends of this TLS session and nowhere else, so
    /// a signature over them can't be replayed on another link.
    var sessionSecret: Data? {
        guard ready, let metadata = connection.metadata(definition: NWProtocolTLS.definition)
                as? NWProtocolTLS.Metadata else { return nil }
        let label = "EXPORTER-fastport-device-v1"
        guard let secret = label.withCString({
            sec_protocol_metadata_create_secret(metadata.securityProtocolMetadata, strlen($0), $0, 32)
        }) else { return nil }
        let bytes = Data(secret as DispatchData)
        return bytes.count == 32 ? bytes : nil
    }

    func start() {
        guard !closed, timer == nil else { return }
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    guard let metadata = self.connection.metadata(definition: NWProtocolTLS.definition)
                        as? NWProtocolTLS.Metadata,
                        sec_protocol_metadata_get_negotiated_tls_ciphersuite(metadata.securityProtocolMetadata) == Self.suite
                    else { self.close(); return }
                    self.ready = true
                    self.lastContact = .now
                    self.onReady?()
                    self.receive()
                case .failed(let error), .waiting(let error):
                    self.failure = error
                    self.close()
                case .cancelled: self.close()
                default: break
                }
            }
        }
        lastContact = .now
        timer = Task { [weak self] in
            while !Task.isCancelled {
                let due = ContinuousClock.now + .seconds(2)
                do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
                guard let self, !self.closed else { return }
                // A round this late means this process was held up itself, and
                // what the peer sent meanwhile is still unread. That is not silence.
                let late = due.duration(to: .now)
                if late > .seconds(1) { self.lastContact = min(.now, self.lastContact + late) }
                if self.lastContact.duration(to: .now) > .seconds(8) { self.close(); return }
                if self.ready { self.send(.heartbeat) }
            }
        }
        connection.start(queue: .main)
    }

    func close() {
        guard !closed else { return }
        closed = true
        ready = false
        timer?.cancel()
        timer = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        let callback = onClose
        onReady = nil
        onMessage = nil
        onClose = nil
        callback?()
    }

    func send(_ message: CompanionMessage) {
        guard ready, !closed else { return }
        let audio: Bool
        if case .pcm = message {
            // Slow connections get a gap instead of an ever-growing delay.
            guard pendingAudio < 4 else { return }
            audio = true
        } else { audio = false }
        guard outstanding < 24, let frame = message.frame() else { close(); return }
        outstanding += 1
        if audio { pendingAudio += 1 }
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.outstanding -= 1
                if audio { self.pendingAudio -= 1 }
                if error != nil { self.close() }
            }
        })
    }

    private func receive(length: Int? = nil) {
        guard ready, !closed else { return }
        let count = length ?? 4
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                guard error == nil, let data, data.count == count else { self.close(); return }
                if length == nil {
                    let size = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.bigEndian)
                    guard !done, (2...CompanionMessage.maximumSize).contains(size) else { self.close(); return }
                    self.receive(length: size)
                } else {
                    guard let packet = CompanionMessage.decode(data) else { self.close(); return }
                    self.lastContact = .now
                    if packet != .heartbeat { self.onMessage?(packet) }
                    if done { self.close() } else { self.receive() }
                }
            }
        }
    }

    deinit {
        timer?.cancel()
        connection.cancel()
    }
}

/// Clipboard exchange is one-shot. The sender keeps only a receipt callback,
/// never a queue of clipboard contents. A changed peer invalidates all receipts.
@MainActor
final class CompanionClipboard {
    static nonisolated let maxBytes = 16 * 1024
    var receive: ((String) -> Bool)?
    private var outstanding: (id: UUID, result: (Bool) -> Void)?
    private var timeout: Task<Void, Never>?

    static nonisolated func valid(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= maxBytes && !value.utf8.contains(0)
    }

    func send(_ text: String, over link: CompanionLink?, completion: @escaping (Bool) -> Void) {
        guard let link, link.ready, outstanding == nil, Self.valid(text) else {
            completion(false)
            return
        }
        let id = UUID()
        outstanding = (id, completion)
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.finish(id, success: false)
        }
        link.send(.clipboard(id: id, text: text))
    }

    func process(_ packet: CompanionMessage, over link: CompanionLink?) {
        switch packet {
        case .clipboard(let id, let text):
            let accepted = Self.valid(text) && receive?(text) == true
            link?.send(.clipboardReceipt(id: id, copied: accepted))
        case .clipboardReceipt(let id, let copied):
            finish(id, success: copied)
        default: break
        }
    }

    func cancel() {
        if let id = outstanding?.id { finish(id, success: false) }
    }

    private func finish(_ id: UUID, success: Bool) {
        guard let pending = outstanding, pending.id == id else { return }
        outstanding = nil
        timeout?.cancel()
        timeout = nil
        pending.result(success)
    }
}
