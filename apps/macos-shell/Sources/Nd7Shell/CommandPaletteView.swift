import AppKit
import SwiftUI

import Nd7CoreModel

/// Active mode parsed from the Unified Command Palette's search prefix.
public enum CommandPaletteMode: Equatable, Sendable {
    /// Default (`⌘P`): MRU windows & agents with blocked/waiting pinned first.
    case windows(query: String)
    /// `>` prefix (`⇧⌘P` / `⌃⇧P`): executable Aim commands.
    case commands(query: String)
    /// `+` prefix: configured agent launchers (`[launchers.<id>]`).
    case launchers(query: String)
    /// `#` prefix: live-preview theme picker across all 41 bundled themes.
    case themes(query: String)

    public static func parse(_ raw: String) -> CommandPaletteMode {
        let trimmedLeading = raw.drop(while: { $0 == " " || $0 == "\t" })
        if let first = trimmedLeading.first {
            let rest = String(trimmedLeading.dropFirst()).trimmingCharacters(in: .whitespaces)
            switch first {
            case ">":
                return .commands(query: rest)
            case "+":
                return .launchers(query: rest)
            case "#":
                return .themes(query: rest)
            default:
                break
            }
        }
        return .windows(query: raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public var badgeTitle: String {
        switch self {
        case .windows: "Windows"
        case .commands: "Commands"
        case .launchers: "Launch Agent"
        case .themes: "Themes"
        }
    }

    public var prefixSymbol: String {
        switch self {
        case .windows: "magnifyingglass"
        case .commands: "chevron.right"
        case .launchers: "plus"
        case .themes: "paintpalette.fill"
        }
    }
}

/// How an agent launcher chosen from `+` mode should be spawned.
public enum LauncherSpawnTarget: Equatable, Sendable {
    case newWindow
    case splitRight
    case newSession
}

/// Rich window row displayed in the Unified Command Palette's Windows mode.
public struct PaletteWindowEntry: Identifiable, Equatable, Sendable {
    public let id: WindowID
    public let windowLabel: String
    public let sessionLabel: String
    public let program: ProgramKind
    public let attention: AgentAttentionState
    public let pendingPermissionCount: Int
    public let isBusy: Bool
    public let isCurrent: Bool
    public let isMuted: Bool
    public let workingDurationText: String?
    public let mruRank: Int
    public let host: String?

    public init(
        id: WindowID,
        windowLabel: String,
        sessionLabel: String,
        program: ProgramKind,
        attention: AgentAttentionState = .unknown,
        pendingPermissionCount: Int = 0,
        isBusy: Bool = false,
        isCurrent: Bool = false,
        isMuted: Bool = false,
        workingDurationText: String? = nil,
        mruRank: Int = Int.max,
        host: String? = nil
    ) {
        self.id = id
        self.windowLabel = windowLabel
        self.sessionLabel = sessionLabel
        self.program = program
        self.attention = attention
        self.pendingPermissionCount = pendingPermissionCount
        self.isBusy = isBusy
        self.isCurrent = isCurrent
        self.isMuted = isMuted
        self.workingDurationText = workingDurationText
        self.mruRank = mruRank
        self.host = host
    }

    public var needsAttention: Bool {
        pendingPermissionCount > 0 || attention == .blocked
    }
}

/// Orders and filters palette windows:
/// - Empty query: Needs-You agents first, then MRU recency order (current window
///   placed after the previous window when nothing is blocked so `⌘P ↩` bounces).
/// - Non-empty query: fuzzy match against window & session labels.
public func filterPaletteWindows(
    _ entries: [PaletteWindowEntry],
    query: String
) -> [PaletteWindowEntry] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
        return entries.sorted { lhs, rhs in
            if lhs.needsAttention != rhs.needsAttention {
                return lhs.needsAttention
            }
            if lhs.isCurrent != rhs.isCurrent {
                // Place current window right below MRU-1 so `⌘P ↩` bounces to
                // your previous window (or straight to a Needs-You agent).
                if lhs.isCurrent && rhs.mruRank < Int.max { return false }
                if rhs.isCurrent && lhs.mruRank < Int.max { return true }
            }
            if lhs.mruRank != rhs.mruRank {
                return lhs.mruRank < rhs.mruRank
            }
            return lhs.windowLabel.localizedCaseInsensitiveCompare(rhs.windowLabel) == .orderedAscending
        }
    }

