import PhotosUI

/// What the system photo picker offers. The picker runs in its own process, so
/// neither choice needs photo library access.
enum MediaSource: CaseIterable {
    case screenshots, library

    var filter: PHPickerFilter {
        switch self {
        case .screenshots: .screenshots
        case .library: .any(of: [.images, .videos])
        }
    }
}
