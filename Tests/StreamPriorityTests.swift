import CoreGraphics
import Foundation

/// Stands in for the paired Mac and the stream.
@MainActor
private final class Peer {
    var told: [StreamPriorityMessage] = []
    var streamed: [StreamSettings] = []
    /// What a monitor sends each time it reconnects. nil is the stored settings.
    var monitor: StreamSettings?
    var reachable = true

    func wire(_ control: StreamPriorityControl) {
        control.use(tellMac: { message in
            guard self.reachable else { return false }
            self.told.append(message)
            return true
        }, apply: { preset in
            self.streamed.append(preset)
            self.monitor = preset
        }, restore: { user, stream in
            if stream { self.streamed.append(user) }
            self.monitor = nil
        })
    }
}

@main @MainActor
private enum StreamPriorityTests {
    static let user = StreamSettings(fps: 30, bitrateKbps: 5_000, maxDimension: 1920)
    static let suite = "fastport-stream-priority-tests-\(ProcessInfo.processInfo.processIdentifier)"

    static func main() async throws {
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        mapping()
        gaps()
        details()
        hiddenByDefault()
        try await choosing()
        try await switching()
        try await reconnecting()
        try await changedOnMac()
        try await lateEcho()
        try await unanswered()
        try await macSide()
        print("StreamPriority checks passed")
    }

    static func mapping() {
        for edge: UInt32 in [1280, 1920, 2560, 3840, 0] {
            for fps: UInt32 in [20, 30, 60, 120] {
                for kbps: UInt32 in [5_000, 30_000] {
                    let user = StreamSettings(fps: fps, bitrateKbps: kbps, maxDimension: edge)
                    precondition(StreamPriority.automatic.settings(for: user) == user)
                    precondition(StreamPriority.text.settings(for: user)
                        == StreamSettings(fps: 20, bitrateKbps: kbps, maxDimension: edge))
                    precondition(StreamPriority.motion.settings(for: user)
                        == StreamSettings(fps: max(30, fps), bitrateKbps: kbps, maxDimension: 1280))
                }
            }
        }
        // The Mac can report values the viewer's menu doesn't offer.
        let odd = StreamSettings(fps: 12, bitrateKbps: 2_000, maxDimension: 960)
        precondition(StreamPriority.text.settings(for: odd) == odd)
        precondition(StreamPriority.motion.settings(for: odd).maxDimension == 960)
    }

