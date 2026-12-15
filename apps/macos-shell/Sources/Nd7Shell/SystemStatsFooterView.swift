import AppKit
import SwiftUI

import Nd7CoreModel

/// Compact classic `htop`-style system telemetry footer (`CPU [|||     13%]`)
/// rendered directly on the sidebar rail's translucent back layer above the
/// `Aim` brand row.
///
/// Each metric (`CPU`, `RAM`, `TMP`, `DSK`) is controlled independently by
/// `[stats]` in `~/.config/aim/config.toml` and `AppSettings`.
struct SystemStatsFooterView: View {
    let monitor: SystemStatsMonitor
    let settings: AppSettings
    let theme: AppTheme

    var body: some View {
        if settings.hasAnySystemStatEnabled {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(theme.foregroundColor.opacity(theme.isDark ? 0.08 : 0.10))
                    .frame(height: 0.5)
                    .padding(.horizontal, 10)

                VStack(spacing: 2.5) {
                    if settings.showCpuStat {
                        cpuRow
                    }
                    if settings.showRamStat {
                        ramRow
                    }
                    if settings.showHeatStat {
                        heatRow
                    }
                    if settings.showDiskStat {
                        diskRow
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

                Rectangle()
                    .fill(theme.foregroundColor.opacity(theme.isDark ? 0.06 : 0.08))
                    .frame(height: 0.5)
                    .padding(.horizontal, 10)
            }
        }
    }

    private var cpuRow: some View {
        let reading = monitor.snapshot.cpu
        let userFrac = reading?.userFraction ?? 0
        let sysFrac = reading?.systemFraction ?? 0
        let label = reading?.compactLabel ?? "—%"
        let tooltip = reading?.detailTooltip ?? "CPU: sampling…"
        return HtopMeterRow(
            icon: "cpu",
            title: "CPU",
            value: label,
            segments: [
                StatBarSegment(fraction: userFrac, color: ansiColor(2, fallback: .green)),
                StatBarSegment(fraction: sysFrac, color: ansiColor(1, fallback: .red)),
            ],
            iconTint: nil,
            theme: theme
        )
        .help(tooltip)
    }

    private var ramRow: some View {
        let reading = monitor.snapshot.ram
        let activeFrac = reading?.activeFraction ?? 0
        let compFrac = reading?.compressedFraction ?? 0
        let totalFrac = reading?.totalFraction ?? 0
        let label = reading?.compactLabel ?? "—/—G"
        let tooltip = reading?.detailTooltip ?? "RAM: sampling…"
        let primaryColor: Color = if totalFrac >= 0.90 {
            ansiColor(1, fallback: .red)
        } else if totalFrac >= 0.80 {
            ansiColor(3, fallback: .yellow)
        } else {
            ansiColor(2, fallback: .green)
        }
        return HtopMeterRow(
            icon: "memorychip",
            title: "RAM",
            value: label,
            segments: [
                StatBarSegment(fraction: activeFrac, color: primaryColor),
                StatBarSegment(fraction: compFrac, color: ansiColor(3, fallback: .yellow)),
            ],
            iconTint: totalFrac >= 0.80 ? primaryColor : nil,
            theme: theme
        )
        .help(tooltip)
    }

    private var heatRow: some View {
        let reading = monitor.snapshot.heat
        let frac = reading?.barFraction ?? 0
        let severity = reading?.effectiveSeverity ?? .nominal
        let label = reading?.compactLabel ?? "—"
        let tooltip = reading?.detailTooltip ?? "Heat: sampling…"
        let barColor: Color = switch severity {
        case .nominal: ansiColor(2, fallback: .green)
        case .fair: ansiColor(3, fallback: .yellow)
        case .serious: Color.orange
        case .critical: ansiColor(1, fallback: .red)
        }
        let heatIcon: String = switch severity {
        case .nominal: "thermometer.low"
        case .fair: "thermometer.medium"
        case .serious, .critical: "thermometer.high"
        }
        return HtopMeterRow(
            icon: heatIcon,
            title: "TMP",
            value: label,
            segments: [
                StatBarSegment(fraction: frac, color: barColor),
            ],
            iconTint: severity == .nominal ? nil : barColor,
            theme: theme
        )
        .help(tooltip)
    }

    private var diskRow: some View {
        let reading = monitor.snapshot.disk
        let frac = reading?.usedFraction ?? 0
        let label = reading?.compactLabel ?? "—/—G"
        let tooltip = reading?.detailTooltip ?? "Disk: sampling…"
        let barColor: Color = if frac >= 0.95 {
            ansiColor(1, fallback: .red)
        } else if frac >= 0.85 {
            ansiColor(3, fallback: .yellow)
        } else {
            ansiColor(6, fallback: .cyan)
        }
        return HtopMeterRow(
            icon: "internaldrive",
            title: "DSK",
            value: label,
            segments: [
                StatBarSegment(fraction: frac, color: barColor),
            ],
            iconTint: frac >= 0.85 ? barColor : nil,
            theme: theme
        )
        .help(tooltip)
    }

    private func ansiColor(_ index: Int, fallback: Color) -> Color {
        guard theme.ansi.indices.contains(index),
              let nsColor = parseHexColor(theme.ansi[index])
        else { return fallback }
        return Color(nsColor: nsColor)
    }
}

private struct StatBarSegment {
    let fraction: Double
    let color: Color
}

/// Pure character-cell allocator for classic `htop` bracketed meters
/// (`[||||||      13%]`), keeping every row's `[` and `]` brackets aligned and
/// preserving a 1-cell breathing gap before the right-aligned value text.
struct HtopMeterLayout: Equatable, Sendable {
    /// Number of `|` pipe characters to draw for each segment, in order.
    let segmentPipes: [Int]
    /// Number of empty space cells between the last `|` and `valueText`.
    let paddingSpaces: Int
    /// Right-aligned value text (truncated only if narrower than `innerCells`).
    let valueText: String

