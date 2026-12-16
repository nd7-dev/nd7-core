import Darwin
import Foundation
import Testing

@testable import Nd7CoreModel

/// The data plane with a real process on the end of it. Every test runs
/// `/bin/sh`, which starts in milliseconds and leaves when it is told to.
@MainActor
struct LocalDataPlaneTests {
    /// Collects everything one block prints.
    private final class Output {
        var data = Data()
        var text: String { String(decoding: data, as: UTF8.self) }
    }

    /// A clock the test winds itself, so output can be stamped a second and
    /// a half apart without the test waiting that long.
    private final class TestClock {
        var now = Date()
    }

    /// Holds the work the backend wants run once a block falls quiet, until
    /// the test asks for it.
    private final class Quiet {
        var work: (@Sendable @MainActor () -> Void)?

        @MainActor func run() {
            let pending = work
            work = nil
            pending?()
        }
    }

    /// Nothing runs the quiet work unless a test says what to do with it, so
    /// no stray timer outlives a test that is not about activity.
    private func backendWithOneBlock(
        workingDirectory: String = "/tmp",
        now: @escaping () -> Date = Date.init,
        afterDelay: @escaping @MainActor (
            TimeInterval, @escaping @Sendable @MainActor () -> Void
        ) -> Void = { _, _ in }
    ) -> (LocalNd7Backend, BlockID) {
        let backend = LocalNd7Backend(now: now, shellPath: "/bin/sh", afterDelay: afterDelay)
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
        let deadline = Date().addingTimeInterval(5)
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

        // Closing reaps the process asynchronously off the main actor so not
        // even a zombie answers for it.
        await waitFor("the shell to be reaped") { kill(pid, 0) == -1 }
    }

    @Test func stoppingAProcessThatIgnoresSighupDoesNotBlockMainActorAndReapsIt() async throws {
        let pty = PtyProcess()
        let output = Output()
        pty.onOutput = { output.data.append($0) }
        try pty.start(
            executable: "/bin/sh",
            arguments: ["-c", "trap '' HUP; echo pid-$$; while true; do sleep 1; done"],
            directory: "/tmp",
            grid: GridSize(columns: 80, rows: 24)
        )
        await waitFor("trapping child to print pid") { shellPid(in: output.text) != nil }
        let pid = try #require(shellPid(in: output.text))

        let start = Date()
        pty.stop()
        let elapsed = Date().timeIntervalSince(start)
        // stop() must return immediately without blocking @MainActor in waitpid.
        #expect(elapsed < 0.2)

        // Escalation to SIGKILL reaps the process cleanly in the background.
        await waitFor("trapping child to be killed and reaped") { kill(pid, 0) == -1 }
    }

    @Test func deallocatingPtyProcessWithoutStopTerminatesAndReapsChild() async throws {
        let output = Output()
        var pty: PtyProcess? = PtyProcess()
        pty?.onOutput = { output.data.append($0) }
        try pty?.start(
            executable: "/bin/sh",
            arguments: ["-c", "echo pid-$$; sleep 30"],
            directory: "/tmp",
            grid: GridSize(columns: 80, rows: 24)
        )
        await waitFor("child to print pid") { shellPid(in: output.text) != nil }
        let pid = try #require(shellPid(in: output.text))

        // Drop the last strong reference without calling stop().
        pty = nil

        await waitFor("deallocated pty child to be reaped") { kill(pid, 0) == -1 }
    }

    @Test func aShellThatExitsCleanlyClosesItsBlock() async {
        let (backend, block) = backendWithOneBlock()
        subscribe(backend, to: block)

        backend.sendInput(Data("exit 0\n".utf8), to: block)

        await waitFor("the block to close on clean exit") {
            backend.sessions.isEmpty
        }
    }

    @Test func anInteractiveShellExitingAfterFailedCommandOrSigintClosesItsBlock() async {
        let (backend, block) = backendWithOneBlock()
        subscribe(backend, to: block)

        // Simulates `curl ...` + `^C` ($? = 130) followed by bare `exit`.
        backend.sendInput(Data("sh -c 'exit 130'; exit\n".utf8), to: block)

        await waitFor("the interactive shell block to close after exit 130") {
            backend.sessions.isEmpty
        }
    }

    @Test func aShellThatExitsLeavesItsCodeOnTheBlockWhenAutoCloseIsDisabled() async {
        let (backend, block) = backendWithOneBlock()
        backend.closeOnCleanExit = false
        subscribe(backend, to: block)
        defer { backend.closeBlock(block) }

        backend.sendInput(Data("exit 7\n".utf8), to: block)

        await waitFor("the block to be marked exited") {
            backend.sessions.first?.windows.first?.blocks[block]?.activity == .exited(code: 7)
        }
    }

