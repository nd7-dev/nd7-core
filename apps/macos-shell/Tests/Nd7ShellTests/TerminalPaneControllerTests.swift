import AppKit
import Foundation
import Testing

import Nd7CoreModel
import Nd7Shell
import Nd7TerminalSurface

/// A surface that draws nothing and remembers what it was handed.
@MainActor
private final class FakeSurface: TerminalSurface {
    let view = NSView()
    weak var delegate: (any TerminalSurfaceDelegate)?

    var shown = Data()
    var text: String { String(decoding: shown, as: UTF8.self) }
    var focused = false

    func feed(_ vtBytes: Data) { shown.append(vtBytes) }
    func resize(pixelSize: CGSize, scale: CGFloat) {}
    func setFocus(_ focused: Bool) { self.focused = focused }
    func applyAppearance(_ appearance: TerminalAppearance) {}
}

@MainActor
private final class FakeSurfaceFactory: TerminalSurfaceFactory {
    let surface = FakeSurface()

    func makeSurface(blockID: String, workingDirectory: String) -> any TerminalSurface {
        surface
    }
}

/// The pane with a real `/bin/sh` behind it, as the data plane tests run one.
@MainActor
struct TerminalPaneControllerTests {
    private struct Pane {
        let backend: LocalNd7Backend
        let block: BlockID
        let surface: FakeSurface
        let controller: TerminalPaneController
    }

    /// A session with one block, and a pane bound to it. Making the pane
    /// subscribes, which is what starts the shell.
    private func makePane(workingDirectory: String = "/tmp") -> Pane {
        let backend = LocalNd7Backend(shellPath: "/bin/sh")
        backend.createSession(
            label: "Caffeine", workingDirectory: workingDirectory, program: .shell
        )
        let block = backend.sessions[0].windows[0].layout.leaves[0]
        let factory = FakeSurfaceFactory()
        return Pane(
            backend: backend,
            block: block,
            surface: factory.surface,
            controller: TerminalPaneController(backend: backend, block: block, factory: factory)
        )
    }

    /// Waits for the shell to get somewhere, and fails the test when it does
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
        let path = NSTemporaryDirectory() + "nd7-pane-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        return path
    }

    @Test func showsWhatTheShellPrints() async {
        let pane = makePane()
        defer { pane.controller.close(); pane.backend.closeBlock(pane.block) }

        pane.backend.sendInput(Data("echo mark-$((2 + 3))\n".utf8), to: pane.block)

        await waitFor("the shell to print") { pane.surface.text.contains("mark-5") }
    }

    @Test func sendsWhatTheSurfaceTypesToTheShell() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let pane = makePane(workingDirectory: directory)
        defer { pane.controller.close(); pane.backend.closeBlock(pane.block) }

        pane.surface.delegate?.surface(pane.surface, didProduceInput: Data(": > typed\n".utf8))

        await waitFor("the shell to act on what it was sent") {
            FileManager.default.fileExists(atPath: directory + "/typed")
        }
    }

    @Test func reportsTheGridTheSurfaceSettlesOn() {
        let pane = makePane()
        defer { pane.controller.close(); pane.backend.closeBlock(pane.block) }

        pane.surface.delegate?.surface(pane.surface, didResizeGridToColumns: 120, rows: 40)

        #expect(pane.backend.grids == [pane.block: GridSize(columns: 120, rows: 40)])
    }

    @Test func renamesTheBlockWhenTheTerminalChangesItsTitle() {
        let pane = makePane()
        defer { pane.controller.close(); pane.backend.closeBlock(pane.block) }

        pane.surface.delegate?.surface(pane.surface, didChangeTitle: "vim README.md")

        let block = pane.backend.sessions[0].windows[0].blocks[pane.block]
        #expect(block?.label == "vim README.md")
    }

    @Test func takesTheFocusForItsBlock() {
        let pane = makePane()
        defer { pane.controller.close(); pane.backend.closeBlock(pane.block) }
        pane.backend.splitBlock(pane.block, axis: .horizontal)

        pane.controller.setFocus(true)

        #expect(pane.surface.focused)
        #expect(pane.backend.sessions[0].windows[0].focusedBlock == pane.block)
    }

    @Test func showsNothingMoreOnceItCloses() async throws {
        let pane = makePane()
        defer { pane.backend.closeBlock(pane.block) }
        pane.backend.sendInput(Data("echo before\n".utf8), to: pane.block)
        await waitFor("the shell to print") { pane.surface.text.contains("before") }

        pane.controller.close()
        let seen = pane.surface.shown.count
        pane.backend.sendInput(Data("echo after\n".utf8), to: pane.block)
        try await Task.sleep(for: .milliseconds(100))

        #expect(pane.surface.shown.count == seen)
    }
}
