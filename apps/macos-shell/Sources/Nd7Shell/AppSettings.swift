import AppKit
import Foundation
import Observation

import Nd7CoreModel
import Nd7TerminalSurface

/// Live preferences for Aim, backed by `~/.config/aim/config.toml` (with live
/// directory-watcher reload) and `UserDefaults` for interactive UI adjustments.
@Observable
@MainActor
public final class AppSettings {
    public static let minFontSize: Double = 9
    public static let maxFontSize: Double = 32
    public static let defaultFontSize: Double = 13

    private enum Keys {
        static let themeID = "aim.settings.themeID"
        static let fontFamily = "aim.settings.fontFamily"
        static let fontSize = "aim.settings.fontSize"
        static let cursorStyle = "aim.settings.cursorStyle"
        static let cursorBlink = "aim.settings.cursorBlink"
        static let showBusyIndicators = "aim.settings.showBusyIndicators"
        static let showPaneHeaders = "aim.settings.showPaneHeaders"
        static let closeOnCleanExit = "aim.settings.closeOnCleanExit"
        static let padding = "aim.settings.padding"
        static let opacity = "aim.settings.opacity"
        static let backgroundBlur = "aim.settings.backgroundBlur"
        static let foldedSessionIDs = "aim.settings.foldedSessionIDs"
    }

    public let configURL: URL
    public private(set) var config: AimConfig
    public private(set) var configWarnings: [String] = []
    public private(set) var configFileExisted: Bool = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var watcher: AimConfigWatcher?
    @ObservationIgnored private var isApplyingConfig = false

    public var themeID: String {
        didSet {
            if !isApplyingConfig { defaults.set(themeID, forKey: Keys.themeID) }
        }
    }

    public var colorOverrides: AimConfig.Colors

    public var fontFamily: String {
        didSet {
            if !isApplyingConfig { defaults.set(fontFamily, forKey: Keys.fontFamily) }
        }
    }

    public var fontSize: Double {
        didSet {
            let clamped = Self.clampFontSize(fontSize)
            if clamped != fontSize {
                fontSize = clamped
                return
            }
            if !isApplyingConfig { defaults.set(fontSize, forKey: Keys.fontSize) }
        }
    }

    public var lineHeight: Double
    public var padding: Double {
        didSet {
            let clamped = min(24, max(0, padding.rounded()))
            if clamped != padding {
                padding = clamped
                return
            }
            if !isApplyingConfig { defaults.set(padding, forKey: Keys.padding) }
        }
    }
    public var opacity: Double {
        didSet {
            let clamped = Self.clampOpacity(opacity)
            if clamped != opacity {
                opacity = clamped
                return
            }
            if !isApplyingConfig { defaults.set(opacity, forKey: Keys.opacity) }
        }
    }
    public var backgroundBlur: Bool {
        didSet {
            if !isApplyingConfig { defaults.set(backgroundBlur, forKey: Keys.backgroundBlur) }
        }
    }
    public var quitOnLastWindowClose: Bool
    public var copyOnSelect: Bool
    public var optionAsAlt: AimOptionAsAlt
    public var macosEditingShortcuts: Bool
    public var keybindings: AimConfig.Keybindings

    public var cursorStyle: TerminalCursorStyle {
        didSet {
            if !isApplyingConfig { defaults.set(cursorStyle.rawValue, forKey: Keys.cursorStyle) }
        }
    }

