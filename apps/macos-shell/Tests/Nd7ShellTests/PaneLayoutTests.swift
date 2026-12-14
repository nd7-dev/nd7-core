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
}
