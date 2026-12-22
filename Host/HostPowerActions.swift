import Combine
import Foundation

/// Lets a paired viewer lock this Mac or put it to sleep, each only while its
/// own switch is on. The switches live on the Mac, and turning one on needs the
/// owner, because a viewer with input can click them too.
@MainActor
final class HostPowerActions: ObservableObject, HostFeature {
    static let name = PowerWire.feature

    @Published private(set) var consents: Set<PowerAction>
    @Published private(set) var paired = false
    @Published private(set) var notice: String?

    let runner: PowerRunner
    private let defaults: UserDefaults
    private let confirmOwner: @MainActor (_ reason: String) async -> Bool
    private var asking = false
    /// Changes when the pairing is revoked, so a prompt left open can't count
    /// for the next one.
    private var pairing = UUID()
    private var access: AnyCancellable?
    private var emit: PowerRunner.Answer?

    static func key(_ action: PowerAction) -> String { "host.power.\(action.rawValue).v1" }

    init(runner: PowerRunner, defaults: UserDefaults = .standard,
         confirmOwner: @escaping @MainActor (_ reason: String) async -> Bool = { await LocalOwner.confirm($0) }) {
        self.runner = runner
        self.defaults = defaults
        self.confirmOwner = confirmOwner
        consents = Set(PowerAction.allCases.filter { defaults.bool(forKey: Self.key($0)) })
    }

    /// Starts with the current value: without a pairing no consent survives, so
    /// a later one never inherits it. A lost device revokes as well.
    func follow(pairing enabled: some Publisher<Bool, Never>) {
        access = enabled.removeDuplicates().sink { [weak self] enabled in self?.pairingChanged(enabled) }
    }

    private func pairingChanged(_ enabled: Bool) {
        paired = enabled
        guard !enabled else { return }
        pairing = UUID()
        notice = nil
        runner.dropTicket()
        for action in PowerAction.allCases { withdraw(action) }
    }

    var canLock: Bool { runner.canLock }

    func allow(_ action: PowerAction) async {
        guard paired, !asking, !consents.contains(action) else { return }
        asking = true
        defer { asking = false }
        let asked = pairing
        let confirmed = await confirmOwner(action.ownerReason)
        guard paired, pairing == asked else { return }
        notice = confirmed ? nil : String(localized: "Couldn’t confirm that you own this Mac. This stays off.")
        guard confirmed else { return }
        defaults.set(true, forKey: Self.key(action))
        consents.insert(action)
        announce()
    }

    func withdraw(_ action: PowerAction) {
        defaults.removeObject(forKey: Self.key(action))
        guard consents.remove(action) != nil else { return }
        notice = nil
        announce()
    }

    // MARK: Viewer

    func attached(_ reply: HostFeatureReply) { attached { reply.send($0) } }

    func attached(_ emit: @escaping PowerRunner.Answer) {
        self.emit = emit
        announce()
    }

    func detached() {
        emit = nil
        runner.dropTicket()
    }

    func controlBlocked() { runner.block() }

    func receive(_ payload: Data) {
        guard let emit, let request = try? JSONDecoder().decode(PowerWire.Request.self, from: payload) else { return }
        let allowed: PowerRunner.Allowed = { [weak self] in self?.consents ?? [] }
        switch request {
        case .list: announce()
        case .ask(let id, let action): runner.ask(id, action, allowed: allowed, answer: emit)
        case .run(let id, let ticket): runner.run(id, ticket, allowed: allowed, answer: emit)
        }
    }

    private func announce() {
        let possible = runner.possible(consents)
        emit?(.allowed(names: PowerAction.allCases.filter(possible.contains).map(\.rawValue)))
    }
}

private extension PowerAction {
    var ownerReason: String {
        switch self {
        case .lock: String(localized: "let paired viewers lock this Mac")
        case .sleep: String(localized: "let paired viewers put this Mac to sleep")
        }
    }
}
