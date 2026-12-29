import AppKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

import Nd7CoreModel
import Nd7TerminalSurface

/// Sections shown in the ND7 Settings window sidebar.
public enum SettingsSection: String, CaseIterable, Identifiable, Sendable {
    case general
    case interface
    case themes
    case terminal
    case sandbox
    case remoteHosts
    case notifications
    case shortcuts

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: "General"
        case .interface: "Interface"
        case .themes: "Themes"
        case .terminal: "Terminal"
        case .sandbox: "Sandbox & Agents"
        case .remoteHosts: "Remote Hosts"
        case .notifications: "Notifications"
        case .shortcuts: "Shortcuts"
        }
    }

    public var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .interface: "macwindow"
        case .themes: "paintpalette.fill"
        case .terminal: "terminal.fill"
        case .sandbox: "shield.lefthalf.filled"
        case .remoteHosts: "network"
        case .notifications: "bell.badge.fill"
        case .shortcuts: "command"
        }
    }

    public var tint: Color {
        switch self {
        case .general: .gray
        case .interface: .indigo
        case .themes: .purple
        case .terminal: .teal
        case .sandbox: .green
        case .remoteHosts: .cyan
        case .notifications: .red
        case .shortcuts: .orange
        }
    }

    var searchKeywords: String {
        switch self {
        case .general: "general exit close shell process reset defaults updates sparkle check version onboarding welcome setup doctor session restore persistence snapshot daemon restart"
        case .interface: "interface sidebar busy dots headers spacing chrome stats htop cpu ram memory heat temperature disk"
        case .themes: "themes colors palette dark light rex appearance"
        case .terminal: "terminal font typography size cursor block underline bar blink smooth animation glide smear warp comet trail motion"
        case .sandbox: "sandbox seatbelt shield agents launchers claude claudep agy antigravity codex opencode gemini env policy network ssh keychain workspace"
        case .remoteHosts: "remote hosts ssh roam quic tailscale autoconnect add edit remove hide restore hosts.toml"
        case .notifications: "notifications alerts sound dock badge claude agent blocked done osc 9 777"
        case .shortcuts: "shortcuts keys keybindings split zoom switcher"
        }
    }
}

/// Filters settings sections for the sidebar search box.
public func filterSettingsSections(query: String) -> [SettingsSection] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !trimmed.isEmpty else { return SettingsSection.allCases }
    return SettingsSection.allCases.filter {
        $0.title.lowercased().contains(trimmed) || $0.searchKeywords.contains(trimmed)
    }
}

/// Observable selection state shared between `SettingsWindowController` and
/// `SettingsRootView` so Quick Actions can jump straight to any settings tab.
@Observable
@MainActor
private final class SettingsNavigation {
    var section: SettingsSection = .themes
}

/// Dedicated Settings window (`⌘,`) modeled on Rex's Settings UI.
@MainActor
public final class SettingsWindowController: NSWindowController {
    private let settings: AppSettings
    private let navigation = SettingsNavigation()

    public init(
        settings: AppSettings,
        backend: (any Nd7Backend)? = nil,
        updater: AimUpdater? = nil,
        onSendTestNotification: (@MainActor () -> Void)? = nil,
        onOpenOnboarding: (@MainActor () -> Void)? = nil,
        onRestartDaemon: (@MainActor () -> Void)? = nil,
        onSaveSnapshot: (@MainActor () -> Void)? = nil
    ) {
        self.settings = settings
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "\(AimBrand.productName) Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 680, height: 480)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)

        let root = SettingsRootView(
            settings: settings,
            backend: backend,
            updater: updater,
            navigation: navigation,
            onSendTestNotification: onSendTestNotification,
            onOpenOnboarding: onOpenOnboarding,
            onRestartDaemon: onRestartDaemon,
            onSaveSnapshot: onSaveSnapshot
        )
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 780, height: 560))
        followAppearance()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("SettingsWindowController is created in code, never from a nib")
    }

    /// Switches the Settings window directly to `section`.
    public func selectSection(_ section: SettingsSection) {
        navigation.section = section
    }

    /// Closes the Settings window when the user presses `⌘W`.
    @objc public func closePaneAction(_ sender: Any?) {
        window?.performClose(sender)
    }

    private func followAppearance() {
        withObservationTracking {
            let appearanceName: NSAppearance.Name = settings.theme.isDark ? .darkAqua : .aqua
            window?.appearance = NSAppearance(named: appearanceName)
            window?.backgroundColor = settings.theme.windowBackgroundNSColor
        } onChange: { [weak self] in
            Task { @MainActor in self?.followAppearance() }
        }
    }
}

// MARK: - SwiftUI Settings UI

private struct SettingsRootView: View {
    @Bindable var settings: AppSettings
    let backend: (any Nd7Backend)?
    let updater: AimUpdater?
    @Bindable var navigation: SettingsNavigation
    let onSendTestNotification: (@MainActor () -> Void)?
    let onOpenOnboarding: (@MainActor () -> Void)?
    let onRestartDaemon: (@MainActor () -> Void)?
    let onSaveSnapshot: (@MainActor () -> Void)?
    @State private var searchQuery = ""

    private var visibleSections: [SettingsSection] {
        filterSettingsSections(query: searchQuery)
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    TextField("Search Settings", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(.primary.opacity(0.07), in: .rect(cornerRadius: 8, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.top, 8)

                List(visibleSections, selection: $navigation.section) { section in
                    HStack(spacing: 9) {
                        Image(systemName: section.symbol)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(section.tint.gradient, in: .rect(cornerRadius: 6, style: .continuous))
                        Text(section.title)
                            .font(.system(size: 13, weight: .medium))
                    }
                    .padding(.vertical, 2)
                    .tag(section)
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            }
            .background(settings.theme.sidebarBackgroundColor)
            .navigationSplitViewColumnWidth(min: 195, ideal: 215, max: 250)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(navigation.section.title)
                        .font(.system(size: 20, weight: .semibold))

                    switch navigation.section {
                    case .general:
                        GeneralSettingsPane(
                            settings: settings,
                            updater: updater,
                            onOpenOnboarding: onOpenOnboarding,
                            onRestartDaemon: onRestartDaemon,
                            onSaveSnapshot: onSaveSnapshot
                        )
                    case .interface:
                        InterfaceSettingsPane(settings: settings)
                    case .themes:
                        ThemesSettingsPane(settings: settings)
                    case .terminal:
                        TerminalSettingsPane(settings: settings)
                    case .sandbox:
                        SandboxSettingsPane(settings: settings)
                    case .remoteHosts:
                        RemoteHostsSettingsPane(backend: backend)
                    case .notifications:
                        NotificationsSettingsPane(
                            settings: settings,
                            onSendTest: onSendTestNotification
                        )
                    case .shortcuts:
                        ShortcutsSettingsPane(settings: settings)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 20)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(settings.theme.backgroundColor.opacity(settings.theme.isDark ? 0.45 : 0.25))
        }
        .onChange(of: searchQuery) { _, _ in
            if !visibleSections.contains(navigation.section), let first = visibleSections.first {
                navigation.section = first
            }
        }
    }
}

private struct GeneralSettingsPane: View {
    @Bindable var settings: AppSettings
    let updater: AimUpdater?
    let onOpenOnboarding: (@MainActor () -> Void)?
    let onRestartDaemon: (@MainActor () -> Void)?
    let onSaveSnapshot: (@MainActor () -> Void)?

    var body: some View {
        SettingsCard(title: "Updates & Setup") {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(AimBrand.productName) \(updater?.currentVersionDisplay ?? AimUpdater.formatVersion())")
                        .font(.system(size: 13, weight: .medium))
                    Text("Signed updates delivered via Sparkle from nd7.dev/aim/appcast.xml.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Check for Updates…") {
                    updater?.checkForUpdates()
                }
                .disabled(updater == nil)
            }

            if let updater {
                Divider().opacity(0.25)
                SettingsToggleRow(
                    title: "Automatically check for updates",
                    subtitle: "Periodically check for new signed Aim releases in the background.",
                    isOn: Binding(
                        get: { updater.automaticallyChecksForUpdates },
                        set: { updater.automaticallyChecksForUpdates = $0 }
                    )
                )
            }

            if let onOpenOnboarding {
                Divider().opacity(0.25)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Guided Welcome & Agent Setup")
                            .font(.system(size: 13, weight: .medium))
                        Text("Re-run agent auto-detection, 1-click CLI, MCP & Aim skill wiring, and appearance setup.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Open Setup…") {
                        onOpenOnboarding()
                    }
                }
            }
        }

        SettingsCard(title: "Session Restore") {
            SettingsToggleRow(
                title: "Restore sessions across daemon restarts and reboots",
                subtitle: "Automatically save and restore sessions, split layouts, and working directories when aimd restarts or upgrades.",
                isOn: $settings.sessionRestore
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Restore terminal scrollback history",
                subtitle: "Silently pre-hydrate recent terminal output into reopened panes.",
                isOn: $settings.sessionRestoreScrollback
            )
            .disabled(!settings.sessionRestore)
            .opacity(settings.sessionRestore ? 1.0 : 0.5)
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Auto-resume coding agents",
                subtitle: "Resume Claude, Codex, Gemini, OpenCode, and Antigravity sessions automatically inside their original sandbox.",
                isOn: $settings.sessionRestoreAgents
            )
            .disabled(!settings.sessionRestore)
            .opacity(settings.sessionRestore ? 1.0 : 0.5)

