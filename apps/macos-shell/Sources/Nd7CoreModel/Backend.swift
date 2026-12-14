/// What the UI asks the server for. `MockNd7Backend` stands in for `nd7d`
/// until the real client exists.
///
/// This is the structure half: the sessions, windows and blocks the user sees,
/// and the audit log behind them.
@MainActor
public protocol Nd7Backend: AnyObject {
    /// Every session the server holds, oldest first.
    var sessions: [Session] { get }

    /// The audit log, oldest first.
    var auditEntries: [AuditEntry] { get }

    /// Starts a session with one window and one block in it.
    @discardableResult
    func createSession(
        label: String, workingDirectory: String, program: ProgramKind
    ) -> SessionID

    /// Adds a window with one block to a session (⌘T). Returns nil when no
    /// session holds that id.
    @discardableResult
    func newWindow(
        in session: SessionID, label: String, workingDirectory: String, program: ProgramKind
    ) -> WindowID?

    /// Splits a block's pane and starts a shell in the new half, which takes
    /// the focus. Returns nil when no window holds that block.
    @discardableResult
    func splitBlock(_ block: BlockID, axis: SplitAxis) -> BlockID?

    /// Closes a block. Its window goes with it when it was the last block,
    /// and its session when that was the last window.
    func closeBlock(_ block: BlockID)

    /// Renames a window.
    func setLabel(_ label: String, forWindow window: WindowID)

    /// Renames a block, which is how a terminal's title reaches the UI.
    func setLabel(_ label: String, forBlock block: BlockID)

    /// Moves the focus to a block.
    func focusBlock(_ block: BlockID)

    /// Moves the focus to the pane next to the focused one (⌥⌘ and an arrow).
    func moveFocus(_ direction: FocusDirection, in window: WindowID)

    /// Blows the focused pane up to fill the window, or puts it back (⇧⌘↩).
    func toggleZoom(in window: WindowID)

    /// Moves one divider.
    func setRatio(_ ratio: Double, ofSplit split: SplitID, in window: WindowID)
}
