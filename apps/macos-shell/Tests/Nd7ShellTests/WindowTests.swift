import Testing

import Nd7CoreModel

struct WindowTests {
    private let a = BlockID()
    private let b = BlockID()

    /// Two terminals side by side, the first one focused.
    private func makeWindow(zoomed: BlockID? = nil) -> Window {
        Window(
            label: "Caffeine",
            layout: .split(
                id: SplitID(), axis: .horizontal, ratio: 0.5, first: .leaf(a), second: .leaf(b)
            ),
            blocks: [a: block(a, "left"), b: block(b, "right")],
            focusedBlock: a,
            zoomedBlock: zoomed
        )
    }

    private func block(_ id: BlockID, _ label: String) -> Block {
        Block(id: id, flavor: .terminal, label: label, workingDirectory: "/tmp")
    }

    @Test func closingABlockTakesItOutOfTheLayoutAndTheBlocks() throws {
        let window = try #require(makeWindow().closing(b))

        #expect(window.layout == .leaf(a))
        #expect(Array(window.blocks.keys) == [a])
    }

    @Test func closingTheZoomedBlockClearsTheZoom() throws {
        let window = try #require(makeWindow(zoomed: b).closing(b))

        #expect(window.zoomedBlock == nil)
    }

    @Test func closingAnotherBlockLeavesTheZoomAlone() throws {
        let window = try #require(makeWindow(zoomed: b).closing(a))

        #expect(window.zoomedBlock == b)
    }

    @Test func closingTheFocusedBlockMovesTheFocus() throws {
        let window = try #require(makeWindow().closing(a))

        #expect(window.focusedBlock == b)
    }

    @Test func closingTheLastBlockLeavesNoWindow() {
        let window = Window(
            label: "Rayan",
            layout: .leaf(a),
            blocks: [a: block(a, "only")],
            focusedBlock: a,
            zoomedBlock: a
        )

        #expect(window.closing(a) == nil)
    }
}
