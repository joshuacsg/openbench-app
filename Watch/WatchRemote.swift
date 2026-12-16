import Foundation
import WatchConnectivity

@MainActor
final class WatchRemote: NSObject, ObservableObject, WCSessionDelegate {
    @Published private(set) var response: WatchResponse?
    @Published private(set) var notice: String?
    @Published private(set) var busy = false

    private let link = WCSession.default
    private var active = false
    private var pending: UUID?
    private var refreshAfterReply = false
    private var timeout: Task<Void, Never>?

    override init() {
        super.init()
        link.delegate = self
        link.activate()
    }

    func setActive(_ value: Bool) {
        active = value
        clear()
        if active { refresh() }
    }

    private func clear() {
        timeout?.cancel()
        pending = nil
        refreshAfterReply = false
        busy = false
        response = nil
        notice = nil
    }

    func refresh() {
        guard active else { return }
        guard link.activationState == .activated, link.isReachable else {
            clear()
            notice = String(localized: "Open FastPort on your iPhone.")
            return
        }
        if busy {
            refreshAfterReply = true
        } else {
            send(.status)
        }
    }

    func run(_ action: WatchAction) {
        guard active, !busy, let ticket = response?.ticket,
              response?.actions.contains(action) == true else { return }
        send(.run(action, ticket: ticket, sent: Date()))
    }

    private func send(_ request: WatchRequest) {
        guard link.activationState == .activated, link.isReachable,
              let data = try? JSONEncoder().encode(request) else {
            clear()
            notice = String(localized: "iPhone unavailable.")
            return
        }
        let id = UUID()
        pending = id
        busy = true
        notice = nil
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.finish(id, data: nil)
        }
        link.sendMessageData(data) { [weak self] reply in
            Task { @MainActor in self?.finish(id, data: reply) }
        } errorHandler: { [weak self] _ in
            Task { @MainActor in self?.finish(id, data: nil) }
        }
    }

    private func finish(_ id: UUID, data: Data?) {
        guard pending == id else { return }
        timeout?.cancel()
        pending = nil
        busy = false
        response = data.flatMap { try? JSONDecoder().decode(WatchResponse.self, from: $0) }
        if response == nil {
            notice = String(localized: "No confirmation from iPhone.")
        } else if let accepted = response?.accepted {
            notice = accepted ? String(localized: "Sent to iPhone") : String(localized: "Action declined")
        }
        if refreshAfterReply {
            refreshAfterReply = false
            refresh()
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
