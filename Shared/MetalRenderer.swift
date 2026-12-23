// MetalRenderer.swift — render decoded CVPixelBuffers to a CAMetalLayer.
//
// Presentation uses:
//   - CAMetalLayer with maximumDrawableCount = 2 (third drawable costs
//     a full frame of latency)
//   - present on decode from a serial render queue, without a main-thread
//     display-link tick before the compositor's own vsync
//
// The input is a CVPixelBuffer (BGRA) from the VTDecompressionSession.
// We create a Metal texture from it and blit to the drawable.

import Foundation
import Metal
import MetalKit
import CoreVideo
import QuartzCore
import VideoToolbox

/// A SwiftUI-compatible Metal view that displays decoded video frames.
/// Call `enqueue(_:)` from any thread; a serial render queue presents
/// the latest frame without blocking input or the decode callback.
public final class MetalRenderer {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let textureCache: CVMetalTextureCache
    public let metalLayer: CAMetalLayer

    /// One latest-frame slot, rather than one queued closure per frame.
    private var pendingBuffer: CVPixelBuffer?
    private var pendingCaptureUs: UInt64 = 0
    private let lock = NSLock()

    private var presentationScheduled = false
    private var stopped = false
    /// The layer's drawable size, and whether a new one is on its way.
    private var canvas = CGSize.zero
    private var resizing = false
    private let renderQueue = DispatchQueue(label: "fastport.video.render", qos: .userInteractive)
    private let inFlight = DispatchSemaphore(value: 2)

    /// The capture time of a frame that was on the glass, and when. Called on
    /// a Metal thread. Set before the first `enqueue`. A dropped drawable
    /// reports nothing.
    public var onPresented: (@Sendable (_ captureUs: UInt64, _ time: TimeInterval) -> Void)?
    /// Set both before the first frame. Called once, off the main thread,
    /// when a frame has been drawn.
    var onFirstPicture: (@Sendable () -> Void)?
    var keepsPicture = false
    private var submitted: CVPixelBuffer?

