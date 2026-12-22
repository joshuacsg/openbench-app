// No event is posted: every Mac effect is a closure that writes to a log.
import Foundation

@main
@MainActor
private enum DragCancelTests {
    static func main() async {
        await testOrder()
        await testRefusals()
        await testRetry()
        await testViewer()
        await testUnanswered()
        await testLinkClosed()
        testPayloads()
        print("Drag cancel checks passed")
    }

    static func testOrder() async {
        let mac = FakeMac()
        for _ in 0..<100 {
            mac.held = true
            mac.log.removeAll()
            let reply = await mac.ask(.cancel)
            precondition(reply?.result == .sent)
            precondition(mac.log == ["escape", "wait", "release"], "Got \(mac.log)")
        }
    }

    static func testRefusals() async {
        let mac = FakeMac()
        func refused(_ expected: DragCancelReply.Result) async {
            let reply = await mac.ask(.cancel)
            precondition(reply?.result == expected && mac.log.isEmpty, "\(expected): \(mac.log)")
        }
        mac.held = false
        await refused(.notDragging)
        mac.held = true
        mac.front = "com.apple.Safari"
        await refused(.unsupported)
        mac.front = nil
        await refused(.unsupported)
        mac.trusted = false
        await refused(.permission)
        let check = await mac.ask(.check)
        precondition(check?.result == .permission && mac.log.isEmpty)
        mac.trusted = true
        mac.front = "com.apple.finder"
        mac.escapes = false
        let failed = await mac.ask(.cancel)
        precondition(failed?.result == .unsupported && mac.log == ["escape failed"], "Never release without Escape")
        mac.log.removeAll()
        let allowed = await mac.ask(.check)
        precondition(allowed?.result == .supported && mac.log.isEmpty, "A check posts nothing")
    }

    static func testRetry() async {
        let mac = FakeMac()
        let id = UUID()
        let first = await mac.ask(.cancel, id: id)
        mac.held = false
        mac.front = "com.apple.Safari"
        let count = mac.log.count
        let second = await mac.ask(.cancel, id: id)
        precondition(first?.result == .sent && second == first && mac.log.count == count)

        // A duplicate that arrives during the wait posts nothing either.
        mac.held = true
        mac.front = "com.apple.finder"
        mac.log.removeAll()
        let request = DragCancelRequest(op: .cancel, id: UUID())
        var replies = [DragCancelReply]()
        mac.host.handle(request) { replies.append($0) }
        mac.host.handle(request) { replies.append($0) }
        // Losing the viewer now must not leave the button down.
        mac.host.detached()
        await settle()
        precondition(mac.log == ["escape", "wait", "release"] && replies.count == 1)
    }

    /// The production viewer state against the production Mac feature.
    static func testViewer() async {
        let mac = FakeMac(), viewer = Viewer()
        viewer.connect(mac)
        viewer.trial.lockEngaged()
        await settle()
        precondition(viewer.trial.phase == .hidden && viewer.asked.isEmpty, "Off by default")

        viewer.trial.enabled = true
        viewer.trial.lockEngaged()
        await settle()
        precondition(viewer.trial.phase == .offered)
        viewer.trial.cancel()
        await settle()
        precondition(mac.log == ["escape", "wait", "release"])
        precondition(viewer.releases == 1 && viewer.outcomes == [.sent] && viewer.trial.phase == .hidden)

        // Finder left the front after the check. Keep holding.
        viewer.reset(); mac.log.removeAll()
        viewer.trial.lockEngaged()
        await settle()
        mac.front = "com.apple.Safari"
        viewer.trial.cancel()
        await settle()
        precondition(mac.log.isEmpty && viewer.releases == 0 && viewer.outcomes == [.unsupported])
        precondition(viewer.trial.phase == .offered)
        // It came back, and the next try is a new request.
        mac.front = "com.apple.finder"
        viewer.trial.cancel()
        await settle()
        precondition(viewer.releases == 1 && viewer.outcomes.last == .sent)
        let cancels = viewer.asked.filter { $0.op == .cancel }.map(\.id)
        precondition(Set(cancels).count == cancels.count)

        viewer.reset(); mac.log.removeAll()
        viewer.trial.lockEngaged()
        await settle()
        mac.held = false
        viewer.trial.cancel()
        await settle()
        precondition(mac.log.isEmpty && viewer.releases == 1 && viewer.outcomes == [.notDragging])

        // Dropping the item, or cancelInput(), withdraws the offer.
        viewer.reset(); mac.held = true
        viewer.trial.lockEngaged()
        await settle()
        viewer.trial.lockEnded()
        viewer.trial.cancel()
        await settle()
        precondition(viewer.trial.phase == .hidden && viewer.outcomes.isEmpty && viewer.releases == 0 && mac.log.isEmpty)
    }

