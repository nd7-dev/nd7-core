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
    public private(set) var remoteHosts: [RemoteHostInfo] = []
    public private(set) var hiddenSSHHosts: [String] = []
    public private(set) var blockLinkStatus: [BlockID: RemoteHostLinkStatus] = [:]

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
    public let hostsConfigURL: URL
    public private(set) var serverVersion: Nd7dServerVersionResult
    public private(set) var isDaemonDisconnected: Bool = false
    public private(set) var daemonDisconnectReason: String? = nil

    @ObservationIgnored private let controlClient: Nd7dControlClient
    @ObservationIgnored private var eventStream: Nd7dEventStream?
    @ObservationIgnored private var remoteEventStreams: [String: Nd7dEventStream] = [:]
    @ObservationIgnored private var remoteHostPollTask: Task<Void, Never>?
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
    @ObservationIgnored private let remoteRpcQueue = DispatchQueue(
        label: "dev.nd7.control.remote", qos: .userInitiated, attributes: .concurrent
    )
    @ObservationIgnored private var replacedWindowIDs: [WindowID: WindowID] = [:]
    @ObservationIgnored private var pendingSplits: [BlockID: (
        sessionID: SessionID,
        windowID: WindowID,
        anchorBlock: BlockID,
        axis: SplitAxis,
        block: Block,
        existingBlockIDs: Set<BlockID>
    )] = [:]
    @ObservationIgnored private var pendingWindows: [WindowID: (sessionID: SessionID, window: Window, existingWindowIDs: Set<WindowID>, explicitLabel: String?)] = [:]
    @ObservationIgnored private var pendingRemoteSessions: [SessionID: (host: String, placeholderWindowID: WindowID, existingSessionIDs: Set<SessionID>)] = [:]
    @ObservationIgnored private var connectingDataStreams: Set<BlockID> = []
    @ObservationIgnored private var dataAttachGeneration: [BlockID: UInt64] = [:]
    @ObservationIgnored private var lastRespawnReattachAt: [BlockID: Date] = [:]
    @ObservationIgnored private var respawningBlockUntil: [BlockID: Date] = [:]
    @ObservationIgnored private var connectingRemoteEventStreams: Set<String> = []
    @ObservationIgnored private var remoteHostGeneration: [String: UInt64] = [:]
    @ObservationIgnored private var remoteHostsRefreshSeq: UInt64 = 0
    @ObservationIgnored private var pendingDataInput: [BlockID: Data] = [:]
    @ObservationIgnored private var appliedSessionRevisions: [SessionID: UInt64] = [:]
    @ObservationIgnored private var destroyedSessionIDs: Set<SessionID> = []
    @ObservationIgnored private var disconnected = false
    @ObservationIgnored private var isIntentionalDaemonRestart = false

    private static func isPendingID(_ raw: String) -> Bool {
        raw.hasPrefix("pending-")
    }

    /// Returns `path` only when it names an existing directory on this Mac;
    /// otherwise returns `nil` so local `aimd` falls back cleanly to `$HOME`
    /// instead of rejecting `session.create` / `new_window` / `new_split` when
    /// a remote host's path (or deleted local directory) was passed.
    private static func validatedLocalCwd(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir),
              isDir.boolValue
        else { return nil }
        return path
    }

    private nonisolated static func callEphemeral<Params: Encodable, Result: Decodable>(
        socketPath: String,
        method: String,
        params: Params,
        host: String?
    ) throws -> Result {
        let client = try Nd7dControlClient(socketPath: socketPath)
        defer { client.close() }
        return try client.call(method, params: params, host: host)
    }

    public func consumeReplacedWindowID(for windowID: WindowID) -> WindowID? {
        replacedWindowIDs.removeValue(forKey: windowID)
    }

    internal func setSessionsForTesting(_ testSessions: [Session], remoteHosts testRemoteHosts: [RemoteHostInfo] = []) {
        sessions = testSessions
        remoteHosts = testRemoteHosts
    }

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
        timeoutSeconds: Double = 5.0,
        hostsConfigURL: URL = AimHostsConfig.defaultURL()
    ) throws {
        self.runDir = runDir
        self.socketPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path
        self.hostsConfigURL = hostsConfigURL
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
        let initialEventStreamID = UUID()
        let initialStream = try Nd7dEventStream(
            id: initialEventStreamID,
            socketPath: socketPath,
            autoStart: false,
            onEvent: { [weak self] event in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.eventStream?.id == initialEventStreamID else { return }
                        self.handleEvent(event)
                    }
                }
            },
            onDisconnect: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.handleEventStreamDisconnect(streamID: initialEventStreamID)
                    }
                }
            }
        )
        self.eventStream = initialStream
        initialStream.start()

        try refreshAllSessionsSync()
        refreshPendingPermissionsAsync()
        refreshRemoteHosts()
        startRemoteHostPolling()
    }

    /// Cleanly disconnects control, event, and data sockets WITHOUT killing
    /// `nd7d` or any live sessions/blocks.
    public func disconnect() {
        guard !disconnected else { return }
        disconnected = true
        eventReconnectTask?.cancel()
        eventReconnectTask = nil
        remoteHostPollTask?.cancel()
        remoteHostPollTask = nil
        for stream in remoteEventStreams.values {
            stream.stop()
        }
        remoteEventStreams.removeAll()
        connectingRemoteEventStreams.removeAll()
        for host in Array(remoteHostGeneration.keys) {
            remoteHostGeneration[host, default: 0] &+= 1
        }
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
        for block in Array(connectingDataStreams) {
            dataAttachGeneration[block, default: 0] &+= 1
        }
        connectingDataStreams.removeAll()
        pendingDataInput.removeAll()
        for stream in dataStreams.values {
            stream.close()
        }
        dataStreams.removeAll()
        listeners.removeAll()
        controlClient.close()
    }

    /// Triggers an immediate session snapshot (`server.snapshot`) on the running local `aimd`.
    @discardableResult
    public func saveSnapshotNow() throws -> Nd7dServerSnapshotResult {
        try Self.callEphemeral(
            socketPath: socketPath,
            method: "server.snapshot",
            params: Nd7dEmptyParams(),
            host: nil
        )
    }

    /// Gracefully restarts the local `aimd` daemon (preserving sessions, layouts,
    /// working directories, scrollback, and resumable agents unless `discardSnapshot`
    /// is `true`), reconnects the live event stream, refreshes sessions, and
    /// immediately reattaches every visible pane's data stream.
    @discardableResult
    public func restartDaemon(
        discardSnapshot: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> Nd7dServerVersionResult {
        let dir = runDir
        let sockPath = socketPath
        let queue = refreshQueue

        // Cancel pending reconnect timers before stopping so they don't race the restart.
        isIntentionalDaemonRestart = true
        defer { isIntentionalDaemonRestart = false }
        eventReconnectTask?.cancel()
        eventReconnectTask = nil
        eventStream?.stop()
        eventStream = nil

        let newVersion: Nd7dServerVersionResult
        do {
            newVersion = try await withCheckedThrowingContinuation { cont in
                queue.async {
                    do {
                        let version = try Nd7dLocator.restartDaemon(
                            runDir: dir,
                            discardSnapshot: discardSnapshot,
                            environment: environment
                        )
                        cont.resume(returning: version)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } catch {
            if !disconnected {
                isDaemonDisconnected = true
                daemonDisconnectReason = error.localizedDescription
                scheduleEventStreamReconnect()
            }
            throw error
        }

        guard !disconnected else { return newVersion }
        self.serverVersion = newVersion
        self.isDaemonDisconnected = false
        self.daemonDisconnectReason = nil
        self.eventReconnectAttempt = 0
        self.connectEventStreamNow(socketPath: sockPath)
        self.refreshAllSessionsAsync(reattachDataStreams: true)
        self.refreshPendingPermissionsAsync()
        return newVersion
    }

    /// Reconnects to `aimd` (autostarting it via `Nd7dLocator.ensureDaemonRunning`
    /// if the daemon exited or crashed), then reattaches the event stream and
    /// all live pane data streams.
    @discardableResult
    public func reconnectOrRestartDaemon(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> Nd7dServerVersionResult {
        let dir = runDir
        let sockPath = socketPath
        let queue = refreshQueue

        isIntentionalDaemonRestart = true
        defer { isIntentionalDaemonRestart = false }
        eventReconnectTask?.cancel()
        eventReconnectTask = nil
        eventStream?.stop()
        eventStream = nil

        let newVersion: Nd7dServerVersionResult
        do {
            newVersion = try await withCheckedThrowingContinuation { cont in
                queue.async {
                    do {
                        let version = try Nd7dLocator.ensureDaemonRunning(
                            runDir: dir,
                            environment: environment
                        )
                        cont.resume(returning: version)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } catch {
            if !disconnected {
                isDaemonDisconnected = true
                daemonDisconnectReason = error.localizedDescription
                scheduleEventStreamReconnect()
            }
            throw error
        }

        guard !disconnected else { return newVersion }
        self.serverVersion = newVersion
        self.isDaemonDisconnected = false
        self.daemonDisconnectReason = nil
        self.eventReconnectAttempt = 0
        self.connectEventStreamNow(socketPath: sockPath)
        self.refreshAllSessionsAsync(reattachDataStreams: true)
        self.refreshPendingPermissionsAsync()
        return newVersion
    }

    private func connectEventStreamNow(socketPath path: String) {
        guard !disconnected, eventStream == nil else { return }
        eventReconnectTask?.cancel()
        eventReconnectTask = nil
        let queue = refreshQueue
        let streamID = UUID()
        queue.async { [weak self] in
            do {
                let stream = try Nd7dEventStream(
                    id: streamID,
                    socketPath: path,
                    autoStart: false,
                    onEvent: { [weak self] event in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                guard let self, self.eventStream?.id == streamID else { return }
                                self.handleEvent(event)
                            }
                        }
                    },
                    onDisconnect: { [weak self] in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                self?.handleEventStreamDisconnect(streamID: streamID)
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
                        if self.disconnected || self.eventStream != nil || stream.hasEnded {
                            stream.stop()
                            return
                        }
                        self.eventStream = stream
                        self.eventReconnectAttempt = 0
                        self.isDaemonDisconnected = false
                        self.daemonDisconnectReason = nil
                        stream.start()
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, !self.disconnected else { return }
                        if !self.isIntentionalDaemonRestart {
                            self.isDaemonDisconnected = true
                            self.daemonDisconnectReason = error.localizedDescription
                        }
                        self.scheduleEventStreamReconnect()
                    }
                }
            }
        }
    }

    private func reattachMissingDataStreams(forBlocks candidateBlocks: Set<BlockID>? = nil) {
        guard !disconnected else { return }
        let activeListenerBlocks = Set(listeners.map(\.block))
        let targetBlocks = candidateBlocks.map { activeListenerBlocks.intersection($0) } ?? activeListenerBlocks
        guard !targetBlocks.isEmpty else { return }
        let connectedRemoteHosts = Set(
            remoteHosts.filter { $0.state == .connected }.map(\.name)
        )
        for block in targetBlocks {
            guard place(ofBlock: block) != nil,
                  dataStreams[block] == nil,
                  !connectingDataStreams.contains(block)
            else { continue }
            if let host = hostForBlock(block) {
                guard connectedRemoteHosts.contains(host) else { continue }
            } else if isDaemonDisconnected {
                continue
            }
            dataReconnectTasks.removeValue(forKey: block)?.cancel()
            dataReconnectAttempts[block] = 0
            ensureDataStream(for: block)
        }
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

    public nonisolated static func resolveSandboxDecision(
        launch: PaneLaunchSpec,
        cwd: String?,
        sandboxConfig: AimConfig.Sandbox
    ) -> Bool {
        let isAgent = !launch.program.isShell
            || (launch.argv.map { !BlockProcessInfo.isInteractiveShellArgv($0) } ?? false)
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

    private func resolveSandboxDecision(
        launch: PaneLaunchSpec,
        cwd: String?
    ) -> Bool {
        Self.resolveSandboxDecision(launch: launch, cwd: cwd, sandboxConfig: sandboxConfig)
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
        createSession(onHost: nil, label: label, workingDirectory: workingDirectory, launch: launch)
    }

    @discardableResult
    public func createSession(
        onHost host: String?,
        label: String,
        workingDirectory: String,
        launch: PaneLaunchSpec
    ) -> SessionID {
        struct Params: Encodable {
            let label: String?
            let argv: [String]?
            let cwd: String?
            let no_sandbox: Bool
            let sandbox_policy: SandboxPolicyWire?
            let env: [String: String]?
        }
        let isRemote = host != nil
        let cwd: String? = isRemote ? nil : Self.validatedLocalCwd(workingDirectory)
        let useSandbox = resolveSandboxDecision(launch: launch, cwd: cwd)
        let params = Params(
            label: label.isEmpty ? nil : label,
            argv: resolvedArgv(for: launch, isRemote: isRemote),
            cwd: cwd,
            no_sandbox: !useSandbox,
            sandbox_policy: (useSandbox && !isRemote) ? SandboxPolicyWire(from: sandboxConfig.policy) : nil,
            env: launch.env.isEmpty ? nil : launch.env
        )
        if let host {
            let placeholderSessionID = SessionID(rawValue: "pending-sess-\(UUID().uuidString)")
            let placeholderWindowID = WindowID(rawValue: "pending-win-\(UUID().uuidString)")
            let placeholderBlockID = BlockID(rawValue: "pending-blk-\(UUID().uuidString)")
            let placeholderBlock = Block(
                id: placeholderBlockID,
                label: "Opening on \(host)…",
                workingDirectory: "",
                program: launch.program,
                isPending: true
            )
            let placeholderWindow = Window(
                id: placeholderWindowID,
                label: label.isEmpty ? "Shell" : label,
                layout: .leaf(placeholderBlockID),
                blocks: [placeholderBlockID: placeholderBlock],
                focusedBlock: placeholderBlockID
            )
            let placeholderSession = Session(
                id: placeholderSessionID,
                label: label.isEmpty ? "Session \(sessions.filter { $0.host == host }.count + 1)" : label,
                windows: [placeholderWindow],
                host: host
            )
            let existingSessionIDs = Set(
                sessions
                    .filter { $0.host == host && !Self.isPendingID($0.id.rawValue) }
                    .map(\.id)
            )
            pendingRemoteSessions[placeholderSessionID] = (
                host: host,
                placeholderWindowID: placeholderWindowID,
                existingSessionIDs: existingSessionIDs
            )
            sessions.append(placeholderSession)

            let sockPath = socketPath
            let hostGen = remoteHostGeneration[host] ?? 0
            remoteRpcQueue.async { [weak self] in
                do {
                    let res: Nd7dSessionCreateResult = try Self.callEphemeral(
                        socketPath: sockPath,
                        method: "session.create",
                        params: params,
                        host: host
                    )
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(host, generation: hostGen) else { return }
                            let realSessionID = SessionID(rawValue: res.session.id)
                            let wasPending = self.pendingRemoteSessions.removeValue(
                                forKey: placeholderSessionID
                            ) != nil
                            self.recordConfirmedRemoteSessionID(realSessionID, host: host)
                            self.sessions.removeAll { $0.id == placeholderSessionID }
                            if wasPending, let firstWin = res.session.windows.first {
                                self.replacedWindowIDs[placeholderWindowID] = WindowID(rawValue: firstWin.id)
                            }
                            self.upsertSessionView(res.session, host: host)
                            self.refreshRemoteHosts()
                        }
                    }
                } catch {
                    fputs("aim: session.create failed: \(error.localizedDescription)\n", stderr)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(host, generation: hostGen) else { return }
                            self.pendingRemoteSessions.removeValue(forKey: placeholderSessionID)
                            self.sessions.removeAll { $0.id == placeholderSessionID }
                        }
                    }
                }
            }
            return placeholderSessionID
        }

        do {
            let res: Nd7dSessionCreateResult = try controlClient.call(
                "session.create", params: params, host: host
            )
            upsertSessionView(res.session, host: host)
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
        let targetHost = hostForSession(session)
        let isRemote = targetHost != nil
        let explicitLabel: String? = (label.isEmpty || label == "Shell") ? nil : label
        let cwd: String?
        if isRemote {
            cwd = workingDirectory.isEmpty ? nil : workingDirectory
        } else {
            cwd = Self.validatedLocalCwd(workingDirectory)
        }
        let useSandbox = resolveSandboxDecision(launch: launch, cwd: cwd)
        let params = Params(
            session: session.rawValue,
            label: explicitLabel,
            argv: resolvedArgv(for: launch, isRemote: isRemote),
            cwd: cwd,
            focus: true,
            no_sandbox: !useSandbox,
            sandbox_policy: (useSandbox && !isRemote) ? SandboxPolicyWire(from: sandboxConfig.policy) : nil,
            env: launch.env.isEmpty ? nil : launch.env
        )
        if let targetHost {
            guard !Self.isPendingID(session.rawValue),
                  let sessionIdx = sessions.firstIndex(where: { $0.id == session })
            else { return nil }

            let placeholderWinID = WindowID(rawValue: "pending-win-\(UUID().uuidString)")
            let placeholderBlkID = BlockID(rawValue: "pending-blk-\(UUID().uuidString)")
            let placeholderBlock = Block(
                id: placeholderBlkID,
                label: "Opening on \(targetHost)…",
                workingDirectory: "",
                program: launch.program,
                isPending: true
            )
            let placeholderWindow = Window(
                id: placeholderWinID,
                label: explicitLabel ?? "Shell",
                layout: .leaf(placeholderBlkID),
                blocks: [placeholderBlkID: placeholderBlock],
                focusedBlock: placeholderBlkID
            )
            let existingWindowIDs = Set(
                sessions[sessionIdx].windows
                    .map(\.id)
                    .filter { !Self.isPendingID($0.rawValue) }
            )
            pendingWindows[placeholderWinID] = (
                sessionID: session,
                window: placeholderWindow,
                existingWindowIDs: existingWindowIDs,
                explicitLabel: explicitLabel
            )
            sessions[sessionIdx].windows.append(placeholderWindow)

            let sockPath = socketPath
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            remoteRpcQueue.async { [weak self] in
                do {
                    let res: Nd7dSessionNewWindowResult = try Self.callEphemeral(
                        socketPath: sockPath,
                        method: "session.new_window",
                        params: params,
                        host: targetHost
                    )
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            let realWinID = WindowID(rawValue: res.windowId)
                            if self.pendingWindows.removeValue(forKey: placeholderWinID) != nil {
                                self.replacedWindowIDs[placeholderWinID] = realWinID
                            }
                            self.recordConfirmedRemoteWindowID(realWinID, in: session)
                            if let explicitLabel {
                                self.windowLabels[realWinID] = explicitLabel
                            }
                            self.upsertSessionView(res.session, host: targetHost)
                        }
                    }
                } catch {
                    fputs("aim: session.new_window failed: \(error.localizedDescription)\n", stderr)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.pendingWindows.removeValue(forKey: placeholderWinID)
                            if let idx = self.sessions.firstIndex(where: { $0.id == session }) {
                                self.sessions[idx].windows.removeAll { $0.id == placeholderWinID }
                            }
                        }
                    }
                }
            }
            return placeholderWinID
        }

        do {
            let res: Nd7dSessionNewWindowResult = try controlClient.call(
                "session.new_window", params: params, host: targetHost
            )
            let winID = WindowID(rawValue: res.windowId)
            if let explicitLabel {
                windowLabels[winID] = explicitLabel
            }
            upsertSessionView(res.session, host: targetHost)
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
        let targetHost = hostForBlock(block)
        let isRemote = targetHost != nil
        let sourceCwd = currentBlock(block)?.workingDirectory
        let cwd: String? = isRemote
            ? (sourceCwd?.isEmpty == false ? sourceCwd : nil)
            : Self.validatedLocalCwd(sourceCwd)
        let useSandbox = resolveSandboxDecision(launch: launch, cwd: cwd)
        let params = Params(
            block: block.rawValue,
            direction: axis == .horizontal ? "right" : "down",
            argv: resolvedArgv(for: launch, isRemote: isRemote),
            cwd: cwd,
            focus: true,
            no_sandbox: !useSandbox,
            sandbox_policy: (useSandbox && !isRemote) ? SandboxPolicyWire(from: sandboxConfig.policy) : nil,
            env: launch.env.isEmpty ? nil : launch.env
        )
        if let targetHost {
            guard !Self.isPendingID(block.rawValue),
                  let place = place(ofBlock: block)
            else { return nil }

            let sessionID = sessions[place.session].id
            let windowID = sessions[place.session].windows[place.window].id
            let existingBlockIDs = Set(
                sessions[place.session].windows[place.window].blocks.keys
                    .filter { !Self.isPendingID($0.rawValue) }
            )
            let placeholderBlkID = BlockID(rawValue: "pending-blk-\(UUID().uuidString)")
            let placeholderBlock = Block(
                id: placeholderBlkID,
                label: "Opening on \(targetHost)…",
                workingDirectory: sourceCwd ?? "",
                program: launch.program,
                isPending: true
            )
            sessions[place.session].windows[place.window].blocks[placeholderBlkID] = placeholderBlock
            sessions[place.session].windows[place.window].layout =
                sessions[place.session].windows[place.window].layout.splitting(
                    block, with: placeholderBlkID, axis: axis
                )
            sessions[place.session].windows[place.window].focusedBlock = placeholderBlkID
            sessions[place.session].windows[place.window].zoomedBlock = nil
            pendingSplits[placeholderBlkID] = (
                sessionID: sessionID,
                windowID: windowID,
                anchorBlock: block,
                axis: axis,
                block: placeholderBlock,
                existingBlockIDs: existingBlockIDs
            )

            let sockPath = socketPath
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            remoteRpcQueue.async { [weak self] in
                do {
                    let res: Nd7dSessionNewSplitResult = try Self.callEphemeral(
                        socketPath: sockPath,
                        method: "session.new_split",
                        params: params,
                        host: targetHost
                    )
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            let realBlockID = BlockID(rawValue: res.blockId)
                            self.pendingSplits.removeValue(forKey: placeholderBlkID)
                            self.recordConfirmedRemoteSplitBlockID(
                                realBlockID,
                                in: sessionID,
                                window: windowID
                            )
                            self.upsertSessionView(res.session, host: targetHost)
                        }
                    }
                } catch {
                    fputs("aim: session.new_split failed: \(error.localizedDescription)\n", stderr)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.pendingSplits.removeValue(forKey: placeholderBlkID)
                            self.removeOptimisticBlock(placeholderBlkID)
                        }
                    }
                }
            }
            return placeholderBlkID
        }

        do {
            let res: Nd7dSessionNewSplitResult = try controlClient.call(
                "session.new_split", params: params, host: targetHost
            )
            upsertSessionView(res.session, host: targetHost)
            return BlockID(rawValue: res.blockId)
        } catch {
            fputs("aim: session.new_split failed: \(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    public func respawnBlock(_ block: BlockID, sandboxed: Bool) {
        guard !Self.isPendingID(block.rawValue) else { return }
        struct Params: Encodable {
            let block: String
            let cwd: String?
            let no_sandbox: Bool
            let sandboxed: Bool
            let sandbox_policy: SandboxPolicyWire?
        }
        let targetHost = hostForBlock(block)
        let isRemote = targetHost != nil
        let sourceCwd = currentBlock(block)?.workingDirectory
        let cwd: String? = isRemote
            ? (sourceCwd?.isEmpty == false ? sourceCwd : nil)
            : Self.validatedLocalCwd(sourceCwd)
        let params = Params(
            block: block.rawValue,
            cwd: cwd,
            no_sandbox: !sandboxed,
            sandboxed: sandboxed,
            sandbox_policy: (sandboxed && !isRemote) ? SandboxPolicyWire(from: sandboxConfig.policy) : nil
        )
        respawningBlockUntil[block] = Date().addingTimeInterval(4.0)
        if let targetHost {
            let sockPath = socketPath
            let sid = place(ofBlock: block).map { sessions[$0.session].id }
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            remoteRpcQueue.async { [weak self] in
                do {
                    let view: Nd7dBlockView = try Self.callEphemeral(
                        socketPath: sockPath,
                        method: "block.respawn",
                        params: params,
                        host: targetHost
                    )
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.respawningBlockUntil[block] = Date().addingTimeInterval(0.75)
                            self.applyRespawnedBlockView(view)
                            self.reattachDataStreamImmediately(for: block)
                            if let sid {
                                self.refreshSessionAsync(sid, host: targetHost)
                            }
                        }
                    }
                } catch {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.respawningBlockUntil[block] = nil
                        }
                    }
                    fputs("aim: block.respawn failed: \(error.localizedDescription)\n", stderr)
                }
            }
            return
        }
        do {
            let view: Nd7dBlockView = try controlClient.call(
                "block.respawn", params: params, host: targetHost
            )
            respawningBlockUntil[block] = Date().addingTimeInterval(0.75)
            applyRespawnedBlockView(view)
            reattachDataStreamImmediately(for: block)
            if let place = place(ofBlock: block) {
                refreshSessionAsync(sessions[place.session].id, host: targetHost)
            }
        } catch {
            respawningBlockUntil[block] = nil
            fputs("aim: block.respawn failed: \(error.localizedDescription)\n", stderr)
        }
    }

    public func closeBlock(_ block: BlockID) {
        struct Params: Encodable {
            let block: String
        }
        let targetHost = hostForBlock(block)
        closeDataStream(for: block)
        blockLinkStatus.removeValue(forKey: block)
        if Self.isPendingID(block.rawValue) {
            pendingSplits.removeValue(forKey: block)
            removeOptimisticBlock(block)
            return
        }
        if let targetHost {
            let owningSessionID = place(ofBlock: block).map { sessions[$0.session].id }
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            removeOptimisticBlock(block)
            let sockPath = socketPath
            remoteRpcQueue.async { [weak self] in
                do {
                    let res: Nd7dBlockCloseResult = try Self.callEphemeral(
                        socketPath: sockPath,
                        method: "block.close",
                        params: Params(block: block.rawValue),
                        host: targetHost
                    )
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            if res.sessionDestroyed {
                                if let owningSessionID {
                                    self.markSessionDestroyed(owningSessionID)
                                } else {
                                    self.removeSession(containingBlock: block)
                                }
                            } else if let view = res.session {
                                self.upsertSessionView(view, host: targetHost)
                            }
                        }
                    }
                } catch {
                    fputs("aim: block.close failed: \(error.localizedDescription)\n", stderr)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.refreshAllSessionsAsync(host: targetHost)
                        }
                    }
                }
            }
            return
        }
        do {
            let res: Nd7dBlockCloseResult = try controlClient.call(
                "block.close", params: Params(block: block.rawValue), host: targetHost
            )
            if res.sessionDestroyed {
                removeSession(containingBlock: block)
            } else if let view = res.session {
                upsertSessionView(view, host: targetHost)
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
        let targetHost = hostForSession(session)
        if let place = place(ofWindow: window) {
            for block in sessions[place.session].windows[place.window].layout.leaves {
                closeDataStream(for: block)
                blockLinkStatus.removeValue(forKey: block)
            }
        }
        windowLabels.removeValue(forKey: window)
        if Self.isPendingID(window.rawValue) {
            pendingWindows.removeValue(forKey: window)
            if let idx = sessions.firstIndex(where: { $0.id == session }) {
                sessions[idx].windows.removeAll { $0.id == window }
                if sessions[idx].windows.isEmpty {
                    sessions.remove(at: idx)
                }
            }
            return
        }
        if let targetHost {
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            if let idx = sessions.firstIndex(where: { $0.id == session }) {
                sessions[idx].windows.removeAll { $0.id == window }
                if sessions[idx].windows.isEmpty {
                    sessions.remove(at: idx)
                }
            }
            let sockPath = socketPath
            remoteRpcQueue.async { [weak self] in
                do {
                    let res: Nd7dSessionCloseWindowResult = try Self.callEphemeral(
                        socketPath: sockPath,
                        method: "session.close_window",
                        params: Params(session: session.rawValue, window: window.rawValue),
                        host: targetHost
                    )
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            if res.sessionDestroyed {
                                self.markSessionDestroyed(session)
                            } else if let view = res.session {
                                self.upsertSessionView(view, host: targetHost)
                            }
                        }
                    }
                } catch {
                    fputs("aim: session.close_window failed: \(error.localizedDescription)\n", stderr)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.refreshAllSessionsAsync(host: targetHost)
                        }
                    }
                }
            }
            return
        }
        do {
            let res: Nd7dSessionCloseWindowResult = try controlClient.call(
                "session.close_window",
                params: Params(session: session.rawValue, window: window.rawValue),
                host: targetHost
            )
            if res.sessionDestroyed {
                markSessionDestroyed(session)
            } else if let view = res.session {
                upsertSessionView(view, host: targetHost)
            }
        } catch {
            fputs("aim: session.close_window failed: \(error.localizedDescription)\n", stderr)
        }
    }

    public func destroySession(_ session: SessionID) {
        struct Params: Encodable {
            let session: String
        }
        let targetHost = hostForSession(session)
        if let existing = sessions.first(where: { $0.id == session }) {
            for win in existing.windows {
                windowLabels.removeValue(forKey: win.id)
                for block in win.layout.leaves {
                    closeDataStream(for: block)
                    blockLinkStatus.removeValue(forKey: block)
                }
            }
        }
        if Self.isPendingID(session.rawValue) {
            pendingRemoteSessions.removeValue(forKey: session)
            sessions.removeAll { $0.id == session }
            return
        }
        if let targetHost {
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            markSessionDestroyed(session)
            let sockPath = socketPath
            remoteRpcQueue.async { [weak self] in
                do {
                    let _: Nd7dSessionDestroyResult = try Self.callEphemeral(
                        socketPath: sockPath,
                        method: "session.destroy",
                        params: Params(session: session.rawValue),
                        host: targetHost
                    )
                } catch {
                    fputs("aim: session.destroy failed: \(error.localizedDescription)\n", stderr)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.destroyedSessionIDs.remove(session)
                            self.refreshAllSessionsAsync(host: targetHost)
                        }
                    }
                }
            }
            return
        }
        do {
            let _: Nd7dSessionDestroyResult = try controlClient.call(
                "session.destroy", params: Params(session: session.rawValue), host: targetHost
            )
            markSessionDestroyed(session)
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
        let targetHost = hostForSession(session)
        if Self.isPendingID(session.rawValue) { return }
        if let targetHost {
            let sockPath = socketPath
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            remoteRpcQueue.async { [weak self] in
                if let view: Nd7dSessionView = try? Self.callEphemeral(
                    socketPath: sockPath,
                    method: "session.set_label",
                    params: Params(session: session.rawValue, label: trimmed),
                    host: targetHost
                ) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.upsertSessionView(view, host: targetHost)
                        }
                    }
                }
            }
            return
        }
        do {
            let view: Nd7dSessionView = try controlClient.call(
                "session.set_label",
                params: Params(session: session.rawValue, label: trimmed),
                host: targetHost
            )
            upsertSessionView(view, host: targetHost)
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
        let targetHost = sessions[place.session].host
        if Self.isPendingID(window.rawValue) { return }
        if let targetHost {
            let sockPath = socketPath
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            remoteRpcQueue.async { [weak self] in
                if let view: Nd7dSessionView = try? Self.callEphemeral(
                    socketPath: sockPath,
                    method: "window.set_label",
                    params: Params(session: sessionID.rawValue, window: window.rawValue, label: trimmed),
                    host: targetHost
                ) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.windowLabels.removeValue(forKey: window)
                            self.upsertSessionView(view, host: targetHost)
                        }
                    }
                }
            }
            return
        }
        do {
            let view: Nd7dSessionView = try controlClient.call(
                "window.set_label",
                params: Params(session: sessionID.rawValue, window: window.rawValue, label: trimmed),
                host: targetHost
            )
            windowLabels.removeValue(forKey: window)
            upsertSessionView(view, host: targetHost)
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
        if Self.isPendingID(block.rawValue) { return }

        let targetHost = sessions[place.session].host
        struct Params: Encodable { let block: String }
        let raw = block.rawValue
        if let targetHost {
            let sockPath = socketPath
            remoteRpcQueue.async {
                let _: Nd7dSessionView? = try? Self.callEphemeral(
                    socketPath: sockPath,
                    method: "session.focus_block",
                    params: Params(block: raw),
                    host: targetHost
                )
            }
            return
        }
        let client = controlClient
        refreshQueue.async {
            let _: Nd7dSessionView? = try? client.call(
                "session.focus_block", params: Params(block: raw), host: nil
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
        guard !Self.isPendingID(window.rawValue),
              let place = place(ofWindow: window)
        else { return }
        let sessionID = sessions[place.session].id
        guard !Self.isPendingID(sessionID.rawValue) else { return }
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
        let targetHost = sessions[place.session].host
        if let targetHost {
            let sockPath = socketPath
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            remoteRpcQueue.async { [weak self] in
                if let view: Nd7dSessionView = try? Self.callEphemeral(
                    socketPath: sockPath,
                    method: "session.focus_direction",
                    params: Params(session: sessionID.rawValue, window: window.rawValue, direction: dirStr),
                    host: targetHost
                ) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.upsertSessionView(view, host: targetHost)
                        }
                    }
                }
            }
            return
        }
        do {
            let view: Nd7dSessionView = try controlClient.call(
                "session.focus_direction",
                params: Params(session: sessionID.rawValue, window: window.rawValue, direction: dirStr),
                host: targetHost
            )
            upsertSessionView(view, host: targetHost)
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
        let targetHost = sessions[place.session].host
        if Self.isPendingID(targetBlock.rawValue) { return }
        struct Params: Encodable { let block: String }
        if let targetHost {
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            sessions[place.session].windows[place.window].zoomedBlock =
                win.zoomedBlock == nil ? targetBlock : nil
            let sockPath = socketPath
            remoteRpcQueue.async { [weak self] in
                if let view: Nd7dSessionView = try? Self.callEphemeral(
                    socketPath: sockPath,
                    method: "session.zoom_block",
                    params: Params(block: targetBlock.rawValue),
                    host: targetHost
                ) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.upsertSessionView(view, host: targetHost)
                        }
                    }
                }
            }
            return
        }
        do {
            let view: Nd7dSessionView = try controlClient.call(
                "session.zoom_block", params: Params(block: targetBlock.rawValue), host: targetHost
            )
            upsertSessionView(view, host: targetHost)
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
        let targetHost = place(ofWindow: window).flatMap { sessions[$0.session].host }
        struct Params: Encodable {
            let split: String
            let ratio: Double
        }
        let raw = split.rawValue
        if let targetHost {
            let sockPath = socketPath
            remoteRpcQueue.async {
                let _: Nd7dSessionView? = try? Self.callEphemeral(
                    socketPath: sockPath,
                    method: "session.resize_pane",
                    params: Params(split: raw, ratio: clamped),
                    host: targetHost
                )
            }
            return
        }
        let client = controlClient
        refreshQueue.async {
            let _: Nd7dSessionView? = try? client.call(
                "session.resize_pane", params: Params(split: raw, ratio: clamped), host: nil
            )
        }
    }

    public func moveSession(_ session: SessionID, toIndex index: Int) {
        guard !Self.isPendingID(session.rawValue),
              let srcIdx = sessions.firstIndex(where: { $0.id == session })
        else { return }
        let targetHost = sessions[srcIdx].host
        let hostPositions = sessions.indices.filter { sessions[$0].host == targetHost }
        guard hostPositions.count > 1,
              let srcHostIdx = hostPositions.firstIndex(of: srcIdx)
        else { return }

        let hostDstIdx = min(max(0, index), hostPositions.count - 1)
        guard hostDstIdx != srcHostIdx else { return }

        var reorderedHostSessions = hostPositions.map { sessions[$0] }
        let moving = reorderedHostSessions.remove(at: srcHostIdx)
        reorderedHostSessions.insert(moving, at: hostDstIdx)

        // Optimistic main-actor update partitioned within the session's own host.
        for (slot, reorderedSession) in zip(hostPositions, reorderedHostSessions) {
            sessions[slot] = reorderedSession
        }

        struct Params: Encodable {
            let session: String
            let index: Int
        }
        if let targetHost {
            let sockPath = socketPath
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            remoteRpcQueue.async { [weak self] in
                do {
                    let res: Nd7dSessionListResult = try Self.callEphemeral(
                        socketPath: sockPath,
                        method: "session.reorder",
                        params: Params(session: session.rawValue, index: hostDstIdx),
                        host: targetHost
                    )
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.applySessionOrder(
                                res.sessions.map { SessionID(rawValue: $0.id) },
                                forHost: targetHost
                            )
                        }
                    }
                } catch let Nd7dWireError.rpcError(code, _) where code == "method_not_found" {
                    // Older remote aimd without `session.reorder`: keep the optimistic order.
                } catch {
                    fputs("aim: session.reorder failed: \(error.localizedDescription)\n", stderr)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.refreshAllSessionsAsync(host: targetHost)
                        }
                    }
                }
            }
            return
        }
        do {
            let res: Nd7dSessionListResult = try controlClient.call(
                "session.reorder",
                params: Params(session: session.rawValue, index: hostDstIdx)
            )
            applySessionOrder(res.sessions.map { SessionID(rawValue: $0.id) }, forHost: nil)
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
        guard !Self.isPendingID(window.rawValue),
              !Self.isPendingID(targetSession.rawValue),
              let srcPlace = place(ofWindow: window),
              let dstSessionIdx = sessions.firstIndex(where: { $0.id == targetSession })
        else { return }
        guard !Self.isPendingID(sessions[srcPlace.session].id.rawValue) else { return }
        let targetHost = hostForSession(targetSession)
        // Cross-host window moves are not supported across separate daemons.
        guard targetHost == sessions[srcPlace.session].host else { return }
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
        if let targetHost {
            let sockPath = socketPath
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            remoteRpcQueue.async { [weak self] in
                do {
                    let res: Nd7dWindowMoveResult = try Self.callEphemeral(
                        socketPath: sockPath,
                        method: "window.move",
                        params: Params(
                            window: window.rawValue,
                            target_session: targetSession.rawValue,
                            index: resolvedIndex
                        ),
                        host: targetHost
                    )
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.upsertSessionView(res.targetSession, host: targetHost)
                            if res.sourceSessionDestroyed {
                                self.markSessionDestroyed(srcSessionID)
                            } else if let srcView = res.sourceSession {
                                self.upsertSessionView(srcView, host: targetHost)
                            }
                        }
                    }
                } catch let Nd7dWireError.rpcError(code, _) where code == "method_not_found" {
                    // Older remote aimd without `window.move`.
                } catch {
                    fputs("aim: window.move failed: \(error.localizedDescription)\n", stderr)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.refreshAllSessionsAsync(host: targetHost)
                        }
                    }
                }
            }
            return
        }
        do {
            let res: Nd7dWindowMoveResult = try controlClient.call(
                "window.move",
                params: Params(
                    window: window.rawValue,
                    target_session: targetSession.rawValue,
                    index: resolvedIndex
                ),
                host: targetHost
            )
            // Apply target session FIRST so moved blocks remain live across
            // sessions before updating/removing the source session.
            upsertSessionView(res.targetSession, host: targetHost)
            if res.sourceSessionDestroyed {
                markSessionDestroyed(srcSessionID)
            } else if let srcView = res.sourceSession {
                upsertSessionView(srcView, host: targetHost)
            }
        } catch let Nd7dWireError.rpcError(code, _) where code == "method_not_found" {
            // Older nd7d without `window.move`: keep the local optimistic arrangement.
        } catch {
            fputs("aim: window.move failed: \(error.localizedDescription)\n", stderr)
            refreshAllSessionsAsync(host: targetHost)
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

        if Self.isPendingID(a.rawValue) || Self.isPendingID(b.rawValue) { return }
        let targetHost = sessions[place.session].host
        struct Params: Encodable {
            let a: String
            let b: String
        }
        if let targetHost {
            let sockPath = socketPath
            let sid = sessions[place.session].id
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            remoteRpcQueue.async { [weak self] in
                do {
                    let view: Nd7dSessionView = try Self.callEphemeral(
                        socketPath: sockPath,
                        method: "session.swap_blocks",
                        params: Params(a: a.rawValue, b: b.rawValue),
                        host: targetHost
                    )
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.upsertSessionView(view, host: targetHost)
                        }
                    }
                } catch {
                    fputs("aim: session.swap_blocks failed: \(error.localizedDescription)\n", stderr)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                            self.refreshSessionAsync(sid, host: targetHost)
                        }
                    }
                }
            }
            return
        }
        do {
            let view: Nd7dSessionView = try controlClient.call(
                "session.swap_blocks",
                params: Params(a: a.rawValue, b: b.rawValue),
                host: targetHost
            )
            upsertSessionView(view, host: targetHost)
        } catch {
            fputs("aim: session.swap_blocks failed: \(error.localizedDescription)\n", stderr)
            refreshSessionAsync(sessions[place.session].id, host: targetHost)
        }
    }

    // MARK: - Binary data plane (`data.attach`, 0x01..0x04)

    public func sendInput(_ data: Data, to block: BlockID) {
        lastInput[block] = Date()
        if let stream = dataStreams[block] {
            stream.sendInput(data)
        } else if connectingDataStreams.contains(block) {
            var buf = pendingDataInput[block] ?? Data()
            if buf.count + data.count <= 4096 {
                buf.append(data)
                pendingDataInput[block] = buf
            }
        }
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
        guard !disconnected,
              !Self.isPendingID(block.rawValue),
              dataStreams[block] == nil,
              !connectingDataStreams.contains(block)
        else { return }
        dataReconnectTasks.removeValue(forKey: block)?.cancel()
        let isReattach = everAttachedBlocks.contains(block)
        let targetHost = hostForBlock(block)
        let sockPath = socketPath
        let streamID = UUID()

        let makeStream: @Sendable () throws -> Nd7dDataStream = { [weak self] in
            var needsInitialReattachReset = isReattach
            let viewportResetPrefix = Data("\u{1B}[0m\u{1B}[H\u{1B}[2J".utf8)
            let coalescer = DataStreamEventCoalescer { [weak self] events in
                guard let self else { return }
                for event in events {
                    guard self.dataStreams[block]?.id == streamID else { return }
                    switch event {
                    case .snapshot(let data):
                        self.clearStaleLinkStatusIfConnected(for: block)
                        let shouldReset = needsInitialReattachReset
                        needsInitialReattachReset = false
                        if shouldReset,
                           !data.starts(with: Data("\u{1B}c".utf8)),
                           !data.starts(with: viewportResetPrefix)
                        {
                            var resetSnapshot = Self.resyncResetPrefix
                            resetSnapshot.append(data)
                            self.emit(resetSnapshot, from: block)
                        } else if !data.isEmpty {
                            self.emit(data, from: block)
                        }
                    case .output(let data):
                        self.handleLiveOutput(data, from: block)
                    case .linkStatus(let status):
                        guard !self.disconnected else { continue }
                        self.blockLinkStatus[block] = status
                        if status.state == "connected" {
                            self.refreshRemoteHosts()
                        }
                    case .close:
                        self.handleDataStreamClose(for: block, streamID: streamID)
                        return
                    }
                }
            }
            return try Nd7dDataStream(
                id: streamID,
                socketPath: sockPath,
                blockID: block,
                host: targetHost,
                autoStart: false,
                onSnapshot: { data in
                    coalescer.enqueue(.snapshot(data))
                },
                onOutput: { data in
                    coalescer.enqueue(.output(data))
                },
                onLinkStatus: { status in
                    coalescer.enqueue(.linkStatus(status))
                },
                onClose: {
                    coalescer.enqueue(.close)
                }
            )
        }

        if let targetHost {
            // Remote `data.attach` crosses the WAN — NEVER block `@MainActor`!
            let token = (dataAttachGeneration[block] ?? 0) &+ 1
            dataAttachGeneration[block] = token
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            connectingDataStreams.insert(block)
            remoteRpcQueue.async { [weak self] in
                do {
                    let stream = try makeStream()
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self else {
                                stream.close()
                                return
                            }
                            guard self.dataAttachGeneration[block] == token else {
                                stream.close()
                                return
                            }
                            self.connectingDataStreams.remove(block)
                            guard self.isRemoteHostActive(targetHost, generation: hostGen),
                                  !self.disconnected,
                                  !stream.hasEnded,
                                  self.dataStreams[block] == nil,
                                  self.listeners.contains(where: { $0.block == block })
                            else {
                                self.pendingDataInput.removeValue(forKey: block)
                                stream.close()
                                return
                            }
                            self.installDataStream(stream, for: block)
                        }
                    }
                } catch {
                    fputs("aim: data.attach(\(block.rawValue)) failed: \(error.localizedDescription)\n", stderr)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self,
                                  self.dataAttachGeneration[block] == token
                            else { return }
                            self.connectingDataStreams.remove(block)
                            self.pendingDataInput.removeValue(forKey: block)
                            guard self.isRemoteHostActive(targetHost, generation: hostGen) else {
                                return
                            }
                            self.scheduleDataStreamReconnect(for: block)
                        }
                    }
                }
            }
            return
        }

        do {
            let stream = try makeStream()
            installDataStream(stream, for: block)
        } catch {
            fputs("aim: data.attach(\(block.rawValue)) failed: \(error.localizedDescription)\n", stderr)
            scheduleDataStreamReconnect(for: block)
        }
    }

    private func installDataStream(_ stream: Nd7dDataStream, for block: BlockID) {
        guard !stream.hasEnded else {
            stream.close()
            scheduleDataStreamReconnect(for: block)
            return
        }
        dataStreams[block] = stream
        dataReconnectAttempts.removeValue(forKey: block)
        everAttachedBlocks.insert(block)
        clearStaleLinkStatusIfConnected(for: block)
        stream.start()
        if let grid = grids[block] {
            stream.sendResize(
                columns: grid.columns,
                rows: grid.rows,
                cellWidthPx: grid.cellWidthPx,
                cellHeightPx: grid.cellHeightPx
            )
        }
        if let buffered = pendingDataInput.removeValue(forKey: block), !buffered.isEmpty {
            stream.sendInput(buffered)
        }
    }

    private func handleDataStreamClose(for block: BlockID, streamID: UUID) {
        guard dataStreams[block]?.id == streamID else { return }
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

    private func handleEventStreamDisconnect(streamID: UUID) {
        guard !disconnected, eventStream?.id == streamID else { return }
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
            let streamID = UUID()
            queue.async { [weak self] in
                do {
                    let stream = try Nd7dEventStream(
                        id: streamID,
                        socketPath: path,
                        autoStart: false,
                        onEvent: { [weak self] event in
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated {
                                    guard let self, self.eventStream?.id == streamID else { return }
                                    self.handleEvent(event)
                                }
                            }
                        },
                        onDisconnect: { [weak self] in
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated {
                                    self?.handleEventStreamDisconnect(streamID: streamID)
                                }
                            }
                        }
                    )
                    let latestVersion = Nd7dLocator.probeVersion(socketPath: path)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self else {
                                stream.stop()
                                return
                            }
                            if self.disconnected || self.eventStream != nil || stream.hasEnded {
                                stream.stop()
                                return
                            }
                            if let latestVersion {
                                self.serverVersion = latestVersion
                            }
                            self.eventStream = stream
                            self.eventReconnectAttempt = 0
                            self.isDaemonDisconnected = false
                            self.daemonDisconnectReason = nil
                            stream.start()
                            self.refreshAllSessionsAsync(reattachDataStreams: true)
                            self.refreshPendingPermissionsAsync()
                        }
                    }
                } catch {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, !self.disconnected else { return }
                            if !self.isIntentionalDaemonRestart {
                                self.isDaemonDisconnected = true
                                self.daemonDisconnectReason = error.localizedDescription
                            }
                            self.scheduleEventStreamReconnect()
                        }
                    }
                }
            }
        }
    }

    private func closeDataStream(for block: BlockID) {
        dataAttachGeneration[block, default: 0] &+= 1
        connectingDataStreams.remove(block)
        pendingDataInput.removeValue(forKey: block)
        dataReconnectTasks.removeValue(forKey: block)?.cancel()
        dataReconnectAttempts.removeValue(forKey: block)
        everAttachedBlocks.remove(block)
        dataStreams.removeValue(forKey: block)?.close()
        idleTimers.removeValue(forKey: block)?.cancel()
        lastInput.removeValue(forKey: block)
        lastOutput.removeValue(forKey: block)
        lastRespawnReattachAt.removeValue(forKey: block)
    }

    private func applyRespawnedBlockView(_ view: Nd7dBlockView) {
        let blockID = BlockID(rawValue: view.id)
        guard let place = place(ofBlock: blockID) else { return }
        let existing = sessions[place.session].windows[place.window].blocks[blockID]
        sessions[place.session].windows[place.window].blocks[blockID] = view.toBlock(existing: existing)
    }

    private func reattachDataStreamImmediately(for block: BlockID) {
        guard !disconnected else { return }
        let now = Date()
        if let last = lastRespawnReattachAt[block], now.timeIntervalSince(last) < 0.2 {
            return
        }
        lastRespawnReattachAt[block] = now
        dataAttachGeneration[block, default: 0] &+= 1
        connectingDataStreams.remove(block)
        dataReconnectTasks.removeValue(forKey: block)?.cancel()
        dataReconnectAttempts.removeValue(forKey: block)
        dataStreams.removeValue(forKey: block)?.close()
        guard listeners.contains(where: { $0.block == block }),
              place(ofBlock: block) != nil
        else { return }
        ensureDataStream(for: block)
    }

    private func emit(_ data: Data, from block: BlockID) {
        for listener in listeners where listener.block == block {
            listener.handler(data)
        }
    }

    private func clearStaleLinkStatusIfConnected(for block: BlockID) {
        if let existing = blockLinkStatus[block],
           existing.state.lowercased() != "connected"
        {
            blockLinkStatus.removeValue(forKey: block)
        }
    }

    private func handleLiveOutput(_ data: Data, from block: BlockID) {
        clearStaleLinkStatusIfConnected(for: block)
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

    private func handleEvent(_ event: Nd7dEventFrame, host: String? = nil) {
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
                    for win in existing.windows {
                        windowLabels.removeValue(forKey: win.id)
                    }
                    for bid in existing.windows.flatMap(\.layout.leaves)
                    where !otherLiveBlocks.contains(bid) {
                        closeDataStream(for: bid)
                        blockLinkStatus.removeValue(forKey: bid)
                    }
                }
                markSessionDestroyed(sid)
                pendingPermissions.removeAll { $0.sessionID == sid }
            }

        case "sessions.reordered", "server.resync_required":
            refreshAllSessionsAsync(host: host)

        case "block.exited":
            guard let rawBlock = event.payload.block else { return }
            let bid = BlockID(rawValue: rawBlock)
            if let guardUntil = respawningBlockUntil[bid] {
                if Date() < guardUntil {
                    return
                }
                respawningBlockUntil[bid] = nil
            }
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

        case "block.respawned":
            if let rawBlock = event.payload.block {
                reattachDataStreamImmediately(for: BlockID(rawValue: rawBlock))
            }
            if let rawSession = event.payload.session {
                refreshSessionAsync(SessionID(rawValue: rawSession), host: host)
            } else {
                refreshAllSessionsAsync(host: host)
            }

        case "permission.requested", "permission.resolved", "permission.expired", "permission.consumed":
            if host == nil {
                refreshPendingPermissionsAsync()
            }
            if let rawSession = event.payload.session {
                refreshSessionAsync(SessionID(rawValue: rawSession), host: host)
            }

        default:
            if let rawSession = event.payload.session {
                refreshSessionAsync(SessionID(rawValue: rawSession), host: host)
            } else {
                refreshAllSessionsAsync(host: host)
            }
        }
    }

    /// Forces a synchronous refresh of every local session from `nd7d`.
    public func refreshAllSessionsSync() throws {
        struct ViewParams: Encodable { let session: String }
        let list: Nd7dSessionListResult = try controlClient.call(
            "session.list", params: Nd7dEmptyParams()
        )
        let existingByID: [SessionID: Session] = Dictionary(
            uniqueKeysWithValues: sessions
                .filter { $0.host == nil }
                .map { ($0.id, $0) }
        )
        var loaded: [Session] = []
        for (idx, summary) in list.sessions.enumerated() {
            let sid = SessionID(rawValue: summary.id)
            do {
                let view: Nd7dSessionView = try controlClient.call(
                    "session.view", params: ViewParams(session: summary.id)
                )
                var mapped = applyWindowLabelOverrides(
                    view.toSession(existing: existingByID[sid], fallbackIndex: idx + 1),
                    from: view
                )
                mapped.host = nil
                loaded.append(mapped)
            } catch let Nd7dWireError.rpcError(code, _) where code == "not_found" {
                continue
            } catch {
                if let preserved = existingByID[sid] {
                    loaded.append(preserved)
                }
            }
        }
        let remoteSessions = sessions.filter { $0.host != nil }
        sessions = loaded + remoteSessions
    }

    // MARK: - Remote Hosts (Aim Roam Edge Hub)

    private func startRemoteHostPolling() {
        remoteHostPollTask?.cancel()
        remoteHostPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard let self, !self.disconnected else { return }
                self.refreshRemoteHosts()
            }
        }
    }

    public func refreshRemoteHosts() {
        guard !disconnected else { return }
        remoteHostsRefreshSeq &+= 1
        let seq = remoteHostsRefreshSeq
        let sockPath = socketPath
        let configURL = hostsConfigURL
        remoteRpcQueue.async { [weak self] in
            let ignored = AimHostsConfig.loadIgnoredSSHHosts(from: configURL)
            do {
                let res: Nd7dHostListResult = try Self.callEphemeral(
                    socketPath: sockPath,
                    method: "host.list",
                    params: Nd7dEmptyParams(),
                    host: nil
                )
                let mapped = res.hosts.map { $0.toModel() }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self,
                              !self.disconnected,
                              seq == self.remoteHostsRefreshSeq
                        else { return }
                        if self.hiddenSSHHosts != ignored {
                            self.hiddenSSHHosts = ignored
                        }
                        if self.remoteHosts != mapped {
                            self.remoteHosts = mapped
                        }
                        self.syncRemoteHostSubscriptions(mapped)
                    }
                }
            } catch let Nd7dWireError.rpcError(code, _) where code == "method_not_found" {
                // Older aimd without Aim Roam remote host RPCs: stay silently local-only.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self,
                              !self.disconnected,
                              seq == self.remoteHostsRefreshSeq
                        else { return }
                        if self.hiddenSSHHosts != ignored {
                            self.hiddenSSHHosts = ignored
                        }
                    }
                }
            } catch {
                // Transient local socket error; next poll recovers.
            }
        }
    }

    private func syncRemoteHostSubscriptions(_ hosts: [RemoteHostInfo]) {
        let hostStateByName = Dictionary(uniqueKeysWithValues: hosts.map { ($0.name, $0.state) })
        let connectedNames = Set(hosts.filter { $0.state == .connected }.map(\.name))

        // Stop event streams for hosts that are not connected.
        for (name, stream) in remoteEventStreams where !connectedNames.contains(name) {
            stream.stop()
            remoteEventStreams.removeValue(forKey: name)
        }

        // Tear down ghost remote sessions when a host was externally
        // disconnected or removed (keeping `.reconnecting`/`.connecting` intact).
        let sessionHosts = Set(sessions.compactMap(\.host))
        for hostName in sessionHosts {
            let state = hostStateByName[hostName]
            if state == nil || state == .disconnected {
                teardownRemoteHost(hostName)
            }
        }

        // Start event streams + load sessions for newly connected remote hosts.
        for name in connectedNames where remoteEventStreams[name] == nil {
            ensureRemoteEventStream(for: name)
            refreshAllSessionsAsync(host: name)
        }

        // Reattach any active-listener remote blocks that lost their data
        // stream during a transient blip once the host is `.connected` again.
        let activeBlocks = Set(listeners.map(\.block))
        for blockID in activeBlocks
            where dataStreams[blockID] == nil && !connectingDataStreams.contains(blockID)
        {
            if let host = hostForBlock(blockID), connectedNames.contains(host) {
                ensureDataStream(for: blockID)
            }
        }

        // Clear any stale per-block `reconnecting` chip once the host is connected
        // and the block has an active data stream.
        for (blockID, status) in Array(blockLinkStatus)
            where status.state.lowercased() != "connected"
        {
            if let host = hostForBlock(blockID),
               connectedNames.contains(host),
               dataStreams[blockID] != nil
            {
                blockLinkStatus.removeValue(forKey: blockID)
            }
        }
    }

    private func isRemoteHostActive(_ hostName: String, generation: UInt64) -> Bool {
        guard !disconnected,
              (remoteHostGeneration[hostName] ?? 0) == generation,
              let info = remoteHosts.first(where: { $0.name == hostName }),
              info.state == .connected
        else { return false }
        return true
    }

    /// Tears down all local client state associated with `host` (event stream,
    /// block data streams, idle timers, link status, window labels, and pending
    /// optimistic placeholders) and advances its generation counter so in-flight
    /// remote RPCs or refreshes cannot resurrect ghost sessions.
    private func teardownRemoteHost(_ host: String) {
        remoteHostGeneration[host, default: 0] &+= 1
        connectingRemoteEventStreams.remove(host)
        remoteEventStreams.removeValue(forKey: host)?.stop()

        let hostSessions = sessions.filter { $0.host == host }
        let hostSessionIDs = Set(hostSessions.map(\.id))
        for session in hostSessions {
            for win in session.windows {
                windowLabels.removeValue(forKey: win.id)
                let blockIDs = Set(win.layout.leaves).union(win.blocks.keys)
                for bid in blockIDs {
                    closeDataStream(for: bid)
                    blockLinkStatus.removeValue(forKey: bid)
                }
            }
        }
        sessions.removeAll { $0.host == host }

        for (placeholderSessID, pending) in Array(pendingRemoteSessions) where pending.host == host {
            pendingRemoteSessions.removeValue(forKey: placeholderSessID)
            replacedWindowIDs.removeValue(forKey: pending.placeholderWindowID)
        }
        for (placeholderWinID, pendingWin) in Array(pendingWindows)
            where hostSessionIDs.contains(pendingWin.sessionID)
        {
            pendingWindows.removeValue(forKey: placeholderWinID)
            replacedWindowIDs.removeValue(forKey: placeholderWinID)
        }
        for (placeholderBlkID, pendingSplit) in Array(pendingSplits)
            where hostSessionIDs.contains(pendingSplit.sessionID)
        {
            pendingSplits.removeValue(forKey: placeholderBlkID)
        }
    }

    private func ensureRemoteEventStream(for hostName: String) {
        let hostGen = remoteHostGeneration[hostName] ?? 0
        guard isRemoteHostActive(hostName, generation: hostGen),
              remoteEventStreams[hostName] == nil,
              !connectingRemoteEventStreams.contains(hostName)
        else { return }
        connectingRemoteEventStreams.insert(hostName)
        let sock = socketPath
        let streamID = UUID()
        remoteRpcQueue.async { [weak self] in
            let stream = try? Nd7dEventStream(
                id: streamID,
                socketPath: sock,
                host: hostName,
                autoStart: false,
                onEvent: { [weak self] event in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self,
                                  self.isRemoteHostActive(hostName, generation: hostGen),
                                  self.remoteEventStreams[hostName]?.id == streamID
                            else { return }
                            self.handleEvent(event, host: hostName)
                        }
                    }
                },
                onDisconnect: { [weak self] in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.remoteEventStreams[hostName]?.id == streamID else { return }
                            self.remoteEventStreams.removeValue(forKey: hostName)
                            self.refreshRemoteHosts()
                        }
                    }
                }
            )
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else {
                        stream?.stop()
                        return
                    }
                    if (self.remoteHostGeneration[hostName] ?? 0) == hostGen {
                        self.connectingRemoteEventStreams.remove(hostName)
                    }
                    guard let stream,
                          self.isRemoteHostActive(hostName, generation: hostGen),
                          !stream.hasEnded
                    else {
                        stream?.stop()
                        return
                    }
                    self.remoteEventStreams[hostName]?.stop()
                    self.remoteEventStreams[hostName] = stream
                    stream.start()
                }
            }
        }
    }

    public func connectRemoteHost(
        _ host: String,
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)? = nil
    ) {
        guard !disconnected else {
            completion?(.failure(Nd7dWireError.eof))
            return
        }
        remoteHostsRefreshSeq &+= 1
        struct Params: Encodable { let host: String }
        let hostGen = remoteHostGeneration[host] ?? 0
        // Optimistically show `.connecting` immediately in the sidebar.
        if let idx = remoteHosts.firstIndex(where: { $0.name == host }) {
            let cur = remoteHosts[idx]
            remoteHosts[idx] = RemoteHostInfo(
                name: cur.name,
                sshTarget: cur.sshTarget,
                state: .connecting,
                transport: cur.transport,
                rttMs: cur.rttMs,
                lastSeenMs: cur.lastSeenMs,
                reconnectCount: cur.reconnectCount,
                sessionCount: cur.sessionCount,
                blockCount: cur.blockCount,
                attention: cur.attention,
                serverVersion: cur.serverVersion,
                os: cur.os,
                arch: cur.arch,
                sandboxBackend: cur.sandboxBackend,
                lingerEnabled: cur.lingerEnabled,
                lastError: nil,
                autoconnect: cur.autoconnect,
                adHoc: cur.adHoc,
                tags: cur.tags,
                quicPort: cur.quicPort,
                quicHost: cur.quicHost
            )
        }
        let sock = socketPath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let connClient = try Nd7dControlClient(socketPath: sock)
                defer { connClient.close() }
                let view: Nd7dHostStatusView = try connClient.call(
                    "host.connect", params: Params(host: host)
                )
                let model = view.toModel()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self,
                              !self.disconnected,
                              (self.remoteHostGeneration[host] ?? 0) == hostGen
                        else {
                            completion?(.failure(Nd7dWireError.eof))
                            return
                        }
                        self.remoteHostsRefreshSeq &+= 1
                        self.upsertRemoteHost(model)
                        self.ensureRemoteEventStream(for: model.name)
                        self.refreshAllSessionsAsync(host: model.name)
                        self.refreshRemoteHosts()
                        completion?(.success(model))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.refreshRemoteHosts()
                        completion?(.failure(error))
                    }
                }
            }
        }
    }

    public func disconnectRemoteHost(_ host: String) {
        guard !disconnected else { return }
        remoteHostsRefreshSeq &+= 1
        struct Params: Encodable { let host: String }
        teardownRemoteHost(host)
        if let idx = remoteHosts.firstIndex(where: { $0.name == host }) {
            let cur = remoteHosts[idx]
            remoteHosts[idx] = RemoteHostInfo(
                name: cur.name,
                sshTarget: cur.sshTarget,
                state: .disconnected,
                transport: cur.transport,
                rttMs: cur.rttMs,
                lastSeenMs: cur.lastSeenMs,
                reconnectCount: cur.reconnectCount,
                sessionCount: 0,
                blockCount: 0,
                attention: cur.attention,
                serverVersion: cur.serverVersion,
                os: cur.os,
                arch: cur.arch,
                sandboxBackend: cur.sandboxBackend,
                lingerEnabled: cur.lingerEnabled,
                lastError: cur.lastError,
                autoconnect: cur.autoconnect,
                adHoc: cur.adHoc,
                tags: cur.tags,
                quicPort: cur.quicPort,
                quicHost: cur.quicHost
            )
        }
        let sockPath = socketPath
        remoteRpcQueue.async { [weak self] in
            let _: Nd7dHostStatusView? = try? Self.callEphemeral(
                socketPath: sockPath,
                method: "host.disconnect",
                params: Params(host: host),
                host: nil
            )
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.refreshRemoteHosts()
                }
            }
        }
    }

    public func reconnectRemoteHost(
        _ host: String,
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)? = nil
    ) {
        guard !disconnected else {
            completion?(.failure(Nd7dWireError.eof))
            return
        }
        remoteHostsRefreshSeq &+= 1
        teardownRemoteHost(host)
        let hostGen = remoteHostGeneration[host] ?? 0
        if let idx = remoteHosts.firstIndex(where: { $0.name == host }) {
            let cur = remoteHosts[idx]
            remoteHosts[idx] = RemoteHostInfo(
                name: cur.name,
                sshTarget: cur.sshTarget,
                state: .connecting,
                transport: .none,
                rttMs: nil,
                lastSeenMs: cur.lastSeenMs,
                reconnectCount: cur.reconnectCount,
                sessionCount: 0,
                blockCount: 0,
                attention: cur.attention,
                serverVersion: cur.serverVersion,
                os: cur.os,
                arch: cur.arch,
                sandboxBackend: cur.sandboxBackend,
                lingerEnabled: cur.lingerEnabled,
                lastError: nil,
                autoconnect: cur.autoconnect,
                adHoc: cur.adHoc,
                tags: cur.tags,
                quicPort: cur.quicPort,
                quicHost: cur.quicHost
            )
        }
        struct Params: Encodable { let host: String }
        let sock = socketPath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let connClient = try Nd7dControlClient(socketPath: sock)
                defer { connClient.close() }
                let _: Nd7dHostStatusView? = try? connClient.call(
                    "host.disconnect", params: Params(host: host)
                )
                let view: Nd7dHostStatusView = try connClient.call(
                    "host.connect", params: Params(host: host)
                )
                let model = view.toModel()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self,
                              !self.disconnected,
                              (self.remoteHostGeneration[host] ?? 0) == hostGen
                        else {
                            completion?(.failure(Nd7dWireError.eof))
                            return
                        }
                        self.remoteHostsRefreshSeq &+= 1
                        self.upsertRemoteHost(model)
                        self.ensureRemoteEventStream(for: model.name)
                        self.refreshAllSessionsAsync(host: model.name)
                        self.refreshRemoteHosts()
                        completion?(.success(model))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.refreshRemoteHosts()
                        completion?(.failure(error))
                    }
                }
            }
        }
    }

    public var localDaemonVersion: String? {
        serverVersion.version
    }

    public func probeRemoteHost(
        _ host: String,
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)? = nil
    ) {
        guard !disconnected else { return }
        struct Params: Encodable { let host: String }
        let sock = socketPath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let probeClient = try Nd7dControlClient(socketPath: sock)
                defer { probeClient.close() }
                let view: Nd7dHostStatusView = try probeClient.call(
                    "host.probe", params: Params(host: host)
                )
                let model = view.toModel()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, !self.disconnected else { return }
                        self.upsertRemoteHost(model)
                        self.refreshRemoteHosts()
                        completion?(.success(model))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.refreshRemoteHosts()
                        completion?(.failure(error))
                    }
                }
            }
        }
    }

    public func upgradeRemoteHost(
        _ host: String,
        version: String? = nil,
        completion: (@MainActor (Result<RemoteHostUpgradeResult, Error>) -> Void)? = nil
    ) {
        guard !disconnected else { return }
        let sock = socketPath
        let params = Nd7dHostUpgradeParams(host: host, version: version)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let upgradeClient = try Nd7dControlClient(
                    socketPath: sock,
                    ioTimeoutSeconds: 240.0
                )
                defer { upgradeClient.close() }
                let wireResult: Nd7dHostUpgradeResult = try upgradeClient.call(
                    "host.upgrade",
                    params: params
                )
                let model = wireResult.toModel()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, !self.disconnected else { return }
                        if let status = model.status {
                            self.upsertRemoteHost(status)
                        }
                        if model.reconnected {
                            self.ensureRemoteEventStream(for: model.host)
                            self.refreshAllSessionsAsync(host: model.host)
                        }
                        self.refreshRemoteHosts()
                        completion?(.success(model))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.refreshRemoteHosts()
                        completion?(.failure(error))
                    }
                }
            }
        }
    }

    public func addRemoteHost(
        name: String,
        sshTarget: String,
        autoconnect: Bool = false,
        quicHost: String? = nil,
        quicPort: UInt16? = nil,
        tags: [String] = [],
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)? = nil
    ) {
        performAddRemoteHost(
            name: name,
            sshTarget: sshTarget,
            autoconnect: autoconnect,
            quicHost: quicHost,
            quicPort: quicPort,
            tags: tags,
            refreshOnSuccess: true,
            completion: completion
        )
    }

    public func updateRemoteHost(
        originalName: String,
        name: String,
        sshTarget: String,
        autoconnect: Bool = false,
        quicHost: String? = nil,
        quicPort: UInt16? = nil,
        tags: [String] = [],
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)? = nil
    ) {
        guard !disconnected else {
            completion?(.failure(Nd7dWireError.eof))
            return
        }
        let trimmedOriginal = originalName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNew = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRename = !trimmedOriginal.isEmpty && trimmedOriginal != trimmedNew
        if isRename && remoteHosts.contains(where: { $0.name == trimmedNew }) {
            completion?(.failure(AimHostValidationError("Host `\(trimmedNew)` already exists")))
            return
        }
        performAddRemoteHost(
            name: trimmedNew,
            sshTarget: sshTarget,
            autoconnect: autoconnect,
            quicHost: quicHost,
            quicPort: quicPort,
            tags: tags,
            refreshOnSuccess: !isRename
        ) { [weak self] result in
            switch result {
            case let .success(updated):
                if let self, isRename {
                    self.removeRemoteHost(trimmedOriginal)
                }
                completion?(.success(updated))
            case let .failure(error):
                completion?(.failure(error))
            }
        }
    }

    private func performAddRemoteHost(
        name: String,
        sshTarget: String,
        autoconnect: Bool,
        quicHost: String?,
        quicPort: UInt16?,
        tags: [String],
        refreshOnSuccess: Bool,
        completion: (@MainActor (Result<RemoteHostInfo, Error>) -> Void)?
    ) {
        guard !disconnected else {
            completion?(.failure(Nd7dWireError.eof))
            return
        }
        remoteHostsRefreshSeq &+= 1
        let params = Nd7dHostAddParams(
            name: name,
            sshTarget: sshTarget,
            autoconnect: autoconnect,
            quicHost: quicHost,
            quicPort: quicPort,
            tags: tags
        )
        let client = controlClient
        refreshQueue.async { [weak self] in
            do {
                let view: Nd7dHostStatusView = try client.call(
                    "host.add",
                    params: params
                )
                let model = view.toModel()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, !self.disconnected else {
                            completion?(.failure(Nd7dWireError.eof))
                            return
                        }
                        self.remoteHostsRefreshSeq &+= 1
                        self.upsertRemoteHost(model)
                        self.hiddenSSHHosts.removeAll { $0 == model.name }
                        if refreshOnSuccess {
                            self.refreshRemoteHosts()
                        }
                        completion?(.success(model))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        completion?(.failure(error))
                    }
                }
            }
        }
    }

    public func removeRemoteHost(_ name: String) {
        guard !disconnected else { return }
        remoteHostsRefreshSeq &+= 1
        struct Params: Encodable { let name: String }
        teardownRemoteHost(name)
        remoteHosts.removeAll { $0.name == name }
        let client = controlClient
        refreshQueue.async { [weak self] in
            let _: Nd7dHostRemoveResult? = try? client.call(
                "host.remove", params: Params(name: name)
            )
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.refreshRemoteHosts()
                }
            }
        }
    }

    public func restoreHiddenSSHHost(_ name: String) {
        guard !disconnected else { return }
        remoteHostsRefreshSeq &+= 1
        hiddenSSHHosts.removeAll { $0 == name }
        let configURL = hostsConfigURL
        refreshQueue.async { [weak self] in
            do {
                try AimHostsConfig.unhideSSHHost(name, at: configURL)
            } catch {
                fputs("aim: failed to unhide SSH host '\(name)': \(error.localizedDescription)\n", stderr)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.refreshRemoteHosts()
                }
            }
        }
    }

    public func restoreAllHiddenSSHHosts() {
        guard !disconnected else { return }
        remoteHostsRefreshSeq &+= 1
        hiddenSSHHosts.removeAll()
        let configURL = hostsConfigURL
        refreshQueue.async { [weak self] in
            do {
                try AimHostsConfig.unhideAllSSHHosts(at: configURL)
            } catch {
                fputs("aim: failed to unhide SSH hosts: \(error.localizedDescription)\n", stderr)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.refreshRemoteHosts()
                }
            }
        }
    }

    private func upsertRemoteHost(_ info: RemoteHostInfo) {
        if let idx = remoteHosts.firstIndex(where: { $0.name == info.name }) {
            remoteHosts[idx] = info
        } else {
            remoteHosts.append(info)
            remoteHosts.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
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

    private func refreshSessionAsync(_ sessionID: SessionID, host: String? = nil) {
        struct ViewParams: Encodable { let session: String }
        let targetHost = host ?? hostForSession(sessionID)
        let raw = sessionID.rawValue
        if let targetHost {
            let sockPath = socketPath
            let hostGen = remoteHostGeneration[targetHost] ?? 0
            remoteRpcQueue.async { [weak self] in
                guard let view: Nd7dSessionView = try? Self.callEphemeral(
                    socketPath: sockPath,
                    method: "session.view",
                    params: ViewParams(session: raw),
                    host: targetHost
                ) else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.isRemoteHostActive(targetHost, generation: hostGen) else { return }
                        self.upsertSessionView(view, host: targetHost)
                    }
                }
            }
            return
        }
        let client = controlClient
        refreshQueue.async { [weak self] in
            guard let view: Nd7dSessionView = try? client.call(
                "session.view", params: ViewParams(session: raw), host: nil
            ) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.upsertSessionView(view, host: nil)
                }
            }
        }
    }

    private func refreshAllSessionsAsync(
        host: String? = nil,
        reattachDataStreams: Bool = false
    ) {
        let sockPath = socketPath
        let client = controlClient
        let hostGen = host.map { remoteHostGeneration[$0] ?? 0 }
        let queue = host != nil ? remoteRpcQueue : refreshQueue
        queue.async { [weak self] in
            struct ViewParams: Encodable { let session: String }
            let rpcClient: Nd7dControlClient
            let shouldClose: Bool
            if host != nil {
                guard let ephemeral = try? Nd7dControlClient(socketPath: sockPath) else { return }
                rpcClient = ephemeral
                shouldClose = true
            } else {
                rpcClient = client
                shouldClose = false
            }
            defer {
                if shouldClose { rpcClient.close() }
            }
            guard let list: Nd7dSessionListResult = try? rpcClient.call(
                "session.list", params: Nd7dEmptyParams(), host: host
            ) else { return }
            var views: [Nd7dSessionView] = []
            var failedSessionIDs: Set<SessionID> = []
            for summary in list.sessions {
                do {
                    let view: Nd7dSessionView = try rpcClient.call(
                        "session.view", params: ViewParams(session: summary.id), host: host
                    )
                    views.append(view)
                } catch let Nd7dWireError.rpcError(code, _) where code == "not_found" {
                    continue
                } catch {
                    failedSessionIDs.insert(SessionID(rawValue: summary.id))
                }
            }
            let orderedSessionIDs = list.sessions.map { SessionID(rawValue: $0.id) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.disconnected else { return }
                    if let host, !self.isRemoteHostActive(host, generation: hostGen ?? 0) {
                        return
                    }
                    let existingByID: [SessionID: Session] = Dictionary(
                        uniqueKeysWithValues: self.sessions
                            .filter { $0.host == host }
                            .map { ($0.id, $0) }
                    )
                    let viewsByID: [SessionID: Nd7dSessionView] = Dictionary(
                        uniqueKeysWithValues: views.map { (SessionID(rawValue: $0.id), $0) }
                    )
                    var refreshed: [Session] = []
                    refreshed.reserveCapacity(orderedSessionIDs.count)
                    for (idx, sid) in orderedSessionIDs.enumerated() {
                        if self.destroyedSessionIDs.contains(sid) {
                            continue
                        }
                        if let view = viewsByID[sid] {
                            let existing = existingByID[sid]
                            if let prevRev = self.appliedSessionRevisions[sid],
                               view.revision < prevRev,
                               let existing
                            {
                                refreshed.append(existing)
                                continue
                            }
                            self.appliedSessionRevisions[sid] = max(
                                self.appliedSessionRevisions[sid] ?? 0,
                                view.revision
                            )
                            var mapped = self.applyWindowLabelOverrides(
                                view.toSession(existing: existing, fallbackIndex: idx + 1),
                                from: view
                            )
                            mapped.host = host
                            if host != nil {
                                self.reconcilePendingPlaceholders(into: &mapped)
                            }
                            refreshed.append(mapped)
                        } else if failedSessionIDs.contains(sid), let preserved = existingByID[sid] {
                            refreshed.append(preserved)
                        }
                    }
                    let previousBlocksForScope = Set(
                        self.sessions
                            .filter { $0.host == host }
                            .flatMap(\.windows)
                            .flatMap(\.layout.leaves)
                    )
                    if host == nil {
                        let remotes = self.sessions.filter { $0.host != nil }
                        self.sessions = refreshed + remotes
                        if reattachDataStreams {
                            self.reattachMissingDataStreams()
                        } else {
                            let refreshedBlocks = Set(refreshed.flatMap(\.windows).flatMap(\.layout.leaves))
                            self.reattachMissingDataStreams(forBlocks: refreshedBlocks)
                        }
                    } else {
                        let others = self.sessions.filter { $0.host != host }
                        var claimedSessionIDs: Set<SessionID> = []
                        var stillPendingIDs: Set<SessionID> = []
                        for (placeholderSessID, pending) in Array(self.pendingRemoteSessions)
                            where pending.host == host
                        {
                            if let arrived = refreshed.first(where: {
                                !Self.isPendingID($0.id.rawValue)
                                    && !pending.existingSessionIDs.contains($0.id)
                                    && !claimedSessionIDs.contains($0.id)
                            }) {
                                claimedSessionIDs.insert(arrived.id)
                                self.pendingRemoteSessions.removeValue(forKey: placeholderSessID)
                                if let firstWin = arrived.windows.first {
                                    self.replacedWindowIDs[pending.placeholderWindowID] = firstWin.id
                                }
                            } else {
                                stillPendingIDs.insert(placeholderSessID)
                            }
                        }
                        let pendingForHost = self.sessions.filter {
                            $0.host == host && stillPendingIDs.contains($0.id)
                        }
                        self.sessions = others + refreshed + pendingForHost
                        let refreshedBlocks = Set(refreshed.flatMap(\.windows).flatMap(\.layout.leaves))
                        self.reattachMissingDataStreams(forBlocks: refreshedBlocks)
                    }
                    let currentLiveBlocks = Set(
                        self.sessions
                            .flatMap(\.windows)
                            .flatMap(\.layout.leaves)
                    )
                    for goneBlock in previousBlocksForScope.subtracting(currentLiveBlocks) {
                        self.closeDataStream(for: goneBlock)
                        self.blockLinkStatus.removeValue(forKey: goneBlock)
                    }
                }
            }
        }
    }

    private func applySessionOrder(_ orderedIDs: [SessionID], forHost targetHost: String? = nil) {
        guard !orderedIDs.isEmpty else { return }
        let hostPositions = sessions.indices.filter { sessions[$0].host == targetHost }
        guard !hostPositions.isEmpty else { return }
        let hostSessions = hostPositions.map { sessions[$0] }
        var byID: [SessionID: Session] = Dictionary(uniqueKeysWithValues: hostSessions.map { ($0.id, $0) })
        var reordered: [Session] = []
        reordered.reserveCapacity(hostSessions.count)
        for sid in orderedIDs {
            if let session = byID.removeValue(forKey: sid) {
                reordered.append(session)
            }
        }
        // Preserve any host sessions not yet in the list in their relative order.
        for session in hostSessions where byID[session.id] != nil {
            reordered.append(session)
        }
        for (slot, session) in zip(hostPositions, reordered) {
            sessions[slot] = session
        }
    }

    internal func upsertSessionView(_ view: Nd7dSessionView, host: String? = nil) {
        let sid = SessionID(rawValue: view.id)
        if destroyedSessionIDs.contains(sid) {
            return
        }
        if let prevRev = appliedSessionRevisions[sid], view.revision < prevRev {
            return
        }
        appliedSessionRevisions[sid] = view.revision
        if let idx = sessions.firstIndex(where: { $0.id == sid }) {
            let resolvedHost = host ?? sessions[idx].host
            var mapped = applyWindowLabelOverrides(
                view.toSession(existing: sessions[idx], fallbackIndex: idx + 1),
                from: view
            )
            mapped.host = resolvedHost
            reconcilePendingPlaceholders(into: &mapped)
            let previousBlocks = Set(sessions[idx].windows.flatMap(\.layout.leaves))
            sessions[idx] = mapped
            // Only close data streams for blocks that do not exist in ANY live
            // session (a window moved across sessions keeps its blocks live).
            let allLiveBlocks = Set(sessions.flatMap(\.windows).flatMap(\.layout.leaves))
            for bid in previousBlocks.subtracting(allLiveBlocks) {
                closeDataStream(for: bid)
                blockLinkStatus.removeValue(forKey: bid)
            }
            // If a moved window's source session updated first and closed its
            // data stream before the destination session's update arrived,
            // reattach any active-listener blocks now present in `mapped`.
            let mappedBlocks = Set(mapped.windows.flatMap(\.layout.leaves))
            reattachMissingDataStreams(forBlocks: mappedBlocks)
        } else {
            var mapped = applyWindowLabelOverrides(
                view.toSession(existing: nil, fallbackIndex: sessions.count + 1),
                from: view
            )
            mapped.host = host
            let mappedBlocks = Set(mapped.windows.flatMap(\.layout.leaves))
            // If this newly arrived remote session fulfills an in-flight
            // optimistic placeholder session, swap it in place cleanly.
            if let host,
               let match = pendingRemoteSessions.first(where: {
                   $0.value.host == host && !$0.value.existingSessionIDs.contains(sid)
               })
            {
                pendingRemoteSessions.removeValue(forKey: match.key)
                recordConfirmedRemoteSessionID(sid, host: host)
                if let firstWin = mapped.windows.first {
                    replacedWindowIDs[match.value.placeholderWindowID] = firstWin.id
                }
                if let placeholderIdx = sessions.firstIndex(where: { $0.id == match.key }) {
                    sessions[placeholderIdx] = mapped
                    reattachMissingDataStreams(forBlocks: mappedBlocks)
                    return
                }
            }
            sessions.append(mapped)
            reattachMissingDataStreams(forBlocks: mappedBlocks)
        }
    }

    internal func recordConfirmedRemoteSessionID(_ sessionID: SessionID, host: String) {
        for key in Array(pendingRemoteSessions.keys) where pendingRemoteSessions[key]?.host == host {
            pendingRemoteSessions[key]?.existingSessionIDs.insert(sessionID)
        }
    }

    internal func recordConfirmedRemoteWindowID(_ windowID: WindowID, in sessionID: SessionID) {
        for key in Array(pendingWindows.keys) where pendingWindows[key]?.sessionID == sessionID {
            pendingWindows[key]?.existingWindowIDs.insert(windowID)
        }
    }

    internal func recordConfirmedRemoteSplitBlockID(
        _ blockID: BlockID,
        in sessionID: SessionID,
        window windowID: WindowID
    ) {
        for key in Array(pendingSplits.keys)
            where pendingSplits[key]?.sessionID == sessionID
                && pendingSplits[key]?.windowID == windowID
        {
            pendingSplits[key]?.existingBlockIDs.insert(blockID)
        }
    }

    private func reconcilePendingPlaceholders(into mapped: inout Session) {
        let sid = mapped.id
        var claimedArrivedBlockIDs: Set<BlockID> = []
        for (placeholderBlkID, pending) in Array(pendingSplits) where pending.sessionID == sid {
            guard let winIdx = mapped.windows.firstIndex(where: { $0.id == pending.windowID }),
                  mapped.windows[winIdx].blocks[pending.anchorBlock] != nil
            else {
                pendingSplits.removeValue(forKey: placeholderBlkID)
                continue
            }
            // If the real remote split block already arrived over the live event
            // stream before `session.new_split`'s RPC reply returned, consume the
            // pending entry so subsequent live events never re-inject a phantom pane.
            if let arrivedBlockID = mapped.windows[winIdx].blocks.keys.first(where: {
                !Self.isPendingID($0.rawValue)
                    && !pending.existingBlockIDs.contains($0)
                    && !claimedArrivedBlockIDs.contains($0)
            }) {
                claimedArrivedBlockIDs.insert(arrivedBlockID)
                pendingSplits.removeValue(forKey: placeholderBlkID)
                recordConfirmedRemoteSplitBlockID(
                    arrivedBlockID,
                    in: sid,
                    window: pending.windowID
                )
            } else if mapped.windows[winIdx].blocks[placeholderBlkID] == nil {
                mapped.windows[winIdx].blocks[placeholderBlkID] = pending.block
                mapped.windows[winIdx].layout = mapped.windows[winIdx].layout.splitting(
                    pending.anchorBlock, with: placeholderBlkID, axis: pending.axis
                )
                mapped.windows[winIdx].focusedBlock = placeholderBlkID
                mapped.windows[winIdx].zoomedBlock = nil
            }
        }

        var claimedArrivedWindowIDs: Set<WindowID> = []
        for (placeholderWinID, pendingWin) in Array(pendingWindows) where pendingWin.sessionID == sid {
            // If the real remote window already arrived over the live event stream
            // before `session.new_window`'s RPC reply returned, hand off to it
            // immediately instead of re-appending the `Shell` placeholder alongside it.
            if let arrivedIdx = mapped.windows.firstIndex(where: {
                !Self.isPendingID($0.id.rawValue)
                    && !pendingWin.existingWindowIDs.contains($0.id)
                    && !claimedArrivedWindowIDs.contains($0.id)
            }) {
                let realWinID = mapped.windows[arrivedIdx].id
                claimedArrivedWindowIDs.insert(realWinID)
                pendingWindows.removeValue(forKey: placeholderWinID)
                recordConfirmedRemoteWindowID(realWinID, in: sid)
                replacedWindowIDs[placeholderWinID] = realWinID
                if let explicitLabel = pendingWin.explicitLabel {
                    windowLabels[realWinID] = explicitLabel
                    mapped.windows[arrivedIdx].label = explicitLabel
                }
            } else if !mapped.windows.contains(where: { $0.id == pendingWin.window.id }) {
                mapped.windows.append(pendingWin.window)
            }
        }
    }

    private func removeOptimisticBlock(_ block: BlockID) {
        guard let place = place(ofBlock: block) else { return }
        var win = sessions[place.session].windows[place.window]
        win.blocks.removeValue(forKey: block)
        if let remaining = win.layout.removing(block) {
            win.layout = remaining
            if win.focusedBlock == block {
                win.focusedBlock = remaining.leaves.first
            }
            if win.zoomedBlock == block {
                win.zoomedBlock = nil
            }
            sessions[place.session].windows[place.window] = win
        } else {
            sessions[place.session].windows.remove(at: place.window)
            if sessions[place.session].windows.isEmpty {
                sessions.remove(at: place.session)
            }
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

    internal func markSessionDestroyed(_ sid: SessionID) {
        destroyedSessionIDs.insert(sid)
        appliedSessionRevisions.removeValue(forKey: sid)
        sessions.removeAll { $0.id == sid }
    }

    private func removeSession(containingBlock block: BlockID) {
        if let idx = sessions.firstIndex(where: {
            $0.windows.contains { $0.blocks[block] != nil }
        }) {
            let sid = sessions[idx].id
            markSessionDestroyed(sid)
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

    private func resolvedArgv(for launch: PaneLaunchSpec, isRemote: Bool = false) -> [String]? {
        if isRemote {
            guard let argv = launch.argv, !argv.isEmpty else {
                // Let the remote host spawn its own login shell (e.g. /bin/bash on Linux).
                return nil
            }
            return argv
        }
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

    private func hostForSession(_ session: SessionID) -> String? {
        sessions.first(where: { $0.id == session })?.host
    }

    private func hostForBlock(_ block: BlockID) -> String? {
        guard let p = place(ofBlock: block) else { return nil }
        return sessions[p.session].host
    }

    public func hostName(forBlock block: BlockID) -> String? {
        hostForBlock(block)
    }

    public func uploadFiles(
        _ items: [RemoteUploadItem],
        toBlock block: BlockID,
        onProgress: (@MainActor (RemoteUploadProgress) -> Void)?,
        completion: @escaping @MainActor (Result<[String], Error>) -> Void
    ) {
        guard !items.isEmpty else {
            completion(.success([]))
            return
        }
        guard let targetHost = hostForBlock(block) else {
            // Clean up any temporary local snapshots before returning.
            for item in items {
                if case let .fileURL(url, deleteAfterUpload) = item.source, deleteAfterUpload {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            completion(.failure(Nd7dFileUploadError.noRemoteHost))
            return
        }

        let sockPath = socketPath
        let totalFiles = items.count
        let uploadQueue = remoteRpcQueue

        uploadQueue.async { [weak self] in
            // Upload up to 3 files concurrently while preserving original drop order.
            final class SharedUploadState: @unchecked Sendable {
                let lock = NSLock()
                var paths: [String?]
                var firstError: Error?
                init(count: Int) {
                    self.paths = Array(repeating: nil, count: count)
                }
            }

            let state = SharedUploadState(count: totalFiles)
            let sem = DispatchSemaphore(value: 3)
            let group = DispatchGroup()

            for (idx, item) in items.enumerated() {
                group.enter()
                sem.wait()
                uploadQueue.async {
                    defer {
                        sem.signal()
                        group.leave()
                    }
                    let alreadyFailed = state.lock.withLock { state.firstError != nil }
                    if alreadyFailed {
                        if case let .fileURL(url, deleteAfterUpload) = item.source, deleteAfterUpload {
                            try? FileManager.default.removeItem(at: url)
                        }
                        return
                    }
                    do {
                        let res = try Nd7dFileUploader.upload(
                            socketPath: sockPath,
                            host: targetHost,
                            item: item,
                            blockID: block,
                            onProgress: { sent, total in
                                guard let onProgress else { return }
                                let snap = RemoteUploadProgress(
                                    fileIndex: idx,
                                    totalFiles: totalFiles,
                                    filename: item.filename,
                                    bytesSent: sent,
                                    totalBytes: total
                                )
                                DispatchQueue.main.async {
                                    MainActor.assumeIsolated {
                                        onProgress(snap)
                                    }
                                }
                            }
                        )
                        state.lock.withLock {
                            state.paths[idx] = res.path
                        }
                    } catch {
                        state.lock.withLock {
                            if state.firstError == nil {
                                state.firstError = error
                            }
                        }
                    }
                }
            }

            group.wait()

            let (resolvedPaths, failure) = state.lock.withLock {
                (state.paths.compactMap { $0 }, state.firstError)
            }

            if let failure {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        completion(.failure(failure))
                    }
                }
                return
            }

            // Inject the shell-escaped remote paths into the pinned target block via
            // `block.input` (`InputPart::Paste`), respecting server-side bracketed paste
            // even if the user switched tabs while the upload was in flight.
            let formatted = resolvedPaths
                .map(Nd7dFileUploader.shellEscapePOSIXPath)
                .joined(separator: " ") + " "

            do {
                let _: Nd7dBlockInputResult = try Self.callEphemeral(
                    socketPath: sockPath,
                    method: "block.input",
                    params: Nd7dBlockInputPasteParams(block: block.rawValue, text: formatted),
                    host: targetHost
                )
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        _ = self
                        completion(.success(resolvedPaths))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        completion(.failure(error))
                    }
                }
            }
        }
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
