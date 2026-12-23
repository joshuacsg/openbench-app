// PastePreviewTray.swift — Messenger-style staging tray for clipboard
// items being pasted to the Mac. Tapping the paste button stages the
// clipboard contents here as thumbnail chips (image preview, or a file
// glyph + type badge), each removable with an ✕, and a send button
// ships them all over the reliable clipboard stream.

#if canImport(UIKit)
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import ImageIO

/// One staged clipboard item awaiting send.
struct PastePreviewItem: Identifiable {
    let id = UUID()
    let blob: ClipboardBlobData
    /// Image preview, if the payload is an image.
    let thumbnail: UIImage?
    /// Filename / label shown under the chip.
    let displayName: String
    /// Short type badge, e.g. "PNG", "PDF", "MP3".
    let typeBadge: String
    /// True while its send is in flight.
    var isSending = false
    /// A transport cancellation cannot recall bytes the Mac already received.
    var attempted = false
}

struct PastePreviewTray: View {
    @Binding var items: [PastePreviewItem]
    let destination: String
    let connected: Bool
    var onSend: () -> Void
    var onCancel: () -> Void
    var onRemove: (PastePreviewItem) -> Void

    private var anySending: Bool { items.contains { $0.isSending } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(destination, systemImage: "desktopcomputer").lineLimit(1)
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: Int64(items.reduce(0) { $0 + $1.blob.data.count }), countStyle: .file))
                    .monospacedDigit()
            }
            .font(.caption.weight(.medium))
            tray
            if !anySending && items.contains(where: \.attempted) {
                Label("Check your Mac before retrying. The attachment may have arrived.",
                      systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .keepsTouches()
        .shadow(color: .black.opacity(0.3), radius: 14, y: 5)
        .environment(\.colorScheme, .dark)
    }

    private var tray: some View {
        HStack(alignment: .center, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(items) { item in
                        chip(item)
                    }
                }
                .padding(.vertical, 2)
            }

            if anySending {
                Button(action: onCancel) {
                    Image(systemName: "stop.fill")
                        .font(.headline)
                        .frame(width: 44, height: 44)
                        .background(.quaternary, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel")
            } else {
                sendButton
                    .padding(.top, 4)
            }
        }
    }

    private func chip(_ item: PastePreviewItem) -> some View {
        VStack(spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(white: 0.16))
                    .frame(width: 84, height: 84)

                if let thumb = item.thumbnail {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 84, height: 84)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "doc.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(.white.opacity(0.55))
                        Text(item.typeBadge)
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.8))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.white.opacity(0.14), in: Capsule())
                    }
                }

                if item.isSending {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(.black.opacity(0.45))
                        .frame(width: 84, height: 84)
                    ProgressView()
                        .controlSize(.regular)
                        .tint(.white)
                }
            }
            .frame(width: 84, height: 84)
            .overlay(alignment: .topTrailing) {
                if !item.isSending {
                    Button {
                        onRemove(item)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 20))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color(white: 0.25))
                            .frame(width: 44, height: 44, alignment: .topTrailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(item.displayName)")
                }
            }

            Text(item.displayName)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 84)
        }
    }

    private var sendButton: some View {
        Button(action: onSend) {
            Image(systemName: "arrow.up")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(
                    Circle().fill(items.isEmpty || !connected
                                  ? Color.gray.opacity(0.5)
                                  : Color.accentColor)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Send to \(destination)")
        .disabled(items.isEmpty || !connected)
    }
}

private enum AttachmentFailure: LocalizedError {
    case tooLarge, unreadable
    var errorDescription: String? {
        switch self {
        case .tooLarge: return String(localized: "Choose a smaller attachment. Each transfer can contain up to 50 MiB.")
        case .unreadable: return String(localized: "This item couldn’t be opened. Try downloading it to your device first.")
        }
    }
}

private extension PastePreviewItem {
    static func fromFile(_ url: URL, photo: Bool) throws -> Self {
        let metadata = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey, .isRegularFileKey])
        guard metadata.isRegularFile == true else { throw AttachmentFailure.unreadable }
        guard (metadata.fileSize ?? 0) <= ClipboardBlobData.maxBytes else { throw AttachmentFailure.tooLarge }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: ClipboardBlobData.maxBytes + 1), !data.isEmpty else {
            throw AttachmentFailure.unreadable
        }
        guard data.count <= ClipboardBlobData.maxBytes else { throw AttachmentFailure.tooLarge }
        let type = metadata.contentType ?? UTType(filenameExtension: url.pathExtension) ?? .data
        if photo, type.conforms(to: .image) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                  let w = properties[kCGImagePropertyPixelWidth as String] as? Int,
                  let h = properties[kCGImagePropertyPixelHeight as String] as? Int,
                  w > 0, h > 0, w <= 50_000_000 / h,
                  let image = UIImage(data: data) else { throw AttachmentFailure.unreadable }
            return try fromPhoto(image)
        }
        let name = url.lastPathComponent
        let blob = ClipboardBlobData(kind: .file, uti: type.identifier, filename: name, data: data)
        return Self(blob: blob, thumbnail: nil, displayName: name,
                    typeBadge: (type.preferredFilenameExtension ?? String(localized: "File")).uppercased())
    }

    static func fromPhoto(_ image: UIImage) throws -> Self {
        // The Mac's image pasteboard path requires PNG. Sending an image
        // via Files instead preserves the original file and encoding.
        guard let data = image.pngData() else { throw AttachmentFailure.unreadable }
        guard data.count <= ClipboardBlobData.maxBytes else { throw AttachmentFailure.tooLarge }
        let blob = ClipboardBlobData(kind: .image, uti: "public.png", filename: "", data: data)
        return Self(blob: blob, thumbnail: image.preparingThumbnail(of: CGSize(width: 180, height: 180)),
                    displayName: String(localized: "Photo"), typeBadge: "PNG")
    }
}