            if onSaveSnapshot != nil || onRestartDaemon != nil {
                Divider().opacity(0.25)
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Daemon Actions")
                            .font(.system(size: 13, weight: .medium))
                        Text("Changes to [session] apply on the next daemon restart or checkpoint.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let onSaveSnapshot {
                        Button("Save Snapshot Now") {
                            onSaveSnapshot()
                        }
                    }
                    if let onRestartDaemon {
                        Button("Restart Daemon…") {
                            onRestartDaemon()
                        }
                    }
                }
            }
        }

        SettingsCard(title: "Configuration File") {
            HStack(alignment: .center, spacing: 10) {
                AimMarkView(size: 20, darkMode: settings.theme.isDark)
                VStack(alignment: .leading, spacing: 2) {
                    Text(abbreviateHomePath(settings.configURL.path))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("Settings changes save automatically here and live-reload on edit (or press ⇧⌘R).")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reload") {
                    settings.reloadConfig()
                }
                Button("Open config.toml…") {
                    settings.openConfigInEditor()
                }
            }
            if !settings.configWarnings.isEmpty {
                Divider().opacity(0.25)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(settings.configWarnings, id: \.self) { warning in
                        Text(warning)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.orange)
                    }
                }
            }
        }

        SettingsCard(title: "Shell Lifecycle") {
            SettingsToggleRow(
                title: "Close pane on clean exit",
                subtitle: "Automatically close a pane when an interactive shell exits (exit / ⌃D, even after a failed command or ^C) or a command exits with status 0. Crashed commands stay open so errors remain readable.",
                isOn: $settings.closeOnCleanExit
            )
        }

        SettingsCard(title: "Reset") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reset all preferences")
                        .font(.system(size: 13, weight: .medium))
                    Text("Restores Aim Dark theme, 13 pt font size, block cursor, and default chrome options.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reset Defaults") {
                    settings.resetToDefaults()
                }
            }
        }
    }
}

private struct InterfaceSettingsPane: View {
    @Bindable var settings: AppSettings

    var body: some View {
        SettingsCard(title: "Panes & Sidebar") {
            SettingsToggleRow(
                title: "Show pane headers",
                subtitle: "Display title, directory, sandbox badge, and split/zoom/close controls above each terminal.",
                isOn: $settings.showPaneHeaders
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Show busy activity indicators",
                subtitle: "Animate ••• dots on sidebar rows while a window's shell is printing output.",
                isOn: $settings.showBusyIndicators
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Show Aim menu bar icon",
                subtitle: "Keep a lightweight menu bar companion showing live aimd sessions even when Aim is quit ([menu_bar] enabled in config.toml).",
                isOn: $settings.showMenuBarIcon
            )
            Divider().opacity(0.25)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Terminal padding")
                        .font(.system(size: 13, weight: .medium))
                    Text("Internal breathing room around terminal text inside each pane ([window] padding in config.toml).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Slider(value: $settings.padding, in: 0...24, step: 1)
                    .frame(width: 120)
                Text("\(Int(settings.padding)) pt")
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 38, alignment: .trailing)
            }
        }

        SettingsCard(title: "System Stats Footer (htop)") {
            SettingsToggleRow(
                title: "CPU usage",
                subtitle: "Show user + system CPU micro-bar ([stats] cpu in config.toml).",
                isOn: $settings.showCpuStat
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Memory (RAM)",
                subtitle: "Show active + compressed RAM micro-bar ([stats] ram in config.toml).",
                isOn: $settings.showRamStat
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Temperature (Heat)",
                subtitle: "Show Apple Silicon die °C or macOS thermal state ([stats] heat in config.toml).",
                isOn: $settings.showHeatStat
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Disk space",
                subtitle: "Show boot volume used/total space ([stats] disk in config.toml).",
                isOn: $settings.showDiskStat
            )
            Divider().opacity(0.25)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Refresh interval")
                        .font(.system(size: 13, weight: .medium))
                    Text("Sampling cadence in seconds ([stats] interval_seconds in config.toml).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Slider(value: $settings.statsIntervalSeconds, in: 0.5...10.0, step: 0.5)
                    .frame(width: 120)
                    .disabled(!settings.hasAnySystemStatEnabled)
                Text(String(format: "%.1fs", settings.statsIntervalSeconds))
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 42, alignment: .trailing)
            }
            .opacity(settings.hasAnySystemStatEnabled ? 1.0 : 0.5)
        }

        SettingsCard(title: "Frosted Glass & Opacity") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Background opacity")
                        .font(.system(size: 13, weight: .medium))
                    Text("Terminal background translucency ([window] opacity in config.toml); foreground text stays crisp and opaque.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Slider(value: $settings.opacity, in: 0.0...1.0, step: 0.05)
                    .frame(width: 120)
                Text("\(Int((settings.opacity * 100).rounded()))%")
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 42, alignment: .trailing)
            }
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Background blur (frosted glass)",
                subtitle: "Blur the desktop behind translucent terminal panes ([window] background_blur in config.toml).",
                isOn: $settings.backgroundBlur
            )
            Divider().opacity(0.25)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Blur radius")
                        .font(.system(size: 13, weight: .medium))
                    Text("Behind-window Gaussian blur strength ([window] blur_radius in config.toml; 20 matches Rex).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Slider(value: $settings.blurRadius, in: 0...100, step: 1)
                    .frame(width: 120)
                    .disabled(!settings.backgroundBlur)
                Text("\(Int(settings.blurRadius))%")
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 42, alignment: .trailing)
            }
            .opacity(settings.backgroundBlur ? 1.0 : 0.5)
        }

        SettingsCard(title: "Motion & Animations") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Animation style")
                        .font(.system(size: 13, weight: .medium))
                    Text("Smooth sidebar, overlay, selection, and pane transitions ([window] animation_style in config.toml).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Animation style", selection: $settings.animationStyle) {
                    Text("Snappy").tag(AimAnimationStyle.snappy)
                    Text("Subtle").tag(AimAnimationStyle.subtle)
                    Text("None").tag(AimAnimationStyle.none)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 195)
            }
        }
    }
}

private enum ThemeFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case dark = "Dark"
    case light = "Light"

    var id: String { rawValue }
}

private struct ThemesSettingsPane: View {
    @Bindable var settings: AppSettings
    @State private var filter: ThemeFilter = .all
    @State private var search = ""

    private var themes: [AppTheme] {
        ThemeCatalog.all.filter { theme in
            let matchesMode: Bool = switch filter {
            case .all: true
            case .dark: theme.appearance == .dark
            case .light: theme.appearance == .light
            }
            guard matchesMode else { return false }
            let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return q.isEmpty || theme.name.lowercased().contains(q)
        }
    }

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Picker("Appearance", selection: $filter) {
                    ForEach(ThemeFilter.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 190)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    TextField("Filter \(ThemeCatalog.all.count) themes…", text: $search)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.primary.opacity(0.07), in: .rect(cornerRadius: 7, style: .continuous))
            }

            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(themes) { theme in
                    ThemePreviewCard(
                        theme: theme,
                        isSelected: theme.id == settings.themeID
                    ) {
                        settings.themeID = theme.id
                    }
                }
            }
        }
    }
}

