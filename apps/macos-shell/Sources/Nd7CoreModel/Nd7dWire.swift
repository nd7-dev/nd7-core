import Darwin
import Foundation

/// Errors raised by `aimd` Unix socket framing, RPC calls, or autostart.
public enum Nd7dWireError: Error, LocalizedError, Equatable, Sendable {
    case socketPathTooLong(String)
    case connectFailed(Int32, String)
    case eof
    case ioError(Int32, String)
    case frameTooLarge(Int)
    case invalidData(String)
    case rpcError(code: String, message: String)
    case autostartFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .socketPathTooLong(path):
            "Unix socket path exceeds 104-byte SUN_LEN limit: \(path)"
        case let .connectFailed(code, path):
            "Failed to connect to \(path) (errno \(code): \(String(cString: strerror(code))))"
        case .eof:
            "Unexpected EOF on aimd socket"
        case let .ioError(code, op):
            "aimd socket \(op) failed (errno \(code): \(String(cString: strerror(code))))"
        case let .frameTooLarge(size):
            "aimd frame size \(size) exceeds protocol limit"
        case let .invalidData(reason):
            "Invalid aimd wire frame: \(reason)"
        case let .rpcError(code, message):
            "aimd RPC error (\(code)): \(message)"
        case let .autostartFailed(reason):
            "Failed to start aimd: \(reason)"
        }
    }
}

/// Binary data-plane frame types (`crates/nd7-proto/src/data.rs`).
public enum Nd7dDataFrameType: UInt8, Equatable, Sendable {
    /// Server → client: raw PTY output bytes.
    case ptyOutput = 0x01
    /// Client → server: raw terminal input bytes.
    case input = 0x02
    /// Client → server: terminal grid resize (`cols`, `rows`, optional cell pixels).
    case resize = 0x03
    /// Server → client: initial VT replay snapshot sent immediately after `data.attach`.
    case vtSnapshot = 0x04
    /// Local hub → client: JSON link status emitted during transparent stream splicing.
    case linkStatus = 0x08
    /// Client → server: raw file upload chunk (`file.upload`).
    case fileChunk = 0x09
    /// Client → server: zstd-compressed file upload chunk (`file.upload`).
    case fileChunkZstd = 0x0A
    /// Client → server: zero-length end-of-file marker committing `file.upload`.
    case fileEnd = 0x0B
}

/// Payload for a `0x03` (`resize`) binary data-plane frame.
public struct Nd7dResizePayload: Equatable, Sendable {
    public var cols: UInt16
    public var rows: UInt16
    public var cellWidthPx: UInt16?
    public var cellHeightPx: UInt16?

    public init(
        cols: UInt16,
        rows: UInt16,
        cellWidthPx: UInt16? = nil,
        cellHeightPx: UInt16? = nil
    ) {
        self.cols = cols
        self.rows = rows
        self.cellWidthPx = cellWidthPx
        self.cellHeightPx = cellHeightPx
    }

    /// Encodes as 4 bytes (`cols`, `rows`) or 8 bytes (+ pixel cell dims), big-endian.
    public func encode() -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(cellWidthPx != nil && cellHeightPx != nil ? 8 : 4)
        appendUInt16BE(cols, to: &bytes)
        appendUInt16BE(rows, to: &bytes)
        if let cw = cellWidthPx, let ch = cellHeightPx {
            appendUInt16BE(cw, to: &bytes)
            appendUInt16BE(ch, to: &bytes)
        }
        return Data(bytes)
    }

    /// Decodes a 4-byte or 8-byte big-endian resize payload.
    public static func decode(_ data: Data) throws -> Nd7dResizePayload {
        let bytes = Array(data)
        switch bytes.count {
        case 4:
            return Nd7dResizePayload(
                cols: readUInt16BE(bytes[0], bytes[1]),
                rows: readUInt16BE(bytes[2], bytes[3])
            )
        case 8:
            return Nd7dResizePayload(
                cols: readUInt16BE(bytes[0], bytes[1]),
                rows: readUInt16BE(bytes[2], bytes[3]),
                cellWidthPx: readUInt16BE(bytes[4], bytes[5]),
                cellHeightPx: readUInt16BE(bytes[6], bytes[7])
            )
        default:
            throw Nd7dWireError.invalidData(
                "invalid resize payload length \(bytes.count) (expected 4 or 8)"
            )
        }
    }
}

/// Pure-Swift framing and Unix domain socket helpers matching `crates/nd7-proto`.
public enum Nd7dWire {
    /// Maximum control-plane JSON payload (16 MiB).
    public static let maxControlFrameBytes = 16 * 1024 * 1024
    /// Maximum binary data-plane payload (32 MiB).
    public static let maxDataFrameBytes = 32 * 1024 * 1024

