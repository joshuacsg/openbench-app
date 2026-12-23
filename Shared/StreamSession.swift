// StreamSession.swift — QUIC connection to a flux host + datagram drain.
//
// Uses Network.framework's native QUIC support (NWConnection with
// NWProtocolQUIC). This is the platform-native path — no FFI to
// quinn/rustls. The host's QUIC server (flux-host stream) presents
// a self-signed cert. Peer metadata below is for display only and
// does not establish trust.
//
// Architecture:
//   1. Connect to the host's pixel port (QUIC, datagram-enabled).
//   2. Drain datagrams in a loop → push to FrameReassembler.
//   3. Reassembled frames → HEVCDecoder → MetalRenderer.
//   4. Optionally connect to the pen port for stylus send
//      (via FluxCore.xcframework's C ABI).
//
// Control messages (bidirectional):
//   All datagrams are prefixed with a 1-byte packet type:
//     0x01  — video frame fragment (existing path)
//     0x02  — control JSON (ControlMessage / Welcome / etc.)
//
//   sendControl(_:) prepends 0x02 and sends over the existing QUIC
//   datagram connection.  Incoming 0x02 datagrams are dispatched to
//   handleIncomingControl(_:), which parses Welcome (→ canvasSize /
//   availableDisplays), ClipboardSync (→ onClipboardSync callback),
//   and Pong (→ onPong callback).
//
//   TODO: Once flux-host stream exposes a bidirectional QUIC stream
//   for control messages, replace the datagram piggyback with a
//   dedicated NWConnection stream so the transport provides ordering
//   and back-pressure guarantees.

import Foundation
import os
import QuartzCore
import Network
import Combine
import CoreVideo
import CoreImage
import ImageIO
import Security
import VideoToolbox
import CryptoKit
#if canImport(UIKit)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// What changes several times a second while the picture is live. It is apart
/// from the session so that only its readers are redrawn. Redrawing the whole
/// stream also rebuilds a menu that is open over it, in a sheet too, and a tap
/// on that menu can then do nothing.
@MainActor
public final class StreamMeter: ObservableObject {
    @Published public var stats = StreamSession.StreamStats()
    @Published public var rttMs: Int?
#if canImport(UIKit)
    /// Low-rate thumbnail for the minimap (~5 fps).
    @Published public var thumbnail: UIImage?
#endif
}

@MainActor
public final class StreamSession: ObservableObject {
    @Published public var state: ConnectionState = .disconnected
    /// QUIC can be ready before a single picture arrives. A Welcome or a
    /// Pong alone must never expose a previous desktop to input.
    @Published public private(set) var hasVideoFrame = false
    public var videoReady: Bool { pictureReady && identity.allowsInput }
    /// A picture may also be shown without input, once a person has chosen
    /// that for a Mac that couldn't be verified.
    var pictureReady: Bool {
        state == .connected && hasVideoFrame && !isDecodePaused && identity.showsPicture
    }
    /// Held closed until the paired Mac confirms this connection's certificate.
    /// Every outgoing path below asks it, so no view can forget to.
    @Published private(set) var identity = HostIdentity()
    /// Whether an address has a pairing to check against. Set before connect().
    /// A viewer without pairing (macOS) leaves it nil and is labelled unverified.
    var requiresIdentity: ((_ address: String?) -> Bool)?
    /// Where a retry should go, for a viewer that knows several addresses of
    /// this Mac. nil dials nothing this time, because another device answered.
    var routeForRetry: ((_ endpoint: NWEndpoint, _ attempt: Int) async -> NWEndpoint?)?
    /// From the Welcome of a Mac that is not verified yet.
    private var heldTailscaleAddress: String?

    /// The picture on screen was proven current. See PictureFreshness.
    @Published public private(set) var pictureCurrent = false
    /// Set after a freeze until the person taps Resume.
    @Published public private(set) var inputHold: InputHold?
    public enum InputHold: Equatable {
        /// Still no current picture.
        case waiting
        /// A current picture is back. Input stays off until `resumeInput()`.
        case ready
        /// Resume was tapped. One more current frame ends the hold.
        case checking
    }
    /// Counts actions refused only because the picture had aged. For a hint.
    @Published public private(set) var staleRefusals = 0

    /// The lasting reasons to refuse input. Each stands on its own, and ending
    /// one never ends another. Add another line here, not a second check at the
    /// call sites. Controls on screen follow this. Sending asks `admitInput()`.
    public var acceptsNewInput: Bool {
        guard videoReady, !hostBlocksInput else { return false }
        guard !movedAway else { return false }
        guard pictureCurrent, inputHold == nil else { return false }
        return true
    }

    /// The one gate for an action happening now: no lasting reason, and a frame
    /// was presented within `PictureFreshness.acceptedAge`. Otherwise the action
    /// is dropped, never queued, and a frame is requested at once.
    func admitInput(hint: Bool = true) -> Bool {
        guard !hostBlocksInput else { return false }
        expectInput()
        if acceptsNewInput, freshness.acceptsInput { return true }
        // A hold and a lost picture already say so on screen, and any other
        // reason has its own words.
        if hint, videoReady, inputHold == nil, !freshness.acceptsInput { staleRefusals &+= 1 }
        return false
    }

    /// A finger, pointer or key went down. Ask now, so that a current picture is
    /// here by the time a tap is recognized.
    func expectInput() {
        let now = ProcessInfo.processInfo.systemUptime
        checkFreshness(at: now)
        if freshness.input(at: now) == .probe { pipeline.withLock { $0.probePicture() } }
    }

    /// Someone is writing or choosing something to send, so keep checking.
    public var isComposing = false
    /// One-based scheduled/in-progress retry. Zero on a fresh dial or ready.
    @Published public private(set) var retryAttempt: Int = 0
    /// Wall-clock deadline for countdown UI, nil unless a retry is scheduled.
    @Published public private(set) var retryDate: Date?
    /// Live peer identification only. Neither value is evidence of trust.
    @Published public private(set) var remoteHostIP: String?
    @Published public private(set) var connectedPeerFingerprint: String?
    /// Route and typed error of the current connection. Fed by handleState.
    let facts = ConnectionFacts()

    /// The Mac's owner turned off remote input.
    @Published var hostBlocksInput = false {
        didSet { if hostBlocksInput { cancelClipboardTransfer() } }
    }
    /// The person moved the session to another device. This keeps their choice on
    /// this screen. The engine itself doesn't know about it.
    @Published var movedAway = false {
        didSet { if movedAway { cancelClipboardTransfer() } }
    }
    /// The Mac proved it holds the pairing key on this very connection.
    @Published private(set) var hostProvedPairing = false
    private var pixelProof: ViewerProof?
    private var penProof: ViewerProof?
    /// This Mac turned down a connection. Only then is it offered the keys of
    /// Macs paired at other addresses.
    private var wantsProof = false
    private var refusedKeys: Set<Data> = []
    /// The Mac sent something other than an answer to the proof.
    private var heardFromMac = false

    public let meter = StreamMeter()
    public var stats: StreamStats { get { meter.stats } set { meter.stats = newValue } }
    public var rttMs: Int? { get { meter.rttMs } set { meter.rttMs = newValue } }

    /// Canvas dimensions reported in the host's Welcome message.
    /// Used by the input capture views to map screen coordinates →
    /// canvas pixel coordinates.
    @Published public var canvasSize: CGSize = .zero
    @Published public var trackpadGestures = false

    /// Displays available on the host, populated from the Welcome message.
    @Published public var availableDisplays: [DisplayInfo] = []
    /// Where each display sits in a combined picture. Empty for one display.
    @Published public var canvasRegions: [CanvasRegion] = []

    /// Per-display JPEG snapshots from the host (display sidebar).
    /// Populated on demand after sending .requestDisplayThumbnails.
    @Published public var displayThumbnails: [UInt32: CGImage] = [:]

#if canImport(UIKit)
    public var thumbnail: UIImage? { get { meter.thumbnail } set { meter.thumbnail = newValue } }
#endif

    /// Non-nil while the trust-prompt sheet should be displayed.
    /// The caller (e.g. StreamView) presents TrustPromptView from this binding.
    @Published public var trustPrompt: TrustPrompt? {
        didSet {
            // Interactive sheet dismissal is also a refusal. Bind both
            // buttons to this exact prompt so a late tap cannot authorize
            // or disconnect a replacement session.
            guard var prompt = trustPrompt else {
                if let cancel = cancelPrompt {
                    disconnect()
                    cancel()
                }
                return
            }
            guard prompt.id != oldValue?.id else { return }
            let id = prompt.id
            let accept = prompt.onTrust
            cancelPrompt = prompt.onCancel
            prompt.onTrust = { [weak self] in
                guard let self, self.trustPrompt?.id == id else { return }
                self.clearPrompt()
                self.dialStarted = ProcessInfo.processInfo.systemUptime
                accept()
            }
            prompt.onCancel = { [weak self] in
                guard let self, self.trustPrompt?.id == id else { return }
                self.trustPrompt = nil
            }
            trustPrompt = prompt
        }
    }

    private var cancelPrompt: (() -> Void)?
    private func clearPrompt() {
        cancelPrompt = nil
        guard trustPrompt != nil else { return }
        trustPrompt = nil
    }

    private var pendingTrustCompletion: ((Bool) -> Void)?
    private var awaitingTrust: Bool {
        trustPrompt != nil || pendingTrustCompletion != nil
    }

    public enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    public struct StreamStats {
        public var framesReceived: UInt64 = 0
        public var framesDecoded: UInt64 = 0
        public var bytesReceived: UInt64 = 0
        public var currentFps: Double = 0
        /// Pictures that reached the glass in the last second.
        public var presentedFps: Double = 0
        /// Host pipeline delay (capture → encode done), in ms, rolling.
        /// Only populated when the host emits FrameTiming (FLUX_FRAME_TIMING).
        /// `nil` until the first correlated frame arrives, so the HUD can
        /// hide the breakdown when no timing data is present.
        public var hostPdMs: Double? = nil
        /// Host send-queue delay (encode done → sent), in ms, rolling.
        public var hostQueueMs: Double? = nil
    }

    private var pixelConnection: NWConnection?
    private let receiveQueue = DispatchQueue(label: "FastPort.stream.receive", qos: .userInteractive)

    // The reassembler and decoder are not Sendable. Their mutable state
    // stays inside this lock across receive, timer and main-thread resets.
    private let pipeline = OSAllocatedUnfairLock(uncheckedState: ReceivePipeline())

    // Pen flow: dedicated QUIC connection (RFC-0002 dual-flow) so
    // 240 Hz stylus samples never queue behind pixel traffic.
    private var penConnection: NWConnection?
    private var penPort: UInt16 = 9001
    private var penReady = false

    // Ping/Pong RTT tracking
    private var pingTimer: Timer?
    private var pendingPingNonce: UInt64?
    private var pendingPingTime: TimeInterval?

    // Proof that the picture is current. All times are system uptime.
    private var freshness = PictureFreshness()
    private var hostClock = HostClock()
    /// After a return, frames may have waited since before it. None of them
    /// counts until a ping sent on the return was answered.
    private var awaitsReturnPong = false
    private var gate = InputGate()
    private var lastStylus: StylusSampleData?
    private(set) var keepsHold = false
    private var freshnessTimer: Timer?
    /// Set while the Mac is about to restart its engine because this viewer asked.
    private var restartDeadline: TimeInterval?

    /// Whether a sheet or another window covers the picture, so it may never
    /// reach the glass. A decoded frame has to do until it is visible again.
    var isPictureCovered: (() -> Bool)?
    private var pictureCovered = false

