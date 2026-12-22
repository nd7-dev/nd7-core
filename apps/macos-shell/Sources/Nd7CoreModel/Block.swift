import Foundation

/// What a block is running. The sidebar and pane header pick their badge icon
/// and color from this.
public enum ProgramKind: String, CaseIterable, Hashable, Sendable {
    case shell
    case bash
    case zsh
    case fish
    case claude
    case codex
    case antigravity
    case gemini
    case opencode
    case neovim
    case vim
    case git
    case ssh
    case docker
    case rust
    case python
    case node
    case go
    case monitor
    case pager

    /// Whether this program is an interactive shell.
    public var isShell: Bool {
        switch self {
        case .shell, .bash, .zsh, .fish:
            true
        default:
            false
        }
    }

    /// Whether this program is a coding agent whose identity should stay pinned
    /// on the window even while it runs child shell/build/git tool calls.
    public var isAgent: Bool {
        switch self {
        case .claude, .codex, .antigravity, .gemini, .opencode:
            true
        default:
            false
        }
    }
}

/// Server-reported 5-state agent attention rollup (`blocked > working > done > idle > unknown`).
public enum AgentAttentionState: String, Codable, Hashable, Sendable {
    case unknown
    case idle
    case working
    case done
    case blocked

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self = AgentAttentionState(rawValue: raw) ?? .unknown
    }

    public var priority: Int {
        switch self {
        case .unknown: 0
        case .idle: 1
        case .done: 2
        case .working: 3
        case .blocked: 4
        }
    }

    public static func rollup<S: Sequence>(_ states: S) -> AgentAttentionState
    where S.Element == AgentAttentionState {
        states.max(by: { $0.priority < $1.priority }) ?? .unknown
    }
}

/// Live process metadata reported by `nd7d` (`block.process_changed` / `BlockView`).
public struct BlockProcessInfo: Codable, Hashable, Sendable {
    public let pid: UInt32
    public let name: String
    public let path: String?
    public let invokedPath: String?
    public let argv0: String?
    public let script: String?
    public let cwd: String?
    /// Live OS Seatbelt confinement status reported by `nd7d` (`sandbox_check`).
    public let sandboxed: Bool

    enum CodingKeys: String, CodingKey {
        case pid
        case name
        case path
        case invokedPath = "invoked_path"
        case argv0
        case script
        case cwd
        case sandboxed
    }

    public init(
        pid: UInt32,
        name: String,
        path: String? = nil,
        invokedPath: String? = nil,
        argv0: String? = nil,
        script: String? = nil,
        cwd: String? = nil,
        sandboxed: Bool = false
    ) {
        self.pid = pid
        self.name = name
        self.path = path
        self.invokedPath = invokedPath
        self.argv0 = argv0
        self.script = script
        self.cwd = cwd
        self.sandboxed = sandboxed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pid = try c.decode(UInt32.self, forKey: .pid)
        self.name = try c.decode(String.self, forKey: .name)
        self.path = try c.decodeIfPresent(String.self, forKey: .path)
        self.invokedPath = try c.decodeIfPresent(String.self, forKey: .invokedPath)
        self.argv0 = try c.decodeIfPresent(String.self, forKey: .argv0)
        self.script = try c.decodeIfPresent(String.self, forKey: .script)
        self.cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        self.sandboxed = try c.decodeIfPresent(Bool.self, forKey: .sandboxed) ?? false
    }

    /// Classifies a block's live foreground process and ancestor chain into a
    /// `(ProgramKind, displayName, isAtShellPrompt)` tuple, matching Rex:
    ///
    /// 1. Explicit `agentName` or any agent in `foreground` / `ancestors` wins
    ///    so running child `zsh`/`git`/`cargo` tool calls never cause the row
    ///    icon or label to flicker away from Claude / Antigravity / Codex.
    /// 2. Otherwise classifies the foreground process (`script`, `invokedPath`,
    ///    `argv0`, `name`, `path`).
    /// 3. At an idle interactive shell prompt (`zsh`/`bash`/`fish`), sets
    ///    `isAtShellPrompt = true` and labels the window with the current
    ///    directory's folder name (or `~` at `$HOME`).
    public static func classify(
        foreground: BlockProcessInfo?,
        ancestors: [BlockProcessInfo] = [],
        agentName: String? = nil,
        fallbackArgv: [String] = [],
        cwd: String? = nil,
        homeDirectory: String = NSHomeDirectory()
    ) -> (kind: ProgramKind, displayName: String, isAtShellPrompt: Bool) {
        // Live foreground + ancestor process tree is authoritative: walk
        // foreground first, then ancestors for an owning agent (so child
        // `zsh`/`git`/`cargo` tool calls keep the agent icon/name), and never
        // let a stale `agentName` from an exited agent override a live shell
        // or editor.
        if let fg = foreground {
            if let agent = classifyAgent(fg) {
                return (agent.kind, agent.label, false)
            }
            for anc in ancestors {
                if let agent = classifyAgent(anc) {
                    return (agent.kind, agent.label, false)
                }
            }
            return classifyForegroundNonAgent(fg, cwd: fg.cwd ?? cwd, homeDirectory: homeDirectory)
        }

        if let agentName, let agent = classifyAgentName(agentName) {
            return (agent.kind, agent.label, false)
        }

        // Fallback when no live foreground info is present (e.g. local backend or tests).
        if let agent = classifyFallbackArgvAgent(fallbackArgv) {
            return (agent.kind, agent.label, false)
        }
        if let firstArg = fallbackArgv.first, !firstArg.isEmpty {
            let base = URL(fileURLWithPath: firstArg).lastPathComponent.lowercased()
            if let shellKind = classifyShellKind(base) {
                return (shellKind, shellDirectoryLabel(cwd: cwd, homeDirectory: homeDirectory), false)
            }
        }
        return (.shell, shellDirectoryLabel(cwd: cwd, homeDirectory: homeDirectory), false)
    }