    // MARK: - Control framing (u32 BE length + UTF-8 JSON)

    public static func encodeControlFrame(_ payload: Data) throws -> Data {
        guard payload.count <= maxControlFrameBytes else {
            throw Nd7dWireError.frameTooLarge(payload.count)
        }
        var out = Data(capacity: 4 + payload.count)
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    public static func decodeControlFrame(from buffer: Data, offset: inout Int) throws -> Data {
        guard offset >= 0, offset + 4 <= buffer.count else {
            throw Nd7dWireError.eof
        }
        let len = Int(readUInt32BE(buffer, at: offset))
        guard len <= maxControlFrameBytes else {
            throw Nd7dWireError.frameTooLarge(len)
        }
        let bodyStart = offset + 4
        let bodyEnd = bodyStart + len
        guard bodyEnd <= buffer.count else {
            throw Nd7dWireError.eof
        }
        let start = buffer.index(buffer.startIndex, offsetBy: bodyStart)
        let end = buffer.index(buffer.startIndex, offsetBy: bodyEnd)
        offset = bodyEnd
        return Data(buffer[start..<end])
    }

    // MARK: - Binary data framing (u32 BE (1 + payload.count) + u8 type + payload)

    public static func encodeDataFrame(type: Nd7dDataFrameType, payload: Data) throws -> Data {
        guard payload.count <= maxDataFrameBytes else {
            throw Nd7dWireError.frameTooLarge(payload.count)
        }
        var out = Data(capacity: 5 + payload.count)
        var totalBE = UInt32(payload.count + 1).bigEndian
        withUnsafeBytes(of: &totalBE) { out.append(contentsOf: $0) }
        out.append(type.rawValue)
        out.append(payload)
        return out
    }

    public static func decodeDataFrame(
        from buffer: Data, offset: inout Int
    ) throws -> (type: Nd7dDataFrameType, payload: Data) {
        guard offset >= 0, offset + 4 <= buffer.count else {
            throw Nd7dWireError.eof
        }
        let totalLen = Int(readUInt32BE(buffer, at: offset))
        guard totalLen >= 1 else {
            throw Nd7dWireError.invalidData("data frame length must be >= 1")
        }
        let payloadLen = totalLen - 1
        guard payloadLen <= maxDataFrameBytes else {
            throw Nd7dWireError.frameTooLarge(payloadLen)
        }
        let typeOffset = offset + 4
        let bodyStart = typeOffset + 1
        let bodyEnd = bodyStart + payloadLen
        guard bodyEnd <= buffer.count else {
            throw Nd7dWireError.eof
        }
        let rawType = buffer[buffer.index(buffer.startIndex, offsetBy: typeOffset)]
        guard let frameType = Nd7dDataFrameType(rawValue: rawType) else {
            throw Nd7dWireError.invalidData("unknown data frame type 0x\(String(rawType, radix: 16))")
        }
        let start = buffer.index(buffer.startIndex, offsetBy: bodyStart)
        let end = buffer.index(buffer.startIndex, offsetBy: bodyEnd)
        offset = bodyEnd
        return (frameType, Data(buffer[start..<end]))
    }

    // MARK: - POSIX Unix domain socket I/O

    /// Connects a blocking `AF_UNIX` stream socket to `path`, with `SO_NOSIGPIPE`,
    /// `FD_CLOEXEC`, and optional `SO_RCVTIMEO`/`SO_SNDTIMEO` enabled.
    public static func connectUnixSocket(
        path: String,
        ioTimeoutSeconds: Double? = nil
    ) throws -> Int32 {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(path.utf8)
        guard utf8.count < maxLen else {
            throw Nd7dWireError.socketPathTooLong(path)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw Nd7dWireError.ioError(errno, "socket")
        }

        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var noSigPipe: Int32 = 1
        _ = setsockopt(
            fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)
        )
        if let timeout = ioTimeoutSeconds, timeout > 0 {
            let wholeSec = Int(timeout.rounded(.down))
            let usec = Int32(((timeout - Double(wholeSec)) * 1_000_000).rounded())
            var tv = timeval(
                tv_sec: wholeSec,
                tv_usec: (wholeSec == 0 && usec == 0) ? 1 : usec
            )
            _ = setsockopt(
                fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)
            )
            _ = setsockopt(
                fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)
            )
        }

        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in utf8.enumerated() {
                raw[i] = byte
            }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let err = errno
            Darwin.close(fd)
            throw Nd7dWireError.connectFailed(err, path)
        }
        return fd
    }

    /// Writes every byte of `data` to `fd`, retrying `EINTR`.
    public static func writeAll(fd: Int32, data: Data) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n > 0 {
                    written += n
                } else if n < 0, errno == EINTR {
                    continue
                } else {
                    throw Nd7dWireError.ioError(errno, "write")
                }
            }
        }
    }

    /// Reads exactly `count` bytes from `fd`, retrying `EINTR`.
    public static func readExact(fd: Int32, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var total = 0
            while total < count {
                let n = Darwin.read(fd, base.advanced(by: total), count - total)
                if n > 0 {
                    total += n
                } else if n == 0 {
                    throw Nd7dWireError.eof
                } else if errno == EINTR {
                    continue
                } else {
                    throw Nd7dWireError.ioError(errno, "read")
                }
            }
        }
        return data
    }

    public static func writeControlFrame(fd: Int32, payload: Data) throws {
        let frame = try encodeControlFrame(payload)
        try writeAll(fd: fd, data: frame)
    }

    public static func readControlFrame(fd: Int32) throws -> Data {
        let header = try readExact(fd: fd, count: 4)
        let len = Int(readUInt32BE(header, at: 0))
        guard len <= maxControlFrameBytes else {
            throw Nd7dWireError.frameTooLarge(len)
        }
        return try readExact(fd: fd, count: len)
    }

    public static func writeDataFrame(
        fd: Int32, type: Nd7dDataFrameType, payload: Data
    ) throws {
        let frame = try encodeDataFrame(type: type, payload: payload)
        try writeAll(fd: fd, data: frame)
    }

    public static func readDataFrame(
        fd: Int32
    ) throws -> (type: Nd7dDataFrameType, payload: Data) {
        let header = try readExact(fd: fd, count: 5)
        let totalLen = Int(readUInt32BE(header, at: 0))
        guard totalLen >= 1 else {
            throw Nd7dWireError.invalidData("data frame length must be >= 1")
        }
        let payloadLen = totalLen - 1
        guard payloadLen <= maxDataFrameBytes else {
            throw Nd7dWireError.frameTooLarge(payloadLen)
        }
        let rawType = header[header.index(header.startIndex, offsetBy: 4)]
        guard let frameType = Nd7dDataFrameType(rawValue: rawType) else {
            throw Nd7dWireError.invalidData("unknown data frame type 0x\(String(rawType, radix: 16))")
        }
        let payload = try readExact(fd: fd, count: payloadLen)
        return (frameType, payload)
    }
}