    /// True once any connection has reached `.ready`; gates the
    /// reconnect-only decode-pipeline reset. See RFC-0009 #2.
    private var hasBecomeReady = false

    /// Generate recurring thumbnails only while the minimap is visible.
    public var thumbnailEnabled = false {
        didSet {
            let enabled = thumbnailEnabled
            output.withLock { $0.thumbnailEnabled = enabled }
        }
    }

    private struct SnapshotRequest {
        let id = UUID()
        let reply: AsyncStream<Data>.Continuation
        let maxBytes: Int
    }

    private var snapshotGeneration = UUID()

    /// Wake a waiting caller now, and discard any old JPEG already being
    /// compressed. A display change can reuse the same network connection.
    private func cancelSnapshot() {
        snapshotGeneration = UUID()
        let pending = output.withLock { state in
            defer { state.snapshot = nil }
            return state.snapshot
        }
        pending?.reply.finish()
        endPicture()
    }

    private struct PictureRequest {
        let id = UUID()
        let reply: AsyncStream<CGImage>.Continuation
    }

    private func endPicture(_ id: UUID? = nil) {
        output.withLock { state -> PictureRequest? in
            guard let request = state.picture, id == nil || request.id == id else { return nil }
            state.picture = nil
            return request
        }?.reply.finish()
    }

    /// One picture at stream size, decoded after this call. A still Mac sends
    /// no video by itself, so ask for a keyframe. Nil within two seconds when
    /// nothing current arrives, and always while input is refused.
    func currentPicture() async -> CGImage? {
        guard let connection = pixelConnection, !isBackgrounded, !Task.isCancelled,
              videoReady else { return nil }
        endPicture()
        let (stream, reply) = AsyncStream<CGImage>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let request = PictureRequest(reply: reply)
        output.withLock { $0.picture = request }
        sendControl(.requestKeyframe)
        let timeout = Task {
            try? await Task.sleep(for: .seconds(2))
            reply.finish()
        }
        defer {
            timeout.cancel()
            endPicture(request.id)
        }
        let generation = output.withLock { $0.generation }
        for await image in stream {
            guard pixelConnection === connection, !isBackgrounded, !Task.isCancelled,
                  output.withLock({ $0.generation }) == generation,
                  videoReady else { return nil }
            return image
        }
        return nil
    }

#if canImport(UIKit)
    /// Await one newly decoded frame, never a cached minimap from a previous
    /// display. This does not turn on recurring thumbnail publication.
    func nextFrameJPEG(maxBytes: Int) async -> Data? {
        guard let connection = pixelConnection, state == .connected, !isDecodePaused,
              identity.showsPicture, !isBackgrounded, maxBytes > 0, !Task.isCancelled else { return nil }
        let (stream, reply) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let request = SnapshotRequest(reply: reply, maxBytes: maxBytes)
        snapshotGeneration = request.id
        output.withLock { state in
            state.snapshot?.reply.finish()
            state.snapshot = request
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(2))
            reply.finish()
        }
        defer {
            timeout.cancel()
            reply.finish()
            output.withLock {
                if $0.snapshot?.id == request.id { $0.snapshot = nil }
            }
        }
        for await data in stream {
            guard snapshotGeneration == request.id, pixelConnection === connection,
                  state == .connected, !isDecodePaused,
                  !isBackgrounded, !Task.isCancelled else { return nil }
            return data
        }
        return nil
    }
#endif

    // VT can run while reset holds the pipeline lock waiting for output.
    // Never acquire that lock from a decoder callback or call the renderer
    // under the output lock. The renderer retains its off-main contract.
    private struct DecoderOutput {
        weak var connection: NWConnection?
        var generation: UInt64 = 0
        var handler: ((CVPixelBuffer, UInt64) -> Void)?
        var thumbnailEnabled = false
        var snapshot: SnapshotRequest?
        var picture: PictureRequest?
        var lastThumbnailTime: CFAbsoluteTime = 0
        var canvas: CGSize = .zero
        var count = 0
        /// Capture times of this generation's latest frames. A frame of the
        /// previous display can still be presented, but proves nothing.
        var recent: [UInt64] = []
        var presented: (captureUs: UInt64, time: TimeInterval)?
        var presentedCount = 0
        var covered = false

        mutating func forgetFrames() {
            recent = []
            presented = nil
        }

        mutating func present(_ captureUs: UInt64, at time: TimeInterval) {
            guard recent.contains(captureUs) else { return }
            presented = (captureUs, time)
        }

        // Snapshot only the work for this frame. Rendering and image
        // conversion must both run after the lock has been released.
        mutating func record(_ size: CGSize, captureUs: UInt64, on conn: NWConnection)
            -> (resize: Bool, generation: UInt64, thumbnail: Bool, snapshot: SnapshotRequest?, handler: ((CVPixelBuffer, UInt64) -> Void)?)? {
            guard connection === conn else { return nil }
            count += 1
            recent.append(captureUs)
            if recent.count > 32 { recent.removeFirst() }
            if covered { present(captureUs, at: ProcessInfo.processInfo.systemUptime) }
            let resize = size.width > 0 && size.height > 0 && canvas != size
            if resize { canvas = size }
            var thumbnail = false
#if canImport(UIKit)
            if thumbnailEnabled {
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastThumbnailTime > 0.2 {
                    lastThumbnailTime = now
                    thumbnail = true
                }
            }
#endif
            defer { snapshot = nil }
            return (resize, generation, thumbnail, snapshot, handler)
        }
    }
    // Only the legacy renderer closure needs unchecked transfer. Its
    // replacement and snapshot are synchronized, invocation is VT-serial.
    private let output = OSAllocatedUnfairLock(uncheckedState: DecoderOutput())

    private var lifecycleObservers: [NSObjectProtocol] = []
    private var isBackgrounded = false
    private var watchdog: Timer?
    private var dialStarted: TimeInterval = 0
    private var foregroundProbe: TimeInterval?

    // Periodic QualityFeedback for the host's AIMD bitrate controller.
    private var feedbackTimer: DispatchSourceTimer?
    private var recoveryTimer: DispatchSourceTimer?

    // Auto-reconnect with exponential backoff
    private var reconnectTask: Task<Void, Never>?
    private var reconnectDelay: TimeInterval = 0.5
    private var lastEndpoint: NWEndpoint?
    private var lastHostName: String = ""

    // Datagram type-byte constants.
    private static let typeVideo:   UInt8 = 0x01
    private nonisolated static let typeControl: UInt8 = 0x02

    /// When true (default) the effective settings the host reports in
    /// Welcome are written to UserDefaults (stream.fps / stream.bitrateKbps
    /// / stream.maxDimension) so the picker follows the host. Set false on
    /// a secondary session (external monitor) so it doesn't overwrite the
    /// user's preferences.
    public var persistsStreamSettings = true

    /// Asked for each Welcome before that happens. False leaves the stored
    /// settings alone. See StreamPriority.
    var storesWelcome: ((_ fps: Int, _ maxDimension: Int) -> Bool)?

    /// Invoked serially on the decoder thread. The renderer must be safe
    /// to call off-main and must not synchronously wait for the main actor.
    public var onDecodedFrame: ((CVPixelBuffer, UInt64) -> Void)? {
        didSet {
            let handler = onDecodedFrame
            output.withLockUnchecked { $0.handler = handler }
        }
    }

    /// Called when the host sends a ClipboardSync message.
    public var onClipboardSync: ((String) -> Void)?

    /// Called when the host sends a Pong message in response to a Ping.
    public var onPong: ((UInt64) -> Void)?

    /// Called once per connection with the resolved remote IP + pixel
    /// port (Bonjour endpoints resolve at connect time). Used to
    /// persist hosts for off-LAN reconnection.
    public var onResolvedEndpoint: ((String, UInt16) -> Void)?

    /// Called with the host's Tailscale IPv4 (from the Welcome message)
    /// when the host reports one. Lets the app save a tailnet-reachable
    /// address for off-LAN reconnect.
    public var onTailscaleAddress: ((String) -> Void)?

    /// The concrete remote IP + pixel port of the current (or last)
    /// connection. A second session to the same host (external-monitor
    /// stream) dials this instead of re-resolving Bonjour, so both
    /// sessions are guaranteed to land on the same host interface.
    public private(set) var resolvedEndpoint: NWEndpoint?

    /// Optional TLS server name (SNI) for this session's QUIC
    /// connections. Network.framework pools QUIC connections from one
    /// process to the same endpoint with identical parameters: a second
    /// NWConnection silently becomes a stream on the FIRST session's
    /// connection (the host sees one viewer; the second receives no
    /// datagrams and its control messages act on the first session's
    /// stream). A distinct server name forces a separate connection.
    /// Set before connect(). Every dial adds a suffix of its own.
    public var tlsServerName: String?

    /// When true, completed frames are dropped before decode (the
    /// connection, control channel and stats stay live). Used while the
    /// iPad is a trackpad for an external monitor and its own video is
    /// hidden. Un-pausing resyncs on a fresh keyframe.
    public var isDecodePaused = false {
        didSet {
            guard isDecodePaused != oldValue else { return }
            let paused = isDecodePaused
            if !paused { clearVideo() }
            pipeline.withLock { $0.setPaused(paused) }
            if paused { clearVideo() }
        }
    }

    // FPS tracking — count decoded frames per second.
    private var fpsFrameCount: Int = 0
    private var fpsTimer: Timer?

#if canImport(UIKit)
    private let lifecycleCenter = NotificationCenter.default
#elseif os(macOS)
    private let lifecycleCenter = NSWorkspace.shared.notificationCenter
