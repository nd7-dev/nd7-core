import Foundation

import Nd7CoreModel

/// One window entry used by fuzzy window-switching helpers and tests.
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
