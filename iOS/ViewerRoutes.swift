import Combine
import Foundation
import Network

/// The approved addresses of the Mac in this session: adds one after a tap and
/// a proof, and picks one when the address in use stops working.
@MainActor
final class ViewerRoutes: ObservableObject {
    /// What the outside world does, or a test's stand-in.
    struct Actions {
        var pairings: ViewerPairings
        var presence: (_ account: String) -> KeyPresence
        /// From then on the address has to prove itself before input is allowed.
        var requireIdentity: (_ account: String) -> Void
        var probe: @MainActor @Sendable (_ address: String, _ key: CompanionKey) async -> RouteProbe.Outcome
    }

    /// Where a retry should go.
    enum Choice: Equatable {
        case stay
        case move(String)
        /// Another device answered, and no other address did better. Dial nothing.
        case wait
    }

    enum Problem: Equatable {
        case invalid, keyMissing, limit, otherMac, saving
        case unreachable(String), mismatch(String)
    }

    /// The address in use, once it proved itself in this session.
    @Published private(set) var current: String?
    @Published private(set) var mac: PairedMac?
    @Published private(set) var suggestion: String?
    /// The address that a tap is checking right now.
    @Published private(set) var checking: String?
    @Published private(set) var problem: Problem?
    /// Why each address was not usable, from the last check of all of them.
    @Published private(set) var results: [String: RouteProbe.Outcome] = [:]
    /// All addresses are being asked, before a retry.
    @Published private(set) var choosing = false
    private var retrying: String?
    /// Set by a move until its picture is here.
    @Published private(set) var arriving: PairedMac.Route?

    /// Moves the live session, after the address proved itself.
    var move: (_ address: String) -> Void = { _ in }

    private let store: PairedMacs
    private let actions: Actions
    /// How long the address in use may take before a working one replaces it.
    private let patience: Duration
    private var lastProbe: ContinuousClock.Instant?

    init(store: PairedMacs, actions: Actions, patience: Duration = .seconds(2)) {
        self.store = store
        self.actions = actions
        self.patience = patience
    }

    /// The Mac may hold the last link for a while, and then says it is busy.
    var recentlyProbed: Bool { lastProbe.map { $0.duration(to: .now) < .seconds(30) } ?? false }

    private func key(at address: String) -> CompanionKey? {
        actions.pairings.load(CompanionKey.viewerAccount(address: address))
    }

    /// Call when B20 has verified the connection to this address.
    func verified(at address: String) {
        guard let address = CompanionKey.routeAddress(address), let key = key(at: address) else { return }
        current = address
        retrying = nil
        results = [:]
        problem = nil
        mac = store.mac(PairedMac.id(of: key.data)).map(withoutStaleRoutes)
        // The Mac's report can come before this session knows its approved addresses.
        if let suggestion, suggestion == address || mac?.route(suggestion) != nil { self.suggestion = nil }
        guard var mac else { return }
        if let index = mac.routes.firstIndex(where: { $0.address == address }) {
            mac.routes[index].verified = .now
            if let arriving, arriving.address == address { mac.routes[index].kind = arriving.kind }
        }
        update(mac)
        // A new lease at home. It proved itself, but only a tap approves it.
        if mac.route(address) == nil, mac.routes.count < PairedMac.maximumRoutes { suggestion = address }
    }

    /// Paired again with a new key, or forgotten from the list of hosts. A
    /// locked Keychain says neither.
    private func withoutStaleRoutes(_ mac: PairedMac) -> PairedMac {
        var mac = mac
        mac.routes.removeAll { route in
            let account = CompanionKey.viewerAccount(address: route.address)
            if let key = actions.pairings.load(account) { return PairedMac.id(of: key.data) != mac.id }
            return actions.presence(account) == .absent
        }
        return mac
    }

    private func update(_ value: PairedMac) {
        store.save(value)
        mac = store.mac(value.id)
    }

    /// The Mac's own report. It only fills in a button.
    func suggest(_ address: String) {
        guard let address = CompanionKey.routeAddress(address), address != current,
              mac?.route(address) == nil else { return }
        suggestion = address
    }

