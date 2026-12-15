import AppKit
import SwiftUI

import Nd7CoreModel

/// Compact `htop`-style system telemetry micro-bar footer rendered directly on
/// the sidebar rail's translucent back layer above the `Aim` brand row.
///
/// Each metric (`CPU`, `RAM`, `TMP`, `DSK`) is controlled independently by
/// `[stats]` in `~/.config/aim/config.toml` and `AppSettings`.
struct SystemStatsFooterView: View {
    let monitor: SystemStatsMonitor
    let settings: AppSettings
    let theme: AppTheme

    private var barAnimation: Animation? {
        let m = settings.animationStyle.durationMultiplier
        guard m > 0 else { return nil }
        return .easeOut(duration: 0.24 * m)
    }

    var body: some View {
        if settings.hasAnySystemStatEnabled {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(theme.foregroundColor.opacity(theme.isDark ? 0.08 : 0.10))
                    .frame(height: 0.5)
                    .padding(.horizontal, 10)

                VStack(spacing: 3.5) {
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
                .padding(.horizontal, 12)
                .padding(.vertical, 6.5)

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
        return StatMeterRow(
            title: "CPU",
            value: label,
            segments: [
                StatBarSegment(fraction: userFrac, color: ansiColor(2, fallback: .green)),
                StatBarSegment(fraction: sysFrac, color: ansiColor(1, fallback: .red)),
            ],
            theme: theme,
            animation: barAnimation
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
            ansiColor(6, fallback: .cyan)
        }
        return StatMeterRow(
            title: "RAM",
            value: label,
            segments: [
                StatBarSegment(fraction: activeFrac, color: primaryColor),
                StatBarSegment(fraction: compFrac, color: ansiColor(3, fallback: .yellow).opacity(0.85)),
            ],
            theme: theme,
            animation: barAnimation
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
        return StatMeterRow(
            title: "TMP",
            value: label,
            segments: [
                StatBarSegment(fraction: frac, color: barColor),
            ],
            theme: theme,
            animation: barAnimation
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
            ansiColor(4, fallback: .blue)
        }
        return StatMeterRow(
            title: "DSK",
            value: label,
            segments: [
                StatBarSegment(fraction: frac, color: barColor),
            ],
            theme: theme,
            animation: barAnimation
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

private struct StatMeterRow: View {
    let title: String
    let value: String
    let segments: [StatBarSegment]
    let theme: AppTheme
    let animation: Animation?

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.foregroundColor.opacity(0.50))
                .frame(width: 24, alignment: .leading)

            GeometryReader { geo in
                let totalWidth = max(0, geo.size.width)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(theme.foregroundColor.opacity(theme.isDark ? 0.10 : 0.11))

                    HStack(spacing: 0) {
                        ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                            let clamped = min(1.0, max(0.0, seg.fraction))
                            let segWidth = totalWidth * clamped
                            if segWidth > 0.25 {
                                Rectangle()
                                    .fill(seg.color.opacity(theme.isDark ? 0.88 : 0.85))
                                    .frame(width: segWidth)
                            }
                        }
                    }
                    .clipShape(Capsule(style: .continuous))
                    .animation(animation, value: segments.map(\.fraction))
                }
            }
            .frame(height: 3.5)

            Text(value)
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(theme.foregroundColor.opacity(0.76))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: 52, alignment: .trailing)
        }
        .frame(height: 13)
        .contentShape(Rectangle())
    }
}
