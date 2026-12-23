// Saves files from the paired viewer into one folder the Mac's owner chose.
import CryptoKit
import Darwin
import Foundation

/// A folder the owner picked. Its identity is checked again on every use, so a
/// folder that was moved, replaced or swapped for a link is refused.
struct ApprovedFolder: Codable, Equatable, Sendable {
    let path: String
    let inode: UInt64
    let volume: UUID?

    var name: String { FileManager.default.displayName(atPath: path) }
    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    init?(_ url: URL) {
        guard let resolved = realpath(url.path, nil) else { return nil }
        path = String(cString: resolved)
        free(resolved)
        guard let fd = Self.descriptor(path) else { return nil }
        defer { close(fd) }
        guard let identity = Self.identity(fd) else { return nil }
        (inode, volume) = identity
    }

    /// The caller closes the descriptor.
    func open() throws(FileSaveFailure) -> Int32 {
        guard let fd = Self.descriptor(path) else { throw .folder }
        guard let identity = Self.identity(fd), identity == (inode, volume) else { close(fd); throw .folder }
        return fd
    }

    /// Whether the disk can refuse a rename that would replace a file. ExFAT can't,
    /// so nothing could be saved there without risking the owner's own files. Try
    /// it: FAT32 can, although it does not report the capability.
    static func renamesSafely(_ fd: Int32) -> Bool {
        let (from, to) = (FileInbox.part(UUID()), FileInbox.part(UUID()))
        let file = openat(fd, from, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        // A full disk is reported as such when a file is offered.
        guard file >= 0 else { return errno == ENOSPC || errno == EDQUOT }
        close(file)
        let moved = renameatx_np(fd, from, fd, to, UInt32(RENAME_EXCL)) == 0
        unlinkat(fd, moved ? to : from, 0)
        return moved
    }

    var savesSafely: Bool {
        guard let fd = try? open() else { return false }
        defer { close(fd) }
        return Self.renamesSafely(fd)
    }

    private static func descriptor(_ path: String) -> Int32? {
        // No component may be a link: the path was resolved when it was chosen.
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        return fd >= 0 ? fd : nil
    }

    private static func identity(_ fd: Int32) -> (UInt64, UUID?)? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        // Device numbers change across restarts. The volume's UUID does not.
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_UUID)
        var answer = [UInt8](repeating: 0, count: 20)
        guard fgetattrlist(fd, &request, &answer, answer.count, 0) == 0 else { return (info.st_ino, nil) }
        let id = answer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: uuid_t.self) }
        return (info.st_ino, UUID(uuid: id))
    }
}

