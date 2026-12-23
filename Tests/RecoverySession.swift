
// Run via Scripts/test-recovery.sh. No host, credentials or saved pins needed.
@main
private enum RecoveryTests {
    @MainActor static func main() async throws {
        let session = StreamSession()
        try await session.exerciseRecovery()
        try await StreamSession().exerciseReceiveReplacement()
        try await StreamSession().exerciseDecoderReplacement()
        try await StreamSession().exerciseHoldAcrossReconnect()
        try await StreamSession().exerciseExpectedRestart()
        try await StreamSession().exerciseMonitorHold()
        try await StreamSession().exerciseMonitorFollowsViewer()
        try await StreamSession().exerciseAttachmentLifecycle()
        try await StreamSession().exerciseIdentityGate()
        try await StreamSession().exerciseBothGates()
        try await StreamSession().exerciseReturnUnverified()
        try await StreamSession().exerciseFailureRecords()
        try await StreamSession().exerciseCompanionRecords()
        try await StreamSession().exerciseRemoteCheck()
        try await StreamSession().exerciseMovedAway()
        try await StreamSession().exerciseRoutes()
        StreamSession().exerciseQuietMeter()
        print("StreamSession recovery checks passed")
    }
}

@MainActor private var sentPackets: [Data] = []

private extension StreamSession {
    /// Unstarted connections present no certificate, so supply one. Everything
    /// after that is the production path, up to the call into Network.framework.
    func present(_ fingerprint: String) async throws {
        handleState(.ready, on: pixelConnection!)
        connectedPeerFingerprint = fingerprint
        identity.connect(required: requiresIdentity?(remoteHostIP) ?? false, fingerprint: fingerprint)
        try await showCurrentPicture()
        sentPackets = []
    }

    func showCurrentPicture() async throws {
        showTestPicture()
        for _ in 0..<100 where !(hasVideoFrame && freshness.isProven) { try await Task.sleep(for: .milliseconds(10)) }
        precondition(hasVideoFrame && freshness.isProven, "no current picture")
        showTestPicture()
        checkFreshness(at: ProcessInfo.processInfo.systemUptime)
    }

    func waitForHold() async throws {
        for _ in 0..<100 where inputHold != .waiting { expectInput(); try await Task.sleep(for: .milliseconds(50)) }
        precondition(inputHold == .waiting, "a dead picture did not stop input")
    }

    /// A stopped picture and an unconfirmed Mac each hold input on their own.
    /// A button that was down is let go of as soon as the Mac may be told.
    func exerciseBothGates() async throws {
        persistsStreamSettings = false
        let ours = String(repeating: "a", count: 64)
        // The order of "button" and "pressed" is not part of the wire format.
        struct Button: Decodable { let button: Int; let pressed: Bool }
        func releases() -> Int {
            sentPackets.filter { packet in
                guard packet.first == Self.typeControl,
                      let body = try? JSONDecoder().decode([String: Button].self, from: packet.dropFirst()),
                      body.count == 1, let event = body["MouseButton"] else { return false }
                return event.button == 0 && !event.pressed
            }.count
        }
        requiresIdentity = { _ in true }
        connect(host: "127.0.0.1", port: 9000)
        try await present(ours)
        identify(.verified, for: ours)
        precondition(sendViewerInput(.mouseButton(button: 0, pressed: true)))

        // Picture first, then the certificate.
        try await waitForHold()
        fail(pixelConnection!, ConnectionFacts.stoppedResponding)
        retryNow()
        try await present(ours)
        try await Task.sleep(for: .milliseconds(120))
        precondition(identity.phase == .checking && inputHold != nil && !acceptsNewInput)
        precondition(pressEverything() == 0 && releases() == 0, "a release went to an unconfirmed Mac")
        identify(.verified, for: ours)
        precondition(videoReady && !acceptsNewInput, "the certificate ended the hold of the picture")
        precondition(releases() == 1, "the held button was not let go of: \(releases())")
        try await showCurrentPicture()
        resumeInput()
        try await showCurrentPicture()
        precondition(inputHold == nil && acceptsNewInput && gate.owed.isEmpty)

        // The other way round. A good picture must not open an unconfirmed Mac.
        sendViewerInput(.mouseMove(x: 1, y: 1, absolute: true))
        precondition(sendViewerInput(.mouseButton(button: 0, pressed: true)))
        fail(pixelConnection!, ConnectionFacts.stoppedResponding)
        retryNow()
        try await present(ours)
        try await Task.sleep(for: .milliseconds(120))
        precondition(pictureCurrent && inputHold == nil && !acceptsNewInput, "a current picture opened input")
        precondition(!gate.owed.isEmpty && pressEverything() == 0, "the owed release was forgotten")
        identify(.verified, for: ours)
        precondition(releases() == 1 && acceptsNewInput, "\(releases())")
        disconnect()
        print("Passed both gates together: each holds alone, and owed releases wait for the certificate")
    }

