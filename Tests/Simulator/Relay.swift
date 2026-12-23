// One address of the demo Mac. It passes the picture, pen and companion ports
// on to the real listeners, and can go silent as a lost network does.
import Foundation
import Network

@MainActor
final class Relay {
    private var listeners: [NWListener] = []
    private var pairs: [ObjectIdentifier: (near: NWConnection, far: NWConnection, stream: Bool)] = [:]
    /// Nothing gets through, and nobody is told.
    var silent = false
    /// The picture stays, but the paired link is refused.
    var linkless = false { didSet { if linkless { cut(streamsOnly: true) } } }

    init(address: String, datagrams: [UInt16], streams: [UInt16], offset: UInt16) throws {
        for (port, parameters) in datagrams.map({ ($0, NWParameters.udp) }) + streams.map({ ($0, NWParameters.tcp) }) {
            parameters.requiredInterfaceType = .loopback
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(host: .init(address), port: .init(rawValue: port)!)
            let listener = try NWListener(using: parameters)
            let onward: NWParameters = datagrams.contains(port) ? .udp : .tcp
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated {
                    if streams.contains(port), self?.linkless == true { return connection.cancel() }
                    self?.join(connection, NWConnection(host: "127.0.0.1", port: .init(rawValue: port + offset)!, using: onward),
                               whole: onward.defaultProtocolStack.transportProtocol is NWProtocolUDP.Options)
                }
            }
            listener.stateUpdateHandler = { if case .failed(let error) = $0 { print("relay \(address):\(port): \(error)"); exit(1) } }
            listener.start(queue: .main)
            listeners.append(listener)
        }
    }

    /// Ends every connection, so the next one starts fresh.
    func cut(streamsOnly: Bool = false) {
        for (id, pair) in pairs where pair.stream || !streamsOnly {
            pair.near.cancel()
            pair.far.cancel()
            pairs[id] = nil
        }
    }

    private func join(_ near: NWConnection, _ far: NWConnection, whole: Bool) {
        pairs[ObjectIdentifier(near)] = (near, far, !whole)
        for connection in [near, far] { connection.start(queue: .main) }
        pump(near, far, whole)
        pump(far, near, whole)
    }

    private func pump(_ from: NWConnection, _ to: NWConnection, _ whole: Bool) {
        let pass: (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void = { [weak self] data, _, ended, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let data, !data.isEmpty, !self.silent { to.send(content: data, completion: .contentProcessed { _ in }) }
                if error != nil || (ended && !whole) {
                    if !self.silent { from.cancel(); to.cancel() }
                    return
                }
                self.pump(from, to, whole)
            }
        }
        if whole { from.receiveMessage(completion: pass) }
        else { from.receive(minimumIncompleteLength: 1, maximumLength: 65536, completion: pass) }
    }
}
