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

    @Test func splittingAZoomedPaneClearsZoom() throws {
        let (backend, window) = backendWithOneBlock()
        let first = window.layout.leaves[0]

        backend.toggleZoom(in: window.id)
        #expect(backend.sessions[0].windows[0].zoomedBlock == first)

        let second = try #require(backend.splitBlock(first, axis: .horizontal))
        let updated = backend.sessions[0].windows[0]
        #expect(updated.zoomedBlock == nil)
        #expect(updated.focusedBlock == second)
        #expect(updated.layout.leaves == [first, second])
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

    @Test func reordersSessionsMovesWindowsAcrossSessionsAndSwapsPanes() throws {
        let backend = makeBackend()
        let s1 = backend.createSession(label: "One", workingDirectory: "/tmp", program: .shell)
        let s2 = backend.createSession(label: "Two", workingDirectory: "/tmp", program: .shell)
        let s3 = backend.createSession(label: "Three", workingDirectory: "/tmp", program: .shell)

        backend.moveSession(s3, toIndex: 0)
        #expect(backend.sessions.map(\.id) == [s3, s1, s2])

        let w1 = try #require(backend.sessions[1].windows.first?.id)
        let w2 = try #require(backend.newWindow(in: s1, label: "Second", workingDirectory: "/tmp", program: .shell))
        backend.moveWindow(w2, toSession: s1, atIndex: 0)
        #expect(backend.sessions[1].windows.map(\.id) == [w2, w1])

        // Move w2 into s2 at index 0.
        let s2Orig = try #require(backend.sessions[2].windows.first?.id)
        backend.moveWindow(w2, toSession: s2, atIndex: 0)
        #expect(backend.sessions[2].windows.map(\.id) == [w2, s2Orig])
        #expect(backend.sessions[1].windows.map(\.id) == [w1])

        // Move last window out of s1 into s3 -> s1 is removed cleanly.
        backend.moveWindow(w1, toSession: s3, atIndex: nil)
        #expect(backend.sessions.map(\.id) == [s3, s2])
        #expect(backend.sessions[0].windows.map(\.id).last == w1)

        // Swap two split blocks in w1.
        let firstBlock = try #require(backend.sessions[0].windows.last?.layout.leaves.first)
        let secondBlock = try #require(backend.splitBlock(firstBlock, axis: .horizontal))
        #expect(backend.sessions[0].windows.last?.layout.leaves == [firstBlock, secondBlock])
        backend.swapBlocks(firstBlock, secondBlock, in: w1)
        #expect(backend.sessions[0].windows.last?.layout.leaves == [secondBlock, firstBlock])
    }

    @Test func tracksUntouchedInitialSessionAndStopsAllOnTeardown() throws {
        let (backend, window) = backendWithOneBlock()
        let block = try #require(window.layout.leaves.first)
        #expect(backend.isUntouchedInitialSession)

        // Splitting or opening a second window marks the session as modified.
        let splitBlock = try #require(backend.splitBlock(block, axis: .horizontal))
        #expect(!backend.isUntouchedInitialSession)
        backend.closeBlock(splitBlock)
        #expect(backend.isUntouchedInitialSession)

        // Any non-empty user input permanently marks the session as touched.
        backend.sendInput(Data("ls\n".utf8), to: block)
        #expect(!backend.isUntouchedInitialSession)

        // stopAll() tears down safely without crashing.
        backend.stopAll()
        #expect(!backend.isUntouchedInitialSession)
    }
}
