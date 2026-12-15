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

/// Which session or window row is currently being edited inline in the rail.
@Observable
@MainActor
final class RailEditingState {
    enum Target: Equatable {
        case session(SessionID)
        case window(WindowID)
    }

    var target: Target?
    var draft: String = ""
    var focusToken: Int = 0

    func beginRenaming(session: Session) {
        draft = session.label
        target = .session(session.id)
        focusToken += 1
    }

    func beginRenaming(window: Nd7CoreModel.Window) {
        draft = window.label
        target = .window(window.id)
        focusToken += 1
    }

    func cancel() {
        target = nil
        draft = ""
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
/// Rex's two-layer layout with folding sessions, inline rename, and full CRUD.
struct SidebarView: View {
    let backend: any Nd7Backend
    let shown: ShownWindow
    let editing: RailEditingState
    let settings: AppSettings
    let select: (WindowID) -> Void
    let toggleRail: () -> Void
    let toggleSwitcher: () -> Void
    let newWindow: () -> Void
    let newWindowInSession: (SessionID) -> Void
    let newSession: () -> Void
    let renameSession: (SessionID, String) -> Void
    let renameWindow: (WindowID, String) -> Void
    let splitWindow: (WindowID, SplitAxis) -> Void
    let duplicateWindow: (SessionID, Nd7CoreModel.Window) -> Void
    let closeWindow: (WindowID, SessionID) -> Void
    let destroySession: (Session) -> Void
    let onFinishEditing: () -> Void
    let openSettings: () -> Void

    @Namespace private var selectionNamespace

    private var motionMultiplier: Double {
        settings.animationStyle.durationMultiplier
    }

    private var selectionAnimation: Animation? {
        guard motionMultiplier > 0 else { return nil }
        return .spring(response: 0.22 * motionMultiplier, dampingFraction: 0.84)
    }

    private var foldAnimation: Animation? {
        guard motionMultiplier > 0 else { return nil }
        return .spring(response: 0.20 * motionMultiplier, dampingFraction: 0.88)
    }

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
                        let folded = settings.isSessionFolded(session.id)
                        SessionHeaderRow(
                            session: session,
                            folded: folded,
                            showBusy: settings.showBusyIndicators,
                            animationStyle: settings.animationStyle,
                            theme: theme,
                            editing: editing,
                            onToggleFold: {
                                if let foldAnimation {
                                    withAnimation(foldAnimation) {
                                        settings.toggleSessionFolded(session.id)
                                    }
                                } else {
                                    settings.toggleSessionFolded(session.id)
                                }
                            },
                            onNewWindow: {
                                if let foldAnimation {
                                    withAnimation(foldAnimation) {
                                        settings.setSessionFolded(session.id, folded: false)
                                    }
                                } else {
                                    settings.setSessionFolded(session.id, folded: false)
                                }
                                newWindowInSession(session.id)
                            },
                            onCommitRename: { newLabel in
                                renameSession(session.id, newLabel)
                            },
                            onFinishEditing: onFinishEditing,
                            onDestroy: { destroySession(session) }
                        )

                        if !folded {
                            ForEach(session.windows) { window in
                                let selected = window.id == shown.id
                                WindowRow(
                                    window: window,
                                    showBusy: settings.showBusyIndicators,
                                    animationStyle: settings.animationStyle,
                                    theme: theme,
                                    selected: selected,
                                    selectionNamespace: selectionNamespace,
                                    editing: editing,
                                    onSelect: { select(window.id) },
                                    onCommitRename: { newLabel in
                                        renameWindow(window.id, newLabel)
                                    },
                                    onFinishEditing: onFinishEditing,
                                    onClose: { closeWindow(window.id, session.id) }
                                )
                                .transition(
                                    motionMultiplier > 0
                                        ? .opacity.combined(with: .move(edge: .top))
                                        : .identity
                                )
                                .contextMenu {
                                    Button("Rename Window…") {
                                        editing.beginRenaming(window: window)
                                    }
                                    Divider()
                                    Button("Split Right") {
                                        splitWindow(window.id, .horizontal)
                                    }
                                    Button("Split Down") {
                                        splitWindow(window.id, .vertical)
                                    }
                                    Button("Duplicate Window") {
                                        duplicateWindow(session.id, window)
                                    }
                                    Divider()
                                    Button("Close Window", role: .destructive) {
                                        closeWindow(window.id, session.id)
                                    }
                                }
                            }
                        }
                    }
                }
                .animation(selectionAnimation, value: shown.id)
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

private struct SessionHeaderRow: View {
    let session: Session
    let folded: Bool
    let showBusy: Bool
    let animationStyle: AimAnimationStyle
    let theme: AppTheme
    @Bindable var editing: RailEditingState
    let onToggleFold: () -> Void
    let onNewWindow: () -> Void
    let onCommitRename: (String) -> Void
    let onFinishEditing: () -> Void
    let onDestroy: () -> Void

    @State private var hovered = false

    private var isEditing: Bool {
        editing.target == .session(session.id)
    }