/// Receives one file at a time. A file is visible under its real name only
/// after every byte was written, synced and read back with the right checksum.
actor FileInbox {
    struct Record: Codable, Equatable, Sendable {
        enum State: String, Codable, Sendable { case committing, saved, notSaved }
        let id: UUID
        let size: Int64
        let sha256: Data
        var state: State
        var name: String?
        var inode: UInt64?
        var reason: FileSaveFailure?
        var date: Date
    }

    /// Points where tests stop the process. A throw abandons the work as a crash would.
    enum Step: Sendable { case synced, journaled, renamed }
    struct Interrupted: Error {}

    private struct Incoming {
        let id: UUID
        let name: String
        let size: Int64
        let sha256: Data
        let folder: Int32
        let file: Int32
        var received: Int64 = 0
        var part: String { FileInbox.part(id) }
    }

    private let journalURL: URL
    private let now: @Sendable () -> Date
    private let checkpoint: (@Sendable (Step) throws -> Void)?
    private var folder: ApprovedFolder?
    private var incoming: Incoming?
    private var records: [Record] = []

    init(journal: URL, folder: ApprovedFolder?, now: @escaping @Sendable () -> Date = { Date() },
         checkpoint: (@Sendable (Step) throws -> Void)? = nil) {
        journalURL = journal
        self.folder = folder
        self.now = now
        self.checkpoint = checkpoint
        records = (try? JSONDecoder().decode([Record].self, from: Data(contentsOf: journal))) ?? []
    }

    // MARK: Folder

    /// Finish what a crash interrupted, then remove files that never completed.
    func recover() {
        guard let folder, let fd = try? folder.open() else { return }
        defer { close(fd) }
        for index in records.indices where records[index].state == .committing { resolve(index, in: fd) }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            guard name.hasPrefix(".fastport-"), name.hasSuffix(".part"),
                  UUID(uuidString: String(name.dropFirst(10).dropLast(5))) != nil else { continue }
            unlinkat(fd, name, 0)
        }
        writeJournal()
    }

    func use(_ next: ApprovedFolder?) -> [FileSaveReply] {
        guard next != folder else { return [] }
        let replies = interrupt(next == nil ? .off : .folder)
        folder = next
        return replies
    }

    var usable: Bool {
        guard let folder, let fd = try? folder.open() else { return false }
        defer { close(fd) }
        return faccessat(fd, ".", W_OK, 0) == 0 && ApprovedFolder.renamesSafely(fd)
    }

    // MARK: Transfer

    func handle(_ request: FileSaveRequest) -> [FileSaveReply] {
        do {
            switch request {
            case .hello: return []
            case .offer(let id, let name, let size, let sha256):
                return try begin(id, name, size, sha256)
            case .chunk(let id, let offset, let bytes):
                guard incoming?.id == id else { return [] }
                return [.ack(id: id, offset: try append(bytes, at: offset))]
            case .finish(let id):
                guard incoming?.id == id else { return recorded(id).map { [$0] } ?? [] }
                return [try commit()]
            case .cancel(let id):
                guard incoming?.id == id else { return recorded(id).map { [$0] } ?? [] }
                return interrupt(.stopped)
            case .query(let id, let name, let size, let sha256):
                return [answer(id, name, size, sha256)]
            }
        } catch let failure as FileSaveFailure {
            return interrupt(failure)
        } catch {
            // Only a test checkpoint gets here. Leave everything as a crash would.
            if let incoming { close(incoming.file); close(incoming.folder) }
            incoming = nil
            return []
        }
    }

    var receiving: UUID? { incoming?.id }

    /// A file that was saved meanwhile, and the next one, are not what the owner stopped.
    func stop(_ id: UUID) -> [FileSaveReply] { incoming?.id == id ? interrupt(.stopped) : [] }

    /// The viewer left, stopped or broke the rules. Nothing partial stays behind.
    func interrupt(_ reason: FileSaveFailure) -> [FileSaveReply] {
        guard let current = incoming else { return [] }
        incoming = nil
        unlinkat(current.folder, current.part, 0)
        close(current.file)
        close(current.folder)
        record(Record(id: current.id, size: current.size, sha256: current.sha256,
                      state: .notSaved, reason: reason, date: now()))
        return [.receipt(id: current.id, state: .notSaved, name: nil, reason: reason)]
    }

    private func begin(_ id: UUID, _ name: String, _ size: Int64, _ sha256: Data) throws -> [FileSaveReply] {
        func refuse(_ reason: FileSaveFailure) -> [FileSaveReply] {
            [.receipt(id: id, state: .notSaved, name: nil, reason: reason)]
        }
        if let known = records.first(where: { $0.id == id }) {
            guard known.size == size, known.sha256 == sha256 else { return refuse(.conflict) }
            return recorded(id).map { [$0] } ?? []
        }
        guard incoming == nil else { return incoming?.id == id ? [] : refuse(.busy) }
        guard (0...FileTransfer.saveLimit).contains(size) else { return refuse(.tooLarge) }
        guard sha256.count == FileTransfer.digestSize else { return refuse(.damaged) }
        guard let folder else { return refuse(.off) }
        let directory: Int32
        do { directory = try folder.open() } catch { return refuse(error) }
        // Say so now, not after every byte was sent.
        guard ApprovedFolder.renamesSafely(directory) else { close(directory); return refuse(.folder) }
        var space = statfs()
        if fstatfs(directory, &space) == 0, Int64(space.f_bavail) * Int64(space.f_bsize) < size + 1_048_576 {
            close(directory)
            return refuse(.space)
        }
        let file = openat(directory, Self.part(id), O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else {
            let reason: FileSaveFailure = errno == ENOSPC ? .space : .folder
            close(directory)
            return refuse(reason)
        }
        incoming = Incoming(id: id, name: SafeFileName.clean(name), size: size, sha256: sha256,
                            folder: directory, file: file)
        return [.accept(id: id)]
    }

    private func append(_ bytes: Data, at offset: Int64) throws -> Int64 {
        guard let current = incoming, offset == current.received, !bytes.isEmpty,
              bytes.count <= FileTransfer.chunk, offset + Int64(bytes.count) <= current.size else {
            throw FileSaveFailure.damaged
        }
        try bytes.withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                let count = pwrite(current.file, buffer.baseAddress! + written, buffer.count - written,
                                   offset + Int64(written))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw errno == ENOSPC || errno == EDQUOT ? FileSaveFailure.space : .folder }
                written += count
            }
        }
        incoming?.received += Int64(bytes.count)
        return offset + Int64(bytes.count)
    }

    private func commit() throws -> FileSaveReply {
        guard let current = incoming, let folder else { throw FileSaveFailure.off }
        guard current.received == current.size else { throw FileSaveFailure.damaged }
        guard fchmod(current.file, 0o644) == 0 else { throw FileSaveFailure.folder }
        // Treat it like a download: macOS checks it before anything runs it.
        let mark = "0081;\(String(Int(now().timeIntervalSince1970), radix: 16));FastPort Host;"
        _ = mark.withCString { fsetxattr(current.file, "com.apple.quarantine", $0, strlen($0), 0, 0) }
        // The contents must reach the disk before the name does. The flush after
        // the rename then makes both permanent before the receipt is sent.
        guard fcntl(current.file, F_BARRIERFSYNC) == 0 || fsync(current.file) == 0 else { throw FileSaveFailure.space }
        guard Self.digest(current.file, size: current.size) == current.sha256 else { throw FileSaveFailure.damaged }
        var info = stat()
        guard fstat(current.file, &info) == 0 else { throw FileSaveFailure.folder }
        try checkpoint?(.synced)
        // The folder may have been moved or replaced while the bytes arrived.
        close(try folder.open())

        var entry = Record(id: current.id, size: current.size, sha256: current.sha256,
                           state: .committing, inode: info.st_ino, date: now())
        for number in 1...999 {
            let name = SafeFileName.numbered(current.name, number)
            var existing = stat()
            if fstatat(current.folder, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 { continue }
            entry.name = name
            // Without this line a crash after the rename could lead to a second copy.
            guard record(entry) else { throw FileSaveFailure.failed }
            try checkpoint?(.journaled)
            if renameatx_np(current.folder, current.part, current.folder, name, UInt32(RENAME_EXCL)) != 0 {
                if errno == EEXIST { continue }
                throw errno == ENOSPC ? FileSaveFailure.space : .folder
            }
            if fcntl(current.folder, F_FULLFSYNC) != 0 { fsync(current.folder) }
            try checkpoint?(.renamed)
            entry.state = .saved
            record(entry)
            close(current.file)
            close(current.folder)
            incoming = nil
            return .receipt(id: current.id, state: .saved, name: name, reason: nil)
        }
        throw FileSaveFailure.folder
    }

    // MARK: Answers

    private func recorded(_ id: UUID) -> FileSaveReply? {
        if let index = records.firstIndex(where: { $0.id == id && $0.state == .committing }),
           let folder, let fd = try? folder.open() {
            resolve(index, in: fd)
            close(fd)
            writeJournal()
        }
        guard let entry = records.first(where: { $0.id == id }) else { return nil }
        switch entry.state {
        case .saved: return .receipt(id: id, state: .saved, name: entry.name, reason: nil)
        case .notSaved: return .receipt(id: id, state: .notSaved, name: nil, reason: entry.reason)
        case .committing: return .receipt(id: id, state: .unknown, name: entry.name, reason: .folder)
        }
    }

    private func answer(_ id: UUID, _ name: String, _ size: Int64, _ sha256: Data) -> FileSaveReply {
        if incoming?.id == id { return .receipt(id: id, state: .unknown, name: nil, reason: .busy) }
        if let known = records.first(where: { $0.id == id }), known.size != size || known.sha256 != sha256 {
            return .receipt(id: id, state: .notSaved, name: nil, reason: .conflict)
        }
        if let known = recorded(id) { return known }
        // The journal has no entry: it was pruned or lost, or the offer never
        // arrived. The file itself decides, so a retry can't leave two copies.
        guard let folder, let fd = try? folder.open() else {
            return .receipt(id: id, state: .unknown, name: nil, reason: folder == nil ? .off : .folder)
        }
        defer { close(fd) }
        let clean = SafeFileName.clean(name)
        for number in 1...99 {
            let candidate = SafeFileName.numbered(clean, number)
            if matches(candidate, size: size, sha256: sha256, in: fd) {
                return .receipt(id: id, state: .saved, name: candidate, reason: nil)
            }
        }
        return .receipt(id: id, state: .notSaved, name: nil, reason: .disconnected)
    }

    /// The part file moves only by the final rename, so while it exists the file was not published.
    private func resolve(_ index: Int, in fd: Int32) {
        let entry = records[index]
        var info = stat()
        if fstatat(fd, Self.part(entry.id), &info, AT_SYMLINK_NOFOLLOW) == 0 {
            unlinkat(fd, Self.part(entry.id), 0)
            records[index].state = .notSaved
            records[index].reason = .disconnected
        } else if let name = entry.name, matches(name, size: entry.size, sha256: entry.sha256, in: fd) {
            records[index].state = .saved
        }
        // Otherwise someone moved or edited it since. Say so instead of guessing.
    }

    private func matches(_ name: String, size: Int64, sha256: Data, in folder: Int32) -> Bool {
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size else { return false }
        return Self.digest(fd, size: size) == sha256
    }

    private static func digest(_ fd: Int32, size: Int64) -> Data? {
        var hash = SHA256()
        var offset: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            let count = pread(fd, &buffer, buffer.count, offset)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { break }
            buffer.withUnsafeBytes { hash.update(bufferPointer: .init(rebasing: $0[..<count])) }
            offset += Int64(count)
        }
        return offset == size ? Data(hash.finalize()) : nil
    }

    fileprivate static func part(_ id: UUID) -> String { ".fastport-\(id.uuidString).part" }

    // MARK: Journal

    @discardableResult
    private func record(_ entry: Record) -> Bool {
        records.removeAll { $0.id == entry.id }
        records.append(entry)
        return writeJournal()
    }

    @discardableResult
    private func writeJournal() -> Bool {
        let oldest = now().addingTimeInterval(-7 * 86_400)
        records = Array(records.filter { $0.date > oldest || $0.state == .committing }.suffix(200))
        do {
            try FileManager.default.createDirectory(at: journalURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(records).write(to: journalURL, options: .atomic)
            return true
        } catch { return false }
    }
}

