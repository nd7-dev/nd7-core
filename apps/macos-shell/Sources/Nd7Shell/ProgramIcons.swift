import AppKit
import CoreGraphics
import SwiftUI

import Nd7CoreModel

/// Shared resolution-independent vector icon renderer for every `ProgramKind`.
///
/// Renders authentic brand and developer-tool marks in full/signature colors on
/// subtle tinted rounded tiles so the Sidebar, Pane Header, and `⌘K` Switcher
/// share identical, Retina-sharp artwork with zero external font dependencies.
@MainActor
public enum ProgramIconRenderer {
    private struct CacheKey: Hashable {
        let program: ProgramKind
        let sizeTenths: Int
        let darkMode: Bool
    }

    private static var cache: [CacheKey: NSImage] = [:]

    /// Returns a cached Retina `NSImage` (`isTemplate == false`) for `program`.
    public static func image(
        for program: ProgramKind,
        size: CGFloat = 18,
        darkMode: Bool = true
    ) -> NSImage {
        let clamped = max(12, size)
        let key = CacheKey(
            program: program,
            sizeTenths: Int((clamped * 10).rounded()),
            darkMode: darkMode
        )
        if let existing = cache[key] {
            return existing
        }

        let scale: CGFloat = 3.0 // Crisp on 1x, 2x, and 3x displays
        let pixelDim = Int((clamped * scale).rounded())
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelDim,
            pixelsHigh: pixelDim,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )

