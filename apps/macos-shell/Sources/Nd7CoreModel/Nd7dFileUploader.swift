import CryptoKit
import Darwin
import Foundation

/// One local file or materialized clipboard image queued for remote upload.
public struct RemoteUploadItem: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// A local file on disk. When `deleteAfterUpload` is `true` (e.g., an
        /// ephemeral macOS screenshot snapshot copied during `performDragOperation`),
        /// the temporary local copy is removed once upload finishes or fails.
        case fileURL(URL, deleteAfterUpload: Bool)
        /// Raw bytes already materialized in memory (e.g. clipboard PNG data).
        case data(Data)
    }

    public let filename: String
    public let source: Source

    public init(filename: String, source: Source) {
        self.filename = filename
        self.source = source
    }
}

/// Progress snapshot reported during a single- or multi-file remote upload.
public struct RemoteUploadProgress: Equatable, Sendable {
    public let fileIndex: Int
    public let totalFiles: Int
    public let filename: String
    public let bytesSent: Int64
    public let totalBytes: Int64

    public var fraction: Double {
        guard totalBytes > 0 else { return 1.0 }
        return min(1.0, max(0.0, Double(bytesSent) / Double(totalBytes)))
    }

    public init(
        fileIndex: Int,
        totalFiles: Int,
        filename: String,
        bytesSent: Int64,
        totalBytes: Int64
    ) {
        self.fileIndex = fileIndex
        self.totalFiles = totalFiles
        self.filename = filename
        self.bytesSent = bytesSent
        self.totalBytes = totalBytes
    }
}

/// Domain errors for remote drag-and-drop / clipboard uploads.
public enum Nd7dFileUploadError: Error, LocalizedError, Equatable, Sendable {
    case isDirectory(String)
    case fileTooLarge(filename: String, size: UInt64, limit: UInt64)
    case remoteUnsupported(host: String)
    case unreadableFile(String)
    case noRemoteHost

    public var errorDescription: String? {
        switch self {
        case let .isDirectory(name):
            "Folders aren't supported yet (\(name)) — zip the folder or drop files"
        case let .fileTooLarge(filename, size, limit):
            "\(filename) is too large (\(Self.formatMB(size)) > \(Self.formatMB(limit)) limit)"
        case let .remoteUnsupported(host):
            "Update aimd on \(host) to enable remote file uploads"
        case let .unreadableFile(reason):
            "Could not read file: \(reason)"
        case .noRemoteHost:
            "Target pane is not on a remote host"
        }
    }

    private static func formatMB(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mb)
    }
}

/// Streaming blocking client for `aimd`'s `file.upload` binary upgrade protocol.
///
/// Mirrors `Nd7dDataStream`: opens an ephemeral Unix socket to `owner.sock`,
/// negotiates `file.upload` (with optional `host` routed via Aim Roam), streams
/// `0x09` binary chunks in O(1) memory with SHA-256 verification, sends `0x0B`
/// end-of-file, and decodes the verified remote staging path.
public enum Nd7dFileUploader {
    /// Default per-file upload cap (100 MiB), matching `nd7-proto`.
    public static let defaultMaxUploadBytes: UInt64 = 100 * 1024 * 1024
    /// Default chunk size (256 KiB), clamped by server's `max_chunk_bytes`.
    public static let defaultChunkBytes: Int = 256 * 1024

    private static let escapableScalars: Set<UnicodeScalar> = Set(
        " \t\n\r\"'\\$`!&*?()[]{};<>|#^".unicodeScalars
    )

