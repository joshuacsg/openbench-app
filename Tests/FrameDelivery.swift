
// Run via Scripts/test-frame-delivery.sh, appended to a temporary StreamSession.
import VideoToolbox
import UniformTypeIdentifiers

// Stand in for UIKit only at the final CGImage -> JPEG boundary.
public struct UIImage {
    let cgImage: CGImage

    func jpegData(compressionQuality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality: compressionQuality]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

private func check(_ status: OSStatus, line: UInt = #line) {
    precondition(status == noErr, "VideoToolbox/CoreMedia error \(status) at line \(line)")
}

private extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}

private struct Picture {
    let bytes: Data
    let keyframe: Bool
}

private func picture(_ sample: CMSampleBuffer) -> Picture {
    guard let format = sample.formatDescription,
          let block = sample.dataBuffer else { fatalError("Missing HEVC sample") }
    // VideoToolbox returns length-prefixed NALs. The host sends Annex B.
    var annex = Data()
    var count = 0
    var lengthSize: Int32 = 0
    check(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0,
        parameterSetPointerOut: nil, parameterSetSizeOut: nil,
        parameterSetCountOut: &count, nalUnitHeaderLengthOut: &lengthSize))
    precondition(lengthSize == 4 && count >= 3)
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
    let flags = (attachments as? [[CFString: Any]])?.first
    let keyframe = flags?[kCMSampleAttachmentKey_NotSync] as? Bool != true
    for index in 0..<(keyframe ? count : 0) {
        var ptr: UnsafePointer<UInt8>?
        var size = 0
        check(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index,
            parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil))
        annex.appendBE(UInt32(1))
        annex.append(ptr!, count: size)
    }
    let bytes = try! block.dataBytes()
    var offset = 0
    while offset < bytes.count {
        let length = bytes.withUnsafeBytes {
            Int($0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian)
        }
        offset += 4
        annex.appendBE(UInt32(1))
        annex.append(bytes[offset..<(offset + length)])
        offset += length
    }
    return Picture(bytes: annex, keyframe: keyframe)
}

private func pixels(_ bgra: UInt32) -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    check(CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA,
                              [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer))
    let pixels = buffer!
    check(CVPixelBufferLockBaseAddress(pixels, []))
    let base = CVPixelBufferGetBaseAddress(pixels)!
    for y in 0..<360 {
        let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(pixels))
        row.initializeMemory(as: UInt32.self, repeating: bgra, count: 640)
    }
    check(CVPixelBufferUnlockBaseAddress(pixels, []))
    return pixels
}

// Keep the reference chain when VT encodes the second color as a delta.
private func encodePair() -> (Picture, Picture) {
    var encoder: VTCompressionSession?
    check(VTCompressionSessionCreate(allocator: nil, width: 640, height: 360,
        codecType: kCMVideoCodecType_HEVC, encoderSpecification: nil,
        imageBufferAttributes: nil, compressedDataAllocator: nil,
        outputCallback: nil, refcon: nil, compressionSessionOut: &encoder))
    let session = encoder!
    defer { VTCompressionSessionInvalidate(session) }
    check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering,
                               value: kCFBooleanFalse))
    let result = OSAllocatedUnfairLock(initialState: [Picture]())
    for (index, color) in [UInt32(0xffff0000), 0xff0000ff].enumerated() {
        check(VTCompressionSessionEncodeFrame(session, imageBuffer: pixels(color),
            presentationTimeStamp: CMTime(value: Int64(index), timescale: 30),
            duration: CMTime(value: 1, timescale: 30), frameProperties: nil,
            infoFlagsOut: nil) { status, _, sample in
                check(status)
                guard let sample else { fatalError("Encoder dropped synthetic frame") }
                let frame = picture(sample)
                result.withLock { $0.append(frame) }
            })
    }
    check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid))
    let frames = result.withLock { $0 }
    precondition(frames.count == 2 && frames[0].keyframe, "Expected two frames starting with a keyframe")
    print("Encoded HEVC keyframe followed by a \(frames[1].keyframe ? "keyframe" : "delta frame")")
    return (frames[0], frames[1])
}

@main
private enum FrameDelivery {
    @MainActor static func main() async throws {
        DispatchQueue.global().asyncAfter(deadline: .now() + 90) {
            fatalError("Frame delivery stalled")
        }
        let (red, blue) = encodePair()
        try await StreamSession().exercise(red: red, blue: blue)
        try await StreamSession().exerciseFreeze(red)
        try await StreamSession().exerciseEveryPath(red)
        try await StreamSession().exerciseBlackout(red)
        try await StreamSession().exerciseUncovering(red)
        for sendsClock in [true, false] { try await StreamSession().exerciseReturn(red, sendsClock: sendsClock) }
        print("Frame delivery and Watch snapshot checks passed")
        try await StreamSession().exerciseCurrentPicture(red: red, blue: blue)
    }
}

