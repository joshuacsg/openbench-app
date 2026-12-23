import Combine
import SwiftUI

/// The viewer's side of moving the Mac companion between two devices. The Mac
/// decides and enforces it. See Host/HostHandoff.swift.
@MainActor
final class ViewerHandoff: ObservableObject {
    enum Phase: Equatable {
        case none
        /// Another device has the companion and can be asked for it.
        case elsewhere(String)
        /// The code appears once the other device shows the question.
        case asking(String, code: String?)
        case refused(String, Handoff.Refusal)
    }

    struct Prompt: Equatable {
        let id: UUID
        let name: String
        let code: String
        let isNew: Bool
    }

    @Published private(set) var phase = Phase.none
    @Published private(set) var prompt: Prompt?
    /// The device that has the companion since it left this one.
    @Published private(set) var movedTo: String?

    /// What to pass on when this device hands over.
    var currentView: () -> HandoffView? = { nil }
    /// Taking over without a picture would leave nobody able to work.
    var hasPicture: () -> Bool = { false }
    /// Opens what the other device showed.
    var open: (HandoffView) -> Void = { _ in }

    private weak var companion: ViewerCompanion?
    private let loadIdentity: () -> DeviceIdentity?
    private let name: String
    private var asking: UUID?
    private var wanted = false
    private var returning = false
    /// This device had the companion on this connection to the Mac.
    private var attached = false
    private var arriving: HandoffView?
    private var lastHolder: String?
    /// Nobody had the companion, but the Mac kept its place for a moment.
    private var kept = false
    private var comingBack: Task<Void, Never>?
    private var watching: AnyCancellable?

    init(name: String, identity: @escaping () -> DeviceIdentity? = DeviceIdentity.saved) {
        (self.name, loadIdentity) = (name, identity)
    }

    func use(_ companion: ViewerCompanion) {
        self.companion = companion
        companion.onFeature(Handoff.feature) { [weak self] in self?.receive($0) }
        companion.onBusy = { [weak self] in self?.busy($0) ?? false }
        companion.onWaiting = { [weak self] in self?.wait($0) }
        watching = companion.$state.removeDuplicates().sink { [weak self] state in
            if state == .ready { self?.ready() }
            if state == .offline || state == .unpaired, self?.wanted == true {
                self?.wanted = false
                self?.refuse(.interrupted)
            }
        }
    }

    /// These closures hold the view that owns this object.
    func release() {
        comingBack?.cancel()
        currentView = { nil }
        hasPicture = { false }
        open = { _ in }
    }

    // MARK: - Asking

    func ask() {
        guard asking == nil, let companion else { return }
        wanted = true
        phase = .asking(movedTo ?? holder ?? "", code: nil)
        // If the other device has left in the meantime, this simply attaches.
        companion.retryNow()
    }

    func cancel() {
        wanted = false
        comingBack?.cancel()
        if let asking { companion?.sendWaiting(Handoff.FromViewer.cancel(id: asking), to: Handoff.feature) }
        asking = nil
        phase = holder.map { .elsewhere($0) } ?? .none
        companion?.stopWaiting()
    }

    private var holder: String? {
        switch phase {
        case .none: nil
        case .elsewhere(let name), .asking(let name, _), .refused(let name, _): name
        }
    }

    /// Returns whether to keep waiting on this link.
    private func busy(_ answer: HostIdentityAnswer) -> Bool {
        let holder = answer.holder
        (lastHolder, kept) = (holder, answer.kept == true)
        arriving = nil
        // It was ours until the link broke. A kept place can be ours as well,
        // from before this viewer was opened.
        if movedTo == nil, attached || kept {
            if request(returning: true) { return true }
            if kept { comeBackSoon() }
            return false
        }
        guard wanted else {
            phase = holder.map { .elsewhere($0) } ?? .none
            return false
        }
        wanted = false
        guard let holder else { refuse(.unavailable); return false }
        phase = .asking(holder, code: nil)
        if request(returning: false) { return true }
        refuse(.unavailable)
        return false
    }

