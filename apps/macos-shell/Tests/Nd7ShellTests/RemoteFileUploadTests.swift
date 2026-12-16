import AppKit
import CryptoKit
import Darwin
import Foundation
import os
import Testing

import Nd7CoreModel
import Nd7Shell
import Nd7TerminalSurface

@Suite("Remote Drag-and-Drop & File Upload")
struct RemoteFileUploadTests {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-upload-\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("resolvePastePayload separates plain text, file URLs, ephemeral drops, and clipboard PNGs")
    @MainActor
    func resolvePastePayloadClassifiesAndSnapshots() throws {
        let dir = try makeTempDir("payload")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // 1. Plain text -> .text
        pb.clearContents()
        pb.setString("hello remote agent", forType: .string)
        #expect(TerminalPasteResolver.resolvePastePayload(from: pb, imageDirectory: dir) == .text("hello remote agent"))

        // 2. Regular file URL -> .files (non-ephemeral)
        let regular = URL(fileURLWithPath: "/tmp/aim-regular-\(UUID().uuidString.prefix(6)).txt")
        try "abc".write(to: regular, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: regular) }

        pb.clearContents()
        pb.writeObjects([regular as NSURL])
        let regularPayload = TerminalPasteResolver.resolvePastePayload(from: pb, imageDirectory: dir)
        if case let .files(items) = regularPayload {
            #expect(items.count == 1)
            #expect(items[0].filename == regular.lastPathComponent)
            if case let .fileURL(url, isEphemeralCopy) = items[0].source {
                #expect(url.standardizedFileURL == regular.standardizedFileURL)
                #expect(!isEphemeralCopy)
            } else {
                Issue.record("expected .fileURL source")
            }
        } else {
            Issue.record("expected .files payload for regular file URL")
        }