private func appendUInt16BE(_ value: UInt16, to bytes: inout [UInt8]) {
    bytes.append(UInt8((value >> 8) & 0xFF))
    bytes.append(UInt8(value & 0xFF))
}

private func readUInt16BE(_ hi: UInt8, _ lo: UInt8) -> UInt16 {
    (UInt16(hi) << 8) | UInt16(lo)
}

private func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
    let i0 = data.index(data.startIndex, offsetBy: offset)
    let b0 = UInt32(data[i0])
    let b1 = UInt32(data[data.index(after: i0)])
    let b2 = UInt32(data[data.index(i0, offsetBy: 2)])
    let b3 = UInt32(data[data.index(i0, offsetBy: 3)])
    return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
}

// MARK: - Control JSON wire models (`crates/nd7-proto/src/{control,layout,methods}.rs`)

public struct Nd7dEmptyParams: Encodable, Sendable {
    public init() {}
}

public struct Nd7dRpcRequest<Params: Encodable>: Encodable {
    public let id: UInt64
    public let method: String
    public let params: Params
    public let host: String?

    public init(id: UInt64, method: String, params: Params, host: String? = nil) {
        self.id = id
        self.method = method
        self.params = params
        self.host = host
    }
}

public struct Nd7dRpcError: Decodable, Equatable, Sendable {
    public let code: String
    public let message: String
}

public struct Nd7dRpcResponse<Result: Decodable>: Decodable {
    public let id: UInt64
    public let result: Result?
    public let error: Nd7dRpcError?
}

public struct Nd7dEventPayload: Decodable, Equatable, Sendable {
    public let session: String?
    public let window: String?
    public let block: String?
    public let split: String?
    public let revision: UInt64?
    public let exitCode: Int32?

    enum CodingKeys: String, CodingKey {
        case session
        case window
        case block
        case split
        case revision
        case exitCode = "exit_code"
    }
}

public struct Nd7dEventFrame: Decodable, Equatable, Sendable {
    public let seq: UInt64
    public let event: String
    public let payload: Nd7dEventPayload
}

public struct Nd7dServerVersionResult: Decodable, Equatable, Sendable {
    public let version: String
    public let protocolVersion: UInt32
    public let pid: UInt32
    public let auditSessionId: String?

    enum CodingKeys: String, CodingKey {
        case version
        case protocolVersion = "protocol_version"
        case pid
        case auditSessionId = "audit_session_id"
    }
}

public struct Nd7dServerStopParams: Encodable, Equatable, Sendable {
    public let discard: Bool

    public init(discard: Bool = false) {
        self.discard = discard
    }
}

