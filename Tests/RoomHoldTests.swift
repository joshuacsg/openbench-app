import Foundation

private struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@main
private enum RoomHoldTests {
    /// The rules restated from the room's side, without reading the machine's
    /// private flags: which unbroken chain of events may show the live picture.
    private struct Audience {
        var held = false, picture = false, plugged = false
        var chain = 0 // 0 nothing, 1 previewed, 2 tapped, 3 proven
        /// Counted here, so an answer only fits the tap it was asked for.
        var taps = 0
        var waiting: Int? { chain == 2 ? taps : nil }

        mutating func see(_ event: RoomHold.Event) {
            switch event {
            case .hold(let captured) where !held: held = true; picture = captured && plugged; chain = 0
            case .hold: break
            case .preview: if held, chain == 0 { chain = 1 }
            case .keepHolding: chain = 0
            case .ask: if held, chain == 1, plugged { chain = 2; taps += 1 }
            case .confirm(let request, let current): if request == waiting { chain = current ? 3 : 1 }
            case .drawn: if chain == 3 { held = false; picture = false; chain = 0 }
            case .resumeTimedOut: if chain == 3 { chain = 1 }
            case .streamLost, .background: if chain >= 2 { chain = 1 }
            case .imageLost: picture = false
            case .displayRemoved: plugged = false; picture = false; if chain >= 2 { chain = 1 }
            case .displayReturned: plugged = true
            case .rotated, .foreground: break
            case .sessionEnded: held = false; picture = false; chain = 0
            }
        }
    }

    static func main() {
        var random = Random(state: 24)
        let events: [RoomHold.Event] = [
            .hold(captured: true), .hold(captured: false), .preview, .keepHolding, .ask, .ask, .ask, .drawn,
            .drawn, .resumeTimedOut, .imageLost, .displayRemoved, .displayReturned, .streamLost, .rotated,
            .background, .foreground
        ]
        var steps = 0, held = 0, resumed = 0, black = 0, late = 0
        for _ in 0..<1_000 {
            var room = RoomHold(), audience = Audience()
            var unanswered: [Int] = []
            for event in [.displayReturned, .hold(captured: .random(using: &random))] as [RoomHold.Event] {
                room.handle(event)
                audience.see(event)
            }
            for _ in 0..<40 {
                var event = events.randomElement(using: &random)!
                // The proof takes up to two seconds. Anything can happen first.
                if !unanswered.isEmpty, Int.random(in: 0..<4, using: &random) == 0 {
                    let request = unanswered.remove(at: .random(in: unanswered.indices, using: &random))
                    if request != audience.waiting { late += 1 }
                    event = .confirm(request: request, current: Int.random(in: 0..<4, using: &random) > 0)
                }
                let before = room.output, waiting = room.asking
                room.handle(event)
                audience.see(event)
                steps += 1
                precondition(room.asking == audience.waiting, "\(event) left the wrong tap waiting")
                if let request = room.asking, request != waiting { unanswered.append(request) }
                if audience.held {
                    held += 1
                    precondition(room.output != .live, "\(event) showed the live picture during a hold")
                    precondition(room.output == (audience.picture ? .image : .black), "\(event) left \(room.output)")
                    if room.output == .black { black += 1 }
                } else {
                    precondition(room.output == .live && !room.previewing && !room.resuming)
                }
                if before != .live, room.output == .live {
                    precondition(event == .drawn, "\(event) released the hold")
                    resumed += 1
                }
                // Either the room or the preview draws, never both.
                precondition(room.roomDrawsVideo == (!audience.held || audience.chain == 3))
            }
        }
        print("\(steps) random events: \(held) held, \(black) of them black, \(resumed) resumed, \(late) late answers, 0 unconfirmed live pictures")
        fflush(nil)
        precondition(resumed > 50 && black > 1_000 && late > 200)

        // The backlog's own sequence, with every interruption named.
        var room = RoomHold()
        room.handle(.displayReturned)
        precondition(room.output == .live && !room.engaged)
        room.handle(.hold(captured: true))
        for event in [RoomHold.Event.rotated, .streamLost, .foreground, .background, .drawn, .ask,
                      .confirm(request: 1, current: true)] {
            room.handle(event)
            precondition(room.output == .image, "\(event)")
        }
        room.handle(.displayRemoved)
        room.handle(.displayReturned)
        room.handle(.rotated)
        precondition(room.output == .black, "A returning cable must not bring anything back")
        room.handle(.preview)
        room.handle(.confirm(request: tap(&room), current: false))
        room.handle(.drawn)
        precondition(room.output == .black && room.asking == nil, "No current picture, no resume")
        room.handle(.confirm(request: tap(&room), current: true))
        precondition(room.output == .black && room.roomDrawsVideo)
        room.handle(.streamLost)
        room.handle(.drawn)
        precondition(room.output == .black, "A lost stream cancels the confirmation")
        room.handle(.confirm(request: tap(&room), current: true))
        room.handle(.drawn)
        precondition(room.output == .live && !room.engaged)
        // A failed capture is black, not live. Ending the session clears it.
        room.handle(.hold(captured: false))
        precondition(room.output == .black)
        room.handle(.sessionEnded)
        precondition(!room.engaged && room.output == .live)
        print("Named hold, cable, reconnect, rotation and resume sequences passed")
        withdrawnTaps()
    }

    private static func tap(_ room: inout RoomHold) -> Int {
        room.handle(.ask)
        guard let request = room.asking else { preconditionFailure("The tap was not taken") }
        return request
    }

    /// The proof for a tap arrives after the person, the cable, the stream or
    /// the session took that tap back, with a new preview already open.
    private static func withdrawnTaps() {
        let interruptions: [(String, [RoomHold.Event])] = [
            ("Keep holding", [.keepHolding]),
            ("a pulled cable", [.displayRemoved, .displayReturned]),
            ("a lost stream", [.streamLost]),
            ("another app", [.background, .foreground]),
            ("a new session", [.sessionEnded, .hold(captured: true)])
        ]
        for (name, events) in interruptions {
            var room = RoomHold()
            for event in [.displayReturned, .hold(captured: true), .preview] as [RoomHold.Event] { room.handle(event) }
            let first = tap(&room)
            for event in events + [.preview] { room.handle(event) }
            room.handle(.confirm(request: first, current: true))
            room.handle(.drawn)
            precondition(room.engaged && !room.roomDrawsVideo && room.output != .live, "\(name) did not withdraw the tap")
            // The old answer must not use up a second tap either.
            let second = tap(&room)
            room.handle(.confirm(request: first, current: true))
            precondition(second != first && room.asking == second && !room.resuming, "\(name): the first answer counted")
            room.handle(.confirm(request: second, current: true))
            room.handle(.drawn)
            precondition(room.output == .live, "\(name): the second tap did nothing")
        }
        print("Late answers to \(interruptions.count) withdrawn taps kept the room held")
    }
}
