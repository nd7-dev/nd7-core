import Foundation

/// How the macOS Option key behaves in Aim's terminal panes.
public enum AimOptionAsAlt: String, CaseIterable, Codable, Equatable, Sendable {
    case none
    case left
    case right
    case both

    /// Integer value matching `Nd7SurfaceConfig.option_as_alt`:
    /// `0`=false, `1`=true(both), `2`=left, `3`=right.
    public var renderCode: Int32 {
        switch self {
        case .none: 0
        case .both: 1
        case .left: 2
        case .right: 3
        }
    }
}

/// Cursor shape configured in `config.toml`.
public enum AimCursorStyle: String, CaseIterable, Codable, Equatable, Sendable {
    case block
    case bar
    case underline
}

/// Smooth GPU cursor movement animation configured in `[terminal] cursor_animation`.
public enum AimCursorAnimation: String, CaseIterable, Codable, Equatable, Sendable {
    case off
    case glide
    case smear
    case comet

    /// Parses canonical names plus familiar Ghostty/Rex/Kitty aliases.
    public static func parse(_ raw: String) -> AimCursorAnimation? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "none", "false": .off
        case "glide", "smooth": .glide
        case "smear", "warp": .smear
        case "comet", "trail": .comet
        default: nil
        }
    }
}

/// UI motion/animation preset configured in `[window] animation_style`.
public enum AimAnimationStyle: String, CaseIterable, Codable, Equatable, Sendable {
    case snappy
    case subtle
    case none

    public var isEnabled: Bool { self != .none }

    /// Multiplier applied to base animation durations (`0` disables motion).
    public var durationMultiplier: Double {
        switch self {
        case .snappy: 1.0
        case .subtle: 0.65
        case .none: 0.0
        }
    }
}

/// Complete user configuration loaded from `~/.config/aim/config.toml`.
public struct AimConfig: Equatable, Sendable {
    public struct Font: Equatable, Sendable {
        public var family: String
        public var size: Double
        public var lineHeight: Double
        public var ligatures: Bool

        public init(
            family: String = "SF Mono",
            size: Double = 13.0,
            lineHeight: Double = 1.15,
            ligatures: Bool = true
        ) {
            self.family = family
            self.size = size
            self.lineHeight = lineHeight
            self.ligatures = ligatures
        }
    }

    public struct Colors: Equatable, Sendable {
        public var preset: String
        public var background: String?
        public var foreground: String?
        public var cursor: String?
        public var selectionBackground: String?
        public var palette: [String]?

        public init(
            preset: String = "aim-dark",
            background: String? = nil,
            foreground: String? = nil,
            cursor: String? = nil,
            selectionBackground: String? = nil,
            palette: [String]? = nil
        ) {
            self.preset = preset
            self.background = background
            self.foreground = foreground
            self.cursor = cursor
            self.selectionBackground = selectionBackground
            self.palette = palette
        }
    }

    public struct Window: Equatable, Sendable {
        public var width: Double
        public var height: Double
        public var padding: Double
        public var sidebarVisible: Bool
        public var sidebarWidth: Double
        public var quitOnLastWindowClose: Bool
        public var opacity: Double
        public var backgroundBlur: Bool
        public var blurRadius: Int
        public var animationStyle: AimAnimationStyle

        public init(
            width: Double = 1100,
            height: Double = 700,
            padding: Double = 8,
            sidebarVisible: Bool = true,
            sidebarWidth: Double = 240,
            quitOnLastWindowClose: Bool = true,
            opacity: Double = 1.0,
            backgroundBlur: Bool = true,
            blurRadius: Int = 20,
            animationStyle: AimAnimationStyle = .snappy
        ) {
            self.width = width
            self.height = height
            self.padding = padding
            self.sidebarVisible = sidebarVisible
            self.sidebarWidth = sidebarWidth
            self.quitOnLastWindowClose = quitOnLastWindowClose
            self.opacity = opacity
            self.backgroundBlur = backgroundBlur
            self.blurRadius = blurRadius
            self.animationStyle = animationStyle
        }
    }

    public struct Terminal: Equatable, Sendable {
        public static let minCursorAnimationDurationMs: Int = 20
        public static let maxCursorAnimationDurationMs: Int = 300
        public static let defaultCursorAnimationDurationMs: Int = 100
        public static let defaultCursorTrailLength: Double = 0.55

        public var shell: String?
        public var scrollbackLines: Int
        public var cursorStyle: AimCursorStyle
        public var cursorBlink: Bool
        public var cursorAnimation: AimCursorAnimation
        public var cursorAnimationDurationMs: Int
        public var cursorTrailLength: Double
        public var cursorAnimateTyping: Bool
        public var copyOnSelect: Bool
        public var optionAsAlt: AimOptionAsAlt
        public var macosEditingShortcuts: Bool

        public init(
            shell: String? = nil,
            scrollbackLines: Int = 10_000,
            cursorStyle: AimCursorStyle = .block,
            cursorBlink: Bool = false,
            cursorAnimation: AimCursorAnimation = .glide,
            cursorAnimationDurationMs: Int = defaultCursorAnimationDurationMs,
            cursorTrailLength: Double = defaultCursorTrailLength,
            cursorAnimateTyping: Bool = true,
            copyOnSelect: Bool = false,
            optionAsAlt: AimOptionAsAlt = .left,
            macosEditingShortcuts: Bool = true
        ) {
            self.shell = shell
            self.scrollbackLines = scrollbackLines
            self.cursorStyle = cursorStyle
            self.cursorBlink = cursorBlink
            self.cursorAnimation = cursorAnimation
            self.cursorAnimationDurationMs = Self.clampCursorAnimationDurationMs(cursorAnimationDurationMs)
            self.cursorTrailLength = Self.clampCursorTrailLength(cursorTrailLength)
            self.cursorAnimateTyping = cursorAnimateTyping
            self.copyOnSelect = copyOnSelect
            self.optionAsAlt = optionAsAlt
            self.macosEditingShortcuts = macosEditingShortcuts
        }

        public static func clampCursorAnimationDurationMs(_ value: Int) -> Int {
            min(maxCursorAnimationDurationMs, max(minCursorAnimationDurationMs, value))
        }

        public static func clampCursorTrailLength(_ value: Double) -> Double {
            guard value.isFinite else { return defaultCursorTrailLength }
            return min(1.0, max(0.0, value))
        }
    }

    public struct Stats: Equatable, Sendable {
        public static let minIntervalSeconds: Double = 0.5
        public static let maxIntervalSeconds: Double = 30.0
        public static let defaultIntervalSeconds: Double = 2.0

        public var cpu: Bool
        public var ram: Bool
        public var heat: Bool
        public var disk: Bool
        public var intervalSeconds: Double

        public var anyEnabled: Bool {
            cpu || ram || heat || disk
        }

        public init(
            cpu: Bool = true,
            ram: Bool = true,
            heat: Bool = true,
            disk: Bool = true,
            intervalSeconds: Double = defaultIntervalSeconds
        ) {
            self.cpu = cpu
            self.ram = ram
            self.heat = heat
            self.disk = disk
            self.intervalSeconds = Self.clampInterval(intervalSeconds)
        }

        public static func clampInterval(_ value: Double) -> Double {
            guard value.isFinite else { return defaultIntervalSeconds }
            return min(maxIntervalSeconds, max(minIntervalSeconds, value))
        }
    }

    public struct Session: Equatable, Sendable {
        public static let minCheckpointIntervalSeconds: Int = 5
        public static let maxCheckpointIntervalSeconds: Int = 600
        public static let defaultCheckpointIntervalSeconds: Int = 30

        public var restore: Bool
        public var restoreScrollback: Bool
        public var restoreAgents: Bool
        public var checkpointIntervalSeconds: Int

        public init(
            restore: Bool = true,
            restoreScrollback: Bool = true,
            restoreAgents: Bool = true,
            checkpointIntervalSeconds: Int = defaultCheckpointIntervalSeconds
        ) {
            self.restore = restore
            self.restoreScrollback = restoreScrollback
            self.restoreAgents = restoreAgents
            self.checkpointIntervalSeconds = Self.clampCheckpointIntervalSeconds(
                checkpointIntervalSeconds
            )
        }

        public static func clampCheckpointIntervalSeconds(_ value: Int) -> Int {
            min(maxCheckpointIntervalSeconds, max(minCheckpointIntervalSeconds, value))
        }
    }

    public struct Keybindings: Equatable, Sendable {
        public struct CommandSpec: Identifiable, Equatable, Hashable, Sendable {
            public let id: String
            public let title: String
            public let category: String
            public let defaultShortcut: String

            public init(id: String, title: String, category: String, defaultShortcut: String) {
                self.id = id
                self.title = title
                self.category = category
                self.defaultShortcut = defaultShortcut
            }
        }