public struct Nd7dServerStopResult: Decodable, Equatable, Sendable {
    public let stopped: Bool
}

public struct Nd7dServerSnapshotResult: Decodable, Equatable, Sendable {
    public let sessions: Int
    public let windows: Int
    public let blocks: Int
    public let vtBytes: Int
    public let path: String

    enum CodingKeys: String, CodingKey {
        case sessions
        case windows
        case blocks
        case vtBytes = "vt_bytes"
        case path
    }
}

public struct Nd7dSessionSummary: Decodable, Equatable, Sendable {
    public let id: String
    public let label: String?
    public let revision: UInt64
    public let windowCount: Int
    public let blockCount: Int

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case revision
        case windowCount = "window_count"
        case blockCount = "block_count"
    }
}

public struct Nd7dSessionListResult: Decodable, Equatable, Sendable {
    public let sessions: [Nd7dSessionSummary]
}

public indirect enum Nd7dLayoutNode: Decodable, Equatable, Sendable {
    case leaf(block: String)
    case split(id: String, direction: String, ratio: Double, first: Nd7dLayoutNode, second: Nd7dLayoutNode)

    enum CodingKeys: String, CodingKey {
        case kind
        case block
        case id
        case direction
        case ratio
        case first
        case second
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "leaf":
            let block = try c.decode(String.self, forKey: .block)
            self = .leaf(block: block)
        case "split":
            let id = try c.decode(String.self, forKey: .id)
            let direction = try c.decode(String.self, forKey: .direction)
            let ratio = try c.decode(Double.self, forKey: .ratio)
            let first = try c.decode(Nd7dLayoutNode.self, forKey: .first)
            let second = try c.decode(Nd7dLayoutNode.self, forKey: .second)
            self = .split(id: id, direction: direction, ratio: ratio, first: first, second: second)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown layout node kind \(kind)"
            )
        }
    }

    public func toSplitNode() -> SplitNode {
        switch self {
        case let .leaf(block):
            return .leaf(BlockID(rawValue: block))
        case let .split(id, direction, ratio, first, second):
            let axis: SplitAxis = direction == "vertical" ? .vertical : .horizontal
            let safeRatio = ratio.isFinite
                ? min(max(ratio, SplitNode.ratioRange.lowerBound), SplitNode.ratioRange.upperBound)
                : 0.5
            return .split(
                id: SplitID(rawValue: id),
                axis: axis,
                ratio: safeRatio,
                first: first.toSplitNode(),
                second: second.toSplitNode()
            )
        }
    }
}

public struct Nd7dBlockView: Decodable, Equatable, Sendable {
    public let id: String
    public let label: String?
    public let cwd: String
    public let argv: [String]
    public let pid: UInt32?
    public let alive: Bool
    public let exitCode: Int32?
    public let sandboxed: Bool
    public let cols: UInt16
    public let rows: UInt16
    public let title: String?
    public let creator: String?
    public let attentionState: AgentAttentionState?
    public let agentName: String?
    public let completionSeq: UInt64?
    public let foregroundProcess: BlockProcessInfo?
    public let processAncestors: [BlockProcessInfo]?

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case cwd
        case argv
        case pid
        case alive
        case exitCode = "exit_code"
        case sandboxed
        case cols
        case rows
        case title
        case creator
        case attentionState = "attention_state"
        case agentName = "agent_name"
        case completionSeq = "completion_seq"
        case foregroundProcess = "foreground_process"
        case processAncestors = "process_ancestors"
    }

    public func toBlock(existing: Block? = nil) -> Block {
        let blockID = BlockID(rawValue: id)
        let workingDir = foregroundProcess?.cwd.flatMap { $0.isEmpty ? nil : $0 }
            ?? (existing?.workingDirectory.isEmpty == false && existing?.workingDirectory != cwd
                ? existing!.workingDirectory
                : cwd)

        let classified = BlockProcessInfo.classify(
            foreground: foregroundProcess,
            ancestors: processAncestors ?? [],
            agentName: agentName,
            fallbackArgv: argv,
            cwd: workingDir
        )

        let resolvedLabel: String
        if let label, !label.isEmpty {
            resolvedLabel = label
        } else if let title, !title.isEmpty {
            resolvedLabel = title
        } else if !classified.displayName.isEmpty {
            resolvedLabel = classified.displayName
        } else if let existingLabel = existing?.label, !existingLabel.isEmpty {
            resolvedLabel = existingLabel
        } else if let exe = argv.first, !exe.isEmpty {
            resolvedLabel = URL(fileURLWithPath: exe).lastPathComponent
        } else {
            resolvedLabel = "Shell"
        }

        let attention = attentionState ?? .unknown
        let activity: ActivityState
        if !alive {
            activity = .exited(code: exitCode ?? 0)
        } else if attention == .working {
            activity = .busy
        } else if attention == .idle || attention == .done || attention == .blocked {
            activity = .idle
        } else if classified.isAtShellPrompt {
            // An idle interactive shell prompt never shows a loading indicator.
            activity = .idle
        } else if let existing, case .busy = existing.activity {
            activity = .busy
        } else {
            activity = .idle
        }

        let liveProcessSandboxed = (foregroundProcess?.sandboxed ?? false)
            || (processAncestors ?? []).contains(where: \.sandboxed)
        let rootIsShell = argv.isEmpty
            ? (existing?.isRootShell ?? classified.kind.isShell)
            : BlockProcessInfo.isInteractiveShellArgv(argv)

        return Block(
            id: blockID,
            label: resolvedLabel,
            workingDirectory: workingDir,
            program: classified.kind,
            activity: activity,
            attentionState: attention,
            foregroundName: classified.displayName,
            isAtShellPrompt: classified.isAtShellPrompt,
            isRootShell: rootIsShell,
            completionSeq: completionSeq ?? 0,
            sandbox: SandboxState(
                sandboxed: sandboxed,
                projectRoot: cwd,
                processSandboxed: liveProcessSandboxed
            ),
            creator: creator.map(BlockID.init(rawValue:))
        )
    }
}

