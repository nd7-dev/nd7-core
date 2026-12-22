import Darwin
import Foundation

/// Synchronous length-prefixed JSON-RPC client connected to `nd7d`'s `owner.sock`.
///
/// Serializes request/response pairs under an internal lock so calls never
/// interleave on the wire. Use a separate `Nd7dEventStream` connection for
/// server-pushed events (`session.attach`).
public final class Nd7dControlClient: @unchecked Sendable {
    public let socketPath: String
    public let ioTimeoutSeconds: Double?

    private let rpcLock = NSLock()
    private let fdLock = NSLock()
    private var fd: Int32
    private var closed = false
    private var activeIOUsers = 0
    private var nextID: UInt64 = 1
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(socketPath: String, ioTimeoutSeconds: Double? = nil) throws {
        self.socketPath = socketPath
        self.ioTimeoutSeconds = ioTimeoutSeconds
        self.fd = try Nd7dWire.connectUnixSocket(
            path: socketPath,
            ioTimeoutSeconds: ioTimeoutSeconds
        )
    }

    deinit {
        close()
    }

    /// Sends one JSON-RPC request and decodes its typed result.
    ///
    /// Automatically recovers once from a stale/broken Unix socket (`eof`,
    /// `EPIPE`, `ECONNRESET`, `ENOTCONN`, `EBADF`) by reconnecting transparently.
    /// Any other framing or transport error drops the socket before rethrowing so
    /// subsequent calls never read desynchronized bytes.
    public func call<Params: Encodable, Result: Decodable>(
        _ method: String,
        params: Params,
        host: String? = nil
    ) throws -> Result {
        try rpcLock.withLock {
            let (isClosed, currentFD) = fdLock.withLock { (closed, fd) }
            guard !isClosed else { throw Nd7dWireError.eof }
            if currentFD < 0 {
                try reconnectLocked()
            }
            do {
                return try sendAndReceiveLocked(method, params: params, host: host)
            } catch where Self.isReconnectableTransportError(error) {
                dropSocketLocked()
                guard !fdLock.withLock({ closed }) else { throw error }
                try reconnectLocked()
                return try sendAndReceiveLocked(method, params: params, host: host)
            } catch {
                if Self.shouldDropSocketOnError(error) {
                    dropSocketLocked()
                }
                throw error
            }
        }
    }

    /// Closes the underlying socket without affecting `nd7d` or any session.
    /// Never blocks waiting for an in-flight RPC: wakes any blocked `read`/`write`
    /// immediately via `shutdown(SHUT_RDWR)` and defers `Darwin.close(fd)` until
    /// the in-flight I/O finishes.
    public func close() {
        let fdToShutdown: Int32 = fdLock.withLock {
            closed = true
            guard fd >= 0 else { return -1 }
            activeIOUsers += 1
            return fd
        }
        guard fdToShutdown >= 0 else { return }
        Darwin.shutdown(fdToShutdown, SHUT_RDWR)
        endIOUser()
    }

    /// Simulates an unexpected transport drop (closing the underlying fd without
    /// permanently marking the client closed) for unit tests.
    func dropConnectionForTesting() {
        rpcLock.withLock {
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

        guard let activeFD = beginIOUser() else {
            throw Nd7dWireError.eof
        }
        let responseBytes: Data
        do {
            try Nd7dWire.writeControlFrame(fd: activeFD, payload: payload)
            responseBytes = try Nd7dWire.readControlFrame(fd: activeFD)
        } catch {
            endIOUser()
            throw error
        }
        endIOUser()

        let response = try decoder.decode(Nd7dRpcResponse<Result>.self, from: responseBytes)
        if let err = response.error {
            throw Nd7dWireError.rpcError(code: err.code, message: err.message)
        }
        guard let result = response.result else {
            throw Nd7dWireError.invalidData("missing result for \(method)")
        }
        return result
    }

    private func beginIOUser() -> Int32? {
        fdLock.withLock {
            guard !closed, fd >= 0 else { return nil }
            activeIOUsers += 1
            return fd
        }
    }

    private func endIOUser() {
        let fdToClose: Int32 = fdLock.withLock {
            activeIOUsers -= 1
            if closed, activeIOUsers == 0, fd >= 0 {
                let handle = fd
                fd = -1
                return handle
            }
            return -1
        }
        if fdToClose >= 0 {
            Darwin.close(fdToClose)
        }
    }

    private func reconnectLocked() throws {
        dropSocketLocked()
        let newFD = try Nd7dWire.connectUnixSocket(
            path: socketPath,
            ioTimeoutSeconds: ioTimeoutSeconds
        )
        let installed: Bool = fdLock.withLock {
            guard !closed else { return false }
            fd = newFD
            return true
        }
        if !installed {
            Darwin.shutdown(newFD, SHUT_RDWR)
            Darwin.close(newFD)
            throw Nd7dWireError.eof
        }
    }

    private func dropSocketLocked() {
        let handle: Int32 = fdLock.withLock {
            guard fd >= 0, activeIOUsers == 0 else { return -1 }
            let current = fd
            fd = -1
            return current
        }
        if handle >= 0 {
            Darwin.shutdown(handle, SHUT_RDWR)
            Darwin.close(handle)
        }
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

    private static func shouldDropSocketOnError(_ error: Error) -> Bool {
        if case Nd7dWireError.rpcError = error {
            return false
        }
        return true
    }
}

/// Reference-counted POSIX socket descriptor wrapper shared by a stream and its
/// background I/O threads/queues. `close()` wakes blocked `read`/`write` calls
/// via `shutdown(SHUT_RDWR)` and defers the single `Darwin.close(fd)` until all
/// active I/O users have exited, preventing POSIX FD-reuse / use-after-close races.
internal final class Nd7dSharedFD: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    private var closed = false
    private var activeUsers = 0

    init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        close()
    }

