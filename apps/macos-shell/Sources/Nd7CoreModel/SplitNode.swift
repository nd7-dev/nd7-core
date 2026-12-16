/// Which way a split cuts its space.
public enum SplitAxis: Hashable, Sendable {
    /// Two panes side by side, the ⌘D split.
    case horizontal

    /// Two panes stacked, the ⇧⌘D split.
    case vertical
}

/// A window's layout: either one block, or a split holding two layouts.
public indirect enum SplitNode: Hashable, Sendable {
    case leaf(BlockID)

    /// `ratio` is the share of the space the first child gets.
    case split(id: SplitID, axis: SplitAxis, ratio: Double, first: SplitNode, second: SplitNode)
}

extension SplitNode {
    /// The narrowest and widest share a split's first child may take.
    public static let ratioRange = 0.1...0.9

    /// Every block in the tree, left to right and top to bottom.
    public var leaves: [BlockID] {
        switch self {
        case let .leaf(blockID):
            [blockID]
        case let .split(_, _, _, first, second):
            first.leaves + second.leaves
        }
    }

    /// Splits the pane holding `target` in two, with `newBlock` in the second
    /// half and the space shared evenly. Returns the tree unchanged when the
    /// target is not in it.
    public func splitting(_ target: BlockID, with newBlock: BlockID, axis: SplitAxis) -> SplitNode {
        switch self {
        case let .leaf(blockID):
            guard blockID == target else { return self }
            return .split(
                id: SplitID(),
                axis: axis,
                ratio: 0.5,
                first: .leaf(target),
                second: .leaf(newBlock)
            )
        case let .split(id, axis: splitAxis, ratio, first, second):
            return .split(
                id: id,
                axis: splitAxis,
                ratio: ratio,
                first: first.splitting(target, with: newBlock, axis: axis),
                second: second.splitting(target, with: newBlock, axis: axis)
            )
        }
    }

    /// Takes a block out of the tree, giving its space to the sibling.
    /// Returns nil when that block was the last one.
    public func removing(_ block: BlockID) -> SplitNode? {
        switch self {
        case let .leaf(blockID):
            return blockID == block ? nil : self
        case let .split(id, axis, ratio, first, second):
            let keptFirst = first.removing(block)
            let keptSecond = second.removing(block)
            guard let keptFirst else { return keptSecond }
            guard let keptSecond else { return keptFirst }
            return .split(id: id, axis: axis, ratio: ratio, first: keptFirst, second: keptSecond)
        }
    }

    /// Moves one divider. The share is clamped so neither pane disappears.
    /// Returns the tree unchanged when no split holds that id or `ratio` is non-finite.
    public func settingRatio(_ splitID: SplitID, _ ratio: Double) -> SplitNode {
        guard ratio.isFinite else { return self }
        switch self {
        case .leaf:
            return self
        case let .split(id, axis, currentRatio, first, second):
            let keptRatio = id == splitID
                ? min(max(ratio, Self.ratioRange.lowerBound), Self.ratioRange.upperBound)
                : currentRatio
            return .split(
                id: id,
                axis: axis,
                ratio: keptRatio,
                first: first.settingRatio(splitID, ratio),
                second: second.settingRatio(splitID, ratio)
            )
        }
    }

    /// Swaps two blocks' leaf positions in the split tree, preserving axes and
    /// split ratios. Returns the tree unchanged when `a == b` or either leaf is missing.
    public func swapping(_ a: BlockID, _ b: BlockID) -> SplitNode {
        guard a != b else { return self }
        let allLeaves = leaves
        guard allLeaves.contains(a), allLeaves.contains(b) else { return self }
        return swappingPresent(a, b)
    }

    private func swappingPresent(_ a: BlockID, _ b: BlockID) -> SplitNode {
        switch self {
        case let .leaf(blockID):
            if blockID == a { return .leaf(b) }
            if blockID == b { return .leaf(a) }
            return self
        case let .split(id, axis, ratio, first, second):
            return .split(
                id: id,
                axis: axis,
                ratio: ratio,
                first: first.swappingPresent(a, b),
                second: second.swappingPresent(a, b)
            )
        }
    }
}