    /// The only way in: a tap, then a proof of the key this session uses. The
    /// address in use comes along, because it has just proved the same.
    func approve(_ input: String) async {
        guard !Task.isCancelled, checking == nil, let current else { return }
        problem = nil
        guard let address = CompanionKey.routeAddress(input) else { problem = .invalid; return }
        guard let key = key(at: current) else { problem = .keyMissing; return }
        let id = PairedMac.id(of: key.data)
        guard mac?.route(address) == nil else { return }
        let routes = store.mac(id)?.routes ?? []
        let needed = Set(routes.map(\.address)).union([address, current]).count
        guard needed <= PairedMac.maximumRoutes else { problem = .limit; return }
        let account = CompanionKey.viewerAccount(address: address)
        // It could be the only copy of another Mac's key.
        guard canAssociate(key, with: account) else { return }

        checking = address
        let probe = actions.probe
        async let ownKind = Self.kind(of: address == current ? nil : current, key: key, probe: probe)
        let outcome = await probe(address, key)
        let own = await ownKind
        checking = nil
        lastProbe = .now
        // The person may have left, or forgotten this Mac, in the meantime.
        guard !Task.isCancelled, self.current == current, self.key(at: current) == key else { return }
        switch outcome {
        case .unreachable: problem = .unreachable(address); return
        case .identityMismatch: problem = .mismatch(address); return
        case .proved(let kind):
            // Another session may have changed the destination, or filled the
            // last place, while this address was being checked.
            var mac = store.mac(id) ?? PairedMac(id: id, routes: [])
            guard Set(mac.routes.map(\.address)).union([address, current]).count <= PairedMac.maximumRoutes else {
                problem = .limit
                return
            }
            guard canAssociate(key, with: account, saveIfMissing: true) else { return }
            actions.requireIdentity(account)
            if mac.route(current) == nil, address != current {
                mac.routes.append(.init(address: current, kind: own, verified: .now))
            }
            mac.routes.removeAll { $0.address == address }
            mac.routes.append(.init(address: address, kind: kind, verified: .now))
            update(mac)
            if suggestion == address { suggestion = nil }
        }
    }

    /// A locked Keychain cannot tell us whether this is another Mac's only key.
    private func canAssociate(_ key: CompanionKey, with account: String, saveIfMissing: Bool = false) -> Bool {
        if let stored = actions.pairings.load(account) {
            guard stored == key else { problem = .otherMac; return false }
        } else if actions.presence(account) != .absent {
            problem = .keyMissing
            return false
        } else if saveIfMissing, !actions.pairings.save(key, account) {
            problem = .saving
            return false
        }
        return true
    }

    private static func kind(of address: String?, key: CompanionKey,
                             probe: @MainActor @Sendable (String, CompanionKey) async -> RouteProbe.Outcome)
        async -> PairedMac.Route.Kind {
        guard let address, case .proved(let kind) = await probe(address, key) else { return .other }
        return kind
    }

    func setAutomatic(_ enabled: Bool) {
        guard var mac else { return }
        mac.automatic = enabled
        update(mac)
    }

    /// The address in use stays, or a retry would go to one nobody approved.
    func canRemove(_ address: String) -> Bool { address != current && address != retrying }

    func remove(_ address: String) {
        guard var mac, canRemove(address), mac.route(address) != nil else { return }
        mac.routes.removeAll { $0.address == address }
        update(mac)
        results[address] = nil
        if case .mismatch(address)? = problem { problem = nil }
        // A listed address keeps its key, so another device there still can't
        // pass for this Mac. Elsewhere the key could never be found again.
        let account = CompanionKey.viewerAccount(address: address)
        if !actions.pairings.accounts().contains(account) { _ = actions.pairings.remove(account) }
    }

    /// The person picked another approved address.
    func use(_ address: String) async {
        guard !Task.isCancelled, checking == nil, let from = current, address != from, let mac, var route = mac.route(address),
              let key = key(at: address), PairedMac.id(of: key.data) == mac.id else { return }
        problem = nil
        checking = address
        let outcome = await actions.probe(address, key)
        checking = nil
        lastProbe = .now
        guard !Task.isCancelled, current == from, self.mac?.id == mac.id,
              store.mac(mac.id)?.route(address) != nil,
              self.key(at: from) == key, self.key(at: address) == key else { return }
        switch outcome {
        case .proved(let kind):
            route.kind = kind
            arriving = route
            move(address)
        case .unreachable: problem = .unreachable(address)
        case .identityMismatch: problem = .mismatch(address)
        }
    }

