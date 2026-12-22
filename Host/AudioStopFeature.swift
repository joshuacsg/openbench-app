import Foundation

/// Says why shared audio stopped, so a changed output device on the Mac does
/// not look like a missing permission. Any message from the viewer asks for
/// reports: a viewer from before features closes the link on an unknown packet.
@MainActor
final class AudioStopFeature: HostFeature {
    static let name = "audio-stop"
    private struct Report: Encodable { let reason: MacAudioStop }
    private var reply: HostFeatureReply?
    private var wanted = false

    func attached(_ reply: HostFeatureReply) { self.reply = reply }
    func receive(_ payload: Data) { wanted = true }
    func detached() { (reply, wanted) = (nil, false) }

    func report(_ reason: MacAudioStop) {
        if wanted { reply?.send(Report(reason: reason)) }
    }
}
