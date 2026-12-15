import AppKit
import SwiftUI

import Nd7CoreModel

/// One window entry shown in the `⌘K` switcher.
public struct SwitcherItem: Identifiable, Equatable, Sendable {
    public let id: WindowID
    public let windowLabel: String
    public let sessionLabel: String
    public let program: ProgramKind
    public let isBusy: Bool
    public let isCurrent: Bool

    public init(
        id: WindowID,
        windowLabel: String,
        sessionLabel: String,
        program: ProgramKind,
        isBusy: Bool,
        isCurrent: Bool
    ) {
        self.id = id
        self.windowLabel = windowLabel
        self.sessionLabel = sessionLabel
        self.program = program
        self.isBusy = isBusy
        self.isCurrent = isCurrent
    }
}

/// Scores a case-insensitive subsequence match of `query` against `candidate`.
/// Returns `nil` when not every character of the trimmed query appears in order.
/// Higher scores indicate stronger matches (prefix, word boundaries, consecutive runs).
public func fuzzyScore(query: String, candidate: String) -> Int? {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return 0 }

    let needle = Array(trimmed.lowercased())
    let haystack = Array(candidate.lowercased())
    guard needle.count <= haystack.count else { return nil }

    var score = 0
    var needleIndex = 0
    var lastMatchIndex: Int?

    for (index, char) in haystack.enumerated() {
        guard needleIndex < needle.count else { break }
        if char == needle[needleIndex] {
            score += 1
            if let last = lastMatchIndex, index == last + 1 {
                score += 10
            }
            if index == 0 || isWordBoundary(haystack[index - 1]) {
                score += 12
            }
            lastMatchIndex = index
            needleIndex += 1
        }
    }

    guard needleIndex == needle.count else { return nil }
    if haystack.starts(with: needle) {
        score += 20
    }
    return score * 100 - haystack.count
}

private func isWordBoundary(_ character: Character) -> Bool {
    character.isWhitespace || character == "-" || character == "_" || character == "/" || character == "#"
}

/// Filters and ranks switcher items for `query`.
///
/// Matches against the window label first and falls back to `"<session> <window>"`
/// so typing a session name narrows directly to its windows. Ties preserve the
/// original workspace order.
public func filterSwitcherItems(_ items: [SwitcherItem], query: String) -> [SwitcherItem] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return items }

    let scored: [(index: Int, score: Int, item: SwitcherItem)] = items.enumerated().compactMap {
        index, item in
        let titleScore = fuzzyScore(query: trimmed, candidate: item.windowLabel).map { $0 + 500 }
        let combinedScore = fuzzyScore(
            query: trimmed,
            candidate: "\(item.sessionLabel) \(item.windowLabel)"
        )
        guard let best = [titleScore, combinedScore].compactMap({ $0 }).max() else {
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

/// Wraps selection movement inside `0 ..< count`.
public func moveSwitcherSelection(_ current: Int, delta: Int, count: Int) -> Int {
    guard count > 0 else { return 0 }
    let next = (current + delta) % count
    return next < 0 ? next + count : next
}

/// Builds the ordered list of switcher entries from the workspace's sessions.
public func switcherItems(
    from sessions: [Session], currentWindow: WindowID
) -> [SwitcherItem] {
    sessions.flatMap { session in
        session.windows.map { window in
            let focused = window.focusedBlock ?? window.layout.leaves.first
            let program = focused.flatMap { window.blocks[$0] }?.program ?? .shell
            let isBusy = window.blocks.values.contains { $0.activity == .busy }
            return SwitcherItem(
                id: window.id,
                windowLabel: window.label,
                sessionLabel: session.label,
                program: program,
                isBusy: isBusy,
                isCurrent: window.id == currentWindow
            )
        }
    }
}

/// Floating Liquid Glass `⌘K` switcher overlay.
struct WindowSwitcherOverlay: View {
    let backend: any Nd7Backend
    let shown: ShownWindow
    let settings: AppSettings
    let onSelect: (WindowID) -> Void
    let onDismiss: () -> Void

    @State private var query = ""
    @State private var selectedIndex = 0
    @State private var focusToken = 0

    private var filtered: [SwitcherItem] {
        filterSwitcherItems(
            switcherItems(from: backend.sessions, currentWindow: shown.id),
            query: query
        )
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture { onDismiss() }

            card
                .padding(.top, 72)
                .padding(.horizontal, 24)
        }
        .onAppear {
            focusToken += 1
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.upArrow) {
            selectedIndex = moveSwitcherSelection(selectedIndex, delta: -1, count: filtered.count)
            return .handled
        }
        .onKeyPress(.downArrow) {
            selectedIndex = moveSwitcherSelection(selectedIndex, delta: 1, count: filtered.count)
            return .handled
        }
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
        .onKeyPress(.return) {
            commitSelection()
            return .handled
        }
    }

    private var card: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                FocusableTextField(
                    text: $query,
                    placeholder: "Switch window or session…",
                    font: .systemFont(ofSize: 15),
                    textColor: settings.theme.foregroundNSColor,
                    focusToken: focusToken,
                    selectAllOnFocus: false,
                    interceptArrows: true,
                    onMoveUp: {
                        selectedIndex = moveSwitcherSelection(
                            selectedIndex, delta: -1, count: filtered.count
                        )
                    },
                    onMoveDown: {
                        selectedIndex = moveSwitcherSelection(
                            selectedIndex, delta: 1, count: filtered.count
                        )
                    },
                    onSubmit: { commitSelection() },
                    onEscape: { onDismiss() }
                )
                .frame(height: 22)
                Text("esc")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.08), in: .rect(cornerRadius: 4))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()
                .overlay(Color.white.opacity(0.10))

            if filtered.isEmpty {
                Text("No matching windows")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, item in
                                SwitcherRow(item: item, selected: index == selectedIndex)
                                    .id(item.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        onSelect(item.id)
                                    }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 320)
                    .onChange(of: selectedIndex) { _, newValue in
                        guard filtered.indices.contains(newValue) else { return }
                        proxy.scrollTo(filtered[newValue].id, anchor: .center)
                    }
                }
            }
        }
        .frame(width: 460)
        .glassEffect(.regular, in: .rect(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.45), radius: 28, y: 12)
    }

    private func commitSelection() {
        guard filtered.indices.contains(selectedIndex) else {
            onDismiss()
            return
        }
        onSelect(filtered[selectedIndex].id)
    }
}

private struct SwitcherRow: View {
    let item: SwitcherItem
    let selected: Bool

    var body: some View {
        let icon = sidebarIcon(for: item.program)
        HStack(spacing: 10) {
            Image(systemName: icon.symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(icon.tint.gradient, in: .rect(cornerRadius: 5, style: .continuous))

            Text(item.windowLabel)
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .lineLimit(1)

            Spacer(minLength: 12)

            if item.isBusy {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            Text(item.sessionLabel)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            selected ? Color.white.opacity(0.14) : Color.clear,
            in: .rect(cornerRadius: 8, style: .continuous)
        )
    }
}
