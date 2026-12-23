import CoreGraphics
import Foundation

@main
struct HandoffWireTests {
    static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        guard condition else {
            FileHandle.standardError.write(Data("Handoff failed, line \(line): \(message)\n".utf8))
            exit(1)
        }
    }

    static func main() throws {
        try proofs()
        names()
        views()
        try messages()
        print("Handoff passed (device proofs, names, regions, messages)")
    }

    static func proofs() throws {
        let device = DeviceIdentity(), other = DeviceIdentity()
        let id = UUID(), session = Data(repeating: 7, count: 32), stream = String(repeating: "a", count: 64)
        guard let proof = device.proof(name: "iPad", message: id, stream: stream, session: session) else {
            return check(false, "no proof")
        }
        check(proof.device(message: id, stream: stream, session: session) == device.id && device.id.count == 64, "own proof")
        check(device.id != other.id, "two devices look the same")
        check(proof.device(message: UUID(), stream: stream, session: session) == nil, "another message")
        check(proof.device(message: id, stream: String(repeating: "b", count: 64), session: session) == nil, "older stream")
        check(proof.device(message: id, stream: stream, session: Data(repeating: 8, count: 32)) == nil, "another link")
        var altered = proof
        altered.name = "iPhone"
        check(altered.device(message: id, stream: stream, session: session) == nil, "altered name")
        // Someone else's key with this signature, and this name with another key.
        altered = proof
        altered.key = other.proof(name: "iPad", message: id, stream: stream, session: session)!.key
        check(altered.device(message: id, stream: stream, session: session) == nil, "swapped key")
        let twin = other.proof(name: "iPad", message: id, stream: stream, session: session)!
        check(twin.device(message: id, stream: stream, session: session) == other.id, "same name, same device")
        check(DeviceProof.code(device.id).count == 6, "code")
    }

    static func names() {
        check(DeviceProof.clean("  Alex’s\u{202E} iPad\n\u{200B} ") == "Alex’s iPad", "invisible characters")
        check(DeviceProof.clean("家のiPad 👩🏽") == "家のiPad 👩🏽", "ordinary names")
        check(DeviceProof.clean(String(repeating: "x", count: 500)).count == 40, "length")
        check(DeviceIdentity().proof(name: "\n", message: UUID(), stream: "", session: Data()) == nil, "empty name")
    }

    static func views() {
        // An iPhone in landscape, zoomed in on a 16:10 display.
        let phone = CGSize(width: 844, height: 390), fitted = CGSize(width: 624, height: 390)
        let zoomed = CGSize(width: fitted.width * 3, height: fitted.height * 3), offset = CGPoint(x: 200, y: -150)
        guard let view = HandoffView(display: 5, zoomed: zoomed, offset: offset, picture: phone) else {
            return check(false, "no view")
        }
        let same = view.placement(fitted: fitted, picture: phone)
        check(abs(same.scale - 3) < 0.001 && abs(same.offset.x - 200) < 1 && abs(same.offset.y + 150) < 1, "round trip \(same)")
        // On an iPad the whole region must be visible with the same centre.
        let pad = CGSize(width: 1180, height: 820), padFitted = CGSize(width: 1180, height: 737.5)
        let place = view.placement(fitted: padFitted, picture: pad)
        let big = CGSize(width: padFitted.width * place.scale, height: padFitted.height * place.scale)
        let shown = HandoffView(display: 5, zoomed: big, offset: place.offset, picture: pad)!
        check(shown.x <= view.x + 0.001 && shown.y <= view.y + 0.001 &&
              shown.x + shown.width >= view.x + view.width - 0.001 &&
              shown.y + shown.height >= view.y + view.height - 0.001, "part of the region is off screen \(shown) \(view)")
        let drift = CGPoint(x: (shown.x + shown.width / 2 - view.x - view.width / 2) * big.width,
                            y: (shown.y + shown.height / 2 - view.y - view.height / 2) * big.height)
        check(abs(drift.x) < 1 && abs(drift.y) < 1, "centre moved by \(drift)")
        let whole = HandoffView(display: 5, zoomed: fitted, offset: .zero, picture: phone)!
        check(whole == HandoffView(display: 5) && whole.placement(fitted: padFitted, picture: pad).scale == 1, "whole display")
        check(HandoffView(display: 1, zoomed: .zero, offset: .zero, picture: phone) == nil, "no picture")
        for bad in [HandoffView(display: 1, x: .nan), HandoffView(display: 1, x: 0.5), HandoffView(display: 1, width: 0),
                    HandoffView(display: 1, x: -0.1, width: 0.5), HandoffView(display: 1, y: .infinity)] {
            check(!bad.isValid && bad.placement(fitted: fitted, picture: phone).scale == 1, "accepted \(bad)")
        }
    }

    static func messages() throws {
        let proof = DeviceIdentity().proof(name: "iPad", message: UUID(), stream: "s", session: Data())!
        for message in [Handoff.FromViewer.here(id: UUID(), proof: proof), .ask(id: UUID(), proof: proof, returning: true),
                        .answer(id: UUID(), accept: true, view: HandoffView(display: 3, x: 0.25, width: 0.5)), .cancel(id: UUID())] {
            check(try JSONDecoder().decode(Handoff.FromViewer.self, from: JSONEncoder().encode(message)) == message, "viewer")
        }
        for message in [Handoff.FromMac.identify, .prompt(id: UUID(), name: "a", code: "b", isNew: true), .settled(id: UUID()),
                        .refused(id: UUID(), reason: .declined), .enter(id: UUID(), view: nil), .moved(name: "x")] {
            check(try JSONDecoder().decode(Handoff.FromMac.self, from: JSONEncoder().encode(message)) == message, "Mac")
        }
        check((try? JSONDecoder().decode(Handoff.FromMac.self, from: Data(#"{"later":{}}"#.utf8))) == nil, "unknown message")
    }
}
