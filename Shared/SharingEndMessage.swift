import Foundation

/// Payload of the "sharing-deadline" capability. The Mac sends the time left,
/// not a date, because the two clocks can differ.
struct SharingEndMessage: Codable, Equatable {
    static let feature = "sharing-deadline"

    /// Viewer to Mac. The Mac stays silent until it hears this: a viewer from
    /// before capabilities would drop the link at the first unknown message.
    var watch: Bool?
    /// Mac to viewer. Nothing set means there is no end time.
    var remainingMs: Int?
    var ended: Bool?

    var remaining: TimeInterval? {
        remainingMs.flatMap { (0...86_400_000).contains($0) ? Double($0) / 1000 : nil }
    }
}

/// Which warnings are due. Time left can grow when the owner extends it.
struct SharingWarnings {
    static let marks = [300, 60]
    private var given = Set<Int>()

    /// The mark to announce now, at most once each.
    mutating func due(_ remaining: TimeInterval) -> Int? {
        given = given.filter { remaining <= Double($0) }
        guard let mark = Self.marks.last(where: { remaining <= Double($0) }), !given.contains(mark) else { return nil }
        given.formUnion(Self.marks.filter { $0 >= mark })
        return mark
    }

    static func next(_ remaining: TimeInterval) -> TimeInterval? {
        marks.first { Double($0) < remaining }.map { remaining - Double($0) }
    }
}
