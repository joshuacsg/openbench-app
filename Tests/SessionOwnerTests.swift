import Foundation

@main
struct SessionOwnerTests {
    typealias Limit = SessionOwner.Limit
    static let start = ContinuousClock.now
    static func at(_ seconds: Double) -> ContinuousClock.Instant { start.advanced(by: .seconds(seconds)) }

    static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        guard condition else {
            FileHandle.standardError.write(Data("SessionOwner failed, line \(line): \(message)\n".utf8))
            exit(1)
        }
    }

    static func owned(by device: String) -> SessionOwner {
        var owner = SessionOwner()
        check(owner.enter() && owner.identify(device), "attach")
        return owner
    }

    static func main() {
        attaching()
        moving()
        refusing()
        failing()
        comingBack()
        missedNotice()
        lending()
        random()
        randomLending()
        print("SessionOwner passed (moves, refusals, failures, two devices, 20,000 random sequences)")
    }

    static func attaching() {
        var owner = SessionOwner()
        check(owner.controller == nil && owner.isFree, "starts free")
        check(owner.enter() && !owner.enter(), "two viewers took one place")
        check(owner.askable == nil && owner.ask(UUID(), from: "b", now: at(0)) == .refused(.unavailable),
              "asked a viewer that can't answer")
        check(owner.identify("a") && owner.controller == "a", "identify")
        check(!owner.identify("b") && owner.controller == "a", "an attached viewer became another device")
        check(owner.ask(UUID(), from: "a", now: at(0)) == .refused(.unavailable), "asked itself")
        owner.leave(now: at(1))
        check(owner.isFree, "an ordinary owner that leaves keeps nothing")
    }

    static func moving() {
        var owner = owned(by: "a")
        let id = UUID()
        check(owner.ask(id, from: "b", now: at(0)) == .prompt && owner.controller == "a", "a question moved control")
        check(!owner.arrive(id, now: at(1)) && owner.controller == "a", "arrived without approval")
        check(owner.answer(id, accept: true, now: at(2)) && owner.controller == "a", "approval alone moved control")
        check(!owner.arrive(UUID(), now: at(3)), "another request arrived")
        check(owner.arrive(id, now: at(3)) && owner.controller == "b", "arrival")
        check(!owner.arrive(id, now: at(3)) && !owner.answer(id, accept: false, now: at(3)), "settled twice")
        owner.reset()
        check(owner.isFree && owner.enter(), "something survived a stop")
    }

    static func refusing() {
        var owner = owned(by: "a")
        let first = UUID()
        check(owner.ask(first, from: "b", now: at(0)) == .prompt, "prompt")
        check(owner.ask(UUID(), from: "c", now: at(1)) == .refused(.anotherRequest), "second request")
        check(owner.ask(first, from: "b", now: at(1)) == .refused(.replayed), "replay")
        check(!owner.answer(UUID(), accept: true, now: at(1)), "answer to another question")
        check(owner.answer(first, accept: false, now: at(2)) && owner.controller == "a", "decline")
        check(owner.ask(UUID(), from: "b", now: at(61.9)) == .refused(.declined), "asked again too soon")
        let other = UUID()
        check(owner.ask(other, from: "c", now: at(3)) == .prompt && owner.withdraw(other), "a decline hit another device")
        check(owner.ask(UUID(), from: "b", now: at(62)) == .prompt, "still refused after a minute")
    }

    static func failing() {
        var owner = owned(by: "a")
        let late = UUID()
        _ = owner.ask(late, from: "b", now: at(0))
        check(owner.expire(now: at(29.9)) == nil, "gave up early")
        check(!owner.answer(late, accept: true, now: at(30)), "an answer after the time counted")
        guard case .unanswered? = owner.expire(now: at(30)) else { return check(false, "no reply") }
        check(owner.controller == "a", "no reply must mean keep")

        let lost = UUID()
        _ = owner.ask(lost, from: "b", now: at(40))
        _ = owner.answer(lost, accept: true, now: at(41))
        guard case .notArrived? = owner.expire(now: at(46)) else { return check(false, "arrival limit") }
        check(owner.controller == "a" && !owner.arrive(lost, now: at(46)), "a failed move lost the owner")

        // The owner leaves after agreeing. That still counts.
        let gone = UUID()
        _ = owner.ask(gone, from: "b", now: at(50))
        _ = owner.answer(gone, accept: true, now: at(51))
        owner.leave(now: at(52))
        check(!owner.isFree && owner.controller == nil && owner.arrive(gone, now: at(53)) && owner.controller == "b",
              "approved move without the old owner")
        // Before agreeing it doesn't: nobody said yes.
        var asked = owned(by: "a")
        let open = UUID()
        _ = asked.ask(open, from: "b", now: at(0))
        asked.leave(now: at(1))
        check(asked.isFree && !asked.arrive(open, now: at(1)), "took over from an owner that never answered")
    }

    static func comingBack() {
        func moved() -> SessionOwner {
            var owner = owned(by: "a")
            let id = UUID()
            _ = owner.ask(id, from: "b", now: at(0))
            _ = owner.answer(id, accept: true, now: at(0))
            _ = owner.arrive(id, now: at(0))
            return owner
        }
        var owner = moved()
        owner.leave(now: at(10))
        check(!owner.isFree && !owner.enter() && owner.controller == "b", "place not kept")
        check(owner.ask(UUID(), from: "a", now: at(11)) == .refused(.unavailable) &&
              owner.ask(UUID(), from: "c", returning: true, now: at(11)) == .refused(.unavailable) &&
              owner.ask(UUID(), from: "a", returning: true, now: at(11)) == .refused(.handedOver) && owner.isKept,
              "given to another device")
        let back = UUID()
        check(owner.ask(back, from: "b", returning: true, now: at(12)) == .welcomeBack && owner.arrive(back, now: at(13))
              && owner.controller == "b", "return")
        owner.leave(now: at(20))
        check(owner.expire(now: at(29.9)) == nil && owner.expire(now: at(30)) == .notReturned("b") && owner.isFree, "10 s")

        // Back before the old link was missed. Another device can't use this.
        owner = moved()
        check(owner.ask(UUID(), from: "a", returning: true, now: at(1)) == .refused(.handedOver) &&
              owner.ask(UUID(), from: "c", returning: true, now: at(1)) == .refused(.unavailable), "returning to another's place")
        let early = UUID()
        check(owner.ask(early, from: "b", returning: true, now: at(1)) == .welcomeBack && owner.controller == "b" &&
              owner.arrive(early, now: at(2)) && owner.controller == "b", "early return")
        check(owner.ask(UUID(), from: "b", returning: true, now: at(2)) == .welcomeBack, "its own return counted as handing over")
    }

    /// The device that gave the place away has to learn it, even if its link
    /// broke first. Nobody else hears that.
    static func missedNotice() {
        var owner = owned(by: "a")
        let id = UUID()
        _ = owner.ask(id, from: "b", now: at(0))
        check(owner.ask(UUID(), from: "a", returning: true, now: at(0)) == .refused(.anotherRequest), "asked")
        _ = owner.answer(id, accept: true, now: at(1))
        owner.leave(now: at(1))
        check(owner.isKept && !owner.isFree, "approved, and nobody attached")
        check(owner.ask(UUID(), from: "a", returning: true, now: at(2)) == .refused(.anotherRequest),
              "told before the move was certain")
        check(owner.arrive(id, now: at(3)) && !owner.isKept, "arrival")
        check(owner.ask(UUID(), from: "a", returning: true, now: at(4)) == .refused(.handedOver), "never told")
        check(owner.ask(UUID(), from: "c", returning: true, now: at(4)) == .refused(.unavailable), "told a stranger")

        // It got the place back in the ordinary way, so that is over.
        owner.leave(now: at(5))
        _ = owner.expire(now: at(15))
        check(owner.enter() && owner.identify("a"), "free place")
        owner.leave(now: at(16))
        check(owner.enter() && owner.identify("c"), "next viewer")
        check(owner.ask(UUID(), from: "a", returning: true, now: at(17)) == .refused(.unavailable), "an old move counted")

        // The other device never arrived: nothing was handed over.
        var kept = owned(by: "a")
        let lost = UUID()
        _ = kept.ask(lost, from: "b", now: at(0))
        _ = kept.answer(lost, accept: true, now: at(0))
        kept.leave(now: at(1))
        _ = kept.expire(now: at(5))
        check(kept.enter() && kept.identify("c") &&
              kept.ask(UUID(), from: "a", returning: true, now: at(6)) == .refused(.unavailable), "a failed move counted")
    }

    static func lending() {
        var owner = owned(by: "pad")
        check(!owner.lend(to: "pad", now: at(0)) && owner.lend(to: "phone", now: at(0)), "lend")
        check(owner.controller == "phone", "control")
        check(owner.renew("phone", now: at(0.7)) && !owner.renew("pad", now: at(0.7)), "renew")
        check(owner.expire(now: at(1.44)) == nil && !owner.renew("phone", now: at(1.46)), "a late beat revived it")
        check(owner.expire(now: at(1.46)) == .controllerLost("phone") && owner.controller == "pad", "750 ms")
        check(!owner.renew("phone", now: at(1.5)) && owner.controller == "pad", "control came back by itself")

        _ = owner.lend(to: "phone", now: at(2))
        check(owner.endLending() && owner.controller == "pad" && !owner.renew("phone", now: at(2.1)), "take back")

        // Nobody controls a picture that nobody can see.
        _ = owner.lend(to: "phone", now: at(3))
        owner.picture(isCurrent: false, now: at(3.1))
        check(owner.controller == nil && owner.renew("phone", now: at(3.2)) && owner.controller == nil, "stalled")
        owner.picture(isCurrent: true, now: at(3.3))
        check(owner.controller == "phone", "picture back")
        owner.picture(isCurrent: false, now: at(3.4))
        check(owner.expire(now: at(4)) == .controllerLost("phone") && owner.controller == nil, "lost while stalled")
        owner.picture(isCurrent: true, now: at(5))
        check(owner.controller == "pad", "paused forever")

        _ = owner.lend(to: "phone", now: at(6))
        owner.leave(now: at(6.1))
        check(owner.controller == nil && owner.isFree, "control without a picture")
    }

    /// Control may change only for a reason the person or the clock gave.
    static func random() {
        var generator = SystemRandomNumberGenerator()
        let devices = ["a", "b", "c", "d"]
        var moves = 0, failures = 0
        for _ in 0..<10_000 {
            var owner = Bool.random(using: &generator) ? SessionOwner() : owned(by: "a")
            var time = 0.0
            var approved: Set<UUID> = [], ids: [UUID] = [UUID()], gave: Set<String> = []
            for _ in 0..<60 {
                time += Double.random(in: 0...(Int.random(in: 0..<5, using: &generator) == 0 ? 25 : 1), using: &generator)
                let now = at(time), before = owner
                // Mostly the question that is open, sometimes an old one.
                let old = ids.randomElement(using: &generator)!
                let id = Bool.random(using: &generator) ? owner.request?.id ?? old : old
                let device = devices.randomElement(using: &generator)!
                switch Int.random(in: 0..<9, using: &generator) {
                case 0: if owner.enter() { check(before.isFree, "entered a place that was taken") }
                case 1: if before.phase == .owned(nil) { _ = owner.identify(device) }
                case 2, 3:
                    let new = UUID()
                    ids.append(new)
                    let returning = Bool.random(using: &generator)
                    let answer = owner.ask(new, from: device, returning: returning, now: now)
                    if answer == .welcomeBack {
                        check(before.controller == device, "welcomed back a stranger")
                        approved.insert(new)
                    } else { check(owner.controller == before.controller, "a question moved control") }
                    if answer == .refused(.handedOver) {
                        check(returning && gave.contains(device) && before.controller != device, "handed over without a yes")
                    }
                case 4:
                    let accept = Bool.random(using: &generator)
                    if owner.answer(id, accept: accept, now: now), accept {
                        approved.insert(id)
                        gave.insert(before.controller!)
                    }
                    check(owner.controller == before.controller, "an answer moved control")
                case 5, 6:
                    if owner.arrive(id, now: now) {
                        check(approved.contains(id) && before.request?.device == owner.controller, "arrived uninvited")
                        moves += 1
                    } else { check(owner.phase == before.phase, "a refused arrival changed something") }
                case 7:
                    let ended = owner.expire(now: now)
                    if case .notArrived? = ended {
                        failures += 1
                        check(owner.controller == before.controller, "a failed move lost the owner")
                    }
                    if case .unanswered? = ended { check(owner.controller == before.controller, "silence moved control") }
                default:
                    if !before.isFree { owner.leave(now: now) }
                    check(owner.controller == nil || owner.controller == before.controller, "leaving gave it to someone")
                }
                if let request = owner.request, let controller = owner.controller, controller == request.device {
                    check(approved.contains(request.id), "an asking device has control already")
                }
            }
        }
        check(moves > 1_000 && failures > 100, "the random run missed the point: \(moves) moves, \(failures) failures")
    }

    static func randomLending() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<10_000 {
            var owner = owned(by: "pad")
            var time = 0.0, current = true, lent = false, lastBeat = 0.0
            for _ in 0..<30 {
                time += Double.random(in: 0...0.5, using: &generator)
                let now = at(time)
                if owner.expire(now: now) != nil { lent = false }
                switch Int.random(in: 0..<5, using: &generator) {
                case 0: if owner.lend(to: "phone", now: now) { (lent, lastBeat) = (true, time); owner.picture(isCurrent: current, now: now) }
                case 1, 2: if owner.renew("phone", now: now) { check(lent, "revived"); lastBeat = time }
                case 3: current.toggle(); owner.picture(isCurrent: current, now: now)
                default: if owner.endLending() { lent = false }
                }
                if owner.controller == "phone" {
                    check(lent && current && time - lastBeat < 0.75, "the phone controls without picture or lease")
                }
                if !lent { check(owner.controller != "phone", "control after it ended") }
            }
        }
    }
}