private func expectColor(_ image: CGImage, blue: Bool) {
    precondition(image.width == 320 && image.height == 180, "Unexpected thumbnail size")
    let pixel = NSBitmapImageRep(cgImage: image).colorAt(x: 160, y: 90)!.usingColorSpace(.sRGB)!
    let difference = pixel.blueComponent - pixel.redComponent
    precondition(blue ? difference > 0.6 : difference < -0.6, "Wrong or stale thumbnail: \(pixel)")
}

private extension StreamSession {
    // Three wire fragments, last first, with a duplicate before completion.
    func deliver(_ picture: Picture, id: UInt16, captureUs: UInt64? = nil) async {
        let frame = picture.bytes
        let conn = pixelConnection!
        let timestamp = captureUs ?? UInt64(id) * 33_333 + 0x1_0000_0000
        await withCheckedContinuation { done in
            receiveQueue.async { [self] in
                for index in [2, 0, 0, 1] {
                    let payload = frame[(frame.count * index / 3)..<(frame.count * (index + 1) / 3)]
                    var packet = Data([1])
                    packet.appendBE(id)
                    packet.appendBE(UInt16(index))
                    packet.appendBE(timestamp)
                    packet.appendBE(UInt16((index == 2 ? 0x10 : 0) | (picture.keyframe ? 1 : 0)))
                    packet.appendBE(UInt32(payload.count))
                    packet.append(payload)
                    precondition(handleReceive(packet, complete: true, error: nil, on: conn))
                }
                done.resume()
            }
        }
    }

    var pendingID: UUID? { output.withLock { $0.snapshot?.id } }

    // Synchronize with actual registration, not a guessed scheduler delay.
    func request(limit: Int = WatchLookReply.maxBytes) async throws -> Task<Data?, Never> {
        let previous = pendingID
        let task = Task { await nextFrameJPEG(maxBytes: limit) }
        try await waitFor("snapshot registration") { pendingID != nil && pendingID != previous }
        return task
    }

