import Darwin
import Foundation

/// Synchronous length-prefixed JSON-RPC client connected to `nd7d`'s `owner.sock`.
///
/// Serializes request/response pairs under an internal lock so calls never
/// interleave on the wire. Use a separate `Nd7dEventStream` connection for
/// server-pushed events (`session.attach`).
public final class Nd7dControlClient: @unchecked Sendable {
    public let socketPath: String

    private let lock = NSLock()
    private var fd: Int32
    private var closed = false
    private var nextID: UInt64 = 1
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(socketPath: String) throws {
        self.socketPath = socketPath
        self.fd = try Nd7dWire.connectUnixSocket(path: socketPath)
    }

    deinit {
        close()
    }

    /// Sends one JSON-RPC request and decodes its typed result.
    ///
    /// Automatically recovers once from a stale/broken Unix socket (`eof`,
    /// `EPIPE`, `ECONNRESET`, `ENOTCONN`, `EBADF`) by reconnecting transparently.
    public func call<Params: Encodable, Result: Decodable>(
        _ method: String,
        params: Params,
        host: String? = nil
    ) throws -> Result {
        try lock.withLock {
            guard !closed else { throw Nd7dWireError.eof }
            if fd < 0 {
                try reconnectLocked()
            }
            do {
                return try sendAndReceiveLocked(method, params: params, host: host)
            } catch where Self.isReconnectableTransportError(error) {
                dropSocketLocked()
                guard !closed else { throw error }
                try reconnectLocked()
                return try sendAndReceiveLocked(method, params: params, host: host)
            }
        }
    }

    /// Closes the underlying socket without affecting `nd7d` or any session.
    public func close() {
        lock.withLock {
            closed = true
            dropSocketLocked()
        }
    }

    /// Simulates an unexpected transport drop (closing the underlying fd without
    /// permanently marking the client closed) for unit tests.
    func dropConnectionForTesting() {
        lock.withLock {
            dropSocketLocked()
        }
    }

    private func sendAndReceiveLocked<Params: Encodable, Result: Decodable>(
        _ method: String,
        params: Params,
        host: String?
    ) throws -> Result {
        let reqID = nextID
        nextID += 1
        let request = Nd7dRpcRequest(id: reqID, method: method, params: params, host: host)
        let payload = try encoder.encode(request)
        try Nd7dWire.writeControlFrame(fd: fd, payload: payload)

        let responseBytes = try Nd7dWire.readControlFrame(fd: fd)
        let response = try decoder.decode(Nd7dRpcResponse<Result>.self, from: responseBytes)
        if let err = response.error {
            throw Nd7dWireError.rpcError(code: err.code, message: err.message)
        }
        guard let result = response.result else {
            throw Nd7dWireError.invalidData("missing result for \(method)")
        }
        return result
    }

    private func reconnectLocked() throws {
        dropSocketLocked()
        fd = try Nd7dWire.connectUnixSocket(path: socketPath)
    }

    private func dropSocketLocked() {
        guard fd >= 0 else { return }
        let handle = fd
        fd = -1
        Darwin.shutdown(handle, SHUT_RDWR)
        Darwin.close(handle)
    }

    private static func isReconnectableTransportError(_ error: Error) -> Bool {
        guard let wireError = error as? Nd7dWireError else { return false }
        switch wireError {
        case .eof:
            return true
        case let .ioError(code, _):
            return code == EPIPE || code == ECONNRESET || code == ENOTCONN || code == EBADF
        default:
            return false
        }
    }
}

/// Dedicated `owner.sock` connection subscribed to `nd7d`'s monotonic server
/// event stream (`session.attach { all: true }`), reading frames on a
/// background thread so the main actor is never blocked.
public final class Nd7dEventStream: @unchecked Sendable {
    private struct AttachParams: Encodable {
        let all: Bool
    }

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var stopped = false
    private let onEvent: @Sendable (Nd7dEventFrame) -> Void
    private let onDisconnect: (@Sendable () -> Void)?

    public init(
        socketPath: String,
        host: String? = nil,
        onEvent: @escaping @Sendable (Nd7dEventFrame) -> Void,
        onDisconnect: (@Sendable () -> Void)? = nil
    ) throws {
        self.onEvent = onEvent
        self.onDisconnect = onDisconnect

        let handle = try Nd7dWire.connectUnixSocket(path: socketPath)
        do {
            let req = Nd7dRpcRequest(
                id: 1,
                method: "session.attach",
                params: AttachParams(all: true),
                host: host
            )
            let payload = try JSONEncoder().encode(req)
            try Nd7dWire.writeControlFrame(fd: handle, payload: payload)

            let ackBytes = try Nd7dWire.readControlFrame(fd: handle)
            let ack = try JSONDecoder().decode(
                Nd7dRpcResponse<Nd7dSessionAttachResult>.self, from: ackBytes
            )
            if let err = ack.error {
                throw Nd7dWireError.rpcError(code: err.code, message: err.message)
            }
        } catch {
            Darwin.close(handle)
            throw error
        }

        self.fd = handle
        startReaderThread(handle: handle)
    }

    deinit {
        stop()
    }

    public func stop() {
        let handleToClose: Int32 = lock.withLock {
            stopped = true
            let handle = fd
            fd = -1
            return handle
        }
        if handleToClose >= 0 {
            Darwin.shutdown(handleToClose, SHUT_RDWR)
            Darwin.close(handleToClose)
        }
    }

    private func isStopped() -> Bool {
        lock.withLock { stopped }
    }

    private func startReaderThread(handle: Int32) {
        let thread = Thread { [weak self] in
            let decoder = JSONDecoder()
            while let self, !self.isStopped() {
                do {
                    let frameBytes = try Nd7dWire.readControlFrame(fd: handle)
                    if let event = try? decoder.decode(Nd7dEventFrame.self, from: frameBytes) {
                        self.onEvent(event)
                    }
                } catch {
                    if !self.isStopped() {
                        self.onDisconnect?()
                    }
                    break
                }
            }
        }
        thread.name = "dev.nd7.events"
        thread.qualityOfService = .userInitiated
        thread.start()
    }
}
