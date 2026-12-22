import SwiftUI

/// Tells the paired viewer when sharing ends. It accepts no request to change
/// that.
final class HostSharingDeadline: HostFeature {
    static let name = SharingEndMessage.feature
    static let worksInViewOnly = true
    private let period: SharingPeriod
    private(set) var currentReply: HostFeatureReply?
    private var watching = false
    private var repeating: Task<Void, Never>?

    init(period: SharingPeriod) {
        self.period = period
        period.onChange = { [weak self] _ in self?.send() }
        period.announceEnd = { [weak self] in
            guard let self, self.watching else { return false }
            return self.currentReply?.send(SharingEndMessage(ended: true)) ?? false
        }
    }

    func attached(_ reply: HostFeatureReply) { currentReply = reply }

    func receive(_ payload: Data) {
        guard (try? JSONDecoder().decode(SharingEndMessage.self, from: payload))?.watch == true, !watching else { return }
        watching = true
        send()
        repeating = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                if self?.period.remaining != nil { self?.send() }
            }
        }
    }

    func detached() {
        currentReply = nil
        watching = false
        repeating?.cancel()
    }

    private func send() {
        guard watching else { return }
        currentReply?.send(SharingEndMessage(remainingMs: period.remaining.map { Int($0 * 1000) }))
    }
}

struct SharingPeriodView: View {
    @ObservedObject var period: SharingPeriod
    let streaming: Bool
    /// Don't say it ended while the engine may still run.
    let stopped: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("Stop sharing", selection: Binding(get: { period.limit }, set: { minutes in
                Task { await period.choose(minutes) }
            })) {
                Text("When I stop it").tag(0)
                Text("After 30 minutes").tag(30)
                Text("After 1 hour").tag(60)
                Text("After 2 hours").tag(120)
                Text("After 4 hours").tag(240)
            }
            .pickerStyle(.menu)
            .controlSize(.small)
            if streaming, let end = period.endsAt {
                Text("Sharing ends at \(end, format: .dateTime.hour().minute())").font(.callout.weight(.medium))
                Button("Extend by 30 minutes") { Task { await period.extend() } }.controlSize(.small)
                caption("Viewers that aren’t paired won’t see the end time.")
            } else if stopped, let ended = period.endedAt {
                Text("Sharing ended at \(ended, format: .dateTime.hour().minute()).").font(.callout.weight(.medium))
            }
            if let notice = period.notice {
                Text(notice).font(.caption2).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if period.limit > 0 { caption("This doesn’t keep your Mac awake.") }
        }
    }

    private func caption(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
