import Foundation
import Testing

import Nd7CoreModel
import Nd7Shell

@MainActor
struct AimConfigTests {
    private func temporaryDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("aim-config-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Path resolution

    @Test func resolvesConfigPathInPrecedenceOrder() {
        let home = "/Users/tester"

        // 1. Default ~/.config/aim/config.toml
        let def = AimConfig.resolvePath(arguments: ["Aim"], environment: [:], homeDirectory: home)
        #expect(def.path == "/Users/tester/.config/aim/config.toml")

        // 2. XDG_CONFIG_HOME overrides default
        let xdg = AimConfig.resolvePath(
            arguments: ["Aim"],
            environment: ["XDG_CONFIG_HOME": "/tmp/xdg"],
            homeDirectory: home
        )
        #expect(xdg.path == "/tmp/xdg/aim/config.toml")

        // Empty XDG_CONFIG_HOME falls back to default
        let emptyXdg = AimConfig.resolvePath(
            arguments: ["Aim"],
            environment: ["XDG_CONFIG_HOME": ""],
            homeDirectory: home
        )
        #expect(emptyXdg.path == "/Users/tester/.config/aim/config.toml")

        // 3. AIM_CONFIG overrides XDG_CONFIG_HOME
        let env = AimConfig.resolvePath(
            arguments: ["Aim"],
            environment: ["XDG_CONFIG_HOME": "/tmp/xdg", "AIM_CONFIG": "~/my-aim.toml"],
            homeDirectory: home
        )
        #expect(env.path == "/Users/tester/my-aim.toml")

        // 4. --config overrides AIM_CONFIG (both space and '=' forms)
        let cliSpace = AimConfig.resolvePath(
            arguments: ["Aim", "--config", "/etc/aim.toml"],
            environment: ["AIM_CONFIG": "/tmp/env.toml"],
            homeDirectory: home
        )
        #expect(cliSpace.path == "/etc/aim.toml")

        let cliEquals = AimConfig.resolvePath(
            arguments: ["Aim", "--config=~/override.toml"],
            environment: ["AIM_CONFIG": "/tmp/env.toml"],
            homeDirectory: home
        )
        #expect(cliEquals.path == "/Users/tester/override.toml")
    }

    // MARK: - TOML parser

    @Test func parsesSectionsCommentsStringsNumbersBoolsArraysAndInlineTables() throws {
        let toml = """
        # Leading comment
        [font]
        family = "JetBrains Mono" # inline comment
        size = 14.5
        weight = 400

        [colors]
        preset = 'aim-dark'
        palette = [
            "#000000", # black
            "#FFFFFF",
        ]
        meta = { author = "ND7", active = true, count = 2 }
        """

        let parsed = try TomlParser.parse(toml)
        let font = try #require(parsed["font"]?.tableValue)
        #expect(font["family"] == .string("JetBrains Mono"))
        #expect(font["size"] == .double(14.5))
        #expect(font["weight"] == .int(400))

        let colors = try #require(parsed["colors"]?.tableValue)
        #expect(colors["preset"] == .string("aim-dark"))
        #expect(colors["palette"] == .array([.string("#000000"), .string("#FFFFFF")]))
        let meta = try #require(colors["meta"]?.tableValue)
        #expect(meta["author"] == .string("ND7"))
        #expect(meta["active"] == .bool(true))
        #expect(meta["count"] == .int(2))
    }

    @Test func parsesTomlWithCRLFLineEndings() throws {
        let crlf = [
            "# Windows-edited config",
            "[font]",
            "family = \"JetBrains Mono\" # comment",
            "size = 15.5",
            "",
            "[sandbox.policy]",
            "allow_write_paths = [",
            "  \"/tmp/a\", # inline",
            "  \"/tmp/b\",",
            "]",
            "allow_network = true",
            "",
        ].joined(separator: "\r\n")

        let parsed = try TomlParser.parse(crlf)
        let font = try #require(parsed["font"]?.tableValue)
        #expect(font["family"] == .string("JetBrains Mono"))
        #expect(font["size"] == .double(15.5))

        let sandbox = try #require(parsed["sandbox"]?.tableValue)
        let policy = try #require(sandbox["policy"]?.tableValue)
        #expect(policy["allow_write_paths"] == .array([.string("/tmp/a"), .string("/tmp/b")]))
        #expect(policy["allow_network"] == .bool(true))

        let configResult = AimConfig.parse(crlf)
        #expect(configResult.succeeded)
        #expect(configResult.warnings.isEmpty)
        #expect(configResult.config.font.size == 15.5)
    }

    @Test func parsesFullAimConfigAndReportsUnknownKeysNonFatally() {
        let toml = """
        [font]
        family = "Menlo"
        size = 16
        line_height = 1.25
        mystery = true

        [colors]
        preset = "ink-meridian"
        background = "#0D0E10"
        foreground = "#F2F2EE"
        cursor = "#24A148"
        selection_background = "#26365A"
        palette = [
          "#000000", "#111111", "#222222", "#333333",
          "#444444", "#555555", "#666666", "#777777",
          "#888888", "#999999", "#AAAAAA", "#BBBBBB",
          "#CCCCCC", "#DDDDDD", "#EEEEEE", "#FFFFFF"
        ]

        [window]
        width = 1440
        height = 900
        padding = 4
        sidebar_visible = false
        sidebar_width = 280
        quit_on_last_window_close = false
        opacity = 0.85
        background_blur = false

        [terminal]
        shell = "/bin/zsh"
        scrollback_lines = 25000
        cursor_style = "bar"
        cursor_blink = true
        copy_on_select = true
        option_as_alt = "left"
        macos_editing_shortcuts = false

        [keybindings]
        new_window = "cmd+n"
        reload_config = "cmd+shift+r"
        bogus_cmd = "cmd+x"

        [unknown_section]
        foo = "bar"
        """

        let result = AimConfig.parse(toml)
        #expect(result.succeeded)
        #expect(result.config.font.family == "Menlo")
        #expect(result.config.font.size == 16)
        #expect(result.config.font.lineHeight == 1.25)
        #expect(result.config.colors.preset == "ink-meridian")
        #expect(result.config.colors.background == "#0D0E10")
        #expect(result.config.colors.cursor == "#24A148")
        #expect(result.config.colors.palette?.count == 16)
        #expect(result.config.window.width == 1440)
        #expect(result.config.window.padding == 4)
        #expect(!result.config.window.sidebarVisible)
        #expect(result.config.window.opacity == 0.85)
        #expect(!result.config.window.backgroundBlur)
        #expect(result.config.terminal.shell == "/bin/zsh")
        #expect(result.config.terminal.scrollbackLines == 25000)
        #expect(result.config.terminal.cursorStyle == .bar)
        #expect(result.config.terminal.cursorBlink)
        #expect(result.config.terminal.copyOnSelect)
        #expect(result.config.terminal.optionAsAlt == .left)
        #expect(!result.config.terminal.macosEditingShortcuts)
        #expect(result.config.keybindings["new_window"] == "cmd+n")
        #expect(result.config.keybindings["reload_config"] == "cmd+shift+r")
        #expect(result.warnings.count == 3)
    }

    @Test func malformedTomlKeepsFallbackAndWarns() {
        var previous = AimConfig()
        previous.font.size = 18

        let result = AimConfig.parse("[font\nsize = broken", fallback: previous)
        #expect(!result.succeeded)
        #expect(result.config.font.size == 18)
        #expect(!result.warnings.isEmpty)
    }

    @Test func validatesHexColorsAndMissingFileSilently() throws {
        #expect(AimConfig.isValidHexColor("#24A148"))
        #expect(!AimConfig.isValidHexColor("24A148"))
        #expect(!AimConfig.isValidHexColor("#24A14"))
        #expect(!AimConfig.isValidHexColor("#GGGGGG"))

        let missing = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aim-missing-\(UUID().uuidString).toml")
        let result = AimConfig.load(from: missing)
        #expect(result.succeeded)
        #expect(!result.fileExisted)
        #expect(result.warnings.isEmpty)
        #expect(result.config == AimConfig())
    }

    @Test func defaultTemplateRoundTripsCleanlyWithZeroWarnings() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("aim/config.toml")

        let created = try AimConfig.ensureTemplateExists(at: file)
        #expect(created)
        let createdAgain = try AimConfig.ensureTemplateExists(at: file)
        #expect(!createdAgain)

        let loaded = AimConfig.load(from: file)
        #expect(loaded.succeeded)
        #expect(loaded.fileExisted)
        #expect(loaded.warnings.isEmpty)
        #expect(loaded.config == AimConfig())
        #expect(loaded.config.window.backgroundBlur)
        #expect(loaded.config.window.blurRadius == 20)

        // Ghostty-style numeric background_blur shorthand and explicit blur_radius both work.
        let numericBlur = AimConfig.parse("[window]\nbackground_blur = 35\n")
        #expect(numericBlur.warnings.isEmpty)
        #expect(numericBlur.config.window.backgroundBlur)
        #expect(numericBlur.config.window.blurRadius == 35)

        let explicitBlur = AimConfig.parse("[window]\nblur_radius = 12\n")
        #expect(explicitBlur.warnings.isEmpty)
        #expect(explicitBlur.config.window.blurRadius == 12)

        // Boundary opacity values (0.0 and 1.0) are valid; out-of-range warns.
        let zero = AimConfig.parse("[window]\nopacity = 0.0\n")
        #expect(zero.warnings.isEmpty)
        #expect(zero.config.window.opacity == 0.0)

        let invalid = AimConfig.parse("[window]\nopacity = 1.5\nbackground_blur = \"yes\"\nblur_radius = 200\n")
        #expect(invalid.warnings.count == 3)
        #expect(invalid.config.window.opacity == 1.0)
        #expect(invalid.config.window.backgroundBlur)
        #expect(invalid.config.window.blurRadius == 20)
    }

