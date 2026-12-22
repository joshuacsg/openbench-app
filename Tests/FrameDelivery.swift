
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
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
            fatalError("Frame delivery stalled")
        }
        let (red, blue) = encodePair()
        try await StreamSession().exercise(red: red, blue: blue)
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
    func deliver(_ picture: Picture, id: UInt16) async {
        let frame = picture.bytes
        let conn = pixelConnection!
        let timestamp = UInt64(id) * 33_333 + 0x1_0000_0000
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
