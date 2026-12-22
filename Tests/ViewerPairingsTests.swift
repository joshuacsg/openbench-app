import Foundation

/// The production lookup over a dictionary instead of the Keychain.
@main
@MainActor
private enum ViewerPairingsTests {
    static func main() {
        let studio = CompanionKey(Data(repeating: 1, count: 32))!, laptop = CompanionKey(Data(repeating: 2, count: 32))!
        func derived(_ key: CompanionKey) -> Data { ViewerAuth.key(pairing: key.data) }
        var keys = ["home": studio, "desk": laptop]
        var accounts = ["tailnet", "desk", "home"]
        let pairings = ViewerPairings(accounts: { accounts }, load: { keys[$0] },
                                      save: { keys[$1] = $0; return true }, remove: { keys.removeValue(forKey: $0) != nil })

        precondition(pairings.proofKey("home") == derived(studio) && pairings.proofKey("tailnet") == nil)
        precondition(pairings.proofKeys() == [derived(laptop), derived(studio)])

        // A key nobody saved teaches nothing, and an existing key stays.
        pairings.learn(Data(repeating: 9, count: 32), at: "tailnet")
        pairings.learn(derived(studio), at: "desk")
        precondition(keys == ["home": studio, "desk": laptop])

        pairings.learn(derived(studio), at: "tailnet")
        precondition(keys == ["home": studio, "desk": laptop, "tailnet": studio])
        precondition(pairings.proofKeys() == [derived(studio), derived(laptop)], "a copy is not another Mac")

        precondition(pairings.copies(of: "home") == ["tailnet"] && pairings.copies(of: "desk").isEmpty)
        pairings.forgetCopies(of: "home")
        precondition(keys == ["home": studio, "desk": laptop], "the caller removes the last one")

        // A key at an address that is no longer listed can't be found.
        accounts = ["desk"]
        precondition(pairings.proofKeys() == [derived(laptop)] && pairings.copies(of: "tailnet").isEmpty)
        print("Viewer pairings checks passed")
    }
}