    static func compute(
        innerCells: Int,
        segmentFractions: [Double],
        value: String
    ) -> HtopMeterLayout {
        let width = max(1, innerCells)
        let displayValue: String
        if value.count > width {
            displayValue = String(value.suffix(width))
        } else {
            displayValue = value
        }

        // Leave 1 breathing space before the value text when room permits,
        // matching real `htop`'s `" %s"` right-aligned meter text.
        let gap = width > displayValue.count ? 1 : 0
        let maxPipes = max(0, width - displayValue.count - gap)

        var counts: [Int] = []
        counts.reserveCapacity(segmentFractions.count)
        var cumulativeFraction = 0.0
        var usedPipes = 0

        for rawFraction in segmentFractions {
            let clamped = min(1.0, max(0.0, rawFraction))
            cumulativeFraction = min(1.0, cumulativeFraction + clamped)
            let targetCumulative = min(maxPipes, Int((cumulativeFraction * Double(width)).rounded()))
            var count = max(0, targetCumulative - usedPipes)
            // If a segment is genuinely non-zero (> 0.5%) and there is room,
            // show at least 1 pipe so low activity (e.g. 2% CPU) is visible.
            if count == 0 && clamped >= 0.005 && usedPipes < maxPipes {
                count = 1
            }
            count = min(count, maxPipes - usedPipes)
            counts.append(count)
            usedPipes += count
        }

        let padding = max(0, width - usedPipes - displayValue.count)
        return HtopMeterLayout(
            segmentPipes: counts,
            paddingSpaces: padding,
            valueText: displayValue
        )
    }
}

private struct HtopMeterRow: View {
    let icon: String
    let title: String
    let value: String
    let segments: [StatBarSegment]
    let iconTint: Color?
    let theme: AppTheme

    private static let fontSize: CGFloat = 10.0
    private static let cellWidth: CGFloat = {
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let width = ("M" as NSString).size(withAttributes: [.font: font]).width
        return max(5.0, width)
    }()

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(iconTint?.opacity(0.85) ?? theme.foregroundColor.opacity(0.50))
                .frame(width: 11, alignment: .center)

            GeometryReader { geo in
                let innerCells = computeInnerCells(availableWidth: geo.size.width)
                Text(buildAttributedLine(innerCells: innerCells))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 13)
        }
        .frame(height: 13)
        .contentShape(Rectangle())
    }

    private func computeInnerCells(availableWidth: CGFloat) -> Int {
        // Reserve 3 chars for title ("CPU"), 1 space, and 2 chars for "[" and "]".
        let totalCells = Int(floor(max(0, availableWidth) / Self.cellWidth))
        return max(6, totalCells - 6)
    }

    private func buildAttributedLine(innerCells: Int) -> AttributedString {
        let layout = HtopMeterLayout.compute(
            innerCells: innerCells,
            segmentFractions: segments.map(\.fraction),
            value: value
        )

        let regularFont = Font.system(size: Self.fontSize, weight: .regular, design: .monospaced)
        let mediumFont = Font.system(size: Self.fontSize, weight: .medium, design: .monospaced)
        let pipeFont = Font.system(size: Self.fontSize, weight: .semibold, design: .monospaced)

        var line = AttributedString()

        var titlePart = AttributedString(title + " ")
        titlePart.font = mediumFont
        titlePart.foregroundColor = theme.foregroundColor.opacity(0.56)
        line.append(titlePart)

        var openBracket = AttributedString("[")
        openBracket.font = regularFont
        openBracket.foregroundColor = theme.foregroundColor.opacity(0.32)
        line.append(openBracket)

        for (idx, count) in layout.segmentPipes.enumerated() where count > 0 {
            var pipes = AttributedString(String(repeating: "|", count: count))
            pipes.font = pipeFont
            pipes.foregroundColor = segments[idx].color.opacity(theme.isDark ? 0.92 : 0.88)
            line.append(pipes)
        }

        if layout.paddingSpaces > 0 {
            var spaces = AttributedString(String(repeating: " ", count: layout.paddingSpaces))
            spaces.font = regularFont
            line.append(spaces)
        }

        var valuePart = AttributedString(layout.valueText)
        valuePart.font = mediumFont
        valuePart.foregroundColor = theme.foregroundColor.opacity(0.84)
        line.append(valuePart)

        var closeBracket = AttributedString("]")
        closeBracket.font = regularFont
        closeBracket.foregroundColor = theme.foregroundColor.opacity(0.32)
        line.append(closeBracket)

        return line
    }
}