    /// The person moved the session to another device. Nothing new leaves this
    /// one, however good its picture is, and what it held is let go of.
    func exerciseMovedAway() async throws {
        persistsStreamSettings = false
        let ours = String(repeating: "a", count: 64)
        requiresIdentity = { _ in true }
        connect(host: "127.0.0.1", port: 9000)
        try await present(ours)
        identify(.verified, for: ours)
        precondition(sendViewerInput(.mouseButton(button: 0, pressed: true)))
        movedAway = true
        sentPackets = []
        precondition(!acceptsNewInput && !admitInput())
        for message in [ControlMessage.mouseMove(x: 9, y: 9, absolute: true), .mouseButton(button: 1, pressed: true),
                        .keyEvent(key: "a", modifiers: 0, pressed: true), .textInput(text: "secret"),
                        .clipboardSync(text: "secret"), .executePasteShortcut, .mouseScroll(dx: 1, dy: 1)] {
            precondition(!sendViewerInput(message), "\(message) left a device that handed over")
        }
        precondition(sentPackets.isEmpty)
        precondition(sendViewerInput(.mouseButton(button: 0, pressed: false)) && sentPackets.count >= 1, "a button stayed down")
        movedAway = false
        try await showCurrentPicture()
        precondition(acceptsNewInput && sendViewerInput(.textInput(text: "back")))
        disconnect()
        print("Passed moved away: new input stays here and the held button is released")
    }

    /// Returned to the foreground while still unverified, then verified. The
    /// picture has to count as current without a new connection.
    func exerciseReturnUnverified() async throws {
        persistsStreamSettings = false
        let ours = String(repeating: "a", count: 64)
        requiresIdentity = { _ in true }
        func pong() { rttMs = 20; awaitsReturnPong = false }
        for viewOnly in [false, true] {
            connect(host: "127.0.0.1", port: 9000)
            try await present(ours)
            if viewOnly {
                identify(.unreachable(.link), for: ours)
                viewWithoutVerifying()
            }
            precondition(!videoReady && pictureCurrent, "not the case under test")
            handleBackground()
            precondition(!pictureCurrent)
            handleForeground()
            pong()
            try await showCurrentPicture()
            precondition(!acceptsNewInput && pressEverything() == 0, "an unverified Mac got input")
            identify(.verified, for: ours)
            try await showCurrentPicture()
            precondition(videoReady && pictureCurrent && acceptsNewInput && admitInput(),
                         "input stayed off after the Mac was verified (view only: \(viewOnly))")
            disconnect()
        }
        // Without a picture there is nothing to check yet.
        connect(host: "127.0.0.1", port: 9000)
        handleState(.ready, on: pixelConnection!)
        handleBackground()
        handleForeground()
        precondition(!freshness.isChecking && !awaitsReturnPong)
        disconnect()
        print("Passed a return to the foreground before the Mac was verified")
    }