private struct ThemePreviewCard: View {
    let theme: AppTheme
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text("~/nd7")
                            .foregroundStyle(ansi(4))
                        Text("main")
                            .foregroundStyle(ansi(5))
                        Text("$ swift test")
                            .foregroundStyle(theme.foregroundColor)
                        Rectangle()
                            .fill(theme.cursorColor)
                            .frame(width: 6, height: 11)
                    }
                    HStack(spacing: 4) {
                        Text("✔")
                            .foregroundStyle(ansi(2))
                        Text("135 tests passed")
                            .foregroundStyle(theme.foregroundColor.opacity(0.88))
                    }
                    HStack(spacing: 3) {
                        ForEach(1..<7, id: \.self) { index in
                            Circle()
                                .fill(ansi(index))
                                .frame(width: 7, height: 7)
                        }
                    }
                    .padding(.top, 2)
                }
                .font(.system(size: 10.5, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(theme.backgroundColor, in: .rect(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            theme.isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.10),
                            lineWidth: 1
                        )
                )

                HStack {
                    Text(theme.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.cursorColor)
                    } else {
                        Text(theme.isDark ? "Dark" : "Light")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(8)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04),
                in: .rect(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? theme.cursorColor.opacity(0.85) : Color.primary.opacity(0.08),
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private func ansi(_ index: Int) -> Color {
        guard index < theme.ansi.count, let color = parseHexColor(theme.ansi[index]) else {
            return theme.foregroundColor
        }
        return Color(nsColor: color)
    }
}

struct TerminalSettingsPane: View {
    @Bindable var settings: AppSettings
    private let families = AppSettings.availableMonospaceFamilies()

    var body: some View {
        let theme = settings.theme

        SettingsCard(title: "Typography") {
            HStack {
                Text("Terminal font")
                    .font(.system(size: 13))
                Spacer()
                Picker("Terminal font", selection: $settings.fontFamily) {
                    ForEach(families, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
                .labelsHidden()
                .frame(width: 220)
            }

            Divider().opacity(0.25)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Font size")
                        .font(.system(size: 13))
                    Text("Also adjustable with ⌘+, ⌘-, and ⌘0")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Slider(
                    value: $settings.fontSize,
                    in: AppSettings.minFontSize...AppSettings.maxFontSize,
                    step: 1
                )
                .frame(width: 140)
                Text("\(Int(settings.fontSize)) pt")
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 44, alignment: .trailing)
                Stepper("", value: $settings.fontSize, in: AppSettings.minFontSize...AppSettings.maxFontSize, step: 1)
                    .labelsHidden()
            }

            Divider().opacity(0.25)

            SettingsToggleRow(
                title: "Programming ligatures",
                subtitle: "Render OpenType operator ligatures (-> != === <=) when supported by the selected font.",
                isOn: $settings.fontLigatures
            )

            VStack(alignment: .leading, spacing: 4) {
                Text("~/nd7 main $ swift build && swift test")
                Text("Build complete! (1.24 sec)")
                    .foregroundStyle(ansi(theme, 2))
                Text("✔ 135 tests passed in 19 suites")
                    .foregroundStyle(ansi(theme, 4))
            }
            .font(previewFont)
            .foregroundStyle(theme.foregroundColor)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(theme.backgroundColor, in: .rect(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
        }

        SettingsCard(title: "Cursor") {
            CursorAnimationPreviewStrip(
                theme: theme,
                previewFont: previewFont,
                fontSize: CGFloat(min(settings.fontSize, 22)),
                cursorStyle: settings.cursorStyle,
                cursorAnimation: settings.cursorAnimation,
                durationMs: settings.cursorAnimationDurationMs,
                trailLength: settings.cursorTrailLength
            )

            HStack {
                Text("Cursor style")
                    .font(.system(size: 13))
                Spacer()
                Picker("Cursor style", selection: $settings.cursorStyle) {
                    Text("Block").tag(TerminalCursorStyle.block)
                    Text("Underline").tag(TerminalCursorStyle.underline)
                    Text("Bar").tag(TerminalCursorStyle.bar)
                }
                .labelsHidden()
                .frame(width: 140)
            }

            Divider().opacity(0.25)

            SettingsToggleRow(
                title: "Blink cursor",
                subtitle: "Request blinking cursor mode via DECSCUSR.",
                isOn: $settings.cursorBlink
            )

            Divider().opacity(0.25)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Smooth movement")
                        .font(.system(size: 13, weight: .medium))
                    Text("GPU spring animation for typing, word jumps, and Option+Backspace ([terminal] cursor_animation in config.toml).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Smooth movement", selection: $settings.cursorAnimation) {
                    Text("Off").tag(TerminalCursorAnimation.off)
                    Text("Glide").tag(TerminalCursorAnimation.glide)
                    Text("Smear").tag(TerminalCursorAnimation.smear)
                    Text("Comet").tag(TerminalCursorAnimation.comet)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 225)
            }

            Divider().opacity(0.25)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Animation duration")
                        .font(.system(size: 13, weight: .medium))
                    Text("Settle time for jumps; 1-cell typing automatically scales snappy (55%).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Slider(
                    value: $settings.cursorAnimationDurationMs,
                    in: Double(AimConfig.Terminal.minCursorAnimationDurationMs)...Double(AimConfig.Terminal.maxCursorAnimationDurationMs),
                    step: 10
                )
                .frame(width: 130)
                .disabled(!settings.cursorAnimation.isEnabled)
                Text("\(Int(settings.cursorAnimationDurationMs)) ms")
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 48, alignment: .trailing)
            }
            .opacity(settings.cursorAnimation.isEnabled ? 1.0 : 0.45)

            if settings.cursorAnimation == .smear || settings.cursorAnimation == .comet {
                Divider().opacity(0.25)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Trail stretch")
                            .font(.system(size: 13, weight: .medium))
                        Text("How much the trailing edge lags behind on word jumps and deletes.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Slider(value: $settings.cursorTrailLength, in: 0.0...1.0, step: 0.05)
                        .frame(width: 130)
                    Text("\(Int((settings.cursorTrailLength * 100).rounded()))%")
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 48, alignment: .trailing)
                }
            }

            Divider().opacity(0.25)

            SettingsToggleRow(
                title: "Animate while typing",
                subtitle: "Smoothly glide on single-character typing in addition to word jumps and Option+Backspace deletes.",
                isOn: $settings.cursorAnimateTyping
            )
            .disabled(!settings.cursorAnimation.isEnabled)
            .opacity(settings.cursorAnimation.isEnabled ? 1.0 : 0.45)

            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                Divider().opacity(0.25)
                HStack(spacing: 6) {
                    Image(systemName: "accessibility")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                    Text("macOS Reduce Motion is enabled in System Settings, so cursor animations are paused.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    static func resolvePreviewNSFont(family: String, size: CGFloat) -> NSFont? {
        NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
            ?? NSFont(name: family, size: size)
    }

    private var previewFont: Font {
        let size = CGFloat(min(settings.fontSize, 22))
        if let custom = Self.resolvePreviewNSFont(family: settings.fontFamily, size: size) {
            return Font(custom)
        }
        return .system(size: size, design: .monospaced)
    }

    private func ansi(_ theme: AppTheme, _ index: Int) -> Color {
        guard index < theme.ansi.count, let color = parseHexColor(theme.ansi[index]) else {
            return theme.foregroundColor
        }
        return Color(nsColor: color)
    }
}

/// Interactive mini-terminal cursor preview in Settings → Terminal → Cursor,
/// simulating an Option+Left / Option+Backspace jump with the live animation mode.
private struct CursorAnimationPreviewStrip: View {
    let theme: AppTheme
    let previewFont: Font
    let fontSize: CGFloat
    let cursorStyle: TerminalCursorStyle
    let cursorAnimation: TerminalCursorAnimation
    let durationMs: Double
    let trailLength: Double

    @State private var atWordStart = false
    @State private var jumpStartDate: Date?
    @State private var fromOffset: CGFloat = 0
    @State private var toOffset: CGFloat = 0

    private var cellWidth: CGFloat { max(7.5, fontSize * 0.60) }
    private var cellHeight: CGFloat { max(14, fontSize * 1.15) }
    private var endOffset: CGFloat { cellWidth * 26 }
    private var wordOffset: CGFloat { cellWidth * 11 }

    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .leading) {
                TimelineView(.animation(minimumInterval: 1.0 / 120.0, paused: jumpStartDate == nil)) { timeline in
                    let state = animatedGeometry(at: timeline.date)
                    ZStack(alignment: .leading) {
                        if let trail = state.trail {
                            cursorShapeView(width: trail.width, height: cellHeight)
                                .foregroundStyle(theme.cursorColor.opacity(0.36))
                                .offset(x: trail.x)
                        }
                        cursorShapeView(width: state.width, height: cellHeight)
                            .foregroundStyle(theme.cursorColor)
                            .offset(x: state.x)
                    }
                    .onChange(of: timeline.date) { _, now in
                        if let start = jumpStartDate,
                           now.timeIntervalSince(start) >= max(0.04, durationMs / 1000.0) * 1.4
                        {
                            jumpStartDate = nil
                        }
                    }
                }

                Text("~/nd7 $ echo smooth cursor")
                    .font(previewFont)
                    .foregroundStyle(theme.foregroundColor)
            }
            Spacer()
            Button("Test Jump") {
                triggerJump()
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(theme.backgroundColor, in: .rect(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .onAppear {
            fromOffset = endOffset
            toOffset = endOffset
        }
        .onChange(of: cursorAnimation) { _, newValue in
            if newValue.isEnabled {
                triggerJump()
            }
        }
    }

    private func triggerJump() {
        let current = atWordStart ? wordOffset : endOffset
        atWordStart.toggle()
        let next = atWordStart ? wordOffset : endOffset
        fromOffset = current
        toOffset = next
        if cursorAnimation == .off || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            jumpStartDate = nil
        } else {
            jumpStartDate = Date()
        }
    }

    private func animatedGeometry(at now: Date) -> (x: CGFloat, width: CGFloat, trail: (x: CGFloat, width: CGFloat)?) {
        let baseW: CGFloat = cursorStyle == .bar ? 2.5 : max(8, cellWidth)
        let targetX = atWordStart ? wordOffset : endOffset
        guard let start = jumpStartDate,
              cursorAnimation != .off,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        else {
            return (targetX, baseW, nil)
        }

        let dt = max(0, now.timeIntervalSince(start))
        let dur = max(0.02, durationMs / 1000.0)
        let omegaBase = 6.64 / dur

        func springEval(from: CGFloat, to: CGFloat, omega: Double) -> CGFloat {
            let delta = Double(from - to)
            let e = exp(-omega * dt)
            return to + CGFloat(e * (delta + omega * delta * dt))
        }

        switch cursorAnimation {
        case .off:
            return (targetX, baseW, nil)
        case .glide:
            let x = springEval(from: fromOffset, to: toOffset, omega: omegaBase)
            return (x, baseW, nil)
        case .smear:
            let omegaLead = omegaBase * (1.0 + 2.2 * trailLength)
            let lead = springEval(from: fromOffset, to: toOffset, omega: omegaLead)
            let trail = springEval(from: fromOffset, to: toOffset, omega: omegaBase)
            let minX = min(lead, trail)
            let maxX = max(lead, trail) + baseW
            return (minX, max(baseW, maxX - minX), nil)
        case .comet:
            let omegaLead = omegaBase * (1.0 + 2.2 * trailLength)
            let head = springEval(from: fromOffset, to: toOffset, omega: omegaLead)
            let tail = springEval(from: fromOffset, to: toOffset, omega: omegaBase)
            let minX = min(head, tail)
            let maxX = max(head, tail) + baseW
            let trailGeom = abs(head - tail) > 1.0 ? (x: minX, width: max(baseW, maxX - minX)) : nil
            return (head, baseW, trailGeom)
        }
    }

    @ViewBuilder
    private func cursorShapeView(width: CGFloat, height: CGFloat) -> some View {
        switch cursorStyle {
        case .block:
            Rectangle().frame(width: width, height: height)
        case .underline:
            Rectangle()
                .frame(width: width, height: 2.5)
                .offset(y: height * 0.42)
        case .bar:
            Rectangle().frame(width: width, height: height)
        }
    }
}

private struct ShortcutsSettingsPane: View {
    @Bindable var settings: AppSettings
    @State private var filterText = ""
    @State private var editingCommandID: String?
    @State private var draftSpec = ""
    @State private var validationError: String?

    private static let categoryOrder: [String] = [
        "Windows & Sessions",
        "Panes & Splits",
        "Navigation & Overlays",
        "Edit & Terminal",
        "Typography",
        "Application",
    ]

    private var filteredCatalog: [AimConfig.Keybindings.CommandSpec] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return AimConfig.Keybindings.catalog }
        return AimConfig.Keybindings.catalog.filter {
            $0.title.lowercased().contains(q)
                || $0.id.lowercased().contains(q)
                || $0.category.lowercased().contains(q)
                || settings.keybindings.effectiveShortcut(for: $0.id).lowercased().contains(q)
        }
    }

    var body: some View {
        SettingsCard(title: "Shortcut Configuration") {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    TextField("Filter shortcuts or config keys…", text: $filterText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.primary.opacity(0.07), in: .rect(cornerRadius: 7, style: .continuous))

                Button("Open config.toml…") {
                    settings.openConfigInEditor()
                }
                .controlSize(.small)

                Button("Reset All") {
                    editingCommandID = nil
                    validationError = nil
                    settings.keybindings = AimConfig.Keybindings()
                }
                .controlSize(.small)
                .disabled(settings.keybindings.overrides.isEmpty)
            }
            Text("All shortcuts live under [keybindings] in ~/.config/aim/config.toml. Click any shortcut to edit (e.g. cmd+shift+k, ctrl+tab, opt+h, or none to unbind).")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }

        let grouped = Dictionary(grouping: filteredCatalog, by: \.category)
        ForEach(Self.categoryOrder, id: \.self) { category in
            if let specs = grouped[category], !specs.isEmpty {
                SettingsCard(title: category) {
                    ForEach(Array(specs.enumerated()), id: \.element.id) { index, spec in
                        if index > 0 {
                            Divider().opacity(0.22)
                        }
                        shortcutRow(for: spec)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func shortcutRow(for spec: AimConfig.Keybindings.CommandSpec) -> some View {
        let isEditing = editingCommandID == spec.id
        let isCustomized = settings.keybindings[spec.id] != nil
        let effective = settings.keybindings.effectiveShortcut(for: spec.id)
        let display = effective.isEmpty ? "Unbound" : formatShortcutDisplay(effective)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(spec.title)
                        .font(.system(size: 13, weight: .medium))
                    Text(spec.id)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()

                if isEditing {
                    TextField("e.g. cmd+t or none", text: $draftSpec)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(width: 155)
                        .onSubmit { commitEdit(for: spec) }
                    Button("Save") { commitEdit(for: spec) }
                        .controlSize(.small)
                    Button("Cancel") {
                        editingCommandID = nil
                        validationError = nil
                    }
                    .controlSize(.small)
                } else {
                    if isCustomized {
                        Button("Reset") {
                            settings.keybindings[spec.id] = nil
                        }
                        .controlSize(.mini)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }
                    Button {
                        editingCommandID = spec.id
                        draftSpec = settings.keybindings[spec.id] ?? spec.defaultShortcut
                        validationError = nil
                    } label: {
                        Text(display)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(
                                effective.isEmpty
                                    ? Color.secondary.opacity(0.55)
                                    : (isCustomized ? Color.accentColor : Color.secondary)
                            )
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                isCustomized ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.08),
                                in: .rect(cornerRadius: 5)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Click to edit shortcut for \(spec.id)")
                }
            }

            if isEditing, let validationError {
                Text(validationError)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }
        }
    }

    private func commitEdit(for spec: AimConfig.Keybindings.CommandSpec) {
        let trimmed = draftSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if spec.defaultShortcut.isEmpty {
                settings.keybindings[spec.id] = nil
            } else {
                settings.keybindings[spec.id] = "none"
            }
            editingCommandID = nil
            validationError = nil
            return
        }
        if AimConfig.Keybindings.isUnboundSpec(trimmed) {
            settings.keybindings[spec.id] = spec.defaultShortcut.isEmpty ? nil : "none"
            editingCommandID = nil
            validationError = nil
            return
        }
        guard parseKeybinding(trimmed) != nil else {
            validationError = "Invalid shortcut '\(trimmed)'. Use e.g. cmd+shift+k, ctrl+tab, opt+left, or none."
            return
        }
        if trimmed.lowercased() == spec.defaultShortcut.lowercased() {
            settings.keybindings[spec.id] = nil
        } else {
            settings.keybindings[spec.id] = trimmed
        }
        editingCommandID = nil
        validationError = nil
    }
}

private struct NotificationsSettingsPane: View {
    @Bindable var settings: AppSettings
    let onSendTest: (@MainActor () -> Void)?
    private let systemSounds = AimConfig.Notifications.availableSystemSounds()

    private var soundControlsEnabled: Bool {
        settings.notificationsEnabled && settings.notificationsSound
    }

    var body: some View {
        SettingsCard(title: "System Notifications") {
            SettingsToggleRow(
                title: "Enable notifications",
                subtitle: "Deliver native macOS Notification Center alerts ([notifications] enabled in config.toml). Clicking a notification jumps directly to that window and pane.",
                isOn: $settings.notificationsEnabled
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Show Dock badge",
                subtitle: "Badge the Aim Dock icon with the count of blocked or unread completed agent tasks.",
                isOn: $settings.notificationsDockBadge
            )
            .disabled(!settings.notificationsEnabled)
            .opacity(settings.notificationsEnabled ? 1.0 : 0.5)
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Notify even when pane is focused",
                subtitle: "By default, banners are suppressed while you are actively looking at the notifying pane.",
                isOn: $settings.notificationsWhenFocused
            )
            .disabled(!settings.notificationsEnabled)
            .opacity(settings.notificationsEnabled ? 1.0 : 0.5)
        }

        SettingsCard(title: "Sound & Volume") {
            SettingsToggleRow(
                title: "Play notification sound",
                subtitle: "Play a configurable chime when delivering notifications ([notifications] sound).",
                isOn: $settings.notificationsSound
            )
            .disabled(!settings.notificationsEnabled)
            .opacity(settings.notificationsEnabled ? 1.0 : 0.5)

            Divider().opacity(0.25)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Volume")
                        .font(.system(size: 13, weight: .medium))
                    Text("Independent playback volume so alerts stay gentle ([notifications] sound_volume).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: settings.notificationsSoundVolume <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Slider(
                    value: $settings.notificationsSoundVolume,
                    in: 0.0...1.0,
                    step: 0.05,
                    onEditingChanged: { editing in
                        if !editing && soundControlsEnabled {
                            AimNotificationSoundPlayer.shared.play(
                                name: settings.notificationsSoundName,
                                volume: settings.notificationsSoundVolume
                            )
                        }
                    }
                )
                .frame(width: 130)
                Text("\(Int((settings.notificationsSoundVolume * 100).rounded()))%")
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 40, alignment: .trailing)
            }
            .disabled(!soundControlsEnabled)
            .opacity(soundControlsEnabled ? 1.0 : 0.5)

            Divider().opacity(0.25)

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Default sound")
                        .font(.system(size: 13, weight: .medium))
                    Text(soundSubtitle(for: settings.notificationsSoundName))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Picker("Default sound", selection: $settings.notificationsSoundName) {
                    ForEach(systemSounds, id: \.self) { name in
                        Text(name).tag(name)
                    }
                    if isCustomPath(settings.notificationsSoundName) {
                        Divider()
                        Text(customDisplayName(settings.notificationsSoundName))
                            .tag(settings.notificationsSoundName)
                    }
                    Divider()
                    Text("System Default").tag("default")
                    Text("None (Silent)").tag("none")
                }
                .labelsHidden()
                .frame(width: 145)
                .onChange(of: settings.notificationsSoundName) { _, newValue in
                    if soundControlsEnabled {
                        AimNotificationSoundPlayer.shared.play(
                            name: newValue,
                            volume: settings.notificationsSoundVolume
                        )
                    }
                }
                Button {
                    AimNotificationSoundPlayer.shared.play(
                        name: settings.notificationsSoundName,
                        volume: settings.notificationsSoundVolume
                    )
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10.5))
                }
                .help("Preview sound")
                Button("File…") {
                    chooseCustomSoundFile { path in
                        settings.notificationsSoundName = path
                        AimNotificationSoundPlayer.shared.play(
                            name: path,
                            volume: settings.notificationsSoundVolume
                        )
                    }
                }
                .controlSize(.small)
                .help("Choose custom audio file (.aiff, .wav, .mp3, .m4a)")
            }
            .disabled(!soundControlsEnabled)
            .opacity(soundControlsEnabled ? 1.0 : 0.5)

            Divider().opacity(0.25)

            overrideSoundRow(
                title: "Agent waiting / approval sound",
                subtitle: "Optional override for blocked & permission alerts ([notifications] sound_blocked).",
                selection: $settings.notificationsSoundBlocked
            )
            .disabled(!soundControlsEnabled)
            .opacity(soundControlsEnabled ? 1.0 : 0.5)

            Divider().opacity(0.25)

            overrideSoundRow(
                title: "Agent finished sound",
                subtitle: "Optional override when an agent completes a task ([notifications] sound_done).",
                selection: $settings.notificationsSoundDone
            )
            .disabled(!soundControlsEnabled)
            .opacity(soundControlsEnabled ? 1.0 : 0.5)
        }

        SettingsCard(title: "Triggers") {
            SettingsToggleRow(
                title: "Agent waiting for input or approval",
                subtitle: "Notify when Antigravity, Claude Code, Codex, or another hooked agent enters the blocked state.",
                isOn: $settings.notificationsOnBlocked
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Agent task finished",
                subtitle: "Notify when an agent transitions from working to done.",
                isOn: $settings.notificationsOnDone
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Terminal OSC 9 / OSC 777 notifications",
                subtitle: "Surface desktop notifications emitted directly by CLI tools and coding agents.",
                isOn: $settings.notificationsOnOsc
            )
        }
        .disabled(!settings.notificationsEnabled)
        .opacity(settings.notificationsEnabled ? 1.0 : 0.5)

        if let onSendTest {
            SettingsCard(title: "Test") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Send a test notification")
                            .font(.system(size: 13, weight: .medium))
                        Text("Prompts for macOS Notification permission if needed and delivers a sample banner at your chosen sound & volume.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Send Test") {
                        onSendTest()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func overrideSoundRow(
        title: String,
        subtitle: String,
        selection: Binding<String?>
    ) -> some View {
        let stringBinding = Binding<String>(
            get: { selection.wrappedValue ?? "" },
            set: { newVal in
                let trimmed = newVal.trimmingCharacters(in: .whitespacesAndNewlines)
                selection.wrappedValue = trimmed.isEmpty ? nil : trimmed
                if soundControlsEnabled {
                    let effective = trimmed.isEmpty ? settings.notificationsSoundName : trimmed
                    AimNotificationSoundPlayer.shared.play(
                        name: effective,
                        volume: settings.notificationsSoundVolume
                    )
                }
            }
        )
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Picker(title, selection: stringBinding) {
                Text("Same as Default").tag("")
                Divider()
                ForEach(systemSounds, id: \.self) { name in
                    Text(name).tag(name)
                }
                if let current = selection.wrappedValue, isCustomPath(current) {
                    Divider()
                    Text(customDisplayName(current)).tag(current)
                }
                Divider()
                Text("None (Silent)").tag("none")
            }
            .labelsHidden()
            .frame(width: 145)
            Button {
                let effective = selection.wrappedValue ?? settings.notificationsSoundName
                AimNotificationSoundPlayer.shared.play(
                    name: effective,
                    volume: settings.notificationsSoundVolume
                )
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 10.5))
            }
            .help("Preview sound")
        }
    }

    private func isCustomPath(_ name: String) -> Bool {
        name.hasPrefix("/") || name.hasPrefix("~/")
    }

    private func customDisplayName(_ path: String) -> String {
        URL(fileURLWithPath: path).lastPathComponent
    }

    private func soundSubtitle(for name: String) -> String {
        if isCustomPath(name) {
            return abbreviateHomePath(name)
        }
        return "macOS system sound or custom audio file ([notifications] sound_name)."
    }

    private func chooseCustomSoundFile(onPicked: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "Choose Notification Sound"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio]
        if panel.runModal() == .OK, let url = panel.url {
            onPicked(abbreviateHomePath(url.path))
        }
    }
}

