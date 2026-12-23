#if os(iOS)
import SwiftUI

/// TextEditor can't choose which keyboard opens, so this wraps UITextView.
struct DraftEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    var language: String?
    var corrects = false
    var capitalizes = false
    @Environment(\.isEnabled) private var isEnabled

    final class Editor: UITextView {
        var language: String?
        /// Focus asked for before the sheet put this view in a window.
        var wantsFocus = false

        override var textInputMode: UITextInputMode? { KeyboardLanguage.mode(for: language) ?? super.textInputMode }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, wantsFocus {
                wantsFocus = false
                becomeFirstResponder()
            }
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: DraftEditor
        var updating = false
        init(_ parent: DraftEditor) { self.parent = parent }

        func textViewDidChange(_ view: UITextView) { parent.text = view.text }
        func textViewDidBeginEditing(_ view: UITextView) { focus(true) }
        func textViewDidEndEditing(_ view: UITextView) { focus(false) }

        // Changing state in the middle of a SwiftUI update has to wait.
        private func focus(_ value: Bool) {
            guard parent.focused != value else { return }
            if updating { Task { @MainActor in parent.focused = value } } else { parent.focused = value }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> Editor {
        let view = Editor()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.accessibilityLabel = String(localized: "Draft")
        return view
    }

    func updateUIView(_ view: Editor, context: Context) {
        context.coordinator.parent = self
        context.coordinator.updating = true
        defer { context.coordinator.updating = false }
        if view.text != text {
            view.text = text
            view.scrollRangeToVisible(NSRange(location: (text as NSString).length, length: 0))
        }
        applyTraits(to: view)
        if view.isEditable != isEnabled { view.isEditable = isEnabled }
        if focused, isEnabled {
            if view.window == nil { view.wantsFocus = true }
            else if !view.isFirstResponder { view.becomeFirstResponder() }
        } else {
            view.wantsFocus = false
            if view.isFirstResponder { view.resignFirstResponder() }
        }
    }

    private func applyTraits(to view: Editor) {
        let correction: UITextAutocorrectionType = corrects ? .yes : .no
        let capitals: UITextAutocapitalizationType = capitalizes ? .sentences : .none
        guard view.autocorrectionType != correction || view.autocapitalizationType != capitals
                || view.language != language else { return }
        view.autocorrectionType = correction
        view.autocapitalizationType = capitals
        // Curly quotes and long dashes are corrections too, and break commands.
        view.smartQuotesType = corrects ? .default : .no
        view.smartDashesType = corrects ? .default : .no
        view.language = language
        if view.isFirstResponder { view.reloadInputViews() }
    }

    /// Fill what is offered. Inside a scroll view, grow with the text instead.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Editor, context: Context) -> CGSize? {
        let offered = proposal.replacingUnspecifiedDimensions()
        guard proposal.height == nil, proposal.width != nil, offered.width > 0, offered.width.isFinite else { return offered }
        return CGSize(width: offered.width,
                      height: uiView.sizeThatFits(CGSize(width: offered.width, height: .greatestFiniteMagnitude)).height)
    }
}
#endif