        let image = NSImage(size: NSSize(width: clamped, height: clamped))
        if let rep, let nsCtx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            let cg = nsCtx.cgContext
            cg.interpolationQuality = .high
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)

            // Map a top-down 24×24 vector coordinate space into the bitmap.
            let unitScale = CGFloat(pixelDim) / 24.0
            cg.translateBy(x: 0, y: CGFloat(pixelDim))
            cg.scaleBy(x: unitScale, y: -unitScale)

            drawTile(in: cg, program: program, darkMode: darkMode)
            drawArtwork(in: cg, program: program, darkMode: darkMode)

            NSGraphicsContext.restoreGraphicsState()
            rep.size = NSSize(width: clamped, height: clamped)
            image.addRepresentation(rep)
        }
        image.isTemplate = false
        cache[key] = image
        return image
    }

    /// Signature tile tint color for each program (used for the subtle rounded
    /// backing tile and hairline rim).
    public nonisolated static func tileTint(for program: ProgramKind) -> NSColor {
        switch program {
        case .antigravity: rgb(0x31, 0x86, 0xFF)
        case .claude:      rgb(0xD9, 0x77, 0x57)
        case .codex:       rgb(0x10, 0xA3, 0x7F)
        case .gemini:      rgb(0x8B, 0x6C, 0xE8)
        case .opencode:    rgb(0x78, 0x84, 0x96)
        case .bash:        rgb(0x4E, 0xAA, 0x25)
        case .zsh:         rgb(0xE8, 0xA8, 0x38)
        case .fish:        rgb(0x38, 0xB2, 0xAC)
        case .shell:       rgb(0x64, 0x74, 0x8B)
        case .neovim:      rgb(0x4C, 0xAF, 0x50)
        case .vim:         rgb(0x01, 0x97, 0x33)
        case .git:         rgb(0xF0, 0x50, 0x32)
        case .ssh:         rgb(0x3B, 0x82, 0xF6)
        case .docker:      rgb(0x24, 0x96, 0xED)
        case .rust:        rgb(0xE4, 0x57, 0x2E)
        case .python:      rgb(0x37, 0x76, 0xAB)
        case .node:        rgb(0x68, 0xA0, 0x63)
        case .go:          rgb(0x00, 0xAD, 0xD8)
        case .monitor:     rgb(0xEC, 0x48, 0x99)
        case .pager:       rgb(0xEA, 0xB3, 0x08)
        }
    }

    // MARK: - Subtle Tinted Tile

    private static func drawTile(in cg: CGContext, program: ProgramKind, darkMode: Bool) {
        let tint = tileTint(for: program)
        let rect = CGRect(x: 0.65, y: 0.65, width: 22.7, height: 22.7)
        let path = CGPath(roundedRect: rect, cornerWidth: 6.2, cornerHeight: 6.2, transform: nil)

        cg.saveGState()
        cg.addPath(path)
        cg.setFillColor(tint.withAlphaComponent(darkMode ? 0.16 : 0.12).cgColor)
        cg.fillPath()

        cg.addPath(path)
        cg.setStrokeColor(tint.withAlphaComponent(darkMode ? 0.30 : 0.24).cgColor)
        cg.setLineWidth(0.9)
        cg.strokePath()
        cg.restoreGState()
    }

    // MARK: - Vector Artwork Dispatch

    private static func drawArtwork(in cg: CGContext, program: ProgramKind, darkMode: Bool) {
        cg.saveGState()
        switch program {
        case .antigravity: drawAntigravity(in: cg)
        case .claude:      drawClaude(in: cg)
        case .codex:       drawCodex(in: cg, darkMode: darkMode)
        case .gemini:      drawGemini(in: cg)
        case .opencode:    drawOpenCode(in: cg, darkMode: darkMode)
        case .bash:        drawBash(in: cg, darkMode: darkMode)
        case .zsh:         drawZsh(in: cg, darkMode: darkMode)
        case .fish:        drawFish(in: cg)
        case .shell:       drawShell(in: cg, darkMode: darkMode)
        case .neovim:      drawNeovim(in: cg)
        case .vim:         drawVim(in: cg)
        case .git:         drawGit(in: cg)
        case .ssh:         drawSSH(in: cg, darkMode: darkMode)
        case .docker:      drawDocker(in: cg)
        case .rust:        drawRust(in: cg)
        case .python:      drawPython(in: cg)
        case .node:        drawNode(in: cg)
        case .go:          drawGo(in: cg)
        case .monitor:     drawMonitor(in: cg)
        case .pager:       drawPager(in: cg, darkMode: darkMode)
        }
        cg.restoreGState()
    }

    // MARK: - Agents

    /// Google Antigravity: rounded open-bottomed A-arch / floating delta filled
    /// with Google's luminous 4-color gradient blend (#3186FF, #00B95C, #FFE432, #FC413D).
    private static func drawAntigravity(in cg: CGContext) {
        let arch = CGMutablePath()
        // Outer sweeping rounded arch silhouette
        arch.move(to: CGPoint(x: 6.2, y: 18.6))
        arch.addCurve(
            to: CGPoint(x: 12.0, y: 4.5),
            control1: CGPoint(x: 7.4, y: 12.2),
            control2: CGPoint(x: 9.2, y: 4.5)
        )
        arch.addCurve(
            to: CGPoint(x: 17.8, y: 18.6),
            control1: CGPoint(x: 14.8, y: 4.5),
            control2: CGPoint(x: 16.6, y: 12.2)
        )
        // Rounded right foot
        arch.addCurve(
            to: CGPoint(x: 15.2, y: 18.2),
            control1: CGPoint(x: 18.1, y: 19.7),
            control2: CGPoint(x: 16.0, y: 19.6)
        )
        // Smooth inner arched cutout underneath
        arch.addCurve(
            to: CGPoint(x: 12.0, y: 12.1),
            control1: CGPoint(x: 14.1, y: 15.6),
            control2: CGPoint(x: 13.4, y: 12.1)
        )
        arch.addCurve(
            to: CGPoint(x: 8.8, y: 18.2),
            control1: CGPoint(x: 10.6, y: 12.1),
            control2: CGPoint(x: 9.9, y: 15.6)
        )
        // Rounded left foot
        arch.addCurve(
            to: CGPoint(x: 6.2, y: 18.6),
            control1: CGPoint(x: 8.0, y: 19.6),
            control2: CGPoint(x: 5.9, y: 19.7)
        )
        arch.closeSubpath()

        cg.saveGState()
        cg.addPath(arch)
        cg.clip()

        let space = CGColorSpaceCreateDeviceRGB()
        // Base luminous diagonal sweep (Blue -> Green)
        if let base = CGGradient(
            colorsSpace: space,
            colors: [
                rgb(0x31, 0x86, 0xFF).cgColor,
                rgb(0x00, 0xB9, 0x5C).cgColor,
            ] as CFArray,
            locations: [0.0, 1.0]
        ) {
            cg.drawLinearGradient(
                base,
                start: CGPoint(x: 5.5, y: 19.0),
                end: CGPoint(x: 18.5, y: 12.0),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        // Soft glowing red patch near upper-left apex
        drawRadialGlow(
            in: cg, space: space,
            center: CGPoint(x: 9.2, y: 6.2), radius: 8.5,
            color: rgb(0xFC, 0x41, 0x3D)
        )
        // Soft glowing yellow patch near upper-right arch shoulder
        drawRadialGlow(
            in: cg, space: space,
            center: CGPoint(x: 15.2, y: 7.4), radius: 8.2,
            color: rgb(0xFF, 0xE4, 0x32)
        )
        // Crisp blue lower-left leg glow
        drawRadialGlow(
            in: cg, space: space,
            center: CGPoint(x: 6.8, y: 17.5), radius: 7.0,
            color: rgb(0x31, 0x86, 0xFF)
        )
        // Crisp green lower-right leg glow
        drawRadialGlow(
            in: cg, space: space,
            center: CGPoint(x: 17.2, y: 17.2), radius: 7.2,
            color: rgb(0x00, 0xB9, 0x5C)
        )
        cg.restoreGState()
    }

    private static func drawRadialGlow(
        in cg: CGContext,
        space: CGColorSpace,
        center: CGPoint,
        radius: CGFloat,
        color: NSColor
    ) {
        guard let grad = CGGradient(
            colorsSpace: space,
            colors: [
                color.withAlphaComponent(0.95).cgColor,
                color.withAlphaComponent(0.45).cgColor,
                color.withAlphaComponent(0.0).cgColor,
            ] as CFArray,
            locations: [0.0, 0.5, 1.0]
        ) else { return }
        cg.drawRadialGradient(
            grad,
            startCenter: center, startRadius: 0,
            endCenter: center, endRadius: radius,
            options: []
        )
    }

    /// Anthropic Claude: signature 12-spoke organic starburst in warm terracotta (#D97757).
    private static func drawClaude(in cg: CGContext) {
        let color = rgb(0xD9, 0x77, 0x57).cgColor
        cg.setFillColor(color)
        cg.setStrokeColor(color)
        cg.setLineCap(.round)

        // Authentic slightly varied ray angles & lengths for Claude's spark
        let rays: [(deg: CGFloat, len: CGFloat, width: CGFloat)] = [
            (-90, 7.2, 1.85),
            (-58, 6.4, 1.65),
            (-28, 7.1, 1.75),
            (4,   6.5, 1.65),
            (34,  7.2, 1.80),
            (64,  6.2, 1.60),
            (95,  7.0, 1.80),
            (126, 6.5, 1.65),
            (156, 7.2, 1.80),
            (186, 6.3, 1.60),
            (216, 7.0, 1.75),
            (244, 6.4, 1.65),
        ]

        let center = CGPoint(x: 12.0, y: 12.0)
        for ray in rays {
            let rad = ray.deg * .pi / 180.0
            let tip = CGPoint(
                x: center.x + cos(rad) * ray.len,
                y: center.y + sin(rad) * ray.len
            )
            let start = CGPoint(
                x: center.x + cos(rad) * 1.4,
                y: center.y + sin(rad) * 1.4
            )
            cg.setLineWidth(ray.width)
            cg.beginPath()
            cg.move(to: start)
            cg.addLine(to: tip)
            cg.strokePath()
        }
        cg.fillEllipse(in: CGRect(x: 9.7, y: 9.7, width: 4.6, height: 4.6))
    }

    /// OpenAI Codex: iconic 6-petal interwoven hexagonal blossom.
    private static func drawCodex(in cg: CGContext, darkMode: Bool) {
        let color = darkMode ? rgb(0x19, 0xC3, 0x7D) : rgb(0x10, 0xA3, 0x7F)
        cg.setStrokeColor(color.cgColor)
        cg.setLineWidth(1.45)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        // 6 overlapping rotated stadium/arch loops around center (12, 12)
        for i in 0..<6 {
            cg.saveGState()
            cg.translateBy(x: 12.0, y: 12.0)
            cg.rotate(by: CGFloat(i) * (.pi / 3.0))

            let petal = CGMutablePath()
            petal.move(to: CGPoint(x: 0.0, y: -2.4))
            petal.addLine(to: CGPoint(x: 0.0, y: -5.2))
            petal.addCurve(
                to: CGPoint(x: 4.9, y: -4.2),
                control1: CGPoint(x: 0.0, y: -7.7),
                control2: CGPoint(x: 4.2, y: -7.5)
            )
            petal.addCurve(
                to: CGPoint(x: 2.3, y: -1.3),
                control1: CGPoint(x: 5.5, y: -1.7),
                control2: CGPoint(x: 3.6, y: -1.3)
            )
            cg.addPath(petal)
            cg.strokePath()
            cg.restoreGState()
        }
    }

    /// Google Gemini: iconic 4-pointed concave sparkle star with blue-violet-coral gradient.
    private static func drawGemini(in cg: CGContext) {
        let star = CGMutablePath()
        star.move(to: CGPoint(x: 12.0, y: 4.2))
        star.addQuadCurve(to: CGPoint(x: 19.8, y: 12.0), control: CGPoint(x: 12.6, y: 11.4))
        star.addQuadCurve(to: CGPoint(x: 12.0, y: 19.8), control: CGPoint(x: 12.6, y: 12.6))
        star.addQuadCurve(to: CGPoint(x: 4.2, y: 12.0), control: CGPoint(x: 11.4, y: 12.6))
        star.addQuadCurve(to: CGPoint(x: 12.0, y: 4.2), control: CGPoint(x: 11.4, y: 11.4))
        star.closeSubpath()

        cg.saveGState()
        cg.addPath(star)
        cg.clip()
        let space = CGColorSpaceCreateDeviceRGB()
        if let grad = CGGradient(
            colorsSpace: space,
            colors: [
                rgb(0x42, 0x85, 0xF4).cgColor,
                rgb(0x9B, 0x72, 0xCB).cgColor,
                rgb(0xD9, 0x65, 0x70).cgColor,
            ] as CFArray,
            locations: [0.0, 0.55, 1.0]
        ) {
            cg.drawLinearGradient(
                grad,
                start: CGPoint(x: 5.0, y: 5.0),
                end: CGPoint(x: 19.0, y: 19.0),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        cg.restoreGState()
    }

    /// OpenCode: rigid pixel-grid blocky uppercase "O" with signature two-tone lower inner counter.
    private static func drawOpenCode(in cg: CGContext, darkMode: Bool) {
        let frameColor = darkMode ? rgb(0xF1, 0xF0, 0xEE) : rgb(0x21, 0x1E, 0x1E)
        let innerShade = darkMode ? rgb(0x94, 0x99, 0xA3) : rgb(0xA6, 0xA4, 0xA2)

        // Outer square-cornered tall O using even-odd fill
        let outer = CGMutablePath()
        outer.addRect(CGRect(x: 6.4, y: 4.8, width: 11.2, height: 14.4))
        outer.addRect(CGRect(x: 9.2, y: 7.6, width: 5.6, height: 8.8))
        cg.setFillColor(frameColor.cgColor)
        cg.addPath(outer)
        cg.fillPath(using: .evenOdd)

        // Two-tone shaded lower half of the inner counter
        cg.setFillColor(innerShade.cgColor)
        cg.fill(CGRect(x: 9.2, y: 12.2, width: 5.6, height: 4.2))
    }

    // MARK: - Shells

    /// GNU Bash: crisp `$_` prompt glyph in signature Bash green.
    private static func drawBash(in cg: CGContext, darkMode: Bool) {
        let green = darkMode ? rgb(0x63, 0xD4, 0x43) : rgb(0x3B, 0x8C, 0x1E)
        cg.setStrokeColor(green.cgColor)
        cg.setLineWidth(1.85)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        // Crisp geometric `$` on the left half
        let s = CGMutablePath()
        s.move(to: CGPoint(x: 12.0, y: 7.7))
        s.addCurve(
            to: CGPoint(x: 6.8, y: 9.4),
            control1: CGPoint(x: 10.6, y: 6.5),
            control2: CGPoint(x: 6.8, y: 7.0)
        )
        s.addCurve(
            to: CGPoint(x: 12.2, y: 14.2),
            control1: CGPoint(x: 6.8, y: 11.8),
            control2: CGPoint(x: 12.2, y: 11.5)
        )
        s.addCurve(
            to: CGPoint(x: 6.6, y: 15.8),
            control1: CGPoint(x: 12.2, y: 16.8),
            control2: CGPoint(x: 8.2, y: 17.0)
        )
        cg.addPath(s)
        cg.strokePath()

        // Vertical spine through `$`
        cg.setLineWidth(1.55)
        cg.beginPath()
        cg.move(to: CGPoint(x: 9.5, y: 5.4))
        cg.addLine(to: CGPoint(x: 9.5, y: 18.2))
        cg.strokePath()

        // Crisp cursor underscore `_` on the right
        cg.setLineWidth(2.1)
        cg.beginPath()
        cg.move(to: CGPoint(x: 13.8, y: 16.5))
        cg.addLine(to: CGPoint(x: 18.4, y: 16.5))
        cg.strokePath()
    }

    /// Zsh: sleek layered double-chevron prompt mark (`❯❯`) in warm Zsh amber-gold.
    private static func drawZsh(in cg: CGContext, darkMode: Bool) {
        let amber = darkMode ? rgb(0xF5, 0xB8, 0x41) : rgb(0xC9, 0x82, 0x12)
        cg.setLineWidth(2.0)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        // Trailing softer chevron
        cg.setStrokeColor(amber.withAlphaComponent(0.50).cgColor)
        cg.beginPath()
        cg.move(to: CGPoint(x: 6.4, y: 7.6))
        cg.addLine(to: CGPoint(x: 10.8, y: 12.0))
        cg.addLine(to: CGPoint(x: 6.4, y: 16.4))
        cg.strokePath()

        // Leading crisp primary chevron
        cg.setStrokeColor(amber.cgColor)
        cg.beginPath()
        cg.move(to: CGPoint(x: 11.4, y: 7.6))
        cg.addLine(to: CGPoint(x: 15.8, y: 12.0))
        cg.addLine(to: CGPoint(x: 11.4, y: 16.4))
        cg.strokePath()
    }

    /// Fish shell: friendly stylized vector fish in teal-coral.
    private static func drawFish(in cg: CGContext) {
        let body = CGMutablePath()
        // Smooth fish body from nose (18.6, 12) around to tail pinch (9.4, 12)
        body.move(to: CGPoint(x: 18.8, y: 12.0))
        body.addCurve(
            to: CGPoint(x: 8.8, y: 12.0),
            control1: CGPoint(x: 16.4, y: 7.2),
            control2: CGPoint(x: 11.4, y: 7.8)
        )
        // Upper tail fin
        body.addLine(to: CGPoint(x: 5.4, y: 8.4))
        body.addQuadCurve(to: CGPoint(x: 6.6, y: 12.0), control: CGPoint(x: 6.2, y: 10.2))
        // Lower tail fin
        body.addQuadCurve(to: CGPoint(x: 5.4, y: 15.6), control: CGPoint(x: 6.2, y: 13.8))
        body.addLine(to: CGPoint(x: 8.8, y: 12.0))
        body.addCurve(
            to: CGPoint(x: 18.8, y: 12.0),
            control1: CGPoint(x: 11.4, y: 16.2),
            control2: CGPoint(x: 16.4, y: 16.8)
        )
        body.closeSubpath()

        cg.saveGState()
        cg.addPath(body)
        cg.clip()
        let space = CGColorSpaceCreateDeviceRGB()
        if let grad = CGGradient(
            colorsSpace: space,
            colors: [
                rgb(0xE0, 0x6C, 0x75).cgColor,
                rgb(0x38, 0xB2, 0xAC).cgColor,
            ] as CFArray,
            locations: [0.0, 1.0]
        ) {
            cg.drawLinearGradient(
                grad,
                start: CGPoint(x: 5.2, y: 12.0),
                end: CGPoint(x: 18.8, y: 12.0),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        cg.restoreGState()

        // Eye dot
        cg.setFillColor(rgb(0x0F, 0x17, 0x2A).cgColor)
        cg.fillEllipse(in: CGRect(x: 14.8, y: 10.3, width: 1.7, height: 1.7))
    }

    /// Generic shell: crisp `>_` prompt glyph in cool slate.
    private static func drawShell(in cg: CGContext, darkMode: Bool) {
        let color = darkMode ? rgb(0xA6, 0xB6, 0xC8) : rgb(0x47, 0x55, 0x69)
        cg.setStrokeColor(color.cgColor)
        cg.setLineWidth(2.05)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        // Chevron `>`
        cg.beginPath()
        cg.move(to: CGPoint(x: 6.4, y: 8.0))
        cg.addLine(to: CGPoint(x: 10.9, y: 12.0))
        cg.addLine(to: CGPoint(x: 6.4, y: 16.0))
        cg.strokePath()

        // Underscore `_`
        cg.beginPath()
        cg.move(to: CGPoint(x: 12.6, y: 16.0))
        cg.addLine(to: CGPoint(x: 17.8, y: 16.0))
        cg.strokePath()
    }

    // MARK: - Developer Tools

    /// Neovim: dual-color folded N-ribbon (blue left bar + green diagonal & right bar).
    private static func drawNeovim(in cg: CGContext) {
        // Left pillar (Neovim Blue)
        let left = CGMutablePath()
        left.move(to: CGPoint(x: 6.5, y: 7.4))
        left.addLine(to: CGPoint(x: 9.7, y: 4.8))
        left.addLine(to: CGPoint(x: 9.7, y: 19.2))
        left.addLine(to: CGPoint(x: 6.5, y: 16.6))
        left.closeSubpath()
        cg.setFillColor(rgb(0x2D, 0x8F, 0xE5).cgColor)
        cg.addPath(left)
        cg.fillPath()

        // Right pillar (Neovim Green)
        let right = CGMutablePath()
        right.move(to: CGPoint(x: 14.3, y: 4.8))
        right.addLine(to: CGPoint(x: 17.5, y: 7.4))
        right.addLine(to: CGPoint(x: 17.5, y: 16.6))
        right.addLine(to: CGPoint(x: 14.3, y: 19.2))
        right.closeSubpath()
        cg.setFillColor(rgb(0x43, 0xA0, 0x47).cgColor)
        cg.addPath(right)
        cg.fillPath()

        // Diagonal ribbon (Bright Neovim Green)
        let diag = CGMutablePath()
        diag.move(to: CGPoint(x: 6.5, y: 7.4))
        diag.addLine(to: CGPoint(x: 9.7, y: 4.8))
        diag.addLine(to: CGPoint(x: 17.5, y: 16.6))
        diag.addLine(to: CGPoint(x: 14.3, y: 19.2))
        diag.closeSubpath()
        cg.setFillColor(rgb(0x66, 0xBB, 0x6A).cgColor)
        cg.addPath(diag)
        cg.fillPath()
    }

    /// Vim: classic green rotated diamond with crisp white `V`.
    private static func drawVim(in cg: CGContext) {
        let diamond = CGMutablePath()
        diamond.move(to: CGPoint(x: 12.0, y: 4.5))
        diamond.addLine(to: CGPoint(x: 19.5, y: 12.0))
        diamond.addLine(to: CGPoint(x: 12.0, y: 19.5))
        diamond.addLine(to: CGPoint(x: 4.5, y: 12.0))
        diamond.closeSubpath()
        cg.setFillColor(rgb(0x16, 0xA3, 0x4A).cgColor)
        cg.addPath(diamond)
        cg.fillPath()

        cg.setStrokeColor(NSColor.white.cgColor)
        cg.setLineWidth(2.0)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        cg.beginPath()
        cg.move(to: CGPoint(x: 8.6, y: 8.8))
        cg.addLine(to: CGPoint(x: 12.0, y: 15.8))
        cg.addLine(to: CGPoint(x: 15.6, y: 8.8))
        cg.strokePath()
    }

    /// Git: rotated #F05032 rounded diamond with white branch trunk and 3 nodes.
    private static func drawGit(in cg: CGContext) {
        cg.saveGState()
        cg.translateBy(x: 12.0, y: 12.0)
        cg.rotate(by: .pi / 4.0)
        let sq = CGPath(
            roundedRect: CGRect(x: -5.4, y: -5.4, width: 10.8, height: 10.8),
            cornerWidth: 1.6, cornerHeight: 1.6, transform: nil
        )
        cg.setFillColor(rgb(0xF0, 0x50, 0x32).cgColor)
        cg.addPath(sq)
        cg.fillPath()
        cg.restoreGState()

        cg.setStrokeColor(NSColor.white.cgColor)
        cg.setFillColor(NSColor.white.cgColor)
        cg.setLineWidth(1.35)
        cg.setLineCap(.round)

        // Vertical trunk + diagonal branch
        cg.beginPath()
        cg.move(to: CGPoint(x: 9.7, y: 6.8))
        cg.addLine(to: CGPoint(x: 11.2, y: 8.3))
        cg.addLine(to: CGPoint(x: 11.2, y: 15.3))
        cg.move(to: CGPoint(x: 11.2, y: 9.5))
        cg.addLine(to: CGPoint(x: 14.3, y: 12.5))
        cg.strokePath()

        // 3 commit nodes
        for pt in [CGPoint(x: 11.2, y: 9.2), CGPoint(x: 11.2, y: 15.4), CGPoint(x: 14.4, y: 12.5)] {
            cg.fillEllipse(in: CGRect(x: pt.x - 1.35, y: pt.y - 1.35, width: 2.7, height: 2.7))
        }
    }

    /// SSH: crisp blue secure tunnel padlock.
    private static func drawSSH(in cg: CGContext, darkMode: Bool) {
        let blue = darkMode ? rgb(0x60, 0xA5, 0xFA) : rgb(0x25, 0x63, 0xEB)
        cg.setStrokeColor(blue.cgColor)
        cg.setFillColor(blue.cgColor)
        cg.setLineWidth(1.75)

        // Shackle
        let shackle = CGMutablePath()
        shackle.move(to: CGPoint(x: 8.8, y: 11.0))
        shackle.addLine(to: CGPoint(x: 8.8, y: 8.7))
        shackle.addArc(
            center: CGPoint(x: 12.0, y: 8.7),
            radius: 3.2,
            startAngle: .pi,
            endAngle: 0,
            clockwise: false
        )
        shackle.addLine(to: CGPoint(x: 15.2, y: 11.0))
        cg.addPath(shackle)
        cg.strokePath()

        // Lock body
        let body = CGPath(
            roundedRect: CGRect(x: 6.7, y: 10.8, width: 10.6, height: 7.8),
            cornerWidth: 2.0, cornerHeight: 2.0, transform: nil
        )
        cg.addPath(body)
        cg.fillPath()

        // Keyhole accent
        cg.setFillColor((darkMode ? rgb(0x0F, 0x17, 0x2A) : NSColor.white).cgColor)
        cg.fillEllipse(in: CGRect(x: 10.9, y: 13.0, width: 2.2, height: 2.2))
        cg.fill(CGRect(x: 11.45, y: 14.5, width: 1.1, height: 2.2))
    }

    /// Docker: authentic #2496ED whale with stacked containers.
    private static func drawDocker(in cg: CGContext) {
        let blue = rgb(0x24, 0x96, 0xED).cgColor
        cg.setFillColor(blue)

        // Stacked container squares
        let containers = [
            CGRect(x: 7.5, y: 9.8, width: 2.1, height: 1.8),
            CGRect(x: 10.0, y: 9.8, width: 2.1, height: 1.8),
            CGRect(x: 12.5, y: 9.8, width: 2.1, height: 1.8),
            CGRect(x: 10.0, y: 7.6, width: 2.1, height: 1.8),
            CGRect(x: 12.5, y: 7.6, width: 2.1, height: 1.8),
        ]
        for c in containers {
            cg.fill(c)
        }

        // Whale hull + upturned tail
        let whale = CGMutablePath()
        whale.move(to: CGPoint(x: 5.2, y: 12.3))
        whale.addLine(to: CGPoint(x: 16.0, y: 12.3))
        whale.addCurve(
            to: CGPoint(x: 19.2, y: 10.8),
            control1: CGPoint(x: 17.4, y: 12.1),
            control2: CGPoint(x: 18.4, y: 11.7)
        )
        whale.addCurve(
            to: CGPoint(x: 17.5, y: 14.4),
            control1: CGPoint(x: 19.4, y: 12.4),
            control2: CGPoint(x: 18.6, y: 13.7)
        )
        whale.addCurve(
            to: CGPoint(x: 10.0, y: 17.6),
            control1: CGPoint(x: 15.8, y: 16.8),
            control2: CGPoint(x: 12.8, y: 17.6)
        )
        whale.addCurve(
            to: CGPoint(x: 5.2, y: 12.3),
            control1: CGPoint(x: 6.8, y: 17.6),
            control2: CGPoint(x: 5.2, y: 15.2)
        )
        whale.closeSubpath()
        cg.addPath(whale)
        cg.fillPath()
    }

    /// Rust: toothed cog ring in Rust orange-copper.
    private static func drawRust(in cg: CGContext) {
        let rust = rgb(0xE8, 0x6A, 0x33).cgColor
        cg.setFillColor(rust)
        cg.setStrokeColor(rust)

        // 10 gear teeth around radius 6.6
        for i in 0..<10 {
            let angle = CGFloat(i) * (.pi * 2.0 / 10.0)
            cg.saveGState()
            cg.translateBy(x: 12.0, y: 12.0)
            cg.rotate(by: angle)
            cg.fill(CGRect(x: -1.1, y: -7.6, width: 2.2, height: 2.4))
            cg.restoreGState()
        }

        // Gear ring
        cg.setLineWidth(2.4)
        cg.strokeEllipse(in: CGRect(x: 6.8, y: 6.8, width: 10.4, height: 10.4))

        // Inner hub dot
        cg.fillEllipse(in: CGRect(x: 10.2, y: 10.2, width: 3.6, height: 3.6))
    }

    /// Python: iconic dual-color interlocked blue (#3776AB) & yellow (#FFD43B) shapes.
    private static func drawPython(in cg: CGContext) {
        // Upper-left blue snake
        let blue = CGMutablePath()
        blue.addRoundedRect(in: CGRect(x: 8.3, y: 5.0, width: 7.4, height: 4.5), cornerWidth: 2.0, cornerHeight: 2.0)
        blue.addRoundedRect(in: CGRect(x: 5.2, y: 8.6, width: 6.4, height: 5.8), cornerWidth: 2.2, cornerHeight: 2.2)
        cg.setFillColor(rgb(0x37, 0x76, 0xAB).cgColor)
        cg.addPath(blue)
        cg.fillPath()

        // Lower-right yellow snake
        let yellow = CGMutablePath()
        yellow.addRoundedRect(in: CGRect(x: 12.4, y: 9.6, width: 6.4, height: 5.8), cornerWidth: 2.2, cornerHeight: 2.2)
        yellow.addRoundedRect(in: CGRect(x: 8.3, y: 14.5, width: 7.4, height: 4.5), cornerWidth: 2.0, cornerHeight: 2.0)
        cg.setFillColor(rgb(0xFF, 0xD4, 0x3B).cgColor)
        cg.addPath(yellow)
        cg.fillPath()

        // Eyes
        cg.setFillColor(NSColor.white.cgColor)
        cg.fillEllipse(in: CGRect(x: 9.7, y: 6.4, width: 1.4, height: 1.4))
        cg.setFillColor(rgb(0x1E, 0x29, 0x3B).cgColor)
        cg.fillEllipse(in: CGRect(x: 12.9, y: 16.2, width: 1.4, height: 1.4))
    }

    /// Node / Bun / Deno: Node.js hexagon in #68A063 with crisp inner facet.
    private static func drawNode(in cg: CGContext) {
        let hex = CGMutablePath()
        let r: CGFloat = 7.4
        for i in 0..<6 {
            let a = CGFloat(i) * (.pi / 3.0) - (.pi / 2.0)
            let pt = CGPoint(x: 12.0 + cos(a) * r, y: 12.0 + sin(a) * r)
            if i == 0 { hex.move(to: pt) } else { hex.addLine(to: pt) }
        }
        hex.closeSubpath()

        cg.setFillColor(rgb(0x68, 0xA0, 0x63).cgColor)
        cg.addPath(hex)
        cg.fillPath()

        // Inner stylized `N`
        cg.setStrokeColor(NSColor.white.cgColor)
        cg.setLineWidth(1.65)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        cg.beginPath()
        cg.move(to: CGPoint(x: 9.2, y: 15.0))
        cg.addLine(to: CGPoint(x: 9.2, y: 9.0))
        cg.addLine(to: CGPoint(x: 14.8, y: 15.0))
        cg.addLine(to: CGPoint(x: 14.8, y: 9.0))
        cg.strokePath()
    }

    /// Go: #00ADD8 speed lines + clean Go "G" curve.
    private static func drawGo(in cg: CGContext) {
        let cyan = rgb(0x00, 0xAD, 0xD8).cgColor
        cg.setStrokeColor(cyan)
        cg.setLineWidth(1.85)
        cg.setLineCap(.round)

        // Speed lines on the left
        cg.beginPath()
        cg.move(to: CGPoint(x: 5.3, y: 9.4))
        cg.addLine(to: CGPoint(x: 8.2, y: 9.4))
        cg.move(to: CGPoint(x: 4.5, y: 12.0))
        cg.addLine(to: CGPoint(x: 7.4, y: 12.0))
        cg.move(to: CGPoint(x: 5.7, y: 14.6))
        cg.addLine(to: CGPoint(x: 8.2, y: 14.6))
        cg.strokePath()

        // Stylized `G` arc on the right
        let gPath = CGMutablePath()
        gPath.addArc(
            center: CGPoint(x: 14.3, y: 12.0),
            radius: 4.4,
            startAngle: -0.55,
            endAngle: 0.15,
            clockwise: true
        )
        gPath.addLine(to: CGPoint(x: 14.5, y: 12.2))
        cg.addPath(gPath)
        cg.strokePath()
    }

    /// Monitor (htop/btop/top): vibrant pink 3-bar meter + pulse.
    private static func drawMonitor(in cg: CGContext) {
        let pink = rgb(0xEC, 0x48, 0x99).cgColor
        cg.setFillColor(pink)

        let bars = [
            CGRect(x: 6.2, y: 12.6, width: 2.8, height: 5.8),
            CGRect(x: 10.6, y: 7.4, width: 2.8, height: 11.0),
            CGRect(x: 15.0, y: 10.2, width: 2.8, height: 8.2),
        ]
        for bar in bars {
            let p = CGPath(roundedRect: bar, cornerWidth: 1.1, cornerHeight: 1.1, transform: nil)
            cg.addPath(p)
            cg.fillPath()
        }
    }

    /// Pager (less/man/bat): crisp folded document sheet with lines.
    private static func drawPager(in cg: CGContext, darkMode: Bool) {
        let gold = darkMode ? rgb(0xF5, 0xC5, 0x42) : rgb(0xCA, 0x8A, 0x04)
        cg.setStrokeColor(gold.cgColor)
        cg.setLineWidth(1.6)
        cg.setLineJoin(.round)
        cg.setLineCap(.round)

        // Document outline with folded top-right corner
        let doc = CGMutablePath()
        doc.move(to: CGPoint(x: 7.2, y: 5.4))
        doc.addLine(to: CGPoint(x: 13.6, y: 5.4))
        doc.addLine(to: CGPoint(x: 16.8, y: 8.6))
        doc.addLine(to: CGPoint(x: 16.8, y: 18.6))
        doc.addLine(to: CGPoint(x: 7.2, y: 18.6))
        doc.closeSubpath()
        cg.addPath(doc)
        cg.strokePath()

        // Text lines
        cg.setLineWidth(1.4)
        cg.beginPath()
        cg.move(to: CGPoint(x: 9.6, y: 11.2))
        cg.addLine(to: CGPoint(x: 14.4, y: 11.2))
        cg.move(to: CGPoint(x: 9.6, y: 14.0))
        cg.addLine(to: CGPoint(x: 14.4, y: 14.0))
        cg.move(to: CGPoint(x: 9.6, y: 16.6))
        cg.addLine(to: CGPoint(x: 12.8, y: 16.6))
        cg.strokePath()
    }

    private nonisolated static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
        NSColor(srgbRed: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: 1.0)
    }
}

/// SwiftUI view rendering the shared authentic vector icon tile for `program`.
public struct ProgramIconView: View {
    public let program: ProgramKind
    public var size: CGFloat
    public var darkMode: Bool

    public init(program: ProgramKind, size: CGFloat = 18, darkMode: Bool = true) {
        self.program = program
        self.size = size
        self.darkMode = darkMode
    }

    public var body: some View {
        Image(nsImage: ProgramIconRenderer.image(for: program, size: size, darkMode: darkMode))
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityLabel(program.rawValue)
    }
}