private struct SettingsCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.045), in: .rect(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
            )
        }
    }
}

private struct SettingsToggleRow: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .labelsHidden()
        }
    }
}

private struct SandboxSettingsPane: View {
    @Bindable var settings: AppSettings
    @State private var newAllowPath = ""
    @State private var newDenyPath = ""
    @State private var newWorkspacePath = ""
    @State private var newWorkspaceSandboxed = true
    @State private var expandedLauncherID: String?
    @State private var envDrafts: [String: String] = [:]
    @State private var argsDrafts: [String: String] = [:]
    @State private var idDrafts: [String: String] = [:]
    @FocusState private var focusedLauncherIDField: String?

    private static let agentRows: [(key: String, title: String, icon: ProgramKind)] = [
        ("antigravity", "Antigravity (agy)", .antigravity),
        ("claude", "Claude Code", .claude),
        ("codex", "Codex", .codex),
        ("opencode", "OpenCode", .opencode),
        ("gemini", "Gemini", .gemini),
    ]

    private static let launcherIconChoices: [(label: String, kind: ProgramKind)] = [
        ("Antigravity", .antigravity),
        ("Claude Code", .claude),
        ("Codex", .codex),
        ("OpenCode", .opencode),
        ("Gemini", .gemini),
        ("Shell", .shell),
        ("Neovim", .neovim),
        ("Python", .python),
        ("Node", .node),
        ("Rust", .rust),
        ("Go", .go),
        ("SSH", .ssh),
        ("Docker", .docker),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
        SettingsCard(title: "Default Sandbox Behavior") {
            SettingsToggleRow(
                title: "Enable Seatbelt sandbox by default",
                subtitle: "When off (recommended), interactive shells and tools that nest Seatbelt (brew, swift build, Xcode) run natively. You can still launch sandboxed agent panes from the + menu or respawn any pane sandboxed.",
                isOn: Binding(
                    get: { settings.sandboxConfig.enabled },
                    set: { settings.sandboxConfig.enabled = $0 }
                )
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Sandbox interactive shells",
                subtitle: "Wrap new zsh/bash/fish panes in Seatbelt ([sandbox] sandbox_shells).",
                isOn: Binding(
                    get: { settings.sandboxConfig.sandboxShells },
                    set: { settings.sandboxConfig.sandboxShells = $0 }
                )
            )
            .disabled(!settings.sandboxConfig.enabled)
            .opacity(settings.sandboxConfig.enabled ? 1.0 : 0.5)
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Sandbox agents by default",
                subtitle: "Default policy for agents without an explicit per-agent or launcher override ([sandbox] sandbox_agents).",
                isOn: Binding(
                    get: { settings.sandboxConfig.sandboxAgents },
                    set: { settings.sandboxConfig.sandboxAgents = $0 }
                )
            )
            .disabled(!settings.sandboxConfig.enabled)
            .opacity(settings.sandboxConfig.enabled ? 1.0 : 0.5)
            Divider().opacity(0.25)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pane header sandbox chip")
                        .font(.system(size: 13, weight: .medium))
                    Text("Also detects live child processes running in a Seatbelt sandbox (e.g. nd7 run claude or agy's sandbox).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker(
                    "Pane header sandbox chip",
                    selection: Binding(
                        get: { settings.sandboxConfig.badgeMode },
                        set: { settings.sandboxConfig.badgeMode = $0 }
                    )
                ) {
                    ForEach(AimConfig.Sandbox.BadgeMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 175)
            }
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Offer to sandbox coding agents",
                subtitle: "Show an inline prompt when an unsandboxed pane starts Claude, Codex, Antigravity, OpenCode, or Gemini ([sandbox] prompt_on_unsandboxed_agent).",
                isOn: Binding(
                    get: { settings.sandboxConfig.promptOnUnsandboxedAgent },
                    set: { settings.sandboxConfig.promptOnUnsandboxedAgent = $0 }
                )
            )
            Divider().opacity(0.25)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Previous unsandboxed window")
                        .font(.system(size: 13, weight: .medium))
                    Text("After launching a sandboxed window from the agent picker, ask in the new window, close the previous unsandboxed window automatically, or keep it open ([sandbox] unsandboxed_handoff).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker(
                    "Previous unsandboxed window",
                    selection: Binding(
                        get: { settings.sandboxConfig.unsandboxedHandoff },
                        set: { settings.sandboxConfig.unsandboxedHandoff = $0 }
                    )
                ) {
                    ForEach(AimConfig.Sandbox.UnsandboxedHandoff.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 175)
            }
        }

        SettingsCard(title: "Per-Agent Sandbox Defaults") {
            ForEach(Array(Self.agentRows.enumerated()), id: \.element.key) { index, row in
                if index > 0 {
                    Divider().opacity(0.22)
                }
                HStack(spacing: 10) {
                    ProgramIconView(program: row.icon, size: 18, darkMode: settings.theme.isDark)
                    Text(row.title)
                        .font(.system(size: 13, weight: .medium))
                    Spacer()
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { settings.sandboxConfig.agents[row.key] ?? settings.sandboxConfig.sandboxAgents },
                            set: { settings.sandboxConfig.agents[row.key] = $0 }
                        )
                    )
                    .toggleStyle(.switch)
                    .labelsHidden()
                }
            }
        }
        .disabled(!settings.sandboxConfig.enabled)
        .opacity(settings.sandboxConfig.enabled ? 1.0 : 0.5)

        SettingsCard(title: "Sandbox Policy (When Sandboxed)") {
            SettingsToggleRow(
                title: "Allow outbound network",
                subtitle: "Permit outbound TCP/UDP connections inside sandboxed panes ([sandbox.policy] allow_network).",
                isOn: Binding(
                    get: { settings.sandboxConfig.policy.allowNetwork },
                    set: { settings.sandboxConfig.policy.allowNetwork = $0 }
                )
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Allow ssh-agent forwarding",
                subtitle: "Keep SSH_AUTH_SOCK available for git push/pull inside sandboxed panes ([sandbox.policy] allow_ssh_agent).",
                isOn: Binding(
                    get: { settings.sandboxConfig.policy.allowSSHAgent },
                    set: { settings.sandboxConfig.policy.allowSSHAgent = $0 }
                )
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Allow macOS Keychain access",
                subtitle: "Allow sandboxed tools to read credentials from Keychain ([sandbox.policy] allow_keychain).",
                isOn: Binding(
                    get: { settings.sandboxConfig.policy.allowKeychain },
                    set: { settings.sandboxConfig.policy.allowKeychain = $0 }
                )
            )
            Divider().opacity(0.25)
            pathListEditor(
                title: "Extra writable paths",
                subtitle: "Additional directories sandboxed panes may write to (e.g. ~/scratch, /tmp/shared).",
                placeholder: "~/path/to/allow",
                paths: Binding(
                    get: { settings.sandboxConfig.policy.allowWritePaths },
                    set: { settings.sandboxConfig.policy.allowWritePaths = $0 }
                ),
                draft: $newAllowPath
            )
            Divider().opacity(0.25)
            pathListEditor(
                title: "Extra protected paths (write-denied)",
                subtitle: "Paths always write-denied inside sandboxed panes (in addition to ~/.nd7 and owner.sock).",
                placeholder: "~/.aws",
                paths: Binding(
                    get: { settings.sandboxConfig.policy.denyWritePaths },
                    set: { settings.sandboxConfig.policy.denyWritePaths = $0 }
                ),
                draft: $newDenyPath
            )
        }

        SettingsCard(title: "Per-Workspace Rules") {
            Text("Override sandboxing for specific directory prefixes ([sandbox.workspaces]). Longest matching path wins.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            let sortedWorkspaces = settings.sandboxConfig.workspaces.keys.sorted()
            if !sortedWorkspaces.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(sortedWorkspaces, id: \.self) { path in
                        HStack(spacing: 8) {
                            Text(path)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Toggle(
                                "Sandboxed",
                                isOn: Binding(
                                    get: { settings.sandboxConfig.workspaces[path] ?? false },
                                    set: { settings.sandboxConfig.workspaces[path] = $0 }
                                )
                            )
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            Button {
                                settings.sandboxConfig.workspaces.removeValue(forKey: path)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(.primary.opacity(0.045), in: .rect(cornerRadius: 6, style: .continuous))
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("~/code/untrusted", text: $newWorkspacePath)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                Toggle("Sandboxed", isOn: $newWorkspaceSandboxed)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                Button("Add") {
                    let trimmed = newWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    settings.sandboxConfig.workspaces[trimmed] = newWorkspaceSandboxed
                    newWorkspacePath = ""
                }
                .disabled(newWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }

        SettingsCard(title: "Agent Launchers (+ Menu)") {
            Text("Profiles shown in the sidebar + New Window and New Session menus ([launchers.<id>] in config.toml). Define separate profiles such as claude and claudep with custom environment variables.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            ForEach(Array(settings.launchers.enumerated()), id: \.element.id) { index, launcher in
                if index > 0 {
                    Divider().opacity(0.22)
                }
                launcherRow(index: index, launcher: launcher)
            }

            Divider().opacity(0.22)
            HStack {
                Button {
                    if let previous = expandedLauncherID {
                        let finalID = commitLauncherIDDraft(for: previous, revertIfInvalid: true)
                        envDrafts.removeValue(forKey: finalID)
                        argsDrafts.removeValue(forKey: finalID)
                        idDrafts.removeValue(forKey: finalID)
                    }
                    let nextNum = settings.launchers.count + 1
                    let uniqueID = nextUniqueLauncherID(base: "agent\(nextNum)")
                    let created = AimConfig.PaneLauncher(
                        id: uniqueID,
                        name: "Custom Agent",
                        command: "claude",
                        args: [],
                        icon: .claude,
                        sandboxed: true,
                        env: [:]
                    )
                    settings.launchers.append(created)
                    envDrafts[created.id] = formatEnv(created.env)
                    argsDrafts[created.id] = created.args.joined(separator: " ")
                    idDrafts[created.id] = created.id
                    expandedLauncherID = created.id
                } label: {
                    Label("Add Launcher", systemImage: "plus")
                }
                Spacer()
                Button("Reset Built-ins") {
                    settings.launchers = AimConfig.PaneLauncher.builtInDefaults
                    expandedLauncherID = nil
                    envDrafts.removeAll()
                    argsDrafts.removeAll()
                    idDrafts.removeAll()
                }
            }
        }
        }
        .onDisappear {
            if let active = expandedLauncherID {
                let finalID = commitLauncherIDDraft(for: active, revertIfInvalid: true)
                envDrafts.removeValue(forKey: finalID)
                argsDrafts.removeValue(forKey: finalID)
                idDrafts.removeValue(forKey: finalID)
                expandedLauncherID = nil
            }
        }
    }

    @ViewBuilder
    private func pathListEditor(
        title: String,
        subtitle: String,
        placeholder: String,
        paths: Binding<[String]>,
        draft: Binding<String>
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            if !paths.wrappedValue.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(paths.wrappedValue.enumerated()), id: \.offset) { idx, item in
                        HStack {
                            Text(item)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button {
                                guard paths.wrappedValue.indices.contains(idx) else { return }
                                paths.wrappedValue.remove(at: idx)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.primary.opacity(0.045), in: .rect(cornerRadius: 6, style: .continuous))
                    }
                }
            }

            HStack(spacing: 8) {
                TextField(placeholder, text: draft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                Button("Add") {
                    let trimmed = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    if !paths.wrappedValue.contains(trimmed) {
                        paths.wrappedValue.append(trimmed)
                    }
                    draft.wrappedValue = ""
                }
                .disabled(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    @ViewBuilder
    private func launcherRow(index: Int, launcher: AimConfig.PaneLauncher) -> some View {
        let isExpanded = expandedLauncherID == launcher.id
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                ProgramIconView(program: launcher.icon, size: 18, darkMode: settings.theme.isDark)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(launcher.name)
                            .font(.system(size: 13, weight: .medium))
                        Text("[\(launcher.id)]")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        Text(([launcher.command] + launcher.args).joined(separator: " "))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if !launcher.env.isEmpty {
                            Text("· \(launcher.env.count) env")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
                if launcher.sandboxed {
                    HStack(spacing: 3) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 10))
                        Text("sandboxed")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.green.opacity(0.14), in: .capsule)
                }
                Button(isExpanded ? "Done" : "Edit") {
                    if isExpanded {
                        let finalID = commitLauncherIDDraft(for: launcher.id, revertIfInvalid: true)
                        envDrafts.removeValue(forKey: finalID)
                        argsDrafts.removeValue(forKey: finalID)
                        idDrafts.removeValue(forKey: finalID)
                        expandedLauncherID = nil
                    } else {
                        if let previous = expandedLauncherID, previous != launcher.id {
                            let finalPreviousID = commitLauncherIDDraft(for: previous, revertIfInvalid: true)
                            envDrafts.removeValue(forKey: finalPreviousID)
                            argsDrafts.removeValue(forKey: finalPreviousID)
                            idDrafts.removeValue(forKey: finalPreviousID)
                        }
                        envDrafts[launcher.id] = formatEnv(launcher.env)
                        argsDrafts[launcher.id] = launcher.args.joined(separator: " ")
                        idDrafts[launcher.id] = launcher.id
                        expandedLauncherID = launcher.id
                    }
                }
                .controlSize(.small)
                Button {
                    if expandedLauncherID == launcher.id {
                        expandedLauncherID = nil
                    }
                    envDrafts.removeValue(forKey: launcher.id)
                    argsDrafts.removeValue(forKey: launcher.id)
                    idDrafts.removeValue(forKey: launcher.id)
                    guard settings.launchers.indices.contains(index) else { return }
                    settings.launchers.remove(at: index)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Name")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            TextField("Claude Personal", text: launcherBinding(index, \.name, fallback: launcher.name))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12))
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Config ID")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            let draftValue = idDrafts[launcher.id] ?? launcher.id
                            let validation = LauncherIDValidator.validate(
                                draftValue,
                                currentID: launcher.id,
                                existingIDs: settings.launchers.map(\.id)
                            )
                            TextField("claudep", text: Binding(
                                get: { idDrafts[launcher.id] ?? launcher.id },
                                set: { idDrafts[launcher.id] = $0 }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .focused($focusedLauncherIDField, equals: launcher.id)
                            .onSubmit {
                                commitLauncherIDDraft(for: launcher.id, revertIfInvalid: false)
                            }
                            .onChange(of: focusedLauncherIDField) { oldValue, newValue in
                                if let previous = oldValue, previous == launcher.id, newValue != previous {
                                    commitLauncherIDDraft(for: previous, revertIfInvalid: false)
                                }
                            }
                            if let errorMessage = validation.errorMessage {
                                Text(errorMessage)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.red)
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Command")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            TextField("claude", text: launcherBinding(index, \.command, fallback: launcher.command))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Arguments (space-separated)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            TextField(
                                "--model sonnet",
                                text: argsTextBinding(index: index)
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                        }
                    }

                    HStack(spacing: 12) {
                        HStack(spacing: 6) {
                            Text("Icon")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            Picker("Icon", selection: launcherBinding(index, \.icon, fallback: launcher.icon)) {
                                ForEach(Self.launcherIconChoices, id: \.kind) { choice in
                                    Text(choice.label).tag(choice.kind)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 135)
                        }
                        Spacer()
                        Toggle("Start Sandboxed", isOn: launcherBinding(index, \.sandboxed, fallback: launcher.sandboxed))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .font(.system(size: 12))
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Environment variables (one KEY=VALUE per line, ~ expands to home)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextEditor(text: envTextBinding(index: index))
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(minHeight: 54, maxHeight: 96)
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .background(.primary.opacity(0.05), in: .rect(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
                            )
                    }
                }
                .padding(10)
                .background(.primary.opacity(0.035), in: .rect(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func launcherBinding<T>(
        _ index: Int,
        _ keyPath: WritableKeyPath<AimConfig.PaneLauncher, T>,
        fallback: T
    ) -> Binding<T> {
        Binding(
            get: { settings.launchers[safe: index]?[keyPath: keyPath] ?? fallback },
            set: { newValue in
                guard settings.launchers.indices.contains(index) else { return }
                settings.launchers[index][keyPath: keyPath] = newValue
            }
        )
    }

    @discardableResult
    private func commitLauncherIDDraft(for currentID: String, revertIfInvalid: Bool) -> String {
        let finalID = LauncherIDValidator.commitDraft(
            for: currentID,
            revertIfInvalid: revertIfInvalid,
            launchers: &settings.launchers,
            idDrafts: &idDrafts,
            envDrafts: &envDrafts,
            expandedLauncherID: &expandedLauncherID
        )
        if finalID != currentID, let draft = argsDrafts.removeValue(forKey: currentID) {
            argsDrafts[finalID] = draft
        }
        return finalID
    }

    private func argsTextBinding(index: Int) -> Binding<String> {
        Binding(
            get: {
                guard let launcher = settings.launchers[safe: index] else { return "" }
                return argsDrafts[launcher.id] ?? launcher.args.joined(separator: " ")
            },
            set: { raw in
                guard settings.launchers.indices.contains(index) else { return }
                let id = settings.launchers[index].id
                argsDrafts[id] = raw
                settings.launchers[index].args = raw
                    .split(whereSeparator: \.isWhitespace)
                    .map(String.init)
            }
        )
    }

    private func formatEnv(_ env: [String: String]) -> String {
        env.keys.sorted().map { "\($0)=\(env[$0] ?? "")" }.joined(separator: "\n")
    }

    private func envTextBinding(index: Int) -> Binding<String> {
        Binding(
            get: {
                guard let launcher = settings.launchers[safe: index] else { return "" }
                return envDrafts[launcher.id] ?? formatEnv(launcher.env)
            },
            set: { text in
                guard settings.launchers.indices.contains(index) else { return }
                let id = settings.launchers[index].id
                envDrafts[id] = text
                var parsed: [String: String] = [:]
                for rawLine in text.split(whereSeparator: \.isNewline) {
                    let line = rawLine.trimmingCharacters(in: .whitespaces)
                    guard !line.isEmpty, !line.hasPrefix("#"),
                          let eq = line.firstIndex(of: "=")
                    else { continue }
                    let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                    let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                    if !key.isEmpty {
                        parsed[key] = value
                    }
                }
                settings.launchers[index].env = parsed
            }
        )
    }

    private func nextUniqueLauncherID(base: String) -> String {
        let existing = Set(settings.launchers.map(\.id))
        if !existing.contains(base) { return base }
        var n = 2
        while existing.contains("\(base)_\(n)") { n += 1 }
        return "\(base)_\(n)"
    }
}

enum LauncherIDValidator {
    enum Result: Equatable {
        case valid(String)
        case empty
        case duplicate(String)

        var errorMessage: String? {
            switch self {
            case .valid: nil
            case .empty: "Config ID cannot be empty"
            case let .duplicate(id): "Config ID \"\(id)\" is already in use"
            }
        }
    }

    static func sanitize(_ raw: String) -> String {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return String(lower.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" })
    }

    static func validate(_ raw: String, currentID: String, existingIDs: [String]) -> Result {
        let sanitized = sanitize(raw)
        guard !sanitized.isEmpty else { return .empty }
        if sanitized != currentID && existingIDs.contains(sanitized) {
            return .duplicate(sanitized)
        }
        return .valid(sanitized)
    }

    @discardableResult
    static func commitDraft(
        for currentID: String,
        revertIfInvalid: Bool,
        launchers: inout [AimConfig.PaneLauncher],
        idDrafts: inout [String: String],
        envDrafts: inout [String: String],
        expandedLauncherID: inout String?
    ) -> String {
        guard let raw = idDrafts[currentID] else { return currentID }
        guard let index = launchers.firstIndex(where: { $0.id == currentID }) else {
            idDrafts.removeValue(forKey: currentID)
            return currentID
        }
        switch validate(
            raw,
            currentID: currentID,
            existingIDs: launchers.map(\.id)
        ) {
        case let .valid(sanitized):
            idDrafts.removeValue(forKey: currentID)
            if sanitized != currentID {
                launchers[index].id = sanitized
                if let draft = envDrafts.removeValue(forKey: currentID) {
                    envDrafts[sanitized] = draft
                }
                if expandedLauncherID == currentID {
                    expandedLauncherID = sanitized
                }
            }
            return sanitized
        case .empty, .duplicate:
            if revertIfInvalid {
                idDrafts.removeValue(forKey: currentID)
            }
            return currentID
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - Remote Hosts Settings Pane

struct RemoteHostsSettingsPane: View {
    let backend: (any Nd7Backend)?

    @State private var isAddingHost = false
    @State private var addDraft = RemoteHostFormDraft()
    @State private var addError: String?
    @State private var isSubmittingAdd = false

    @State private var expandedHostNames: Set<String> = []
    @State private var editDrafts: [String: RemoteHostFormDraft] = [:]
    @State private var editErrors: [String: String] = [:]
    @State private var savingHostNames: Set<String> = []
    @State private var upgradingHostNames: Set<String> = []
    @State private var upgradeMessages: [String: String] = [:]
    @State private var upgradeErrors: [String: String] = [:]
    @State private var fileActionError: String?

    var body: some View {
        if let backend {
            let hosts = Self.sortedHosts(backend.remoteHosts)
            let hidden = backend.hiddenSSHHosts
            let connectedCount = hosts.filter { $0.state == .connected }.count
            let savedCount = hosts.filter { !$0.adHoc }.count
            let discoveredCount = hosts.filter(\.adHoc).count

            SettingsCard(title: "Aim Roam Hosts") {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.summaryText(
                            connected: connectedCount,
                            saved: savedCount,
                            discovered: discoveredCount
                        ))
                        .font(.system(size: 13, weight: .medium))
                        Text("Manage saved hosts in ~/.config/aim/hosts.toml and discovered ~/.ssh/config aliases.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        openHostsConfigFile()
                    } label: {
                        Label("Open hosts.toml", systemImage: "doc.text")
                    }
                    Button {
                        if isAddingHost {
                            isAddingHost = false
                            addError = nil
                        } else {
                            addDraft = RemoteHostFormDraft()
                            addError = nil
                            isAddingHost = true
                        }
                    } label: {
                        Label(isAddingHost ? "Cancel Add" : "Add Host", systemImage: isAddingHost ? "xmark" : "plus")
                    }
                }

                if let fileActionError {
                    RemoteHostInlineErrorView(message: fileActionError)
                }
            }
            .onAppear {
                backend.refreshRemoteHosts()
            }

            if isAddingHost {
                addHostCard(backend: backend)
            }

            SettingsCard(title: "Configured & Discovered Hosts") {
                if hosts.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "network")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Text("No remote hosts found. Click “Add Host” or configure aliases in ~/.ssh/config.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(hosts.enumerated()), id: \.element.id) { index, host in
                            if index > 0 {
                                Divider().opacity(0.25)
                            }
                            hostRow(host: host, backend: backend)
                        }
                    }
                }
            }

            if !hidden.isEmpty {
                SettingsCard(title: "Hidden ~/.ssh/config Hosts") {
                    HStack(alignment: .center) {
                        Text("These SSH config aliases are hidden via ignored_ssh_hosts in hosts.toml.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Restore All") {
                            backend.restoreAllHiddenSSHHosts()
                        }
                        .controlSize(.small)
                    }

                    Divider().opacity(0.25)

                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(hidden, id: \.self) { alias in
                            HStack(spacing: 8) {
                                Image(systemName: "eye.slash")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 18)
                                Text(alias)
                                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                                Spacer()
                                Button("Restore") {
                                    backend.restoreHiddenSSHHost(alias)
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }
        } else {
            SettingsCard(title: "Remote Hosts") {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Remote host management requires an active Aim daemon session.")
                            .font(.system(size: 13, weight: .medium))
                        Text("You can still inspect or edit ~/.config/aim/hosts.toml directly.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        openHostsConfigFile()
                    } label: {
                        Label("Open hosts.toml", systemImage: "doc.text")
                    }
                }
                if let fileActionError {
                    RemoteHostInlineErrorView(message: fileActionError)
                }
            }
        }
    }

    @ViewBuilder
    private func addHostCard(backend: any Nd7Backend) -> some View {
        let existingNames = Set(backend.remoteHosts.map(\.name))
        let validation = addDraft.validated(existingHostNames: existingNames)
        let inlineError: String? = {
            if let addError, !addError.isEmpty { return addError }
            guard addDraft.hasAnyInput else { return nil }
            if case let .failure(err) = validation { return err.message }
            return nil
        }()
        let canSubmit: Bool = {
            guard !isSubmittingAdd else { return false }
            if case .success = validation { return true }
            return false
        }()

        SettingsCard(title: "Add Remote Host") {
            RemoteHostFullFormFields(
                draft: $addDraft,
                onSubmit: { submitAdd(backend: backend, connectAfterSave: true) }
            )

            if let inlineError {
                RemoteHostInlineErrorView(message: inlineError)
            }

            HStack(spacing: 8) {
                Button("Cancel") {
                    isAddingHost = false
                    addDraft = RemoteHostFormDraft()
                    addError = nil
                }
                .disabled(isSubmittingAdd)

                Spacer()

                if isSubmittingAdd {
                    ProgressView()
                        .controlSize(.small)
                }

                Button("Add") {
                    submitAdd(backend: backend, connectAfterSave: false)
                }
                .disabled(!canSubmit)

                Button("Add & Connect") {
                    submitAdd(backend: backend, connectAfterSave: true)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmit)
            }
        }
        .onChange(of: addDraft) { _, _ in
            if addError != nil { addError = nil }
        }
    }

    @ViewBuilder
    private func hostRow(host: RemoteHostInfo, backend: any Nd7Backend) -> some View {
        let isExpanded = expandedHostNames.contains(host.name)
        let isSaving = savingHostNames.contains(host.name)
        let isUpgrading = upgradingHostNames.contains(host.name)
        let isOutdated = host.isOutdated(comparedTo: backend.localDaemonVersion)

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: host.hostSymbolName)
                        .font(.system(size: 13))
                        .foregroundStyle(
                            host.state == .connected
                                ? Color(nsColor: PaneHeaderView.remoteAccentColor)
                                : .secondary
                        )
                        .frame(width: 22, height: 22)

                    Circle()
                        .fill(statusDotColor(for: host))
                        .frame(width: 7, height: 7)
                        .offset(x: 1, y: 1)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(host.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        SettingsHostBadge(
                            text: host.adHoc ? "SSH Config" : "Saved",
                            tint: host.adHoc ? .secondary : Color(nsColor: PaneHeaderView.remoteAccentColor)
                        )

                        if host.autoconnect {
                            SettingsHostBadge(text: "Auto", tint: .green)
                        }

                        if host.state == .connected {
                            let badge = host.rttMs.map { "\(host.transportDisplayName) · \($0)ms" }
                                ?? host.transportDisplayName
                            SettingsHostBadge(
                                text: badge,
                                tint: host.transport == .sshMux
                                    ? .indigo
                                    : Color(nsColor: PaneHeaderView.remoteAccentColor),
                                monospaced: true
                            )
                        } else if host.state == .authFailed {
                            SettingsHostBadge(text: "Auth Failed", tint: .red)
                        } else if host.state == .connecting || host.state == .reconnecting {
                            SettingsHostBadge(
                                text: host.state == .connecting ? "Connecting…" : "Reconnecting…",
                                tint: .orange
                            )
                        }

                        if isOutdated, let remoteVer = host.serverVersion {
                            SettingsHostBadge(
                                text: "v\(remoteVer) · Update",
                                tint: .orange,
                                monospaced: true
                            )
                        } else if let remoteVer = host.serverVersion {
                            SettingsHostBadge(
                                text: "v\(remoteVer)",
                                tint: .secondary,
                                monospaced: true
                            )
                        }
                    }

                    HStack(spacing: 6) {
                        Text(host.sshTarget)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        if let detail = Self.metadataSummary(for: host) {
                            Text("· \(detail)")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary.opacity(0.85))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if isUpgrading {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Updating…")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    } else if isOutdated {
                        Button("Update aimd") {
                            triggerUpgrade(for: host.name, backend: backend)
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(isSaving)
                    } else if host.state == .disconnected || host.state == .authFailed {
                        Button("Install / Update") {
                            triggerUpgrade(for: host.name, backend: backend)
                        }
                        .controlSize(.small)
                        .disabled(isSaving)
                    }

                    switch host.state {
                    case .connected:
                        Button("Disconnect") {
                            backend.disconnectRemoteHost(host.name)
                        }
                        .controlSize(.small)
                    case .connecting, .reconnecting:
                        Button(host.state == .connecting ? "Connecting…" : "Reconnecting…") {}
                            .controlSize(.small)
                            .disabled(true)
                    case .authFailed:
                        Button("Retry") {
                            backend.connectRemoteHost(host.name, completion: nil)
                        }
                        .controlSize(.small)
                    case .disconnected, .unknown:
                        Button("Connect") {
                            backend.connectRemoteHost(host.name, completion: nil)
                        }
                        .controlSize(.small)
                    }

                    Button(isExpanded ? "Cancel" : "Edit") {
                        if isExpanded {
                            collapseEditor(for: host.name)
                        } else {
                            editDrafts[host.name] = RemoteHostFormDraft(host: host)
                            editErrors.removeValue(forKey: host.name)
                            expandedHostNames.insert(host.name)
                        }
                    }
                    .controlSize(.small)
                    .disabled(isSaving)

                    Button(host.adHoc ? "Hide" : "Remove", role: .destructive) {
                        collapseEditor(for: host.name)
                        backend.removeRemoteHost(host.name)
                    }
                    .controlSize(.small)
                    .disabled(isSaving)
                }
            }

            if let msg = upgradeMessages[host.name] {
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            if let err = upgradeErrors[host.name] {
                RemoteHostInlineErrorView(message: err)
            }

            if isExpanded {
                inlineEditPanel(for: host, backend: backend, isSaving: isSaving)
            }
        }
    }

    private func triggerUpgrade(for hostName: String, backend: any Nd7Backend) {
        guard !upgradingHostNames.contains(hostName) else { return }
        upgradingHostNames.insert(hostName)
        upgradeErrors.removeValue(forKey: hostName)
        upgradeMessages[hostName] = "Downloading, verifying SHA-256, and deploying aimd over SSH…"
        backend.upgradeRemoteHost(hostName, version: nil) { result in
            upgradingHostNames.remove(hostName)
            switch result {
            case let .success(res):
                let tail = res.reconnected ? " and reconnected" : ""
                upgradeMessages[hostName] = "Installed aimd v\(res.installedVersion) (\(res.os)/\(res.arch))\(tail)."
            case let .failure(error):
                upgradeMessages.removeValue(forKey: hostName)
                upgradeErrors[hostName] = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func inlineEditPanel(
        for host: RemoteHostInfo,
        backend: any Nd7Backend,
        isSaving: Bool
    ) -> some View {
        let draftBinding = Binding<RemoteHostFormDraft>(
            get: { editDrafts[host.name] ?? RemoteHostFormDraft(host: host) },
            set: { newValue in
                editDrafts[host.name] = newValue
                if editErrors[host.name] != nil {
                    editErrors.removeValue(forKey: host.name)
                }
            }
        )
        let currentDraft = draftBinding.wrappedValue
        let existingHostNames = Set(backend.remoteHosts.map(\.name))
        let validation = currentDraft.validated(
            existingHostNames: existingHostNames,
            originalAlias: host.name
        )
        let editButtons = currentDraft.editButtons(for: host)
        let defaultPostSaveAction: RemoteHostPostSaveAction = {
            switch editButtons {
            case .saveAndConnect: .connect
            case .saveOnly: .none
            case .saveOrReconnect, .saveAndReconnectOnly: .reconnect
            }
        }()
        let inlineError: String? = {
            if let rpc = editErrors[host.name], !rpc.isEmpty { return rpc }
            if case let .failure(err) = validation { return err.message }
            return nil
        }()
        let canSave: Bool = {
            guard !isSaving else { return false }
            if case .success = validation { return true }
            return false
        }()

        VStack(alignment: .leading, spacing: 10) {
            if host.adHoc {
                Text("Discovered from ~/.ssh/config — saving customizes this host in ~/.config/aim/hosts.toml.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            RemoteHostFullFormFields(
                draft: draftBinding,
                onSubmit: {
                    submitEdit(
                        for: host,
                        draft: currentDraft,
                        backend: backend,
                        postSaveAction: defaultPostSaveAction
                    )
                }
            )

            if let inlineError {
                RemoteHostInlineErrorView(message: inlineError)
            }

            HStack(spacing: 8) {
                Button("Cancel") {
                    collapseEditor(for: host.name)
                }
                .controlSize(.small)
                .disabled(isSaving)

                Spacer()

                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                }

                switch editButtons {
                case .saveOnly:
                    Button("Save") {
                        submitEdit(for: host, draft: currentDraft, backend: backend, postSaveAction: .none)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
                case .saveAndReconnectOnly:
                    Button("Save & Reconnect") {
                        submitEdit(for: host, draft: currentDraft, backend: backend, postSaveAction: .reconnect)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
                case .saveOrReconnect:
                    Button("Save") {
                        submitEdit(for: host, draft: currentDraft, backend: backend, postSaveAction: .none)
                    }
                    .controlSize(.small)
                    .disabled(!canSave)

                    Button("Save & Reconnect") {
                        submitEdit(for: host, draft: currentDraft, backend: backend, postSaveAction: .reconnect)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
                case .saveAndConnect:
                    Button("Save") {
                        submitEdit(for: host, draft: currentDraft, backend: backend, postSaveAction: .none)
                    }
                    .controlSize(.small)
                    .disabled(!canSave)

                    Button("Save & Connect") {
                        submitEdit(for: host, draft: currentDraft, backend: backend, postSaveAction: .connect)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
    }

    private func collapseEditor(for hostName: String) {
        expandedHostNames.remove(hostName)
        editDrafts.removeValue(forKey: hostName)
        editErrors.removeValue(forKey: hostName)
    }

    private func submitAdd(backend: any Nd7Backend, connectAfterSave: Bool) {
        let existingNames = Set(backend.remoteHosts.map(\.name))
        guard !isSubmittingAdd,
              case let .success(input) = addDraft.validated(existingHostNames: existingNames)
        else { return }
        addError = nil
        isSubmittingAdd = true
        backend.addRemoteHost(
            name: input.name,
            sshTarget: input.sshTarget,
            autoconnect: input.autoconnect,
            quicHost: input.quicHost,
            quicPort: input.quicPort,
            tags: input.tags
        ) { result in
            isSubmittingAdd = false
            switch result {
            case .success:
                isAddingHost = false
                addDraft = RemoteHostFormDraft()
                addError = nil
                if connectAfterSave {
                    backend.connectRemoteHost(input.name, completion: nil)
                }
            case let .failure(error):
                addError = error.localizedDescription
            }
        }
    }

    private func submitEdit(
        for host: RemoteHostInfo,
        draft: RemoteHostFormDraft,
        backend: any Nd7Backend,
        postSaveAction: RemoteHostPostSaveAction
    ) {
        let existingHostNames = Set(backend.remoteHosts.map(\.name))
        guard !savingHostNames.contains(host.name),
              case let .success(input) = draft.validated(
                  existingHostNames: existingHostNames,
                  originalAlias: host.name
              )
        else { return }
        editErrors.removeValue(forKey: host.name)
        savingHostNames.insert(host.name)
        let originalName = host.name
        backend.updateRemoteHost(
            originalName: originalName,
            name: input.name,
            sshTarget: input.sshTarget,
            autoconnect: input.autoconnect,
            quicHost: input.quicHost,
            quicPort: input.quicPort,
            tags: input.tags
        ) { result in
            savingHostNames.remove(originalName)
            switch result {
            case .success:
                collapseEditor(for: originalName)
                switch postSaveAction {
                case .connect:
                    backend.connectRemoteHost(input.name, completion: nil)
                case .reconnect:
                    backend.reconnectRemoteHost(input.name, completion: nil)
                case .none:
                    break
                }
            case let .failure(error):
                editErrors[originalName] = error.localizedDescription
            }
        }
    }

    private func openHostsConfigFile() {
        let url = AimHostsConfig.defaultURL()
        do {
            try Self.ensureHostsFileExists(at: url)
            fileActionError = nil
            NSWorkspace.shared.open(url)
        } catch {
            fileActionError = "Failed to open hosts.toml: \(error.localizedDescription)"
        }
    }

    private func statusDotColor(for host: RemoteHostInfo) -> Color {
        switch host.state {
        case .connected:
            return host.transport == .sshMux
                ? Color(nsColor: PaneHeaderView.remoteAccentColor)
                : Color(red: 0.20, green: 0.78, blue: 0.35)
        case .connecting, .reconnecting:
            return Color.orange
        case .authFailed:
            return Color.red
        case .disconnected, .unknown:
            return Color.secondary.opacity(0.45)
        }
    }

    /// Creates `~/.config/aim/hosts.toml` with `0600` permissions if it does not yet exist.
    nonisolated static func ensureHostsFileExists(at url: URL = AimHostsConfig.defaultURL()) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            return
        }
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        if fd < 0 {
            if errno == EEXIST { return }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        _ = Darwin.fchmod(fd, S_IRUSR | S_IWUSR)
        _ = Darwin.close(fd)
    }

    /// Sorts hosts for Settings display: connected/active hosts first, then saved
    /// hosts, then discovered `~/.ssh/config` hosts, alphabetical within each tier.
    nonisolated static func sortedHosts(_ hosts: [RemoteHostInfo]) -> [RemoteHostInfo] {
        func tier(_ host: RemoteHostInfo) -> Int {
            switch host.state {
            case .connected, .connecting, .reconnecting:
                return 0
            case .disconnected, .authFailed, .unknown:
                return host.adHoc ? 2 : 1
            }
        }
        return hosts.sorted { lhs, rhs in
            let lt = tier(lhs)
            let rt = tier(rhs)
            if lt != rt { return lt < rt }
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.name < rhs.name
        }
    }

    nonisolated static func summaryText(connected: Int, saved: Int, discovered: Int) -> String {
        if connected == 0 && saved == 0 && discovered == 0 {
            return "No remote hosts configured"
        }
        var parts: [String] = []
        if connected > 0 {
            parts.append("\(connected) connected")
        }
        parts.append("\(saved) saved")
        if discovered > 0 {
            parts.append("\(discovered) from ~/.ssh/config")
        }
        return parts.joined(separator: " · ")
    }

    nonisolated static func metadataSummary(for host: RemoteHostInfo) -> String? {
        var parts: [String] = []
        if let qHost = host.quicHost, !qHost.isEmpty {
            if let qPort = host.quicPort {
                parts.append("QUIC \(qHost):\(qPort)")
            } else {
                parts.append("QUIC \(qHost)")
            }
        } else if let qPort = host.quicPort {
            parts.append("QUIC :\(qPort)")
        }
        if !host.tags.isEmpty {
            parts.append(host.tags.map { "#\($0)" }.joined(separator: " "))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private struct RemoteHostFullFormFields: View {
    @Binding var draft: RemoteHostFormDraft
    let onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RemoteHostPrimaryFields(draft: $draft, onSubmit: onSubmit)

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("QUIC Host")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("Optional direct IP / Tailscale host", text: $draft.quicHost)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(onSubmit)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("QUIC Port")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("Auto", text: $draft.quicPortText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(onSubmit)
                }
                .frame(width: 90)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Tags")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("gpu, prod", text: $draft.tagsText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(onSubmit)
                }
            }
        }
    }
}

private struct SettingsHostBadge: View {
    let text: String
    let tint: Color
    var monospaced: Bool = false

    var body: some View {
        Text(text)
            .font(
                monospaced
                    ? .system(size: 10, weight: .medium, design: .monospaced)
                    : .system(size: 10, weight: .semibold)
            )
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.14), in: Capsule())
    }
}
