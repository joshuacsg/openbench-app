import SwiftUI
import UIKit

/// Remember one view on request and compare it with a new picture later.
@MainActor
final class ViewRecall: ObservableObject {
    struct Screen: Equatable {
        let host: String
        let name: String
        let address: String
        let display: UInt32?
    }

    struct Comparison: Identifiable {
        let id = UUID()
        let saved: Date
        let taken: Date
        let before: CGImage
        let now: CGImage
        let result: PictureDiff
    }

    @Published var comparison: Comparison?
    @Published var explaining = false
    @Published var problem: String?
    @Published private(set) var working = false

    /// Cancel remote input while any of this is on screen.
    var presenting: Bool { comparison != nil || explaining || problem != nil }

    let store: ViewReferenceStore
    fileprivate var screen: Screen?
    /// Must return a picture decoded after the call, or nil. Never a cached one.
    fileprivate var capture: (@MainActor () async -> CGImage?)?

    init(store: ViewReferenceStore? = nil) { self.store = store ?? .shared }

    /// Offer a comparison only for the Mac on screen. Another Mac's picture
    /// must not appear in this session.
    func reference(_ current: ViewReference?) -> ViewReference? {
        current?.host == screen?.host ? current : nil
    }

    func remember() {
        if UserDefaults.standard.bool(forKey: Self.explainedKey) { confirmRemember() } else { explaining = true }
    }
    private static let explainedKey = "rememberedView.explained"

    func confirmRemember() {
        UserDefaults.standard.set(true, forKey: Self.explainedKey)
        run { [self] picture, screen in
            do {
                try await store.save(picture, host: screen.host, name: screen.name,
                                     address: screen.address, display: screen.display)
                UIAccessibility.post(notification: .announcement, argument: String(localized: "View remembered."))
            } catch is CancellationError {
                // Deleted or forgotten before it was written, as asked.
            } catch {
                problem = String(localized: "Couldn’t save the picture. Nothing was kept.")
            }
        }
    }

    func compare() {
        run { [self] picture, screen in
            let taken = Date()
            store.refresh()
            guard let reference = reference(store.current), let before = await store.image() else {
                problem = String(localized: "That view is no longer saved.")
                return
            }
            let aligned = reference.sameView(host: screen.host, display: screen.display,
                                             width: picture.width, height: picture.height)
            let result = aligned
                ? await Task.detached(priority: .userInitiated) { PictureDiff.compare(before, picture) }.value
                : .layoutChanged
            // The person may have deleted the picture while it was being read.
            guard store.current == reference, UIApplication.shared.applicationState != .background else { return }
            comparison = Comparison(saved: reference.saved, taken: taken, before: before, now: picture, result: result)
        }
    }

    func deleteSaved() {
        comparison = nil
        store.delete()
    }

    private func run(_ action: @escaping @MainActor (CGImage, Screen) async -> Void) {
        guard !working, let screen, let capture else { return }
        working = true
        Task {
            defer { working = false }
            guard let picture = await capture(), self.screen == screen else {
                problem = String(localized: "Couldn’t get a current picture. Try again.")
                return
            }
            await action(picture, screen)
        }
    }
}

/// In Overview and zoom, beside the picture it remembers.
struct ViewRecallMenu: View {
    @ObservedObject var recall: ViewRecall
    @ObservedObject private var store: ViewReferenceStore

    init(recall: ViewRecall) {
        self.recall = recall
        store = recall.store
    }

