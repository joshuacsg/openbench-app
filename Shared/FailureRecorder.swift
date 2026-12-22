import Combine
import Foundation

/// Watches a session from outside and keeps its last failure as typed codes.
/// A deliberate disconnect or a declined trust prompt is not a failure.
@MainActor
final class FailureRecorder: ObservableObject {
    /// What the paired link knew just before the failure.
    struct Companion {
        var ready = false
        var acceptsInput = false
    }

    /// The report being shown. A later failure doesn't change it.
    @Published var open: FailureRecord?
    @Published private(set) var last: FailureRecord?
    var companion: () -> Companion = { Companion() }

    private let store: FailureStore
    private let uptime: () -> TimeInterval
    private let date: () -> Date
    private let companionGrace: Duration
    private weak var session: StreamSession?
    private var observers: Set<AnyCancellable> = []
    private var connected = false
    private var connectedAt: TimeInterval?
    private var sawFrame = false
    private var fault: FailureReason?
    private var waiting: Task<Void, Never>?

    init(store: FailureStore = FailureStore(), companionGrace: Duration = .seconds(10),
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         date: @escaping () -> Date = { Date() }) {
        self.store = store
        self.companionGrace = companionGrace
        self.uptime = uptime
        self.date = date
    }

    func follow(_ session: StreamSession) {
        guard self.session !== session else { return }
        self.session = session
        observers = []
        // Both publishers fire before the property changes, while the paired link
        // still describes the session that is ending.
        session.$hasVideoFrame.sink { [weak self] ready in
            if ready { self?.sawFrame = true }
        }.store(in: &observers)
        session.$state.removeDuplicates().sink { [weak self] state in self?.changed(state) }.store(in: &observers)
    }

    private func changed(_ state: StreamSession.ConnectionState) {
        guard let session else { return }
        connected = state == .connected
        defer { watchCompanion() }
        switch state {
        case .connected:
            connectedAt = uptime()
            sawFrame = false
        case .failed(let message):
            record(FailureReason(message: message, error: session.facts.error))
            connectedAt = nil
        case .connecting, .disconnected:
            // Leaving a connected session that never showed a picture.
            if let connectedAt, !sawFrame, !session.isDecodePaused, uptime() - connectedAt >= 10 { record(.noPicture) }
            connectedAt = nil
            sawFrame = false
        }
    }

    /// `fault` is nil while the paired link is attached or not in use. It counts
    /// only after several retries, while the video itself stays connected.
    func companionChanged(_ fault: FailureReason?, settled: Bool) {
        if settled {
            waiting?.cancel()
            waiting = nil
            self.fault = nil
        } else if let fault {
            self.fault = fault
            watchCompanion()
        }
    }

    /// Starts over whenever the video comes back, because the paired link can't
    /// attach without it. A finished wait stays set, so one fault records once.
    private func watchCompanion() {
        guard connected, fault != nil else {
            waiting?.cancel()
            waiting = nil
            return
        }
        guard waiting == nil else { return }
        waiting = Task { [weak self, companionGrace] in
            do { try await Task.sleep(for: companionGrace) } catch { return }
            guard let self, let fault = self.fault, self.connected else { return }
            self.record(fault)
        }
    }

    /// For a person who asks for a report about the paired link. While the video
    /// is down too, that failure is the one to report.
    func report(_ companion: FailureReason?) -> FailureRecord? {
        guard connected, let companion else { return last ?? store.last }
        return record(companion)
    }

    @discardableResult
    func record(_ reason: FailureReason) -> FailureRecord {
        let link = companion()
        let record = FailureRecord(
            reason: reason, attempts: max(1, session?.retryAttempt ?? 1),
            route: session?.facts.route?.kind ?? .unknown, videoReady: sawFrame,
            inputAllowed: link.ready ? link.acceptsInput : nil, companionReady: link.ready,
            connected: FailureRecord.Connected(seconds: connectedAt.map { uptime() - $0 }),
            hour: Int((date().timeIntervalSince1970 / 3600).rounded(.down)))
        store.save(record)
        last = record
        return record
    }
}
