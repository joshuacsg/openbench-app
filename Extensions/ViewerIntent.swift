import AppIntents

// Only the destination travels through WidgetKit. Resolve the actual host
// in the foreground app, including when the saved list has since changed.
enum ViewerDestination: String, AppEnum {
    case lastHost, practice

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Viewer Destination"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .lastHost: "Last Saved Host",
        .practice: "Gesture Practice"
    ]
}

struct OpenViewerIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open FastPort"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    static let openAppWhenRun = true
    static let isDiscoverable = false

    @Parameter(title: "Destination") var target: ViewerDestination

    init() {}
    init(_ destination: ViewerDestination) { target = destination }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        try await CompanionBridge.shared.open(target)
        #endif
        return .result()
    }
}
