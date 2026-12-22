// Shared by Tests/RemoteCheckTests.swift and Tests/RecoverySession.swift.
import CoreGraphics
import Foundation

@MainActor
final class FakeSurface: RemoteCheckSurface {
    var region: RemoteCheckRegion? = RemoteCheckRegion(window: CGRect(x: 500, y: 300, width: 420, height: 320),
                                                       display: CGRect(x: 0, y: 0, width: 1512, height: 982))
    var targetExposed = true
    func place(on displayID: UInt32) -> RemoteCheckRegion? { displayID == 1 ? region : nil }
}

/// The paired link with a Mac behind it. Packets wait in order until `flush`,
/// and either direction can be held back, as on a slow route.
@MainActor
final class SlowLink: RemoteCheckLink {
    let desk: RemoteCheckDesk
    var ready = true
    var closed = false
    var holdsRequests = false
    var holdsReplies = false
    /// Holds everything from the first question about this step.
    var holdsQuestion: RemoteCheckStep?
    private var handler: ((Data?) -> Void)?
    private var requests: [Data] = []
    private var replies: [RemoteCheckEvent] = []

    init(desk: RemoteCheckDesk) {
        self.desk = desk
        connect()
    }

    func connect() {
        ready = true
        closed = false
        desk.attach { [weak self] in self?.replies.append($0) }
    }

    /// `ViewerCompanion.stop()` and a lost link: the handler hears of it before
    /// the state changes.
    func drop(byViewer: Bool) {
        ready = false
        requests = []
        replies = []
        desk.detached()
        handler?(nil)
        closed = byViewer
    }

    func supports(_ name: String) -> Bool { ready && name == RemoteCheck.feature }
    func onFeature(_ name: String, _ handler: ((Data?) -> Void)?) { self.handler = handler }

    func send<Value: Encodable>(_ value: Value, to name: String) -> Bool {
        guard supports(name), let data = try? JSONEncoder().encode(value) else { return false }
        requests.append(data)
        return true
    }

    func flush() {
        while true {
            if !holdsRequests, !requests.isEmpty { desk.receive(requests.removeFirst()) }
            else if let next = replies.first, !held(next) {
                replies.removeFirst()
                handler?(try! JSONEncoder().encode(next))
            } else { return }
        }
    }

    private func held(_ event: RemoteCheckEvent) -> Bool {
        switch event {
        case .picture: holdsReplies || holdsQuestion == .picture
        case .armed(_, _, let step, _, _): holdsReplies || holdsQuestion == step
        default: holdsReplies
        }
    }
}
