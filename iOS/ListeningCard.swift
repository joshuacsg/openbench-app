import AVFAudio
import SwiftUI

/// Says why Mac audio stopped and brings it back in one tap. Empty while
/// there is nothing to resume.
struct ListeningCard: View {
    @ObservedObject var companion: ViewerCompanion
    @State private var output = AudioRoute.current
    @State private var askingSpeaker = false

    var body: some View {
        if let resume = companion.resume {
            VStack(alignment: .leading, spacing: 8) {
                Label(resume.reason.message, systemImage: "speaker.slash")
                    .font(.callout.weight(.semibold))
                VStack(alignment: .leading, spacing: 2) {
                    if !output.name.isEmpty { Text("Output: \(output.name)") }
                    if companion.microphoneStopped { Text("Microphone is off. Turn it on separately.") }
                    if let problem { Text(problem).foregroundStyle(.orange) }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                HStack {
                    Button { listen(allowSpeaker: false) } label: {
                        Text("Resume listening").frame(minHeight: 32)
                    }
                    .buttonStyle(.borderedProminent)
                    Button { companion.dismissResume() } label: {
                        Text("Dismiss").frame(minHeight: 32)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .onAppear { output = .current }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
                .receive(on: RunLoop.main)) { _ in output = .current }
            .alert("Play Mac audio through the speaker?", isPresented: $askingSpeaker) {
                Button("Play") { listen(allowSpeaker: true) }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private var problem: String? {
        switch companion.resumeProblem {
        case .waiting: String(localized: "Waiting for Mac companion…")
        case .recording: String(localized: "Mac audio is off while recording, so it isn’t picked up.")
        case .inUse: String(localized: "Another app is still using audio.")
        case .failed: String(localized: "Couldn’t start audio playback.")
        case nil: nil
        }
    }

    private func listen(allowSpeaker: Bool) {
        output = .current
        if !companion.resumeListening(allowSpeaker: allowSpeaker) { askingSpeaker = true }
        else if let problem { UIAccessibility.post(notification: .announcement, argument: problem) }
    }
}