#endif

    public init() {
#if canImport(UIKit)
        isBackgrounded = UIApplication.shared.applicationState == .background
        let background = UIApplication.didEnterBackgroundNotification
        let foreground = UIApplication.willEnterForegroundNotification
#elseif os(macOS)
        let background = NSWorkspace.willSleepNotification
        let foreground = NSWorkspace.didWakeNotification
#endif
        lifecycleObservers = [
            lifecycleCenter.addObserver(forName: background, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleBackground() }
            },
            lifecycleCenter.addObserver(forName: foreground, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleForeground() }
            }
        ]
    }

    private nonisolated func installDecoderOutput(for conn: NWConnection) {
        output.withLock {
            $0.connection = conn
            $0.canvas = .zero
            $0.count = 0
            $0.lastThumbnailTime = 0
            $0.snapshot?.reply.finish()
            $0.snapshot = nil
        }
        pipeline.withLock { state in
            state.decoder.onDecodedFrame = { [weak self, weak conn, output] pb, ts in
                guard let conn else { return }
                let size = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
                guard let frame = output.withLockUnchecked({ $0.record(size, captureUs: ts, on: conn) }) else { return }
                let generation = frame.generation
                if let request = output.withLock({ state in
                    defer { state.picture = nil }
                    return state.picture
                }) {
                    nonisolated(unsafe) let pb = pb
                    Task.detached(priority: .userInitiated) {
                        var image: CGImage?
                        VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &image)
                        if let image { request.reply.yield(image) }
                        request.reply.finish()
                    }
                }
                if frame.resize {
                    // It may reach the glass before the main actor gets here.
                    let decoded = ProcessInfo.processInfo.systemUptime
                    Task { @MainActor [weak self] in
                        guard let self, self.pixelConnection === conn, !self.isDecodePaused,
                              output.withLock({ $0.generation == generation }) else { return }
                        self.canvasSize = size
                        if !self.hasVideoFrame {
                            self.hasVideoFrame = true
                            if !self.isBackgrounded, self.restartDeadline == nil {
                                self.freshness.begin(at: decoded)
                            }
                        }
                        self.macSpoke()
                    }
                }
#if canImport(UIKit)
                if frame.thumbnail || frame.snapshot != nil {
                    let image = Self.thumbnailFromPixelBuffer(pb)
                    if let request = frame.snapshot {
                        // The decoder can render the next frame while we compress.
                        Task.detached(priority: .utility) {
                            defer { request.reply.finish() }
                            guard let image else { return }
                            for quality: CGFloat in [0.65, 0.4, 0.2, 0.1] {
                                if let data = image.jpegData(compressionQuality: quality),
                                   data.count <= request.maxBytes {
                                    request.reply.yield(data)
                                    break
                                }
                            }
                        }
                    }
                    if frame.thumbnail, let image {
                        Task { @MainActor [weak self] in
                            guard self?.pixelConnection === conn,
                                  output.withLock({ $0.generation == generation }) else { return }
                            self?.thumbnail = image
                        }
                    }
                }
#endif
                frame.handler?(pb, ts)
            }
        }
    }

    isolated deinit {
        for observer in lifecycleObservers { lifecycleCenter.removeObserver(observer) }
        reconnectTask?.cancel()
        watchdog?.invalidate()
        feedbackTimer?.cancel()
        recoveryTimer?.cancel()
        pixelConnection?.cancel()
        penConnection?.cancel()
        cancelClipboardTransfer()
        pendingTrustCompletion?(false)
    }

    private func startFpsCounter(on conn: NWConnection) {
        fpsTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                guard self.pixelConnection === conn else { return }
                let (n, presented) = self.output.withLock { state in
                    defer { state.count = 0; state.presentedCount = 0 }
                    return (state.count, state.presentedCount)
                }
                self.stats.currentFps = Double(n)
                self.stats.presentedFps = Double(presented)
                self.stats.framesDecoded += UInt64(n)
                // Nothing announces a path that became metered or stopped being so.
                let expensive = self.isExpensivePath
                if expensive != self.wasExpensivePath {
                    self.wasExpensivePath = expensive
                    self.objectWillChange.send()
                }
            }
        }
        // .common keeps stats/ping alive during UI tracking
        // (drags/scrolls park .default-mode timers).
        RunLoop.main.add(timer, forMode: .common)
        fpsTimer = timer
    }

    private func stopFpsCounter() {
        fpsTimer?.invalidate()
        fpsTimer = nil
        stats.currentFps = 0
    }

    private func startPingLoop(on conn: NWConnection) {
        pingTimer?.invalidate()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                guard self.pixelConnection === conn, self.state == .connected, !self.isBackgrounded else { return }
                self.sendPing()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pingTimer = timer
        // The first answer brings the Mac's clock and the round trip.
        sendPing()
    }

    private func sendPing() {
        let nonce = UInt64.random(in: 0...UInt64.max)
        pendingPingNonce = nonce
        pendingPingTime = ProcessInfo.processInfo.systemUptime
        sendControl(.ping(nonce: nonce))
    }

    private func handlePong(_ nonce: UInt64, hostUs: UInt64? = nil, received: TimeInterval = 0) {
        if nonce == pendingPingNonce, let sent = pendingPingTime {
            if let hostUs { hostClock.pong(hostUs: hostUs, sent: sent, received: received) }
            let rtt = Int(((ProcessInfo.processInfo.systemUptime - sent) * 1000).rounded())
            rttMs = rtt
            pipeline.withLock { $0.receiveRttMs = UInt32(clamping: rtt) }
            pendingPingNonce = nil
            pendingPingTime = nil
            if awaitsReturnPong {
                awaitsReturnPong = false
                // Without the Mac's clock nothing dates the frames so far.
                if hostClock.offset == nil { output.withLock { $0.forgetFrames() } }
            }
        }
        onPong?(nonce)
    }

    private func stopPingLoop() {
        pingTimer?.invalidate()
        pingTimer = nil
        pendingPingTime = nil
        pendingPingNonce = nil
        rttMs = nil
    }

    // MARK: - Picture freshness

    private func startFreshnessChecks(on conn: NWConnection) {
        freshnessTimer?.invalidate()
        hostClock = HostClock()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                guard self.pixelConnection === conn else { return }
                let now = ProcessInfo.processInfo.systemUptime
                self.followRestart(at: now)
                self.checkFreshness(at: now)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        freshnessTimer = timer
    }

    /// The Mac restarts its engine to add, resize or remove the temporary
    /// display. This viewer asked for that, so the gap isn't a frozen picture.
    /// Input stops at once. The new engine is dialed as soon as the old one is
    /// silent, and its first current picture opens input without Resume.
    func expectRestart(within limit: TimeInterval) {
        guard state == .connected || state == .connecting, !isDecodePaused, !isBackgrounded, !freshness.isHeld else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let first = restartDeadline == nil
        restartDeadline = now + limit
        guard first, state == .connected else { return }
        // Release what is held while the old engine still listens.
        gate.freeze(at: now)
        repeatReleases()
        freshness.suspend()
        publishFreshness()
        sendPing()
    }

    /// The Mac refused, or its engine kept answering.
    func cancelExpectedRestart() {
        guard restartDeadline != nil else { return }
        restartDeadline = nil
        guard hasVideoFrame else { return }
        freshness.begin(at: ProcessInfo.processInfo.systemUptime, probeNow: true)
        publishFreshness()
    }

    private func followRestart(at now: TimeInterval) {
        guard let restartDeadline else { return }
        // A still picture may send nothing, so keep asking.
        if now - (pendingPingTime ?? 0) >= 0.4 { sendPing() }
        let silence = now - pipeline.withLock { $0.lastReceiveTime }
        if silence >= 1.2 + Double(rttMs ?? 300) / 1000 {
            reconnectDelay = 0.5
            stopTransport()
            state = .connecting
            redial()
        } else if now >= restartDeadline, silence < 0.6 {
            cancelExpectedRestart()
        }
    }

    /// The renderer calls this off the main thread once a frame was on the glass.
    nonisolated func picturePresented(captureUs: UInt64, at time: TimeInterval) {
        output.withLock {
            $0.presentedCount += 1
            $0.present(captureUs, at: time)
        }
    }

    private func checkFreshness(at now: TimeInterval) {
        guard freshness.isChecking else { return }
        let covered = isPictureCovered?() ?? false
        if covered != pictureCovered {
            pictureCovered = covered
            output.withLock {
                $0.covered = covered
                if !covered { $0.presented = nil }
            }
            // Decoded frames did while nobody could see them. No longer.
            if !covered { freshness.uncovered(at: now) }
        }
        let presented = awaitsReturnPong ? nil : output.withLock { state in
            defer { state.presented = nil }
            return state.presented
        }
        // Assume a slow path until the first pong.
        let rtt = Double(rttMs ?? 300) / 1000
        if let presented,
           freshness.presented(captureUs: presented.captureUs, at: presented.time, clock: hostClock, rtt: rtt) {
            // The path works again. Say once more what is no longer held.
            repeatReleases()
        }
        let arriving = freshness.firstProbe.map { probe in
            pipeline.withLock { $0.isAnswering(since: probe, now: now) }
        } ?? false
        switch freshness.tick(at: now, rtt: rtt, arriving: arriving, holding: isComposing || !gate.down.isEmpty) {
        case .probe: pipeline.withLock { $0.probePicture() }
        case .hold: gate.freeze(at: now)
        case nil: break
        }
        if freshness.isOpen, identity.allowsInput, !gate.owed.isEmpty { gate.settle() }
        publishFreshness()
    }

    /// Close the gate before anyone reacts to the hold.
    private func publishFreshness() {
        if pictureCurrent != freshness.isOpen { pictureCurrent = freshness.isOpen }
        let hold: InputHold? = !freshness.isHeld ? nil
            : freshness.isResuming ? .checking : freshness.canResume ? .ready : .waiting
        if inputHold != hold { inputHold = hold }
    }

    /// Only for a deliberate tap on Resume. It asks for a frame, and the hold
    /// ends when a current one was presented after the tap. If none comes, the
    /// hold stays and Resume can be tapped again.
    public func resumeInput() {
        let now = ProcessInfo.processInfo.systemUptime
        checkFreshness(at: now)
        guard freshness.resume(at: now) else { return }
        repeatReleases()
        pipeline.withLock { $0.probePicture() }
        publishFreshness()
    }

    /// The releases sent when a hold began may have gone into a dead path. The
    /// Mac would keep dragging. Send them again for as long as the hold lasts.
    private func repeatReleases() {
        for item in gate.owed {
            switch item {
            case .button(let button): sendControl(.mouseButton(button: button, pressed: false))
            case .key(let key): sendControl(.keyEvent(key: key, modifiers: 0, pressed: false))
            case .scroll: sendControl(.trackpadScroll(dx: 0, dy: 0, phase: .cancelled, vx: 0, vy: 0))
            case .gesture(let kind): sendControl(.trackpadGesture(kind: kind, phase: .cancelled, delta: 0, velocity: 0))
            case .stroke(let id):
                guard var cancel = lastStylus, cancel.strokeId == id else { continue }
                cancel.phase = 4
                cancel.predicted = false
                cancel.seq &+= 1
                transmit(cancel)
            }
        }
    }

    private func startReceivePipeline(on conn: NWConnection) {
        installDecoderOutput(for: conn)
        pipeline.withLock { $0.start(conn, owner: self) }

        let timer = DispatchSource.makeTimerSource(queue: receiveQueue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { @Sendable [weak self, weak conn] in
            guard let conn else { return }
            self?.pipeline.withLock { state in
                guard state.receiveConnection === conn else { return }
                state.sendQualityFeedback(on: conn)
            }
        }
        feedbackTimer = timer
        timer.resume()

        let recovery = DispatchSource.makeTimerSource(queue: receiveQueue)
        recovery.schedule(deadline: .now() + 0.02, repeating: 0.02)
        recovery.setEventHandler { @Sendable [weak self, weak conn] in
            guard let conn else { return }
            self?.pipeline.withLock { state in
                guard state.receiveConnection === conn else { return }
                state.recover()
            }
        }
        recoveryTimer = recovery
        recovery.resume()
        receiveNextDatagram(on: conn)
    }

    private func stopReceivePipeline() {
        feedbackTimer?.cancel()
        feedbackTimer = nil
        recoveryTimer?.cancel()
        recoveryTimer = nil
        output.withLock { $0.connection = nil }
        pipeline.withLock { $0.stop() }
        clearVideo()
    }

    /// Retire the connection before publishing a failure. A receive error,
    /// .waiting and .cancelled can all describe the same outage.
    private func fail(_ conn: NWConnection, _ message: String, retry: Bool = true) {
        guard conn === pixelConnection else { return }
        // Retrying can't help until this device is paired.
        let refused = ViewerAuth.wasRefused(conn)
        if refused, tryAnotherPairing() { return }
        let retry = retry && !refused
        let message = refused ? ConnectionFacts.pairingRequired : message
        let hadPendingTrust = awaitingTrust
        stopTransport()
        if retry, !hadPendingTrust, lastEndpoint != nil {
            retryAttempt += 1
            if !isBackgrounded {
                let delay = reconnectDelay
                reconnectDelay = min(delay * 2, 8)
                scheduleRetry(after: delay)
            }
        } else {
            // A transport error during a prompt needs a fresh user action.
            // Actual refusal goes through disconnect() and forgets the target.
            retryAttempt = 0
        }
        state = .failed(message)
    }

    private func fail(_ conn: NWConnection, error: NWError) {
        // A receive error can come before the connection's own.
        if conn === pixelConnection { facts.observe(.failed(error), on: conn) }
        // A TLS failure must never trigger another trust attempt on its own.
        switch error {
        case .tls:
            fail(conn, error.localizedDescription, retry: false)
        default:
            fail(conn, error.localizedDescription)
        }
    }

    public var canRetry: Bool {
        guard lastEndpoint != nil, !isBackgrounded, !awaitingTrust else { return false }
        switch state {
        case .failed: return true
        case .connected:
            // Nothing can confirm a connection without a certificate. Redial.
            if identity.phase == .unreachable(.certificate) { return true }
            return !isDecodePaused && (!hasVideoFrame || inputHold == .waiting)
        default: return false
        }
    }

    /// Retry a failed session or a connection without video. A deliberate disconnect or
    /// cancelled trust decision requires a new explicit connect().
    public func retryNow() {
        guard canRetry else { return }
        reconnectDelay = 0.5
        if retryAttempt == 0 { retryAttempt = 1 }
        // A frozen session can still count as connected. Its address has to be
        // asked about like any other, so let go of it first.
        if state == .connected, routeForRetry != nil {
            stopTransport()
            state = .connecting
        }
        redial()
    }

    private func scheduleRetry(after delay: TimeInterval) {
        cancelRetry()
        retryDate = Date().addingTimeInterval(delay)
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.redial()
        }
    }

    /// Dials again, but asks for a route first if this Mac has several.
    /// Whatever ends a retry cancels the question too.
    private func redial() {
        guard let routeForRetry, let endpoint = lastEndpoint else { reconnect(); return }
        cancelRetry()
        let attempt = retryAttempt
        reconnectTask = Task { @MainActor [weak self] in
            let route = await routeForRetry(endpoint, attempt)
            // The dial that a short trip to the background interrupted may have made it.
            guard !Task.isCancelled, let self, self.state != .connected else { return }
            guard let route else {
                self.retryAttempt += 1
                self.scheduleRetry(after: 8)
                // The card gives its reasons only for a failed session.
                if self.state == .connecting { self.state = .failed(ConnectionFacts.stoppedResponding) }
                return
            }
            if route != endpoint { self.follow(route) }
            self.reconnect()
        }
    }

    /// Waits for something new on this connection. A Mac answers a ping every 2 s.
    func hearsFromMac() async -> Bool {
        let asked = ProcessInfo.processInfo.systemUptime
        while !Task.isCancelled, state == .connected, ProcessInfo.processInfo.systemUptime - asked < 5 {
            if pipeline.withLock({ $0.lastReceiveTime }) > asked { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Nothing granted to the previous address carries over to this one.
    private func follow(_ route: NWEndpoint) {
        lastEndpoint = route
        identity.dial(retrying: false)
        forgetRefusals()
    }

    /// Moves a session to another address of the same Mac, which has to have
    /// proved itself first. See ViewerRoutes.
    func move(to route: NWEndpoint) {
        guard lastEndpoint != nil, !isBackgrounded, !awaitingTrust else { return }
        follow(route)
        reconnect()
    }

    private func reconnect() {
        guard let endpoint = lastEndpoint, !isBackgrounded, !awaitingTrust else { return }
        connect(endpoint: endpoint, hostName: lastHostName, penPort: penPort, isRetry: true)
    }

    private func handleBackground() {
        isBackgrounded = true
        cancelClipboardTransfer()
        cancelRetry()
        foregroundProbe = nil
        restartDeadline = nil
        freshness.suspend()
        publishFreshness()
    }

    private func handleForeground() {
        isBackgrounded = false
        guard lastEndpoint != nil, !awaitingTrust else { return }
        switch state {
        case .failed where retryAttempt == 0:
            break // TLS or interrupted verification requires an explicit retry.
        case .failed, .connecting:
            redial()
        case .connected:
            let now = ProcessInfo.processInfo.systemUptime
            foregroundProbe = now
            hostClock = HostClock() // Either clock can stop during sleep.
            // Also while the Mac is unverified. Nothing else starts these checks
            // again once it is.
            if hasVideoFrame, !isDecodePaused {
                // A frame from before may still wait for the screen.
                output.withLock { $0.forgetFrames() }
                awaitsReturnPong = true
                freshness.begin(at: now, probeNow: true)
            }
            if let conn = pixelConnection { startPingLoop(on: conn) }
        case .disconnected:
            break
        }
    }

    private func checkLiveness(on conn: NWConnection, now: TimeInterval) {
        guard conn === pixelConnection, !isBackgrounded, !awaitingTrust else { return }
        switch state {
        case .connecting:
            if now - dialStarted >= 15 { fail(conn, ConnectionFacts.timedOut) }
        case .connected:
            let last = pipeline.withLock { $0.lastReceiveTime }
            if let probe = foregroundProbe {
                if last < probe {
                    if now - probe >= 3 { fail(conn, ConnectionFacts.noTrafficAfterResume) }
                    return
                }
                foregroundProbe = nil
            }
            // Four missed ping intervals. Leave the monitor controller's
            // shorter single-viewer rejection check in charge first.
            if now - last >= 8 { fail(conn, ConnectionFacts.stoppedResponding) }
        default:
            break
        }
    }

    /// Connect to the host's pixel QUIC endpoint by hostname and port.
    public func connect(host: String, port: UInt16, penPort: UInt16? = nil) {
        let endpoint = NWEndpoint.hostPort(
            host: .init(host),
            port: .init(integerLiteral: port)
        )
        connect(endpoint: endpoint, hostName: host, penPort: penPort ?? (port &+ 1))
    }

    /// Connect to a Bonjour-discovered endpoint directly. Network.framework
    /// resolves the NWEndpoint.service address automatically.
    public func connect(endpoint: NWEndpoint, hostName: String = "", penPort: UInt16 = 9001) {
        connect(endpoint: endpoint, hostName: hostName, penPort: penPort, isRetry: false)
    }

    private func connect(endpoint: NWEndpoint, hostName: String, penPort: UInt16, isRetry: Bool) {
        stopTransport()
        self.penPort = penPort
        lastEndpoint = endpoint
        lastHostName = hostName
        // A retry keeps the growing backoff; a fresh connect resets it.
        if !isRetry {
            reconnectDelay = 0.5
            retryAttempt = 0
            resolvedEndpoint = nil
            if !keepsHold { forgetHold() }
            forgetRefusals()
        }
        identity.dial(retrying: isRetry)
        keepsHold = false
        state = .connecting
        guard !isBackgrounded else { return }

        // Configure QUIC with datagram support.
        let quicOptions = NWProtocolQUIC.Options(alpn: ["flux"])
        quicOptions.isDatagram = true
        quicOptions.maxDatagramFrameSize = 65535

        // Disable peer authentication for self-signed certs (dev mode).
        sec_protocol_options_set_peer_authentication_required(
            quicOptions.securityProtocolOptions,
            false
        )
        ViewerAuth.separate(quicOptions, name: tlsServerName)

        let params = NWParameters(quic: quicOptions)

        let conn = NWConnection(to: endpoint, using: params)
        pixelConnection = conn

        conn.stateUpdateHandler = { [weak self, weak conn] newState in
            // Preserve the order delivered by the serial receive queue.
            DispatchQueue.main.async { [weak self, weak conn] in
                guard let self, let conn else { return }
                self.handleState(newState, on: conn)
            }
        }
        dialStarted = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self, weak conn] timer in
            guard let self, let conn else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                self.checkLiveness(on: conn, now: ProcessInfo.processInfo.systemUptime)
            }
        }
        watchdog = timer
        RunLoop.main.add(timer, forMode: .common)
        conn.start(queue: receiveQueue)
    }

    private func handleState(_ newState: NWConnection.State, on conn: NWConnection) {
        guard conn === pixelConnection else { return }
        facts.observe(newState, on: conn)
        switch newState {
        case .ready:
            guard state == .connecting else { return }
            guard !awaitingTrust else {
                fail(conn, ConnectionFacts.trustPending, retry: false)
                return
            }
            if hasBecomeReady {
                resetDecodePipeline()
            }
            hasBecomeReady = true
            retryAttempt = 0
            resolvedEndpoint = nil
            if case .hostPort(let host, let port)? = conn.currentPath?.remoteEndpoint {
                resolvedEndpoint = .hostPort(host: host, port: port)
                switch host {
                case .ipv4, .ipv6: remoteHostIP = String(describing: host)
                default: break
                }
            }
            if remoteHostIP == nil, case .hostPort(let host, _)? = lastEndpoint {
                switch host {
                case .ipv4, .ipv6: remoteHostIP = String(describing: host)
                default: break
                }
            }
            connectedPeerFingerprint = Self.peerFingerprint(on: conn)
            identity.connect(required: requiresIdentity?(remoteHostIP) ?? false,
                             fingerprint: connectedPeerFingerprint)
            // Ahead of every other message: a Mac that wants a proof drops
            // whatever arrives before it.
            provePairing(on: conn)
            state = .connected
            startFpsCounter(on: conn)
            startPingLoop(on: conn)
            startReceivePipeline(on: conn)
            startFreshnessChecks(on: conn)
            // A refused connection would abandon the pen's handshake, and the
            // engine makes the next one wait for up to 10 s.
            if pixelProof == nil { startPenConnection() }
            if case .hostPort(let h, let p)? = resolvedEndpoint {
                onResolvedEndpoint?("\(h)", p.rawValue)
            }
        case .failed(let error), .waiting(let error):
            fail(conn, error: error)
        case .cancelled:
            // Locally cancelled connections have already been detached.
            fail(conn, ConnectionFacts.cancelled)
        default:
            break
        }
    }

    /// Reset the decode pipeline (decoder + reassembler) so new frames
    /// from a different display/resolution start clean. Call this before
    /// sending SetActiveDisplay.
    public func resetDecodePipeline() {
        // The receive queue may be mid-decode on the session reset()
        // invalidates — that raced into EXC_BAD_ACCESS inside
        // VTDecompressionSessionDecodeFrame on display switches.
        pipeline.withLock { $0.reset() }
        clearVideo()
    }

    private func clearVideo() {
        cancelSnapshot()
        output.withLock {
            $0.generation &+= 1
            $0.canvas = .zero
            $0.lastThumbnailTime = 0
            $0.forgetFrames()
        }
        // A hold already on screen outlives this. See PictureFreshness.suspend.
        freshness.suspend()
        publishFreshness()
        if hasVideoFrame { hasVideoFrame = false }
#if canImport(UIKit)
        if thumbnail != nil { thumbnail = nil }
#endif
    }

    /// The paired link's answer about the certificate on this connection.
    func identify(_ verdict: HostIdentity.Verdict, for fingerprint: String) {
        guard state == .connected, let conn = pixelConnection, fingerprint == connectedPeerFingerprint else { return }
        // A restarted Mac truthfully denies its previous certificate while the
        // old connection is dying. Silence means that, not an impostor.
        if verdict == .mismatch, !identity.allowsInput,
           ProcessInfo.processInfo.systemUptime - pipeline.withLock({ $0.lastReceiveTime }) >= 3 {
            fail(conn, ConnectionFacts.stoppedResponding)
            return
        }
        var next = identity
        next.apply(verdict, for: fingerprint)
        // The Mac repeats its confirmation with every status. Only news redraws.
        guard next != identity else { return }
        identity = next
        if identity.phase == .mismatch {
            fail(conn, ConnectionFacts.wrongMac, retry: false)
        } else {
            identityChanged()
        }
    }

    func viewWithoutVerifying() { identity.viewWithoutVerifying() }

    func forgetIdentity() {
        identity.forget()
        identityChanged()
    }

    private func identityChanged() {
        guard identity.allowsInput else { return }
        repeatReleases()
        guard let address = heldTailscaleAddress else { return }
        heldTailscaleAddress = nil
        onTailscaleAddress?(address)
    }

    public func disconnect() {
        standDown()
        forgetHold()
    }

    /// Close the connection for now. A hold the person saw is still there on
    /// the next `connect`, and still needs Resume.
    func standDown() {
        lastEndpoint = nil
        lastHostName = ""
        retryAttempt = 0
        stopTransport()
        keepsHold = true
        state = .disconnected
    }

    /// A deliberate new or closed connection starts without a hold.
    private func forgetHold() {
        keepsHold = false
        freshness = PictureFreshness()
        gate = InputGate()
        publishFreshness()
    }

    private func cancelRetry() {
        reconnectTask?.cancel()
        reconnectTask = nil
        retryDate = nil
    }

    private func stopTransport() {
        cancelRetry()
        restartDeadline = nil
        watchdog?.invalidate()
        watchdog = nil
        foregroundProbe = nil
        awaitsReturnPong = false
        gate.freeze(at: ProcessInfo.processInfo.systemUptime)
        let old = pixelConnection
        pixelConnection = nil
        cancelClipboardTransfer()
        stopFpsCounter()
        stopPingLoop()
        freshnessTimer?.invalidate()
        freshnessTimer = nil
        stopReceivePipeline()
        // Invalidate the previous desktop and force a new Welcome to
        // restore the selected display even when the same IDs return.
        availableDisplays = []
        canvasRegions = []
        displayThumbnails = [:]
        canvasSize = .zero
        trackpadGestures = false
        stats = StreamStats()
        old?.cancel()
        penConnection?.cancel()
        penConnection = nil
        penReady = false
        remoteHostIP = nil
        connectedPeerFingerprint = nil
        heldTailscaleAddress = nil
        identity.disconnect()
        pixelProof?.cancel()
        pixelProof = nil
        penProof?.cancel()
        penProof = nil
        hostProvedPairing = false
        heardFromMac = false
        let completion = pendingTrustCompletion
        pendingTrustCompletion = nil
        clearPrompt()
        completion?(false)
    }

    private func provePairing(on conn: NWConnection) {
        guard let key = nextKey() else { return }
        pixelProof = ViewerProof(key: key, connection: conn, channel: .pixel) { [weak self, weak conn] outcome in
            guard let self, let conn, conn === self.pixelConnection else { return }
            switch outcome {
            case .verified:
                if let address = self.remoteHostIP, ViewerAuth.pairedKey(address) != key {
                    ViewerAuth.foundMac(address, key)
                }
                self.hostProvedPairing = true
                self.openPen()
            case .unanswered:
                self.openPen()
            case .impostor:
                self.fail(conn, ConnectionFacts.unprovenMac, retry: false)
            }
        }
    }

    private func nextKey() -> Data? {
        guard let address = remoteHostIP else { return nil }
        if let key = ViewerAuth.pairedKey(address), !refusedKeys.contains(key) { return key }
        return wantsProof ? ViewerAuth.pairedKeys().first { !refusedKeys.contains($0) } : nil
    }

    /// Dials again with the next key. Each refusal rules one out, so it ends.
    private func tryAnotherPairing() -> Bool {
        if let key = nextKey() { refusedKeys.insert(key) }
        wantsProof = true
        guard nextKey() != nil, lastEndpoint != nil, !isBackgrounded, !awaitingTrust else {
            forgetRefusals()
            return false
        }
        reconnect()
        return true
    }

    private func forgetRefusals() {
        wantsProof = false
        refusedKeys = []
    }

    /// A Mac that wants a proof says nothing until it has answered one, so
    /// anything else means that the pen needn't wait for an answer.
    private func macSpoke() {
        guard !heardFromMac else { return }
        heardFromMac = true
        openPen()
    }

    /// The pen follows the video connection: it proves itself only to a Mac
    /// that asked for a proof there.
    private func openPen() {
        guard let pixelProof else { penReady = openedPen() != nil; return }
        if penConnection == nil, heardFromMac || pixelProof.outcome != nil { startPenConnection() }
        guard let conn = openedPen(), penProof == nil else { return }
        switch pixelProof.outcome {
        case .impostor: return
        case nil: penReady = heardFromMac
        case .unanswered: penReady = true
        case .verified:
            // The answer can arrive after the first picture.
            penReady = false
            penProof = ViewerProof(key: pixelProof.key, connection: conn, channel: .pen) { [weak self, weak conn] outcome in
                guard let self, let conn, conn === self.penConnection else { return }
                self.penReady = outcome == .verified
            }
            penProof?.listen()
        }
    }

    /// Both ports of one flux-host process share a certificate. Without this
    /// connection the Pencil draws over the main one.
    private func openedPen() -> NWConnection? {
        guard let conn = penConnection, conn.state == .ready else { return nil }
        if let leaf = Self.peerFingerprint(on: conn), leaf == connectedPeerFingerprint { return conn }
        penConnection = nil
        penReady = false
        conn.cancel()
        return nil
    }

    // MARK: - Pen flow (stylus)

    /// Open the dedicated pen QUIC connection. Called when the pixel
    /// connection is ready, so Bonjour endpoints are already resolved
    /// to a concrete host we can pair with the pen port.
    private func startPenConnection() {
        penConnection?.cancel()
        penReady = false
        penProof?.cancel()
        penProof = nil

        guard let path = pixelConnection?.currentPath,
              case .hostPort(let host, _)? = path.remoteEndpoint else {
            print("[StreamSession] pen: no resolved host yet — stylus falls back to mouse events")
            return
        }

        let quicOptions = NWProtocolQUIC.Options(alpn: ["flux"])
        quicOptions.isDatagram = true
        quicOptions.maxDatagramFrameSize = 65535
        sec_protocol_options_set_peer_authentication_required(
            quicOptions.securityProtocolOptions,
            false
        )
        ViewerAuth.separate(quicOptions, name: tlsServerName)
        let conn = NWConnection(
            to: .hostPort(host: host, port: .init(integerLiteral: penPort)),
            using: NWParameters(quic: quicOptions)
        )
        penConnection = conn
        conn.stateUpdateHandler = { [weak self, weak conn] newState in
            Task { @MainActor [weak self] in
                guard let self, let conn, conn === self.penConnection else { return }
                switch newState {
                case .ready:
                    self.openPen()
                    print("[StreamSession] pen flow connected (:\(self.penPort))")
                case .failed, .cancelled:
                    self.penReady = false
                default:
                    break
                }
            }
        }
        conn.start(queue: .global(qos: .userInteractive))
    }

    /// True when the active network path is cellular / metered, so the
    /// UI can warn before sending a large clipboard blob.
    public var isExpensivePath: Bool {
        pixelConnection?.currentPath?.isExpensive ?? false
    }
    private var wasExpensivePath = false

    /// One transfer at a time. A peer FIN acknowledges the stream ending,
    /// not whether the foreground Mac application accepted a paste.
    private struct AttachmentTransfer {
        let connection: NWConnection
        let completion: ((Bool) -> Void)?
        var timer: Task<Void, Never>?
        var started = false
    }
    private var attachment: AttachmentTransfer?

    public func sendClipboardBlob(_ blob: ClipboardBlobData, onComplete: ((Bool) -> Void)? = nil) {
        // A paused session still carries files for the picture on a monitor.
        guard attachment == nil, !isBackgrounded, state == .connected, identity.allowsInput,
              !hostBlocksInput, !movedAway,
              isDecodePaused || admitInput(),
              !blob.data.isEmpty, blob.data.count <= ClipboardBlobData.maxBytes,
              blob.filename.utf8.count + blob.uti.utf8.count <= 64 * 1024 - 30,
              let fingerprint = connectedPeerFingerprint,
              case .hostPort(let host, _)? = pixelConnection?.currentPath?.remoteEndpoint else {
            onComplete?(false)
            return
        }

        let options = NWProtocolQUIC.Options(alpn: ["flux"])
        options.isDatagram = false
        sec_protocol_options_set_peer_authentication_required(options.securityProtocolOptions, false)
        ViewerAuth.separate(options)
        let connection = NWConnection(to: .hostPort(host: host, port: .init(integerLiteral: penPort)),
                                      using: NWParameters(quic: options))
        attachment = AttachmentTransfer(connection: connection, completion: onComplete)
        armAttachmentDeadline(connection, after: .seconds(12))
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            DispatchQueue.main.async { [weak self, weak connection] in
                guard let self, let connection, self.attachment?.connection === connection else { return }
                switch state {
                case .ready:
                    guard self.attachment?.started == false else { return }
                    // Both endpoints of one flux-host process share a leaf. Don't
                    // send the file to a replacement process after a host restart.
                    guard Self.peerFingerprint(on: connection) == fingerprint,
                          self.connectedPeerFingerprint == fingerprint, self.identity.allowsInput,
                          !self.hostBlocksInput, !self.movedAway else {
                        self.finishAttachment(connection, success: false)
                        return
                    }
                    var prefix = Data()
                    if self.hostProvedPairing, let key = self.pixelProof?.key {
                        guard let exporter = ViewerAuth.exporter(of: connection) else {
                            self.finishAttachment(connection, success: false)
                            return
                        }
                        prefix = ViewerAuth.filePrefix(proof: ViewerAuth.proof(
                            key: key, role: .viewer, channel: .file, exporter: exporter))
                    }
                    self.attachment?.started = true
                    self.armAttachmentDeadline(connection, after: .seconds(120))
                    self.writeAttachment(blob, prefix: prefix, on: connection)
                case .waiting, .failed, .cancelled:
                    self.finishAttachment(connection, success: false)
                default: break
                }
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
    }

    private func writeAttachment(_ blob: ClipboardBlobData, prefix: Data, on connection: NWConnection) {
        // Bincode framing can copy 50 MiB. Keep it off the UI thread.
        Task { [weak self, weak connection] in
            let payload = await Task.detached(priority: .userInitiated) { prefix + blob.encodeWire() }.value
            guard let self, let connection, self.attachment?.connection === connection else { return }
            connection.send(content: payload, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { [weak self, weak connection] error in
                DispatchQueue.main.async { [weak self, weak connection] in
                    guard let self, let connection, self.attachment?.connection === connection else { return }
                    guard error == nil else {
                        self.finishAttachment(connection, success: false)
                        return
                    }
                    self.waitForAttachmentClose(connection)
                }
            })
        }
    }

    private func waitForAttachmentClose(_ connection: NWConnection) {
        // The flux receiver closes its half after read_to_end. A local
        // contentProcessed alone can still leave bytes queued on the sender.
        armAttachmentDeadline(connection, after: .seconds(15))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) {
            [weak self, weak connection] data, _, complete, error in
            let success = complete && error == nil && data?.isEmpty != false
            DispatchQueue.main.async { [weak self, weak connection] in
                guard let connection else { return }
                self?.finishAttachment(connection, success: success)
            }
        }
    }

    private func armAttachmentDeadline(_ connection: NWConnection, after duration: Duration) {
        attachment?.timer?.cancel()
        attachment?.timer = Task { [weak self, weak connection] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let connection, !Task.isCancelled else { return }
            self?.finishAttachment(connection, success: false)
        }
    }

    public func cancelClipboardTransfer() {
        guard let connection = attachment?.connection else { return }
        finishAttachment(connection, success: false)
    }

    private func finishAttachment(_ connection: NWConnection, success: Bool) {
        guard let active = attachment, active.connection === connection else { return }
        attachment = nil
        active.timer?.cancel()
        connection.stateUpdateHandler = nil
        if success { connection.cancel() } else { connection.forceCancel() }
        active.completion?(success)
    }

    /// Ship one stylus sample on the pen flow; falls back to plain
    /// mouse events (no pressure) when the pen connection is down so
    /// the Pencil always draws something.
    public func sendStylusSample(_ sample: StylusSampleData) {
        let open = admitInput(hint: sample.phase == 1)
        guard gate.admits(sample, open: open, at: ProcessInfo.processInfo.systemUptime),
              identity.allowsInput, !hostBlocksInput else { return }
        // A stroke is input as well, whichever way it travels.
        if !sample.predicted, sample.phase < 3 {
            onViewerInput?(.mouseMove(x: Int32(sample.x), y: Int32(sample.y), absolute: true))
        }
        lastStylus = sample
        transmit(sample)
    }

    private func transmit(_ sample: StylusSampleData) {
        guard identity.allowsInput else { return }
        if penReady, let conn = penConnection {
            conn.send(content: sample.encodeWire(), completion: .idempotent)
            return
        }
        guard !sample.predicted else { return }
        switch sample.phase {
        case 1:
            sendControl(.mouseMove(x: Int32(sample.x), y: Int32(sample.y), absolute: true))
            sendControl(.mouseButton(button: 0, pressed: true))
        case 3, 4:
            sendControl(.mouseButton(button: 0, pressed: false))
        default:
            sendControl(.mouseMove(x: Int32(sample.x), y: Int32(sample.y), absolute: true))
        }
    }

    // MARK: - Control message send

    /// A first responder can still deliver hardware events behind a SwiftUI
    /// overlay. Pending releases always pass, including after display changes.
    func acceptsViewerInput(_ message: ControlMessage) -> Bool {
        let open = admitInput(hint: message.startsAction)
        let admitted = gate.admits(message, open: open, at: ProcessInfo.processInfo.systemUptime)
        if open, !admitted, message.startsAction { staleRefusals &+= 1 }
        // The gate keeps count either way, but nothing leaves for a Mac that
        // has not confirmed its certificate. Owed releases follow when it has.
        // A Mac that blocks input has released everything it held itself.
        return admitted && state == .connected && identity.allowsInput && !hostBlocksInput
    }

    /// What this viewer holds down on the Mac, for the paired Mac to let go of
    /// if the viewer vanishes. A pen stroke is a held left button.
    var heldInput: (buttons: [UInt8], keys: [String]) {
        var buttons: Set<UInt8> = [], keys: [String] = []
        for item in gate.down {
            switch item {
            case .button(let button): buttons.insert(button)
            case .key(let key): keys.append(key)
            case .stroke: buttons.insert(0)
            case .scroll, .gesture: break
            }
        }
        return (buttons.sorted(), keys.sorted())
    }

    /// Every accepted input, before it is sent. Must not send anything itself.
    var onViewerInput: ((ControlMessage) -> Void)?

    /// Returns whether it was sent. A refused action is gone, so keep a draft.
    @discardableResult
    func sendViewerInput(_ message: ControlMessage) -> Bool {
        guard acceptsViewerInput(message) else { return false }
        onViewerInput?(message)
        sendControl(message)
        return true
    }

    /// Serialise `message` to JSON, prepend the 0x02 type byte, and send
    /// it as a QUIC datagram on the existing pixel connection.
    ///
    /// The host ignores unknown datagrams, so this is safe to call even
    /// before flux-host stream implements the control-message handler.
    /// Once a dedicated bidirectional QUIC stream is available on the host
    /// side, swap the datagram send below for a stream write.
    public func sendControl(_ message: ControlMessage) {
        guard let conn = pixelConnection, state == .connected,
              identity.allowsInput || message.configuresOnlyThisViewer else {
            return
        }
        guard let jsonData = message.toJSON() else {
            print("[StreamSession] sendControl: failed to serialise control message")
            return
        }

        // Prepend type byte 0x02 so the host can distinguish control
        // datagrams from video-fragment datagrams (type 0x01).
        var packet = Data([Self.typeControl])
        packet.append(jsonData)

        conn.send(content: packet, completion: .contentProcessed { error in
            if let error = error {
                print("[StreamSession] sendControl send error: \(error)")
            }
        })
    }

    // MARK: - Datagram receive loop

    private nonisolated func receiveNextDatagram(on conn: NWConnection) {
        // Use receive() instead of receiveMessage() — QUIC datagrams
        // (sent via quinn's send_datagram) arrive as unreliable frames,
        // not stream messages. receiveMessage may only fire for stream
        // data. receive() captures both.
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65535) { [weak self] data, _, complete, error in
            guard let self, self.handleReceive(data, complete: complete, error: error, on: conn) else { return }
            self.receiveNextDatagram(on: conn)
        }
    }

    /// Only re-arm an active receive, after releasing the pipeline lock.
    private nonisolated func handleReceive(_ data: Data?, complete: Bool, error: NWError?,
                                           on conn: NWConnection) -> Bool {
        pipeline.withLock { state in
            guard state.receiveConnection === conn else { return false }
            if let error {
                print("[StreamSession] receive error: \(error)")
                Task { @MainActor [weak self] in self?.fail(conn, error: error) }
                return false
            }
            guard let data, !data.isEmpty else {
                guard complete else { return true }
                Task { @MainActor [weak self] in self?.fail(conn, ConnectionFacts.ended) }
                return false
            }
            state.consume(data)
            return true
        }
    }

    // MARK: - Receive pipeline

    private final class ReceivePipeline {
        private weak var owner: StreamSession?
        private var isDecodePaused = false
        private(set) var receiveConnection: NWConnection?
        private let reassembler = FrameReassembler()
        let decoder = HEVCDecoder()
        /// In-flight thumbnail chunk reassembly, keyed by display id.
        private var thumbnailChunks: [UInt32: (generation: UInt32, total: Int, parts: [Int: String])] = [:]

        // Loss recovery: ask the host for a keyframe when the reassembler
        // discards an incomplete frame, instead of showing corruption /
        // freeze until the next interval keyframe. Retried until an IDR.
        private var lastSeenDiscarded: UInt64 = 0

        // Drop-to-live watchdog. The decode chain cannot skip P-frames, so
        // when decoding falls behind arrival the backlog hides inside
        // Network.framework and end-to-end delay grows without bound. We
        // measure lag drift via host frame timestamps (constant clock
        // offset cancels out against the session minimum) and, past the
        // threshold, stop decoding, drain to live, and resync on a fresh
        // keyframe.
        private var lagBaselineUs: Int64?
        private var skippingUntilKeyframe = false
        private static let maxLagMs: Double = 500

        // Host-side FrameTiming correlation. The host (flux-stream, only
        // when FLUX_FRAME_TIMING is set) sends a FrameTiming control message
        // per frame; we stash it keyed by capture_us — which equals the
        // frame's capture timestamp_us carried in the video packet header /
        // ReassembledFrame.timestampUs — then look it up when that frame is
        // displayed to break the latency down by host stage.
        //
        // Bounded to the most recent entries; lossy QUIC datagrams
        // mean some timing messages or frames go missing, so eviction is
        // by age (insertion order) rather than exact pairing.
        private struct HostFrameTiming {
            let encodeDoneUs: UInt64
            let sentUs: UInt64
        }
        private var frameTimings: [UInt64: HostFrameTiming] = [:]
        private var frameTimingOrder: [UInt64] = []   // capture_us, oldest first
        private static let maxFrameTimings = 240       // ~2 s at 120 fps
        /// Rolling host PD / queue, exponentially smoothed. Flushed to the
        /// @Published stats only on change of the displayed frame so the HUD
        /// doesn't churn the main actor.
        private var rollingHostPdMs: Double?
        private var rollingHostQueueMs: Double?
        /// Require this many CONSECUTIVE over-threshold frames before
        /// dropping to live, so a single anomalous timestamp (e.g. a host
        /// idle re-emit) can't trigger a spurious keyframe storm on an
        /// otherwise-healthy stream. See RFC-0009 #1 (defense in depth).
        private var consecutiveLaggedFrames = 0
        private static let lagTripCount = 3

        /// Single-flight limit for ALL keyframe requests (loss detector +
        /// lag watchdog): once one is sent, no other goes out until a
        /// keyframe arrives (this resets to 0) or the timeout passes
        /// (max(1 s, 3 x RTT)), so a slow IDR isn't re-requested while it
        /// is still arriving.
        private var nextKeyframeRequestTime: TimeInterval = 0
        private var keyframeInFlight: Bool {
            nextKeyframeRequestTime > ProcessInfo.processInfo.systemUptime
        }
        /// True when the current skip-to-keyframe was started by the lag
        /// watchdog (as opposed to loss / decode error / unpause), which is
        /// the only case where a still-lagged keyframe means standing delay.
        private var skipCausedByLag = false
        var receiveRttMs: UInt32 = 0

        // Stats accumulated on the receive queue and flushed to the
        // @Published struct at ~2 Hz — a per-datagram MainActor hop (450/s
        // at 5 Mbps) is real overhead on the path that must outrun the
        // network.
        private var pendingRecvBytes: UInt64 = 0
        private var pendingRecvCount: UInt64 = 0
        private var lastStatsFlush: CFAbsoluteTime = 0

        /// Monotonic, under the pipeline lock. Includes control traffic when video is paused.
        var lastReceiveTime: TimeInterval = 0
        private var lastFragmentTime: TimeInterval = 0
        private var lastDecodeTime: TimeInterval = 0
        private var lastKeyframeRequest: TimeInterval = 0

        /// Part of a frame arrived since `probe` and the rest is still coming.
        /// Whole frames that never get presented are not an answer.
        func isAnswering(since probe: TimeInterval, now: TimeInterval) -> Bool {
            lastFragmentTime > probe && now - lastFragmentTime < PictureFreshness.answer && lastDecodeTime < probe
        }

        /// Ask for a frame to prove the picture current. This is outside the
        /// loss-recovery gate, but a recovery request just sent also serves:
        /// the host ignores a second one within 250 ms.
        func probePicture() {
            let now = ProcessInfo.processInfo.systemUptime
            guard let conn = receiveConnection, !isDecodePaused, now - lastKeyframeRequest >= 0.25 else { return }
            lastKeyframeRequest = now
            sendReceiveControl(.requestKeyframe, on: conn)
        }

        private var receiveBytes: UInt64 = 0
        private var lastFeedbackBytes: UInt64 = 0
        private var lastFeedbackDiscarded: UInt64 = 0
        private var lastFeedbackFrames: UInt64 = 0
        private var lastFeedbackFragments: UInt64 = 0
        private var lastFeedbackLostFragments: UInt64 = 0
        private var lastFeedbackTime: TimeInterval = 0
        /// Raw counter deltas for the last few 250 ms feedback slots. Loss
        /// ratios are computed over this ~1 s window so a window of 4 frames
        /// can't swing between 0 % and 100 %.
        private struct FeedbackSlot {
            var delivered: UInt64 = 0
            var discards: UInt64 = 0
            var fragments: UInt64 = 0
            var lostFragments: UInt64 = 0
        }
        private static let feedbackWindowSlots = 4
        private var feedbackSlots: [FeedbackSlot] = []
        private var lastReportedLossPct: Float = 0
        private var lastReportedRawLossPct: Float = 0


        // Snapshot the source before leaving the lock. Recheck it on main
        // because a reconnect can retire this generation while work is queued.
        private func publish(_ update: @escaping @MainActor @Sendable (StreamSession) -> Void) {
            Task { @MainActor [weak owner, weak conn = receiveConnection] in
                guard let owner, let conn, owner.pixelConnection === conn else { return }
                update(owner)
            }
        }

        func start(_ conn: NWConnection, owner: StreamSession) {
            self.owner = owner
            receiveConnection = conn
            lastReceiveTime = ProcessInfo.processInfo.systemUptime
            lastStatsFlush = 0
            pendingRecvBytes = 0
            pendingRecvCount = 0
            thumbnailChunks.removeAll()
            lastFeedbackBytes = receiveBytes
            lastFeedbackDiscarded = reassembler.discarded
            lastFeedbackFrames = reassembler.delivered
            lastFeedbackFragments = reassembler.totalDataFragments
            lastFeedbackLostFragments = reassembler.lostDataFragments
            lastFeedbackTime = ProcessInfo.processInfo.systemUptime
            feedbackSlots.removeAll()
            lastReportedLossPct = 0
            lastReportedRawLossPct = 0
            // Advertise FEC support before starting to drain the first IDR.
            sendReceiveControl(.qualityFeedback(rttMs: receiveRttMs, lossPct: 0,
                                               bandwidthKbps: 0, rawLossPct: 0), on: conn)
        }

        func stop() {
            decoder.onDecodedFrame = nil
            receiveConnection = nil
            receiveRttMs = 0
            nextKeyframeRequestTime = 0
        }

        func setPaused(_ paused: Bool) {
            isDecodePaused = paused
            guard !paused else { return }
            // Resync after skipping P-frames during pause.
            skippingUntilKeyframe = true
            consecutiveLaggedFrames = 0
            requestKeyframe()
        }

        func recover() {
            reassembler.expireStalledFrames(timeout: FrameReassembler.recoveryTimeout(rttMs: receiveRttMs))
            requestKeyframeIfLossDetected()
            if skippingUntilKeyframe && !isDecodePaused { requestKeyframe() }
        }

        func reset() {
            decoder.reset()
            reassembler.reset()
            lagBaselineUs = nil
            skippingUntilKeyframe = false
            skipCausedByLag = false
            nextKeyframeRequestTime = 0
            lastSeenDiscarded = reassembler.discarded
            consecutiveLaggedFrames = 0
            frameTimings.removeAll()
            frameTimingOrder.removeAll()
            rollingHostPdMs = nil
            rollingHostQueueMs = nil
        }

        /// Store one host FrameTiming, keyed by capture_us, with age-bounded
        /// eviction. Runs on the receive queue.
        private func storeFrameTiming(captureUs: UInt64, encodeDoneUs: UInt64, sentUs: UInt64) {
            if frameTimings[captureUs] == nil {
                frameTimingOrder.append(captureUs)
            }
            frameTimings[captureUs] = HostFrameTiming(encodeDoneUs: encodeDoneUs, sentUs: sentUs)
            while frameTimingOrder.count > Self.maxFrameTimings {
                let oldest = frameTimingOrder.removeFirst()
                frameTimings.removeValue(forKey: oldest)
            }
        }

        /// Correlate the displayed frame's capture timestamp with a stored
        /// host FrameTiming and fold the host PD / queue split into the
        /// rolling values. Returns true if a matching timing was found (so
        /// the HUD breakdown becomes available). Runs on the receive queue.
        @discardableResult
        private func correlateHostTiming(captureUs: UInt64) -> Bool {
            guard let t = frameTimings[captureUs] else { return false }
            // Host-monotonic µs from the same clock: differences are valid
            // even though the host clock base differs from ours. Guard
            // against a non-monotonic pair (clock glitch / reordered fields)
            // producing a negative span.
            let pdMs    = t.encodeDoneUs >= captureUs
                ? Double(t.encodeDoneUs &- captureUs) / 1000.0 : 0
            let queueMs = t.sentUs >= t.encodeDoneUs
                ? Double(t.sentUs &- t.encodeDoneUs) / 1000.0 : 0

            // Light EMA so the HUD reads a stable number, not per-frame jitter.
            let alpha = 0.2
            rollingHostPdMs    = rollingHostPdMs.map    { $0 * (1 - alpha) + pdMs * alpha }    ?? pdMs
            rollingHostQueueMs = rollingHostQueueMs.map { $0 * (1 - alpha) + queueMs * alpha } ?? queueMs

            // Drop the consumed entry (and anything older — those frames are
            // already on screen or were dropped) to keep the map small.
            if let idx = frameTimingOrder.firstIndex(of: captureUs) {
                for key in frameTimingOrder[...idx] { frameTimings.removeValue(forKey: key) }
                frameTimingOrder.removeSubrange(...idx)
            } else {
                frameTimings.removeValue(forKey: captureUs)
            }

            let pd = rollingHostPdMs
            let queue = rollingHostQueueMs
            publish { session in
                session.stats.hostPdMs = pd
                session.stats.hostQueueMs = queue
            }
            return true
        }

        /// Decode a reassembled frame, unless we've fallen behind live —
        /// then drain without decoding until the next keyframe so delay
        /// stays bounded instead of compounding.
        private func handleCompletedFrame(_ frame: FrameReassembler.ReassembledFrame) {
            // Correlate host timing for this frame (no-op unless the host is
            // emitting FrameTiming). frame.timestampUs IS the capture_us key.
            correlateHostTiming(captureUs: frame.timestampUs)

            if isDecodePaused { return }
            if frame.isKeyframe {
                nextKeyframeRequestTime = 0
            }

            // Monotonic clock: CFAbsoluteTime is wall time and NTP steps
            // would permanently poison the lag baseline (a backwards step
            // ratchets the minimum down → every later frame reads as lagged
            // → endless resync slideshow).
            let nowUs = Int64(CACurrentMediaTime() * 1_000_000)
            let offset = nowUs &- Int64(bitPattern: UInt64(frame.timestampUs))

            // Track the session-minimum offset as the "zero lag" baseline;
            // clock bases differ between host and viewer but the offset is
            // constant, so growth above the minimum is pure queueing delay.
            if let base = lagBaselineUs {
                if offset < base { lagBaselineUs = offset }
                // A wildly different offset (> 60 s either way) means the
                // host's timestamp base changed (pipeline restart on the
                // legacy path) — re-baseline rather than skip forever.
                if abs(offset - base) > 60_000_000 { lagBaselineUs = offset }
            } else {
                lagBaselineUs = offset
            }
            let lagMs = Double(offset - (lagBaselineUs ?? offset)) / 1000.0

            if skippingUntilKeyframe {
                if frame.isKeyframe {
                    skippingUntilKeyframe = false
                    consecutiveLaggedFrames = 0
                    let lagInitiated = skipCausedByLag
                    skipCausedByLag = false
                    // If a lag-initiated drain finished and lag STILL exceeds
                    // the threshold, it's standing transport delay (path
                    // change, bufferbloat), not decoder queueing — re-anchor
                    // the baseline instead of resyncing forever. A loss
                    // recovery keyframe is late only because the IDR itself
                    // is big, so it must not re-anchor to that elevated delay.
                    if lagInitiated && lagMs > Self.maxLagMs {
                        lagBaselineUs = offset
                        print("[StreamSession] re-anchored lag baseline (+\(Int(lagMs)) ms standing delay)")
                    } else {
                        print("[StreamSession] resynced to live on keyframe (lag was \(Int(lagMs)) ms)")
                    }
                } else {
                    return // draining to live — skip decode entirely
                }
            } else if lagMs > Self.maxLagMs && !keyframeInFlight {
                // Only drop to live after several consecutive lagged frames:
                // a lone bad timestamp shouldn't storm the host. Not while a
                // requested keyframe is still in flight: its burst is what
                // queues the frames behind it, and another request would
                // only start the next burst.
                consecutiveLaggedFrames += 1
                if consecutiveLaggedFrames >= Self.lagTripCount {
                    skippingUntilKeyframe = !frame.isKeyframe
                    skipCausedByLag = skippingUntilKeyframe
                    print("[StreamSession] \(Int(lagMs)) ms behind live (\(consecutiveLaggedFrames)×) — dropping to live, requesting keyframe")
                    requestKeyframe()
                    if skippingUntilKeyframe { return }
                }
            } else {
                consecutiveLaggedFrames = 0
            }

            do {
                lastDecodeTime = lastReceiveTime
                try decoder.decode(annexB: frame.data, timestampUs: frame.timestampUs)
            } catch {
                print("[StreamSession] decode error: \(error)")
                skippingUntilKeyframe = true
                requestKeyframe()
            }
        }

        /// Check before decoding the next frame: its references may include
        /// a partially or wholly lost predecessor. Called under the pipeline lock.
        private func requestKeyframeIfLossDetected(recoveredByKeyframe: Bool = false) {
            let discarded = reassembler.discarded
            guard discarded > lastSeenDiscarded else { return }
            lastSeenDiscarded = discarded
            guard !recoveredByKeyframe else { return }
            skippingUntilKeyframe = true
            print("[StreamSession] frame lost (discards=\(discarded), FEC recoveries=\(reassembler.recovered)) — requesting keyframe")
            requestKeyframe()
        }

        /// One single-flight gate for loss, decode errors and the lag
        /// watchdog. The receive timer retries (after the timeout) even
        /// when the host sends no more video.
        /// Called under the pipeline lock.
        private func requestKeyframe() {
            let now = ProcessInfo.processInfo.systemUptime
            guard let conn = receiveConnection, now >= nextKeyframeRequestTime else { return }
            sendReceiveControl(.requestKeyframe, on: conn)
            lastKeyframeRequest = now
            nextKeyframeRequestTime = now + max(1.0, 3.0 * Double(receiveRttMs) / 1000.0)
        }

        /// Receive-side counters and actual elapsed time avoid HUD flush lag
        /// and the old datagram/delivered-frame baseline mismatch on reconnect.
        func sendQualityFeedback(on conn: NWConnection) {
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = max(0.001, now - lastFeedbackTime)
            let dBytes = receiveBytes &- lastFeedbackBytes
            let dDelivered = reassembler.delivered &- lastFeedbackFrames
            let dDiscards = reassembler.discarded &- lastFeedbackDiscarded
            let dFragments = reassembler.totalDataFragments &- lastFeedbackFragments
            let dLostFragments = reassembler.lostDataFragments &- lastFeedbackLostFragments
            lastFeedbackTime = now
            lastFeedbackBytes = receiveBytes
            lastFeedbackFrames = reassembler.delivered
            lastFeedbackDiscarded = reassembler.discarded
            lastFeedbackFragments = reassembler.totalDataFragments
            lastFeedbackLostFragments = reassembler.lostDataFragments
            feedbackSlots.append(FeedbackSlot(delivered: dDelivered, discards: dDiscards,
                                              fragments: dFragments, lostFragments: dLostFragments))
            if feedbackSlots.count > Self.feedbackWindowSlots {
                feedbackSlots.removeFirst(feedbackSlots.count - Self.feedbackWindowSlots)
            }
            let wDelivered = feedbackSlots.reduce(0) { $0 + $1.delivered }
            let wDiscards = feedbackSlots.reduce(0) { $0 + $1.discards }
            let wFragments = feedbackSlots.reduce(0) { $0 + $1.fragments }
            let wLost = feedbackSlots.reduce(0) { $0 + $1.lostFragments }
            // No traffic at all in the window: carry the last values rather
            // than fabricating a clean (0 %) or total (100 %) loss report.
            if wDiscards + wDelivered > 0 {
                lastReportedLossPct = Float(wDiscards) / Float(wDiscards + wDelivered) * 100
            }
            if wFragments > 0 {
                lastReportedRawLossPct = Float(wLost) / Float(wFragments) * 100
            }
            let lossPct = lastReportedLossPct
            let rawLossPct = lastReportedRawLossPct
            let kbps = min(Double(UInt32.max), Double(dBytes) * 8 / elapsed / 1000)
            sendReceiveControl(.qualityFeedback(rttMs: receiveRttMs, lossPct: lossPct,
                                               bandwidthKbps: UInt32(kbps), rawLossPct: rawLossPct), on: conn)
        }

        private func sendReceiveControl(_ message: ControlMessage, on conn: NWConnection) {
            guard let json = message.toJSON() else { return }
            var packet = Data([StreamSession.typeControl])
            packet.append(json)
            conn.send(content: packet, completion: .contentProcessed { error in
                if let error { print("[StreamSession] receive control send error: \(error)") }
            })
        }

        func consume(_ data: Data) {
            // Accumulate on the receive queue; flush to @Published at
            // ~2 Hz instead of hopping to the main actor per datagram.
            lastReceiveTime = ProcessInfo.processInfo.systemUptime
            pendingRecvBytes &+= UInt64(data.count)
            pendingRecvCount &+= 1
            receiveBytes &+= UInt64(data.count)
            let nowAbs = CFAbsoluteTimeGetCurrent()
            if nowAbs - lastStatsFlush >= 0.5 {
                lastStatsFlush = nowAbs
                let bytes = pendingRecvBytes
                let count = pendingRecvCount
                pendingRecvBytes = 0
                pendingRecvCount = 0
                publish { session in
                    // A handshake alone can succeed repeatedly on a dead stream.
                    session.reconnectDelay = 0.5
                    session.stats.framesReceived += count
                    session.stats.bytesReceived += bytes
                }
            }

            // Dispatch by type byte: 0x01 = video, 0x02 = control JSON.
            let typeByte = data[data.startIndex]
            if typeByte == StreamSession.typeControl {
                // Strip the type byte and handle the JSON payload.
                let json = data.dropFirst()
                handleIncomingControl(Data(json))
            } else {
                // Video fragment — pass full datagram (including type byte)
                // to the reassembler.
                // Serialised against resetDecodePipeline() (main thread).
                lastFragmentTime = lastReceiveTime
                let frame = reassembler.push(data)
                requestKeyframeIfLossDetected(recoveredByKeyframe: frame?.isKeyframe ?? false)
                if let frame {
                    handleCompletedFrame(frame)
                }
            }
        }

        // MARK: - Incoming control message dispatch

        /// Parse a raw JSON payload received from the host and update published
        /// state or invoke callbacks as appropriate.
        private func handleIncomingControl(_ data: Data) {
            // Try the unit-variant fast path first.
            if let str = String(data: data, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
               str == "\"ExecutePasteShortcut\"" {
                // Unexpected direction — host should not send this. Ignore.
                return
            }

            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let (key, value) = obj.first else {
                print("[StreamSession] handleIncomingControl: could not parse JSON")
                return
            }

            switch key {
            case "Welcome":
                guard let fields = value as? [String: Any] else { return }
                // canvas_width/height are inside the "layout" sub-object.
                let layout = fields["layout"] as? [String: Any]
                let cw = (layout?["canvas_width"]  as? CGFloat) ?? (fields["canvas_width"]  as? CGFloat) ?? 0
                let ch = (layout?["canvas_height"] as? CGFloat) ?? (fields["canvas_height"] as? CGFloat) ?? 0
                let gestures = fields["trackpad_gestures"] as? Bool ?? false
                let fps = fields["fps"] as? Int
                let bitrate = fields["bitrate_kbps"] as? Int
                let dimension = fields["max_dimension"] as? Int ?? 0
                let address = fields["host_tailscale_ip"] as? String
                let displays = (fields["available_displays"] as? [[String: Any]])?.compactMap { d -> DisplayInfo? in
                    guard let id = d["id"] as? UInt32,
                          let w = d["width"] as? Int,
                          let h = d["height"] as? Int else { return nil }
                    let scale = (d["scale_factor"] as? Double).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                    return DisplayInfo(id: id, name: d["name"] as? String ?? "", width: w, height: h, scale: scale)
                }
                let regions = (layout?["displays"] as? [[String: Any]] ?? []).compactMap(CanvasRegion.init)
                publish { session in
                    session.macSpoke()
                    session.trackpadGestures = gestures
                    if cw > 0 && ch > 0 {
                        session.canvasSize = CGSize(width: cw, height: ch)
                    }
                    if let displays { session.availableDisplays = displays }
                    if session.canvasRegions != regions { session.canvasRegions = regions }
                    // Two-way settings: adopt the host's current settings into
                    // the picker (the host is the source of truth). Only when
                    // the host actually reports them — older hosts omit them.
                    if session.persistsStreamSettings, let hostFps = fps,
                       session.storesWelcome?(hostFps, dimension) ?? true {
                        UserDefaults.standard.set(hostFps, forKey: "stream.fps")
                        if let hostBitrate = bitrate {
                            UserDefaults.standard.set(hostBitrate, forKey: "stream.bitrateKbps")
                        }
                        // null/absent max_dimension = native (0 in the picker).
                        UserDefaults.standard.set(
                            dimension, forKey: "stream.maxDimension")
                    }
                    // The host's Tailscale address (if Tailscale is up) — save
                    // it so the app can reconnect off-LAN (e.g. cellular)
                    // without manual entry. Bonjour can't reach the tailnet, so
                    // this Welcome field is the only way the viewer learns it.
                    if let tsIP = address, !tsIP.isEmpty {
                        session.heldTailscaleAddress = tsIP
                        session.identityChanged()
                    }
                }

            case "ClipboardSync":
                guard let fields = value as? [String: Any],
                      let content = fields["content"] as? [String: Any],
                      let text    = content["Text"] as? String else { return }
                publish { session in
                    guard session.identity.allowsInput else { return }
                    session.onClipboardSync?(text)
                }

            case "Pong":
                guard let fields = value as? [String: Any],
                      let nonce  = fields["nonce"] as? UInt64 else { return }
                let hostUs = fields["host_us"] as? UInt64
                let received = lastReceiveTime
                publish { session in
                    session.handlePong(nonce, hostUs: hostUs, received: received)
                }

            case "ViewerAuthResult":
                guard let answer = ViewerAuth.answer(in: Data([0x02]) + data) else { return }
                publish { session in
                    session.pixelProof?.receive(answer)
                }

            case "FrameTiming":
                // Host timing breakdown (only when FLUX_FRAME_TIMING is set
                // on the host). Stash keyed by capture_us; correlated when
                // the matching frame is displayed in handleCompletedFrame.
                guard let fields = value as? [String: Any],
                      let captureUs    = fields["capture_us"]     as? UInt64,
                      let encodeDoneUs = fields["encode_done_us"] as? UInt64,
                      let sentUs       = fields["sent_us"]        as? UInt64 else { return }
                storeFrameTiming(captureUs: captureUs,
                                 encodeDoneUs: encodeDoneUs, sentUs: sentUs)

            case "DisplayThumbnailChunk":
                guard let fields = value as? [String: Any],
                      let displayId  = fields["display_id"] as? UInt32,
                      let generation = fields["generation"] as? UInt32,
                      let seq        = fields["seq"] as? Int,
                      let total      = fields["total"] as? Int,
                      let dataB64    = fields["data_b64"] as? String,
                      total > 0, seq >= 0, seq < total else { return }
                handleThumbnailChunk(
                    displayId: displayId, generation: generation,
                    seq: seq, total: total, dataB64: dataB64
                )

            default:
                print("[StreamSession] handleIncomingControl: unhandled message type '\(key)'")
            }
        }

        /// Reassemble one display-thumbnail chunk; when all chunks of a
        /// generation have arrived, decode the JPEG and publish it.
        /// Datagrams are lossy — an incomplete generation just sits until
        /// the next sweep supersedes it. Runs on the receive queue.
        private func handleThumbnailChunk(
            displayId: UInt32, generation: UInt32, seq: Int, total: Int, dataB64: String
        ) {
            var entry = thumbnailChunks[displayId]
                ?? (generation: generation, total: total, parts: [:])
            if entry.generation != generation || entry.total != total {
                // Stale chunk from an older sweep, or a fresh sweep
                // superseding a partial one — keep only the newest.
                if generation < entry.generation { return }
                entry = (generation: generation, total: total, parts: [:])
            }
            entry.parts[seq] = dataB64
            if entry.parts.count < total {
                thumbnailChunks[displayId] = entry
                return
            }
            thumbnailChunks[displayId] = nil

            let joined = (0..<total).compactMap { entry.parts[$0] }.joined()
            guard let jpeg = Data(base64Encoded: joined),
                  let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                print("[StreamSession] thumbnail decode failed for display \(displayId)")
                return
            }
            publish { session in
                session.displayThumbnails[displayId] = image
            }
        }
    }

