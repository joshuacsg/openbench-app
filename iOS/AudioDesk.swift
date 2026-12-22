import Foundation

/// The device has one audio session and one microphone. Every feature that
/// uses either asks here first, so a recording and the live microphone can
/// never run together.
@MainActor
final class AudioDesk {
    static let shared = AudioDesk()

    enum Use: CaseIterable, Sendable {
        /// Playing the Mac's sound, and sending this microphone to the Mac.
        case listening, microphone
        case dictation
        /// Recording a take on this device, and playing one back.
        case narration, review
    }

    enum Rule: Equatable, Sendable { case allow, replace, refuse }

    nonisolated static func rule(starting use: Use, while active: Use) -> Rule {
        switch (use, active) {
        // The two directions of the Mac connection share one audio graph.
        case (.listening, .microphone), (.microphone, .listening): .allow
        // Recording is never cut short by another feature, and never starts
        // over a microphone that is already in use.
        case (_, .narration), (.narration, .microphone), (.narration, .dictation): .refuse
        // Mac audio would take the session that dictation is listening on.
        case (.listening, .dictation), (.microphone, .dictation), (.review, .microphone), (.review, .dictation): .refuse
        default: .replace
        }
    }

    private struct Holder: Hashable {
        let use: Use
        let owner: ObjectIdentifier
    }
    private var holders: [Holder: () -> Void] = [:]

    init() {}

    var active: Set<Use> { Set(holders.keys.map(\.use)) }

    func canStart(_ use: Use) -> Bool {
        active.allSatisfy { $0 == use || Self.rule(starting: use, while: $0) != .refuse }
    }

    /// `stop` ends this use when a later one replaces it.
    func claim(_ use: Use, by owner: AnyObject, stop: @escaping () -> Void) -> Bool {
        let holder = Holder(use: use, owner: ObjectIdentifier(owner))
        guard holders[holder] == nil else { return true }
        guard canStart(use) else { return false }
        for (other, stop) in holders where Self.rule(starting: use, while: other.use) == .replace {
            holders[other] = nil
            stop()
        }
        holders[holder] = stop
        return true
    }

    func release(_ use: Use, by owner: AnyObject) {
        holders[Holder(use: use, owner: ObjectIdentifier(owner))] = nil
    }
}
