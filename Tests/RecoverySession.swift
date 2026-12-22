
// Run via Scripts/test-recovery.sh. No host, credentials or saved pins needed.
@main
private enum RecoveryTests {
    @MainActor static func main() async throws {
        let session = StreamSession()
        try await session.exerciseRecovery()
        try await StreamSession().exerciseReceiveReplacement()
        try await StreamSession().exerciseDecoderReplacement()
        try await StreamSession().exerciseHoldAcrossReconnect()
        try await StreamSession().exerciseMonitorHold()
        try await StreamSession().exerciseAttachmentLifecycle()
        print("StreamSession recovery checks passed")
    }
}

/// The controller only names this UIKit type.
enum InputCaptureView {
    struct TrackpadLink {
        var localRect: CGRect, remoteRect: CGRect, remoteCanvasSize: CGSize
    }
}

private extension StreamSession {
    /// The iPad's session and the real monitor coordinator lose the network
    /// together, and only the monitor had shown the freeze.
    func exerciseMonitorHold() async throws {
        persistsStreamSettings = false
        let controller = ExternalDisplayController.shared, monitor = controller.monitorSession
        func wait(_ what: String, _ condition: () -> Bool) async throws {
            for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
            precondition(condition(), what)
        }
        func ready(_ session: StreamSession) { session.handleState(.ready, on: session.pixelConnection!) }
        func freeze() async throws {
            monitor.showTestPicture()
            try await wait("The monitor's picture did not open input") { monitor.acceptsNewInput }
            monitor.expectInput()
            try await wait("The monitor's dead picture did not stop input") { monitor.inputHold == .waiting }
        }
        connect(host: "127.0.0.1", port: 9000)
        controller.iPadMode = .secondScreen
        controller.attachPrimary(self, hostName: "Mac", endpoint: lastEndpoint!, penPort: 9001)
        controller.monitorSceneDidConnect(foreground: true)
        ready(self)
        try await wait("The monitor did not dial") { monitor.state == .connecting }
        ready(monitor)
        showTestPicture()
        try await wait("The iPad's picture did not open input") { acceptsNewInput }

        // The cursor crossed over. The monitor takes the input and has the say.
        controller.setCursorOnMonitor(true)
        let target = controller.inputSession(primary: self)
        precondition(target === monitor)
        try await freeze()
        showTestPicture()
        try await wait("The iPad's own picture is fine") { checkFreshness(at: ProcessInfo.processInfo.systemUptime); return freshness.acceptsInput }
        precondition(acceptsNewInput && !target.admitInput() && !target.sendViewerInput(.textInput(text: "draft")),
                     "The iPad's session answered for the monitor's")

        fail(pixelConnection!, "Stream stopped responding")
        try await wait("The monitor did not stand down") { monitor.state == .disconnected }
        precondition(monitor.inputHold == .waiting, "The outage ended the monitor's hold")
        retryNow()
        ready(self)
        try await wait("The monitor did not dial again") { monitor.state == .connecting }
        ready(monitor)
        monitor.showTestPicture()
        try await wait("The monitor did not offer Resume") { monitor.inputHold == .ready }
        precondition(!monitor.acceptsNewInput, "Input came back on the monitor without Resume")

        // The person closes the viewer. The next Mac starts without a hold.
        controller.detachPrimary(self)
        precondition(monitor.inputHold == nil && !monitor.keepsHold && monitor.state == .disconnected)
        controller.monitorSceneDidDisconnect()
        disconnect()
        print("Passed a monitor's hold that outlives an outage and ends when the person closes")
    }

    func showTestPicture() {
        let captureUs = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
        pipeline.withLockUnchecked { $0.decoder.onDecodedFrame! }(Self.testBuffer(), captureUs)
        picturePresented(captureUs: captureUs, at: ProcessInfo.processInfo.systemUptime)
    }

    func exerciseAttachmentLifecycle() async throws {
        // These connections stay unstarted. Deliver the callbacks directly,
        // including a result from the previous batch after the next begins.
        var result = [Bool]()
        func makeTransfer() -> NWConnection {
            let conn = NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
            attachment = AttachmentTransfer(connection: conn, completion: { result.append($0) })
            return conn
        }
        let original = makeTransfer()
        armAttachmentDeadline(original, after: .milliseconds(5))
        cancelClipboardTransfer()
        cancelClipboardTransfer()
        let retry = makeTransfer()
        armAttachmentDeadline(retry, after: .seconds(60))
        finishAttachment(original, success: true)
        precondition(result == [false] && attachment?.connection === retry)
        finishAttachment(retry, success: true)
        finishAttachment(retry, success: false)
        precondition(attachment == nil && result == [false, true])

        let stalled = makeTransfer()
        armAttachmentDeadline(stalled, after: .milliseconds(5))
        try await Task.sleep(for: .milliseconds(80))
        precondition(attachment == nil && result == [false, true, false])
        _ = makeTransfer()
        handleBackground()
        precondition(attachment == nil && result.last == false)
        _ = makeTransfer()
        disconnect()
        precondition(attachment == nil && result == [false, true, false, false, false])
        let blob = ClipboardBlobData(kind: .file, uti: "public.data", filename: "a", data: Data([42]))
        sendClipboardBlob(blob) { result.append($0) }
        precondition(result.count == 6 && result.last == false && attachment == nil)
        print("Passed attachment cancellation, timeout, stale completions, background and teardown")
    }