    @Test func watcherTriggersOnAtomicSaveAndRename() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("config.toml")
        try "[font]\nsize = 13\n".write(to: configURL, atomically: true, encoding: .utf8)

        var reloadCount = 0
        let watcher = AimConfigWatcher(configURL: configURL, debounceInterval: 0.05) {
            reloadCount += 1
        }
        watcher.start()
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(30))

        // Atomic write via temp file + rename (as Vim/Neovim/Zed do).
        let tempURL = dir.appendingPathComponent("config.toml.tmp")
        try "[font]\nsize = 18\n".write(to: tempURL, atomically: false, encoding: .utf8)
        _ = try FileManager.default.replaceItemAt(configURL, withItemAt: tempURL)

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, reloadCount == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reloadCount >= 1)
    }

    @Test func watcherTriggersOnInPlaceEditsAndAfterAtomicReplacement() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("config.toml")
        try "[font]\nsize = 13\n".write(to: configURL, atomically: true, encoding: .utf8)

        var reloadCount = 0
        let watcher = AimConfigWatcher(configURL: configURL, debounceInterval: 0.04) {
            reloadCount += 1
        }
        watcher.start()
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(30))

        // In-place write without renaming (like `nano` or `echo >>`).
        let handle = try FileHandle(forWritingTo: configURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("line_height = 1.2\n".utf8))
        try handle.close()

        let deadline1 = Date().addingTimeInterval(5)
        while Date() < deadline1, reloadCount == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reloadCount >= 1)

        // Atomic rename replacement followed by another in-place edit on the new inode.
        let countAfterFirst = reloadCount
        let tempURL = dir.appendingPathComponent("config.toml.tmp")
        try "[font]\nsize = 16\n".write(to: tempURL, atomically: false, encoding: .utf8)
        _ = try FileManager.default.replaceItemAt(configURL, withItemAt: tempURL)

        let deadline2 = Date().addingTimeInterval(5)
        while Date() < deadline2, reloadCount == countAfterFirst {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reloadCount > countAfterFirst)

        let countAfterReplace = reloadCount
        let handle2 = try FileHandle(forWritingTo: configURL)
        try handle2.seekToEnd()
        try handle2.write(contentsOf: Data("# appended after replace\n".utf8))
        try handle2.close()

        let deadline3 = Date().addingTimeInterval(5)
        while Date() < deadline3, reloadCount == countAfterReplace {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reloadCount > countAfterReplace)
    }

    @Test func updatingTOMLPreservesCommentsInlineCommentsAndCustomOverrides() {
        let initial = """
        # My custom Aim config

        [font]
        family = "SF Mono"   # keep this comment
        size = 13.0

        [colors]
        preset = "aim-dark"
        background = "#112233"

        [window]
        padding = 8
        opacity = 1.0

        [terminal]
        shell = "/bin/zsh"
        cursor_style = "block"   # "block" | "bar" | "underline"

        [keybindings]
        new_window = "cmd+n"
        """

        var updatedConfig = AimConfig.parse(initial).config
        updatedConfig.font.family = "JetBrainsMono Nerd Font Mono"
        updatedConfig.font.size = 16.0
        updatedConfig.colors.preset = "cobalt-foundry"
        updatedConfig.window.padding = 4
        updatedConfig.window.opacity = 0.75
        updatedConfig.window.backgroundBlur = false
        updatedConfig.terminal.cursorStyle = .bar
        updatedConfig.terminal.cursorBlink = true
        updatedConfig.terminal.optionAsAlt = .both
        updatedConfig.terminal.macosEditingShortcuts = false

        let written = AimConfig.updatingTOML(initial, with: updatedConfig)
        #expect(written.contains("# My custom Aim config"))
        #expect(written.contains("# keep this comment"))
        #expect(written.contains("# \"block\" | \"bar\" | \"underline\""))
        #expect(written.contains("background = \"#112233\""))
        #expect(written.contains("shell = \"/bin/zsh\""))
        #expect(written.contains("new_window = \"cmd+n\""))

        let reparsed = AimConfig.parse(written)
        #expect(reparsed.succeeded)
        #expect(reparsed.warnings.isEmpty)
        #expect(reparsed.config.font.family == "JetBrainsMono Nerd Font Mono")
        #expect(reparsed.config.font.size == 16.0)
        #expect(reparsed.config.colors.preset == "cobalt-foundry")
        #expect(reparsed.config.colors.background == "#112233")
        #expect(reparsed.config.window.padding == 4)
        #expect(abs(reparsed.config.window.opacity - 0.75) < 0.001)
        #expect(!reparsed.config.window.backgroundBlur)
        #expect(reparsed.config.terminal.shell == "/bin/zsh")
        #expect(reparsed.config.terminal.cursorStyle == .bar)
        #expect(reparsed.config.terminal.cursorBlink)
        #expect(reparsed.config.terminal.optionAsAlt == .both)
        #expect(!reparsed.config.terminal.macosEditingShortcuts)
        #expect(reparsed.config.keybindings["new_window"] == "cmd+n")
    }

    @Test func appSettingsPersistsUIChangesBackToConfigFileAndReloadsCleanly() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("config.toml")
        let suiteName = "aim.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(
            defaults: defaults,
            configURL: configURL,
            watchConfig: false,
            persistToConfigFile: true
        )
        settings.themeID = "cobalt-foundry"
        settings.fontFamily = "JetBrainsMono Nerd Font Mono"
        settings.fontSize = 17
        settings.padding = 4
        settings.opacity = 0.80
        settings.backgroundBlur = true
        settings.blurRadius = 24
        settings.animationStyle = .subtle
        settings.cursorStyle = .underline
        settings.cursorBlink = true
        settings.cursorAnimation = .smear
        settings.cursorAnimationDurationMs = 140
        settings.cursorTrailLength = 0.75
        settings.cursorAnimateTyping = false
        settings.copyOnSelect = true
        settings.optionAsAlt = .left
        settings.macosEditingShortcuts = false
        settings.showCpuStat = false
        settings.showRamStat = true
        settings.showHeatStat = false
        settings.showDiskStat = true
        settings.statsIntervalSeconds = 3.5
        settings.persistConfigNow()

        #expect(FileManager.default.fileExists(atPath: configURL.path))

        // Reload in a brand-new AppSettings with fresh UserDefaults to prove
        // every UI setting round-tripped strictly through config.toml.
        let freshSuite = "aim.test.fresh.\(UUID().uuidString)"
        let freshDefaults = try #require(UserDefaults(suiteName: freshSuite))
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }

        let reloaded = AppSettings(
            defaults: freshDefaults,
            configURL: configURL,
            watchConfig: false,
            persistToConfigFile: false
        )
        #expect(reloaded.configFileExisted)
        #expect(reloaded.configWarnings.isEmpty)
        #expect(reloaded.themeID == "cobalt-foundry")
        #expect(reloaded.fontFamily == "JetBrainsMono Nerd Font Mono")
        #expect(reloaded.fontSize == 17)
        #expect(reloaded.padding == 4)
        #expect(abs(reloaded.opacity - 0.80) < 0.001)
        #expect(reloaded.backgroundBlur)
        #expect(reloaded.blurRadius == 24)
        #expect(reloaded.animationStyle == .subtle)
        #expect(reloaded.cursorStyle == .underline)
        #expect(reloaded.cursorBlink)
        #expect(reloaded.cursorAnimation == .smear)
        #expect(reloaded.cursorAnimationDurationMs == 140)
        #expect(abs(reloaded.cursorTrailLength - 0.75) < 0.001)
        #expect(!reloaded.cursorAnimateTyping)
        #expect(reloaded.copyOnSelect)
        #expect(reloaded.optionAsAlt == .left)
        #expect(!reloaded.macosEditingShortcuts)
        #expect(!reloaded.showCpuStat)
        #expect(reloaded.showRamStat)
        #expect(!reloaded.showHeatStat)
        #expect(reloaded.showDiskStat)
        #expect(abs(reloaded.statsIntervalSeconds - 3.5) < 0.001)
    }

    @Test func parsesPerStatSectionAndWarnsOnInvalidValues() {
        let valid = AimConfig.parse(
            """
            [stats]
            cpu = true
            ram = false
            heat = true
            disk = false
            interval_seconds = 1.5
            """
        )
        #expect(valid.succeeded)
        #expect(valid.warnings.isEmpty)
        #expect(valid.config.stats.cpu)
        #expect(!valid.config.stats.ram)
        #expect(valid.config.stats.heat)
        #expect(!valid.config.stats.disk)
        #expect(abs(valid.config.stats.intervalSeconds - 1.5) < 0.001)
        #expect(valid.config.stats.anyEnabled)

        // Cursor animation aliases, validation warnings, and defaults.
        let cursorParsed = AimConfig.parse(
            """
            [terminal]
            cursor_animation = "warp"
            cursor_animation_duration_ms = 120
            cursor_trail_length = 0.8
            cursor_animate_typing = false
            """
        )
        #expect(cursorParsed.succeeded)
        #expect(cursorParsed.warnings.isEmpty)
        #expect(cursorParsed.config.terminal.cursorAnimation == .smear)
        #expect(cursorParsed.config.terminal.cursorAnimationDurationMs == 120)
        #expect(abs(cursorParsed.config.terminal.cursorTrailLength - 0.8) < 0.001)
        #expect(!cursorParsed.config.terminal.cursorAnimateTyping)

        let cursorBad = AimConfig.parse(
            """
            [terminal]
            cursor_animation = "laser"
            cursor_animation_duration_ms = 5
            cursor_trail_length = 2.5
            cursor_animate_typing = "yes"
            """
        )
        #expect(cursorBad.succeeded)
        #expect(cursorBad.warnings.count == 4)
        #expect(cursorBad.config.terminal.cursorAnimation == .glide)

        let allOff = AimConfig.parse(
            """
            [stats]
            cpu = false
            ram = false
            heat = false
            disk = false
            """
        )
        #expect(allOff.succeeded)
        #expect(!allOff.config.stats.anyEnabled)

        let invalid = AimConfig.parse(
            """
            [stats]
            cpu = "yes"
            interval_seconds = 0.1
            unknown_metric = true
            """
        )
        #expect(invalid.succeeded)
        #expect(invalid.warnings.count == 3)
        #expect(invalid.config.stats.cpu)
        #expect(invalid.config.stats.intervalSeconds == AimConfig.Stats.defaultIntervalSeconds)
    }

    @Test func parsesAndRoundTripsMenuBarSection() {
        #expect(AimConfig().menuBar.enabled)

        let disabled = AimConfig.parse(
            """
            [menu_bar]
            enabled = false
            """
        )
        #expect(disabled.succeeded)
        #expect(disabled.warnings.isEmpty)
        #expect(!disabled.config.menuBar.enabled)

        let updated = AimConfig.updatingTOML(AimConfig.defaultTemplate, with: disabled.config)
        let reparsed = AimConfig.parse(updated)
        #expect(reparsed.succeeded)
        #expect(reparsed.warnings.isEmpty)
        #expect(!reparsed.config.menuBar.enabled)

        let bad = AimConfig.parse(
            """
            [menu_bar]
            enabled = "yes"
            extra = true
            """
        )
        #expect(bad.succeeded)
        #expect(bad.warnings.count == 2)
        #expect(bad.config.menuBar.enabled)
    }

    @Test func parsesAndRoundTripsSandboxAndLaunchers() {
        // Defaults: shells & agents run unsandboxed; built-in launchers default to sandboxed.
        let defaults = AimConfig()
        #expect(!defaults.sandbox.enabled)
        #expect(!defaults.sandbox.sandboxShells)
        #expect(!defaults.sandbox.sandboxAgents)
        #expect(defaults.sandbox.badgeMode == .sandboxedOnly)
        #expect(!defaults.sandbox.shouldSandbox(isAgent: false))
        #expect(!defaults.sandbox.shouldSandbox(isAgent: true, agentKey: "claude"))
        #expect(defaults.launchers.map(\.id) == ["antigravity", "claude", "codex", "opencode", "gemini"])
        #expect(defaults.launchers.allSatisfy { $0.sandboxed })

        let toml = """
        [sandbox]
        enabled = true
        sandbox_shells = false
        sandbox_agents = true
        badge_mode = "always"

        [sandbox.agents]
        antigravity = false
        claude = true

        [sandbox.policy]
        allow_write_paths = ["~/scratch", "/tmp/shared"]
        deny_write_paths = ["~/.aws"]
        allow_network = false
        allow_ssh_agent = false
        allow_keychain = true

        [sandbox.workspaces]
        "~/code/untrusted" = true
        "~/code/trusted" = false

        [launchers.claude]
        name = "Claude Work"
        command = "claude"
        args = ["--model", "sonnet"]
        icon = "claude"
        sandboxed = true
        env = { CLAUDE_CONFIG_DIR = "~/.claude-work" }

        [launchers.claudep]
        name = "Claude Personal"
        command = "claude"
        icon = "claude"
        sandboxed = true
        env = { CLAUDE_CONFIG_DIR = "~/.claude-p", ANTHROPIC_LOG = "warn" }
        """

        let parsed = AimConfig.parse(toml)
        #expect(parsed.succeeded)
        #expect(parsed.warnings.isEmpty)
        #expect(parsed.config.sandbox.enabled)
        #expect(!parsed.config.sandbox.sandboxShells)
        #expect(parsed.config.sandbox.sandboxAgents)
        #expect(parsed.config.sandbox.badgeMode == .always)
        #expect(parsed.config.sandbox.agents["antigravity"] == false)
        #expect(parsed.config.sandbox.agents["claude"] == true)
        #expect(parsed.config.sandbox.policy.allowWritePaths == ["~/scratch", "/tmp/shared"])
        #expect(parsed.config.sandbox.policy.denyWritePaths == ["~/.aws"])
        #expect(!parsed.config.sandbox.policy.allowNetwork)
        #expect(!parsed.config.sandbox.policy.allowSSHAgent)
        #expect(parsed.config.sandbox.policy.allowKeychain)
        #expect(parsed.config.sandbox.workspaces["~/code/untrusted"] == true)
        #expect(parsed.config.sandbox.workspaces["~/code/trusted"] == false)

        // Decision precedence: explicit override > workspace rule > per-agent > global.
        let home = "/Users/tester"
        #expect(!parsed.config.sandbox.shouldSandbox(isAgent: false, cwd: "/Users/tester/code/other", homeDirectory: home))
        #expect(parsed.config.sandbox.shouldSandbox(isAgent: false, cwd: "/Users/tester/code/untrusted/app", homeDirectory: home))
        #expect(!parsed.config.sandbox.shouldSandbox(isAgent: true, agentKey: "claude", cwd: "/Users/tester/code/trusted/repo", homeDirectory: home))
        #expect(!parsed.config.sandbox.shouldSandbox(isAgent: true, agentKey: "agy", cwd: "/Users/tester/code/other", homeDirectory: home))
        #expect(parsed.config.sandbox.shouldSandbox(isAgent: true, agentKey: "claude", cwd: "/Users/tester/code/other", homeDirectory: home))
        #expect(parsed.config.sandbox.shouldSandbox(isAgent: false, cwd: "/Users/tester/code/trusted", explicitOverride: true, homeDirectory: home))

        // Custom launchers including separate claude and claudep profiles with env expansion.
        #expect(parsed.config.launchers.count == 2)
        let claudeWork = parsed.config.launchers.first(where: { $0.id == "claude" })
        let claudePersonal = parsed.config.launchers.first(where: { $0.id == "claudep" })
        #expect(claudeWork?.name == "Claude Work")
        #expect(claudeWork?.args == ["--model", "sonnet"])
        #expect(claudeWork?.expandedEnv(homeDirectory: home)["CLAUDE_CONFIG_DIR"] == "/Users/tester/.claude-work")
        #expect(claudePersonal?.name == "Claude Personal")
        #expect(claudePersonal?.expandedEnv(homeDirectory: home)["CLAUDE_CONFIG_DIR"] == "/Users/tester/.claude-p")
        #expect(claudePersonal?.expandedEnv(homeDirectory: home, expandHome: false)["CLAUDE_CONFIG_DIR"] == "~/.claude-p")
        #expect(claudePersonal?.expandedEnv(homeDirectory: home)["ANTHROPIC_LOG"] == "warn")

        // Root "/" workspace rule must match subdirectories without double-slash failure.
        var rootSandbox = AimConfig.Sandbox(enabled: false, workspaces: ["/" : true])
        #expect(rootSandbox.shouldSandbox(isAgent: false, cwd: "/Users/tester/project", homeDirectory: home))
        rootSandbox.workspaces["/Users/tester/trusted"] = false
        #expect(!rootSandbox.shouldSandbox(isAgent: false, cwd: "/Users/tester/trusted/repo", homeDirectory: home))

        // Round-trip through updatingTOML preserves sandbox policy, workspaces, and launchers.
        let updated = AimConfig.updatingTOML(AimConfig.defaultTemplate, with: parsed.config)
        let reparsed = AimConfig.parse(updated)
        #expect(reparsed.succeeded)
        #expect(reparsed.warnings.isEmpty)
        #expect(reparsed.config.sandbox == parsed.config.sandbox)
        #expect(reparsed.config.launchers == parsed.config.launchers)
    }

    @Test func sessionPersistenceConfigParsesValidatesAndRoundTrips() {
        let defaults = AimConfig()
        #expect(defaults.session.restore)
        #expect(defaults.session.restoreScrollback)
        #expect(defaults.session.restoreAgents)
        #expect(defaults.session.checkpointIntervalSeconds == 30)

        let toml = """
        [session]
        restore = false
        restore_scrollback = false
        restore_agents = false
        checkpoint_interval_seconds = 90
        """
        let parsed = AimConfig.parse(toml)
        #expect(parsed.succeeded)
        #expect(parsed.warnings.isEmpty)
        #expect(!parsed.config.session.restore)
        #expect(!parsed.config.session.restoreScrollback)
        #expect(!parsed.config.session.restoreAgents)
        #expect(parsed.config.session.checkpointIntervalSeconds == 90)

        let updated = AimConfig.updatingTOML(AimConfig.defaultTemplate, with: parsed.config)
        let reparsed = AimConfig.parse(updated)
        #expect(reparsed.succeeded)
        #expect(reparsed.warnings.isEmpty)
        #expect(reparsed.config.session == parsed.config.session)

        let invalid = """
        [session]
        restore = "yes"
        checkpoint_interval_seconds = 1
        unknown_key = true
        """
        let bad = AimConfig.parse(invalid)
        #expect(bad.succeeded)
        #expect(bad.warnings.count == 3)
        #expect(bad.config.session.restore == true)
        #expect(bad.config.session.checkpointIntervalSeconds == 30)
    }

    @Test func sandboxPromptAndHandoffConfigDefaultsAndRoundTripsThroughTOML() {
        let defaults = AimConfig()
        #expect(defaults.sandbox.promptOnUnsandboxedAgent == true)
        #expect(defaults.sandbox.unsandboxedHandoff == .ask)

        let toml = """
        [sandbox]
        prompt_on_unsandboxed_agent = false
        unsandboxed_handoff = "close"
        """
        let parsed = AimConfig.parse(toml)
        #expect(parsed.succeeded)
        #expect(parsed.warnings.isEmpty)
        #expect(parsed.config.sandbox.promptOnUnsandboxedAgent == false)
        #expect(parsed.config.sandbox.unsandboxedHandoff == .close)

        let updated = AimConfig.updatingTOML(AimConfig.defaultTemplate, with: parsed.config)
        let reparsed = AimConfig.parse(updated)
        #expect(reparsed.succeeded)
        #expect(reparsed.warnings.isEmpty)
        #expect(reparsed.config.sandbox.promptOnUnsandboxedAgent == false)
        #expect(reparsed.config.sandbox.unsandboxedHandoff == .close)

        let bad = AimConfig.parse("""
        [sandbox]
        prompt_on_unsandboxed_agent = "yes"
        unsandboxed_handoff = "destroy"
        """)
        #expect(bad.warnings.count == 2)
        #expect(bad.config.sandbox.promptOnUnsandboxedAgent == true)
        #expect(bad.config.sandbox.unsandboxedHandoff == .ask)
    }

    @Test func allLauncherIconKindsRoundTripThroughTOML() {
        var config = AimConfig()
        config.launchers = ProgramKind.allCases.enumerated().map { idx, kind in
            AimConfig.PaneLauncher(
                id: "launcher_\(idx)_\(kind.rawValue)",
                name: "Launcher \(kind.rawValue)",
                command: "echo",
                args: [],
                icon: kind,
                sandboxed: false,
                env: [:]
            )
        }
        let written = AimConfig.updatingTOML(AimConfig.defaultTemplate, with: config)
        let reparsed = AimConfig.parse(written)
        #expect(reparsed.succeeded)
        #expect(reparsed.warnings.isEmpty)
        #expect(reparsed.config.launchers.count == ProgramKind.allCases.count)
        let decodedByID = Dictionary(uniqueKeysWithValues: reparsed.config.launchers.map { ($0.id, $0) })
        for original in config.launchers {
            #expect(decodedByID[original.id]?.icon == original.icon)
        }
    }

    @Test func updatingTOMLReplacesMultilineArraysWithoutCorruptingTOML() {
        let source = """
        [sandbox.policy]
        allow_write_paths = [ # keep paths
          "~/scratch",
          "/tmp/bracket[1]", # comment with ]
        ]
        deny_write_paths = [
          "~/.aws",
          "~/.ssh"
        ]
        allow_network = true
        """

        var config = AimConfig.parse(source).config
        config.sandbox.policy.allowWritePaths = ["~/work"]
        config.sandbox.policy.denyWritePaths = ["~/.gnupg"]

        let updated = AimConfig.updatingTOML(source, with: config)
        let reparsed = AimConfig.parse(updated)
        #expect(reparsed.succeeded)
        #expect(reparsed.warnings.isEmpty)
        #expect(reparsed.config.sandbox.policy.allowWritePaths == ["~/work"])
        #expect(reparsed.config.sandbox.policy.denyWritePaths == ["~/.gnupg"])
        #expect(reparsed.config.sandbox.policy.allowNetwork)
        #expect(!updated.contains("~/scratch"))
        #expect(!updated.contains("~/.aws"))
    }

    @Test func updatingTOMLCanonicalizesKeybindingAliasesAndDeduplicates() {
        let source = """
        [keybindings]
        open_settings = "cmd+," # user alias
        settings = "cmd+;"
        new_window = "cmd+n"
        """

        var config = AimConfig.parse(source).config
        config.keybindings["open_config"] = "cmd+shift+,"

        let updated = AimConfig.updatingTOML(source, with: config)
        let reparsed = AimConfig.parse(updated)
        #expect(reparsed.succeeded)
        #expect(reparsed.warnings.isEmpty)
        #expect(reparsed.config.keybindings["open_config"] == "cmd+shift+,")
        #expect(reparsed.config.keybindings["new_window"] == "cmd+n")
        #expect(!updated.contains("open_settings ="))
        #expect(!updated.contains("settings ="))
        #expect(updated.contains("open_config = \"cmd+shift+,\""))
    }

    @Test func sandboxIgnoresEmptyWorkspaceRulesAndBreaksEqualLengthTiesDeterministically() {
        let processCwd = FileManager.default.currentDirectoryPath
        let config = AimConfig.Sandbox(
            enabled: true,
            sandboxShells: false,
            sandboxAgents: true,
            workspaces: [
                "": false,
                "   ": false,
            ]
        )
        // Empty/whitespace workspace rules must NOT normalize to FileManager.currentDirectoryPath.
        #expect(config.shouldSandbox(isAgent: true, cwd: processCwd))
        #expect(config.shouldSandbox(isAgent: true, cwd: processCwd + "/sub"))

        // Equal-length normalized workspace collisions deterministically prefer fail-closed (`true`).
        let colliding = AimConfig.Sandbox(
            enabled: true,
            sandboxShells: false,
            sandboxAgents: false,
            workspaces: [
                "~/repo": false,
                "/Users/alice/repo": true,
            ]
        )
        for _ in 0..<20 {
            #expect(
                colliding.shouldSandbox(
                    isAgent: false,
                    cwd: "/Users/alice/repo/src",
                    homeDirectory: "/Users/alice"
                ) == true
            )
        }
    }

    @Test func resolveSandboxDecisionTreatsAllShellProgramKindsAsShells() {
        let sandbox = AimConfig.Sandbox(
            enabled: true,
            sandboxShells: false,
            sandboxAgents: true,
            agents: [:]
        )
        for shellKind in [ProgramKind.shell, .zsh, .bash, .fish] {
            let launch = PaneLaunchSpec(program: shellKind)
            #expect(!Nd7dBackend.resolveSandboxDecision(launch: launch, cwd: "/tmp", sandboxConfig: sandbox))
        }
        let zshWithArgv = PaneLaunchSpec(argv: ["/bin/zsh", "-l"], program: .zsh)
        #expect(!Nd7dBackend.resolveSandboxDecision(launch: zshWithArgv, cwd: "/tmp", sandboxConfig: sandbox))

        let customAgentWithShellIcon = PaneLaunchSpec(argv: ["claude"], program: .shell)
        #expect(Nd7dBackend.resolveSandboxDecision(launch: customAgentWithShellIcon, cwd: "/tmp", sandboxConfig: sandbox))

        let claude = PaneLaunchSpec(program: .claude)
        #expect(Nd7dBackend.resolveSandboxDecision(launch: claude, cwd: "/tmp", sandboxConfig: sandbox))
    }
}