    private static func classifyFallbackArgvAgent(_ argv: [String]) -> (kind: ProgramKind, label: String)? {
        guard !argv.isEmpty else { return nil }
        // Wrapper form used when launching agents via login shell:
        // e.g. `["/bin/zsh", "-lc", "exec \"$@\"", "--", "claude", ...]`
        if let sepIdx = argv.firstIndex(of: "--"), sepIdx + 1 < argv.count {
            let target = argv[sepIdx + 1]
            if let match = classifyAgentExecutableOrPath(target) {
                return match
            }
        }
        if let first = argv.first, let match = classifyAgentExecutableOrPath(first) {
            return match
        }
        // Runtime launcher form: `node /path/to/claude-code/cli.js` or `env claude`.
        if argv.count >= 2, let first = argv.first {
            let base = URL(fileURLWithPath: first).lastPathComponent.lowercased()
            let runtimes: Set<String> = ["env", "node", "nodejs", "bun", "deno", "python", "python3", "npx"]
            if runtimes.contains(base) || base.hasPrefix("python3.") {
                for arg in argv.dropFirst() where !arg.hasPrefix("-") {
                    return classifyAgentExecutableOrPath(arg)
                }
            }
        }
        return nil
    }

    private static func classifyAgentExecutableOrPath(_ raw: String) -> (kind: ProgramKind, label: String)? {
        let trimmed = raw.hasPrefix("-") ? String(raw.dropFirst()) : raw
        guard !trimmed.isEmpty else { return nil }
        let base = URL(fileURLWithPath: trimmed).lastPathComponent
        if let match = classifyAgentName(base) {
            return match
        }
        return classifyAgentInstallPath(trimmed)
    }

    private static func classifyAgent(_ info: BlockProcessInfo) -> (kind: ProgramKind, label: String)? {
        // Check explicit executable/script basenames first so e.g. `/Users/claude/bin/codex`
        // classifies as Codex (basename) rather than being hijacked by a parent directory name.
        var basenames: [String] = []
        var fullPaths: [String] = []
        if let script = info.script, !script.isEmpty {
            basenames.append(URL(fileURLWithPath: script).lastPathComponent)
            fullPaths.append(script)
        }
        if let invoked = info.invokedPath, !invoked.isEmpty {
            basenames.append(URL(fileURLWithPath: invoked).lastPathComponent)
            fullPaths.append(invoked)
        }
        if let argv0 = info.argv0, !argv0.isEmpty {
            let trimmed = argv0.hasPrefix("-") ? String(argv0.dropFirst()) : argv0
            basenames.append(URL(fileURLWithPath: trimmed).lastPathComponent)
            if trimmed.contains("/") {
                fullPaths.append(trimmed)
            }
        }
        if !info.name.isEmpty {
            basenames.append(info.name)
        }
        if let path = info.path, !path.isEmpty {
            basenames.append(URL(fileURLWithPath: path).lastPathComponent)
            fullPaths.append(path)
        }

        for name in basenames {
            if let match = classifyAgentName(name) {
                return match
            }
        }
        for path in fullPaths {
            if let match = classifyAgentInstallPath(path) {
                return match
            }
        }
        return nil
    }

