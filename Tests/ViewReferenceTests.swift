import CoreGraphics
import Foundation

@main
@MainActor
private enum ViewReferenceTests {
    private static func picture(_ red: CGFloat, width: Int = 320, height: Int = 200) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: red, green: 0.25, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "RememberedView", directoryHint: .isDirectory)
        func files() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []).sorted()
        }
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        func open() -> ViewReferenceStore { ViewReferenceStore(directory: folder, now: { clock }) }
        func save(_ store: ViewReferenceStore, _ image: CGImage, host: String = "studio", display: UInt32? = 3) async throws {
            try await store.save(image, host: host, name: "Studio Mac", address: "192.0.2.4", display: display)
        }

        // Opening the store never creates anything by itself.
        let store = open()
        precondition(store.current == nil && files().isEmpty)
        let none = await store.image()
        precondition(none == nil)

        try await save(store, picture(1))
        try await save(store, picture(0), host: "laptop", display: nil)
        precondition(files() == ["picture.json", "picture.png"], "A second save must leave one picture: \(files())")
        precondition(store.current?.host == "laptop" && store.current?.display == nil)
        let backup = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        precondition(backup == true)
        let kept = await store.image()
        precondition(kept?.width == 320 && kept?.height == 200)
        if case .same = PictureDiff.compare(kept!, picture(0)) {} else { preconditionFailure("Stored picture differs from its source") }

        // Relaunch.
        precondition(open().current == store.current)
        precondition(store.current!.sameView(host: "laptop", display: nil, width: 320, height: 200))
        precondition(!store.current!.sameView(host: "laptop", display: 1, width: 320, height: 200))
        precondition(!store.current!.sameView(host: "studio", display: nil, width: 320, height: 200))
        precondition(!store.current!.sameView(host: "laptop", display: nil, width: 200, height: 320))

        // One second short of eight hours it stays. At eight hours it is gone.
        clock += ViewReference.lifetime - 1
        store.refresh()
        precondition(store.current != nil && files().count == 2)
        clock += 1
        store.refresh()
        precondition(store.current == nil && files().isEmpty, "Expiry must delete both files")
        try await save(store, picture(1))
        clock += ViewReference.lifetime
        precondition(open().current == nil && files().isEmpty, "Expiry is checked on launch")

        try await save(store, picture(1))
        clock -= 1
        let backwards = await store.image()
        precondition(backwards == nil && files().isEmpty, "A clock before the saved time must delete the picture")

        // Forgetting the Mac by address or by name, and nothing else.
        try await save(store, picture(1))
        store.forget(address: "192.0.2.5", name: "Other Mac")
        store.forget(address: "192.0.2.5")
        precondition(store.current != nil)
        store.forget(address: "192.0.2.4")
        precondition(store.current == nil && files().isEmpty)
        try await save(store, picture(1))
        store.forget(address: "100.64.0.9", name: "Studio Mac")
        precondition(store.current == nil && files().isEmpty)

        try await save(store, picture(1))
        store.delete()
        precondition(store.current == nil && files().isEmpty)

        // Deleting or forgetting while the picture is still being encoded wins.
        for forget in [false, true] {
            let task = Task { try await save(store, picture(1, width: 3_840, height: 2_160)) }
            for _ in 0..<3 { await Task.yield() } // until the encoder has it
            precondition(store.current == nil)
            if forget { store.forget(address: "100.64.0.9", name: "Studio Mac") } else { store.delete() }
            if case .success = await task.result { preconditionFailure("A save finished after its picture was deleted") }
            precondition(store.current == nil && files().isEmpty, "A deletion was undone by a save")
        }

        // Damaged or half-written pairs are removed, never offered.
        try await save(store, picture(1))
        try FileManager.default.removeItem(at: folder.appending(path: "picture.png"))
        precondition(open().current == nil && files().isEmpty)
        try await save(store, picture(1))
        try Data("{}".utf8).write(to: folder.appending(path: "picture.json"))
        precondition(open().current == nil && files().isEmpty)
        try await save(store, picture(1))
        try FileManager.default.removeItem(at: folder.appending(path: "picture.json"))
        precondition(open().current == nil && files().isEmpty)

        // A folder that can't be written reports the failure and keeps nothing.
        let blocked = root.appending(path: "blocked")
        try Data().write(to: blocked)
        let failing = ViewReferenceStore(directory: blocked.appending(path: "RememberedView"), now: { clock })
        do {
            try await save(failing, picture(1))
            preconditionFailure("The write should have failed")
        } catch {}
        precondition(failing.current == nil)
        print("Remembered view: one picture, expiry, clock changes, forgetting, deletion during a save and failed writes passed")
    }
}
