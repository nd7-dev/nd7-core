import Darwin
import Foundation

/// Thread-safe FIFO coalescer for `Nd7dDataStream` frames crossing from the
/// socket reader thread to `@MainActor`.
///
/// Consecutive `.output` chunks queued before `@MainActor` drains are merged
/// into a single contiguous `Data` buffer (up to `maxCoalescedBytes`) while
/// preserving strict FIFO ordering relative to `.snapshot`, `.linkStatus`, and
/// `.close` events. Only one main-queue dispatch is scheduled per non-empty
/// batch, reducing actor hops during bursts and keeping split `clear` +
/// `redraw` socket frames together in a single `feed(_:)` call.
public final class DataStreamEventCoalescer: @unchecked Sendable {
    public enum Event: Equatable, Sendable {
        case snapshot(Data)
        case output(Data)
        case linkStatus(RemoteHostLinkStatus)
        case close
    }

    private let lock = NSLock()
    private var pending: [Event] = []
    private var drainScheduled = false
    private let maxCoalescedBytes: Int
    private let onDrain: @MainActor ([Event]) -> Void

    public init(
        maxCoalescedBytes: Int = 256 * 1024,
        onDrain: @escaping @MainActor ([Event]) -> Void
    ) {
        self.maxCoalescedBytes = max(1, maxCoalescedBytes)
        self.onDrain = onDrain
    }

    /// Enqueues an event from any thread, merging consecutive `.output` chunks
    /// when the tail entry has headroom under `maxCoalescedBytes`.
    public func enqueue(_ event: Event) {
        let shouldSchedule: Bool = lock.withLock {
            if case .output(let chunk) = event, !pending.isEmpty {
                // Pop the tail element out of `pending` before mutating so `Data`
                // stays uniquely referenced (refcount == 1) and avoids O(N^2) COW copies.
                switch pending.removeLast() {
                case .output(var existing) where existing.count + chunk.count <= maxCoalescedBytes:
                    existing.append(chunk)
                    pending.append(.output(existing))
                case let previous:
                    pending.append(previous)
                    pending.append(event)
                }
            } else {
                pending.append(event)
            }
            if drainScheduled {
                return false
            }
            drainScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.drainOnMain()
            }
        }
    }

    @MainActor
    private func drainOnMain() {
        let batch: [Event] = lock.withLock {
            let out = pending
            pending.removeAll(keepingCapacity: true)
            drainScheduled = false
            return out
        }
        guard !batch.isEmpty else { return }
        onDrain(batch)
    }
}

/// Per-pane binary data-plane connection to `nd7d`'s `owner.sock`.
///
/// Opens a dedicated socket, performs the JSON `data.attach` handshake, and
/// upgrades immediately to the binary framing protocol (`0x01` PTY output,
/// `0x02` input, `0x03` resize, `0x04` initial VT snapshot).
///
/// Incoming frames are read on a dedicated background thread (never blocking
/// the main actor), and outgoing `0x02`/`0x03` writes run on a per-pane serial
/// write queue. Disconnecting cleanly closes the socket without killing the
/// pane on `nd7d`.
public final class Nd7dDataStream: @unchecked Sendable {
    private struct DataAttachParams: Encodable {
        let block: String
        let accept_zstd: Bool
        let remote_pacing: Bool
        let accept_link_status: Bool
    }

    public let id: UUID
    public let blockID: BlockID
    public let initialGrid: GridSize

    private let sharedFD: Nd7dSharedFD
    private let stateLock = NSLock()
    private var started = false
    private var ended = false
    private let writeQueue: DispatchQueue
    private let onSnapshot: @Sendable (Data) -> Void
    private let onOutput: @Sendable (Data) -> Void
    private let onLinkStatus: (@Sendable (RemoteHostLinkStatus) -> Void)?
    private let onClose: (@Sendable () -> Void)?