/// Connects the inbox to the paired link. Disk work stays off the main actor,
/// and one queue keeps chunks in the order they arrived.
@MainActor
final class FileInboxFeature: ObservableObject, HostFeature {
    static let name = "file-save"
    private static let folderKey = "host.fileInbox.folder.v1"

    private enum Event: Sendable {
        case request(FileSaveRequest, HostFeatureReply)
        case use(ApprovedFolder?)
        case leave(FileSaveFailure)
        case stop(UUID)
        case announce(HostFeatureReply)
        case recover
    }

    @Published private(set) var folder: ApprovedFolder?
    @Published private(set) var usable = true
    /// The last file that arrived, for the Mac's own menu.
    @Published private(set) var lastSaved: String?
    /// The transfer whose bytes are arriving.
    @Published private(set) var receiving: UUID?

    private let inbox: FileInbox
    private let defaults: UserDefaults
    private let events: AsyncStream<Event>.Continuation
    private var attachment: HostFeatureReply?
    /// The attachment, once the viewer has shown that it knows this feature.
    private var reply: HostFeatureReply?
    private var queued = 0

    init(defaults: UserDefaults = .standard, journal: URL) {
        self.defaults = defaults
        let saved = defaults.data(forKey: Self.folderKey).flatMap { try? JSONDecoder().decode(ApprovedFolder.self, from: $0) }
        folder = saved
        inbox = FileInbox(journal: journal, folder: saved)
        let (stream, continuation) = AsyncStream<Event>.makeStream()
        events = continuation
        events.yield(.recover)
        Task { [weak self] in
            for await event in stream {
                await self?.process(event)
                await self?.follow()
            }
        }
    }