#if canImport(UIKit)
    // MARK: - Thumbnail generation

    private nonisolated static let thumbnailCIContext = CIContext(options: [.useSoftwareRenderer: false])
    private nonisolated static func thumbnailFromPixelBuffer(_ pb: CVPixelBuffer) -> UIImage? {
        // Cached CIContext (creating one per call sets up a Metal
        // pipeline each time) and render at minimap scale instead of
        // full stream resolution (a 4K BGRA render is ~33 MB a tick).
        var ciImage = CIImage(cvPixelBuffer: pb)
        let targetWidth: CGFloat = 320
        let scale = targetWidth / max(ciImage.extent.width, 1)
        if scale < 1 {
            ciImage = ciImage.transformed(by: .init(scaleX: scale, y: scale))
        }
        guard let cgImage = thumbnailCIContext.createCGImage(ciImage, from: ciImage.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
#endif

    // MARK: - TLS certificate helpers

    /// Read only the presented leaf, never a saved pin or discovery hint.
    private static func peerFingerprint(on conn: NWConnection) -> String? {
        guard let metadata = conn.metadata(definition: NWProtocolQUIC.definition)
                as? NWProtocolQUIC.Metadata else { return nil }
        var fingerprint: String?
        sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) { certificate in
            guard fingerprint == nil else { return }
            let leaf = sec_certificate_copy_ref(certificate).takeRetainedValue()
            let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
            fingerprint = digest.map { String(format: "%02x", $0) }.joined()
        }
        return fingerprint
    }
}

