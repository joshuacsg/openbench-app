
// Run via Scripts/test-recovery.sh. No host, credentials or saved pins needed.
@main
private enum RecoveryTests {
    @MainActor static func main() async throws {
        let session = StreamSession()
        try await session.exerciseRecovery()
        try await StreamSession().exerciseReceiveReplacement()
        try await StreamSession().exerciseDecoderReplacement()
        try await StreamSession().exerciseAttachmentLifecycle()
        try await StreamSession().exerciseFailureRecords()
        try await StreamSession().exerciseCompanionRecords()
        try await StreamSession().exerciseRemoteCheck()
        print("StreamSession recovery checks passed")
    }
}

/// Filled by the lines Scripts/test-recovery.sh adds to StreamSession.
@MainActor private var sentControls: [ControlMessage] = []
@MainActor private var sentPenSamples = 0

/// The desk only needs these names here. The real channel is covered by
/// Scripts/test-companion-session.sh.
@MainActor protocol HostFeature: AnyObject {}
@MainActor final class HostFeatureReply {
    @discardableResult func send<Value: Encodable>(_ value: Value) -> Bool { false }
}

private extension StreamSession {
    func becomeReady(picture: Bool = false) async throws {
        connect(host: "127.0.0.1", port: 9000)
        handleState(.ready, on: pixelConnection!)
        guard picture else { return }
        let decoded = pipeline.withLockUnchecked { $0.decoder.onDecodedFrame! }
        decoded(Self.testBuffer(), 1)
        try await Task.sleep(for: .milliseconds(60))
        precondition(videoReady)
    }

    /// The paired link can't attach without the video, so its ten seconds start
    /// over each time the video returns.
    func exerciseCompanionRecords() async throws {
        persistsStreamSettings = false
        let suite = "recovery-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); disconnect() }
        let store = FailureStore(defaults: defaults)
        let recorder = FailureRecorder(store: store, companionGrace: .milliseconds(400))
        recorder.follow(self)
        func fail() {
            handleState(.failed(.posix(.ENETDOWN)), on: pixelConnection!)
            recorder.companionChanged(.companionOffline, settled: false) // StreamView pauses the link.
            precondition(store.last?.reason == .posix(ENETDOWN))
        }

        // Asking for a report about the link names the video's failure instead.
        try await becomeReady()
        fail()
        precondition(recorder.report(.companionOffline)?.reason == .posix(ENETDOWN) && store.last?.reason == .posix(ENETDOWN))

        // The outage lasts longer than the wait, then the link stays offline.
        try await Task.sleep(for: .milliseconds(600))
        precondition(store.last?.reason == .posix(ENETDOWN))
        try await becomeReady()
        try await Task.sleep(for: .milliseconds(700))
        precondition(store.last?.reason == .companionOffline, "never recorded after an outage: \(String(describing: store.last))")
        precondition(recorder.report(.companionOffline)?.stage == .companion)
        recorder.companionChanged(nil, settled: true)

        // A short outage. The link needs a moment after the video is back.
        fail()
        try await Task.sleep(for: .milliseconds(300))
        try await becomeReady()
        recorder.companionChanged(nil, settled: false)
        try await Task.sleep(for: .milliseconds(200))
        precondition(store.last?.reason == .posix(ENETDOWN), "the outage counted against the paired link")
        recorder.companionChanged(nil, settled: true)
        try await Task.sleep(for: .milliseconds(500))
        precondition(store.last?.reason == .posix(ENETDOWN))

        // The link is already waiting when the video drops, and the outage
        // outlasts that wait. The next one has to run in full.
        recorder.companionChanged(.companionOffline, settled: false)
        try await Task.sleep(for: .milliseconds(100))
        fail()
        try await Task.sleep(for: .milliseconds(600))
        try await becomeReady()
        try await Task.sleep(for: .milliseconds(200))
        precondition(store.last?.reason == .posix(ENETDOWN))
        try await Task.sleep(for: .milliseconds(500))
        precondition(store.last?.reason == .companionOffline, "an unfinished wait blocked the next one")
        print("Passed paired link records across video outages")
    }

