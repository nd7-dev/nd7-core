import AppKit
import SwiftUI

import Nd7CoreModel
import Nd7TerminalSurface

/// Logical group for commands shown in the Quick Actions (`⌃⇧P`) palette.
public enum QuickActionCategory: String, CaseIterable, Identifiable, Sendable {
    case panes
    case windows
    case terminal
    case typography
    case appearance
    case view
    case settings
    case themes

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .panes: "Panes & Splits"
        case .windows: "Windows & Sessions"
        case .terminal: "Terminal"
        case .typography: "Typography & Cursor"
        case .appearance: "Appearance & Themes"
        case .view: "View & Window"
        case .settings: "Settings & Config"
        case .themes: "Themes"
        }
    }

    var tint: Color {
        switch self {
        case .panes: .blue
        case .windows: .indigo
        case .terminal: .teal
        case .typography: .cyan
        case .appearance: .purple
        case .view: .mint
        case .settings: .orange
        case .themes: .pink
        }
    }
}

/// One executable command entry in the Quick Actions (`⌃⇧P`) palette.
public struct QuickActionItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String?
    public let category: QuickActionCategory
    public let symbol: String
    public let shortcut: String?
    public let badge: String?
    public let keywords: String
    public let swatchColors: [String]?
    public let isDestructive: Bool
    /// When `true`, the item appears only while filtering (e.g. individual
    /// theme presets or jump-to-window targets), keeping the default catalog
    /// scannable while allowing instant one-step search.
    public let requiresSearch: Bool

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        category: QuickActionCategory,
        symbol: String,
        shortcut: String? = nil,
        badge: String? = nil,
        keywords: String = "",
        swatchColors: [String]? = nil,
        isDestructive: Bool = false,
        requiresSearch: Bool = false
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.category = category
        self.symbol = symbol
        self.shortcut = shortcut
        self.badge = badge
        self.keywords = keywords
        self.swatchColors = swatchColors
        self.isDestructive = isDestructive
        self.requiresSearch = requiresSearch
    }
}

/// Filters and ranks Quick Actions for `query`.
///
/// An empty query returns all top-level commands (`!requiresSearch`) in their
/// natural category order. A non-empty query searches across every item
/// (including themes and open windows), weighting title hits above category and
/// keyword hits.
public func filterQuickActions(_ items: [QuickActionItem], query: String) -> [QuickActionItem] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        return items.filter { !$0.requiresSearch }
    }

    let scored: [(index: Int, score: Int, item: QuickActionItem)] = items.enumerated().compactMap {
        index, item in
        let titleScore = fuzzyScore(query: trimmed, candidate: item.title).map {
            $0 + (item.requiresSearch ? 350 : 550)
        }
        let categoryTitleScore = fuzzyScore(
            query: trimmed,
            candidate: "\(item.category.title) \(item.title)"
        ).map { $0 + 180 }
        let fullText = [item.title, item.subtitle ?? "", item.category.title, item.keywords]
            .joined(separator: " ")
        let keywordScore = fuzzyScore(query: trimmed, candidate: fullText)

        guard let best = [titleScore, categoryTitleScore, keywordScore].compactMap({ $0 }).max() else {
            return nil
        }
        return (index, best, item)
    }

    return scored
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }
        .map(\.item)
}

/// Formats a `config.toml` keybinding override (or default display string) into
/// macOS keycap notation (e.g. `"ctrl+shift+p"` → `"⌃⇧P"`).
public func formatShortcutDisplay(_ spec: String) -> String {
    guard let parsed = parseKeybinding(spec) else { return spec }
    var out = ""
    if parsed.modifiers.contains(.control) { out += "⌃" }
    if parsed.modifiers.contains(.option) { out += "⌥" }
    if parsed.modifiers.contains(.shift) { out += "⇧" }
    if parsed.modifiers.contains(.command) { out += "⌘" }

    let key: String
    switch parsed.keyEquivalent {
    case "\r": key = "↩"
    case "\t": key = "⇥"
    case "\u{1B}": key = "⎋"
    case " ": key = "Space"
    case String(UnicodeScalar(NSEvent.SpecialKey.leftArrow.rawValue)!): key = "←"
    case String(UnicodeScalar(NSEvent.SpecialKey.rightArrow.rawValue)!): key = "→"
    case String(UnicodeScalar(NSEvent.SpecialKey.upArrow.rawValue)!): key = "↑"
    case String(UnicodeScalar(NSEvent.SpecialKey.downArrow.rawValue)!): key = "↓"
    default: key = parsed.keyEquivalent.uppercased()
    }
    return out + key
}