    /// A retry asks where to go. Only the answer is dialed, the new address
    /// starts closed, and whatever ends a retry also ends the question.
    func exerciseRoutes() async throws {
        persistsStreamSettings = false
        let first = NWEndpoint.hostPort(host: "127.0.0.1", port: 9000), second = NWEndpoint.hostPort(host: "127.0.0.2", port: 9000)
        let ours = String(repeating: "a", count: 64)
        var asked: [NWEndpoint] = [], attempts: [Int] = [], release: CheckedContinuation<Void, Never>?
        var answer: (NWEndpoint) -> NWEndpoint? = { _ in second }, holds = false
        requiresIdentity = { _ in true }
        routeForRetry = { endpoint, attempt in
            asked.append(endpoint)
            attempts.append(attempt)
            if holds { await withCheckedContinuation { release = $0 } }
            return answer(endpoint)
        }
        func settle(_ what: String, _ condition: () -> Bool) async throws {
            for _ in 0..<150 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
            precondition(condition(), what)
        }

        connect(host: "127.0.0.1", port: 9000)
        precondition(asked.isEmpty && pixelConnection?.endpoint == first, "the first dial asked")
        identify(.unreachable(.link), for: ours)
        try await present(ours)
        identify(.unreachable(.link), for: ours)
        viewWithoutVerifying()
        precondition(identity.viewOnly)

        // Lost, moved, and closed again: watching one address is no permission for the next.
        fail(pixelConnection!, ConnectionFacts.stoppedResponding)
        precondition(retryDate != nil && asked.isEmpty)
        try await settle("no move") { pixelConnection?.endpoint == second }
        precondition(asked == [first] && attempts == [1] && !identity.viewOnly && !videoReady && pressEverything() == 0)
        try await present(ours)
        precondition(identity.phase == .checking && !pictureReady && pressEverything() == 0, "the new address was open")
        identify(.verified, for: ours)
        precondition(videoReady && sentPackets.isEmpty, "input from the outage was kept")

        // 20 times another device answers: nothing is dialed, and it keeps asking.
        answer = { _ in nil }
        fail(pixelConnection!, ConnectionFacts.stoppedResponding)
        asked = []
        for round in 1...20 {
            retryNow()
            try await settle("round \(round)") { asked.count == round && retryDate != nil }
            precondition(pixelConnection == nil && canRetry && retryAttempt > round, "dialed a wrong Mac")
        }
        answer = { $0 }
        retryNow()
        try await settle("no ordinary retry") { pixelConnection?.endpoint == second }

        // A press during the outage and the question is gone, not kept for later.
        holds = true
        for (name, end) in [("disconnect", { self.disconnect() }), ("background", { self.handleBackground() })] {
            connect(host: "127.0.0.1", port: 9000)
            try await present(ours)
            identify(.verified, for: ours)
            answer = { _ in second }
            fail(pixelConnection!, ConnectionFacts.stoppedResponding)
            release = nil
            retryNow()
            try await settle("no question") { release != nil }
            sentPackets = []
            precondition(pressEverything() == 0)
            end()
            release?.resume()
            try await Task.sleep(for: .milliseconds(80))
            precondition(pixelConnection == nil && sentPackets.isEmpty, "\(name) did not end the move")
        }
        holds = false
        handleForeground()
        try await settle("no dial after returning") { pixelConnection?.endpoint == second }
        try await present(ours)
        identify(.verified, for: ours)
        precondition(gate.owed.isEmpty || !videoReady)

        // A frozen picture on a session that still counts as connected. The old
        // address is let go of first, and Retry now asks like every other retry.
        for wrongMac in [false, true] {
            disconnect()
            connect(host: "127.0.0.1", port: 9000)
            try await present(ours)
            identify(.verified, for: ours)
            try await waitForHold()
            precondition(state == .connected && canRetry)
            answer = { _ in wrongMac ? nil : second }
            (asked, attempts, holds, release) = ([], [], true, nil)
            retryNow()
            retryNow()
            precondition(pixelConnection == nil && state == .connecting && !canRetry, "dialed before asking")
            try await settle("Retry now did not ask") { release != nil }
            sentPackets = []
            precondition(asked == [first] && attempts == [1] && pressEverything() == 0 && inputHold == .waiting)
            holds = false
            release?.resume()
            if wrongMac {
                try await settle("no reason to show") { retryDate != nil }
                guard case .failed = state else { preconditionFailure("still says it is connecting") }
                precondition(pixelConnection == nil && canRetry && asked.count == 1, "dialed a wrong Mac")
            } else {
                try await settle("Retry now did not move") { pixelConnection?.endpoint == second }
                precondition(state == .connecting && asked.count == 1)
            }
        }
        answer = { $0 }
        retryNow()
        try await settle("no ordinary retry after a wrong Mac") { pixelConnection?.endpoint == first }

        // The person's own choice of address.
        move(to: first)
        precondition(pixelConnection?.endpoint == first && identity.phase == .unpaired && !videoReady && pressEverything() == 0)
        disconnect()
        move(to: second)
        precondition(pixelConnection == nil && state == .disconnected, "a closed session came back")
        print("Passed routes: one question per retry, new address closed, 20 wrong Macs undialed, cancelled moves")
    }

