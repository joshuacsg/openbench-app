// The real inbox, in real temporary folders, with generated files.
import Darwin
import Foundation

private struct Failure: Error, CustomStringConvertible { let description: String }
private struct Stop: Error {}

private func check(_ condition: Bool, _ message: String, line: Int = #line) throws {
    if !condition { throw Failure(description: "line \(line): \(message)") }
}

/// Deterministic contents, so a failure repeats.
private func bytes(_ count: Int, seed: UInt64 = 1) -> Data {
    var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    var data = Data(count: count)
    data.withUnsafeMutableBytes { buffer in
        for index in buffer.indices {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            buffer[index] = UInt8(truncatingIfNeeded: state)
        }
    }
    return data
}

private struct Phone {
    let id: UUID
    let name: String
    let data: Data
    let digest: Data

    init(_ name: String, _ data: Data, id: UUID = UUID()) {
        (self.id, self.name, self.data, digest) = (id, name, data, FileTransfer.digest(data))
    }

    var offer: FileSaveRequest { .offer(id: id, name: name, size: Int64(data.count), sha256: digest) }
    var query: FileSaveRequest { .query(id: id, name: name, size: Int64(data.count), sha256: digest) }

    /// Sends up to `limit` bytes. Returns the last reply.
    @discardableResult
    func send(to inbox: FileInbox, limit: Int = .max) async -> FileSaveReply? {
        var last = await inbox.handle(offer).last
        var offset = 0
        while offset < min(limit, data.count) {
            let end = min(data.count, limit, offset + FileTransfer.chunk)
            last = await inbox.handle(.chunk(id: id, offset: Int64(offset), bytes: data.subdata(in: offset..<end))).last
            guard case .ack(id, Int64(end)) = last else { return last }
            offset = end
        }
        return last
    }

    func save(to inbox: FileInbox) async -> FileSaveReply? {
        let last = await send(to: inbox)
        if case .receipt = last { return last }
        return await inbox.handle(.finish(id: id)).last
    }
}

private extension FileSaveReply {
    var savedName: String? { if case .receipt(_, .saved, let name, _) = self { name } else { nil } }
    var failure: FileSaveFailure? { if case .receipt(_, .notSaved, _, let reason) = self { reason } else { nil } }
    var state: FileReceipt? { if case .receipt(_, let state, _, _) = self { state } else { nil } }
}

@main
private enum FileInboxTests {
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-\(UUID().uuidString)")

