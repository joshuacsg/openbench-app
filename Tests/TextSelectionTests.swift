// Synthetic text only. Never reads or changes the selection of a running app.
import AppKit
import ApplicationServices

@MainActor private final class Editor {
    var text: String { didSet { units = Array(text.utf16) } }
    private var units: [UInt16]
    var range: NSRange
    var element = AXUIElementCreateApplication(51)
    var window = AXUIElementCreateApplication(52)
    var trusted = true
    var there = true
    var adjustable = true
    var sets: [NSRange] = []
    var calls = 0
    /// Runs before each call into the app.
    var before: ((Int) -> Void)?
    /// What the app does with a requested range.
    var respond: ((NSRange) -> NSRange?)?
    var delayed: (reads: Int, range: NSRange)?
    /// False when the app doesn't answer in time.
    var answers = true

    init(_ text: String, _ range: NSRange) {
        self.text = text
        units = Array(text.utf16)
        self.range = range
    }

    private func call() { calls += 1; before?(calls) }

    var access: TextSelection.Access {
        .init(trusted: { self.trusted }, field: {
            self.call()
            guard self.there else { return nil }
            return .init(place: MacPlace(app: .current, bundleID: "org.example.Editor", window: .init(ref: self.window)),
                         element: .init(ref: self.element))
        }, read: { _ in
            self.call()
            guard self.answers else { return nil }
            if let delayed = self.delayed {
                if delayed.reads == 0 { self.range = delayed.range; self.delayed = nil }
                else { self.delayed = (delayed.reads - 1, delayed.range) }
            }
            return .init(range: self.range, length: self.units.count, adjustable: self.adjustable)
        }, text: { _, range in
            self.call()
            guard NSMaxRange(range) <= self.units.count else { return nil }
            return String(decoding: self.units[range.location..<NSMaxRange(range)], as: UTF16.self)
        }, select: { _, range in
            self.sets.append(range)
            if let respond = self.respond { if let changed = respond(range) { self.range = changed } }
            else { self.range = range }
            return true
        }, pause: {})
    }
}

private func range(of part: String, in text: String) -> NSRange { (text as NSString).range(of: part) }

@main
@MainActor
private enum TextSelectionTests {
    typealias Step = (TextSelectionMessage.Edge, TextSelectionMessage.Unit, Bool)

    static func main() async throws {
        corrections()
        refusals()
        random()
        try await feature()
        try await races()
        print("Text selection checks passed")
    }

    static func apply(_ step: Step, _ text: String, _ range: NSRange) -> SelectionStep.Result {
        let units = Array(text.utf16)
        return SelectionStep.apply(step.0, step.1, forward: step.2, to: range, length: units.count) {
            String(decoding: units[$0.location..<NSMaxRange($0)], as: UTF16.self)
        }
    }

    /// Each case starts with a slightly wrong selection and ends with the right one.
    static func corrections() {
        let family = "👨‍👩‍👧‍👦", accent = "e\u{301}"
        let cases: [(String, String, [Step], String)] = [
            ("one two three", "wo", [(.start, .character, false)], "two"),
            ("one two three", "two t", [(.end, .word, false), ], "two"),
            ("one two three", "two", [(.end, .word, true)], "two three"),
            ("one two three", "two three", [(.start, .word, true)], "three"),
            ("one two three", "ne two", [(.start, .word, false)], "one two"),
            ("don’t stop, now", "stop", [(.end, .word, true)], "stop, now"),
            ("don’t stop, now", "stop", [(.start, .word, false)], "don’t stop"),
            ("caf\(accent) noir", "caf", [(.end, .character, true)], "caf\(accent)"),
            ("a\(family)b", "a", [(.end, .character, true)], "a\(family)"),
            ("a\(family)b", "\(family)b", [(.end, .character, false)], family),
            ("🇸🇬🇯🇵🇫🇷", "🇯🇵", [(.end, .character, true)], "🇯🇵🇫🇷"),
            ("🇸🇬🇯🇵🇫🇷", "🇯🇵", [(.start, .character, false)], "🇸🇬🇯🇵"),
            ("x𝄞y", "x", [(.end, .character, true)], "x𝄞"),
            ("مرحبا بالعالم", "رحبا", [(.start, .character, false)], "مرحبا"),
            ("مرحبا بالعالم", "مرحبا", [(.end, .word, true)], "مرحبا بالعالم"),
            ("שלום עולם", "שלום עולם", [(.start, .word, true)], "עולם"),
            ("Hello שלום there", "Hello", [(.end, .word, true)], "Hello שלום"),
            ("Hello שלום there", "שלום there", [(.end, .word, false)], "שלום"),
            ("東京都に住んでいます", "東京", [(.end, .character, true)], "東京都"),
            ("今日は映画を見ます", "映画を見ます", [(.start, .word, false), (.start, .word, false)], "今日は映画を見ます"),
            ("one\r\ntwo", "one", [(.end, .character, true)], "one\r\n"),
            ("one\r\ntwo", "\r\ntwo", [(.start, .character, true)], "two"),
            ("👍🏽 ok", "👍🏽 ok", [(.start, .character, true), (.start, .character, true)], "ok")
        ]
        for (text, from, steps, expected) in cases {
            var selected = range(of: from, in: text)
            precondition(selected.length > 0, from)
            for step in steps {
                guard case .range(let next) = apply(step, text, selected) else { preconditionFailure("\(text): \(from)") }
                selected = next
            }
            precondition(selected == range(of: expected, in: text),
                         "\(text): \((text as NSString).substring(with: selected)) is not \(expected)")
        }
        // A person who selected half a character gets back to a whole one.
        let half = NSRange(location: 1, length: 3)
        precondition(apply((.end, .character, true), "a\(family)b", half) == .range(range(of: family, in: "a\(family)b")))
        print("  \(cases.count) of \(cases.count) corrections")
    }

