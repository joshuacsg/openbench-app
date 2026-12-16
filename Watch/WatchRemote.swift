import Foundation
import CoreGraphics
import WatchConnectivity

@MainActor
final class WatchRemote: NSObject, ObservableObject, WCSessionDelegate {
    @Published private(set) var response: WatchResponse?
    @Published private(set) var notice: String?
    @Published private(set) var busy = false
    @Published private(set) var frame: CGImage?

    private let link = WCSession.default
    private var active = false
    private var pending: (id: UUID, look: Bool, deadline: ContinuousClock.Instant)?
    private var timeout: Task<Void, Never>?
    private var expiry: Task<Void, Never>?

    var looking: Bool { pending?.look == true }

    override init() {
        super.init()
        link.delegate = self
        link.activate()
    }

    func setActive(_ value: Bool) {
        active = value
        if active { refresh() } else { clear() }
    }

    private func clear() {
        dismissLook()
        timeout?.cancel()
        pending = nil
        busy = false
        response = nil
        notice = nil
    }

    func refresh() {
        guard active else { return }
        // An invalidation supersedes even an in-flight reply. Only status
        // can be requested automatically, never another frame or action.
        clear()
        guard link.activationState == .activated, link.isReachable else {
            notice = String(localized: "Open FastPort on your iPhone.")
            return
        }
        send(.status)
    }

    func run(_ action: WatchAction) {
        guard active, !busy, let ticket = response?.ticket,
              response?.actions.contains(action) == true else { return }
        send(.run(action, ticket: ticket, sent: Date()))
    }

    func look() {
        guard active, !busy, frame == nil, let response, response.state == .ready,
              response.canLook == true, !response.actions.isEmpty, let ticket = response.ticket else { return }
        send(.look(ticket: ticket, sent: Date()))
    }

    func dismissLook() {
        expiry?.cancel()
        frame = nil
    }

    private func send(_ request: WatchRequest) {
        guard link.activationState == .activated, link.isReachable,
              let data = try? JSONEncoder().encode(request) else {
            clear()
            notice = String(localized: "iPhone unavailable.")
            return
        }
        dismissLook()
        let id = UUID()
        let look = if case .look = request { true } else { false }
        let deadline = ContinuousClock.now + (look ? WatchLookReply.lifetime : .seconds(5))
        pending = (id, look, deadline)
        busy = true
        notice = nil
        timeout = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.finish(id, data: nil)
        }
        link.sendMessageData(data) { [weak self] reply in
            Task { @MainActor in self?.finish(id, data: reply) }
        } errorHandler: { [weak self] _ in
            Task { @MainActor in self?.finish(id, data: nil) }
        }
    }

    private func finish(_ id: UUID, data: Data?) {
        guard active, let request = pending, request.id == id else { return }
        timeout?.cancel()
        pending = nil
        busy = false
        guard link.activationState == .activated, link.isReachable,
              let data, ContinuousClock.now < request.deadline else {
            response = nil
            notice = String(localized: "No confirmation from iPhone.")
            return
        }
        if request.look {
            // Cap the base64 envelope before decoding, then check the JPEG itself.
            let previous = response?.ticket
            let reply = data.count <= 48 * 1024 ? try? JSONDecoder().decode(WatchLookReply.self, from: data) : nil
            response = reply?.status
            guard let reply, reply.status.state == .ready, reply.status.canLook == true,
                  !reply.status.actions.isEmpty, reply.status.ticket != nil, reply.status.ticket != previous,
                  let jpeg = reply.jpeg, let image = WatchLookReply.image(from: jpeg),
                  ContinuousClock.now < request.deadline else {
                notice = String(localized: "Snapshot unavailable.")
                return
            }
            frame = image
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                self?.frame = nil
            }
            return
        }
        response = try? JSONDecoder().decode(WatchResponse.self, from: data)
        if response == nil {
            notice = String(localized: "No confirmation from iPhone.")
        } else if let accepted = response?.accepted {
            notice = accepted ? String(localized: "Sent to iPhone") : String(localized: "Action declined")
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
                             error: Error?) {
        Task { @MainActor in self.refresh() }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.refresh() }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard message["refresh"] as? Bool == true else { return }
        Task { @MainActor in self.refresh() }
    }
}
