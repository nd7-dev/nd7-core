import AppKit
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

/// Visual badge spec for one `ProgramKind`: verified BMP Nerd Font glyph,
/// SF Symbol fallback (when no Nerd Font is installed), and signature tint.
public struct ProgramBadgeStyle: Sendable {
    public let nerdGlyph: String
    public let sfSymbol: String
    public let tint: Color

    public init(nerdGlyph: String, sfSymbol: String, tint: Color) {
        self.nerdGlyph = nerdGlyph
        self.sfSymbol = sfSymbol
        self.tint = tint
    }
}

/// Full Nerd Font + SF Symbol badge specification for every recognized program.
public func sidebarBadge(for program: ProgramKind) -> ProgramBadgeStyle {
    switch program {
    case .shell:
        ProgramBadgeStyle(
            nerdGlyph: "\u{F489}", sfSymbol: "terminal.fill",
            tint: Color(nsColor: ProgramIconRenderer.tileTint(for: .shell))
        )
    case .bash:
        ProgramBadgeStyle(
            nerdGlyph: "\u{E795}", sfSymbol: "applescript.fill",
            tint: Color(nsColor: ProgramIconRenderer.tileTint(for: .bash))
        )
    case .zsh:
        ProgramBadgeStyle(
            nerdGlyph: "\u{F489}", sfSymbol: "chevron.right.2",
            tint: Color(nsColor: ProgramIconRenderer.tileTint(for: .zsh))
        )
    case .fish:
        ProgramBadgeStyle(
            nerdGlyph: "\u{F489}", sfSymbol: "fish.fill",
            tint: Color(nsColor: ProgramIconRenderer.tileTint(for: .fish))
        )
    case .claude:
        ProgramBadgeStyle(
            nerdGlyph: "\u{F069}", sfSymbol: "bubble.left.fill",
            tint: Color(red: 0.86, green: 0.47, blue: 0.24)
        )
    case .antigravity:
        ProgramBadgeStyle(
            nerdGlyph: "\u{F135}", sfSymbol: "arrow.up.circle.fill",
            tint: Color(red: 0.36, green: 0.44, blue: 0.92)
        )
    case .codex:
        ProgramBadgeStyle(
            nerdGlyph: "\u{F121}", sfSymbol: "curlybraces",
            tint: Color(red: 0.13, green: 0.67, blue: 0.64)
        )
    case .gemini:
        ProgramBadgeStyle(
            nerdGlyph: "\u{F005}", sfSymbol: "circle.hexagongrid.fill",
            tint: Color(red: 0.63, green: 0.38, blue: 0.89)
        )
    case .opencode:
        ProgramBadgeStyle(
            nerdGlyph: "\u{F120}", sfSymbol: "sparkles",
            tint: Color(red: 0.16, green: 0.69, blue: 0.86)
        )
    case .neovim:
        ProgramBadgeStyle(
            nerdGlyph: "\u{E62B}", sfSymbol: "pencil.and.outline",
            tint: Color(red: 0.18, green: 0.72, blue: 0.38)
        )
    case .vim:
        ProgramBadgeStyle(
            nerdGlyph: "\u{E62B}", sfSymbol: "chevron.left.forwardslash.chevron.right",
            tint: Color(red: 0.14, green: 0.54, blue: 0.26)
        )
    case .git:
        ProgramBadgeStyle(
            nerdGlyph: "\u{E702}", sfSymbol: "arrow.triangle.branch",
            tint: Color(red: 0.90, green: 0.34, blue: 0.24)
        )
    case .ssh:
        ProgramBadgeStyle(
            nerdGlyph: "\u{F233}", sfSymbol: "network",
            tint: Color(red: 0.22, green: 0.57, blue: 0.91)
        )
    case .docker:
        ProgramBadgeStyle(
            nerdGlyph: "\u{F308}", sfSymbol: "shippingbox.fill",
            tint: Color(red: 0.12, green: 0.55, blue: 0.87)
        )
    case .rust:
        ProgramBadgeStyle(
            nerdGlyph: "\u{E7A8}", sfSymbol: "gearshape.2.fill",
            tint: Color(red: 0.80, green: 0.36, blue: 0.17)
        )
    case .python:
        ProgramBadgeStyle(
            nerdGlyph: "\u{E73C}", sfSymbol: "chevron.left.slash.chevron.right",
            tint: Color(red: 0.24, green: 0.50, blue: 0.76)
        )
    case .node:
        ProgramBadgeStyle(
            nerdGlyph: "\u{E718}", sfSymbol: "cube.fill",
            tint: Color(red: 0.36, green: 0.68, blue: 0.29)
        )
    case .go:
        ProgramBadgeStyle(
            nerdGlyph: "\u{E627}", sfSymbol: "bolt.fill",
            tint: Color(red: 0.00, green: 0.68, blue: 0.85)
        )
    case .monitor:
        ProgramBadgeStyle(
            nerdGlyph: "\u{F080}", sfSymbol: "chart.bar.fill",
            tint: Color(red: 0.84, green: 0.28, blue: 0.58)
        )
    case .pager:
        ProgramBadgeStyle(
            nerdGlyph: "\u{F02D}", sfSymbol: "doc.text.fill",
            tint: Color(red: 0.78, green: 0.60, blue: 0.22)
        )
    }
}

