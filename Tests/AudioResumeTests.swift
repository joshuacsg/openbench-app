import Foundation

@main
private struct AudioResumeTests {
    static func main() {
        reasons()
        routes()
        outputChanges()
        print("Audio stop reasons, output changes, Mac reports and speaker confirmation passed")
    }

    static func reasons() {
        func reason(_ event: AudioStop.Event) -> AudioStop? { AudioStop(event) }
        // 0 is another session. iOS 17 reports a lost route as interruption 4.
        precondition(reason(.interruption(reason: nil)) == .interruption && reason(.interruption(reason: 0)) == .interruption)
        precondition(reason(.interruption(reason: 4)) == .deviceLost)
        // The iPad cover muted the microphone: no other app was involved.
        precondition(reason(.interruption(reason: 2)) == .unknown && reason(.interruption(reason: 99)) == .unknown)
        precondition(reason(.routeChange(reason: 2)) == .deviceLost)
        for other in [UInt(0), 1, 3, 4, 6, 7, 8] { precondition(reason(.routeChange(reason: other)) == nil) }
        precondition(reason(.routeChange(reason: nil)) == nil)
        precondition(reason(.servicesLost) == .unknown && reason(.servicesReset) == .unknown)
        precondition(reason(.background) == .background)
        precondition(reason(.engineChanged(outputMoved: true)) == .outputChanged)
        precondition(reason(.engineChanged(outputMoved: false)) == .unknown)

        precondition(AudioStop(mac: "output") == .macOutput && AudioStop(mac: "permission") == .permission)
        for other in ["capture", "later", "", nil] { precondition(AudioStop(mac: other) == .unknown) }
        // Every reason has its own sentence, and none claims there was a call.
        let texts = AudioStop.allCases.map(\.message)
        precondition(Set(texts).count == AudioStop.allCases.count && texts.allSatisfy { !$0.isEmpty })
        precondition(AudioStop.unknown.message == "Sound stopped. Reason unknown.")
    }

    /// Replays what iOS posts: the route notice and the engine's own stop come
    /// in either order, and the reason is chosen 300 ms after the engine stops.
    static func outputChanges() {
        let speaker = AudioRoute([("Speaker", "Speaker")]), phones = AudioRoute([("Headphones", "Headphones")])
        let pods = AudioRoute([("BluetoothA2DPOutput", "AirPods Pro")])
        let start = ContinuousClock.now
        func reason(from old: AudioRoute, notices: [(Int, AudioRoute)], stop: Int, now: AudioRoute) -> (AudioStop?, AudioRoute) {
            var log = AudioRouteLog()
            log.engineStarted(on: old)
            log.listening(on: old)
            for (time, route) in notices { log.note(route, at: start + .milliseconds(time)) }
            let moved = log.outputMoved(around: start + .milliseconds(stop), now: now)
            return (AudioStop(.engineChanged(outputMoved: moved)), log.heard)
        }
        for (old, new) in [(speaker, pods), (speaker, phones), (phones, pods), (pods, phones)] {
            for notices in [[(60_000, new)], [(59_200, new)], [(60_150, new)], []] {
                let (stopped, heard) = reason(from: old, notices: notices, stop: 60_010, now: new)
                precondition(stopped == .outputChanged, "\(old.name) to \(new.name), notice \(notices.map(\.0))")
                precondition(heard == (notices.isEmpty ? old : new))
            }
        }
        // Away and back again, by way of the speaker.
        precondition(reason(from: pods, notices: [(60_000, speaker), (60_100, pods)], stop: 60_010, now: pods) == (.outputChanged, pods))
        // Sound moved to the speaker: still ask before it is used again.
        precondition(reason(from: pods, notices: [(60_000, speaker)], stop: 60_010, now: speaker) == (.outputChanged, pods))
        // Nothing moved, or it moved long before without stopping anything.
        precondition(reason(from: pods, notices: [(60_000, pods)], stop: 60_010, now: pods).0 == .unknown)
        precondition(reason(from: speaker, notices: [(5_000, pods)], stop: 60_010, now: pods).0 == .unknown)
        // A new engine starts where the output is now.
        var log = AudioRouteLog()
        log.engineStarted(on: speaker)
        log.note(pods, at: start)
        log.engineStarted(on: pods)
        precondition(!log.outputMoved(around: start + .milliseconds(100), now: pods))
    }

    static func routes() {
        let speaker = AudioRoute([("Speaker", "Speaker")])
        let quiet = ["Headphones", "BluetoothA2DPOutput", "BluetoothLE", "BluetoothHFP", "AirPlay", "CarAudio",
                     "USBAudio", "Receiver", "LineOut", "HDMI"].map { AudioRoute([($0, "My \($0)")]) }
        precondition(speaker.speaker && quiet.allSatisfy { !$0.speaker })
        for old in quiet {
            precondition(old.needsPermission(toPlayOn: speaker))
            precondition(!speaker.needsPermission(toPlayOn: old))
            for new in quiet { precondition(!old.needsPermission(toPlayOn: new)) }
        }
        precondition(!speaker.needsPermission(toPlayOn: speaker))
        // Shared output counts as the speaker as soon as the speaker takes part.
        let both = AudioRoute([("Headphones", "Headphones"), ("Speaker", "iPhone")])
        precondition(both.speaker && both.name == "Headphones, iPhone")
        precondition(quiet[0].needsPermission(toPlayOn: both))
        precondition(!AudioRoute().needsPermission(toPlayOn: speaker) && AudioRoute().name.isEmpty)
    }
}
