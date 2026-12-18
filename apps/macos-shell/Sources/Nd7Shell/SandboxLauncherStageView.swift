import AppKit
import SwiftUI

import Nd7CoreModel

/// One selectable agent or shell entry shown inside the new sandboxed window's
/// floating launcher picker.
public struct SandboxLauncherOption: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let subtitle: String
    public let program: ProgramKind
    public let envBadge: String?
    public let launcher: AimConfig.PaneLauncher?

    public init(launcher: AimConfig.PaneLauncher) {
        self.id = "launcher:\(launcher.id)"
        self.name = launcher.name
        let argv = AimConfig.PaneLauncher.sandboxNormalizedArgv(launcher.resolvedArgv, sandboxed: true)
        self.subtitle = argv.isEmpty ? launcher.command : argv.joined(separator: " ")
        self.program = launcher.icon
        let envKeys = launcher.env.keys.sorted()
        self.envBadge = envKeys.isEmpty ? nil : envKeys.joined(separator: ", ")
        self.launcher = launcher
    }

    public static let sandboxedShell = SandboxLauncherOption(
        id: "builtin:shell",
        name: "Sandboxed Shell",
        subtitle: "Interactive login shell inside Seatbelt",
        program: .shell,
        envBadge: nil,
        launcher: nil
    )

    private init(
        id: String,
        name: String,
        subtitle: String,
        program: ProgramKind,
        envBadge: String?,
        launcher: AimConfig.PaneLauncher?
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.program = program
        self.envBadge = envBadge
        self.launcher = launcher
    }

    /// Builds the ordered picker options from configured launchers plus a
    /// trailing Sandboxed Shell fallback, returning both the options list and
    /// the default selected index matching `detectedProgram`.
    public static func buildOptions(
        launchers: [AimConfig.PaneLauncher],
        detectedProgram: ProgramKind
    ) -> (options: [SandboxLauncherOption], initialIndex: Int) {
        let base = launchers.isEmpty ? AimConfig.PaneLauncher.builtInDefaults : launchers
        var options = base.map(SandboxLauncherOption.init(launcher:))
        options.append(.sandboxedShell)
        let matchIdx = options.firstIndex(where: { $0.program == detectedProgram }) ?? 0
        return (options, matchIdx)
    }

    /// Converts the selected option into a `PaneLaunchSpec` with `sandboxed: true`
    /// explicitly forced so the new window always runs inside Seatbelt.
    public func toForcedSandboxedLaunchSpec(
        homeDirectory: String = NSHomeDirectory(),
        expandHome: Bool = true
    ) -> PaneLaunchSpec {
        if let launcher {
            return launcher.toLaunchSpec(
                homeDirectory: homeDirectory,
                sandboxedOverride: true,
                expandHome: expandHome
            )
        }
        return PaneLaunchSpec(
            argv: nil,
            env: [:],
            sandboxed: true,
            program: .shell
        )
    }
}

/// Full pane-area loading window with a centered floating agent picker, shown
/// immediately in the target session when the user chooses to start a new
/// Reference-counted holder for the `SandboxLauncherStageView`'s local `NSEvent`
/// key monitor so `MainWindowController` can synchronously unregister the monitor
/// on any external dismissal (`Cmd+W`, `Cmd+P`, sidebar switch, window close)
/// instead of relying on SwiftUI's delayed `.onDisappear`.
@MainActor
final class SandboxLauncherKeyMonitorBox {
    private var token: Any?

    func install(_ handler: @escaping @MainActor (NSEvent) -> NSEvent?) {
        remove()
        token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handler(event)
        }
    }

    func remove() {
        if let token {
            NSEvent.removeMonitor(token)
            self.token = nil
        }
    }
}

/// sandboxed window instead of an unsandboxed agent pane.
struct SandboxLauncherStageView: View {
    let workingDirectory: String
    let detectedProgram: ProgramKind
    let remoteHostName: String?
    let settings: AppSettings
    let keyMonitorBox: SandboxLauncherKeyMonitorBox
    let shouldHandleKeyEvent: (NSEvent) -> Bool
    let onSelect: (SandboxLauncherOption) -> Void
    let onOpenLauncherSettings: () -> Void
    let onCancel: () -> Void

    @State private var selectedIndex: Int = 0
    @State private var hoveredID: String?

    private static let sandboxGreen = Color(red: 0.16, green: 0.68, blue: 0.34)

    private var theme: AppTheme { settings.theme }
    private var abbreviatedDir: String { abbreviateHomePath(workingDirectory) }
    private var resolved: (options: [SandboxLauncherOption], initialIndex: Int) {
        SandboxLauncherOption.buildOptions(
            launchers: settings.launchers,
            detectedProgram: detectedProgram
        )
    }

