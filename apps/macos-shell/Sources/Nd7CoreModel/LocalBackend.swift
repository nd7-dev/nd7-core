import Foundation
import Observation

/// A backend that keeps the whole workspace in memory and runs each block in
/// a local shell, so the UI can be built and tested before `nd7d` is on the
/// other end.
///
/// Only the operations that change what runs are audited. Moving the focus,
/// zooming a pane or dragging a divider is not, so a drag cannot flood the
/// timeline, and neither keystrokes nor output are audited at all.
@Observable
@MainActor
public final class LocalNd7Backend: Nd7Backend {
    public private(set) var sessions: [Session] = []
    public private(set) var auditEntries: [AuditEntry] = []

    /// Local shells run directly on the host without `nd7d`'s sandbox.
    public var isSandboxed: Bool { false }

    /// When `true`, a shell that exits cleanly (`code == 0`, e.g. `exit` or
    /// `⌃D`) closes its pane automatically. Non-zero exits stay open so error
    /// output remains readable.
    @ObservationIgnored public var closeOnCleanExit: Bool = true

    private let now: () -> Date
    private let shell: String
    private let afterDelay: @MainActor (
        TimeInterval, @escaping @Sendable @MainActor () -> Void
    ) -> Void

    /// - Parameters:
    ///   - now: the clock audit entries are stamped from, and the one a
    ///     block's output is timed against. Tests hand in a clock they
    ///     control.
    ///   - shellPath: the program every block runs. Nil is the user's login
    ///     shell; tests hand in one that suits them.
    ///   - afterDelay: runs the work it is handed once the delay has passed.
    ///     The default waits on the main queue; a test hands in one that
    ///     keeps the work until it is ready for it, so no test waits out a
    ///     real second and a half.
    public init(
        now: @escaping () -> Date = Date.init,
        shellPath: String? = nil,
        afterDelay: @escaping @MainActor (
            TimeInterval, @escaping @Sendable @MainActor () -> Void
        ) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated(work)
            }
        }
    ) {
        self.now = now
        self.shell = shellPath ?? Self.loginShell()
        self.afterDelay = afterDelay
    }

    /// The user's login shell, as the password database holds it, falling
    /// back to the environment.
    private static func loginShell() -> String {
        if let entry = getpwuid(getuid()) {
            let path = String(cString: entry.pointee.pw_shell)
            if !path.isEmpty { return path }
        }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    @discardableResult
    public func createSession(
        label: String, workingDirectory: String, program: ProgramKind
    ) -> SessionID {
        let block = newBlock(workingDirectory: workingDirectory, program: program)
        let window = Window(
            label: label,
            layout: .leaf(block.id),
            blocks: [block.id: block],
            focusedBlock: block.id
        )
        let session = Session(label: label, windows: [window])
        sessions.append(session)

        record(.apiCall, [
            "method": "create_session", "session": session.id.rawValue, "label": label,
        ])
        recordSpawn(of: block, window: window.id, session: session.id)
        return session.id
    }

    @discardableResult
    public func newWindow(
        in session: SessionID, label: String, workingDirectory: String, program: ProgramKind
    ) -> WindowID? {
        guard let sessionIndex = sessions.firstIndex(where: { $0.id == session }) else {
            return nil
        }
        let block = newBlock(workingDirectory: workingDirectory, program: program)
        let window = Window(
            label: label,
            layout: .leaf(block.id),
            blocks: [block.id: block],
            focusedBlock: block.id
        )
        sessions[sessionIndex].windows.append(window)

        record(.apiCall, [
            "method": "new_window", "session": session.rawValue, "window": window.id.rawValue,
        ])
        recordSpawn(of: block, window: window.id, session: session)
        return window.id
    }

    @discardableResult
    public func splitBlock(_ block: BlockID, axis: SplitAxis) -> BlockID? {
        guard let place = place(ofBlock: block),
              let source = window(at: place).blocks[block]
        else { return nil }

        let directory = liveWorkingDirectory(forBlock: block) ?? source.workingDirectory
        let spawned = newBlock(workingDirectory: directory, program: .shell)
        update(at: place) {
            $0.layout = $0.layout.splitting(block, with: spawned.id, axis: axis)
            $0.blocks[spawned.id] = spawned
            $0.focusedBlock = spawned.id
            $0.zoomedBlock = nil
        }

        record(.apiCall, [
            "method": "split", "block": block.rawValue, "axis": String(describing: axis),
        ])
        recordSpawn(
            of: spawned,
            window: window(at: place).id,
            session: sessions[place.session].id
        )
        return spawned.id
    }

    public func closeBlock(_ block: BlockID) {
        guard let place = place(ofBlock: block) else { return }

        record(.apiCall, ["method": "close_block", "block": block.rawValue])
        ptys.removeValue(forKey: block)?.stop()
        lastInput.removeValue(forKey: block)
        lastOutput.removeValue(forKey: block)
        osc7Directories.removeValue(forKey: block)

        if let remaining = window(at: place).closing(block) {
            sessions[place.session].windows[place.window] = remaining
            return
        }
        sessions[place.session].windows.remove(at: place.window)
        if sessions[place.session].windows.isEmpty {
            sessions.remove(at: place.session)
        }
    }

    public func closeWindow(_ window: WindowID, in session: SessionID) {
        guard let sessionIdx = sessions.firstIndex(where: { $0.id == session }),
              let windowIdx = sessions[sessionIdx].windows.firstIndex(where: { $0.id == window })
        else { return }
        record(.apiCall, [
            "method": "close_window", "session": session.rawValue, "window": window.rawValue,
        ])
        let leaves = sessions[sessionIdx].windows[windowIdx].layout.leaves
        for block in leaves {
            ptys.removeValue(forKey: block)?.stop()
            lastInput.removeValue(forKey: block)
            lastOutput.removeValue(forKey: block)
            osc7Directories.removeValue(forKey: block)
        }
        sessions[sessionIdx].windows.remove(at: windowIdx)
        if sessions[sessionIdx].windows.isEmpty {
            sessions.remove(at: sessionIdx)
        }
    }

    public func destroySession(_ session: SessionID) {
        guard let sessionIdx = sessions.firstIndex(where: { $0.id == session }) else { return }
        record(.apiCall, ["method": "destroy_session", "session": session.rawValue])
        for win in sessions[sessionIdx].windows {
            for block in win.layout.leaves {
                ptys.removeValue(forKey: block)?.stop()
                lastInput.removeValue(forKey: block)
                lastOutput.removeValue(forKey: block)
                osc7Directories.removeValue(forKey: block)
            }
        }
        sessions.remove(at: sessionIdx)
    }

    public func renameSession(_ session: SessionID, label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let sessionIdx = sessions.firstIndex(where: { $0.id == session })
        else { return }
        sessions[sessionIdx].label = trimmed
        record(.apiCall, [
            "method": "session.set_label", "session": session.rawValue, "label": trimmed,
        ])
    }

    public func setLabel(_ label: String, forWindow window: WindowID) {
        guard let place = place(ofWindow: window) else { return }
        update(at: place) { $0.label = label }
        record(.apiCall, [
            "method": "set_label", "window": window.rawValue, "label": label,
        ])
    }

    /// A terminal updates its own title on every prompt and command, so block
    /// titles are not audited and repeated writes of the same title leave the
    /// workspace untouched.
    public func setLabel(_ label: String, forBlock block: BlockID) {
        guard let place = place(ofBlock: block),
              window(at: place).blocks[block]?.label != label
        else { return }
        update(at: place) { $0.blocks[block]?.label = label }
    }

    /// Updates a block's live working directory (e.g. from OSC 7 `pwd_changed`)
    /// so subsequent splits, new windows, and new sessions inherit it.
    public func setWorkingDirectory(_ path: String, forBlock block: BlockID) {
        guard !path.isEmpty,
              let place = place(ofBlock: block)
        else { return }
        osc7Directories[block] = path
        guard window(at: place).blocks[block]?.workingDirectory != path else { return }
        update(at: place) { $0.blocks[block]?.workingDirectory = path }
    }

    /// Returns the live working directory of `block`'s running shell if
    /// available, falling back to the block's recorded working directory.
    public func liveWorkingDirectory(forBlock block: BlockID) -> String? {
        if let osc = osc7Directories[block], !osc.isEmpty {
            return osc
        }
        if let live = ptys[block]?.currentWorkingDirectory, !live.isEmpty {
            return live
        }
        guard let place = place(ofBlock: block) else { return nil }
        let recorded = window(at: place).blocks[block]?.workingDirectory ?? ""
        return recorded.isEmpty ? nil : recorded
    }

    /// Focusing the pane that already has the focus leaves the workspace
    /// alone, so the views that follow the model are not woken for nothing —
    /// and a view that focuses what the model told it to does not set the
    /// model off again.
    public func focusBlock(_ block: BlockID) {
        guard let place = place(ofBlock: block),
              window(at: place).focusedBlock != block
        else { return }
        update(at: place) { $0.focusedBlock = block }
    }

    public func moveFocus(_ direction: FocusDirection, in window: WindowID) {
        guard let place = place(ofWindow: window),
              let focused = self.window(at: place).focusedBlock,
              let next = self.window(at: place).layout.neighbor(of: focused, direction: direction)
        else { return }
        update(at: place) { $0.focusedBlock = next }
    }

    public func toggleZoom(in window: WindowID) {
        guard let place = place(ofWindow: window) else { return }
        update(at: place) { $0.zoomedBlock = $0.zoomedBlock == nil ? $0.focusedBlock : nil }
    }

    public func setRatio(_ ratio: Double, ofSplit split: SplitID, in window: WindowID) {
        guard let place = place(ofWindow: window) else { return }
        update(at: place) { $0.layout = $0.layout.settingRatio(split, ratio) }
    }

    public func moveSession(_ session: SessionID, toIndex index: Int) {
        guard let srcIdx = sessions.firstIndex(where: { $0.id == session }) else { return }
        let maxIdx = max(0, sessions.count - 1)
        let dstIdx = min(max(0, index), maxIdx)
        guard srcIdx != dstIdx else { return }
        let entry = sessions.remove(at: srcIdx)
        sessions.insert(entry, at: dstIdx)
        record(.apiCall, [
            "method": "session.reorder", "session": session.rawValue, "index": String(dstIdx),
        ])
    }

    public func moveWindow(
        _ window: WindowID, toSession targetSession: SessionID, atIndex index: Int?
    ) {
        guard let place = place(ofWindow: window),
              let dstSessionIdx = sessions.firstIndex(where: { $0.id == targetSession })
        else { return }

        if place.session == dstSessionIdx {
            let maxIdx = max(0, sessions[dstSessionIdx].windows.count - 1)
            let dstIdx = min(max(0, index ?? maxIdx), maxIdx)
            guard place.window != dstIdx else { return }
            let moved = sessions[dstSessionIdx].windows.remove(at: place.window)
            sessions[dstSessionIdx].windows.insert(moved, at: dstIdx)
            record(.apiCall, [
                "method": "window.move",
                "window": window.rawValue,
                "target_session": targetSession.rawValue,
                "index": String(dstIdx),
            ])
        } else {
            let moved = sessions[place.session].windows.remove(at: place.window)
            let dstLen = sessions[dstSessionIdx].windows.count
            let dstIdx = min(max(0, index ?? dstLen), dstLen)
            sessions[dstSessionIdx].windows.insert(moved, at: dstIdx)
            if sessions[place.session].windows.isEmpty {
                sessions.remove(at: place.session)
            }
            record(.apiCall, [
                "method": "window.move",
                "window": window.rawValue,
                "target_session": targetSession.rawValue,
                "index": String(dstIdx),
            ])
        }
    }

    public func swapBlocks(_ a: BlockID, _ b: BlockID, in window: WindowID) {
        guard a != b,
              let place = place(ofWindow: window),
              sessions[place.session].windows[place.window].blocks[a] != nil,
              sessions[place.session].windows[place.window].blocks[b] != nil
        else { return }
        update(at: place) { $0.layout = $0.layout.swapping(a, b) }
        record(.apiCall, [
            "method": "session.swap_blocks", "a": a.rawValue, "b": b.rawValue,
        ])
    }

    // MARK: - Data plane

    /// The size each block's terminal last reported, as its pseudo-terminal
    /// holds it.
    public private(set) var grids: [BlockID: GridSize] = [:]

    public func sendInput(_ data: Data, to block: BlockID) {
        if !data.isEmpty {
            receivedAnyUserInput = true
        }
        lastInput[block] = now()
        ptys[block]?.write(data)
    }

    /// True when the local fallback backend still holds only its single initial
    /// pane and has never received user input (safe to upgrade transparently to
    /// `aimd` without discarding user work).
    public var isUntouchedInitialSession: Bool {
        guard !receivedAnyUserInput,
              sessions.count == 1,
              sessions[0].windows.count == 1,
              sessions[0].windows[0].blocks.count == 1
        else { return false }
        return true
    }

    /// Stops all live local PTYs and clears subscriptions when tearing down a
    /// fallback local backend (for example after reconnecting to `aimd`).
    public func stopAll() {
        let running = Array(ptys.values)
        ptys.removeAll()
        listeners.removeAll()
        lastInput.removeAll()
        lastOutput.removeAll()
        osc7Directories.removeAll()
        for pty in running {
            pty.stop()
        }
    }

    public func resizeBlock(_ block: BlockID, to grid: GridSize) {
        guard place(ofBlock: block) != nil else { return }
        grids[block] = grid
        ptys[block]?.resize(to: grid)
    }

    /// Subscribing is what starts a block's shell, so seeding the workspace
    /// and the structure tests leave the machine alone.
    public func subscribeToOutput(
        of block: BlockID, handler: @escaping (Data) -> Void
    ) -> OutputSubscription {
        let id = nextListenerID
        nextListenerID += 1
        listeners.append(Listener(id: id, block: block, handler: handler))
        startShell(for: block)
        return OutputSubscription { [weak self] in
            self?.listeners.removeAll { $0.id == id }
        }
    }

    private struct Listener {
        let id: Int
        let block: BlockID
        let handler: (Data) -> Void
    }

    @ObservationIgnored private var listeners: [Listener] = []
    @ObservationIgnored private var nextListenerID = 1

    private func emit(_ data: Data, from block: BlockID) {
        for listener in listeners where listener.block == block {
            listener.handler(data)
        }
    }

    // MARK: - Shells

    @ObservationIgnored private var ptys: [BlockID: PtyProcess] = [:]
    @ObservationIgnored private var osc7Directories: [BlockID: String] = [:]

    /// Starts the block's shell, unless it already has one, its shell has
    /// already exited, or the workspace no longer holds the block. The grid is
    /// the one the terminal reported, when it already has, and the usual
    /// eighty by twenty-four otherwise.
    private func startShell(for block: BlockID) {
        guard ptys[block] == nil,
              let place = place(ofBlock: block),
              let subject = window(at: place).blocks[block]
        else { return }
        if case .exited = subject.activity { return }

        let pty = PtyProcess()
        pty.onOutput = { [weak self] data in
            self?.noteOutput(from: block)
            self?.emit(data, from: block)
        }
        pty.onExit = { [weak self] code in self?.shellExited(block, code: code) }
        ptys[block] = pty
        do {
            try pty.start(
                executable: shell,
                directory: directoryToStartIn(subject.workingDirectory),
                grid: grids[block] ?? GridSize(columns: 80, rows: 24)
            )
        } catch {
            shellExited(block, code: 1)
        }
    }

    /// A block's working directory need not exist: the sample workspace names
    /// directories this machine may never have had. Home stands in for them.
    private func directoryToStartIn(_ path: String) -> String {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return exists && isDirectory.boolValue ? path : NSHomeDirectory()
    }

    /// Closes the block automatically on clean exit (`code == 0`) or normal
    /// interactive shell exit (`exit` / `⌃D`, even when `$?` carries over a
    /// previous command's status like `1` or `130`). Immediate startup failures
    /// and fatal crashes stay open with their exit code so output stays readable.
    private func shellExited(_ block: BlockID, code: Int32) {
        ptys[block] = nil
        guard let place = place(ofBlock: block) else { return }
        let exitingBlock = window(at: place).blocks[block]
        let hadInput = lastInput[block] != nil
        if shouldAutoCloseBlockOnExit(
            exitCode: code,
            isShell: exitingBlock?.isRootShell ?? (exitingBlock?.program.isShell ?? true),
            hadUserInput: hadInput,
            closeOnCleanExit: closeOnCleanExit
        ) {
            closeBlock(block)
            return
        }
        update(at: place) { $0.blocks[block]?.activity = .exited(code: code) }
    }

    // MARK: - Working or waiting

    /// How long a block must print nothing before it counts as idle again.
    private static let quietPeriod: TimeInterval = 1.5

    /// Output this soon after a keystroke is the terminal echoing it back,
    /// which is the user working rather than the shell.
    private static let echoPeriod: TimeInterval = 0.3

    @ObservationIgnored private var receivedAnyUserInput = false
    @ObservationIgnored private var lastInput: [BlockID: Date] = [:]
    @ObservationIgnored private var lastOutput: [BlockID: Date] = [:]

    /// A block is busy while its shell prints on its own. Only the two
    /// transitions touch the workspace: output that merely keeps a busy block
    /// busy writes nothing, so a chatty shell does not wake the views chunk
    /// by chunk.
    private func noteOutput(from block: BlockID) {
        let at = now()
        if let typed = lastInput[block], at.timeIntervalSince(typed) < Self.echoPeriod {
            return
        }
        lastOutput[block] = at

        guard let place = place(ofBlock: block),
              window(at: place).blocks[block]?.activity == .idle
        else { return }
        update(at: place) { $0.blocks[block]?.activity = .busy }
        waitForQuiet(block, Self.quietPeriod)
    }

    /// Puts a busy block back to idle once the quiet period has passed with
    /// nothing printed, and waits out whatever is left of it otherwise. A
    /// block whose shell has gone in the meantime is left exited.
    private func waitForQuiet(_ block: BlockID, _ delay: TimeInterval) {
        afterDelay(delay) { [weak self] in
            guard let self,
                  let place = place(ofBlock: block),
                  window(at: place).blocks[block]?.activity == .busy
            else { return }

            let quiet = now().timeIntervalSince(lastOutput[block] ?? .distantPast)
            if quiet < Self.quietPeriod {
                waitForQuiet(block, Self.quietPeriod - quiet)
            } else {
                update(at: place) { $0.blocks[block]?.activity = .idle }
            }
        }
    }

    // MARK: - Sample data

    /// Fills the workspace with the sessions from the Rex screenshot, so the
    /// UI has something to draw before a server is there.
    public func seedSampleWorkspace() {
        let code = NSHomeDirectory() + "/code"

        let seo = createSession(
            label: "play-store-seo", workingDirectory: code + "/play-store-seo", program: .claude
        )
        let caffeine = windows(of: seo)[0].id
        setLabel("Caffeine", forWindow: caffeine)
        for (label, program) in [
            ("Rayan", ProgramKind.claude),
            ("New Stickers", .codex),
            ("OCR Books", .claude),
            ("QBank Viewer", .shell),
        ] {
            newWindow(
                in: seo, label: label, workingDirectory: code + "/play-store-seo", program: program
            )
        }

        let nd7 = createSession(
            label: "ND7", workingDirectory: code + "/nd7", program: .gemini
        )
        setLabel("Gemini", forWindow: windows(of: nd7)[0].id)

        let adjust = createSession(
            label: "Adjust", workingDirectory: code + "/work/adjust", program: .claude
        )
        setLabel("Deeplinking Thread #1", forWindow: windows(of: adjust)[0].id)

        let render = createSession(
            label: "nd7-render-s2", workingDirectory: code + "/nd7-core", program: .antigravity
        )
        setLabel("agy-s2", forWindow: windows(of: render)[0].id)

        splitIntoThreePanes(caffeine)
    }

    /// Caffeine is the window the screenshot shows split: the agent on the
    /// left, two shells stacked on the right.
    private func splitIntoThreePanes(_ window: WindowID) {
        guard let place = place(ofWindow: window),
              let agent = self.window(at: place).layout.leaves.first,
              let shell = splitBlock(agent, axis: .horizontal)
        else { return }
        splitBlock(shell, axis: .vertical)
        focusBlock(agent)
    }

    private func windows(of session: SessionID) -> [Window] {
        sessions.first { $0.id == session }?.windows ?? []
    }

    // MARK: - Where a window sits

    private typealias Place = (session: Int, window: Int)

    private func place(ofWindow id: WindowID) -> Place? {
        for (session, each) in sessions.enumerated() {
            if let window = each.windows.firstIndex(where: { $0.id == id }) {
                return (session, window)
            }
        }
        return nil
    }

    private func place(ofBlock id: BlockID) -> Place? {
        for (session, each) in sessions.enumerated() {
            if let window = each.windows.firstIndex(where: { $0.blocks[id] != nil }) {
                return (session, window)
            }
        }
        return nil
    }

    private func window(at place: Place) -> Window {
        sessions[place.session].windows[place.window]
    }

    private func update(at place: Place, _ change: (inout Window) -> Void) {
        change(&sessions[place.session].windows[place.window])
    }

    // MARK: - Blocks and the audit log

    private func newBlock(workingDirectory: String, program: ProgramKind) -> Block {
        Block(label: program.rawValue, workingDirectory: workingDirectory, program: program)
    }

    private func record(_ kind: AuditKind, _ fields: [String: String]) {
        auditEntries.append(
            AuditEntry(seq: auditEntries.count + 1, timestamp: now(), kind: kind, fields: fields)
        )
    }

    private func recordSpawn(of block: Block, window: WindowID, session: SessionID) {
        record(.spawn, [
            "block": block.id.rawValue,
            "window": window.rawValue,
            "session": session.rawValue,
            "program": block.program.rawValue,
            "cwd": block.workingDirectory,
        ])
    }
}
