import AppKit
import Foundation
import Testing

import Nd7CoreModel
import Nd7Shell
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
        settings.showPaneHeaders = false
        settings.closeOnCleanExit = false

        #expect(settings.fontSize == AppSettings.maxFontSize)

        let reloaded = AppSettings(defaults: defaults, configURL: configURL, watchConfig: false)
        #expect(reloaded.themeID == "alpine-milk")
        #expect(reloaded.theme.appearance == .light)
        #expect(reloaded.fontSize == AppSettings.maxFontSize)
        #expect(reloaded.cursorStyle == .underline)
        #expect(reloaded.cursorBlink)
        #expect(!reloaded.showPaneHeaders)
        #expect(!reloaded.closeOnCleanExit)

        reloaded.resetToDefaults()
        #expect(reloaded.themeID == ThemeCatalog.defaultThemeID)
        #expect(reloaded.fontSize == AppSettings.defaultFontSize)
        #expect(reloaded.cursorStyle == .block)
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
        #expect(filterSettingsSections(query: "palette") == [.themes])
        #expect(filterSettingsSections(query: "shortcuts") == [.shortcuts])
    }
}