/// File representations are only guaranteed to exist within the provider
/// callback. Read bounded bytes here, before the selection goes out of scope.
private struct SelectedMedia: Transferable {
    let item: PastePreviewItem
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            Self(item: try PastePreviewItem.fromFile(received.file, photo: true))
        }
        FileRepresentation(importedContentType: .movie) { received in
            Self(item: try PastePreviewItem.fromFile(received.file, photo: false))
        }
    }
}

private struct CameraSheet: UIViewControllerRepresentable {
    let completion: (Result<PastePreviewItem, Error>?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(completion) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let view = UIImagePickerController()
        view.sourceType = .camera
        view.mediaTypes = UIImagePickerController.availableMediaTypes(for: .camera) ?? [UTType.image.identifier]
        view.videoMaximumDuration = 45
        view.videoQuality = .typeMedium
        view.delegate = context.coordinator
        return view
    }
    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let completion: (Result<PastePreviewItem, Error>?) -> Void
        init(_ completion: @escaping (Result<PastePreviewItem, Error>?) -> Void) { self.completion = completion }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { completion(nil) }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let url = info[.mediaURL] as? URL
            let image = info[.originalImage] as? UIImage
            Task {
                let result = await Task.detached(priority: .userInitiated) {
                    Result<PastePreviewItem, Error> {
                        if let url { return try PastePreviewItem.fromFile(url, photo: false) }
                        if let image { return try PastePreviewItem.fromPhoto(image) }
                        throw AttachmentFailure.unreadable
                    }
                }.value
                completion(result)
            }
        }
    }
}

/// Equatable like StreamSettingsMenu. Each update of the stream view would
/// rebuild the open menu, which then starts again and drops taps.
struct SendToMacMenu: View, Equatable {
    let compose: () -> Void
    let paste: () -> Void
    let stage: (PastePreviewItem) -> Void
    let prepareCamera: () -> Void
    /// Set only while the paired Mac answers requests for a file.
    var fetch: (() -> Void)?
    @State private var selection: PhotosPickerItem?
    @State private var photos = false
    @State private var source = MediaSource.library
    @State private var files = false
    @State private var camera = false
    @State private var warning: String?
    @State private var loading = false

    static func == (a: Self, b: Self) -> Bool { (a.fetch == nil) == (b.fetch == nil) }

    var body: some View {
        Menu {
            Button(action: compose) { Label("Type or dictate", systemImage: "mic") }
            Button(action: paste) { Label("Review clipboard", systemImage: "doc.on.clipboard") }
            Divider()
            Button { source = .screenshots; photos = true } label: {
                Label("Screenshots", systemImage: "camera.viewfinder")
            }
            Button { source = .library; photos = true } label: {
                Label("Photos and videos", systemImage: "photo.on.rectangle")
            }
            Button { files = true } label: { Label("Files", systemImage: "folder") }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button {
                    Task {
                        guard await AVCaptureDevice.requestAccess(for: .video) else {
                            warning = String(localized: "Allow Camera access in Settings to take a photo or video.")
                            return
                        }
                        prepareCamera()
                        camera = true
                    }
                } label: { Label("Camera", systemImage: "camera") }
            }
            if let fetch {
                Divider()
                Button(action: fetch) { Label("Get file from Mac", systemImage: "arrow.down.doc") }
            }
        } label: {
            Group {
                if loading { ProgressView().controlSize(.small) }
                else { Image(systemName: "paperclip") }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white)
            .frame(width: 40, height: 36)
            .background(.ultraThinMaterial, in: Capsule())
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Send to Mac")
        .disabled(loading)
        // Menu items are transient. Present from the persistent toolbar item.
        .photosPicker(isPresented: $photos, selection: $selection, matching: source.filter)
        .onChange(of: selection) { _, picked in
            guard let picked else { return }
            loading = true
            // Not tied to this view: the toolbar can move this button while a
            // picture is still loading.
            Task {
                defer { loading = false; selection = nil }
                do {
                    guard let media = try await picked.loadTransferable(type: SelectedMedia.self) else {
                        throw AttachmentFailure.unreadable
                    }
                    stage(media.item)
                } catch { warning = error.localizedDescription }
            }
        }
        .fileImporter(isPresented: $files, allowedContentTypes: [.item]) { result in
            loading = true
            Task {
                defer { loading = false }
                do {
                    let url = try result.get()
                    let item = try await Task.detached(priority: .userInitiated) {
                        let accessed = url.startAccessingSecurityScopedResource()
                        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                        return try PastePreviewItem.fromFile(url, photo: false)
                    }.value
                    stage(item)
                } catch { warning = error.localizedDescription }
            }
        }
        .sheet(isPresented: $camera) {
            CameraSheet { result in
                camera = false
                guard let result else { return }
                do { stage(try result.get()) }
                catch { warning = error.localizedDescription }
            }
            .ignoresSafeArea()
        }
        .alert("Unable to attach", isPresented: Binding(get: { warning != nil }, set: { if !$0 { warning = nil } })) {
            Button("OK") { warning = nil }
        } message: { Text(warning ?? "") }
    }
}
#endif