    func waitFor(_ event: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            precondition(ContinuousClock.now < deadline, "Timed out waiting for \(event)")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func exercise(red: Picture, blue: Picture) async throws {
        // Identity for the real receive/output guards. Never start the connection.
        let conn = NWConnection(host: "127.0.0.1", port: 9000, using: .udp)
        pixelConnection = conn
        state = .connected
        installDecoderOutput(for: conn)
        pipeline.withLock { $0.start(conn, owner: self) }

        let timestamps = OSAllocatedUnfairLock(initialState: [UInt64]())
        onDecodedFrame = { buffer, timestamp in
            precondition(CVPixelBufferGetWidth(buffer) == 640 && CVPixelBufferGetHeight(buffer) == 360)
            timestamps.withLock { $0.append(timestamp) }
        }
        thumbnailEnabled = true
        await deliver(red, id: 1)
        try await waitFor("initial decode and minimap") {
            thumbnail != nil && canvasSize == CGSize(width: 640, height: 360)
                && timestamps.withLock { $0.count == 1 }
        }
        thumbnailEnabled = false
        expectColor(thumbnail!.cgImage, blue: false)
        precondition(videoReady)
        // Decoded is not enough. The person has to have seen it.
        checkFreshness(at: ProcessInfo.processInfo.systemUptime)
        precondition(!acceptsViewerInput(.keyEvent(key: "Shift", modifiers: 0, pressed: true)))
        picturePresented(captureUs: 12, at: ProcessInfo.processInfo.systemUptime)
        checkFreshness(at: ProcessInfo.processInfo.systemUptime)
        precondition(!acceptsNewInput, "A frame this session never decoded opened the gate")
        picturePresented(captureUs: 33_333 + 0x1_0000_0000, at: ProcessInfo.processInfo.systemUptime)
        checkFreshness(at: ProcessInfo.processInfo.systemUptime)
        precondition(acceptsViewerInput(.keyEvent(key: "Shift", modifiers: 0, pressed: false)))
        precondition(acceptsViewerInput(.keyEvent(key: "Shift", modifiers: 0, pressed: true)))

        let cancelled = try await request()
        let start = ContinuousClock.now
        cancelled.cancel()
        let cancelledData = await cancelled.value
        precondition(cancelledData == nil && pendingID == nil && ContinuousClock.now - start < .seconds(1),
                     "Cancellation should release the request before the two-second timeout")

        let old = try await request()
        let fresh = try await request()
        let oldData = await old.value
        precondition(oldData == nil && pendingID != nil, "Superseded request disturbed its replacement")
        await deliver(blue, id: 2)
        guard let jpeg = await fresh.value, let image = WatchLookReply.image(from: jpeg) else {
            fatalError("Missing or invalid Watch JPEG")
        }
        expectColor(image, blue: true)
        precondition(!thumbnailEnabled && pendingID == nil)
        expectColor(thumbnail!.cgImage, blue: false)
        print("Fresh Watch JPEG accepted (\(jpeg.count) bytes), cached minimap unchanged")

        let tiny = try await request(limit: 1)
        let budgetStart = ContinuousClock.now
        await deliver(red, id: 3)
        let oversized = await tiny.value
        precondition(oversized == nil && pendingID == nil && ContinuousClock.now - budgetStart < .seconds(1),
                     "Oversized JPEG must be rejected without waiting for timeout")

        let beforePause = try await request()
        isDecodePaused = true
        precondition(!videoReady && thumbnail == nil)
        precondition(!acceptsViewerInput(.keyEvent(key: "Shift", modifiers: 0, pressed: true)))
        let pauseStart = ContinuousClock.now
        let duringPause = await beforePause.value
        precondition(duringPause == nil && pendingID == nil && ContinuousClock.now - pauseStart < .seconds(1),
                     "A pending request survived a pause")
        let paused = await nextFrameJPEG(maxBytes: WatchLookReply.maxBytes)
        precondition(paused == nil && pendingID == nil && ContinuousClock.now - pauseStart < .seconds(1),
                     "Paused stream should reject the request immediately")
        await deliver(blue, id: 4)
        isDecodePaused = false
        let beforeReset = try await request()
        let resetStart = ContinuousClock.now
        resetDecodePipeline()
        let abandoned = await beforeReset.value
        precondition(abandoned == nil && pendingID == nil && ContinuousClock.now - resetStart < .seconds(1),
                     "A pending request survived a display change")
        let resumed = try await request()
        await deliver(red, id: 5)
        guard let data = await resumed.value, let recovered = WatchLookReply.image(from: data) else {
            fatalError("No Watch snapshot after reset")
        }
        expectColor(recovered, blue: false)
        try await waitFor("new picture ready") { videoReady }
        try await waitFor("renderer callbacks") { timestamps.withLock { $0.count >= 4 } }
        resetDecodePipeline() // Drain asynchronous decoder output before checking exact delivery.
        let actual = timestamps.withLock { $0 }
        let expected = [1, 2, 3, 5].map { UInt64($0) * 33_333 + 0x1_0000_0000 }
        precondition(actual == expected, "Wrong renderer timestamps: \(actual)")

        let quiet = try await request()
        let idleStart = ContinuousClock.now
        let idle = await quiet.value
        precondition(idle == nil && pendingID == nil && ContinuousClock.now - idleStart < WatchLookReply.lifetime,
                     "Idle stream must release the request within the Watch reply lifetime")

        let pending = try await request()
        let stop = ContinuousClock.now
        disconnect()
        precondition(!videoReady && !canRetry)
        let disconnected = await pending.value
        let elapsed = ContinuousClock.now - stop
        precondition(disconnected == nil && pendingID == nil && elapsed < .seconds(1),
                     "Disconnected session relied on the two-second image timeout")
        print("Pending request returned nil after disconnect in \(elapsed)")
    }
    var pendingPicture: UUID? { output.withLock { $0.picture?.id } }

    func requestPicture() async throws -> Task<CGImage?, Never> {
        let previous = pendingPicture
        let task = Task { await currentPicture() }
        try await waitFor("picture registration") { pendingPicture != nil && pendingPicture != previous }
        return task
    }

    func exerciseCurrentPicture(red: Picture, blue: Picture) async throws {
        // A real loopback socket, to count what the Mac would be asked for.
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let listener = try NWListener(using: .udp, on: .any)
        listener.newConnectionHandler = { peer in
            @Sendable func next() {
                peer.receiveMessage { data, _, _, error in
                    if let data, data.first == 2, data.dropFirst() == ControlMessage.requestKeyframe.toJSON()! {
                        requests.withLock { $0 += 1 }
                    }
                    if error == nil { next() }
                }
            }
            peer.start(queue: .global())
            next()
        }
        listener.start(queue: .global())
        defer { listener.cancel() }
        try await waitFor("listener") { listener.port != nil && listener.port != .any }
        let conn = NWConnection(host: "127.0.0.1", port: listener.port!, using: .udp)
        conn.start(queue: .global())
        try await waitFor("loopback") { conn.state == .ready }
        pixelConnection = conn
        state = .connected
        installDecoderOutput(for: conn)
        pipeline.withLock { $0.start(conn, owner: self) }
        func expectNone(_ reason: String, _ task: Task<CGImage?, Never>, within limit: Duration = .seconds(1)) async {
            let start = ContinuousClock.now
            let image = await task.value
            precondition(image == nil && pendingPicture == nil && ContinuousClock.now - start < limit, reason)
        }

        await expectNone("Connected without a picture yet", Task { await currentPicture() })
        thumbnailEnabled = true
        await deliver(red, id: 1)
        try await waitFor("first picture") { videoReady && thumbnail != nil }
        thumbnailEnabled = false
        try await Task.sleep(for: .milliseconds(100))
        precondition(requests.withLock { $0 } == 0, "Refused calls must not disturb the stream")

        let task = try await requestPicture()
        try await waitFor("keyframe request") { requests.withLock { $0 } == 1 }
        await deliver(blue, id: 2)
        guard let image = await task.value else { fatalError("No current picture") }
        precondition(image.width == 640 && image.height == 360, "Not the full stream size")
        let pixel = NSBitmapImageRep(cgImage: image).colorAt(x: 320, y: 180)!.usingColorSpace(.sRGB)!
        precondition(pixel.blueComponent - pixel.redComponent > 0.6, "Old picture returned: \(pixel)")
        expectColor(thumbnail!.cgImage, blue: false) // the cached one is still red
        try await Task.sleep(for: .milliseconds(100))
        precondition(requests.withLock { $0 } == 1, "One picture must cost one request")

        await expectNone("No video must end in two seconds", try await requestPicture(), within: .milliseconds(2_600))
        let first = try await requestPicture(), second = try await requestPicture()
        let replaced = await first.value
        precondition(replaced == nil && pendingPicture != nil)
        resetDecodePipeline()
        await expectNone("A display change must end the request", second)
        await expectNone("No picture of the new display yet", Task { await currentPicture() })
        await deliver(red, id: 3)
        try await waitFor("picture after reset") { videoReady }
        isDecodePaused = true
        await expectNone("Paused video", Task { await currentPicture() })
        isDecodePaused = false
        await deliver(red, id: 4)
        try await waitFor("picture after pause") { videoReady }
        // A Mac that has not confirmed its certificate gives nothing to keep,
        // not even when the person chose to watch it anyway.
        let asked = requests.withLock { $0 }
        identity.connect(required: true, fingerprint: "synthetic")
        await expectNone("Unconfirmed Mac", Task { await currentPicture() })
        identity.apply(.unreachable(.link), for: "synthetic")
        viewWithoutVerifying()
        precondition(pictureReady && !videoReady, "Not a view-only session")
        await expectNone("Only watching", Task { await currentPicture() })
        identity.apply(.verified, for: "synthetic")
        try await Task.sleep(for: .milliseconds(100))
        precondition(videoReady && requests.withLock { $0 } == asked, "A refused picture reached the Mac")
        let last = try await requestPicture()
        disconnect()
        await expectNone("Disconnected", last)
        print("currentPicture: one keyframe request, full-size new frame, nil when stale, switching, paused, unconfirmed or gone")
    }
}

/// The Mac's end of a loopback datagram flow. It keeps answering pings and
/// requests while its video can be stopped, like an engine with a dead video path.
private final class FakeMac: @unchecked Sendable {
    private let queue = DispatchQueue(label: "fake-mac")
    private let listener: NWListener
    private var peer: NWConnection?
    private var received: [String] = []
    var onRequest: (@Sendable () -> Void)?
    private var losesEverything = false
    /// Lose every datagram in this direction too.
    var deaf: Bool {
        get { queue.sync { losesEverything } }
        set { queue.sync { losesEverything = newValue } }
    }
    var port: NWEndpoint.Port { listener.port! }

