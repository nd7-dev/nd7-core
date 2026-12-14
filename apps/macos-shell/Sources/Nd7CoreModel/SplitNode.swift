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