/// The symbol and tint the session rail / pane header draws a program's icon with.
public func sidebarIcon(for program: ProgramKind) -> (symbol: String, tint: Color) {
    let badge = sidebarBadge(for: program)
    return (badge.sfSymbol, badge.tint)
}

/// Session and window info living directly on the window's translucent back
/// layer (no separate sidebar container or floating sidebar chrome), matching
/// Rex's two-layer layout with folding sessions, inline rename, and full CRUD.
struct SidebarView: View {
    let backend: any Nd7Backend
    let shown: ShownWindow
    let editing: RailEditingState
    let settings: AppSettings
    let statsMonitor: SystemStatsMonitor
    let select: (WindowID) -> Void
    let toggleRail: () -> Void
    let toggleSwitcher: () -> Void
    let newWindow: () -> Void
    let newWindowInSession: (SessionID) -> Void
    let newSession: () -> Void
    let renameSession: (SessionID, String) -> Void
    let renameWindow: (WindowID, String) -> Void
    let moveSession: (SessionID, Int) -> Void
    let moveWindow: (WindowID, SessionID, Int?) -> Void
    let splitWindow: (WindowID, SplitAxis) -> Void
    let duplicateWindow: (SessionID, Nd7CoreModel.Window) -> Void
    let closeWindow: (WindowID, SessionID) -> Void
    let destroySession: (Session) -> Void
    let onFinishEditing: () -> Void
    let openSettings: () -> Void

    @Namespace private var selectionNamespace
    @State private var dragController = SidebarLiveDragController()

    private var motionMultiplier: Double {
        settings.animationStyle.durationMultiplier
    }

    private var selectionAnimation: Animation? {
        guard motionMultiplier > 0 else { return nil }
        return .spring(response: 0.22 * motionMultiplier, dampingFraction: 0.84)
    }

    private var listAnimation: Animation? {
        guard motionMultiplier > 0 else { return nil }
        return .spring(response: 0.25 * motionMultiplier, dampingFraction: 0.84)
    }

    private var foldAnimation: Animation? {
        guard motionMultiplier > 0 else { return nil }
        return .spring(response: 0.20 * motionMultiplier, dampingFraction: 0.88)
    }

    private var rowTransition: AnyTransition {
        guard motionMultiplier > 0 else { return .identity }
        return .asymmetric(
            insertion: .opacity
                .combined(with: .move(edge: .top))
                .combined(with: .scale(scale: 0.96, anchor: .top)),
            removal: .opacity
                .combined(with: .scale(scale: 0.96, anchor: .center))
        )
    }

    private struct StructureEntry: Equatable {
        let sessionID: SessionID
        let folded: Bool
        let collapsedForDrag: Bool
        let windowIDs: [WindowID]
    }

    private var displayedSessions: [Session] {
        dragController.draftSessions ?? backend.sessions
    }

