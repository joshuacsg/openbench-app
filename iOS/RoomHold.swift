/// What the room display may show while someone prepares on the iPad.
///
/// Only a preview followed by a confirmation, and then a frame drawn for the
/// room, leads back to the live picture. Every other event keeps it away, and
/// without a held picture the room sees black.
struct RoomHold: Equatable, Sendable {
    enum Output: Equatable, Sendable { case live, image, black }

    enum Event: Equatable, Sendable {
        /// The picture the room was showing, if it could be kept.
        case hold(captured: Bool)
        case preview, keepHolding
        /// "Show this to the room", with proof of a current picture.
        case confirm(current: Bool)
        /// The room's own renderer drew a frame.
        case drawn
        case resumeTimedOut
        case imageLost
        case displayRemoved, displayReturned
        case streamLost
        case rotated
        case background, foreground
        /// The Mac session itself ended. A hold never outlives it.
        case sessionEnded
    }

    private(set) var engaged = false
    private(set) var hasImage = false
    /// The person is looking at the room's stream on the iPad.
    private(set) var previewing = false
    /// Confirmed. The room draws underneath the held picture until one
    /// current frame is ready.
    private(set) var resuming = false
    private(set) var attached = false

    var output: Output { engaged ? (hasImage ? .image : .black) : .live }

    /// One session feeds one video view. The room has it, or the preview.
    var roomDrawsVideo: Bool { !engaged || resuming }

    mutating func handle(_ event: Event) {
        switch event {
        case .hold(let captured):
            guard !engaged else { return }
            engaged = true
            hasImage = captured && attached
        case .preview:
            previewing = engaged
        case .keepHolding:
            previewing = false
            resuming = false
        case .confirm(let current):
            if engaged, previewing, attached, current { resuming = true }
        case .drawn:
            if resuming { release() }
        case .resumeTimedOut, .streamLost, .background:
            resuming = false
        case .imageLost:
            hasImage = false
        case .displayRemoved:
            attached = false
            hasImage = false
            resuming = false
        case .displayReturned:
            attached = true
        case .rotated, .foreground:
            break
        case .sessionEnded:
            release()
        }
    }

    private mutating func release() {
        engaged = false
        hasImage = false
        previewing = false
        resuming = false
    }
}