    let scored: [(index: Int, score: Int, item: PaletteWindowEntry)] = entries.enumerated().compactMap {
        index, item in
        let titleScore = fuzzyScore(query: trimmed, candidate: item.windowLabel).map { $0 + 500 }
        let hostToken = item.host.map { "@\($0) \($0)" } ?? "local this mac"
        let combinedScore = fuzzyScore(
            query: trimmed,
            candidate: "\(hostToken) \(item.sessionLabel) \(item.windowLabel)"
        )
        guard var best = [titleScore, combinedScore].compactMap({ $0 }).max() else {
            return nil
        }
        if item.needsAttention { best += 120 }
        return (index, best, item)
    }
    return scored
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }
        .map(\.item)
}

/// Filters configured agent launchers for `+` mode.
public func filterPaletteLaunchers(
    _ launchers: [AimConfig.PaneLauncher],
    query: String
) -> [AimConfig.PaneLauncher] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return launchers }
    return launchers.enumerated().compactMap { idx, item -> (Int, Int, AimConfig.PaneLauncher)? in
        let haystack = "\(item.name) \(item.id) \(item.command) \(item.args.joined(separator: " "))"
        guard let score = fuzzyScore(query: trimmed, candidate: haystack) else { return nil }
        return (idx, score, item)
    }
    .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
    .map(\.2)
}

/// Unified VS Code-style Liquid Glass Command Palette (`⌘P` / `⇧⌘P` / `⌃⇧P`).
struct CommandPaletteOverlay: View {
    enum SubMode: Equatable {
        case palette
        case renameWindow
        case renameSession
    }

    let initialQuery: String
    let windows: [PaletteWindowEntry]
    let commands: [QuickActionItem]
    let currentWindowTitle: String
    let currentSessionTitle: String
    let settings: AppSettings
    let onSelectWindow: (WindowID) -> Void
    let onRunCommand: (String) -> Void
    let onLaunchAgent: (AimConfig.PaneLauncher, LauncherSpawnTarget) -> Void
    let onRenameWindow: (String) -> Void
    let onRenameSession: (String) -> Void
    let onDismiss: () -> Void

    @State private var rawQuery: String
    @State private var subMode: SubMode = .palette
    @State private var renameDraft = ""
    @State private var selectedIndex = 0
    @State private var themeBeforePreview: String?
    @State private var focusToken = 0
    @State private var selectAllOnFocus = false

    init(
        initialQuery: String,
        windows: [PaletteWindowEntry],
        commands: [QuickActionItem],
        currentWindowTitle: String,
        currentSessionTitle: String,
        settings: AppSettings,
        onSelectWindow: @escaping (WindowID) -> Void,
        onRunCommand: @escaping (String) -> Void,
        onLaunchAgent: @escaping (AimConfig.PaneLauncher, LauncherSpawnTarget) -> Void,
        onRenameWindow: @escaping (String) -> Void,
        onRenameSession: @escaping (String) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.initialQuery = initialQuery
        self.windows = windows
        self.commands = commands
        self.currentWindowTitle = currentWindowTitle
        self.currentSessionTitle = currentSessionTitle
        self.settings = settings
        self.onSelectWindow = onSelectWindow
        self.onRunCommand = onRunCommand
        self.onLaunchAgent = onLaunchAgent
        self.onRenameWindow = onRenameWindow
        self.onRenameSession = onRenameSession
        self.onDismiss = onDismiss
        _rawQuery = State(initialValue: initialQuery)
    }

    private var theme: AppTheme { settings.theme }
    private var mode: CommandPaletteMode { CommandPaletteMode.parse(rawQuery) }

    private var filteredWindows: [PaletteWindowEntry] {
        guard case let .windows(q) = mode else { return [] }
        return filterPaletteWindows(windows, query: q)
    }

    private var fallbackCommands: [QuickActionItem] {
        guard case let .windows(q) = mode, !q.isEmpty, filteredWindows.isEmpty else { return [] }
        return Array(filterQuickActions(commands, query: q).prefix(8))
    }

    private var filteredCommands: [QuickActionItem] {
        guard case let .commands(q) = mode else { return [] }
        return filterQuickActions(commands, query: q)
    }

    private var filteredLaunchers: [AimConfig.PaneLauncher] {
        guard case let .launchers(q) = mode else { return [] }
        return filterPaletteLaunchers(settings.launchers, query: q)
    }

