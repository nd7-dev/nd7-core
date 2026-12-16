import AppKit
import Foundation
import Testing

@testable import Nd7CoreModel
@testable import Nd7Shell
@testable import Nd7TerminalSurface

@MainActor
struct SessionCrudAndFoldingTests {
    @MainActor
    private final class StubSurface: TerminalSurface {
        let view = NSView()
        weak var delegate: (any TerminalSurfaceDelegate)?
        func feed(_ vtBytes: Data) {}
        func resize(pixelSize: CGSize, scale: CGFloat) {}
        func setFocus(_ focused: Bool) {}
        func applyAppearance(_ appearance: TerminalAppearance) {}
    }

    @MainActor
    private final class StubFactory: TerminalSurfaceFactory {
        func makeSurface(blockID: String, workingDirectory: String) -> any TerminalSurface {
            StubSurface()
        }
    }

    private func makeSettings() -> (AppSettings, UserDefaults, URL) {
        let suite = "aim.crud.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-crud-\(UUID().uuidString)/config.toml")
        return (AppSettings(defaults: defaults, configURL: missing), defaults, missing)
    }

    @Test func foldsUnfoldsPersistsAndAutoUnfoldsOnWindowSelect() {
        let (settings, defaults, missing) = makeSettings()
        let backend = LocalNd7Backend(shellPath: "/bin/sh")
        let s1 = backend.createSession(label: "Alpha", workingDirectory: "/tmp", program: .shell)
        let s2 = backend.createSession(label: "Beta", workingDirectory: "/tmp", program: .shell)
        let w1 = backend.sessions[0].windows[0].id
        let w2 = backend.sessions[1].windows[0].id

        let controller = MainWindowController(
            backend: backend, showing: w1, factory: StubFactory(), settings: settings
        )
        defer {
            controller.close()
            for block in backend.sessions.flatMap(\.windows).flatMap(\.layout.leaves) {
                backend.closeBlock(block)
            }
        }

        // Collapse all and verify persistence across a fresh AppSettings instance.
        #expect(controller.runQuickAction(id: "view.collapse_all_sessions"))
        #expect(settings.isSessionFolded(s1))
        #expect(settings.isSessionFolded(s2))

        let reloaded = AppSettings(defaults: defaults, configURL: missing)
        #expect(reloaded.isSessionFolded(s1))
        #expect(reloaded.isSessionFolded(s2))

        // Selecting a window inside folded s2 auto-unfolds s2 while keeping s1 folded.
        controller.show(w2)
        #expect(!settings.isSessionFolded(s2))
        #expect(settings.isSessionFolded(s1))

        // Toggle fold and expand all.
        #expect(controller.runQuickAction(id: "view.toggle_fold_session"))
        #expect(settings.isSessionFolded(s2))
        #expect(controller.runQuickAction(id: "view.expand_all_sessions"))
        #expect(!settings.isSessionFolded(s1))
        #expect(!settings.isSessionFolded(s2))
    }

    @Test func supportsLocalSessionAndWindowCrudAndConfirmationPredicate() {
        let (settings, _, _) = makeSettings()
        let backend = LocalNd7Backend(shellPath: "/bin/sh")
        let s1 = backend.createSession(label: "Alpha", workingDirectory: "/private/var/tmp", program: .shell)
        let w1 = backend.sessions[0].windows[0].id

        let controller = MainWindowController(
            backend: backend, showing: w1, factory: StubFactory(), settings: settings
        )
        defer {
            controller.close()
            for block in backend.sessions.flatMap(\.windows).flatMap(\.layout.leaves) {
                backend.closeBlock(block)
            }
        }

        // Rename session & window
        backend.renameSession(s1, label: "Backend Ops")
        #expect(backend.sessions[0].label == "Backend Ops")

        backend.setLabel("API Logs", forWindow: w1)
        #expect(backend.sessions[0].windows[0].label == "API Logs")

        // Duplicate window inherits label and CWD
        #expect(controller.runQuickAction(id: "windows.duplicate"))
        #expect(backend.sessions[0].windows.count == 2)
        let w2 = backend.sessions[0].windows[1]
        #expect(w2.label == "API Logs")
        #expect(w2.blocks[w2.layout.leaves[0]]?.workingDirectory == "/private/var/tmp")

        // Close confirmation predicate: live / multi-pane requires confirmation,
        // single exited pane does not.
        #expect(MainWindowController.sessionNeedsCloseConfirmation(backend.sessions[0]))
        let exitedBlock = Block(
            label: "done", workingDirectory: "/tmp", activity: .exited(code: 0)
        )
        let exitedSession = Session(
            label: "Old",
            windows: [Window(label: "Shell", layout: .leaf(exitedBlock.id), blocks: [exitedBlock.id: exitedBlock])]
        )
        #expect(!MainWindowController.sessionNeedsCloseConfirmation(exitedSession))

        // Close window & destroy session
        backend.closeWindow(w2.id, in: s1)
        #expect(backend.sessions[0].windows.count == 1)

        let s2 = backend.createSession(label: "Temp", workingDirectory: "/tmp", program: .shell)
        #expect(backend.sessions.count == 2)
        backend.destroySession(s2)
        #expect(backend.sessions.count == 1)
    }

    @Test func nd7dBackendRenameCloseDestroyAndLiveExternalRenameSync() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let resolvedBin = try #require(
            Nd7dLocator.findDaemonBinary(currentDirectoryURL: repoRoot),
            "aimd binary not found; build aimd first"
        )

        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let runDir = URL(fileURLWithPath: "/tmp/nd7crud-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer {
            let sock = Nd7dLocator.ownerSocketURL(runDir: runDir).path
            if let client = try? Nd7dControlClient(socketPath: sock) {
                struct StopResult: Decodable { let stopped: Bool }
                let _: StopResult? = try? client.call("server.stop", params: Nd7dEmptyParams())
                client.close()
            }
            try? FileManager.default.removeItem(at: runDir)
        }

        _ = try Nd7dLocator.ensureDaemonRunning(
            runDir: runDir,
            timeoutSeconds: 5.0,
            environment: ProcessInfo.processInfo.environment.merging(["AIMD_BIN": resolvedBin.path]) { _, new in new }
        )

        let backend = try Nd7dBackend(runDir: runDir, shellPath: "/bin/sh", autostart: false)
        defer { backend.disconnect() }

        let sid = backend.createSession(label: "Initial", workingDirectory: "/tmp", program: .shell)
        #expect(backend.sessions.count == 1)

        // Rename session via `session.set_label` RPC.
        backend.renameSession(sid, label: "Renamed-UI")
        #expect(backend.sessions[0].label == "Renamed-UI")

        // Rename window (gracefully handles `window.set_label` or fallback).
        let w1 = try #require(backend.sessions[0].windows.first?.id)
        backend.setLabel("Editor", forWindow: w1)
        #expect(backend.sessions[0].windows[0].label == "Editor")

        // External CLI / agent rename via raw `session.set_label` syncs live via `session.updated`!
        let cli = try Nd7dControlClient(socketPath: Nd7dLocator.ownerSocketURL(runDir: runDir).path)
        defer { cli.close() }
        struct RenameParams: Encodable {
            let session: String
            let label: String
        }
        let _: Nd7dSessionView = try cli.call(
            "session.set_label", params: RenameParams(session: sid.rawValue, label: "Renamed-By-Agent")
        )
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline && backend.sessions.first?.label != "Renamed-By-Agent" {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(backend.sessions.first?.label == "Renamed-By-Agent")

        // Add a second window, close it via `session.close_window`, then destroy session via `session.destroy`.
        let w2 = try #require(backend.newWindow(in: sid, label: "Logs", workingDirectory: "/tmp", program: .shell))
        #expect(backend.sessions[0].windows.count == 2)
        backend.closeWindow(w2, in: sid)
        #expect(backend.sessions[0].windows.count == 1)

        backend.destroySession(sid)
        #expect(backend.sessions.isEmpty)
    }
}
