import SwiftUI

// The model runs unchanged. Only the stream, the renderer and UIKit are fakes.

@MainActor
final class StreamSession {
    enum Control { case requestKeyframe }
    var videoReady = true
    var keyframes = 0
    private var waiting: [CheckedContinuation<CGImage?, Never>] = []
    var asked: Int { waiting.count }

    func sendControl(_ control: Control) { keyframes += 1 }
    func currentPicture() async -> CGImage? { await withCheckedContinuation { waiting.append($0) } }
    func answer(_ image: CGImage?) { waiting.removeFirst().resume(returning: image) }
}

@MainActor
final class MetalRenderer {
    var keepsPicture = false
    var onFirstPicture: (@Sendable () -> Void)?
    var picture: CGImage?
    func freeze(_ done: @escaping @Sendable (CGImage?) -> Void) { done(picture) }
}

enum UIApplication {
    static let didReceiveMemoryWarningNotification = Notification.Name("SyntheticMemoryWarning")
}

@MainActor
enum UIAccessibility {
    enum Notification { case announcement }
    static var announcements: [String] = []
    static func post(notification: Notification, argument: String) { announcements.append(argument) }
}

@main
private enum RoomHoldModelTests {
    @MainActor static func main() async {
        let image = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        let session = StreamSession(), room = RoomHoldModel(session: session)

        func settle(_ what: String, _ condition: () -> Bool) async {
            for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(2)) }
            precondition(condition(), what)
        }
        /// Long enough for a wrong resume to show itself.
        func quiet() async { try? await Task.sleep(for: .milliseconds(60)) }
        /// The room mounts a video view and draws its first frame.
        func draw() async -> MetalRenderer {
            let renderer = MetalRenderer()
            renderer.picture = image
            room.roomRenderer(renderer)
            await quiet()
            renderer.onFirstPicture?()
            await quiet()
            return renderer
        }
        func hold() async {
            await settle("nothing to hold") { room.canHold }
            room.hold()
            await settle("hold") { room.state.output == .image }
            room.preview()
        }

        room.handle(.displayReturned)
        var renderer = await draw()
        await hold()

        // Tap, change your mind, look again. The first proof arrives now.
        room.showToRoom()
        await settle("first request") { session.asked == 1 }
        precondition(room.waiting)
        room.keepHolding()
        precondition(!room.waiting && room.notice == nil)
        room.preview()
        precondition(!room.waiting, "the new preview must offer its own button")
        session.answer(image)
        await quiet()
        precondition(room.state.output == .image && !room.state.roomDrawsVideo && !room.waiting,
                     "a withdrawn tap took the room live")
        precondition(room.notice == nil, "a withdrawn tap reported a result")

        // The same, with a second tap before the first answer. Only the second counts.
        room.showToRoom()
        await settle("second request") { session.asked == 1 }
        room.keepHolding()
        room.preview()
        room.showToRoom()
        await settle("third request") { session.asked == 2 }
        session.answer(image)
        await quiet()
        precondition(room.waiting && !room.state.roomDrawsVideo, "the first answer counted for the second tap")
        session.answer(image)
        await settle("second tap confirmed") { room.state.roomDrawsVideo }
        precondition(room.state.output == .image, "live before the room drew a frame")
        renderer = await draw()
        precondition(room.state.output == .live && !room.state.engaged && room.picture == nil)

        // No picture, and an interruption, both say so and keep holding.
        await hold()
        room.showToRoom()
        await settle("fourth request") { session.asked == 1 }
        session.answer(nil)
        await settle("no picture") { room.notice != nil }
        precondition(!room.waiting && room.state.output == .image)
        room.showToRoom()
        precondition(room.waiting && room.notice == nil)
        room.handle(.streamLost)
        precondition(!room.waiting && room.notice != nil, "a lost stream left the button waiting")
        await settle("fifth request") { session.asked == 1 }
        session.answer(image)
        await quiet()
        precondition(room.state.output == .image && !room.state.roomDrawsVideo)

        room.showToRoom()
        await settle("sixth request") { session.asked == 1 }
        room.handle(.sessionEnded)
        session.answer(image)
        await quiet()
        precondition(!room.state.engaged && room.notice == nil && !room.waiting)
        withExtendedLifetime(renderer) {}
        print("Withdrawn, repeated, failed and interrupted taps keep the room held until a tap of its own is proven")
    }
}
