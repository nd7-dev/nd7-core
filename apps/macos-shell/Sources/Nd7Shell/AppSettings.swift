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
        static let cursorAnimation = "aim.settings.cursorAnimation"
        static let cursorAnimationDurationMs = "aim.settings.cursorAnimationDurationMs"
        static let cursorTrailLength = "aim.settings.cursorTrailLength"
        static let cursorAnimateTyping = "aim.settings.cursorAnimateTyping"
        static let showBusyIndicators = "aim.settings.showBusyIndicators"
        static let showPaneHeaders = "aim.settings.showPaneHeaders"
        static let closeOnCleanExit = "aim.settings.closeOnCleanExit"
        static let padding = "aim.settings.padding"
        static let opacity = "aim.settings.opacity"
        static let backgroundBlur = "aim.settings.backgroundBlur"
        static let blurRadius = "aim.settings.blurRadius"
        static let animationStyle = "aim.settings.animationStyle"
        static let showCpuStat = "aim.settings.stats.cpu"
        static let showRamStat = "aim.settings.stats.ram"
        static let showHeatStat = "aim.settings.stats.heat"
        static let showDiskStat = "aim.settings.stats.disk"
        static let statsIntervalSeconds = "aim.settings.stats.intervalSeconds"
        static let showMenuBarIcon = "aim.settings.menuBar.enabled"
        static let sessionRestore = "aim.settings.session.restore"
        static let sessionRestoreScrollback = "aim.settings.session.restoreScrollback"
        static let sessionRestoreAgents = "aim.settings.session.restoreAgents"
        static let sessionCheckpointIntervalSeconds = "aim.settings.session.checkpointIntervalSeconds"
        static let lastActiveWindowID = "aim.state.lastActiveWindowID"
        static let foldedSessionIDs = "aim.settings.foldedSessionIDs"
        static let foldedHostNames = "aim.settings.foldedHostNames"
    }

    public let configURL: URL
    public private(set) var config: AimConfig
    public private(set) var configWarnings: [String] = []
    public private(set) var configFileExisted: Bool = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let persistToConfigFile: Bool
    @ObservationIgnored private var watcher: AimConfigWatcher?
    @ObservationIgnored private var isApplyingConfig = false
    @ObservationIgnored private var baselineFontSize: Double
    @ObservationIgnored private var lastWrittenTOML: String?
    @ObservationIgnored private var pendingSaveTask: Task<Void, Never>?

    public var themeID: String {
        didSet {
            if !isApplyingConfig {
                defaults.set(themeID, forKey: Keys.themeID)
                syncAndScheduleConfigSave()
            }
        }
    }

    /// Ephemeral live-preview theme ID (e.g. while browsing `#` themes in the
    /// Command Palette). Never persisted to `UserDefaults` or `config.toml`.
    public var previewThemeID: String? = nil

    public var colorOverrides: AimConfig.Colors

    public var fontFamily: String {
        didSet {
            if !isApplyingConfig {
                defaults.set(fontFamily, forKey: Keys.fontFamily)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var fontSize: Double {
        didSet {
            let clamped = Self.clampFontSize(fontSize)
            if clamped != fontSize {
                fontSize = clamped
                return
            }
            if !isApplyingConfig {
                defaults.set(fontSize, forKey: Keys.fontSize)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var lineHeight: Double {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var fontLigatures: Bool {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var padding: Double {
        didSet {
            let clamped = min(24, max(0, padding.rounded()))
            if clamped != padding {
                padding = clamped
                return
            }
            if !isApplyingConfig {
                defaults.set(padding, forKey: Keys.padding)
                syncAndScheduleConfigSave()
            }
        }
    }
    public var opacity: Double {
        didSet {
            let clamped = Self.clampOpacity(opacity)
            if clamped != opacity {
                opacity = clamped
                return
            }
            if !isApplyingConfig {
                defaults.set(opacity, forKey: Keys.opacity)
                syncAndScheduleConfigSave()
            }
        }
    }
    public var backgroundBlur: Bool {
        didSet {
            if !isApplyingConfig {
                defaults.set(backgroundBlur, forKey: Keys.backgroundBlur)
                syncAndScheduleConfigSave()
            }
        }
    }
    public var blurRadius: Double {
        didSet {
            let clamped = Self.clampBlurRadius(blurRadius)
            if clamped != blurRadius {
                blurRadius = clamped
                return
            }
            if !isApplyingConfig {
                defaults.set(blurRadius, forKey: Keys.blurRadius)
                syncAndScheduleConfigSave()
            }
        }
    }
    public var animationStyle: AimAnimationStyle {
        didSet {
            if !isApplyingConfig {
                defaults.set(animationStyle.rawValue, forKey: Keys.animationStyle)
                syncAndScheduleConfigSave()
            }
        }
    }
    public var quitOnLastWindowClose: Bool {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var copyOnSelect: Bool {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var optionAsAlt: AimOptionAsAlt {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var macosEditingShortcuts: Bool {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var notificationsEnabled: Bool {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var notificationsSound: Bool {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var notificationsSoundName: String {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var notificationsSoundVolume: Double {
        didSet {
            let clamped = AimConfig.Notifications.clampVolume(notificationsSoundVolume)
            if clamped != notificationsSoundVolume {
                notificationsSoundVolume = clamped
                return
            }
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var notificationsSoundBlocked: String? {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var notificationsSoundDone: String? {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var notificationsDockBadge: Bool {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var notificationsOnBlocked: Bool {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var notificationsOnDone: Bool {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var notificationsOnOsc: Bool {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var notificationsWhenFocused: Bool {
        didSet {
            if !isApplyingConfig { syncAndScheduleConfigSave() }
        }
    }
    public var showMenuBarIcon: Bool {
        didSet {
            if !isApplyingConfig {
                defaults.set(showMenuBarIcon, forKey: Keys.showMenuBarIcon)
                syncAndScheduleConfigSave()
            }
            if oldValue != showMenuBarIcon {
                onMenuBarChanged?(showMenuBarIcon)
            }
        }
    }
    @ObservationIgnored public var onMenuBarChanged: ((Bool) -> Void)?
    public var sessionRestore: Bool {
        didSet {
            if !isApplyingConfig {
                defaults.set(sessionRestore, forKey: Keys.sessionRestore)
                syncAndScheduleConfigSave()
            }
        }
    }
    public var sessionRestoreScrollback: Bool {
        didSet {
            if !isApplyingConfig {
                defaults.set(sessionRestoreScrollback, forKey: Keys.sessionRestoreScrollback)
                syncAndScheduleConfigSave()
            }
        }
    }
    public var sessionRestoreAgents: Bool {
        didSet {
            if !isApplyingConfig {
                defaults.set(sessionRestoreAgents, forKey: Keys.sessionRestoreAgents)
                syncAndScheduleConfigSave()
            }
        }
    }
    public var sessionCheckpointIntervalSeconds: Int {
        didSet {
            let clamped = AimConfig.Session.clampCheckpointIntervalSeconds(
                sessionCheckpointIntervalSeconds
            )
            if clamped != sessionCheckpointIntervalSeconds {
                sessionCheckpointIntervalSeconds = clamped
                return
            }
            if !isApplyingConfig {
                defaults.set(
                    sessionCheckpointIntervalSeconds,
                    forKey: Keys.sessionCheckpointIntervalSeconds
                )
                syncAndScheduleConfigSave()
            }
        }
    }
    public var lastActiveWindowID: String? {
        didSet {
            if let lastActiveWindowID, !lastActiveWindowID.isEmpty {
                defaults.set(lastActiveWindowID, forKey: Keys.lastActiveWindowID)
            } else {
                defaults.removeObject(forKey: Keys.lastActiveWindowID)
            }
        }
    }
    public var sandboxConfig: AimConfig.Sandbox {
        didSet {
            if !isApplyingConfig {
                syncAndScheduleConfigSave()
            }
        }
    }
    public var launchers: [AimConfig.PaneLauncher] {
        didSet {
            if !isApplyingConfig {
                syncAndScheduleConfigSave()
            }
        }
    }
    public var keybindings: AimConfig.Keybindings {
        didSet {
            if !isApplyingConfig {
                syncAndScheduleConfigSave()
            }
        }
    }

    public var cursorStyle: TerminalCursorStyle {
        didSet {
            if !isApplyingConfig {
                defaults.set(cursorStyle.rawValue, forKey: Keys.cursorStyle)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var cursorBlink: Bool {
        didSet {
            if !isApplyingConfig {
                defaults.set(cursorBlink, forKey: Keys.cursorBlink)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var cursorAnimation: TerminalCursorAnimation {
        didSet {
            if !isApplyingConfig {
                defaults.set(cursorAnimation.rawValue, forKey: Keys.cursorAnimation)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var cursorAnimationDurationMs: Double {
        didSet {
            let clamped = Self.clampCursorAnimationDurationMs(cursorAnimationDurationMs)
            if clamped != cursorAnimationDurationMs {
                cursorAnimationDurationMs = clamped
                return
            }
            if !isApplyingConfig {
                defaults.set(cursorAnimationDurationMs, forKey: Keys.cursorAnimationDurationMs)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var cursorTrailLength: Double {
        didSet {
            let clamped = Self.clampCursorTrailLength(cursorTrailLength)
            if clamped != cursorTrailLength {
                cursorTrailLength = clamped
                return
            }
            if !isApplyingConfig {
                defaults.set(cursorTrailLength, forKey: Keys.cursorTrailLength)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var cursorAnimateTyping: Bool {
        didSet {
            if !isApplyingConfig {
                defaults.set(cursorAnimateTyping, forKey: Keys.cursorAnimateTyping)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var showBusyIndicators: Bool {
        didSet { defaults.set(showBusyIndicators, forKey: Keys.showBusyIndicators) }
    }

    public var showCpuStat: Bool {
        didSet {
            if !isApplyingConfig {
                defaults.set(showCpuStat, forKey: Keys.showCpuStat)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var showRamStat: Bool {
        didSet {
            if !isApplyingConfig {
                defaults.set(showRamStat, forKey: Keys.showRamStat)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var showHeatStat: Bool {
        didSet {
            if !isApplyingConfig {
                defaults.set(showHeatStat, forKey: Keys.showHeatStat)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var showDiskStat: Bool {
        didSet {
            if !isApplyingConfig {
                defaults.set(showDiskStat, forKey: Keys.showDiskStat)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var statsIntervalSeconds: Double {
        didSet {
            let clamped = AimConfig.Stats.clampInterval(statsIntervalSeconds)
            if clamped != statsIntervalSeconds {
                statsIntervalSeconds = clamped
                return
            }
            if !isApplyingConfig {
                defaults.set(statsIntervalSeconds, forKey: Keys.statsIntervalSeconds)
                syncAndScheduleConfigSave()
            }
        }
    }

    public var hasAnySystemStatEnabled: Bool {
        showCpuStat || showRamStat || showHeatStat || showDiskStat
    }

    public var statsConfig: AimConfig.Stats {
        AimConfig.Stats(
            cpu: showCpuStat,
            ram: showRamStat,
            heat: showHeatStat,
            disk: showDiskStat,
            intervalSeconds: statsIntervalSeconds
        )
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

    public var foldedHostNames: Set<String> {
        didSet { defaults.set(Array(foldedHostNames).sorted(), forKey: Keys.foldedHostNames) }
    }

    public init(
        defaults: UserDefaults = .standard,
        configURL: URL = AimConfig.resolvePath(),
        watchConfig: Bool = false,
        persistToConfigFile: Bool? = nil
    ) {
        self.defaults = defaults
        self.configURL = configURL
        self.persistToConfigFile = persistToConfigFile ?? watchConfig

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
            self.cursorAnimation = Self.cursorAnimation(from: loaded.config.terminal.cursorAnimation)
            self.cursorAnimationDurationMs = Self.clampCursorAnimationDurationMs(
                Double(loaded.config.terminal.cursorAnimationDurationMs)
            )
            self.cursorTrailLength = Self.clampCursorTrailLength(
                loaded.config.terminal.cursorTrailLength
            )
            self.cursorAnimateTyping = loaded.config.terminal.cursorAnimateTyping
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
            if let rawAnim = defaults.string(forKey: Keys.cursorAnimation),
               let parsedAnim = TerminalCursorAnimation(rawValue: rawAnim) {
                self.cursorAnimation = parsedAnim
            } else {
                self.cursorAnimation = Self.cursorAnimation(from: loaded.config.terminal.cursorAnimation)
            }
            if let storedDuration = defaults.object(forKey: Keys.cursorAnimationDurationMs) as? Double {
                self.cursorAnimationDurationMs = Self.clampCursorAnimationDurationMs(storedDuration)
            } else {
                self.cursorAnimationDurationMs = Self.clampCursorAnimationDurationMs(
                    Double(loaded.config.terminal.cursorAnimationDurationMs)
                )
            }
            if let storedTrail = defaults.object(forKey: Keys.cursorTrailLength) as? Double {
                self.cursorTrailLength = Self.clampCursorTrailLength(storedTrail)
            } else {
                self.cursorTrailLength = Self.clampCursorTrailLength(
                    loaded.config.terminal.cursorTrailLength
                )
            }
            self.cursorAnimateTyping = defaults.object(forKey: Keys.cursorAnimateTyping) as? Bool
                ?? loaded.config.terminal.cursorAnimateTyping
        }

        self.lineHeight = loaded.config.font.lineHeight
        self.fontLigatures = loaded.config.font.ligatures
        self.baselineFontSize = Self.clampFontSize(loaded.config.font.size)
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
            self.blurRadius = Self.clampBlurRadius(Double(loaded.config.window.blurRadius))
            self.animationStyle = loaded.config.window.animationStyle
        } else {
            if let storedOpacity = defaults.object(forKey: Keys.opacity) as? Double {
                self.opacity = Self.clampOpacity(storedOpacity)
            } else {
                self.opacity = Self.clampOpacity(loaded.config.window.opacity)
            }
            self.backgroundBlur = defaults.object(forKey: Keys.backgroundBlur) as? Bool
                ?? loaded.config.window.backgroundBlur
            if let storedBlur = defaults.object(forKey: Keys.blurRadius) as? Double {
                self.blurRadius = Self.clampBlurRadius(storedBlur)
            } else {
                self.blurRadius = Self.clampBlurRadius(Double(loaded.config.window.blurRadius))
            }
            if let rawAnim = defaults.string(forKey: Keys.animationStyle),
               let parsedAnim = AimAnimationStyle(rawValue: rawAnim) {
                self.animationStyle = parsedAnim
            } else {
                self.animationStyle = loaded.config.window.animationStyle
            }
        }
        self.quitOnLastWindowClose = loaded.config.window.quitOnLastWindowClose
        self.copyOnSelect = loaded.config.terminal.copyOnSelect
        self.optionAsAlt = loaded.config.terminal.optionAsAlt
        self.macosEditingShortcuts = loaded.config.terminal.macosEditingShortcuts
        self.notificationsEnabled = loaded.config.notifications.enabled
        self.notificationsSound = loaded.config.notifications.sound
        self.notificationsSoundName = loaded.config.notifications.soundName
        self.notificationsSoundVolume = AimConfig.Notifications.clampVolume(loaded.config.notifications.soundVolume)
        self.notificationsSoundBlocked = loaded.config.notifications.soundBlocked
        self.notificationsSoundDone = loaded.config.notifications.soundDone
        self.notificationsDockBadge = loaded.config.notifications.dockBadge
        self.notificationsOnBlocked = loaded.config.notifications.onBlocked
        self.notificationsOnDone = loaded.config.notifications.onDone
        self.notificationsOnOsc = loaded.config.notifications.onOsc
        self.notificationsWhenFocused = loaded.config.notifications.whenFocused
        if loaded.fileExisted {
            self.showMenuBarIcon = loaded.config.menuBar.enabled
            self.sessionRestore = loaded.config.session.restore
            self.sessionRestoreScrollback = loaded.config.session.restoreScrollback
            self.sessionRestoreAgents = loaded.config.session.restoreAgents
            self.sessionCheckpointIntervalSeconds = AimConfig.Session.clampCheckpointIntervalSeconds(
                loaded.config.session.checkpointIntervalSeconds
            )
        } else {
            self.showMenuBarIcon = defaults.object(forKey: Keys.showMenuBarIcon) as? Bool
                ?? loaded.config.menuBar.enabled
            self.sessionRestore = defaults.object(forKey: Keys.sessionRestore) as? Bool
                ?? loaded.config.session.restore
            self.sessionRestoreScrollback = defaults.object(forKey: Keys.sessionRestoreScrollback) as? Bool
                ?? loaded.config.session.restoreScrollback
            self.sessionRestoreAgents = defaults.object(forKey: Keys.sessionRestoreAgents) as? Bool
                ?? loaded.config.session.restoreAgents
            if let storedInterval = defaults.object(forKey: Keys.sessionCheckpointIntervalSeconds) as? Int {
                self.sessionCheckpointIntervalSeconds = AimConfig.Session.clampCheckpointIntervalSeconds(
                    storedInterval
                )
            } else {
                self.sessionCheckpointIntervalSeconds = AimConfig.Session.clampCheckpointIntervalSeconds(
                    loaded.config.session.checkpointIntervalSeconds
                )
            }
        }
        self.lastActiveWindowID = defaults.string(forKey: Keys.lastActiveWindowID)
        self.sandboxConfig = loaded.config.sandbox
        self.launchers = loaded.config.launchers
        self.keybindings = loaded.config.keybindings

        self.showBusyIndicators = defaults.object(forKey: Keys.showBusyIndicators) as? Bool ?? true
        if loaded.fileExisted {
            self.showCpuStat = loaded.config.stats.cpu
            self.showRamStat = loaded.config.stats.ram
            self.showHeatStat = loaded.config.stats.heat
            self.showDiskStat = loaded.config.stats.disk
            self.statsIntervalSeconds = AimConfig.Stats.clampInterval(loaded.config.stats.intervalSeconds)
        } else {
            self.showCpuStat = defaults.object(forKey: Keys.showCpuStat) as? Bool ?? loaded.config.stats.cpu
            self.showRamStat = defaults.object(forKey: Keys.showRamStat) as? Bool ?? loaded.config.stats.ram
            self.showHeatStat = defaults.object(forKey: Keys.showHeatStat) as? Bool ?? loaded.config.stats.heat
            self.showDiskStat = defaults.object(forKey: Keys.showDiskStat) as? Bool ?? loaded.config.stats.disk
            if let storedInterval = defaults.object(forKey: Keys.statsIntervalSeconds) as? Double {
                self.statsIntervalSeconds = AimConfig.Stats.clampInterval(storedInterval)
            } else {
                self.statsIntervalSeconds = AimConfig.Stats.clampInterval(loaded.config.stats.intervalSeconds)
            }
        }
        self.showPaneHeaders = defaults.object(forKey: Keys.showPaneHeaders) as? Bool ?? true
        self.closeOnCleanExit = defaults.object(forKey: Keys.closeOnCleanExit) as? Bool ?? true
        self.foldedSessionIDs = Set(defaults.stringArray(forKey: Keys.foldedSessionIDs) ?? [])
        self.foldedHostNames = Set(defaults.stringArray(forKey: Keys.foldedHostNames) ?? [])

        if watchConfig {
            startWatchingConfig()
        }
    }

    isolated deinit {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        watcher?.stop()
        watcher = nil
    }

    public var theme: AppTheme {
        let activeID = previewThemeID ?? themeID
        let base = ThemeCatalog.theme(id: activeID)
        // Apply explicit color overrides only when using the config's preset.
        if activeID == colorOverrides.preset {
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
            cursorAnimation: cursorAnimation,
            cursorAnimationDurationMs: cursorAnimationDurationMs,
            cursorTrailLength: cursorTrailLength,
            cursorAnimateTyping: cursorAnimateTyping,
            copyOnSelect: copyOnSelect,
            optionAsAlt: optionAsAlt.renderCode,
            macosEditingShortcuts: macosEditingShortcuts,
            ligatures: fontLigatures,
            backgroundOpacity: opacity
        )
    }

    /// Starts watching `configURL`'s parent directory for live reloads.
    public func startWatchingConfig() {
        stopWatchingConfig()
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
        if let lastWrittenTOML,
           let diskText = try? String(contentsOf: configURL, encoding: .utf8),
           diskText == lastWrittenTOML
        {
            return AimConfigLoadResult(
                config: config, warnings: configWarnings, fileExisted: true, succeeded: true
            )
        }
        let result = AimConfig.load(from: configURL, fallback: config)
        configWarnings = result.warnings
        configFileExisted = result.fileExisted
        Self.logWarnings(result.warnings)
        guard result.succeeded else { return result }

        lastWrittenTOML = nil
        config = result.config
        if result.fileExisted {
            baselineFontSize = Self.clampFontSize(result.config.font.size)
            isApplyingConfig = true
            themeID = result.config.colors.preset
            colorOverrides = result.config.colors
            fontFamily = result.config.font.family
            fontSize = Self.clampFontSize(result.config.font.size)
            lineHeight = result.config.font.lineHeight
            fontLigatures = result.config.font.ligatures
            padding = result.config.window.padding
            opacity = Self.clampOpacity(result.config.window.opacity)
            backgroundBlur = result.config.window.backgroundBlur
            blurRadius = Self.clampBlurRadius(Double(result.config.window.blurRadius))
            animationStyle = result.config.window.animationStyle
            quitOnLastWindowClose = result.config.window.quitOnLastWindowClose
            cursorStyle = Self.cursorStyle(from: result.config.terminal.cursorStyle)
            cursorBlink = result.config.terminal.cursorBlink
            cursorAnimation = Self.cursorAnimation(from: result.config.terminal.cursorAnimation)
            cursorAnimationDurationMs = Self.clampCursorAnimationDurationMs(
                Double(result.config.terminal.cursorAnimationDurationMs)
            )
            cursorTrailLength = Self.clampCursorTrailLength(
                result.config.terminal.cursorTrailLength
            )
            cursorAnimateTyping = result.config.terminal.cursorAnimateTyping
            copyOnSelect = result.config.terminal.copyOnSelect
            optionAsAlt = result.config.terminal.optionAsAlt
            macosEditingShortcuts = result.config.terminal.macosEditingShortcuts
            showCpuStat = result.config.stats.cpu
            showRamStat = result.config.stats.ram
            showHeatStat = result.config.stats.heat
            showDiskStat = result.config.stats.disk
            statsIntervalSeconds = AimConfig.Stats.clampInterval(result.config.stats.intervalSeconds)
            notificationsEnabled = result.config.notifications.enabled
            notificationsSound = result.config.notifications.sound
            notificationsSoundName = result.config.notifications.soundName
            notificationsSoundVolume = AimConfig.Notifications.clampVolume(result.config.notifications.soundVolume)
            notificationsSoundBlocked = result.config.notifications.soundBlocked
            notificationsSoundDone = result.config.notifications.soundDone
            notificationsDockBadge = result.config.notifications.dockBadge
            notificationsOnBlocked = result.config.notifications.onBlocked
            notificationsOnDone = result.config.notifications.onDone
            notificationsOnOsc = result.config.notifications.onOsc
            notificationsWhenFocused = result.config.notifications.whenFocused
            showMenuBarIcon = result.config.menuBar.enabled
            sessionRestore = result.config.session.restore
            sessionRestoreScrollback = result.config.session.restoreScrollback
            sessionRestoreAgents = result.config.session.restoreAgents
            sessionCheckpointIntervalSeconds = AimConfig.Session.clampCheckpointIntervalSeconds(
                result.config.session.checkpointIntervalSeconds
            )
            sandboxConfig = result.config.sandbox
            launchers = result.config.launchers
            keybindings = result.config.keybindings
            isApplyingConfig = false
        }
        return result
    }

    /// Writes any pending UI preference changes straight into `config.toml`
    /// immediately (preserving user comments and unrelated keys).
    public func persistConfigNow() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        syncConfigFromLiveProperties()
        guard persistToConfigFile else { return }
        do {
            let written = try AimConfig.save(config, to: configURL)
            lastWrittenTOML = written
            let wasMissing = !configFileExisted
            configFileExisted = true
            if wasMissing {
                watcher?.start()
            }
        } catch {
            let message = "aim config: could not save \(configURL.path): \(error.localizedDescription)"
            configWarnings = [message]
            fputs(message + "\n", stderr)
        }
    }

    private func syncConfigFromLiveProperties() {
        config.colors.preset = themeID
        config.font.family = fontFamily
        config.font.size = fontSize
        config.font.lineHeight = lineHeight
        config.font.ligatures = fontLigatures
        config.window.padding = padding
        config.window.opacity = opacity
        config.window.backgroundBlur = backgroundBlur
        config.window.blurRadius = Int(blurRadius.rounded())
        config.window.animationStyle = animationStyle
        config.window.quitOnLastWindowClose = quitOnLastWindowClose
        config.terminal.cursorStyle = Self.aimCursorStyle(from: cursorStyle)
        config.terminal.cursorBlink = cursorBlink
        config.terminal.cursorAnimation = Self.aimCursorAnimation(from: cursorAnimation)
        config.terminal.cursorAnimationDurationMs = Int(cursorAnimationDurationMs.rounded())
        config.terminal.cursorTrailLength = Self.clampCursorTrailLength(cursorTrailLength)
        config.terminal.cursorAnimateTyping = cursorAnimateTyping
        config.terminal.copyOnSelect = copyOnSelect
        config.terminal.optionAsAlt = optionAsAlt
        config.terminal.macosEditingShortcuts = macosEditingShortcuts
        config.stats.cpu = showCpuStat
        config.stats.ram = showRamStat
        config.stats.heat = showHeatStat
        config.stats.disk = showDiskStat
        config.stats.intervalSeconds = AimConfig.Stats.clampInterval(statsIntervalSeconds)
        config.notifications.enabled = notificationsEnabled
        config.notifications.sound = notificationsSound
        config.notifications.soundName = notificationsSoundName
        config.notifications.soundVolume = AimConfig.Notifications.clampVolume(notificationsSoundVolume)
        config.notifications.soundBlocked = notificationsSoundBlocked
        config.notifications.soundDone = notificationsSoundDone
        config.notifications.dockBadge = notificationsDockBadge
        config.notifications.onBlocked = notificationsOnBlocked
        config.notifications.onDone = notificationsOnDone
        config.notifications.onOsc = notificationsOnOsc
        config.notifications.whenFocused = notificationsWhenFocused
        config.menuBar.enabled = showMenuBarIcon
        config.session.restore = sessionRestore
        config.session.restoreScrollback = sessionRestoreScrollback
        config.session.restoreAgents = sessionRestoreAgents
        config.session.checkpointIntervalSeconds = AimConfig.Session.clampCheckpointIntervalSeconds(
            sessionCheckpointIntervalSeconds
        )
        config.sandbox = sandboxConfig
        config.launchers = launchers
        config.keybindings = keybindings
    }

    private func syncAndScheduleConfigSave() {
        syncConfigFromLiveProperties()
        guard persistToConfigFile else { return }
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.persistConfigNow()
        }
    }

    /// Ensures `~/.config/aim/config.toml` exists with the commented default
    /// template updated with live preferences, and restarts the watcher if the
    /// parent directory was just created.
    public func ensureConfigFileExists() {
        guard !FileManager.default.fileExists(atPath: configURL.path) else { return }
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        syncConfigFromLiveProperties()
        do {
            let written = try AimConfig.save(config, to: configURL)
            lastWrittenTOML = written
            configFileExisted = true
            watcher?.start()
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

    public func isHostFolded(_ hostName: String) -> Bool {
        foldedHostNames.contains(hostName)
    }

    public func toggleHostFolded(_ hostName: String) {
        if foldedHostNames.contains(hostName) {
            foldedHostNames.remove(hostName)
        } else {
            foldedHostNames.insert(hostName)
        }
    }

    public func setHostFolded(_ hostName: String, folded: Bool) {
        if folded {
            foldedHostNames.insert(hostName)
        } else {
            foldedHostNames.remove(hostName)
        }
    }

    public func increaseFontSize() {
        fontSize = Self.clampFontSize(fontSize + 1)
    }

    public func decreaseFontSize() {
        fontSize = Self.clampFontSize(fontSize - 1)
    }

    public func resetFontSize() {
        fontSize = Self.clampFontSize(baselineFontSize)
    }

    public func resetToDefaults() {
        isApplyingConfig = true
        themeID = ThemeCatalog.defaultThemeID
        colorOverrides = AimConfig.Colors(preset: ThemeCatalog.defaultThemeID)
        fontFamily = "SF Mono"
        baselineFontSize = Self.defaultFontSize
        fontSize = Self.defaultFontSize
        lineHeight = 1.15
        fontLigatures = true
        padding = AimConfig.Window().padding
        opacity = 1.0
        backgroundBlur = true
        blurRadius = 20
        animationStyle = .snappy
        quitOnLastWindowClose = true
        cursorStyle = .block
        cursorBlink = false
        cursorAnimation = .glide
        cursorAnimationDurationMs = Double(AimConfig.Terminal.defaultCursorAnimationDurationMs)
        cursorTrailLength = AimConfig.Terminal.defaultCursorTrailLength
        cursorAnimateTyping = true
        copyOnSelect = false
        optionAsAlt = .left
        macosEditingShortcuts = true
        notificationsEnabled = true
        notificationsSound = true
        notificationsSoundName = AimConfig.Notifications.defaultSoundName
        notificationsSoundVolume = AimConfig.Notifications.defaultSoundVolume
        notificationsSoundBlocked = nil
        notificationsSoundDone = nil
        notificationsDockBadge = true
        notificationsOnBlocked = true
        notificationsOnDone = true
        notificationsOnOsc = true
        notificationsWhenFocused = false
        showMenuBarIcon = true
        sessionRestore = true
        sessionRestoreScrollback = true
        sessionRestoreAgents = true
        sessionCheckpointIntervalSeconds = AimConfig.Session.defaultCheckpointIntervalSeconds
        sandboxConfig = AimConfig.Sandbox()
        launchers = AimConfig.PaneLauncher.builtInDefaults
        keybindings = AimConfig.Keybindings()
        showBusyIndicators = true
        showCpuStat = true
        showRamStat = true
        showHeatStat = true
        showDiskStat = true
        statsIntervalSeconds = AimConfig.Stats.defaultIntervalSeconds
        showPaneHeaders = true
        closeOnCleanExit = true
        isApplyingConfig = false
        defaults.set(themeID, forKey: Keys.themeID)
        defaults.set(fontFamily, forKey: Keys.fontFamily)
        defaults.set(fontSize, forKey: Keys.fontSize)
        defaults.set(padding, forKey: Keys.padding)
        defaults.set(opacity, forKey: Keys.opacity)
        defaults.set(backgroundBlur, forKey: Keys.backgroundBlur)
        defaults.set(blurRadius, forKey: Keys.blurRadius)
        defaults.set(animationStyle.rawValue, forKey: Keys.animationStyle)
        defaults.set(cursorStyle.rawValue, forKey: Keys.cursorStyle)
        defaults.set(cursorBlink, forKey: Keys.cursorBlink)
        defaults.set(cursorAnimation.rawValue, forKey: Keys.cursorAnimation)
        defaults.set(cursorAnimationDurationMs, forKey: Keys.cursorAnimationDurationMs)
        defaults.set(cursorTrailLength, forKey: Keys.cursorTrailLength)
        defaults.set(cursorAnimateTyping, forKey: Keys.cursorAnimateTyping)
        defaults.set(showCpuStat, forKey: Keys.showCpuStat)
        defaults.set(showRamStat, forKey: Keys.showRamStat)
        defaults.set(showHeatStat, forKey: Keys.showHeatStat)
        defaults.set(showDiskStat, forKey: Keys.showDiskStat)
        defaults.set(statsIntervalSeconds, forKey: Keys.statsIntervalSeconds)
        defaults.set(showMenuBarIcon, forKey: Keys.showMenuBarIcon)
        defaults.set(sessionRestore, forKey: Keys.sessionRestore)
        defaults.set(sessionRestoreScrollback, forKey: Keys.sessionRestoreScrollback)
        defaults.set(sessionRestoreAgents, forKey: Keys.sessionRestoreAgents)
        defaults.set(sessionCheckpointIntervalSeconds, forKey: Keys.sessionCheckpointIntervalSeconds)
        persistConfigNow()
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

    private static func aimCursorStyle(from style: TerminalCursorStyle) -> AimCursorStyle {
        switch style {
        case .block: .block
        case .bar: .bar
        case .underline: .underline
        }
    }

    private static func cursorAnimation(from anim: AimCursorAnimation) -> TerminalCursorAnimation {
        switch anim {
        case .off: .off
        case .glide: .glide
        case .smear: .smear
        case .comet: .comet
        }
    }

    private static func aimCursorAnimation(from anim: TerminalCursorAnimation) -> AimCursorAnimation {
        switch anim {
        case .off: .off
        case .glide: .glide
        case .smear: .smear
        case .comet: .comet
        }
    }

    public static func clampCursorAnimationDurationMs(_ value: Double) -> Double {
        guard value.isFinite else { return Double(AimConfig.Terminal.defaultCursorAnimationDurationMs) }
        return min(
            Double(AimConfig.Terminal.maxCursorAnimationDurationMs),
            max(Double(AimConfig.Terminal.minCursorAnimationDurationMs), value.rounded())
        )
    }

    public static func clampCursorTrailLength(_ value: Double) -> Double {
        AimConfig.Terminal.clampCursorTrailLength(value)
    }

    public static func clampOpacity(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return min(1.0, max(0.0, value))
    }

    public static func clampBlurRadius(_ value: Double) -> Double {
        guard value.isFinite else { return 20 }
        return min(100, max(0, value.rounded()))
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
