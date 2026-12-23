import Combine
import Foundation

/// One attached viewer, a fake Mac and a clock that only moves when told to.
@MainActor
private final class Bench {
    let system = FakePowerSystem()
    let paired = CurrentValueSubject<Bool, Never>(true)
    let suite = "fastport-power-\(UUID().uuidString)"
    lazy var defaults = UserDefaults(suiteName: suite)!
    var clock = ContinuousClock.now
    var owner = true
    var prompts = 0
    /// Runs while the owner's prompt is open.
    var duringPrompt: () -> Void = {}
    var log: [String] = []
    var replies: [PowerWire.Reply] = []
    private(set) lazy var sut = make()

    func make() -> HostPowerActions {
        var limits = PowerRunner.Limits()
        limits.fallingAsleep = .milliseconds(200)
        limits.beforeSleep = .milliseconds(60)
        limits.look = .milliseconds(10)
        let runner = PowerRunner(system: system, limits: limits) { [unowned self] in clock }
        runner.beforeSleep = { [unowned self] in log.append("media off, \(system.sleeps) sleeps") }
        runner.beforeLock = { [unowned self] in log.append("covers off, \(system.locks) locks") }
        let actions = HostPowerActions(runner: runner, defaults: defaults) { [unowned self] _ in
            prompts += 1
            duringPrompt()
            return owner
        }
        actions.follow(pairing: paired)
        return actions
    }

    func allow(_ actions: PowerAction...) async {
        for action in actions { await sut.allow(action) }
        sut.attached { [unowned self] in replies.append($0) }
    }

    func send(_ request: PowerWire.Request) { sut.receive(try! JSONEncoder().encode(request)) }

    var state: PowerWire.State? {
        if case .state(_, let state)? = replies.last { return state }
        return nil
    }

    var allowed: [String]? {
        replies.reversed().lazy.compactMap { if case .allowed(let names) = $0 { names } else { nil } }.first
    }

    /// Nil when the Mac refused.
    func ticket(_ action: PowerAction, _ id: UUID = UUID()) -> (UUID, UUID)? {
        send(.ask(id: id, action: action))
        guard case .ticket(id, let ticket)? = replies.last else { return nil }
        return (id, ticket)
    }

    func run(_ ticket: (UUID, UUID)) { send(.run(id: ticket.0, ticket: ticket.1)) }

    func settle() async { try? await Task.sleep(for: .milliseconds(400)) }

    func close() { UserDefaults.standard.removePersistentDomain(forName: suite) }
}

@main @MainActor
struct HostPowerActionsTests {
    private static func bench(_ actions: PowerAction..., body: (Bench) async -> Void) async {
        let bench = Bench()
        for action in actions { await bench.allow(action) }
        if actions.isEmpty { await bench.allow() }
        await body(bench)
        bench.close()
    }

    static func consent() async {
        await bench { mac in
            precondition(mac.sut.consents.isEmpty && mac.allowed == [], "on by default")
            for action in PowerAction.allCases {
                precondition(mac.ticket(action) == nil && mac.state == .refused, "\(action) without consent")
                // Not even with an invented ticket.
                mac.run((UUID(), UUID()))
                precondition(mac.state == .expired)
            }
            await mac.settle()
            precondition(mac.system.calls == 0 && mac.log.isEmpty)

            // The owner has to confirm, separately for each.
            mac.owner = false
            await mac.sut.allow(.lock)
            precondition(mac.sut.consents.isEmpty && mac.sut.notice != nil && mac.prompts == 1)
            mac.owner = true
            await mac.sut.allow(.lock)
            precondition(mac.sut.consents == [.lock] && mac.sut.notice == nil && mac.allowed == ["lock"])
            precondition(mac.ticket(.sleep) == nil && mac.state == .refused, "lock's consent allowed sleep")
            await mac.sut.allow(.lock)
            precondition(mac.prompts == 2, "asked for what is already on")
            await mac.sut.allow(.sleep)
            precondition(mac.allowed == ["lock", "sleep"] && mac.make().consents == [.lock, .sleep], "not saved")
            mac.sut.withdraw(.lock)
            precondition(mac.allowed == ["sleep"] && mac.prompts == 3 && mac.make().consents == [.sleep])
        }
        // Turned off between the ticket and the request.
        await bench(.lock, .sleep) { mac in
            let lock = mac.ticket(.lock)!
            mac.sut.withdraw(.lock)
            mac.run(lock)
            precondition(mac.state == .refused && mac.system.calls == 0)
            let sleep = mac.ticket(.sleep)!
            mac.run(sleep)
            precondition(mac.state == .requested)
            mac.sut.withdraw(.sleep)
            await mac.settle()
            precondition(mac.state == .refused && mac.system.calls == 0, "slept after consent was withdrawn")
        }
    }

    static func pairing() async {
        await bench(.lock, .sleep) { mac in
            let ticket = mac.ticket(.lock)!
            mac.paired.send(false)
            precondition(mac.sut.consents.isEmpty && !mac.sut.paired)
            precondition(PowerAction.allCases.allSatisfy { !mac.defaults.bool(forKey: HostPowerActions.key($0)) })
            mac.run(ticket)
            await mac.sut.allow(.lock)
            precondition(mac.sut.consents.isEmpty && mac.prompts == 2, "allowed without a pairing")
            // The next pairing starts with both off.
            mac.paired.send(true)
            precondition(mac.sut.consents.isEmpty && mac.make().consents.isEmpty && mac.system.calls == 0)

            // Revoked, even paired again, while the password prompt was open.
            mac.duringPrompt = { mac.paired.send(false); mac.paired.send(true) }
            await mac.sut.allow(.lock)
            precondition(mac.prompts == 3 && mac.sut.consents.isEmpty, "an old prompt counted for a new pairing")
        }
        // Consents left on disk by a host that had no pairing at launch.
        let mac = Bench()
        mac.defaults.set(true, forKey: HostPowerActions.key(.sleep))
        mac.paired.send(false)
        precondition(mac.sut.consents.isEmpty && !mac.defaults.bool(forKey: HostPowerActions.key(.sleep)))
        mac.close()
    }

