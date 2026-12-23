import Foundation

/// One reviewed draft dictated in phrases, each in one language. A phrase
/// settles when its final words arrive or when they take too long. Results
/// carry the generation of their phrase, so a late one can't reach the next.
struct DictationSegments: Equatable {
    struct Phrase: Equatable {
        let locale: String
        let text: String
    }

    enum Phase: Equatable {
        case idle
        /// Recognition was asked for, but no sound has reached it yet.
        case starting
        case listening
        /// Waiting for the last words before the next language.
        case finishing(next: String)
    }

    enum Event: Equatable {
        case start(locale: String, draft: String)
        case flowing(Int)
        case partial(Int, String)
        case final(Int, String)
        case failed(Int)
        case switchLocale(String)
        case timeout(Int)
        case stop
    }

    private(set) var phase = Phase.idle
    private(set) var locale = ""
    private(set) var generation = 0
    private(set) var phrases: [Phrase] = []
    /// Between two languages. Words spoken now may be missed.
    private(set) var switching = false
    var finishing: Bool { if case .finishing = phase { true } else { false } }
    private var typed = ""
    private var partial = ""

    var draft: String {
        (phrases.map(\.text) + [partial]).reduce(typed, Self.join)
    }

    /// Returns false for an event that is late or doesn't apply now.
    @discardableResult
    mutating func apply(_ event: Event) -> Bool {
        switch event {
        case .start(let locale, let draft):
            guard phase == .idle else { return false }
            (typed, phrases, partial, switching) = (draft, [], "", false)
            begin(locale)
        case .flowing(let id):
            guard id == generation, phase == .starting else { return false }
            phase = .listening
            switching = false
        case .partial(let id, let text):
            guard id == generation, phase != .idle, !text.isEmpty else { return false }
            partial = text
        case .final(let id, let text):
            guard id == generation, phase != .idle else { return false }
            if !text.isEmpty { partial = text }
            settle()
        case .failed(let id):
            guard id == generation, phase != .idle else { return false }
            settle()
        case .switchLocale(let next):
            guard phase == .listening, next != locale else { return false }
            phase = .finishing(next: next)
            switching = true
        case .timeout(let id):
            guard id == generation, case .finishing = phase else { return false }
            settle()
        case .stop:
            guard phase != .idle else { return false }
            phase = .listening
            settle()
        }
        return true
    }

    private mutating func begin(_ locale: String) {
        self.locale = locale
        generation += 1
        phase = .starting
    }

    private mutating func settle() {
        if !partial.isEmpty { phrases.append(Phrase(locale: locale, text: partial)) }
        partial = ""
        if case .finishing(let next) = phase { begin(next); return }
        generation += 1
        phase = .idle
        switching = false
    }

    /// One space between phrases, but none next to Chinese or Japanese text.
    static func join(_ first: String, _ second: String) -> String {
        guard let last = first.last, let next = second.first else { return first + second }
        if last.isWhitespace || next.isWhitespace || writesWithoutSpaces(last) || writesWithoutSpaces(next) {
            return first + second
        }
        return first + " " + second
    }

    private static func writesWithoutSpaces(_ character: Character) -> Bool {
        guard let value = character.unicodeScalars.first?.value else { return false }
        return switch value {
        case 0x3000...0x30FF, 0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x3FFFF: true
        default: false
        }
    }
}