    static func main() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try names()
        try window()
        try await sizes()
        try await interruptions()
        try await crashes()
        try await hostileNames()
        try await rules()
        try await badFolders()
        try await fullDisk()
        try await otherDisks()
        print("File inbox passed (20 sizes, 45 interruptions, 24 hostile names, full disk, replaced folder, ExFAT refused, FAT32 saved)")
    }

    static func place(_ name: String) throws -> (folder: ApprovedFolder, journal: URL) {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard let folder = ApprovedFolder(url) else { throw Failure(description: "folder") }
        return (folder, root.appendingPathComponent("\(name).json"))
    }

    static func contents(_ folder: ApprovedFolder) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    static func names() throws {
        let cases: [(String, String)] = [
            ("../../etc/passwd", "passwd"), ("..", "File"), ("", "File"), ("/", "File"), ("...", "File"),
            (".hidden", "hidden"), ("a:b/c:d.txt", "cd.txt"), ("tab\tline\n.txt", "tabline.txt"),
            ("nul\0.pdf", "nul.pdf"), ("  spaced.pdf ", "spaced.pdf"), ("photo\u{202E}gpj.exe", "photogpj.exe"),
            ("x/\u{0338}y", "\u{0338}y"), ("👩‍👩‍👧.png", "👩‍👩‍👧.png"),
        ]
        for (raw, expected) in cases {
            try check(SafeFileName.clean(raw) == expected, "\(raw.debugDescription) became \(SafeFileName.clean(raw).debugDescription)")
        }
        let long = SafeFileName.clean(String(repeating: "é", count: 200) + ".pdf")
        try check(long.utf8.count <= 255 && long.hasSuffix(".pdf"), "long name lost its extension")
        let numbered = SafeFileName.numbered(long, 12)
        try check(numbered.utf8.count <= 255 && numbered.hasSuffix(" 12.pdf"), "long numbered name")
        try check(SafeFileName.numbered("Report.pdf", 2) == "Report 2.pdf" && SafeFileName.numbered("README", 3) == "README 3", "numbering")
    }

    static func window() throws {
        var window = FileSendWindow(size: Int64(FileTransfer.chunk * 10 + 5))
        let start = ContinuousClock.now
        try check(window.next(now: start) != nil && window.next(now: start) == nil, "must start with one chunk")
        try check(!window.acknowledge(1, now: start), "invented acknowledgement accepted")
        for _ in 0..<6 {
            try check(window.acknowledge(window.acknowledged + Int64(FileTransfer.chunk), now: start), "acknowledgement")
            while window.next(now: start) != nil {}
        }
        try check(window.limit == FileTransfer.window &&
                  window.sent - window.acknowledged <= Int64(FileTransfer.window * FileTransfer.chunk), "window exceeded")
        _ = window.acknowledge(window.acknowledged + Int64(FileTransfer.chunk), now: start.advanced(by: .seconds(1)))
        try check(window.limit == FileTransfer.window - 1, "slow link did not narrow the window")
        while !window.complete {
            _ = window.acknowledge(min(window.size, window.acknowledged + Int64(FileTransfer.chunk)), now: start)
            while window.next(now: start) != nil {}
        }
        try check(window.sent == window.size && window.next() == nil, "last short chunk")
    }

    static func sizes() async throws {
        let (folder, journal) = try place("sizes")
        let inbox = FileInbox(journal: journal, folder: folder)
        let chunk = FileTransfer.chunk
        let sizes = [0, 1, 2, 511, 4_096, chunk - 1, chunk, chunk + 1, chunk * 2, chunk * 4 - 1, chunk * 4, chunk * 4 + 1,
                     100_000, 250_000, 500_000, 1_000_000, 1_048_577, 3_000_000, 10_485_760, Int(FileTransfer.saveLimit)]
        try check(sizes.count == 20, "size list")
        for (index, size) in sizes.enumerated() {
            // Every other file has the same name, so clashes are part of the run.
            let phone = Phone(index.isMultiple(of: 2) ? "Report.pdf" : "Data \(index).bin", bytes(size, seed: UInt64(index + 1)))
            let reply = await phone.save(to: inbox)
            guard let name = reply?.savedName else { throw Failure(description: "\(size) bytes: \(String(describing: reply))") }
            let saved = try Data(contentsOf: folder.url.appendingPathComponent(name))
            try check(FileTransfer.digest(saved) == phone.digest, "\(size) bytes differ")
        }
        let files = try contents(folder)
        try check(files.count == 20 && files.contains("Report 10.pdf") && !files.contains { $0.hasPrefix(".") }, "\(files)")
        let info = try FileManager.default.attributesOfItem(atPath: folder.path + "/Report.pdf")
        try check((info[.posixPermissions] as? Int ?? 0) & 0o111 == 0, "saved file is executable")
        try check(getxattr(folder.path + "/Report.pdf", "com.apple.quarantine", nil, 0, 0, 0) > 0, "no quarantine mark")
    }

    /// The link drops at the first, middle and last byte, and after the last byte. Five times each.
    static func interruptions() async throws {
        let (folder, journal) = try place("interruptions")
        var expected = 0
        let size = FileTransfer.chunk * 3 + 7
        for round in 0..<5 {
            for limit in [0, 1, size / 2, size - 1, size] {
                let inbox = FileInbox(journal: journal, folder: folder)
                let phone = Phone("Clip.mov", bytes(size, seed: UInt64(round * 10 + 1)))
                await phone.send(to: inbox, limit: limit)
                try check(try contents(folder).filter { $0.hasSuffix(".part") }.count == 1, "no partial file while receiving")
                let answers = await inbox.interrupt(.disconnected)
                try check(answers.last?.failure == .disconnected, "interruption at \(limit)")
                let asked = await inbox.handle(phone.query).last
                try check(asked?.failure == .disconnected, "query after \(limit) bytes: \(String(describing: asked))")
                try check(try contents(folder).count == expected, "left something behind after \(limit) bytes")
            }
            // A finish that reached the Mac commits even though nobody hears the receipt.
            let inbox = FileInbox(journal: journal, folder: folder)
            let phone = Phone("Clip.mov", bytes(size, seed: UInt64(round * 10 + 1)))
            let name = await phone.save(to: inbox)?.savedName
            expected += 1
            let relaunched = FileInbox(journal: journal, folder: folder)
            await relaunched.recover()
            let asked = await relaunched.handle(phone.query).last
            try check(name != nil && asked?.savedName == name, "lost receipt")
            let repeated = await phone.save(to: relaunched)
            try check(repeated?.savedName == name, "a repeated offer must return the recorded result")
            try check(try contents(folder).count == expected, "duplicate file")
        }
        // Without any journal the file itself answers, so a retry isn't needed.
        try FileManager.default.removeItem(at: journal)
        let blank = FileInbox(journal: journal, folder: folder)
        let phone = Phone("Clip.mov", bytes(size, seed: 31))
        try check(await blank.handle(phone.query).last?.savedName == "Clip 4.mov", "hash check without a journal")
        let other = Phone("Clip.mov", bytes(size, seed: 99))
        try check(await blank.handle(other.query).last?.state == .notSaved, "different contents reported as saved")
    }

    /// The Mac stops between syncing, journaling, renaming and answering.
    static func crashes() async throws {
        let (folder, journal) = try place("crashes")
        var expected = 0
        for round in 0..<5 {
            for step in [FileInbox.Step.synced, .journaled, .renamed] {
                let phone = Phone("Log.txt", bytes(70_000, seed: UInt64(round * 7 + expected + 2)))
                let dying = FileInbox(journal: journal, folder: folder, checkpoint: { reached in
                    if reached == step { throw Stop() }
                })
                try check(await phone.save(to: dying) == nil, "answered after a crash")
                let relaunched = FileInbox(journal: journal, folder: folder)
                await relaunched.recover()
                try check(try !contents(folder).contains { $0.hasSuffix(".part") }, "partial file after restart")
                let state = await relaunched.handle(phone.query).last?.state
                expected += 1
                if step == .renamed {
                    try check(state == .saved, "published file reported as \(String(describing: state))")
                } else {
                    try check(state == .notSaved, "unpublished file reported as \(String(describing: state))")
                    let again = Phone(phone.name, phone.data)
                    try check(await again.save(to: relaunched)?.savedName != nil, "retry after a crash")
                }
                try check(try contents(folder).count == expected, "\(step): expected \(expected), found \(try contents(folder))")
            }
        }
    }

    static func hostileNames() async throws {
        let (folder, journal) = try place("names")
        let outside = root.appendingPathComponent("outside.txt")
        try Data("untouched".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(atPath: folder.path + "/link.txt", withDestinationPath: outside.path)
        try FileManager.default.createDirectory(atPath: folder.path + "/taken.txt", withIntermediateDirectories: false)
        let inbox = FileInbox(journal: journal, folder: folder)
        let names = ["../x", "../../outside.txt", "/etc/hosts", "link.txt", "taken.txt", String(repeating: "n", count: 300) + ".txt",
                     "🧑‍🚀🚀.txt", "\u{202E}txt.exe", "\u{200F}\u{200E}", "....", ".", "..", "", "a/b/../../c", "~/x", "%2e%2e%2fx",
                     "-rf", "$(id)", "back\\slash", "new\nline", "\0", ".fastport-\(UUID().uuidString).part", "CON", "x/."]
        for (index, name) in names.enumerated() {
            let reply = await Phone(name, bytes(100, seed: UInt64(index + 1))).save(to: inbox)
            try check(reply?.savedName != nil, "\(name.debugDescription): \(String(describing: reply))")
        }
        let saved = try contents(folder)
        try check(saved.count == names.count + 2 && !saved.contains { $0.hasPrefix(".") }, "\(saved)")
        try check(saved.contains("link 2.txt") && saved.contains("taken 2.txt"), "a link or folder was reused")
        try check(try Data(contentsOf: outside) == Data("untouched".utf8), "wrote through a link")
        let siblings = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        try check(!siblings.contains("x") && !siblings.contains("c"), "escaped the folder: \(siblings)")
    }

    static func rules() async throws {
        let (folder, journal) = try place("rules")
        let clock = Date()
        let inbox = FileInbox(journal: journal, folder: folder, now: { clock })
        let phone = Phone("a.txt", bytes(10))
        func offer(_ size: Int64, _ digest: Data) async -> FileSaveFailure? {
            await inbox.handle(.offer(id: UUID(), name: "a", size: size, sha256: digest)).last?.failure
        }
        try check(await offer(FileTransfer.saveLimit + 1, phone.digest) == .tooLarge, "size limit")
        try check(await offer(-1, phone.digest) == .tooLarge, "negative size")
        try check(await offer(1, Data()) == .damaged, "missing checksum")
        // A chunk that skips, repeats, overflows or is empty ends the transfer.
        for (offset, count) in [(1, 5), (0, 11), (0, 0), (-1, 5)] {
            let one = Phone("a.txt", bytes(10))
            _ = await inbox.handle(one.offer)
            let reply = await inbox.handle(.chunk(id: one.id, offset: Int64(offset), bytes: bytes(count))).last
            try check(reply?.failure == .damaged, "bad chunk at \(offset)")
        }
        // Finished early, then with the wrong contents.
        let early = Phone("a.txt", bytes(10))
        _ = await inbox.handle(early.offer)
        try check(await inbox.handle(.finish(id: early.id)).last?.failure == .damaged, "early finish")
        let id = UUID()
        _ = await inbox.handle(.offer(id: id, name: "a.txt", size: 10, sha256: FileTransfer.digest(bytes(10, seed: 5))))
        _ = await inbox.handle(.chunk(id: id, offset: 0, bytes: bytes(10, seed: 6)))
        try check(await inbox.handle(.finish(id: id)).last?.failure == .damaged, "wrong checksum")
        try check(try contents(folder).isEmpty, "refused files left something behind")
        // One at a time. The first is unaffected.
        await phone.send(to: inbox)
        try check(await inbox.handle(Phone("b.txt", bytes(3)).offer).last?.failure == .busy, "second transfer")
        try check(await inbox.handle(.finish(id: phone.id)).last?.savedName == "a.txt", "first transfer")
        let reused = Phone("a.txt", bytes(11), id: phone.id)
        try check(await inbox.handle(reused.offer).last?.failure == .conflict, "same ID with other contents")
        try check(await inbox.handle(reused.query).last?.failure == .conflict, "query with other contents")
        // Turning it off in the middle removes the partial file.
        let late = Phone("c.txt", bytes(50_000))
        await late.send(to: inbox, limit: 40_000)
        try check(await inbox.use(nil).last?.failure == .off, "turned off")
        try check(try contents(folder) == ["a.txt"], "partial file after turning off")
        try check(await inbox.handle(Phone("d.txt", bytes(3)).offer).last?.failure == .off, "offer while off")
        try check(await inbox.handle(Phone("d.txt", bytes(3)).query).last?.state == .unknown, "guessed without a folder")
        // The journal forgets after a week, but the file still answers.
        let later = FileInbox(journal: journal, folder: folder, now: { clock.addingTimeInterval(8 * 86_400) })
        await later.recover()
        try check(await later.handle(phone.query).last?.savedName == "a.txt", "after the journal expired")
    }

    static func badFolders() async throws {
        let (folder, journal) = try place("moved")
        let inbox = FileInbox(journal: journal, folder: folder)
        let phone = Phone("a.txt", bytes(40_000))
        await phone.send(to: inbox)
        // Swapped for another folder while the bytes arrived.
        let away = folder.path + "-away"
        try FileManager.default.moveItem(atPath: folder.path, toPath: away)
        try FileManager.default.createDirectory(atPath: folder.path, withIntermediateDirectories: false)
        try check(await inbox.handle(.finish(id: phone.id)).last?.failure == .folder, "replaced folder accepted")
        try check(try FileManager.default.contentsOfDirectory(atPath: away).isEmpty && contents(folder).isEmpty, "wrote to a replaced folder")
        try check(await inbox.handle(Phone("b.txt", bytes(3)).offer).last?.failure == .folder, "offer to a replaced folder")
        // Swapped for a link to the approved folder.
        try FileManager.default.removeItem(atPath: folder.path)
        try FileManager.default.createSymbolicLink(atPath: folder.path, withDestinationPath: away)
        var usable = await inbox.usable
        try check(await inbox.handle(Phone("b.txt", bytes(3)).offer).last?.failure == .folder && !usable, "followed a link")
        try FileManager.default.removeItem(atPath: folder.path)
        try check(await inbox.handle(Phone("b.txt", bytes(3)).offer).last?.failure == .folder, "missing folder")
        try FileManager.default.moveItem(atPath: away, toPath: folder.path)
        try check(await Phone("b.txt", bytes(3)).save(to: inbox)?.savedName == "b.txt", "the approved folder came back")
        chmod(folder.path, 0o555)
        usable = await inbox.usable
        try check(await inbox.handle(Phone("c.txt", bytes(3)).offer).last?.failure == .folder && !usable, "read-only folder")
        chmod(folder.path, 0o755)
    }

    /// A 4 MiB disk image, attached without showing it in Finder.
    static func fullDisk() async throws {
        let image = root.appendingPathComponent("small.dmg").path
        let mount = root.appendingPathComponent("small", isDirectory: true)
        try run("/usr/bin/hdiutil", "create", "-quiet", "-size", "4m", "-fs", "HFS+", "-volname", "small", image)
        try run("/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image)
        defer { try? run("/usr/bin/hdiutil", "detach", "-quiet", "-force", mount.path) }
        guard let folder = ApprovedFolder(mount) else { throw Failure(description: "disk image folder") }
        let inbox = FileInbox(journal: root.appendingPathComponent("small.json"), folder: folder)
        try check(await inbox.handle(Phone("big.bin", bytes(3_500_000)).offer).last?.failure == .space, "offer larger than the disk")
        // Fits when offered. Something else then fills the disk.
        let phone = Phone("late.bin", bytes(1_500_000))
        await phone.send(to: inbox, limit: 100_000)
        let filler = open(mount.path + "/filler", O_WRONLY | O_CREAT, 0o600)
        let block = [UInt8](repeating: 7, count: 65_536)
        while write(filler, block, block.count) > 0 {}
        while write(filler, block, 512) > 0 {}
        close(filler)
        var reply: FileSaveReply?
        var offset = 100_000
        while offset < phone.data.count {
            let end = min(phone.data.count, offset + FileTransfer.chunk)
            reply = await inbox.handle(.chunk(id: phone.id, offset: Int64(offset), bytes: phone.data.subdata(in: offset..<end))).last
            guard case .ack = reply else { break }
            offset = end
        }
        if case .ack = reply { reply = await inbox.handle(.finish(id: phone.id)).last }
        try check(reply?.failure == .space, "full disk: \(String(describing: reply))")
        let left = try contents(folder).filter { !$0.hasPrefix(".") || $0.hasPrefix(".fastport") }
        try check(left == ["filler"], "full disk left \(left)")
    }

    /// ExFAT can't refuse a rename over an existing file. That has to be said before any byte is sent.
    static func otherDisks() async throws {
        for (format, works) in [("ExFAT", false), ("MS-DOS FAT32", true)] {
            let image = root.appendingPathComponent("\(format).dmg").path
            let mount = root.appendingPathComponent(format, isDirectory: true)
            try run("/usr/bin/hdiutil", "create", "-quiet", "-size", "40m", "-fs", format, "-volname", "other", image)
            try run("/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image)
            defer { try? run("/usr/bin/hdiutil", "detach", "-quiet", "-force", mount.path) }
            guard let folder = ApprovedFolder(mount) else { throw Failure(description: "\(format) folder") }
            let inbox = FileInbox(journal: root.appendingPathComponent("\(format).json"), folder: folder)
            let usable = await inbox.usable
            try check(usable == works && folder.savesSafely == works, "\(format) usable: \(usable)")
            let phone = Phone("a.txt", bytes(100_000))
            if works {
                try check(await phone.save(to: inbox)?.savedName == "a.txt", "\(format) save")
                try check(await Phone("a.txt", bytes(9)).save(to: inbox)?.savedName == "a 2.txt", "\(format) name clash")
                try check(try Data(contentsOf: mount.appendingPathComponent("a.txt")) == phone.data, "\(format) replaced a file")
            } else {
                try check(await inbox.handle(phone.offer) == [.receipt(id: phone.id, state: .notSaved, name: nil, reason: .folder)],
                          "\(format) accepted an offer it can't finish")
            }
            let left = try contents(folder).filter { !$0.hasPrefix(".") || $0.hasPrefix(".fastport") }
            try check(left == (works ? ["a 2.txt", "a.txt"] : []), "\(format) left \(left)")
        }
    }

    static func run(_ tool: String, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try check(process.terminationStatus == 0, "\(tool) \(arguments.first ?? "") exited \(process.terminationStatus)")
    }
}
