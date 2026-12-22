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

    @Test func frameDecodersHandleDataSlicesWithNonZeroStartIndex() throws {
        let controlPayload = Data(#"{"id":42,"result":{"ok":true}}"#.utf8)
        let prefixedControl = Data([0xAA, 0xBB, 0xCC]) + (try Nd7dWire.encodeControlFrame(controlPayload))
        let controlSlice = prefixedControl.dropFirst(3)
        #expect(controlSlice.startIndex == 3)
        var controlOffset = 0
        let decodedControl = try Nd7dWire.decodeControlFrame(from: controlSlice, offset: &controlOffset)
        #expect(decodedControl == controlPayload)
        #expect(controlOffset == controlSlice.count)

        let dataPayload = Data("hello slice".utf8)
        let prefixedData = Data([0x01, 0x02, 0x03, 0x04, 0x05]) + (try Nd7dWire.encodeDataFrame(type: .ptyOutput, payload: dataPayload))
        let dataSlice = prefixedData.dropFirst(5)
        #expect(dataSlice.startIndex == 5)
        var dataOffset = 0
        let decodedData = try Nd7dWire.decodeDataFrame(from: dataSlice, offset: &dataOffset)
        #expect(decodedData.type == .ptyOutput)
        #expect(decodedData.payload == dataPayload)
        #expect(dataOffset == dataSlice.count)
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

        let fromSocketEquals = Nd7dLocator.resolveRunDir(
            arguments: ["Aim", "--socket-dir=/tmp/from-socket-eq"],
            environment: ["ND7_SOCKET_DIR": "/tmp/from-env", "ND7_RUN_DIR": "/tmp/from-run"]
        )
        #expect(fromSocketEquals.path == "/tmp/from-socket-eq")

        let fromRunDirArg = Nd7dLocator.resolveRunDir(
            arguments: ["Aim", "--run-dir", "/tmp/from-rundir"],
            environment: ["ND7_SOCKET_DIR": "/tmp/from-env", "ND7_RUN_DIR": "/tmp/from-run"]
        )
        #expect(fromRunDirArg.path == "/tmp/from-rundir")

        let fromRunDirEquals = Nd7dLocator.resolveRunDir(
            arguments: ["Aim", "--run-dir=/tmp/from-rundir-eq"],
            environment: ["ND7_SOCKET_DIR": "/tmp/from-env", "ND7_RUN_DIR": "/tmp/from-run"]
        )
        #expect(fromRunDirEquals.path == "/tmp/from-rundir-eq")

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

    @Test func recognizesKnownGUILaunchFlagsIncludingEqualsForms() {
        for flag in [
            "--config",
            "--config=/tmp/aim.toml",
            "--socket-dir",
            "--socket-dir=/tmp/aim-run",
            "--run-dir",
            "--run-dir=/tmp/aim-run",
            "--local",
            "--seed-demo",
            "--bench-startup",
            "-psn_0_12345",
            "-AppleLanguages",
            "-NSConstraintBasedLayoutVisualizeMutuallyExclusiveConstraints",
            "-com.apple.CoreData.SQLDebug",
        ] {
            #expect(Nd7dLocator.isKnownGUIFlag(flag), "Expected GUI flag to be accepted: \(flag)")
        }

        for cliArg in ["ls", "status", "--help", "-h", "window", "pane"] {
            #expect(!Nd7dLocator.isKnownGUIFlag(cliArg), "Expected CLI arg to delegate: \(cliArg)")
        }
    }

    @Test func buildsLaunchdPlistsWithInteractiveAndAbandonProcessGroup() throws {
        let runDir = URL(fileURLWithPath: "/tmp/aim-test-run", isDirectory: true)
        let daemonURL = URL(fileURLWithPath: "/Applications/Aim.app/Contents/MacOS/aimd")
        let label = Nd7dLocator.launchdLabel(for: runDir)
        #expect(label.hasPrefix("dev.nd7.aimd."))
        #expect(label.count == "dev.nd7.aimd.".count + 16)
        // Trailing slash normalization yields the exact same deterministic label.
        #expect(label == Nd7dLocator.launchdLabel(for: URL(fileURLWithPath: "/tmp/aim-test-run/")))

        let plist = Nd7dLocator.makeDaemonLaunchdPlist(
            daemonURL: daemonURL,
            runDir: runDir,
            environment: ["PATH": "/usr/bin:/bin", "USER": "ahmed"]
        )
        #expect(plist["Label"] as? String == label)
        #expect(plist["ProcessType"] as? String == "Interactive")
        #expect(plist["AbandonProcessGroup"] as? Bool == true)
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["KeepAlive"] as? Bool == false)
        let args = try #require(plist["ProgramArguments"] as? [String])
        #expect(args == [daemonURL.path, "--run-dir", runDir.path])
        let env = try #require(plist["EnvironmentVariables"] as? [String: String])
        #expect(env["ND7_RUN_DIR"] == runDir.path)
        let hasResourcesBin = FileManager.default.fileExists(
            atPath: "/Applications/Aim.app/Contents/Resources/bin"
        )
        let expectedPrefix = hasResourcesBin
            ? "/Applications/Aim.app/Contents/Resources/bin:"
            : "/Applications/Aim.app/Contents/MacOS:"
        #expect(env["PATH"]?.hasPrefix(expectedPrefix) == true)

        // Menu bar label is clean for default runDir and hashed for isolated test runDirs.
        #expect(AimMenuBarLauncher.launchdLabel(for: Nd7dLocator.defaultRunDir()) == "dev.nd7.aim.menubar")
        #expect(AimMenuBarLauncher.launchdLabel(for: runDir).hasPrefix("dev.nd7.aim.menubar."))

        let helperURL = URL(fileURLWithPath: "/Applications/Aim.app/Contents/Helpers/Aim Menu Bar.app/Contents/MacOS/AimMenuBar")
        let appBundle = URL(fileURLWithPath: "/Applications/Aim.app")
        let mbPlist = AimMenuBarLauncher.makeLaunchdPlist(
            helperURL: helperURL,
            runDir: runDir,
            appBundleURL: appBundle
        )
        #expect(mbPlist["ProcessType"] as? String == "Interactive")
        #expect(mbPlist["KeepAlive"] as? Bool == false)
        let mbEnv = try #require(mbPlist["EnvironmentVariables"] as? [String: String])
        #expect(mbEnv["AIM_APP_BUNDLE_PATH"] == appBundle.path)
        #expect(mbEnv["ND7_RUN_DIR"] == runDir.path)

        let runningPrint = """
        gui/501/dev.nd7.aim.menubar = {
            active count = 1
            state = running
            pid = 4219
        }
        """
        let exitedPrint = """
        gui/501/dev.nd7.aim.menubar = {
            active count = 0
            state = not running
            last exit code = 0
        }
        """
        let pendingSpawnWithNestedPid = """
        gui/501/dev.nd7.aimd.1234 = {
            active count = 0
            state = spawn scheduled
            endpoints = {
                0x1234 = {
                    pid = 999
                }
            }
        }
        """
        let notRunningWithNestedPid = """
        gui/501/dev.nd7.aimd.1234 = {
            active count = 0
            endpoints = {
                0x1234 = {
                    pid = 999
                }
            }
            state = not running
        }
        """
        #expect(AimMenuBarLauncher.isLaunchctlServiceRunning(runningPrint))
        #expect(!AimMenuBarLauncher.isLaunchctlServiceRunning(exitedPrint))
        #expect(!AimMenuBarLauncher.isLaunchctlServiceRunning(pendingSpawnWithNestedPid))
        #expect(!AimMenuBarLauncher.isLaunchctlServiceRunning(notRunningWithNestedPid))
        #expect(!AimMenuBarLauncher.isLaunchctlServiceRunning(""))
    }

    @Test func ensureDaemonRunningFallsBackToDetachedSpawnWhenLaunchdDefersJob() throws {
        let expected = Nd7dServerVersionResult(
            version: "0.1.0-test",
            protocolVersion: 1,
            pid: 9001,
            auditSessionId: nil
        )
        var events: [String] = []
        var detachedSpawned = false

        let result = try Nd7dLocator.ensureDaemonRunning(
            socketPath: "/tmp/test-deferred/owner.sock",
            timeoutSeconds: 1.0,
            launchdGraceSeconds: 0.03,
            shouldUseLaunchd: true,
            probe: { detachedSpawned ? expected : nil },
            bootstrapLaunchd: {
                events.append("bootstrap")
                return true
            },
            isLaunchdRunning: {
                events.append("check")
                return false
            },
            bootoutLaunchd: {
                events.append("bootout")
            },
            spawnDetached: {
                events.append("spawnDetached")
                detachedSpawned = true
            },
            sleepInterval: 0.005
        )

        #expect(result == expected)
        #expect(events == ["bootstrap", "check", "bootout", "spawnDetached"])
    }

    @Test func ensureDaemonRunningWaitsWithoutDuplicateSpawnWhenLaunchdJobIsRunning() throws {
        let expected = Nd7dServerVersionResult(
            version: "0.1.0-test",
            protocolVersion: 1,
            pid: 9002,
            auditSessionId: nil
        )
        var events: [String] = []
        var probeCount = 0

        let result = try Nd7dLocator.ensureDaemonRunning(
            socketPath: "/tmp/test-slow-launchd/owner.sock",
            timeoutSeconds: 1.0,
            launchdGraceSeconds: 0.02,
            shouldUseLaunchd: true,
            probe: {
                probeCount += 1
                // Simulate aimd taking several polls to finish snapshot restore before accepting.
                return events.contains("check") && probeCount >= 8 ? expected : nil
            },
            bootstrapLaunchd: {
                events.append("bootstrap")
                return true
            },
            isLaunchdRunning: {
                events.append("check")
                return true
            },
            bootoutLaunchd: {
                events.append("bootout")
            },
            spawnDetached: {
                events.append("spawnDetached")
            },
            sleepInterval: 0.005
        )

        #expect(result == expected)
        #expect(events == ["bootstrap", "check"])
    }

    @Test func ensureDaemonRunningSpawnsDetachedImmediatelyWhenLaunchdBootstrapFails() throws {
        let expected = Nd7dServerVersionResult(
            version: "0.1.0-test",
            protocolVersion: 1,
            pid: 9003,
            auditSessionId: nil
        )
        var events: [String] = []
        var detachedSpawned = false

        let result = try Nd7dLocator.ensureDaemonRunning(
            socketPath: "/tmp/test-failed-bootstrap/owner.sock",
            timeoutSeconds: 1.0,
            launchdGraceSeconds: 0.2,
            shouldUseLaunchd: true,
            probe: { detachedSpawned ? expected : nil },
            bootstrapLaunchd: {
                events.append("bootstrap")
                return false
            },
            isLaunchdRunning: {
                events.append("check")
                return false
            },
            bootoutLaunchd: {
                events.append("bootout")
            },
            spawnDetached: {
                events.append("spawnDetached")
                detachedSpawned = true
            },
            sleepInterval: 0.005
        )

        #expect(result == expected)
        #expect(events == ["bootstrap", "spawnDetached"])
    }

    @Test func probeVersionTimesOutPromptlyOnStalledSocket() throws {
        let sockPath = "/tmp/nd7-probe-timeout-\(String(UUID().uuidString.prefix(8)).lowercased()).sock"
        unlink(sockPath)
        defer { unlink(sockPath) }

        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            _ = sockPath.withCString { strncpy(raw, $0, sunPathSize - 1) }
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRC == 0)
        #expect(Darwin.listen(listenFD, 4) == 0)

        let release = DispatchSemaphore(value: 0)
        let serverThread = Thread {
            let conn = Darwin.accept(listenFD, nil, nil)
            if conn >= 0 {
                _ = release.wait(timeout: .now() + 5)
                Darwin.close(conn)
            }
        }
        serverThread.start()
        defer { release.signal() }

        let start = Date()
        let result = Nd7dLocator.probeVersion(socketPath: sockPath, timeoutSeconds: 0.15)
        let elapsed = Date().timeIntervalSince(start)
        #expect(result == nil)
        #expect(elapsed < 1.0)
    }

    private static func serveMockDaemonConnection(
        _ conn: Int32,
        holdEventStream: DispatchSemaphore?
    ) {
        while let reqData = try? Nd7dWire.readControlFrame(fd: conn) {
            guard let obj = try? JSONSerialization.jsonObject(with: reqData) as? [String: Any],
                  let id = obj["id"] as? Int,
                  let method = obj["method"] as? String
            else { break }
            let reply: String
            switch method {
            case "server.version":
                reply = #"{"id":\#(id),"result":{"version":"0.1.0-mock","protocol_version":1,"pid":4242}}"#
            case "session.attach":
                reply = #"{"id":\#(id),"result":{"subscribed":true,"current_seq":1}}"#
                try? Nd7dWire.writeControlFrame(fd: conn, payload: Data(reply.utf8))
                if let holdEventStream {
                    _ = holdEventStream.wait(timeout: .now() + 5)
                }
                Darwin.close(conn)
                return
            case "session.list":
                reply = #"{"id":\#(id),"result":{"sessions":[]}}"#
            case "permission.list":
                reply = #"{"id":\#(id),"result":{"requests":[]}}"#
            case "host.list":
                reply = #"{"id":\#(id),"result":{"hosts":[]}}"#
            default:
                reply = #"{"id":\#(id),"result":{}}"#
            }
            try? Nd7dWire.writeControlFrame(fd: conn, payload: Data(reply.utf8))
        }
        Darwin.close(conn)
    }

    @Test @MainActor func backendExposesLiveDaemonDisconnectAndClearsOnReconnect() async throws {
        let runDir = URL(
            fileURLWithPath: "/tmp/nd7-disc-\(String(UUID().uuidString.prefix(8)).lowercased())",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runDir) }
        let sockPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path

        func makeListeningSocket() -> Int32 {
            unlink(sockPath)
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
                _ = sockPath.withCString { strncpy(raw, $0, sunPathSize - 1) }
            }
            _ = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            _ = Darwin.listen(fd, 16)
            return fd
        }

        // Phase 1: listen and accept initial backend startup, then drop event stream & unlink socket.
        let listen1 = makeListeningSocket()
        let dropEventStream = DispatchSemaphore(value: 0)
        let acceptThread1 = Thread {
            while true {
                let conn = Darwin.accept(listen1, nil, nil)
                if conn < 0 { break }
                Thread.detachNewThread {
                    Self.serveMockDaemonConnection(conn, holdEventStream: dropEventStream)
                }
            }
        }
        acceptThread1.start()

        let backend = try Nd7dBackend(runDir: runDir, shellPath: "/bin/sh", autostart: false)
        defer { backend.disconnect() }
        #expect(!backend.isDaemonDisconnected)

        // Simulate aimd stopping/crashing: unlink socket, close listener, and drop event stream.
        unlink(sockPath)
        Darwin.shutdown(listen1, SHUT_RDWR)
        Darwin.close(listen1)
        dropEventStream.signal()

        // Wait for first reconnect attempt (~0.25s) to fail and flip isDaemonDisconnected = true.
        let discDeadline = Date().addingTimeInterval(3.0)
        while !backend.isDaemonDisconnected && Date() < discDeadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(backend.isDaemonDisconnected)
        #expect(backend.daemonDisconnectReason != nil)

        // Phase 2: bring mock aimd back online and verify backend automatically recovers.
        let listen2 = makeListeningSocket()
        let keepPhase2Open = DispatchSemaphore(value: 0)
        let acceptThread2 = Thread {
            while true {
                let conn = Darwin.accept(listen2, nil, nil)
                if conn < 0 { break }
                Thread.detachNewThread {
                    Self.serveMockDaemonConnection(conn, holdEventStream: keepPhase2Open)
                }
            }
        }
        acceptThread2.start()
        defer {
            keepPhase2Open.signal()
            Darwin.shutdown(listen2, SHUT_RDWR)
            Darwin.close(listen2)
        }

        let reconnDeadline = Date().addingTimeInterval(4.0)
        while backend.isDaemonDisconnected && Date() < reconnDeadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(!backend.isDaemonDisconnected)
        #expect(backend.daemonDisconnectReason == nil)
    }

    @Test @MainActor func staleSessionViewNeverRevertsNewerRevisionOrResurrectsDestroyedSession() throws {
        let runDir = URL(
            fileURLWithPath: "/tmp/nd7-rev-\(String(UUID().uuidString.prefix(8)).lowercased())",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runDir) }
        let sockPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path
        unlink(sockPath)
        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            _ = sockPath.withCString { strncpy(raw, $0, sunPathSize - 1) }
        }
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        _ = Darwin.listen(listenFD, 16)
        let keepOpen = DispatchSemaphore(value: 0)
        Thread {
            while true {
                let conn = Darwin.accept(listenFD, nil, nil)
                if conn < 0 { break }
                Thread.detachNewThread {
                    Self.serveMockDaemonConnection(conn, holdEventStream: keepOpen)
                }
            }
        }.start()
        defer {
            keepOpen.signal()
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }

        let backend = try Nd7dBackend(runDir: runDir, shellPath: "/bin/sh", autostart: false)
        defer { backend.disconnect() }

        func makeView(revision: UInt64, label: String) throws -> Nd7dSessionView {
            let json = """
            {
              "id": "session:rev-test-1",
              "label": "\(label)",
              "revision": \(revision),
              "active_window": "window:w1",
              "windows": [{
                "id": "window:w1",
                "label": "Shell",
                "index": 0,
                "focused_block": "block:b1",
                "layout": { "kind": "leaf", "block": "block:b1" },
                "blocks": [{
                  "id": "block:b1",
                  "label": "Shell",
                  "cwd": "/tmp",
                  "argv": ["/bin/sh"],
                  "pid": 100,
                  "alive": true,
                  "sandboxed": false,
                  "cols": 80,
                  "rows": 24
                }]
              }]
            }
            """
            return try JSONDecoder().decode(Nd7dSessionView.self, from: Data(json.utf8))
        }

        // Apply revision 5, then attempt to apply stale revision 4 -> must be ignored.
        backend.upsertSessionView(try makeView(revision: 5, label: "Newer"))
        #expect(backend.sessions.first?.label == "Newer")
        backend.upsertSessionView(try makeView(revision: 4, label: "Stale"))
        #expect(backend.sessions.first?.label == "Newer")

        // Equal revision (e.g. process_changed refresh without revision bump) is still applied.
        backend.upsertSessionView(try makeView(revision: 5, label: "SameRevUpdate"))
        #expect(backend.sessions.first?.label == "SameRevUpdate")

        // Destroy the session, then replay an in-flight view -> must NOT resurrect zombie session.
        backend.markSessionDestroyed(SessionID(rawValue: "session:rev-test-1"))
        #expect(backend.sessions.isEmpty)
        backend.upsertSessionView(try makeView(revision: 6, label: "Zombie"))
        #expect(backend.sessions.isEmpty)
    }

    @Test @MainActor func concurrentRemoteWindowCreationsDoNotStealSiblingPlaceholders() async throws {
        let runDir = URL(
            fileURLWithPath: "/tmp/nd7-ph-\(String(UUID().uuidString.prefix(8)).lowercased())",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runDir) }
        let sockPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path
        unlink(sockPath)
        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            _ = sockPath.withCString { strncpy(raw, $0, sunPathSize - 1) }
        }
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        _ = Darwin.listen(listenFD, 16)

        let releaseRPC1 = DispatchSemaphore(value: 0)
        let releaseRPC2 = DispatchSemaphore(value: 0)
        let keepOpen = DispatchSemaphore(value: 0)

        Thread {
            while true {
                let conn = Darwin.accept(listenFD, nil, nil)
                if conn < 0 { break }
                Thread.detachNewThread {
                    while let reqData = try? Nd7dWire.readControlFrame(fd: conn) {
                        guard let obj = try? JSONSerialization.jsonObject(with: reqData) as? [String: Any],
                              let id = obj["id"] as? Int,
                              let method = obj["method"] as? String
                        else { break }
                        let reply: String
                        switch method {
                        case "server.version":
                            reply = #"{"id":\#(id),"result":{"version":"0.1.0-mock","protocol_version":1,"pid":4242}}"#
                        case "session.attach":
                            reply = #"{"id":\#(id),"result":{"subscribed":true,"current_seq":1}}"#
                            try? Nd7dWire.writeControlFrame(fd: conn, payload: Data(reply.utf8))
                            _ = keepOpen.wait(timeout: .now() + 5)
                            Darwin.close(conn)
                            return
                        case "session.list":
                            if (obj["host"] as? String) == "gpu1" {
                                reply = #"{"id":\#(id),"result":{"sessions":[{"id":"session:remote-1","label":"Remote","window_count":1,"block_count":1,"revision":1}]}}"#
                            } else {
                                reply = #"{"id":\#(id),"result":{"sessions":[]}}"#
                            }
                        case "session.view":
                            reply = #"{"id":\#(id),"result":{"id":"session:remote-1","label":"Remote","revision":1,"active_window":"window:w0","windows":[{"id":"window:w0","label":"Initial","index":0,"focused_block":"block:b0","layout":{"kind":"leaf","block":"block:b0"},"blocks":[{"id":"block:b0","label":"Initial","cwd":"/tmp","argv":["/bin/sh"],"pid":1,"alive":true,"sandboxed":false,"cols":80,"rows":24}]}]}}"#
                        case "permission.list":
                            reply = #"{"id":\#(id),"result":{"requests":[]}}"#
                        case "host.list":
                            reply = #"{"id":\#(id),"result":{"hosts":[{"name":"gpu1","ssh_target":"gpu1","state":"connected","transport":"ssh"}]}}"#
                        case "session.new_window":
                            let reqLabel = (obj["params"] as? [String: Any])?["label"] as? String
                            if reqLabel == "First" {
                                _ = releaseRPC1.wait(timeout: .now() + 5)
                                reply = #"{"id":\#(id),"result":{"window_id":"window:real-1","block_id":"block:real-1","session":{"id":"session:remote-1","label":"Remote","revision":2,"active_window":"window:real-1","windows":[{"id":"window:w0","label":"Initial","index":0,"focused_block":"block:b0","layout":{"kind":"leaf","block":"block:b0"},"blocks":[{"id":"block:b0","label":"Initial","cwd":"/tmp","argv":["/bin/sh"],"pid":1,"alive":true,"sandboxed":false,"cols":80,"rows":24}]},{"id":"window:real-1","label":"First","index":1,"focused_block":"block:real-1","layout":{"kind":"leaf","block":"block:real-1"},"blocks":[{"id":"block:real-1","label":"First","cwd":"/tmp","argv":["/bin/sh"],"pid":2,"alive":true,"sandboxed":false,"cols":80,"rows":24}]}]}}}"#
                            } else {
                                _ = releaseRPC2.wait(timeout: .now() + 5)
                                reply = #"{"id":\#(id),"result":{"window_id":"window:real-2","block_id":"block:real-2","session":{"id":"session:remote-1","label":"Remote","revision":3,"active_window":"window:real-2","windows":[{"id":"window:w0","label":"Initial","index":0,"focused_block":"block:b0","layout":{"kind":"leaf","block":"block:b0"},"blocks":[{"id":"block:b0","label":"Initial","cwd":"/tmp","argv":["/bin/sh"],"pid":1,"alive":true,"sandboxed":false,"cols":80,"rows":24}]},{"id":"window:real-1","label":"First","index":1,"focused_block":"block:real-1","layout":{"kind":"leaf","block":"block:real-1"},"blocks":[{"id":"block:real-1","label":"First","cwd":"/tmp","argv":["/bin/sh"],"pid":2,"alive":true,"sandboxed":false,"cols":80,"rows":24}]},{"id":"window:real-2","label":"Second","index":2,"focused_block":"block:real-2","layout":{"kind":"leaf","block":"block:real-2"},"blocks":[{"id":"block:real-2","label":"Second","cwd":"/tmp","argv":["/bin/sh"],"pid":3,"alive":true,"sandboxed":false,"cols":80,"rows":24}]}]}}}"#
                            }
                        default:
                            reply = #"{"id":\#(id),"result":{}}"#
                        }
                        try? Nd7dWire.writeControlFrame(fd: conn, payload: Data(reply.utf8))
                    }
                    Darwin.close(conn)
                }
            }
        }.start()
        defer {
            releaseRPC1.signal()
            releaseRPC2.signal()
            keepOpen.signal()
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }

        let backend = try Nd7dBackend(
            runDir: runDir,
            shellPath: "/bin/sh",
            autostart: false,
            hostsConfigURL: runDir.appendingPathComponent("hosts.toml")
        )
        defer { backend.disconnect() }

        let sessionID = SessionID(rawValue: "session:remote-1")
        let initDeadline = Date().addingTimeInterval(3.0)
        while !backend.sessions.contains(where: { $0.id == sessionID }) && Date() < initDeadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        try #require(backend.sessions.contains(where: { $0.id == sessionID }))

        let ph1 = try #require(backend.newWindow(in: sessionID, label: "First", workingDirectory: "/tmp", program: .shell))
        let ph2 = try #require(backend.newWindow(in: sessionID, label: "Second", workingDirectory: "/tmp", program: .shell))
        #expect(backend.sessions[0].windows.count == 3)

        // Complete RPC 1 while RPC 2 is still in flight: placeholder 2 must remain preserved!
        releaseRPC1.signal()
        let deadline1 = Date().addingTimeInterval(3.0)
        while !backend.sessions[0].windows.contains(where: { $0.id == WindowID(rawValue: "window:real-1") })
            && Date() < deadline1
        {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(backend.sessions[0].windows.contains(where: { $0.id == WindowID(rawValue: "window:real-1") }))
        #expect(backend.sessions[0].windows.contains(where: { $0.id == ph2 }))
        #expect(backend.sessions[0].windows.first(where: { $0.id == WindowID(rawValue: "window:real-1") })?.label == "First")
        #expect(backend.consumeReplacedWindowID(for: ph1) == WindowID(rawValue: "window:real-1"))
        #expect(backend.consumeReplacedWindowID(for: ph2) == nil)

        // Complete RPC 2: placeholder 2 hands off cleanly to window:real-2.
        releaseRPC2.signal()
        let deadline2 = Date().addingTimeInterval(3.0)
        while !backend.sessions[0].windows.contains(where: { $0.id == WindowID(rawValue: "window:real-2") })
            && Date() < deadline2
        {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(backend.consumeReplacedWindowID(for: ph2) == WindowID(rawValue: "window:real-2"))
        #expect(backend.sessions[0].windows.map(\.id) == [
            WindowID(rawValue: "window:w0"),
            WindowID(rawValue: "window:real-1"),
            WindowID(rawValue: "window:real-2"),
        ])
    }

    @Test @MainActor func movedWindowReattachesClosedDataStreamWhenDestinationArrives() async throws {
        let runDir = URL(
            fileURLWithPath: "/tmp/nd7-move-\(String(UUID().uuidString.prefix(8)).lowercased())",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runDir) }
        let sockPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path
        unlink(sockPath)
        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            _ = sockPath.withCString { strncpy(raw, $0, sunPathSize - 1) }
        }
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        _ = Darwin.listen(listenFD, 16)

        final class MockState: @unchecked Sendable {
            let lock = NSLock()
            var stage = 0 // 0=initial, 1=removed from A, 2=added to B
            var attachCount = 0
            var eventFD: Int32 = -1
        }
        let state = MockState()
        let keepOpen = DispatchSemaphore(value: 0)

        Thread {
            while true {
                let conn = Darwin.accept(listenFD, nil, nil)
                if conn < 0 { break }
                Thread.detachNewThread {
                    while let reqData = try? Nd7dWire.readControlFrame(fd: conn) {
                        guard let obj = try? JSONSerialization.jsonObject(with: reqData) as? [String: Any],
                              let id = obj["id"] as? Int,
                              let method = obj["method"] as? String
                        else { break }
                        let params = obj["params"] as? [String: Any]
                        let reply: String
                        switch method {
                        case "server.version":
                            reply = #"{"id":\#(id),"result":{"version":"0.1.0-mock","protocol_version":1,"pid":4242}}"#
                        case "session.attach":
                            reply = #"{"id":\#(id),"result":{"subscribed":true,"current_seq":1}}"#
                            try? Nd7dWire.writeControlFrame(fd: conn, payload: Data(reply.utf8))
                            state.lock.withLock { state.eventFD = conn }
                            _ = keepOpen.wait(timeout: .now() + 5)
                            Darwin.close(conn)
                            return
                        case "data.attach":
                            let count = state.lock.withLock { () -> Int in
                                state.attachCount += 1
                                return state.attachCount
                            }
                            reply = #"{"id":\#(id),"result":{"block":"block:b1","cols":80,"rows":24}}"#
                            try? Nd7dWire.writeControlFrame(fd: conn, payload: Data(reply.utf8))
                            let payload = Data("stream-\(count)".utf8)
                            try? Nd7dWire.writeDataFrame(fd: conn, type: .ptyOutput, payload: payload)
                            _ = keepOpen.wait(timeout: .now() + 5)
                            Darwin.close(conn)
                            return
                        case "session.list":
                            reply = #"{"id":\#(id),"result":{"sessions":[{"id":"session:a","label":"A","window_count":2,"block_count":2,"revision":1},{"id":"session:b","label":"B","window_count":1,"block_count":1,"revision":1}]}}"#
                        case "session.view":
                            let sid = params?["session"] as? String ?? ""
                            let stage = state.lock.withLock { state.stage }
                            if sid == "session:a" {
                                if stage == 0 {
                                    reply = #"{"id":\#(id),"result":{"id":"session:a","label":"A","revision":1,"active_window":"window:w1","windows":[{"id":"window:w0","label":"Keep","index":0,"focused_block":"block:b0","layout":{"kind":"leaf","block":"block:b0"},"blocks":[{"id":"block:b0","label":"Keep","cwd":"/tmp","argv":["/bin/sh"],"pid":1,"alive":true,"sandboxed":false,"cols":80,"rows":24}]},{"id":"window:w1","label":"Moved","index":1,"focused_block":"block:b1","layout":{"kind":"leaf","block":"block:b1"},"blocks":[{"id":"block:b1","label":"Moved","cwd":"/tmp","argv":["/bin/sh"],"pid":2,"alive":true,"sandboxed":false,"cols":80,"rows":24}]}]}}"#
                                } else {
                                    reply = #"{"id":\#(id),"result":{"id":"session:a","label":"A","revision":2,"active_window":"window:w0","windows":[{"id":"window:w0","label":"Keep","index":0,"focused_block":"block:b0","layout":{"kind":"leaf","block":"block:b0"},"blocks":[{"id":"block:b0","label":"Keep","cwd":"/tmp","argv":["/bin/sh"],"pid":1,"alive":true,"sandboxed":false,"cols":80,"rows":24}]}]}}"#
                                }
                            } else {
                                if stage < 2 {
                                    reply = #"{"id":\#(id),"result":{"id":"session:b","label":"B","revision":1,"active_window":"window:w2","windows":[{"id":"window:w2","label":"B","index":0,"focused_block":"block:b2","layout":{"kind":"leaf","block":"block:b2"},"blocks":[{"id":"block:b2","label":"B","cwd":"/tmp","argv":["/bin/sh"],"pid":3,"alive":true,"sandboxed":false,"cols":80,"rows":24}]}]}}"#
                                } else {
                                    reply = #"{"id":\#(id),"result":{"id":"session:b","label":"B","revision":2,"active_window":"window:w1","windows":[{"id":"window:w2","label":"B","index":0,"focused_block":"block:b2","layout":{"kind":"leaf","block":"block:b2"},"blocks":[{"id":"block:b2","label":"B","cwd":"/tmp","argv":["/bin/sh"],"pid":3,"alive":true,"sandboxed":false,"cols":80,"rows":24}]},{"id":"window:w1","label":"Moved","index":1,"focused_block":"block:b1","layout":{"kind":"leaf","block":"block:b1"},"blocks":[{"id":"block:b1","label":"Moved","cwd":"/tmp","argv":["/bin/sh"],"pid":2,"alive":true,"sandboxed":false,"cols":80,"rows":24}]}]}}"#
                                }
                            }
                        case "permission.list":
                            reply = #"{"id":\#(id),"result":{"requests":[]}}"#
                        case "host.list":
                            reply = #"{"id":\#(id),"result":{"hosts":[]}}"#
                        default:
                            reply = #"{"id":\#(id),"result":{}}"#
                        }
                        try? Nd7dWire.writeControlFrame(fd: conn, payload: Data(reply.utf8))
                    }
                    Darwin.close(conn)
                }
            }
        }.start()
        defer {
            keepOpen.signal()
            keepOpen.signal()
            keepOpen.signal()
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }

        let backend = try Nd7dBackend(
            runDir: runDir,
            shellPath: "/bin/sh",
            autostart: false,
            hostsConfigURL: runDir.appendingPathComponent("hosts.toml")
        )
        defer { backend.disconnect() }

        var receivedChunks: [String] = []
        let sub = backend.subscribeToOutput(of: BlockID(rawValue: "block:b1")) { data in
            if let s = String(data: data, encoding: .utf8) {
                receivedChunks.append(s)
            }
        }
        defer { _ = sub }

        let d1 = Date().addingTimeInterval(3.0)
        while !receivedChunks.contains(where: { $0.contains("stream-1") }) && Date() < d1 {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(receivedChunks.contains(where: { $0.contains("stream-1") }))

        // Step 1: source session A drops window:w1 BEFORE destination session B adds it.
        state.lock.withLock { state.stage = 1 }
        let eventFD = state.lock.withLock { state.eventFD }
        let ev1 = #"{"seq":2,"event":"session.updated","payload":{"session":"session:a","revision":2}}"#
        try? Nd7dWire.writeControlFrame(fd: eventFD, payload: Data(ev1.utf8))

        let blockID = BlockID(rawValue: "block:b1")
        func ownerSession(of target: BlockID) -> SessionID? {
            backend.sessions.first { session in
                session.windows.contains { $0.blocks[target] != nil }
            }?.id
        }

        let d2 = Date().addingTimeInterval(3.0)
        while ownerSession(of: blockID) != nil && Date() < d2 {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(ownerSession(of: blockID) == nil)

        // Step 2: destination session B receives window:w1; data stream must reattach automatically.
        state.lock.withLock { state.stage = 2 }
        let ev2 = #"{"seq":3,"event":"session.updated","payload":{"session":"session:b","revision":2}}"#
        try? Nd7dWire.writeControlFrame(fd: eventFD, payload: Data(ev2.utf8))

        let d3 = Date().addingTimeInterval(3.0)
        while !receivedChunks.contains(where: { $0.contains("stream-2") }) && Date() < d3 {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(ownerSession(of: blockID) == SessionID(rawValue: "session:b"))
        #expect(state.lock.withLock { state.attachCount } >= 2)
        #expect(receivedChunks.contains(where: { $0.contains("stream-2") }))
    }

    @Test @MainActor func refreshAllSessionsPreservesSessionOnTransientViewErrorAndDropsNotFound() async throws {
        let runDir = URL(
            fileURLWithPath: "/tmp/nd7-part-\(String(UUID().uuidString.prefix(8)).lowercased())",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runDir) }
        let sockPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path
        unlink(sockPath)
        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            _ = sockPath.withCString { strncpy(raw, $0, sunPathSize - 1) }
        }
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        _ = Darwin.listen(listenFD, 16)

        final class ModeBox: @unchecked Sendable {
            let lock = NSLock()
            var failS2WithTransient = false
            var failS3WithNotFound = false
            var eventFD: Int32 = -1
        }
        let mode = ModeBox()
        let keepOpen = DispatchSemaphore(value: 0)

        Thread {
            while true {
                let conn = Darwin.accept(listenFD, nil, nil)
                if conn < 0 { break }
                Thread.detachNewThread {
                    while let reqData = try? Nd7dWire.readControlFrame(fd: conn) {
                        guard let obj = try? JSONSerialization.jsonObject(with: reqData) as? [String: Any],
                              let id = obj["id"] as? Int,
                              let method = obj["method"] as? String
                        else { break }
                        let params = obj["params"] as? [String: Any]
                        let reply: String
                        switch method {
                        case "server.version":
                            reply = #"{"id":\#(id),"result":{"version":"0.1.0-mock","protocol_version":1,"pid":4242}}"#
                        case "session.attach":
                            reply = #"{"id":\#(id),"result":{"subscribed":true,"current_seq":1}}"#
                            try? Nd7dWire.writeControlFrame(fd: conn, payload: Data(reply.utf8))
                            mode.lock.withLock { mode.eventFD = conn }
                            _ = keepOpen.wait(timeout: .now() + 5)
                            Darwin.close(conn)
                            return
                        case "session.list":
                            reply = #"{"id":\#(id),"result":{"sessions":[{"id":"session:s1","label":"One","window_count":1,"block_count":1,"revision":1},{"id":"session:s2","label":"Two","window_count":1,"block_count":1,"revision":1},{"id":"session:s3","label":"Three","window_count":1,"block_count":1,"revision":1}]}}"#
                        case "session.view":
                            let sid = params?["session"] as? String ?? ""
                            let (transient, notFound) = mode.lock.withLock {
                                (mode.failS2WithTransient, mode.failS3WithNotFound)
                            }
                            if sid == "session:s2" && transient {
                                reply = #"{"id":\#(id),"error":{"code":"internal_error","message":"transient timeout"}}"#
                            } else if sid == "session:s3" && notFound {
                                reply = #"{"id":\#(id),"error":{"code":"not_found","message":"session gone"}}"#
                            } else if sid == "session:s1" {
                                reply = #"{"id":\#(id),"result":{"id":"session:s1","label":"One","revision":2,"active_window":"window:w1","windows":[{"id":"window:w1","label":"W1","index":0,"focused_block":"block:b1","layout":{"kind":"leaf","block":"block:b1"},"blocks":[{"id":"block:b1","label":"B1","cwd":"/tmp","argv":["/bin/sh"],"pid":1,"alive":true,"sandboxed":false,"cols":80,"rows":24}]}]}}"#
                            } else if sid == "session:s2" {
                                reply = #"{"id":\#(id),"result":{"id":"session:s2","label":"Two","revision":1,"active_window":"window:w2","windows":[{"id":"window:w2","label":"W2","index":0,"focused_block":"block:b2","layout":{"kind":"leaf","block":"block:b2"},"blocks":[{"id":"block:b2","label":"B2","cwd":"/tmp","argv":["/bin/sh"],"pid":2,"alive":true,"sandboxed":false,"cols":80,"rows":24}]}]}}"#
                            } else {
                                reply = #"{"id":\#(id),"result":{"id":"session:s3","label":"Three","revision":1,"active_window":"window:w3","windows":[{"id":"window:w3","label":"W3","index":0,"focused_block":"block:b3","layout":{"kind":"leaf","block":"block:b3"},"blocks":[{"id":"block:b3","label":"B3","cwd":"/tmp","argv":["/bin/sh"],"pid":3,"alive":true,"sandboxed":false,"cols":80,"rows":24}]}]}}"#
                            }
                        case "permission.list":
                            reply = #"{"id":\#(id),"result":{"requests":[]}}"#
                        case "host.list":
                            reply = #"{"id":\#(id),"result":{"hosts":[]}}"#
                        default:
                            reply = #"{"id":\#(id),"result":{}}"#
                        }
                        try? Nd7dWire.writeControlFrame(fd: conn, payload: Data(reply.utf8))
                    }
                    Darwin.close(conn)
                }
            }
        }.start()
        defer {
            keepOpen.signal()
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }

        let backend = try Nd7dBackend(
            runDir: runDir,
            shellPath: "/bin/sh",
            autostart: false,
            hostsConfigURL: runDir.appendingPathComponent("hosts.toml")
        )
        defer { backend.disconnect() }
        #expect(backend.sessions.map(\.id) == [
            SessionID(rawValue: "session:s1"),
            SessionID(rawValue: "session:s2"),
            SessionID(rawValue: "session:s3"),
        ])

        // Trigger async full refresh via an event with no session field:
        // session:s2 returns a transient error (must be preserved);
        // session:s3 returns not_found (must be removed).
        mode.lock.withLock {
            mode.failS2WithTransient = true
            mode.failS3WithNotFound = true
        }
        let eventFD = mode.lock.withLock { mode.eventFD }
        let ev = #"{"seq":2,"event":"server.resync","payload":{}}"#
        try? Nd7dWire.writeControlFrame(fd: eventFD, payload: Data(ev.utf8))

        let deadline = Date().addingTimeInterval(3.0)
        while backend.sessions.contains(where: { $0.id == SessionID(rawValue: "session:s3") })
            && Date() < deadline
        {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(backend.sessions.map(\.id) == [
            SessionID(rawValue: "session:s1"),
            SessionID(rawValue: "session:s2"),
        ])

        // Also verify synchronous refresh preserves s2 on transient error.
        try backend.refreshAllSessionsSync()
        #expect(backend.sessions.map(\.id) == [
            SessionID(rawValue: "session:s1"),
            SessionID(rawValue: "session:s2"),
        ])
    }

    @Test func controlClientTransparentlyReconnectsAfterSocketDrop() throws {
        // Spin up a minimal local Unix domain socket server that closes the
        // first client connection immediately (simulating a dropped socket) and
        // serves a valid JSON-RPC response on the reconnected second connection.
        let sockPath = "/tmp/nd7-reconn-\(String(UUID().uuidString.prefix(8)).lowercased()).sock"
        unlink(sockPath)
        defer { unlink(sockPath) }

        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            _ = sockPath.withCString { strncpy(raw, $0, sunPathSize - 1) }
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRC == 0)
        #expect(Darwin.listen(listenFD, 4) == 0)

        let serverThread = Thread {
            // Connection 1: accept and immediately drop to trigger reconnect.
            let c1 = Darwin.accept(listenFD, nil, nil)
            if c1 >= 0 {
                Darwin.close(c1)
            }
            // Connection 2: read request frame and reply with server.version.
            let c2 = Darwin.accept(listenFD, nil, nil)
            if c2 >= 0 {
                defer { Darwin.close(c2) }
                if let _ = try? Nd7dWire.readControlFrame(fd: c2) {
                    let reply = #"{"id":2,"result":{"version":"0.1.0-canary.4","protocol_version":1,"pid":4242}}"#
                    try? Nd7dWire.writeControlFrame(fd: c2, payload: Data(reply.utf8))
                }
            }
        }
        serverThread.start()

        let client = try Nd7dControlClient(socketPath: sockPath)
        defer { client.close() }
        // Wait briefly so the server closes connection 1 cleanly before our call.
        Thread.sleep(forTimeInterval: 0.03)

        let version: Nd7dServerVersionResult = try client.call(
            "server.version", params: Nd7dEmptyParams()
        )
        #expect(version.version == "0.1.0-canary.4")
        #expect(version.pid == 4242)
    }

    @Test func controlClientCloseUnblocksInFlightRPCAndFramingErrorDropsDesyncedSocket() throws {
        let sockPath = "/tmp/nd7-r3b12-\(String(UUID().uuidString.prefix(8)).lowercased()).sock"
        unlink(sockPath)
        defer { unlink(sockPath) }

        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            _ = sockPath.withCString { strncpy(raw, $0, sunPathSize - 1) }
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRC == 0)
        #expect(Darwin.listen(listenFD, 8) == 0)

        let holdRelease = DispatchSemaphore(value: 0)
        let serverThread = Thread {
            // Connection 1 (framing error test): reply with an oversize frame header (> 16 MiB).
            let c1 = Darwin.accept(listenFD, nil, nil)
            if c1 >= 0 {
                defer { Darwin.close(c1) }
                _ = try? Nd7dWire.readControlFrame(fd: c1)
                var bogusLenBE = UInt32(Nd7dWire.maxControlFrameBytes + 100).bigEndian
                let header = withUnsafeBytes(of: &bogusLenBE) { Data($0) }
                try? Nd7dWire.writeAll(fd: c1, data: header)
            }
            // Connection 2 (recovery after framing error): valid server.version response.
            let c2 = Darwin.accept(listenFD, nil, nil)
            if c2 >= 0 {
                defer { Darwin.close(c2) }
                _ = try? Nd7dWire.readControlFrame(fd: c2)
                let reply = #"{"id":2,"result":{"version":"0.1.0-clean","protocol_version":1,"pid":777}}"#
                try? Nd7dWire.writeControlFrame(fd: c2, payload: Data(reply.utf8))
            }
            // Connection 3 (close while RPC is blocked): read request and stall without replying.
            let c3 = Darwin.accept(listenFD, nil, nil)
            if c3 >= 0 {
                defer { Darwin.close(c3) }
                _ = try? Nd7dWire.readControlFrame(fd: c3)
                _ = holdRelease.wait(timeout: .now() + 5)
            }
        }
        serverThread.start()

        // Part 1: framing error drops desynchronized socket so next call reconnects cleanly.
        let client = try Nd7dControlClient(socketPath: sockPath)
        defer { client.close() }
        #expect(throws: Nd7dWireError.frameTooLarge(Nd7dWire.maxControlFrameBytes + 100)) {
            let _: Nd7dServerVersionResult = try client.call("server.version", params: Nd7dEmptyParams())
        }
        let recovered: Nd7dServerVersionResult = try client.call("server.version", params: Nd7dEmptyParams())
        #expect(recovered.version == "0.1.0-clean")
        #expect(recovered.pid == 777)

        // Part 2: close() while an RPC is blocked does NOT block waiting on rpcLock and wakes the RPC.
        let stalledClient = try Nd7dControlClient(socketPath: sockPath)
        let rpcDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let _: Nd7dServerVersionResult? = try? stalledClient.call("server.version", params: Nd7dEmptyParams())
            rpcDone.signal()
        }
        Thread.sleep(forTimeInterval: 0.05)

        let closeStart = Date()
        stalledClient.close()
        let closeElapsed = Date().timeIntervalSince(closeStart)
        #expect(closeElapsed < 0.2)
        #expect(rpcDone.wait(timeout: .now() + 2) == .success)
        holdRelease.signal()
    }

    @Test func sharedFDDefersCloseUntilAllActiveUsersRelease() throws {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { Darwin.close(fds[1]) }

        let shared = Nd7dSharedFD(fd: fds[0])
        let acquiredA = try #require(shared.acquire())
        let acquiredB = try #require(shared.acquire())
        #expect(acquiredA == fds[0])
        #expect(acquiredB == fds[0])

        // Closing while two users hold the FD shuts it down without closing the descriptor yet.
        shared.close()
        #expect(shared.isClosed)
        #expect(shared.acquire() == nil)
        #expect(fcntl(fds[0], F_GETFD) != -1)

        // After the first user releases, the FD is still open for the second user.
        shared.release()
        #expect(fcntl(fds[0], F_GETFD) != -1)

        // Once the last user releases, Darwin.close(fd) runs exactly once.
        shared.release()
        #expect(fcntl(fds[0], F_GETFD) == -1)
        #expect(errno == EBADF)
    }

    @Test func sharedFDConcurrentCloseAndReleaseClosesDescriptorExactlyOnce() throws {
        for _ in 0..<50 {
            var fds: [Int32] = [-1, -1]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
            defer { Darwin.close(fds[1]) }

            let shared = Nd7dSharedFD(fd: fds[0])
            let acquired = try #require(shared.acquire())
            #expect(acquired == fds[0])

            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                shared.release()
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                shared.close()
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                shared.close()
                group.leave()
            }
            #expect(group.wait(timeout: .now() + 2) == .success)
            #expect(shared.isClosed)
            #expect(!shared.hasOpenDescriptor)
            #expect(shared.acquire() == nil)
            var byte: UInt8 = 0
            #expect(Darwin.read(fds[1], &byte, 1) == 0)
        }
    }

    @Test func deferredStreamStartPreventsPreInstallDisconnectRaceAndTracksHasEnded() throws {
        let sockPath = "/tmp/nd7-r3b1-\(String(UUID().uuidString.prefix(8)).lowercased()).sock"
        unlink(sockPath)
        defer { unlink(sockPath) }

        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            _ = sockPath.withCString { strncpy(raw, $0, sunPathSize - 1) }
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRC == 0)
        #expect(Darwin.listen(listenFD, 8) == 0)

        let serverThread = Thread {
            // Connection 1: event stream ack then immediate server EOF.
            let c1 = Darwin.accept(listenFD, nil, nil)
            if c1 >= 0 {
                _ = try? Nd7dWire.readControlFrame(fd: c1)
                let ack = #"{"id":1,"result":{"subscribed":true,"current_seq":1}}"#
                try? Nd7dWire.writeControlFrame(fd: c1, payload: Data(ack.utf8))
                Darwin.close(c1)
            }
            // Connection 2: data stream ack then immediate server EOF.
            let c2 = Darwin.accept(listenFD, nil, nil)
            if c2 >= 0 {
                _ = try? Nd7dWire.readControlFrame(fd: c2)
                let ack = #"{"id":1,"result":{"block":"blk-1","cols":80,"rows":24}}"#
                try? Nd7dWire.writeControlFrame(fd: c2, payload: Data(ack.utf8))
                Darwin.close(c2)
            }
        }
        serverThread.start()

        // 1. Nd7dEventStream with autoStart: false must not fire onDisconnect until start().
        let eventDisconnected = DispatchSemaphore(value: 0)
        let eventID = UUID()
        let eventStream = try Nd7dEventStream(
            id: eventID,
            socketPath: sockPath,
            autoStart: false,
            onEvent: { _ in },
            onDisconnect: { eventDisconnected.signal() }
        )
        #expect(eventStream.id == eventID)
        #expect(!eventStream.hasEnded)
        #expect(eventDisconnected.wait(timeout: .now() + 0.05) == .timedOut)

        eventStream.start()
        #expect(eventDisconnected.wait(timeout: .now() + 2) == .success)
        #expect(eventStream.hasEnded)

        // 2. Nd7dDataStream with autoStart: false must not fire onClose until start().
        let dataClosed = DispatchSemaphore(value: 0)
        let dataID = UUID()
        let dataStream = try Nd7dDataStream(
            id: dataID,
            socketPath: sockPath,
            blockID: BlockID(rawValue: "blk-1"),
            autoStart: false,
            onSnapshot: { _ in },
            onOutput: { _ in },
            onClose: { dataClosed.signal() }
        )
        #expect(dataStream.id == dataID)
        #expect(!dataStream.hasEnded)
        #expect(dataClosed.wait(timeout: .now() + 0.05) == .timedOut)

        dataStream.start()
        #expect(dataClosed.wait(timeout: .now() + 2) == .success)
        #expect(dataStream.hasEnded)
    }

    @Test func classifiesInteractiveShellArgvAndAutoCloseExitPolicy() {
        // Interactive shells vs one-shot command wrappers / direct launchers.
        #expect(BlockProcessInfo.isInteractiveShellArgv(["/bin/zsh", "-l"]))
        #expect(BlockProcessInfo.isInteractiveShellArgv(["/bin/bash"]))
        #expect(BlockProcessInfo.isInteractiveShellArgv(["/opt/homebrew/bin/fish", "-il"]))
        #expect(!BlockProcessInfo.isInteractiveShellArgv(["/bin/zsh", "-lc", "exec \"$@\"", "--", "claude"]))
        #expect(!BlockProcessInfo.isInteractiveShellArgv(["/opt/homebrew/bin/fish", "-lc", "exec $argv", "--", "agy"]))
        #expect(!BlockProcessInfo.isInteractiveShellArgv(["/bin/sh", "-c", "cargo test"]))
        #expect(!BlockProcessInfo.isInteractiveShellArgv(["/bin/sh", "/tmp/script.sh"]))
        #expect(!BlockProcessInfo.isInteractiveShellArgv(["/opt/homebrew/bin/claude"]))

        // Interactive shell after user input closes on $? carry-over codes (1, 127, 130, 141, 143, 255).
        #expect(shouldAutoCloseBlockOnExit(exitCode: 0, isShell: true, hadUserInput: false, closeOnCleanExit: true))
        #expect(shouldAutoCloseBlockOnExit(exitCode: 130, isShell: true, hadUserInput: true, closeOnCleanExit: true))
        #expect(shouldAutoCloseBlockOnExit(exitCode: 1, isShell: true, hadUserInput: true, closeOnCleanExit: true))
        #expect(shouldAutoCloseBlockOnExit(exitCode: 127, isShell: true, hadUserInput: true, closeOnCleanExit: true))
        #expect(shouldAutoCloseBlockOnExit(exitCode: 141, isShell: true, hadUserInput: true, closeOnCleanExit: true))
        #expect(shouldAutoCloseBlockOnExit(exitCode: 143, isShell: true, hadUserInput: true, closeOnCleanExit: true))
        #expect(shouldAutoCloseBlockOnExit(exitCode: 255, isShell: true, hadUserInput: true, closeOnCleanExit: true))

        // Immediate startup failure (no user input) or fatal crash signals stay open.
        #expect(!shouldAutoCloseBlockOnExit(exitCode: 1, isShell: true, hadUserInput: false, closeOnCleanExit: true))
        #expect(!shouldAutoCloseBlockOnExit(exitCode: 255, isShell: true, hadUserInput: false, closeOnCleanExit: true))
        #expect(!shouldAutoCloseBlockOnExit(exitCode: 130, isShell: true, hadUserInput: false, closeOnCleanExit: true))
        #expect(!shouldAutoCloseBlockOnExit(exitCode: 137, isShell: true, hadUserInput: true, closeOnCleanExit: true))
        #expect(!shouldAutoCloseBlockOnExit(exitCode: 139, isShell: true, hadUserInput: true, closeOnCleanExit: true))
        #expect(!shouldAutoCloseBlockOnExit(exitCode: 134, isShell: true, hadUserInput: true, closeOnCleanExit: true))
        #expect(!shouldAutoCloseBlockOnExit(exitCode: -1, isShell: true, hadUserInput: true, closeOnCleanExit: true))

        // Non-shell direct commands close on 0 or user ^C (130), stay open on crash/error codes.
        #expect(shouldAutoCloseBlockOnExit(exitCode: 0, isShell: false, hadUserInput: false, closeOnCleanExit: true))
        #expect(shouldAutoCloseBlockOnExit(exitCode: 130, isShell: false, hadUserInput: true, closeOnCleanExit: true))
        #expect(!shouldAutoCloseBlockOnExit(exitCode: 1, isShell: false, hadUserInput: true, closeOnCleanExit: true))
        #expect(!shouldAutoCloseBlockOnExit(exitCode: 2, isShell: false, hadUserInput: true, closeOnCleanExit: true))

        // Respects disabled closeOnCleanExit setting unconditionally.
        #expect(!shouldAutoCloseBlockOnExit(exitCode: 0, isShell: true, hadUserInput: true, closeOnCleanExit: false))
        #expect(!shouldAutoCloseBlockOnExit(exitCode: 130, isShell: true, hadUserInput: true, closeOnCleanExit: false))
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
            "aimd binary not found; run `cargo build -p aimd --bin aimd` before running integration tests"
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
            environment: ProcessInfo.processInfo.environment.merging(["AIMD_BIN": resolvedBin.path]) { _, new in new }
        )
        #expect(version.pid > 0)

        // 1. Connect first Nd7dBackend with shell sandboxing explicitly enabled, and verify live PTY I/O.
        let backend1 = try Nd7dBackend(runDir: runDir, shellPath: "/bin/sh", autostart: false)
        backend1.sandboxConfig = AimConfig.Sandbox(enabled: true, sandboxShells: true)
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

        // 4. Drag-and-drop RPC persistence: swap split blocks, reorder sessions,
        //    and move a live window across sessions without interrupting output.
        let leavesBeforeSwap = try #require(backend2.sessions.first?.windows.first?.layout.leaves)
        #expect(leavesBeforeSwap.count == 2)
        let win1ID = try #require(backend2.sessions.first?.windows.first?.id)
        backend2.swapBlocks(leavesBeforeSwap[0], leavesBeforeSwap[1], in: win1ID)
        #expect(backend2.sessions[0].windows[0].layout.leaves == [leavesBeforeSwap[1], leavesBeforeSwap[0]])

        let session2ID = backend2.createSession(label: "Second-Session", workingDirectory: "/tmp", program: .shell)
        #expect(backend2.sessions.map(\.id) == [sessionID, session2ID])

        backend2.moveSession(session2ID, toIndex: 0)
        #expect(backend2.sessions.map(\.id) == [session2ID, sessionID])

        // Move win1 (which has an active data stream `sub2`) into session2;
        // sessionID had only win1 so it is destroyed cleanly while sub2 stays alive!
        backend2.moveWindow(win1ID, toSession: session2ID, atIndex: 0)
        #expect(backend2.sessions.map(\.id) == [session2ID])
        #expect(backend2.sessions[0].windows.first?.id == win1ID)

        // Verify live PTY output still streams through `sub2` after the cross-session move.
        backend2.sendInput(Data("echo STILL_ALIVE_AFTER_MOVE\n".utf8), to: reattachedBlock)
        try await waitUntil(timeoutSeconds: 5.0) {
            replayed.contains("STILL_ALIVE_AFTER_MOVE")
        }
        #expect(replayed.contains("STILL_ALIVE_AFTER_MOVE"))
    }

    @Test func daemonPathEnvironmentPrefersResourcesBinAndStripsMacOSDir() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("aim-path-test-\(UUID().uuidString)/Aim.app", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp.deletingLastPathComponent()) }

        let macOSDir = tmp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resourcesBin = tmp.appendingPathComponent("Contents/Resources/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resourcesBin, withIntermediateDirectories: true)

        let daemonURL = macOSDir.appendingPathComponent("aimd")
        let computed = Nd7dLocator.daemonPathEnvironment(
            daemonURL: daemonURL,
            existingPath: "\(macOSDir.path):/usr/local/bin:/usr/bin:/bin"
        )
        let parts = computed.split(separator: ":").map(String.init)
        #expect(parts.first == resourcesBin.standardizedFileURL.path)
        #expect(!parts.contains(macOSDir.standardizedFileURL.path))
        #expect(parts.contains("/usr/local/bin"))
        #expect(parts.contains("/opt/homebrew/bin"))
        #expect(parts.contains(where: { $0.hasSuffix("/.local/bin") }))
    }

    @Test func liveDaemonRestartPreservesSessionsAndReattachesDataStreams() async throws {
        let daemonBin = Nd7dLocator.findDaemonBinary(
            currentDirectoryURL: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
        )
        let resolvedBin = try #require(
            daemonBin,
            "aimd binary not found; build with `cargo build -p aimd --bin aimd`"
        )

        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let runDir = URL(fileURLWithPath: "/tmp/nd7rst-\(suffix)", isDirectory: true)
        let stateDir = URL(fileURLWithPath: "/tmp/nd7rst-st-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let env = ProcessInfo.processInfo.environment.merging([
            "AIMD_BIN": resolvedBin.path,
            "ND7_STATE_DIR": stateDir.path,
        ]) { _, new in new }
        defer {
            Nd7dLocator.stopDaemon(runDir: runDir, discardSnapshot: true)
            try? FileManager.default.removeItem(at: runDir)
            try? FileManager.default.removeItem(at: stateDir)
        }

        let initialVer = try Nd7dLocator.ensureDaemonRunning(
            runDir: runDir,
            timeoutSeconds: 5.0,
            environment: env
        )
        let backend = try Nd7dBackend(runDir: runDir, shellPath: "/bin/sh", autostart: false)
        defer { backend.disconnect() }

        let sessionID = backend.createSession(
            label: "Persist-Live",
            workingDirectory: "/nonexistent/remote-jupiter-path/that/does-not-exist",
            program: .shell
        )
        #expect(backend.sessions.count == 1)
        let blockID = try #require(backend.sessions.first?.windows.first?.layout.leaves.first)

        var streamOutput = ""
        let sub = backend.subscribeToOutput(of: blockID) { data in
            streamOutput += String(decoding: data, as: UTF8.self)
        }
        defer { sub.cancel() }

        backend.resizeBlock(blockID, to: GridSize(columns: 100, rows: 30))
        backend.sendInput(Data("echo BEFORE_LIVE_RESTART\n".utf8), to: blockID)
        try await waitUntil(timeoutSeconds: 5.0) {
            streamOutput.contains("BEFORE_LIVE_RESTART")
        }
        #expect(streamOutput.contains("BEFORE_LIVE_RESTART"))

        let snap = try backend.saveSnapshotNow()
        #expect(snap.sessions == 1)
        #expect(snap.blocks == 1)
        #expect(snap.vtBytes > 0)

        // Clear captured buffer so we prove the post-restart reattach replays pre-restart scrollback
        // AND streams brand-new PTY output on the exact same subscription!
        streamOutput = ""
        let restartedVer = try await backend.restartDaemon(discardSnapshot: false, environment: env)
        #expect(restartedVer.pid != initialVer.pid)
        #expect(backend.serverVersion.pid == restartedVer.pid)

        try await waitUntil(timeoutSeconds: 5.0) {
            backend.sessions.first?.id == sessionID
                && streamOutput.contains("BEFORE_LIVE_RESTART")
        }
        #expect(backend.sessions.first?.id == sessionID)
        #expect(backend.sessions.first?.windows.first?.layout.leaves.first == blockID)
        #expect(streamOutput.contains("BEFORE_LIVE_RESTART"))
        #expect(!streamOutput.contains("Session restored"))

        backend.sendInput(Data("echo AFTER_LIVE_RESTART\n".utf8), to: blockID)
        try await waitUntil(timeoutSeconds: 5.0) {
            streamOutput.contains("AFTER_LIVE_RESTART")
        }
        #expect(streamOutput.contains("AFTER_LIVE_RESTART"))
    }

    @Test func semverComparatorPreventsDowngradeAndDetectsUpgrades() {
        #expect(Nd7dLocator.isVersion("0.1.0-canary.8", newerThan: "0.1.0-canary.7"))
        #expect(Nd7dLocator.isVersion("0.1.0-canary.10", newerThan: "0.1.0-canary.9"))
        #expect(Nd7dLocator.isVersion("0.1.0", newerThan: "0.1.0-canary.9"))
        #expect(Nd7dLocator.isVersion("0.2.0-canary.1", newerThan: "0.1.0"))
        #expect(!Nd7dLocator.isVersion("0.1.0-canary.6", newerThan: "0.1.0-canary.7"))
        #expect(!Nd7dLocator.isVersion("0.1.0-canary.7", newerThan: "0.1.0-canary.7"))
        #expect(!Nd7dLocator.isVersion("0.1.0-canary.9", newerThan: "0.1.0"))
    }

    @Test func menuBarLaunchdPlistMatchTriggersRestartOnVersionUpgrade() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-menubar-plist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let helperURL = URL(fileURLWithPath: "/Applications/Aim.app/Contents/Helpers/Aim Menu Bar.app/Contents/MacOS/AimMenuBar")
        let plist = AimMenuBarLauncher.makeLaunchdPlist(
            helperURL: helperURL,
            runDir: tmpDir,
            appBundleURL: URL(fileURLWithPath: "/Applications/Aim.app"),
            bundledVersion: "0.1.0-canary.8"
        )
        let plistURL = tmpDir.appendingPathComponent("dev.nd7.aim.menubar.plist")
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL)

        #expect(AimMenuBarLauncher.installedLaunchdPlistMatches(
            at: plistURL,
            expectedHelperPath: helperURL.path,
            expectedVersion: "0.1.0-canary.8"
        ))
        #expect(!AimMenuBarLauncher.installedLaunchdPlistMatches(
            at: plistURL,
            expectedHelperPath: helperURL.path,
            expectedVersion: "0.1.0-canary.9"
        ))
        #expect(!AimMenuBarLauncher.installedLaunchdPlistMatches(
            at: plistURL,
            expectedHelperPath: "/other/AimMenuBar",
            expectedVersion: "0.1.0-canary.8"
        ))
    }

    @Test func moveSessionInterpretsIndexAsHostLocalAcrossInterleavedAndRemoteSessions() async throws {
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let runDir = URL(fileURLWithPath: "/tmp/nd7-move-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runDir) }

        let sockPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path
        unlink(sockPath)
        defer { unlink(sockPath) }

        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            _ = sockPath.withCString { strncpy(raw, $0, sunPathSize - 1) }
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRC == 0)
        #expect(Darwin.listen(listenFD, 16) == 0)

        struct RecordedReorder: Equatable, Sendable {
            let host: String?
            let session: String
            let index: Int
        }
        final class Recorder: @unchecked Sendable {
            let lock = NSLock()
            var reorders: [RecordedReorder] = []
            var stop = false
            var openEventFDs: [Int32] = []
            func append(_ r: RecordedReorder) { lock.withLock { reorders.append(r) } }
            func snapshot() -> [RecordedReorder] { lock.withLock { reorders } }
            func trackEventFD(_ fd: Int32) { lock.withLock { openEventFDs.append(fd) } }
            func shutdownAll() {
                let fds = lock.withLock {
                    stop = true
                    let copy = openEventFDs
                    openEventFDs.removeAll()
                    return copy
                }
                for fd in fds {
                    Darwin.shutdown(fd, SHUT_RDWR)
                    Darwin.close(fd)
                }
            }
        }

        let recorder = Recorder()
        defer {
            recorder.shutdownAll()
            Darwin.shutdown(listenFD, SHUT_RDWR)
        }

        let serverThread = Thread {
            while !recorder.lock.withLock({ recorder.stop }) {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                guard clientFD >= 0 else { break }
                DispatchQueue.global(qos: .userInitiated).async {
                    var keepOpenForEvents = false
                    defer {
                        if !keepOpenForEvents {
                            Darwin.close(clientFD)
                        }
                    }
                    while let frame = try? Nd7dWire.readControlFrame(fd: clientFD) {
                        guard let obj = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
                              let id = obj["id"] as? UInt64,
                              let method = obj["method"] as? String
                        else { break }
                        let host = obj["host"] as? String
                        switch method {
                        case "server.version":
                            let reply = #"{"id":\#(id),"result":{"version":"0.1.0-test","protocol_version":1,"pid":123}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        case "session.attach":
                            let reply = #"{"id":\#(id),"result":{"subscribed":true,"current_seq":1}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                            keepOpenForEvents = true
                            recorder.trackEventFD(clientFD)
                            return
                        case "session.list":
                            let reply = #"{"id":\#(id),"result":{"sessions":[]}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        case "host.list":
                            let reply = #"{"id":\#(id),"result":{"hosts":[]}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        case "session.reorder":
                            let params = obj["params"] as? [String: Any]
                            let sid = params?["session"] as? String ?? ""
                            let idx = params?["index"] as? Int ?? -1
                            recorder.append(RecordedReorder(host: host, session: sid, index: idx))
                            let reply = #"{"id":\#(id),"error":{"code":"method_not_found","message":"test stub"}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        default:
                            let reply = #"{"id":\#(id),"error":{"code":"method_not_found","message":"unknown"}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        }
                    }
                }
            }
        }
        serverThread.start()

        let backend = try Nd7dBackend(runDir: runDir, shellPath: "/bin/sh", autostart: false)
        defer { backend.disconnect() }

        func makeSession(_ id: String, host: String?) -> Session {
            let blockID = BlockID(rawValue: "block:\(id)")
            let block = Block(id: blockID, label: id, workingDirectory: "/tmp", program: .shell)
            let window = Window(
                id: WindowID(rawValue: "window:\(id)"),
                label: id,
                layout: .leaf(blockID),
                blocks: [blockID: block],
                focusedBlock: blockID
            )
            return Session(id: SessionID(rawValue: id), label: id, windows: [window], host: host)
        }

        let l0 = makeSession("session:L0", host: nil)
        let l1 = makeSession("session:L1", host: nil)
        let r0 = makeSession("session:R0", host: "remote-a")
        let r1 = makeSession("session:R1", host: "remote-a")
        let remoteInfo = RemoteHostInfo(
            name: "remote-a",
            sshTarget: "remote-a",
            state: .connected,
            transport: .quic,
            rttMs: 12,
            sessionCount: 2,
            blockCount: 2,
            os: "linux",
            arch: "x86_64",
            autoconnect: false,
            adHoc: false
        )

        // Case 1: Interleaved [L0, R0, R1, L1] — dragging local L0 to host-local index 1.
        backend.setSessionsForTesting([l0, r0, r1, l1], remoteHosts: [remoteInfo])
        backend.moveSession(l0.id, toIndex: 1)
        #expect(backend.sessions.map(\.id) == [l1.id, r0.id, r1.id, l0.id])
        #expect(recorder.snapshot() == [
            RecordedReorder(host: nil, session: l0.id.rawValue, index: 1),
        ])

        // Case 2: [L0, L1, R0, R1] — reordering remote R0 to host-local index 1.
        backend.setSessionsForTesting([l0, l1, r0, r1], remoteHosts: [remoteInfo])
        backend.moveSession(r0.id, toIndex: 1)
        #expect(backend.sessions.map(\.id) == [l0.id, l1.id, r1.id, r0.id])

        try await waitUntil(timeoutSeconds: 3.0) {
            recorder.snapshot().count == 2
        }
        #expect(recorder.snapshot() == [
            RecordedReorder(host: nil, session: l0.id.rawValue, index: 1),
            RecordedReorder(host: "remote-a", session: r0.id.rawValue, index: 1),
        ])
    }

    @Test func dataStreamEventCoalescerMergesConsecutiveOutputsAndPreservesFIFOOrdering() async throws {
        var batches: [[DataStreamEventCoalescer.Event]] = []
        let coalescer = DataStreamEventCoalescer(maxCoalescedBytes: 32) { events in
            batches.append(events)
        }

        let status = RemoteHostLinkStatus(
            state: "connected",
            host: "jupiter",
            transport: "quic",
            rttMs: 10,
            attempt: 0,
            message: nil
        )

        // Enqueue multiple frames before yielding @MainActor so they coalesce into one batch.
        coalescer.enqueue(.output(Data("\r\u{1B}[2K".utf8)))
        coalescer.enqueue(.output(Data("[restarting] 65%".utf8)))
        // Next chunk pushes past 32-byte cap -> starts a fresh `.output` entry in the same batch.
        coalescer.enqueue(.output(Data("01234567890123456789".utf8)))
        // Non-output events must never reorder relative to surrounding outputs.
        coalescer.enqueue(.snapshot(Data("SNAP".utf8)))
        coalescer.enqueue(.output(Data("after-1".utf8)))
        coalescer.enqueue(.output(Data("-2".utf8)))
        coalescer.enqueue(.linkStatus(status))
        coalescer.enqueue(.close)

        try await waitUntil(timeoutSeconds: 2.0) {
            !batches.isEmpty
        }

        #expect(batches.count == 1)
        #expect(batches[0] == [
            .output(Data("\r\u{1B}[2K[restarting] 65%".utf8)),
            .output(Data("01234567890123456789".utf8)),
            .snapshot(Data("SNAP".utf8)),
            .output(Data("after-1-2".utf8)),
            .linkStatus(status),
            .close,
        ])

        // Subsequent events after drain must schedule a new main-actor turn (no stranding).
        coalescer.enqueue(.output(Data("next-turn".utf8)))
        try await waitUntil(timeoutSeconds: 2.0) {
            batches.count == 2
        }
        #expect(batches[1] == [.output(Data("next-turn".utf8))])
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
