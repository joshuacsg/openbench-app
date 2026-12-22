import Combine
import Foundation

/// Types one reviewed draft while the bound target stays put. Generic so tests
/// cover every focus change without Accessibility or real key events.
@MainActor
struct ReviewedTyper<Target> {
    /// Reads the live Mac state now. Nil means `target` still has the focus.
    let check: (_ target: Target) -> ReviewedInput.Refusal?
    /// Delivers to the bound process only, never to whatever is in front.
    let post: (_ chunk: String, _ target: Target) -> Bool
    let pressReturn: (_ target: Target) -> Bool
    var pause: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// Checked once, right before the first character, for what the draft may
    /// itself change later: `cd` changes a terminal window's document.
    var checkStart: (_ target: Target) -> ReviewedInput.Refusal? = { _ in nil }

    /// CGEvent carries at most 20 UTF-16 units per key event.
    static var chunkUnits: Int { 20 }

    enum Piece: Equatable {
        case text(String, characters: Int)
        case lineBreak
    }

    static func pieces(_ text: String) -> [Piece] {
        var result: [Piece] = []
        var chunk = ""
        var characters = 0
        func flush() {
            if !chunk.isEmpty { result.append(.text(chunk, characters: characters)) }
            chunk = ""
            characters = 0
        }
        for character in text {
            if character == "\n" || character == "\r" || character == "\r\n" {
                flush()
                result.append(.lineBreak)
                continue
            }
            // Tab can move the focus, so it gets its own check on both sides.
            if character == "\t" {
                flush()
                result.append(.text("\t", characters: 1))
                continue
            }
            let units = character.utf16.count
            if chunk.utf16.count + units > chunkUnits { flush() }
            if units <= chunkUnits {
                chunk.append(character)
                characters += 1
                continue
            }
            // One grapheme can exceed an event. Split it between scalars, and
            // count it only once its last part is posted.
            var part = ""
            for scalar in character.unicodeScalars {
                if part.utf16.count + scalar.utf16.count > chunkUnits {
                    result.append(.text(part, characters: 0))
                    part = ""
                }
                part.unicodeScalars.append(scalar)
            }
            result.append(.text(part, characters: 1))
        }
        flush()
        return result
    }

    func type(_ text: String, returnKey: Bool, into target: Target) async -> ReviewedInput.Result {
        let total = text.count
        guard ReviewedInput.canType(text) else {
            return .init(outcome: .refused(.invalidText), total: total)
        }
        var typed = 0
        var started = false
        for piece in Self.pieces(text) {
            // No suspension between a passing check and its event.
            if Task.isCancelled { return .init(outcome: .stopped, typed: typed, total: total) }
            if let refusal = check(target) ?? (started ? nil : checkStart(target)) {
                return .init(outcome: started ? .stopped : .refused(refusal), typed: typed, total: total)
            }
            let sent: Bool
            let settle: Duration
            switch piece {
            case .text(let chunk, let characters):
                sent = post(chunk, target)
                if sent { typed += characters }
                settle = chunk == "\t" ? .milliseconds(60) : .milliseconds(10)
            case .lineBreak:
                sent = pressReturn(target)
                if sent { typed += 1 }
                settle = .milliseconds(60)
            }
            guard sent else { return .init(outcome: .stopped, typed: typed, total: total) }
            started = true
            await pause(settle)
        }
        guard returnKey else { return .init(outcome: .typed, typed: typed, total: total) }
        // Give the app time to handle the text, which may itself move the focus.
        await pause(.milliseconds(60))
        guard !Task.isCancelled, check(target) == nil, pressReturn(target) else {
            return .init(outcome: .typedNoReturn, typed: typed, total: total)
        }
        return .init(outcome: .typedWithReturn, typed: typed, total: total)
    }
}

/// One bound target, one draft at a time. A target works for a single send, so
/// a repeated request cannot type again even after its record has expired.
@MainActor
final class ReviewedInputFeature<Target>: HostFeature {
    static var name: String { ReviewedInput.feature }

    typealias Bound = (target: Target, appName: String, windowTitle: String)
    private typealias Record = (id: UUID, result: ReviewedInput.Result, date: ContinuousClock.Instant, binding: Int)

    private let bind: () -> Swift.Result<Bound, ReviewedInputError>
    private let typer: ReviewedTyper<Target>
    private let now: () -> ContinuousClock.Instant
    private var emit: ((ReviewedInput.Reply) -> Void)?
    private var epoch = UUID()
    private var bound: (token: UUID, target: Target)?
    private var running: (id: UUID, task: Task<Void, Never>)?
    /// Oldest first, at most eight, for two minutes.
    private var records: [Record] = []
    /// Numbers every target handed out.
    private var issued = 0
    /// The record of a send to this target, or to an earlier one, may be gone.
    private var discarded = 0
    private var access: AnyCancellable?

