import SwiftUI
import UIKit

/// Reports every touch down in the window, including on controls and sheets.
/// A tap is only recognized when the finger lifts. By then the picture has been
/// checked. It recognizes nothing itself and delays nothing.
struct TouchDownWatcher: UIViewRepresentable {
    let onTouch: () -> Void

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        view.recognizer.onTouch = onTouch
        return view
    }

    func updateUIView(_ view: Anchor, context: Context) { view.recognizer.onTouch = onTouch }

    final class Anchor: UIView {
        let recognizer = Recognizer()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            recognizer.view?.removeGestureRecognizer(recognizer)
            window?.addGestureRecognizer(recognizer)
        }
    }

    final class Recognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
        var onTouch: (() -> Void)?

        init() {
            super.init(target: nil, action: nil)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
            delegate = self
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            onTouch?()
            state = .failed
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
