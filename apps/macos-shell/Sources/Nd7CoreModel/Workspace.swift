/// One tab: a layout of blocks, with one of them focused.
public struct Window: Identifiable, Hashable, Sendable {
    public let id: WindowID
    public var label: String

    /// The split tree. Every leaf names a block in `blocks`.
    public var layout: SplitNode

    public var blocks: [BlockID: Block]
    public var focusedBlock: BlockID?

    /// The block filling the window on its own, if any.
    public var zoomedBlock: BlockID?

    public init(
        id: WindowID = WindowID(),
        label: String,
        layout: SplitNode,
        blocks: [BlockID: Block],
        focusedBlock: BlockID? = nil,
        zoomedBlock: BlockID? = nil
    ) {
        self.id = id
        self.label = label
        self.layout = layout
        self.blocks = blocks
        self.focusedBlock = focusedBlock
        self.zoomedBlock = zoomedBlock
    }
}

/// A named group of windows, kept alive by the server.
public struct Session: Identifiable, Hashable, Sendable {
    public let id: SessionID
    public var label: String
    public var windows: [Window]

    public init(id: SessionID = SessionID(), label: String, windows: [Window]) {
        self.id = id
        self.label = label
        self.windows = windows
    }
}
