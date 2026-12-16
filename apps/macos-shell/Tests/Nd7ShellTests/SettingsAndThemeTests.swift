import AppKit
import Foundation
import Testing

import Nd7CoreModel
@testable import Nd7Shell
import Nd7TerminalSurface

@MainActor
struct SettingsAndThemeTests {
    private func freshDefaults() -> UserDefaults {
        let suite = "dev.nd7.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func missingConfigURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aim-test-missing-\(UUID().uuidString)/config.toml")
    }

    @Test func loadsAimBrandPresetsAndAll41BundledRexThemes() {
        #expect(ThemeCatalog.all.count == 44)
        #expect(ThemeCatalog.defaultTheme.id == "aim-dark")
        #expect(ThemeCatalog.defaultTheme.background == "#0D0E10")
        #expect(ThemeCatalog.defaultTheme.foreground == "#F2F2EE")
        #expect(ThemeCatalog.defaultTheme.cursor == "#24A148")
        #expect(ThemeCatalog.all.contains { $0.id == "aim-light" && $0.appearance == .light })
        #expect(ThemeCatalog.all.contains { $0.id == "nightowl" && $0.background == "#011627" })
        #expect(ThemeCatalog.all.contains { $0.id == "ink-meridian" && $0.appearance == .dark })
        #expect(AimBrand.applicationIcon() != nil)

        for theme in ThemeCatalog.all {
            #expect(parseHexColor(theme.background) != nil)
            #expect(parseHexColor(theme.foreground) != nil)
            #expect(parseHexColor(theme.cursor) != nil)
            #expect(theme.ansi.count == 16)
            #expect(theme.ansiNSColors.count == 16)
        }
    }

    @Test func appliesColorOverridesOnTopOfPreset() {
        let overrides = AimConfig.Colors(
            preset: "aim-dark",
            background: "#112233",
            cursor: "#FF00AA"
        )
        let themed = ThemeCatalog.aimDark.applying(overrides: overrides)

        #expect(themed.background == "#112233")
        #expect(themed.foreground == ThemeCatalog.aimDark.foreground)
        #expect(themed.cursor == "#FF00AA")
    }

    @Test func parsesHexColorsAndRejectsInvalidInputs() {
        #expect(parseHexColor("#101623") != nil)
        #expect(parseHexColor("fafafa") != nil)
        #expect(parseHexColor("#123") == nil)
        #expect(parseHexColor("zzzzzz") == nil)
    }

    @Test func encodesAppearanceColorsAndCursorStyleAsVTSequence() throws {
        let theme = ThemeCatalog.theme(id: "ink-meridian")
        let appearance = theme.terminalAppearance(
            fontSize: 15,
            fontFamily: "SF Mono",
            cursorStyle: .bar,
            cursorBlink: true
        )
        let text = try #require(String(data: appearance.vtSequence(), encoding: .utf8))

        #expect(text.contains("\u{1B}]10;#ccd6ea\u{1B}\\"))
        #expect(text.contains("\u{1B}]11;#101623\u{1B}\\"))
        #expect(text.contains("\u{1B}]12;#83a8f2\u{1B}\\"))
        #expect(text.contains("\u{1B}]4;0;"))
        #expect(text.contains("\u{1B}]4;15;"))
        #expect(text.contains("\u{1B}[5 q"))
    }

    @Test func persistsAndClampsSettingsInUserDefaults() {
        let defaults = freshDefaults()
        let configURL = missingConfigURL()
        let settings = AppSettings(defaults: defaults, configURL: configURL, watchConfig: false)
        settings.themeID = "alpine-milk"
        settings.fontSize = 99
        settings.cursorStyle = .underline
        settings.cursorBlink = true
        settings.cursorAnimation = .comet
        settings.cursorAnimationDurationMs = 999
        settings.cursorTrailLength = 1.8
        settings.cursorAnimateTyping = false
        settings.showPaneHeaders = false
        settings.closeOnCleanExit = false

        #expect(settings.fontSize == AppSettings.maxFontSize)
        #expect(settings.cursorAnimationDurationMs == Double(AimConfig.Terminal.maxCursorAnimationDurationMs))
        #expect(abs(settings.cursorTrailLength - 1.0) < 0.001)

        let reloaded = AppSettings(defaults: defaults, configURL: configURL, watchConfig: false)
        #expect(reloaded.themeID == "alpine-milk")
        #expect(reloaded.theme.appearance == .light)
        #expect(reloaded.fontSize == AppSettings.maxFontSize)
        #expect(reloaded.cursorStyle == .underline)
        #expect(reloaded.cursorBlink)
        #expect(reloaded.cursorAnimation == .comet)
        #expect(reloaded.cursorAnimationDurationMs == Double(AimConfig.Terminal.maxCursorAnimationDurationMs))
        #expect(abs(reloaded.cursorTrailLength - 1.0) < 0.001)
        #expect(!reloaded.cursorAnimateTyping)
        #expect(reloaded.terminalAppearance.cursorAnimation == .comet)
        #expect(!reloaded.showPaneHeaders)
        #expect(!reloaded.closeOnCleanExit)

        reloaded.resetToDefaults()
        #expect(reloaded.themeID == ThemeCatalog.defaultThemeID)
        #expect(reloaded.fontSize == AppSettings.defaultFontSize)
        #expect(reloaded.cursorStyle == .block)
        #expect(reloaded.cursorAnimation == .glide)
        #expect(reloaded.cursorAnimationDurationMs == Double(AimConfig.Terminal.defaultCursorAnimationDurationMs))
        #expect(abs(reloaded.cursorTrailLength - AimConfig.Terminal.defaultCursorTrailLength) < 0.001)
        #expect(reloaded.cursorAnimateTyping)
        #expect(reloaded.closeOnCleanExit)
    }

    @Test func reloadsConfigLiveAndPreservesValidStateOnSyntaxError() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("aim-settings-reload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config.toml")
        try """
        [font]
        size = 15

        [colors]
        preset = "ink-meridian"

        [window]
        padding = 4
        """.write(to: file, atomically: true, encoding: .utf8)

        let settings = AppSettings(defaults: freshDefaults(), configURL: file, watchConfig: false)
        #expect(settings.fontSize == 15)
        #expect(settings.themeID == "ink-meridian")
        #expect(settings.padding == 4)

        try "[font]\nsize = 19\n[colors]\npreset = \"alpine-milk\"\n".write(
            to: file, atomically: true, encoding: .utf8
        )
        let ok = settings.reloadConfig()
        #expect(ok.succeeded)
        #expect(settings.fontSize == 19)
        #expect(settings.themeID == "alpine-milk")

        try "[font\nbroken".write(to: file, atomically: true, encoding: .utf8)
        let bad = settings.reloadConfig()
        #expect(!bad.succeeded)
        #expect(!settings.configWarnings.isEmpty)
        #expect(settings.fontSize == 19)
        #expect(settings.themeID == "alpine-milk")
    }

    @Test func parsesKeybindingStringsAndAppliesMenuOverrides() throws {
        let splitDown = try #require(parseKeybinding("cmd+shift+d"))
        #expect(splitDown.keyEquivalent == "d")
        #expect(splitDown.modifiers == [.command, .shift])

        let zoomIn = try #require(parseKeybinding("cmd++"))
        #expect(zoomIn.keyEquivalent == "+")
        #expect(zoomIn.modifiers == [.command])

        let zoomPane = try #require(parseKeybinding("cmd+shift+return"))
        #expect(zoomPane.keyEquivalent == "\r")
        #expect(zoomPane.modifiers == [.command, .shift])

        #expect(parseKeybinding("bogusmod+k") == nil)

        var overrides = AimConfig.Keybindings()
        overrides["new_window"] = "cmd+n"
        overrides["reload_config"] = "ctrl+cmd+r"
        let menu = buildMainMenu(keybindings: overrides)
        let items = menu.items.compactMap(\.submenu).flatMap(\.items)
        #expect(items.contains {
            $0.action == #selector(MainWindowController.newWindowAction(_:))
                && $0.keyEquivalent == "n"
                && $0.keyEquivalentModifierMask == [.command]
        })
        #expect(items.contains {
            $0.action == #selector(MainWindowController.reloadConfigAction(_:))
                && $0.keyEquivalent == "r"
                && $0.keyEquivalentModifierMask == [.control, .command]
        })
    }

    @Test func filtersSettingsSectionsByTitleAndKeyword() {
        #expect(filterSettingsSections(query: "") == SettingsSection.allCases)
        #expect(filterSettingsSections(query: "cursor") == [.terminal])
        #expect(filterSettingsSections(query: "smear") == [.terminal])
        #expect(filterSettingsSections(query: "palette") == [.themes])
        #expect(filterSettingsSections(query: "shortcuts") == [.shortcuts])
        #expect(filterSettingsSections(query: "remote hosts") == [.remoteHosts])
        #expect(filterSettingsSections(query: "tailscale") == [.remoteHosts])
        #expect(filterSettingsSections(query: "hosts.toml") == [.remoteHosts])
        #expect(filterSettingsSections(query: "roam") == [.remoteHosts])
        #expect(SettingsSection.remoteHosts.title == "Remote Hosts")
        #expect(SettingsSection.remoteHosts.symbol == "network")
    }

    @Test func settingsWindowControllerAcceptsBackendAndSelectsRemoteHostsSection() {
        let defaults = freshDefaults()
        let settings = AppSettings(defaults: defaults, configURL: missingConfigURL(), watchConfig: false)
        let backend = LocalNd7Backend(shellPath: "/bin/sh")

        // Works with both explicit backend and default nil backend.
        let withBackend = SettingsWindowController(settings: settings, backend: backend)
        withBackend.selectSection(.remoteHosts)
        #expect(withBackend.window != nil)
        withBackend.close()

        let withoutBackend = SettingsWindowController(settings: settings)
        withoutBackend.selectSection(.remoteHosts)
        #expect(withoutBackend.window != nil)
        withoutBackend.close()
    }

    @Test func configuresAllShortcutsUnbindsWithNoneAndRoundTripsTOML() throws {
        // Extended key parsing & display formatting
        let ctrlTab = try #require(parseKeybinding("ctrl+tab"))
        #expect(ctrlTab.keyEquivalent == "\t")
        #expect(ctrlTab.modifiers == [.control])
        #expect(formatShortcutDisplay("ctrl+tab") == "⌃⇥")
        #expect(formatShortcutDisplay("cmd+f5") == "⌘F5")
        #expect(formatShortcutDisplay("cmd+backspace") == "⌘⌫")
        #expect(formatShortcutDisplay("none") == "")
        #expect(parseKeybinding("none") == nil)

        // Parse comprehensive [keybindings] including newly configurable commands & aliases
        let toml = """
        [keybindings]
        new_session = "cmd+shift+s"
        rename_session = "opt+cmd+r"
        next_window = "cmd+]"
        previous_window = "cmd+["
        focus_left = "opt+h"
        toggle_fullscreen = "cmd+return"
        hide_app = "none"
        open_settings = "cmd+;"
        clear_terminal = "cmd+shift+k"
        """
        let parsed = AimConfig.parse(toml)
        #expect(parsed.succeeded)
        #expect(parsed.warnings.isEmpty)
        #expect(parsed.config.keybindings.effectiveShortcut(for: "new_session") == "cmd+shift+s")
        #expect(parsed.config.keybindings.effectiveShortcut(for: "open_config") == "cmd+;")
        #expect(parsed.config.keybindings.effectiveShortcut(for: "hide_app") == "")
        #expect(parsed.config.keybindings.effectiveShortcut(for: "next_window") == "cmd+]")

        // Verify buildMainMenu honors overrides and unbinds "none"
        let menu = buildMainMenu(keybindings: parsed.config.keybindings)
        let items = menu.items.compactMap(\.submenu).flatMap(\.items)
        #expect(items.contains {
            $0.action == #selector(MainWindowController.newSessionAction(_:))
                && $0.keyEquivalent == "s"
                && $0.keyEquivalentModifierMask == [.command, .shift]
        })
        #expect(items.contains {
            $0.action == #selector(MainWindowController.nextWindowAction(_:))
                && $0.keyEquivalent == "]"
                && $0.keyEquivalentModifierMask == [.command]
        })
        #expect(items.contains {
            $0.action == #selector(MainWindowController.focusLeftAction(_:))
                && $0.keyEquivalent == "h"
                && $0.keyEquivalentModifierMask == [.option]
        })
        #expect(items.contains {
            $0.action == #selector(NSApplication.hide(_:))
                && $0.keyEquivalent == ""
                && $0.keyEquivalentModifierMask == []
        })
        #expect(items.contains {
            $0.action == #selector(MainWindowController.clearTerminalAction(_:))
                && $0.keyEquivalent == "k"
                && $0.keyEquivalentModifierMask == [.command, .shift]
        })

        // Round-trip through updatingTOML and verify removing an override deletes the TOML key
        let written = AimConfig.updatingTOML(AimConfig.defaultTemplate, with: parsed.config)
        let reparsed = AimConfig.parse(written)
        #expect(reparsed.succeeded)
        #expect(reparsed.warnings.isEmpty)
        #expect(reparsed.config.keybindings == parsed.config.keybindings)

        var resetConfig = reparsed.config
        resetConfig.keybindings["next_window"] = nil
        let afterReset = AimConfig.updatingTOML(written, with: resetConfig)
        let reparsedReset = AimConfig.parse(afterReset)
        #expect(reparsedReset.succeeded)
        #expect(reparsedReset.config.keybindings["next_window"] == nil)
        #expect(reparsedReset.config.keybindings["new_session"] == "cmd+shift+s")
    }

    @Test func sessionRestoreSettingsPersistToConfigAndUserDefaults() throws {
        let suiteName = "aim.test.sessionRestore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-session-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let configURL = tmpDir.appendingPathComponent("config.toml")

        let settings = AppSettings(
            defaults: defaults,
            configURL: configURL,
            watchConfig: false,
            persistToConfigFile: true
        )
        #expect(settings.sessionRestore)
        #expect(settings.sessionRestoreScrollback)
        #expect(settings.sessionRestoreAgents)
        #expect(settings.sessionCheckpointIntervalSeconds == 30)
        #expect(filterSettingsSections(query: "session restore").contains(.general))
        #expect(filterSettingsSections(query: "snapshot").contains(.general))

        settings.sessionRestore = false
        settings.sessionRestoreScrollback = false
        settings.sessionRestoreAgents = false
        settings.sessionCheckpointIntervalSeconds = 120
        settings.lastActiveWindowID = "win:abc-123"
        settings.persistConfigNow()

        let reloaded = AppSettings(
            defaults: defaults,
            configURL: configURL,
            watchConfig: false,
            persistToConfigFile: true
        )
        #expect(!reloaded.sessionRestore)
        #expect(!reloaded.sessionRestoreScrollback)
        #expect(!reloaded.sessionRestoreAgents)
        #expect(reloaded.sessionCheckpointIntervalSeconds == 120)
        #expect(reloaded.lastActiveWindowID == "win:abc-123")

        reloaded.resetToDefaults()
        #expect(reloaded.sessionRestore)
        #expect(reloaded.sessionRestoreScrollback)
        #expect(reloaded.sessionRestoreAgents)
        #expect(reloaded.sessionCheckpointIntervalSeconds == 30)
    }

    @Test func launcherIDValidatorHandlesPrefixTypingAndDuplicates() {
        let existing = ["claude", "codex", "agent1"]
        // Typing "claude" while editing "agent1" flags duplicate without mutating the model,
        // and continuing to "claudep" validates cleanly.
        #expect(LauncherIDValidator.validate("", currentID: "agent1", existingIDs: existing) == .empty)
        #expect(LauncherIDValidator.validate("   !!!", currentID: "agent1", existingIDs: existing) == .empty)
        #expect(LauncherIDValidator.validate("claude", currentID: "agent1", existingIDs: existing) == .duplicate("claude"))
        #expect(LauncherIDValidator.validate("claudep", currentID: "agent1", existingIDs: existing) == .valid("claudep"))
        #expect(LauncherIDValidator.validate("Claude-P_2", currentID: "agent1", existingIDs: existing) == .valid("claude-p_2"))
        // Keeping the row's own current ID is always valid.
        #expect(LauncherIDValidator.validate("claude", currentID: "claude", existingIDs: existing) == .valid("claude"))
    }

    @Test func launcherIDCommitDraftReturnsFinalIDAndReKeysEnvDraftsForCleanup() {
        var launchers = [
            AimConfig.PaneLauncher(id: "claude", name: "Claude", command: "claude", args: [], icon: .claude, sandboxed: true, env: [:]),
            AimConfig.PaneLauncher(id: "agent1", name: "Custom", command: "claude", args: [], icon: .claude, sandboxed: true, env: ["FOO": "bar"]),
        ]
        var idDrafts: [String: String] = ["agent1": "ClaudeP"]
        var envDrafts: [String: String] = ["agent1": "FOO=bar"]
        var expandedID: String? = "agent1"

        let finalID = LauncherIDValidator.commitDraft(
            for: "agent1",
            revertIfInvalid: true,
            launchers: &launchers,
            idDrafts: &idDrafts,
            envDrafts: &envDrafts,
            expandedLauncherID: &expandedID
        )
        #expect(finalID == "claudep")
        #expect(launchers[1].id == "claudep")
        #expect(expandedID == "claudep")
        #expect(idDrafts.isEmpty)
        #expect(envDrafts["agent1"] == nil)
        #expect(envDrafts["claudep"] == "FOO=bar")

        // Removing envDrafts using the returned finalID leaves no stale entry behind.
        envDrafts.removeValue(forKey: finalID)
        #expect(envDrafts.isEmpty)

        // Invalid duplicate draft with revertIfInvalid: true reverts cleanly and returns original ID.
        idDrafts["claudep"] = "claude"
        envDrafts["claudep"] = "FOO=baz"
        let revertedID = LauncherIDValidator.commitDraft(
            for: "claudep",
            revertIfInvalid: true,
            launchers: &launchers,
            idDrafts: &idDrafts,
            envDrafts: &envDrafts,
            expandedLauncherID: &expandedID
        )
        #expect(revertedID == "claudep")
        #expect(launchers[1].id == "claudep")
        #expect(idDrafts.isEmpty)
        envDrafts.removeValue(forKey: revertedID)
        #expect(envDrafts.isEmpty)
    }

    @Test func terminalPreviewFontResolvesFontFamilyNames() {
        let resolved = TerminalSettingsPane.resolvePreviewNSFont(family: "Menlo", size: 14)
        #expect(resolved != nil)
        #expect(resolved?.familyName == "Menlo")
        #expect(resolved?.pointSize == 14)
    }

    @Test func ensureConfigFileExistsWritesLivePreferencesAndSkipsSelfReload() throws {
        let defaults = freshDefaults()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-ensure-config-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let configURL = tmpDir.appendingPathComponent("config.toml")

        let settings = AppSettings(
            defaults: defaults,
            configURL: configURL,
            watchConfig: false,
            persistToConfigFile: false
        )
        settings.themeID = "nightowl"
        settings.fontSize = 17
        settings.ensureConfigFileExists()

        #expect(settings.configFileExisted)
        let onDisk = try String(contentsOf: configURL, encoding: .utf8)
        let parsed = AimConfig.parse(onDisk)
        #expect(parsed.succeeded)
        #expect(parsed.config.colors.preset == "nightowl")
        #expect(parsed.config.font.size == 17)

        // Calling reloadConfig immediately after ensureConfigFileExists recognizes lastWrittenTOML
        // and does not overwrite in-memory preferences.
        settings.themeID = "aim-light"
        let reloadResult = settings.reloadConfig()
        #expect(reloadResult.succeeded)
        #expect(settings.themeID == "aim-light")
    }

    @Test func resetToDefaultsResetsBaselineFontSizeAndAllUserDefaultsKeys() throws {
        let suiteName = "aim.test.resetAll.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-reset-all-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let configURL = tmpDir.appendingPathComponent("config.toml")

        try """
        [font]
        size = 20
        """.write(to: configURL, atomically: true, encoding: .utf8)

        let settings = AppSettings(
            defaults: defaults,
            configURL: configURL,
            watchConfig: false,
            persistToConfigFile: false
        )
        settings.showMenuBarIcon = false
        settings.sessionRestore = false
        settings.sessionRestoreScrollback = false
        settings.sessionRestoreAgents = false
        settings.sessionCheckpointIntervalSeconds = 180

        settings.resetToDefaults()
        settings.increaseFontSize()
        settings.resetFontSize()
        #expect(settings.fontSize == AppSettings.defaultFontSize)

        // Re-reading from UserDefaults (with no config file) must reflect all 5 reset keys.
        let missingConfigURL = tmpDir.appendingPathComponent("missing.toml")
        let fresh = AppSettings(
            defaults: defaults,
            configURL: missingConfigURL,
            watchConfig: false,
            persistToConfigFile: false
        )
        #expect(fresh.showMenuBarIcon)
        #expect(fresh.sessionRestore)
        #expect(fresh.sessionRestoreScrollback)
        #expect(fresh.sessionRestoreAgents)
        #expect(fresh.sessionCheckpointIntervalSeconds == AimConfig.Session.defaultCheckpointIntervalSeconds)
    }
}
