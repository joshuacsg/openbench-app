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
        var chain = 0 // 0 nothing, 1 previewed, 2 confirmed

        mutating func see(_ event: RoomHold.Event) {
            switch event {
            case .hold(let captured) where !held: held = true; picture = captured && plugged; chain = 0
            case .hold: break
            case .preview: if held, chain == 0 { chain = 1 }
            case .keepHolding: chain = 0
            case .confirm(let current): if held, chain == 1, plugged, current { chain = 2 }
            case .drawn: if chain == 2 { held = false; picture = false; chain = 0 }
            case .resumeTimedOut, .streamLost, .background: if chain == 2 { chain = 1 }
            case .imageLost: picture = false
            case .displayRemoved: plugged = false; picture = false; if chain == 2 { chain = 1 }
            case .displayReturned: plugged = true
            case .rotated, .foreground: break
            case .sessionEnded: held = false; picture = false; chain = 0
            }
        }
    }

    static func main() {
        var random = Random(state: 24)
        let events: [RoomHold.Event] = [
            .hold(captured: true), .hold(captured: false), .preview, .keepHolding, .confirm(current: true),
            .confirm(current: false), .drawn, .resumeTimedOut, .imageLost, .displayRemoved, .displayReturned,
            .streamLost, .rotated, .background, .foreground
        ]
        var steps = 0, held = 0, resumed = 0, black = 0
        for _ in 0..<1_000 {
            var room = RoomHold(), audience = Audience()
            for event in [.displayReturned, .hold(captured: .random(using: &random))] as [RoomHold.Event] {
                room.handle(event)
                audience.see(event)
            }
            for _ in 0..<40 {
                let event = events.randomElement(using: &random)!
                let before = room.output
                room.handle(event)
                audience.see(event)
                steps += 1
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
                precondition(room.roomDrawsVideo == (!audience.held || audience.chain == 2))
            }
        }
        print("\(steps) random events: \(held) held, \(black) of them black, \(resumed) resumed, 0 unconfirmed live pictures")
        fflush(nil)
        precondition(resumed > 50 && black > 1_000)

        // The backlog's own sequence, with every interruption named.
        var room = RoomHold()
        room.handle(.displayReturned)
        precondition(room.output == .live && !room.engaged)
        room.handle(.hold(captured: true))
        for event in [RoomHold.Event.rotated, .streamLost, .foreground, .background, .drawn, .confirm(current: true)] {
            room.handle(event)
            precondition(room.output == .image, "\(event)")
        }
        room.handle(.displayRemoved)
        room.handle(.displayReturned)
        room.handle(.rotated)
        precondition(room.output == .black, "A returning cable must not bring anything back")
        room.handle(.preview)
        room.handle(.confirm(current: false))
        room.handle(.drawn)
        precondition(room.output == .black, "No current picture, no resume")
        room.handle(.confirm(current: true))
        precondition(room.output == .black && room.roomDrawsVideo)
        room.handle(.streamLost)
        room.handle(.drawn)
        precondition(room.output == .black, "A lost stream cancels the confirmation")
        room.handle(.confirm(current: true))
        room.handle(.drawn)
        precondition(room.output == .live && !room.engaged)
        // A failed capture is black, not live. Ending the session clears it.
        room.handle(.hold(captured: false))
        precondition(room.output == .black)
        room.handle(.sessionEnded)
        precondition(!room.engaged && room.output == .live)
        print("Named hold, cable, reconnect, rotation and resume sequences passed")
    }
}