public struct Nd7dWindowView: Decodable, Equatable, Sendable {
    public let id: String
    public let label: String?
    public let index: Int
    public let layout: Nd7dLayoutNode
    public let focusedBlock: String
    public let zoomedBlock: String?
    public let blocks: [Nd7dBlockView]

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case index
        case layout
        case focusedBlock = "focused_block"
        case zoomedBlock = "zoomed_block"
        case blocks
    }

    public func toWindow(existing: Window? = nil) -> Window {
        let windowID = WindowID(rawValue: id)
        let blockMap: [BlockID: Block] = blocks.reduce(into: [:]) { map, view in
            let bid = BlockID(rawValue: view.id)
            map[bid] = view.toBlock(existing: existing?.blocks[bid])
        }
        let focusedBlockID = BlockID(rawValue: focusedBlock)
        let resolvedLabel: String
        if let label, !label.isEmpty {
            resolvedLabel = label
        } else if let fgName = blockMap[focusedBlockID]?.foregroundName, !fgName.isEmpty {
            resolvedLabel = fgName
        } else if let existingLabel = existing?.label, !existingLabel.isEmpty {
            resolvedLabel = existingLabel
        } else {
            resolvedLabel = "Shell"
        }
        return Window(
            id: windowID,
            label: resolvedLabel,
            layout: layout.toSplitNode(),
            blocks: blockMap,
            focusedBlock: focusedBlockID,
            zoomedBlock: zoomedBlock.map(BlockID.init(rawValue:))
        )
    }
}

public struct Nd7dSessionView: Decodable, Equatable, Sendable {
    public let id: String
    public let label: String?
    public let revision: UInt64
    public let activeWindow: String
    public let windows: [Nd7dWindowView]

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case revision
        case activeWindow = "active_window"
        case windows
    }

    public func toSession(existing: Session? = nil, fallbackIndex: Int = 1) -> Session {
        let existingWindows: [WindowID: Window] = (existing?.windows ?? []).reduce(into: [:]) {
            $0[$1.id] = $1
        }
        let mappedWindows = windows
            .sorted { $0.index < $1.index }
            .map { $0.toWindow(existing: existingWindows[WindowID(rawValue: $0.id)]) }
        let resolvedLabel: String
        if let label, !label.isEmpty {
            resolvedLabel = label
        } else if let existingLabel = existing?.label, !existingLabel.isEmpty {
            resolvedLabel = existingLabel
        } else {
            resolvedLabel = "Session \(fallbackIndex)"
        }
        return Session(
            id: SessionID(rawValue: id),
            label: resolvedLabel,
            windows: mappedWindows
        )
    }
}

public struct Nd7dSessionCreateResult: Decodable, Equatable, Sendable {
    public let session: Nd7dSessionView
    public let windowId: String
    public let blockId: String

    enum CodingKeys: String, CodingKey {
        case session
        case windowId = "window_id"
        case blockId = "block_id"
    }
}

public struct Nd7dSessionNewWindowResult: Decodable, Equatable, Sendable {
    public let session: Nd7dSessionView
    public let windowId: String
    public let blockId: String

    enum CodingKeys: String, CodingKey {
        case session
        case windowId = "window_id"
        case blockId = "block_id"
    }
}

public struct Nd7dSessionNewSplitResult: Decodable, Equatable, Sendable {
    public let session: Nd7dSessionView
    public let windowId: String
    public let splitId: String
    public let blockId: String