        /// Canonical catalog of every configurable keyboard shortcut in Aim,
        /// ordered by UI section. Empty `defaultShortcut` means unbound by
        /// default until set under `[keybindings]` in `config.toml`.
        public static let catalog: [CommandSpec] = [
            // Windows & Sessions
            CommandSpec(id: "new_window", title: "New Window", category: "Windows & Sessions", defaultShortcut: "cmd+t"),
            CommandSpec(id: "new_session", title: "New Session", category: "Windows & Sessions", defaultShortcut: "cmd+shift+n"),
            CommandSpec(id: "rename_session", title: "Rename Session", category: "Windows & Sessions", defaultShortcut: "cmd+shift+e"),
            CommandSpec(id: "next_window", title: "Next Window", category: "Windows & Sessions", defaultShortcut: "ctrl+tab"),
            CommandSpec(id: "previous_window", title: "Previous Window", category: "Windows & Sessions", defaultShortcut: "ctrl+shift+tab"),
            CommandSpec(id: "duplicate_window", title: "Duplicate Window", category: "Windows & Sessions", defaultShortcut: ""),
            CommandSpec(id: "close_window", title: "Close Window", category: "Windows & Sessions", defaultShortcut: ""),
            CommandSpec(id: "mute_window", title: "Mute Window Notifications", category: "Windows & Sessions", defaultShortcut: ""),
            CommandSpec(id: "select_window_1", title: "Select Window 1", category: "Windows & Sessions", defaultShortcut: "cmd+1"),
            CommandSpec(id: "select_window_2", title: "Select Window 2", category: "Windows & Sessions", defaultShortcut: "cmd+2"),
            CommandSpec(id: "select_window_3", title: "Select Window 3", category: "Windows & Sessions", defaultShortcut: "cmd+3"),
            CommandSpec(id: "select_window_4", title: "Select Window 4", category: "Windows & Sessions", defaultShortcut: "cmd+4"),
            CommandSpec(id: "select_window_5", title: "Select Window 5", category: "Windows & Sessions", defaultShortcut: "cmd+5"),
            CommandSpec(id: "select_window_6", title: "Select Window 6", category: "Windows & Sessions", defaultShortcut: "cmd+6"),
            CommandSpec(id: "select_window_7", title: "Select Window 7", category: "Windows & Sessions", defaultShortcut: "cmd+7"),
            CommandSpec(id: "select_window_8", title: "Select Window 8", category: "Windows & Sessions", defaultShortcut: "cmd+8"),
            CommandSpec(id: "select_window_9", title: "Select Window 9", category: "Windows & Sessions", defaultShortcut: "cmd+9"),

            // Panes & Splits
            CommandSpec(id: "split_right", title: "Split Right", category: "Panes & Splits", defaultShortcut: "cmd+d"),
            CommandSpec(id: "split_down", title: "Split Down", category: "Panes & Splits", defaultShortcut: "cmd+shift+d"),
            CommandSpec(id: "close_pane", title: "Close Pane", category: "Panes & Splits", defaultShortcut: "cmd+w"),
            CommandSpec(id: "zoom_pane", title: "Toggle Pane Zoom", category: "Panes & Splits", defaultShortcut: "cmd+shift+return"),
            CommandSpec(id: "equalize_splits", title: "Equalize Splits", category: "Panes & Splits", defaultShortcut: ""),
            CommandSpec(id: "focus_left", title: "Focus Pane Left", category: "Panes & Splits", defaultShortcut: "opt+cmd+left"),
            CommandSpec(id: "focus_right", title: "Focus Pane Right", category: "Panes & Splits", defaultShortcut: "opt+cmd+right"),
            CommandSpec(id: "focus_up", title: "Focus Pane Up", category: "Panes & Splits", defaultShortcut: "opt+cmd+up"),
            CommandSpec(id: "focus_down", title: "Focus Pane Down", category: "Panes & Splits", defaultShortcut: "opt+cmd+down"),
            CommandSpec(id: "focus_next_pane", title: "Focus Next Pane", category: "Panes & Splits", defaultShortcut: "cmd+]"),
            CommandSpec(id: "focus_previous_pane", title: "Focus Previous Pane", category: "Panes & Splits", defaultShortcut: "cmd+["),

            // Navigation & Overlays
            CommandSpec(id: "switcher", title: "Command Palette (Windows)", category: "Navigation & Overlays", defaultShortcut: "cmd+p"),
            CommandSpec(id: "quick_actions", title: "Command Palette (Commands)", category: "Navigation & Overlays", defaultShortcut: "cmd+shift+p"),
            CommandSpec(id: "toggle_sidebar", title: "Toggle Sidebar", category: "Navigation & Overlays", defaultShortcut: "ctrl+cmd+s"),
            CommandSpec(id: "toggle_activity_inbox", title: "Toggle Activity Inbox", category: "Navigation & Overlays", defaultShortcut: "cmd+."),
            CommandSpec(id: "jump_next_attention", title: "Jump to Next Waiting Agent", category: "Navigation & Overlays", defaultShortcut: "opt+cmd+."),
            CommandSpec(id: "navigate_back", title: "Navigate Back", category: "Navigation & Overlays", defaultShortcut: "opt+cmd+["),
            CommandSpec(id: "navigate_forward", title: "Navigate Forward", category: "Navigation & Overlays", defaultShortcut: "opt+cmd+]"),
            CommandSpec(id: "sidebar_filter", title: "Filter Sidebar", category: "Navigation & Overlays", defaultShortcut: "opt+cmd+f"),

            // Edit & Terminal
            CommandSpec(id: "copy", title: "Copy", category: "Edit & Terminal", defaultShortcut: "cmd+c"),
            CommandSpec(id: "paste", title: "Paste", category: "Edit & Terminal", defaultShortcut: "cmd+v"),
            CommandSpec(id: "select_all", title: "Select All", category: "Edit & Terminal", defaultShortcut: "cmd+a"),
            CommandSpec(id: "clear_terminal", title: "Clear Terminal", category: "Edit & Terminal", defaultShortcut: "cmd+k"),
            CommandSpec(id: "find", title: "Find in Terminal", category: "Edit & Terminal", defaultShortcut: "cmd+f"),
            CommandSpec(id: "find_next", title: "Find Next", category: "Edit & Terminal", defaultShortcut: "cmd+g"),
            CommandSpec(id: "find_previous", title: "Find Previous", category: "Edit & Terminal", defaultShortcut: "cmd+shift+g"),
            CommandSpec(id: "insert_path", title: "Insert File Path", category: "Edit & Terminal", defaultShortcut: "ctrl+cmd+i"),

            // Typography
            CommandSpec(id: "font_increase", title: "Bigger Font", category: "Typography", defaultShortcut: "cmd++"),
            CommandSpec(id: "font_decrease", title: "Smaller Font", category: "Typography", defaultShortcut: "cmd+-"),
            CommandSpec(id: "font_reset", title: "Actual Font Size", category: "Typography", defaultShortcut: "cmd+0"),

            // Application
            CommandSpec(id: "open_config", title: "Settings", category: "Application", defaultShortcut: "cmd+,"),
            CommandSpec(id: "open_config_file", title: "Open config.toml", category: "Application", defaultShortcut: "cmd+shift+,"),
            CommandSpec(id: "reload_config", title: "Reload Config", category: "Application", defaultShortcut: "cmd+shift+r"),
            CommandSpec(id: "toggle_fullscreen", title: "Enter Full Screen", category: "Application", defaultShortcut: "ctrl+cmd+f"),
            CommandSpec(id: "minimize", title: "Minimize Window", category: "Application", defaultShortcut: "cmd+m"),
            CommandSpec(id: "zoom_window", title: "Zoom Window", category: "Application", defaultShortcut: ""),
            CommandSpec(id: "hide_app", title: "Hide Aim", category: "Application", defaultShortcut: "cmd+h"),
            CommandSpec(id: "hide_others", title: "Hide Others", category: "Application", defaultShortcut: "opt+cmd+h"),
            CommandSpec(id: "quit", title: "Quit Aim", category: "Application", defaultShortcut: "cmd+q"),
        ]

        /// Command aliases normalized when reading `[keybindings]`.
        public static let commandAliases: [String: String] = [
            "open_settings": "open_config",
            "settings": "open_config",
        ]

        public static let knownCommands: Set<String> = Set(catalog.map(\.id))
            .union(commandAliases.keys)

        public static func canonicalCommand(_ raw: String) -> String {
            commandAliases[raw] ?? raw
        }

        public static func defaultShortcut(for command: String) -> String {
            let canonical = canonicalCommand(command)
            return catalog.first(where: { $0.id == canonical })?.defaultShortcut ?? ""
        }

        public static func isUnboundSpec(_ spec: String) -> Bool {
            let lower = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower == "none" || lower == "unbound" || lower == "disabled"
        }

        public var overrides: [String: String]

        public init(overrides: [String: String] = [:]) {
            var normalized: [String: String] = [:]
            for (k, v) in overrides {
                normalized[Self.canonicalCommand(k)] = v
            }
            self.overrides = normalized
        }

        public subscript(command: String) -> String? {
            get { overrides[Self.canonicalCommand(command)] }
            set { overrides[Self.canonicalCommand(command)] = newValue }
        }

        /// Returns the active shortcut string for `command` (empty when unbound
        /// by default or explicitly disabled via `"none"` / `"unbound"`).
        public func effectiveShortcut(for command: String) -> String {
            let canonical = Self.canonicalCommand(command)
            if let override = overrides[canonical] {
                return Self.isUnboundSpec(override) ? "" : override
            }
            return Self.defaultShortcut(for: canonical)
        }
    }

    public struct Notifications: Equatable, Sendable {
        public static let defaultSoundName = "Tink"
        public static let defaultSoundVolume: Double = 0.35
        public static let builtInSystemSounds: [String] = [
            "Tink", "Pop", "Purr", "Morse", "Submarine", "Glass", "Ping",
            "Bottle", "Frog", "Funk", "Hero", "Sosumi", "Basso", "Blow",
        ]

        public var enabled: Bool
        public var sound: Bool
        /// Sound name (`"Tink"`, `"Pop"`, ..., `"default"`, `"none"`, or a path to an audio file).
        public var soundName: String
        /// Playback volume (`0.0...1.0`, default `0.35`).
        public var soundVolume: Double
        /// Optional sound override when an agent is blocked / waiting for approval (`nil` inherits `soundName`).
        public var soundBlocked: String?
        /// Optional sound override when an agent finishes a task (`nil` inherits `soundName`).
        public var soundDone: String?
        public var dockBadge: Bool
        public var onBlocked: Bool
        public var onDone: Bool
        public var onOsc: Bool
        public var whenFocused: Bool

        public init(
            enabled: Bool = true,
            sound: Bool = true,
            soundName: String = Notifications.defaultSoundName,
            soundVolume: Double = Notifications.defaultSoundVolume,
            soundBlocked: String? = nil,
            soundDone: String? = nil,
            dockBadge: Bool = true,
            onBlocked: Bool = true,
            onDone: Bool = true,
            onOsc: Bool = true,
            whenFocused: Bool = false
        ) {
            self.enabled = enabled
            self.sound = sound
            let trimmed = soundName.trimmingCharacters(in: .whitespacesAndNewlines)
            self.soundName = trimmed.isEmpty ? Self.defaultSoundName : trimmed
            self.soundVolume = Self.clampVolume(soundVolume)
            let blockedTrimmed = soundBlocked?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.soundBlocked = (blockedTrimmed?.isEmpty == false) ? blockedTrimmed : nil
            let doneTrimmed = soundDone?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.soundDone = (doneTrimmed?.isEmpty == false) ? doneTrimmed : nil
            self.dockBadge = dockBadge
            self.onBlocked = onBlocked
            self.onDone = onDone
            self.onOsc = onOsc
            self.whenFocused = whenFocused
        }

        public static func clampVolume(_ value: Double) -> Double {
            guard value.isFinite else { return defaultSoundVolume }
            return min(1.0, max(0.0, value))
        }

