// Pure state. The counting Mac below stands in for the host, so a repeated
// send would show up as a second delivery.
import Foundation

@main
private enum PendingSubmissionTests {
    private struct Mac {
        let epoch = UUID()
        var deliveries: [UUID: Int] = [:]
        var records: [UUID: ReviewedInput.Result] = [:]
    }

    enum Cut: CaseIterable { case before, during, after }

    static let text = "sentinel-77ab rm -rf build\n"
    static let start = ContinuousClock.now

    static func main() {
        cuts()
        answers()
        older()
        memory()
        history()
        print("Pending submissions passed (60 cuts, recovered answers, older path, one draft, no text after clear)")
    }

    static func cuts() {
        var unknown = 0
        for index in 0..<60 {
            let cut = Cut.allCases[index % 3]
            var mac = Mac()
            var pending = PendingSubmission()
            let id = UUID()
            pending.sent(id: id, host: "mac-a", epoch: mac.epoch, binding: 1, text: text, returnKey: true, now: start)
            // One tap, one packet. `before` loses it, the others deliver it.
            if cut != .before { mac.deliveries[id, default: 0] += 1 }
            switch cut {
            case .before: break
            case .during: mac.records[id] = .init(outcome: .stopped, typed: index, total: text.count)
            case .after: mac.records[id] = .init(outcome: .typedWithReturn, typed: text.count, total: text.count)
            }
            if index.isMultiple(of: 2) { pending.detached() } else { pending.timedOut(id) }
            pending.detached()
            precondition(pending.unresolved && pending.item?.text == text)
            unknown += 1

            guard case .query(id, 1) = pending.question(host: "mac-a") else { preconditionFailure("no question") }
            if let record = mac.records[id] { pending.result(id, epoch: mac.epoch, record) }
            else { pending.noRecord(id, epoch: mac.epoch, complete: true, now: start.advanced(by: .seconds(20))) }
            precondition(pending.item?.state == mac.records[id].map(PendingSubmission.State.known) ?? .notReceived)
            precondition(pending.item?.text == text && pending.question(host: "mac-a") == nil)
            precondition(mac.deliveries.values.allSatisfy { $0 == 1 } && mac.deliveries.count == (cut == .before ? 0 : 1))
        }
        precondition(unknown == 60)
    }

    static func answers() {
        let epoch = UUID(), id = UUID()
        let done = ReviewedInput.Result(outcome: .typed, typed: 3, total: 3)
        var pending = PendingSubmission()
        pending.sent(id: id, host: "mac-a", epoch: epoch, binding: 1, text: "abc", returnKey: false, now: start)
        precondition(pending.question(host: "mac-a") == nil) // Nothing to ask while it is under way.
        pending.noRecord(id, epoch: epoch, complete: true, now: start)
        precondition(pending.item?.state == .sending)
        pending.detached()
        precondition(pending.question(host: "mac-b") == nil)
        // A Mac that discarded something, or can't say, settles nothing.
        pending.noRecord(id, epoch: epoch, complete: false, now: start)
        pending.noRecord(id, epoch: epoch, complete: nil, now: start)
        precondition(pending.unresolved)
        // Neither a restarted host, an expired record nor another id settles it.
        pending.noRecord(id, epoch: UUID(), complete: true, now: start)
        pending.noRecord(UUID(), epoch: epoch, complete: true, now: start)
        pending.noRecord(id, epoch: epoch, complete: true, now: start.advanced(by: .seconds(90)))
        pending.result(UUID(), epoch: epoch, done)
        pending.result(id, epoch: UUID(), done)
        precondition(pending.unresolved)
        pending.result(id, epoch: epoch, done) // Late, but exact.
        precondition(pending.item?.state == .known(done))
        pending.timedOut(id)
        pending.detached()
        pending.noRecord(id, epoch: epoch, complete: true, now: start)
        precondition(pending.item?.state == .known(done))
    }

    static func older() {
        var pending = PendingSubmission()
        pending.sent(id: UUID(), host: "", epoch: nil, binding: nil, text: text, returnKey: false, now: start)
        pending.hostReplied()
        precondition(pending.item?.state == .sending)
        var lost = pending
        lost.detached()
        lost.hostReplied()
        lost.hostReplied()
        precondition(lost.unresolved && lost.question(host: "") == nil)
        pending.hostReplied()
        precondition(pending.item == nil)

        // A reply on the video link says nothing about a checked send.
        pending.sent(id: UUID(), host: "mac-a", epoch: UUID(), binding: 1, text: text, returnKey: false, now: start)
        for _ in 0..<5 { pending.hostReplied() }
        precondition(pending.item?.state == .sending)
    }

    static func history() {
        typealias State = PendingSubmission.State
        func known(_ outcome: ReviewedInput.Outcome) -> State { .known(.init(outcome: outcome, typed: 1, total: 2)) }
        let sent: [State] = [.unknown, known(.typed), known(.typedWithReturn), known(.typedNoReturn)]
        let kept: [State] = [.sending, .notReceived, known(.stopped)] + ReviewedInput.Refusal.allCases.map { known(.refused($0)) }
        precondition(sent.allSatisfy(\.countsAsSent) && !kept.contains(where: \.countsAsSent))
    }

    static func memory() {
        func dumped(_ value: PendingSubmission) -> String {
            var output = ""
            dump(value, to: &output)
            return output
        }
        var pending = PendingSubmission()
        pending.sent(id: UUID(), host: "mac-a", epoch: UUID(), binding: 1, text: text, returnKey: true, now: start)
        pending.detached()
        precondition(dumped(pending).contains("sentinel-77ab"))
        pending.sent(id: UUID(), host: "mac-a", epoch: UUID(), binding: 1, text: "replacement", returnKey: true, now: start)
        precondition(!dumped(pending).contains("sentinel-77ab") && dumped(pending).contains("replacement"))
        pending.clear()
        precondition(pending == PendingSubmission() && !dumped(pending).contains("replacement"))
    }
}
