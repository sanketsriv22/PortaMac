//  Length-prefixed message framing on top of a Network.framework TCP connection.

import Foundation
import Network

public final class FramedConnection {
    public let connection: NWConnection
    private let queue: DispatchQueue

    /// Called on `queue` for every complete message.
    public var onMessage: ((UInt8, Data) -> Void)?
    /// Called on `queue` once, when the connection fails or closes.
    public var onClose: ((Error?) -> Void)?
    /// Called on `queue` when the connection becomes ready.
    public var onReady: (() -> Void)?

    private var closed = false
    private let lock = NSLock()
    private var _inFlight = 0
    /// Number of sends that have not completed yet (used for video backpressure).
    public var inFlight: Int { lock.lock(); defer { lock.unlock() }; return _inFlight }

    public static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        return params
    }

    public init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    public convenience init(host: String, port: UInt16, queue: DispatchQueue) {
        let conn = NWConnection(host: NWEndpoint.Host(host),
                                port: NWEndpoint.Port(rawValue: port) ?? 7420,
                                using: FramedConnection.tcpParameters())
        self.init(conn, queue: queue)
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onReady?()
                self.readHeader()
            case .failed(let err):
                self.close(err)
            case .cancelled:
                self.close(nil)
            case .waiting(let err):
                // e.g. host unreachable; surface it rather than hanging forever
                self.close(err)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    public func send(_ data: Data) {
        lock.lock(); _inFlight += 1; lock.unlock()
        connection.send(content: data, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            self.lock.lock(); self._inFlight -= 1; self.lock.unlock()
            if let err { self.queue.async { self.close(err) } }
        })
    }

    public func cancel() {
        connection.cancel()
    }

    private func close(_ err: Error?) {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClose?(err)
        onClose = nil
        onMessage = nil
    }

    private func readHeader() {
        connection.receive(minimumIncompleteLength: PortaMac.headerSize,
                           maximumLength: PortaMac.headerSize) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let error { self.close(error); return }
            guard let data, data.count == PortaMac.headerSize else {
                if isComplete { self.close(nil) } else { self.readHeader() }
                return
            }
            guard let (type, len) = Frame.header(data) else { self.close(nil); return }
            if len == 0 {
                self.onMessage?(type, Data())
                self.readHeader()
            } else {
                self.readPayload(type: type, length: len)
            }
        }
    }

    private func readPayload(type: UInt8, length: Int) {
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let error { self.close(error); return }
            guard let data, data.count == length else { self.close(nil); return }
            self.onMessage?(type, data)
            if isComplete { self.close(nil) } else { self.readHeader() }
        }
    }
}