    enum CodingKeys: String, CodingKey {
        case session
        case windowId = "window_id"
        case splitId = "split_id"
        case blockId = "block_id"
    }
}

public struct Nd7dBlockCloseResult: Decodable, Equatable, Sendable {
    public let session: Nd7dSessionView?
    public let sessionDestroyed: Bool

    enum CodingKeys: String, CodingKey {
        case session
        case sessionDestroyed = "session_destroyed"
    }
}

public struct Nd7dSessionCloseWindowResult: Decodable, Equatable, Sendable {
    public let session: Nd7dSessionView?
    public let sessionDestroyed: Bool

    enum CodingKeys: String, CodingKey {
        case session
        case sessionDestroyed = "session_destroyed"
    }
}

public struct Nd7dWindowMoveResult: Decodable, Equatable, Sendable {
    public let targetSession: Nd7dSessionView
    public let sourceSession: Nd7dSessionView?
    public let sourceSessionDestroyed: Bool

    enum CodingKeys: String, CodingKey {
        case targetSession = "target_session"
        case sourceSession = "source_session"
        case sourceSessionDestroyed = "source_session_destroyed"
    }
}

public struct Nd7dSessionDestroyResult: Decodable, Equatable, Sendable {
    public let destroyed: Bool
}

public struct Nd7dSessionAttachResult: Decodable, Equatable, Sendable {
    public let subscribed: Bool
    public let currentSeq: UInt64

    enum CodingKeys: String, CodingKey {
        case subscribed
        case currentSeq = "current_seq"
    }
}

public struct Nd7dDataAttachResult: Decodable, Equatable, Sendable {
    public let block: String
    public let cols: UInt16
    public let rows: UInt16
}

// MARK: - F6 Interactive Permission Request Wire Types

public enum Nd7dPermissionKind: Decodable, Equatable, Sendable {
    case writeAccess(path: String)
    case blockAccess(targetBlock: String, capabilities: [String])
    case openURL(url: String)
    case unknown

    private enum CodingKeys: String, CodingKey {
        case type
        case path
        case targetBlock = "target_block"
        case capabilities
        case url
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "write_access":
            self = .writeAccess(path: try c.decode(String.self, forKey: .path))
        case "block_access":
            self = .blockAccess(
                targetBlock: try c.decode(String.self, forKey: .targetBlock),
                capabilities: (try? c.decode([String].self, forKey: .capabilities)) ?? []
            )
        case "open_url":
            self = .openURL(url: try c.decode(String.self, forKey: .url))
        default:
            self = .unknown
        }
    }

    public func toModel(canonicalTarget: String) -> PermissionKind {
        switch self {
        case let .writeAccess(path):
            return .writeAccess(path: canonicalTarget.isEmpty ? path : canonicalTarget)
        case let .blockAccess(targetBlock, capabilities):
            let caps = Set(capabilities.compactMap(BlockCapability.init(rawValue:)))
            return .blockAccess(target: BlockID(rawValue: targetBlock), capabilities: caps)
        case let .openURL(url):
            let parsed = URL(string: canonicalTarget) ?? URL(string: url) ?? URL(string: "https://invalid.local")!
            return .openURL(parsed)
        case .unknown:
            return .writeAccess(path: canonicalTarget)
        }
    }
}

public enum Nd7dPermissionScope: Codable, Equatable, Sendable {
    case once
    case ttl(ttlSeconds: UInt64)
    case session
    case unknown

    private enum CodingKeys: String, CodingKey {
        case type
        case ttlSeconds = "ttl_seconds"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "once":
            self = .once
        case "ttl":
            self = .ttl(ttlSeconds: (try? c.decode(UInt64.self, forKey: .ttlSeconds)) ?? 900)
        case "session":
            self = .session
        default:
            self = .unknown
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .once, .unknown:
            try c.encode("once", forKey: .type)
        case let .ttl(ttlSeconds):
            try c.encode("ttl", forKey: .type)
            try c.encode(ttlSeconds, forKey: .ttlSeconds)
        case .session:
            try c.encode("session", forKey: .type)
        }
    }

    public init(from model: PermissionScope) {
        switch model {
        case .once: self = .once
        case let .ttl(seconds): self = .ttl(ttlSeconds: UInt64(max(1, seconds.rounded())))
        case .session: self = .session
        }
    }

    public func toModel() -> PermissionScope {
        switch self {
        case .once, .unknown: .once
        case let .ttl(ttlSeconds): .ttl(TimeInterval(ttlSeconds))
        case .session: .session
        }
    }
}

