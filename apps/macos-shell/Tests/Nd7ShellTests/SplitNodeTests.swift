import CoreGraphics
import Testing

import Nd7CoreModel

struct SplitNodeTests {
    private let a = BlockID()
    private let b = BlockID()
    private let c = BlockID()
    private let outer = SplitID()

    /// `a` beside a stack of `b` over `c`.
    private var tree: SplitNode {
        .split(
            id: outer,
            axis: .horizontal,
            ratio: 0.5,
            first: .leaf(a),
            second: .split(id: inner, axis: .vertical, ratio: 0.5, first: .leaf(b), second: .leaf(c))
        )
    }

    private let inner = SplitID()

    @Test func listsLeavesInOrder() {
        #expect(SplitNode.leaf(a).leaves == [a])
        #expect(tree.leaves == [a, b, c])
    }

    @Test func splittingALeafPutsTheNewBlockSecond() {
        let split = SplitNode.leaf(a).splitting(a, with: b, axis: .vertical)

        guard case let .split(_, axis, ratio, first, second) = split else {
            Issue.record("expected a split")
            return
        }
        #expect(axis == .vertical)
        #expect(ratio == 0.5)
        #expect(first == .leaf(a))
        #expect(second == .leaf(b))
    }

    @Test func splittingReachesInsideTheTree() {
        let split = tree.splitting(c, with: BlockID(), axis: .horizontal)

        #expect(split.leaves.count == 4)
        #expect(Array(split.leaves.prefix(3)) == [a, b, c])
    }

    @Test func splittingAnUnknownBlockChangesNothing() {
        #expect(tree.splitting(BlockID(), with: BlockID(), axis: .horizontal) == tree)
    }

    @Test func removingABlockPromotesItsSibling() {
        #expect(tree.removing(b) == .split(
            id: outer,
            axis: .horizontal,
            ratio: 0.5,
            first: .leaf(a),
            second: .leaf(c)
        ))
        #expect(tree.removing(a) == .split(
            id: inner,
            axis: .vertical,
            ratio: 0.5,
            first: .leaf(b),
            second: .leaf(c)
        ))
    }

    @Test func removingTheLastBlockLeavesNothing() {
        #expect(SplitNode.leaf(a).removing(a) == nil)
    }

    @Test func removingAnUnknownBlockChangesNothing() {
        #expect(tree.removing(BlockID()) == tree)
    }

    @Test func setsTheRatioOfOneSplit() {
        let moved = tree.settingRatio(inner, 0.7)

        guard case let .split(_, _, outerRatio, _, second) = moved,
              case let .split(_, _, innerRatio, _, _) = second
        else {
            Issue.record("expected two nested splits")
            return
        }
        #expect(outerRatio == 0.5)
        #expect(innerRatio == 0.7)
    }

    @Test func clampsTheRatioToKeepBothPanesVisible() {
        let narrow = SplitNode.leaf(a).splitting(a, with: b, axis: .horizontal)
        guard case let .split(splitID, _, _, _, _) = narrow else {
            Issue.record("expected a split")
            return
        }

        #expect(ratio(of: narrow.settingRatio(splitID, -2)) == 0.1)
        #expect(ratio(of: narrow.settingRatio(splitID, 0.42)) == 0.42)
        #expect(ratio(of: narrow.settingRatio(splitID, 3)) == 0.9)
        #expect(ratio(of: narrow.settingRatio(splitID, .nan)) == 0.5)
        #expect(ratio(of: narrow.settingRatio(splitID, .infinity)) == 0.5)
        #expect(ratio(of: narrow.settingRatio(splitID, -.infinity)) == 0.5)
    }

    @Test func settingTheRatioOfAnUnknownSplitChangesNothing() {
        #expect(tree.settingRatio(SplitID(), 0.8) == tree)
    }

    @Test func swappingLeavesPreservesStructureAndRatios() {
        let swapped = tree.swapping(a, c)
        #expect(swapped.leaves == [c, b, a])
        guard case let .split(outerID, .horizontal, outerRatio, .leaf(firstLeaf), second) = swapped,
              case let .split(innerID, .vertical, innerRatio, .leaf(midLeaf), .leaf(lastLeaf)) = second
        else {
            Issue.record("expected preserved split hierarchy")
            return
        }
        #expect(outerID == outer)
        #expect(innerID == inner)
        #expect(outerRatio == 0.5)
        #expect(innerRatio == 0.5)
        #expect(firstLeaf == c)
        #expect(midLeaf == b)
        #expect(lastLeaf == a)
        #expect(tree.swapping(a, a) == tree)
    }

    @Test func swappingWithMissingLeafReturnsUnchangedTree() {
        let missing = BlockID()
        #expect(tree.swapping(a, missing) == tree)
        #expect(tree.swapping(missing, b) == tree)
    }

    @Test func layoutNodeConversionClampsNonFiniteAndOutOfRangeRatios() {
        let nanNode = Nd7dLayoutNode.split(
            id: "s1", direction: "horizontal", ratio: .nan,
            first: .leaf(block: "b1"), second: .leaf(block: "b2")
        )
        #expect(ratio(of: nanNode.toSplitNode()) == 0.5)

        let overNode = Nd7dLayoutNode.split(
            id: "s2", direction: "vertical", ratio: 1.8,
            first: .leaf(block: "b1"), second: .leaf(block: "b2")
        )
        #expect(ratio(of: overNode.toSplitNode()) == 0.9)

        let underNode = Nd7dLayoutNode.split(
            id: "s3", direction: "horizontal", ratio: -0.5,
            first: .leaf(block: "b1"), second: .leaf(block: "b2")
        )
        #expect(ratio(of: underNode.toSplitNode()) == 0.1)
    }

    private func ratio(of node: SplitNode) -> Double? {
        guard case let .split(_, _, ratio, _, _) = node else { return nil }
        return ratio
    }
}