    /// The whole check beside a live session: the session sends nothing for it,
    /// and another viewer's ordinary input goes out untouched and uncounted.
    func exerciseRemoteCheck() async throws {
        persistsStreamSettings = false
        let suite = "recovery-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); disconnect() }
        try await becomeReady(picture: true)
        let desk = RemoteCheckDesk(readPower: { RemoteCheckPower(onBattery: false, hasLid: false) })
        let surface = FakeSurface()
        desk.surface = surface
        let link = SlowLink(desk: desk)
        let video = RemoteCheckVideo(self)
        let model = RemoteCheckModel(companion: link, mac: "Test Mac", store: RemoteCheckStore(defaults: defaults)) { video.now }
        model.displayID = 1

        let second = StreamSession()
        second.persistsStreamSettings = false
        try await second.becomeReady(picture: true)
        defer { second.disconnect() }
        let hands = InputManager()
        hands.sendControl = { [weak second] in second?.sendViewerInput($0) }
        var others = 0
        /// Clicks on the target and types the word, through the video connection.
        func ordinaryInput(_ text: String) {
            let before = sentControls.count
            hands.mouseMove(x: 710, y: 476)
            hands.mouseButton(0, pressed: true)
            hands.mouseButton(0, pressed: false)
            hands.textInput(text)
            precondition(sentControls.count == before + 4, "\(sentControls.count - before) of 4 sent")
            others += 4
        }

        (sentControls, sentPenSamples) = ([], 0)
        func flush() { link.flush(); hands.cancelPendingControls() }
        model.open()
        desk.windowOpened()
        flush()
        for round in 0..<2 {
            model.start()
            flush()
            guard case .code(let code) = desk.display else { preconditionFailure("no code") }
            ordinaryInput(code)
            precondition(desk.display == .code(code) && model.run?.current == .picture)
            model.choose(code)
            flush()
            precondition(desk.display == .target && model.permits(.tap))
            ordinaryInput("x")
            precondition(desk.display == .target && model.run?.current == .tap, "someone else's click counted")
            model.tap(CGPoint(x: 5, y: 5), in: RemoteCheckLayout.size)
            flush()
            model.tap(RemoteCheckLayout.targetCentre, in: RemoteCheckLayout.size)
            flush()
            guard case .word(let word) = desk.display else { preconditionFailure("no word") }
            ordinaryInput(word)
            precondition(desk.display == .word(word) && model.run?.current == .word, "someone else's typing counted")
            if round == 0 { model.cancel(); flush(); continue }
            model.type("nope")
            flush()
            model.type(word)
            flush()
            precondition(model.result?.outcome == .passed)
        }
        model.close()
        flush()
        precondition(sentControls.count == others && sentPenSamples == 0,
                     "the check sent \(sentControls.count - others) control messages and \(sentPenSamples) pen samples")
        // The count is real: this session's own input would have shown up.
        sendViewerInput(.mouseMove(x: 1, y: 1, absolute: true))
        precondition(sentControls.count == others + 1)
        print("Passed a remote check with 0 control messages and 0 pen samples, beside \(others) from another viewer")
    }