    /// The session lost the address in use. Failing to prove itself now is its
    /// second failure in a row, so another address may take over.
    func choose(after address: String?, attempt: Int) async -> Choice {
        guard let here = address.flatMap(CompanionKey.routeAddress) ?? current, let key = key(at: here),
              let mac = store.mac(PairedMac.id(of: key.data)).map(withoutStaleRoutes), mac.automatic else { return .stay }
        let others = mac.routes.filter { $0.address != here && self.key(at: $0.address) == key }
        guard !others.isEmpty else { return .stay }
        retrying = here
        if self.mac?.id != mac.id { self.mac = mac }

        enum Event: Sendable { case answer(String, RouteProbe.Outcome), impatient }
        let probe = actions.probe, patience = patience
        // The first tries usually find a Mac that is only restarting its stream.
        let trusted = attempt < 3
        choosing = true
        defer {
            choosing = false
            lastProbe = .now
        }
        return await withTaskGroup(of: Event.self) { group in
            defer { group.cancelAll() }
            for (index, address) in ([here] + others.map(\.address)).enumerated() {
                group.addTask {
                    // The Mac lets only a few handshakes in at once.
                    if index > 0 { try? await Task.sleep(for: .milliseconds(150 * index)) }
                    return .answer(address, await probe(address, key))
                }
            }
            group.addTask {
                try? await Task.sleep(for: patience)
                return .impatient
            }
            var answers: [String: RouteProbe.Outcome] = [:]
            var found: PairedMac.Route?
            var waiting = true
            for await event in group {
                guard !Task.isCancelled else { return .stay }
                // Re-read permissions after suspension. A valid reply cannot
                // restore an approval that the person has just withdrawn.
                guard retrying == here, let active = store.mac(mac.id), active.automatic,
                      self.key(at: here) == key else { return .wait }
                switch event {
                case .impatient: waiting = false
                case .answer(here, let outcome):
                    answers[here] = outcome
                    if case .proved = outcome, trusted { results = [:]; return .stay }
                    waiting = false
                case .answer(let address, let outcome):
                    answers[address] = outcome
                    if case .proved(let kind) = outcome, found == nil {
                        found = mac.route(address)
                        found?.kind = kind
                    }
                }
                if !waiting, let found {
                    guard active.route(found.address) != nil, self.key(at: found.address) == key else { return .wait }
                    arriving = found
                    results = [:]
                    return .move(found.address)
                }
            }
            results = answers
            return answers[here] == .identityMismatch ? .wait : .stay
        }
    }

    /// The moved session shows its picture. Returns the route once.
    func arrived() -> PairedMac.Route? {
        defer { arriving = nil }
        return arriving.flatMap { $0.address == current ? $0 : nil }
    }

    func forget() {
        if let mac { store.remove(mac.id) }
        end()
    }

    func end() {
        current = nil
        retrying = nil
        mac = nil
        suggestion = nil
        problem = nil
        results = [:]
        arriving = nil
    }
}

#if os(iOS) || COMPANION_SESSION_TEST
extension ViewerRoutes {
    /// Call after the other hooks are in place. This one adds to two of them.
    func connect(to session: StreamSession, companion: ViewerCompanion, port: UInt16) {
        func endpoint(_ address: String) -> NWEndpoint {
            .hostPort(host: .init(address), port: .init(integerLiteral: port))
        }
        session.routeForRetry = { [weak self] dialed, attempt in
            guard let self else { return dialed }
            // A Bonjour name says nothing. The last verified address does.
            var address: String?
            if case .hostPort(let host, _) = dialed { address = "\(host)" }
            switch await self.choose(after: address, attempt: attempt) {
            case .stay: return dialed
            case .move(let next): return endpoint(next)
            case .wait: return nil
            }
        }
        move = { [weak session] in session?.move(to: endpoint($0)) }
        let others = companion.keepsRetrying, forgotten = companion.onForget
        companion.keepsRetrying = { [weak self] in others() || self?.recentlyProbed == true }
        companion.onForget = { [weak self] in
            forgotten?()
            self?.forget()
        }
    }
}
#endif