    private var filteredThemes: [AppTheme] {
        guard case let .themes(q) = mode else { return [] }
        let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ThemeCatalog.all }
        return ThemeCatalog.all.enumerated().compactMap { idx, preset -> (Int, Int, AppTheme)? in
            guard let score = fuzzyScore(
                query: trimmed,
                candidate: "\(preset.name) \(preset.id) \(preset.appearance.rawValue)"
            ) else { return nil }
            return (idx, score, preset)
        }
        .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
        .map(\.2)
    }

    private var currentRowCount: Int {
        switch mode {
        case .windows:
            return filteredWindows.isEmpty ? fallbackCommands.count : filteredWindows.count
        case .commands:
            return filteredCommands.count
        case .launchers:
            return filteredLaunchers.count
        case .themes:
            return filteredThemes.count
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(theme.isDark ? 0.34 : 0.18)
                .ignoresSafeArea()
                .onTapGesture { cancelAndDismiss() }

            VStack(spacing: 0) {
                if subMode == .palette {
                    paletteHeader
                } else {
                    renameHeader
                }
                Divider().overlay(theme.foregroundColor.opacity(0.08))
                if subMode == .palette {
                    paletteBody
                    Divider().overlay(theme.foregroundColor.opacity(0.08))
                    paletteFooter
                } else {
                    renameFooter
                }
            }
            .frame(width: 560)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(theme.sidebarBackgroundColor.opacity(theme.isDark ? 0.62 : 0.72))
                    )
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(theme.foregroundColor.opacity(0.14), lineWidth: 1)
            )
            .shadow(color: .black.opacity(theme.isDark ? 0.55 : 0.22), radius: 34, y: 16)
            .padding(.top, 52)
        }
        .onAppear {
            selectAllOnFocus = false
            focusToken += 1
            syncThemePreviewForMode()
        }
        .onDisappear {
            restoreThemePreviewIfNeeded()
        }
        .onChange(of: rawQuery) { _, _ in
            selectedIndex = 0
            syncThemePreviewForMode()
        }
        .onChange(of: selectedIndex) { _, _ in
            previewSelectedThemeIfNeeded()
        }
    }

    private var paletteHeader: some View {
        HStack(spacing: 9) {
            Image(systemName: mode.prefixSymbol)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(theme.cursorColor)
                .frame(width: 18)

            Text(mode.badgeTitle)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(theme.cursorColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(theme.cursorColor.opacity(0.16), in: .rect(cornerRadius: 5, style: .continuous))

            FocusableTextField(
                text: $rawQuery,
                placeholder: placeholderForMode,
                font: .systemFont(ofSize: 14, weight: .regular),
                textColor: theme.foregroundNSColor.withAlphaComponent(0.95),
                focusToken: focusToken,
                selectAllOnFocus: selectAllOnFocus,
                interceptArrows: true,
                onMoveUp: {
                    selectedIndex = moveSwitcherSelection(selectedIndex, delta: -1, count: currentRowCount)
                },
                onMoveDown: {
                    selectedIndex = moveSwitcherSelection(selectedIndex, delta: 1, count: currentRowCount)
                },
                onSubmit: { submitCurrentSelection() },
                onEscape: { cancelAndDismiss() }
            )
            .frame(height: 22)

            if !rawQuery.isEmpty {
                Button {
                    selectAllOnFocus = false
                    rawQuery = ""
                    focusToken += 1
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.foregroundColor.opacity(0.45))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var placeholderForMode: String {
        switch mode {
        case .windows: "Go to window or agent (type >, +, #)…"
        case .commands: "Type a command…"
        case .launchers: "Launch configured agent…"
        case .themes: "Preview \(ThemeCatalog.all.count) themes…"
        }
    }

    private func scrollTargetID(for index: Int) -> String? {
        switch mode {
        case .windows:
            let wins = filteredWindows
            if !wins.isEmpty {
                return wins.indices.contains(index) ? wins[index].id.rawValue : nil
            }
            let fallback = fallbackCommands
            return fallback.indices.contains(index) ? fallback[index].id : nil
        case .commands:
            let list = filteredCommands
            return list.indices.contains(index) ? list[index].id : nil
        case .launchers:
            let list = filteredLaunchers
            return list.indices.contains(index) ? list[index].id : nil
        case .themes:
            let list = filteredThemes
            return list.indices.contains(index) ? list[index].id : nil
        }
    }

    @ViewBuilder
    private var paletteBody: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    switch mode {
                    case .windows:
                        let wins = filteredWindows
                        if !wins.isEmpty {
                            ForEach(Array(wins.enumerated()), id: \.element.id.rawValue) { idx, entry in
                                windowRow(entry: entry, isSelected: idx == selectedIndex)
                                    .id(entry.id.rawValue)
                                    .onTapGesture {
                                        commitWindow(entry.id)
                                    }
                            }
                        } else {
                            let fallback = fallbackCommands
                            if !fallback.isEmpty {
                                sectionHeader("Matching Commands")
                                ForEach(Array(fallback.enumerated()), id: \.element.id) { idx, item in
                                    commandRow(item: item, isSelected: idx == selectedIndex)
                                        .id(item.id)
                                        .onTapGesture {
                                            commitCommand(item)
                                        }
                                }
                            } else {
                                emptyState("No matching windows or commands")
                            }
                        }

                    case .commands:
                        let list = filteredCommands
                        if list.isEmpty {
                            emptyState("No matching commands")
                        } else {
                            ForEach(Array(list.enumerated()), id: \.element.id) { idx, item in
                                commandRow(item: item, isSelected: idx == selectedIndex)
                                    .id(item.id)
                                    .onTapGesture {
                                        commitCommand(item)
                                    }
                            }
                        }

                    case .launchers:
                        let list = filteredLaunchers
                        if list.isEmpty {
                            emptyState("No configured agent launchers match")
                        } else {
                            ForEach(Array(list.enumerated()), id: \.element.id) { idx, launcher in
                                launcherRow(launcher: launcher, isSelected: idx == selectedIndex)
                                    .id(launcher.id)
                                    .onTapGesture {
                                        let mods = NSApp.currentEvent?.modifierFlags ?? []
                                        let target: LauncherSpawnTarget = mods.contains(.option)
                                            ? .splitRight
                                            : (mods.contains(.shift) ? .newSession : .newWindow)
                                        commitLauncher(launcher, target: target)
                                    }
                            }
                        }

                    case .themes:
                        let list = filteredThemes
                        if list.isEmpty {
                            emptyState("No matching themes")
                        } else {
                            ForEach(Array(list.enumerated()), id: \.element.id) { idx, preset in
                                themeRow(preset: preset, isSelected: idx == selectedIndex)
                                    .id(preset.id)
                                    .onTapGesture {
                                        commitTheme(preset)
                                    }
                            }
                        }
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: 370)
            .onChange(of: selectedIndex) { _, next in
                if let targetID = scrollTargetID(for: next) {
                    proxy.scrollTo(targetID, anchor: .center)
                }
            }
            .onChange(of: rawQuery) { _, _ in
                if let firstID = scrollTargetID(for: 0) {
                    proxy.scrollTo(firstID, anchor: .top)
                }
            }
        }
    }

    private var paletteFooter: some View {
        HStack(spacing: 12) {
            modeChip(">", label: "Commands", active: {
                if case .commands = mode { return true }
                return false
            }()) {
                selectAllOnFocus = false
                rawQuery = "> "
                focusToken += 1
            }
            modeChip("+", label: "Agent", active: {
                if case .launchers = mode { return true }
                return false
            }()) {
                selectAllOnFocus = false
                rawQuery = "+ "
                focusToken += 1
            }
            modeChip("#", label: "Themes", active: {
                if case .themes = mode { return true }
                return false
            }()) {
                selectAllOnFocus = false
                rawQuery = "# "
                focusToken += 1
            }
            Spacer()
            if case .launchers = mode {
                Text("↩ Win · ⌥↩ Split · ⇧↩ Session")
                    .font(.system(size: 10.5))
                    .foregroundStyle(theme.foregroundColor.opacity(0.45))
            } else {
                Text("↑↓ Navigate · ↩ Select · ⎋ Close")
                    .font(.system(size: 10.5))
                    .foregroundStyle(theme.foregroundColor.opacity(0.45))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func modeChip(
        _ prefix: String,
        label: String,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(prefix)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(active ? theme.cursorColor : theme.foregroundColor.opacity(0.65))
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(active ? theme.foregroundColor.opacity(0.92) : theme.foregroundColor.opacity(0.55))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(
                active ? theme.cursorColor.opacity(0.16) : theme.foregroundColor.opacity(0.06),
                in: .rect(cornerRadius: 5, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(theme.foregroundColor.opacity(0.45))
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 2)
    }

    private func emptyState(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(theme.foregroundColor.opacity(0.45))
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 26)
    }

    private func windowRow(entry: PaletteWindowEntry, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            ProgramIconView(program: entry.program, size: 20, darkMode: theme.isDark)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(entry.windowLabel)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.foregroundColor.opacity(0.94))
                        .lineLimit(1)
                    if entry.isMuted {
                        Image(systemName: "bell.slash.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(theme.foregroundColor.opacity(0.45))
                    }
                }
                HStack(spacing: 6) {
                    if let host = entry.host {
                        Text("@\(host)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color(nsColor: PaneHeaderView.remoteAccentColor))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 0.5)
                            .background(
                                Color(nsColor: PaneHeaderView.remoteAccentColor).opacity(0.16),
                                in: .capsule
                            )
                    }
                    Text(entry.sessionLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.foregroundColor.opacity(0.48))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if entry.needsAttention {
                Text(entry.pendingPermissionCount > 0 ? "Approval" : "Needs You")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.16), in: .capsule)
            } else if entry.attention == .working || entry.isBusy {
                HStack(spacing: 4) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.cursorColor)
                    if let elapsed = entry.workingDurationText {
                        Text(elapsed)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(theme.cursorColor.opacity(0.85))
                    }
                }
            } else if entry.attention == .done {
                Text("Done")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.14), in: .capsule)
            } else if entry.isCurrent {
                Text("Current")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(theme.foregroundColor.opacity(0.5))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? theme.selectionColor.opacity(0.75) : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private func commandRow(item: QuickActionItem, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: item.symbol)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(item.isDestructive ? Color.red : item.category.tint)
                .frame(width: 24, height: 24)
                .background(
                    (item.isDestructive ? Color.red : item.category.tint).opacity(0.14),
                    in: .rect(cornerRadius: 6, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(
                        item.isDestructive ? Color.red : theme.foregroundColor.opacity(0.94)
                    )
                    .lineLimit(1)
                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.foregroundColor.opacity(0.48))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if let badge = item.badge {
                Text(badge)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(theme.foregroundColor.opacity(0.65))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(theme.foregroundColor.opacity(0.08), in: .capsule)
            }

            if let shortcut = item.shortcut, !shortcut.isEmpty {
                Text(shortcut)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.foregroundColor.opacity(0.58))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(theme.foregroundColor.opacity(0.08), in: .rect(cornerRadius: 5))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? theme.selectionColor.opacity(0.75) : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private func launcherRow(launcher: AimConfig.PaneLauncher, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            ProgramIconView(program: launcher.icon, size: 20, darkMode: theme.isDark)
            VStack(alignment: .leading, spacing: 1) {
                Text(launcher.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.foregroundColor.opacity(0.94))
                HStack(spacing: 6) {
                    Text(([launcher.command] + launcher.args).joined(separator: " "))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.foregroundColor.opacity(0.5))
                        .lineLimit(1)
                    if !launcher.env.isEmpty {
                        Text("· \(launcher.env.count) env")
                            .font(.system(size: 10.5))
                            .foregroundStyle(theme.foregroundColor.opacity(0.45))
                    }
                }
            }
            Spacer(minLength: 8)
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
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? theme.selectionColor.opacity(0.75) : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private func themeRow(preset: AppTheme, isSelected: Bool) -> some View {
        let swatches = [
            preset.background,
            preset.foreground,
            preset.cursor,
            preset.ansi.count > 4 ? preset.ansi[4] : preset.cursor,
        ]
        return HStack(spacing: 10) {
            HStack(spacing: 2) {
                ForEach(Array(swatches.enumerated()), id: \.offset) { _, hex in
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(Color(nsColor: parseHexColor(hex) ?? .gray))
                        .frame(width: 9, height: 16)
                }
            }
            .padding(2)
            .background(Color.black.opacity(0.22), in: .rect(cornerRadius: 4, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(preset.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.foregroundColor.opacity(0.94))
                Text(preset.isDark ? "Dark theme" : "Light theme")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.foregroundColor.opacity(0.48))
            }

            Spacer()

            if preset.id == (themeBeforePreview ?? settings.themeID) {
                Text("Current")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(theme.foregroundColor.opacity(0.5))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? theme.selectionColor.opacity(0.75) : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private var renameHeader: some View {
        HStack(spacing: 9) {
            Image(systemName: "pencil")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(theme.cursorColor)
            Text(subMode == .renameWindow ? "Rename Window" : "Rename Session")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.cursorColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(theme.cursorColor.opacity(0.16), in: .rect(cornerRadius: 5, style: .continuous))
            FocusableTextField(
                text: $renameDraft,
                placeholder: subMode == .renameWindow ? "Window name" : "Session name",
                font: .systemFont(ofSize: 14, weight: .regular),
                textColor: theme.foregroundNSColor.withAlphaComponent(0.95),
                focusToken: focusToken,
                selectAllOnFocus: true,
                interceptArrows: false,
                onSubmit: { commitRename() },
                onEscape: { cancelAndDismiss() }
            )
            .frame(height: 22)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var renameFooter: some View {
        HStack {
            Text("↩ Save · ⎋ Cancel")
                .font(.system(size: 11))
                .foregroundStyle(theme.foregroundColor.opacity(0.48))
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Selection & Dispatch

    private func submitCurrentSelection() {
        switch mode {
        case .windows:
            if !filteredWindows.isEmpty, filteredWindows.indices.contains(selectedIndex) {
                commitWindow(filteredWindows[selectedIndex].id)
            } else if fallbackCommands.indices.contains(selectedIndex) {
                commitCommand(fallbackCommands[selectedIndex])
            }
        case .commands:
            if filteredCommands.indices.contains(selectedIndex) {
                commitCommand(filteredCommands[selectedIndex])
            }
        case .launchers:
            if filteredLaunchers.indices.contains(selectedIndex) {
                let mods = NSApp.currentEvent?.modifierFlags ?? []
                let target: LauncherSpawnTarget = mods.contains(.option)
                    ? .splitRight
                    : (mods.contains(.shift) ? .newSession : .newWindow)
                commitLauncher(filteredLaunchers[selectedIndex], target: target)
            }
        case .themes:
            if filteredThemes.indices.contains(selectedIndex) {
                commitTheme(filteredThemes[selectedIndex])
            }
        }
    }

    private func commitWindow(_ id: WindowID) {
        restoreThemePreviewIfNeeded()
        onDismiss()
        onSelectWindow(id)
    }

    private func commitCommand(_ item: QuickActionItem) {
        restoreThemePreviewIfNeeded()
        if item.id == "windows.rename" {
            subMode = .renameWindow
            renameDraft = currentWindowTitle
            selectAllOnFocus = true
            focusToken += 1
            return
        }
        if item.id == "windows.rename_session" {
            subMode = .renameSession
            renameDraft = currentSessionTitle
            selectAllOnFocus = true
            focusToken += 1
            return
        }
        if item.id == "appearance.switch_theme" || item.id == "appearance.choose_theme" {
            selectAllOnFocus = false
            rawQuery = "# "
            focusToken += 1
            return
        }
        onDismiss()
        onRunCommand(item.id)
    }

    private func commitLauncher(_ launcher: AimConfig.PaneLauncher, target: LauncherSpawnTarget) {
        restoreThemePreviewIfNeeded()
        onDismiss()
        onLaunchAgent(launcher, target)
    }

    private func commitTheme(_ preset: AppTheme) {
        themeBeforePreview = nil
        settings.themeID = preset.id
        onDismiss()
    }

    private func commitRename() {
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentMode = subMode
        onDismiss()
        guard !trimmed.isEmpty else { return }
        if currentMode == .renameWindow {
            onRenameWindow(trimmed)
        } else if currentMode == .renameSession {
            onRenameSession(trimmed)
        }
    }

    private func syncThemePreviewForMode() {
        if case .themes = mode {
            if themeBeforePreview == nil {
                themeBeforePreview = settings.themeID
            }
            previewSelectedThemeIfNeeded()
        } else {
            restoreThemePreviewIfNeeded()
        }
    }

    private func previewSelectedThemeIfNeeded() {
        guard case .themes = mode,
              filteredThemes.indices.contains(selectedIndex)
        else { return }
        let target = filteredThemes[selectedIndex].id
        if settings.themeID != target {
            settings.themeID = target
        }
    }

    private func restoreThemePreviewIfNeeded() {
        if let original = themeBeforePreview {
            themeBeforePreview = nil
            if settings.themeID != original {
                settings.themeID = original
            }
        }
    }

    private func cancelAndDismiss() {
        restoreThemePreviewIfNeeded()
        onDismiss()
    }
}
