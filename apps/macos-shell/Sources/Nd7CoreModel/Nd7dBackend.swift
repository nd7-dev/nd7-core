import Foundation
import Observation

/// Live `nd7d` daemon backend implementing `Nd7Backend` over `owner.sock`.
///
/// Uses a synchronous JSON-RPC control socket for commands, a dedicated
/// background `session.attach` event socket for live structural sync (including
/// external `nd7` CLI mutations), and one background binary `data.attach` stream
/// per visible pane (`0x04` VT replay + `0x01` PTY output + `0x02` input +
/// `0x03` resize).
///
/// Disconnecting (`disconnect()`) closes all sockets cleanly without killing
/// `nd7d` or any running panes so sessions survive quitting and reopening Aim.
@Observable
@MainActor
public final class Nd7dBackend: Nd7Backend {
    public private(set) var sessions: [Session] = []
    public private(set) var auditEntries: [AuditEntry] = []
    public private(set) var pendingPermissions: [PermissionRequest] = []

    /// Live `[sandbox]` configuration synced from `AppSettings` / `config.toml`.
    /// Controls default sandbox behavior for new shells, agents, and workspaces,
    /// plus custom Seatbelt policy overrides when spawning sandboxed panes.
    public var sandboxConfig: AimConfig.Sandbox = AimConfig.Sandbox()

    /// Whether the backend supports ND7 Seatbelt sandboxing (individual panes
    /// report their own live truth in `Block.sandbox`).
    public var isSandboxed: Bool { true }

    /// When `true`, blocks whose process exits cleanly (`exit_code == 0`) are
    /// automatically closed; non-zero exits remain open with an `exited (N)` badge.
    public var closeOnCleanExit: Bool = true

    public let runDir: URL
    public let socketPath: String
    public let serverVersion: Nd7dServerVersionResult

    @ObservationIgnored private let controlClient: Nd7dControlClient
    @ObservationIgnored private var eventStream: Nd7dEventStream?
    @ObservationIgnored private let shellPath: String?
    @ObservationIgnored private var dataStreams: [BlockID: Nd7dDataStream] = [:]
    @ObservationIgnored private var listeners: [Listener] = []
    @ObservationIgnored private var nextListenerID = 1
    @ObservationIgnored private var grids: [BlockID: GridSize] = [:]
    @ObservationIgnored private var windowLabels: [WindowID: String] = [:]
    @ObservationIgnored private var lastInput: [BlockID: Date] = [:]
    @ObservationIgnored private var lastOutput: [BlockID: Date] = [:]
    @ObservationIgnored private var idleTimers: [BlockID: Task<Void, Never>] = [:]
    @ObservationIgnored private var eventReconnectTask: Task<Void, Never>?
    @ObservationIgnored private var eventReconnectAttempt = 0
    @ObservationIgnored private var dataReconnectTasks: [BlockID: Task<Void, Never>] = [:]
    @ObservationIgnored private var dataReconnectAttempts: [BlockID: Int] = [:]
    @ObservationIgnored private var everAttachedBlocks: Set<BlockID> = []
    @ObservationIgnored private let refreshQueue = DispatchQueue(
        label: "dev.nd7.control.refresh", qos: .userInitiated
    )
    @ObservationIgnored private var disconnected = false

    private static let echoWindowSeconds: TimeInterval = 0.25
    private static let quietPeriodSeconds: TimeInterval = 1.5
    private static let reconnectBackoffSeconds: [Double] = [0.25, 0.5, 1.0, 2.0, 5.0]
    private static let resyncResetPrefix = Data("\u{1B}c\u{1B}[3J".utf8)

    private struct Listener {
        let id: Int
        let block: BlockID
        let handler: (Data) -> Void
    }

