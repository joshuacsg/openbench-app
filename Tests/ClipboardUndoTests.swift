// A fake pasteboard and clock, plus one round trip on a private, uniquely named
// NSPasteboard. The general pasteboard is never read or written.
import AppKit
import Combine
import Foundation

@MainActor
private final class FakeBoard {
    static let plain = ["public.utf8-plain-text", "public.utf16-plain-text"]
    var count = 40
    var items: [(types: [String], text: String)] = []
    var readable = true
    var writable = true
    var reads = 0
    var afterRead: (() -> Void)?

    func copy(_ text: String, types: [String] = plain) {
        count += 1
        items = [(types, text)]
    }

    var board: ClipboardBoard {
        ClipboardBoard(changeCount: { self.count }, canRead: { self.readable }, itemTypes: { self.items.map(\.types) },
                       text: { self.reads += 1; defer { self.afterRead?() }; return self.items.first?.text },
                       replace: { self.copy($0); if !self.writable { self.items = [] }; return self.writable ? self.count : nil })
    }
}

@main
private enum ClipboardUndoTests {
    static let sentinel = "sentinel-90ce previous"

    @MainActor
    private final class Fixture {
        let mac = FakeBoard()
        let suite = "clipboard-undo-tests-\(UUID().uuidString)"
        let defaults: UserDefaults
        var time = ContinuousClock.now
        var replies: [ClipboardUndoWire.Reply] = []
        var ignored: [Int] = []
        /// The timers that remove saved text, in order. A test decides when each ends.
        private(set) var timers: [(length: Duration, end: CheckedContinuation<Void, Never>?)] = []
        private var closed = false
        private(set) var undo: ClipboardUndo!

        init(enabled: Bool = true) {
            defaults = UserDefaults(suiteName: suite)!
            undo = ClipboardUndo(board: mac.board, defaults: defaults, now: { [unowned self] in time }, sleep: { [weak self] length in
                await withCheckedContinuation { end in
                    guard let self, !self.closed else { end.resume(); return }
                    self.timers.append((length, end))
                }
            })
            if enabled { undo.setEnabled(true) }
            undo.onRestore = { [unowned self] in ignored.append($0) }
            undo.attached { [unowned self] in replies.append($0) }
        }

        /// What the bridge does for a Copy to Mac.
        func receive(_ text: String) {
            let previous = undo.candidate()
            mac.copy(text)
            undo.replaced(previous, count: mac.count)
        }

        var offer: UUID? {
            guard case .offer(let id, 120)? = replies.last else { return nil }
            return id
        }

        var holdsText: Bool {
            var output = ""
            dump(undo, to: &output)
            return output.contains(sentinel)
        }

        func request(_ id: UUID) throws {
            undo.receive(try JSONEncoder().encode(ClipboardUndoWire.Request.restore(id: id)))
        }

        /// The saved text has to go without anyone asking for it.
        func timer(_ index: Int) async {
            for _ in 0..<1_000 where timers.count <= index { await Task.yield() }
            precondition(timers.count == index + 1, "\(timers.count) timers")
        }

        func endTimer(_ index: Int) async {
            timers[index].end?.resume()
            timers[index].end = nil
            for _ in 0..<100 { await Task.yield() }
        }

