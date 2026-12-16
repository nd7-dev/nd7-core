import AppKit
import SwiftUI

import Nd7CoreModel
import Nd7TerminalSurface

/// Logical group for commands shown in the Unified Command Palette (`>` mode).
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

/// One executable command entry in the Unified Command Palette (`>` mode).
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

    let queryTokens = trimmed
        .split(whereSeparator: \.isWhitespace)
        .map(String.init)

    let scored: [(index: Int, score: Int, item: QuickActionItem)] = items.enumerated().compactMap {
        index, item in
        let titleScore = fuzzyScore(query: trimmed, candidate: item.title).map {
            $0 + (item.requiresSearch ? 350 : 550)
        }
        let tokenScore = scoreQuickActionTokens(queryTokens, item: item)

        guard let best = [titleScore, tokenScore].compactMap({ $0 }).max() else {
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

private func scoreQuickActionTokens(_ tokens: [String], item: QuickActionItem) -> Int? {
    guard !tokens.isEmpty else { return nil }
    let categoryWords = splitSearchTerms(item.category.title)
    let subtitleWords = item.subtitle.map(splitSearchTerms) ?? []
    let keywordWords = splitSearchTerms(item.keywords)

    var totalScore = 0
    for token in tokens {
        let titleHit = fuzzyScore(query: token, candidate: item.title).map { $0 + 240 }
        let categoryHit = categoryWords
            .compactMap { fuzzyScore(query: token, candidate: $0) }
            .max()
            .map { $0 + 120 }
        let subtitleHit = subtitleWords
            .compactMap { fuzzyScore(query: token, candidate: $0) }
            .max()
            .map { $0 + 100 }
        let keywordHit = keywordWords
            .compactMap { fuzzyScore(query: token, candidate: $0) }
            .max()

        guard let bestToken = [titleHit, categoryHit, subtitleHit, keywordHit]
            .compactMap({ $0 })
            .max()
        else {
            return nil
        }
        totalScore += bestToken
    }

    return totalScore / tokens.count + (item.requiresSearch ? 0 : 120)
}

private func splitSearchTerms(_ text: String) -> [String] {
    text
        .split { ch in
            ch.isWhitespace || ch == "/" || ch == ":" || ch == "," || ch == "&" || ch == "(" || ch == ")"
        }
        .map(String.init)
        .filter { !$0.isEmpty }
}

/// Formats a `config.toml` keybinding override (or default display string) into
/// macOS keycap notation (e.g. `"ctrl+shift+p"` → `"⌃⇧P"`).
public func formatShortcutDisplay(_ spec: String) -> String {
    let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || AimConfig.Keybindings.isUnboundSpec(trimmed) {
        return ""
    }
    guard let parsed = parseKeybinding(trimmed) else { return spec }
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
    case "\u{08}": key = "⌫"
    case String(UnicodeScalar(NSEvent.SpecialKey.deleteForward.rawValue)!): key = "⌦"
    case String(UnicodeScalar(NSEvent.SpecialKey.leftArrow.rawValue)!): key = "←"
    case String(UnicodeScalar(NSEvent.SpecialKey.rightArrow.rawValue)!): key = "→"
    case String(UnicodeScalar(NSEvent.SpecialKey.upArrow.rawValue)!): key = "↑"
    case String(UnicodeScalar(NSEvent.SpecialKey.downArrow.rawValue)!): key = "↓"
    case String(UnicodeScalar(NSEvent.SpecialKey.home.rawValue)!): key = "↖"
    case String(UnicodeScalar(NSEvent.SpecialKey.end.rawValue)!): key = "↘"
    case String(UnicodeScalar(NSEvent.SpecialKey.pageUp.rawValue)!): key = "⇞"
    case String(UnicodeScalar(NSEvent.SpecialKey.pageDown.rawValue)!): key = "⇟"
    case String(UnicodeScalar(NSEvent.SpecialKey.f1.rawValue)!): key = "F1"
    case String(UnicodeScalar(NSEvent.SpecialKey.f2.rawValue)!): key = "F2"
    case String(UnicodeScalar(NSEvent.SpecialKey.f3.rawValue)!): key = "F3"
    case String(UnicodeScalar(NSEvent.SpecialKey.f4.rawValue)!): key = "F4"
    case String(UnicodeScalar(NSEvent.SpecialKey.f5.rawValue)!): key = "F5"
    case String(UnicodeScalar(NSEvent.SpecialKey.f6.rawValue)!): key = "F6"
    case String(UnicodeScalar(NSEvent.SpecialKey.f7.rawValue)!): key = "F7"
    case String(UnicodeScalar(NSEvent.SpecialKey.f8.rawValue)!): key = "F8"
    case String(UnicodeScalar(NSEvent.SpecialKey.f9.rawValue)!): key = "F9"
    case String(UnicodeScalar(NSEvent.SpecialKey.f10.rawValue)!): key = "F10"
    case String(UnicodeScalar(NSEvent.SpecialKey.f11.rawValue)!): key = "F11"
    case String(UnicodeScalar(NSEvent.SpecialKey.f12.rawValue)!): key = "F12"
    default: key = parsed.keyEquivalent.uppercased()
    }
    return out + key
}