    /// Every way a person's input can leave this device.
    func pressEverything() -> Int {
        let input: [ControlMessage] = [
            .mouseMove(x: 1, y: 1, absolute: true), .mouseButton(button: 0, pressed: true),
            .mouseButton(button: 0, pressed: false), .mouseScroll(dx: 1, dy: 1),
            .keyEvent(key: "a", modifiers: 0, pressed: true), .keyEvent(key: "a", modifiers: 0, pressed: false),
            .textInput(text: "secret"), .clipboardSync(text: "secret"), .executePasteShortcut,
            .trackpadScroll(dx: 1, dy: 1, phase: .began, vx: 0, vy: 0),
            .trackpadScroll(dx: 0, dy: 0, phase: .ended, vx: 0, vy: 0),
            .trackpadGesture(kind: .magnify, phase: .began, delta: 1, velocity: 0),
            .trackpadGesture(kind: .magnify, phase: .ended, delta: 0, velocity: 0),
        ]
        let before = sentPackets.count
        for message in input { sendViewerInput(message); sendControl(message) }
        for phase: UInt8 in [1, 2, 3, 4] {
            sendStylusSample(StylusSampleData(strokeId: 1, seq: 1, phase: phase, x: 1, y: 1, pressure: 1,
                                              tiltX: 0, tiltY: 0, predicted: false, timestampUs: 1))
        }
        return sentPackets.count - before
    }