    static func gaps() {
        precondition(FrameGaps(presented: []) == nil && FrameGaps(presented: [4]) == nil)
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }
        let even = FrameGaps(presented: (0...100).map { Double($0) * 0.05 })!
        precondition(even.count == 100 && near(even.p50, 0.05) && near(even.p95, 0.05) && near(even.longest, 0.05))
        // Gaps of 1, 2, … 20 ms, handed over out of order as Metal may do.
        var time = 0.0
        let times = [0.0] + (1...20).map { gap in time += Double(gap) / 1000; return time }
        let ramp = FrameGaps(presented: times.reversed())!
        precondition(near(ramp.p50, 0.010) && near(ramp.p95, 0.019) && near(ramp.longest, 0.020))
        // One freeze in a hundred frames shows as the longest gap, not in p95.
        let frozen = FrameGaps(presented: (0...100).map { Double($0) * 0.02 + ($0 > 50 ? 1.5 : 0) })!
        precondition(near(frozen.p95, 0.02) && near(frozen.longest, 1.52))
    }

    static func details() {
        let size = CGSize(width: 1920, height: 1240)
        precondition(StreamPriority.text.detail(picture: size, fps: 20) == "Text · 1920 × 1240 · 20 fps")
        precondition(StreamPriority.motion.detail(picture: size, fps: 31) == "Motion · 1920 × 1240 · 31 fps")
        precondition(StreamPriority.automatic.detail(picture: size, fps: 20) == nil)
        precondition(StreamPriority.text.detail(picture: .zero, fps: 0) == nil)
        let big = CGSize(width: 3024, height: 1964), small = CGSize(width: 1440, height: 900)
        func reduced(_ width: CGFloat, _ requested: UInt32, _ display: CGSize?) -> Bool {
            StreamPriority.isReduced(picture: CGSize(width: width, height: width * 0.65), requested: requested, display: display)
        }
        precondition(reduced(1440, 1920, big) && reduced(1440, 0, big))
        precondition(!reduced(1920, 1920, big) && !reduced(3024, 0, big))
        precondition(!reduced(1440, 1920, small), "A small display isn't a slow connection")
        precondition(!reduced(720, 1920, nil), "Claimed something about an unknown display")
    }

    static func hiddenByDefault() {
        precondition(!StreamPriority.isTrial(["FastPort"]) && !StreamPriority.isTrial())
        precondition(StreamPriority.isTrial(["FastPort", "--stream-priority-trial"]))
        let peer = Peer(), control = StreamPriorityControl(isTrial: false)
        peer.wire(control)
        control.connected()
        precondition(control.welcome(fps: 30, maxDimension: 1920))
        control.supportChanged(true)
        control.choose(.motion)
        precondition(!control.isOffered && control.choice == .automatic && peer.told.isEmpty && peer.streamed.isEmpty)
    }

    static func stored() -> UserDefaults {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(30, forKey: "stream.fps")
        defaults.set(5_000, forKey: "stream.bitrateKbps")
        defaults.set(1920, forKey: "stream.maxDimension")
        return defaults
    }
    static func untouched(_ defaults: UserDefaults) -> Bool {
        defaults.integer(forKey: "stream.fps") == 30 && defaults.integer(forKey: "stream.bitrateKbps") == 5_000
            && defaults.integer(forKey: "stream.maxDimension") == 1920
    }

    static func ready(_ peer: Peer, _ defaults: UserDefaults, patience: Duration = .seconds(5)) -> StreamPriorityControl {
        let control = StreamPriorityControl(isTrial: true, defaults: defaults, patience: patience)
        peer.wire(control)
        control.connected()
        precondition(control.welcome(fps: 30, maxDimension: 1920))
        control.supportChanged(true)
        return control
    }
    static func answer(_ control: StreamPriorityControl, _ message: StreamPriorityMessage) {
        control.answered(try! JSONEncoder().encode(message))
    }

    static func choosing() async throws {
        let peer = Peer(), defaults = stored(), control = ready(peer, defaults)
        precondition(control.isOffered)
        control.choose(.motion)
        precondition(peer.told == [StreamPriorityMessage(active: true, fps: 30, maxDimension: 1280)])
        precondition(peer.streamed.isEmpty, "Applied before the Mac agreed")
        // An answer to something else doesn't count.
        answer(control, StreamPriorityMessage(active: true, fps: 20, maxDimension: 1920))
        precondition(peer.streamed.isEmpty)
        answer(control, peer.told[0])
        answer(control, peer.told[0])
        precondition(peer.streamed == [StreamSettings(fps: 30, bitrateKbps: 5_000, maxDimension: 1280)])
        // Every restart of the capture brings another Welcome.
        for _ in 0..<3 { precondition(!control.welcome(fps: 30, maxDimension: 1280)) }
        control.choose(.motion)
        precondition(peer.streamed.count == 1 && peer.monitor == peer.streamed[0], "More than one message per tap")

        // The hand-picked settings are sent by the menu itself.
        control.settingsEdited()
        precondition(control.choice == .automatic && peer.streamed.count == 1 && peer.told.last?.active == false)

        control.choose(.text)
        answer(control, peer.told.last!)
        precondition(peer.streamed.last == StreamSettings(fps: 20, bitrateKbps: 5_000, maxDimension: 1920))
        control.choose(.automatic)
        precondition(peer.streamed.count == 3 && peer.streamed.last == user && peer.monitor == nil)
        precondition(untouched(defaults))
    }

    /// A second preset without an answer leaves the first one running in the
    /// engine. Automatic has to end that one too.
    static func switching() async throws {
        enum End: CaseIterable { case tap, timeout, unreachable, edited }
        for end in End.allCases {
            let peer = Peer(), control = ready(peer, stored(), patience: end == .timeout ? .milliseconds(80) : .seconds(5))
            control.choose(.text)
            answer(control, peer.told[0])
            let text = StreamSettings(fps: 20, bitrateKbps: 5_000, maxDimension: 1920)
            precondition(peer.streamed == [text])
            peer.reachable = end != .unreachable
            control.choose(.motion)
            switch end {
            case .tap: control.choose(.automatic)
            case .timeout: try await Task.sleep(for: .milliseconds(400))
            case .unreachable: break
            case .edited:
                // The menu sends the new settings to the stream and the monitor.
                control.settingsEdited()
                control.choose(.motion)
                control.choose(.automatic)
                precondition(peer.streamed == [text], "Nothing was left to undo")
                continue
            }
            precondition(control.choice == .automatic)
            precondition(peer.streamed == [text, user], "\(end): the first preset still runs, \(peer.streamed)")
            precondition(peer.monitor == nil, "\(end): the monitor would get the preset again")
        }
    }

    static func reconnecting() async throws {
        let peer = Peer(), defaults = stored(), control = ready(peer, defaults)
        control.choose(.text)
        answer(control, peer.told[0])
        precondition(peer.streamed.count == 1)
        // Only the paired link drops. The stream still has the preset, the Mac
        // has to hear about it again.
        control.supportChanged(false)
        precondition(control.isOffered && !control.canChoose(.motion) && control.canChoose(.automatic))
        control.supportChanged(true)
        answer(control, peer.told[1])
        precondition(peer.told.count == 2 && peer.streamed.count == 1)
        // The stream drops and the engine starts over with the Mac's settings.
        // The link can be back before the first Welcome or after it.
        for linkFirst in [true, false] {
            let asked = peer.told.count, before = peer.streamed.count
            control.supportChanged(false)
            control.connected()
            if linkFirst {
                control.supportChanged(true)
                answer(control, peer.told.last!)
                precondition(peer.told.count == asked && peer.streamed.count == before, "Didn't wait for the Welcome")
            }
            arrive(control, defaults, 30, 1920)
            if !linkFirst { control.supportChanged(true) }
            precondition(peer.told.count == asked + 1 && peer.streamed.count == before)
            answer(control, peer.told.last!)
            precondition(!control.welcome(fps: 20, maxDimension: 1920))
            precondition(peer.streamed.count == before + 1 && peer.streamed.last?.fps == 20, "\(peer.streamed)")
        }
        // Automatic before the preset is back on the stream. Only the monitor
        // still has one, and the stream must not hear of settings it never lost.
        let count = peer.streamed.count
        control.supportChanged(false)
        control.connected()
        control.choose(.automatic)
        precondition(peer.streamed.count == count && peer.monitor == nil && untouched(defaults))
        control.supportChanged(true)
        precondition(control.welcome(fps: 30, maxDimension: 1920) && peer.told.last?.active == false)
        control.choose(.text)
        answer(control, peer.told.last!)
        control.ended()
        precondition(control.choice == .automatic && untouched(defaults))
        control.connected()
        precondition(control.welcome(fps: 60, maxDimension: 2560), "A new session ignored the Mac")
        precondition(peer.streamed.count == count + 1)
    }

    /// Someone picks other settings in the Mac's app while a preset is active.
    /// That restarts the engine, and the next Welcome has them.
    static func changedOnMac() async throws {
        let changed = StreamSettings(fps: 60, bitrateKbps: 5_000, maxDimension: 2560)
        for linkFirst in [true, false] {
            let peer = Peer(), defaults = stored(), control = ready(peer, defaults)
            control.choose(.text)
            answer(control, peer.told[0])
            control.supportChanged(false)
            control.connected()
            if linkFirst { control.supportChanged(true) }
            precondition(arrive(control, defaults, 60, 2560), "The Mac's change was dropped")
            if !linkFirst { control.supportChanged(true) }
            // The preset now starts from the new settings, and so does the ask.
            precondition(peer.told.last == StreamPriorityMessage(active: true, fps: 20, maxDimension: 2560))
            answer(control, peer.told.last!)
            precondition(peer.streamed.last == StreamPriority.text.settings(for: changed) && peer.streamed.count == 2)
            precondition(!arrive(control, defaults, 20, 2560), "An echo was stored")
            control.choose(.automatic)
            precondition(peer.streamed.last == changed, "The Mac's change was reverted: \(peer.streamed)")
        }
        // Even one that equals the last connection's preset.
        let peer = Peer(), defaults = stored(), control = ready(peer, defaults)
        control.choose(.motion)
        answer(control, peer.told[0])
        control.connected()
        precondition(arrive(control, defaults, 30, 1280))
    }

    /// The Welcome as StreamSession handles it.
    @discardableResult
    static func arrive(_ control: StreamPriorityControl, _ defaults: UserDefaults, _ fps: Int, _ edge: Int) -> Bool {
        guard control.welcome(fps: fps, maxDimension: edge) else { return false }
        defaults.set(fps, forKey: "stream.fps")
        defaults.set(edge, forKey: "stream.maxDimension")
        return true
    }

    /// The answer to a preset can arrive after the return to Automatic.
    static func lateEcho() async throws {
        let peer = Peer(), defaults = stored(), control = ready(peer, defaults)
        control.choose(.motion)
        answer(control, peer.told[0])
        control.choose(.automatic)
        precondition(!control.welcome(fps: 30, maxDimension: 1280), "A late echo would be stored")
        precondition(control.welcome(fps: 30, maxDimension: 1920) && control.welcome(fps: 60, maxDimension: 1920))
    }

    static func unanswered() async throws {
        let peer = Peer(), defaults = stored(), control = ready(peer, defaults, patience: .milliseconds(80))
        control.choose(.motion)
        try await Task.sleep(for: .milliseconds(400))
        precondition(control.choice == .automatic && peer.streamed.isEmpty, "Applied without the Mac's answer")
        answer(control, StreamPriorityMessage(active: true, fps: 30, maxDimension: 1280))
        precondition(peer.streamed.isEmpty, "A late answer applied a choice that was gone")
        peer.reachable = false
        control.choose(.text)
        precondition(control.choice == .automatic && peer.streamed.isEmpty)
        // A size that never arrived is only called reduced once it had time.
        peer.reachable = true
        control.choose(.text)
        answer(control, peer.told.last!)
        let small = CGSize(width: 1440, height: 900), display = CGSize(width: 2560, height: 1600)
        precondition(!control.isReduced(picture: small, display: display))
        try await Task.sleep(for: .milliseconds(400))
        precondition(control.isReduced(picture: small, display: display))
        precondition(control.detail(picture: small, fps: 19.6) == "Text · 1440 × 900 · 19 fps")
    }

    static func macSide() async throws {
        func payload(_ message: StreamPriorityMessage) -> Data { try! JSONEncoder().encode(message) }
        let feature = StreamPriorityFeature(grace: .milliseconds(150))
        let quiet = HostFeatureReply(name: StreamPriorityFeature.name, link: nil)
        feature.attached(quiet)
        precondition(!feature.covers(fps: 30, maxDimension: 1280))
        for bad in [StreamPriorityMessage(active: true), StreamPriorityMessage(active: true, fps: 0, maxDimension: 1280),
                    StreamPriorityMessage(active: true, fps: 500, maxDimension: 1280),
                    StreamPriorityMessage(active: true, fps: 30, maxDimension: 9000)] {
            feature.receive(payload(bad))
        }
        feature.receive(Data("{}".utf8))
        precondition(!feature.covers(fps: 30, maxDimension: 1280) && !feature.covers(fps: nil, maxDimension: nil))

        feature.receive(payload(StreamPriorityMessage(active: true, fps: 30, maxDimension: 1280)))
        feature.receive(payload(StreamPriorityMessage(active: true, fps: 20, maxDimension: 1920)))
        precondition(feature.covers(fps: 30, maxDimension: 1280) && feature.covers(fps: 20, maxDimension: 1920))
        precondition(!feature.covers(fps: 60, maxDimension: 1280) && !feature.covers(fps: 20, maxDimension: 1280),
                     "Another viewer's own settings would be lost")
        // The link drops and the stream goes on with the preset.
        feature.detached()
        try await Task.sleep(for: .milliseconds(400))
        precondition(feature.covers(fps: 20, maxDimension: 1920))
        // Back with the preset, then a viewer that has none.
        feature.attached(quiet)
        feature.receive(payload(StreamPriorityMessage(active: true, fps: 20, maxDimension: 1920)))
        try await Task.sleep(for: .milliseconds(400))
        precondition(feature.covers(fps: 20, maxDimension: 1920), "Forgot a preset in use")
        feature.receive(payload(StreamPriorityMessage(active: false)))
        precondition(feature.covers(fps: 20, maxDimension: 1920), "The last report can trail the end")
        try await Task.sleep(for: .milliseconds(400))
        precondition(!feature.covers(fps: 20, maxDimension: 1920))
    }
}