    @Test func aBlockWhoseShellExitedDoesNotStartAnother() async throws {
        let (backend, block) = backendWithOneBlock()
        backend.closeOnCleanExit = false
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

    // MARK: - Working or waiting

    /// What the workspace says the block is doing.
    private func activity(of block: BlockID, in backend: LocalNd7Backend) -> ActivityState? {
        backend.sessions.first?.windows.first?.blocks[block]?.activity
    }

    /// A shell prints a prompt as it starts, which marks its block busy.
    /// Winds the clock past the quiet period and runs the work waiting on
    /// it, so the test proper begins with an idle block.
    private func settle(
        _ backend: LocalNd7Backend, _ block: BlockID, clock: TestClock, quiet: Quiet
    ) async {
        await waitFor("the starting shell to print") {
            self.activity(of: block, in: backend) == .busy
        }
        clock.now += 2
        quiet.run()
    }

    /// Raised when the workspace changes.
    @MainActor private final class Flag {
        var raised = false
    }

    @Test func marksABlockBusyWhenItsShellPrintsOnItsOwn() async {
        let clock = TestClock()
        let quiet = Quiet()
        let (backend, block) = backendWithOneBlock(
            now: { clock.now }, afterDelay: { _, work in quiet.work = work }
        )
        let output = subscribe(backend, to: block)
        defer { backend.closeBlock(block) }
        await settle(backend, block, clock: clock, quiet: quiet)

        let echoed = output.data.count
        backend.sendInput(Data("sleep 0.4; echo hi\n".utf8), to: block)
        await waitFor("the terminal to echo the command") { output.data.count > echoed }

        // The echo came back on the same tick as the keystrokes, so it left
        // the block alone; what the shell prints half a second later does
        // not.
        #expect(activity(of: block, in: backend) == .idle)
        clock.now += 1
        await waitFor("the block to go busy") {
            self.activity(of: block, in: backend) == .busy
        }
    }

    @Test func leavesABlockIdleWhileTheTerminalOnlyEchoesTyping() async {
        let clock = TestClock()
        let quiet = Quiet()
        let (backend, block) = backendWithOneBlock(
            now: { clock.now }, afterDelay: { _, work in quiet.work = work }
        )
        let output = subscribe(backend, to: block)
        defer { backend.closeBlock(block) }
        await settle(backend, block, clock: clock, quiet: quiet)

        let before = output.data.count
        backend.sendInput(Data("x".utf8), to: block)
        await waitFor("the terminal to echo the keystroke") { output.data.count > before }

        #expect(activity(of: block, in: backend) == .idle)
    }

    @Test func putsABlockBackToIdleOnceTheQuietPeriodHasPassed() async {
        let clock = TestClock()
        let quiet = Quiet()
        let (backend, block) = backendWithOneBlock(
            now: { clock.now }, afterDelay: { _, work in quiet.work = work }
        )
        subscribe(backend, to: block)
        defer { backend.closeBlock(block) }

        // The prompt the shell prints as it starts is the output under test.
        await settle(backend, block, clock: clock, quiet: quiet)

        #expect(activity(of: block, in: backend) == .idle)
    }

    @Test func leavesAnExitedBlockExited() async {
        let clock = TestClock()
        let quiet = Quiet()
        let (backend, block) = backendWithOneBlock(
            now: { clock.now }, afterDelay: { _, work in quiet.work = work }
        )
        backend.closeOnCleanExit = false
        let output = subscribe(backend, to: block)
        defer { backend.closeBlock(block) }
        await settle(backend, block, clock: clock, quiet: quiet)

        let echoed = output.data.count
        backend.sendInput(Data("sleep 0.4; echo bye; exit 7\n".utf8), to: block)
        await waitFor("the terminal to echo the command") { output.data.count > echoed }
        clock.now += 1
        await waitFor("the shell to exit") {
            self.activity(of: block, in: backend) == .exited(code: 7)
        }

        // `bye` marked the block busy, so work is waiting on the clock.
        #expect(quiet.work != nil)
        clock.now += 2
        quiet.run()

        #expect(activity(of: block, in: backend) == .exited(code: 7))
    }

    @Test func leavesTheWorkspaceAloneWhileABlockStaysBusy() async {
        let clock = TestClock()
        let quiet = Quiet()
        let (backend, block) = backendWithOneBlock(
            now: { clock.now }, afterDelay: { _, work in quiet.work = work }
        )
        let output = subscribe(backend, to: block)
        defer { backend.closeBlock(block) }
        await settle(backend, block, clock: clock, quiet: quiet)

        var seen = output.data.count
        backend.sendInput(Data("sleep 0.4; echo one\n".utf8), to: block)
        await waitFor("the terminal to echo the command") { output.data.count > seen }
        clock.now += 1
        await waitFor("the block to go busy") {
            self.activity(of: block, in: backend) == .busy
        }

        let changed = Flag()
        withObservationTracking {
            _ = backend.sessions
        } onChange: {
            MainActor.assumeIsolated { changed.raised = true }
        }

        seen = output.data.count
        backend.sendInput(Data("sleep 0.4; echo two\n".utf8), to: block)
        await waitFor("the terminal to echo the second command") { output.data.count > seen }
        seen = output.data.count
        clock.now += 1
        await waitFor("the shell to print again") { output.data.count > seen }

        #expect(changed.raised == false)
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

    @Test func ptyFDControllerCancelsReaderImmediatelyOnEOFAndClosesFDExactlyOnce() async throws {
        var fds: [Int32] = [-1, -1]
        #expect(Darwin.pipe(&fds) == 0)
        let readFD = fds[0]
        let writeFD = fds[1]

        let queue = DispatchQueue(label: "dev.nd7.pty.eof.test")
        let controller = PtyProcess.FDController(fd: readFD, queue: queue)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            func get() -> Int { lock.withLock { value } }
        }
        let eofCount = Counter()

        controller.start(
            onOutput: { _ in },
            onEOF: {
                eofCount.increment()
            }
        )

        // Close write end to trigger level-triggered EOF on readFD without calling controller.close().
        Darwin.close(writeFD)
        await waitFor("first EOF notification") { eofCount.get() >= 1 }

        // Wait while intentionally NOT closing controller — reader must already be cancelled so it never spins.
        try await Task.sleep(for: .milliseconds(80))
        #expect(eofCount.get() == 1)
        #expect(controller.descriptorCloseCountForTesting() == 0)

        // Now close() must close the descriptor cleanly exactly once (even if called twice).
        controller.close()
        controller.close()
        try await Task.sleep(for: .milliseconds(20))
        #expect(controller.descriptorCloseCountForTesting() == 1)
    }
}