    static func testUnanswered() async {
        let mac = FakeMac(), viewer = Viewer()
        viewer.connect(mac)
        viewer.trial.enabled = true
        viewer.trial.lockEngaged()
        await settle()
        viewer.withhold = true
        viewer.trial.cancel()
        precondition(viewer.trial.phase == .canceling && viewer.outcomes.isEmpty)
        await settle()
        precondition(viewer.slept.last == .seconds(1) && viewer.outcomes == [.unanswered])
        precondition(viewer.releases == 0 && viewer.trial.phase == .offered, "Still holding after one second")
        precondition(mac.log == ["escape", "wait", "release"])
        // The retry only collects the first answer.
        viewer.withhold = false
        viewer.trial.cancel()
        await settle()
        precondition(mac.log.count == 3 && viewer.releases == 1 && viewer.outcomes == [.unanswered, .sent])
    }

    static func testLinkClosed() async {
        let mac = FakeMac(), viewer = Viewer()
        viewer.connect(mac)
        viewer.trial.enabled = true
        viewer.trial.lockEngaged()
        await settle()
        viewer.withhold = true
        viewer.trial.cancel()
        viewer.trial.linkClosed()
        precondition(viewer.outcomes == [.unanswered] && viewer.releases == 0 && viewer.trial.phase == .hidden)

        // An older or unpaired Mac refuses the send. The button never appears.
        let old = Viewer()
        old.trial.enabled = true
        old.trial.send = { _ in false }
        old.limit = 3
        old.trial.lockEngaged()
        await settle()
        precondition(old.trial.phase == .hidden && old.releases == 0 && old.outcomes.isEmpty)
        old.trial.lockEnded()
    }

    static func testPayloads() {
        let request = DragCancelRequest(op: .cancel, id: UUID())
        let bytes = try! JSONEncoder().encode(request)
        precondition(CompanionMessage.validFeature(HostDragCancel.name, bytes) && HostDragCancel.name == "drag.cancel")
        precondition((try? JSONDecoder().decode(DragCancelRequest.self, from: bytes)) == request)
        precondition((try? JSONDecoder().decode(DragCancelReply.self, from: Data(#"{"id":1}"#.utf8))) == nil)
    }

    static func settle() async { for _ in 0..<60 { await Task.yield() } }

    @MainActor
    final class FakeMac {
        var trusted = true
        var front: String? = "com.apple.finder"
        var held = true
        var escapes = true
        var log = [String]()
        private(set) var host: HostDragCancel!

        init() {
            host = HostDragCancel(system: .init(
                trusted: { [unowned self] in trusted }, frontmost: { [unowned self] in front },
                leftButtonDown: { [unowned self] in held },
                postEscape: { [unowned self] in log.append(escapes ? "escape" : "escape failed"); return escapes },
                releaseLeftButton: { [unowned self] in log.append("release"); return true },
                settle: { [unowned self] in log.append("wait"); await Task.yield() }))
        }

        func ask(_ op: DragCancelRequest.Operation, id: UUID = UUID()) async -> DragCancelReply? {
            var reply: DragCancelReply?
            host.handle(DragCancelRequest(op: op, id: id)) { reply = $0 }
            await DragCancelTests.settle()
            return reply
        }
    }

    @MainActor
    final class Viewer {
        let trial = DragCancel()
        var asked = [DragCancelRequest]()
        var outcomes = [DragCancel.Outcome]()
        var releases = 0
        var slept = [Duration]()
        var withhold = false
        var limit = Int.max

        init() {
            trial.onOutcome = { [unowned self] in outcomes.append($0) }
            trial.release = { [unowned self] in releases += 1 }
            trial.sleep = { [unowned self] in
                slept.append($0)
                if slept.count >= limit { throw CancellationError() }
                for _ in 0..<20 { try Task.checkCancellation(); await Task.yield() }
            }
        }

        func connect(_ mac: FakeMac) {
            trial.send = { [unowned self] request in
                asked.append(request)
                mac.host.handle(request) { reply in
                    if !self.withhold { self.trial.receive(reply) }
                }
                return true
            }
        }

        func reset() { outcomes.removeAll(); releases = 0 }
    }
}
