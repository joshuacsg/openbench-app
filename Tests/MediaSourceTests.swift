import Foundation
import PhotosUI

@main
enum MediaSourceTests {
    static func main() throws {
        precondition(MediaSource.screenshots.filter == .screenshots)
        precondition(MediaSource.library.filter == .any(of: [.images, .videos]))
        precondition(MediaSource.screenshots.filter != MediaSource.library.filter)
        // Asking for library access would defeat the separate-process picker.
        let info = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: URL(fileURLWithPath: "iOS/Info.plist")), format: nil) as? [String: Any]
        precondition(info != nil && info?.keys.contains { $0.hasPrefix("NSPhotoLibrary") } == false)
        print("Screenshot and library filters differ, no photo library permission declared")
    }
}