    public init(
        id: UUID = UUID(),
        socketPath: String,
        blockID: BlockID,
        host: String? = nil,
        autoStart: Bool = true,
        onSnapshot: @escaping @Sendable (Data) -> Void,
        onOutput: @escaping @Sendable (Data) -> Void,
        onLinkStatus: (@Sendable (RemoteHostLinkStatus) -> Void)? = nil,
        onClose: (@Sendable () -> Void)? = nil
    ) throws {
        self.id = id
        self.blockID = blockID
        self.onSnapshot = onSnapshot
        self.onOutput = onOutput
        self.onLinkStatus = onLinkStatus
        self.onClose = onClose
        self.writeQueue = DispatchQueue(
            label: "dev.nd7.data.write.\(blockID.rawValue.suffix(8))",
            qos: .userInteractive
        )

        let handle = try Nd7dWire.connectUnixSocket(path: socketPath)
        let ackResult: Nd7dDataAttachResult
        do {
            let isRemote = host != nil
            let req = Nd7dRpcRequest(
                id: 1,
                method: "data.attach",
                params: DataAttachParams(
                    block: blockID.rawValue,
                    // Local aimd splicer handles zstd + viewport pacing on the WAN hop
                    // and delivers plain VT + 0x08 link status over local owner.sock.
                    accept_zstd: false,
                    remote_pacing: isRemote,
                    accept_link_status: isRemote
                ),
                host: host
            )
            let payload = try JSONEncoder().encode(req)
            try Nd7dWire.writeControlFrame(fd: handle, payload: payload)

            let ackBytes = try Nd7dWire.readControlFrame(fd: handle)
            let ack = try JSONDecoder().decode(
                Nd7dRpcResponse<Nd7dDataAttachResult>.self, from: ackBytes
            )
            if let err = ack.error {
                throw Nd7dWireError.rpcError(code: err.code, message: err.message)
            }
            guard let res = ack.result else {
                throw Nd7dWireError.invalidData("missing data.attach result")
            }
            ackResult = res
        } catch {
            Darwin.close(handle)
            throw error
        }

        self.sharedFD = Nd7dSharedFD(fd: handle)
        self.initialGrid = GridSize(columns: Int(ackResult.cols), rows: Int(ackResult.rows))
        if autoStart {
            start()
        }
    }

    deinit {
        close()
    }

    /// Returns `true` once the stream has been closed or its reader loop ended.
    public var hasEnded: Bool {
        stateLock.withLock { ended } || sharedFD.isClosed
    }

    /// Starts the background reader thread if not already started and not closed.
    public func start() {
        let shouldStart: Bool = stateLock.withLock {
            guard !started, !ended, !sharedFD.isClosed else { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        startReaderThread()
    }

    /// Sends raw terminal input (`0x02`) asynchronously to `nd7d`.
    public func sendInput(_ data: Data) {
        guard !data.isEmpty else { return }
        let fdBox = sharedFD
        writeQueue.async {
            guard let handle = fdBox.acquire() else { return }
            defer { fdBox.release() }
            try? Nd7dWire.writeDataFrame(fd: handle, type: .input, payload: data)
        }
    }

    /// Sends a terminal grid resize (`0x03`) asynchronously to `nd7d`.
    public func sendResize(
        columns: Int, rows: Int, cellWidthPx: UInt16? = nil, cellHeightPx: UInt16? = nil
    ) {
        guard columns > 0, rows > 0 else { return }
        let payload = Nd7dResizePayload(
            cols: UInt16(clamping: columns),
            rows: UInt16(clamping: rows),
            cellWidthPx: cellWidthPx,
            cellHeightPx: cellHeightPx
        ).encode()
        let fdBox = sharedFD
        writeQueue.async {
            guard let handle = fdBox.acquire() else { return }
            defer { fdBox.release() }
            try? Nd7dWire.writeDataFrame(fd: handle, type: .resize, payload: payload)
        }
    }

    /// Disconnects this pane's data stream without closing the remote block.
    public func close() {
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
            while !fdBox.isClosed {
                do {
                    // Never hold a strong reference to `self` across the blocking read
                    // so releasing the stream can run `deinit` and shut down the socket.
                    let (frameType, payload) = try Nd7dWire.readDataFrame(fd: handle)
                    guard let self else { break }
                    switch frameType {
                    case .vtSnapshot:
                        // Always deliver snapshots (including empty ones) so reattach/respawn
                        // handlers still emit `\x1bc\x1b[3J` and clear stale terminal state.
                        self.onSnapshot(payload)
                    case .ptyOutput:
                        if !payload.isEmpty {
                            self.onOutput(payload)
                        }
                    case .linkStatus:
                        if let status = try? JSONDecoder().decode(
                            RemoteHostLinkStatus.self, from: payload
                        ) {
                            self.onLinkStatus?(status)
                        }
                    case .input, .resize, .fileChunk, .fileChunkZstd, .fileEnd:
                        break
                    }
                } catch {
                    guard let self else { break }
                    self.stateLock.withLock { self.ended = true }
                    if !fdBox.isClosed {
                        self.onClose?()
                    }
                    break
                }
            }
        }
        thread.name = "dev.nd7.data.\(blockID.rawValue.suffix(8))"
        thread.qualityOfService = .userInteractive
        thread.start()
    }
}
