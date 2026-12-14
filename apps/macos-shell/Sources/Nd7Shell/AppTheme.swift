import AppKit
import Foundation
import SwiftUI

import Nd7TerminalSurface

/// Light or dark window appearance paired with a theme.
public enum ThemeAppearance: String, Codable, Equatable, Sendable {
    case dark
    case light
}

/// One visual theme for ND7 (chrome + terminal palette), starting with the 41
/// themes shipped in Rex.
public struct AppTheme: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let appearance: ThemeAppearance
    public let background: String
    public let foreground: String
    public let cursor: String
    public let cursorText: String
    public let selectionBackground: String
    public let selectionForeground: String
    public let ansi: [String]

    public var isDark: Bool { appearance == .dark }

    public var backgroundNSColor: NSColor { parseHexColor(background) ?? .black }
    public var foregroundNSColor: NSColor { parseHexColor(foreground) ?? .white }
    public var cursorNSColor: NSColor { parseHexColor(cursor) ?? .controlAccentColor }
    public var selectionNSColor: NSColor { parseHexColor(selectionBackground) ?? .selectedTextBackgroundColor }
    public var ansiNSColors: [NSColor] { ansi.compactMap(parseHexColor) }

    public var backgroundColor: Color { Color(nsColor: backgroundNSColor) }
    public var foregroundColor: Color { Color(nsColor: foregroundNSColor) }
    public var cursorColor: Color { Color(nsColor: cursorNSColor) }
    public var selectionColor: Color { Color(nsColor: selectionNSColor) }

    /// Accent border color used to frame the focused pane in a split layout.
    public var focusRingColor: NSColor {
        cursorNSColor.withAlphaComponent(isDark ? 0.75 : 0.85)
    }

    /// Subtle hairline border for unfocused pane cards.
    public var cardBorderColor: NSColor {
        isDark
            ? NSColor.white.withAlphaComponent(0.11)
            : NSColor.black.withAlphaComponent(0.12)
    }

    /// Subtle tint for the pane header strip.
    public var headerTintColor: NSColor {
        isDark
            ? NSColor.white.withAlphaComponent(0.035)
            : NSColor.black.withAlphaComponent(0.035)
    }

    /// Hairline dividing the pane header from the terminal canvas.
    public var headerDividerColor: NSColor {
        isDark
            ? NSColor.white.withAlphaComponent(0.08)
            : NSColor.black.withAlphaComponent(0.08)
    }

    /// Builds a `TerminalAppearance` combining this theme's palette with user
    /// typography and cursor preferences.
    public func terminalAppearance(
        fontSize: Double,
        fontFamily: String,
        cursorStyle: TerminalCursorStyle,
        cursorBlink: Bool
    ) -> TerminalAppearance {
        let size = CGFloat(fontSize)
        let font = NSFont(name: fontFamily, size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        return TerminalAppearance(
            font: font,
            foreground: foregroundNSColor,
            background: backgroundNSColor,
            cursorColor: cursorNSColor,
            selectionColor: selectionNSColor,
            palette: ansiNSColors,
            cursorStyle: cursorStyle,
            cursorBlink: cursorBlink
        )
    }
}

/// Parses `#RRGGBB` or `RRGGBB` into an sRGB `NSColor`.
public func parseHexColor(_ hex: String) -> NSColor? {
    let cleaned = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
    guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else { return nil }
    let r = CGFloat((value >> 16) & 0xFF) / 255.0
    let g = CGFloat((value >> 8) & 0xFF) / 255.0
    let b = CGFloat(value & 0xFF) / 255.0
    return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
}

/// Loads and indexes the bundled Rex theme catalog.
public enum ThemeCatalog {
    public static let defaultThemeID = "ink-meridian"

    /// All built-in themes in display order.
    public static let all: [AppTheme] = {
        guard let url = Bundle.module.url(forResource: "themes", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([AppTheme].self, from: data),
              !decoded.isEmpty
        else {
            return [fallbackTheme]
        }
        return decoded
    }()

    /// Looks up a theme by id, falling back to `defaultTheme`.
    public static func theme(id: String) -> AppTheme {
        all.first { $0.id == id } ?? defaultTheme
    }

    public static var defaultTheme: AppTheme {
        all.first { $0.id == defaultThemeID } ?? all[0]
    }

    private static let fallbackTheme = AppTheme(
        id: "ink-meridian",
        name: "Ink Meridian",
        appearance: .dark,
        background: "#101623",
        foreground: "#ccd6ea",
        cursor: "#83a8f2",
        cursorText: "#101623",
        selectionBackground: "#26365a",
        selectionForeground: "#e6eeff",
        ansi: [
            "#1a2336", "#e06c75", "#7ec699", "#e5c07b",
            "#61afef", "#c678dd", "#56b6c2", "#abb2bf",
            "#5c677d", "#f08a92", "#98d8b0", "#f2d399",
            "#83a8f2", "#d69ae8", "#78ced8", "#e6eeff",
        ]
    )
}
