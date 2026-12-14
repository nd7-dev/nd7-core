import AppKit
import SwiftUI

/// Brand metadata and runtime assets for **Aim** (*Agent Interface Multiplexer*,
/// `aim.nd7.dev`, by ND7).
public enum AimBrand {
    public static let productName = "Aim"
    public static let subtitle = "Agent Interface Multiplexer"
    public static let domain = "aim.nd7.dev"
    public static let tagline = "Modal. Recursive. Composable."
    public static let bundleIdentifier = "dev.nd7.aim"

    /// Brand palette tokens from `assets/brand/README.md`.
    public static let nearBlackHex = "#0D0E10"
    public static let offWhiteHex = "#F2F2EE"
    public static let lightSurfaceHex = "#F5F5F2"
    public static let aimGreenDarkHex = "#24A148"
    public static let aimGreenLightHex = "#1E8E3E"

    /// Loads `Aim.icns` from the app bundle or SwiftPM module resources so the
    /// Dock icon shows Aim even when launched directly via `swift run`.
    public static func applicationIcon() -> NSImage? {
        if let url = Bundle.main.url(forResource: "Aim", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        if let url = Bundle.module.url(forResource: "Aim", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return nil
    }
}

/// Vector SwiftUI view of Aim's Recursive A-Chevron mark (matching the exact
/// 512×512 geometry in `assets/brand/aim-icon-transparent.svg`).
public struct AimMarkView: View {
    public var size: CGFloat
    public var darkMode: Bool

    public init(size: CGFloat = 18, darkMode: Bool = true) {
        self.size = size
        self.darkMode = darkMode
    }

    public var body: some View {
        let outerColor = darkMode
            ? Color(nsColor: parseHexColor(AimBrand.offWhiteHex) ?? .white)
            : Color(nsColor: parseHexColor(AimBrand.nearBlackHex) ?? .black)
        let coreColor = darkMode
            ? Color(nsColor: parseHexColor(AimBrand.aimGreenDarkHex) ?? .systemGreen)
            : Color(nsColor: parseHexColor(AimBrand.aimGreenLightHex) ?? .systemGreen)

        Canvas { context, canvasSize in
            let sx = canvasSize.width / 512.0
            let sy = canvasSize.height / 512.0
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * sx, y: y * sy)
            }

            var outer = Path()
            outer.move(to: pt(65.32, 426.00))
            outer.addLine(to: pt(256.00, 82.00))
            outer.addLine(to: pt(446.68, 426.00))
            outer.addLine(to: pt(412.07, 426.00))
            outer.addLine(to: pt(256.00, 144.44))
            outer.addLine(to: pt(99.93, 426.00))
            outer.closeSubpath()
            context.fill(outer, with: .color(outerColor))

            var middle = Path()
            middle.move(to: pt(128.25, 426.00))
            middle.addLine(to: pt(256.00, 195.53))
            middle.addLine(to: pt(383.75, 426.00))
            middle.addLine(to: pt(349.14, 426.00))
            middle.addLine(to: pt(256.00, 257.97))
            middle.addLine(to: pt(162.86, 426.00))
            middle.closeSubpath()
            context.fill(middle, with: .color(outerColor))

            var core = Path()
            core.move(to: pt(191.18, 426.00))
            core.addLine(to: pt(256.00, 309.06))
            core.addLine(to: pt(320.82, 426.00))
            core.closeSubpath()
            context.fill(core, with: .color(coreColor))
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Aim")
    }
}