    deinit { events.finish() }

    /// Nil turns saving off. Files already saved stay where they are.
    func choose(_ next: ApprovedFolder?) {
        folder = next
        lastSaved = nil
        defaults.set(next.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.folderKey)
        events.yield(.use(next))
        if let reply { events.yield(.announce(reply)) }
    }

    func attached(_ reply: HostFeatureReply) {
        attachment = reply
    }

    func receive(_ payload: Data) {
        guard let reply = attachment,
              let request = try? JSONDecoder().decode(FileSaveRequest.self, from: payload) else { return }
        self.reply = reply
        if request == .hello { events.yield(.announce(reply)); return }
        // A viewer that ignores acknowledgements must not fill this Mac's memory.
        guard queued < FileTransfer.window * 2 + 4 else { events.yield(.leave(.damaged)); return }
        queued += 1
        events.yield(.request(request, reply))
    }

    func detached() {
        (attachment, reply) = (nil, nil)
        events.yield(.leave(.disconnected))
    }

    /// Leaves no part of an unfinished file behind.
    func controlBlocked() { events.yield(.leave(.blocked)) }

    func pairingEnded() { choose(nil) }

    /// From the Mac's menu. Ends this file, keeps the folder and tells the viewer.
    func stopTransfer() {
        if let receiving { events.yield(.stop(receiving)) }
    }

    private func follow() async {
        let current = await inbox.receiving
        if current != receiving { receiving = current }
    }

    private func process(_ event: Event) async {
        switch event {
        case .request(let request, let reply):
            let replies = await inbox.handle(request)
            queued -= 1
            send(replies, to: reply)
        case .use(let next):
            send(await inbox.use(next), to: reply)
        case .leave(let reason):
            send(await inbox.interrupt(reason), to: reply)
        case .stop(let id):
            send(await inbox.stop(id), to: reply)
        case .announce(let reply):
            usable = await inbox.usable
            reply.send(FileSaveReply.folder(name: folder?.name, usable: usable))
        case .recover:
            await inbox.recover()
            usable = await inbox.usable
        }
    }

    private func send(_ replies: [FileSaveReply], to reply: HostFeatureReply?) {
        for value in replies {
            if case .receipt(_, .saved, let name, _) = value { lastSaved = name }
            reply?.send(value)
        }
    }
}
