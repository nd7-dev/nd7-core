/// Which plugin draws a block. The host looks the flavor up in the plugin
/// registry, so a plugin can add flavors of its own.
public struct BlockFlavor: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    /// A terminal, drawn by the active terminal engine.
    public static let terminal = BlockFlavor("nd7.terminal")

    /// The queue of permission requests waiting for an answer.
    public static let approvals = BlockFlavor("nd7.approvals")

    /// The audit log, newest last.
    public static let audit = BlockFlavor("nd7.audit")

    public var description: String { rawValue }
}

/// What a block is running. The sidebar picks its icon from this.
public enum ProgramKind: String, Hashable, Sendable {
    case shell
    case claude
    case codex
    case antigravity
    case gemini
}

/// Whether a block is working, waiting, or finished.
public enum ActivityState: Hashable, Sendable {
    case idle
    case busy
    case exited(code: Int32)
}

/// One pane: a flavor, a place to run, and what is running there.
public struct Block: Identifiable, Hashable, Sendable {
    public let id: BlockID
    public var flavor: BlockFlavor
    public var label: String
    public var workingDirectory: String
    public var program: ProgramKind
    public var activity: ActivityState

    /// The block that spawned this one, when an agent did. F4 hangs the
    /// block's default permissions on this.
    public let creator: BlockID?

    public init(
        id: BlockID = BlockID(),
        flavor: BlockFlavor,
        label: String,
        workingDirectory: String,
        program: ProgramKind = .shell,
        activity: ActivityState = .idle,
        creator: BlockID? = nil
    ) {
        self.id = id
        self.flavor = flavor
        self.label = label
        self.workingDirectory = workingDirectory
        self.program = program
        self.activity = activity
        self.creator = creator
    }
}
