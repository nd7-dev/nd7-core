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

/// One pane: a terminal, a place to run, and what is running there.
public struct Block: Identifiable, Hashable, Sendable {
    public let id: BlockID
    public var label: String
    public var workingDirectory: String
    public var program: ProgramKind
    public var activity: ActivityState
    public var sandbox: SandboxState

    /// The block that spawned this one, when an agent did. F4 hangs the
    /// block's default permissions on this.
    public let creator: BlockID?

    public init(
        id: BlockID = BlockID(),
        label: String,
        workingDirectory: String,
        program: ProgramKind = .shell,
        activity: ActivityState = .idle,
        sandbox: SandboxState? = nil,
        creator: BlockID? = nil
    ) {
        self.id = id
        self.label = label
        self.workingDirectory = workingDirectory
        self.program = program
        self.activity = activity
        self.sandbox = sandbox ?? SandboxState(sandboxed: false, projectRoot: workingDirectory)
        self.creator = creator
    }
}