    static func refusals() {
        let text = "one two"
        precondition(apply((.start, .character, false), text, NSRange(location: 0, length: 3)) == .limit)
        precondition(apply((.start, .word, false), text, NSRange(location: 0, length: 3)) == .limit)
        precondition(apply((.end, .character, true), text, NSRange(location: 4, length: 3)) == .limit)
        precondition(apply((.end, .word, true), text, NSRange(location: 4, length: 3)) == .limit)
        // Never empty, never inverted.
        precondition(apply((.end, .character, false), text, NSRange(location: 0, length: 1)) == .limit)
        precondition(apply((.start, .word, true), text, NSRange(location: 0, length: 3)) == .limit)
        precondition(apply((.end, .word, false), text, NSRange(location: 4, length: 2)) == .limit)
        precondition(apply((.end, .word, true), text, NSRange(location: 0, length: 0)) == .unsupported)
        precondition(apply((.end, .word, true), text, NSRange(location: 5, length: 9)) == .unsupported)
        precondition(SelectionStep.apply(.end, .word, forward: true, to: NSRange(location: 0, length: 3), length: 7) { _ in nil }
                     == .unsupported)
        // An app that answers with a different amount of text.
        precondition(SelectionStep.apply(.end, .word, forward: true, to: NSRange(location: 0, length: 3), length: 7) { _ in "one" }
                     == .unsupported)
        // One unbroken run that is longer than the largest window.
        let endless = "start " + String(repeating: "a", count: 9_000) + " end"
        precondition(apply((.end, .word, true), endless, NSRange(location: 0, length: 5)) == .unsupported)
        precondition(apply((.end, .character, true), endless, NSRange(location: 0, length: 3_000))
                     == .range(NSRange(location: 0, length: 3_001)))

        // Reads stay small in a long document, and widen only when they must.
        var largest = 0
        let long = String(repeating: "word ", count: 40_000)
        let units = Array(long.utf16)
        let result = SelectionStep.apply(.end, .word, forward: true, to: NSRange(location: 100_000, length: 4),
                                         length: units.count) {
            largest = max(largest, $0.length)
            return String(decoding: units[$0.location..<NSMaxRange($0)], as: UTF16.self)
        }
        precondition(result == .range(NSRange(location: 100_000, length: 9)) && largest == 256)
        // Where a run of flags started decides how they pair up.
        let flags = "a" + String(repeating: "🇸🇬", count: 200) + "b"
        precondition(apply((.end, .character, true), flags, NSRange(location: 1, length: 600))
                     == .range(NSRange(location: 1, length: 604)))
    }

