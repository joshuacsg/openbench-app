import Foundation

/// The production store and coordinator, over a dictionary instead of the
/// Keychain and a scripted answer instead of the network.
@main
@MainActor
private enum PairedMacsTests {
    static let home = "192.168.1.20", tailnet = "100.90.1.4", office = "10.4.0.7", cabin = "10.9.0.7"

    static func main() async throws {
        try storage()
        await approval()
        await identity()
        await spelling()
        await suggesting()
        await removal()
        await choosing()
        await changesDuringProbe()
        await cancelling()
        await moving()
        print("Paired Macs checks passed")
    }

    // MARK: Storage

    static func storage() throws {
        let defaults = emptyDefaults(), id = PairedMac.id(of: key(1).data)
        for damaged in [Data("no".utf8), Data("{}".utf8), Data(#"[{"id":"x","routes":[],"automatic":true}]"#.utf8)] {
            defaults.set(damaged, forKey: "pairedMacs.v1")
            precondition(PairedMacs(defaults: defaults).macs.isEmpty, "read damaged data")
        }
        defaults.set("text", forKey: "pairedMacs.v1")
        precondition(PairedMacs(defaults: defaults).macs.isEmpty)

        func route(_ address: String) -> PairedMac.Route { .init(address: address, kind: .vpn, verified: .now) }
        let store = PairedMacs(defaults: defaults)
        store.save(PairedMac(id: id, routes: [route(home)]))
        precondition(store.macs.isEmpty, "one address is nothing to choose from")
        var mac = PairedMac(id: id, routes: [route(home), route(tailnet)])
        mac.automatic = false
        store.save(mac)
        precondition(PairedMacs(defaults: defaults).mac(id) == mac, "lost on relaunch")
        precondition(!String(decoding: defaults.data(forKey: "pairedMacs.v1")!, as: UTF8.self)
            .contains(key(1).data.base64EncodedString()), "a key reached the defaults")
        let twice = [PairedMac(id: id, routes: [route(home), route(home)])]
        defaults.set(try JSONEncoder().encode(twice), forKey: "pairedMacs.v1")
        precondition(PairedMacs(defaults: defaults).macs.isEmpty)

        precondition(PairedMac.id(of: key(1).data) == id && PairedMac.id(of: key(2).data) != id && id.count == 64)
        print("Passed storage: damaged data, one address, relaunch, no key")
    }

    // MARK: Approval

    static func approval() async {
        let world = World()
        world.keys[home] = key(1)
        let routes = world.routes()
        await routes.approve(tailnet)
        precondition(world.probed.isEmpty, "asked before this session was verified")

        routes.verified(at: home)
        routes.suggest(tailnet)
        precondition(routes.suggestion == tailnet && routes.mac == nil && world.probed.isEmpty, "a report approved an address")
        for bad in ["", "example.com", "127.0.0.1", "300.1.1.1", "FP1|x"] {
            await routes.approve(bad)
            precondition(routes.problem == .invalid && world.probed.isEmpty, bad)
        }

        world.answers = [home: .proved(.local)]
        await routes.approve(tailnet)
        precondition(routes.problem == .unreachable(tailnet) && routes.mac == nil && world.keys[tailnet] == nil)
        world.answers[tailnet] = .identityMismatch
        await routes.approve(tailnet)
        precondition(routes.problem == .mismatch(tailnet) && routes.mac == nil && world.keys[tailnet] == nil && world.required.isEmpty)

        world.answers[tailnet] = .proved(.vpn)
        world.savesKeys = false
        await routes.approve(tailnet)
        precondition(routes.problem == .saving && routes.mac == nil)
        world.savesKeys = true
        await routes.approve(" \(tailnet) ")
        precondition(routes.mac?.routes.map(\.address) == [home, tailnet] && routes.mac?.routes.map(\.kind) == [.local, .vpn])
        precondition(routes.mac?.automatic == true && routes.suggestion == nil && routes.problem == nil)
        precondition(world.keys[tailnet] == key(1) && world.required == [CompanionKey.viewerAccount(address: tailnet)])

        // The key is another Mac's only copy.
        world.keys[office] = key(2)
        world.probed = []
        await routes.approve(office)
        precondition(routes.problem == .otherMac && world.keys[office] == key(2) && world.probed.isEmpty)

        world.keys[office] = nil
        world.answers = [home: .proved(.local), office: .proved(.other), cabin: .proved(.other), "10.0.0.9": .proved(.other)]
        await routes.approve(office)
        await routes.approve(cabin)
        await routes.approve("10.0.0.9")
        precondition(routes.problem == .limit && routes.mac?.routes.count == 4)

        // Forgotten while the question was out: the answer changes nothing.
        let late = World()
        late.keys[home] = key(1)
        late.answers = [home: .proved(.local), tailnet: .proved(.vpn)]
        late.onProbe = { late.keys[home] = nil }
        let leaving = late.routes()
        leaving.verified(at: home)
        await leaving.approve(tailnet)
        precondition(leaving.mac == nil && late.keys[tailnet] == nil, "approved for a forgotten Mac")
        print("Passed approval: a tap and a proof, nothing saved without both, four at most")
    }

    // MARK: Which Mac

    static func identity() async {
        // Two Macs that share a name and a home network stay apart.
        let world = World()
        await world.approve([home, tailnet], key: key(1))
        await world.approve([office, cabin], key: key(2))
        precondition(world.store.macs.count == 2 && Set(world.store.macs.map(\.id)).count == 2)

        // A new pairing at one address. The old approvals don't follow it.
        world.keys[home] = key(3)
        let again = world.routes()
        again.verified(at: home)
        precondition(again.mac == nil, "approvals moved to the new key")
        world.answers = [tailnet: .proved(.vpn)]
        world.probed = []
        let choice = await again.choose(after: home, attempt: 1)
        precondition(choice == .stay && world.probed.isEmpty, "tried an address of the old pairing")
        let old = world.routes()
        old.verified(at: tailnet)
        precondition(old.mac == nil && world.store.mac(PairedMac.id(of: key(1).data)) == nil, "kept a replaced address")

        // A locked Keychain is not a missing key.
        let locked = World()
        await locked.approve([home, tailnet], key: key(1))
        locked.hidden = [tailnet]
        let waiting = locked.routes()
        waiting.verified(at: home)
        precondition(waiting.mac?.routes.count == 2, "a locked key removed its address")
        locked.probed = []
        let whileLocked = await waiting.choose(after: home, attempt: 1)
        precondition(whileLocked == .stay && locked.probed.isEmpty)

        // A new address of the same Mac proved itself, and still needs a tap.
        locked.hidden = []
        locked.keys[office] = key(1)
        waiting.verified(at: office)
        precondition(waiting.suggestion == office && waiting.mac?.routes.count == 2, "approved without a tap")
        print("Passed identity: the key alone decides which Mac an address belongs to")
    }

    /// Network adds the interface to the address of a connection that it
    /// resolved itself, and leaves it out when a person typed the address.
    static func spelling() async {
        let zoned = home + "%lo0"
        let world = World()
        world.keys[home] = key(1)
        world.answers = [home: .proved(.local), tailnet: .proved(.vpn)]
        let found = world.routes()
        found.verified(at: zoned)
        await found.approve(tailnet)
        precondition(found.mac?.routes.map(\.address) == [home, tailnet], "saved the interface")

        let typed = world.routes()
        for address in [home, zoned] {
            typed.verified(at: address)
            typed.suggest(address)
            precondition(typed.current == home && typed.suggestion == nil && typed.mac?.routes.count == 2, "one address became two")
        }
        typed.remove(home)
        precondition(!typed.canRemove(home) && typed.mac?.routes.count == 2 && world.keys[home] == key(1), "removed the address in use")
        await typed.approve(tailnet + "%lo0")
        precondition(typed.mac?.routes.count == 2)
        world.answers[tailnet] = .unreachable
        for address in [home, zoned] {
            world.probed = []
            let choice = await typed.choose(after: address, attempt: 3)
            precondition(choice == .stay && world.probed.sorted() == [tailnet, home], "moved to the address in use")
        }

        // These mean nothing without their interface.
        let link = World()
        link.keys["fe80::1%lo0"] = key(1)
        let local = link.routes()
        local.verified(at: "fe80::1%lo0")
        precondition(local.current == "fe80::1%lo0", "lost the interface of a link-local address")
        print("Passed spelling: one address is one route, with or without its interface")
    }

    /// The Mac's report comes with the verification, before this session knows which Mac it is.
    static func suggesting() async {
        let world = World()
        await world.approve([home, tailnet], key: key(1))
        let routes = world.routes()
        routes.suggest(tailnet)
        routes.verified(at: home)
        precondition(routes.mac?.routes.count == 2 && routes.suggestion == nil, "suggested an approved address")

        let new = world.routes()
        new.suggest(office)
        new.verified(at: home)
        precondition(new.suggestion == office, "lost a new address")
        world.answers[office] = .proved(.other)
        await new.approve(office)
        precondition(new.suggestion == nil && new.mac?.routes.count == 3)
        print("Passed suggesting: only an address that is not approved yet")
    }

    static func removal() async {
        let world = World()
        await world.approve([home, tailnet, office], key: key(1))
        world.listed = [home, tailnet]
        let routes = world.routes()
        routes.verified(at: home)
        routes.remove(home)
        precondition(routes.mac?.routes.count == 3, "removed the address in use")
        routes.remove(tailnet)
        precondition(world.keys[tailnet] == key(1), "a listed address lost the key that protects it")
        routes.remove(office)
        precondition(routes.mac == nil && world.keys[office] == nil && world.keys[home] == key(1), "left a key nobody can find")

        await world.approve([home, tailnet], key: key(1))
        let leaving = world.routes()
        leaving.verified(at: home)
        leaving.forget()
        precondition(world.store.macs.isEmpty && leaving.mac == nil && leaving.current == nil)
        print("Passed removal and forgetting")
    }

    // MARK: After a failure

    static func choosing() async {
        let world = World()
        await world.approve([home, tailnet], key: key(1))
        world.keys[office] = key(1) // The same Mac, never approved.
        world.answers[office] = .proved(.other)
        let routes = world.routes()
        func choose(_ attempt: Int = 1, home first: RouteProbe.Outcome, tailnet second: RouteProbe.Outcome) async -> ViewerRoutes.Choice {
            world.probed = []
            world.answers[home] = first
            world.answers[tailnet] = second
            return await routes.choose(after: home, attempt: attempt)
        }

        var choice = await choose(home: .unreachable, tailnet: .proved(.vpn))
        precondition(choice == .move(tailnet) && routes.arriving?.address == tailnet && routes.results.isEmpty)
        precondition(!world.probed.contains(office), "asked an address nobody approved")
        for _ in 0..<20 {
            choice = await choose(home: .identityMismatch, tailnet: .proved(.vpn))
            precondition(choice == .move(tailnet), "stayed with another Mac")
            choice = await choose(home: .identityMismatch, tailnet: .unreachable)
            precondition(choice == .wait, "would dial another Mac")
        }
        precondition(routes.results == [home: .identityMismatch, tailnet: .unreachable] && !routes.canRemove(home))
        choice = await choose(home: .unreachable, tailnet: .identityMismatch)
        precondition(choice == .stay && routes.results == [home: .unreachable, tailnet: .identityMismatch], "lost a reason")

        // A Mac that only restarts its stream is still there.
        choice = await choose(home: .proved(.local), tailnet: .proved(.vpn))
        precondition(choice == .stay)
        world.slow = [home]
        choice = await choose(home: .proved(.local), tailnet: .proved(.vpn))
        precondition(choice == .stay, "gave up on a slow address too early")
        world.slow = []
        // It answers, but three pictures in a row did not come.
        choice = await choose(3, home: .proved(.local), tailnet: .proved(.vpn))
        precondition(choice == .move(tailnet))
        choice = await choose(3, home: .proved(.local), tailnet: .unreachable)
        precondition(choice == .stay)

        routes.verified(at: home)
        routes.setAutomatic(false)
        choice = await choose(home: .unreachable, tailnet: .proved(.vpn))
        precondition(choice == .stay && world.probed.isEmpty, "switched although it is off")
        precondition(PairedMacs(defaults: world.defaults).macs.first?.automatic == false)

        // Nothing is known about a Mac without a key here.
        choice = await routes.choose(after: "10.0.0.99", attempt: 1)
        precondition(choice == .stay && world.probed.isEmpty)
        print("Passed choosing: proven and approved only, own reasons, patience with a restart, off switch")
    }

    /// A valid answer is for the pairing and permissions in effect when the
    /// question was asked. They may change while the network is answering.
    static func changesDuringProbe() async {
        var failures = [String]()
        for scenario in ["switch off", "remove", "forget", "close", "new destination key", "new source key"] {
            let world = World()
            await world.approve([home, tailnet], key: key(1))
            let routes = world.routes()
            routes.verified(at: home)
            world.answers = [home: .unreachable, tailnet: .proved(.vpn)]
            world.onProbe = {
                world.onProbe = {}
                switch scenario {
                case "switch off": routes.setAutomatic(false)
                case "remove": routes.remove(tailnet)
                case "forget": routes.forget()
                case "close": routes.end()
                case "new destination key": world.keys[tailnet] = key(2)
                default: world.keys[home] = key(2)
                }
            }
            let choice = await routes.choose(after: home, attempt: 1)
            if choice == .move(tailnet) || routes.arriving != nil { failures.append(scenario) }
        }

        let world = World()
        await world.approve([home, tailnet], key: key(1))
        let routes = world.routes()
        routes.verified(at: home)
        var moves = [String]()
        routes.move = { moves.append($0) }
        world.onProbe = { world.keys[tailnet] = key(2) }
        await routes.use(tailnet)
        if !moves.isEmpty || routes.arriving != nil { failures.append("manual move after re-pairing") }

        let approving = World()
        approving.keys[home] = key(1)
        approving.answers = [home: .proved(.local), office: .proved(.vpn)]
        let add = approving.routes()
        add.verified(at: home)
        approving.onProbe = { approving.keys[office] = key(2) }
        await add.approve(office)
        if add.mac?.route(office) != nil || approving.keys[office] != key(2) || !approving.required.isEmpty {
            failures.append("approved after re-pairing")
        }
        let locked = World()
        locked.keys = [home: key(1), office: key(2)]
        locked.answers = [home: .proved(.local), office: .proved(.vpn)]
        locked.hidden = [office]
        let hidden = locked.routes()
        hidden.verified(at: home)
        await hidden.approve(office)
        if hidden.problem != .keyMissing || !locked.probed.isEmpty || locked.keys[office] != key(2) {
            failures.append("overwrote an unreadable key")
        }
        let cancelled = World()
        cancelled.keys = [home: key(1)]
        cancelled.answers = [home: .proved(.local), office: .proved(.vpn)]
        let leaving = cancelled.routes()
        leaving.verified(at: home)
        let approval = Task { await leaving.approve(office) }
        cancelled.onProbe = { approval.cancel() }
        await approval.value
        if cancelled.probed.isEmpty || leaving.mac != nil || cancelled.keys[office] != nil || leaving.checking != nil {
            failures.append("approved after dismissing Networks")
        }
        precondition(failures.isEmpty, "stale route decisions: \(failures)")
        print("Passed in-flight changes to automatic switching, route approvals and pairing keys")
    }

    static func cancelling() async {
        let world = World()
        await world.approve([home, tailnet], key: key(1))
        world.answers = [home: .unreachable, tailnet: .proved(.vpn)]
        world.slow = [home, tailnet]
        let routes = world.routes()
        let task = Task { await routes.choose(after: home, attempt: 1) }
        try? await Task.sleep(for: .milliseconds(50))
        precondition(routes.choosing)
        task.cancel()
        let choice = await task.value
        precondition(choice == .stay && routes.arriving == nil && !routes.choosing, "a cancelled retry still moved")
        print("Passed cancelling")
    }

    static func moving() async {
        let world = World()
        await world.approve([home, tailnet], key: key(1))
        let routes = world.routes()
        var moves: [String] = []
        routes.move = { moves.append($0) }
        routes.verified(at: home)
        world.answers = [tailnet: .unreachable]
        await routes.use(tailnet)
        precondition(moves.isEmpty && routes.problem == .unreachable(tailnet))
        world.answers = [tailnet: .identityMismatch]
        await routes.use(tailnet)
        await routes.use(office)
        precondition(moves.isEmpty && routes.problem == .mismatch(tailnet), "moved without a proof or an approval")
        world.answers = [tailnet: .proved(.vpn)]
        await routes.use(tailnet)
        precondition(moves == [tailnet] && routes.arrived() == nil, "announced before it was verified")
        await routes.use(tailnet)
        routes.verified(at: tailnet)
        precondition(routes.arrived()?.kind == .vpn && routes.arrived() == nil, "announced once")
        print("Passed the person's own choice of address")
    }

    static func key(_ byte: UInt8) -> CompanionKey { CompanionKey(Data(repeating: byte, count: 32))! }

    static func emptyDefaults() -> UserDefaults {
        let name = "fastport.routes.\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}

/// Keys by address, and what each address would answer.
@MainActor
private final class World {
    var keys: [String: CompanionKey] = [:]
    var hidden: Set<String> = []
    var listed: Set<String> = []
    var answers: [String: RouteProbe.Outcome] = [:]
    var slow: Set<String> = []
    var savesKeys = true
    var onProbe: () -> Void = {}
    var probed: [String] = []
    var required: [String] = []
    let defaults = PairedMacsTests.emptyDefaults()
    lazy var store = PairedMacs(defaults: defaults)

    private func address(_ account: String) -> String? {
        (Array(keys.keys) + Array(answers.keys)).first { CompanionKey.viewerAccount(address: $0) == account }
    }

    func routes() -> ViewerRoutes {
        let pairings = ViewerPairings(
            accounts: { [self] in (listed + store.addresses).map { CompanionKey.viewerAccount(address: $0) } },
            load: { [self] in address($0).flatMap { hidden.contains($0) ? nil : keys[$0] } },
            save: { [self] key, account in
                guard savesKeys, let address = address(account) else { return false }
                keys[address] = key
                return true
            },
            remove: { [self] in address($0).map { keys[$0] = nil } != nil })
        return ViewerRoutes(store: store, actions: .init(
            pairings: pairings,
            presence: { [self] in
                guard let address = address($0) else { return .absent }
                return hidden.contains(address) ? .unavailable : keys[address] == nil ? .absent : .present
            },
            requireIdentity: { [self] in required.append($0) },
            probe: { [self] address, _ in
                probed.append(address)
                onProbe()
                if slow.contains(address) { try? await Task.sleep(for: .milliseconds(400)) }
                return Task.isCancelled ? .unreachable : answers[address] ?? .unreachable
            }), patience: .milliseconds(700))
    }

    func approve(_ addresses: [String], key: CompanionKey) async {
        keys[addresses[0]] = key
        for address in addresses { answers[address] = .proved(.local) }
        let routes = routes()
        routes.verified(at: addresses[0])
        for address in addresses.dropFirst() { await routes.approve(address) }
        precondition(routes.mac?.routes.count == addresses.count)
    }
}
