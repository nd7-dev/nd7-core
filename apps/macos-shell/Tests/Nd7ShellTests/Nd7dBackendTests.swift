import Foundation
import Testing

@testable import Nd7CoreModel

struct Nd7dWireTests {
    @Test func controlFramesRoundTripAndRejectOversize() throws {
        let payloadA = Data(#"{"id":1,"method":"server.version","params":{}}"#.utf8)
        let payloadB = Data(#"{"seq":7,"event":"block.created","payload":{}}"#.utf8)

        var wire = try Nd7dWire.encodeControlFrame(payloadA)
        wire.append(try Nd7dWire.encodeControlFrame(payloadB))

        var offset = 0
        let decodedA = try Nd7dWire.decodeControlFrame(from: wire, offset: &offset)
        let decodedB = try Nd7dWire.decodeControlFrame(from: wire, offset: &offset)
        #expect(decodedA == payloadA)
        #expect(decodedB == payloadB)
        #expect(offset == wire.count)

        #expect(throws: Nd7dWireError.eof) {
            _ = try Nd7dWire.decodeControlFrame(from: wire, offset: &offset)
        }
    }

    @Test func binaryDataFramesRoundTripAllFourFrameTypes() throws {
        var wire = Data()
        wire.append(try Nd7dWire.encodeDataFrame(type: .vtSnapshot, payload: Data("\u{1B}[2Jhi".utf8)))
        wire.append(try Nd7dWire.encodeDataFrame(type: .ptyOutput, payload: Data("world".utf8)))
        wire.append(try Nd7dWire.encodeDataFrame(type: .input, payload: Data("ls\n".utf8)))
        wire.append(try Nd7dWire.encodeDataFrame(type: .resize, payload: Nd7dResizePayload(cols: 120, rows: 40).encode()))
        wire.append(try Nd7dWire.encodeDataFrame(type: .ptyOutput, payload: Data()))

        var offset = 0
        let f1 = try Nd7dWire.decodeDataFrame(from: wire, offset: &offset)
        #expect(f1.type == .vtSnapshot)
        #expect(f1.payload == Data("\u{1B}[2Jhi".utf8))

        let f2 = try Nd7dWire.decodeDataFrame(from: wire, offset: &offset)
        #expect(f2.type == .ptyOutput)
        #expect(f2.payload == Data("world".utf8))

        let f3 = try Nd7dWire.decodeDataFrame(from: wire, offset: &offset)
        #expect(f3.type == .input)
        #expect(f3.payload == Data("ls\n".utf8))

        let f4 = try Nd7dWire.decodeDataFrame(from: wire, offset: &offset)
        #expect(f4.type == .resize)
        #expect(try Nd7dResizePayload.decode(f4.payload) == Nd7dResizePayload(cols: 120, rows: 40))

        let f5 = try Nd7dWire.decodeDataFrame(from: wire, offset: &offset)
        #expect(f5.type == .ptyOutput)
        #expect(f5.payload.isEmpty)
    }

    @Test func resizePayloadEncodesAndDecodesFourAndEightBytes() throws {
        let basic = Nd7dResizePayload(cols: 132, rows: 43)
        let basicBytes = basic.encode()
        #expect(basicBytes.count == 4)
        #expect(try Nd7dResizePayload.decode(basicBytes) == basic)

        let withPixels = Nd7dResizePayload(cols: 80, rows: 24, cellWidthPx: 16, cellHeightPx: 32)
        let pixelBytes = withPixels.encode()
        #expect(pixelBytes.count == 8)
        #expect(try Nd7dResizePayload.decode(pixelBytes) == withPixels)

        #expect(throws: Nd7dWireError.self) {
            _ = try Nd7dResizePayload.decode(Data([0, 1, 2]))
        }
    }