    var body: some View {
        let saved = recall.reference(store.current)
        Menu {
            Button { recall.remember() } label: {
                Label("Remember this view", systemImage: "bookmark")
            }
            if let saved {
                Button { recall.compare() } label: {
                    Label("Compare with \(saved.saved.formatted(date: .omitted, time: .shortened))",
                          systemImage: "square.split.2x1")
                }
                Button(role: .destructive) { recall.deleteSaved() } label: {
                    Label("Delete saved view", systemImage: "trash")
                }
            }
        } label: {
            Group {
                if recall.working { ProgressView() } else { Image(systemName: saved == nil ? "bookmark" : "bookmark.fill") }
            }
            .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .disabled(recall.working)
        .accessibilityLabel("Remember or compare this view")
        .onAppear { store.refresh() }
    }
}

/// The explanation, the comparison and any failure for one stream view.
struct ViewRecallPresenter: ViewModifier {
    @ObservedObject var recall: ViewRecall
    let session: StreamSession
    let screen: ViewRecall.Screen
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .onChange(of: screen, initial: true) { _, value in
                recall.screen = value
                recall.capture = { [weak session] in await session?.currentPicture() }
            }
            .onChange(of: phase) { _, value in
                if value == .active { recall.store.refresh() }
                if value == .background { recall.comparison = nil }
            }
            .alert("Remember this view?", isPresented: $recall.explaining) {
                Button("Remember") { recall.confirmRemember() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Keeps one picture of this Mac on this device for 8 hours. You can delete it at any time.")
            }
            .alert(recall.problem ?? "", isPresented: Binding(get: { recall.problem != nil },
                                                              set: { if !$0 { recall.problem = nil } })) {
                Button("OK", role: .cancel) {}
            }
            .fullScreenCover(item: $recall.comparison) { value in
                ViewComparisonScreen(comparison: value, delete: recall.deleteSaved)
            }
    }
}

struct ViewComparisonScreen: View {
    let comparison: ViewRecall.Comparison
    let delete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Share of the picture, from its leading edge, that shows Before.
    @State private var reveal: Double
    @State private var zoom: CGFloat = 1
    @State private var center = CGPoint(x: 0.5, y: 0.5)
    @State private var dragStart: CGPoint?
    @State private var zoomStart: CGFloat?
    @State private var confirmingDelete = false

    init(comparison: ViewRecall.Comparison, reveal: Double = 0, delete: @escaping () -> Void) {
        self.comparison = comparison
        self.delete = delete
        _reveal = State(initialValue: reveal)
    }

    private var regions: [CGRect] {
        if case .regions(let found) = comparison.result { return found }
        return []
    }

