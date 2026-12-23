import Foundation

@main
struct SharingSummaryTests {
    static func main() throws {
        // All 512 combinations of the nine optional states.
        for bits in 0..<512 {
            var state = SharingState(streaming: true, viewers: .connected(1))
            state.attached = bits & 1 != 0
            state.listening = bits & 2 != 0
            state.microphone = bits & 4 != 0
            state.clipboard = bits & 8 != 0
            state.display = bits & 16 != 0
            state.cover = bits & 32 != 0
            state.fileToMac = bits & 64 != 0
            state.fileFromMac = bits & 128 != 0
            state.job = bits & 256 != 0
            var rows: [SharingState.Row] = [.screen, state.attached ? .paired : .unverified]
            if state.listening { rows.append(.item(.audio)) }
            if state.microphone { rows.append(.item(.microphone)) }
            if state.clipboard { rows.append(.item(.clipboard)) }
            if state.display { rows.append(.item(.display)) }
            if state.cover { rows.append(.item(.cover)) }
            if state.fileToMac { rows.append(.item(.fileToMac)) }
            if state.fileFromMac { rows.append(.item(.fileFromMac)) }
            if state.job { rows.append(.item(.job)) }
            precondition(state.rows == rows, "combination \(bits)")
            // The summary lists the same items, except a job nobody could ask for.
            let listed = state.rows.compactMap { if case .item(let item) = $0 { item } else { nil } }
            precondition(state.used == [.screen] + listed.filter { $0 != .job || state.attached }, "summary \(bits)")
        }
        precondition(SharingState().rows.isEmpty)
        precondition(SharingState(streaming: true).rows == [.screen], "nobody connected, nobody to verify")
        precondition(SharingState(stopping: true).rows == [.screen], "an engine that hasn't exited stays listed")
        precondition(SharingState(job: true).rows.isEmpty && SharingState(stopping: true, job: true).rows == [.screen],
                     "a job outlives the stream, but nobody can reach it")

        // One attachment never vouches for a second viewer.
        for (viewers, attached, unverified) in [
            (EngineViewers.Count.connected(1), true, false), (.connected(2), true, true), (.connected(1), false, true),
            (.uncertain(atMost: 1), true, false), (.uncertain(atMost: 2), true, true), (.none, true, false)
        ] {
            let state = SharingState(streaming: true, viewers: viewers, attached: attached)
            precondition(state.includesUnverified == unverified && state.rows.contains(.unverified) == unverified)
        }

        // A run collects what it used, even if it ended earlier.
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        var log = SharingLog()
        precondition(!log.observe(SharingState(streaming: true)) && !log.finish(at: end) && log.last == nil,
                     "a stream nobody watched is not a session")
        var state = SharingState(streaming: true, viewers: .connected(1), attached: true)
        precondition(log.observe(state) && !log.observe(state))
        state.microphone = true
        precondition(log.observe(state))
        state.microphone = false
        state.listening = true
        precondition(log.observe(state) && log.last?.items == [.screen: .open, .microphone: .open, .audio: .open])

        // The host dies here. What was saved says so.
        var crashed = SharingLog(saved: log.data)
        precondition(crashed.unexpected && crashed.unchecked == [.screen, .audio, .microphone])
        crashed.check(final: false) { $0 == .screen ? .normal : nil }
        precondition(crashed.unchecked == [.audio, .microphone] && crashed.last?.items[.audio] == .open)
        crashed.check(final: true) { _ in nil }
        precondition(crashed.last?.items == [.screen: .normal, .audio: .check, .microphone: .check])
        precondition(SharingLog(saved: crashed.data).unexpected, "still unexpected after another relaunch")

        precondition(log.finish(at: end) && !log.unexpected && !log.finish(at: end))
        log.check(final: false) { $0 == .microphone ? .restored : .normal }
        precondition(log.unchecked.isEmpty && log.last?.items[.microphone] == .restored)

        // Survives a relaunch, and holds nothing but kinds, outcomes and time.
        let data = log.data!
        let again = SharingLog(saved: data)
        precondition(again.last == log.last && !again.unexpected)
        let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(Set(json.keys) == ["endedAt", "items"])
        let items = json["items"] as! [String: String]
        precondition(items == ["screen": "normal", "audio": "normal", "microphone": "restored"])

        // Only the last one is kept, and Clear leaves nothing.
        var next = again
        precondition(next.observe(SharingState(streaming: true, viewers: .connected(1))))
        precondition(next.last == LastSharing(items: [.screen: .open]))
        next.clear()
        precondition(next.data == nil && SharingLog(saved: nil).last == nil && SharingLog(saved: Data("x".utf8)).last == nil)

        // What an earlier version saved still reads, and the new kinds survive too.
        let old = SharingLog(saved: Data(#"{"endedAt":0,"items":{"screen":"normal","display":"check"}}"#.utf8))
        precondition(old.last?.items == [.screen: .normal, .display: .check] && !old.unexpected)
        var full = SharingLog()
        precondition(full.observe(SharingState(streaming: true, viewers: .connected(1), attached: true, cover: true,
                                               fileToMac: true, fileFromMac: true, job: true)))
        let kinds: [SharingItem] = [.screen, .cover, .fileToMac, .fileFromMac, .job]
        precondition(SharingLog(saved: full.data).unchecked == kinds)

        // A Stop stays visible until it worked.
        var stops = SharingStops()
        let start = ContinuousClock.now
        stops.ask(.audio, now: start)
        stops.ask(.audio, now: start.advanced(by: .seconds(1)))
        precondition(stops.phase(.audio, now: start) == .stopping && stops.phase(.display, now: start) == .none)
        precondition(stops.phase(.audio, now: start.advanced(by: .seconds(2))) == .failed, "asking again must not reset it")
        stops.settle(state)
        precondition(stops.phase(.audio, now: start) == .stopping)
        state.listening = false
        stops.settle(state)
        precondition(stops.phase(.audio, now: start) == .none)

        // A stream switched on again isn't the one that was told to stop.
        stops.ask(.screen, now: start)
        stops.ask(.display, now: start)
        stops.settle(SharingState(stopping: true, display: true))
        precondition(stops.phase(.screen, now: start) == .stopping)
        stops.settle(SharingState(streaming: true, display: true))
        precondition(stops.phase(.screen, now: start) == .none, "the new run took over the old stop")
        precondition(stops.phase(.display, now: start) == .stopping, "only the screen's stop ends with a new run")
        print("Sharing summary passed (512 combinations, saved keys, crash and stop states)")
    }
}
