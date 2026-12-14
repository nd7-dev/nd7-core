import Foundation
import Testing

import Nd7CoreModel

@MainActor
struct LocalBackendTests {
    private let clock = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeBackend() -> LocalNd7Backend {
        LocalNd7Backend(now: { self.clock })
    }

    /// A backend holding one session with one window and one shell block.
    private func backendWithOneBlock() -> (LocalNd7Backend, Window) {
        let backend = makeBackend()
        backend.createSession(label: "Caffeine", workingDirectory: "/work", program: .claude)
        return (backend, backend.sessions[0].windows[0])
    }

    @Test func createsASessionWithOneFocusedBlock() throws {
        let (backend, window) = backendWithOneBlock()

        #expect(backend.sessions.count == 1)
        #expect(backend.sessions[0].label == "Caffeine")
        #expect(window.label == "Caffeine")
        #expect(window.layout.leaves.count == 1)
        #expect(window.focusedBlock == window.layout.leaves[0])

        let block = try #require(window.blocks[window.layout.leaves[0]])
        #expect(block.program == .claude)
        #expect(block.workingDirectory == "/work")
    }

    @Test func addsAWindowToASession() {
        let (backend, _) = backendWithOneBlock()
        let session = backend.sessions[0].id

        let window = backend.newWindow(
            in: session, label: "Rayan", workingDirectory: "/other", program: .shell
        )

        #expect(window != nil)
        #expect(backend.sessions[0].windows.count == 2)
        #expect(backend.sessions[0].windows[1].label == "Rayan")
    }

    @Test func refusesAWindowForASessionItDoesNotHold() {
        let backend = makeBackend()

        let window = backend.newWindow(
            in: SessionID(), label: "Rayan", workingDirectory: "/other", program: .shell
        )

        #expect(window == nil)
        #expect(backend.auditEntries.isEmpty)
    }

    @Test func splitsAPaneAndFocusesTheNewOne() throws {
        let (backend, window) = backendWithOneBlock()
        let first = window.layout.leaves[0]

        let second = try #require(backend.splitBlock(first, axis: .horizontal))
        let split = backend.sessions[0].windows[0]

        #expect(split.layout.leaves == [first, second])
        #expect(split.focusedBlock == second)
        #expect(split.blocks[second]?.workingDirectory == "/work")
        #expect(split.blocks[second]?.program == .shell)
    }

    @Test func closingAPaneLeavesItsSiblingBehind() throws {
        let (backend, window) = backendWithOneBlock()
        let first = window.layout.leaves[0]
        let second = try #require(backend.splitBlock(first, axis: .horizontal))

        backend.closeBlock(second)

        #expect(backend.sessions[0].windows[0].layout == .leaf(first))
        #expect(backend.sessions[0].windows[0].blocks.count == 1)
    }

    @Test func closingTheLastBlockClosesTheWindowAndTheSession() {
        let (backend, window) = backendWithOneBlock()

        backend.closeBlock(window.layout.leaves[0])

        #expect(backend.sessions.isEmpty)
    }

    @Test func closingTheLastBlockOfAWindowKeepsTheOtherWindows() {
        let (backend, window) = backendWithOneBlock()
        let session = backend.sessions[0].id
        backend.newWindow(in: session, label: "Rayan", workingDirectory: "/other", program: .shell)

        backend.closeBlock(window.layout.leaves[0])

        #expect(backend.sessions.count == 1)
        #expect(backend.sessions[0].windows.map(\.label) == ["Rayan"])
    }

    @Test func renamesAWindowAndABlock() {
        let (backend, window) = backendWithOneBlock()
        let block = window.layout.leaves[0]

        backend.setLabel("OCR Books", forWindow: window.id)
        backend.setLabel("claude — ocr", forBlock: block)

        #expect(backend.sessions[0].windows[0].label == "OCR Books")
        #expect(backend.sessions[0].windows[0].blocks[block]?.label == "claude — ocr")
    }

    @Test func movesTheFocusToAPaneAndToItsNeighbour() throws {
        let (backend, window) = backendWithOneBlock()
        let first = window.layout.leaves[0]
        let second = try #require(backend.splitBlock(first, axis: .horizontal))

        backend.focusBlock(first)
        #expect(backend.sessions[0].windows[0].focusedBlock == first)

        backend.moveFocus(.right, in: window.id)
        #expect(backend.sessions[0].windows[0].focusedBlock == second)

        backend.moveFocus(.up, in: window.id)
        #expect(backend.sessions[0].windows[0].focusedBlock == second)
    }

    @Test func zoomsTheFocusedPaneAndBackAgain() {
        let (backend, window) = backendWithOneBlock()
        let block = window.layout.leaves[0]

        backend.toggleZoom(in: window.id)
        #expect(backend.sessions[0].windows[0].zoomedBlock == block)

        backend.toggleZoom(in: window.id)
        #expect(backend.sessions[0].windows[0].zoomedBlock == nil)
    }

    @Test func movesADividerWithinItsLimits() {
        let (backend, window) = backendWithOneBlock()
        backend.splitBlock(window.layout.leaves[0], axis: .horizontal)
        let layout = backend.sessions[0].windows[0].layout
        guard case let .split(id: split, _, _, _, _) = layout else {
            Issue.record("the window should hold a split")
            return
        }

        backend.setRatio(0.95, ofSplit: split, in: window.id)

        guard case let .split(_, _, ratio, _, _) = backend.sessions[0].windows[0].layout else {
            Issue.record("the window should still hold a split")
            return
        }
        #expect(ratio == 0.9)
    }

    @Test func recordsWhatStartsAndWhatChanges() {
        let (backend, window) = backendWithOneBlock()
        let block = window.layout.leaves[0]

        #expect(backend.auditEntries.map(\.seq) == [1, 2])
        #expect(backend.auditEntries.map(\.kind) == [.apiCall, .spawn])
        #expect(backend.auditEntries[0].timestamp == clock)
        #expect(backend.auditEntries[0].fields["method"] == "create_session")

        let spawn = backend.auditEntries[1]
        #expect(spawn.fields["block"] == block.rawValue)
        #expect(spawn.fields["program"] == "claude")
        #expect(spawn.fields["cwd"] == "/work")
    }

    @Test func leavesTheLogAloneWhenOnlyTheViewChanges() {
        let (backend, window) = backendWithOneBlock()
        let before = backend.auditEntries.count

        backend.focusBlock(window.layout.leaves[0])
        backend.moveFocus(.right, in: window.id)
        backend.toggleZoom(in: window.id)
        backend.setRatio(0.3, ofSplit: SplitID(), in: window.id)
        backend.setLabel("zsh — ~/code", forBlock: window.layout.leaves[0])

        #expect(backend.auditEntries.count == before)
    }

    @Test func reportsPlainLocalShellsAsUnsandboxed() {
        let backend = makeBackend()

        #expect(!backend.isSandboxed)
    }
}
