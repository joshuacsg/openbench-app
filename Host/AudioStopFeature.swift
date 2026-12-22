import Foundation

/// Says why shared audio stopped, so a changed output device on the Mac does
/// not look like a missing permission. Mac to viewer only.
@MainActor
final class AudioStopFeature: HostFeature {
    static let name = "audio-stop"
    private struct Report: Encodable { let reason: MacAudioStop }
    private var reply: HostFeatureReply?

    func attached(_ reply: HostFeatureReply) { self.reply = reply }
    func receive(_ payload: Data) {}
    func detached() { reply = nil }

    func report(_ reason: MacAudioStop) { reply?.send(Report(reason: reason)) }
}