    /// Shell-escapes a remote POSIX path so agents and shells parse paths with
    /// spaces, metacharacters, or control characters/newlines unambiguously.
    public static func shellEscapePOSIXPath(_ path: String) -> String {
        guard !path.isEmpty else { return "''" }
        if path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        var out = String()
        out.reserveCapacity(path.count + 8)
        for scalar in path.unicodeScalars {
            if escapableScalars.contains(scalar) {
                out.append("\\")
            }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    /// Streams one `RemoteUploadItem` to `socketPath` (and optionally remote `host`).
    /// Must be called off the main actor (blocking socket + file I/O).
    public static func upload(
        socketPath: String,
        host: String?,
        item: RemoteUploadItem,
        blockID: BlockID? = nil,
        maxUploadBytes: UInt64 = defaultMaxUploadBytes,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) throws -> Nd7dFileUploadCompleteResult {
        defer {
            if case let .fileURL(url, deleteAfterUpload) = item.source, deleteAfterUpload {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let totalSize: UInt64
        let sha256Hex: String
        let resolvedFileURL: URL?
        let rawBytes: Data?

        switch item.source {
        case let .fileURL(url, _):
            let resolved = url.resolvingSymlinksInPath()
            let values: URLResourceValues
            do {
                values = try resolved.resourceValues(forKeys: [
                    .isDirectoryKey, .isRegularFileKey, .fileSizeKey,
                ])
            } catch {
                throw Nd7dFileUploadError.unreadableFile(error.localizedDescription)
            }
            if values.isDirectory == true {
                throw Nd7dFileUploadError.isDirectory(item.filename)
            }
            guard values.isRegularFile == true else {
                throw Nd7dFileUploadError.unreadableFile("\(item.filename) is not a regular file")
            }
            let fileSize = UInt64(max(0, values.fileSize ?? 0))
            if fileSize > maxUploadBytes {
                throw Nd7dFileUploadError.fileTooLarge(
                    filename: item.filename,
                    size: fileSize,
                    limit: maxUploadBytes
                )
            }
            totalSize = fileSize
            sha256Hex = try computeFileSHA256Hex(url: resolved)
            resolvedFileURL = resolved
            rawBytes = nil

        case let .data(data):
            let byteCount = UInt64(data.count)
            if byteCount > maxUploadBytes {
                throw Nd7dFileUploadError.fileTooLarge(
                    filename: item.filename,
                    size: byteCount,
                    limit: maxUploadBytes
                )
            }
            totalSize = byteCount
            let digest = SHA256.hash(data: data)
            sha256Hex = digest.map { String(format: "%02x", $0) }.joined()
            resolvedFileURL = nil
            rawBytes = data
        }

        let fd = try Nd7dWire.connectUnixSocket(path: socketPath)
        defer {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let params = Nd7dFileUploadParams(
            filename: item.filename,
            size: totalSize,
            sha256: sha256Hex,
            block: blockID?.rawValue
        )
        let req = Nd7dRpcRequest(id: 1, method: "file.upload", params: params, host: host)
        try Nd7dWire.writeControlFrame(fd: fd, payload: try encoder.encode(req))

        let readyBytes = try Nd7dWire.readControlFrame(fd: fd)
        let readyResp = try decoder.decode(
            Nd7dRpcResponse<Nd7dFileUploadReadyResult>.self,
            from: readyBytes
        )
        if let err = readyResp.error {
            if err.code == "method_not_found", let host {
                throw Nd7dFileUploadError.remoteUnsupported(host: host)
            }
            throw Nd7dWireError.rpcError(code: err.code, message: err.message)
        }
        guard let ready = readyResp.result else {
            throw Nd7dWireError.invalidData("missing file.upload ready result")
        }

        let chunkSize = min(max(4096, ready.maxChunkBytes), defaultChunkBytes)
        let totalInt64 = Int64(totalSize)
        var sent: Int64 = 0
        onProgress?(0, totalInt64)

        if let resolvedFileURL {
            let handle: FileHandle
            do {
                handle = try FileHandle(forReadingFrom: resolvedFileURL)
            } catch {
                throw Nd7dFileUploadError.unreadableFile(error.localizedDescription)
            }
            defer { try? handle.close() }

            while true {
                let chunk: Data?
                do {
                    chunk = try handle.read(upToCount: chunkSize)
                } catch {
                    throw Nd7dFileUploadError.unreadableFile(error.localizedDescription)
                }
                guard let chunk, !chunk.isEmpty else { break }
                try Nd7dWire.writeDataFrame(fd: fd, type: .fileChunk, payload: chunk)
                sent += Int64(chunk.count)
                onProgress?(sent, totalInt64)
            }
        } else if let rawBytes {
            var offset = 0
            while offset < rawBytes.count {
                let end = min(offset + chunkSize, rawBytes.count)
                let slice = Data(rawBytes[offset..<end])
                try Nd7dWire.writeDataFrame(fd: fd, type: .fileChunk, payload: slice)
                offset = end
                sent = Int64(offset)
                onProgress?(sent, totalInt64)
            }
        }

        try Nd7dWire.writeDataFrame(fd: fd, type: .fileEnd, payload: Data())

        let finalBytes = try Nd7dWire.readControlFrame(fd: fd)
        let finalResp = try decoder.decode(
            Nd7dRpcResponse<Nd7dFileUploadCompleteResult>.self,
            from: finalBytes
        )
        if let err = finalResp.error {
            throw Nd7dWireError.rpcError(code: err.code, message: err.message)
        }
        guard let result = finalResp.result else {
            throw Nd7dWireError.invalidData("missing file.upload complete result")
        }
        return result
    }

    private static func computeFileSHA256Hex(url: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw Nd7dFileUploadError.unreadableFile(error.localizedDescription)
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 64 * 1024)
            } catch {
                throw Nd7dFileUploadError.unreadableFile(error.localizedDescription)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