    func exerciseIdentityGate() async throws {
        persistsStreamSettings = false
        let ours = String(repeating: "a", count: 64), other = String(repeating: "b", count: 64)
        var asked: [String?] = [], copied: [String] = [], saved: [String] = [], transfers: [Bool] = []
        requiresIdentity = { asked.append($0); return true }
        onClipboardSync = { copied.append($0) }
        onTailscaleAddress = { saved.append($0) }
        let blob = ClipboardBlobData(kind: .file, uti: "public.data", filename: "a", data: Data([42]))
        let welcome = #"{"Welcome":{"host_tailscale_ip":"100.64.0.1"}}"#
        let clipboard = #"{"ClipboardSync":{"content":{"Text":"planted"}}}"#

        connect(host: "127.0.0.1", port: 9000)
        handleState(.ready, on: pixelConnection!)
        precondition(asked == ["127.0.0.1"], "the policy was not asked about the dialed address")
        precondition(state == .connected && identity.phase == .unreachable(.certificate), "no certificate, yet open")
        try await showCurrentPicture()
        sentPackets = []
        precondition(!videoReady && pressEverything() == 0 && canRetry)
        connect(host: "127.0.0.1", port: 9000)
        try await present(ours)
        precondition(identity.phase == .checking && !pictureReady && !videoReady)
        precondition(pressEverything() == 0, "input left before the Mac was verified")
        sendClipboardBlob(blob) { transfers.append($0) }
        precondition(transfers == [false] && attachment == nil)
        sendControl(.ping(nonce: 1))
        sendControl(.setActiveDisplay(displayId: 1))
        precondition(sentPackets.count == 2, "the picture cannot be set up while waiting")
        precondition(inject(welcome, on: pixelConnection!) && inject(clipboard, on: pixelConnection!))
        try await Task.sleep(for: .milliseconds(30))
        precondition(copied.isEmpty && saved.isEmpty, "an unverified Mac changed this device")

        identify(.verified, for: other)
        precondition(pressEverything() == 0, "opened for another certificate")
        identify(.unreachable(.link), for: ours)
        precondition(pressEverything() == 0 && !pictureReady)
        viewWithoutVerifying()
        precondition(pictureReady && !videoReady && pressEverything() == 0, "view only accepted input")
        sendClipboardBlob(blob) { transfers.append($0) }
        precondition(transfers == [false, false])

        // The same calls do reach the network once the Mac is verified.
        try await showCurrentPicture()
        sentPackets = []
        identify(.verified, for: ours)
        precondition(videoReady && saved == ["100.64.0.1"])
        precondition(pressEverything() == 26 + 5, "\(sentPackets.count)")
        precondition(inject(clipboard, on: pixelConnection!))
        try await Task.sleep(for: .milliseconds(30))
        precondition(copied == ["planted"])

        // A reconnect starts closed, whatever happened before.
        handleState(.failed(.posix(.ECONNRESET)), on: pixelConnection!)
        precondition(retryDate != nil && identity.phase == .unpaired)
        retryNow()
        precondition(state == .connecting)
        try await present(ours)
        precondition(identity.phase == .checking && pressEverything() == 0)

        // Another Mac: closed for good, until the person asks again.
        identify(.mismatch, for: ours)
        precondition(pixelConnection == nil && retryDate == nil && retryAttempt == 0 && canRetry)
        guard case .failed = state, identity.phase == .mismatch else { preconditionFailure("mismatch stayed connected") }
        handleBackground()
        handleForeground()
        try await Task.sleep(for: .milliseconds(1200))
        precondition(pixelConnection == nil && retryDate == nil, "retried a wrong Mac on its own")
        retryNow()
        try await present(other)

        // A dying connection to a Mac that just restarted is an outage, not an impostor.
        lastReceiveTime = ProcessInfo.processInfo.systemUptime - 4
        identify(.mismatch, for: other)
        precondition(retryDate != nil && identity.phase != .mismatch)
        disconnect()

        requiresIdentity = { _ in false }
        connect(host: "127.0.0.1", port: 9000)
        try await present(ours)
        precondition(identity.phase == .unpaired && videoReady && pressEverything() == 26 + 5)
        disconnect()
        print("Passed identity gate: input, clipboard, stylus, attachments, view only, reconnect and mismatch")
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

        // Retry now on the monitor's card. Its address counts only while the
        // iPad's own connection still hears from the Mac there.
        lastReceiveTime = ProcessInfo.processInfo.systemUptime - 1
        monitor.retryNow()
        try await Task.sleep(for: .milliseconds(300))
        precondition(monitor.pixelConnection == nil && monitor.state == .connecting, "The monitor dialed an address nobody answers at")
        lastReceiveTime = ProcessInfo.processInfo.systemUptime + 1
        try await wait("The monitor did not dial the same Mac") { monitor.pixelConnection != nil }
        ready(monitor)
        precondition(monitor.inputHold == .waiting)

        fail(pixelConnection!, ConnectionFacts.stoppedResponding)
        try await wait("The monitor did not stand down") { monitor.state == .disconnected }
        precondition(monitor.inputHold == .waiting, "The outage ended the monitor's hold")
        precondition(!controller.cursorOnMonitor && controller.inputSession(primary: self) === self,
                     "Input stayed on the monitor's lost connection")
        retryNow()
        ready(self)
        try await wait("The monitor did not dial again") { monitor.state == .connecting }
        ready(monitor)
        monitor.showTestPicture()
        try await wait("The monitor did not offer Resume") { monitor.inputHold == .ready }
        precondition(!monitor.acceptsNewInput, "Input came back on the monitor without Resume")
        precondition(controller.inputSession(primary: self) === self, "Reconnecting moved input to the monitor")

        // The person closes the viewer. The next Mac starts without a hold.
        controller.detachPrimary(self)
        precondition(monitor.inputHold == nil && !monitor.keepsHold && monitor.state == .disconnected)

        // The input view can vanish with the cursor on the monitor, and nobody
        // is left to say that it came back.
        func leaveCursorOnMonitor() {
            controller.setCursorOnMonitor(true)
            controller.monitorCursor = CGPoint(x: 9, y: 9)
            precondition(controller.inputSession(primary: self) === monitor)
        }
        func isHome() -> Bool {
            !controller.cursorOnMonitor && controller.monitorCursor == nil && controller.inputSession(primary: self) === self
        }
        func attach() async throws {
            controller.attachPrimary(self, hostName: "Mac", endpoint: lastEndpoint!, penPort: 9001)
            try await wait("The monitor did not dial for a new viewer") { monitor.state == .connecting }
            ready(monitor)
            try await wait("The monitor did not stream") { controller.status == .streaming }
        }
        try await attach()
        leaveCursorOnMonitor()
        // The next viewer attaches before the last one has gone.
        controller.attachPrimary(self, hostName: "Mac", endpoint: lastEndpoint!, penPort: 9001)
        precondition(isHome(), "A new viewer inherited a cursor on the monitor")
        leaveCursorOnMonitor()
        controller.detachPrimary(self)
        precondition(isHome(), "Closing the viewer left input on the monitor")

        try await attach()
        leaveCursorOnMonitor()
        monitor.state = .failed("viewer limit reached")
        try await wait("The refused monitor was not parked") { controller.status == .viewerLimit }
        precondition(isHome(), "A refused monitor kept input")
        controller.detachPrimary(self)

        // In Trackpad mode the pad owns the monitor's cursor. The view it
        // replaced goes away later and must not hide it.
        try await attach()
        controller.setCursorOnMonitor(true)
        monitor.rttMs = 5
        try await wait("The monitor did not prove live") { controller.hasBeenLive }
        controller.iPadMode = .trackpad
        controller.monitorCursor = CGPoint(x: 9, y: 9)
        controller.setCursorOnMonitor(false)
        precondition(controller.monitorCursor != nil && controller.inputSession(primary: self) === monitor)
        controller.iPadMode = .secondScreen
        precondition(controller.inputSession(primary: self) === self, "Second screen started on the monitor")
        controller.detachPrimary(self)
        controller.monitorSceneDidDisconnect()
        disconnect()
        print("Passed a monitor's hold that outlives an outage and ends when the person closes")
    }