    public var cursorBlink: Bool {
        didSet {
            if !isApplyingConfig { defaults.set(cursorBlink, forKey: Keys.cursorBlink) }
        }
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

    public var foldedSessionIDs: Set<String> {
        didSet { defaults.set(Array(foldedSessionIDs).sorted(), forKey: Keys.foldedSessionIDs) }
    }

    public init(
        defaults: UserDefaults = .standard,
        configURL: URL = AimConfig.resolvePath(),
        watchConfig: Bool = false
    ) {
        self.defaults = defaults
        self.configURL = configURL

        let loaded = AimConfig.load(from: configURL)
        self.config = loaded.config
        self.configWarnings = loaded.warnings
        self.configFileExisted = loaded.fileExisted
        Self.logWarnings(loaded.warnings)

        if loaded.fileExisted {
            self.themeID = loaded.config.colors.preset
            self.colorOverrides = loaded.config.colors
            self.fontFamily = loaded.config.font.family
            self.fontSize = Self.clampFontSize(loaded.config.font.size)
            self.cursorStyle = Self.cursorStyle(from: loaded.config.terminal.cursorStyle)
            self.cursorBlink = loaded.config.terminal.cursorBlink
        } else {
            self.themeID = defaults.string(forKey: Keys.themeID) ?? ThemeCatalog.defaultThemeID
            self.colorOverrides = AimConfig.Colors(preset: ThemeCatalog.defaultThemeID)
            self.fontFamily = defaults.string(forKey: Keys.fontFamily) ?? loaded.config.font.family
            let storedSize = defaults.double(forKey: Keys.fontSize)
            self.fontSize = storedSize > 0
                ? Self.clampFontSize(storedSize)
                : Self.clampFontSize(loaded.config.font.size)
            if let rawCursor = defaults.string(forKey: Keys.cursorStyle),
               let parsed = TerminalCursorStyle(rawValue: rawCursor) {
                self.cursorStyle = parsed
            } else {
                self.cursorStyle = Self.cursorStyle(from: loaded.config.terminal.cursorStyle)
            }
            self.cursorBlink = defaults.object(forKey: Keys.cursorBlink) as? Bool
                ?? loaded.config.terminal.cursorBlink
        }

        self.lineHeight = loaded.config.font.lineHeight
        if loaded.fileExisted {
            self.padding = loaded.config.window.padding
        } else if let storedPad = defaults.object(forKey: Keys.padding) as? Double {
            self.padding = min(24, max(0, storedPad))
        } else {
            self.padding = loaded.config.window.padding
        }
        if loaded.fileExisted {
            self.opacity = Self.clampOpacity(loaded.config.window.opacity)
            self.backgroundBlur = loaded.config.window.backgroundBlur
        } else {
            if let storedOpacity = defaults.object(forKey: Keys.opacity) as? Double {
                self.opacity = Self.clampOpacity(storedOpacity)
            } else {
                self.opacity = Self.clampOpacity(loaded.config.window.opacity)
            }
            self.backgroundBlur = defaults.object(forKey: Keys.backgroundBlur) as? Bool
                ?? loaded.config.window.backgroundBlur
        }
        self.quitOnLastWindowClose = loaded.config.window.quitOnLastWindowClose
        self.copyOnSelect = loaded.config.terminal.copyOnSelect
        self.optionAsAlt = loaded.config.terminal.optionAsAlt
        self.macosEditingShortcuts = loaded.config.terminal.macosEditingShortcuts
        self.keybindings = loaded.config.keybindings

        self.showBusyIndicators = defaults.object(forKey: Keys.showBusyIndicators) as? Bool ?? true
        self.showPaneHeaders = defaults.object(forKey: Keys.showPaneHeaders) as? Bool ?? true
        self.closeOnCleanExit = defaults.object(forKey: Keys.closeOnCleanExit) as? Bool ?? true
        self.foldedSessionIDs = Set(defaults.stringArray(forKey: Keys.foldedSessionIDs) ?? [])

        if watchConfig {
            startWatchingConfig()
        }
    }

    public var theme: AppTheme {
        let base = ThemeCatalog.theme(id: themeID)
        // Apply explicit color overrides only when using the config's preset.
        if themeID == colorOverrides.preset {
            return base.applying(overrides: colorOverrides)
        }
        return base
    }

    public var terminalAppearance: TerminalAppearance {
        theme.terminalAppearance(
            fontSize: fontSize,
            fontFamily: fontFamily,
            cursorStyle: cursorStyle,
            cursorBlink: cursorBlink,
            copyOnSelect: copyOnSelect,
            optionAsAlt: optionAsAlt.renderCode,
            macosEditingShortcuts: macosEditingShortcuts,
            backgroundOpacity: opacity
        )
    }

    /// Starts watching `configURL`'s parent directory for live reloads.
    public func startWatchingConfig() {
        let watcher = AimConfigWatcher(configURL: configURL) { [weak self] in
            self?.reloadConfig()
        }
        self.watcher = watcher
        watcher.start()
    }

    /// Stops watching `config.toml`.
    public func stopWatchingConfig() {
        watcher?.stop()
        watcher = nil
    }

    /// Reloads `config.toml` from disk, preserving the previous valid config on
    /// syntax errors and applying every updated knob live.
    @discardableResult
    public func reloadConfig() -> AimConfigLoadResult {
        let result = AimConfig.load(from: configURL, fallback: config)
        configWarnings = result.warnings
        configFileExisted = result.fileExisted
        Self.logWarnings(result.warnings)
        guard result.succeeded else { return result }

        config = result.config
        if result.fileExisted {
            isApplyingConfig = true
            themeID = result.config.colors.preset
            colorOverrides = result.config.colors
            fontFamily = result.config.font.family
            fontSize = Self.clampFontSize(result.config.font.size)
            lineHeight = result.config.font.lineHeight
            padding = result.config.window.padding
            opacity = Self.clampOpacity(result.config.window.opacity)
            backgroundBlur = result.config.window.backgroundBlur
            quitOnLastWindowClose = result.config.window.quitOnLastWindowClose
            cursorStyle = Self.cursorStyle(from: result.config.terminal.cursorStyle)
            cursorBlink = result.config.terminal.cursorBlink
            copyOnSelect = result.config.terminal.copyOnSelect
            optionAsAlt = result.config.terminal.optionAsAlt
            macosEditingShortcuts = result.config.terminal.macosEditingShortcuts
            keybindings = result.config.keybindings
            isApplyingConfig = false
        }
        return result
    }

    /// Ensures `~/.config/aim/config.toml` exists with the commented default
    /// template and restarts the watcher if the parent directory was just created.
    public func ensureConfigFileExists() {
        do {
            let created = try AimConfig.ensureTemplateExists(at: configURL)
            if created {
                configFileExisted = true
                watcher?.start()
            }
        } catch {
            let message = "aim config: could not create \(configURL.path): \(error.localizedDescription)"
            configWarnings = [message]
            fputs(message + "\n", stderr)
        }
    }

    /// Creates the default template if missing and opens `config.toml` in the
    /// user's default editor.
    public func openConfigInEditor() {
        ensureConfigFileExists()
        NSWorkspace.shared.open(configURL)
    }

    public func isSessionFolded(_ session: SessionID) -> Bool {
        foldedSessionIDs.contains(session.rawValue)
    }

    public func toggleSessionFolded(_ session: SessionID) {
        if foldedSessionIDs.contains(session.rawValue) {
            foldedSessionIDs.remove(session.rawValue)
        } else {
            foldedSessionIDs.insert(session.rawValue)
        }
    }

    public func setSessionFolded(_ session: SessionID, folded: Bool) {
        if folded {
            foldedSessionIDs.insert(session.rawValue)
        } else {
            foldedSessionIDs.remove(session.rawValue)
        }
    }

    public func collapseAllSessions(_ ids: [SessionID]) {
        foldedSessionIDs = Set(ids.map(\.rawValue))
    }

    public func expandAllSessions() {
        foldedSessionIDs.removeAll()
    }

    public func increaseFontSize() {
        fontSize = Self.clampFontSize(fontSize + 1)
    }

    public func decreaseFontSize() {
        fontSize = Self.clampFontSize(fontSize - 1)
    }

    public func resetFontSize() {
        fontSize = Self.clampFontSize(config.font.size)
    }

    public func resetToDefaults() {
        themeID = ThemeCatalog.defaultThemeID
        colorOverrides = AimConfig.Colors(preset: ThemeCatalog.defaultThemeID)
        fontFamily = "SF Mono"
        fontSize = Self.defaultFontSize
        lineHeight = 1.15
        padding = AimConfig.Window().padding
        opacity = 1.0
        backgroundBlur = true
        quitOnLastWindowClose = true
        cursorStyle = .block
        cursorBlink = false
        copyOnSelect = false
        optionAsAlt = .left
        macosEditingShortcuts = true
        showBusyIndicators = true
        showPaneHeaders = true
        closeOnCleanExit = true
    }

    /// Monospaced font families installed on this Mac, sorted alphabetically.
    public static func availableMonospaceFamilies() -> [String] {
        let manager = NSFontManager.shared
        let families = manager.availableFontFamilies.filter { family in
            let font = manager.font(withFamily: family, traits: [], weight: 5, size: 13)
                ?? NSFont(name: family, size: 13)
            guard let font else { return false }
            return font.isFixedPitch || manager.traits(of: font).contains(.fixedPitchFontMask)
        }
        var unique = Set(families)
        unique.insert("SF Mono")
        return unique.sorted()
    }

    private static func cursorStyle(from style: AimCursorStyle) -> TerminalCursorStyle {
        switch style {
        case .block: .block
        case .bar: .bar
        case .underline: .underline
        }
    }

    public static func clampOpacity(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return min(1.0, max(0.0, value))
    }

    private static func clampFontSize(_ value: Double) -> Double {
        min(maxFontSize, max(minFontSize, value.rounded()))
    }

    private static func logWarnings(_ warnings: [String]) {
        for warning in warnings {
            fputs(warning + "\n", stderr)
        }
    }
}