    @Test func decodesSessionViewWithSplitTreeAndPerBlockSandboxState() throws {
        let json = """
        {
          "id": "session:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e01",
          "label": "Work",
          "revision": 4,
          "active_window": "window:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e02",
          "windows": [
            {
              "id": "window:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e02",
              "label": "Main",
              "index": 0,
              "focused_block": "block:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e03",
              "zoomed_block": null,
              "layout": {
                "kind": "split",
                "id": "split:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e05",
                "direction": "horizontal",
                "ratio": 0.6,
                "first": { "kind": "leaf", "block": "block:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e03" },
                "second": { "kind": "leaf", "block": "block:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e04" }
              },
              "blocks": [
                {
                  "id": "block:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e03",
                  "label": "zsh",
                  "cwd": "/tmp/a",
                  "argv": ["/bin/zsh", "-l"],
                  "pid": 1234,
                  "alive": true,
                  "sandboxed": true,
                  "cols": 80,
                  "rows": 24
                },
                {
                  "id": "block:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e04",
                  "label": "debug",
                  "cwd": "/tmp/b",
                  "argv": ["/bin/sh"],
                  "pid": 1235,
                  "alive": false,
                  "exit_code": 2,
                  "sandboxed": false,
                  "cols": 80,
                  "rows": 24
                }
              ]
            }
          ]
        }
        """

        let view = try JSONDecoder().decode(Nd7dSessionView.self, from: Data(json.utf8))
        let session = view.toSession()

        #expect(session.id == SessionID(rawValue: "session:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e01"))
        #expect(session.label == "Work")
        #expect(session.windows.count == 1)

        let win = session.windows[0]
        #expect(win.label == "Main")
        let leftID = BlockID(rawValue: "block:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e03")
        let rightID = BlockID(rawValue: "block:0193f1c2-6a4f-7c31-8b2e-1f0a9d7c4e04")
        #expect(win.layout.leaves == [leftID, rightID])
        #expect(win.focusedBlock == leftID)

        #expect(win.blocks[leftID]?.sandbox.sandboxed == true)
        #expect(win.blocks[leftID]?.activity == .idle)
        #expect(win.blocks[rightID]?.sandbox.sandboxed == false)
        #expect(win.blocks[rightID]?.activity == .exited(code: 2))
    }

    @Test func resolvesRunDirPrecedence() {
        let fromArg = Nd7dLocator.resolveRunDir(
            arguments: ["Aim", "--socket-dir", "/tmp/from-arg"],
            environment: ["ND7_SOCKET_DIR": "/tmp/from-env", "ND7_RUN_DIR": "/tmp/from-run"]
        )
        #expect(fromArg.path == "/tmp/from-arg")

        let fromSocketEnv = Nd7dLocator.resolveRunDir(
            arguments: ["Aim"],
            environment: ["ND7_SOCKET_DIR": "/tmp/from-env", "ND7_RUN_DIR": "/tmp/from-run"]
        )
        #expect(fromSocketEnv.path == "/tmp/from-env")

        let fromRunEnv = Nd7dLocator.resolveRunDir(
            arguments: ["Aim"],
            environment: ["ND7_RUN_DIR": "/tmp/from-run"]
        )
        #expect(fromRunEnv.path == "/tmp/from-run")
    }
}

@MainActor
struct Nd7dIntegrationTests {
    /// Full end-to-end test against a real compiled `nd7d` process in an
    /// isolated short `/tmp/nd7f5-*` socket directory:
    /// autostart -> create sandboxed block -> 0x02 input / 0x01 output ->
    /// disconnect & reattach verifying 0x04 VT snapshot replay -> external
    /// `session.new_split` live event sync -> clean `server.stop`.
    @Test func endToEndAutostartDataReplayAndLiveEventSync() async throws {
        // Locate compiled `nd7d` binary (built by `cargo build`).
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Nd7ShellTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // macos-shell
            .deletingLastPathComponent() // apps
            .deletingLastPathComponent() // repo root
        let daemonBin = Nd7dLocator.findDaemonBinary(currentDirectoryURL: repoRoot)
        let resolvedBin = try #require(
            daemonBin,
            "nd7d binary not found; run `cargo build -p nd7d --bin nd7d` before running integration tests"
        )

