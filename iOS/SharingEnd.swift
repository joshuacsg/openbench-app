import SwiftUI

/// Shows the Mac's end time. Only the Mac can change it.
@MainActor
final class SharingEnd: ObservableObject {
    @Published private(set) var endsAt: Date?
    @Published private(set) var banner: String?
    /// Stays set after the link closes, so the reason stays on screen.
    @Published private(set) var ended = false

    private var end: ContinuousClock.Instant?
    private var warnings = SharingWarnings()
    private var waiting: Task<Void, Never>?
    private var hiding: Task<Void, Never>?

    func connect(to companion: ViewerCompanion) {
        companion.onFeature(SharingEndMessage.feature) { [weak self] in self?.receive($0) }
    }

    /// Ask on every attachment. The Mac doesn't write first.
    func watch(_ companion: ViewerCompanion) {
        ended = false
        companion.send(SharingEndMessage(watch: true), to: SharingEndMessage.feature)
    }

    private func receive(_ payload: Data?) {
        guard let payload else { clear(); return }
        guard let message = try? JSONDecoder().decode(SharingEndMessage.self, from: payload) else { return }
        if message.ended == true {
            clear()
            ended = true
            let text = String(localized: "Sharing ended. The Mac’s owner set a time limit.")
            UIAccessibility.post(notification: .announcement, argument: text)
        } else if let remaining = message.remaining {
            end = .now.advanced(by: .seconds(remaining))
            check()
        } else { clear() }
    }

    private func check() {
        waiting?.cancel()
        guard let end else { return }
        let remaining = ContinuousClock.now.duration(to: end) / .seconds(1)
        let date = Date().addingTimeInterval(remaining)
        // The minute a person reads must not flicker with network delay.
        if endsAt.map({ abs($0.timeIntervalSince(date)) > 2 }) ?? true { endsAt = date }
        guard remaining > 0 else { return }
        if let mark = warnings.due(remaining) { warn(mark, remaining, date) }
        guard let next = SharingWarnings.next(remaining) else { return }
        waiting = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(next)) } catch { return }
            self?.check()
        }
    }

    private func warn(_ mark: Int, _ remaining: TimeInterval, _ date: Date) {
        let text: String
        if remaining < Double(mark) - 20 {
            // Attached late, so "in 5 minutes" would be wrong.
            text = String(localized: "Sharing ends at \(date.formatted(date: .omitted, time: .shortened)). Only the Mac’s owner can extend it.")
        } else if mark == 60 {
            text = String(localized: "Sharing ends in 1 minute. Only the Mac’s owner can extend it.")
        } else {
            text = String(localized: "Sharing ends in 5 minutes. Only the Mac’s owner can extend it.")
        }
        banner = text
        UIAccessibility.post(notification: .announcement, argument: text)
        hiding?.cancel()
        hiding = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.banner = nil
        }
    }

    private func clear() {
        waiting?.cancel()
        hiding?.cancel()
        end = nil
        endsAt = nil
        banner = nil
        warnings = SharingWarnings()
    }
}

private struct SharingEndNotice: ViewModifier {
    @ObservedObject var sharingEnd: SharingEnd
    @ObservedObject var companion: ViewerCompanion
    let disconnect: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear { sharingEnd.connect(to: companion) }
            .onChange(of: companion.ready) { _, ready in if ready { sharingEnd.watch(companion) } }
            // Without this the viewer keeps dialing a Mac that won't answer.
            .onChange(of: sharingEnd.ended) { _, ended in if ended { disconnect() } }
            .overlay(alignment: .bottom) {
                if sharingEnd.ended {
                    notice(Text("Sharing ended. The Mac’s owner set a time limit."))
                } else if let banner = sharingEnd.banner {
                    notice(Text(verbatim: banner))
                        // The companion's own notice sits in the same place.
                        .padding(.bottom, companion.notice == nil ? 0 : 64)
                }
            }
    }

    private func notice(_ text: Text) -> some View {
        Label { text } icon: { Image(systemName: "clock") }
            .font(.callout.weight(.medium))
            // Any larger and it covers the way back to the host list.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding()
            .allowsHitTesting(false)
    }
}

extension View {
    func sharingEnd(_ sharingEnd: SharingEnd, companion: ViewerCompanion,
                    disconnect: @escaping () -> Void) -> some View {
        modifier(SharingEndNotice(sharingEnd: sharingEnd, companion: companion, disconnect: disconnect))
    }
}
