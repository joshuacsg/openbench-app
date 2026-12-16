// swiftc -parse-as-library Watch/RemoteProtocol.swift Tests/WatchControls.swift -o "$tmp/watch-tests"
import Foundation
import ImageIO
import UniformTypeIdentifiers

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
        try lookGrants(now)
        try lookFrames()
        print("Watch controls passed")
    }

    private static func lookGrants(_ now: Date) throws {
        let legacy = Data(#"{"state":"ready","actions":["nextSlide"]}"#.utf8)
        let status = try JSONDecoder().decode(WatchResponse.self, from: legacy)
        precondition(status.canLook == nil)
        for var denied in [WatchGrant(actions: [.nextSlide]), WatchGrant(actions: [], canLook: true)] {
            let key = denied.ticket
            precondition(!denied.canLook && !denied.consumeLook(ticket: key, sent: now, now: now))
            precondition(denied.ticket == key)
        }

        var grant = WatchGrant(actions: [.previousSlide], canLook: true)
        let key = grant.ticket
        precondition(!grant.consumeLook(ticket: UUID(), sent: now, now: now))
        precondition(!grant.consumeLook(ticket: key, sent: now.addingTimeInterval(-4), now: now))
        precondition(!grant.consumeLook(ticket: key, sent: now.addingTimeInterval(2), now: now))
        let data = try JSONEncoder().encode(WatchRequest.look(ticket: key, sent: now))
        guard case let .look(ticket, sent) = try JSONDecoder().decode(WatchRequest.self, from: data)
        else { fatalError() }
        precondition(grant.consumeLook(ticket: ticket, sent: sent, now: now))
        precondition(!grant.consumeLook(ticket: ticket, sent: sent, now: now))
        precondition(!grant.consume(.previousSlide, ticket: ticket, sent: sent, now: now))
        let next = grant.ticket
        precondition(grant.consume(.previousSlide, ticket: next, sent: now, now: now))
        precondition(!grant.consumeLook(ticket: next, sent: now, now: now))
    }

    private static func lookFrames() throws {
        // A synthetic solid rectangle, entirely in memory.
        let context = CGContext(data: nil, width: 1024, height: 64, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        let bytes = NSMutableData()
        let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        let jpeg = bytes as Data
        let status = WatchResponse(state: .ready, ticket: UUID(), actions: [.nextSlide], canLook: true)
        let data = try JSONEncoder().encode(WatchLookReply(status: status, jpeg: jpeg))
        let reply = try JSONDecoder().decode(WatchLookReply.self, from: data)
        precondition(reply.status.ticket == status.ticket && reply.jpeg == jpeg)
        precondition((try? JSONDecoder().decode(WatchResponse.self, from: data)) == nil)
        precondition(WatchLookReply.image(from: jpeg)?.width == 512)
        precondition(WatchLookReply.image(from: Data()) == nil)
        precondition(WatchLookReply.image(from: jpeg.dropLast()) == nil)
        precondition(WatchLookReply.image(from: Data([0xff, 0xd8, 0xff, 0xd9])) == nil)

        // Pad with a valid JPEG comment to test the exact wire limit.
        let length = 32 * 1024 - jpeg.count - 2
        let comment = Data([0xff, 0xfe, UInt8(length >> 8), UInt8(length & 255)]) +
            Data(repeating: 65, count: length - 2)
        let full = jpeg.prefix(2) + comment + jpeg.dropFirst(2)
        precondition(full.count == 32 * 1024 && WatchLookReply.image(from: full) != nil)
        let oversized = full.prefix(2) + Data([0xff]) + full.dropFirst(2)
        precondition(WatchLookReply.image(from: oversized) == nil)
    }
}