    private static func classifyAgentName(_ raw: String) -> (kind: ProgramKind, label: String)? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if lower == "claude" || lower == "claude-code" || lower == "claude code"
            || lower == "claude.js" || lower == "claude.mjs"
            || lower.hasPrefix("claude-")
        {
            return (.claude, "Claude Code")
        }
        if lower == "agy" || lower.hasPrefix("agy-")
            || lower == "antigravity" || lower.hasPrefix("antigravity-")
        {
            return (.antigravity, "Antigravity")
        }
        if lower == "codex" || lower == "codex-cli" || lower.hasPrefix("codex-") {
            return (.codex, "Codex")
        }
        if lower == "gemini" || lower == "gemini-cli" || lower == "gemini cli"
            || lower.hasPrefix("gemini-")
        {
            return (.gemini, "Gemini")
        }
        if lower == "opencode" || lower == "open code" || lower.hasPrefix("opencode-") {
            return (.opencode, "OpenCode")
        }
        return nil
    }

    private static func classifyAgentInstallPath(_ rawPath: String) -> (kind: ProgramKind, label: String)? {
        let lower = rawPath.lowercased()
        if lower.contains("/@anthropic-ai/claude-code/")
            || lower.contains("/claude-code/")
            || lower.contains("/claude/versions/")
        {
            return (.claude, "Claude Code")
        }
        if lower.contains("/antigravity.app/")
            || lower.contains("/@google/antigravity/")
            || lower.contains("/antigravity-cli/")
        {
            return (.antigravity, "Antigravity")
        }
        if lower.contains("/@openai/codex/") || lower.contains("/codex-cli/") {
            return (.codex, "Codex")
        }
        if lower.contains("/@google/gemini-cli/") || lower.contains("/gemini-cli/") {
            return (.gemini, "Gemini")
        }
        if lower.contains("/opencode-ai/") || lower.contains("/.opencode/bin/") {
            return (.opencode, "OpenCode")
        }
        return nil
    }

    private static func classifyForegroundNonAgent(
        _ info: BlockProcessInfo,
        cwd: String?,
        homeDirectory: String
    ) -> (kind: ProgramKind, displayName: String, isAtShellPrompt: Bool) {
        let hasScript = info.script.map { !$0.isEmpty } ?? false
        let primaryName: String = {
            if let script = info.script, !script.isEmpty {
                let base = URL(fileURLWithPath: script).lastPathComponent
                if !base.isEmpty { return base }
            }
            if let invoked = info.invokedPath, !invoked.isEmpty {
                let base = URL(fileURLWithPath: invoked).lastPathComponent
                if !base.isEmpty { return base }
            }
            if let argv0 = info.argv0, !argv0.isEmpty {
                let stripped = argv0.hasPrefix("-") ? String(argv0.dropFirst()) : argv0
                let base = URL(fileURLWithPath: stripped).lastPathComponent
                if !base.isEmpty { return base }
            }
            return info.name
        }()

        let lower = primaryName.lowercased()
        let execLower = info.name.lowercased()

        if !hasScript, let shellKind = classifyShellKind(lower), isShellName(execLower) {
            return (shellKind, shellDirectoryLabel(cwd: cwd, homeDirectory: homeDirectory), true)
        }
        if lower == "nvim" || lower == "neovim" || execLower == "nvim" {
            return (.neovim, "Neovim", false)
        }
        if lower == "vim" || lower == "vi" || lower == "mvim" {
            return (.vim, "Vim", false)
        }
        if lower == "lazygit" {
            return (.git, "lazygit", false)
        }
        if lower == "git" || lower == "gh" || lower == "tig" || lower == "jj" {
            return (.git, primaryName, false)
        }
        if lower == "ssh" || lower == "mosh" || lower == "mosh-client" || lower == "sftp" || lower == "scp" {
            return (.ssh, "SSH", false)
        }
        if lower == "docker" || lower == "podman" || lower == "kubectl" || lower == "k9s" || lower == "colima" {
            return (.docker, primaryName, false)
        }
        if lower == "cargo" || lower == "rustc" || lower == "rustup" || lower == "rust-analyzer" {
            return (.rust, primaryName == "cargo" ? "Cargo" : primaryName, false)
        }
        if lower == "python" || lower == "python3" || lower.hasPrefix("python3.") || lower == "ipython" || lower == "pytest" || lower == "uv" {
            return (.python, primaryName.hasPrefix("python") ? "Python" : primaryName, false)
        }
        if lower == "bun" || lower == "deno" || lower == "node" || lower == "nodejs" || lower == "npm" || lower == "pnpm" || lower == "yarn" || lower == "tsx" {
            let label = lower == "node" || lower == "nodejs" ? "Node" : (lower == "bun" ? "Bun" : primaryName)
            return (.node, label, false)
        }
        if lower == "go" || lower == "gofmt" || lower == "dlv" {
            return (.go, "Go", false)
        }
        if lower == "btop" || lower == "htop" || lower == "top" || lower == "btm" || lower == "glances" {
            return (.monitor, primaryName, false)
        }
        if lower == "less" || lower == "man" || lower == "more" || lower == "bat" {
            return (.pager, primaryName, false)
        }
        if let shellKind = classifyShellKind(execLower) {
            if hasScript {
                return (shellKind, primaryName.isEmpty ? "Shell" : primaryName, false)
            }
            return (shellKind, shellDirectoryLabel(cwd: cwd, homeDirectory: homeDirectory), true)
        }
        return (.shell, primaryName.isEmpty ? "Shell" : primaryName, false)
    }

    private static func classifyShellKind(_ lower: String) -> ProgramKind? {
        let stripped = lower.hasPrefix("-") ? String(lower.dropFirst()) : lower
        switch stripped {
        case "bash":
            return .bash
        case "zsh":
            return .zsh
        case "fish":
            return .fish
        case "sh", "dash", "nu", "tcsh", "csh", "ksh", "login":
            return .shell
        default:
            return nil
        }
    }

    private static func isShellName(_ lower: String) -> Bool {
        classifyShellKind(lower) != nil
    }

    /// Returns `true` when `argv` launches an interactive shell session
    /// (e.g. `["/bin/zsh", "-l"]`, `["/bin/bash"]`, `["/opt/homebrew/bin/fish", "-l"]`)
    /// rather than a one-shot `-c`/`-lc` command wrapper or script file.
    public static func isInteractiveShellArgv(_ argv: [String]) -> Bool {
        guard let first = argv.first, !first.isEmpty else { return false }
        let base = URL(fileURLWithPath: first).lastPathComponent.lowercased()
        guard isShellName(base) else { return false }
        for arg in argv.dropFirst() {
            if arg == "--" || arg == "-c" || arg == "--command" {
                return false
            }
            if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.dropFirst().contains("c") {
                return false
            }
            if !arg.hasPrefix("-") {
                return false
            }
        }
        return true
    }

    private static func shellDirectoryLabel(cwd: String?, homeDirectory: String) -> String {
        guard let cwd, !cwd.isEmpty else { return "Shell" }
        let trimmedHome = homeDirectory.count > 1 && homeDirectory.hasSuffix("/")
            ? String(homeDirectory.dropLast())
            : homeDirectory
        let trimmedCwd = cwd.count > 1 && cwd.hasSuffix("/")
            ? String(cwd.dropLast())
            : cwd
        if trimmedCwd == trimmedHome {
            return "~"
        }
        let name = URL(fileURLWithPath: trimmedCwd).lastPathComponent
        return name.isEmpty ? "Shell" : name
    }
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
    public var attentionState: AgentAttentionState
    public var foregroundName: String?
    public var isAtShellPrompt: Bool
    /// Whether the block's root process was spawned as an interactive shell
    /// (e.g. `/bin/zsh -l`), independent of what foreground child process ran
    /// moments before the shell exited.
    public var isRootShell: Bool
    public var completionSeq: UInt64
    public var sandbox: SandboxState
    /// True while a remote pane/window is optimistically opening in the UI
    /// before the remote `aimd` RPC returns the real block ID.
    public var isPending: Bool

    /// The block that spawned this one, when an agent did. F4 hangs the
    /// block's default permissions on this.
    public let creator: BlockID?

    public init(
        id: BlockID = BlockID(),
        label: String,
        workingDirectory: String,
        program: ProgramKind = .shell,
        activity: ActivityState = .idle,
        attentionState: AgentAttentionState = .unknown,
        foregroundName: String? = nil,
        isAtShellPrompt: Bool = false,
        isRootShell: Bool? = nil,
        completionSeq: UInt64 = 0,
        sandbox: SandboxState? = nil,
        isPending: Bool = false,
        creator: BlockID? = nil
    ) {
        self.id = id
        self.label = label
        self.workingDirectory = workingDirectory
        self.program = program
        self.activity = activity
        self.attentionState = attentionState
        self.foregroundName = foregroundName
        self.isAtShellPrompt = isAtShellPrompt
        self.isRootShell = isRootShell ?? program.isShell
        self.completionSeq = completionSeq
        self.sandbox = sandbox ?? SandboxState(sandboxed: false, projectRoot: workingDirectory)
        self.isPending = isPending
        self.creator = creator
    }

    /// Friendly display name when a coding agent is running in this block.
    public var agentDisplayName: String? {
        switch program {
        case .claude: "Claude"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .gemini: "Gemini"
        case .opencode: "OpenCode"
        default: nil
        }
    }

    /// True when an unsandboxed pane is actively running a coding agent (not an
    /// idle shell or exited process), warranting the unsandboxed sandbox chip
    /// and proactive "Start in Sandbox…" offer.
    public var isActiveUnsandboxedAgent: Bool {
        guard program.isAgent, !isAtShellPrompt, !sandbox.sandboxed, !sandbox.processSandboxed else {
            return false
        }
        if case .exited = activity { return false }
        return true
    }
}