struct SplitNodeGeometryTests {
    private let a = BlockID()
    private let b = BlockID()
    private let c = BlockID()
    private let d = BlockID()

    /// `a` `b` over `c` `d`, in even quarters.
    private var grid: SplitNode {
        .split(
            id: SplitID(),
            axis: .vertical,
            ratio: 0.5,
            first: row(a, b),
            second: row(c, d)
        )
    }

    /// `a` down the left, `b` over `c` on the right.
    private var uneven: SplitNode {
        .split(
            id: SplitID(),
            axis: .horizontal,
            ratio: 0.6,
            first: .leaf(a),
            second: .split(id: SplitID(), axis: .vertical, ratio: 0.3, first: .leaf(b), second: .leaf(c))
        )
    }

    private func row(_ left: BlockID, _ right: BlockID) -> SplitNode {
        .split(id: SplitID(), axis: .horizontal, ratio: 0.5, first: .leaf(left), second: .leaf(right))
    }

    @Test func oneLeafFillsTheRect() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 50)
        #expect(SplitNode.leaf(a).frames(in: rect) == [a: rect])
    }

    @Test func aHorizontalSplitPutsTheFirstChildOnTheLeft() {
        let tree = SplitNode.split(
            id: SplitID(), axis: .horizontal, ratio: 0.25, first: .leaf(a), second: .leaf(b)
        )

        let frames = tree.frames(in: CGRect(x: 0, y: 0, width: 100, height: 50))

        #expect(frames[a] == CGRect(x: 0, y: 0, width: 25, height: 50))
        #expect(frames[b] == CGRect(x: 25, y: 0, width: 75, height: 50))
    }

    @Test func aVerticalSplitPutsTheFirstChildOnTop() {
        let tree = SplitNode.split(
            id: SplitID(), axis: .vertical, ratio: 0.4, first: .leaf(a), second: .leaf(b)
        )

        let frames = tree.frames(in: CGRect(x: 0, y: 0, width: 100, height: 50))

        #expect(frames[a] == CGRect(x: 0, y: 0, width: 100, height: 20))
        #expect(frames[b] == CGRect(x: 0, y: 20, width: 100, height: 30))
    }

    @Test func framesFillTheRectTheyAreGiven() {
        let frames = grid.frames(in: CGRect(x: 10, y: 20, width: 100, height: 60))

        #expect(frames.count == 4)
        #expect(frames[a] == CGRect(x: 10, y: 20, width: 50, height: 30))
        #expect(frames[b] == CGRect(x: 60, y: 20, width: 50, height: 30))
        #expect(frames[c] == CGRect(x: 10, y: 50, width: 50, height: 30))
        #expect(frames[d] == CGRect(x: 60, y: 50, width: 50, height: 30))
    }

    @Test func movesTheFocusAroundAGrid() {
        #expect(grid.neighbor(of: a, direction: .right) == b)
        #expect(grid.neighbor(of: b, direction: .left) == a)
        #expect(grid.neighbor(of: a, direction: .down) == c)
        #expect(grid.neighbor(of: d, direction: .up) == b)
    }

    @Test func findsNoNeighborOffTheEdge() {
        #expect(grid.neighbor(of: a, direction: .up) == nil)
        #expect(grid.neighbor(of: a, direction: .left) == nil)
        #expect(grid.neighbor(of: d, direction: .down) == nil)
        #expect(grid.neighbor(of: d, direction: .right) == nil)
        #expect(grid.neighbor(of: BlockID(), direction: .right) == nil)
    }

    @Test func picksTheNearestPaneInTheDirection() {
        let columns = SplitNode.split(
            id: SplitID(),
            axis: .horizontal,
            ratio: 0.33,
            first: .leaf(a),
            second: .split(id: SplitID(), axis: .horizontal, ratio: 0.5, first: .leaf(b), second: .leaf(c))
        )

        #expect(columns.neighbor(of: a, direction: .right) == b)
        #expect(columns.neighbor(of: c, direction: .left) == b)
    }

    /// The edge between `b` and `c` is one subtree's `0.36 + 0.54` against the
    /// other's `0.9`, which are not the same double.
    @Test func findsNeighborsAcrossARoundedEdge() {
        let columns = SplitNode.split(
            id: SplitID(),
            axis: .horizontal,
            ratio: 0.9,
            first: .split(id: SplitID(), axis: .horizontal, ratio: 0.4, first: .leaf(a), second: .leaf(b)),
            second: .leaf(c)
        )

        #expect(columns.neighbor(of: b, direction: .right) == c)
        #expect(columns.neighbor(of: c, direction: .left) == b)
        #expect(columns.neighbor(of: a, direction: .right) == b)
        #expect(columns.neighbor(of: b, direction: .left) == a)
    }

    @Test func breaksATieOnOverlapWithTheTallerPane() {
        #expect(uneven.neighbor(of: a, direction: .right) == c)
        #expect(uneven.neighbor(of: b, direction: .left) == a)
        #expect(uneven.neighbor(of: c, direction: .left) == a)
        #expect(uneven.neighbor(of: b, direction: .down) == c)
        #expect(uneven.neighbor(of: a, direction: .down) == nil)
    }

    @Test func breaksAnEvenTieOnLayoutOrder() {
        let evenRight = SplitNode.split(
            id: SplitID(),
            axis: .horizontal,
            ratio: 0.5,
            first: .leaf(a),
            second: .split(id: SplitID(), axis: .vertical, ratio: 0.5, first: .leaf(b), second: .leaf(c))
        )

        #expect(evenRight.neighbor(of: a, direction: .right) == b)
    }

    @Test func framesClampNonFiniteAndOutOfBoundsRatios() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 60)

        let nanTree = SplitNode.split(
            id: SplitID(), axis: .horizontal, ratio: .nan, first: .leaf(a), second: .leaf(b)
        )
        let nanFrames = nanTree.frames(in: rect)
        #expect(nanFrames[a] == CGRect(x: 0, y: 0, width: 50, height: 60))
        #expect(nanFrames[b] == CGRect(x: 50, y: 0, width: 50, height: 60))

        let overTree = SplitNode.split(
            id: SplitID(), axis: .vertical, ratio: 2.5, first: .leaf(a), second: .leaf(b)
        )
        let overFrames = overTree.frames(in: rect)
        #expect(overFrames[a] == CGRect(x: 0, y: 0, width: 100, height: 60))
        #expect(overFrames[b] == CGRect(x: 0, y: 60, width: 100, height: 0))

        let negativeTree = SplitNode.split(
            id: SplitID(), axis: .horizontal, ratio: -1.0, first: .leaf(a), second: .leaf(b)
        )
        let negFrames = negativeTree.frames(in: rect)
        #expect(negFrames[a] == CGRect(x: 0, y: 0, width: 0, height: 60))
        #expect(negFrames[b] == CGRect(x: 0, y: 0, width: 100, height: 60))
    }
}