        func close() {
            closed = true
            for timer in timers { timer.end?.resume() }
            timers = []
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @MainActor static func main() async throws {
        try restores()
        try newer()
        ineligible()
        try cleared()
        await forgotten()
        payloads()
        try real()
        print("Clipboard undo passed (exact restore, 100 newer copies, eligibility, expiry, revoke, payloads, private pasteboard)")
    }

    @MainActor static func restores() throws {
        let fixture = Fixture(enabled: false)
        defer { fixture.close() }
        fixture.mac.copy(sentinel)
        fixture.receive("from the phone")
        precondition(!fixture.undo.enabled && fixture.mac.reads == 0 && fixture.replies.isEmpty) // Off by default.
        fixture.undo.setEnabled(true)
        precondition(ClipboardUndo(board: fixture.mac.board, defaults: fixture.defaults).enabled)

        fixture.mac.copy(sentinel)
        fixture.receive("from the phone")
        guard let id = fixture.offer else { preconditionFailure("no offer") }
        precondition(fixture.undo.offeredUntil != nil && fixture.holdsText)
        try fixture.request(id)
        precondition(fixture.mac.items.first?.text == sentinel && fixture.replies.last == .result(id: id, outcome: .restored))
        // The bridge ignores exactly this count, so sharing sends nothing.
        precondition(fixture.ignored == [fixture.mac.count])
        var gate = CopyChangeGate()
        gate.start(at: fixture.mac.count - 1)
        gate.ignore(fixture.ignored[0])
        precondition(!gate.changed(fixture.mac.count))
        precondition(!fixture.holdsText && fixture.undo.offeredUntil == nil)
        let count = fixture.mac.count
        try fixture.request(id)
        precondition(fixture.mac.count == count && fixture.replies.last == .result(id: id, outcome: .expired))

        // One step only: the second copy saves the first copy's text.
        fixture.mac.copy(sentinel)
        fixture.receive("first")
        let first = fixture.offer!
        fixture.receive("second")
        precondition(!fixture.holdsText && fixture.replies.contains(.withdrawn(id: first)))
        precondition(fixture.undo.restore() == .restored && fixture.mac.items.first?.text == "first")

        fixture.receive("third")
        fixture.mac.writable = false
        precondition(fixture.undo.restore() == .failed && fixture.undo.restore() == .expired)
    }

    @MainActor static func newer() throws {
        for index in 0..<100 {
            let fixture = Fixture()
            defer { fixture.close() }
            fixture.mac.copy(sentinel)
            if index.isMultiple(of: 4) {
                // Between our read and our write.
                fixture.mac.afterRead = { fixture.mac.afterRead = nil; fixture.mac.copy("newer \(index)") }
                let previous = fixture.undo.candidate()
                precondition(previous == nil)
                fixture.undo.replaced(previous, count: fixture.mac.count)
                precondition(fixture.replies.isEmpty && fixture.undo.restore() == .expired)
            } else if index % 4 == 1 {
                // After the read passed, so only the count can tell.
                let previous = fixture.undo.candidate()
                fixture.mac.copy("newer \(index)")
                fixture.mac.copy("from the phone")
                fixture.undo.replaced(previous, count: fixture.mac.count)
                precondition(previous != nil && fixture.replies.isEmpty && !fixture.holdsText)
                fixture.mac.copy("newer \(index)")
            } else {
                fixture.receive("from the phone")
                let id = fixture.offer!
                for _ in 0...(index % 3) { fixture.mac.copy("newer \(index)") }
                if index % 4 == 2 { try fixture.request(id) } else { fixture.undo.restoreFromMac() }
                precondition(fixture.replies.last == .result(id: id, outcome: .newerCopy))
            }
            precondition(fixture.mac.items.first?.text == "newer \(index)" && !fixture.holdsText && fixture.ignored.isEmpty)
        }
    }

    @MainActor static func ineligible() {
        let plain = FakeBoard.plain
        let kinds: [[(types: [String], text: String)]] = [
            [(plain + ["public.rtf"], sentinel)], [(plain + ["public.html"], sentinel)],
            [(plain + ["public.file-url"], sentinel)], [(["public.png"], sentinel)],
            [(plain + ["org.nspasteboard.ConcealedType"], sentinel)],
            [(plain + ["org.nspasteboard.TransientType"], sentinel)],
            [(plain + ["org.nspasteboard.AutoGeneratedType"], sentinel)],
            [(plain, sentinel), (plain, "two")], [(plain + ["com.example.custom"], sentinel)], []
        ]
        for items in kinds {
            let fixture = Fixture()
            defer { fixture.close() }
            fixture.mac.items = items
            fixture.receive("still copies")
            precondition(fixture.mac.reads == 0 && fixture.replies.isEmpty && fixture.mac.items.first?.text == "still copies")
        }
        let large = Fixture()
        defer { large.close() }
        large.mac.copy(String(repeating: "a", count: 16 * 1024 + 1))
        large.receive("x")
        precondition(large.replies.isEmpty)
        let blocked = Fixture()
        defer { blocked.close() }
        blocked.mac.copy(sentinel)
        blocked.mac.readable = false
        blocked.receive("x")
        precondition(blocked.undo.needsAccess && blocked.mac.reads == 0 && blocked.replies.isEmpty)
        // Turning it on asks once, with someone there to answer, and keeps nothing.
        blocked.mac.copy(sentinel)
        blocked.undo.setEnabled(false)
        blocked.undo.setEnabled(true)
        precondition(blocked.mac.reads == 1 && !blocked.holdsText)
    }

    @MainActor static func cleared() throws {
        func offered(_ fixture: Fixture) -> UUID {
            fixture.mac.copy(sentinel)
            fixture.receive("from the phone")
            precondition(fixture.holdsText)
            return fixture.offer!
        }
        let late = Fixture()
        defer { late.close() }
        let id = offered(late)
        late.time = late.time.advanced(by: .seconds(120))
        try late.request(id)
        precondition(late.replies.suffix(2) == [.withdrawn(id: id), .result(id: id, outcome: .expired)])
        precondition(!late.holdsText && late.mac.items.first?.text == "from the phone")
        let inTime = offered(late)
        late.time = late.time.advanced(by: .milliseconds(119_999))
        try late.request(inTime)
        precondition(late.mac.items.first?.text == sentinel)

        let off = Fixture()
        defer { off.close() }
        let withdrawn = offered(off)
        off.undo.setEnabled(false)
        precondition(!off.holdsText && off.replies.last == .withdrawn(id: withdrawn) && !off.defaults.bool(forKey: ClipboardUndo.enabledKey))

        let revoked = Fixture()
        defer { revoked.close() }
        let access = CurrentValueSubject<Bool, Never>(true)
        revoked.undo.clear(whenRevoked: access)
        _ = offered(revoked)
        revoked.undo.detached() // A lost link alone keeps the Mac's own button.
        precondition(revoked.holdsText && revoked.undo.offeredUntil != nil)
        access.send(false)
        precondition(!revoked.holdsText && revoked.undo.offeredUntil == nil)

        let quit = Fixture()
        defer { quit.close() }
        _ = offered(quit)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        precondition(!quit.holdsText)
    }

    /// Nobody asks for a restore here, so only the timer can remove the text.
    @MainActor static func forgotten() async {
        let fixture = Fixture()
        defer { fixture.close() }
        fixture.mac.copy(sentinel)
        fixture.receive("from the phone")
        let id = fixture.offer!
        await fixture.timer(0)
        precondition(fixture.timers[0].length == .seconds(120) && fixture.holdsText)
        await fixture.endTimer(0)
        precondition(!fixture.holdsText && fixture.undo.offeredUntil == nil, "the old clipboard outlived its two minutes")
        precondition(fixture.replies == [.offer(id: id, seconds: 120), .withdrawn(id: id)])
        precondition(fixture.mac.items.first?.text == "from the phone" && fixture.ignored.isEmpty)

        // The timer of an earlier copy must not cut the next one short.
        fixture.mac.copy("something else")
        fixture.receive("second")
        await fixture.timer(1)
        fixture.mac.copy(sentinel)
        fixture.receive("third")
        await fixture.timer(2)
        await fixture.endTimer(1)
        precondition(fixture.holdsText && fixture.undo.offeredUntil != nil)
        await fixture.endTimer(2)
        precondition(!fixture.holdsText && fixture.undo.offeredUntil == nil)
    }

    @MainActor static func payloads() {
        let id = UUID()
        var all: [Data?] = [.init(), try? JSONEncoder().encode(ClipboardUndoWire.Request.restore(id: id))]
        let replies: [ClipboardUndoWire.Reply] = [.offer(id: id, seconds: 120), .withdrawn(id: id)]
            + [.restored, .newerCopy, .expired, .failed].map { .result(id: id, outcome: $0) }
        all += replies.map { try? JSONEncoder().encode($0) }
        // Including what a live session actually emitted.
        let fixture = Fixture()
        defer { fixture.close() }
        fixture.mac.copy(sentinel)
        fixture.receive("from the phone")
        fixture.undo.restoreFromMac()
        all += fixture.replies.map { try? JSONEncoder().encode($0) }
        precondition(fixture.replies.count == 2)
        for data in all {
            guard let data else { preconditionFailure("encoding") }
            precondition(data.range(of: Data("sentinel".utf8)) == nil && data.range(of: Data("from the".utf8)) == nil)
        }
    }

    @MainActor static func real() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let suite = "clipboard-undo-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let live = ClipboardBoard(board)
        let text = "Résumé — 台北 👋🏽\n\tline 2"
        board.clearContents()
        board.setString(text, forType: .string)
        guard live.canRead() else { print("  SKIP private pasteboard: reading is restricted"); return }
        let undo = ClipboardUndo(board: live, defaults: defaults)
        undo.setEnabled(true)
        let previous = undo.candidate()
        precondition(previous != nil, "types: \(live.itemTypes())")
        undo.replaced(previous, count: live.replace("from the phone"))
        precondition(board.string(forType: .string) == "from the phone" && undo.restore() == .restored)
        precondition(board.string(forType: .string).map { Array($0.utf8) } == Array(text.utf8))
    }
}