    public init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            return nil
        }
        self.device = device
        self.commandQueue = queue

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(
            kCFAllocatorDefault,
            nil,
            device,
            nil,
            &cache
        ) == kCVReturnSuccess, let cache = cache else {
            return nil
        }
        self.textureCache = cache

        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false  // must be false for blit encoder copy
        layer.maximumDrawableCount = 2 // Third drawable = +1 frame latency
        layer.contentsGravity = .resizeAspect
        layer.allowsNextDrawableTimeout = true
        #if os(macOS)
        layer.displaySyncEnabled = true
        #endif
        self.metalLayer = layer
    }

    /// Enqueue a decoded frame for immediate off-main presentation.
    /// Thread-safe; called from the decode callback.
    public func enqueue(_ pixelBuffer: CVPixelBuffer, captureUs: UInt64 = 0) {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        pendingBuffer = pixelBuffer
        pendingCaptureUs = captureUs
        lock.unlock()
        presentIfNeeded()
    }

    /// Stop accepting frames when the hosting view is removed. A blocked
    /// drawable acquisition can finish on the render queue after teardown.
    public func stop() {
        lock.lock()
        stopped = true
        pendingBuffer = nil
        lock.unlock()
    }

    /// Stop presenting, then hand out the frame the layer keeps showing.
    func freeze(_ done: @escaping @Sendable (CGImage?) -> Void) {
        stop()
        renderQueue.async { [self] in
            var image: CGImage?
            if let submitted { VTCreateCGImageFromCVPixelBuffer(submitted, options: nil, imageOut: &image) }
            submitted = nil
            // The layer shows the frame's values as they are. The image comes
            // labelled as video, which would be drawn a little lighter.
            let screen = CGColorSpace(name: CGColorSpace.sRGB)
            done(screen.flatMap { image?.copy(colorSpace: $0) } ?? image)
        }
    }

    /// Schedule at most one drain, even if the GPU or drawable is busy.
    public func presentIfNeeded() {
        lock.lock()
        guard pendingBuffer != nil, !presentationScheduled, !resizing else {
            lock.unlock()
            return
        }
        presentationScheduled = true
        lock.unlock()
        renderQueue.async { [weak self] in self?.drainPendingFrames() }
    }

    /// Call on the main thread, like every change to the layer. A transaction
    /// committed on the render queue also lays out whatever UIKit has pending,
    /// such as the keyboard's window, and UIKit ends the app for that.
    public func setFrame(_ frame: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = frame
        CATransaction.commit()
    }

    /// Keeps the frame, unless a newer one arrives, until the layer fits it.
    private func resize(for pb: CVPixelBuffer, captureUs: UInt64, to size: CGSize) {
        lock.lock()
        if pendingBuffer == nil, !stopped {
            pendingBuffer = pb
            pendingCaptureUs = captureUs
        }
        resizing = true
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.metalLayer.drawableSize = size
            CATransaction.commit()
            self.lock.lock()
            self.canvas = size
            self.resizing = false
            self.lock.unlock()
            self.presentIfNeeded()
        }
    }

    private func drainPendingFrames() {
        while true {
            // Do not consume the latest-frame slot until GPU capacity is
            // available. The decode callback can replace it while we wait.
            inFlight.wait()
            lock.lock()
            guard let pb = pendingBuffer, !resizing else {
                presentationScheduled = false
                lock.unlock()
                inFlight.signal()
                return
            }
            pendingBuffer = nil
            let captureUs = pendingCaptureUs, canvas = canvas
            lock.unlock()
            let size = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
            if size == canvas {
                autoreleasepool { render(pb, captureUs: captureUs) }
            } else {
                inFlight.signal()
                resize(for: pb, captureUs: captureUs, to: size)
            }
        }
    }

    private func render(_ pb: CVPixelBuffer, captureUs: UInt64) {
        var submitted = false
        defer { if !submitted { inFlight.signal() } }

        let width = CVPixelBufferGetWidth(pb)
        let height = CVPixelBufferGetHeight(pb)

        // Create a Metal texture from the CVPixelBuffer.
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pb,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &cvTexture
        )
        guard status == kCVReturnSuccess,
              let cvTexture = cvTexture,
              let sourceTexture = CVMetalTextureGetTexture(cvTexture) else {
            return
        }

        guard let drawable = metalLayer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let blitEncoder = commandBuffer.makeBlitCommandEncoder() else {
            return
        }

        // Blit from the source texture (decoded frame) to the drawable.
        let sourceSize = MTLSizeMake(
            min(sourceTexture.width, drawable.texture.width),
            min(sourceTexture.height, drawable.texture.height),
            1
        )
        blitEncoder.copy(
            from: sourceTexture,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOriginMake(0, 0, 0),
            sourceSize: sourceSize,
            to: drawable.texture,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOriginMake(0, 0, 0)
        )
        blitEncoder.endEncoding()
        // Metal retains its texture, but not the CVMetalTexture wrapper
        // or pixel buffer. Keep both alive until the blit has finished.
        let slots = inFlight
        let cache = textureCache
        commandBuffer.addCompletedHandler { [pb, cvTexture] _ in
            withExtendedLifetime((pb, cvTexture)) {
                CVMetalTextureCacheFlush(cache, 0)
            }
            slots.signal()
        }
        if let onPresented {
            #if targetEnvironment(simulator)
            // The simulator has no presentation times.
            commandBuffer.addCompletedHandler { buffer in
                if buffer.status == .completed { onPresented(captureUs, ProcessInfo.processInfo.systemUptime) }
            }
            #else
            drawable.addPresentedHandler { drawable in
                if drawable.presentedTime > 0 { onPresented(captureUs, drawable.presentedTime) }
            }
            #endif
        }
        if let first = onFirstPicture {
            onFirstPicture = nil
            commandBuffer.addCompletedHandler { _ in first() }
        }
        if keepsPicture { self.submitted = pb }
        commandBuffer.present(drawable)
        submitted = true
        commandBuffer.commit()
    }
}
