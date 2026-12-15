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

        public init(family: String = "SF Mono", size: Double = 13.0, lineHeight: Double = 1.15) {
            self.family = family
            self.size = size
            self.lineHeight = lineHeight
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
        public var shell: String?
        public var scrollbackLines: Int
        public var cursorStyle: AimCursorStyle
        public var cursorBlink: Bool
        public var copyOnSelect: Bool
        public var optionAsAlt: AimOptionAsAlt
        public var macosEditingShortcuts: Bool

        public init(
            shell: String? = nil,
            scrollbackLines: Int = 10_000,
            cursorStyle: AimCursorStyle = .block,
            cursorBlink: Bool = false,
            copyOnSelect: Bool = false,
            optionAsAlt: AimOptionAsAlt = .left,
            macosEditingShortcuts: Bool = true
        ) {
            self.shell = shell
            self.scrollbackLines = scrollbackLines
            self.cursorStyle = cursorStyle
            self.cursorBlink = cursorBlink
            self.copyOnSelect = copyOnSelect
            self.optionAsAlt = optionAsAlt
            self.macosEditingShortcuts = macosEditingShortcuts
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

    public struct Keybindings: Equatable, Sendable {
        public static let knownCommands: Set<String> = [
            "new_window",
            "split_right",
            "split_down",
            "close_pane",
            "zoom_pane",
            "toggle_sidebar",
            "switcher",
            "quick_actions",
            "font_increase",
            "font_decrease",
            "font_reset",
            "reload_config",
            "open_config",
        ]

        public var overrides: [String: String]

        public init(overrides: [String: String] = [:]) {
            self.overrides = overrides
        }

        public subscript(command: String) -> String? {
            get { overrides[command] }
            set { overrides[command] = newValue }
        }
    }

    public struct Notifications: Equatable, Sendable {
        public var enabled: Bool
        public var sound: Bool
        public var dockBadge: Bool
        public var onBlocked: Bool
        public var onDone: Bool
        public var onOsc: Bool
        public var whenFocused: Bool

        public init(
            enabled: Bool = true,
            sound: Bool = true,
            dockBadge: Bool = true,
            onBlocked: Bool = true,
            onDone: Bool = true,
            onOsc: Bool = true,
            whenFocused: Bool = false
        ) {
            self.enabled = enabled
            self.sound = sound
            self.dockBadge = dockBadge
            self.onBlocked = onBlocked
            self.onDone = onDone
            self.onOsc = onOsc
            self.whenFocused = whenFocused
        }
    }

    public struct MenuBar: Equatable, Sendable {
        public var enabled: Bool

        public init(enabled: Bool = true) {
            self.enabled = enabled
        }
    }

    public var font: Font
    public var colors: Colors
    public var window: Window
    public var terminal: Terminal
    public var stats: Stats
    public var notifications: Notifications
    public var menuBar: MenuBar
    public var keybindings: Keybindings

    public init(
        font: Font = Font(),
        colors: Colors = Colors(),
        window: Window = Window(),
        terminal: Terminal = Terminal(),
        stats: Stats = Stats(),
        notifications: Notifications = Notifications(),
        menuBar: MenuBar = MenuBar(),
        keybindings: Keybindings = Keybindings()
    ) {
        self.font = font
        self.colors = colors
        self.window = window
        self.terminal = terminal
        self.stats = stats
        self.notifications = notifications
        self.menuBar = menuBar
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
            "font", "colors", "window", "terminal", "stats", "notifications", "menu_bar", "keybindings",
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
            case "notifications":
                applyNotifications(table, to: &config.notifications, warnings: &warnings)
            case "menu_bar":
                applyMenuBar(table, to: &config.menuBar, warnings: &warnings)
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
            ("colors", "preset", formatTOMLString(config.colors.preset)),
            ("window", "padding", "\(Int(config.window.padding.rounded()))"),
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
            ("notifications", "enabled", config.notifications.enabled ? "true" : "false"),
            ("notifications", "sound", config.notifications.sound ? "true" : "false"),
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
        ]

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

        for idx in lines.indices {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let header = parseSectionHeader(trimmed) {
                currentSection = header
                sectionEndIndices[header] = idx
                continue
            }
            if let sec = currentSection {
                if !trimmed.isEmpty {
                    sectionEndIndices[sec] = idx
                }
                guard !trimmed.hasPrefix("#"),
                      let eq = line.firstIndex(of: "=")
                else { continue }
                let rawKey = line[..<eq].trimmingCharacters(in: .whitespaces)
                guard let pair = bySection[sec]?.first(where: { $0.key == rawKey }) else {
                    continue
                }
                let leadingIndent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                let valuePart = String(line[line.index(after: eq)...])
                let trailingComment = extractInlineComment(from: valuePart)
                lines[idx] = "\(leadingIndent)\(rawKey) = \(pair.value)\(trailingComment)"
                writtenKeys[sec, default: []].insert(rawKey)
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

    [notifications]
    # Native macOS notifications for agent status (Claude/Codex/etc.) and OSC 9/777:
    enabled = true
    sound = true
    dock_badge = true
    on_blocked = true
    on_done = true
    on_osc = true
    when_focused = false

    [menu_bar]
    # Lightweight persistent macOS menu bar icon showing live nd7d sessions even when Aim is quit:
    enabled = true

    [keybindings]
    # Optional shortcut overrides (e.g. "cmd+t", "cmd+shift+d", "ctrl+cmd+s"):
    # new_window = "cmd+t"
    # split_right = "cmd+d"
    # split_down = "cmd+shift+d"
    # close_pane = "cmd+w"
    # zoom_pane = "cmd+shift+return"
    # toggle_sidebar = "ctrl+cmd+s"
    # switcher = "cmd+k"
    # quick_actions = "cmd+shift+p"
    # font_increase = "cmd++"
    # font_decrease = "cmd+-"
    # font_reset = "cmd+0"
    # reload_config = "cmd+shift+r"
    # open_config = "cmd+,"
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

    private static func applyNotifications(
        _ table: [String: TomlValue],
        to notifications: inout Notifications,
        warnings: inout [String]
    ) {
        for (key, value) in table.sorted(by: { $0.key < $1.key }) {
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
