import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The one remembered picture: which screen it shows and when it was taken.
struct ViewReference: Codable, Equatable, Sendable {
    static let lifetime: TimeInterval = 8 * 60 * 60

    /// Names the Mac across its Bonjour, LAN and Tailscale addresses.
    let host: String
    let name: String
    let address: String
    let display: UInt32?
    let width: Int
    let height: Int
    let saved: Date

    /// A clock set back to before the picture was taken can't show its age.
    func expired(at now: Date) -> Bool {
        now < saved || now.timeIntervalSince(saved) >= Self.lifetime
    }

    func sameView(host: String, display: UInt32?, width: Int, height: Int) -> Bool {
        self.host == host && self.display == display && self.width == width && self.height == height
    }
}

/// Keeps at most one picture, on this device only, until someone deletes it,
/// its Mac is forgotten or it expires. Nothing here takes a picture.
@MainActor
final class ViewReferenceStore: ObservableObject {
    static let shared = ViewReferenceStore(directory: URL.applicationSupportDirectory
        .appending(path: "RememberedView", directoryHint: .isDirectory))

    @Published private(set) var current: ViewReference?

    private let directory: URL
    private let now: () -> Date
    private var expiry: Task<Void, Never>?
    /// The picture being encoded. A deletion meanwhile must win.
    private var saving: ViewReference?
    private var picture: URL { directory.appending(path: "picture.png") }
    private var details: URL { directory.appending(path: "picture.json") }

    init(directory: URL, now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.now = now
        refresh()
    }

    deinit { expiry?.cancel() }

    /// Call before offering the picture. An expired one is deleted here. A
    /// locked device can't read the file, which hides the offer but keeps it.
    func refresh() {
        expiry?.cancel()
        guard FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) else {
            if current != nil { current = nil }
            return
        }
        let data: Data
        do { data = try Data(contentsOf: details) } catch {
            if (error as? CocoaError)?.code == .fileReadNoSuchFile { delete() } else if current != nil { current = nil }
            return
        }
        guard let value = try? JSONDecoder().decode(ViewReference.self, from: data),
              FileManager.default.fileExists(atPath: picture.path(percentEncoded: false)),
              !value.expired(at: now()) else { delete(); return }
        if current != value { current = value }
        let left = ViewReference.lifetime - now().timeIntervalSince(value.saved)
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(left + 0.5)) } catch { return }
            self?.refresh()
        }
    }

    /// Replaces any earlier picture. A failure leaves nothing behind.
    func save(_ image: CGImage, host: String, name: String, address: String, display: UInt32?) async throws {
        delete()
        let value = ViewReference(host: host, name: name, address: address, display: display,
                                  width: image.width, height: image.height, saved: now())
        saving = value
        defer { if saving == value { saving = nil } }
        do {
            let png = try await Task.detached(priority: .userInitiated) { try Self.encode(image) }.value
            guard saving == value else { throw CancellationError() }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            try png.write(to: picture, options: [.atomic, .completeFileProtection])
            try JSONEncoder().encode(value).write(to: details, options: [.atomic, .completeFileProtection])
        } catch {
            if saving == value { delete() }
            throw error
        }
        refresh()
        guard current == value else { delete(); throw CocoaError(.fileWriteUnknown) }
    }

    func image() async -> CGImage? {
        refresh()
        guard let current else { return nil }
        let url = picture
        let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let data = try? Data(contentsOf: url),
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }.value
        return self.current == current ? image : nil
    }

    func delete() {
        expiry?.cancel()
        saving = nil
        try? FileManager.default.removeItem(at: directory)
        if current != nil { current = nil }
    }

    /// Forgetting a Mac by any of its names forgets its picture as well.
    func forget(address: String, name: String = "") {
        guard let kept = current ?? saving, kept.address == address || (!name.isEmpty && kept.name == name) else { return }
        delete()
    }

    private nonisolated static func encode(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }
}
