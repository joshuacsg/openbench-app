import UIKit
import WatchConnectivity

@MainActor
final class CompanionBridge: NSObject, WCSessionDelegate {
    static let shared = CompanionBridge()

    private struct Stream {
        var connected: Bool
        var grant: WatchGrant
        var perform: (WatchAction) -> Bool
    }

    private var streams: [UUID: Stream] = [:]
    private var streamGeneration = UUID()
    private var pickers: [UUID: (SavedHost?) -> Void] = [:]
    private var link: WCSession?
    private var suspending = false

    private override init() {
        super.init()
        if WCSession.isSupported() {
            link = .default
            link?.delegate = self
            link?.activate()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(resigningActive),
            name: UIApplication.willResignActiveNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(becameActive),
            name: UIApplication.didBecomeActiveNotification, object: nil
        )
    }

    // Register only while the picker can accept a selection. nil host = practice.
    func setPicker(_ id: UUID, select: ((SavedHost?) -> Void)?) {
        pickers[id] = select
    }

    func open(_ destination: ViewerDestination) async throws {
        // Foreground intents may arrive before the scene becomes active.
        // Never wait across a stream transition or queue a future connection.
        let initialGeneration = streamGeneration
        for _ in 0..<40 {
            try Task.checkCancellation()
            guard streams.isEmpty, streamGeneration == initialGeneration, pickers.count <= 1 else { return }
            if foreground, let select = pickers.values.first {
                switch destination {
                case .lastHost:
                    if let host = SavedHostsStore.shared.hosts.first { select(host) }
                case .practice:
                    select(nil)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // Register each visible stream, even while connecting or opted out.
    // An empty allowlist is the default. Re-register on any change of
    // session, input route, foreground eligibility, or permission.
    func setSession(_ id: UUID, connected: Bool, allowed: Set<WatchAction> = [],
                    perform: @escaping (WatchAction) -> Bool = { _ in false }) {
        streamGeneration = UUID()
        streams[id] = Stream(connected: connected,
                             grant: WatchGrant(actions: connected ? allowed : []),
                             perform: perform)
        invalidateWatch()
    }

    func removeSession(_ id: UUID) {
        guard streams.removeValue(forKey: id) != nil else { return }
        streamGeneration = UUID()
        rotateTickets()
        invalidateWatch()
    }

    private func rotateTickets() {
        for (id, stream) in streams {
            streams[id]?.grant = WatchGrant(actions: stream.grant.actions)
        }
    }

    @objc private func resigningActive() {
        suspending = true
        rotateTickets()
        invalidateWatch()
    }

    @objc private func becameActive() {
        suspending = false
        invalidateWatch()
    }

    private var foreground: Bool {
        !suspending && UIApplication.shared.applicationState == .active && UIApplication.shared.isProtectedDataAvailable
    }

    private func status() -> WatchResponse {
        guard foreground else { return WatchResponse(state: .unavailable) }
        guard streams.count <= 1 else { return WatchResponse(state: .multipleSessions) }
        guard let stream = streams.values.first, stream.connected else {
            return WatchResponse(state: .disconnected)
        }
        guard !stream.grant.actions.isEmpty else { return WatchResponse(state: .controlsOff) }
        return WatchResponse(state: .ready, ticket: stream.grant.ticket, actions: stream.grant.actions)
    }

    private func handle(_ request: WatchRequest) -> WatchResponse {
        guard case let .run(action, ticket, sent) = request else { return status() }
        var accepted = false
        if foreground, streams.count == 1, let id = streams.keys.first,
           streams[id]?.connected == true,
           streams[id]?.grant.consume(action, ticket: ticket, sent: sent, now: Date()) == true {
            accepted = streams[id]?.perform(action) == true
        }
        var response = status()
        response.accepted = accepted
        return response
    }

    // Only send an invalidation hint. The Watch requests fresh state
    // interactively and never restores cached controls or queues commands.
    private func invalidateWatch() {
        guard let link, link.activationState == .activated, link.isReachable else { return }
        link.sendMessage(["refresh": true], replyHandler: nil, errorHandler: nil)
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData data: Data,
                             replyHandler: @escaping (Data) -> Void) {
        Task { @MainActor in
            guard session.activationState == .activated, data.count <= 1024,
                  let request = try? JSONDecoder().decode(WatchRequest.self, from: data) else {
                replyHandler(Data())
                return
            }
            replyHandler((try? JSONEncoder().encode(self.handle(request))) ?? Data())
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
                             error: Error?) {
        if state == .activated { Task { @MainActor in self.invalidateWatch() } }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        Task { @MainActor in self.rotateTickets() }
    }

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
}