    /// The monitor's session lives as long as the app. A viewer that handed over
    /// or was blocked by its Mac must not leave that behind for the next one.
    func exerciseMonitorFollowsViewer() async throws {
        persistsStreamSettings = false
        let controller = ExternalDisplayController.shared, monitor = controller.monitorSession
        func wait(_ what: String, _ condition: () -> Bool) async throws {
            for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
            precondition(condition(), what)
        }
        func open(_ viewer: StreamSession) async throws {
            viewer.persistsStreamSettings = false
            viewer.connect(host: "127.0.0.1", port: 9000)
            controller.attachPrimary(viewer, hostName: "Mac", endpoint: viewer.lastEndpoint!, penPort: 9001)
            viewer.handleState(.ready, on: viewer.pixelConnection!)
            try await wait("The monitor did not dial") { monitor.state == .connecting }
            monitor.handleState(.ready, on: monitor.pixelConnection!)
            monitor.rttMs = 1 // Traffic, so the monitor counts as live.
            try await wait("The iPad is not the trackpad") { controller.inputTargetsMonitor }
            // What the viewer does once the monitor takes over.
            viewer.isDecodePaused = true
        }
        controller.iPadMode = .trackpad
        controller.monitorSceneDidConnect(foreground: true)
        try await open(self)
        precondition(!controller.showsCurrentPicture(primary: self), "no picture anywhere yet")
        try await monitor.showCurrentPicture()
        precondition(!pictureCurrent && controller.showsCurrentPicture(primary: self),
                     "A trackpad iPad can never take the companion")
        try await wait("The monitor takes no input") { monitor.acceptsNewInput }

        movedAway = true
        precondition(!monitor.acceptsNewInput && !controller.inputSession(primary: self).admitInput(), "moved away")
        movedAway = false
        precondition(monitor.acceptsNewInput)
        hostBlocksInput = true
        precondition(!monitor.acceptsNewInput, "view only")
        movedAway = true

        // The person closes this viewer and opens another one.
        controller.detachPrimary(self)
        disconnect()
        let next = StreamSession()
        try await open(next)
        try await monitor.showCurrentPicture()
        precondition(!monitor.movedAway && !monitor.hostBlocksInput, "The last viewer's reasons outlived it")
        try await wait("The monitor stayed closed for the next viewer") { monitor.acceptsNewInput }
        controller.detachPrimary(next)
        controller.monitorSceneDidDisconnect()
        next.disconnect()
        print("Passed the monitor following its viewer: moved away, View only, and nothing left for the next one")
    }

