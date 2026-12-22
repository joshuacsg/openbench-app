import Foundation

/// What a paired viewer holds down on the Mac right now. The viewer renews it
/// while anything is held. If it stops, the Mac lets go. See Host/InputLeaseHost.swift.
struct InputLease: Codable, Equatable, Sendable {
    static let feature = "input-lease"
    static let renewal: Duration = .milliseconds(250)
    static let lifetime: Duration = .milliseconds(1_500)
    /// For something no longer listed. The stream's own release and its
    /// repeats take about 150 ms, and a new press is listed within one renewal.
    static let grace: Duration = .milliseconds(600)

    var buttons: [UInt8] = []
    /// Key names as the stream sends them.
    var keys: [String] = []

    var isEmpty: Bool { buttons.isEmpty && keys.isEmpty }
}

/// The viewer's side. Taps are over before the next look, so only real holds
/// are sent, then one empty lease once everything is released.
@MainActor
final class InputLeaseSender {
    private var renewing: Task<Void, Never>?

    func start(held: @escaping @MainActor () -> InputLease, send: @escaping @MainActor (InputLease) -> Bool) {
        renewing?.cancel()
        renewing = Task { @MainActor in
            var listed = false
            while !Task.isCancelled {
                do { try await Task.sleep(for: InputLease.renewal) } catch { return }
                let lease = held()
                if listed || !lease.isEmpty, send(lease) { listed = !lease.isEmpty }
            }
        }
    }

    func stop() {
        renewing?.cancel()
        renewing = nil
    }
}
