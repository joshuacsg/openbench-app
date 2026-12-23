import Foundation

/// Which display each viewer's picture comes from, read from flux-host's log.
/// Every viewer has its own capture, and none of them leaves windows out, so a
/// covered screen would look black to anyone watching it. Unknown means no.
struct CapturedDisplays {
    private var tail = ""
    private var viewers: [Substring: UInt32?] = [:]
    private var arriving = false

    func allShow(_ display: UInt32) -> Bool {
        !arriving && !viewers.isEmpty && viewers.values.allSatisfy { $0 == display }
    }

    mutating func read(_ text: String) {
        var lines = (tail + text).split(separator: "\n", omittingEmptySubsequences: false)
        tail = String(lines.removeLast().suffix(4096))
        for line in lines { read(line: line) }
    }

    private mutating func read(line: Substring) {
        if line.contains("pixel listen") {
            viewers = [:]
            arriving = false
        } else if line.contains("pixel client connected") {
            // A new viewer starts on the main screen until it asks for another.
            arriving = true
            if value("viewers=", in: line) == "1" { viewers = [:] }
        } else if let viewer = value("viewer{id=", in: line) {
            if line.contains("encoder starting") {
                viewers[viewer] = .some(display(in: line))
                arriving = false
            } else if line.contains("SetActiveDisplay"), let old = viewers[viewer], old != display(in: line) {
                viewers[viewer] = .some(nil)
            } else if line.contains("pixel connection closed") {
                viewers[viewer] = nil
            }
        }
    }

    private func display(in line: Substring) -> UInt32? {
        value("display_id=Some(", in: line).flatMap { UInt32($0) }
    }

    private func value(_ key: String, in line: Substring) -> Substring? {
        guard let start = line.range(of: key)?.upperBound else { return nil }
        let digits = line[start...].prefix { $0.isASCII && $0.isNumber }
        return digits.isEmpty ? nil : digits
    }
}

@MainActor
final class ScreenCoverFeature: HostFeature {
    static let name = ScreenCoverMessage.name
    private let cover: ScreenCoverController
    private let temporary: () -> UInt32?
    private let virtual: () -> Set<UInt32>
    private let engine: () -> Int32?
    private var captured = CapturedDisplays()
    private var reply: HostFeatureReply?
    private var sent: ScreenCoverState?

    /// `temporary` is the viewer's display, `virtual` any other FastPort display.
    init(cover: ScreenCoverController, temporary: @escaping () -> UInt32?,
         virtual: @escaping () -> Set<UInt32>, engine: @escaping () -> Int32?) {
        (self.cover, self.temporary, self.virtual, self.engine) = (cover, temporary, virtual, engine)
        cover.onChange = { [weak self] in self?.publish($0) }
    }

    private var ready: Bool { temporary().map(captured.allShow) ?? false }

    func engineOutput(_ text: String) {
        captured.read(text)
        if cover.covered > 0, !ready { cover.restore(.picture) }
        else if sent.map({ $0.ready != ready }) ?? false { publish(nil) }
    }

    func attached(_ reply: HostFeatureReply) {
        self.reply = reply
        publish(nil)
    }

    func receive(_ payload: Data) {
        guard let request = try? JSONDecoder().decode(ScreenCoverRequest.self, from: payload) else { return }
        guard request.dark else {
            if cover.covered > 0 { cover.restore(nil) } else { publish(nil) }
            return
        }
        guard !cover.allowed || ready else { return publish(.notShowing) }
        publish(cover.darken(display: temporary(), virtual: virtual(), engine: engine()))
    }

    func detached() {
        reply = nil
        sent = nil
        cover.restore(nil)
    }

    /// The viewer could no longer ask for this itself.
    func controlBlocked() { cover.restore(nil) }

    func pairingEnded() { cover.allowed = false }

    private func publish(_ reason: ScreenCoverReason?) {
        guard let reply else { return }
        let state = ScreenCoverState(allowed: cover.allowed, ready: ready, dark: cover.covered > 0,
                                     screens: cover.covered, reason: reason?.rawValue)
        sent = state
        reply.send(state)
    }
}
