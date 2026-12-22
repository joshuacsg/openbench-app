// Run via Scripts/test-stream-priority.sh. The real StreamSession, monitor and
// trial wiring, on connections that are never started. Same file as the session.
@main
private enum StreamPrioritySessionTests {
    @MainActor static func main() async throws {
        precondition(NSHomeDirectory().contains("fastport-priority"), "This would write to real settings")
        try await StreamSession().exercisePriority()
        try await StreamSession().exerciseWithoutTrial()
        print("StreamPriority session checks passed")
    }
}

// The monitor controller names this type of the UIKit input view.
enum InputCaptureView {
    struct TrackpadLink {
        var localRect: CGRect, remoteRect: CGRect, remoteCanvasSize: CGSize
    }
}

@MainActor private var sentPackets: [Data] = []

private extension StreamSession {
    static var stored: [Int] {
        ["stream.fps", "stream.bitrateKbps", "stream.maxDimension"].map { UserDefaults.standard.integer(forKey: $0) }
    }
    /// Every settings message that went to the network, as fps and longest edge.
    static var settingsSent: [[Int]] {
        sentPackets.compactMap { packet in
            let message = try? JSONSerialization.jsonObject(with: packet.dropFirst()) as? [String: [String: Int]]
            return message?["SetStreamSettings"].map { [$0["fps"]!, $0["max_dimension"]!] }
        }
    }

    func welcome(_ fps: Int, _ edge: Int) async throws {
        let conn = pixelConnection!
        let json = #"{"Welcome":{"layout":{"canvas_width":1920,"canvas_height":1200},"fps":\#(fps),"bitrate_kbps":5000,"max_dimension":\#(edge)}}"#
        let accepted = await withCheckedContinuation { done in
            receiveQueue.async { [self] in
                done.resume(returning: handleReceive(Data([Self.typeControl]) + Data(json.utf8), complete: true, error: nil, on: conn))
            }
        }
        precondition(accepted)
        try await Task.sleep(for: .milliseconds(30))
    }

    func dial() {
        connect(host: "127.0.0.1", port: 9000)
        handleState(.ready, on: pixelConnection!)
        precondition(state == .connected)
    }

    func exercisePriority() async throws {
        let control = StreamPriorityControl(isTrial: true), monitor = ExternalDisplayController.shared
        var told: [StreamPriorityMessage] = []
        func agree() { control.answered(try? JSONEncoder().encode(told.last!)) }
        control.follow(self, monitor: monitor) { told.append($0); return true }

        dial()
        try await welcome(60, 2560)
        precondition(Self.stored == [60, 5000, 2560], "An ordinary Welcome is still adopted: \(Self.stored)")
        control.supportChanged(true)

        control.choose(.motion)
        precondition(Self.settingsSent.isEmpty, "Asked the engine before the Mac agreed")
        agree()
        precondition(Self.settingsSent == [[60, 1280]] && monitor.temporarySettings?.maxDimension == 1280)
        try await welcome(60, 1280)
        precondition(Self.stored == [60, 5000, 2560], "The preset's echo was stored: \(Self.stored)")

        // The connection drops and the engine starts over with the Mac's settings.
        fail(pixelConnection!, "test")
        control.supportChanged(false)
        retryNow()
        handleState(.ready, on: pixelConnection!)
        try await welcome(30, 1920)
        precondition(Self.stored == [60, 5000, 2560] && Self.settingsSent.count == 1)
        control.supportChanged(true)
        agree()
        try await welcome(60, 1280)
        precondition(Self.settingsSent == [[60, 1280], [60, 1280]], "\(Self.settingsSent)")

        // Back to Automatic, with one echo of the preset still on its way.
        control.choose(.automatic)
        precondition(Self.settingsSent.last == [60, 2560] && monitor.temporarySettings == nil)
        try await welcome(60, 1280)
        precondition(Self.stored == [60, 5000, 2560], "A late echo was stored: \(Self.stored)")

        control.choose(.text)
        agree()
        precondition(Self.settingsSent.last == [20, 2560])
        disconnect()
        precondition(control.choice == .automatic && monitor.temporarySettings == nil && Self.stored == [60, 5000, 2560])
        let count = Self.settingsSent.count
        dial()
        try await welcome(30, 1920)
        precondition(Self.stored == [30, 5000, 1920] && Self.settingsSent.count == count,
                     "A new session must start at Automatic")
        disconnect()
    }

    /// Without the launch argument nothing is sent, asked or held back.
    func exerciseWithoutTrial() async throws {
        sentPackets = []
        let control = StreamPriorityControl()
        control.follow(self, monitor: .shared) { _ in preconditionFailure("Told the Mac something") }
        precondition(storesWelcome == nil)
        dial()
        try await welcome(120, 1280)
        control.supportChanged(true)
        control.choose(.text)
        precondition(Self.stored == [120, 5000, 1280] && Self.settingsSent.isEmpty && !control.isOffered)
        disconnect()
    }
}