    init(typer: ReviewedTyper<Target>, now: @escaping () -> ContinuousClock.Instant = { .now },
         bind: @escaping () -> Swift.Result<Bound, ReviewedInputError>) {
        self.typer = typer
        self.now = now
        self.bind = bind
    }

    /// `detached` can't tell a revoked pairing from a lost link.
    func clear(whenRevoked enabled: some Publisher<Bool, Never>) {
        access = enabled.removeDuplicates().dropFirst().sink { [weak self] enabled in
            if !enabled { self?.forget() }
        }
    }

    func attached(_ reply: HostFeatureReply) { attached { reply.send($0) } }

    func attached(_ emit: @escaping (ReviewedInput.Reply) -> Void) {
        self.emit = emit
        bound = nil
    }

    func detached() {
        emit = nil
        bound = nil
        // It stops before the next chunk and records how far it got.
        running?.task.cancel()
    }

    /// The viewer still hears how far the draft got.
    func controlBlocked() {
        bound = nil
        running?.task.cancel()
    }

    func forget() {
        detached()
        running = nil
        records = []
        discarded = issued
        epoch = UUID()
    }

    func receive(_ payload: Data) {
        guard let request = try? JSONDecoder().decode(ReviewedInput.Request.self, from: payload) else { return }
        receive(request)
    }

    func receive(_ request: ReviewedInput.Request) {
        discard(records.prefix { $0.date.duration(to: now()) >= .seconds(120) }.count)
        switch request {
        case .bind(let id):
            answer(bind: id)
        case .query(let id, let binding):
            // Still typing. Its result follows when it ends.
            if running?.id == id { return }
            if let record = records.last(where: { $0.id == id }) {
                emit?(.result(id: id, epoch: epoch, result: record.result))
            } else if let binding {
                emit?(.noRecord(id: id, epoch: epoch, complete: covers(binding)))
            } // An older viewer names none, and reads any `noRecord` as "not received".
        case .send(let id, let token, let binding, let text, let returnKey):
            if running?.id == id { return }
            if let record = records.last(where: { $0.id == id }) {
                emit?(.result(id: id, epoch: epoch, result: record.result))
                return
            }
            // A used or replaced target, and the record that tells which may be
            // gone. A refusal could deny a draft that was typed, so say nothing.
            guard bound?.token == token || covers(binding) else { return }
            send(id, token: token, text: text, returnKey: returnKey)
        }
    }

    /// Whether every send to this target would still have its record.
    private func covers(_ binding: Int?) -> Bool {
        guard let binding else { return false }
        return binding > discarded && binding <= issued
    }

    private func discard(_ count: Int) {
        guard count > 0 else { return }
        discarded = max(discarded, records[count - 1].binding)
        records.removeFirst(count)
    }

    private func answer(bind id: UUID) {
        bound = nil
        var refusal: ReviewedInput.Refusal?
        var token: UUID?
        var names = (app: "", window: "")
        if running != nil {
            refusal = .busy
        } else {
            switch bind() {
            case .success(let found):
                let created = UUID()
                issued += 1
                bound = (created, found.target)
                token = created
                names = (Self.label(found.appName), Self.label(found.windowTitle))
            case .failure(let error):
                refusal = error.refusal
            }
        }
        emit?(.target(id: id, epoch: epoch, token: token, appName: names.app, windowTitle: names.window,
                      reason: refusal, binding: token == nil ? nil : issued))
    }

    private func send(_ id: UUID, token: UUID, text: String, returnKey: Bool) {
        guard running == nil else {
            finish(id, .init(outcome: .refused(.busy), total: text.count))
            return
        }
        guard let bound, bound.token == token else {
            finish(id, .init(outcome: .refused(.targetLost), total: text.count))
            return
        }
        self.bound = nil
        let started = epoch
        let task = Task { [weak self, typer] in
            let result = await typer.type(text, returnKey: returnKey, into: bound.target)
            guard let self, self.epoch == started else { return }
            self.running = nil
            self.finish(id, result)
        }
        running = (id, task)
    }

    private func finish(_ id: UUID, _ result: ReviewedInput.Result) {
        // `issued` is never below the send's own number, so a discarded record
        // can only make the history look shorter than it is.
        records.append((id, result, now(), issued))
        discard(records.count - 8)
        emit?(.result(id: id, epoch: epoch, result: result))
    }

    private static func label(_ text: String) -> String {
        String(text.map { $0.isNewline ? " " : $0 }.prefix(80))
    }
}

struct ReviewedInputError: Error { let refusal: ReviewedInput.Refusal }
