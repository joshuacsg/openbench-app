import LocalAuthentication

/// Touch ID or the Mac's password. A viewer with input can click anything in
/// this menu, but it can't pass this.
@MainActor
enum LocalOwner {
    /// macOS puts "FastPort Host is trying to" in front of the reason.
    static func confirm(_ reason: String) async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        return await withCheckedContinuation { result in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { allowed, _ in
                result.resume(returning: allowed)
            }
        }
    }
}
