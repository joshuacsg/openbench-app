// The phone's real queue, against a scripted Mac.
import Foundation

private struct Failure: Error, CustomStringConvertible { let description: String }

private func check(_ condition: Bool, _ message: String, line: Int = #line) throws {
    if !condition { throw Failure(description: "line \(line): \(message)") }
}

@main @MainActor
private enum FileSaverTests {
    static var sent: [FileSaveRequest] = []

    static var offers: [UUID] {
        sent.compactMap { if case .offer(let id, _, _, _) = $0 { id } else { nil } }
    }

    static func main() async throws {
        try await withdrawn()
        try await metered()
        try await checking()
        try await laterReason()
        print("File saver passed (stopped on the Mac, folder withdrawn, changed and unusable, metered retry)")
    }

    static func saver() throws -> FileSaver {
        sent = []
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("saver-\(UUID().uuidString)").path
        let saver = FileSaver(defaults: UserDefaults(suiteName: path)!)
        saver.open(mac: "mac")
        saver.send = { sent.append($0); return true }
        try answer(saver, .folder(name: "Inbox", usable: true))
        return saver
    }

    static func answer(_ saver: FileSaver, _ reply: FileSaveReply) throws {
        saver.receive(try JSONEncoder().encode(reply))
    }

    static func offered(_ count: Int) async throws {
        for _ in 0..<1_000 where offers.count < count { try await Task.sleep(for: .milliseconds(5)) }
        try check(offers.count == count, "\(offers.count) offers instead of \(count)")
    }

    /// Time for an offer that must not come.
    static func settle() async throws { try await Task.sleep(for: .milliseconds(200)) }

    static func three(_ saver: FileSaver) async throws {
        saver.save((1...3).map { (UUID(), "\($0).txt", Data("file \($0)".utf8)) })
        try await offered(1)
        try check(saver.busy, "queue")
    }

    /// Nothing waits for a folder the person did not agree to.
    static func withdrawn() async throws {
        let cases: [(change: FileSaveReply, receipt: FileSaveFailure?, waiting: FileSaveFailure)] = [
            (.folder(name: nil, usable: false), .off, .off),
            (.folder(name: "Other", usable: true), .folder, .folder),
            (.folder(name: "Inbox", usable: false), nil, .folder),
            // View only: the Mac no longer answers offers, so none may wait for it.
            (.folder(name: "Inbox", usable: true), .blocked, .blocked),
            // The Mac had already answered the first file when the owner chose again.
            (.folder(name: nil, usable: false), nil, .off),
            (.folder(name: "Other", usable: true), nil, .stopped),
        ]
        for (change, receipt, waiting) in cases {
            let saver = try saver()
            try await three(saver)
            if let receipt { try answer(saver, .receipt(id: offers[0], state: .notSaved, name: nil, reason: receipt)) }
            try answer(saver, change)
            try check(!saver.busy, "\(change): still busy")
            let states = saver.entries.dropFirst().map(\.state)
            try check(states == [.failed(waiting), .failed(waiting)], "\(change): \(states)")
            try answer(saver, .folder(name: "Later", usable: true))
            try await settle()
            try check(offers.count == 1, "\(change): sent to a folder nobody agreed to")
            // The person can still send it, now that the button names the new folder.
            try check(saver.canRetry(saver.entries[2]) && saver.retry(saver.entries[2].id, metered: false), "retry")
            try await offered(2)
        }
        // Stop in the Mac's menu ends the rest of the files too, with the folder still on.
        let stopped = try saver()
        try await three(stopped)
        try answer(stopped, .receipt(id: offers[0], state: .notSaved, name: nil, reason: .stopped))
        try await settle()
        try check(stopped.entries.allSatisfy { $0.state == .failed(.stopped) } && offers.count == 1, "kept sending after the Mac's Stop")
        try check(stopped.retry(stopped.entries[1].id, metered: false), "retry after the Mac's Stop")
        try await offered(2)
        // The same folder announced again changes nothing.
        let saver = try saver()
        try await three(saver)
        try answer(saver, .folder(name: "Inbox", usable: true))
        try check(saver.entries.dropFirst().allSatisfy { $0.state == .waiting }, "the same folder stopped the queue")
    }

    /// A reason from a newer Mac still ends the transfer.
    static func laterReason() async throws {
        let saver = try saver()
        saver.save([(UUID(), "a.txt", Data("a".utf8))])
        try await offered(1)
        let known = FileSaveReply.receipt(id: offers[0], state: .notSaved, name: nil, reason: .blocked)
        let text = String(decoding: try JSONEncoder().encode(known), as: UTF8.self)
        try check(text.contains("\"blocked\""), text)
        saver.receive(Data(text.replacingOccurrences(of: "\"blocked\"", with: "\"notYetInvented\"").utf8))
        try check(!saver.busy && saver.entries.first?.state == .failed(.failed), "\(saver.entries)")
        let refusal = try JSONDecoder().decode([FileRefusal].self, from: Data("[\"blocked\",\"notYetInvented\"]".utf8))
        try check(refusal == [.blocked, .unreadable], "\(refusal)")
    }

    /// Sending the whole file again needs the same consent as the first time.
    static func metered() async throws {
        let saver = try saver()
        saver.save([(UUID(), "a.txt", Data("a".utf8))])
        try await offered(1)
        saver.receive(nil)
        try answer(saver, .folder(name: "Inbox", usable: true))
        guard let entry = saver.entries.first, entry.state == .failed(.disconnected) else { throw Failure(description: "\(saver.entries)") }
        try check(!saver.retry(entry.id, metered: true), "no question on a metered connection")
        try await settle()
        try check(offers.count == 1 && saver.entries.first == entry, "sent before the answer")
        try check(saver.retry(entry.id, metered: false), "after the answer")
        try await offered(2)
    }

    /// A check that would continue with a new transfer must not continue into another folder.
    static func checking() async throws {
        let saver = try saver()
        let contents = Data("a".utf8)
        saver.save([(UUID(), "a.txt", contents)])
        try await offered(1)
        let id = offers[0]
        try answer(saver, .accept(id: id))
        try answer(saver, .ack(id: id, offset: 1))
        try check(sent.last == .finish(id: id), "finish")
        saver.receive(nil)
        try check(saver.entries.first?.state == .unknown, "unknown")
        try answer(saver, .folder(name: "Inbox", usable: true))
        saver.save([(UUID(), "a.txt", contents)])
        for _ in 0..<1_000 where saver.entries.first?.state != .checking { try await Task.sleep(for: .milliseconds(5)) }
        try answer(saver, .folder(name: "Other", usable: true))
        try answer(saver, .receipt(id: id, state: .notSaved, name: nil, reason: .disconnected))
        try await settle()
        try check(offers.count == 1 && saver.entries.first?.state == .failed(.disconnected), "\(saver.entries)")
    }
}
