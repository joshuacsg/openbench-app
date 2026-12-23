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
    var date = Date()
    var reading: MacPowerReading?
}

private struct LaunchProvider: TimelineProvider {
    func placeholder(in context: Context) -> LaunchEntry { LaunchEntry() }

    func getSnapshot(in context: Context, completion: @escaping (LaunchEntry) -> Void) {
        completion(LaunchEntry())
    }

    // The app reloads this when it leaves the screen. No network is used here.
    func getTimeline(in context: Context, completion: @escaping (Timeline<LaunchEntry>) -> Void) {
        let now = Date()
        let store = context.family == .systemSmall ? MacPowerStore.shared : nil
        let reading = store?.read(now: now)
        completion(Timeline(entries: ([now] + (reading?.changes(after: now) ?? [])).map { LaunchEntry(date: $0, reading: reading) },
                            policy: store?.locked == true ? .after(now.addingTimeInterval(15 * 60)) : .never))
    }
}

private struct QuickLaunchWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: MacPowerStore.widget, provider: LaunchProvider()) { entry in
            LaunchView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("FastPort")
        .description("Open the viewer. On the Home Screen, return to the last saved host or practice gestures.")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

private struct LaunchView: View {
    let entry: LaunchEntry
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
                if let reading = entry.reading { MacPowerLine(reading: reading, now: entry.date) }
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

/// Always with its time, because it is never live. It doesn't name the Mac.
private struct MacPowerLine: View {
    let reading: MacPowerReading
    let now: Date

    var body: some View {
        let time = reading.date.formatted(date: .omitted, time: .shortened)
        HStack(spacing: 3) {
            switch reading.age(at: now) {
            case .current:
                if let battery = reading.power.battery {
                    if reading.power.charging { Image(systemName: "bolt.fill").accessibilityLabel("Charging") }
                    Text("Battery \(battery)% · \(time)")
                } else if reading.power.adapter {
                    Text("Power adapter · \(time)")
                }
            case .lastSeen: Text("Last seen \(time)")
            case .expired: EmptyView()
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .privacySensitive()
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
