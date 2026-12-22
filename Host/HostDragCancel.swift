import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Cancels a Finder drag on the Mac itself. Input datagrams can be lost or
/// arrive out of order, and a release without its Escape would drop the item.
@MainActor
final class HostDragCancel: HostFeature {
    static let name = DragCancelRequest.feature

    /// Everything that reads or changes the Mac, replaced in tests.
    struct System {
        var trusted: () -> Bool = { AXIsProcessTrusted() }
        var frontmost: () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
        var leftButtonDown: () -> Bool = { CGEventSource.buttonState(.combinedSessionState, button: .left) }
        var postEscape: () -> Bool = {
            let events = [true, false].compactMap {
                CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: $0)
            }
            guard events.count == 2 else { return false }
            for event in events {
                event.flags = []
                event.post(tap: .cghidEventTap)
            }
            return true
        }
        var releaseLeftButton: () -> Bool = {
            guard let point = CGEvent(source: nil)?.location,
                  let event = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                      mouseCursorPosition: point, mouseButton: .left) else { return false }
            event.post(tap: .cghidEventTap)
            return true
        }
        /// Finder needs a moment to end the drag before the button goes up.
        var settle: () async -> Void = { try? await Task.sleep(for: .milliseconds(150)) }
    }

    private let system: System
    private var reply: HostFeatureReply?
    private var running: UUID?
    private var last: DragCancelReply?

    init(system: System = System()) { self.system = system }

    func attached(_ reply: HostFeatureReply) { self.reply = reply }

    /// A cancel in progress still finishes, so the button never stays down.
    func detached() { reply = nil }

    func receive(_ payload: Data) {
        guard let request = try? JSONDecoder().decode(DragCancelRequest.self, from: payload) else { return }
        handle(request) { [weak self] in self?.reply?.send($0) }
    }

    func handle(_ request: DragCancelRequest, answer: @escaping @MainActor (DragCancelReply) -> Void) {
        func result(_ value: DragCancelReply.Result) -> DragCancelReply { .init(id: request.id, result: value) }
        let refusal: DragCancelReply.Result? = !system.trusted() ? .permission
            : (system.frontmost() == "com.apple.finder" ? nil : .unsupported)
        if request.op == .check { return answer(result(refusal ?? .supported)) }
        // A retry of the same request never posts a second Escape.
        if let last, last.id == request.id { return answer(last) }
        guard running == nil else { return }
        func finish(_ value: DragCancelReply.Result) {
            running = nil
            last = result(value)
            answer(result(value))
        }
        if let refusal { return finish(refusal) }
        guard system.leftButtonDown() else { return finish(.notDragging) }
        guard system.postEscape() else { return finish(.unsupported) }
        running = request.id
        Task {
            await system.settle()
            finish(system.releaseLeftButton() ? .sent : .unsupported)
        }
    }
}
