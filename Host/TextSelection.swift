import AppKit
import ApplicationServices

/// Moves one end of a selection by a whole character or word. Works on UTF-16
/// ranges, as Accessibility does, and reads only a small part of the text.
enum SelectionStep {
    typealias Edge = TextSelectionMessage.Edge
    typealias Unit = TextSelectionMessage.Unit
    enum Result: Equatable { case range(NSRange), limit, unsupported }

    /// `text` returns nil when the app can't supply a range.
    static func apply(_ edge: Edge, _ unit: Unit, forward: Bool, to range: NSRange, length: Int,
                      text: (NSRange) -> String?) -> Result {
        guard range.location >= 0, range.length > 0, length > 0,
              range.location <= length - range.length else { return .unsupported }
        let position = edge == .start ? range.location : NSMaxRange(range)
        for reach in [128, 512, 2_048] {
            let low = max(0, position - reach), high = min(length, position + reach)
            guard let string = text(NSRange(location: low, length: high - low)),
                  let window = Window(string, from: low, to: high, length: length) else { return .unsupported }
            switch window.move(position, edge, unit, forward: forward) {
            case .at(let moved):
                let start = edge == .start ? moved : range.location
                let end = edge == .end ? moved : NSMaxRange(range)
                return start < end ? .range(NSRange(location: start, length: end - start)) : .limit
            case .none: return .limit
            case .cut: continue
            }
        }
        return .unsupported
    }

    /// Part of the text. A character or word that reaches the cut can continue
    /// beyond it, so nothing is decided there.
    private struct Window {
        enum Move { case at(Int), none, cut }
        private let string: String
        private let base: Int
        private let end: Int
        private let atStart: Bool
        private let atEnd: Bool
        /// Character boundaries from the first position where the text before
        /// the window can't matter.
        private let boundaries: [Int]

        init?(_ string: String, from low: Int, to high: Int, length: Int) {
            var units = Array(string.utf16)
            // Some apps return their own idea of a range. Offsets would be wrong.
            guard units.count == high - low else { return nil }
            var base = low
            if low > 0, let first = units.first, UTF16.isTrailSurrogate(first) { units.removeFirst(); base += 1 }
            if high < length, let last = units.last, UTF16.isLeadSurrogate(last) { units.removeLast() }
            self.base = base
            end = base + units.count
            atStart = low == 0
            atEnd = high == length
            self.string = String(decoding: units, as: UTF16.self)

            var trusted = atStart ? 0 : Int.max
            if !atStart {
                var offset = base
                var previous: Unicode.Scalar?
                for scalar in self.string.unicodeScalars {
                    if let previous, Self.separates(previous, scalar) { trusted = offset; break }
                    offset += UTF16.width(scalar)
                    previous = scalar
                }
            }
            var offset = base
            var boundaries = offset >= trusted ? [offset] : []
            for character in self.string {
                offset += character.utf16.count
                if offset >= trusted { boundaries.append(offset) }
            }
            // The last character may continue after the cut.
            if !atEnd, boundaries.last == end { boundaries.removeLast() }
            self.boundaries = boundaries
        }

        /// True only where a character always ends, whatever comes earlier.
        /// Flags, joined emoji, jamo and Indic conjuncts depend on more context.
        private static func separates(_ left: Unicode.Scalar, _ right: Unicode.Scalar) -> Bool {
            if left == "\r" { return right != "\n" }
            guard !right.properties.isGraphemeExtend, !(0x1100...0x11FF).contains(left.value),
                  !(0xA960...0xA97F).contains(left.value) else { return false }
            if right.isASCII { return right != "\n" || left != "\r" }
            switch right.value {
            case 0xC0...0x24F, 0x370...0x3FF, 0x400...0x52F, 0x5D0...0x5EA, 0x620...0x64A,
                 0x3041...0x3096, 0x30A1...0x30FA, 0x4E00...0x9FFF, 0xAC00...0xD7A3: return true
            default: return right.properties.isWhitespace
            }
        }

        func move(_ position: Int, _ edge: Edge, _ unit: Unit, forward: Bool) -> Move {
            guard let first = boundaries.first else { return .cut }
            guard unit == .word else {
                if forward {
                    // Without a trusted boundary before it, one could be missed.
                    guard first <= position else { return .cut }
                    if let next = boundaries.first(where: { $0 > position }) { return .at(next) }
                    return atEnd ? .none : .cut
                }
                if let previous = boundaries.last(where: { $0 < position }) { return .at(previous) }
                return atStart ? .none : .cut
            }
            // Words, not the spaces around them. The start of a selection lands
            // on the start of a word and the end on the end of one.
            let whole = Set(boundaries)
            var found: Move = forward ? (atEnd ? .none : .cut) : (atStart ? .none : .cut)
            for word in words() {
                let target = edge == .start ? word.lowerBound : word.upperBound
                guard forward ? target > position : target < position else { continue }
                let touchesCut = (!atStart && word.lowerBound <= base) || (!atEnd && word.upperBound >= end)
                if touchesCut { found = .cut }
                else if whole.contains(target) { found = .at(target) }
                else { continue }
                if forward { break }
            }
            return found
        }

