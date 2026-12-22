import Foundation

@main
private struct AudioResumeTests {
    static func main() {
        reasons()
        routes()
        print("Audio stop reasons, Mac reports and speaker confirmation passed")
    }

    static func reasons() {
        func reason(_ event: AudioStop.Event) -> AudioStop? { AudioStop(event) }
        let phones = AudioRoute([("Headphones", "Headphones")]), pods = AudioRoute([("BluetoothA2DPOutput", "AirPods Pro")])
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
        precondition(reason(.engineChanged(from: phones, to: pods)) == .outputChanged)
        precondition(reason(.engineChanged(from: pods, to: pods)) == .unknown)

        precondition(AudioStop(mac: "output") == .macOutput && AudioStop(mac: "permission") == .permission)
        for other in ["capture", "later", "", nil] { precondition(AudioStop(mac: other) == .unknown) }
        // Every reason has its own sentence, and none claims there was a call.
        let texts = AudioStop.allCases.map(\.message)
        precondition(Set(texts).count == AudioStop.allCases.count && texts.allSatisfy { !$0.isEmpty })
        precondition(AudioStop.unknown.message == "Sound stopped. Reason unknown.")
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
