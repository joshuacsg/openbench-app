import Combine
import CoreVideo
import Foundation

/// What the check borrows from the open stream.
@MainActor
struct RemoteCheckSource {
    let session: StreamSession
    let mac: String
    let displayID: UInt32?
}

/// The check's only way to the open stream: its state, its route and its
/// decoded pictures. It has nothing that sends, so the check can't.
@MainActor
final class RemoteCheckVideo: ObservableObject {
    private let session: StreamSession
    private let underlay = DeviceUnderlay()
    private var changes: Set<AnyCancellable> = []

    init(_ session: StreamSession) {
        self.session = session
        for change in [session.objectWillChange, session.facts.objectWillChange, underlay.objectWillChange] {
            change.sink { [weak self] in self?.objectWillChange.send() }.store(in: &changes)
        }
    }

    var now: RemoteCheckModel.Video {
        RemoteCheckModel.Video(connected: session.state == .connected, ready: session.videoReady,
                               route: session.facts.route?.over(underlay.current))
    }

    var canvas: CGSize { session.canvasSize }

    var onFrame: ((CVPixelBuffer, UInt64) -> Void)? {
        get { session.onDecodedFrame }
        set { session.onDecodedFrame = newValue }
    }

    func start() { underlay.start() }
    func stop() { underlay.stop() }
}