    var lastReceiveTime: TimeInterval {
        get { pipeline.withLock { $0.lastReceiveTime } }
        set { pipeline.withLock { $0.lastReceiveTime = newValue } }
    }

    nonisolated func inject(_ json: String, on conn: NWConnection) -> Bool {
        handleReceive(Data([Self.typeControl]) + Data(json.utf8), complete: true, error: nil, on: conn)
    }

    func exerciseReceiveReplacement() async throws {
        persistsStreamSettings = false
        isDecodePaused = true
        var pongs: [UInt64] = []
        onPong = { pongs.append($0) }
        connect(host: "127.0.0.1", port: 9000)
        let old = pixelConnection!
        handleState(.ready, on: old)
        precondition(handleReceive(nil, complete: false, error: nil, on: old))
        // Queue stats, control delivery and failure before main can service them.
        precondition(inject(#"{"Pong":{"nonce":10}}"#, on: old))
        precondition(!handleReceive(nil, complete: true, error: nil, on: old))
        connect(host: "127.0.0.2", port: 9002)
        let current = pixelConnection!
        handleState(.ready, on: current)
        defer { disconnect() }
        let initial = lastReceiveTime
        let pong = #"{"Pong":{"nonce":11}}"#
        await withCheckedContinuation { continuation in
            receiveQueue.async { [self] in
                precondition(!inject(pong, on: old))
                precondition(!handleReceive(nil, complete: true, error: .posix(.ECONNRESET), on: old))
                precondition(pipeline.withLock { $0.lastReceiveTime == initial })
                precondition(inject(pong, on: current))
                precondition(inject(#"{"Welcome":{"layout":{"canvas_width":640,"canvas_height":480}}}"#, on: current))
                continuation.resume()
            }
        }
        try await Task.sleep(for: .milliseconds(30))
        precondition(state == .connected && retryDate == nil && pongs == [11])
        precondition(stats.framesReceived == 1 && stats.bytesReceived == UInt64(pong.utf8.count + 1))
        precondition(canvasSize == CGSize(width: 640, height: 480))
        precondition(!acceptsViewerInput(.textInput(text: "test")))
        precondition(!acceptsViewerInput(.mouseButton(button: 0, pressed: true)))
        precondition(acceptsViewerInput(.mouseButton(button: 0, pressed: false)))
        precondition(acceptsViewerInput(.keyEvent(key: "Shift", modifiers: 0, pressed: false)))
        availableDisplays = [DisplayInfo(id: 1, name: "Test", width: 640, height: 480)]
        trackpadGestures = true
        precondition(!handleReceive(nil, complete: false, error: .posix(.ECONNRESET), on: current))
        try await Task.sleep(for: .milliseconds(30))
        precondition(retryAttempt == 1 && retryDate != nil && pixelConnection == nil)
        precondition(availableDisplays.isEmpty && !trackpadGestures && canvasSize == .zero)
        precondition(stats.framesReceived == 0 && !videoReady)
        print("Passed stale datagrams, queued stats, EOF, paused controls and receive failure")
    }

    nonisolated static func testBuffer() -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 16, 12, kCVPixelFormatType_32BGRA, nil, &buffer)
        precondition(status == kCVReturnSuccess)
        return buffer!
    }

    func exerciseDecoderReplacement() async throws {
        persistsStreamSettings = false
        connect(host: "127.0.0.1", port: 9000)
        let original = pixelConnection!
        defer { withExtendedLifetime(original) {} }
        handleState(.ready, on: original)
        precondition(!videoReady && canRetry)
        let oldOutput = pipeline.withLockUnchecked { $0.decoder.onDecodedFrame! }
        oldOutput(Self.testBuffer(), 1) // Queue a canvas update, then replace before it runs.
        connect(host: "127.0.0.2", port: 9002)
        handleState(.ready, on: pixelConnection!)
        defer { disconnect() }
        let timestamps = OSAllocatedUnfairLock(initialState: [UInt64]())
        onDecodedFrame = { @Sendable _, timestamp in
            dispatchPrecondition(condition: .notOnQueue(.main))
            timestamps.withLock { $0.append(timestamp) }
        }
        oldOutput(Self.testBuffer(), 2)
        try await Task.sleep(for: .milliseconds(30))
        precondition(canvasSize == .zero && output.withLock { $0.count == 0 })
        precondition(!videoReady, "A late frame enabled input to a different endpoint")
        await withCheckedContinuation { continuation in
            receiveQueue.async { [self] in
                // Simulate VT delivering output while reset holds the pipeline
                // lock. The callback must finish without taking that lock.
                pipeline.withLock { state in
                    state.decoder.onDecodedFrame!(Self.testBuffer(), 3)
                }
                continuation.resume()
            }
        }
        try await Task.sleep(for: .milliseconds(30))
        precondition(timestamps.withLock { $0 == [3] })
        precondition(canvasSize == CGSize(width: 16, height: 12))
        precondition(output.withLock { $0.count == 1 })
        precondition(videoReady && !canRetry)
        resetDecodePipeline()
        precondition(!videoReady && canRetry)
        // A refresh queued before a second display change is stale even
        // though both displays use the same underlying QUIC connection.
        let current = pipeline.withLockUnchecked { $0.decoder.onDecodedFrame! }
        onDecodedFrame = nil
        current(Self.testBuffer(), 4)
        resetDecodePipeline()
        try await Task.sleep(for: .milliseconds(30))
        precondition(!videoReady)
        current(Self.testBuffer(), 5)
        try await Task.sleep(for: .milliseconds(30))
        precondition(videoReady, "An equal-sized replacement display was not shown")
        isDecodePaused = true
        precondition(!videoReady && !canRetry)
        isDecodePaused = false
        precondition(!videoReady && canRetry)
        retryNow()
        precondition(state == .connecting && !videoReady)
        print("Passed decoder generation, canvas inference and off-main renderer delivery")
    }

    /// A freeze the person saw outlives the connection it happened on.
    func exerciseHoldAcrossReconnect() async throws {
        persistsStreamSettings = false
        func present() { showTestPicture() }
        func wait(_ what: String, _ condition: () -> Bool) async throws {
            for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
            precondition(condition(), what)
        }
        connect(host: "127.0.0.1", port: 9000)
        let original = pixelConnection!
        handleState(.ready, on: original)
        present()
        try await wait("A presented picture did not open input") { acceptsNewInput }
        try await Task.sleep(for: .milliseconds(20))
        freshness.input(at: ProcessInfo.processInfo.systemUptime)
        try await wait("A dead picture did not stop input") { inputHold == .waiting }
        precondition(canRetry && !acceptsNewInput && !acceptsViewerInput(.textInput(text: "test")))
        retryNow()
        precondition(pixelConnection !== original && inputHold != nil)
        handleState(.ready, on: pixelConnection!)
        precondition(inputHold == .waiting && !acceptsNewInput)
        resumeInput()
        precondition(inputHold == .waiting, "Resumed without a current picture")
        present()
        try await wait("The new picture did not offer Resume") { inputHold == .ready }
        precondition(!acceptsNewInput, "A reconnect brought input back by itself")
        // The external display controller closes the monitor's session when the
        // iPad's connection fails, and dials again as a new connection.
        standDown()
        precondition(state == .disconnected && inputHold == .waiting && !canRetry)
        connect(host: "127.0.0.1", port: 9000)
        handleState(.ready, on: pixelConnection!)
        precondition(inputHold == .waiting && !acceptsNewInput, "A new connection forgot the hold")
        present()
        try await wait("The monitor did not offer Resume") { inputHold == .ready }
        resumeInput()
        precondition(inputHold == .checking && !acceptsNewInput, "Resumed on a picture from before the tap")
        present()
        try await wait("Resume did not work") { inputHold == nil && acceptsNewInput }

        // The person closes it, or picks another Mac.
        try await wait("A dead picture did not stop input") { freshness.input(at: ProcessInfo.processInfo.systemUptime); return inputHold == .waiting }
        standDown()
        precondition(keepsHold && inputHold != nil)
        disconnect()
        precondition(!keepsHold && inputHold == nil && !acceptsNewInput)
        connect(host: "127.0.0.1", port: 9000)
        precondition(inputHold == nil)
        disconnect()
        print("Passed a hold that outlives a reconnect and still needs Resume")
    }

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
        precondition(inject(#"{"Pong":{"nonce":1}}"#, on: manual))
        try await Task.sleep(for: .milliseconds(30))
        precondition(pongs == [1])
        precondition(inject(#"{"Pong":{"nonce":2}}"#, on: manual))
        var clipboard = ""
        onClipboardSync = { clipboard = $0 }
        precondition(inject(#"{"ClipboardSync":{"content":{"Text":"old"}}}"#, on: manual))
        precondition(inject(#"{"Welcome":{"canvas_width":99,"canvas_height":99}}"#, on: manual))
        checkLiveness(on: manual, now: lastReceiveTime + 8)
        precondition(retryAttempt == 1 && retryDate != nil && pipeline.withLock { $0.receiveConnection == nil })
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
