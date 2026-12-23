import Foundation

/// The pairing keys on this device. One Mac has one key, but it is saved per
/// address, and a Mac's address changes: a new lease at home, Tailscale away.
@MainActor
struct ViewerPairings {
    /// Every saved address that could hold a key.
    var accounts: () -> [String]
    var load: (_ account: String) -> CompanionKey?
    var save: (_ key: CompanionKey, _ account: String) -> Bool
    var remove: (_ account: String) -> Bool

    /// What the viewer proves with. See ViewerAuth.key(pairing:).
    func proofKey(_ account: String) -> Data? {
        load(account).map { ViewerAuth.key(pairing: $0.data) }
    }

    /// One per Mac, most recently used first.
    func proofKeys() -> [Data] {
        var keys: [Data] = []
        for key in accounts().compactMap(proofKey) where !keys.contains(key) { keys.append(key) }
        return keys
    }

    /// Call only after the Mac at this address proved that it holds the key.
    /// Never replaces a key: it can be another Mac's only copy.
    func learn(_ proofKey: Data, at account: String) {
        guard load(account) == nil,
              let key = accounts().lazy.compactMap(load).first(where: { ViewerAuth.key(pairing: $0.data) == proofKey })
        else { return }
        _ = save(key, account)
    }

    /// The other addresses of the Mac paired at this one.
    func copies(of account: String) -> [String] {
        guard let key = load(account) else { return [] }
        return Set(accounts()).filter { $0 != account && load($0) == key }.sorted()
    }

    /// Forgetting a Mac at one address has to forget it everywhere, or the
    /// next connection would find the key again.
    func forgetCopies(of account: String) {
        for copy in copies(of: account) { _ = remove(copy) }
    }
}

#if os(iOS)
extension ViewerPairings {
    static let saved = ViewerPairings(
        accounts: {
            // The host list keeps eight. An approved address outlives its place there.
            (SavedHostsStore.shared.hosts.filter { $0.pixelPort == 9000 }.map(\.host) + PairedMacs.shared.addresses)
                .map { CompanionKey.viewerAccount(address: $0) }
        },
        load: { CompanionKey.load(account: $0) },
        save: { $0.save(account: $1) },
        remove: { account in
            guard CompanionKey.remove(account: account) else { return false }
            // Without its key this address could never be verified again.
            VerifiedHosts.shared.remove(account)
            return true
        })
}
#endif
