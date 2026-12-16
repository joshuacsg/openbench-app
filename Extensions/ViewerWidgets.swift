import AppIntents
import SwiftUI
import WidgetKit

@main
struct ViewerWidgets: WidgetBundle {
    var body: some Widget {
        QuickLaunchWidget()
        if #available(iOS 18.0, *) {
            LastHostControl()
        }
    }
}

private struct LaunchEntry: TimelineEntry {
    let date = Date()
}

private struct LaunchProvider: TimelineProvider {
    func placeholder(in context: Context) -> LaunchEntry { LaunchEntry() }

    func getSnapshot(in context: Context, completion: @escaping (LaunchEntry) -> Void) {
        completion(LaunchEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LaunchEntry>) -> Void) {
        completion(Timeline(entries: [LaunchEntry()], policy: .never))
    }
}

private struct QuickLaunchWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "FastPort.QuickLaunch", provider: LaunchProvider()) { _ in
            LaunchView()
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("FastPort")
        .description("Open the viewer. On the Home Screen, return to the last saved host or practice gestures.")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

private struct LaunchView: View {
    @Environment(\.widgetFamily) private var family

    // Accessory widgets use the system's default app launch. No host,
    // reachability, or session metadata appears even when unredacted.
    @ViewBuilder var body: some View {
        switch family {
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "desktopcomputer").font(.title2)
            }
            .accessibilityLabel("Open FastPort")
        case .accessoryInline:
            Label("FastPort", systemImage: "desktopcomputer")
        case .accessoryRectangular:
            VStack(alignment: .leading) {
                Label("FastPort", systemImage: "desktopcomputer").font(.headline)
                Text("Open viewer").font(.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        default:
            VStack(alignment: .leading, spacing: 6) {
                Label("FastPort", systemImage: "desktopcomputer")
                    .font(.subheadline.bold())
                    .widgetAccentable()
                Spacer(minLength: 0)
                Button(intent: OpenViewerIntent(.lastHost)) {
                    Label("Last Host", systemImage: "arrow.uturn.left")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Open last saved host")
                Button(intent: OpenViewerIntent(.practice)) {
                    Label("Practice", systemImage: "hand.tap")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Practice gestures")
            }
            .font(.caption.bold())
            .lineLimit(1)
            .minimumScaleFactor(0.75)
        }
    }
}

@available(iOS 18.0, *)
private struct LastHostControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "FastPort.LastHost") {
            ControlWidgetButton(action: OpenViewerIntent(.lastHost)) {
                Label("Last Host", systemImage: "desktopcomputer")
            }
        }
        .displayName("Open Last Host")
        .description("Open the most recently saved host in FastPort.")
    }
}
