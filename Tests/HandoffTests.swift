// Run with Scripts/test-handoff.sh. Appended to temporary copies of the
// production host and viewer companions and to the fakes of the companion
// session test. Every packet crosses a real TLS link on loopback.
private extension HostCompanion {
    var boundPort: NWEndpoint.Port? {
        guard let port = listener?.port, port != .any else { return nil }
        return port
    }
    var peer: CompanionLink? { link }
    var source: MacAudioSource { audio }
    var sink: MicrophoneOutput { output }
    var idle: Bool { link == nil && pending.isEmpty && !connected }
}

private extension ViewerCompanion {
    var device: ViewerAudio { audio }
    var channel: CompanionLink? { link }
}

private struct Failure: Error, CustomStringConvertible { let description: String }

private final class VolatileDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}

/// One iPhone or iPad: both production objects, its own key, fake audio.
@MainActor
private final class Device {
    let name: String
    let identity: DeviceIdentity
    let companion = ViewerCompanion()
    let handoff: ViewerHandoff
    var opened: [HandoffView] = []
    /// What this device holds down. Renewed the way the app does it.
    var holding = InputLease()
    private let lease = InputLeaseSender()

    /// Pass an identity for the same device with a viewer that was opened again.
    init(_ name: String, identity: DeviceIdentity = DeviceIdentity()) {
        (self.name, self.identity) = (name, identity)
        handoff = ViewerHandoff(name: name) { identity }
        companion.verifiedHosts = VerifiedHosts(load: { [] }, save: { _ in })
        handoff.use(companion)
        handoff.hasPicture = { true }
        handoff.open = { [unowned self] in opened.append($0) }
        lease.start(held: { [weak self] in self?.holding ?? InputLease() },
                    send: { [companion] in companion.send($0, to: InputLease.feature) })
    }
}

@main @MainActor
private final class HandoffTests {
    let displays = VirtualDisplayManager()
    lazy var host = HostCompanion(displays: displays)
    var skew = Duration.zero
    let defaults = VolatileDefaults()
    lazy var desk = HostHandoff(companion: host, known: KnownDevices(defaults: defaults),
                                now: { [unowned self] in .now.advanced(by: skew) })
    var released: [String] = []
    /// What is really held on the Mac, so a second release would show.
    var held: Set<String> = []
    lazy var lease = InputLeaseHost(input: HeldInput(
        isButtonDown: { [unowned self] in held.contains("button \($0)") },
        isKeyDown: { [unowned self] in held.contains("key \($0)") },
        releaseButton: { [unowned self] in release("button \($0)") },
        releaseKey: { [unowned self] in release("key \($0)") }))
    let phone = Device("iPhone"), pad = Device("iPad")
    let certificate = URL(fileURLWithPath: CommandLine.arguments[1])
    let pem = """
        -----BEGIN CERTIFICATE-----
        MIHGMIGsAgEBMAoGCCqGSM49BAMCMA8xDTALBgNVBAMMBFRlc3QwHhcNMjQwMTAx
        MDAwMDAwWhcNNDkxMjMxMjM1OTU5WjAPMQ0wCwYDVQQDDARUZXN0MFkwEwYHKoZI
        zj0CAQYIKoZIzj0DAQcDQgAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADAKBggqhkjOPQQDAgMJ
        ADAGAgEBAgEB
        -----END CERTIFICATE-----
        """
    var fingerprint: String { CompanionMessage.fingerprint(pem: pem) ?? "" }

    func release(_ name: String) { released.append(name); held.remove(name) }

    static func main() async {
        DispatchQueue.global().asyncAfter(deadline: .now() + 240) {
            FileHandle.standardError.write(Data("Handoff watchdog expired\n".utf8))
            exit(2)
        }
        let test = HandoffTests()
        do {
            try await test.run()
            print("Handoff passed (loopback TLS: move, refusals, forgery, 20 transfers, missed notice, reopened viewer, return, older viewer, stop)")
        } catch {
            FileHandle.standardError.write(Data("Handoff failed: \(error)\n".utf8))
            exit(1)
        }
    }

    func check(_ condition: Bool, _ message: String, line: Int = #line) throws {
        if !condition { throw Failure(description: "line \(line): \(message)") }
    }