    static func random() {
        let pieces = ["a", "Z", "9", " ", ".", "\n", "\r\n", "é", "e\u{301}", "o\u{302}\u{323}", "👨‍👩‍👧‍👦", "🇸🇬", "🇫🇷",
                      "👍🏽", "❤️", "𝄞", "م", "بِ", "ש", "שָׁ", "日", "本", "が", "か\u{3099}", "한", "한", "กำ", "नि", "🏴‍☠️"]
        var random = SystemRandomNumberGenerator()
        var steps = 0, moved = 0
        while steps < 10_000 {
            // Long enough that most windows are cut on both sides.
            let text = (0..<Int.random(in: 1...700, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined()
            var boundaries = [0]
            for character in text { boundaries.append(boundaries.last! + character.utf16.count) }
            let whole = Set(boundaries)
            let length = boundaries.last!
            let ends = [boundaries.randomElement(using: &random)!, boundaries.randomElement(using: &random)!].sorted()
            var selected = NSRange(location: ends[0], length: ends[1] - ends[0])
            guard selected.length > 0 else { continue }
            for _ in 0..<40 {
                let step: Step = (Bool.random(using: &random) ? .start : .end, Bool.random(using: &random) ? .word : .character,
                                  Bool.random(using: &random))
                steps += 1
                let position = step.0 == .start ? selected.location : NSMaxRange(selected)
                switch apply(step, text, selected) {
                case .range(let next):
                    precondition(next.length > 0 && next.location >= 0 && NSMaxRange(next) <= length)
                    precondition(whole.contains(next.location) && whole.contains(NSMaxRange(next)))
                    let target = step.0 == .start ? next.location : NSMaxRange(next)
                    precondition(step.2 ? target > position : target < position)
                    // The other end never moves.
                    precondition(step.0 == .start ? NSMaxRange(next) == NSMaxRange(selected) : next.location == selected.location)
                    if step.1 == .character {
                        let index = boundaries.firstIndex(of: position)!
                        precondition(target == boundaries[index + (step.2 ? 1 : -1)])
                    }
                    selected = next
                    moved += 1
                case .limit: break
                // A long run of flags and joined emoji can hide where it started.
                case .unsupported: precondition(step.1 == .word || length > 256)
                }
            }
        }
        precondition(moved > 6_000, "\(moved)")
        print("  \(steps) random steps, \(moved) moves")
    }

    static func session(_ editor: Editor) -> (TextSelection, () -> [TextSelectionMessage.State],
                                              (TextSelectionMessage.Request) async throws -> TextSelectionMessage.State?) {
        let feature = TextSelection(access: editor.access)
        var sent: [TextSelectionMessage.State] = []
        feature.attach { sent.append($0) }
        return (feature, { sent }, { request in
            let before = sent.count
            feature.receive(try JSONEncoder().encode(request))
            for _ in 0..<100 where sent.count == before { try await Task.sleep(for: .milliseconds(1)) }
            return sent.count > before ? sent.last : nil
        })
    }

    static func feature() async throws {
        let sentinel = "SENTINEL-4711"
        let text = "one \(sentinel) 👨‍👩‍👧‍👦 three"
        let editor = Editor(text, range(of: sentinel, in: text))
        let (feature, sent, ask) = session(editor)
        let first = try await ask(.begin(id: UUID()))!
        precondition(first.outcome == .ready && first.count == sentinel.count && first.sequence == 0)
        let token = first.token!

        func step(_ sequence: Int, _ edge: TextSelectionMessage.Edge, _ unit: TextSelectionMessage.Unit, _ forward: Bool,
                  token used: UUID? = nil) async throws -> TextSelectionMessage.State? {
            try await ask(.adjust(id: UUID(), token: used ?? token, sequence: sequence, edge: edge, unit: unit, forward: forward))
        }
        var state = try await step(1, .end, .character, true)
        precondition(state?.outcome == .moved && state?.count == sentinel.count + 1 && editor.sets.count == 1)
        state = try await step(2, .end, .character, true)
        // The whole family is one character.
        precondition(state?.outcome == .moved && state?.count == sentinel.count + 2)
        // Old, repeated and skipped steps do nothing, and nor does another token.
        for sequence in [2, 1, 4, 0, -1] {
            let ignored = try await step(sequence, .end, .character, true)
            precondition(ignored == nil)
        }
        let wrong = try await step(3, .end, .character, true, token: UUID())
        precondition(wrong == nil && editor.sets.count == 2)
        precondition(editor.text == text)

        // The person changes the selection on the Mac. Show it, don't move it.
        editor.range = NSRange(location: 0, length: 3)
        state = try await step(3, .end, .character, true)
        precondition(state?.outcome == .selectionChanged && state?.count == 3 && editor.sets.count == 2)
        state = try await step(4, .start, .character, false)
        precondition(state?.outcome == .limit && state?.count == 3 && editor.sets.count == 2)
        state = try await step(5, .end, .word, true)
        precondition(state?.outcome == .moved && editor.sets.count == 3)
        for state in sent() {
            let bytes = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
            precondition(!bytes.contains("SENTINEL") && !bytes.contains("one") && !bytes.contains("three"))
        }

        feature.receive(try JSONEncoder().encode(TextSelectionMessage.Request.end(token: token)))
        state = try await step(6, .end, .word, true)
        precondition(state == nil && editor.sets.count == 3)
        feature.detached()

        // What can't be adjusted is refused before a step is offered.
        func begin(_ change: (Editor) -> Void) async throws -> TextSelectionMessage.State {
            let editor = Editor("one two", NSRange(location: 0, length: 3))
            change(editor)
            let state = try await session(editor).2(.begin(id: UUID()))!
            precondition(state.token == nil && editor.sets.isEmpty)
            return state
        }
        var refused = try await begin { $0.range.length = 0 }
        precondition(refused.outcome == .noSelection)
        // An empty field is supported. There is just nothing selected in it.
        refused = try await begin { $0.text = ""; $0.range = NSRange(location: 0, length: 0) }
        precondition(refused.outcome == .noSelection && refused.count == 0)
        refused = try await begin { $0.answers = false }
        precondition(refused.outcome == .unavailable)
        refused = try await begin { $0.adjustable = false }
        precondition(refused.outcome == .unsupported)
        refused = try await begin { $0.there = false }
        precondition(refused.outcome == .unavailable)
        refused = try await begin { $0.trusted = false }
        precondition(refused.outcome == .unavailable)

        let long = Editor(String(repeating: "word ", count: 5_000), NSRange(location: 0, length: 20_000))
        let large = try await session(long).2(.begin(id: UUID()))!
        precondition(large.outcome == .ready && large.count == nil)

        // The app applies the change late.
        let slow = Editor("one two", NSRange(location: 0, length: 3))
        slow.respond = { slow.delayed = (2, $0); return nil }
        let (_, _, late) = session(slow)
        let ready = try await late(.begin(id: UUID()))!
        let done = try await late(.adjust(id: UUID(), token: ready.token!, sequence: 1, edge: .end, unit: .word, forward: true))
        precondition(done?.outcome == .moved && slow.sets.count == 1 && slow.range.length == 7)

        // The app picks a range of its own. Put the old one back once, then stop.
        let odd = Editor("one two", NSRange(location: 0, length: 3))
        odd.respond = { $0.length == 3 ? $0 : NSRange(location: 0, length: 5) }
        let (_, _, other) = session(odd)
        let start = try await other(.begin(id: UUID()))!
        let ended = try await other(.adjust(id: UUID(), token: start.token!, sequence: 1, edge: .end, unit: .word, forward: true))
        precondition(ended?.outcome == .mismatch && ended?.token == nil && odd.sets.count == 2 && odd.range.length == 3)
        // The app ignores the change.
        let deaf = Editor("one two", NSRange(location: 0, length: 3))
        deaf.respond = { _ in nil }
        let (_, _, nothing) = session(deaf)
        let begun = try await nothing(.begin(id: UUID()))!
        let unmoved = try await nothing(.adjust(id: UUID(), token: begun.token!, sequence: 1, edge: .end, unit: .word, forward: true))
        precondition(unmoved?.outcome == .mismatch && deaf.sets.count == 1)
    }

    /// Change the Mac before every call that comes before the selection is set.
    static func races() async throws {
        let changes: [(String, (Editor) -> Void)] = [
            ("focus", { $0.element = AXUIElementCreateApplication(61) }),
            ("window", { $0.window = AXUIElementCreateApplication(62) }),
            ("app", { $0.there = false }),
            ("selection", { $0.range = NSRange(location: 4, length: 2) }),
            ("cleared", { $0.range.length = 0 }),
            ("length", { $0.text += "!" })
        ]
        func run(_ change: ((Editor, Int) -> Void)?) async throws -> (Editor, TextSelectionMessage.State?, calls: Int) {
            let editor = Editor("one two three", NSRange(location: 4, length: 3))
            let (_, _, ask) = session(editor)
            let token = try await ask(.begin(id: UUID()))!.token!
            editor.calls = 0
            var calls = 0
            editor.before = { count in
                if editor.sets.isEmpty { calls = count }
                change?(editor, count)
            }
            let state = try await ask(.adjust(id: UUID(), token: token, sequence: 1, edge: .end, unit: .word, forward: true))
            return (editor, state, calls)
        }
        let (still, state, calls) = try await run(nil)
        precondition(state?.outcome == .moved && still.sets.count == 1)
        var cases = 0
        for (name, change) in changes {
            for moment in 1...calls {
                let (editor, state, _) = try await run { editor, count in if count == moment { change(editor) } }
                // The final check reads the target first and the selection last.
                if ["focus", "window", "app"].contains(name), moment == calls { continue }
                precondition(editor.sets.isEmpty && state?.outcome != .moved, "\(name) before call \(moment)")
                cases += 1
            }
        }
        print("  0 selections set across \(cases) changes")
    }
}
