import Foundation

/// The part of a session that failed. The remote check and the support report
/// use the same list, so both name the same step for the same fault.
enum FailureStage: String, Codable, CaseIterable, Sendable {
    case network, connection, identity, picture, input, companion, audio, transfer

    func explanation(bundle: Bundle = .main) -> String {
        switch self {
        case .network: String(localized: "This device couldn’t reach the Mac over the network.", bundle: bundle)
        case .connection: String(localized: "The Mac was found, but it didn’t accept or keep the video connection.", bundle: bundle)
        case .identity: String(localized: "The Mac’s identity couldn’t be confirmed.", bundle: bundle)
        case .picture: String(localized: "The Mac was reached, but no picture arrived.", bundle: bundle)
        case .input: String(localized: "The picture arrived, but input didn’t reach the Mac.", bundle: bundle)
        case .companion: String(localized: "Video works separately. The paired link on TCP port 9003 didn’t connect.", bundle: bundle)
        case .audio: String(localized: "The session worked, but audio didn’t start.", bundle: bundle)
        case .transfer: String(localized: "The session worked, but a transfer didn’t finish.", bundle: bundle)
        }
    }
}
