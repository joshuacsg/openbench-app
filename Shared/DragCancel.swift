import Combine
import Foundation

/// Payloads of the `drag.cancel` feature.
struct DragCancelRequest: Codable, Equatable {
    static let feature = "drag.cancel"
    enum Operation: String, Codable { case check, cancel }
    var op: Operation
    var id: UUID
}

struct DragCancelReply: Codable, Equatable {
    enum Result: String, Codable { case supported, unsupported, sent, notDragging, permission }
    var id: UUID
    var result: Result
}

/// The viewer's side of cancelling a locked Finder drag. The lock stays until
/// the Mac answers: releasing on a guess would drop the item.
@MainActor
final class DragCancel: ObservableObject {
    enum Phase: Equatable { case hidden, offered, canceling }
    enum Outcome: Equatable { case sent, unsupported, notDragging, unanswered }

    @Published private(set) var phase = Phase.hidden {
        didSet { if phase != oldValue { onPhase?(phase) } }
    }
    var enabled = false {
        didSet { if !enabled { reset() } }
    }
    /// False when the paired Mac does not offer the feature.
    var send: ((DragCancelRequest) -> Bool)?
    var onPhase: ((Phase) -> Void)?
    var onOutcome: ((Outcome) -> Void)?
    /// Drop the local lock. The button is already up on the Mac.
    var release: (() -> Void)?
    var sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    private var locked = false
    private var check: UUID?
    /// Kept for a retry, so a Mac that already posted Escape does not repeat it.
    private var attempt: UUID?
    private var waiting: Task<Void, Never>?

    func lockEngaged() {
        reset()
        locked = true
        guard enabled else { return }
        // The press has to reach the Mac, and Finder come forward, first.
        askLater(.milliseconds(250))
    }

    func lockEnded() { reset() }

    func cancel() {
        guard locked, phase == .offered else { return }
        let id = attempt ?? UUID()
        attempt = id
        phase = .canceling
        guard send?(DragCancelRequest(op: .cancel, id: id)) == true else { return unanswered() }
        waiting?.cancel()
        waiting = Task { [weak self, sleep] in
            do { try await sleep(.seconds(1)) } catch { return }
            self?.unanswered()
        }
    }

    func receive(_ reply: DragCancelReply) {
        guard locked else { return }
        if reply.id == check {
            check = nil
            switch reply.result {
            case .supported: phase = .offered
            // Finder may still come forward while the item is held.
            case .unsupported: askLater(.seconds(1))
            default: break
            }
        } else if reply.id == attempt {
            waiting?.cancel()
            switch reply.result {
            case .sent, .notDragging:
                reset()
                release?()
                onOutcome?(reply.result == .sent ? .sent : .notDragging)
            case .supported, .unsupported, .permission:
                attempt = nil
                phase = .offered
                onOutcome?(.unsupported)
            }
        }
    }

    func linkClosed() {
        guard locked else { return }
        let asked = phase == .canceling
        check = nil
        phase = .hidden
        // The attempt stays: if the Mac did act, a retry only collects its answer.
        if enabled { askLater(.seconds(2)) }
        if asked { onOutcome?(.unanswered) }
    }

    private func unanswered() {
        guard phase == .canceling else { return }
        phase = .offered
        onOutcome?(.unanswered)
    }

    private func askLater(_ delay: Duration) {
        waiting?.cancel()
        waiting = Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            guard let self, self.locked else { return }
            let id = UUID()
            self.check = id
            guard self.send?(DragCancelRequest(op: .check, id: id)) != true else { return }
            self.check = nil
            self.askLater(.seconds(2))
        }
    }

    private func reset() {
        waiting?.cancel()
        waiting = nil
        locked = false
        check = nil
        attempt = nil
        if phase != .hidden { phase = .hidden }
    }
}