    private func request(returning: Bool) -> Bool {
        let id = UUID()
        guard let context = companion?.proofContext,
              let proof = loadIdentity()?.proof(name: name, message: id, stream: context.stream, session: context.session),
              companion?.sendWaiting(Handoff.FromViewer.ask(id: id, proof: proof, returning: returning),
                                     to: Handoff.feature) == true else { return false }
        (asking, self.returning) = (id, returning)
        return true
    }

    /// From the Mac while this device waits. Nil when that link is gone.
    private func wait(_ payload: Data?) {
        guard let id = asking else { return }
        guard let payload else {
            asking = nil
            // The network may still be coming back, and so may this device.
            if returning { comeBackSoon() } else { refuse(.interrupted) }
            return
        }
        guard let message = try? JSONDecoder().decode(Handoff.FromMac.self, from: payload) else { return }
        switch message {
        case .waiting(id, let code):
            phase = .asking(holder ?? "", code: code)
        case .refused(id, let reason):
            asking = nil
            companion?.stopWaiting()
            guard returning else { refuse(reason); return }
            // A move is under way, or the place is kept for another device.
            // Either is over in seconds.
            if reason == .anotherRequest || kept { comeBackSoon(); return }
            // Somebody else has it by now. Coming back never asks them.
            attached = false
            phase = lastHolder.map { .elsewhere($0) } ?? .none
        case .moved(let name):
            // It went to the other device while this one had no link. A viewer
            // opened since then never had it, and only waits.
            asking = nil
            companion?.stopWaiting()
            if attached { left(for: name) } else { comeBackSoon() }
        case .enter(id, let view):
            guard returning || hasPicture() else { cancel(); refuse(.interrupted); return }
            asking = nil
            arriving = returning ? nil : view
            companion?.enter()
        default: break
        }
    }

    private func comeBackSoon() {
        comingBack?.cancel()
        comingBack = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            if let companion = self?.companion, companion.state == .busy { companion.retryNow() }
        }
    }

    private func left(for name: String) {
        prompt = nil
        attached = false
        wanted = false
        movedTo = name
        phase = .elsewhere(name)
        companion?.standDown()
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Moved to \(name)"))
    }

    private func refuse(_ reason: Handoff.Refusal) {
        guard let name = holder ?? movedTo, !name.isEmpty else { phase = .none; return }
        phase = .refused(name, reason)
        UIAccessibility.post(notification: .announcement, argument: Self.message(reason, name))
    }

    /// `$state` reports just before the change, so act afterwards.
    private func ready() {
        Task { @MainActor [weak self] in
            guard let self, self.companion?.ready == true else { return }
            self.attached = true
            self.wanted = false
            self.asking = nil
            self.phase = .none
            self.movedTo = nil
            if let view = self.arriving { self.open(view) }
            self.arriving = nil
        }
    }

    // MARK: - Being asked

    /// From the Mac while this device has the companion.
    private func receive(_ payload: Data?) {
        guard let payload else { prompt = nil; return }
        guard let message = try? JSONDecoder().decode(Handoff.FromMac.self, from: payload) else { return }
        switch message {
        case .identify:
            let id = UUID()
            guard let context = companion?.proofContext,
                  let proof = loadIdentity()?.proof(name: name, message: id, stream: context.stream,
                                                    session: context.session) else { return }
            companion?.send(Handoff.FromViewer.here(id: id, proof: proof), to: Handoff.feature)
        case .prompt(let id, let name, let code, let isNew):
            prompt = Prompt(id: id, name: name, code: code, isNew: isNew)
            UIAccessibility.post(notification: .announcement,
                                 argument: String(localized: "\(name) wants to use the Mac companion."))
        case .settled(let id):
            if prompt?.id == id { prompt = nil }
        case .moved(let name): left(for: name)
        case .waiting, .refused, .enter: break
        }
    }

    func answer(_ accept: Bool) {
        guard let prompt else { return }
        self.prompt = nil
        companion?.send(Handoff.FromViewer.answer(id: prompt.id, accept: accept, view: accept ? currentView() : nil),
                        to: Handoff.feature)
    }

    static func message(_ reason: Handoff.Refusal, _ name: String) -> String {
        switch reason {
        case .declined: String(localized: "\(name) kept the Mac companion. You can ask again in a minute.")
        case .noAnswer: String(localized: "No answer from \(name). Nothing changed.")
        case .anotherRequest: String(localized: "Another request is waiting.")
        case .interrupted: String(localized: "The move was interrupted. Try again.")
        case .unavailable: String(localized: "\(name) can’t hand over the Mac companion right now.")
        }
    }
}

