
// Run via Scripts/test-recovery.sh. No host, credentials or saved pins needed.
@main
private enum RecoveryTests {
    @MainActor static func main() async throws {
        let session = StreamSession()
        try await session.exerciseRecovery()
        print("StreamSession recovery checks passed")
    }
}

private extension StreamSession {
    func exerciseRecovery() async throws {
        tlsServerName = "monitor"
        persistsStreamSettings = false
        isDecodePaused = true
        var pongs: [UInt64] = []
        onPong = { pongs.append($0) }
        connect(host: "127.0.0.1", port: 9000, penPort: 9007)
        let original = pixelConnection!
        let endpoint = lastEndpoint
        precondition(state == .connecting && retryAttempt == 0 && retryDate == nil)
        handleState(.waiting(.posix(.ENETDOWN)), on: original)
        let deadline = retryDate!
        precondition(retryAttempt == 1 && (0...0.6).contains(deadline.timeIntervalSinceNow))
        handleState(.failed(.posix(.ECONNRESET)), on: original)
        handleState(.cancelled, on: original)
        handleState(.ready, on: original)
        precondition(retryDate == deadline && retryAttempt == 1 && pixelConnection == nil)
        try await Task.sleep(for: .milliseconds(700))
        let automatic = pixelConnection!
        precondition(automatic !== original && state == .connecting && retryDate == nil)
        precondition(lastEndpoint == endpoint && lastHostName == "127.0.0.1" && penPort == 9007)
        precondition(tlsServerName == "monitor" && !persistsStreamSettings && isDecodePaused)
        checkLiveness(on: automatic, now: dialStarted + 15)
        precondition(retryAttempt == 2 && retryDate!.timeIntervalSinceNow > 0.8)
        retryNow()
        let manual = pixelConnection!
        retryNow()
        precondition(manual === pixelConnection && manual !== automatic && retryDate == nil)
        handleState(.ready, on: manual)
        let ping = pingTimer
        handleState(.ready, on: manual)
        precondition(state == .connected && retryAttempt == 0 && pingTimer === ping)
        checkLiveness(on: automatic, now: lastReceiveTime + 100)
        checkLiveness(on: manual, now: lastReceiveTime + 7)
        precondition(state == .connected)
        handleIncomingControl(Data(#"{"Pong":{"nonce":1}}"#.utf8))
        try await Task.sleep(for: .milliseconds(30))
        precondition(pongs == [1])
        handleIncomingControl(Data(#"{"Pong":{"nonce":2}}"#.utf8))
        var clipboard = ""
        onClipboardSync = { clipboard = $0 }
        handleIncomingControl(Data(#"{"ClipboardSync":{"content":{"Text":"old"}}}"#.utf8))
        handleIncomingControl(Data(#"{"Welcome":{"canvas_width":99,"canvas_height":99}}"#.utf8))
        checkLiveness(on: manual, now: lastReceiveTime + 8)
        precondition(retryAttempt == 1 && retryDate != nil && receiveConnection == nil)
        precondition(pingTimer == nil && fpsTimer == nil && watchdog == nil && feedbackTimer == nil)
        handleBackground()
        precondition(retryDate == nil)
        try await Task.sleep(for: .milliseconds(650))
        precondition(pixelConnection == nil && clipboard.isEmpty && canvasSize == .zero)
        precondition(pongs == [1])
        handleForeground()
        let resumed = pixelConnection!
        handleState(.ready, on: resumed)
        handleBackground()
        checkLiveness(on: resumed, now: lastReceiveTime + 100)
        handleForeground()
        lastReceiveTime = foregroundProbe! + 0.25 // e.g. Pong with paused video
        checkLiveness(on: resumed, now: lastReceiveTime + 3)
        precondition(state == .connected && foregroundProbe == nil)
        handleBackground()
        handleForeground()
        lastReceiveTime = foregroundProbe! - 100
        checkLiveness(on: resumed, now: foregroundProbe! + 2)
        precondition(state == .connected)
        checkLiveness(on: resumed, now: foregroundProbe! + 3)
        precondition(retryDate != nil)
        disconnect()
        handleState(.failed(.posix(.ENETDOWN)), on: resumed)
        handleForeground()
        retryNow()
        try await Task.sleep(for: .milliseconds(650))
        precondition(state == .disconnected && pixelConnection == nil && retryDate == nil && retryAttempt == 0)
        print("Passed retries, monitor configuration, timeouts, late callbacks, resume and disconnect")

        connect(host: "127.0.0.1", port: 9000)
        for (index, delay) in [0.5, 1, 2, 4, 8, 8].enumerated() {
            handleState(.failed(.posix(.ECONNRESET)), on: pixelConnection!)
            precondition(retryAttempt == index + 1)
            precondition(abs(retryDate!.timeIntervalSinceNow - delay) < 0.2)
            handleBackground()
            handleForeground()
        }
        disconnect()
        connect(host: "127.0.0.1", port: 9000)
        handleState(.cancelled, on: pixelConnection!)
        precondition(retryDate != nil)
        connect(host: "127.0.0.2", port: 9002)
        let replacement = pixelConnection!
        try await Task.sleep(for: .milliseconds(650))
        precondition(replacement === pixelConnection && retryAttempt == 0 && retryDate == nil)
        precondition(lastHostName == "127.0.0.2" && penPort == 9003)
        print("Passed capped backoff, unexpected cancellation and replacement during retry")

        connect(host: "127.0.0.1", port: 9000)
        var decisions: [Bool] = []
        var cancelled = 0
        var accepted = 0
        func makePrompt() -> TrustPrompt {
            TrustPrompt(host: "local", newSHA: "sample", decision: .firstSeen,
                        onTrust: { accepted += 1 }, onCancel: { cancelled += 1 })
        }
        let pending = pixelConnection!
        pendingTrustCompletion = { decisions.append($0) }
        trustPrompt = makePrompt()
        let stale = trustPrompt!
        handleBackground()
        handleForeground()
        checkLiveness(on: pending, now: dialStarted + 60)
        precondition(pixelConnection === pending && trustPrompt != nil)
        stale.onCancel()
        handleState(.cancelled, on: pending)
        handleForeground()
        retryNow()
        precondition(decisions == [false] && cancelled == 1 && state == .disconnected && retryDate == nil)
        connect(host: "127.0.0.1", port: 9000)
        trustPrompt = makePrompt()
        stale.onTrust()
        stale.onCancel()
        precondition(state == .connecting && accepted == 0 && cancelled == 1)
        trustPrompt?.onTrust()
        precondition(accepted == 1 && trustPrompt == nil && state == .connecting)
        trustPrompt = makePrompt()
        trustPrompt = nil
        precondition(cancelled == 2 && state == .disconnected)
        connect(host: "127.0.0.1", port: 9000)
        trustPrompt = makePrompt()
        pendingTrustCompletion = { decisions.append($0) }
        handleState(.ready, on: pixelConnection!)
        precondition(decisions == [false, false] && retryDate == nil && pixelConnection == nil)
        handleBackground()
        handleForeground()
        precondition(pixelConnection == nil)
        retryNow()
        precondition(retryAttempt == 1)
        handleState(.failed(.tls(-9807)), on: pixelConnection!)
        handleBackground()
        handleForeground()
        precondition(pixelConnection == nil && retryDate == nil)
        retryNow()
        precondition(state == .connecting)
        disconnect()
        print("Passed pending trust, cancellation, dismissal, stale buttons and TLS retry policy")
    }
}