    /// A new temporary display restarts the Mac's engine. The viewer asked for
    /// it, so it dials the new one early and needs no Resume.
    func exerciseExpectedRestart() async throws {
        persistsStreamSettings = false
        func wait(_ what: String, _ condition: () -> Bool) async throws {
            for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(30)) }
            precondition(condition(), what)
        }
        func open() async throws {
            handleState(.ready, on: pixelConnection!)
            showTestPicture()
            try await wait("A presented picture did not open input") { acceptsNewInput }
        }
        // Start when I connect asks before the first picture, or even earlier.
        connect(host: "127.0.0.1", port: 9000)
        expectRestart(within: 8)
        let early = pixelConnection!
        handleState(.ready, on: early)
        showTestPicture()
        try await Task.sleep(for: .milliseconds(200))
        precondition(hasVideoFrame && !acceptsNewInput && inputHold == nil, "The old engine's picture opened input")
        try await wait("The new engine was not dialed") { pixelConnection !== early && pixelConnection != nil }
        try await open()

        // The Mac refused. The old picture has to prove itself again.
        precondition(sendViewerInput(.mouseButton(button: 0, pressed: true)))
        sentControls = []
        expectRestart(within: 8)
        precondition(!acceptsNewInput && inputHold == nil && !acceptsViewerInput(.textInput(text: "test")))
        precondition(sentControls.contains { if case .mouseButton(0, false) = $0 { true } else { false } },
                     "A held button was not released before the restart")
        cancelExpectedRestart()
        precondition(restartDeadline == nil && !acceptsNewInput && state == .connected)
        showTestPicture()
        try await wait("A refused resize kept input closed") { acceptsNewInput }

        // An engine that answers wasn't restarted, so nothing is dialed again.
        let original = pixelConnection!
        expectRestart(within: 8)
        for nonce in 1...8 {
            precondition(inject(#"{"Pong":{"nonce":\#(nonce)}}"#, on: original))
            try await Task.sleep(for: .milliseconds(300))
        }
        precondition(pixelConnection === original && state == .connected && inputHold == nil && !acceptsNewInput)

        // Silence is the restart.
        let silent = ProcessInfo.processInfo.systemUptime
        try await wait("The new engine was not dialed") { pixelConnection !== original }
        precondition(ProcessInfo.processInfo.systemUptime - silent < 2.5, "Waited for the whole liveness limit")
        try await wait("The new engine was not dialed") { pixelConnection != nil }
        precondition(inputHold == nil && !acceptsNewInput && restartDeadline == nil)
        try await open()
        precondition(inputHold == nil, "A restart this viewer asked for needed Resume")

        // Nothing restarted in time, so the picture has to prove itself again.
        let kept = pixelConnection!
        expectRestart(within: 8)
        expectRestart(within: 0.3)
        for nonce in 1...4 {
            precondition(inject(#"{"Pong":{"nonce":\#(nonce)}}"#, on: kept))
            try await Task.sleep(for: .milliseconds(150))
        }
        precondition(restartDeadline == nil && pixelConnection === kept)
        showTestPicture()
        try await wait("A display that was already there kept input closed") { acceptsNewInput }

        // It never ends a hold that is already on screen.
        try await wait("A dead picture did not stop input") { freshness.input(at: ProcessInfo.processInfo.systemUptime); return inputHold == .waiting }
        expectRestart(within: 8)
        precondition(restartDeadline == nil && inputHold == .waiting)
        disconnect()
        print("Passed a restart this viewer asked for")
    }

    func showTestPicture() {
        let captureUs = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000)
        pipeline.withLockUnchecked { $0.decoder.onDecodedFrame! }(Self.testBuffer(), captureUs)
        picturePresented(captureUs: captureUs, at: ProcessInfo.processInfo.systemUptime)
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
        try await showCurrentPicture()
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
        // Reading fails before the connection itself says so.
        _ = handleReceive(nil, complete: false, error: .posix(.ECONNABORTED), on: ready())
        try await Task.sleep(for: .milliseconds(60))
        expect(.posix(ECONNABORTED), .connection)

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
        let moving = makeTransfer()
        movedAway = true
        finishAttachment(moving, success: true)
        precondition(result.count == 7 && result.last == false && attachment == nil)
        movedAway = false
        let viewing = makeTransfer()
        hostBlocksInput = true
        finishAttachment(viewing, success: true)
        precondition(result.count == 8 && result.last == false && attachment == nil)
        hostBlocksInput = false
        print("Passed attachment cancellation, timeout, stale completions, background, move, view only and teardown")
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

    /// Whatever the session announces redraws the whole stream, and that
    /// rebuilds a menu open over it. The frame rate and round trip must not.
    func exerciseQuietMeter() {
        var announced = 0, read = 0
        let sinks = [objectWillChange.sink { announced += 1 }, meter.objectWillChange.sink { read += 1 }]
        defer { withExtendedLifetime(sinks) {} }
        stats.currentFps = 30
        stats.bytesReceived += 1_000
        rttMs = 12
        precondition(announced == 0 && read == 3 && meter.stats.currentFps == 30 && rttMs == 12)
        canvasSize = CGSize(width: 1, height: 1)
        precondition(announced == 1)
        print("Passed: frame rate and round trip reach only what shows them")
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
        try await checkPenIsInput()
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

    /// A pending workspace start ends on the first input, so a stroke has to be
    /// reported on the pen connection as well as on the mouse fallback.
    func checkPenIsInput() async throws {
        func sample(_ phase: UInt8, predicted: Bool = false) -> StylusSampleData {
            StylusSampleData(strokeId: 1, seq: 0, phase: phase, x: 8, y: 6, pressure: 0.5, tiltX: 0, tiltY: 0,
                             predicted: predicted, timestampUs: 0)
        }
        let connection = (penConnection, penReady)
        defer { (penConnection, penReady) = connection; onViewerInput = nil }
        onDecodedFrame = nil // The caller's insists on the receive queue.
        for ready in [false, true] {
            try await showCurrentPicture()
            penConnection = NWConnection(host: "127.0.0.1", port: 1, using: .udp)
            penReady = ready
            var work = 0
            onViewerInput = { if $0.isWork { work += 1 } }
            for (phase, expected) in [(1, 1), (2, 2), (3, 2), (4, 2)] {
                sendStylusSample(sample(UInt8(phase)))
                precondition(work == expected, "Pen phase \(phase), pen connection \(ready): \(work)")
            }
            sendStylusSample(sample(2, predicted: true))
            precondition(work == 2, "A predicted sample is not input")
            isDecodePaused = true
            sendStylusSample(sample(1))
            precondition(work == 2, "A stroke that is not sent is not input")
            isDecodePaused = false
        }
        print("Passed pen strokes reported as input on both paths")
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

// RoomHoldModel is iPad code. Nothing here holds a room picture.
enum UIApplication {
    static let didReceiveMemoryWarningNotification = Notification.Name("SyntheticMemoryWarning")
}

enum UIAccessibility {
    enum Notification { case announcement }
    static var announcements: [String] = []
    static func post(notification: Notification, argument: String) { announcements.append(argument) }
}
