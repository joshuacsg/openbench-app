import Combine
import SwiftUI

/// Moves the paired link between two viewers. The Mac decides: the old viewer
/// is cut off here, whatever its own screen does. That covers everything that
/// uses the link. The engine still takes pointer and keyboard input from any
/// viewer, so nothing here may be presented as exclusive control.
@MainActor
final class HostHandoff: ObservableObject, SessionDoor {
    static let name = Handoff.feature
    /// It changes which viewer is attached, and nothing on this Mac.
    static var worksInViewOnly: Bool { true }

    struct Asking: Equatable {
        let id: UUID
        let name: String
        let code: String
        let isNew: Bool
    }

    private struct Waiting {
        let link: CompanionLink
        let id: UUID
        let device: String
        let name: String
    }

    /// Waiting for an answer, here or on the attached viewer.
    @Published private(set) var asking: Asking?
    /// The attached device's name, once it has proved which device it is.
    @Published private(set) var holderName: String?
    private(set) var owner = SessionOwner()
    /// Where the last move went.
    private var movedTo = ""

    private weak var companion: HostCompanion?
    private var reply: HostFeatureReply?
    private var waiting: Waiting?
    private var known: KnownDevices
    private var timer: Task<Void, Never>?
    private var revoked: AnyCancellable?
    private let now: () -> ContinuousClock.Instant

    init(companion: HostCompanion, known: KnownDevices = KnownDevices(),
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        (self.companion, self.known, self.now) = (companion, known, now)
    }

    func forget(whenRevoked enabled: some Publisher<Bool, Never>) {
        revoked = enabled.dropFirst().sink { [weak self] in if !$0 { self?.known.forget() } }
    }

    // MARK: - The attached viewer

    func attached(_ reply: HostFeatureReply) {
        self.reply = reply
        reply.send(Handoff.FromMac.identify)
    }

    func receive(_ payload: Data) {
        guard let message = try? JSONDecoder().decode(Handoff.FromViewer.self, from: payload) else { return }
        switch message {
        case .here(let id, let proof):
            guard let session = companion?.sessionSecret, let stream = companion?.streamFingerprint,
                  let device = proof.device(message: id, stream: stream, session: session),
                  owner.identify(device) else { return }
            holderName = proof.name
            known.insert(device)
        case .answer(let id, let accept, let view):
            settle(id, accept: accept, view: view)
        case .ask, .cancel: break // Those come from a viewer that isn't attached.
        }
    }

    func detached() {
        reply = nil
        // Its stream restarted or it left. An approval already given stands.
        if case .asked(_, let request) = owner.phase, owner.withdraw(request.id) { finish(.interrupted) }
    }

    // MARK: - The door

    var isOpen: Bool { owner.isFree }
    var isKept: Bool { owner.isKept }
    var holder: String? { reply != nil && owner.askable != nil ? holderName : nil }

    func entered() {
        _ = owner.enter()
        holderName = nil
    }

    func left() {
        owner.leave(now: now())
        if owner.isFree { holderName = nil }
        schedule()
    }

    func closed() {
        owner.reset()
        holderName = nil
        asking = nil
        waiting?.link.close()
        waiting = nil
        schedule()
    }

    func keeps(_ link: CompanionLink) -> Bool { waiting?.link === link }

    func lost(_ link: CompanionLink) {
        guard let waiting, waiting.link === link else { return }
        withdraw(waiting.id)
    }

    func knock(_ payload: Data, from link: CompanionLink) {
        guard let message = try? JSONDecoder().decode(Handoff.FromViewer.self, from: payload) else { return }
        switch message {
        case .ask(let id, let proof, let returning): ask(id, proof, returning, link)
        case .cancel(let id):
            guard waiting?.link === link, waiting?.id == id else { return }
            withdraw(id)
        case .here, .answer: break // Only the attached viewer may answer.
        }
    }

    private func ask(_ id: UUID, _ proof: DeviceProof, _ returning: Bool, _ link: CompanionLink) {
        // An altered proof, or one from another link or stream, gets no answer
        // and prompts nobody. The link closes by itself.
        guard waiting?.link !== link, let session = link.sessionSecret, let stream = companion?.streamFingerprint,
              let device = proof.device(message: id, stream: stream, session: session) else { return }
        // Only someone who can see the question can answer it.
        let answer: SessionOwner.Answer = !returning && holder == nil
            ? .refused(.unavailable) : owner.ask(id, from: device, returning: returning, now: now())
        switch answer {
        case .prompt:
            waiting = Waiting(link: link, id: id, device: device, name: proof.name)
            let asking = Asking(id: id, name: proof.name, code: DeviceProof.code(device), isNew: !known.contains(device))
            self.asking = asking
            reply?.send(Handoff.FromMac.prompt(id: id, name: asking.name, code: asking.code, isNew: asking.isNew))
            tell(link, .waiting(id: id, code: asking.code))
        case .welcomeBack:
            waiting = Waiting(link: link, id: id, device: device, name: proof.name)
            tell(link, .enter(id: id, view: nil))
        case .refused(.handedOver):
            // Its link broke before the notice got there.
            tell(link, .moved(name: holderName ?? movedTo))
        case .refused(let reason):
            let reason: Handoff.Refusal = switch reason {
            case .anotherRequest: .anotherRequest
            case .declined: .declined
            case .unavailable, .replayed, .handedOver: .unavailable
            }
            tell(link, .refused(id: id, reason: reason))
        }
        schedule()
    }

