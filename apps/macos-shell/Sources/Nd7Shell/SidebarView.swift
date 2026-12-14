import SwiftUI

import Nd7CoreModel

/// Which workspace window is on screen.
///
/// The window controller is the only writer, and it writes after every change
/// to the workspace, so the sidebar's selection pill follows the panes even
/// when a closed window hands the screen to another one.
@Observable
@MainActor
final class ShownWindow {
    var id: WindowID

    init(id: WindowID) {
        self.id = id
    }
}

/// The symbol and tint the sidebar draws a program's icon with. Plain SF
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

/// The sidebar: this machine, then a group per session holding a row per
/// window. Picking a row puts that window's panes on screen.
struct SidebarView: View {
    let backend: any Nd7Backend
    let shown: ShownWindow
    let settings: AppSettings
    let select: (WindowID) -> Void
    let openSettings: () -> Void

    var body: some View {
        let theme = settings.theme
        VStack(spacing: 0) {
            List(selection: selection) {
                HStack(spacing: 8) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.foregroundColor.opacity(0.6))
                        .frame(width: 18, height: 18)
                    Text("This Mac")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.foregroundColor.opacity(0.9))
                }
                .selectionDisabled(true)
                .listRowBackground(Color.clear)

                ForEach(backend.sessions) { session in
                    Section {
                        ForEach(session.windows) { window in
                            let selected = window.id == shown.id
                            WindowRow(
                                window: window,
                                showBusy: settings.showBusyIndicators,
                                theme: theme,
                                selected: selected
                            )
                            .tag(window.id)
                            .listRowBackground(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(selected ? theme.sidebarSelectionColor : Color.clear)
                                    .padding(.horizontal, 6)
                            )
                            .contextMenu {
                                Button("New Window") {
                                    if let id = backend.newWindow(
                                        in: session.id,
                                        label: "Shell",
                                        workingDirectory: NSHomeDirectory(),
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
                    } header: {
                        Text(session.label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(theme.foregroundColor.opacity(0.45))
                            .textCase(nil)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            HStack(spacing: 7) {
                AimMarkView(size: 15, darkMode: theme.isDark)
                Text(AimBrand.productName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.foregroundColor.opacity(0.6))
                Spacer()
                Button(action: openSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.foregroundColor.opacity(0.6))
                        .frame(width: 26, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Settings (⌘,)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(theme.sidebarBackgroundColor)
    }

    /// Picking a row is a request to show that window, not a change the
    /// sidebar makes itself: the pill moves when the controller says the
    /// window is on screen.
    private var selection: Binding<WindowID?> {
        Binding(
            get: { shown.id },
            set: { picked in
                if let picked { select(picked) }
            }
        )
    }
}

/// One window: the icon of what it runs, then its label.
private struct WindowRow: View {
    let window: Nd7CoreModel.Window
    let showBusy: Bool
    let theme: AppTheme
    let selected: Bool

    var body: some View {
        HStack(spacing: 8) {
            ProgramIcon(program: program)
            Text(window.label)
                .font(.system(size: 13, weight: selected ? .medium : .regular))
                .foregroundStyle(theme.foregroundColor.opacity(selected ? 0.96 : 0.78))
                .lineLimit(1)
            // The busy indicator lands at the trailing edge, so a long label
            // stops short of it rather than running under it.
            Spacer(minLength: 20)
            if showBusy && isBusy {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.cursorColor)
                    .symbolEffect(.variableColor.iterative)
            }
        }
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