    var body: some View {
        let options = resolved.options
        let safeIndex = min(max(0, selectedIndex), max(0, options.count - 1))

        VStack(spacing: 0) {
            stageHeader
            Divider()
                .overlay(theme.foregroundColor.opacity(0.08))
            ZStack {
                Color.clear
                pickerCard(options: options, selectedIndex: safeIndex)
                    .padding(24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(
            RoundedRectangle(cornerRadius: PaneCardView.cornerRadius, style: .continuous)
                .fill(theme.backgroundColor.opacity(settings.opacity))
        )
        .clipShape(RoundedRectangle(cornerRadius: PaneCardView.cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PaneCardView.cornerRadius, style: .continuous)
                .strokeBorder(
                    remoteHostName != nil
                        ? Color(nsColor: PaneHeaderView.remoteAccentColor).opacity(0.65)
                        : theme.focusRingColorSwiftUI,
                    lineWidth: 1.25
                )
        )
        .onAppear {
            selectedIndex = resolved.initialIndex
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
        }
    }

    private var stageHeader: some View {
        HStack(spacing: 7) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Self.sandboxGreen)

            Text("New Sandboxed Window")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.foregroundColor.opacity(0.92))
                .lineLimit(1)

            if !abbreviatedDir.isEmpty {
                Text(abbreviatedDir)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(theme.foregroundColor.opacity(0.48))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)

            if let remoteHostName {
                HStack(spacing: 4) {
                    Circle()
                        .fill(Color(nsColor: PaneHeaderView.remoteAccentColor))
                        .frame(width: 5.5, height: 5.5)
                    Text(remoteHostName)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(theme.foregroundColor.opacity(0.84))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(theme.foregroundColor.opacity(0.08))
                )
            }

            HStack(spacing: 4) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 9.5, weight: .semibold))
                Text("sandboxed")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(Self.sandboxGreen)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Self.sandboxGreen.opacity(0.14))
            )

            Button {
                removeKeyMonitor()
                onCancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.foregroundColor.opacity(0.55))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Cancel (Esc)")
        }
        .padding(.horizontal, 12)
        .frame(height: PaneHeaderView.height)
    }

    private func pickerCard(options: [SandboxLauncherOption], selectedIndex: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Card Header
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Self.sandboxGreen)

                    Text("Start Sandboxed Window")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.foregroundColor.opacity(0.95))

                    Spacer()

                    Text("SANDBOXED")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(Self.sandboxGreen)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Self.sandboxGreen.opacity(0.15))
                        )
                }

                HStack(spacing: 6) {
                    Text("Choose which agent to launch in")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.foregroundColor.opacity(0.62))
                    Text(abbreviatedDir.isEmpty ? "~" : abbreviatedDir)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.foregroundColor.opacity(0.86))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(theme.foregroundColor.opacity(0.08))
                        )
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)

            Divider()
                .overlay(theme.foregroundColor.opacity(0.10))

            // Agent Options List
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 3) {
                    ForEach(Array(options.enumerated()), id: \.element.id) { idx, option in
                        let isSelected = idx == selectedIndex
                        let isHovered = hoveredID == option.id
                        Button {
                            removeKeyMonitor()
                            onSelect(option)
                        } label: {
                            HStack(spacing: 10) {
                                ProgramIconView(
                                    program: option.program,
                                    size: 20,
                                    darkMode: theme.isDark
                                )

                                VStack(alignment: .leading, spacing: 1.5) {
                                    HStack(spacing: 6) {
                                        Text(option.name)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(theme.foregroundColor.opacity(0.94))
                                            .lineLimit(1)
                                        if let envBadge = option.envBadge {
                                            Text(envBadge)
                                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                                .foregroundStyle(theme.foregroundColor.opacity(0.60))
                                                .lineLimit(1)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                        .fill(theme.foregroundColor.opacity(0.08))
                                                )
                                        }
                                    }
                                    Text(option.subtitle)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(theme.foregroundColor.opacity(0.54))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }

                                Spacer(minLength: 6)

                                if isSelected {
                                    Text("↵")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Self.sandboxGreen)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                .fill(Self.sandboxGreen.opacity(0.15))
                                        )
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(
                                        isSelected
                                            ? Self.sandboxGreen.opacity(theme.isDark ? 0.16 : 0.12)
                                            : (isHovered ? theme.foregroundColor.opacity(0.06) : Color.clear)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(
                                                isSelected ? Self.sandboxGreen.opacity(0.45) : Color.clear,
                                                lineWidth: 1
                                            )
                                    )
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            hoveredID = hovering ? option.id : (hoveredID == option.id ? nil : hoveredID)
                            if hovering {
                                selectedIndexStateUpdate(idx)
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .frame(maxHeight: 320)

            Divider()
                .overlay(theme.foregroundColor.opacity(0.10))

            // Footer
            HStack(spacing: 8) {
                Text("↑↓ Navigate  ·  ↵ Launch  ·  esc Cancel")
                    .font(.system(size: 10.5))
                    .foregroundStyle(theme.foregroundColor.opacity(0.48))
                    .lineLimit(1)

                Spacer(minLength: 6)

                Button("Launchers…") {
                    removeKeyMonitor()
                    onOpenLauncherSettings()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.foregroundColor.opacity(0.68))

                Button("Cancel") {
                    removeKeyMonitor()
                    onCancel()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.foregroundColor.opacity(0.80))
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(theme.foregroundColor.opacity(0.09))
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: 460)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(theme.sidebarBackgroundColor.opacity(theme.isDark ? 0.94 : 0.96))
        )
        .glassEffect(.regular, in: .rect(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(theme.foregroundColor.opacity(theme.isDark ? 0.14 : 0.12), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(theme.isDark ? 0.45 : 0.18), radius: 22, y: 10)
    }

    private func selectedIndexStateUpdate(_ idx: Int) {
        selectedIndex = idx
    }

    private func installKeyMonitor() {
        keyMonitorBox.install { event in
            guard shouldHandleKeyEvent(event) else { return event }
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            guard mods.isEmpty else { return event }
            let options = resolved.options
            guard !options.isEmpty else { return event }
            switch event.keyCode {
            case 53: // Escape
                removeKeyMonitor()
                onCancel()
                return nil
            case 125: // Down arrow
                selectedIndex = (selectedIndex + 1) % options.count
                return nil
            case 126: // Up arrow
                selectedIndex = (selectedIndex - 1 + options.count) % options.count
                return nil
            case 36, 76: // Return / keypad Enter
                let clamped = min(max(0, selectedIndex), options.count - 1)
                removeKeyMonitor()
                onSelect(options[clamped])
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        keyMonitorBox.remove()
    }
}

private extension AppTheme {
    var focusRingColorSwiftUI: Color {
        Color(nsColor: focusRingColor)
    }
}