    func wait(_ message: String, line: Int = #line, timeout: Duration = .seconds(6), until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition() {
            if ContinuousClock.now >= deadline {
                throw Failure(description: "line \(line): timeout awaiting \(message). phone \(phone.companion.state) \(phone.handoff.phase) moved \(phone.handoff.movedTo ?? "-"), pad \(pad.companion.state) \(pad.handoff.phase) moved \(pad.handoff.movedTo ?? "-"), Mac \(desk.owner.phase)")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func attach(_ device: Device) { device.companion.attach(address: Loopback.address, fingerprint: fingerprint) }

    /// The Mac's view and both screens agree, and exactly one device is attached.
    func owns(_ device: Device, _ other: Device) -> Bool {
        device.companion.ready && !other.companion.ready && host.connected && desk.owner.controller == device.identity.id
            && desk.holderName == device.name && device.handoff.movedTo == nil
    }

    func run() async throws {
        defer { phone.companion.stop(); pad.companion.stop(); host.stop() }
        try pem.write(to: certificate, atomically: true, encoding: .utf8)
        host.register(lease)
        host.register(desk)
        guard let code = host.pairingCode(address: Loopback.address), let key = CompanionKey.parse(code),
              MemoryKey(value: key.key).save(account: MemoryKey.viewerAccount(address: Loopback.address)) else {
            throw Failure(description: "pairing")
        }
        host.start(certificateURL: certificate)
        try await wait("listener") { host.boundPort != nil }
        Loopback.port = host.boundPort
        try await firstMove()
        try await refusals()
        try await forgeries()
        try await stubbornViewer()
        try await transfers()
        try await missedNotice()
        try await reopening()
        try await comingBack()
        try await olderViewer()
        try await stopping()
        try check(KnownDevices(defaults: defaults).contains(pad.identity.id), "device not recorded")
        try await revokeDuringMove()
        try check(!KnownDevices(defaults: defaults).contains(pad.identity.id), "device survived a revoked pairing")
    }

    func firstMove() async throws {
        attach(phone)
        try await wait("phone") { owns(phone, pad) }
        attach(pad)
        try await wait("busy pad") { pad.companion.state == .busy && pad.handoff.phase == .elsewhere("iPhone") }
        try check(pad.companion.channel == nil && phone.handoff.prompt == nil, "someone was asked without a tap")
        pad.companion.moveWindow(to: 666)

        // The phone is in the middle of a drag, playing sound and speaking.
        phone.companion.setListening(true, quiet: false)
        phone.companion.setMicrophone(true, useAsDefault: false)
        try await wait("audio") { host.status.listening && host.status.microphone }
        held = ["button 0", "key 56"]
        phone.holding = InputLease(buttons: [0], keys: ["Shift"])
        try await Task.sleep(for: .milliseconds(400))
        phone.handoff.currentView = { HandoffView(display: 4, x: 0.25, y: 0.5, width: 0.5, height: 0.25) }

        pad.handoff.ask()
        try await wait("question") { phone.handoff.prompt != nil }
        let prompt = phone.handoff.prompt!
        try check(prompt.name == "iPad" && prompt.isNew && prompt.code == DeviceProof.code(pad.identity.id) &&
                  desk.asking?.id == prompt.id, "prompt \(prompt)")
        try await wait("code") { pad.handoff.phase == .asking("iPhone", code: prompt.code) }
        try check(owns(phone, pad) && released.isEmpty && phone.companion.listening,
                  "a question changed something \(released) \(phone.companion.listening) \(desk.owner.phase)")
        phone.handoff.answer(true)
        try await wait("move") { owns(pad, phone) }
        try await wait("notice") { phone.handoff.movedTo == "iPad" }
        phone.holding = InputLease()
        try check(released == ["button 0", "key 56"], "releases \(released)")
        try check(!host.status.listening && !host.status.microphone && host.source.emit == nil && !host.sink.active,
                  "the Mac kept the old device's audio")
        try check(!phone.companion.listening && !phone.companion.sharingMicrophone && phone.companion.device.emit == nil &&
                  phone.companion.resume == nil, "the old device kept its audio")
        try check(!pad.companion.listening && !pad.companion.sharingMicrophone, "audio started by itself")
        try await wait("view") { pad.opened == [HandoffView(display: 4, x: 0.25, y: 0.5, width: 0.5, height: 0.25)] }
        try check(MacCommands.moves.isEmpty, "a waiting viewer moved a window")

        // The old device stays away until somebody asks.
        try await Task.sleep(for: .milliseconds(2_500))
        try check(owns(pad, phone) && phone.companion.channel == nil, "the old device came back by itself")
        pad.companion.moveWindow(to: 7)
        try await wait("control") { MacCommands.moves == [7] }

        // From the Mac's menu, for a device that is out of reach.
        phone.handoff.ask()
        try await wait("question") { desk.asking != nil && pad.handoff.prompt != nil }
        try check(desk.asking?.isNew == false && desk.asking?.name == "iPhone", "known device \(String(describing: desk.asking))")
        desk.settleHere(desk.asking!.id, accept: true)
        try await wait("move back") { owns(phone, pad) }
        try check(pad.handoff.prompt == nil && phone.opened.isEmpty, "the prompt stayed")
    }

    func refusals() async throws {
        // The asking device loses its stream. The question goes, and a new tap works.
        pad.handoff.ask()
        try await wait("question") { phone.handoff.prompt != nil }
        pad.companion.pause()
        try await wait("withdrawn") { phone.handoff.prompt == nil && desk.asking == nil }
        try check(pad.handoff.phase == .refused("iPhone", .interrupted) && owns(phone, pad), "paused while asking")
        attach(pad)
        try await wait("busy again") { pad.handoff.phase == .elsewhere("iPhone") }
        // Declined after a while, in real time, and then not asked again for a
        // minute. The waiting link has to outlive the 8 s contact limit.
        pad.handoff.ask()
        try await wait("question") { phone.handoff.prompt != nil }
        try await Task.sleep(for: .seconds(10))
        try check(phone.handoff.prompt != nil && pad.companion.channel != nil, "the question didn't last")
        phone.handoff.answer(false)
        try await wait("decline") { pad.handoff.phase == .refused("iPhone", .declined) }
        try check(owns(phone, pad), "decline")
        pad.handoff.ask()
        try await wait("second refusal") { pad.handoff.phase == .refused("iPhone", .declined) && pad.companion.channel == nil }
        try check(phone.handoff.prompt == nil && desk.asking == nil, "asked again too soon")

        // No answer means keep.
        skew += .seconds(61)
        pad.handoff.ask()
        try await wait("question") { phone.handoff.prompt != nil }
        // One question at a time.
        let third = Device("iPad 2")
        defer { third.companion.stop() }
        attach(third)
        try await wait("busy third") { third.handoff.phase == .elsewhere("iPhone") }
        third.handoff.ask()
        try await wait("another request") { third.handoff.phase == .refused("iPhone", .anotherRequest) }
        skew += .seconds(31)
        desk.expire()
        try await wait("no answer") { pad.handoff.phase == .refused("iPhone", .noAnswer) && phone.handoff.prompt == nil }
        try check(owns(phone, pad), "silence moved control")
        let late = UUID()
        phone.companion.send(Handoff.FromViewer.answer(id: late, accept: true, view: nil), to: Handoff.feature)

        // Changed their mind.
        pad.handoff.ask()
        try await wait("question") { phone.handoff.prompt != nil }
        pad.handoff.cancel()
        try await wait("cancelled") { phone.handoff.prompt == nil && desk.asking == nil && desk.owner.request == nil }
        try check(owns(phone, pad) && pad.handoff.phase == .elsewhere("iPhone"), "cancel")

        // View only blocks changes to the Mac, not the choice of viewer.
        host.blocksControl = true
        pad.handoff.ask()
        try await wait("question in View only") { phone.handoff.prompt != nil }
        phone.handoff.answer(true)
        try await wait("move in View only") { owns(pad, phone) }
        host.blocksControl = false
        phone.handoff.ask()
        try await wait("question") { pad.handoff.prompt != nil }
        pad.handoff.answer(true)
        try await wait("back") { owns(phone, pad) }
    }

    func raw() throws -> CompanionLink {
        guard let key = MemoryKey.load(account: MemoryKey.viewerAccount(address: Loopback.address)) else {
            throw Failure(description: "no pairing")
        }
        return CompanionLink(NWConnection(host: .init(Loopback.address), port: Loopback.port,
                                          using: Loopback.parameters(key: key)))
    }

    func packet(_ message: Handoff.FromViewer) throws -> CompanionMessage {
        .feature(name: Handoff.feature, payload: try JSONEncoder().encode(message))
    }

    /// Holds the pairing key, so TLS lets it in. None of this may prompt.
    func forgeries() async throws {
        let stranger = DeviceIdentity()
        func attempt(asked: String? = nil, _ make: (CompanionLink) throws -> [CompanionMessage]) async throws -> [CompanionMessage] {
            let link = try raw()
            var heard: [CompanionMessage] = [], closed = false
            link.onMessage = { heard.append($0) }
            link.onClose = { closed = true }
            link.start()
            try await wait("raw link") { link.ready }
            link.send(.attach(fingerprint: asked ?? fingerprint))
            for message in try make(link) { link.send(message) }
            try await wait("the Mac hanging up") { closed }
            try check(desk.asking == nil && phone.handoff.prompt == nil && owns(phone, pad), "forgery got through")
            return heard
        }
        let id = UUID()
        func proof(_ session: Data, stream: String? = nil) -> DeviceProof {
            stranger.proof(name: "iPad", message: id, stream: stream ?? fingerprint, session: session)!
        }
        // busy and the identity answer, and nothing about the request.
        var heard = try await attempt { _ in [try packet(.ask(id: id, proof: proof(Data(repeating: 1, count: 32)), returning: false))] }
        try check(heard.count == 2, "another link's proof \(heard)")
        heard = try await attempt { link in
            [try packet(.ask(id: id, proof: proof(link.sessionSecret!, stream: String(repeating: "0", count: 64)), returning: false))]
        }
        try check(heard.count == 2, "older stream \(heard)")
        heard = try await attempt(asked: String(repeating: "0", count: 64)) { link in
            [try packet(.ask(id: id, proof: proof(link.sessionSecret!), returning: false))]
        }
        guard heard.count == 2, case .feature(HostIdentityAnswer.feature, let data) = heard[1] else {
            throw Failure(description: "expected busy and a single identity answer")
        }
        let mismatch = try JSONDecoder().decode(HostIdentityAnswer.self, from: data)
        try check(!mismatch.matches && mismatch.holder == nil && mismatch.kept == nil, "another stream disclosed the holder")
        heard = try await attempt { link in
            var altered = proof(link.sessionSecret!)
            altered.name = "iPhone"
            return [try packet(.ask(id: id, proof: altered, returning: false))]
        }
        try check(heard.count == 2, "altered name \(heard)")
        // Attaching without approval, and answering for the owner.
        heard = try await attempt { link in
            [.attach(fingerprint: fingerprint), .moveWindow(displayID: 666),
             try packet(.answer(id: id, accept: true, view: nil)), .microphone(enabled: true, useAsDefault: true)]
        }
        try check(heard.count == 2 && !MacCommands.moves.contains(666) && !host.status.microphone, "no approval \(heard)")
        // Claiming a place that belongs to another device.
        heard = try await attempt { link in [try packet(.ask(id: id, proof: proof(link.sessionSecret!), returning: true))] }
        try check(heard.count == 3, "returning to another's place \(heard)")

        // The attached viewer can't turn into another device either.
        let context = phone.companion.proofContext!
        let fake = stranger.proof(name: "Boss", message: id, stream: context.stream, session: context.session)!
        phone.companion.send(Handoff.FromViewer.here(id: id, proof: fake), to: Handoff.feature)
        try await Task.sleep(for: .milliseconds(200))
        try check(owns(phone, pad), "changed identity")
    }

    /// An old device that ignores the notice: the Mac refuses it, not its screen.
    func stubbornViewer() async throws {
        phone.companion.stop()
        try await wait("phone gone") { host.idle }
        skew += .seconds(11)
        desk.expire()
        try await wait("free") { desk.owner.isFree }
        let identity = DeviceIdentity()
        let link = try raw()
        var heard: [Handoff.FromMac] = [], closed = false
        link.onMessage = { message in
            guard case .feature(Handoff.feature, let payload) = message,
                  let message = try? JSONDecoder().decode(Handoff.FromMac.self, from: payload) else { return }
            heard.append(message)
        }
        link.onClose = { closed = true }
        link.start()
        try await wait("raw link") { link.ready }
        link.send(.attach(fingerprint: fingerprint))
        link.send(.feature(name: CompanionMessage.featureHello, payload: Data()))
        try await wait("identify") { heard == [.identify] }
        let id = UUID()
        link.send(try packet(.here(id: id, proof: identity.proof(name: "Old iPhone", message: id, stream: fingerprint,
                                                               session: link.sessionSecret!)!)))
        try await wait("holder") { desk.holderName == "Old iPhone" }
        link.send(.microphone(enabled: true, useAsDefault: false))
        try await wait("microphone") { host.status.microphone }
        pad.handoff.ask()
        try await wait("question") { desk.asking != nil }
        link.send(try packet(.answer(id: desk.asking!.id, accept: true, view: nil)))
        try await wait("move") { pad.companion.ready && desk.holderName == "iPad" }
        try await wait("notice") { heard.last == .moved(name: "iPad") }
        let pushed = host.sink.received.count, moves = MacCommands.moves
        for _ in 0..<20 {
            link.send(.moveWindow(displayID: 666))
            link.send(.pcm(Data(repeating: 1, count: 480)))
            try await Task.sleep(for: .milliseconds(20))
        }
        link.send(.microphone(enabled: true, useAsDefault: false))
        link.send(.attach(fingerprint: fingerprint))
        held = ["button 0"]
        link.send(.feature(name: InputLease.feature, payload: try JSONEncoder().encode(InputLease(buttons: [0], keys: []))))
        try await wait("the Mac hanging up") { closed }
        try check(MacCommands.moves == moves && host.sink.received.count == pushed && !host.status.microphone &&
                  held == ["button 0"], "the old device still acts on the Mac")
        try check(pad.companion.ready && desk.owner.phase == .owned(pad.identity.id), "the new device lost its place")
        held = []
        attach(phone)
        try await wait("phone waits") { phone.handoff.phase == .elsewhere("iPad") }
    }

    /// 20 moves back and forth, 5 of them cut at different steps.
    func transfers() async throws {
        var from = pad, to = phone
        for round in 0..<20 {
            released = []
            held = ["button 0"]
            from.holding = InputLease(buttons: [0], keys: [])
            try await Task.sleep(for: .milliseconds(300))
            from.companion.setMicrophone(true, useAsDefault: false)
            from.companion.setListening(true, quiet: false)
            try await wait("audio, round \(round)") { host.status.microphone && host.status.listening }
            let view = HandoffView(display: UInt32(round), x: 0.1, y: 0.2, width: 0.5, height: 0.5)
            from.handoff.currentView = { view }
            to.opened = []
            to.handoff.ask()
            try await wait("question, round \(round)") { from.handoff.prompt != nil }

            var cut = true
            switch round {
            case 3: to.companion.channel?.close() // The asking device disappears.
            case 7: // It disappears between the approval and its arrival.
                to.handoff.hasPicture = { to.companion.channel?.close(); return true }
                from.handoff.answer(true)
            case 11: // It has no picture to take over with.
                to.handoff.hasPicture = { false }
                from.handoff.answer(true)
            case 15: from.companion.pause() // The owner's stream restarts before it answers.
            case 18: // Approved, but it never arrives.
                let link = to.companion.channel
                link?.onMessage = { _ in }
                from.handoff.answer(true)
                try await wait("approval") { if case .moving = desk.owner.phase { true } else { false } }
                try check(from.companion.ready && host.status.microphone, "approval alone ended the owner's session")
                skew += .seconds(6)
                desk.expire()
            default:
                cut = false
                from.handoff.answer(true)
            }
            if cut {
                try await wait("cut, round \(round)") {
                    desk.owner.request == nil && desk.owner.controller == from.identity.id && to.companion.channel == nil
                }
                if round == 15 { attach(from) }
                try await wait("owner kept, round \(round)") { owns(from, to) }
                if round != 15 {
                    try check(released.isEmpty && from.companion.listening && host.status.microphone,
                              "a failed move disturbed the owner, round \(round)")
                }
                to.handoff.hasPicture = { true }
                try check(to.opened.isEmpty, "opened a view without a move")
                from.companion.stopMedia()
                from.holding = InputLease()
                try await wait("quiet") { !host.status.microphone && !host.status.listening }
                continue
            }
            try await wait("move, round \(round)") { owns(to, from) }
            try await wait("notice, round \(round)") { from.handoff.movedTo == to.name && to.opened == [view] }
            from.holding = InputLease()
            try check(released == ["button 0"], "round \(round) released \(released)")
            try check(!host.status.microphone && !host.status.listening && !to.companion.listening &&
                      !to.companion.sharingMicrophone && !from.companion.listening && !from.companion.sharingMicrophone,
                      "audio after round \(round)")
            swap(&from, &to)
        }
    }

    /// The old device's link breaks around the move, so the one notice is lost.
    func missedNotice() async throws {
        let (from, to) = owns(pad, phone) ? (pad, phone) : (phone, pad)
        try check(owns(from, to), "nobody owns it")

        // Between the approval and the arrival, and it is back before that.
        to.handoff.ask()
        try await wait("question") { from.handoff.prompt != nil }
        let link = to.companion.channel!, deliver = link.onMessage
        var late: [CompanionMessage] = []
        link.onMessage = { late.append($0) }
        from.handoff.answer(true)
        try await wait("approval") { if case .moving = desk.owner.phase { !late.isEmpty } else { false } }
        from.companion.channel?.close()
        try await wait("the owner's link gone") { desk.owner.isKept }
        try await wait("the owner asking") { from.companion.state == .busy }
        try await Task.sleep(for: .milliseconds(300))
        try check(from.handoff.movedTo == nil && desk.owner.isKept, "told before the move was certain")
        link.onMessage = deliver
        for message in late { deliver?(message) }
        try await wait("move without the owner") { to.companion.ready && desk.owner.controller == to.identity.id }
        try await wait("late notice") { from.handoff.movedTo == to.name && from.handoff.phase == .elsewhere(to.name) }
        try await wait("agreement") { owns(to, from) }
        try await Task.sleep(for: .milliseconds(2_500))
        try check(owns(to, from) && from.companion.channel == nil && to.handoff.prompt == nil, "it didn't stay away")

        // From the Mac's menu, for a device whose link dies as the other arrives.
        from.handoff.ask()
        try await wait("question") { desk.asking != nil && to.handoff.prompt != nil }
        from.handoff.hasPicture = { to.companion.channel?.close(); return true }
        desk.settleHere(desk.asking!.id, accept: true)
        try await wait("move back") { from.companion.ready && desk.owner.controller == from.identity.id }
        try await wait("second late notice") { to.handoff.movedTo == from.name && owns(from, to) }
        from.handoff.hasPicture = { true }
        // Asking for it back works from there.
        to.handoff.ask()
        try await wait("question") { from.handoff.prompt != nil }
        from.handoff.answer(true)
        try await wait("asked back") { owns(to, from) }
    }

    /// The person closes the viewer and opens it again while the Mac keeps the
    /// place. Everything but the device's key is new then.
    func reopening() async throws {
        let (owner, other) = owns(pad, phone) ? (pad, phone) : (phone, pad)
        owner.companion.stop()
        try await wait("kept") { if case .kept = desk.owner.phase { true } else { false } }
        let again = Device(owner.name, identity: owner.identity)
        defer { again.companion.stop() }
        attach(again)
        try await wait("the same device") { owns(again, other) }
        try check(again.handoff.phase == .none && again.opened.isEmpty && other.handoff.prompt == nil, "it had to ask")

        // Others that open a viewer in those seconds wait for the place to be
        // free, the device that gave it away included. Nobody is asked.
        for visitor in [Device("iPad 3"), Device(other.name, identity: other.identity)] {
            if !again.companion.ready { attach(again) }
            try await wait("owner") { owns(again, other) || desk.owner.isFree }
            try await makeMoved(again, other)
            again.companion.stop()
            try await wait("kept") { if case .kept = desk.owner.phase { true } else { false } }
            attach(visitor)
            try await wait("busy") { visitor.companion.state == .busy }
            try await Task.sleep(for: .milliseconds(1_500))
            try check(!visitor.companion.ready && desk.owner.isKept && visitor.handoff.movedTo == nil,
                      "took a kept place, or was told it had moved")
            skew += .seconds(11)
            desk.expire()
            try await wait("the free place") { visitor.companion.ready && desk.owner.controller == visitor.identity.id }
            visitor.companion.stop()
            try await wait("free") { desk.owner.isFree && host.idle }
        }
        attach(owner)
        try await wait("owner") { owner.companion.ready && desk.owner.controller == owner.identity.id }
        try await makeMoved(owner, other)
    }

    /// Only a device that got here by a move has its place kept.
    func makeMoved(_ device: Device, _ other: Device) async throws {
        for (from, to) in [(device, other), (other, device)] {
            if !from.companion.ready { attach(from) }
            try await wait("owner") { owns(from, to) }
            attach(to)
            // Until its link is gone, its state can still be the one from before.
            try await wait("waiting") {
                to.companion.state == .busy && to.companion.channel == nil && to.handoff.phase != .none
            }
            to.handoff.ask()
            try await wait("question") { from.handoff.prompt != nil }
            from.handoff.answer(true)
            try await wait("move") { owns(to, from) }
        }
    }

    func comingBack() async throws {
        let (owner, other) = owns(pad, phone) ? (pad, phone) : (phone, pad)
        try check(owns(owner, other), "nobody owns it")
        // The Mac sees the break first. Nobody else may slip in.
        host.peer?.close()
        try await wait("kept") { if case .kept = desk.owner.phase { true } else { false } }
        other.handoff.ask()
        try await wait("return") { owns(owner, other) }
        try await wait("refused") { if case .refused = other.handoff.phase { true } else { other.handoff.phase == .elsewhere(owner.name) } }

        // Away for longer than 10 s: free for whoever comes, but nobody is moved in.
        owner.companion.stop()
        try await wait("kept again") { if case .kept = desk.owner.phase { true } else { false } }
        skew += .seconds(11)
        desk.expire()
        try await Task.sleep(for: .milliseconds(1_500))
        try check(desk.owner.isFree && host.idle, "an automatic takeover")
        other.handoff.ask()
        try await wait("free place") { owns(other, owner) }
        attach(owner)
        try await wait("former owner waits") { owner.handoff.phase == .elsewhere(other.name) }
        try check(owns(other, owner) && other.handoff.prompt == nil, "coming back late asked by itself")
    }

    /// It never says who it is, so nobody is offered its place.
    func olderViewer() async throws {
        phone.companion.stop()
        pad.companion.stop()
        try await wait("no viewer") { host.idle }
        skew += .seconds(11)
        desk.expire()
        let old = ViewerCompanion()
        old.verifiedHosts = VerifiedHosts(load: { [] }, save: { _ in })
        old.attach(address: Loopback.address, fingerprint: fingerprint)
        try await wait("older viewer") { old.ready && desk.owner.phase == .owned(nil) }
        attach(pad)
        try await wait("busy") { pad.companion.state == .busy && pad.companion.channel == nil }
        try check(pad.handoff.phase == .none, "offered to ask a viewer that can't answer")
        pad.handoff.ask()
        try await wait("refused") { pad.companion.state == .busy && pad.companion.channel == nil && pad.handoff.phase == .none }
        try check(old.ready && desk.asking == nil, "older viewer disturbed")
        old.stop()
        try await wait("free") { desk.owner.isFree && host.idle }
        pad.companion.stop()
    }

    func stopping() async throws {
        attach(phone)
        try await wait("phone") { owns(phone, pad) }
        attach(pad)
        try await wait("pad waits") { pad.handoff.phase == .elsewhere("iPhone") }
        pad.handoff.ask()
        try await wait("question") { phone.handoff.prompt != nil }
        host.stop()
        try check(desk.owner.isFree && desk.asking == nil && desk.holderName == nil && !host.isListening, "survived a stop")
        try await wait("links closed") { pad.companion.channel == nil && phone.companion.channel == nil }
        try check(phone.handoff.prompt == nil, "a prompt without a link")
        phone.companion.stop()
        pad.companion.stop()
        // The first paired viewer to attach has it now, whoever had it before.
        host.start(certificateURL: certificate)
        try await wait("listener") { host.boundPort != nil }
        Loopback.port = host.boundPort
        attach(pad)
        try await wait("pad first") { owns(pad, phone) }
    }

    /// Even a viewer that hasn't read its final notice loses its connection
    /// immediately when the owner removes the pairing.
    func revokeDuringMove() async throws {
        attach(phone)
        try await wait("phone waits") { phone.handoff.phase == .elsewhere(pad.name) }
        phone.handoff.ask()
        try await wait("pad asked") { pad.handoff.prompt != nil }
        guard let previous = host.peer, let unread = pad.companion.channel else {
            throw Failure(description: "missing outgoing viewer")
        }
        unread.onMessage = { _ in }
        pad.handoff.answer(true)
        try await wait("phone takes over") { phone.companion.ready && desk.owner.controller == phone.identity.id }
        try check(previous.ready && host.peer !== previous, "outgoing viewer already gone")
        host.revoke()
        try check(!previous.ready && !host.isListening, "a departing viewer survived revocation")
        try await wait("both gone") { phone.companion.channel == nil && pad.companion.channel == nil }
    }
}