    static func requests() async {
        await bench(.lock, .sleep) { mac in
            // Too old by this Mac's clock, whatever the viewer thinks.
            var ticket = mac.ticket(.lock)!
            mac.clock += .seconds(5)
            mac.run(ticket)
            precondition(mac.state == .expired && mac.system.calls == 0, "stale")
            // Another request's ticket, and one that a newer question replaced.
            ticket = mac.ticket(.lock)!
            mac.run((UUID(), ticket.1))
            precondition(mac.state == .expired && mac.system.calls == 0, "borrowed ticket")
            let newer = mac.ticket(.lock)!
            mac.run(ticket)
            precondition(mac.state == .expired && mac.system.calls == 0, "replaced ticket")
            precondition(mac.log.isEmpty, "a refused request removed the covers")

            mac.run(newer)
            precondition(mac.state == .requested && mac.system.locks == 1, "one call for a valid request")
            mac.run(newer)
            precondition(mac.state == .expired && mac.system.locks == 1, "replayed")
            precondition(mac.log == ["covers off, 0 locks"], "restore once, before pressing the shortcut")
            await mac.settle()

            // Ten seconds between requests of either kind, also over a new link.
            mac.clock += .seconds(9)
            precondition(mac.ticket(.sleep) == nil && mac.state == .tooSoon)
            mac.sut.detached()
            mac.sut.attached { mac.replies.append($0) }
            precondition(mac.ticket(.lock) == nil && mac.state == .tooSoon && mac.system.calls == 1, "pace")
            mac.clock += .seconds(1)
            ticket = mac.ticket(.lock)!
            // The link ended before the request came.
            mac.sut.detached()
            mac.run(ticket)
            mac.sut.attached { mac.replies.append($0) }
            mac.run(ticket)
            precondition(mac.state == .expired && mac.system.calls == 1, "ticket outlived its link")
            mac.sut.receive(Data("junk".utf8))
            mac.sut.receive(Data(#"{"ask":{"id":"00000000-0000-0000-0000-000000000000","action":"restart"}}"#.utf8))
            precondition(mac.system.calls == 1)
        }
    }

    static func locking() async {
        await bench(.lock) { mac in
            // "Requested" is the last word, however long the viewer waits.
            mac.run(mac.ticket(.lock)!)
            let answers = mac.replies.count
            precondition(mac.state == .requested && mac.system.locks == 1)
            await mac.settle()
            precondition(mac.replies.count == answers && mac.system.locks == 1, "more than a request, or a retry")
            // A second lock learns nothing from the first one.
            mac.clock += .seconds(10)
            mac.run(mac.ticket(.lock)!)
            precondition(mac.state == .requested && mac.system.locks == 2)
            // The shortcut couldn't be pressed.
            mac.clock += .seconds(10)
            mac.system.accepts = false
            mac.run(mac.ticket(.lock)!)
            await mac.settle()
            precondition(mac.state == .failed && mac.system.locks == 3)
        }
        // The first builds could answer "confirmed". No viewer reads that as a lock.
        let claim = #"{"state":{"id":"00000000-0000-0000-0000-000000000000","state":"confirmed"}}"#
        for (text, known) in [(claim, false), (claim.replacingOccurrences(of: "confirmed", with: "requested"), true)] {
            precondition(((try? JSONDecoder().decode(PowerWire.Reply.self, from: Data(text.utf8))) != nil) == known, text)
        }
        // Without Accessibility lock isn't offered, and a request is refused.
        await bench(.lock, .sleep) { mac in
            let ticket = mac.ticket(.lock)!
            mac.system.canLock = false
            mac.send(.list)
            precondition(mac.allowed == ["sleep"])
            mac.run(ticket)
            precondition(mac.state == .refused && mac.ticket(.lock) == nil && mac.system.calls == 0)
        }
    }

    static func sleeping() async {
        await bench(.sleep) { mac in
            mac.run(mac.ticket(.sleep)!)
            // Told first, everything off first, asleep last.
            precondition(mac.state == .requested && mac.log == ["media off, 0 sleeps"] && mac.system.sleeps == 0)
            await mac.settle()
            precondition(mac.state == .requested && mac.system.sleeps == 1)
        }
        for refusesAtOnce in [true, false] {
            await bench(.sleep) { mac in
                mac.system.accepts = !refusesAtOnce
                mac.system.obeys = false
                mac.run(mac.ticket(.sleep)!)
                await mac.settle()
                precondition(mac.state == .failed && mac.system.sleeps == 1, "stayed awake, or a retry")
            }
        }
        // View only goes on while a ticket is out, and just before the Mac sleeps.
        await bench(.lock, .sleep) { mac in
            let ticket = mac.ticket(.lock)!
            mac.sut.controlBlocked()
            mac.run(ticket)
            precondition(mac.state == .expired && mac.system.calls == 0, "a ticket outlived View only")
            mac.run(mac.ticket(.sleep)!)
            precondition(mac.state == .requested)
            mac.sut.controlBlocked()
            await mac.settle()
            precondition(mac.state == .refused && mac.system.calls == 0, "slept in View only")
        }
    }

    static func main() async {
        await consent()
        await pairing()
        await requests()
        await locking()
        await sleeping()
        print("Consent, pairing, stale, repeated and rapid requests, lock never confirmed and sleep refusal passed")
    }
}
