import AppKit
import Foundation
import Observation

import Nd7TerminalSurface

/// User preferences for ND7's macOS shell, persisted in `UserDefaults` and
/// observed live by windows, panes, and the Settings window.
@Observable
@MainActor
public final class AppSettings {
    public static let minFontSize: Double = 9
    public static let maxFontSize: Double = 32
    public static let defaultFontSize: Double = 13

    private enum Keys {
        static let themeID = "nd7.settings.themeID"
        static let fontFamily = "nd7.settings.fontFamily"
        static let fontSize = "nd7.settings.fontSize"
        static let cursorStyle = "nd7.settings.cursorStyle"
        static let cursorBlink = "nd7.settings.cursorBlink"
        static let showBusyIndicators = "nd7.settings.showBusyIndicators"
        static let showPaneHeaders = "nd7.settings.showPaneHeaders"
        static let closeOnCleanExit = "nd7.settings.closeOnCleanExit"
    }

    @ObservationIgnored private let defaults: UserDefaults

    public var themeID: String {
        didSet { defaults.set(themeID, forKey: Keys.themeID) }
    }

    public var fontFamily: String {
        didSet { defaults.set(fontFamily, forKey: Keys.fontFamily) }
    }

    public var fontSize: Double {
        didSet {
            let clamped = Self.clampFontSize(fontSize)
            if clamped != fontSize {
                fontSize = clamped
                return
            }
            defaults.set(fontSize, forKey: Keys.fontSize)
        }
    }

    public var cursorStyle: TerminalCursorStyle {
        didSet { defaults.set(cursorStyle.rawValue, forKey: Keys.cursorStyle) }
    }

    public var cursorBlink: Bool {
        didSet { defaults.set(cursorBlink, forKey: Keys.cursorBlink) }
    }

    public var showBusyIndicators: Bool {
        didSet { defaults.set(showBusyIndicators, forKey: Keys.showBusyIndicators) }
    }

    public var showPaneHeaders: Bool {
        didSet { defaults.set(showPaneHeaders, forKey: Keys.showPaneHeaders) }
    }

    public var closeOnCleanExit: Bool {
        didSet { defaults.set(closeOnCleanExit, forKey: Keys.closeOnCleanExit) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.themeID = defaults.string(forKey: Keys.themeID) ?? ThemeCatalog.defaultThemeID
        self.fontFamily = defaults.string(forKey: Keys.fontFamily) ?? "SF Mono"
        let storedSize = defaults.double(forKey: Keys.fontSize)
        self.fontSize = storedSize > 0 ? Self.clampFontSize(storedSize) : Self.defaultFontSize
        if let rawCursor = defaults.string(forKey: Keys.cursorStyle),
           let parsed = TerminalCursorStyle(rawValue: rawCursor) {
            self.cursorStyle = parsed
        } else {
            self.cursorStyle = .block
        }
        self.cursorBlink = defaults.object(forKey: Keys.cursorBlink) as? Bool ?? false
        self.showBusyIndicators = defaults.object(forKey: Keys.showBusyIndicators) as? Bool ?? true
        self.showPaneHeaders = defaults.object(forKey: Keys.showPaneHeaders) as? Bool ?? true
        self.closeOnCleanExit = defaults.object(forKey: Keys.closeOnCleanExit) as? Bool ?? true
    }

    public var theme: AppTheme {
        ThemeCatalog.theme(id: themeID)
    }

    public var terminalAppearance: TerminalAppearance {
        theme.terminalAppearance(
            fontSize: fontSize,
            fontFamily: fontFamily,
            cursorStyle: cursorStyle,
            cursorBlink: cursorBlink
        )
    }

    public func increaseFontSize() {
        fontSize = Self.clampFontSize(fontSize + 1)
    }

    public func decreaseFontSize() {
        fontSize = Self.clampFontSize(fontSize - 1)
    }

    public func resetFontSize() {
        fontSize = Self.defaultFontSize
    }

    public func resetToDefaults() {
        themeID = ThemeCatalog.defaultThemeID
        fontFamily = "SF Mono"
        fontSize = Self.defaultFontSize
        cursorStyle = .block
        cursorBlink = false
        showBusyIndicators = true
        showPaneHeaders = true
        closeOnCleanExit = true
    }

    /// Monospaced font families installed on this Mac, sorted alphabetically.
    public static func availableMonospaceFamilies() -> [String] {
        let manager = NSFontManager.shared
        let families = manager.availableFontFamilies.filter { family in
            guard let font = NSFont(name: family, size: 13) else { return false }
            return font.isFixedPitch || manager.traits(of: font).contains(.fixedPitchFontMask)
        }
        var unique = Set(families)
        unique.insert("SF Mono")
        return unique.sorted()
    }

    private static func clampFontSize(_ value: Double) -> Double {
        min(maxFontSize, max(minFontSize, value.rounded()))
    }
}
