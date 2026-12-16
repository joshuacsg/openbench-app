// swiftc -parse-as-library Watch/RemoteProtocol.swift Tests/WatchControls.swift -o /tmp/watch-tests
import Foundation

@main
enum WatchControlsTests {
    static func main() throws {
        let now = Date()
        var grant = WatchGrant(actions: [.nextSlide, .previousSlide])
        let key = grant.ticket
        precondition(!grant.consume(.nextSlide, ticket: UUID(), sent: now, now: now))
        precondition(!grant.consume(.missionControl, ticket: key, sent: now, now: now))
        precondition(!grant.consume(.nextSlide, ticket: key, sent: now.addingTimeInterval(-4), now: now))
        precondition(!grant.consume(.nextSlide, ticket: key, sent: now.addingTimeInterval(2), now: now))
        precondition(grant.consume(.nextSlide, ticket: key, sent: now, now: now))
        precondition(!grant.consume(.nextSlide, ticket: key, sent: now, now: now))
        let request = WatchRequest.run(.previousSlide, ticket: grant.ticket, sent: now)
        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(WatchRequest.self, from: data)
        guard case let .run(action, ticket, sent) = decoded else { fatalError() }
        precondition(grant.consume(action, ticket: ticket, sent: sent, now: now))
        print("Watch controls passed")
    }
}