// MARK: - Supporting types

extension ControlMessage {
    /// Requests about the picture this viewer receives. Everything else, and
    /// any message added later, waits for the Mac to be verified.
    var configuresOnlyThisViewer: Bool {
        switch self {
        case .ping, .pong, .requestKeyframe, .qualityFeedback, .setActiveDisplay,
             .setStreamSettings, .requestDisplayThumbnails, .setVideoPaused: true
        default: false
        }
    }
}

/// A display available on the host, as reported in the Welcome message.
public struct DisplayInfo: Identifiable, Equatable {
    public let id: UInt32
    public let name: String
    public let width: Int
    public let height: Int
    /// Pixels per Mac point. nil when the host did not report it.
    public let scale: Double?

    public init(id: UInt32, name: String = "", width: Int, height: Int, scale: Double? = nil) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.scale = scale
    }
}

/// One display's rectangle in a combined picture, in canvas pixels.
public struct CanvasRegion: Equatable, Sendable {
    public let id: UInt32
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    init?(_ fields: [String: Any]) {
        guard let id = fields["id"] as? UInt32, let x = fields["x"] as? Int, let y = fields["y"] as? Int,
              let width = fields["width"] as? Int, let height = fields["height"] as? Int,
              width > 0, height > 0 else { return nil }
        (self.id, self.x, self.y, self.width, self.height) = (id, x, y, width, height)
    }
}