/// In the companion sheet while another device has the link.
struct HandoffRows: View {
    @ObservedObject var handoff: ViewerHandoff
    let retry: () -> Void

    var body: some View {
        switch handoff.phase {
        case .none:
            Text("Another viewer is using this Mac’s companion. Disconnect it before trying again.")
            Button("Try again", action: retry)
        case .elsewhere(let name):
            Label("In use on \(name)", systemImage: "iphone.gen3.radiowaves.left.and.right")
            ask
        case .asking(let name, let code):
            HStack {
                ProgressView()
                VStack(alignment: .leading) {
                    Text("Approve on \(name) or on the Mac.")
                    if let code {
                        Text("This device’s code is \(code).").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            Button("Cancel", role: .cancel, action: handoff.cancel)
        case .refused(let name, let reason):
            Label(ViewerHandoff.message(reason, name), systemImage: "exclamationmark.triangle")
            ask
        }
    }

    @ViewBuilder private var ask: some View {
        Text("Moves audio, microphone, clipboard and menus. Pointer and keyboard still work from every connected viewer.")
            .font(.callout).foregroundStyle(.secondary)
        Button("Ask to move it here", action: handoff.ask)
    }
}

/// Over the picture. No reply means keep, so it never has to block anything.
struct HandoffPrompt: View {
    @ObservedObject var handoff: ViewerHandoff
    /// A card that appears under a moving finger must not take that tap.
    @State private var armed = false

    var body: some View {
        if let prompt = handoff.prompt {
            HandoffCard {
                Text("\(prompt.name) wants to use the Mac companion.").font(.headline)
                Text(prompt.isNew ? "New device · \(prompt.code)" : "Code \(prompt.code)")
                    .font(.callout).foregroundStyle(.secondary)
                Text("Audio, microphone, clipboard and menus move there, and this device stops sending input.")
                    .font(.callout)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { answers(prompt) }
                    VStack(alignment: .leading, spacing: 8) { answers(prompt) }
                }
                .disabled(!armed)
            }
            .task(id: prompt.id) {
                armed = false
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                armed = true
            }
        }
    }

    @ViewBuilder private func answers(_ prompt: ViewerHandoff.Prompt) -> some View {
        Button("Move to \(prompt.name)") { handoff.answer(true) }.buttonStyle(.bordered)
        Button("Keep here") { handoff.answer(false) }.buttonStyle(.borderedProminent)
    }
}

/// Stays while the companion is on the other device.
struct HandoffMoved: View {
    @ObservedObject var handoff: ViewerHandoff

    var body: some View {
        if let name = handoff.movedTo {
            HandoffCard {
                Text("Moved to \(name)").font(.headline)
                switch handoff.phase {
                case .asking:
                    Text("Approve on \(name) or on the Mac.").font(.callout)
                    Button("Cancel", role: .cancel, action: handoff.cancel).buttonStyle(.bordered)
                case .refused(let holder, let reason):
                    Text(ViewerHandoff.message(reason, holder)).font(.callout)
                    Button("Ask for it back", action: handoff.ask).buttonStyle(.bordered)
                case .none, .elsewhere:
                    Text("This device stopped sending input. The picture stays on.").font(.callout)
                    Button("Ask for it back", action: handoff.ask).buttonStyle(.bordered)
                }
            }
        }
    }
}

private struct HandoffCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .fixedSize(horizontal: false, vertical: true)
            .padding(14)
            .frame(maxWidth: 420, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .keepsTouches()
            .environment(\.colorScheme, .dark)
            .padding(.horizontal, 12)
            .accessibilityElement(children: .contain)
    }
}
