import Darwin
import Foundation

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

    public let blockID: BlockID
    public let initialGrid: GridSize

    private let lock = NSLock()
    private var fd: Int32
    private var closed = false
    private let writeQueue: DispatchQueue
    private let onSnapshot: @Sendable (Data) -> Void
    private let onOutput: @Sendable (Data) -> Void
    private let onLinkStatus: (@Sendable (RemoteHostLinkStatus) -> Void)?
    private let onClose: (@Sendable () -> Void)?

    public init(
        socketPath: String,
        blockID: BlockID,
        host: String? = nil,
        onSnapshot: @escaping @Sendable (Data) -> Void,
        onOutput: @escaping @Sendable (Data) -> Void,
        onLinkStatus: (@Sendable (RemoteHostLinkStatus) -> Void)? = nil,
        onClose: (@Sendable () -> Void)? = nil
    ) throws {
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

        self.fd = handle
        self.initialGrid = GridSize(columns: Int(ackResult.cols), rows: Int(ackResult.rows))
        startReaderThread(handle: handle)
    }

    deinit {
        close()
    }

    /// Sends raw terminal input (`0x02`) asynchronously to `nd7d`.
    public func sendInput(_ data: Data) {
        guard !data.isEmpty else { return }
        writeQueue.async { [weak self] in
            guard let self, let handle = self.activeFD() else { return }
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
        writeQueue.async { [weak self] in
            guard let self, let handle = self.activeFD() else { return }
            try? Nd7dWire.writeDataFrame(fd: handle, type: .resize, payload: payload)
        }
    }

    /// Disconnects this pane's data stream without closing the remote block.
    public func close() {
        let handleToClose: Int32 = lock.withLock {
            closed = true
            let handle = fd
            fd = -1
            return handle
        }
        if handleToClose >= 0 {
            Darwin.shutdown(handleToClose, SHUT_RDWR)
            Darwin.close(handleToClose)
        }
    }

    private func activeFD() -> Int32? {
        lock.withLock {
            closed || fd < 0 ? nil : fd
        }
    }

    private func isClosed() -> Bool {
        lock.withLock { closed }
    }

    private func startReaderThread(handle: Int32) {
        let thread = Thread { [weak self] in
            while let self, !self.isClosed() {
                do {
                    let (frameType, payload) = try Nd7dWire.readDataFrame(fd: handle)
                    switch frameType {
                    case .vtSnapshot:
                        if !payload.isEmpty {
                            self.onSnapshot(payload)
                        }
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
                    if !self.isClosed() {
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
