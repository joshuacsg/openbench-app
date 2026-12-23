// The real "Review text" sheet and its target state, hosted without an app or
// a Mac. Scripts/test-input-routing.sh appends this to the sheet's own source
// for its private actions, and notes the live sheet in `ReviewSheetTests.sheet`.
import UIKit

/// The sheet only reads typing preferences. No saved host or keyboard is needed.
struct ViewerProfile {
    var matchMacLayout = true
    var correctDrafts = false
    var capitalizeDrafts = false
    var keyboardLanguage: String?
}

/// Stand-ins for the stream and the paired link. Answers arrive when a test says so.
@MainActor
final class StreamSession: ObservableObject {
    enum InputHold { case waiting, ready, checking }
    @Published var inputHold: InputHold?
    let videoReady = true
}

struct PictureHoldNotice: View {
    let session: StreamSession
    let resume: () -> Void
    var body: some View { EmptyView() }
}

@MainActor
final class ViewerCompanion: ObservableObject {
    enum State { case unpaired, connecting, ready, offline, missingCertificate, busy }
    @Published var state = State.ready
    let viewOnly = false
    let peerAddress: String? = "127.0.0.1"
    var acceptsInput: () -> Bool = { true }
    var keepsRetrying: () -> Bool = { false }
    private(set) var questions: [UUID] = []
    private var handler: ((Data?) -> Void)?

    var ready: Bool { state == .ready }
    func supports(_ name: String) -> Bool { ready }
    func onFeature(_ name: String, _ handler: ((Data?) -> Void)?) { self.handler = handler }
    func retryNow() {}
    func show(_ message: String) {}
    func sendText(_ text: String, completion: @escaping (Bool) -> Void) { completion(false) }

    @discardableResult
    func send<Value: Encodable>(_ value: Value, to name: String) -> Bool {
        if case .bind(let id)? = value as? ReviewedInput.Request { questions.append(id) }
        return ready
    }

    func reconnect() {
        state = .offline
        handler?(nil)
        state = .ready
    }

    /// The Mac finds no text field it can check, so an unchecked send may go ahead.
    func answer(_ id: UUID) {
        let reply = ReviewedInput.Reply.target(id: id, epoch: UUID(), token: nil, appName: "", windowTitle: "",
                                               reason: .unsupported, binding: nil)
        handler?(try! JSONEncoder().encode(reply))
    }
}

/// What its buttons do. Both actions are private to the sheet.
extension PasteModalView {
    var draft: String {
        get { voice.draft }
        nonmutating set { voice.draft = newValue }
    }
    func pressCancel() { cancel() }
    func confirmTypeWithoutChecking() { typeUnchecked() }
}

@main
@MainActor
enum ReviewSheetTests {
    /// Set by the sheet's body each time it is drawn.
    static var sheet: PasteModalView?
    private static let companion = ViewerCompanion()
    private static let reviewed = ViewerReviewedInput(patience: .seconds(60))
    private static let history = DictationHistory(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
    private static let screen = ImageRenderer(content: AnyView(EmptyView()))
    private static var sent: [String] = []

    static func main() {
        reviewed.use(companion)
        screen.proposedSize = .init(width: 390, height: 800)

        // Left alone, the answer sends the draft once. The other cases rest on this.
        var question = ask("wanted")
        companion.answer(question)
        companion.answer(question)
        precondition(sent == ["wanted"], "The confirmed draft was not sent once: \(sent)")
        close()

        question = ask("cancelled")
        sheet!.pressCancel()
        late(question, "Cancel")
        close()
        late(question, "a cancelled sheet that has gone")

        // A swipe, the viewer closing, or anything else that takes the sheet away.
        question = ask("dismissed")
        close()
        late(question, "dismissal")

        // The answer to a closed sheet must not send from the next one either.
        question = ask("first")
        sheet!.pressCancel()
        close()
        let next = ask("second")
        late(question, "a new sheet")
        precondition(reviewed.lookingBeforeUnchecked)
        companion.answer(next)
        precondition(sent == ["second"], "\(sent)")
        close()

        // The person confirmed one text and is now writing another.
        question = ask("confirmed")
        sheet!.draft = "confirmed, and half a th"
        late(question, "an edit")
        precondition(reviewed.destination == .refused(.unsupported), "The choice is not offered again")
        close()

        // Undoing an edit doesn't confirm the send a second time. Both edits
        // can happen before SwiftUI has a chance to draw the sheet again.
        question = ask("send this")
        sheet!.draft = "do not send this"
        sheet!.draft = "send this"
        late(question, "an edit followed by Undo")
        close()

        // Swift considers these equal, but a terminal can distinguish the bytes.
        question = ask("café")
        sheet!.draft = "cafe\u{301}"
        late(question, "an equivalent spelling with different bytes")
        close()

        question = ask("replaced")
        reviewed.findTarget(accept: false)
        late(question, "another question")
        companion.answer(companion.questions.last!)
        precondition(sent.isEmpty && !reviewed.lookingBeforeUnchecked)
        close()

        // The link drops while it waits. Nothing may be sent when it is back.
        question = ask("cut off")
        companion.reconnect()
        late(question, "a lost link")
        close()
        print("Review sheet checks passed")
    }

    /// Open a sheet the Mac can't check, and confirm "Type without checking".
    private static func ask(_ draft: String) -> UUID {
        sent = []
        screen.content = AnyView(PasteModalView(
            destination: "Mac", initialText: draft, connected: true, session: StreamSession(), resume: {},
            history: history, companion: companion, reviewed: reviewed, typing: ViewerProfile(),
            onSend: { sent.append($0); return true }
        ).id(UUID()))
        let before = companion.questions.count
        settle("The sheet did not open") { companion.questions.count == before + 1 && sheet?.draft == draft }
        companion.answer(companion.questions.last!)
        precondition(reviewed.destination == .refused(.unsupported) && !reviewed.lookingBeforeUnchecked && sent.isEmpty)
        sheet!.confirmTypeWithoutChecking()
        precondition(companion.questions.count == before + 2 && reviewed.lookingBeforeUnchecked && sent.isEmpty,
                     "The Mac was not asked first")
        return companion.questions.last!
    }

    private static func late(_ question: UUID, _ reason: String, line: UInt = #line) {
        companion.answer(question)
        RunLoop.main.run(until: .now + 0.05)
        precondition(sent.isEmpty, "An answer after \(reason) sent \(sent)", line: line)
    }

    private static func close() {
        screen.content = AnyView(EmptyView())
        sheet = nil
        gone = false
        settle("The sheet did not close") { gone }
        sent = []
    }

    /// Set after the sheet's own onDisappear.
    static var gone = false

    private static func settle(_ what: String, _ done: () -> Bool) {
        for _ in 0..<200 where !done() {
            _ = screen.uiImage
            RunLoop.main.run(until: .now + 0.02)
        }
        precondition(done(), what)
    }
}
