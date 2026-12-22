import AppKit
import Combine

/// The pasteboard calls undo needs, so tests never touch the general one.
@MainActor
struct ClipboardBoard {
    let changeCount: () -> Int
    /// False when reading could raise a system alert that nobody may see.
    let canRead: () -> Bool
    let itemTypes: () -> [[String]]
    let text: () -> String?
    /// Replaces the content and returns the resulting count, or nil on failure.
    let replace: (String) -> Int?

    init(_ board: NSPasteboard) {
        changeCount = { board.changeCount }
        canRead = {
            if #available(macOS 15.4, *) { return board.accessBehavior == .alwaysAllow }
            return true
        }
        itemTypes = { board.pasteboardItems?.map { $0.types.map(\.rawValue) } ?? [] }
        text = { board.string(forType: .string) }
        replace = { text in
            let count = board.clearContents()
            return board.setString(text, forType: .string) ? count : nil
        }
    }

    init(changeCount: @escaping () -> Int, canRead: @escaping () -> Bool, itemTypes: @escaping () -> [[String]],
         text: @escaping () -> String?, replace: @escaping (String) -> Int?) {
        self.changeCount = changeCount
        self.canRead = canRead
        self.itemTypes = itemTypes
        self.text = text
        self.replace = replace
    }
}

/// Holds the one plain text that Copy to Mac replaced, in memory, for at most
/// two minutes. Off unless the Mac user turns it on.
@MainActor
final class ClipboardUndo: ObservableObject, HostFeature {
    static var name: String { ClipboardUndoWire.feature }
    static let enabledKey = "host.clipboardUndo.v1"
    static let lifetime = 120

    struct Candidate {
        fileprivate let text: String
        fileprivate let count: Int
    }

    private struct Saved {
        let id: UUID
        let text: String
        /// The count our own write left behind. Any other value means a newer copy.
        let count: Int
        let deadline: ContinuousClock.Instant
    }

    private static let plain: Set<String> = [
        "public.utf8-plain-text", "public.utf16-plain-text", "public.utf16-external-plain-text",
        "NSStringPboardType", "com.apple.traditional-mac-plain-text"
    ]

    @Published private(set) var enabled: Bool
    /// When the restore button goes away, for the countdown only.
    @Published private(set) var offeredUntil: Date?
    @Published private(set) var note: String?
    /// Called with the count after a restore, so sharing doesn't send it on.
    var onRestore: ((Int) -> Void)?

    private let board: ClipboardBoard
    private let defaults: UserDefaults
    private let now: () -> ContinuousClock.Instant
    private let sleep: @MainActor (Duration) async throws -> Void
    private var saved: Saved?
    private var emit: ((ClipboardUndoWire.Reply) -> Void)?
    private var expiry: Task<Void, Never>?
    private var watching: Set<AnyCancellable> = []

    var needsAccess: Bool { enabled && !board.canRead() }

    init(board: ClipboardBoard, defaults: UserDefaults = .standard,
         now: @escaping () -> ContinuousClock.Instant = { .now },
         sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.board = board
        self.defaults = defaults
        self.now = now
        self.sleep = sleep
        enabled = defaults.bool(forKey: Self.enabledKey)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.clear() }.store(in: &watching)
    }

    /// `detached` can't tell a revoked pairing from a lost link.
    func clear(whenRevoked enabled: some Publisher<Bool, Never>) {
        enabled.removeDuplicates().dropFirst()
            .sink { [weak self] enabled in if !enabled { self?.clear() } }.store(in: &watching)
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: Self.enabledKey)
        note = nil
        if !value { clear() }
        // macOS lists an app under clipboard access only after its first alert.
        // Raise it here, while the person who wants this is at the Mac.
        else if !board.canRead() { _ = board.text() }
    }

    // MARK: Copy to Mac

    /// Look at the types first. Nothing is read from an item we can't keep.
    func candidate() -> Candidate? {
        guard enabled, board.canRead() else { return nil }
        let count = board.changeCount()
        let items = board.itemTypes()
        guard items.count == 1, let types = items.first, CopyChangeGate.allowed(types),
              Self.plain.isSuperset(of: types), let text = board.text(), CompanionClipboard.valid(text),
              board.changeCount() == count else { return nil }
        return Candidate(text: text, count: count)
    }

    /// One step only. Any copy replaces the saved item, even with nothing.
    func replaced(_ candidate: Candidate?, count: Int?) {
        clear()
        note = nil
        // A gap in the count means another app copied something in between, so
        // the candidate is not what we replaced.
        guard enabled, let candidate, let count, count == candidate.count + 1 else { return }
        let id = UUID()
        saved = Saved(id: id, text: candidate.text, count: count,
                      deadline: now().advanced(by: .seconds(Self.lifetime)))
        offeredUntil = Date(timeIntervalSinceNow: TimeInterval(Self.lifetime))
        expiry = Task { [weak self, sleep] in
            do { try await sleep(.seconds(Self.lifetime)) } catch { return }
            if self?.saved?.id == id { self?.clear() }
        }
        emit?(.offer(id: id, seconds: Self.lifetime))
    }

    // MARK: Undo

    @discardableResult
    func restore() -> ClipboardUndoWire.Outcome {
        guard let saved, now() < saved.deadline else {
            clear()
            return .expired
        }
        let outcome: ClipboardUndoWire.Outcome
        // No suspension from here to the write. NSPasteboard has no atomic
        // replace, so a copy that lands between these two calls is still lost.
        if board.changeCount() != saved.count {
            outcome = .newerCopy
        } else if let count = board.replace(saved.text) {
            onRestore?(count)
            outcome = .restored
        } else {
            onRestore?(board.changeCount())
            outcome = .failed
        }
        emit?(.result(id: saved.id, outcome: outcome))
        self.saved = nil
        clear()
        return outcome
    }

    func restoreFromMac() { note = restore().message }

    private func clear() {
        expiry?.cancel()
        expiry = nil
        if let saved { emit?(.withdrawn(id: saved.id)) }
        saved = nil
        if offeredUntil != nil { offeredUntil = nil }
    }

    // MARK: Viewer

    func attached(_ reply: HostFeatureReply) { attached { reply.send($0) } }

    func attached(_ emit: @escaping (ClipboardUndoWire.Reply) -> Void) { self.emit = emit }

    /// The Mac's own button stays until the item expires.
    func detached() { emit = nil }

    func receive(_ payload: Data) {
        guard case .restore(let id)? = try? JSONDecoder().decode(ClipboardUndoWire.Request.self, from: payload) else {
            return
        }
        guard saved?.id == id else {
            emit?(.result(id: id, outcome: .expired))
            return
        }
        let outcome = restore()
        // An expired item was withdrawn above, but this request still needs an answer.
        if outcome == .expired { emit?(.result(id: id, outcome: outcome)) }
    }
}