    /// Every path into a failure, and the two that are not one.
    func exerciseFailureRecords() async throws {
        persistsStreamSettings = false
        let suite = "recovery-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = FailureStore(defaults: defaults)
        var clock: TimeInterval = 1_000
        let recorder = FailureRecorder(store: store, companionGrace: .milliseconds(40), uptime: { clock },
                                       date: { Date(timeIntervalSince1970: 495_000 * 3_600 + 1_900) })
        recorder.companion = { .init(ready: true, acceptsInput: true) }
        recorder.follow(self)

        func dial() -> NWConnection {
            connect(host: "127.0.0.1", port: 9000)
            return pixelConnection!
        }
        func expect(_ reason: FailureReason, _ stage: FailureStage, line: UInt = #line) {
            precondition(store.last?.reason == reason && store.last?.stage == stage, "\(String(describing: store.last))", line: line)
            store.clear()
            disconnect()
            precondition(store.last == nil, "a deliberate disconnect was recorded", line: line)
        }

        handleState(.waiting(.posix(.ECONNREFUSED)), on: dial())
        precondition(store.last?.attempts == 1 && store.last?.connected == .never && store.last?.hour == 495_000 &&
                     store.last?.videoReady == false && store.last?.companionReady == true && store.last?.inputAllowed == true)
        expect(.posix(ECONNREFUSED), .connection)
        handleState(.failed(.posix(.ENETDOWN)), on: dial())
        handleState(.failed(.posix(.ENETUNREACH)), on: { reconnect(); return pixelConnection! }())
        precondition(store.last?.attempts == 2)
        expect(.posix(ENETUNREACH), .network)
        handleState(.failed(.tls(-9807)), on: dial())
        expect(.tls(-9807), .identity)
        handleState(.failed(.dns(-65554)), on: dial())
        expect(.dns(-65554), .network)
        let slow = dial()
        checkLiveness(on: slow, now: dialStarted + 15)
        expect(.timedOut, .network)
        handleState(.cancelled, on: dial())
        expect(.cancelled, .connection)

        func ready() -> NWConnection {
            let conn = dial()
            handleState(.ready, on: conn)
            return conn
        }
        let stalled = ready()
        clock += 34
        checkLiveness(on: stalled, now: lastReceiveTime + 8)
        precondition(store.last?.connected == .from10To60)
        expect(.stoppedResponding, .connection)
        let resumed = ready()
        handleBackground()
        handleForeground()
        lastReceiveTime = foregroundProbe! - 100
        checkLiveness(on: resumed, now: foregroundProbe! + 3)
        expect(.noTrafficAfterResume, .connection)
        let closed = ready()
        _ = handleReceive(nil, complete: true, error: nil, on: closed)
        try await Task.sleep(for: .milliseconds(60))
        expect(.ended, .connection)

        // Connected without a picture: only after ten seconds, and only once left.
        _ = ready()
        clock += 9
        disconnect()
        precondition(store.last == nil, "nine seconds is not a failure yet")
        _ = ready()
        clock += 12
        precondition(store.last == nil && canRetry)
        retryNow()
        expect(.noPicture, .picture)
        _ = ready()
        clock += 12
        disconnect()
        precondition(store.last?.reason == .noPicture)
        store.clear()
        // A picture arrived, so closing later is deliberate.
        let shown = ready()
        let decoded = pipeline.withLockUnchecked { $0.decoder.onDecodedFrame! }
        decoded(Self.testBuffer(), 1)
        try await Task.sleep(for: .milliseconds(60))
        precondition(videoReady && shown === pixelConnection)
        clock += 90
        checkLiveness(on: shown, now: lastReceiveTime + 8)
        precondition(store.last?.videoReady == true && store.last?.inputAllowed == true && store.last?.connected == .over60)
        expect(.stoppedResponding, .connection)

        // Declining the trust prompt is a decision.
        _ = dial()
        trustPrompt = TrustPrompt(host: "local", newSHA: "sample", decision: .firstSeen, onTrust: {}, onCancel: {})
        trustPrompt?.onCancel()
        precondition(state == .disconnected && store.last == nil)

        // The paired link counts only while the video stays up, and not at once.
        recorder.companion = { .init() }
        _ = ready()
        recorder.companionChanged(.companionOffline, settled: false)
        recorder.companionChanged(nil, settled: false) // Retrying.
        recorder.companionChanged(nil, settled: true)
        try await Task.sleep(for: .milliseconds(90))
        precondition(store.last == nil)
        recorder.companionChanged(.missingCertificate, settled: false)
        try await Task.sleep(for: .milliseconds(150))
        precondition(store.last?.inputAllowed == nil && store.last?.companionReady == false)
        expect(.missingCertificate, .identity)
        print("Passed typed failure records for every failure path, without deliberate disconnects")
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