        private func words() -> [Range<Int>] {
            let text = string as CFString
            let all = CFRange(location: 0, length: CFStringGetLength(text))
            guard let tokenizer = CFStringTokenizerCreate(nil, text, all, kCFStringTokenizerUnitWord,
                                                          CFLocaleCopyCurrent()) else { return [] }
            var result: [Range<Int>] = []
            while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
                let token = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                guard token.location != kCFNotFound, token.length > 0 else { continue }
                result.append(base + token.location ..< base + token.location + token.length)
            }
            return result
        }
    }
}

/// Changes only the selected range of the focused text field. The text is read
/// for one step at a time and never kept, logged or sent.
@MainActor
final class TextSelection: HostFeature {
    static let name = TextSelectionMessage.feature
    typealias Outcome = TextSelectionMessage.Outcome

    struct Field: Equatable {
        let place: MacPlace
        let element: MacElement
    }

    struct Reading: Equatable {
        var range: NSRange
        var length: Int
        /// One range that the app lets others set.
        var adjustable: Bool
    }

    /// The Mac behind a seam, so tests can change it between any two steps.
    struct Access {
        var trusted: () -> Bool
        var field: () -> Field?
        /// Nil when the app didn't answer.
        var read: (Field) -> Reading?
        var text: (Field, NSRange) -> String?
        var select: (Field, NSRange) -> Bool
        var pause: () async -> Void
    }

    private struct Session {
        let token = UUID()
        let field: Field
        var confirmed: Reading
        var sequence = 0
        var busy = false
    }

    private static let countedLength = 16_384
    private let access: Access
    /// Time to read and decide. A change after that could surprise a person who
    /// has moved on.
    private let budget: Duration
    private var session: Session?
    private var send: ((TextSelectionMessage.State) -> Void)?

    init(access: Access? = nil, budget: Duration = .milliseconds(150)) {
        self.access = access ?? .live
        self.budget = budget
    }

    func attached(_ reply: HostFeatureReply) { attach { reply.send($0) } }
    func attach(_ send: @escaping (TextSelectionMessage.State) -> Void) { self.send = send }

    func detached() {
        send = nil
        session = nil
    }

    func receive(_ payload: Data) {
        guard let request = try? JSONDecoder().decode(TextSelectionMessage.Request.self, from: payload) else { return }
        switch request {
        case .begin(let id): begin(id)
        case .end(let token): if session?.token == token { session = nil }
        case .adjust(let id, let token, let sequence, let edge, let unit, let forward):
            // Old and repeated steps do nothing. A step is never queued.
            guard let session, session.token == token, !session.busy, sequence == session.sequence + 1 else { return }
            self.session?.sequence = sequence
            Task { await adjust(id, token, edge, unit, forward) }
        }
    }

    private func begin(_ id: UUID) {
        session = nil
        func refuse(_ outcome: Outcome) {
            send?(.init(id: id, token: nil, sequence: 0, count: outcome == .noSelection ? 0 : nil, outcome: outcome))
        }
        guard access.trusted(), let field = access.field() else { return refuse(.unavailable) }
        guard let reading = access.read(field) else { return refuse(.unavailable) }
        guard reading.adjustable else { return refuse(.unsupported) }
        guard reading.range.length > 0 else { return refuse(.noSelection) }
        // Prove that the app supplies text by range before offering a step.
        let sample = NSRange(location: reading.range.location, length: min(256, reading.range.length))
        guard access.text(field, sample)?.utf16.count == sample.length else { return refuse(.unsupported) }
        session = Session(field: field, confirmed: reading)
        report(id, .ready)
    }

    private func report(_ id: UUID, _ outcome: Outcome) {
        guard let session else { return }
        let selected = session.confirmed.range
        var count: Int?
        if selected.length <= Self.countedLength {
            count = access.text(session.field, selected)?.count
        }
        send?(.init(id: id, token: session.token, sequence: session.sequence, count: count, outcome: outcome))
    }

    /// Sends the outcome that ends this field's session.
    private func finish(_ id: UUID, _ outcome: Outcome) {
        send?(.init(id: id, token: nil, sequence: session?.sequence ?? 0, count: nil, outcome: outcome))
        session = nil
    }

    /// Nil when the field and its last confirmed selection are both unchanged.
    private func difference(_ current: Session) -> Outcome? {
        guard access.trusted(), access.field() == current.field else { return .fieldChanged }
        guard let reading = access.read(current.field) else { return .unavailable }
        return reading == current.confirmed ? nil : .selectionChanged
    }

    private func refuse(_ id: UUID, _ outcome: Outcome) {
        guard outcome == .selectionChanged, let field = session?.field, access.field() == field,
              let reading = access.read(field) else { return finish(id, outcome) }
        guard reading.adjustable else { return finish(id, .unsupported) }
        guard reading.range.length > 0 else { return finish(id, .noSelection) }
        session?.confirmed = reading
        report(id, .selectionChanged)
    }

