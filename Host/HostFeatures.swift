/// The optional capabilities this Mac offers a paired viewer. Add one line per
/// feature. Each lives in its own file and owns its payload types.
@MainActor
enum HostFeatures {
    static func install(on companion: HostCompanion, manager: HostManager) {
        companion.register(MenuSearch())
        companion.register(TextSelection())
        companion.register(NearbyControls())
    }
}