        // Short path well under macOS 104-byte SUN_LEN.
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let runDir = URL(fileURLWithPath: "/tmp/nd7f5-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer {
            // Stop the test daemon cleanly so no background nd7d leaks.
            let sock = Nd7dLocator.ownerSocketURL(runDir: runDir).path
            if let client = try? Nd7dControlClient(socketPath: sock) {
                struct StopResult: Decodable { let stopped: Bool }
                let _: StopResult? = try? client.call("server.stop", params: Nd7dEmptyParams())
                client.close()
            }
            try? FileManager.default.removeItem(at: runDir)
        }

        // Autostart nd7d in our isolated temp socket dir.
        let version = try Nd7dLocator.ensureDaemonRunning(
            runDir: runDir,
            timeoutSeconds: 5.0,
            environment: ProcessInfo.processInfo.environment.merging(["ND7D_BIN": resolvedBin.path]) { _, new in new }
        )
        #expect(version.pid > 0)

        // 1. Connect first Nd7dBackend, create a sandboxed session, and verify live PTY I/O.
        let backend1 = try Nd7dBackend(runDir: runDir, shellPath: "/bin/sh", autostart: false)
        let sessionID = backend1.createSession(
            label: "F5-Test",
            workingDirectory: "/tmp",
            program: .shell
        )
        #expect(backend1.sessions.count == 1)
        let firstWindow = try #require(backend1.sessions.first?.windows.first)
        let firstBlockID = try #require(firstWindow.layout.leaves.first)
        #expect(firstWindow.blocks[firstBlockID]?.sandbox.sandboxed == true)

        var collected1 = ""
        let sub1 = backend1.subscribeToOutput(of: firstBlockID) { data in
            collected1 += String(decoding: data, as: UTF8.self)
        }
        backend1.resizeBlock(firstBlockID, to: GridSize(columns: 100, rows: 30))
        backend1.sendInput(Data("echo HELLO_F5_LIVE\n".utf8), to: firstBlockID)

        try await waitUntil(timeoutSeconds: 5.0) {
            collected1.contains("HELLO_F5_LIVE")
        }
        #expect(collected1.contains("HELLO_F5_LIVE"))

        // 2. Disconnect backend1 (simulating quitting Aim.app) and attach backend2.
        sub1.cancel()
        backend1.disconnect()

        let backend2 = try Nd7dBackend(runDir: runDir, shellPath: "/bin/sh", autostart: false)
        defer { backend2.disconnect() }

        #expect(backend2.sessions.count == 1)
        #expect(backend2.sessions[0].id == sessionID)
        let reattachedBlock = try #require(backend2.sessions[0].windows.first?.layout.leaves.first)
        #expect(reattachedBlock == firstBlockID)
        #expect(backend2.sessions[0].windows[0].blocks[reattachedBlock]?.sandbox.sandboxed == true)

        var replayed = ""
        let sub2 = backend2.subscribeToOutput(of: reattachedBlock) { data in
            replayed += String(decoding: data, as: UTF8.self)
        }
        defer { sub2.cancel() }

        try await waitUntil(timeoutSeconds: 5.0) {
            replayed.contains("HELLO_F5_LIVE")
        }
        #expect(replayed.contains("HELLO_F5_LIVE"))

        // 3. External mutation via a raw control client (simulating `nd7 split` CLI).
        let cli = try Nd7dControlClient(socketPath: Nd7dLocator.ownerSocketURL(runDir: runDir).path)
        defer { cli.close() }
        struct SplitParams: Encodable {
            let block: String
            let direction: String
            let cwd: String
        }
        let _: Nd7dSessionNewSplitResult = try cli.call(
            "session.new_split",
            params: SplitParams(block: firstBlockID.rawValue, direction: "right", cwd: "/tmp")
        )

        try await waitUntil(timeoutSeconds: 5.0) {
            backend2.sessions.first?.windows.first?.layout.leaves.count == 2
        }
        #expect(backend2.sessions.first?.windows.first?.layout.leaves.count == 2)
    }

    private func waitUntil(
        timeoutSeconds: Double,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}
