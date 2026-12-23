import Foundation
import ObjectiveC
import QuartzCore
import CoreVideo

/// UIKit ends the app when a transaction committed on another thread happens to
/// lay out its windows. So the renderer may draw on its own queue, but must not
/// commit there or change the layer.
private final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Int] = [:]
    func add(_ name: String) { lock.withLock { values[name, default: 0] += 1 } }
    subscript(_ name: String) -> Int { lock.withLock { values[name] ?? 0 } }
}

private let tally = Tally()

private func note(_ name: String) { tally.add("\(name) \(Thread.isMainThread ? "on" : "off") main") }

private func watch() {
    let commit = class_getClassMethod(CATransaction.self, #selector(CATransaction.commit))!
    typealias Commit = @convention(c) (AnyObject, Selector) -> Void
    let oldCommit = unsafeBitCast(method_getImplementation(commit), to: Commit.self)
    let newCommit: @convention(block) (AnyObject) -> Void = { note("commit"); oldCommit($0, #selector(CATransaction.commit)) }
    method_setImplementation(commit, imp_implementationWithBlock(newCommit))

    let selector = #selector(setter: CAMetalLayer.drawableSize)
    let size = class_getInstanceMethod(CAMetalLayer.self, selector)!
    typealias Size = @convention(c) (AnyObject, Selector, CGSize) -> Void
    let oldSize = unsafeBitCast(method_getImplementation(size), to: Size.self)
    let newSize: @convention(block) (AnyObject, CGSize) -> Void = { note("size"); oldSize($0, selector, $1) }
    method_setImplementation(size, imp_implementationWithBlock(newSize))
}

private func frame(_ width: Int, _ height: Int) -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let options = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, options, &buffer) == kCVReturnSuccess,
          let buffer else { fatalError("no pixel buffer") }
    return buffer
}

/// The renderer takes frames from any thread, like the decoder's callback.
private struct Decoder: @unchecked Sendable {
    let renderer: MetalRenderer
    let buffer: CVPixelBuffer
    func send() { renderer.enqueue(buffer) }
}

@main
private enum MetalRendererTests {
    @MainActor static func main() async {
        watch()
        let sizes = [(320, 200), (640, 400), (200, 320), (640, 400)]
        guard let renderer = MetalRenderer() else { print("No Metal device"); exit(1) }
        renderer.keepsPicture = true
        let first = DispatchSemaphore(value: 0)
        renderer.onFirstPicture = { first.signal() }
        renderer.setFrame(CGRect(x: 0, y: 0, width: 320, height: 200))

        for (width, height) in sizes {
            let decoder = Decoder(renderer: renderer, buffer: frame(width, height))
            for _ in 0..<15 {
                Thread.detachNewThread { decoder.send() }
                try? await Task.sleep(for: .milliseconds(8))
            }
            try? await Task.sleep(for: .milliseconds(200))
            precondition(renderer.metalLayer.drawableSize == CGSize(width: width, height: height), "the layer doesn't fit a \(width)x\(height) picture")
        }
        precondition(first.wait(timeout: .now() + 5) == .success, "nothing was drawn")

        // A single frame of a new size waits for the layer and is still drawn.
        renderer.enqueue(frame(128, 96))
        try? await Task.sleep(for: .milliseconds(400))
        let picture = await withCheckedContinuation { done in renderer.freeze { done.resume(returning: $0) } }
        precondition(picture?.width == 128 && picture?.height == 96, "the last picture was dropped")

        precondition(tally["commit off main"] == 0 && tally["size off main"] == 0,
                     "changed the layer off the main thread: \(tally["commit off main"]) commits, \(tally["size off main"]) sizes")
        precondition(tally["size on main"] == 5, "resized \(tally["size on main"]) times for 5 sizes")
        print("61 frames in 5 sizes: 0 layer changes and 0 commits off the main thread")
    }
}