    /// Connects to `nd7d` in `runDir` (autostarting `nd7d` detached if needed),
    /// subscribes to the live event stream, and loads all existing sessions.
    public init(
        runDir: URL = Nd7dLocator.resolveRunDir(),
        shellPath: String? = nil,
        autostart: Bool = true,
        timeoutSeconds: Double = 5.0
    ) throws {
        self.runDir = runDir
        self.socketPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path
        self.shellPath = shellPath

        if autostart {
            self.serverVersion = try Nd7dLocator.ensureDaemonRunning(
                runDir: runDir,
                timeoutSeconds: timeoutSeconds
            )
        } else {
            let probe = try Nd7dControlClient(socketPath: socketPath)
            defer { probe.close() }
            self.serverVersion = try probe.call("server.version", params: Nd7dEmptyParams())
        }

        self.controlClient = try Nd7dControlClient(socketPath: socketPath)

        // Subscribe to server events BEFORE fetching the initial snapshot so no
        // mutation between initial list and attach can be missed.
        self.eventStream = try Nd7dEventStream(
            socketPath: socketPath,
            onEvent: { [weak self] event in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.handleEvent(event)
                    }
                }
            },
            onDisconnect: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.handleEventStreamDisconnect()
                    }
                }
            }
        )

        try refreshAllSessionsSync()
        refreshPendingPermissionsAsync()
    }

    /// Cleanly disconnects control, event, and data sockets WITHOUT killing
    /// `nd7d` or any live sessions/blocks.
    public func disconnect() {
        guard !disconnected else { return }
        disconnected = true
        eventReconnectTask?.cancel()
        eventReconnectTask = nil
        for task in dataReconnectTasks.values {
            task.cancel()
        }
        dataReconnectTasks.removeAll()
        dataReconnectAttempts.removeAll()
        everAttachedBlocks.removeAll()
        for timer in idleTimers.values {
            timer.cancel()
        }
        idleTimers.removeAll()
        eventStream?.stop()
        eventStream = nil
        for stream in dataStreams.values {
            stream.close()
        }
        dataStreams.removeAll()
        listeners.removeAll()
        controlClient.close()
    }

    // MARK: - Structural RPCs (`Nd7Backend`)

    private struct SandboxPolicyWire: Encodable {
        let allow_write_paths: [String]
        let deny_write_paths: [String]
        let allow_network: Bool
        let allow_keychain: Bool
        let allow_ssh_agent: Bool

        init(from policy: AimConfig.Sandbox.Policy) {
            self.allow_write_paths = policy.allowWritePaths
            self.deny_write_paths = policy.denyWritePaths
            self.allow_network = policy.allowNetwork
            self.allow_keychain = policy.allowKeychain
            self.allow_ssh_agent = policy.allowSSHAgent
        }
    }

    private func resolveSandboxDecision(
        launch: PaneLaunchSpec,
        cwd: String?
    ) -> Bool {
        let isAgent = launch.argv != nil || launch.program != .shell
        let agentKey: String? = switch launch.program {
        case .antigravity: "antigravity"
        case .claude: "claude"
        case .codex: "codex"
        case .opencode: "opencode"
        case .gemini: "gemini"
        default: launch.argv?.first
        }
        return sandboxConfig.shouldSandbox(
            isAgent: isAgent,
            agentKey: agentKey,
            cwd: cwd,
            explicitOverride: launch.sandboxed
        )
    }

    @discardableResult
    public func createSession(
        label: String, workingDirectory: String, program: ProgramKind
    ) -> SessionID {
        createSession(
            label: label,
            workingDirectory: workingDirectory,
            launch: PaneLaunchSpec(program: program)
        )
    }

    @discardableResult
    public func createSession(
        label: String, workingDirectory: String, launch: PaneLaunchSpec
    ) -> SessionID {
        struct Params: Encodable {
            let label: String?
            let argv: [String]?
            let cwd: String?
            let no_sandbox: Bool
            let sandbox_policy: SandboxPolicyWire?
            let env: [String: String]?
        }
        let cwd: String? = workingDirectory.isEmpty ? nil : workingDirectory
        let useSandbox = resolveSandboxDecision(launch: launch, cwd: cwd)
        let params = Params(
            label: label.isEmpty ? nil : label,
            argv: resolvedArgv(for: launch),
            cwd: cwd,
            no_sandbox: !useSandbox,
            sandbox_policy: useSandbox ? SandboxPolicyWire(from: sandboxConfig.policy) : nil,
            env: launch.env.isEmpty ? nil : launch.env
        )
        do {
            let res: Nd7dSessionCreateResult = try controlClient.call(
                "session.create", params: params
            )
            upsertSessionView(res.session)
            return SessionID(rawValue: res.session.id)
        } catch {
            fputs("aim: session.create failed: \(error.localizedDescription)\n", stderr)
            return SessionID()
        }
    }

    @discardableResult
    public func newWindow(
        in session: SessionID, label: String, workingDirectory: String, program: ProgramKind
    ) -> WindowID? {
        newWindow(
            in: session,
            label: label,
            workingDirectory: workingDirectory,
            launch: PaneLaunchSpec(program: program)
        )
    }

    @discardableResult
    public func newWindow(
        in session: SessionID, label: String, workingDirectory: String, launch: PaneLaunchSpec
    ) -> WindowID? {
        struct Params: Encodable {
            let session: String
            let label: String?
            let argv: [String]?
            let cwd: String?
            let focus: Bool
            let no_sandbox: Bool
            let sandbox_policy: SandboxPolicyWire?
            let env: [String: String]?
        }
        let explicitLabel: String? = (label.isEmpty || label == "Shell") ? nil : label
        let cwd: String? = workingDirectory.isEmpty ? nil : workingDirectory
        let useSandbox = resolveSandboxDecision(launch: launch, cwd: cwd)
        let params = Params(
            session: session.rawValue,
            label: explicitLabel,
            argv: resolvedArgv(for: launch),
            cwd: cwd,
            focus: true,
            no_sandbox: !useSandbox,
            sandbox_policy: useSandbox ? SandboxPolicyWire(from: sandboxConfig.policy) : nil,
            env: launch.env.isEmpty ? nil : launch.env
        )
        do {
            let res: Nd7dSessionNewWindowResult = try controlClient.call(
                "session.new_window", params: params
            )
            let winID = WindowID(rawValue: res.windowId)
            if let explicitLabel {
                windowLabels[winID] = explicitLabel
            }
            upsertSessionView(res.session)
            return winID
        } catch {
            fputs("aim: session.new_window failed: \(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    @discardableResult
    public func splitBlock(_ block: BlockID, axis: SplitAxis) -> BlockID? {
        splitBlock(block, axis: axis, launch: PaneLaunchSpec(program: .shell))
    }

    @discardableResult
    public func splitBlock(_ block: BlockID, axis: SplitAxis, launch: PaneLaunchSpec) -> BlockID? {
        struct Params: Encodable {
            let block: String
            let direction: String
            let argv: [String]?
            let cwd: String?
            let focus: Bool
            let no_sandbox: Bool
            let sandbox_policy: SandboxPolicyWire?
            let env: [String: String]?
        }
        let sourceCwd = currentBlock(block)?.workingDirectory
        let cwd: String? = (sourceCwd?.isEmpty == false ? sourceCwd : nil)
        let useSandbox = resolveSandboxDecision(launch: launch, cwd: cwd)
        let params = Params(
            block: block.rawValue,
            direction: axis == .horizontal ? "right" : "down",
            argv: resolvedArgv(for: launch),
            cwd: cwd,
            focus: true,
            no_sandbox: !useSandbox,
            sandbox_policy: useSandbox ? SandboxPolicyWire(from: sandboxConfig.policy) : nil,
            env: launch.env.isEmpty ? nil : launch.env
        )
        do {
            let res: Nd7dSessionNewSplitResult = try controlClient.call(
                "session.new_split", params: params
            )
            upsertSessionView(res.session)
            return BlockID(rawValue: res.blockId)
        } catch {
            fputs("aim: session.new_split failed: \(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    public func respawnBlock(_ block: BlockID, sandboxed: Bool) {
        struct Params: Encodable {
            let block: String
            let cwd: String?
            let no_sandbox: Bool
            let sandboxed: Bool
            let sandbox_policy: SandboxPolicyWire?
        }
        let sourceCwd = currentBlock(block)?.workingDirectory
        let cwd: String? = (sourceCwd?.isEmpty == false ? sourceCwd : nil)
        let params = Params(
            block: block.rawValue,
            cwd: cwd,
            no_sandbox: !sandboxed,
            sandboxed: sandboxed,
            sandbox_policy: sandboxed ? SandboxPolicyWire(from: sandboxConfig.policy) : nil
        )
        do {
            let _: Nd7dBlockView = try controlClient.call("block.respawn", params: params)
            if let place = place(ofBlock: block) {
                refreshSessionAsync(sessions[place.session].id)
            }
        } catch {
            fputs("aim: block.respawn failed: \(error.localizedDescription)\n", stderr)
        }
    }

    public func closeBlock(_ block: BlockID) {
        struct Params: Encodable {
            let block: String
        }
        closeDataStream(for: block)
        do {
            let res: Nd7dBlockCloseResult = try controlClient.call(
                "block.close", params: Params(block: block.rawValue)
            )
            if res.sessionDestroyed {
                removeSession(containingBlock: block)
            } else if let view = res.session {
                upsertSessionView(view)
            }
        } catch {
            fputs("aim: block.close failed: \(error.localizedDescription)\n", stderr)
        }
    }

    public func closeWindow(_ window: WindowID, in session: SessionID) {
        struct Params: Encodable {
            let session: String
            let window: String
        }
        if let place = place(ofWindow: window) {
            for block in sessions[place.session].windows[place.window].layout.leaves {
                closeDataStream(for: block)
            }
        }
        windowLabels.removeValue(forKey: window)
        do {
            let res: Nd7dSessionCloseWindowResult = try controlClient.call(
                "session.close_window",
                params: Params(session: session.rawValue, window: window.rawValue)
            )
            if res.sessionDestroyed {
                sessions.removeAll { $0.id == session }
            } else if let view = res.session {
                upsertSessionView(view)
            }
        } catch {
            fputs("aim: session.close_window failed: \(error.localizedDescription)\n", stderr)
        }
    }

    public func destroySession(_ session: SessionID) {
        struct Params: Encodable {
            let session: String
        }
        if let existing = sessions.first(where: { $0.id == session }) {
            for win in existing.windows {
                windowLabels.removeValue(forKey: win.id)
                for block in win.layout.leaves {
                    closeDataStream(for: block)
                }
            }
        }
        do {
            let _: Nd7dSessionDestroyResult = try controlClient.call(
                "session.destroy", params: Params(session: session.rawValue)
            )
            sessions.removeAll { $0.id == session }
        } catch {
            fputs("aim: session.destroy failed: \(error.localizedDescription)\n", stderr)
        }
    }

    public func renameSession(_ session: SessionID, label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let idx = sessions.firstIndex(where: { $0.id == session }) {
            sessions[idx].label = trimmed
        }
        struct Params: Encodable {
            let session: String
            let label: String
        }
        do {
            let view: Nd7dSessionView = try controlClient.call(
                "session.set_label", params: Params(session: session.rawValue, label: trimmed)
            )
            upsertSessionView(view)
        } catch {
            fputs("aim: session.set_label failed: \(error.localizedDescription)\n", stderr)
        }
    }

    public func setLabel(_ label: String, forWindow window: WindowID) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        windowLabels[window] = trimmed
        guard let place = place(ofWindow: window) else { return }
        let sessionID = sessions[place.session].id
        sessions[place.session].windows[place.window].label = trimmed

        struct Params: Encodable {
            let session: String
            let window: String
            let label: String
        }
        do {
            let view: Nd7dSessionView = try controlClient.call(
                "window.set_label",
                params: Params(session: sessionID.rawValue, window: window.rawValue, label: trimmed)
            )
            windowLabels.removeValue(forKey: window)
            upsertSessionView(view)
        } catch let Nd7dWireError.rpcError(code, _) where code == "method_not_found" {
            // Older nd7d without `window.set_label`: keep the local optimistic
            // label cleanly without spamming stderr.
        } catch {
            fputs("aim: window.set_label failed: \(error.localizedDescription)\n", stderr)
        }
    }

    public func setLabel(_ label: String, forBlock block: BlockID) {
        guard let place = place(ofBlock: block),
              sessions[place.session].windows[place.window].blocks[block]?.label != label
        else { return }
        sessions[place.session].windows[place.window].blocks[block]?.label = label
    }

    public func setWorkingDirectory(_ path: String, forBlock block: BlockID) {
        guard !path.isEmpty,
              let place = place(ofBlock: block),
              sessions[place.session].windows[place.window].blocks[block]?.workingDirectory != path
        else { return }
        sessions[place.session].windows[place.window].blocks[block]?.workingDirectory = path
    }

    public func focusBlock(_ block: BlockID) {
        guard let place = place(ofBlock: block),
              sessions[place.session].windows[place.window].focusedBlock != block
        else { return }
        sessions[place.session].windows[place.window].focusedBlock = block

        struct Params: Encodable { let block: String }
        let client = controlClient
        let raw = block.rawValue
        refreshQueue.async {
            let _: Nd7dSessionView? = try? client.call(
                "session.focus_block", params: Params(block: raw)
            )
        }
    }

    public func resolvePermission(
        _ requestID: RequestID,
        approved: Bool,
        scope: PermissionScope?,
        channel: PermissionResolutionChannel,
        note: String?
    ) {
        pendingPermissions.removeAll { $0.id == requestID }

        struct Params: Encodable {
            let request_id: String
            let decision: String
            let scope: Nd7dPermissionScope?
            let note: String?
            let channel: String
        }
        let params = Params(
            request_id: requestID.rawValue,
            decision: approved ? "approved" : "denied",
            scope: approved ? scope.map(Nd7dPermissionScope.init(from:)) : nil,
            note: note,
            channel: channel.rawValue
        )
        let client = controlClient
        refreshQueue.async { [weak self] in
            do {
                let _: Nd7dPermissionRequestView = try client.call(
                    "permission.resolve", params: params
                )
            } catch let Nd7dWireError.rpcError(code, _) where code == "method_not_found" {
                // Older nd7d without F6 permission RPCs.
            } catch {
                fputs("aim: permission.resolve failed: \(error.localizedDescription)\n", stderr)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.refreshPendingPermissionsAsync()
                }
            }
        }
    }

    public func moveFocus(_ direction: FocusDirection, in window: WindowID) {
        guard let place = place(ofWindow: window) else { return }
        let sessionID = sessions[place.session].id
        struct Params: Encodable {
            let session: String
            let window: String
            let direction: String
        }
        let dirStr: String = switch direction {
        case .left: "left"
        case .right: "right"
        case .up: "up"
        case .down: "down"
        }
        do {
            let view: Nd7dSessionView = try controlClient.call(
                "session.focus_direction",
                params: Params(session: sessionID.rawValue, window: window.rawValue, direction: dirStr)
            )
            upsertSessionView(view)
        } catch {
            fputs("aim: session.focus_direction failed: \(error.localizedDescription)\n", stderr)
        }
    }

    public func toggleZoom(in window: WindowID) {
        guard let place = place(ofWindow: window) else { return }
        let win = sessions[place.session].windows[place.window]
        guard let targetBlock = win.zoomedBlock ?? win.focusedBlock ?? win.layout.leaves.first else {
            return
        }
        struct Params: Encodable { let block: String }
        do {
            let view: Nd7dSessionView = try controlClient.call(
                "session.zoom_block", params: Params(block: targetBlock.rawValue)
            )
            upsertSessionView(view)
        } catch {
            fputs("aim: session.zoom_block failed: \(error.localizedDescription)\n", stderr)
        }
    }

    public func setRatio(_ ratio: Double, ofSplit split: SplitID, in window: WindowID) {
        let clamped = min(0.9, max(0.1, ratio))
        if let place = place(ofWindow: window) {
            sessions[place.session].windows[place.window].layout =
                sessions[place.session].windows[place.window].layout.settingRatio(split, clamped)
        }
        struct Params: Encodable {
            let split: String
            let ratio: Double
        }
        let client = controlClient
        let raw = split.rawValue
        refreshQueue.async {
            let _: Nd7dSessionView? = try? client.call(
                "session.resize_pane", params: Params(split: raw, ratio: clamped)
            )
        }
    }

    public func moveSession(_ session: SessionID, toIndex index: Int) {
        guard let srcIdx = sessions.firstIndex(where: { $0.id == session }) else { return }
        let maxIdx = max(0, sessions.count - 1)
        let dstIdx = min(max(0, index), maxIdx)
        guard srcIdx != dstIdx else { return }

        // Optimistic main-actor update for immediate drag-and-drop response.
        let moved = sessions.remove(at: srcIdx)
        sessions.insert(moved, at: dstIdx)

        struct Params: Encodable {
            let session: String
            let index: Int
        }
        do {
            let res: Nd7dSessionListResult = try controlClient.call(
                "session.reorder",
                params: Params(session: session.rawValue, index: dstIdx)
            )
            applySessionOrder(res.sessions.map { SessionID(rawValue: $0.id) })
        } catch let Nd7dWireError.rpcError(code, _) where code == "method_not_found" {
            // Older nd7d without `session.reorder`: keep the local optimistic order.
        } catch {
            fputs("aim: session.reorder failed: \(error.localizedDescription)\n", stderr)
            refreshAllSessionsAsync()
        }
    }

    public func moveWindow(
        _ window: WindowID, toSession targetSession: SessionID, atIndex index: Int?
    ) {
        guard let srcPlace = place(ofWindow: window),
              let dstSessionIdx = sessions.firstIndex(where: { $0.id == targetSession })
        else { return }
        let srcSessionID = sessions[srcPlace.session].id

        let resolvedIndex: Int
        if srcPlace.session == dstSessionIdx {
            let maxIdx = max(0, sessions[dstSessionIdx].windows.count - 1)
            resolvedIndex = min(max(0, index ?? maxIdx), maxIdx)
            guard srcPlace.window != resolvedIndex else { return }
            let moved = sessions[dstSessionIdx].windows.remove(at: srcPlace.window)
            sessions[dstSessionIdx].windows.insert(moved, at: resolvedIndex)
        } else {
            let moved = sessions[srcPlace.session].windows.remove(at: srcPlace.window)
            let dstLen = sessions[dstSessionIdx].windows.count
            resolvedIndex = min(max(0, index ?? dstLen), dstLen)
            sessions[dstSessionIdx].windows.insert(moved, at: resolvedIndex)
            if sessions[srcPlace.session].windows.isEmpty {
                sessions.remove(at: srcPlace.session)
            }
        }

        struct Params: Encodable {
            let window: String
            let target_session: String
            let index: Int?
        }
        do {
            let res: Nd7dWindowMoveResult = try controlClient.call(
                "window.move",
                params: Params(
                    window: window.rawValue,
                    target_session: targetSession.rawValue,
                    index: resolvedIndex
                )
            )
            // Apply target session FIRST so moved blocks remain live across
            // sessions before updating/removing the source session.
            upsertSessionView(res.targetSession)
            if res.sourceSessionDestroyed {
                sessions.removeAll { $0.id == srcSessionID }
            } else if let srcView = res.sourceSession {
                upsertSessionView(srcView)
            }
        } catch let Nd7dWireError.rpcError(code, _) where code == "method_not_found" {
            // Older nd7d without `window.move`: keep the local optimistic arrangement.
        } catch {
            fputs("aim: window.move failed: \(error.localizedDescription)\n", stderr)
            refreshAllSessionsAsync()
        }
    }

    public func swapBlocks(_ a: BlockID, _ b: BlockID, in window: WindowID) {
        guard a != b,
              let place = place(ofWindow: window),
              sessions[place.session].windows[place.window].blocks[a] != nil,
              sessions[place.session].windows[place.window].blocks[b] != nil
        else { return }

        // Optimistic swap so split panes animate immediately.
        sessions[place.session].windows[place.window].layout =
            sessions[place.session].windows[place.window].layout.swapping(a, b)

        struct Params: Encodable {
            let a: String
            let b: String
        }
        do {
            let view: Nd7dSessionView = try controlClient.call(
                "session.swap_blocks",
                params: Params(a: a.rawValue, b: b.rawValue)
            )
            upsertSessionView(view)
        } catch {
            fputs("aim: session.swap_blocks failed: \(error.localizedDescription)\n", stderr)
            refreshSessionAsync(sessions[place.session].id)
        }
    }

    // MARK: - Binary data plane (`data.attach`, 0x01..0x04)

    public func sendInput(_ data: Data, to block: BlockID) {
        lastInput[block] = Date()
        dataStreams[block]?.sendInput(data)
    }

    public func resizeBlock(_ block: BlockID, to grid: GridSize) {
        guard grid.columns > 0, grid.rows > 0 else { return }
        grids[block] = grid
        dataStreams[block]?.sendResize(
            columns: grid.columns,
            rows: grid.rows,
            cellWidthPx: grid.cellWidthPx,
            cellHeightPx: grid.cellHeightPx
        )
    }

    public func subscribeToOutput(
        of block: BlockID, handler: @escaping (Data) -> Void
    ) -> OutputSubscription {
        let id = nextListenerID
        nextListenerID += 1
        listeners.append(Listener(id: id, block: block, handler: handler))
        ensureDataStream(for: block)
        return OutputSubscription { [weak self] in
            guard let self else { return }
            self.listeners.removeAll { $0.id == id }
            if !self.listeners.contains(where: { $0.block == block }) {
                self.closeDataStream(for: block)
            }
        }
    }

    private func ensureDataStream(for block: BlockID) {
        guard !disconnected, dataStreams[block] == nil else { return }
        dataReconnectTasks.removeValue(forKey: block)?.cancel()
        let isReattach = everAttachedBlocks.contains(block)
        do {
            let stream = try Nd7dDataStream(
                socketPath: socketPath,
                blockID: block,
                onSnapshot: { [weak self] data in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            if isReattach, !data.starts(with: Data("\u{1B}c".utf8)) {
                                var resetSnapshot = Self.resyncResetPrefix
                                resetSnapshot.append(data)
                                self.emit(resetSnapshot, from: block)
                            } else {
                                self.emit(data, from: block)
                            }
                        }
                    }
                },
                onOutput: { [weak self] data in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.handleLiveOutput(data, from: block)
                        }
                    }
                },
                onClose: { [weak self] in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.handleDataStreamClose(for: block)
                        }
                    }
                }
            )
            dataStreams[block] = stream
            dataReconnectAttempts.removeValue(forKey: block)
            everAttachedBlocks.insert(block)
            if let grid = grids[block] {
                stream.sendResize(
                    columns: grid.columns,
                    rows: grid.rows,
                    cellWidthPx: grid.cellWidthPx,
                    cellHeightPx: grid.cellHeightPx
                )
            }
        } catch {
            fputs("aim: data.attach(\(block.rawValue)) failed: \(error.localizedDescription)\n", stderr)
            scheduleDataStreamReconnect(for: block)
        }
    }

    private func handleDataStreamClose(for block: BlockID) {
        dataStreams[block] = nil
        guard !disconnected else { return }
        guard listeners.contains(where: { $0.block == block }),
              place(ofBlock: block) != nil
        else { return }
        scheduleDataStreamReconnect(for: block)
    }

    private func scheduleDataStreamReconnect(for block: BlockID) {
        guard !disconnected,
              dataReconnectTasks[block] == nil,
              listeners.contains(where: { $0.block == block }),
              place(ofBlock: block) != nil
        else { return }

        let attempt = dataReconnectAttempts[block] ?? 0
        let delay = Self.reconnectBackoffSeconds[min(attempt, Self.reconnectBackoffSeconds.count - 1)]
        dataReconnectAttempts[block] = attempt + 1

        dataReconnectTasks[block] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.disconnected else { return }
            self.dataReconnectTasks.removeValue(forKey: block)
            guard self.listeners.contains(where: { $0.block == block }),
                  self.place(ofBlock: block) != nil
            else { return }
            self.ensureDataStream(for: block)
        }
    }

    private func handleEventStreamDisconnect() {
        guard !disconnected else { return }
        eventStream = nil
        scheduleEventStreamReconnect()
    }

    private func scheduleEventStreamReconnect() {
        guard !disconnected, eventReconnectTask == nil else { return }
        let attempt = eventReconnectAttempt
        let delay = Self.reconnectBackoffSeconds[min(attempt, Self.reconnectBackoffSeconds.count - 1)]
        eventReconnectAttempt = attempt + 1

        let path = socketPath
        eventReconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.disconnected else { return }
            self.eventReconnectTask = nil

            let queue = self.refreshQueue
            queue.async { [weak self] in
                do {
                    let stream = try Nd7dEventStream(
                        socketPath: path,
                        onEvent: { [weak self] event in
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated {
                                    self?.handleEvent(event)
                                }
                            }
                        },
                        onDisconnect: { [weak self] in
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated {
                                    self?.handleEventStreamDisconnect()
                                }
                            }
                        }
                    )
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self else {
                                stream.stop()
                                return
                            }
                            if self.disconnected {
                                stream.stop()
                                return
                            }
                            self.eventStream = stream
                            self.eventReconnectAttempt = 0
                            self.refreshAllSessionsAsync()
                            self.refreshPendingPermissionsAsync()
                        }
                    }
                } catch {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.scheduleEventStreamReconnect()
                        }
                    }
                }
            }
        }
    }

    private func closeDataStream(for block: BlockID) {
        dataReconnectTasks.removeValue(forKey: block)?.cancel()
        dataReconnectAttempts.removeValue(forKey: block)
        everAttachedBlocks.remove(block)
        dataStreams.removeValue(forKey: block)?.close()
        idleTimers.removeValue(forKey: block)?.cancel()
        lastInput.removeValue(forKey: block)
        lastOutput.removeValue(forKey: block)
    }

    private func emit(_ data: Data, from block: BlockID) {
        for listener in listeners where listener.block == block {
            listener.handler(data)
        }
    }

    private func handleLiveOutput(_ data: Data, from block: BlockID) {
        emit(data, from: block)
        guard let current = currentBlock(block) else { return }

        // Semantic agent attention from `nd7d` owns status when present.
        if current.attentionState != .unknown {
            return
        }
        // An idle interactive shell prompt never shows a loading indicator.
        if current.isAtShellPrompt {
            idleTimers[block]?.cancel()
            idleTimers.removeValue(forKey: block)
            if case .busy = current.activity {
                setActivity(.idle, for: block)
            }
            return
        }

        let now = Date()
        let isEcho = lastInput[block].map { now.timeIntervalSince($0) < Self.echoWindowSeconds } ?? false
        if !isEcho {
            lastOutput[block] = now
            setActivity(.busy, for: block)
            scheduleIdleCheck(for: block)
        } else if case .busy = current.activity {
            // Keep the idle check alive instead of letting echo output leave
            // `.busy` stuck forever after the earlier timer wakes up early.
            lastOutput[block] = now
            scheduleIdleCheck(for: block)
        }
    }

    private func scheduleIdleCheck(for block: BlockID) {
        idleTimers[block]?.cancel()
        let quiet = Self.quietPeriodSeconds
        idleTimers[block] = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let elapsed = self.lastOutput[block].map { Date().timeIntervalSince($0) } ?? quiet
                let remaining = quiet - elapsed
                if remaining > 0.01 {
                    try? await Task.sleep(for: .seconds(remaining))
                    continue
                }
                if let current = self.currentBlock(block),
                   current.attentionState == .unknown,
                   case .busy = current.activity
                {
                    self.setActivity(.idle, for: block)
                }
                self.idleTimers.removeValue(forKey: block)
                return
            }
        }
    }

    // MARK: - Live server events & session sync

    private func handleEvent(_ event: Nd7dEventFrame) {
        guard !disconnected else { return }

        switch event.event {
        case "session.destroyed":
            if let rawSession = event.payload.session {
                let sid = SessionID(rawValue: rawSession)
                let otherLiveBlocks = Set(
                    sessions
                        .filter { $0.id != sid }
                        .flatMap(\.windows)
                        .flatMap(\.layout.leaves)
                )
                if let existing = sessions.first(where: { $0.id == sid }) {
                    for bid in existing.windows.flatMap(\.layout.leaves)
                    where !otherLiveBlocks.contains(bid) {
                        closeDataStream(for: bid)
                    }
                }
                sessions.removeAll { $0.id == sid }
                pendingPermissions.removeAll { $0.sessionID == sid }
            }

        case "sessions.reordered":
            refreshAllSessionsAsync()

        case "block.exited":
            guard let rawBlock = event.payload.block else { return }
            let bid = BlockID(rawValue: rawBlock)
            let code = event.payload.exitCode ?? 0
            let exitingBlock = currentBlock(bid)
            let hadInput = lastInput[bid] != nil
            setActivity(.exited(code: code), for: bid)
            pendingPermissions.removeAll { $0.blockID == bid }
            if shouldAutoCloseBlockOnExit(
                exitCode: code,
                isShell: exitingBlock?.isRootShell ?? (exitingBlock?.program.isShell ?? false),
                hadUserInput: hadInput,
                closeOnCleanExit: closeOnCleanExit
            ) {
                closeBlock(bid)
            }

        case "permission.requested", "permission.resolved", "permission.expired", "permission.consumed":
            refreshPendingPermissionsAsync()
            if let rawSession = event.payload.session {
                refreshSessionAsync(SessionID(rawValue: rawSession))
            }

        default:
            if let rawSession = event.payload.session {
                refreshSessionAsync(SessionID(rawValue: rawSession))
            } else {
                refreshAllSessionsAsync()
            }
        }
    }

    /// Forces a synchronous refresh of every session from `nd7d`.
    public func refreshAllSessionsSync() throws {
        struct ViewParams: Encodable { let session: String }
        let list: Nd7dSessionListResult = try controlClient.call(
            "session.list", params: Nd7dEmptyParams()
        )
        var loaded: [Session] = []
        for (idx, summary) in list.sessions.enumerated() {
            if let view: Nd7dSessionView = try? controlClient.call(
                "session.view", params: ViewParams(session: summary.id)
            ) {
                let sid = SessionID(rawValue: view.id)
                let existing = sessions.first(where: { $0.id == sid })
                loaded.append(applyWindowLabelOverrides(
                    view.toSession(existing: existing, fallbackIndex: idx + 1),
                    from: view
                ))
            }
        }
        sessions = loaded
    }

    private func refreshPendingPermissionsAsync() {
        guard !disconnected else { return }
        struct Params: Encodable {
            let status_filter: String
        }
        let client = controlClient
        refreshQueue.async { [weak self] in
            guard let res: Nd7dPermissionListResult = try? client.call(
                "permission.list", params: Params(status_filter: "pending")
            ) else { return }
            let mapped = res.requests
                .map { $0.toPermissionRequest() }
                .filter { $0.status == .pending }
                .sorted { $0.createdAt < $1.createdAt }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.disconnected else { return }
                    if self.pendingPermissions != mapped {
                        self.pendingPermissions = mapped
                    }
                }
            }
        }
    }

    private func refreshSessionAsync(_ sessionID: SessionID) {
        struct ViewParams: Encodable { let session: String }
        let client = controlClient
        let raw = sessionID.rawValue
        refreshQueue.async { [weak self] in
            guard let view: Nd7dSessionView = try? client.call(
                "session.view", params: ViewParams(session: raw)
            ) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.upsertSessionView(view)
                }
            }
        }
    }

    private func refreshAllSessionsAsync() {
        let client = controlClient
        refreshQueue.async { [weak self] in
            struct ViewParams: Encodable { let session: String }
            guard let list: Nd7dSessionListResult = try? client.call(
                "session.list", params: Nd7dEmptyParams()
            ) else { return }
            var views: [Nd7dSessionView] = []
            for summary in list.sessions {
                if let view: Nd7dSessionView = try? client.call(
                    "session.view", params: ViewParams(session: summary.id)
                ) {
                    views.append(view)
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.disconnected else { return }
                    self.sessions = views.enumerated().map { idx, view in
                        let sid = SessionID(rawValue: view.id)
                        let existing = self.sessions.first(where: { $0.id == sid })
                        return self.applyWindowLabelOverrides(
                            view.toSession(existing: existing, fallbackIndex: idx + 1),
                            from: view
                        )
                    }
                }
            }
        }
    }

    private func applySessionOrder(_ orderedIDs: [SessionID]) {
        guard !orderedIDs.isEmpty else { return }
        var byID: [SessionID: Session] = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        var reordered: [Session] = []
        reordered.reserveCapacity(sessions.count)
        for sid in orderedIDs {
            if let session = byID.removeValue(forKey: sid) {
                reordered.append(session)
            }
        }
        // Preserve any sessions not yet in the list in their relative order.
        for session in sessions where byID[session.id] != nil {
            reordered.append(session)
        }
        sessions = reordered
    }

    private func upsertSessionView(_ view: Nd7dSessionView) {
        let sid = SessionID(rawValue: view.id)
        if let idx = sessions.firstIndex(where: { $0.id == sid }) {
            let mapped = applyWindowLabelOverrides(
                view.toSession(existing: sessions[idx], fallbackIndex: idx + 1),
                from: view
            )
            let previousBlocks = Set(sessions[idx].windows.flatMap(\.layout.leaves))
            sessions[idx] = mapped
            // Only close data streams for blocks that do not exist in ANY live
            // session (a window moved across sessions keeps its blocks live).
            let allLiveBlocks = Set(sessions.flatMap(\.windows).flatMap(\.layout.leaves))
            for bid in previousBlocks.subtracting(allLiveBlocks) {
                closeDataStream(for: bid)
            }
        } else {
            let mapped = applyWindowLabelOverrides(
                view.toSession(existing: nil, fallbackIndex: sessions.count + 1),
                from: view
            )
            sessions.append(mapped)
        }
    }

    /// Server-provided window labels always win (enabling live renames from
    /// agents and `nd7` CLI); local fallback labels only apply when the server
    /// reports `nil`/empty.
    private func applyWindowLabelOverrides(_ session: Session, from view: Nd7dSessionView) -> Session {
        let serverLabels: [WindowID: String] = view.windows.reduce(into: [:]) { map, win in
            if let label = win.label, !label.isEmpty {
                map[WindowID(rawValue: win.id)] = label
            }
        }
        var copy = session
        for i in copy.windows.indices {
            let wid = copy.windows[i].id
            if let serverLabel = serverLabels[wid] {
                windowLabels.removeValue(forKey: wid)
                copy.windows[i].label = serverLabel
            } else if let override = windowLabels[wid], !override.isEmpty {
                copy.windows[i].label = override
            }
        }
        return copy
    }

    private func removeSession(containingBlock block: BlockID) {
        if let idx = sessions.firstIndex(where: {
            $0.windows.contains { $0.blocks[block] != nil }
        }) {
            sessions.remove(at: idx)
        }
    }

    private func setActivity(_ activity: ActivityState, for block: BlockID) {
        guard let place = place(ofBlock: block),
              sessions[place.session].windows[place.window].blocks[block]?.activity != activity
        else { return }
        sessions[place.session].windows[place.window].blocks[block]?.activity = activity
    }

    private func defaultArgv() -> [String]? {
        guard let shellPath, !shellPath.isEmpty else { return nil }
        return [shellPath, "-l"]
    }

    private func resolvedArgv(for launch: PaneLaunchSpec) -> [String]? {
        guard var argv = launch.argv, !argv.isEmpty else {
            return defaultArgv()
        }
        let first = argv[0]
        if first.hasPrefix("~/") {
            argv[0] = NSHomeDirectory() + String(first.dropFirst())
            return argv
        }
        if first.hasPrefix("/") {
            return argv
        }
        // Bare command names (e.g. `claude`, `agy`, `opencode`) rely on the
        // user's login shell PATH (`~/.local/bin`, `/opt/homebrew/bin`,
        // `~/.opencode/bin`, nvm, etc.), which launchd's minimal PATH lacks.
        // Using `exec "$@"` replaces the login shell cleanly without expanding
        // interactive shell aliases.
        let loginShell = resolvedLoginShell()
        if loginShell.hasSuffix("/fish") {
            return [loginShell, "-lc", "exec $argv", "--"] + argv
        }
        let script = """
        command -v "$1" >/dev/null 2>&1 || PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
        exec "$@"
        """
        return [loginShell, "-lc", script, "--"] + argv
    }

    private func resolvedLoginShell() -> String {
        if let shellPath, !shellPath.isEmpty {
            return shellPath
        }
        if let entry = getpwuid(getuid()) {
            let path = String(cString: entry.pointee.pw_shell)
            if !path.isEmpty { return path }
        }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    private func currentBlock(_ block: BlockID) -> Block? {
        guard let place = place(ofBlock: block) else { return nil }
        return sessions[place.session].windows[place.window].blocks[block]
    }

    private struct Place {
        let session: Int
        let window: Int
    }

    private func place(ofWindow window: WindowID) -> Place? {
        for (sIdx, session) in sessions.enumerated() {
            if let wIdx = session.windows.firstIndex(where: { $0.id == window }) {
                return Place(session: sIdx, window: wIdx)
            }
        }
        return nil
    }

    private func place(ofBlock block: BlockID) -> Place? {
        for (sIdx, session) in sessions.enumerated() {
            for (wIdx, window) in session.windows.enumerated() where window.blocks[block] != nil {
                return Place(session: sIdx, window: wIdx)
            }
        }
        return nil
    }
}
