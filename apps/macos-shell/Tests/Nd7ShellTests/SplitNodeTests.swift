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
    }

    @Test func settingTheRatioOfAnUnknownSplitChangesNothing() {
        #expect(tree.settingRatio(SplitID(), 0.8) == tree)
    }

    private func ratio(of node: SplitNode) -> Double? {
        guard case let .split(_, _, ratio, _, _) = node else { return nil }
        return ratio
    }
}
