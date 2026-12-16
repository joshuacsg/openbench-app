import UIKit
import WatchConnectivity

@MainActor
final class CompanionBridge: NSObject, WCSessionDelegate {
    static let shared = CompanionBridge()

    private struct Stream {
        var connected: Bool
        var grant: WatchGrant
        var preview: Preview?
        var perform: (WatchAction) -> Bool
    }

    private struct Preview {
        weak var scene: UIScene?
        let capture: @MainActor () async -> Data?
    }

    private struct PendingLook {
        let id: UUID
        let capture: Task<Void, Never>
        let timeout: Task<Void, Never>
        let reply: (Data) -> Void
    }

    private var pendingLook: PendingLook?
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
        NotificationCenter.default.addObserver(
            self, selector: #selector(resigningActive),
            name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil
        )
        for name in [UIScene.didActivateNotification, UIScene.willDeactivateNotification] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(sceneChanged), name: name, object: nil
            )
        }
    }

    // Register only while the picker can accept a selection. nil host = practice.
    func setPicker(_ id: UUID, select: ((SavedHost?) -> Void)?) {
        let wasEmpty = pickers.isEmpty
        pickers[id] = select
        if wasEmpty != pickers.isEmpty { sceneChanged() }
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

    // Keep existing unlabeled trailing closures bound to perform.
    func setSession(_ id: UUID, connected: Bool, allowed: Set<WatchAction> = [],
                    perform: @escaping (WatchAction) -> Bool) {
        setSession(id, connected: connected, allowed: allowed, preview: nil, perform: perform)
    }

    // Register each visible stream, even while connecting or opted out.
    // An empty allowlist is the default. Re-register on any change of
    // session, input route, foreground eligibility, or permission.
    func setSession(_ id: UUID, connected: Bool, allowed: Set<WatchAction> = [],
                    preview: (@MainActor () async -> Data?)? = nil,
                    perform: @escaping (WatchAction) -> Bool = { _ in false }) {
        streamGeneration = UUID()
        let actions = connected ? allowed : []
        var provider: Preview?
        if !actions.isEmpty, let preview, foreground, let scene = soleActiveScene {
            provider = Preview(scene: scene, capture: preview)
        }
        streams[id] = Stream(connected: connected, grant: WatchGrant(actions: actions, canLook: provider != nil),
                             preview: provider, perform: perform)
        cancelLook()
        invalidateWatch()
    }

    func removeSession(_ id: UUID) {
        guard streams.removeValue(forKey: id) != nil else { return }
        streamGeneration = UUID()
        rotateTickets()
        invalidateWatch()
    }

    private func rotateTickets(revokePreview: Bool = false) {
        for (id, stream) in streams {
            if revokePreview { streams[id]?.preview = nil }
            streams[id]?.grant = WatchGrant(actions: stream.grant.actions,
                                             canLook: !revokePreview && stream.grant.canLook)
        }
        cancelLook()
    }

    @objc private func sceneChanged() {
        guard streams.values.contains(where: { $0.preview != nil }) else { return }
        rotateTickets()
        invalidateWatch()
    }

    @objc private func resigningActive() {
        suspending = true
        rotateTickets(revokePreview: true)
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
        var response = WatchResponse(state: .ready, ticket: stream.grant.ticket, actions: stream.grant.actions)
        if pickers.isEmpty, let scene = stream.preview?.scene, scene === soleActiveScene {
            response.canLook = true
        }
        return response
    }

    private var soleActiveScene: UIScene? {
        let scenes = UIApplication.shared.connectedScenes.filter {
            $0.session.role == .windowApplication && $0.activationState == .foregroundActive
        }
        return scenes.count == 1 ? scenes.first : nil
    }

    private func handle(_ request: WatchRequest) -> WatchResponse {
        guard case let .run(action, ticket, sent) = request else { return status() }
        var accepted = false
        if foreground, streams.count == 1, let id = streams.keys.first,
           streams[id]?.connected == true,
           streams[id]?.grant.consume(action, ticket: ticket, sent: sent, now: Date()) == true {
            cancelLook()
            accepted = streams[id]?.perform(action) == true
        }
        var response = status()
        response.accepted = accepted
        return response
    }

    private func look(ticket: UUID, sent: Date, reply: @escaping (Data) -> Void) {
        guard pendingLook == nil, link?.isReachable == true, status().canLook == true,
              let key = streams.keys.first, let preview = streams[key]?.preview,
              streams[key]?.grant.consumeLook(ticket: ticket, sent: sent, now: Date()) == true,
              let nextTicket = streams[key]?.grant.ticket else {
            reply(lookReply(nil))
            return
        }

        // Bind both sides of the suspension to this exact registration and
        // consumed ticket. A provider may ignore cancellation or never return.
        let deadline = ContinuousClock.now + WatchLookReply.lifetime
        func eligible() -> Bool {
            let current = status()
            return !Task.isCancelled && current.canLook == true && current.ticket == nextTicket &&
                link?.activationState == .activated && link?.isReachable == true &&
                ContinuousClock.now < deadline && WatchGrant.isFresh(sent: sent, now: Date())
        }
        let capture = Task { @MainActor in
            guard eligible() else {
                finishLook(nextTicket)
                return
            }
            guard let jpeg = await preview.capture(), eligible(), WatchLookReply.image(from: jpeg) != nil else {
                finishLook(nextTicket)
                return
            }
            let payload = lookReply(jpeg)
            finishLook(nextTicket, payload: eligible() ? payload : nil)
        }
        let timeout = Task { @MainActor in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            finishLook(nextTicket)
        }
        pendingLook = PendingLook(id: nextTicket, capture: capture, timeout: timeout, reply: reply)
    }

    private func lookReply(_ jpeg: Data?) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(WatchLookReply(status: status(), jpeg: jpeg))) ?? Data()
    }

    private func cancelLook() {
        if let pendingLook { finishLook(pendingLook.id) }
    }

    private func finishLook(_ id: UUID, payload: Data? = nil) {
        guard let pending = pendingLook, pending.id == id else { return }
        pendingLook = nil
        pending.timeout.cancel()
        if payload == nil { pending.capture.cancel() }
        pending.reply(payload ?? lookReply(nil))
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
            if case let .look(ticket, sent) = request {
                self.look(ticket: ticket, sent: sent, reply: replyHandler)
            } else {
                replyHandler((try? JSONEncoder().encode(self.handle(request))) ?? Data())
            }
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
                             error: Error?) {
        if state == .activated { Task { @MainActor in self.invalidateWatch() } }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        Task { @MainActor in self.rotateTickets() }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        if !session.isReachable { Task { @MainActor in self.rotateTickets() } }
    }

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
}