    init() async throws {
        listener = try NWListener(using: .udp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.peer = connection
            connection.start(queue: self.queue)
            self.read(connection)
        }
        await withCheckedContinuation { done in
            listener.stateUpdateHandler = { if case .ready = $0 { done.resume() } }
            listener.start(queue: queue)
        }
        listener.stateUpdateHandler = nil
    }

    private func read(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil else { return }
            if let data, data.first == 2, !self.losesEverything {
                let text = String(decoding: data.dropFirst(), as: UTF8.self)
                self.received.append(text)
                if text.contains("RequestKeyframe") { self.onRequest?() }
            }
            self.read(connection)
        }
    }

    /// Everything that would act on the Mac, in order.
    var input: [String] {
        queue.sync {
            received.filter { text in
                !["RequestKeyframe", "QualityFeedback", "Ping"].contains { text.contains($0) }
            }
        }
    }
    /// The same without releases, which may repeat.
    var actions: [String] {
        input.filter { !$0.contains(#""pressed":false"#) && !$0.contains("Cancelled") }
    }
    func stop() { listener.cancel(); peer?.cancel() }
}

/// A live session against the fake Mac.
@MainActor
private final class Rig {
    struct Video { var alive = true, shown = true, next: UInt16 = 1 }
    let mac: FakeMac
    let session: StreamSession
    let manager = InputManager()
    let video = OSAllocatedUnfairLock(initialState: Video())
    /// Pongs and other control traffic from the Mac.
    var control = true
    static let gap = 5_000_000_000 as UInt64
    private var pongs: Task<Void, Never>?

    init(_ session: StreamSession, _ still: Picture, sendsClock: Bool = true) async throws {
        self.session = session
        mac = try await FakeMac()
        let video = video
        session.start(against: mac)
        session.onDecodedFrame = { [weak session] _, captureUs in
            guard video.withLock({ $0.shown }) else { return }
            session?.picturePresented(captureUs: captureUs, at: ProcessInfo.processInfo.systemUptime)
        }
        mac.onRequest = { [weak session] in
            guard let id = video.withLock({ state -> UInt16? in
                guard state.alive else { return nil }
                defer { state.next += 1 }
                return state.next
            }) else { return }
            let now = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000) + Self.gap
            Task { await session?.deliver(still, id: id, captureUs: now) }
        }
        pongs = Task { [weak self] in
            while !Task.isCancelled {
                if let self, self.control { self.session.answerPing(gap: sendsClock ? Self.gap : nil) }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        manager.sendControl = { [weak session] in session?.sendViewerInput($0) }
        manager.sendStylus = { [weak session] in session?.sendStylusSample($0) }
        mac.onRequest?()
        try await session.waitFor("first picture") { session.acceptsNewInput }
    }

    func stop() {
        pongs?.cancel()
        session.disconnect()
        mac.stop()
    }
}

private extension StreamSession {
    var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Real datagrams, decoder and timers. Only the drawable is simulated.
    func exerciseFreeze(_ still: Picture) async throws {
        persistsStreamSettings = false
        let mac = try await FakeMac()
        let conn = NWConnection(host: "127.0.0.1", port: mac.port, using: .udp)
        pixelConnection = conn
        lastEndpoint = .hostPort(host: "127.0.0.1", port: mac.port)
        conn.start(queue: receiveQueue)
        state = .connected
        startReceivePipeline(on: conn)
        startPingLoop(on: conn)
        startFreshnessChecks(on: conn)
        defer { disconnect(); mac.stop() }

        let gap = 5_000_000_000 as UInt64
        let video = OSAllocatedUnfairLock(initialState: (alive: true, next: UInt16(1)))
        let glass = OSAllocatedUnfairLock(initialState: true)
        onDecodedFrame = { [weak self] _, captureUs in
            guard glass.withLock({ $0 }) else { return }
            self?.picturePresented(captureUs: captureUs, at: ProcessInfo.processInfo.systemUptime)
        }
        @Sendable func frame() {
            guard let id = video.withLock({ state -> UInt16? in
                guard state.alive else { return nil }
                defer { state.next += 1 }
                return state.next
            }) else { return }
            let now = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000) + gap
            Task { await self.deliver(still, id: id, captureUs: now) }
        }
        mac.onRequest = frame
        // Pongs and other control traffic never stop in this test.
        let control = Task { @MainActor in
            while !Task.isCancelled {
                let nonce = pendingPingNonce ?? 0
                let host = UInt64(uptime * 1_000_000) + gap
                receiveQueue.async { [self] in
                    let pong = Data([2]) + Data(#"{"Pong":{"nonce":\#(nonce),"host_us":\#(host)}}"#.utf8)
                    precondition(handleReceive(pong, complete: true, error: nil, on: conn))
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { control.cancel() }

        frame()
        try await waitFor("first picture") { acceptsNewInput }
        let manager = InputManager()
        manager.sendControl = { [weak self] in self?.sendViewerInput($0) }
        manager.sendStylus = { [weak self] in self?.sendStylusSample($0) }

        // A still Mac: silence and unanswered input, but every request is answered.
        for _ in 0..<40 {
            manager.mouseMove(x: 1, y: 1)
            try await Task.sleep(for: .milliseconds(100))
            precondition(inputHold == nil && acceptsNewInput, "An unchanged picture was called stale")
        }
        precondition(video.withLock { $0.next } > 5, "The still desktop was never checked")
        precondition(hostClock.offset != nil)

        // Hold a drag, Shift, a pen stroke and a scroll, then lose only the video.
        manager.mouseButton(0, pressed: true)
        manager.keyDown("Shift")
        manager.trackpadScroll(dx: 0, dy: 4, phase: .began)
        manager.sendStylus?(Self.pen(1))
        try await Task.sleep(for: .milliseconds(80))
        video.withLock { $0.alive = false }
        let stalled = uptime
        while inputHold == nil {
            manager.mouseMove(x: 2, y: 2)
            precondition(uptime - stalled < 3, "Pongs hid a dead video path")
            try await Task.sleep(for: .milliseconds(20))
        }
        let detection = uptime - stalled
        precondition(inputHold == .waiting && !acceptsNewInput && state == .connected && canRetry)
        let duringHold = mac.input.count

        precondition(heldInput.buttons.isEmpty && heldInput.keys.isEmpty, "The lease still listed input during a hold")
        // What the app does on a hold, twice, as two views would.
        for _ in 0..<2 {
            manager.trackpadScroll(dx: 0, dy: 0, phase: .cancelled)
            manager.sendStylus?(Self.pen(4))
            manager.releaseHeld()
        }
        try await Task.sleep(for: .milliseconds(300))
        let releases = mac.input.dropFirst(duringHold)
        precondition(releases.contains { $0.contains("MouseButton") } && releases.contains { $0.contains("KeyEvent") })
        precondition(releases.contains { $0.contains("Cancelled") })
        precondition(releases.allSatisfy { !$0.contains("true") }, "A press went out during the hold: \(releases)")

        // A hundred new actions of every kind. None is sent, now or later.
        let quiet = mac.input.count
        for index in 0..<10 {
            manager.keyDown("a")
            manager.textInput("rm \(index)")
            manager.mouseMove(x: 9, y: 9)
            manager.sendControl?(.mouseButton(button: 0, pressed: true))
            manager.scroll(dx: 0, dy: 9)
            manager.trackpadScroll(dx: 0, dy: 9, phase: .began)
            manager.trackpadGesture(.magnify, phase: .changed, delta: 1)
            manager.syncClipboard("secret")
            manager.pasteShortcut()
            manager.sendStylus?(Self.pen(2))
        }
        var transfer: Bool?
        sendClipboardBlob(ClipboardBlobData(kind: .file, uti: "public.data", filename: "a", data: Data([1]))) { transfer = $0 }
        precondition(transfer == false)
        try await Task.sleep(for: .milliseconds(200))
        precondition(mac.input.count == quiet, "Input was sent while the picture was frozen")

        // Frames arrive and decode again, but never reach the glass.
        glass.withLock { $0 = false }
        video.withLock { $0.alive = true }
        try await Task.sleep(for: .milliseconds(1_500))
        precondition(output.withLock { $0.recent.count } > 5)
        resumeInput()
        precondition(inputHold == .waiting && !acceptsNewInput, "A frame nobody saw ended the hold")
        glass.withLock { $0 = true }
        try await waitFor("a current picture") { inputHold == .ready }
        precondition(!acceptsNewInput, "Input came back without a tap")
        let acted = mac.input.prefix(quiet).filter { mac.actions.contains($0) }.count
        precondition(mac.actions.count == acted)

        // The hold outlives a display change and a lost connection.
        resetDecodePipeline()
        precondition(inputHold == .waiting)
        frame()
        try await waitFor("the next display") { inputHold == .ready }

        // The picture freezes again in the moment of the tap.
        video.withLock { $0.alive = false }
        manager.releaseHeld()
        resumeInput()
        precondition(inputHold == .checking && !acceptsNewInput, "Resumed on a picture from before the tap")
        try await waitFor("the failed check") { inputHold == .waiting }
        precondition(!acceptsNewInput)
        video.withLock { $0.alive = true }
        try await waitFor("the next offer") { inputHold == .ready }
        resumeInput()
        precondition(!acceptsNewInput)
        try await waitFor("a picture after the tap") { inputHold == nil }
        precondition(acceptsNewInput)
        try await Task.sleep(for: .milliseconds(400))
        precondition(mac.actions.count == acted, "Input from the hold was replayed: \(mac.input.dropFirst(quiet))")
        // The finger and the Pencil that were down before the hold are still down.
        manager.trackpadScroll(dx: 0, dy: 9, phase: .changed)
        manager.sendStylus?(Self.pen(2))
        try await Task.sleep(for: .milliseconds(100))
        precondition(mac.actions.count == acted, "A gesture from before the hold went on: \(mac.actions.dropFirst(acted))")
        manager.textInput("after")
        try await waitFor("input after Resume") { mac.actions.count == acted + 1 }
        precondition(mac.actions.last!.contains("after") && !mac.input.contains { $0.contains("rm ") || $0.contains("secret") })

        // Behind a sheet the picture never reaches the glass. Decoding still counts.
        var covered = true
        isPictureCovered = { covered }
        try await Task.sleep(for: .milliseconds(100))
        glass.withLock { $0 = false }
        for _ in 0..<12 {
            precondition(sendViewerInput(.textInput(text: "x")))
            try await Task.sleep(for: .milliseconds(100))
            precondition(acceptsNewInput, "A sheet over the picture was taken for a freeze")
        }
        glass.withLock { $0 = true }
        covered = false
        checkFreshness(at: uptime)
        precondition(!acceptsNewInput, "Frames decoded under a sheet still counted after it closed")
        try await waitFor("the uncovered picture") { acceptsNewInput }

        // Back from the background: blocked until shown, and no Resume prompt.
        handleBackground()
        precondition(!acceptsNewInput && inputHold == nil)
        handleForeground()
        precondition(!acceptsNewInput)
        try await waitFor("picture after returning") { acceptsNewInput }
        precondition(inputHold == nil)
        print(String(format: "Dead video under live control traffic stopped input after %.2f s", detection))
        print("0 of 100 actions sent during the hold or after Resume, held input released")
    }

    func start(against mac: FakeMac) {
        persistsStreamSettings = false
        let conn = NWConnection(host: "127.0.0.1", port: mac.port, using: .udp)
        pixelConnection = conn
        lastEndpoint = .hostPort(host: "127.0.0.1", port: mac.port)
        conn.start(queue: receiveQueue)
        state = .connected
        startReceivePipeline(on: conn)
        startPingLoop(on: conn)
        startFreshnessChecks(on: conn)
    }

    func answerPing(gap: UInt64?) {
        guard let conn = pixelConnection else { return }
        let clock = gap.map { #","host_us":\#(UInt64(uptime * 1_000_000) + $0)"# } ?? ""
        let pong = Data([2]) + Data(#"{"Pong":{"nonce":\#(pendingPingNonce ?? 0)\#(clock)}}"#.utf8)
        receiveQueue.async { [self] in _ = handleReceive(pong, complete: true, error: nil, on: conn) }
    }

    /// Each way input leaves a viewer, by the call its view makes. Menu, window
    /// and copy actions travel over the paired link and ask `admitInput` through
    /// `ViewerCompanion.acceptsInput`. Tests/CompanionSessionTests.swift has those.
    func paths(_ manager: InputManager) -> [(name: String, act: () -> Void)] {
        [("touch and pointer movement", { manager.mouseMove(x: 3, y: 3) }),
         ("touch, pointer and drag lock press", { manager.mouseMove(x: 3, y: 3); manager.mouseButton(0, pressed: true) }),
         ("wheel and two-finger scroll", { manager.scroll(dx: 0, dy: 5) }),
         ("trackpad scroll", { manager.trackpadScroll(dx: 0, dy: 5, phase: .began) }),
         ("trackpad gesture", { manager.trackpadGesture(.magnify, phase: .began, delta: 1) }),
         ("smart zoom", { manager.trackpadGesture(.smartMagnify, phase: .ended) }),
         ("hardware and on-screen keys", { manager.keyDown("q", modifiers: 8) }),
         ("macros, shortcuts, palette, toolbar and Watch", { manager.tapHostAction("MissionControl") }),
         ("typed text", { manager.textInput("typed") }),
         ("reviewed text from the sheet", { [self] in sendViewerInput(.textInput(text: "reviewed")) }),
         ("clipboard", { manager.syncClipboard("copied") }),
         ("paste shortcut", { manager.pasteShortcut() }),
         ("Pencil", { manager.sendStylus?(Self.pen(1)) }),
         ("paired link and Watch reply", { [self] in if admitInput() { manager.textInput("paired") } })]
    }

    func exerciseEveryPath(_ still: Picture) async throws {
        let rig = try await Rig(self, still)
        defer { rig.stop() }
        let manager = rig.manager, mac = rig.mac

        func expectNothing(_ why: String) async throws {
            let before = mac.actions.count
            for path in paths(manager) { path.act() }
            var transfer: Bool?
            if !isDecodePaused { // Then the monitor's session is asked first. See ContentView.
                sendClipboardBlob(ClipboardBlobData(kind: .file, uti: "public.data", filename: "a", data: Data([1]))) { transfer = $0 }
                precondition(transfer == false, "attachment while \(why)")
            }
            try await Task.sleep(for: .milliseconds(150))
            precondition(mac.actions.count == before, "Sent while \(why): \(mac.actions.dropFirst(before))")
        }
        func releaseEverything() {
            manager.releaseHeld()
            manager.trackpadScroll(dx: 0, dy: 0, phase: .cancelled)
            manager.trackpadGesture(.magnify, phase: .cancelled)
            manager.sendStylus?(Self.pen(4))
        }

        // Open: every path arrives, so the refusals below mean something.
        for path in paths(manager) {
            let before = mac.actions.count
            path.act()
            try await waitFor(path.name) { mac.actions.count > before }
            releaseEverything()
        }

        // The last picture is old, but nothing was missed yet, so there is no
        // hold. The first action is dropped, asks at once and leaves a hint.
        manager.mouseButton(0, pressed: true)
        try await Task.sleep(for: .milliseconds(150))
        freshnessTimer?.invalidate()
        rig.video.withLock { $0.alive = false }
        try await Task.sleep(for: .seconds(PictureFreshness.acceptedAge + 0.1))
        precondition(acceptsNewInput && inputHold == nil && staleRefusals == 0)
        try await expectNothing("the picture was old")
        precondition(staleRefusals > 0, "A dropped action left no hint")
        // A release still goes out.
        let ups = mac.input.filter { $0.contains("MouseButton") && $0.contains("false") }.count
        manager.mouseButton(0, pressed: false)
        try await waitFor("the release") { mac.input.filter { $0.contains("MouseButton") && $0.contains("false") }.count > ups }
        releaseEverything()
        // It works again once a picture was shown, and nothing comes late.
        rig.video.withLock { $0.alive = true }
        startFreshnessChecks(on: pixelConnection!)
        try await waitFor("a current picture") { freshness.acceptsInput }
        let healthy = mac.actions.count
        try await Task.sleep(for: .milliseconds(200))
        precondition(mac.actions.count == healthy, "A dropped action was sent later")
        manager.textInput("again")
        try await waitFor("the second try") { mac.actions.last?.contains("again") == true }

        // Every reason stands on its own. Ending one never ends another.
        rig.video.withLock { $0.alive = false }
        try await waitFor("a hold") { inputHold == .waiting }
        try await expectNothing("held")
        releaseEverything()
        isDecodePaused = true
        try await expectNothing("held and paused")
        rig.video.withLock { $0.alive = true }
        isDecodePaused = false
        precondition(inputHold != nil, "Showing the picture again ended the hold")
        try await expectNothing("held without a picture")
        handleBackground()
        try await expectNothing("held in the background")
        handleForeground()
        mac.onRequest?()
        try await waitFor("the offer") { inputHold == .ready }
        try await expectNothing("waiting for Resume")
        releaseEverything()
        resumeInput()
        try await expectNothing("checking after Resume was tapped, or a picture came before a tap could")
        print("\(paths(manager).count) paths and attachments share one gate")
    }

    /// Both directions die in the middle of a drag, then come back.
    func exerciseBlackout(_ still: Picture) async throws {
        let rig = try await Rig(self, still)
        defer { rig.stop() }
        let manager = rig.manager, mac = rig.mac
        func isDown(_ what: String) -> Bool? {
            mac.input.last { $0.contains(what) }.map { $0.contains(#""pressed":true"#) }
        }
        manager.mouseMove(x: 1, y: 1)
        manager.mouseButton(0, pressed: true)
        manager.keyDown("Shift")
        manager.trackpadScroll(dx: 0, dy: 5, phase: .began)
        try await waitFor("the drag") { isDown("MouseButton") == true && isDown("Shift") == true
            && mac.input.contains { $0.contains("TrackpadScroll") } }

        mac.deaf = true
        rig.control = false
        rig.video.withLock { $0.alive = false }
        try await waitFor("the hold") { inputHold == .waiting }
        // What the app does then. Every repeat is lost.
        manager.trackpadScroll(dx: 0, dy: 0, phase: .cancelled)
        manager.releaseHeld()
        try await Task.sleep(for: .milliseconds(500))
        precondition(isDown("MouseButton") == true && manager.buttonsDown.isEmpty)

        mac.deaf = false
        rig.control = true
        rig.video.withLock { $0.alive = true }
        try await waitFor("the picture") { inputHold == .ready }
        try await waitFor("the releases after the outage") {
            isDown("MouseButton") == false && isDown("Shift") == false
                && mac.input.last { $0.contains("TrackpadScroll") }!.contains("Cancelled")
        }
        // Resume says it once more before the gate opens.
        let before = mac.input.count
        resumeInput()
        precondition(!acceptsNewInput)
        try await waitFor("Resume") { inputHold == nil }
        manager.mouseMove(x: 8, y: 8)
        try await waitFor("new movement") { mac.input.last?.contains("MouseMove") == true }
        let after = mac.input.dropFirst(before)
        precondition(after.contains { $0.contains("MouseButton") && $0.contains("false") }, "\(after)")
        precondition(!after.contains { $0.contains(#""pressed":true"#) })
        // And never again, or it would end the next drag.
        manager.mouseButton(0, pressed: true)
        try await Task.sleep(for: .milliseconds(1_500))
        precondition(isDown("MouseButton") == true, "An old release ended a new drag")
        manager.mouseButton(0, pressed: false)
        print("After a blackout in mid-drag the Mac hears the releases again, before Resume and with it")
    }

    /// Minimized on a Mac, or on another Space.
    func exerciseUncovering(_ still: Picture) async throws {
        let rig = try await Rig(self, still)
        defer { rig.stop() }
        var covered = true
        isPictureCovered = { covered }
        rig.video.withLock { $0.shown = false }
        try await Task.sleep(for: .seconds(2))
        precondition(acceptsNewInput)
        // The path dies, and the window comes back with the old picture.
        rig.video.withLock { $0.alive = false; $0.shown = true }
        covered = false
        let before = rig.mac.actions.count
        let shown = uptime
        while uptime - shown < 1 {
            precondition(!sendViewerInput(.mouseMove(x: 1, y: 1, absolute: true)), "Accepted input on a picture nobody saw")
            precondition(!sendViewerInput(.mouseButton(button: 0, pressed: true)))
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(rig.mac.actions.count == before)
        rig.video.withLock { $0.alive = true }
        try await waitFor("the picture on the glass") { acceptsNewInput }
        print("After uncovering, input waits for a picture on the glass")
    }

    /// The last frame before leaving was still waiting for a drawable.
    func exerciseReturn(_ still: Picture, sendsClock: Bool) async throws {
        let rig = try await Rig(self, still, sendsClock: sendsClock)
        defer { rig.stop() }
        rig.video.withLock { $0.shown = false }
        let old = UInt64(uptime * 1_000_000) + Rig.gap
        await deliver(still, id: 900, captureUs: old)
        try await waitFor("a decoded frame") { output.withLock { $0.recent.contains(old) } }
        rig.video.withLock { $0.alive = false }
        handleBackground()
        try await Task.sleep(for: .seconds(2))
        rig.control = false
        handleForeground()
        picturePresented(captureUs: old, at: uptime)
        checkFreshness(at: uptime)
        precondition(!acceptsNewInput, "A frame from before the return opened input")
        // One that waited in the network is decoded only now, before the Mac answered.
        rig.video.withLock { $0.shown = true }
        await deliver(still, id: 901, captureUs: old + 1)
        try await Task.sleep(for: .milliseconds(150))
        precondition(!sendViewerInput(.textInput(text: "x")), "A frame that waited in the network opened input")
        rig.control = true
        try await waitFor("the answer") { !awaitsReturnPong }
        try await Task.sleep(for: .milliseconds(150))
        precondition(!sendViewerInput(.textInput(text: "x")), "The Mac's answer made an old frame current")
        rig.video.withLock { $0.alive = true }
        let asked = uptime
        try await waitFor("a new picture") { acceptsNewInput }
        precondition(uptime - asked < 1.5 && inputHold == nil)
        print("Returning \(sendsClock ? "with" : "without") the Mac's clock ignores frames from before")
    }

    static func pen(_ phase: UInt8) -> StylusSampleData {
        StylusSampleData(strokeId: 1, seq: 1, phase: phase, x: 5, y: 5, pressure: 1, tiltX: 0, tiltY: 0,
                         predicted: false, timestampUs: 1)
    }
}
