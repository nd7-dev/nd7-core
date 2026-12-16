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

extension Window {
    /// Takes a block out of the window. Its sibling takes the space, the zoom
    /// clears when the zoomed block is the one going, and the focus moves to
    /// the first block left. Returns nil when that was the last block.
    public func closing(_ block: BlockID) -> Window? {
        guard let remaining = layout.removing(block) else { return nil }
        var window = self
        window.layout = remaining
        window.blocks[block] = nil
        if window.zoomedBlock == block {
            window.zoomedBlock = nil
        }
        if window.focusedBlock == block {
            window.focusedBlock = remaining.leaves.first
        }
        return window
    }
}

/// A named group of windows, kept alive by the server.
public struct Session: Identifiable, Hashable, Sendable {
    public let id: SessionID
    public var label: String
    public var windows: [Window]
    /// Remote host alias owning this session (`nil` = `This Mac`).
    public var host: String?

    public var isRemote: Bool { host != nil }

    public init(
        id: SessionID = SessionID(),
        label: String,
        windows: [Window],
        host: String? = nil
    ) {
        self.id = id
        self.label = label
        self.windows = windows
        self.host = host
    }
}