public struct Nd7dPermissionRequestView: Decodable, Equatable, Sendable {
    public let requestId: String
    public let blockId: String
    public let sessionId: String
    public let sessionLabel: String?
    public let kind: Nd7dPermissionKind
    public let canonicalTarget: String
    public let requestedScope: Nd7dPermissionScope
    public let reason: String
    public let createdAtMs: UInt64
    public let deadlineMs: UInt64
    public let status: String
    public let grantedScope: Nd7dPermissionScope?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case blockId = "block_id"
        case sessionId = "session_id"
        case sessionLabel = "session_label"
        case kind
        case canonicalTarget = "canonical_target"
        case requestedScope = "requested_scope"
        case reason
        case createdAtMs = "created_at_ms"
        case deadlineMs = "deadline_ms"
        case status
        case grantedScope = "granted_scope"
    }

    public func toPermissionRequest() -> PermissionRequest {
        let resolvedStatus: PermissionStatus
        switch status {
        case "pending":
            resolvedStatus = .pending
        case "approved":
            resolvedStatus = .approved(scope: (grantedScope ?? requestedScope).toModel())
        case "denied":
            resolvedStatus = .denied
        case "cancelled":
            resolvedStatus = .cancelled
        case "timeout":
            resolvedStatus = .timedOut
        default:
            resolvedStatus = .pending
        }
        return PermissionRequest(
            id: RequestID(rawValue: requestId),
            blockID: BlockID(rawValue: blockId),
            sessionID: SessionID(rawValue: sessionId),
            kind: kind.toModel(canonicalTarget: canonicalTarget),
            canonicalTarget: canonicalTarget,
            requestedScope: requestedScope.toModel(),
            reason: reason,
            createdAt: Date(timeIntervalSince1970: Double(createdAtMs) / 1000.0),
            deadline: Date(timeIntervalSince1970: Double(deadlineMs) / 1000.0),
            status: resolvedStatus
        )
    }
}

public struct Nd7dPermissionListResult: Decodable, Equatable, Sendable {
    public let requests: [Nd7dPermissionRequestView]
}

// MARK: - Remote Host Wire DTOs (Aim Roam)

public struct Nd7dHostStatusView: Decodable, Equatable, Sendable {
    public let name: String
    public let sshTarget: String
    public let state: RemoteHostConnectionState
    public let transport: RemoteHostTransportKind
    public let rttMs: Int?
    public let lastSeenMs: UInt64?
    public let reconnectCount: UInt64?
    public let sessionCount: Int?
    public let blockCount: Int?
    public let attention: RemoteHostAttentionCounts?
    public let serverVersion: String?
    public let os: String?
    public let arch: String?
    public let sandboxBackend: String?
    public let lingerEnabled: Bool?
    public let lastError: String?
    public let autoconnect: Bool?
    public let adHoc: Bool?
    public let tags: [String]?
    public let quicPort: UInt16?
    public let quicHost: String?

    enum CodingKeys: String, CodingKey {
        case name
        case sshTarget = "ssh_target"
        case state
        case transport
        case rttMs = "rtt_ms"
        case lastSeenMs = "last_seen_ms"
        case reconnectCount = "reconnect_count"
        case sessionCount = "session_count"
        case blockCount = "block_count"
        case attention
        case serverVersion = "server_version"
        case os
        case arch
        case sandboxBackend = "sandbox_backend"
        case lingerEnabled = "linger_enabled"
        case lastError = "last_error"
        case autoconnect
        case adHoc = "ad_hoc"
        case tags
        case quicPort = "quic_port"
        case quicHost = "quic_host"
    }

    public func toModel() -> RemoteHostInfo {
        RemoteHostInfo(
            name: name,
            sshTarget: sshTarget,
            state: state,
            transport: transport,
            rttMs: rttMs,
            lastSeenMs: lastSeenMs,
            reconnectCount: reconnectCount ?? 0,
            sessionCount: sessionCount ?? 0,
            blockCount: blockCount ?? 0,
            attention: attention ?? RemoteHostAttentionCounts(),
            serverVersion: serverVersion,
            os: os,
            arch: arch,
            sandboxBackend: sandboxBackend,
            lingerEnabled: lingerEnabled,
            lastError: lastError,
            autoconnect: autoconnect ?? false,
            adHoc: adHoc ?? false,
            tags: tags ?? [],
            quicPort: quicPort,
            quicHost: quicHost
        )
    }
}

public struct Nd7dHostListResult: Decodable, Equatable, Sendable {
    public let hosts: [Nd7dHostStatusView]
}

public struct Nd7dHostRemoveResult: Decodable, Equatable, Sendable {
    public let removed: Bool
    public let name: String
}

/// Wire parameters for `host.upgrade` RPC (`HostUpgradeParams` in `nd7-proto`).
public struct Nd7dHostUpgradeParams: Encodable, Equatable, Sendable {
    public let host: String
    public let version: String?
    public let archivePath: String?
    public let noRestart: Bool

    enum CodingKeys: String, CodingKey {
        case host
        case version
        case archivePath = "archive_path"
        case noRestart = "no_restart"
    }

