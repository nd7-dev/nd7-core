import Darwin
import Foundation
import Testing

import Nd7CoreModel

/// The data plane with a real process on the end of it. Every test runs
/// `/bin/sh`, which starts in milliseconds and leaves when it is told to.
@MainActor
struct LocalDataPlaneTests {
    /// Collects everything one block prints.
    private final class Output {
        var data = Data()
        var text: String { String(decoding: data, as: UTF8.self) }
    }

    private func backendWithOneBlock(
        workingDirectory: String = "/tmp"
    ) -> (LocalNd7Backend, BlockID) {
        let backend = LocalNd7Backend(shellPath: "/bin/sh")
        backend.createSession(
            label: "Caffeine", workingDirectory: workingDirectory, program: .shell
        )
        return (backend, backend.sessions[0].windows[0].layout.leaves[0])
    }

    /// Subscribes, which is also what starts the block's shell. The backend
    /// holds the subscription until the test's backend goes.
    @discardableResult
    private func subscribe(_ backend: LocalNd7Backend, to block: BlockID) -> Output {
        let output = Output()
        _ = backend.subscribeToOutput(of: block) { output.data.append($0) }
        return output
    }

    /// Waits for a shell to get somewhere, and fails the test when it does
    /// not: a lost process must never hang the suite.
    private func waitFor(_ what: String, until ready: () -> Bool) async {
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            if ready() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out waiting for \(what)")
    }

    /// A directory of its own, for a test that watches the file system.
    private func temporaryDirectory() throws -> String {
        let path = NSTemporaryDirectory() + "nd7-data-plane-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        return path
    }

    /// The process id the shell printed. The terminal echoes `pid-$$` back
    /// unexpanded, so only a run of digits is the shell answering.
    private func shellPid(in text: String) -> pid_t? {
        guard let match = text.range(of: "pid-[0-9]+", options: .regularExpression) else {
            return nil
        }
        return pid_t(text[match].dropFirst("pid-".count))
    }

    @Test func handsTheShellsOutputToASubscriber() async {
        let (backend, block) = backendWithOneBlock()
        let output = subscribe(backend, to: block)
        defer { backend.closeBlock(block) }

        // The terminal echoes the keystrokes back as well, so the test asks
        // for something only the shell itself can produce.
        backend.sendInput(Data("echo mark-$((2 + 3))\n".utf8), to: block)

        await waitFor("the shell to print") { output.text.contains("mark-5") }
    }

    @Test func sendsWhatTheUserTypesToTheShell() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let (backend, block) = backendWithOneBlock(workingDirectory: directory)
        subscribe(backend, to: block)
        defer { backend.closeBlock(block) }

        backend.sendInput(Data(": > typed\n".utf8), to: block)

        await waitFor("the shell to act on what it was sent") {
            FileManager.default.fileExists(atPath: directory + "/typed")
        }
    }

    @Test func startsTheShellInTheBlocksDirectory() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let (backend, block) = backendWithOneBlock(workingDirectory: directory)
        let output = subscribe(backend, to: block)
        defer { backend.closeBlock(block) }

        backend.sendInput(Data("pwd\n".utf8), to: block)

        // `pwd` answers with the path the kernel holds, symlinks resolved.
        let resolved = URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        await waitFor("the shell to print its directory") { output.text.contains(resolved) }
    }

    @Test func startsAtHomeWhenTheBlocksDirectoryIsNotThere() async {
        let (backend, block) = backendWithOneBlock(workingDirectory: "/nd7-no-such-directory")
        let output = subscribe(backend, to: block)
        defer { backend.closeBlock(block) }

        backend.sendInput(Data("pwd\n".utf8), to: block)

        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        await waitFor("the shell to print the home directory") { output.text.contains(home) }
    }

    @Test func startsTheShellAtTheGridTheTerminalAlreadyReported() async {
        let (backend, block) = backendWithOneBlock()
        backend.resizeBlock(block, to: GridSize(columns: 120, rows: 40))
        let output = subscribe(backend, to: block)
        defer { backend.closeBlock(block) }

        backend.sendInput(Data("stty size\n".utf8), to: block)

        await waitFor("the shell to report its size") { output.text.contains("40 120") }
    }

    @Test func closingABlockKillsItsShell() async throws {
        let (backend, block) = backendWithOneBlock()
        let output = subscribe(backend, to: block)

        backend.sendInput(Data("echo pid-$$\n".utf8), to: block)
        await waitFor("the shell to name itself") { shellPid(in: output.text) != nil }
        let pid = try #require(shellPid(in: output.text))

        backend.closeBlock(block)

        // Closing reaps the process too, so not even a zombie answers for it.
        #expect(kill(pid, 0) == -1)
    }

    @Test func aShellThatExitsLeavesItsCodeOnTheBlock() async {
        let (backend, block) = backendWithOneBlock()
        subscribe(backend, to: block)
        defer { backend.closeBlock(block) }

        backend.sendInput(Data("exit 7\n".utf8), to: block)

        await waitFor("the block to be marked exited") {
            backend.sessions.first?.windows.first?.blocks[block]?.activity == .exited(code: 7)
        }
    }

    @Test func aBlockWhoseShellExitedDoesNotStartAnother() async throws {
        let (backend, block) = backendWithOneBlock()
        subscribe(backend, to: block)
        defer { backend.closeBlock(block) }
        backend.sendInput(Data("exit 7\n".utf8), to: block)
        await waitFor("the block to be marked exited") {
            backend.sessions.first?.windows.first?.blocks[block]?.activity == .exited(code: 7)
        }

        let later = subscribe(backend, to: block)
        backend.sendInput(Data("echo again\n".utf8), to: block)
        try await Task.sleep(for: .milliseconds(100))

        #expect(later.data.isEmpty)
    }

    @Test func remembersTheGridABlockReports() {
        let (backend, block) = backendWithOneBlock()

        backend.resizeBlock(block, to: GridSize(columns: 120, rows: 40))
        backend.resizeBlock(BlockID(), to: GridSize(columns: 1, rows: 1))

        #expect(backend.grids == [block: GridSize(columns: 120, rows: 40)])
    }

    @Test func keepsTypingOutOfTheAuditLog() {
        let (backend, block) = backendWithOneBlock()
        subscribe(backend, to: block)
        defer { backend.closeBlock(block) }
        let before = backend.auditEntries.count

        backend.sendInput(Data("ls\r".utf8), to: block)
        backend.resizeBlock(block, to: GridSize(columns: 80, rows: 24))

        #expect(backend.auditEntries.count == before)
    }

    @Test func seedsTheSessionsFromTheScreenshot() throws {
        let backend = LocalNd7Backend()

        backend.seedSampleWorkspace()

        #expect(backend.sessions.map(\.label) == [
            "play-store-seo", "ND7", "Adjust", "nd7-render-s2",
        ])
        #expect(backend.sessions[0].windows.map(\.label) == [
            "Caffeine", "Rayan", "New Stickers", "OCR Books", "QBank Viewer",
        ])
        #expect(backend.sessions[1].windows.map(\.label) == ["Gemini"])
        #expect(backend.sessions[2].windows.map(\.label) == ["Deeplinking Thread #1"])
        #expect(backend.sessions[3].windows.map(\.label) == ["agy-s2"])

        let caffeine = backend.sessions[0].windows[0]
        #expect(caffeine.layout.leaves.count == 3)
        #expect(caffeine.focusedBlock == caffeine.layout.leaves[0])
        #expect(caffeine.blocks[caffeine.layout.leaves[0]]?.program == .claude)
    }
}
