import AppKit
import Foundation
import Testing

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

    @Test func loadsAll41BundledRexThemesWithValidColors() {
        #expect(ThemeCatalog.all.count == 41)
        #expect(ThemeCatalog.defaultTheme.id == "ink-meridian")
        #expect(ThemeCatalog.all.contains { $0.appearance == .dark })
        #expect(ThemeCatalog.all.contains { $0.appearance == .light })

        for theme in ThemeCatalog.all {
            #expect(parseHexColor(theme.background) != nil)
            #expect(parseHexColor(theme.foreground) != nil)
            #expect(parseHexColor(theme.cursor) != nil)
            #expect(theme.ansi.count == 16)
            #expect(theme.ansiNSColors.count == 16)
        }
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
        let settings = AppSettings(defaults: defaults)
        settings.themeID = "alpine-milk"
        settings.fontSize = 99
        settings.cursorStyle = .underline
        settings.cursorBlink = true
        settings.showPaneHeaders = false
        settings.closeOnCleanExit = false

        #expect(settings.fontSize == AppSettings.maxFontSize)

        let reloaded = AppSettings(defaults: defaults)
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

    @Test func filtersSettingsSectionsByTitleAndKeyword() {
        #expect(filterSettingsSections(query: "") == SettingsSection.allCases)
        #expect(filterSettingsSections(query: "cursor") == [.terminal])
        #expect(filterSettingsSections(query: "palette") == [.themes])
        #expect(filterSettingsSections(query: "shortcuts") == [.shortcuts])
    }
}
