import Foundation

/// A terminal's size in cells.
public struct GridSize: Hashable, Sendable {
    public var columns: Int
    public var rows: Int

    public init(columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
    }
}

/// A running subscription to one block's output.
@MainActor
public final class OutputSubscription {
    private var stop: (() -> Void)?

    public init(cancel: @escaping () -> Void) {
        self.stop = cancel
    }

    /// Stops the subscription. Cancelling twice does nothing.
    public func cancel() {
        stop?()
        stop = nil
    }
}

/// Which approval surface resolved an F6 permission request.
public enum PermissionResolutionChannel: String, Sendable {
    case macosApp = "macos_app"
    case macosNotification = "macos_notification"
}

/// What the UI asks the server for. `LocalNd7Backend` stands in for `nd7d`
/// until the real client exists.
///
/// The structure half holds the sessions, windows and blocks the user sees,
/// and the audit log behind them; the data plane carries what the terminals
/// type and print.
@MainActor
public protocol Nd7Backend: AnyObject {
    /// Every session the server holds, oldest first.
    var sessions: [Session] { get }

    /// The audit log, oldest first.
    var auditEntries: [AuditEntry] { get }

    /// Whether the backend runs blocks inside the ND7 sandbox. `LocalNd7Backend`
    /// runs plain local shells (`false`); `nd7d` reports `true` unless launched
    /// with `--no-sandbox`.
    var isSandboxed: Bool { get }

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

    /// Closes an entire window and all blocks in it; destroys the session if
    /// it was the last window.
    func closeWindow(_ window: WindowID, in session: SessionID)

    /// Destroys a session and terminates all of its windows and blocks.
    func destroySession(_ session: SessionID)

    /// Renames a session.
    func renameSession(_ session: SessionID, label: String)

    /// Renames a window.
    func setLabel(_ label: String, forWindow window: WindowID)

    /// Renames a block, which is how a terminal's title reaches the UI.
    func setLabel(_ label: String, forBlock block: BlockID)

    /// Updates a block's live working directory (from OSC 7 or process lookup).
    func setWorkingDirectory(_ path: String, forBlock block: BlockID)

    /// Moves the focus to a block.
    func focusBlock(_ block: BlockID)

    /// Pending interactive F6 permission requests across all sessions.
    var pendingPermissions: [PermissionRequest] { get }

    /// Resolves a pending F6 permission request (`permission.resolve` on `owner.sock`).
    func resolvePermission(
        _ requestID: RequestID,
        approved: Bool,
        scope: PermissionScope?,
        channel: PermissionResolutionChannel,
        note: String?
    )

    /// Moves the focus to the pane next to the focused one (⌥⌘ and an arrow).
    func moveFocus(_ direction: FocusDirection, in window: WindowID)

    /// Blows the focused pane up to fill the window, or puts it back (⇧⌘↩).
    func toggleZoom(in window: WindowID)

    /// Moves one divider.
    func setRatio(_ ratio: Double, ofSplit split: SplitID, in window: WindowID)

    /// Reorders `session` to 0-based `index` in `sessions`.
    func moveSession(_ session: SessionID, toIndex index: Int)

    /// Moves `window` to `targetSession` at 0-based `index` (or appends when `nil`).
    /// Supports both same-session reordering and cross-session moves.
    func moveWindow(_ window: WindowID, toSession targetSession: SessionID, atIndex index: Int?)

    /// Swaps two blocks' positions inside `window`'s split tree.
    func swapBlocks(_ a: BlockID, _ b: BlockID, in window: WindowID)

    /// Sends what the user typed or pasted to a block's process.
    func sendInput(_ data: Data, to block: BlockID)

    /// Tells the server how many cells a block's terminal now holds.
    func resizeBlock(_ block: BlockID, to grid: GridSize)

    /// Hands a block's output to `handler` until the subscription is
    /// cancelled.
    func subscribeToOutput(
        of block: BlockID, handler: @escaping (Data) -> Void
    ) -> OutputSubscription
}

public extension Nd7Backend {
    var pendingPermissions: [PermissionRequest] { [] }

    func resolvePermission(
        _ requestID: RequestID,
        approved: Bool,
        scope: PermissionScope?,
        channel: PermissionResolutionChannel,
        note: String?
    ) {}

    func moveSession(_ session: SessionID, toIndex index: Int) {}

    func moveWindow(_ window: WindowID, toSession targetSession: SessionID, atIndex index: Int?) {}

    func swapBlocks(_ a: BlockID, _ b: BlockID, in window: WindowID) {}
}