        /// Discovers installed macOS system & user sounds (`/System/Library/Sounds` and
        /// `~/Library/Sounds`), returning gentle defaults first followed by remaining names.
        public static func availableSystemSounds(
            homeDirectory: String = NSHomeDirectory()
        ) -> [String] {
            let dirs = [
                "/System/Library/Sounds",
                URL(fileURLWithPath: homeDirectory, isDirectory: true)
                    .appendingPathComponent("Library/Sounds", isDirectory: true).path,
            ]
            let audioExts: Set<String> = ["aiff", "aif", "wav", "mp3", "m4a", "caf"]
            var discovered: Set<String> = []
            for dir in dirs {
                if let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) {
                    for entry in entries {
                        let url = URL(fileURLWithPath: entry)
                        if audioExts.contains(url.pathExtension.lowercased()) {
                            let base = url.deletingPathExtension().lastPathComponent
                            if !base.isEmpty {
                                discovered.insert(base)
                            }
                        }
                    }
                }
            }
            if discovered.isEmpty {
                return builtInSystemSounds
            }
            let preferredOrder = ["Tink", "Pop", "Purr", "Submarine", "Glass", "Morse", "Ping"]
            var ordered: [String] = []
            for name in preferredOrder where discovered.remove(name) != nil {
                ordered.append(name)
            }
            ordered.append(contentsOf: discovered.sorted())
            return ordered
        }
    }

    public struct MenuBar: Equatable, Sendable {
        public var enabled: Bool

        public init(enabled: Bool = true) {
            self.enabled = enabled
        }
    }

    public struct Sandbox: Equatable, Sendable {
        public enum BadgeMode: String, CaseIterable, Equatable, Sendable {
            case always
            case sandboxedOnly = "sandboxed_only"
            case never

            public var label: String {
                switch self {
                case .always: "Always"
                case .sandboxedOnly: "Only When Sandboxed"
                case .never: "Never"
                }
            }
        }

        /// Controls what happens to the previous unsandboxed window after the
        /// user launches a replacement sandboxed window from the agent picker.
        public enum UnsandboxedHandoff: String, CaseIterable, Equatable, Sendable {
            case ask = "ask"
            case close = "close"
            case keep = "keep"

            public var label: String {
                switch self {
                case .ask: "Ask in New Window"
                case .close: "Close Automatically"
                case .keep: "Keep Open"
                }
            }
        }

        public struct Policy: Equatable, Sendable {
            public var allowWritePaths: [String]
            public var denyWritePaths: [String]
            public var allowNetwork: Bool
            public var allowSSHAgent: Bool
            public var allowKeychain: Bool

            public init(
                allowWritePaths: [String] = [],
                denyWritePaths: [String] = [],
                allowNetwork: Bool = true,
                allowSSHAgent: Bool = true,
                allowKeychain: Bool = true
            ) {
                self.allowWritePaths = allowWritePaths
                self.denyWritePaths = denyWritePaths
                self.allowNetwork = allowNetwork
                self.allowSSHAgent = allowSSHAgent
                self.allowKeychain = allowKeychain
            }
        }

        public static let defaultAgentKeys: [String] = [
            "antigravity", "claude", "codex", "opencode", "gemini",
        ]

        public var enabled: Bool
        public var sandboxShells: Bool
        public var sandboxAgents: Bool
        public var badgeMode: BadgeMode
        public var promptOnUnsandboxedAgent: Bool
        public var unsandboxedHandoff: UnsandboxedHandoff
        public var agents: [String: Bool]
        public var policy: Policy
        public var workspaces: [String: Bool]

        public init(
            enabled: Bool = false,
            sandboxShells: Bool = false,
            sandboxAgents: Bool = false,
            badgeMode: BadgeMode = .sandboxedOnly,
            promptOnUnsandboxedAgent: Bool = true,
            unsandboxedHandoff: UnsandboxedHandoff = .ask,
            agents: [String: Bool] = [
                "antigravity": false,
                "claude": false,
                "codex": false,
                "opencode": false,
                "gemini": false,
            ],
            policy: Policy = Policy(),
            workspaces: [String: Bool] = [:]
        ) {
            self.enabled = enabled
            self.sandboxShells = sandboxShells
            self.sandboxAgents = sandboxAgents
            self.badgeMode = badgeMode
            self.promptOnUnsandboxedAgent = promptOnUnsandboxedAgent
            self.unsandboxedHandoff = unsandboxedHandoff
            self.agents = agents
            self.policy = policy
            self.workspaces = workspaces
        }

        /// Resolves whether a new pane should start under `nd7`'s Seatbelt sandbox.
        public func shouldSandbox(
            isAgent: Bool,
            agentKey: String? = nil,
            cwd: String? = nil,
            explicitOverride: Bool? = nil,
            homeDirectory: String = NSHomeDirectory()
        ) -> Bool {
            if let explicitOverride {
                return explicitOverride
            }
            if let cwd, !cwd.isEmpty, !workspaces.isEmpty {
                let normCwd = Self.expandAndNormalize(cwd, home: homeDirectory)
                // Longest matching workspace prefix wins.
                var bestMatch: (len: Int, sandbox: Bool)?
                for (rawPath, value) in workspaces {
                    let normRule = Self.expandAndNormalize(rawPath, home: homeDirectory)
                    guard !normRule.isEmpty else { continue }
                    let prefix = normRule.hasSuffix("/") ? normRule : normRule + "/"
                    if normCwd == normRule || normCwd.hasPrefix(prefix) {
                        if let current = bestMatch {
                            if normRule.count > current.len || (normRule.count == current.len && value) {
                                bestMatch = (normRule.count, value)
                            }
                        } else {
                            bestMatch = (normRule.count, value)
                        }
                    }
                }
                if let bestMatch {
                    return bestMatch.sandbox
                }
            }
            guard enabled else { return false }
            if isAgent {
                if let key = agentKey?.lowercased() {
                    let canonical = key == "agy" ? "antigravity" : key
                    if let specific = agents[canonical] ?? agents[key] {
                        return specific
                    }
                }
                return sandboxAgents
            }
            return sandboxShells
        }

        private static func expandAndNormalize(_ raw: String, home: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "" }
            let expanded: String
            if trimmed == "~" {
                expanded = home
            } else if trimmed.hasPrefix("~/") {
                expanded = home + String(trimmed.dropFirst())
            } else {
                expanded = trimmed
            }
            let std = URL(fileURLWithPath: expanded).standardizedFileURL.path
            if std.count > 1 && std.hasSuffix("/") {
                return String(std.dropLast())
            }
            return std
        }
    }

    /// A configurable pane launcher shown in the sidebar `+` New Window / New Session menus
    /// (e.g. `claude`, `claudep` with `CLAUDE_CONFIG_DIR`, `agy`, `codex`, `opencode`, `gemini`).
    public struct PaneLauncher: Identifiable, Equatable, Hashable, Sendable {
        public var id: String
        public var name: String
        public var command: String
        public var args: [String]
        public var icon: ProgramKind
        public var sandboxed: Bool
        public var env: [String: String]

        public init(
            id: String,
            name: String,
            command: String,
            args: [String] = [],
            icon: ProgramKind = .shell,
            sandboxed: Bool = true,
            env: [String: String] = [:]
        ) {
            self.id = id
            self.name = name
            self.command = command
            self.args = args
            self.icon = icon
            self.sandboxed = sandboxed
            self.env = env
        }

        public var resolvedArgv: [String] {
            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return [] }
            return [trimmed] + args
        }

        public func expandedEnv(
            homeDirectory: String = NSHomeDirectory(),
            expandHome: Bool = true
        ) -> [String: String] {
            var out: [String: String] = [:]
            for (k, v) in env {
                let key = k.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { continue }
                if expandHome && v == "~" {
                    out[key] = homeDirectory
                } else if expandHome && v.hasPrefix("~/") {
                    out[key] = homeDirectory + String(v.dropFirst())
                } else {
                    out[key] = v
                }
            }
            return out
        }

        /// Ensures `codex` runs self-contained (`--no-daemon`) when launched inside
        /// Aim's macOS Seatbelt sandbox, where setuid `/bin/ps` is denied by the
        /// kernel and a shared background daemon would escape the sandbox.
        public static func sandboxNormalizedArgv(_ argv: [String], sandboxed: Bool) -> [String] {
            guard sandboxed, let first = argv.first else { return argv }
            let base = URL(fileURLWithPath: first).lastPathComponent.lowercased()
            guard base == "codex" else { return argv }
            if argv.dropFirst().contains(where: { $0 == "--no-daemon" || $0 == "--daemon" }) {
                return argv
            }
            var updated = argv
            updated.insert("--no-daemon", at: 1)
            return updated
        }

        public func toLaunchSpec(
            homeDirectory: String = NSHomeDirectory(),
            sandboxedOverride: Bool? = nil,
            expandHome: Bool = true
        ) -> PaneLaunchSpec {
            let effectiveSandboxed = sandboxedOverride ?? sandboxed
            let rawArgv = resolvedArgv
            let finalArgv = rawArgv.isEmpty
                ? nil
                : Self.sandboxNormalizedArgv(rawArgv, sandboxed: effectiveSandboxed)
            return PaneLaunchSpec(
                argv: finalArgv,
                env: expandedEnv(homeDirectory: homeDirectory, expandHome: expandHome),
                sandboxed: effectiveSandboxed,
                program: icon
            )
        }

        public static let builtInDefaults: [PaneLauncher] = [
            PaneLauncher(
                id: "antigravity",
                name: "Antigravity",
                command: "agy",
                icon: .antigravity,
                sandboxed: true
            ),
            PaneLauncher(
                id: "claude",
                name: "Claude Code",
                command: "claude",
                icon: .claude,
                sandboxed: true
            ),
            PaneLauncher(
                id: "codex",
                name: "Codex",
                command: "codex",
                args: ["--no-daemon"],
                icon: .codex,
                sandboxed: true
            ),
            PaneLauncher(
                id: "opencode",
                name: "OpenCode",
                command: "opencode",
                icon: .opencode,
                sandboxed: true
            ),
            PaneLauncher(
                id: "gemini",
                name: "Gemini",
                command: "gemini",
                icon: .gemini,
                sandboxed: true
            ),
        ]
    }

    public var font: Font
    public var colors: Colors
    public var window: Window
    public var terminal: Terminal
    public var stats: Stats
    public var session: Session
    public var notifications: Notifications
    public var menuBar: MenuBar
    public var sandbox: Sandbox
    public var launchers: [PaneLauncher]
    public var keybindings: Keybindings

    public init(
        font: Font = Font(),
        colors: Colors = Colors(),
        window: Window = Window(),
        terminal: Terminal = Terminal(),
        stats: Stats = Stats(),
        session: Session = Session(),
        notifications: Notifications = Notifications(),
        menuBar: MenuBar = MenuBar(),
        sandbox: Sandbox = Sandbox(),
        launchers: [PaneLauncher] = PaneLauncher.builtInDefaults,
        keybindings: Keybindings = Keybindings()
    ) {
        self.font = font
        self.colors = colors
        self.window = window
        self.terminal = terminal
        self.stats = stats
        self.session = session
        self.notifications = notifications
        self.menuBar = menuBar
        self.sandbox = sandbox
        self.launchers = launchers
        self.keybindings = keybindings
    }
}

