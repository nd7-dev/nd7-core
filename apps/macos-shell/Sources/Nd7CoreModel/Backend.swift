import Foundation

/// A terminal's size in cells.
public struct GridSize: Hashable, Sendable {
    public var columns: Int
    public var rows: Int
    public var cellWidthPx: UInt16?
    public var cellHeightPx: UInt16?

    public init(
        columns: Int,
        rows: Int,
        cellWidthPx: UInt16? = nil,
        cellHeightPx: UInt16? = nil
    ) {
        self.columns = columns
        self.rows = rows
        self.cellWidthPx = cellWidthPx
        self.cellHeightPx = cellHeightPx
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

/// Decides whether an exited block should be closed automatically when
/// `closeOnCleanExit` is enabled.
///
/// - Clean exit (`exitCode == 0`) always closes.
/// - Interactive shells (`isShell == true`, e.g. `zsh`, `bash`, `fish`, `sh`):
///   Typing bare `exit` or `⌃D` after a failed command or `^C` exits the shell
///   with the previous command's `$?` (e.g. `1`, `127`, `130`, `141` SIGPIPE,
///   or `255` from `ssh` / `exit -1`). Once the user has interacted with the
///   shell (`hadUserInput == true`), any normal exit status (`1...255`) closes
///   the pane automatically unless it matches a fatal crash signal (`SIGILL`
///   132, `SIGTRAP` 133, `SIGABRT` 134, `SIGEMT` 135, `SIGFPE` 136, `SIGKILL`
///   137, `SIGBUS` 138, `SIGSEGV` 139, `SIGSYS` 140). Non-zero exits without
///   user input (e.g. immediate startup failure) or fatal crash signals stay
///   open so errors remain readable.
/// - Direct non-shell commands / agent launchers: close on `0` (or `130`
///   `SIGINT` after user interaction); stay open on other non-zero exit codes
///   so failure output remains readable.
public func shouldAutoCloseBlockOnExit(
    exitCode: Int32,
    isShell: Bool,
    hadUserInput: Bool,
    closeOnCleanExit: Bool
) -> Bool {
    guard closeOnCleanExit else { return false }
    if exitCode == 0 {
        return true
    }
    guard hadUserInput else { return false }
    if isShell {
        guard (1...255).contains(exitCode) else { return false }
        let fatalCrashSignals: Set<Int32> = [132, 133, 134, 135, 136, 137, 138, 139, 140]
        return !fatalCrashSignals.contains(exitCode)
    }
    return exitCode == 130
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
/// Explicit launch parameters for creating a session, window, or split with a
/// configured agent profile (custom argv, env vars, and sandbox setting).
public struct PaneLaunchSpec: Equatable, Sendable {
    public var argv: [String]?
    public var env: [String: String]
    /// Explicit sandbox override (`nil` falls back to `[sandbox]` config defaults).
    public var sandboxed: Bool?
    public var program: ProgramKind

    public init(
        argv: [String]? = nil,
        env: [String: String] = [:],
        sandboxed: Bool? = nil,
        program: ProgramKind = .shell
    ) {
        self.argv = argv
        self.env = env
        self.sandboxed = sandboxed
        self.program = program
    }
}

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

    /// True when a live daemon-backed session has lost its connection to `aimd`
    /// (for example after `aim server stop` or a daemon crash) and reconnect
    /// attempts are failing.
    var isDaemonDisconnected: Bool { get }

    /// Optional error detail from the most recent failed reconnect to `aimd`.
    var daemonDisconnectReason: String? { get }

    /// Starts a session with one window and one block in it.
    @discardableResult
    func createSession(
        label: String, workingDirectory: String, program: ProgramKind
    ) -> SessionID

    /// Starts a session using explicit launch parameters (custom command, env, sandbox).
    @discardableResult
    func createSession(
        label: String, workingDirectory: String, launch: PaneLaunchSpec
    ) -> SessionID

    /// Adds a window with one block to a session (⌘T). Returns nil when no
    /// session holds that id.
    @discardableResult
    func newWindow(
        in session: SessionID, label: String, workingDirectory: String, program: ProgramKind
    ) -> WindowID?

    /// Adds a window using explicit launch parameters (custom command, env, sandbox).
    @discardableResult
    func newWindow(
        in session: SessionID, label: String, workingDirectory: String, launch: PaneLaunchSpec
    ) -> WindowID?

    /// Splits a block's pane and starts a shell in the new half, which takes
    /// the focus. Returns nil when no window holds that block.
    @discardableResult
    func splitBlock(_ block: BlockID, axis: SplitAxis) -> BlockID?

    /// Splits a block's pane using explicit launch parameters.
    @discardableResult
    func splitBlock(_ block: BlockID, axis: SplitAxis, launch: PaneLaunchSpec) -> BlockID?

    /// Respawns an existing block toggling its Seatbelt sandbox confinement.
    func respawnBlock(_ block: BlockID, sandboxed: Bool)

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

    // MARK: - Remote Hosts (Aim Roam Edge Hub)

    /// Known remote hosts (configured, active, and discovered from `~/.ssh/config`).
    var remoteHosts: [RemoteHostInfo] { get }

    /// `~/.ssh/config` aliases currently hidden via `ignored_ssh_hosts` in `hosts.toml`.
    var hiddenSSHHosts: [String] { get }

    /// Live per-block link status updates (`0x08 FRAME_LINK_STATUS`) for remote panes.
    var blockLinkStatus: [BlockID: RemoteHostLinkStatus] { get }

    /// Triggers an asynchronous refresh of `remoteHosts` from local `aimd`.
    func refreshRemoteHosts()

    /// Connects (or reconnects) a remote host via local `aimd` Edge Hub.
    func connectRemoteHost(
        _ host: String,
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)?
    )

    /// Disconnects a remote host cleanly without stopping its remote `aimd`.
    func disconnectRemoteHost(_ host: String)

    /// Disconnects any active transport for `host` and connects again sequentially
    /// so updated SSH/QUIC target settings take effect cleanly without racing.
    func reconnectRemoteHost(
        _ host: String,
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)?
    )

