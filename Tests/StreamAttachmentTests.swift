import Foundation

@main
private struct StreamAttachmentTests {
    static func main() {
        let now = ContinuousClock.now
        let old = String(repeating: "a", count: 64)
        let next = String(repeating: "1f", count: 32)
        var state = StreamAttachment()
        precondition(!state.attach(old))
        state.setCertificate("invalid")
        precondition(!state.attach("invalid"))
        state.setCertificate(old)
        precondition(state.attach(old) && state.attached)
        precondition(!state.expired(now: now.advanced(by: .seconds(600))))
        state.replaceStream(now: now)
        precondition(!state.attached && !state.attach(old))
        state.pause(now: now.advanced(by: .seconds(8)))
        precondition(!state.expired(now: now.advanced(by: .seconds(19))))
        precondition(state.expired(now: now.advanced(by: .seconds(20))))
        state.setCertificate(next)
        precondition(!state.attach(old))
        precondition(state.attach(next) && !state.expired(now: now.advanced(by: .seconds(120))))
        state.pause(now: now)
        precondition(!state.attached)
        precondition(state.attach(next))
        state.setCertificate(old)
        precondition(!state.attached)
        print("Stream certificate binding, replacement and lease expiry passed")
    }
}
