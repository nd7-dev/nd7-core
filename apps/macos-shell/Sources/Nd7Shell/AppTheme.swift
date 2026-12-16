import AppKit
import Foundation
import SwiftUI

import Nd7CoreModel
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
        cursorNSColor.withAlphaComponent(isDark ? 0.78 : 0.85)
    }

    /// Subtle specular glass rim border around popped-up terminal windows.
    public var cardBorderColor: NSColor {
        foregroundNSColor.withAlphaComponent(isDark ? 0.14 : 0.14)
    }

    /// Translucent theme tint layered over the window's behind-window frosted
    /// vibrancy base layer so wallpaper depth shows through in the theme's hue.
    public var baseLayerTintColor: NSColor {
        backgroundNSColor.withAlphaComponent(isDark ? 0.62 : 0.72)
    }

    /// Translucent Liquid Glass tint for each popped-up terminal card.
    public var glassTintColor: NSColor {
        backgroundNSColor.withAlphaComponent(isDark ? 0.84 : 0.90)
    }

    /// Blended surface color for the Settings sidebar and secondary chrome.
    public var sidebarBackgroundNSColor: NSColor {
        let target: NSColor = isDark ? .white : .black
        return backgroundNSColor.blended(withFraction: isDark ? 0.04 : 0.035, of: target)
            ?? backgroundNSColor
    }

    public var sidebarBackgroundColor: Color {
        Color(nsColor: sidebarBackgroundNSColor)
    }

    /// Base window background for opaque secondary windows (e.g. Settings).
    public var windowBackgroundNSColor: NSColor {
        backgroundNSColor
    }

    /// Translucent selection capsule for the active window row on the back layer.
    public var sidebarSelectionColor: Color {
        let base = foregroundNSColor.withAlphaComponent(isDark ? 0.11 : 0.09)
        let accented = selectionNSColor.withAlphaComponent(isDark ? 0.28 : 0.22)
        return Color(nsColor: base.blended(withFraction: 0.45, of: accented) ?? base)
    }

    /// Subtle specular hairline around the selected back-layer row pill.
    public var sidebarSelectionBorderColor: Color {
        foregroundColor.opacity(isDark ? 0.12 : 0.10)
    }

    /// Seamless pane header background: matches the glass terminal card.
    public var headerTintColor: NSColor {
        .clear
    }

    /// Ultra-subtle hairline separating the pane header from the terminal canvas.
    public var headerDividerColor: NSColor {
        foregroundNSColor.withAlphaComponent(isDark ? 0.06 : 0.07)
    }

    /// Returns a copy with explicit `[colors]` overrides from `config.toml`
    /// applied on top of this preset.
    public func applying(overrides: AimConfig.Colors) -> AppTheme {
        AppTheme(
            id: id,
            name: name,
            appearance: appearance,
            background: overrides.background ?? background,
            foreground: overrides.foreground ?? foreground,
            cursor: overrides.cursor ?? cursor,
            cursorText: cursorText,
            selectionBackground: overrides.selectionBackground ?? selectionBackground,
            selectionForeground: selectionForeground,
            ansi: overrides.palette ?? ansi
        )
    }

    /// Builds a `TerminalAppearance` combining this theme's palette with user
    /// typography, cursor, and interaction preferences.
    public func terminalAppearance(
        fontSize: Double,
        fontFamily: String,
        cursorStyle: TerminalCursorStyle,
        cursorBlink: Bool,
        cursorAnimation: TerminalCursorAnimation = .off,
        cursorAnimationDurationMs: Double = 100.0,
        cursorTrailLength: Double = 0.55,
        cursorAnimateTyping: Bool = true,
        copyOnSelect: Bool = false,
        optionAsAlt: Int32 = 2,
        macosEditingShortcuts: Bool = true,
        ligatures: Bool = true,
        backgroundOpacity: Double = 1.0
    ) -> TerminalAppearance {
        let size = CGFloat(fontSize)
        let font = NSFontManager.shared.font(
            withFamily: fontFamily, traits: [], weight: 5, size: size
        )
            ?? NSFont(name: fontFamily, size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        return TerminalAppearance(
            font: font,
            fontFamily: fontFamily,
            foreground: foregroundNSColor,
            background: backgroundNSColor,
            cursorColor: cursorNSColor,
            selectionColor: selectionNSColor,
            palette: ansiNSColors,
            cursorStyle: cursorStyle,
            cursorBlink: cursorBlink,
            cursorAnimation: cursorAnimation,
            cursorAnimationDurationMs: cursorAnimationDurationMs,
            cursorTrailLength: cursorTrailLength,
            cursorAnimateTyping: cursorAnimateTyping,
            copyOnSelect: copyOnSelect,
            optionAsAlt: optionAsAlt,
            macosEditingShortcuts: macosEditingShortcuts,
            ligatures: ligatures,
            backgroundOpacity: backgroundOpacity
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

/// Loads and indexes Aim's built-in brand presets plus the bundled Rex theme catalog.
public enum ThemeCatalog {
    public static let defaultThemeID = "aim-dark"

    /// Aim's official dark and light brand themes (`#0D0E10` / `#F2F2EE` / `#24A148`).
    public static let aimDark = AppTheme(
        id: "aim-dark",
        name: "Aim Dark",
        appearance: .dark,
        background: "#0D0E10",
        foreground: "#F2F2EE",
        cursor: "#24A148",
        cursorText: "#0D0E10",
        selectionBackground: "#1F3B29",
        selectionForeground: "#F2F2EE",
        ansi: [
            "#181A1F", "#E06C75", "#24A148", "#E5C07B",
            "#61AFEF", "#C678DD", "#56B6C2", "#D8D8D2",
            "#5C6370", "#F08A92", "#42BE65", "#F2D399",
            "#83A8F2", "#D69AE8", "#78CED8", "#F2F2EE",
        ]
    )

    public static let aimLight = AppTheme(
        id: "aim-light",
        name: "Aim Light",
        appearance: .light,
        background: "#F5F5F2",
        foreground: "#0D0E10",
        cursor: "#1E8E3E",
        cursorText: "#F5F5F2",
        selectionBackground: "#CFEAD6",
        selectionForeground: "#0D0E10",
        ansi: [
            "#0D0E10", "#C73E3A", "#1E8E3E", "#9A6700",
            "#1F6FEB", "#8250DF", "#1B7C83", "#D0D7DE",
            "#57606A", "#DA3633", "#24A148", "#BF8700",
            "#388BFD", "#A475F9", "#3192AA", "#FFFFFF",
        ]
    )

    /// Night Owl dark theme (midnight navy `#011627`, crisp ice-blue foreground).
    public static let nightOwl = AppTheme(
        id: "nightowl",
        name: "Night Owl",
        appearance: .dark,
        background: "#011627",
        foreground: "#D6DEEB",
        cursor: "#80A4C2",
        cursorText: "#011627",
        selectionBackground: "#1D3B53",
        selectionForeground: "#D6DEEB",
        ansi: [
            "#E0E0E0", "#EF5350", "#22DA6E", "#C5E478",
            "#82AAFF", "#C792EA", "#21C7A8", "#FFFFFF",
            "#575656", "#EF5350", "#22DA6E", "#FFEB95",
            "#82AAFF", "#C792EA", "#7FDBCA", "#FFFFFF",
        ]
    )

    /// All built-in themes: Aim Dark, Aim Light, Night Owl, and all 41 bundled Rex themes.
    public static let all: [AppTheme] = {
        var themes = [aimDark, aimLight, nightOwl]
        if let url = Bundle.module.url(forResource: "themes", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([AppTheme].self, from: data)
        {
            themes.append(contentsOf: decoded)
        }
        return themes
    }()

    /// Looks up a theme by id, falling back to `defaultTheme`.
    public static func theme(id: String) -> AppTheme {
        all.first { $0.id == id } ?? defaultTheme
    }

    public static var defaultTheme: AppTheme { aimDark }
}
