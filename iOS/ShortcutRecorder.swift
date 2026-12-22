import Combine
import Foundation

/// Collects chords for the editor under the same rule as its pickers.
struct ShortcutRecorder: Equatable {
    enum Result: Equatable { case stored(ShortcutStep), modifier, needsModifier, unsupported, ignored }

    private static let modifierKeys: [String: UInt16] = ["Shift": 1, "Control": 2, "Alt": 4, "Meta": 8]
    private let original: [ShortcutStep]
    private(set) var steps: [ShortcutStep] = []
    /// Modifiers held without a key yet. Shown, never stored.
    private(set) var pending: UInt16 = 0
    private var held = Set<String>()

    init(replacing original: [ShortcutStep]) { self.original = original }

    var full: Bool { steps.count >= ShortcutStep.limit }
    /// Recording nothing changes nothing.
    var result: [ShortcutStep] { steps.isEmpty ? original : steps }

    mutating func press(_ name: String, modifiers: UInt16) -> Result {
        if let mask = Self.modifierKeys[name] {
            pending = (modifiers | mask) & 15
            return .modifier
        }
        // The live keyboard path calls the space bar " ".
        let key = name == " " ? "Space" : (name.utf8.count == 1 ? name.lowercased() : name)
        guard held.insert(key).inserted, !full else { return .ignored }
        guard ShortcutStep.keys.contains(key) else { return .unsupported }
        let step = ShortcutStep(key, modifiers & 15)
        guard step.valid else { return .needsModifier }
        steps.append(step)
        return .stored(step)
    }

    mutating func release(_ name: String) {
        if let mask = Self.modifierKeys[name] {
            pending &= ~mask
            // The system can swallow a key-up while Command is held.
            held.removeAll()
        } else {
            held.remove(name == " " ? "Space" : (name.utf8.count == 1 ? name.lowercased() : name))
        }
    }
}

/// One recording in the editor. Hardware keys and the on-screen Mac keys both
/// end here. `keys` is a private input manager that never has a route to the
/// Mac, so nothing pressed while recording can be sent.
@MainActor
final class ShortcutRecording: ObservableObject {
    @Published private(set) var recorder: ShortcutRecorder?
    @Published private(set) var last: ShortcutRecorder.Result?
    let keys = InputManager()
    var onResult: ((ShortcutRecorder.Result) -> Void)?
    private var finish: (([ShortcutStep]) -> Void)?

    func start(replacing steps: [ShortcutStep], finish: @escaping ([ShortcutStep]) -> Void) {
        recorder = ShortcutRecorder(replacing: steps)
        last = nil
        self.finish = finish
        keys.sendControl = { [weak self] message in
            switch message {
            case .keyEvent(let key, let modifiers, let pressed):
                if pressed { self?.press(key, modifiers: modifiers) } else { self?.release(key) }
            case .textInput(let text):
                // The on-screen keys type plain and shifted letters as text.
                self?.press(text, modifiers: text != text.lowercased() ? 1 : 0)
                self?.release(text)
            default: break
            }
        }
    }

    func press(_ name: String, modifiers: UInt16) {
        guard let result = recorder?.press(name, modifiers: modifiers), result != .ignored else { return }
        last = result
        onResult?(result)
        if recorder?.full == true { stop() }
    }

    func release(_ name: String) { recorder?.release(name) }

    /// Keep what is shown.
    func stop() {
        guard let steps = recorder?.result else { return }
        let finish = finish
        cancel()
        finish?(steps)
    }

    /// Keep the steps from before.
    func cancel() {
        keys.sendControl = nil
        finish = nil
        if recorder != nil { recorder = nil }
    }
}

#if os(iOS)
import SwiftUI
import UIKit

/// Holds the keyboard only while a recording is on screen.
struct ShortcutCapture: UIViewRepresentable {
    let recording: ShortcutRecording

    func makeUIView(context: Context) -> ShortcutCaptureView {
        let view = ShortcutCaptureView()
        view.recording = recording
        return view
    }

    func updateUIView(_ view: ShortcutCaptureView, context: Context) { view.recording = recording }

    static func dismantleUIView(_ view: ShortcutCaptureView, coordinator: ()) { view.resignFirstResponder() }
}

final class ShortcutCaptureView: UIView {
    weak var recording: ShortcutRecording?

    override var canBecomeFirstResponder: Bool { true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
    }

    // Consume every press. The recording is the only receiver.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for key in presses.compactMap(\.key) {
            recording?.press(InputCaptureView.uiKeyToName(key) ?? "",
                             modifiers: InputCaptureView.modifierBits(key.modifierFlags))
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for key in presses.compactMap(\.key) { recording?.release(InputCaptureView.uiKeyToName(key) ?? "") }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }
}
#endif