    func arrived(_ link: CompanionLink) -> Bool {
        let before = owner.controller
        guard let waiting, waiting.link === link, owner.arrive(waiting.id, now: now()) else { return false }
        self.waiting = nil
        asking = nil
        // The last thing the old viewer hears.
        if before != waiting.device { reply?.send(Handoff.FromMac.moved(name: waiting.name)) }
        holderName = waiting.name
        movedTo = waiting.name
        known.insert(waiting.device)
        schedule()
        return true
    }

    // MARK: - Answers

    /// From the Mac's menu, after its owner confirmed it.
    func settleHere(_ id: UUID, accept: Bool) { settle(id, accept: accept, view: nil) }

    private func settle(_ id: UUID, accept: Bool, view: HandoffView?) {
        guard owner.answer(id, accept: accept, now: now()) else { return }
        asking = nil
        reply?.send(Handoff.FromMac.settled(id: id))
        if accept {
            if let link = waiting?.link { tell(link, .enter(id: id, view: view?.isValid == true ? view : nil)) }
        } else {
            finish(.declined)
        }
        schedule()
    }

    private func withdraw(_ id: UUID) {
        if owner.withdraw(id) { reply?.send(Handoff.FromMac.settled(id: id)) }
        finish(.interrupted)
        schedule()
    }

    /// The request is over and the owner keeps the link.
    private func finish(_ reason: Handoff.Refusal) {
        asking = nil
        guard let ended = waiting else { return }
        waiting = nil
        tell(ended.link, .refused(id: ended.id, reason: reason))
        // Long enough for the reason to arrive.
        Task { try? await Task.sleep(for: .milliseconds(1200)); ended.link.close() }
    }

    private func tell(_ link: CompanionLink, _ message: Handoff.FromMac) {
        guard let payload = try? JSONEncoder().encode(message) else { return }
        link.send(.feature(name: Self.name, payload: payload))
    }

    private func schedule() {
        timer?.cancel()
        guard let deadline = owner.deadline else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.expire()
        }
    }

    /// Separate from the timer so that a test can pass the time itself.
    func expire() {
        switch owner.expire(now: now()) {
        case .unanswered(let request):
            reply?.send(Handoff.FromMac.settled(id: request.id))
            finish(.noAnswer)
        case .notArrived: finish(.interrupted)
        case .notReturned: holderName = nil
        case .controllerLost, nil: break
        }
        if owner.isFree { holderName = nil }
        schedule()
    }
}

/// Devices that have been attached before, by key. A name proves nothing.
struct KnownDevices {
    private static let key = "host.knownDevices.v1"
    private let defaults: UserDefaults
    private var devices: [String]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        devices = defaults.stringArray(forKey: Self.key) ?? []
    }

    func contains(_ device: String) -> Bool { devices.contains(device) }

    mutating func insert(_ device: String) {
        guard !devices.contains(device) else { return }
        devices = devices.suffix(31) + [device]
        defaults.set(devices, forKey: Self.key)
    }

    mutating func forget() {
        devices = []
        defaults.removeObject(forKey: Self.key)
    }
}

/// In the Mac's menu while a device is asking, for when the other one isn't
/// at hand.
struct HandoffControls: View {
    @ObservedObject var handoff: HostHandoff

    var body: some View {
        if let holder = handoff.holderName {
            Text("The Mac companion is on \(holder).").font(.caption)
        }
        if let asking = handoff.asking {
            VStack(alignment: .leading, spacing: 5) {
                Text("\(asking.name) wants to use the Mac companion.").font(.caption.weight(.medium))
                Text(asking.isNew ? "New device · \(asking.code)" : "Code \(asking.code)")
                    .font(.caption2).foregroundStyle(.secondary)
                Text("Moves audio, microphone, clipboard and menus. Pointer and keyboard still work from every connected viewer.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Move to \(asking.name)") {
                        Task {
                            // A viewer can click this menu, so ask the person at the Mac.
                            guard await LocalOwner.confirm(
                                String(localized: "move the Mac companion to another device")) else { return }
                            handoff.settleHere(asking.id, accept: true)
                        }
                    }
                    Button("Don’t move") { handoff.settleHere(asking.id, accept: false) }
                }
                .controlSize(.small)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .contain)
        }
    }
}