    var isClosed: Bool {
        lock.withLock { closed }
    }

    var hasOpenDescriptor: Bool {
        lock.withLock { fd >= 0 }
    }

    func acquire() -> Int32? {
        lock.withLock {
            guard !closed, fd >= 0 else { return nil }
            activeUsers += 1
            return fd
        }
    }

    func release() {
        let fdToClose: Int32 = lock.withLock {
            activeUsers -= 1
            if closed, activeUsers == 0, fd >= 0 {
                let handle = fd
                fd = -1
                return handle
            }
            return -1
        }
        if fdToClose >= 0 {
            Darwin.close(fdToClose)
        }
    }

    func close() {
        let fdToShutdown: Int32 = lock.withLock {
            closed = true
            guard fd >= 0 else { return -1 }
            activeUsers += 1
            return fd
        }
        guard fdToShutdown >= 0 else { return }
        Darwin.shutdown(fdToShutdown, SHUT_RDWR)
        release()
    }
}

/// Dedicated `owner.sock` connection subscribed to `nd7d`'s monotonic server
/// event stream (`session.attach { all: true }`), reading frames on a
/// background thread so the main actor is never blocked.
public final class Nd7dEventStream: @unchecked Sendable {
    private struct AttachParams: Encodable {
        let all: Bool
    }

    public let id: UUID

    private let sharedFD: Nd7dSharedFD
    private let stateLock = NSLock()
    private var started = false
    private var ended = false
    private let onEvent: @Sendable (Nd7dEventFrame) -> Void
    private let onDisconnect: (@Sendable () -> Void)?

    public init(
        id: UUID = UUID(),
        socketPath: String,
        host: String? = nil,
        autoStart: Bool = true,
        onEvent: @escaping @Sendable (Nd7dEventFrame) -> Void,
        onDisconnect: (@Sendable () -> Void)? = nil
    ) throws {
        self.id = id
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

        self.sharedFD = Nd7dSharedFD(fd: handle)
        if autoStart {
            start()
        }
    }

    deinit {
        stop()
    }

    /// Returns `true` once the stream has been stopped or its reader loop ended.
    public var hasEnded: Bool {
        stateLock.withLock { ended } || sharedFD.isClosed
    }

    /// Starts the background reader thread if not already started and not stopped.
    public func start() {
        let shouldStart: Bool = stateLock.withLock {
            guard !started, !ended, !sharedFD.isClosed else { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        startReaderThread()
    }

    public func stop() {
        stateLock.withLock { ended = true }
        sharedFD.close()
    }

    private func startReaderThread() {
        guard let handle = sharedFD.acquire() else {
            stateLock.withLock { ended = true }
            return
        }
        let fdBox = sharedFD
        let thread = Thread { [weak self] in
            defer { fdBox.release() }
            let decoder = JSONDecoder()
            while !fdBox.isClosed {
                do {
                    // Never hold a strong reference to `self` across the blocking read.
                    let frameBytes = try Nd7dWire.readControlFrame(fd: handle)
                    guard let self else { break }
                    if let event = try? decoder.decode(Nd7dEventFrame.self, from: frameBytes) {
                        self.onEvent(event)
                    }
                } catch {
                    guard let self else { break }
                    self.stateLock.withLock { self.ended = true }
                    if !fdBox.isClosed {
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
