import Foundation

@main
private enum HostIdentityTests {
    static let ours = String(repeating: "a", count: 64)
    static let theirs = String(repeating: "b", count: 64)

    static func connected(required: Bool = true, _ fingerprint: String? = ours) -> HostIdentity {
        var identity = HostIdentity()
        identity.dial(retrying: false)
        identity.connect(required: required, fingerprint: fingerprint)
        return identity
    }

    @MainActor static func main() {
        transitions()
        viewOnly()
        remembered()
        print("Host identity passed (transitions, view only, remembered addresses)")
    }

    static func transitions() {
        // An address without a pairing keeps working and never claims more.
        let ordinary = connected(required: false)
        precondition(ordinary.phase == .unpaired && ordinary.allowsInput && ordinary.showsPicture)

        // Every phase but verified is closed for a paired address.
        let verdicts: [(HostIdentity.Verdict, HostIdentity.Phase)] = [
            (.checking, .checking), (.verified, .verified), (.mismatch, .mismatch),
            (.unreachable(.link), .unreachable(.link)), (.unreachable(.busy), .unreachable(.busy)),
            (.unreachable(.pairingMissing), .unreachable(.pairingMissing)),
        ]
        for (verdict, phase) in verdicts {
            var identity = connected()
            precondition(identity.phase == .checking && !identity.allowsInput && !identity.showsPicture)
            identity.apply(verdict, for: theirs)
            precondition(identity.phase == .checking, "took an answer about another certificate")
            identity.apply(verdict, for: ours)
            precondition(identity.phase == phase)
            precondition(identity.allowsInput == (phase == .verified) && identity.showsPicture == (phase == .verified))
        }
        precondition(connected(nil).phase == .unreachable(.certificate))

        // Final for this connection, and only for this one.
        for final in [HostIdentity.Verdict.verified, .mismatch] {
            var identity = connected()
            identity.apply(final, for: ours)
            let decided = identity
            for (verdict, _) in verdicts { identity.apply(verdict, for: ours) }
            precondition(identity == decided, "\(final) was overturned")
            identity.disconnect()
            precondition(identity.phase == (final == .mismatch ? .mismatch : .unpaired) && identity.fingerprint == nil)
            identity.dial(retrying: true)
            identity.connect(required: true, fingerprint: ours)
            precondition(identity.phase == .checking, "a reconnect skipped the check")
        }

        // A late success still counts after the link looked unreachable.
        var late = connected()
        late.apply(.unreachable(.link), for: ours)
        late.apply(.verified, for: ours)
        precondition(late.phase == .verified)
        late = connected()
        late.apply(.unreachable(.link), for: ours)
        late.forget()
        precondition(late.phase == .unpaired && late.allowsInput)
        late = connected()
        late.apply(.mismatch, for: ours)
        late.forget()
        precondition(late.phase == .mismatch && !late.allowsInput)
    }

    static func viewOnly() {
        var identity = connected()
        identity.viewWithoutVerifying()
        precondition(!identity.showsPicture, "skipped a check that was still running")
        identity.apply(.unreachable(.link), for: ours)
        identity.viewWithoutVerifying()
        precondition(identity.showsPicture && !identity.allowsInput)
        // A silent reconnect asks again, then respects the choice. Input stays off.
        identity.disconnect()
        identity.dial(retrying: true)
        identity.connect(required: true, fingerprint: theirs)
        precondition(!identity.showsPicture && !identity.allowsInput)
        identity.apply(.unreachable(.link), for: theirs)
        precondition(identity.showsPicture && !identity.allowsInput)
        // Asking again covers the picture. A new session forgets the choice.
        var again = identity
        again.apply(.checking, for: theirs)
        precondition(!again.viewOnly && !again.showsPicture)
        identity.disconnect()
        identity.dial(retrying: false)
        precondition(!identity.viewOnly)
        identity.connect(required: true, fingerprint: ours)
        identity.apply(.mismatch, for: ours)
        identity.viewWithoutVerifying()
        precondition(!identity.showsPicture, "showed a Mac known to be the wrong one")
    }

    @MainActor static func remembered() {
        var stored: [String] = ["viewer.10.0.0.9"]
        var writes = 0
        func open() -> VerifiedHosts { VerifiedHosts(load: { stored }, save: { stored = $0; writes += 1 }) }
        let hosts = open()
        precondition(hosts.contains("viewer.10.0.0.9") && !hosts.contains("viewer.10.0.0.1"))
        hosts.insert("viewer.10.0.0.1")
        hosts.insert("viewer.10.0.0.1")
        precondition(writes == 1 && open().contains("viewer.10.0.0.1"))
        hosts.remove("viewer.10.0.0.9")
        hosts.remove("viewer.10.0.0.9")
        precondition(writes == 2 && stored == ["viewer.10.0.0.1"])
    }
}
