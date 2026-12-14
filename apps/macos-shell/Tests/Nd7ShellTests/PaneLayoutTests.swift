import CoreGraphics
import Testing

import Nd7CoreModel
import Nd7Shell

/// Where the split tree's frames land in a view, where y grows upward.
@MainActor
struct PaneLayoutTests {
    private let left = BlockID()
    private let right = BlockID()
    private let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)

    private func split(_ axis: SplitAxis, ratio: Double = 0.5) -> SplitNode {
        .split(id: SplitID(), axis: axis, ratio: ratio, first: .leaf(left), second: .leaf(right))
    }

    @Test func givesOnePaneTheWholeView() {
        let frames = PaneLayoutView.paneFrames(of: .leaf(left), in: bounds, gap: 0)

        #expect(frames == [left: bounds])
    }

    @Test func putsTheFirstPaneOfAHorizontalSplitOnTheLeft() {
        let frames = PaneLayoutView.paneFrames(of: split(.horizontal), in: bounds, gap: 0)

        #expect(frames[left] == CGRect(x: 0, y: 0, width: 200, height: 200))
        #expect(frames[right] == CGRect(x: 200, y: 0, width: 200, height: 200))
    }

    /// The tree counts y downward, so its first child is the top pane, which
    /// in the view is the one with the higher y.
    @Test func putsTheFirstPaneOfAVerticalSplitOnTop() {
        let frames = PaneLayoutView.paneFrames(of: split(.vertical, ratio: 0.25), in: bounds, gap: 0)

        #expect(frames[left] == CGRect(x: 0, y: 150, width: 400, height: 50))
        #expect(frames[right] == CGRect(x: 0, y: 0, width: 400, height: 150))
    }

    @Test func leavesAGapBetweenPanesAndHalfOfItAtTheEdge() {
        let frames = PaneLayoutView.paneFrames(of: split(.horizontal), in: bounds, gap: 4)

        #expect(frames[left] == CGRect(x: 2, y: 2, width: 196, height: 196))
        #expect(frames[right] == CGRect(x: 202, y: 2, width: 196, height: 196))
    }

    @Test func zoomsToOneLeafWhenAZoomedBlockIsPresent() {
        let tree = split(.horizontal)

        #expect(PaneLayoutView.effectiveLayout(of: tree, zoomed: right) == .leaf(right))
        #expect(PaneLayoutView.effectiveLayout(of: tree, zoomed: nil) == tree)
        #expect(PaneLayoutView.effectiveLayout(of: tree, zoomed: BlockID()) == tree)
    }

    @Test func placesDividersAlongBothHorizontalAndVerticalSplits() {
        let bottom = BlockID()
        let innerSplit = SplitID()
        let outerSplit = SplitID()
        let tree = SplitNode.split(
            id: outerSplit,
            axis: .horizontal,
            ratio: 0.5,
            first: .leaf(left),
            second: .split(
                id: innerSplit,
                axis: .vertical,
                ratio: 0.25,
                first: .leaf(right),
                second: .leaf(bottom)
            )
        )

        let dividers = PaneLayoutView.dividers(of: tree, in: bounds, thickness: 8)
        #expect(dividers.count == 2)

        #expect(dividers[0].splitID == outerSplit)
        #expect(dividers[0].axis == .horizontal)
        #expect(dividers[0].frame == CGRect(x: 196, y: 0, width: 8, height: 200))
        #expect(dividers[0].parentFrame == bounds)

        // The vertical split sits 25% down from the top (y = 150 in AppKit coords).
        #expect(dividers[1].splitID == innerSplit)
        #expect(dividers[1].axis == .vertical)
        #expect(dividers[1].frame == CGRect(x: 200, y: 146, width: 200, height: 8))
        #expect(dividers[1].parentFrame == CGRect(x: 200, y: 0, width: 200, height: 200))
    }

    @Test func mapsDragPointsToClampedRatios() {
        let rect = CGRect(x: 100, y: 50, width: 400, height: 200)

        #expect(PaneLayoutView.ratio(for: CGPoint(x: 300, y: 100), along: .horizontal, in: rect) == 0.5)
        #expect(PaneLayoutView.ratio(for: CGPoint(x: 50, y: 100), along: .horizontal, in: rect) == 0.1)
        #expect(PaneLayoutView.ratio(for: CGPoint(x: 600, y: 100), along: .horizontal, in: rect) == 0.9)

        // AppKit y grows upward: top edge (y = 250) is ratio 0 -> clamped to 0.1,
        // quarter from top (y = 200) is ratio 0.25.
        #expect(PaneLayoutView.ratio(for: CGPoint(x: 200, y: 200), along: .vertical, in: rect) == 0.25)
        #expect(PaneLayoutView.ratio(for: CGPoint(x: 200, y: 260), along: .vertical, in: rect) == 0.1)
        #expect(PaneLayoutView.ratio(for: CGPoint(x: 200, y: 40), along: .vertical, in: rect) == 0.9)
    }
}
