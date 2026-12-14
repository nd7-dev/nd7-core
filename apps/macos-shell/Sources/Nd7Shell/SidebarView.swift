import SwiftUI

import Nd7CoreModel

/// Which workspace window is on screen.
///
/// The window controller is the only writer, and it writes after every change
/// to the workspace, so the selection pill follows the panes even when a
/// closed window hands the screen to another one.
@Observable
@MainActor
final class ShownWindow {
    var id: WindowID

    init(id: WindowID) {
        self.id = id
    }
}

/// The symbol and tint the session rail draws a program's icon with. Plain SF
/// Symbols on flat colour: nothing here imitates a vendor's mark.
public func sidebarIcon(for program: ProgramKind) -> (symbol: String, tint: Color) {
    switch program {
    case .shell: ("terminal.fill", .gray)
    case .claude: ("bubble.left.fill", .orange)
    case .codex: ("curlybraces", .teal)
    case .antigravity: ("arrow.up.circle.fill", .indigo)
    case .gemini: ("circle.hexagongrid.fill", .purple)
    }
}

/// Session and window info living directly on the window's translucent back
/// layer (no separate sidebar container or floating sidebar chrome), matching
/// Rex's two-layer layout.
struct SidebarView: View {
    let backend: any Nd7Backend
    let shown: ShownWindow
    let settings: AppSettings
    let select: (WindowID) -> Void
    let toggleRail: () -> Void
    let toggleSwitcher: () -> Void
    let newWindow: () -> Void
    let newSession: () -> Void
    let openSettings: () -> Void

    var body: some View {
        let theme = settings.theme
        VStack(spacing: 0) {
            // Top control strip aligned with the window traffic lights on the
            // far left, living directly on the translucent base layer.
            HStack(spacing: 4) {
                Spacer(minLength: 70)
                RailIconButton(
                    symbol: "sidebar.left",
                    help: "Toggle Sidebar (⌃⌘S)",
                    theme: theme,
                    action: toggleRail
                )
                RailIconButton(
                    symbol: "command",
                    help: "Switch Window (⌘K)",
                    theme: theme,
                    action: toggleSwitcher
                )
                Menu {
                    Button("New Window", action: newWindow)
                    Button("New Session", action: newSession)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.foregroundColor.opacity(0.68))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("New Window or Session")
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .padding(.top, 1)
            .padding(.bottom, 6)

            // Session list directly on the back layer (transparent canvas).
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Image(systemName: "laptopcomputer")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.foregroundColor.opacity(0.55))
                            .frame(width: 18, height: 18)
                        Text("This Mac")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(theme.foregroundColor.opacity(0.86))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)

                    ForEach(backend.sessions) { session in
                        Text(session.label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(theme.foregroundColor.opacity(0.42))
                            .padding(.horizontal, 10)
                            .padding(.top, 10)
                            .padding(.bottom, 3)

                        ForEach(session.windows) { window in
                            let selected = window.id == shown.id
                            WindowRow(
                                window: window,
                                showBusy: settings.showBusyIndicators,
                                theme: theme,
                                selected: selected,
                                onSelect: { select(window.id) }
                            )
                            .contextMenu {
                                Button("New Window") {
                                    let blockID = window.focusedBlock ?? window.layout.leaves.first
                                    let dir = blockID.flatMap { window.blocks[$0]?.workingDirectory }
                                    if let id = backend.newWindow(
                                        in: session.id,
                                        label: "Shell",
                                        workingDirectory: (dir?.isEmpty == false ? dir! : NSHomeDirectory()),
                                        program: .shell
                                    ) {
                                        select(id)
                                    }
                                }
                                Button("Close Window", role: .destructive) {
                                    for block in window.layout.leaves {
                                        backend.closeBlock(block)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 8)
            }

            HStack(spacing: 7) {
                AimMarkView(size: 15, darkMode: theme.isDark)
                Text(AimBrand.productName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.foregroundColor.opacity(0.58))
                Spacer()
                RailIconButton(
                    symbol: "gearshape",
                    help: "Settings (⌘,)",
                    theme: theme,
                    action: openSettings
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(Color.clear)
        .ignoresSafeArea(.container, edges: .top)
    }
}

private struct RailIconButton: View {
    let symbol: String
    let help: String
    let theme: AppTheme
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.foregroundColor.opacity(hovered ? 0.92 : 0.62))
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovered ? theme.foregroundColor.opacity(0.08) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help)
    }
}

/// One window row directly on the translucent back layer: program icon, label,
/// and busy indicator, with a subtle glass selection capsule when active.
private struct WindowRow: View {
    let window: Nd7CoreModel.Window
    let showBusy: Bool
    let theme: AppTheme
    let selected: Bool
    let onSelect: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                ProgramIcon(program: program)
                Text(window.label)
                    .font(.system(size: 12.5, weight: selected ? .medium : .regular))
                    .foregroundStyle(theme.foregroundColor.opacity(selected ? 0.96 : 0.74))
                    .lineLimit(1)
                Spacer(minLength: 12)
                if showBusy && isBusy {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.cursorColor)
                        .symbolEffect(.variableColor.iterative)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5.5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        selected
                            ? theme.sidebarSelectionColor
                            : (hovered ? theme.foregroundColor.opacity(0.05) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                selected ? theme.sidebarSelectionBorderColor : Color.clear,
                                lineWidth: 0.75
                            )
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }

    /// One pane working marks the whole row, as in Rex: the row stands for
    /// the window, and the user wants to know that something in it is moving.
    private var isBusy: Bool {
        window.blocks.values.contains { $0.activity == .busy }
    }

    /// What the window's focused pane runs, or its first pane when nothing
    /// holds the focus.
    private var program: ProgramKind {
        let block = window.focusedBlock ?? window.layout.leaves.first
        return block.flatMap { window.blocks[$0] }?.program ?? .shell
    }
}

private struct ProgramIcon: View {
    let program: ProgramKind

    var body: some View {
        let icon = sidebarIcon(for: program)
        Image(systemName: icon.symbol)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 18, height: 18)
            .background(icon.tint.gradient, in: .rect(cornerRadius: 5, style: .continuous))
    }
}