    private var hasBusyWindow: Bool {
        session.windows.contains { window in
            window.blocks.values.contains { $0.activity == .busy }
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "chevron.right")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(theme.foregroundColor.opacity(hovered ? 0.65 : 0.38))
                .rotationEffect(.degrees(folded ? 0 : 90))
                .animation(
                    animationStyle.isEnabled
                        ? .easeOut(duration: 0.14 * animationStyle.durationMultiplier)
                        : nil,
                    value: folded
                )
                .frame(width: 11, height: 11)

            if isEditing {
                FocusableTextField(
                    text: $editing.draft,
                    placeholder: "Session name",
                    font: .systemFont(ofSize: 11, weight: .medium),
                    textColor: theme.foregroundNSColor.withAlphaComponent(0.95),
                    focusToken: editing.focusToken,
                    selectAllOnFocus: true,
                    interceptArrows: false,
                    commitOnBlur: true,
                    onSubmit: { commitRename() },
                    onEscape: { cancelRename() },
                    onBlur: { commitRename() }
                )
                .frame(height: 17)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(theme.foregroundColor.opacity(0.12))
                )
            } else {
                Text(session.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.foregroundColor.opacity(hovered ? 0.68 : 0.45))
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if folded && showBusy && hasBusyWindow {
                Image(systemName: "ellipsis")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.cursorColor)
                    .symbolEffect(.variableColor.iterative)
            }

            if folded {
                Text("\(session.windows.count)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.foregroundColor.opacity(0.55))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        Capsule()
                            .fill(theme.foregroundColor.opacity(0.08))
                    )
            }

            if hovered && !isEditing {
                Button(action: onNewWindow) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.foregroundColor.opacity(0.62))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("New Window in \(session.label)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 9)
        .padding(.bottom, 3)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture(count: 2) {
            editing.beginRenaming(session: session)
        }
        .onTapGesture(count: 1) {
            if !isEditing {
                onToggleFold()
            }
        }
        .contextMenu {
            Button("New Window in Session", action: onNewWindow)
            Button("Rename Session…") {
                editing.beginRenaming(session: session)
            }
            Button(folded ? "Unfold Session" : "Fold Session", action: onToggleFold)
            Divider()
            Button("Close Session…", role: .destructive, action: onDestroy)
        }
    }

    private func commitRename() {
        guard isEditing else { return }
        let trimmed = editing.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        editing.cancel()
        if !trimmed.isEmpty && trimmed != session.label {
            onCommitRename(trimmed)
        }
        onFinishEditing()
    }

    private func cancelRename() {
        guard isEditing else { return }
        editing.cancel()
        onFinishEditing()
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
        .animation(.easeOut(duration: 0.12), value: hovered)
        .onHover { hovered = $0 }
        .help(help)
    }
}

/// One window row directly on the translucent back layer: program icon, label
/// (with double-click inline rename), busy indicator, and hover close button.
private struct WindowRow: View {
    let window: Nd7CoreModel.Window
    let showBusy: Bool
    let animationStyle: AimAnimationStyle
    let theme: AppTheme
    let selected: Bool
    let selectionNamespace: Namespace.ID
    @Bindable var editing: RailEditingState
    let onSelect: () -> Void
    let onCommitRename: (String) -> Void
    let onFinishEditing: () -> Void
    let onClose: () -> Void

    @State private var hovered = false

    private var isEditing: Bool {
        editing.target == .window(window.id)
    }

    var body: some View {
        HStack(spacing: 8) {
            ProgramIcon(program: program)
            if isEditing {
                FocusableTextField(
                    text: $editing.draft,
                    placeholder: "Window name",
                    font: .systemFont(ofSize: 12.5, weight: .medium),
                    textColor: theme.foregroundNSColor.withAlphaComponent(0.96),
                    focusToken: editing.focusToken,
                    selectAllOnFocus: true,
                    interceptArrows: false,
                    commitOnBlur: true,
                    onSubmit: { commitRename() },
                    onEscape: { cancelRename() },
                    onBlur: { commitRename() }
                )
                .frame(height: 18)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(theme.foregroundColor.opacity(0.12))
                )
            } else {
                Text(window.label)
                    .font(.system(size: 12.5, weight: selected ? .medium : .regular))
                    .foregroundStyle(theme.foregroundColor.opacity(selected ? 0.96 : 0.74))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if showBusy && isBusy {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.cursorColor)
                    .symbolEffect(.variableColor.iterative)
            }
            if hovered && !isEditing {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(theme.foregroundColor.opacity(0.55))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close Window")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.sidebarSelectionColor)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(theme.sidebarSelectionBorderColor, lineWidth: 0.75)
                    )
                    .matchedGeometryEffect(id: "activeWindowPill", in: selectionNamespace)
            } else if hovered {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.foregroundColor.opacity(0.05))
            }
        }
        .animation(
            animationStyle.isEnabled
                ? .easeOut(duration: 0.12 * animationStyle.durationMultiplier)
                : nil,
            value: hovered
        )
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture(count: 2) {
            editing.beginRenaming(window: window)
        }
        .onTapGesture(count: 1) {
            if !isEditing {
                onSelect()
            }
        }
    }

    private func commitRename() {
        guard isEditing else { return }
        let trimmed = editing.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        editing.cancel()
        if !trimmed.isEmpty && trimmed != window.label {
            onCommitRename(trimmed)
        }
        onFinishEditing()
    }

    private func cancelRename() {
        guard isEditing else { return }
        editing.cancel()
        onFinishEditing()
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
