import AppKit
import SwiftUI

import Nd7CoreModel
import Nd7TerminalSurface

/// Sections shown in the ND7 Settings window sidebar.
public enum SettingsSection: String, CaseIterable, Identifiable, Sendable {
    case general
    case interface
    case themes
    case terminal
    case notifications
    case shortcuts

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: "General"
        case .interface: "Interface"
        case .themes: "Themes"
        case .terminal: "Terminal"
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
        case .notifications: .red
        case .shortcuts: .orange
        }
    }

    var searchKeywords: String {
        switch self {
        case .general: "general exit close shell process reset defaults"
        case .interface: "interface sidebar busy dots headers spacing chrome stats htop cpu ram memory heat temperature disk"
        case .themes: "themes colors palette dark light rex appearance"
        case .terminal: "terminal font typography size cursor block underline bar blink"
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
        onSendTestNotification: (@MainActor () -> Void)? = nil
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
            navigation: navigation,
            onSendTestNotification: onSendTestNotification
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
    @Bindable var navigation: SettingsNavigation
    let onSendTestNotification: (@MainActor () -> Void)?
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
                        GeneralSettingsPane(settings: settings)
                    case .interface:
                        InterfaceSettingsPane(settings: settings)
                    case .themes:
                        ThemesSettingsPane(settings: settings)
                    case .terminal:
                        TerminalSettingsPane(settings: settings)
                    case .notifications:
                        NotificationsSettingsPane(
                            settings: settings,
                            onSendTest: onSendTestNotification
                        )
                    case .shortcuts:
                        ShortcutsSettingsPane()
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

    var body: some View {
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
                subtitle: "Automatically close a pane when the shell exits with status 0 (exit / ⌃D). Non-zero exits stay open so errors remain readable.",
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
                subtitle: "Keep a lightweight menu bar companion showing live nd7d sessions even when Aim is quit ([menu_bar] enabled in config.toml).",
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

private struct TerminalSettingsPane: View {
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
            HStack(spacing: 6) {
                Text("~/nd7 $")
                    .font(previewFont)
                    .foregroundStyle(theme.foregroundColor)
                cursorPreview(theme: theme)
                Spacer()
            }
            .padding(12)
            .background(theme.backgroundColor, in: .rect(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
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
        }
    }

    private var previewFont: Font {
        let size = CGFloat(min(settings.fontSize, 22))
        if let custom = NSFont(name: settings.fontFamily, size: size) {
            return Font(custom)
        }
        return .system(size: size, design: .monospaced)
    }

    @ViewBuilder
    private func cursorPreview(theme: AppTheme) -> some View {
        let height = CGFloat(min(settings.fontSize, 22)) * 1.15
        switch settings.cursorStyle {
        case .block:
            Rectangle()
                .fill(theme.cursorColor)
                .frame(width: max(8, height * 0.52), height: height)
        case .underline:
            Rectangle()
                .fill(theme.cursorColor)
                .frame(width: max(8, height * 0.52), height: 2.5)
                .offset(y: height * 0.42)
        case .bar:
            Rectangle()
                .fill(theme.cursorColor)
                .frame(width: 2.5, height: height)
        }
    }

    private func ansi(_ theme: AppTheme, _ index: Int) -> Color {
        guard index < theme.ansi.count, let color = parseHexColor(theme.ansi[index]) else {
            return theme.foregroundColor
        }
        return Color(nsColor: color)
    }
}

private struct ShortcutsSettingsPane: View {
    private let entries: [(String, String)] = [
        ("New Window", "⌘T"),
        ("New Session", "⇧⌘N"),
        ("Rename Session", "⇧⌘E"),
        ("Split Right", "⌘D"),
        ("Split Down", "⇧⌘D"),
        ("Close Pane", "⌘W"),
        ("Focus Neighboring Pane", "⌥⌘← / → / ↑ / ↓"),
        ("Toggle Pane Zoom", "⇧⌘↩"),
        ("Quick Actions", "⇧⌘P"),
        ("Switch Window", "⌘K"),
        ("Toggle Sidebar", "⌃⌘S"),
        ("Bigger / Smaller / Reset Font", "⌘+ / ⌘- / ⌘0"),
        ("Settings", "⌘,"),
        ("Open config.toml", "⇧⌘,"),
        ("Reload Config", "⇧⌘R"),
        ("Enter Full Screen", "⌃⌘F"),
    ]

    var body: some View {
        SettingsCard(title: "Keyboard Shortcuts") {
            ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                if index > 0 {
                    Divider().opacity(0.22)
                }
                HStack {
                    Text(entry.0)
                        .font(.system(size: 13))
                    Spacer()
                    Text(entry.1)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.primary.opacity(0.08), in: .rect(cornerRadius: 5))
                }
            }
        }
    }
}

private struct NotificationsSettingsPane: View {
    @Bindable var settings: AppSettings
    let onSendTest: (@MainActor () -> Void)?

    var body: some View {
        SettingsCard(title: "System Notifications") {
            SettingsToggleRow(
                title: "Enable notifications",
                subtitle: "Deliver native macOS Notification Center alerts ([notifications] enabled in config.toml). Clicking a notification jumps directly to that window and pane.",
                isOn: $settings.notificationsEnabled
            )
            Divider().opacity(0.25)
            SettingsToggleRow(
                title: "Play notification sound",
                subtitle: "Use the default macOS alert chime when delivering notifications.",
                isOn: $settings.notificationsSound
            )
            .disabled(!settings.notificationsEnabled)
            .opacity(settings.notificationsEnabled ? 1.0 : 0.5)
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

        SettingsCard(title: "Triggers") {
            SettingsToggleRow(
                title: "Agent waiting for input or approval",
                subtitle: "Notify when Claude Code, Codex, or another hooked agent enters the blocked state.",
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
                        Text("Prompts for macOS Notification permission if needed and delivers a sample banner.")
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
