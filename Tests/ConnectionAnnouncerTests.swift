import Foundation

private typealias Announcer = ConnectionAnnouncer
private typealias Message = ConnectionAnnouncer.Message

/// Plays the view's part: every change restarts the wait, then settle once.
private struct Player {
    var announcer = Announcer()
    var now: TimeInterval = 100
    var log: [Announcer.Announcement] = []
    var heard: [Message] { log.map(\.message) }

    mutating func hold(_ phase: Announcer.Phase, _ attempt: Int = 0, for duration: TimeInterval = 2, held: Bool = false) {
        announcer.observe(.init(phase: phase, attempt: attempt, held: held), at: now)
        if duration >= Announcer.settleTime {
            if let next = announcer.settle(at: now + Announcer.settleTime) { log.append(next) }
            // A redraw may ask again. It must not repeat anything.
            precondition(announcer.settle(at: now + duration) == nil)
        }
        now += duration
    }
}

@main
private enum ConnectionAnnouncerTests {
    static func main() throws {
        session()
        rapidChanges()
        countdown()
        gaps()
        identity()
        failures()
        secondLoss()
        inputHold()
        background()
        try languages()
        print("Connection announcements passed (session, debounce, gaps, identity, failures, input holds, languages)")
    }

    static func session() {
        var player = Player()
        player.hold(.connecting)
        player.hold(.waiting)
        player.hold(.picture, for: 60)
        for attempt in 1...6 {
            player.hold(.retrying, attempt, for: 1)
            player.hold(.connecting, attempt, for: 3)
        }
        player.hold(.waiting, for: 0.2)
        player.hold(.picture, for: 60)
        player.hold(.idle)
        precondition(player.heard == [.connecting, .waiting, .pictureReady, .lost, .stillTrying, .reconnected],
                     "\(player.heard)")
        // Focus replaces speech on the card. The countdown never takes it.
        precondition(player.log.map(\.focus) == [.card, nil, .controls, .card, nil, .controls])
        precondition(player.log.filter(\.urgent).map(\.message) == [.lost])
        // A second outage is news again.
        player.hold(.picture)
        player.hold(.retrying, 1)
        player.hold(.picture)
        precondition(player.heard.suffix(2) == [.lost, .reconnected])
    }

    /// The hold card speaks for itself, and the controls behind it are hidden.
    static func inputHold() {
        for returning in [Announcer.Phase.picture, .viewOnly] {
            var player = Player()
            player.hold(.connecting)
            player.hold(.picture, for: 60)
            player.hold(.picture, for: 4, held: true)
            player.hold(.retrying, 1, for: 5)
            player.hold(.connecting, 1)
            player.hold(.waiting, for: 0.2)
            player.log = []
            player.hold(returning, for: 30, held: true)
            precondition(player.log.isEmpty, "spoke or moved focus over the hold card: \(player.log)")
            player.hold(returning, for: 30)
            precondition(player.log.isEmpty, "Resume was announced twice: \(player.log)")
        }
        // Freezing and resuming without an outage is the card's news too.
        var player = Player()
        player.hold(.picture)
        player.log = []
        for _ in 0..<3 {
            player.hold(.picture, for: 8, held: true)
            player.hold(.picture, for: 8)
        }
        precondition(player.log.isEmpty, "\(player.heard)")
        // The next loss is still urgent, and an outage without a hold still ends aloud.
        player.hold(.retrying, 1)
        player.hold(.picture)
        precondition(player.log.map(\.message) == [.lost, .reconnected] && player.log.map(\.focus) == [.card, .controls])
        // A hold that ended while the picture was away leaves the return to be spoken.
        player.log = []
        player.hold(.picture, held: true)
        player.hold(.retrying, 1)
        player.hold(.picture)
        precondition(player.heard == [.lost, .reconnected], "\(player.heard)")
    }

    static func rapidChanges() {
        for final in [Announcer.Phase.picture, .retrying] {
            var player = Player()
            player.hold(.connecting)
            player.hold(.picture)
            player.log = []
            for index in 0..<100 { player.hold(index.isMultiple(of: 2) ? .retrying : .picture, 1, for: 0.005) }
            player.hold(final, 1)
            precondition(player.heard == (final == .picture ? [] : [.lost]), "\(final) \(player.heard)")
        }
        // The first automatic retry comes after exactly the settling time.
        var player = Player()
        player.hold(.picture)
        player.hold(.retrying, 1, for: 0.4)
        player.hold(.connecting, 1, for: 15)
        precondition(player.heard == [.pictureReady, .lost])
    }

    static func countdown() {
        var player = Player()
        player.hold(.picture)
        player.hold(.retrying, 2)
        player.log = []
        for _ in 0..<60 { player.hold(.retrying, 2, for: 1) }
        precondition(player.heard.isEmpty)
    }