        // 3. Raw clipboard PNG -> .files([.imageData(...)]) with .png filename
        let tinyPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        pb.clearContents()
        pb.setData(tinyPNG, forType: .png)
        let imgPayload = TerminalPasteResolver.resolvePastePayload(from: pb, imageDirectory: dir)
        if case let .files(items) = imgPayload {
            #expect(items.count == 1)
            #expect(items[0].filename.hasSuffix(".png"))
            #expect(items[0].source == .imageData(tinyPNG))
        } else {
            Issue.record("expected .files payload for clipboard PNG")
        }
    }

    @Test("canAcceptDrop and fileDropCount inspect pasteboard types lazily without materializing image buffers")
    @MainActor
    func dragHoverChecksImageTypesWithoutMaterializingData() {
        final class LazyPNGProvider: NSObject, NSPasteboardItemDataProvider {
            var didMaterialize = false
            func pasteboard(
                _ pasteboard: NSPasteboard?,
                item: NSPasteboardItem,
                provideDataForType type: NSPasteboard.PasteboardType
            ) {
                didMaterialize = true
                item.setData(Data([0x89, 0x50, 0x4E, 0x47]), forType: type)
            }
        }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let provider = LazyPNGProvider()
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.png])
        pb.clearContents()
        pb.writeObjects([item])

        #expect(TerminalPasteResolver.canAcceptDrop(from: pb))
        #expect(TerminalPasteResolver.fileDropCount(from: pb) == 1)
        #expect(!provider.didMaterialize)
    }

    @Test("formatStagedItems reuses staged file URLs and saves imageData into imageDirectory")
    @MainActor
    func formatStagedItemsReusesURLsAndWritesImageData() throws {
        let dir = try makeTempDir("staged-format")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = URL(fileURLWithPath: "/tmp/aim space file.txt")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let items: [StagedDropItem] = [
            StagedDropItem(filename: "aim space file.txt", source: .fileURL(fileURL, isEphemeralCopy: true)),
            StagedDropItem(filename: "clip.png", source: .imageData(pngBytes)),
        ]

        let formatted = try #require(
            TerminalPasteResolver.formatStagedItems(items, imageDirectory: dir)
        )
        #expect(formatted.hasPrefix("/tmp/aim\\ space\\ file.txt \(dir.path)/paste-"))
        #expect(formatted.hasSuffix(".png "))

        let created = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        #expect(created.count == 1)
        #expect(try Data(contentsOf: created[0]) == pngBytes)
    }

    @Test("Nd7dFileUploader rejects directories and oversized files before connecting")
    func uploaderValidatesDirectoryAndSizeCap() throws {
        let dir = try makeTempDir("validate")
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(throws: Nd7dFileUploadError.isDirectory("folder")) {
            _ = try Nd7dFileUploader.upload(
                socketPath: "/tmp/nonexistent.sock",
                host: "jupiter",
                item: RemoteUploadItem(filename: "folder", source: .fileURL(dir, deleteAfterUpload: false))
            )
        }

        let data = Data(repeating: 0xAB, count: 64)
        #expect(throws: Nd7dFileUploadError.fileTooLarge(filename: "big.bin", size: 64, limit: 32)) {
            _ = try Nd7dFileUploader.upload(
                socketPath: "/tmp/nonexistent.sock",
                host: "jupiter",
                item: RemoteUploadItem(filename: "big.bin", source: .data(data)),
                maxUploadBytes: 32
            )
        }
    }

    @Test("Nd7dFileUploader streams chunks over Unix socket, verifies SHA-256, and cleans up temp copy")
    func uploaderStreamsChunksAndVerifiesRoundTrip() throws {
        let shortDir = URL(fileURLWithPath: "/tmp/aim-up-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: shortDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: shortDir) }

        let sockPath = shortDir.appendingPathComponent("o.sock").path
        let serverFD = try bindMockUnixListener(path: sockPath)
        defer { Darwin.close(serverFD) }

        // Create a temporary snapshot file marked `deleteAfterUpload: true`.
        let payload = Data((0..<12000).map { UInt8($0 & 0xFF) })
        let tempFile = shortDir.appendingPathComponent("snap.png")
        try payload.write(to: tempFile)

        let expectedSHA = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()

        let serverDone = DispatchSemaphore(value: 0)
        final class CapturedServerData: @unchecked Sendable {
            var host: String?
            var received = Data()
            var error: Error?
        }
        let captured = CapturedServerData()

        DispatchQueue.global(qos: .userInitiated).async {
            defer { serverDone.signal() }
            let clientFD = Darwin.accept(serverFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { Darwin.close(clientFD) }

            do {
                let reqBytes = try Nd7dWire.readControlFrame(fd: clientFD)
                let reqObj = try JSONSerialization.jsonObject(with: reqBytes) as? [String: Any]
                captured.host = reqObj?["host"] as? String

                // Send ready ack with 4096-byte chunk size to exercise multi-chunk streaming.
                let ready = #"{"id":1,"result":{"upload_id":"u1","max_chunk_bytes":4096,"accepts_zstd":true}}"#
                try Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(ready.utf8))

                while true {
                    let (ft, chunk) = try Nd7dWire.readDataFrame(fd: clientFD)
                    if ft == .fileEnd { break }
                    if ft == .fileChunk {
                        captured.received.append(chunk)
                    }
                }

                let sha = SHA256.hash(data: captured.received).map { String(format: "%02x", $0) }.joined()
                let done = #"{"id":1,"result":{"path":"/tmp/aim-paste-501/123-u1-snap.png","bytes":\#(captured.received.count),"sha256":"\#(sha)"}}"#
                try Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(done.utf8))
            } catch {
                captured.error = error
            }
        }

        let progressCalls = OSAllocatedUnfairLock(initialState: 0)
        let result = try Nd7dFileUploader.upload(
            socketPath: sockPath,
            host: "jupiter",
            item: RemoteUploadItem(filename: "snap.png", source: .fileURL(tempFile, deleteAfterUpload: true)),
            onProgress: { _, _ in progressCalls.withLock { $0 += 1 } }
        )

        serverDone.wait()
        #expect(captured.error == nil)
        #expect(captured.host == "jupiter")
        #expect(captured.received == payload)
        #expect(result.path == "/tmp/aim-paste-501/123-u1-snap.png")
        #expect(result.sha256 == expectedSHA)
        #expect(progressCalls.withLock { $0 } >= 3)
        // Ephemeral local snapshot must have been deleted after upload.
        #expect(!FileManager.default.fileExists(atPath: tempFile.path))
    }

    @Test("Nd7dFileUploader maps remote method_not_found to remoteUnsupported error")
    func uploaderMapsMethodNotFoundToHelpfulError() throws {
        let shortDir = URL(fileURLWithPath: "/tmp/aim-up2-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: shortDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: shortDir) }

        let sockPath = shortDir.appendingPathComponent("o.sock").path
        let serverFD = try bindMockUnixListener(path: sockPath)
        defer { Darwin.close(serverFD) }

        DispatchQueue.global(qos: .userInitiated).async {
            let clientFD = Darwin.accept(serverFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { Darwin.close(clientFD) }
            _ = try? Nd7dWire.readControlFrame(fd: clientFD)
            let errResp = #"{"id":1,"error":{"code":"method_not_found","message":"unknown method"}}"#
            _ = try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(errResp.utf8))
        }

        #expect(throws: Nd7dFileUploadError.remoteUnsupported(host: "jupiter")) {
            _ = try Nd7dFileUploader.upload(
                socketPath: sockPath,
                host: "jupiter",
                item: RemoteUploadItem(filename: "test.txt", source: .data(Data("hi".utf8)))
            )
        }
    }

    @Test("shellEscapePOSIXPath quotes paths containing newlines or control characters safely")
    func shellEscapePOSIXPathHandlesNewlinesAndQuotes() {
        #expect(Nd7dFileUploader.shellEscapePOSIXPath("/tmp/hello world.txt") == "/tmp/hello\\ world.txt")
        #expect(Nd7dFileUploader.shellEscapePOSIXPath("/tmp/line1\nline2") == "'/tmp/line1\nline2'")
        #expect(Nd7dFileUploader.shellEscapePOSIXPath("/tmp/it's\nhere") == "'/tmp/it'\\''s\nhere'")
        #expect(Nd7dFileUploader.shellEscapePOSIXPath("") == "''")
    }

    private func bindMockUnixListener(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Nd7dWireError.ioError(errno, "socket") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            let utf8 = Array(path.utf8)
            for (i, b) in utf8.enumerated() where i < raw.count - 1 {
                raw[i] = b
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let e = errno
            Darwin.close(fd)
            throw Nd7dWireError.ioError(e, "bind")
        }
        guard Darwin.listen(fd, 4) == 0 else {
            let e = errno
            Darwin.close(fd)
            throw Nd7dWireError.ioError(e, "listen")
        }
        return fd
    }
}