    private var headline: String {
        switch comparison.result {
        case .same: String(localized: "No differences found.")
        case .regions(let found): String(localized: "Changed areas: \(found.count)")
        case .layoutChanged: String(localized: "Layout changed")
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Text(headline).font(.headline).accessibilityAddTraits(.isHeader)
                if comparison.result == .layoutChanged {
                    sideBySide
                } else {
                    picture
                    controls
                }
                Text("Two moments only. Anything that appeared and went away in between is not shown.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding()
            .navigationTitle("Compare views")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .destructive) { confirmingDelete = true } label: {
                        Label("Delete saved view", systemImage: "trash")
                    }
                    .confirmationDialog("Delete saved view", isPresented: $confirmingDelete, titleVisibility: .visible) {
                        Button("Delete saved view", role: .destructive, action: delete)
                        Button("Cancel", role: .cancel) {}
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        // Keep the Mac's picture out of the app switcher.
        .overlay {
            if phase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() }
        }
        .privacySensitive()
        .onAppear { UIAccessibility.post(notification: .screenChanged, argument: headline) }
    }

    private var before: Text { Text("Before") + Text(verbatim: " · \(comparison.saved.formatted(date: .omitted, time: .shortened))") }
    private var now: Text { Text("Now") + Text(verbatim: " · \(comparison.taken.formatted(date: .omitted, time: .shortened))") }

    private var sideBySide: some View {
        GeometryReader { geo in
            let layout = geo.size.width > geo.size.height
                ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 12))
            layout {
                still(comparison.before, title: before)
                still(comparison.now, title: now)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private func still(_ image: CGImage, title: Text) -> some View {
        VStack(spacing: 6) {
            title.font(.subheadline.weight(.medium)).monospacedDigit()
            Image(decorative: image, scale: 1).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .combine)
    }

    private var controls: some View {
        VStack(spacing: 8) {
            Picker("Picture", selection: Binding(get: { reveal >= 0.5 }, set: { showBefore in
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { reveal = showBefore ? 1 : 0 }
            })) {
                before.tag(true)
                now.tag(false)
            }
            .pickerStyle(.segmented)
            Slider(value: $reveal, in: 0...1)
                .accessibilityLabel("Before")
                .accessibilityValue(Text(reveal, format: .percent.precision(.fractionLength(0))))
        }
        .frame(maxWidth: 480)
    }

    private var picture: some View {
        GeometryReader { geo in
            let frame = pictureFrame(in: geo.size)
            let visible = frame.intersection(CGRect(origin: .zero, size: geo.size))
            ZStack {
                Color.black
                place(comparison.now, in: frame)
                place(comparison.before, in: frame)
                    .mask(alignment: .topLeading) {
                        Rectangle().frame(width: max(0, visible.minX + visible.width * reveal))
                    }
                if reveal > 0, reveal < 1 {
                    Rectangle().fill(.white).shadow(radius: 2)
                        .frame(width: 2, height: visible.height)
                        .position(x: visible.minX + visible.width * reveal, y: visible.midY)
                }
                ForEach(Array(regions.enumerated()), id: \.offset) { index, region in
                    outline(region, index: index, in: frame, size: geo.size)
                }
            }
            .contentShape(Rectangle())
            .gesture(pan(frame))
            .simultaneousGesture(pinch)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .bottomTrailing) {
            if zoom > 1.01 {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { zoom = 1; center = CGPoint(x: 0.5, y: 0.5) }
                } label: {
                    Label("Fit", systemImage: "arrow.down.right.and.arrow.up.left").font(.subheadline.weight(.medium))
                }
                // The picture under it can be any color.
                .buttonStyle(.borderedProminent)
                .tint(.black.opacity(0.7))
                .padding(8)
            }
        }
    }

    private func place(_ image: CGImage, in frame: CGRect) -> some View {
        Image(decorative: image, scale: 1).resizable().interpolation(.high)
            .frame(width: frame.width, height: frame.height)
            .position(x: frame.midX, y: frame.midY)
    }

    private func outline(_ region: CGRect, index: Int, in frame: CGRect, size: CGSize) -> some View {
        let width = max(24, region.width * frame.width + 6), height = max(24, region.height * frame.height + 6)
        return Button { focus(region, in: size) } label: {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(.orange, lineWidth: 2.5)
                .shadow(color: .black.opacity(0.7), radius: 1)
                .frame(width: width, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .position(x: frame.minX + region.midX * frame.width, y: frame.minY + region.midY * frame.height)
        .accessibilityLabel("Changed area \(index + 1) of \(regions.count)")
        .accessibilityHint("Zooms to this area.")
    }

    private func fitted(in size: CGSize) -> CGSize {
        let width = CGFloat(comparison.now.width), height = CGFloat(comparison.now.height)
        let scale = min(size.width / width, size.height / height)
        return CGSize(width: width * scale, height: height * scale)
    }

    private func pictureFrame(in size: CGSize) -> CGRect {
        let fit = fitted(in: size)
        let width = fit.width * zoom, height = fit.height * zoom
        // Centre a picture smaller than the view, otherwise never show past its edge.
        let x = width <= size.width ? (size.width - width) / 2 : min(0, max(size.width - width, size.width / 2 - center.x * width))
        let y = height <= size.height ? (size.height - height) / 2 : min(0, max(size.height - height, size.height / 2 - center.y * height))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func focus(_ region: CGRect, in size: CGSize) {
        let fit = fitted(in: size)
        let scale = 0.6 * min(size.width / max(region.width * fit.width, 1), size.height / max(region.height * fit.height, 1))
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
            zoom = min(6, max(1, scale))
            center = CGPoint(x: region.midX, y: region.midY)
        }
    }

    private func pan(_ frame: CGRect) -> some Gesture {
        DragGesture().onChanged { value in
            let start = dragStart ?? center
            dragStart = start
            center = CGPoint(x: min(1, max(0, start.x - value.translation.width / max(frame.width, 1))),
                             y: min(1, max(0, start.y - value.translation.height / max(frame.height, 1))))
        }
        .onEnded { _ in dragStart = nil }
    }

    private var pinch: some Gesture {
        MagnifyGesture().onChanged { value in
            let start = zoomStart ?? zoom
            zoomStart = start
            zoom = min(8, max(1, start * value.magnification))
        }
        .onEnded { _ in zoomStart = nil }
    }
}
