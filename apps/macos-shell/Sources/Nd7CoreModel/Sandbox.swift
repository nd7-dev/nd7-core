import Foundation

/// What one block may do to another (F4).
public enum BlockCapability: String, Hashable, Sendable {
    case read
    case input
    case lifecycle
}

/// Why a block may write somewhere.
public enum WritableRootOrigin: Hashable, Sendable {
    /// The sandbox floor gave it, such as the block's own project directory.
    case floor

    /// A permission request did.
    case grant(GrantID)
}

/// A directory a block may write to.
public struct WritableRoot: Hashable, Sendable {
    public var path: String
    public var origin: WritableRootOrigin

    /// When the root goes away again, for a timed grant.
    public var expiresAt: Date?

    public init(path: String, origin: WritableRootOrigin, expiresAt: Date? = nil) {
        self.path = path
        self.origin = origin
        self.expiresAt = expiresAt
    }
}

/// A capability a block holds on another block.
public struct BlockGrant: Identifiable, Hashable, Sendable {
    public let id: GrantID
    public var targetBlock: BlockID
    public var capabilities: Set<BlockCapability>
    public var expiresAt: Date?

    public init(
        id: GrantID = GrantID(),
        targetBlock: BlockID,
        capabilities: Set<BlockCapability>,
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.targetBlock = targetBlock
        self.capabilities = capabilities
        self.expiresAt = expiresAt
    }
}

/// What one block is allowed to reach (F2).
public struct SandboxState: Hashable, Sendable {
    /// True when the block itself was launched inside `nd7d`'s Seatbelt sandbox.
    public var sandboxed: Bool

    /// True when the live foreground process (or one of its ancestors inside an
    /// unsandboxed shell, e.g. `nd7 run claude`) is currently Seatbelt-confined.
    public var processSandboxed: Bool

    /// True when either the block itself or its active foreground process is sandboxed.
    public var isEffectivelySandboxed: Bool { sandboxed || processSandboxed }

    /// The directory the block's floor profile is built around.
    public var projectRoot: String

    public var writableRoots: [WritableRoot]
    public var blockGrants: [BlockGrant]

    public init(
        sandboxed: Bool,
        projectRoot: String,
        processSandboxed: Bool = false,
        writableRoots: [WritableRoot] = [],
        blockGrants: [BlockGrant] = []
    ) {
        self.sandboxed = sandboxed
        self.processSandboxed = processSandboxed
        self.projectRoot = projectRoot
        self.writableRoots = writableRoots
        self.blockGrants = blockGrants
    }
}