    /// Running local `aimd` daemon version when connected (used to flag outdated remote daemons).
    var localDaemonVersion: String? { get }

    /// Triggers an immediate path probe / Tier-1 QUIC socket migration on `host`.
    func probeRemoteHost(
        _ host: String,
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)?
    )

    /// Installs or upgrades `aimd` and `aim` on a remote Linux or macOS host over SSH.
    func upgradeRemoteHost(
        _ host: String,
        version: String?,
        completion: (@MainActor (Result<RemoteHostUpgradeResult, Error>) -> Void)?
    )

    /// Persists (or updates) a named remote host entry in `~/.config/aim/hosts.toml`.
    func addRemoteHost(
        name: String,
        sshTarget: String,
        autoconnect: Bool,
        quicHost: String?,
        quicPort: UInt16?,
        tags: [String],
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)?
    )

    /// Updates an existing remote host entry (saving via `host.add` and removing
    /// `originalName` after `host.add` succeeds when renaming aliases).
    func updateRemoteHost(
        originalName: String,
        name: String,
        sshTarget: String,
        autoconnect: Bool,
        quicHost: String?,
        quicPort: UInt16?,
        tags: [String],
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)?
    )

    /// Disconnects and removes a persisted remote host from `hosts.toml`
    /// (or hides an `~/.ssh/config`-discovered alias via `ignored_ssh_hosts`).
    func removeRemoteHost(_ name: String)

    /// Unhides a single previously hidden `~/.ssh/config` alias and refreshes remote hosts.
    func restoreHiddenSSHHost(_ name: String)

    /// Unhides all previously hidden `~/.ssh/config` aliases and refreshes remote hosts.
    func restoreAllHiddenSSHHosts()

    /// Creates a new session on a specific host (`nil` = `This Mac`).
    @discardableResult
    func createSession(
        onHost host: String?,
        label: String,
        workingDirectory: String,
        launch: PaneLaunchSpec
    ) -> SessionID

    /// When an optimistic pending remote window resolves to its real server
    /// `WindowID`, returns and consumes the replacement so the UI keeps the
    /// newly opened remote window selected seamlessly.
    func consumeReplacedWindowID(for windowID: WindowID) -> WindowID?

    /// Returns the remote host alias owning `block`, or `nil` when `block` runs on `This Mac`.
    func hostName(forBlock block: BlockID) -> String?

    /// Streams one or more local files / clipboard images to the remote host owning
    /// `block`, then pastes their shell-escaped remote paths (unsubmitted, with trailing space)
    /// into `block` via `block.input` (`InputPart::Paste`).
    func uploadFiles(
        _ items: [RemoteUploadItem],
        toBlock block: BlockID,
        onProgress: (@MainActor (RemoteUploadProgress) -> Void)?,
        completion: @escaping @MainActor (Result<[String], Error>) -> Void
    )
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

    @discardableResult
    func createSession(
        label: String, workingDirectory: String, launch: PaneLaunchSpec
    ) -> SessionID {
        createSession(label: label, workingDirectory: workingDirectory, program: launch.program)
    }

    @discardableResult
    func newWindow(
        in session: SessionID, label: String, workingDirectory: String, launch: PaneLaunchSpec
    ) -> WindowID? {
        newWindow(
            in: session,
            label: label,
            workingDirectory: workingDirectory,
            program: launch.program
        )
    }

    @discardableResult
    func splitBlock(_ block: BlockID, axis: SplitAxis, launch: PaneLaunchSpec) -> BlockID? {
        splitBlock(block, axis: axis)
    }

    func respawnBlock(_ block: BlockID, sandboxed: Bool) {}

    func moveWindow(_ window: WindowID, toSession targetSession: SessionID, atIndex index: Int?) {}

    func swapBlocks(_ a: BlockID, _ b: BlockID, in window: WindowID) {}

    var remoteHosts: [RemoteHostInfo] { [] }
    var hiddenSSHHosts: [String] { [] }
    var blockLinkStatus: [BlockID: RemoteHostLinkStatus] { [:] }
    func refreshRemoteHosts() {}
    func connectRemoteHost(
        _ host: String,
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)? = nil
    ) {
        completion?(.failure(Nd7dWireError.invalidData("remote hosts unavailable on local backend")))
    }
    func disconnectRemoteHost(_ host: String) {}
    func reconnectRemoteHost(
        _ host: String,
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)? = nil
    ) {
        disconnectRemoteHost(host)
        connectRemoteHost(host, completion: completion)
    }
    var localDaemonVersion: String? { nil }

    func probeRemoteHost(
        _ host: String,
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)? = nil
    ) {
        completion?(.failure(Nd7dWireError.invalidData("remote hosts unavailable on local backend")))
    }
    func upgradeRemoteHost(
        _ host: String,
        version: String? = nil,
        completion: (@MainActor (Result<RemoteHostUpgradeResult, Error>) -> Void)? = nil
    ) {
        completion?(.failure(Nd7dWireError.invalidData("remote hosts unavailable on local backend")))
    }
    func addRemoteHost(
        name: String,
        sshTarget: String,
        autoconnect: Bool = false,
        quicHost: String? = nil,
        quicPort: UInt16? = nil,
        tags: [String] = [],
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)? = nil
    ) {
        completion?(.failure(Nd7dWireError.invalidData("remote hosts unavailable on local backend")))
    }
    func updateRemoteHost(
        originalName: String,
        name: String,
        sshTarget: String,
        autoconnect: Bool = false,
        quicHost: String? = nil,
        quicPort: UInt16? = nil,
        tags: [String] = [],
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)? = nil
    ) {
        completion?(.failure(Nd7dWireError.invalidData("remote hosts unavailable on local backend")))
    }
    func removeRemoteHost(_ name: String) {}
    func restoreHiddenSSHHost(_ name: String) {}
    func restoreAllHiddenSSHHosts() {}
    func consumeReplacedWindowID(for windowID: WindowID) -> WindowID? { nil }
    var isDaemonDisconnected: Bool { false }
    var daemonDisconnectReason: String? { nil }

    func hostName(forBlock block: BlockID) -> String? { nil }

    func uploadFiles(
        _ items: [RemoteUploadItem],
        toBlock block: BlockID,
        onProgress: (@MainActor (RemoteUploadProgress) -> Void)?,
        completion: @escaping @MainActor (Result<[String], Error>) -> Void
    ) {
        completion(.failure(Nd7dFileUploadError.noRemoteHost))
    }

    @discardableResult
    func createSession(
        onHost host: String?,
        label: String,
        workingDirectory: String,
        launch: PaneLaunchSpec
    ) -> SessionID {
        createSession(label: label, workingDirectory: workingDirectory, launch: launch)
    }

    /// Returns the remote host metadata owning `session`, or `nil` for local sessions.
    func hostInfo(for session: Session) -> RemoteHostInfo? {
        guard let host = session.host else { return nil }
        return remoteHosts.first { $0.name == host }
    }

    /// Returns the remote host metadata owning `block`, or `nil` for local blocks.
    func hostInfo(forBlock block: BlockID) -> RemoteHostInfo? {
        for session in sessions {
            guard let host = session.host else { continue }
            if session.windows.contains(where: { $0.blocks[block] != nil }) {
                return remoteHosts.first { $0.name == host }
                    ?? RemoteHostInfo(name: host, sshTarget: host, state: .connected)
            }
        }
        return nil
    }
}