/// Result of reading and decoding a `config.toml` file.
public struct AimConfigLoadResult: Equatable, Sendable {
    public let config: AimConfig
    public let warnings: [String]
    public let fileExisted: Bool
    public let succeeded: Bool

    public init(config: AimConfig, warnings: [String], fileExisted: Bool, succeeded: Bool) {
        self.config = config
        self.warnings = warnings
        self.fileExisted = fileExisted
        self.succeeded = succeeded
    }
}

extension AimConfig {
    /// Resolves the active `config.toml` location in strict precedence order:
    /// 1. `--config <path>` / `--config=<path>` CLI flag
    /// 2. `AIM_CONFIG` environment variable
    /// 3. `$XDG_CONFIG_HOME/aim/config.toml`
    /// 4. `~/.config/aim/config.toml`
    public static func resolvePath(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory()
    ) -> URL {
        if let cliPath = extractConfigArgument(from: arguments), !cliPath.isEmpty {
            return URL(fileURLWithPath: expandTilde(cliPath, home: homeDirectory))
        }
        if let envPath = environment["AIM_CONFIG"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envPath.isEmpty
        {
            return URL(fileURLWithPath: expandTilde(envPath, home: homeDirectory))
        }
        if let xdg = environment["XDG_CONFIG_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !xdg.isEmpty
        {
            let base = URL(fileURLWithPath: expandTilde(xdg, home: homeDirectory), isDirectory: true)
            return base.appendingPathComponent("aim", isDirectory: true)
                .appendingPathComponent("config.toml")
        }
        return URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("aim", isDirectory: true)
            .appendingPathComponent("config.toml")
    }

    private static func extractConfigArgument(from arguments: [String]) -> String? {
        for (idx, arg) in arguments.enumerated() {
            if arg == "--config", idx + 1 < arguments.count {
                return arguments[idx + 1]
            }
            if arg.hasPrefix("--config=") {
                return String(arg.dropFirst("--config=".count))
            }
        }
        return nil
    }

    private static func expandTilde(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") {
            let trimmedHome = home.hasSuffix("/") ? String(home.dropLast()) : home
            return trimmedHome + "/" + path.dropFirst(2)
        }
        return path
    }

    /// Validates `#RRGGBB` 6-digit hexadecimal color strings.
    public static func isValidHexColor(_ value: String) -> Bool {
        guard value.hasPrefix("#"), value.count == 7 else { return false }
        return value.dropFirst().allSatisfy { $0.isHexDigit }
    }

    /// Loads `config.toml` from `url`. A missing file silently returns defaults;
    /// syntax errors return `fallback` with a non-fatal warning.
    public static func load(
        from url: URL, fallback: AimConfig = AimConfig()
    ) -> AimConfigLoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return AimConfigLoadResult(
                config: AimConfig(), warnings: [], fileExisted: false, succeeded: true
            )
        }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            return parse(text, fallback: fallback, fileExisted: true)
        } catch {
            return AimConfigLoadResult(
                config: fallback,
                warnings: ["aim config: could not read \(url.path): \(error.localizedDescription)"],
                fileExisted: true,
                succeeded: false
            )
        }
    }

    /// Parses TOML text into an `AimConfig`. Unknown keys produce non-fatal
    /// warnings; syntax errors preserve `fallback`.
    public static func parse(
        _ source: String,
        fallback: AimConfig = AimConfig(),
        fileExisted: Bool = true
    ) -> AimConfigLoadResult {
        let document: [String: TomlValue]
        do {
            document = try TomlParser.parse(source)
        } catch {
            return AimConfigLoadResult(
                config: fallback,
                warnings: ["aim config: syntax error (\(error)); keeping previous config"],
                fileExisted: fileExisted,
                succeeded: false
            )
        }

        var config = AimConfig()
        var warnings: [String] = []
        let knownSections: Set<String> = [
            "font", "colors", "window", "terminal", "stats", "session", "notifications",
            "menu_bar", "sandbox", "launchers", "keybindings",
        ]

        for (key, value) in document.sorted(by: { $0.key < $1.key }) {
            guard knownSections.contains(key) else {
                warnings.append("aim config: unknown top-level key '\(key)' ignored")
                continue
            }
            guard let table = value.tableValue else {
                warnings.append("aim config: expected table for '[\(key)]'")
                continue
            }
            switch key {
            case "font":
                applyFont(table, to: &config.font, warnings: &warnings)
            case "colors":
                applyColors(table, to: &config.colors, warnings: &warnings)
            case "window":
                applyWindow(table, to: &config.window, warnings: &warnings)
            case "terminal":
                applyTerminal(table, to: &config.terminal, warnings: &warnings)
            case "stats":
                applyStats(table, to: &config.stats, warnings: &warnings)
            case "session":
                applySession(table, to: &config.session, warnings: &warnings)
            case "notifications":
                applyNotifications(table, to: &config.notifications, warnings: &warnings)
            case "menu_bar":
                applyMenuBar(table, to: &config.menuBar, warnings: &warnings)
            case "sandbox":
                applySandbox(table, to: &config.sandbox, warnings: &warnings)
            case "launchers":
                applyLaunchers(table, to: &config.launchers, warnings: &warnings)
            case "keybindings":
                applyKeybindings(table, to: &config.keybindings, warnings: &warnings)
            default:
                break
            }
        }

        return AimConfigLoadResult(
            config: config, warnings: warnings, fileExisted: fileExisted, succeeded: true
        )
    }

    /// Creates the parent directory and writes `defaultTemplate` if `url` does
    /// not yet exist. Returns `true` when the file was created.
    @discardableResult
    public static func ensureTemplateExists(at url: URL) throws -> Bool {
        if FileManager.default.fileExists(atPath: url.path) {
            return false
        }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try defaultTemplate.write(to: url, atomically: true, encoding: .utf8)
        return true
    }

    /// Updates `source` TOML text in place with all UI-editable values from
    /// `config`, preserving user comments, blank lines, inline comments,
    /// custom `[colors]` hex overrides, `[keybindings]`, and unknown keys.
    public static func updatingTOML(_ source: String, with config: AimConfig) -> String {
        let updates: [(section: String, key: String, value: String)] = [
            ("font", "family", formatTOMLString(config.font.family)),
            ("font", "size", formatTOMLDouble(config.font.size, places: 1)),
            ("font", "line_height", formatTOMLDouble(config.font.lineHeight, places: 2)),
            ("font", "ligatures", config.font.ligatures ? "true" : "false"),
            ("colors", "preset", formatTOMLString(config.colors.preset)),
            ("window", "padding", "\(Int(config.window.padding.rounded()))"),
            ("window", "sidebar_visible", config.window.sidebarVisible ? "true" : "false"),
            (
                "window",
                "sidebar_width",
                "\(Int(min(480, max(160, config.window.sidebarWidth)).rounded()))"
            ),
            ("window", "opacity", formatTOMLOpacity(config.window.opacity)),
            ("window", "background_blur", config.window.backgroundBlur ? "true" : "false"),
            ("window", "blur_radius", "\(min(100, max(0, config.window.blurRadius)))"),
            ("window", "animation_style", formatTOMLString(config.window.animationStyle.rawValue)),
            (
                "window",
                "quit_on_last_window_close",
                config.window.quitOnLastWindowClose ? "true" : "false"
            ),
            ("terminal", "cursor_style", formatTOMLString(config.terminal.cursorStyle.rawValue)),
            ("terminal", "cursor_blink", config.terminal.cursorBlink ? "true" : "false"),
            (
                "terminal",
                "cursor_animation",
                formatTOMLString(config.terminal.cursorAnimation.rawValue)
            ),
            (
                "terminal",
                "cursor_animation_duration_ms",
                "\(Terminal.clampCursorAnimationDurationMs(config.terminal.cursorAnimationDurationMs))"
            ),
            (
                "terminal",
                "cursor_trail_length",
                formatTOMLDouble(
                    Terminal.clampCursorTrailLength(config.terminal.cursorTrailLength),
                    places: 2
                )
            ),
            (
                "terminal",
                "cursor_animate_typing",
                config.terminal.cursorAnimateTyping ? "true" : "false"
            ),
            ("terminal", "copy_on_select", config.terminal.copyOnSelect ? "true" : "false"),
            ("terminal", "option_as_alt", formatTOMLString(config.terminal.optionAsAlt.rawValue)),
            (
                "terminal",
                "macos_editing_shortcuts",
                config.terminal.macosEditingShortcuts ? "true" : "false"
            ),
            ("stats", "cpu", config.stats.cpu ? "true" : "false"),
            ("stats", "ram", config.stats.ram ? "true" : "false"),
            ("stats", "heat", config.stats.heat ? "true" : "false"),
            ("stats", "disk", config.stats.disk ? "true" : "false"),
            (
                "stats",
                "interval_seconds",
                formatTOMLDouble(Stats.clampInterval(config.stats.intervalSeconds), places: 1)
            ),
            ("session", "restore", config.session.restore ? "true" : "false"),
            (
                "session",
                "restore_scrollback",
                config.session.restoreScrollback ? "true" : "false"
            ),
            ("session", "restore_agents", config.session.restoreAgents ? "true" : "false"),
            (
                "session",
                "checkpoint_interval_seconds",
                "\(Session.clampCheckpointIntervalSeconds(config.session.checkpointIntervalSeconds))"
            ),
            ("notifications", "enabled", config.notifications.enabled ? "true" : "false"),
            ("notifications", "sound", config.notifications.sound ? "true" : "false"),
            ("notifications", "sound_name", formatTOMLString(config.notifications.soundName)),
            (
                "notifications",
                "sound_volume",
                formatTOMLDouble(
                    Notifications.clampVolume(config.notifications.soundVolume),
                    places: 2
                )
            ),
            (
                "notifications",
                "sound_blocked",
                formatTOMLString(config.notifications.soundBlocked ?? "")
            ),
            (
                "notifications",
                "sound_done",
                formatTOMLString(config.notifications.soundDone ?? "")
            ),
            ("notifications", "dock_badge", config.notifications.dockBadge ? "true" : "false"),
            ("notifications", "on_blocked", config.notifications.onBlocked ? "true" : "false"),
            ("notifications", "on_done", config.notifications.onDone ? "true" : "false"),
            ("notifications", "on_osc", config.notifications.onOsc ? "true" : "false"),
            (
                "notifications",
                "when_focused",
                config.notifications.whenFocused ? "true" : "false"
            ),
            ("menu_bar", "enabled", config.menuBar.enabled ? "true" : "false"),
            ("sandbox", "enabled", config.sandbox.enabled ? "true" : "false"),
            ("sandbox", "sandbox_shells", config.sandbox.sandboxShells ? "true" : "false"),
            ("sandbox", "sandbox_agents", config.sandbox.sandboxAgents ? "true" : "false"),
            ("sandbox", "badge_mode", formatTOMLString(config.sandbox.badgeMode.rawValue)),
            (
                "sandbox",
                "prompt_on_unsandboxed_agent",
                config.sandbox.promptOnUnsandboxedAgent ? "true" : "false"
            ),
            (
                "sandbox",
                "unsandboxed_handoff",
                formatTOMLString(config.sandbox.unsandboxedHandoff.rawValue)
            ),
            (
                "sandbox.policy",
                "allow_write_paths",
                formatTOMLStringArray(config.sandbox.policy.allowWritePaths)
            ),
            (
                "sandbox.policy",
                "deny_write_paths",
                formatTOMLStringArray(config.sandbox.policy.denyWritePaths)
            ),
            ("sandbox.policy", "allow_network", config.sandbox.policy.allowNetwork ? "true" : "false"),
            ("sandbox.policy", "allow_ssh_agent", config.sandbox.policy.allowSSHAgent ? "true" : "false"),
            ("sandbox.policy", "allow_keychain", config.sandbox.policy.allowKeychain ? "true" : "false"),
        ] + config.sandbox.agents.keys.sorted().map { agentKey in
            (
                "sandbox.agents",
                agentKey,
                (config.sandbox.agents[agentKey] ?? false) ? "true" : "false"
            )
        } + {
            var canonicalOverrides: [String: String] = [:]
            for cmd in config.keybindings.overrides.keys.sorted() {
                guard let val = config.keybindings.overrides[cmd] else { continue }
                let canonical = Keybindings.canonicalCommand(cmd)
                if canonical == cmd || canonicalOverrides[canonical] == nil {
                    canonicalOverrides[canonical] = val
                }
            }
            return canonicalOverrides.keys.sorted().compactMap { cmd -> (String, String, String)? in
                guard let val = canonicalOverrides[cmd] else { return nil }
                return ("keybindings", cmd, formatTOMLString(val))
            }
        }()

        var bySection: [String: [(key: String, value: String)]] = [:]
        var sectionOrder: [String] = []
        for item in updates {
            if bySection[item.section] == nil {
                sectionOrder.append(item.section)
            }
            bySection[item.section, default: []].append((item.key, item.value))
        }

        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        let hadTrailingNewline = normalized.hasSuffix("\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if hadTrailingNewline, lines.last == "" {
            lines.removeLast()
        }

        var writtenKeys: [String: Set<String>] = [:]
        var sectionEndIndices: [String: Int] = [:]
        var currentSection: String? = nil
        var indicesToRemove: [Int] = []

        var idx = 0
        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let header = parseSectionHeader(trimmed) {
                currentSection = header
                sectionEndIndices[header] = idx
                idx += 1
                continue
            }
            if let sec = currentSection {
                if !trimmed.isEmpty {
                    sectionEndIndices[sec] = idx
                }
                guard !trimmed.hasPrefix("#"),
                      let eq = line.firstIndex(of: "=")
                else {
                    idx += 1
                    continue
                }
                let rawKey = line[..<eq].trimmingCharacters(in: .whitespaces)
                let valuePart = String(line[line.index(after: eq)...])
                let continuationIndices = multilineArrayContinuationIndices(
                    startingAfter: idx, initialValuePart: valuePart, in: lines
                )
                let lookupKey = sec == "keybindings" ? Keybindings.canonicalCommand(rawKey) : rawKey

                if sec == "keybindings",
                   Keybindings.knownCommands.contains(rawKey),
                   bySection[sec]?.contains(where: { $0.key == lookupKey }) != true
                {
                    indicesToRemove.append(idx)
                    indicesToRemove.append(contentsOf: continuationIndices)
                    idx = (continuationIndices.last ?? idx) + 1
                    continue
                }
                guard let pair = bySection[sec]?.first(where: { $0.key == lookupKey }) else {
                    if let lastCont = continuationIndices.last {
                        sectionEndIndices[sec] = lastCont
                        idx = lastCont + 1
                    } else {
                        idx += 1
                    }
                    continue
                }
                if writtenKeys[sec]?.contains(lookupKey) == true {
                    indicesToRemove.append(idx)
                    indicesToRemove.append(contentsOf: continuationIndices)
                    idx = (continuationIndices.last ?? idx) + 1
                    continue
                }
                let leadingIndent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                let trailingComment = extractInlineComment(from: valuePart)
                let emittedKey = sec == "keybindings" ? lookupKey : rawKey
                lines[idx] = "\(leadingIndent)\(emittedKey) = \(pair.value)\(trailingComment)"
                writtenKeys[sec, default: []].insert(lookupKey)
                indicesToRemove.append(contentsOf: continuationIndices)
                idx = (continuationIndices.last ?? idx) + 1
                continue
            }
            idx += 1
        }

        // Remove any known `[keybindings]` lines that were explicitly reset to default.
        if !indicesToRemove.isEmpty {
            let removeSet = Set(indicesToRemove)
            lines = lines.enumerated().compactMap { removeSet.contains($0.offset) ? nil : $0.element }
            sectionEndIndices.removeAll()
            currentSection = nil
            for idx in lines.indices {
                let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                if let header = parseSectionHeader(trimmed) {
                    currentSection = header
                    sectionEndIndices[header] = idx
                } else if let sec = currentSection, !trimmed.isEmpty {
                    sectionEndIndices[sec] = idx
                }
            }
        }

        // Insert any missing keys into their existing sections (walking from bottom
        // to top so earlier insertion indices stay valid).
        var insertions: [(afterIndex: Int, lines: [String])] = []
        var missingSections: [(section: String, pairs: [(key: String, value: String)])] = []

        for section in sectionOrder {
            let remaining = (bySection[section] ?? []).filter {
                !(writtenKeys[section]?.contains($0.key) ?? false)
            }
            guard !remaining.isEmpty else { continue }
            if let endIdx = sectionEndIndices[section] {
                insertions.append((endIdx, remaining.map { "\($0.key) = \($0.value)" }))
            } else {
                missingSections.append((section, remaining))
            }
        }

        for insertion in insertions.sorted(by: { $0.afterIndex > $1.afterIndex }) {
            lines.insert(contentsOf: insertion.lines, at: insertion.afterIndex + 1)
        }

        for missing in missingSections {
            if let last = lines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.append("")
            }
            lines.append("[\(missing.section)]")
            for pair in missing.pairs {
                lines.append("\(pair.key) = \(pair.value)")
            }
        }

        // Rewrite dynamic `[sandbox.workspaces]` and `[launchers.<id>]` sections
        // cleanly when customized or already present in the file.
        let hadWorkspacesSection = lines.contains {
            parseSectionHeader($0.trimmingCharacters(in: .whitespaces)) == "sandbox.workspaces"
        }
        let hadLaunchersSection = lines.contains { line in
            guard let hdr = parseSectionHeader(line.trimmingCharacters(in: .whitespaces)) else {
                return false
            }
            return hdr == "launchers" || hdr.hasPrefix("launchers.")
        }
        if hadWorkspacesSection || !config.sandbox.workspaces.isEmpty {
            lines = removingSections(matching: { $0 == "sandbox.workspaces" }, from: lines)
            if !config.sandbox.workspaces.isEmpty {
                if let last = lines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty {
                    lines.append("")
                }
                lines.append("[sandbox.workspaces]")
                for (path, enabled) in config.sandbox.workspaces.sorted(by: { $0.key < $1.key }) {
                    lines.append("\(formatTOMLString(path)) = \(enabled ? "true" : "false")")
                }
            }
        }
        if hadLaunchersSection || config.launchers != PaneLauncher.builtInDefaults {
            lines = removingSections(
                matching: { $0 == "launchers" || $0.hasPrefix("launchers.") },
                from: lines
            )
            for launcher in config.launchers {
                if let last = lines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty {
                    lines.append("")
                }
                lines.append("[launchers.\(formatTOMLKeySegment(launcher.id))]")
                lines.append("name = \(formatTOMLString(launcher.name))")
                lines.append("command = \(formatTOMLString(launcher.command))")
                lines.append("args = \(formatTOMLStringArray(launcher.args))")
                lines.append("icon = \(formatTOMLString(launcherIconString(launcher.icon)))")
                lines.append("sandboxed = \(launcher.sandboxed ? "true" : "false")")
                lines.append("env = \(formatTOMLInlineTable(launcher.env))")
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    /// Persists `config` into `url` (preserving comments and unrelated keys, or
    /// starting from `defaultTemplate` when the file does not yet exist).
    /// Returns the exact TOML text written to disk.
    @discardableResult
    public static func save(_ config: AimConfig, to url: URL) throws -> String {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let base: String
        if FileManager.default.fileExists(atPath: url.path),
           let existing = try? String(contentsOf: url, encoding: .utf8)
        {
            base = existing
        } else {
            base = defaultTemplate
        }
        let updated = updatingTOML(base, with: config)
        try updated.write(to: url, atomically: true, encoding: .utf8)
        return updated
    }

    private static func parseSectionHeader(_ trimmed: String) -> String? {
        guard trimmed.hasPrefix("["), !trimmed.hasPrefix("[[") else { return nil }
        guard let close = trimmed.firstIndex(of: "]") else { return nil }
        let after = trimmed[trimmed.index(after: close)...].trimmingCharacters(in: .whitespaces)
        guard after.isEmpty || after.hasPrefix("#") else { return nil }
        let name = trimmed[trimmed.index(after: trimmed.startIndex)..<close]
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    private static func extractInlineComment(from valuePart: String) -> String {
        var inDoubleQuotes = false
        var inSingleQuotes = false
        var escaped = false
        var index = valuePart.startIndex
        while index < valuePart.endIndex {
            let ch = valuePart[index]
            if escaped {
                escaped = false
            } else if inDoubleQuotes {
                if ch == "\\" { escaped = true }
                else if ch == "\"" { inDoubleQuotes = false }
            } else if inSingleQuotes {
                if ch == "'" { inSingleQuotes = false }
            } else {
                if ch == "\"" {
                    inDoubleQuotes = true
                } else if ch == "'" {
                    inSingleQuotes = true
                } else if ch == "#" {
                    // Preserve spacing right before `#`.
                    var start = index
                    while start > valuePart.startIndex {
                        let prev = valuePart.index(before: start)
                        if valuePart[prev] == " " || valuePart[prev] == "\t" {
                            start = prev
                        } else {
                            break
                        }
                    }
                    let comment = String(valuePart[start...])
                    return comment.hasPrefix(" ") || comment.hasPrefix("\t") ? comment : " " + comment
                }
            }
            index = valuePart.index(after: index)
        }
        return ""
    }

    /// Computes the net `[` minus `]` bracket delta in a single TOML line fragment,
    /// ignoring brackets inside basic/literal strings and `#` comments.
    private static func bracketBalanceDelta(in text: String) -> Int {
        var inDoubleQuotes = false
        var inSingleQuotes = false
        var escaped = false
        var delta = 0
        for ch in text {
            if escaped {
                escaped = false
                continue
            }
            if inDoubleQuotes {
                if ch == "\\" { escaped = true }
                else if ch == "\"" { inDoubleQuotes = false }
                continue
            }
            if inSingleQuotes {
                if ch == "'" { inSingleQuotes = false }
                continue
            }
            if ch == "\"" {
                inDoubleQuotes = true
            } else if ch == "'" {
                inSingleQuotes = true
            } else if ch == "#" {
                break
            } else if ch == "[" {
                delta += 1
            } else if ch == "]" {
                delta -= 1
            }
        }
        return delta
    }

    /// When a key assignment's initial value has unclosed `[` brackets, returns the
    /// indices of all continuation lines through the line that closes the array.
    private static func multilineArrayContinuationIndices(
        startingAfter startIdx: Int,
        initialValuePart: String,
        in lines: [String]
    ) -> [Int] {
        var balance = bracketBalanceDelta(in: initialValuePart)
        guard balance > 0 else { return [] }
        var result: [Int] = []
        var nextIdx = startIdx + 1
        while nextIdx < lines.count && balance > 0 {
            result.append(nextIdx)
            balance += bracketBalanceDelta(in: lines[nextIdx])
            nextIdx += 1
        }
        return result
    }

    private static func formatTOMLString(_ raw: String) -> String {
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    private static func formatTOMLDouble(_ value: Double, places: Int) -> String {
        String(format: "%.\(places)f", value)
    }

    private static func formatTOMLOpacity(_ value: Double) -> String {
        let clamped = value.isFinite ? min(1.0, max(0.0, value)) : 1.0
        if clamped >= 0.999 { return "1.0" }
        if clamped <= 0.001 { return "0.0" }
        return String(format: "%.2f", clamped)
    }

    /// Well-commented default `config.toml` template documenting every option.
    public static let defaultTemplate = """
    # Aim configuration (~/.config/aim/config.toml)
    # Agent Interface Multiplexer — aim.nd7.dev
    #
    # Changes reload automatically on save (or press Shift-Cmd-R).
    # Override path with --config <path>, $AIM_CONFIG, or $XDG_CONFIG_HOME/aim/config.toml.

    [font]
    family = "SF Mono"
    size = 13.0
    line_height = 1.15
    ligatures = true

    [colors]
    # Built-in presets include "aim-dark", "aim-light", "nightowl", and all 41 Rex themes
    # (e.g. "ink-meridian", "cobalt-foundry", "whitby-bay", "alpine-milk").
    preset = "aim-dark"
    # Optional hex overrides (#RRGGBB):
    # background = "#0D0E10"
    # foreground = "#F2F2EE"
    # cursor = "#24A148"
    # selection_background = "#26365A"
    # Optional 16-color ANSI palette:
    # palette = [
    #   "#181A1F", "#E06C75", "#24A148", "#E5C07B",
    #   "#61AFEF", "#C678DD", "#56B6C2", "#D8D8D2",
    #   "#5C6370", "#F08A92", "#42BE65", "#F2D399",
    #   "#83A8F2", "#D69AE8", "#78CED8", "#F2F2EE",
    # ]

    [window]
    width = 1100
    height = 700
    padding = 8
    sidebar_visible = true
    sidebar_width = 240
    quit_on_last_window_close = true
    # Terminal background opacity (0.0 = fully transparent .. 1.0 = opaque; try 0.70 for frosted glass):
    opacity = 1.0
    # Blur the desktop behind translucent terminal panes (frosted glass effect):
    background_blur = true
    # Behind-window Gaussian blur radius (0..100; 20 matches Rex/Ghostty):
    blur_radius = 20
    # UI motion style ("snappy" | "subtle" | "none"):
    animation_style = "snappy"

    [terminal]
    # shell = "/bin/zsh"
    scrollback_lines = 10000
    cursor_style = "block"   # "block" | "bar" | "underline"
    cursor_blink = false
    # Smooth GPU cursor movement ("off" | "glide" | "smear" | "comet"):
    cursor_animation = "glide"
    # Settle duration in milliseconds (20..300):
    cursor_animation_duration_ms = 100
    # Directional stretch factor for "smear" and "comet" (0.0..1.0):
    cursor_trail_length = 0.55
    # Smoothly animate 1-cell typing in addition to word jumps & Option+Backspace deletes:
    cursor_animate_typing = true
    copy_on_select = false
    option_as_alt = "left"   # "left" (default) | "right" | "both" | "none"
    # Translate macOS line/word editing shortcuts (Cmd+Arrows/Delete, Opt+Arrows/Delete):
    macos_editing_shortcuts = true

    [stats]
    # Compact htop-style system stats footer in the sidebar rail.
    # Toggle each metric individually; setting all to false hides the footer.
    cpu = true
    ram = true
    heat = true
    disk = true
    # Polling interval in seconds (0.5..30.0):
    interval_seconds = 2.0

    [session]
    # Chrome-style automatic session persistence across aimd restarts, upgrades, and reboots:
    restore = true
    # Restore terminal scrollback history silently into reopened panes:
    restore_scrollback = true
    # Automatically resume coding agents (Claude, Codex, Gemini, OpenCode, Antigravity):
    restore_agents = true
    # Background dirty-scrollback checkpoint interval in seconds (5..600):
    checkpoint_interval_seconds = 30

    [notifications]
    # Native macOS notifications for agent status (Claude/Codex/etc.) and OSC 9/777:
    enabled = true
    sound = true
    # System sound name ("Tink", "Pop", "Purr", "Submarine", "Glass", "default", "none") or audio file path:
    sound_name = "Tink"
    # Playback volume (0.0..1.0):
    sound_volume = 0.35
    # Optional per-event sound overrides (empty string inherits sound_name):
    sound_blocked = ""
    sound_done = ""
    dock_badge = true
    on_blocked = true
    on_done = true
    on_osc = true
    when_focused = false

    [menu_bar]
    # Lightweight persistent macOS menu bar icon showing live aimd sessions even when Aim is quit:
    enabled = true

    [sandbox]
    # Interactive shells and agents run unsandboxed by default; enable globally,
    # per-agent, per-workspace, or launch sandboxed agents from the sidebar '+' menu:
    enabled = false
    sandbox_shells = false
    sandbox_agents = false
    badge_mode = "sandboxed_only"   # "always" | "sandboxed_only" | "never"
    prompt_on_unsandboxed_agent = true
    unsandboxed_handoff = "ask"     # "ask" | "close" | "keep"

    [sandbox.agents]
    antigravity = false
    claude = false
    codex = false
    opencode = false
    gemini = false

    [sandbox.policy]
    allow_write_paths = []
    deny_write_paths = []
    allow_network = true
    allow_ssh_agent = true
    allow_keychain = true

    # Custom agent launchers for the '+' New Window / New Session menu (optional):
    # [launchers.claudep]
    # name = "Claude Personal"
    # command = "claude"
    # args = []
    # icon = "claude"
    # sandboxed = true
    # env = { CLAUDE_CONFIG_DIR = "~/.claude-p" }

    [keybindings]
    # Override any Aim shortcut below (set to "none" to unbind a shortcut):
    # Modifiers: cmd, shift, ctrl, opt (alt)  ·  Keys: a-z, 0-9, return, tab, space,
    # escape, left/right/up/down, backspace, delete, home, end, pageup, pagedown, f1-f12, +, -, [, ], etc.
    # new_window = "cmd+t"
    # new_session = "cmd+shift+n"
    # rename_session = "cmd+shift+e"
    # next_window = "ctrl+tab"
    # previous_window = "ctrl+shift+tab"
    # duplicate_window = "cmd+shift+t"
    # close_window = "cmd+shift+w"
    # split_right = "cmd+d"
    # split_down = "cmd+shift+d"
    # close_pane = "cmd+w"
    # zoom_pane = "cmd+shift+return"
    # equalize_splits = "cmd+shift+="
    # focus_left = "opt+cmd+left"
    # focus_right = "opt+cmd+right"
    # focus_up = "opt+cmd+up"
    # focus_down = "opt+cmd+down"
    # toggle_sidebar = "ctrl+cmd+s"
    # switcher = "cmd+p"
    # quick_actions = "cmd+shift+p"
    # toggle_activity_inbox = "cmd+."
    # jump_next_attention = "opt+cmd+."
    # navigate_back = "opt+cmd+["
    # navigate_forward = "opt+cmd+]"
    # sidebar_filter = "opt+cmd+f"
    # copy = "cmd+c"
    # paste = "cmd+v"
    # select_all = "cmd+a"
    # clear_terminal = "cmd+k"
    # find = "cmd+f"
    # find_next = "cmd+g"
    # find_previous = "cmd+shift+g"
    # insert_path = "ctrl+cmd+i"
    # focus_next_pane = "cmd+]"
    # focus_previous_pane = "cmd+["
    # select_window_1 = "cmd+1" ... select_window_9 = "cmd+9"
    # font_increase = "cmd++"
    # font_decrease = "cmd+-"
    # font_reset = "cmd+0"
    # open_config = "cmd+,"
    # open_config_file = "cmd+shift+,"
    # reload_config = "cmd+shift+r"
    # toggle_fullscreen = "ctrl+cmd+f"
    # minimize = "cmd+m"
    # zoom_window = ""
    # hide_app = "cmd+h"
    # hide_others = "opt+cmd+h"
    # quit = "cmd+q"
    """

    // MARK: - Section decoders

    private static func applyFont(
        _ table: [String: TomlValue], to font: inout Font, warnings: inout [String]
    ) {
        for (key, value) in table.sorted(by: { $0.key < $1.key }) {
            switch key {
            case "family":
                if let s = value.stringValue, !s.isEmpty {
                    font.family = s
                } else {
                    warnings.append("aim config: font.family must be a non-empty string")
                }
            case "size":
                if let d = value.doubleValue, d >= 6, d <= 72 {
                    font.size = d
                } else {
                    warnings.append("aim config: font.size must be a number between 6 and 72")
                }
            case "line_height":
                if let d = value.doubleValue, d >= 0.8, d <= 3.0 {
                    font.lineHeight = d
                } else {
                    warnings.append("aim config: font.line_height must be a number between 0.8 and 3.0")
                }
            case "ligatures":
                if let b = value.boolValue {
                    font.ligatures = b
                } else {
                    warnings.append("aim config: font.ligatures must be a boolean")
                }
            default:
                warnings.append("aim config: unknown key 'font.\(key)' ignored")
            }
        }
    }

    private static func applyColors(
        _ table: [String: TomlValue], to colors: inout Colors, warnings: inout [String]
    ) {
        for (key, value) in table.sorted(by: { $0.key < $1.key }) {
            switch key {
            case "preset":
                if let s = value.stringValue, !s.isEmpty {
                    colors.preset = s
                } else {
                    warnings.append("aim config: colors.preset must be a non-empty string")
                }
            case "background":
                colors.background = decodeHex(value, name: "colors.background", warnings: &warnings)
            case "foreground":
                colors.foreground = decodeHex(value, name: "colors.foreground", warnings: &warnings)
            case "cursor":
                colors.cursor = decodeHex(value, name: "colors.cursor", warnings: &warnings)
            case "selection_background":
                colors.selectionBackground = decodeHex(
                    value, name: "colors.selection_background", warnings: &warnings
                )
            case "palette":
                guard let arr = value.arrayValue else {
                    warnings.append("aim config: colors.palette must be an array of #RRGGBB strings")
                    continue
                }
                let hexes = arr.compactMap(\.stringValue)
                if hexes.count == 16, hexes.allSatisfy(Self.isValidHexColor) {
                    colors.palette = hexes
                } else {
                    warnings.append("aim config: colors.palette must contain 16 valid #RRGGBB hex strings")
                }
            default:
                warnings.append("aim config: unknown key 'colors.\(key)' ignored")
            }
        }
    }

    private static func decodeHex(
        _ value: TomlValue, name: String, warnings: inout [String]
    ) -> String? {
        if let s = value.stringValue, isValidHexColor(s) {
            return s
        }
        warnings.append("aim config: \(name) must be a #RRGGBB hex string")
        return nil
    }

    private static func applyWindow(
        _ table: [String: TomlValue], to window: inout Window, warnings: inout [String]
    ) {
        for (key, value) in table.sorted(by: { $0.key < $1.key }) {
            switch key {
            case "width":
                if let d = value.doubleValue, d >= 400 {
                    window.width = d
                } else {
                    warnings.append("aim config: window.width must be >= 400")
                }
            case "height":
                if let d = value.doubleValue, d >= 300 {
                    window.height = d
                } else {
                    warnings.append("aim config: window.height must be >= 300")
                }
            case "padding":
                if let d = value.doubleValue, d >= 0, d <= 32 {
                    window.padding = d
                } else {
                    warnings.append("aim config: window.padding must be between 0 and 32")
                }
            case "sidebar_visible":
                if let b = value.boolValue {
                    window.sidebarVisible = b
                } else {
                    warnings.append("aim config: window.sidebar_visible must be a boolean")
                }
            case "sidebar_width":
                if let d = value.doubleValue, d >= 160, d <= 480 {
                    window.sidebarWidth = d
                } else {
                    warnings.append("aim config: window.sidebar_width must be between 160 and 480")
                }
            case "quit_on_last_window_close":
                if let b = value.boolValue {
                    window.quitOnLastWindowClose = b
                } else {
                    warnings.append("aim config: window.quit_on_last_window_close must be a boolean")
                }
            case "opacity":
                if let d = value.doubleValue, d.isFinite, d >= 0.0, d <= 1.0 {
                    window.opacity = d
                } else {
                    warnings.append("aim config: window.opacity must be between 0.0 and 1.0")
                }
            case "background_blur":
                if let b = value.boolValue {
                    window.backgroundBlur = b
                } else if let n = value.intValue, n >= 0, n <= 100 {
                    window.backgroundBlur = n > 0
                    if n > 0 {
                        window.blurRadius = n
                    }
                } else {
                    warnings.append("aim config: window.background_blur must be a boolean or integer 0..100")
                }
            case "blur_radius":
                if let n = value.intValue, n >= 0, n <= 100 {
                    window.blurRadius = n
                } else if let d = value.doubleValue, d.isFinite, d >= 0, d <= 100 {
                    window.blurRadius = Int(d.rounded())
                } else {
                    warnings.append("aim config: window.blur_radius must be between 0 and 100")
                }
            case "animation_style":
                if let s = value.stringValue?.lowercased(),
                   let parsed = AimAnimationStyle(rawValue: s) {
                    window.animationStyle = parsed
                } else {
                    warnings.append(
                        "aim config: window.animation_style must be 'snappy', 'subtle', or 'none'"
                    )
                }
            default:
                warnings.append("aim config: unknown key 'window.\(key)' ignored")
            }
        }
    }

    private static func applyTerminal(
        _ table: [String: TomlValue], to terminal: inout Terminal, warnings: inout [String]
    ) {
        for (key, value) in table.sorted(by: { $0.key < $1.key }) {
            switch key {
            case "shell":
                if let s = value.stringValue, !s.isEmpty {
                    terminal.shell = s
                } else {
                    warnings.append("aim config: terminal.shell must be a non-empty string")
                }
            case "scrollback_lines":
                if let n = value.intValue, n >= 0 {
                    terminal.scrollbackLines = n
                } else {
                    warnings.append("aim config: terminal.scrollback_lines must be a non-negative integer")
                }
            case "cursor_style":
                if let s = value.stringValue, let style = AimCursorStyle(rawValue: s.lowercased()) {
                    terminal.cursorStyle = style
                } else {
                    warnings.append("aim config: terminal.cursor_style must be block, bar, or underline")
                }
            case "cursor_blink":
                if let b = value.boolValue {
                    terminal.cursorBlink = b
                } else {
                    warnings.append("aim config: terminal.cursor_blink must be a boolean")
                }
            case "cursor_animation":
                if let s = value.stringValue, let anim = AimCursorAnimation.parse(s) {
                    terminal.cursorAnimation = anim
                } else {
                    warnings.append(
                        "aim config: terminal.cursor_animation must be 'off', 'glide', 'smear', or 'comet'"
                    )
                }
            case "cursor_animation_duration_ms":
                if let n = value.intValue,
                   n >= Terminal.minCursorAnimationDurationMs,
                   n <= Terminal.maxCursorAnimationDurationMs
                {
                    terminal.cursorAnimationDurationMs = n
                } else if let d = value.doubleValue,
                          d.isFinite,
                          d >= Double(Terminal.minCursorAnimationDurationMs),
                          d <= Double(Terminal.maxCursorAnimationDurationMs)
                {
                    terminal.cursorAnimationDurationMs = Int(d.rounded())
                } else {
                    warnings.append(
                        "aim config: terminal.cursor_animation_duration_ms must be between \(Terminal.minCursorAnimationDurationMs) and \(Terminal.maxCursorAnimationDurationMs)"
                    )
                }
            case "cursor_trail_length":
                if let d = value.doubleValue, d.isFinite, d >= 0.0, d <= 1.0 {
                    terminal.cursorTrailLength = d
                } else {
                    warnings.append("aim config: terminal.cursor_trail_length must be between 0.0 and 1.0")
                }
            case "cursor_animate_typing":
                if let b = value.boolValue {
                    terminal.cursorAnimateTyping = b
                } else {
                    warnings.append("aim config: terminal.cursor_animate_typing must be a boolean")
                }
            case "copy_on_select":
                if let b = value.boolValue {
                    terminal.copyOnSelect = b
                } else {
                    warnings.append("aim config: terminal.copy_on_select must be a boolean")
                }
            case "option_as_alt":
                if let s = value.stringValue, let mode = AimOptionAsAlt(rawValue: s.lowercased()) {
                    terminal.optionAsAlt = mode
                } else {
                    warnings.append("aim config: terminal.option_as_alt must be none, left, right, or both")
                }
            case "macos_editing_shortcuts":
                if let b = value.boolValue {
                    terminal.macosEditingShortcuts = b
                } else {
                    warnings.append("aim config: terminal.macos_editing_shortcuts must be a boolean")
                }
            default:
                warnings.append("aim config: unknown key 'terminal.\(key)' ignored")
            }
        }
    }

    private static func applyStats(
        _ table: [String: TomlValue], to stats: inout Stats, warnings: inout [String]
    ) {
        for (key, value) in table.sorted(by: { $0.key < $1.key }) {
            switch key {
            case "cpu":
                if let b = value.boolValue {
                    stats.cpu = b
                } else {
                    warnings.append("aim config: stats.cpu must be a boolean")
                }
            case "ram":
                if let b = value.boolValue {
                    stats.ram = b
                } else {
                    warnings.append("aim config: stats.ram must be a boolean")
                }
            case "heat":
                if let b = value.boolValue {
                    stats.heat = b
                } else {
                    warnings.append("aim config: stats.heat must be a boolean")
                }
            case "disk":
                if let b = value.boolValue {
                    stats.disk = b
                } else {
                    warnings.append("aim config: stats.disk must be a boolean")
                }
            case "interval_seconds":
                if let d = value.doubleValue, d.isFinite,
                   d >= Stats.minIntervalSeconds, d <= Stats.maxIntervalSeconds
                {
                    stats.intervalSeconds = d
                } else {
                    warnings.append(
                        "aim config: stats.interval_seconds must be a number between \(Stats.minIntervalSeconds) and \(Stats.maxIntervalSeconds)"
                    )
                }
            default:
                warnings.append("aim config: unknown key 'stats.\(key)' ignored")
            }
        }
    }

    private static func applySession(
        _ table: [String: TomlValue], to session: inout Session, warnings: inout [String]
    ) {
        for (key, value) in table.sorted(by: { $0.key < $1.key }) {
            switch key {
            case "restore":
                if let b = value.boolValue {
                    session.restore = b
                } else {
                    warnings.append("aim config: session.restore must be a boolean")
                }
            case "restore_scrollback":
                if let b = value.boolValue {
                    session.restoreScrollback = b
                } else {
                    warnings.append("aim config: session.restore_scrollback must be a boolean")
                }
            case "restore_agents":
                if let b = value.boolValue {
                    session.restoreAgents = b
                } else {
                    warnings.append("aim config: session.restore_agents must be a boolean")
                }
            case "checkpoint_interval_seconds":
                if let i = value.intValue,
                   i >= Session.minCheckpointIntervalSeconds,
                   i <= Session.maxCheckpointIntervalSeconds
                {
                    session.checkpointIntervalSeconds = i
                } else {
                    warnings.append(
                        "aim config: session.checkpoint_interval_seconds must be an integer between \(Session.minCheckpointIntervalSeconds) and \(Session.maxCheckpointIntervalSeconds)"
                    )
                }
            default:
                warnings.append("aim config: unknown key 'session.\(key)' ignored")
            }
        }
    }

    private static func applyNotifications(
        _ table: [String: TomlValue],
        to notifications: inout Notifications,
        warnings: inout [String]
    ) {
        for (key, value) in table.sorted(by: { $0.key < $1.key }) {
            switch key {
            case "enabled", "sound", "dock_badge", "on_blocked", "on_done", "on_osc", "when_focused":
                guard let b = value.boolValue else {
                    warnings.append("aim config: notifications.\(key) must be a boolean")
                    continue
                }
                switch key {
                case "enabled": notifications.enabled = b
                case "sound": notifications.sound = b
                case "dock_badge": notifications.dockBadge = b
                case "on_blocked": notifications.onBlocked = b
                case "on_done": notifications.onDone = b
                case "on_osc": notifications.onOsc = b
                case "when_focused": notifications.whenFocused = b
                default: break
                }
            case "sound_name":
                if let s = value.stringValue {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    notifications.soundName = trimmed.isEmpty ? Notifications.defaultSoundName : trimmed
                } else {
                    warnings.append("aim config: notifications.sound_name must be a string")
                }
            case "sound_volume":
                if let d = value.doubleValue, d.isFinite, d >= 0.0, d <= 1.0 {
                    notifications.soundVolume = d
                } else {
                    warnings.append("aim config: notifications.sound_volume must be a number between 0.0 and 1.0")
                }
            case "sound_blocked":
                if let s = value.stringValue {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    notifications.soundBlocked = trimmed.isEmpty ? nil : trimmed
                } else {
                    warnings.append("aim config: notifications.sound_blocked must be a string")
                }
            case "sound_done":
                if let s = value.stringValue {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    notifications.soundDone = trimmed.isEmpty ? nil : trimmed
                } else {
                    warnings.append("aim config: notifications.sound_done must be a string")
                }
            default:
                warnings.append("aim config: unknown key 'notifications.\(key)' ignored")
            }
        }
    }

    private static func applyMenuBar(
        _ table: [String: TomlValue],
        to menuBar: inout MenuBar,
        warnings: inout [String]
    ) {
        for (key, value) in table.sorted(by: { $0.key < $1.key }) {
            switch key {
            case "enabled":
                if let b = value.boolValue {
                    menuBar.enabled = b
                } else {
                    warnings.append("aim config: menu_bar.enabled must be a boolean")
                }
            default:
                warnings.append("aim config: unknown key 'menu_bar.\(key)' ignored")
            }
        }
    }

    private static func applySandbox(
        _ table: [String: TomlValue],
        to sandbox: inout Sandbox,
        warnings: inout [String]
    ) {
        for (key, value) in table.sorted(by: { $0.key < $1.key }) {
            switch key {
            case "enabled":
                if let b = value.boolValue { sandbox.enabled = b }
                else { warnings.append("aim config: sandbox.enabled must be a boolean") }
            case "sandbox_shells":
                if let b = value.boolValue { sandbox.sandboxShells = b }
                else { warnings.append("aim config: sandbox.sandbox_shells must be a boolean") }
            case "sandbox_agents":
                if let b = value.boolValue { sandbox.sandboxAgents = b }
                else { warnings.append("aim config: sandbox.sandbox_agents must be a boolean") }
            case "badge_mode":
                if let s = value.stringValue, let parsed = Sandbox.BadgeMode(rawValue: s.lowercased()) {
                    sandbox.badgeMode = parsed
                } else {
                    warnings.append("aim config: sandbox.badge_mode must be 'always', 'sandboxed_only', or 'never'")
                }
            case "prompt_on_unsandboxed_agent":
                if let b = value.boolValue { sandbox.promptOnUnsandboxedAgent = b }
                else { warnings.append("aim config: sandbox.prompt_on_unsandboxed_agent must be a boolean") }
            case "unsandboxed_handoff":
                if let s = value.stringValue, let parsed = Sandbox.UnsandboxedHandoff(rawValue: s.lowercased()) {
                    sandbox.unsandboxedHandoff = parsed
                } else {
                    warnings.append("aim config: sandbox.unsandboxed_handoff must be 'ask', 'close', or 'keep'")
                }
            case "agents":
                guard let sub = value.tableValue else {
                    warnings.append("aim config: expected table for '[sandbox.agents]'")
                    continue
                }
                for (agentKey, agentVal) in sub.sorted(by: { $0.key < $1.key }) {
                    if let b = agentVal.boolValue {
                        let canonical = agentKey.lowercased() == "agy" ? "antigravity" : agentKey.lowercased()
                        sandbox.agents[canonical] = b
                    } else {
                        warnings.append("aim config: sandbox.agents.\(agentKey) must be a boolean")
                    }
                }
            case "policy":
                guard let sub = value.tableValue else {
                    warnings.append("aim config: expected table for '[sandbox.policy]'")
                    continue
                }
                for (pkey, pval) in sub.sorted(by: { $0.key < $1.key }) {
                    switch pkey {
                    case "allow_write_paths":
                        if let arr = pval.arrayValue {
                            sandbox.policy.allowWritePaths = arr.compactMap(\.stringValue)
                        } else {
                            warnings.append("aim config: sandbox.policy.allow_write_paths must be an array of strings")
                        }
                    case "deny_write_paths":
                        if let arr = pval.arrayValue {
                            sandbox.policy.denyWritePaths = arr.compactMap(\.stringValue)
                        } else {
                            warnings.append("aim config: sandbox.policy.deny_write_paths must be an array of strings")
                        }
                    case "allow_network":
                        if let b = pval.boolValue { sandbox.policy.allowNetwork = b }
                        else { warnings.append("aim config: sandbox.policy.allow_network must be a boolean") }
                    case "allow_ssh_agent":
                        if let b = pval.boolValue { sandbox.policy.allowSSHAgent = b }
                        else { warnings.append("aim config: sandbox.policy.allow_ssh_agent must be a boolean") }
                    case "allow_keychain":
                        if let b = pval.boolValue { sandbox.policy.allowKeychain = b }
                        else { warnings.append("aim config: sandbox.policy.allow_keychain must be a boolean") }
                    default:
                        warnings.append("aim config: unknown key 'sandbox.policy.\(pkey)' ignored")
                    }
                }
            case "workspaces":
                guard let sub = value.tableValue else {
                    warnings.append("aim config: expected table for '[sandbox.workspaces]'")
                    continue
                }
                for (wsPath, wsVal) in sub.sorted(by: { $0.key < $1.key }) {
                    if let b = wsVal.boolValue {
                        sandbox.workspaces[wsPath] = b
                    } else {
                        warnings.append("aim config: sandbox.workspaces.\(wsPath) must be a boolean")
                    }
                }
            default:
                warnings.append("aim config: unknown key 'sandbox.\(key)' ignored")
            }
        }
    }

    private static func applyLaunchers(
        _ table: [String: TomlValue],
        to launchers: inout [PaneLauncher],
        warnings: inout [String]
    ) {
        var parsed: [PaneLauncher] = []
        for (id, value) in table.sorted(by: { $0.key < $1.key }) {
            guard let entry = value.tableValue else {
                warnings.append("aim config: expected table for '[launchers.\(id)]'")
                continue
            }
            guard let command = entry["command"]?.stringValue, !command.isEmpty else {
                warnings.append("aim config: launchers.\(id).command must be a non-empty string")
                continue
            }
            let name = entry["name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? id
            let args = entry["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let icon = parseLauncherIcon(entry["icon"]?.stringValue, fallbackCommand: command)
            let sandboxed = entry["sandboxed"]?.boolValue ?? true
            var env: [String: String] = [:]
            if let envTable = entry["env"]?.tableValue {
                for (ek, ev) in envTable {
                    if let s = ev.stringValue {
                        env[ek] = s
                    } else {
                        warnings.append("aim config: launchers.\(id).env.\(ek) must be a string")
                    }
                }
            }
            parsed.append(
                PaneLauncher(
                    id: id,
                    name: name,
                    command: command,
                    args: args,
                    icon: icon,
                    sandboxed: sandboxed,
                    env: env
                )
            )
        }
        if !parsed.isEmpty {
            launchers = parsed
        }
    }

    private static func parseLauncherIcon(_ raw: String?, fallbackCommand: String) -> ProgramKind {
        let token = (raw ?? URL(fileURLWithPath: fallbackCommand).lastPathComponent).lowercased()
        switch token {
        case "antigravity", "agy": return .antigravity
        case "claude", "claude-code": return .claude
        case "codex": return .codex
        case "opencode": return .opencode
        case "gemini": return .gemini
        case "bash": return .bash
        case "zsh": return .zsh
        case "fish": return .fish
        case "neovim", "nvim": return .neovim
        case "vim": return .vim
        case "git": return .git
        case "ssh": return .ssh
        case "docker": return .docker
        case "rust", "cargo", "rustc": return .rust
        case "python", "python3": return .python
        case "node", "nodejs": return .node
        case "go", "golang": return .go
        case "monitor": return .monitor
        case "pager": return .pager
        default: return .shell
        }
    }

    private static func launcherIconString(_ kind: ProgramKind) -> String {
        kind.rawValue
    }

    private static func formatTOMLStringArray(_ values: [String]) -> String {
        "[" + values.map(formatTOMLString).joined(separator: ", ") + "]"
    }

    private static func formatTOMLKeySegment(_ key: String) -> String {
        let bare = !key.isEmpty && key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        return bare ? key : formatTOMLString(key)
    }

    private static func formatTOMLInlineTable(_ dict: [String: String]) -> String {
        if dict.isEmpty { return "{}" }
        let body = dict.sorted(by: { $0.key < $1.key })
            .map { "\(formatTOMLKeySegment($0.key)) = \(formatTOMLString($0.value))" }
            .joined(separator: ", ")
        return "{ \(body) }"
    }

    private static func removingSections(
        matching predicate: (String) -> Bool,
        from lines: [String]
    ) -> [String] {
        var out: [String] = []
        var skipping = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let header = parseSectionHeader(trimmed) {
                skipping = predicate(header)
                if skipping {
                    if let last = out.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
                        out.removeLast()
                    }
                    continue
                }
            }
            if !skipping {
                out.append(line)
            }
        }
        return out
    }

    private static func applyKeybindings(
        _ table: [String: TomlValue], to keybindings: inout Keybindings, warnings: inout [String]
    ) {
        for (key, value) in table.sorted(by: { $0.key < $1.key }) {
            guard Keybindings.knownCommands.contains(key) else {
                warnings.append("aim config: unknown keybinding '\(key)' ignored")
                continue
            }
            if let shortcut = value.stringValue, !shortcut.isEmpty {
                keybindings[key] = shortcut
            } else {
                warnings.append("aim config: keybindings.\(key) must be a non-empty string")
            }
        }
    }
}
