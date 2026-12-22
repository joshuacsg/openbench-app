import Foundation

/// Whether the video connection reaches the Mac this device paired with.
///
/// The streaming engine makes a new certificate at every launch, so a saved
/// fingerprint proves nothing later. The pairing key is the pin: for each
/// connection, the paired link confirms the certificate that was presented.
/// This says nothing about whether the Mac checked the viewer. It does not.
struct HostIdentity: Equatable, Sendable {
    enum Obstacle: Equatable, Sendable {
        /// No answer on the paired link.
        case link
        /// Another viewer holds the link and this Mac is too old to answer anyway.
        case busy
        /// This address was verified before, but its key is no longer here.
        case pairingMissing
        /// The video connection presented no readable certificate.
        case certificate
    }

    enum Phase: Equatable, Sendable {
        case unpaired, checking, verified, mismatch
        case unreachable(Obstacle)
    }

    enum Verdict: Equatable, Sendable {
        case checking, verified, mismatch
        case unreachable(Obstacle)
    }

    private(set) var phase: Phase = .unpaired
    private(set) var fingerprint: String?
    /// The person asked to see the picture anyway. Input stays off.
    private(set) var viewOnly = false

    var allowsInput: Bool { phase == .unpaired || phase == .verified }

    var showsPicture: Bool {
        if case .unreachable = phase { return viewOnly }
        return allowsInput
    }

    /// Clears the last connection. A retry keeps the choice to only watch.
    mutating func dial(retrying: Bool) {
        let keep = retrying && viewOnly
        self = Self()
        viewOnly = keep
    }

    /// Call before the connection becomes usable, so input never gets ahead.
    mutating func connect(required: Bool, fingerprint: String?) {
        self.fingerprint = fingerprint
        guard required else { phase = .unpaired; return }
        phase = fingerprint == nil ? .unreachable(.certificate) : .checking
    }

    /// Verified and mismatch are final for one connection: QUIC binds it to
    /// the certificate, so losing the paired link later changes nothing.
    mutating func apply(_ verdict: Verdict, for fingerprint: String) {
        guard fingerprint == self.fingerprint, phase != .verified, phase != .mismatch else { return }
        switch verdict {
        case .checking: phase = .checking; viewOnly = false
        case .verified: phase = .verified; viewOnly = false
        case .mismatch: phase = .mismatch; viewOnly = false
        case .unreachable(let obstacle): phase = .unreachable(obstacle)
        }
    }

    mutating func viewWithoutVerifying() {
        guard case .unreachable = phase else { return }
        viewOnly = true
    }

    /// The person removed the pairing, so this address is an ordinary one again.
    mutating func forget() {
        guard phase != .mismatch else { return }
        phase = .unpaired
        viewOnly = false
    }

    /// A mismatch stays readable after its connection has been closed.
    mutating func disconnect() {
        fingerprint = nil
        if phase != .mismatch { phase = .unpaired }
    }
}

/// How a Mac whose paired link is taken still answers "is this certificate
/// yours?". It follows `busy`, which makes an older viewer hang up first.
struct HostIdentityAnswer: Codable, Equatable, Sendable {
    static let feature = "host-identity"
    var fingerprint: String
    var matches: Bool
    /// The attached device, if it can be asked to hand over. See Handoff.
    var holder: String?
    /// Nobody is attached, but the Mac keeps the place for a few seconds,
    /// maybe for this very device.
    var kept: Bool?
}

/// Addresses that verified at least once. They keep requiring it, even when
/// the key is gone, so blocking the paired link cannot turn the check off.
@MainActor
final class VerifiedHosts {
    static let shared = VerifiedHosts(
        load: { UserDefaults.standard.stringArray(forKey: "verifiedHosts.v1") ?? [] },
        save: { UserDefaults.standard.set($0, forKey: "verifiedHosts.v1") })

    private var accounts: Set<String>
    private let save: ([String]) -> Void

    init(load: () -> [String], save: @escaping ([String]) -> Void) {
        accounts = Set(load())
        self.save = save
    }

    func contains(_ account: String) -> Bool { accounts.contains(account) }

    func insert(_ account: String) {
        guard accounts.insert(account).inserted else { return }
        save(accounts.sorted())
    }

    func remove(_ account: String) {
        guard accounts.remove(account) != nil else { return }
        save(accounts.sorted())
    }
}