/// Floating Liquid Glass Quick Actions (`⌃⇧P`) command palette with instant
/// fuzzy search, live-preview theme picker sub-mode, and inline window rename.
struct QuickActionsOverlay: View {
    enum Mode: Equatable {
        case commands
        case themePicker
        case renameWindow
        case renameSession
    }

    let items: [QuickActionItem]
    let currentWindowTitle: String
    let currentSessionTitle: String
    let settings: AppSettings
    let onRun: (String) -> Void
    let onRenameWindow: (String) -> Void
    let onRenameSession: (String) -> Void
    let onDismiss: () -> Void

    @State private var mode: Mode = .commands
    @State private var query = ""
    @State private var renameDraft = ""
    @State private var selectedIndex = 0
    @State private var themeBeforePreview: String?
    @State private var focusToken = 0
    @State private var selectAllOnFocus = false

    private var theme: AppTheme { settings.theme }

    private var filteredCommands: [QuickActionItem] {
        filterQuickActions(items, query: query)
    }

    private var filteredThemes: [AppTheme] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ThemeCatalog.all }
        return ThemeCatalog.all
            .enumerated()
            .compactMap { index, preset -> (Int, Int, AppTheme)? in
                let candidate = "\(preset.name) \(preset.appearance.rawValue)"
                guard let score = fuzzyScore(query: trimmed, candidate: candidate) else { return nil }
                return (index, score, preset)
            }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.0 < rhs.0
            }
            .map(\.2)
    }

    private var activeCount: Int {
        switch mode {
        case .commands: filteredCommands.count
        case .themePicker: filteredThemes.count
        case .renameWindow, .renameSession: 0
        }
    }

    private var isRenameMode: Bool {
        mode == .renameWindow || mode == .renameSession
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(theme.isDark ? 0.34 : 0.18)
                .ignoresSafeArea()
                .onTapGesture { cancelAndDismiss() }

            card
                .padding(.top, 60)
                .padding(.horizontal, 24)
        }
        .onAppear {
            requestInputFocus(selectAll: false)
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
            if mode == .themePicker {
                previewSelectedTheme()
            }
        }
        .onChange(of: selectedIndex) { _, _ in
            if mode == .themePicker {
                previewSelectedTheme()
            }
        }
        .onKeyPress(.upArrow) {
            guard !isRenameMode else { return .ignored }
            selectedIndex = moveSwitcherSelection(selectedIndex, delta: -1, count: activeCount)
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard !isRenameMode else { return .ignored }
            selectedIndex = moveSwitcherSelection(selectedIndex, delta: 1, count: activeCount)
            return .handled
        }
        .onKeyPress(.escape) {
            handleEscape()
            return .handled
        }
        .onKeyPress(.return) {
            commitCurrent()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "np"), phases: .down) { press in
            guard press.modifiers == .control, !isRenameMode else { return .ignored }
            let delta = press.characters == "n" ? 1 : -1
            selectedIndex = moveSwitcherSelection(selectedIndex, delta: delta, count: activeCount)
            return .handled
        }
    }

    private var card: some View {
        VStack(spacing: 0) {
            headerBar

            Divider()
                .overlay(theme.foregroundColor.opacity(0.10))

            switch mode {
            case .commands:
                commandsBody
            case .themePicker:
                themePickerBody
            case .renameWindow, .renameSession:
                renameBody
            }

            Divider()
                .overlay(theme.foregroundColor.opacity(0.08))

            footerBar
        }
        .frame(width: 560)
        .background(
            theme.backgroundColor.opacity(theme.isDark ? 0.62 : 0.72),
            in: .rect(cornerRadius: 16, style: .continuous)
        )
        .glassEffect(.regular, in: .rect(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(theme.foregroundColor.opacity(theme.isDark ? 0.14 : 0.12), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(theme.isDark ? 0.50 : 0.22), radius: 30, y: 14)
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            if mode != .commands {
                Button {
                    exitSubMode()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .bold))
                        Text(
                            mode == .themePicker
                                ? "Themes"
                                : (mode == .renameSession ? "Rename Session" : "Rename Window")
                        )
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(theme.foregroundColor.opacity(0.9))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(theme.foregroundColor.opacity(0.10), in: .rect(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            } else {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.cursorColor)
            }

            QuickActionsTextField(
                text: isRenameMode ? $renameDraft : $query,
                placeholder: headerPlaceholder,
                fontSize: isRenameMode ? 15 : 14.5,
                textColor: theme.foregroundNSColor,
                focusToken: focusToken,
                selectAllOnFocus: selectAllOnFocus,
                interceptArrows: !isRenameMode,
                onMoveUp: {
                    selectedIndex = moveSwitcherSelection(selectedIndex, delta: -1, count: activeCount)
                },
                onMoveDown: {
                    selectedIndex = moveSwitcherSelection(selectedIndex, delta: 1, count: activeCount)
                },
                onSubmit: { commitCurrent() },
                onEscape: { handleEscape() }
            )
            .frame(height: 22)

            if !isRenameMode {
                Text("\(activeCount)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(theme.foregroundColor.opacity(0.07), in: .rect(cornerRadius: 4))
            }

            Text("esc")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(theme.foregroundColor.opacity(0.08), in: .rect(cornerRadius: 4))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var commandsBody: some View {
        let list = filteredCommands
        let isSearching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        if list.isEmpty {
            VStack(spacing: 6) {
                Text("No matching actions")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("Try “split”, “font”, “theme”, “cursor”, “clear”, or “settings”")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { index, item in
                            if !isSearching && (index == 0 || list[index - 1].category != item.category) {
                                Text(item.category.title)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(theme.foregroundColor.opacity(0.45))
                                    .textCase(.uppercase)
                                    .padding(.horizontal, 10)
                                    .padding(.top, index == 0 ? 4 : 10)
                                    .padding(.bottom, 3)
                            }
                            QuickActionRow(
                                item: item,
                                selected: index == selectedIndex,
                                showCategory: isSearching,
                                theme: theme
                            )
                            .id(item.id)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                executeCommand(item)
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 380)
                .onChange(of: selectedIndex) { _, newValue in
                    guard list.indices.contains(newValue) else { return }
                    proxy.scrollTo(list[newValue].id, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private var themePickerBody: some View {
        let presets = filteredThemes
        if presets.isEmpty {
            Text("No matching themes")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(presets.enumerated()), id: \.element.id) { index, preset in
                            ThemePickerRow(
                                preset: preset,
                                selected: index == selectedIndex,
                                isActive: preset.id == settings.themeID,
                                theme: theme
                            )
                            .id(preset.id)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                settings.themeID = preset.id
                                themeBeforePreview = nil
                                onDismiss()
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 380)
                .onChange(of: selectedIndex) { _, newValue in
                    guard presets.indices.contains(newValue) else { return }
                    proxy.scrollTo(presets[newValue].id, anchor: .center)
                }
            }
        }
    }

    private var renameBody: some View {
        let target = mode == .renameSession ? currentSessionTitle : currentWindowTitle
        return HStack(spacing: 10) {
            Image(systemName: "pencil.line")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Text("Press Return to rename “\(target)” or Escape to go back.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 18)
    }

    private var footerBar: some View {
        HStack(spacing: 14) {
            switch mode {
            case .commands:
                hintPair("↑↓", "Navigate")
                hintPair("↩", "Run")
                hintPair("⇧⌘P", "Toggle")
            case .themePicker:
                hintPair("↑↓", "Live Preview")
                hintPair("↩", "Apply Theme")
                hintPair("esc", "Restore")
            case .renameWindow, .renameSession:
                hintPair("↩", "Save Name")
                hintPair("esc", "Back")
            }
            Spacer()
            Text(AimBrand.productName)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(theme.foregroundColor.opacity(0.4))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    private func hintPair(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.foregroundColor.opacity(0.75))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(theme.foregroundColor.opacity(0.08), in: .rect(cornerRadius: 4))
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(theme.foregroundColor.opacity(0.5))
        }
    }

    private func commitCurrent() {
        switch mode {
        case .commands:
            let list = filteredCommands
            guard list.indices.contains(selectedIndex) else {
                cancelAndDismiss()
                return
            }
            executeCommand(list[selectedIndex])

        case .themePicker:
            let presets = filteredThemes
            if presets.indices.contains(selectedIndex) {
                settings.themeID = presets[selectedIndex].id
            }
            themeBeforePreview = nil
            onDismiss()

        case .renameWindow:
            let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                onRenameWindow(trimmed)
            }
            onDismiss()

        case .renameSession:
            let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                onRenameSession(trimmed)
            }
            onDismiss()
        }
    }

    private func executeCommand(_ item: QuickActionItem) {
        switch item.id {
        case "appearance.switch_theme":
            themeBeforePreview = settings.themeID
            query = ""
            mode = .themePicker
            if let currentIdx = ThemeCatalog.all.firstIndex(where: { $0.id == settings.themeID }) {
                selectedIndex = currentIdx
            } else {
                selectedIndex = 0
            }
            requestInputFocus(selectAll: false)

        case "windows.rename":
            renameDraft = currentWindowTitle
            mode = .renameWindow
            requestInputFocus(selectAll: true)

        case "windows.rename_session":
            renameDraft = currentSessionTitle
            mode = .renameSession
            requestInputFocus(selectAll: true)

        default:
            onRun(item.id)
        }
    }

    private func previewSelectedTheme() {
        let presets = filteredThemes
        guard presets.indices.contains(selectedIndex) else { return }
        settings.themeID = presets[selectedIndex].id
    }

    private func exitSubMode() {
        if mode == .themePicker, let original = themeBeforePreview {
            settings.themeID = original
            themeBeforePreview = nil
        }
        mode = .commands
        query = ""
        selectedIndex = 0
        requestInputFocus(selectAll: false)
    }

    private var headerPlaceholder: String {
        switch mode {
        case .commands:
            "Quick Actions — type a command, setting, or theme…"
        case .themePicker:
            "Filter \(ThemeCatalog.all.count) themes (arrows preview live)…"
        case .renameWindow:
            "Window name…"
        case .renameSession:
            "Session name…"
        }
    }

    private func requestInputFocus(selectAll: Bool) {
        selectAllOnFocus = selectAll
        focusToken += 1
    }

    private func handleEscape() {
        if mode != .commands {
            exitSubMode()
        } else {
            cancelAndDismiss()
        }
    }

    private func cancelAndDismiss() {
        if let original = themeBeforePreview {
            settings.themeID = original
            themeBeforePreview = nil
        }
        onDismiss()
    }
}

private struct QuickActionRow: View {
    let item: QuickActionItem
    let selected: Bool
    let showCategory: Bool
    let theme: AppTheme

    var body: some View {
        HStack(spacing: 10) {
            if let swatches = item.swatchColors, !swatches.isEmpty {
                SwatchIcon(hexes: swatches)
            } else {
                Image(systemName: item.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(item.isDestructive ? Color.red : .white)
                    .frame(width: 22, height: 22)
                    .background(
                        (item.isDestructive ? Color.red.opacity(0.22) : item.category.tint).gradient,
                        in: .rect(cornerRadius: 6, style: .continuous)
                    )
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(
                            item.isDestructive
                                ? Color.red
                                : theme.foregroundColor.opacity(selected ? 0.98 : 0.88)
                        )
                        .lineLimit(1)
                    if showCategory {
                        Text(item.category.title)
                            .font(.system(size: 10.5))
                            .foregroundStyle(theme.foregroundColor.opacity(0.42))
                            .lineLimit(1)
                    }
                }
                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.foregroundColor.opacity(0.48))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 10)

            if let badge = item.badge {
                Text(badge)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(theme.foregroundColor.opacity(0.76))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(theme.foregroundColor.opacity(0.09), in: .rect(cornerRadius: 5))
            }

            if let shortcut = item.shortcut, !shortcut.isEmpty {
                Text(shortcut)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.foregroundColor.opacity(selected ? 0.82 : 0.52))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(theme.foregroundColor.opacity(0.08), in: .rect(cornerRadius: 5))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6.5)
        .background(
            selected ? theme.sidebarSelectionColor : Color.clear,
            in: .rect(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    selected ? theme.sidebarSelectionBorderColor : Color.clear,
                    lineWidth: 0.75
                )
        )
    }
}

private struct ThemePickerRow: View {
    let preset: AppTheme
    let selected: Bool
    let isActive: Bool
    let theme: AppTheme

    var body: some View {
        HStack(spacing: 10) {
            SwatchIcon(hexes: [
                preset.background,
                preset.foreground,
                preset.cursor,
                preset.ansi.count > 4 ? preset.ansi[4] : preset.cursor,
            ])

            Text(preset.name)
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .foregroundStyle(theme.foregroundColor.opacity(selected ? 0.98 : 0.86))
                .lineLimit(1)

            Spacer()

            Text(preset.isDark ? "Dark" : "Light")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(theme.foregroundColor.opacity(0.5))

            if isActive {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.cursorColor)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6.5)
        .background(
            selected ? theme.sidebarSelectionColor : Color.clear,
            in: .rect(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    selected ? theme.sidebarSelectionBorderColor : Color.clear,
                    lineWidth: 0.75
                )
        )
    }
}

private struct SwatchIcon: View {
    let hexes: [String]

    var body: some View {
        let bg = parseHexColor(hexes.first ?? "#0D0E10").map(Color.init(nsColor:)) ?? .black
        let accent = parseHexColor(hexes.dropFirst(2).first ?? hexes.last ?? "#24A148")
            .map(Color.init(nsColor:)) ?? .green
        let fg = parseHexColor(hexes.dropFirst().first ?? "#F2F2EE")
            .map(Color.init(nsColor:)) ?? .white

        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(bg)
            HStack(spacing: 2) {
                Circle().fill(fg).frame(width: 5, height: 5)
                Circle().fill(accent).frame(width: 5, height: 5)
            }
        }
        .frame(width: 22, height: 22)
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
        )
    }
}

/// AppKit-backed single-line input for `QuickActionsOverlay` that reliably
/// claims `NSWindow.firstResponder` on mount and mode transitions (such as
/// clicking "Rename Current Window…" or "Rename Current Session…"), optionally
/// selecting the existing text so typing replaces it immediately.
private struct QuickActionsTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let fontSize: CGFloat
    let textColor: NSColor
    let focusToken: Int
    let selectAllOnFocus: Bool
    let interceptArrows: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onSubmit: () -> Void
    let onEscape: () -> Void

    final class FocusableTextField: NSTextField {
        var onAttachToWindow: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                onAttachToWindow?()
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: QuickActionsTextField
        var lastHandledFocusToken: Int = -1

        init(_ parent: QuickActionsTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                guard parent.interceptArrows else { return false }
                parent.onMoveUp()
                return true
            case #selector(NSResponder.moveDown(_:)):
                guard parent.interceptArrows else { return false }
                parent.onMoveDown()
                return true
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEscape()
                return true
            default:
                return false
            }
        }

        func claimFocus(on field: NSTextField, selectAll: Bool) {
            DispatchQueue.main.async {
                guard let window = field.window else { return }
                if window.firstResponder !== field.currentEditor() {
                    window.makeFirstResponder(field)
                }
                if selectAll {
                    field.currentEditor()?.selectAll(nil)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> FocusableTextField {
        let field = FocusableTextField()
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.stringValue = text
        field.placeholderString = placeholder
        field.font = .systemFont(ofSize: fontSize)
        field.textColor = textColor
        field.onAttachToWindow = { [weak field, weak coordinator = context.coordinator] in
            guard let field, let coordinator else { return }
            coordinator.lastHandledFocusToken = coordinator.parent.focusToken
            coordinator.claimFocus(on: field, selectAll: coordinator.parent.selectAllOnFocus)
        }
        return field
    }

    func updateNSView(_ field: FocusableTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text {
            field.stringValue = text
        }
        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
        }
        let targetFont = NSFont.systemFont(ofSize: fontSize)
        if field.font != targetFont {
            field.font = targetFont
        }
        field.textColor = textColor

        if context.coordinator.lastHandledFocusToken != focusToken {
            context.coordinator.lastHandledFocusToken = focusToken
            context.coordinator.claimFocus(on: field, selectAll: selectAllOnFocus)
        }
    }
}