    private func adjust(_ id: UUID, _ token: UUID, _ edge: TextSelectionMessage.Edge,
                        _ unit: TextSelectionMessage.Unit, _ forward: Bool) async {
        guard let start = session, start.token == token else { return }
        session?.busy = true
        defer { if session?.token == token { session?.busy = false } }
        if let outcome = difference(start) { return refuse(id, outcome) }

        let began = ContinuousClock.now
        let old = start.confirmed
        let wanted: NSRange
        switch SelectionStep.apply(edge, unit, forward: forward, to: old.range, length: old.length,
                                   text: { access.text(start.field, $0) }) {
        case .limit: return report(id, .limit)
        case .unsupported: return finish(id, .unsupported)
        case .range(let range): wanted = range
        }
        // The text was read in between. Check everything again before the change.
        if let outcome = difference(start) { return refuse(id, outcome) }
        guard began.duration(to: .now) < budget else { return finish(id, .unavailable) }
        let accepted = access.select(start.field, wanted)

        // Some apps apply the change a moment after they accept it.
        var reading = access.read(start.field)
        for _ in 0..<5 where accepted && reading?.range == old.range {
            await access.pause()
            guard session?.token == token else { return }
            reading = access.read(start.field)
        }
        if let reading, reading.range == wanted, reading.length == old.length {
            session?.confirmed.range = wanted
            return report(id, .moved)
        }
        // Put the selection back once, unless the text or the focus moved on.
        if let reading, reading.range != old.range, reading.length == old.length, access.field() == start.field {
            _ = access.select(start.field, old.range)
        }
        finish(id, .mismatch)
    }
}

extension TextSelection.Access {
    @MainActor static var live: Self {
        let commands = MacCommands()
        return Self(trusted: { AXIsProcessTrusted() }, field: {
            guard let place = commands.place() else { return nil }
            let ax = MacAX(milliseconds: 40)
            guard let focus = try? ax.element(ax.application(pid: place.pid), kAXFocusedUIElementAttribute),
                  (try? ax.isTextField(focus, in: place.window)) == true else { return nil }
            return TextSelection.Field(place: place, element: MacElement(ref: focus))
        }, read: { field in
            let ax = MacAX(milliseconds: 40)
            return try? ax.selection(field.element.ref, pid: field.place.pid)
        }, text: { field, range in
            let ax = MacAX(milliseconds: 40)
            return try? ax.text(field.element.ref, range, pid: field.place.pid)
        }, select: { field, range in
            let ax = MacAX(milliseconds: 40)
            return field.place.isFront && (try? ax.select(field.element.ref, range, pid: field.place.pid)) == true
        }, pause: { try? await Task.sleep(for: .milliseconds(15)) })
    }
}

extension MacAX {
    /// The same rules as `MacCommands.target`, for this one element.
    func isTextField(_ node: AXUIElement, in window: MacElement) throws -> Bool {
        let values = try values(node, [kAXRoleAttribute, kAXSubroleAttribute, kAXTopLevelUIElementAttribute])
        guard let role = values[0] as? String, let top = values[2],
              MacElement(ref: try checked(top)) == window, try !protectedContent(node) else { return false }
        return MacMenuPolicy.textFocus(role: role, subrole: values[1] as? String) == true
    }

    func selection(_ node: AXUIElement, pid: pid_t) throws -> TextSelection.Reading {
        _ = try application(pid: pid)
        let node = try checked(node)
        let values = try values(node, [kAXSelectedTextRangeAttribute, kAXNumberOfCharactersAttribute,
                                       kAXSelectedTextRangesAttribute])
        var range = CFRange()
        guard let selected = values[0], CFGetTypeID(selected) == AXValueGetTypeID(),
              AXValueGetValue(selected as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0,
              let length = values[1] as? Int else {
            // The app answered, but doesn't have what a step needs.
            return .init(range: NSRange(location: 0, length: 0), length: 0, adjustable: false)
        }
        var settable = DarwinBoolean(false)
        try checkTime()
        let known = AXUIElementIsAttributeSettable(node, kAXSelectedTextRangeAttribute as CFString, &settable)
        let several = ((values[2] as? [AnyObject])?.count ?? 1) > 1
        return .init(range: NSRange(location: range.location, length: range.length), length: length,
                     adjustable: known == .success && settable.boolValue && !several)
    }

    func text(_ node: AXUIElement, _ range: NSRange, pid: pid_t) throws -> String {
        _ = try application(pid: pid)
        let node = try checked(node)
        var wanted = CFRange(location: range.location, length: range.length)
        var result: CFTypeRef?
        guard let value = AXValueCreate(.cfRange, &wanted),
              AXUIElementCopyParameterizedAttributeValue(node, kAXStringForRangeParameterizedAttribute as CFString,
                                                         value, &result) == .success,
              let text = result as? String else { throw MacCommands.Failure.unavailable }
        return text
    }

    func select(_ node: AXUIElement, _ range: NSRange, pid: pid_t) throws -> Bool {
        _ = try application(pid: pid)
        let node = try checked(node)
        var wanted = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &wanted) else { return false }
        return AXUIElementSetAttributeValue(node, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }
}
