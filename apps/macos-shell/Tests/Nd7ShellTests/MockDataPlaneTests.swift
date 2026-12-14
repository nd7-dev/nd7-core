import Foundation
import Testing

import Nd7CoreModel

@MainActor
struct MockDataPlaneTests {
    /// Collects everything one block prints.
    private final class Output {
        var data = Data()
        var text: String { String(decoding: data, as: UTF8.self) }
    }

    private func backendWithOneBlock(
        program: ProgramKind = .shell
    ) -> (MockNd7Backend, BlockID) {
        let backend = MockNd7Backend(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        backend.createSession(label: "Caffeine", workingDirectory: "/work", program: program)
        return (backend, backend.sessions[0].windows[0].layout.leaves[0])
    }

    private func subscribe(
        _ backend: MockNd7Backend, to block: BlockID
    ) -> (Output, OutputSubscription) {
        let output = Output()
        let subscription = backend.subscribeToOutput(of: block) { output.data.append($0) }
        return (output, subscription)
    }

    @Test func echoesInputBackAsOutput() {
        let (backend, block) = backendWithOneBlock()
        let (output, _) = subscribe(backend, to: block)

        backend.sendInput(Data("ls".utf8), to: block)

        #expect(output.text == "ls")
    }

    @Test func turnsEnterIntoACarriageReturnAndALineFeed() {
        let (backend, block) = backendWithOneBlock()
        let (output, _) = subscribe(backend, to: block)

        backend.sendInput(Data("a\r".utf8), to: block)

        #expect(output.text == "a\r\n")
    }

    @Test func aCancelledSubscriptionHearsNoMore() {
        let (backend, block) = backendWithOneBlock()
        let (output, subscription) = subscribe(backend, to: block)

        backend.sendInput(Data("before".utf8), to: block)
        subscription.cancel()
        backend.sendInput(Data("after".utf8), to: block)

        #expect(output.text == "before")
    }

    @Test func eachSubscriptionHearsOnlyItsOwnBlock() throws {
        let (backend, first) = backendWithOneBlock()
        let second = try #require(backend.splitBlock(first, axis: .horizontal))
        let (firstOutput, _) = subscribe(backend, to: first)
        let (secondOutput, _) = subscribe(backend, to: second)

        backend.sendInput(Data("x".utf8), to: second)

        #expect(firstOutput.text.isEmpty)
        #expect(secondOutput.text == "x")
    }

    @Test func ignoresInputForABlockItDoesNotHold() {
        let (backend, block) = backendWithOneBlock()
        let (output, _) = subscribe(backend, to: block)

        backend.sendInput(Data("x".utf8), to: BlockID())

        #expect(output.text.isEmpty)
    }

    @Test func remembersTheGridABlockReports() {
        let (backend, block) = backendWithOneBlock()

        backend.resizeBlock(block, to: GridSize(columns: 120, rows: 40))
        backend.resizeBlock(BlockID(), to: GridSize(columns: 1, rows: 1))

        #expect(backend.grids == [block: GridSize(columns: 120, rows: 40)])
    }

    @Test func keepsTypingOutOfTheAuditLog() {
        let (backend, block) = backendWithOneBlock()
        let before = backend.auditEntries.count

        backend.sendInput(Data("ls\r".utf8), to: block)
        backend.resizeBlock(block, to: GridSize(columns: 80, rows: 24))

        #expect(backend.auditEntries.count == before)
    }

    @Test func theSimulationPutsAgentBlocksToWorkAndLetsThemRest() {
        let (backend, agent) = backendWithOneBlock(program: .claude)

        backend.advanceSimulation()
        #expect(backend.sessions[0].windows[0].blocks[agent]?.activity == .busy)

        backend.advanceSimulation()
        #expect(backend.sessions[0].windows[0].blocks[agent]?.activity == .idle)
    }

    @Test func theSimulationLeavesShellBlocksAlone() {
        let (backend, shell) = backendWithOneBlock()

        backend.advanceSimulation()

        #expect(backend.sessions[0].windows[0].blocks[shell]?.activity == .idle)
    }

    @Test func aWorkingBlockPrintsAsTheSimulationRuns() {
        let (backend, agent) = backendWithOneBlock(program: .claude)
        let (output, _) = subscribe(backend, to: agent)

        backend.advanceSimulation()

        #expect(output.text.contains("working"))
    }

    @Test func seedsTheSessionsFromTheScreenshot() throws {
        let backend = MockNd7Backend()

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