    public init(
        host: String,
        version: String? = nil,
        archivePath: String? = nil,
        noRestart: Bool = false
    ) {
        self.host = host
        let trimmedVersion = version?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.version = (trimmedVersion?.isEmpty == false) ? trimmedVersion : nil
        let trimmedArchive = archivePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.archivePath = (trimmedArchive?.isEmpty == false) ? trimmedArchive : nil
        self.noRestart = noRestart
    }
}

/// Wire result of `host.upgrade` RPC (`HostUpgradeResult` in `nd7-proto`).
public struct Nd7dHostUpgradeResult: Decodable, Equatable, Sendable {
    public let host: String
    public let sshTarget: String
    public let os: String
    public let arch: String
    public let previousVersion: String?
    public let installedVersion: String
    public let installPath: String
    public let restarted: Bool
    public let reconnected: Bool
    public let lingerEnabled: Bool?
    public let status: Nd7dHostStatusView?

    enum CodingKeys: String, CodingKey {
        case host
        case sshTarget = "ssh_target"
        case os
        case arch
        case previousVersion = "previous_version"
        case installedVersion = "installed_version"
        case installPath = "install_path"
        case restarted
        case reconnected
        case lingerEnabled = "linger_enabled"
        case status
    }

    public func toModel() -> RemoteHostUpgradeResult {
        RemoteHostUpgradeResult(
            host: host,
            sshTarget: sshTarget,
            os: os,
            arch: arch,
            previousVersion: previousVersion,
            installedVersion: installedVersion,
            installPath: installPath,
            restarted: restarted,
            reconnected: reconnected,
            lingerEnabled: lingerEnabled,
            status: status?.toModel()
        )
    }
}

/// Wire parameters for `host.add` RPC (`HostAddParams` in `nd7-proto`).
public struct Nd7dHostAddParams: Encodable, Equatable, Sendable {
    public let name: String
    public let sshTarget: String
    public let autoconnect: Bool
    public let quicHost: String?
    public let quicPort: UInt16?
    public let tags: [String]

    enum CodingKeys: String, CodingKey {
        case name
        case sshTarget = "ssh_target"
        case autoconnect
        case quicHost = "quic_host"
        case quicPort = "quic_port"
        case tags
    }

    public init(
        name: String,
        sshTarget: String,
        autoconnect: Bool = false,
        quicHost: String? = nil,
        quicPort: UInt16? = nil,
        tags: [String] = []
    ) {
        self.name = name
        self.sshTarget = sshTarget
        self.autoconnect = autoconnect
        let trimmedQuicHost = quicHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.quicHost = (trimmedQuicHost?.isEmpty == false) ? trimmedQuicHost : nil
        self.quicPort = quicPort
        var seen: Set<String> = []
        self.tags = tags.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(sshTarget, forKey: .sshTarget)
        try container.encode(autoconnect, forKey: .autoconnect)
        if let quicHost {
            try container.encode(quicHost, forKey: .quicHost)
        }
        if let quicPort {
            try container.encode(quicPort, forKey: .quicPort)
        }
        if !tags.isEmpty {
            try container.encode(tags, forKey: .tags)
        }
    }
}

// MARK: - Streaming File Upload & Paste Input Wire DTOs

public struct Nd7dFileUploadParams: Encodable, Equatable, Sendable {
    public let filename: String
    public let size: UInt64
    public let sha256: String
    public let block: String?

    public init(filename: String, size: UInt64, sha256: String, block: String? = nil) {
        self.filename = filename
        self.size = size
        self.sha256 = sha256
        self.block = block
    }
}

public struct Nd7dFileUploadReadyResult: Decodable, Equatable, Sendable {
    public let uploadId: String
    public let maxChunkBytes: Int
    public let acceptsZstd: Bool

    enum CodingKeys: String, CodingKey {
        case uploadId = "upload_id"
        case maxChunkBytes = "max_chunk_bytes"
        case acceptsZstd = "accepts_zstd"
    }
}

public struct Nd7dFileUploadCompleteResult: Decodable, Equatable, Sendable {
    public let path: String
    public let bytes: UInt64
    public let sha256: String
}

public struct Nd7dPasteInputPart: Encodable, Equatable, Sendable {
    public let type = "paste"
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

public struct Nd7dBlockInputPasteParams: Encodable, Equatable, Sendable {
    public let block: String
    public let parts: [Nd7dPasteInputPart]

    public init(block: String, text: String) {
        self.block = block
        self.parts = [Nd7dPasteInputPart(text: text)]
    }
}

public struct Nd7dBlockInputResult: Decodable, Equatable, Sendable {
    public let bytesWritten: Int

    enum CodingKeys: String, CodingKey {
        case bytesWritten = "bytes_written"
    }
}