    static func gaps() {
        for (gap, expected) in [(0.8, 0), (1.2, 1)] {
            var player = Player()
            player.hold(.waiting)
            player.hold(.picture)
            player.log = []
            player.hold(.waiting, for: gap)
            player.hold(.picture)
            precondition(player.heard == Array(repeating: .pictureReady, count: expected), "\(gap) \(player.heard)")
        }
    }

    static func identity() {
        var player = Player()
        player.hold(.connecting)
        player.hold(.checking, for: 0.2) // The usual case is too quick to mention.
        player.hold(.picture)
        precondition(player.heard == [.connecting, .pictureReady])
        player = Player()
        player.hold(.connecting)
        player.hold(.checking, for: 8)
        player.hold(.unverified, for: 30)
        player.hold(.checking)
        player.hold(.unverified)
        player.hold(.viewOnly)
        player.hold(.picture)
        precondition(player.heard == [.connecting, .checking, .unverified, .checking, .unverified, .viewOnly, .verified])
        precondition(player.log[2] == .init(message: .unverified, focus: .card, urgent: true))
        player = Player()
        player.hold(.checking, for: 6)
        player.hold(.wrongMac, for: 600)
        player.hold(.connecting, 1)
        precondition(player.heard == [.checking, .wrongMac, .connecting])
    }

    static func failures() {
        var player = Player()
        player.hold(.connecting, for: 15)
        player.hold(.retrying, 1)
        player.hold(.connecting, 1)
        precondition(player.heard == [.connecting, .unreachable], "claimed a lost connection that never existed")
        player.hold(.picture)
        precondition(player.heard.last == .pictureReady, "claimed to reconnect to a Mac it had never reached")
        player.hold(.retrying, 1)
        player.hold(.picture)
        precondition(player.heard.suffix(2) == [.lost, .reconnected])
        player.hold(.failed)
        player.hold(.connecting, 1)
        player.hold(.failed)
        precondition(player.heard.suffix(3) == [.failed, .connecting, .failed])
    }

    /// Connected without a verified picture in between is still connected.
    static func secondLoss() {
        for (phase, message) in [(Announcer.Phase.waiting, Message.waiting), (.viewOnly, .viewOnly),
                                 (.unverified, .unverified), (.checking, .checking)] {
            var player = Player()
            for _ in 0..<2 {
                player.hold(.connecting)
                player.hold(phase, for: 600)
                player.hold(.retrying, 1)
                for attempt in 2...4 { player.hold(.connecting, attempt) }
            }
            precondition(player.heard == [.connecting, message, .lost, message, .lost], "\(phase) \(player.heard)")
            precondition(player.log.last == .init(message: .lost, focus: .card, urgent: true))
            // Too brief to be spoken is too brief to count as connected.
            player.hold(phase, for: 0.2)
            player.hold(.retrying, 1)
            precondition(player.heard.count == 5, "\(phase) \(player.heard)")
        }
        // The picture after a spoken loss is a recovery, also with a long wait.
        var player = Player()
        player.hold(.picture)
        player.hold(.retrying, 1)
        player.hold(.waiting)
        player.hold(.picture)
        precondition(player.heard == [.pictureReady, .lost, .waiting, .reconnected])
    }

    static func background() {
        var player = Player()
        player.hold(.picture)
        player.announcer.resume() // Hidden. The view stops observing.
        player.now += 600
        player.hold(.retrying, 3)
        precondition(player.heard == [.pictureReady, .lost])
        player.announcer.resume()
        player.hold(.picture)
        player.hold(.picture)
        precondition(player.heard == [.pictureReady, .lost, .pictureReady])
    }

    /// The bundle's strings are not available to a command-line test, so read
    /// the catalog the app compiles.
    static func languages() throws {
        let path = "Localizations/Localizable.xcstrings"
        let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)))
        let strings = (catalog as! [String: Any])["strings"] as! [String: Any]
        let named: [Message] = [.connecting, .unreachable, .stillTrying, .failed, .disconnected]
        for message in Message.allCases {
            let key = message.text("%@")
            precondition(key.contains("%@") == named.contains(message), key)
            let entry = strings[key] as? [String: Any]
            let values = entry?["localizations"] as? [String: Any] ?? [:]
            precondition(values.count == 9, "\(key) has \(values.count) languages")
            for (language, value) in values {
                let unit = (value as! [String: Any])["stringUnit"] as! [String: String]
                let text = unit["value"]!
                precondition(!text.isEmpty && text.contains("%@") == named.contains(message), "\(language) \(key)")
            }
        }
    }
}