    private var structureKey: [StructureEntry] {
        displayedSessions.map { session in
            StructureEntry(
                sessionID: session.id,
                folded: settings.isSessionFolded(session.id),
                collapsedForDrag: dragController.draggedSessionID == session.id,
                windowIDs: session.windows.map(\.id)
            )
        }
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

            // Session list directly on the back layer (transparent canvas),
            // wrapped in a named coordinate space for 120 fps Liquid Glass
            // direct-manipulation drag-and-drop with live spring reflow.
            let flatRows = dragController.buildFlatRows(
                from: displayedSessions,
                isSessionFolded: { settings.isSessionFolded($0) }
            )
            ZStack(alignment: .topLeading) {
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

                        ForEach(flatRows) { row in
                            switch row {
                            case let .sessionHeader(session):
                                let folded = settings.isSessionFolded(session.id)
                                let sessionPendingCount = backend.pendingPermissions.filter {
                                    $0.sessionID == session.id
                                }.count
                                let isDragged = dragController.activeItem == .session(session.id)
                                let isFoldedDropTarget = dragController.hoveredFoldedSession == session.id
                                let isEmptiedDraft = dragController.isDragging && session.windows.isEmpty

                                SessionHeaderRow(
                                    session: session,
                                    folded: folded,
                                    pendingPermissionCount: sessionPendingCount,
                                    showBusy: settings.showBusyIndicators,
                                    animationStyle: settings.animationStyle,
                                    theme: theme,
                                    isDropHighlighted: isFoldedDropTarget,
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
                                .opacity(isDragged ? 0.001 : (isEmptiedDraft ? 0.42 : 1.0))
                                .overlay {
                                    if isDragged {
                                        SidebarLandingSlot(
                                            height: 22,
                                            cornerRadius: 6,
                                            theme: theme
                                        )
                                        .padding(.top, 5)
                                    }
                                }
                                .onGeometryChange(for: CGRect.self) { proxy in
                                    proxy.frame(in: .named("sidebarList"))
                                } action: { frame in
                                    dragController.updateRowFrame(row.id, frame: frame)
                                }
                                .simultaneousGesture(
                                    DragGesture(minimumDistance: 6, coordinateSpace: .named("sidebarList"))
                                        .onChanged { value in
                                            guard editing.target == nil else { return }
                                            dragController.beginOrUpdateDrag(
                                                payload: .session(session.id),
                                                value: value,
                                                sessions: backend.sessions,
                                                shownWindowID: shown.id,
                                                isSessionFolded: { settings.isSessionFolded($0) },
                                                unfoldSession: { sid in
                                                    withAnimation(foldAnimation) {
                                                        settings.setSessionFolded(sid, folded: false)
                                                    }
                                                },
                                                animation: listAnimation
                                            )
                                        }
                                        .onEnded { _ in
                                            guard dragController.activeItem == .session(session.id) else { return }
                                            dragController.endDrag(
                                                isSessionFolded: { settings.isSessionFolded($0) },
                                                unfoldSession: { sid in
                                                    settings.setSessionFolded(sid, folded: false)
                                                },
                                                commitSessionMove: moveSession,
                                                commitWindowMove: moveWindow,
                                                animation: listAnimation
                                            )
                                        }
                                )
                                .transition(rowTransition)

                            case let .window(sessionID, window):
                                let selected = window.id == shown.id
                                let windowPendingCount = backend.pendingPermissions.filter {
                                    window.blocks[$0.blockID] != nil
                                }.count
                                let isDragged = dragController.activeItem == .window(window.id)

                                WindowRow(
                                    window: window,
                                    pendingPermissionCount: windowPendingCount,
                                    showBusy: settings.showBusyIndicators,
                                    animationStyle: settings.animationStyle,
                                    preferredFontFamily: settings.fontFamily,
                                    theme: theme,
                                    selected: selected && !isDragged,
                                    selectionNamespace: selectionNamespace,
                                    editing: editing,
                                    onSelect: { select(window.id) },
                                    onCommitRename: { newLabel in
                                        renameWindow(window.id, newLabel)
                                    },
                                    onFinishEditing: onFinishEditing,
                                    onClose: { closeWindow(window.id, sessionID) }
                                )
                                .opacity(isDragged ? 0.001 : 1.0)
                                .overlay {
                                    if isDragged {
                                        SidebarLandingSlot(
                                            height: 30,
                                            cornerRadius: 8,
                                            theme: theme
                                        )
                                    }
                                }
                                .onGeometryChange(for: CGRect.self) { proxy in
                                    proxy.frame(in: .named("sidebarList"))
                                } action: { frame in
                                    dragController.updateRowFrame(row.id, frame: frame)
                                }
                                .simultaneousGesture(
                                    DragGesture(minimumDistance: 6, coordinateSpace: .named("sidebarList"))
                                        .onChanged { value in
                                            guard editing.target == nil else { return }
                                            dragController.beginOrUpdateDrag(
                                                payload: .window(window.id),
                                                value: value,
                                                sessions: backend.sessions,
                                                shownWindowID: shown.id,
                                                isSessionFolded: { settings.isSessionFolded($0) },
                                                unfoldSession: { sid in
                                                    withAnimation(foldAnimation) {
                                                        settings.setSessionFolded(sid, folded: false)
                                                    }
                                                },
                                                animation: listAnimation
                                            )
                                        }
                                        .onEnded { _ in
                                            guard dragController.activeItem == .window(window.id) else { return }
                                            dragController.endDrag(
                                                isSessionFolded: { settings.isSessionFolded($0) },
                                                unfoldSession: { sid in
                                                    settings.setSessionFolded(sid, folded: false)
                                                },
                                                commitSessionMove: moveSession,
                                                commitWindowMove: moveWindow,
                                                animation: listAnimation
                                            )
                                        }
                                )
                                .transition(rowTransition)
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
                                        duplicateWindow(sessionID, window)
                                    }
                                    Divider()
                                    Button("Close Window", role: .destructive) {
                                        closeWindow(window.id, sessionID)
                                    }
                                }
                            }
                        }
                    }
                    .animation(listAnimation, value: structureKey)
                    .animation(selectionAnimation, value: shown.id)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 8)
                }

                if let preview = dragController.liftedPreview {
                    LiftedSidebarCard(
                        model: preview,
                        isSettling: dragController.isSettling,
                        theme: theme
                    )
                    .position(
                        x: dragController.liftedCenterX,
                        y: dragController.liftedCenterY
                    )
                    .zIndex(1000)
                }
            }
            .coordinateSpace(name: "sidebarList")
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                dragController.containerHeight = height
            }

            SystemStatsFooterView(
                monitor: statsMonitor,
                settings: settings,
                theme: theme
            )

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
    let pendingPermissionCount: Int
    let showBusy: Bool
    let animationStyle: AimAnimationStyle
    let theme: AppTheme
    let isDropHighlighted: Bool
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

    private var rolledUpAttention: AgentAttentionState {
        AgentAttentionState.rollup(
            session.windows.flatMap { $0.blocks.values.map(\.attentionState) }
        )
    }

    private var hasBusyWindow: Bool {
        session.windows.contains { window in
            window.blocks.values.contains {
                $0.attentionState == .unknown && !$0.isAtShellPrompt && $0.activity == .busy
            }
        }
    }

    private var hoverAnimation: Animation? {
        animationStyle.isEnabled
            ? .easeOut(duration: 0.12 * animationStyle.durationMultiplier)
            : nil
    }

    var body: some View {
        let showAddButton = hovered && !isEditing
        HStack(spacing: 5) {
            Button(action: onToggleFold) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(theme.foregroundColor.opacity(hovered ? 0.65 : 0.38))
                    .animation(hoverAnimation, value: hovered)
                    .rotationEffect(.degrees(folded ? 0 : 90))
                    .animation(
                        animationStyle.isEnabled
                            ? .easeOut(duration: 0.14 * animationStyle.durationMultiplier)
                            : nil,
                        value: folded
                    )
                    .frame(width: 14, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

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
                .frame(height: 16)
                .padding(.horizontal, 4)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(theme.foregroundColor.opacity(0.12))
                )
            } else {
                Text(session.label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.foregroundColor.opacity(hovered ? 0.68 : 0.45))
                    .animation(hoverAnimation, value: hovered)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if folded && pendingPermissionCount > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 10, weight: .semibold))
                    if pendingPermissionCount > 1 {
                        Text("\(pendingPermissionCount)")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    }
                }
                .foregroundStyle(Color(red: 0.96, green: 0.66, blue: 0.19))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    Capsule()
                        .fill(Color(red: 0.96, green: 0.66, blue: 0.19).opacity(0.18))
                )
                .help("Pending permission approval")
            } else if folded && showBusy {
                if rolledUpAttention == .blocked {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.orange)
                } else if rolledUpAttention == .working || hasBusyWindow {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(theme.cursorColor)
                        .symbolEffect(.variableColor.iterative)
                } else if rolledUpAttention == .done {
                    Circle()
                        .fill(Color(red: 0.14, green: 0.63, blue: 0.28))
                        .frame(width: 6, height: 6)
                }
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

            // Keep the add button permanently in layout so hovering never shifts
            // row height or width; only opacity/hit-testing transitions.
            Button(action: onNewWindow) {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.foregroundColor.opacity(0.62))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(showAddButton ? 1 : 0)
            .allowsHitTesting(showAddButton)
            .animation(hoverAnimation, value: showAddButton)
            .help("New Window in \(session.label)")
        }
        .frame(height: 18)
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 2)
        .background {
            if isDropHighlighted {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(theme.focusRingSwiftUIColor.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(theme.focusRingSwiftUIColor.opacity(0.75), lineWidth: 1.2)
                    )
                    .padding(.top, 5)
            }
        }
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
    let pendingPermissionCount: Int
    let showBusy: Bool
    let animationStyle: AimAnimationStyle
    let preferredFontFamily: String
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

    private var hoverAnimation: Animation? {
        animationStyle.isEnabled
            ? .easeOut(duration: 0.12 * animationStyle.durationMultiplier)
            : nil
    }

    var body: some View {
        let showCloseButton = hovered && !isEditing
        HStack(spacing: 8) {
            ProgramIconView(program: program, size: 18, darkMode: theme.isDark)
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
            Spacer(minLength: 4)
            // Trailing slot hosting either the pending-permission badge,
            // attention/busy glyph, or the hover close button so hovering never
            // shifts row height or width.
            ZStack(alignment: .trailing) {
                if pendingPermissionCount > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        if pendingPermissionCount > 1 {
                            Text("\(pendingPermissionCount)")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        }
                    }
                    .foregroundStyle(Color(red: 0.96, green: 0.66, blue: 0.19))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule()
                            .fill(Color(red: 0.96, green: 0.66, blue: 0.19).opacity(0.18))
                    )
                    .opacity(showCloseButton ? 0 : 1)
                    .allowsHitTesting(!showCloseButton)
                    .animation(hoverAnimation, value: showCloseButton)
                    .help("Pending permission approval")
                } else if showBusy {
                    Group {
                        if attentionState == .blocked {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Color.orange)
                                .help("Waiting for input or approval")
                        } else if attentionState == .working || isBusy {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(theme.cursorColor)
                                .symbolEffect(.variableColor.iterative)
                        } else if attentionState == .done && !selected {
                            Circle()
                                .fill(Color(red: 0.14, green: 0.63, blue: 0.28))
                                .frame(width: 6, height: 6)
                                .help("Completed")
                        }
                    }
                    .opacity(showCloseButton ? 0 : 1)
                    .allowsHitTesting(!showCloseButton)
                    .animation(hoverAnimation, value: showCloseButton)
                }

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(theme.foregroundColor.opacity(0.55))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(showCloseButton ? 1 : 0)
                .allowsHitTesting(showCloseButton)
                .animation(hoverAnimation, value: showCloseButton)
                .help("Close Window")
            }
            .frame(minWidth: 18, minHeight: 18, maxHeight: 18, alignment: .trailing)
        }
        .frame(height: 20)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.sidebarSelectionColor)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(theme.sidebarSelectionBorderColor, lineWidth: 0.75)
                    )
                    .matchedGeometryEffect(id: "activeWindowPill", in: selectionNamespace)
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.foregroundColor.opacity(hovered ? 0.055 : 0))
                    .animation(hoverAnimation, value: hovered)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        // Use a single tap gesture instead of pairing count:1 + count:2 so
        // SwiftUI never waits for macOS's doubleClickInterval (~0.4–0.5 s)
        // before selecting the clicked window.
        .onTapGesture {
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                editing.beginRenaming(window: window)
            } else if !isEditing {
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

    /// Semantic 5-state attention rollup across all panes in this window.
    private var attentionState: AgentAttentionState {
        AgentAttentionState.rollup(window.blocks.values.map(\.attentionState))
    }

    /// One non-idle-shell pane working marks the whole row, as in Rex: the row
    /// stands for the window, and an idle shell prompt never triggers loading.
    private var isBusy: Bool {
        window.blocks.values.contains {
            $0.attentionState == .unknown && !$0.isAtShellPrompt && $0.activity == .busy
        }
    }

    /// What the window's focused pane runs, or its first pane when nothing
    /// holds the focus.
    private var program: ProgramKind {
        let block = window.focusedBlock ?? window.layout.leaves.first
        return block.flatMap { window.blocks[$0] }?.program ?? .shell
    }
}
