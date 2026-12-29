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

/// Active sidebar presentation mode (`Sessions` tree vs. `Activity Inbox`).
public enum SidebarDisplayMode: String, Equatable, Sendable {
    case sessions
    case activity
}

/// Shared observable UI state for the sidebar so `MainWindowController` can
/// drive `⌘.` (Activity Inbox toggle), `⌥⌘F` (inline sidebar filter), live
/// working timers, and per-window mute/unread badges.
@Observable
@MainActor
public final class SidebarUIState {
    public var mode: SidebarDisplayMode = .sessions
    public var isFilterVisible: Bool = false
    public var filterText: String = ""
    public var filterFocusToken: Int = 0
    public var workingSince: [BlockID: Date] = [:]
    public var mutedWindowIDs: Set<WindowID> = []
    public var unreadWindowIDs: Set<WindowID> = []
    /// Non-nil while a new sandboxed window is open in loading/agent-picker
    /// mode inside the given session.
    public var pendingSandboxWindowSessionID: SessionID?
    public var pendingSandboxWindowDirectory: String?

    public init() {}

    public func toggleMode() {
        mode = (mode == .sessions) ? .activity : .sessions
    }

    public func openFilter() {
        isFilterVisible = true
        filterFocusToken += 1
    }

    public func closeFilter() {
        filterText = ""
        isFilterVisible = false
    }
}

/// One window entry categorized into the Herdr/Rex-inspired Activity Inbox.
public struct ActivityInboxEntry: Identifiable, Equatable, Sendable {
    public var id: WindowID { windowID }
    public let sessionID: SessionID
    public let sessionLabel: String
    public let windowID: WindowID
    public let windowLabel: String
    public let program: ProgramKind
    public let pendingPermissionCount: Int
    public let isBlocked: Bool
    public let isWorking: Bool
    public let isUnreadDone: Bool
    public let workingSince: Date?
    public let isMuted: Bool
    public let directory: String
    public let host: String?

    public init(
        sessionID: SessionID,
        sessionLabel: String,
        windowID: WindowID,
        windowLabel: String,
        program: ProgramKind,
        pendingPermissionCount: Int,
        isBlocked: Bool,
        isWorking: Bool,
        isUnreadDone: Bool,
        workingSince: Date?,
        isMuted: Bool,
        directory: String,
        host: String? = nil
    ) {
        self.sessionID = sessionID
        self.sessionLabel = sessionLabel
        self.windowID = windowID
        self.windowLabel = windowLabel
        self.program = program
        self.pendingPermissionCount = pendingPermissionCount
        self.isBlocked = isBlocked
        self.isWorking = isWorking
        self.isUnreadDone = isUnreadDone
        self.workingSince = workingSince
        self.isMuted = isMuted
        self.directory = directory
        self.host = host
    }
}

/// Categorized buckets rendered by the sidebar Activity Inbox.
public struct ActivityInboxSections: Equatable, Sendable {
    public let needsYou: [ActivityInboxEntry]
    public let working: [ActivityInboxEntry]
    public let done: [ActivityInboxEntry]
    public let idle: [ActivityInboxEntry]

    public var totalCount: Int {
        needsYou.count + working.count + done.count + idle.count
    }
}

/// Pure categorization of all windows across sessions into the 4 Activity Inbox
/// sections (`Needs You`, `Working`, `Done (Unread)`, `Idle`), with optional
/// fuzzy filter matching on window label, session label, or working directory.
public func buildActivityInboxSections(
    sessions: [Session],
    pendingPermissions: [PermissionRequest],
    unreadWindowIDs: Set<WindowID>,
    mutedWindowIDs: Set<WindowID>,
    workingSince: [BlockID: Date],
    filter: String = ""
) -> ActivityInboxSections {
    let trimmedFilter = filter.trimmingCharacters(in: .whitespacesAndNewlines)
    var needsYou: [ActivityInboxEntry] = []
    var working: [ActivityInboxEntry] = []
    var done: [ActivityInboxEntry] = []
    var idle: [ActivityInboxEntry] = []

    for session in sessions {
        for window in session.windows {
            let activeBlock = window.focusedBlock.flatMap { window.blocks[$0] }
                ?? window.layout.leaves.first.flatMap { window.blocks[$0] }
            let program = activeBlock?.program ?? .shell
            let dir = abbreviateHomePath(activeBlock?.workingDirectory ?? "")

            if !trimmedFilter.isEmpty {
                let hostToken = session.host.map { "@\($0) \($0)" } ?? "local this mac"
                let haystack = "\(window.label) \(session.label) \(dir) \(hostToken)"
                if fuzzyScore(query: trimmedFilter, candidate: haystack) == nil {
                    continue
                }
            }

            let pendingCount = pendingPermissions.filter {
                $0.status == .pending && window.blocks[$0.blockID] != nil
            }.count
            let attention = AgentAttentionState.rollup(window.blocks.values.map(\.attentionState))
            let isBusy = window.blocks.values.contains {
                $0.attentionState == .unknown && !$0.isAtShellPrompt && $0.activity == .busy
            }
            let isBlocked = pendingCount > 0 || attention == .blocked
            let isWorking = !isBlocked && (attention == .working || isBusy)
            let isUnread = !isBlocked && !isWorking
                && (unreadWindowIDs.contains(window.id) || attention == .done)
            let earliestStart = window.blocks.keys.compactMap { workingSince[$0] }.min()

            let entry = ActivityInboxEntry(
                sessionID: session.id,
                sessionLabel: session.label,
                windowID: window.id,
                windowLabel: window.label,
                program: program,
                pendingPermissionCount: pendingCount,
                isBlocked: isBlocked,
                isWorking: isWorking,
                isUnreadDone: isUnread,
                workingSince: earliestStart,
                isMuted: mutedWindowIDs.contains(window.id),
                directory: dir,
                host: session.host
            )

            if isBlocked {
                needsYou.append(entry)
            } else if isWorking {
                working.append(entry)
            } else if isUnread {
                done.append(entry)
            } else {
                idle.append(entry)
            }
        }
    }

    return ActivityInboxSections(
        needsYou: needsYou,
        working: working,
        done: done,
        idle: idle
    )
}

/// Compact elapsed duration label for active agent tasks (`"12s"`, `"1m 42s"`, `"1h 04m"`).
public func formatElapsedDuration(_ interval: TimeInterval) -> String {
    let total = max(0, Int(interval))
    if total < 60 {
        return "\(total)s"
    }
    let minutes = total / 60
    let seconds = total % 60
    if minutes < 60 {
        return String(format: "%dm %02ds", minutes, seconds)
    }
    let hours = minutes / 60
    let remMinutes = minutes % 60
    return String(format: "%dh %02dm", hours, remMinutes)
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
    let uiState: SidebarUIState
    let settings: AppSettings
    let statsMonitor: SystemStatsMonitor
    let select: (WindowID) -> Void
    let toggleRail: () -> Void
    let toggleSwitcher: () -> Void
    let newWindow: () -> Void
    let newWindowInSession: (SessionID) -> Void
    let newSession: () -> Void
    let newWindowWithLauncher: (SessionID?, AimConfig.PaneLauncher) -> Void
    let newSessionWithLauncher: (AimConfig.PaneLauncher) -> Void
    let renameSession: (SessionID, String) -> Void
    let renameWindow: (WindowID, String) -> Void
    let moveSession: (SessionID, Int) -> Void
    let moveWindow: (WindowID, SessionID, Int?) -> Void
    let splitWindow: (WindowID, SplitAxis) -> Void
    let duplicateWindow: (SessionID, Nd7CoreModel.Window) -> Void
    let toggleMuteWindow: (WindowID) -> Void
    let markWindowUnread: (WindowID) -> Void
    let closeWindow: (WindowID, SessionID) -> Void
    let destroySession: (Session) -> Void
    let onFinishEditing: () -> Void
    let openSettings: () -> Void
    let openSandboxSettings: () -> Void
    let openRemoteHostsSettings: () -> Void
    let connectRemoteHost: (String) -> Void
    let disconnectRemoteHost: (String) -> Void
    let probeRemoteHost: (String) -> Void
    let upgradeRemoteHost: (String) -> Void
    let editRemoteHost: (RemoteHostInfo) -> Void
    let removeRemoteHost: (String) -> Void
    let newSessionOnHost: (String) -> Void
    let presentConnectHostSheet: () -> Void

    @Namespace private var selectionNamespace
    @State private var dragController = SidebarLiveDragController()
    @GestureState private var isDragGestureActive = false
    @State private var idleSectionExpanded = false
    @State private var availableHostsExpanded = false
    @State private var localHostHovered = false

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

    private var activeFilter: String {
        uiState.isFilterVisible
            ? uiState.filterText.trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
    }

    private var authoritativeLocalSessions: [Session] {
        backend.sessions.filter { !$0.isRemote }
    }

    private var localSessions: [Session] {
        dragController.draftSessions ?? authoritativeLocalSessions
    }

    private var remoteSessionsByHost: [String: [Session]] {
        Dictionary(grouping: backend.sessions.filter(\.isRemote)) { $0.host ?? "" }
    }

    private var displayedSessions: [Session] {
        localSessions + backend.sessions.filter(\.isRemote)
    }

    /// Remote hosts shown as top-level collapsible groups below `This Mac`.
    private var prominentRemoteHosts: [RemoteHostInfo] {
        var result: [RemoteHostInfo] = []
        var seen = Set<String>()
        for host in backend.remoteHosts {
            let hasSessions = !(remoteSessionsByHost[host.name]?.isEmpty ?? true)
            if host.isProminentInSidebar || hasSessions {
                result.append(host)
                seen.insert(host.name)
            }
        }
        // Keep any remote sessions visible even before `host.list` catches up.
        for hostName in remoteSessionsByHost.keys.sorted() where !hostName.isEmpty && !seen.contains(hostName) {
            result.append(
                RemoteHostInfo(
                    name: hostName,
                    sshTarget: hostName,
                    state: .connected
                )
            )
            seen.insert(hostName)
        }
        return result
    }

    /// Disconnected `~/.ssh/config` hosts tucked quietly under a collapsed
    /// disclosure at the bottom of the sidebar until needed.
    private var availableRemoteHosts: [RemoteHostInfo] {
        let prominentNames = Set(prominentRemoteHosts.map(\.name))
        return backend.remoteHosts.filter { !prominentNames.contains($0.name) }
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

    static func filterSessions(
        _ sessions: [Session],
        query: String,
        extraHostTokens: String = ""
    ) -> [Session] {
        guard !query.isEmpty else { return sessions }
        return sessions.compactMap { session in
            let hostToken: String
            if let host = session.host {
                hostToken = extraHostTokens.isEmpty ? "@\(host) \(host)" : "@\(host) \(host) \(extraHostTokens)"
            } else {
                hostToken = "this mac local"
            }
            if fuzzyScore(query: query, candidate: "\(session.label) \(hostToken)") != nil {
                return session
            }
            let matchingWindows = session.windows.filter { window in
                let dir = window.focusedBlock
                    .flatMap { window.blocks[$0]?.workingDirectory }
                    .map { abbreviateHomePath($0) } ?? ""
                return fuzzyScore(query: query, candidate: "\(window.label) \(dir) \(hostToken)") != nil
            }
            guard !matchingWindows.isEmpty else { return nil }
            var copy = session
            copy.windows = matchingWindows
            return copy
        }
    }

    static func authoritativeSession(for session: Session, in allSessions: [Session]) -> Session {
        allSessions.first(where: { $0.id == session.id }) ?? session
    }

    static func isLocalHostFolded(
        hasAnyRemoteHosts: Bool,
        activeFilter: String,
        persistedLocalFolded: Bool
    ) -> Bool {
        hasAnyRemoteHosts && activeFilter.isEmpty && persistedLocalFolded
    }

    nonisolated static func remoteHostsDisclosureTitle(availableCount: Int, hiddenCount: Int) -> String? {
        if availableCount > 0 {
            return availableCount == 1 ? "1 Remote Host" : "\(availableCount) Remote Hosts"
        }
        if hiddenCount > 0 {
            return "Remote Hosts"
        }
        return nil
    }

    nonisolated static func hiddenHostsButtonLabel(count: Int) -> String {
        count == 1 ? "1 Hidden Host…" : "\(count) Hidden Hosts…"
    }

    @MainActor
    static func beginRenamingWindowFromInbox(
        windowID: WindowID,
        sessions: [Session],
        settings: AppSettings,
        uiState: SidebarUIState,
        editing: RailEditingState
    ) {
        for session in sessions {
            if let window = session.windows.first(where: { $0.id == windowID }) {
                settings.setHostFolded(session.host ?? "__local__", folded: false)
                settings.setSessionFolded(session.id, folded: false)
                if uiState.isFilterVisible
                    && !uiState.filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    uiState.closeFilter()
                }
                uiState.mode = .sessions
                editing.beginRenaming(window: window)
                return
            }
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
                    help: "Command Palette (⌘P)",
                    theme: theme,
                    action: toggleSwitcher
                )
                Menu {
                    Button {
                        newWindow()
                    } label: {
                        Label("New Shell Window", systemImage: "terminal")
                    }
                    Button {
                        newSession()
                    } label: {
                        Label("New Shell Session", systemImage: "rectangle.stack.badge.plus")
                    }
                    if !settings.launchers.isEmpty {
                        Divider()
                        Section("New Window with Agent") {
                            ForEach(settings.launchers) { launcher in
                                Button {
                                    newWindowWithLauncher(nil, launcher)
                                } label: {
                                    Label {
                                        Text(launcher.sandboxed ? "\(launcher.name) (Sandboxed)" : launcher.name)
                                    } icon: {
                                        Image(nsImage: ProgramIconRenderer.image(
                                            for: launcher.icon,
                                            size: 16,
                                            darkMode: theme.isDark
                                        ))
                                    }
                                }
                            }
                        }
                        Menu("New Session with Agent") {
                            ForEach(settings.launchers) { launcher in
                                Button {
                                    newSessionWithLauncher(launcher)
                                } label: {
                                    Label {
                                        Text(launcher.sandboxed ? "\(launcher.name) (Sandboxed)" : launcher.name)
                                    } icon: {
                                        Image(nsImage: ProgramIconRenderer.image(
                                            for: launcher.icon,
                                            size: 16,
                                            darkMode: theme.isDark
                                        ))
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        presentConnectHostSheet()
                    } label: {
                        Label("Connect Remote Host…", systemImage: "network")
                    }
                    Button("Configure Agents & Sandbox…", action: openSandboxSettings)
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
                .help("New Window, Agent, or Session")
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .padding(.top, 1)
            .padding(.bottom, 4)

            let unfilteredInboxSections = buildActivityInboxSections(
                sessions: backend.sessions,
                pendingPermissions: backend.pendingPermissions,
                unreadWindowIDs: uiState.unreadWindowIDs,
                mutedWindowIDs: uiState.mutedWindowIDs,
                workingSince: uiState.workingSince,
                filter: ""
            )
            let inboxSections = activeFilter.isEmpty
                ? unfilteredInboxSections
                : buildActivityInboxSections(
                    sessions: backend.sessions,
                    pendingPermissions: backend.pendingPermissions,
                    unreadWindowIDs: uiState.unreadWindowIDs,
                    mutedWindowIDs: uiState.mutedWindowIDs,
                    workingSince: uiState.workingSince,
                    filter: activeFilter
                )

            // Compact Sessions | Inbox mode toggle + inline filter button.
            HStack(spacing: 4) {
                HStack(spacing: 2) {
                    SidebarModePill(
                        title: "Sessions",
                        badgeCount: 0,
                        isSelected: uiState.mode == .sessions,
                        theme: theme
                    ) {
                        uiState.mode = .sessions
                    }
                    SidebarModePill(
                        title: "Inbox",
                        badgeCount: unfilteredInboxSections.needsYou.count,
                        isSelected: uiState.mode == .activity,
                        theme: theme
                    ) {
                        uiState.mode = .activity
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(theme.foregroundColor.opacity(theme.isDark ? 0.06 : 0.05))
                )

                RailIconButton(
                    symbol: uiState.isFilterVisible ? "line.3.horizontal.decrease.circle.fill" : "magnifyingglass",
                    help: "Filter Sidebar (⌥⌘F)",
                    theme: theme
                ) {
                    if uiState.isFilterVisible {
                        uiState.closeFilter()
                        onFinishEditing()
                    } else {
                        uiState.openFilter()
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 6)

            if uiState.isFilterVisible {
                SidebarFilterBar(
                    uiState: uiState,
                    theme: theme,
                    onDismiss: {
                        uiState.closeFilter()
                        onFinishEditing()
                    }
                )
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }

            if uiState.mode == .activity {
                ActivityInboxListView(
                    sections: inboxSections,
                    shownWindowID: shown.id,
                    suppressSelection: uiState.pendingSandboxWindowSessionID != nil,
                    theme: theme,
                    idleExpanded: $idleSectionExpanded,
                    onSelect: select,
                    onRename: { windowID in
                        Self.beginRenamingWindowFromInbox(
                            windowID: windowID,
                            sessions: backend.sessions,
                            settings: settings,
                            uiState: uiState,
                            editing: editing
                        )
                    },
                    onToggleMute: toggleMuteWindow,
                    onMarkUnread: markWindowUnread,
                    onSplit: splitWindow,
                    onClose: closeWindow
                )
            } else {
            // Session list directly on the back layer (transparent canvas),
            // wrapped in a named coordinate space for 120 fps Liquid Glass
            // direct-manipulation drag-and-drop with live spring reflow.
            let filteredLocalSessions = Self.filterSessions(localSessions, query: activeFilter)
            let hasAnyRemoteHosts = !prominentRemoteHosts.isEmpty || !availableRemoteHosts.isEmpty
            let localFolded = Self.isLocalHostFolded(
                hasAnyRemoteHosts: hasAnyRemoteHosts,
                activeFilter: activeFilter,
                persistedLocalFolded: settings.isHostFolded("__local__")
            )
            let flatRows = localFolded
                ? []
                : dragController.buildFlatRows(
                    from: filteredLocalSessions,
                    isSessionFolded: { activeFilter.isEmpty && settings.isSessionFolded($0) }
                )
            let visibleProminentHosts: [RemoteHostInfo] = activeFilter.isEmpty
                ? prominentRemoteHosts
                : prominentRemoteHosts.filter { host in
                    let hostMatches = fuzzyScore(query: activeFilter, candidate: "@\(host.name) \(host.name) \(host.sshTarget)") != nil
                    let sessionsMatch = !Self.filterSessions(
                        remoteSessionsByHost[host.name] ?? [],
                        query: activeFilter,
                        extraHostTokens: host.sshTarget
                    ).isEmpty
                    return hostMatches || sessionsMatch
                }
            let visibleAvailableHosts: [RemoteHostInfo] = activeFilter.isEmpty
                ? availableRemoteHosts
                : availableRemoteHosts.filter { host in
                    fuzzyScore(query: activeFilter, candidate: "@\(host.name) \(host.name) \(host.sshTarget)") != nil
                }
            ZStack(alignment: .topLeading) {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Button {
                                guard hasAnyRemoteHosts else { return }
                                if let foldAnimation {
                                    withAnimation(foldAnimation) {
                                        settings.toggleHostFolded("__local__")
                                    }
                                } else {
                                    settings.toggleHostFolded("__local__")
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "laptopcomputer")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(theme.foregroundColor.opacity(0.55))
                                        .frame(width: 18, height: 18)
                                    Text("This Mac")
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(theme.foregroundColor.opacity(0.86))
                                    Spacer(minLength: 0)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(theme.foregroundColor.opacity(0.42))
                                        .rotationEffect(.degrees(localFolded ? 0 : 90))
                                        .frame(width: 14, height: 18)
                                        .opacity(hasAnyRemoteHosts && (localHostHovered || localFolded) ? 1 : 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            let showLocalPlus = localHostHovered || localSessions.isEmpty
                            Button {
                                settings.setHostFolded("__local__", folded: false)
                                newSession()
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(theme.foregroundColor.opacity(0.68))
                                    .frame(width: 18, height: 18)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .opacity(showLocalPlus ? 1 : 0)
                            .allowsHitTesting(showLocalPlus)
                            .help("New local session on This Mac (⇧⌘N)")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(localHostHovered ? theme.foregroundColor.opacity(0.05) : Color.clear)
                        )
                        .contentShape(Rectangle())
                        .onHover { localHostHovered = $0 }

                        if !localFolded && localSessions.isEmpty && activeFilter.isEmpty {
                            Button {
                                newSession()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(theme.foregroundColor.opacity(0.48))
                                    Text("New session")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(theme.foregroundColor.opacity(0.52))
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        ForEach(flatRows) { row in
                            switch row {
                            case let .sessionHeader(session):
                                let folded = activeFilter.isEmpty && settings.isSessionFolded(session.id)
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
                                    launchers: settings.launchers,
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
                                    onNewWindowWithLauncher: { launcher in
                                        if let foldAnimation {
                                            withAnimation(foldAnimation) {
                                                settings.setSessionFolded(session.id, folded: false)
                                            }
                                        } else {
                                            settings.setSessionFolded(session.id, folded: false)
                                        }
                                        newWindowWithLauncher(session.id, launcher)
                                    },
                                    onCommitRename: { newLabel in
                                        renameSession(session.id, newLabel)
                                    },
                                    onFinishEditing: onFinishEditing,
                                    onDestroy: {
                                        destroySession(Self.authoritativeSession(for: session, in: backend.sessions))
                                    }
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
                                        .updating($isDragGestureActive) { _, state, _ in
                                            state = true
                                        }
                                        .onChanged { value in
                                            guard editing.target == nil, activeFilter.isEmpty else { return }
                                            dragController.beginOrUpdateDrag(
                                                payload: .session(session.id),
                                                value: value,
                                                sessions: authoritativeLocalSessions,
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
                                let selected = window.id == shown.id && uiState.pendingSandboxWindowSessionID == nil
                                let windowPendingCount = backend.pendingPermissions.filter {
                                    window.blocks[$0.blockID] != nil
                                }.count
                                let isDragged = dragController.activeItem == .window(window.id)

                                WindowRow(
                                    window: window,
                                    pendingPermissionCount: windowPendingCount,
                                    isMuted: uiState.mutedWindowIDs.contains(window.id),
                                    isUnread: uiState.unreadWindowIDs.contains(window.id),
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
                                        .updating($isDragGestureActive) { _, state, _ in
                                            state = true
                                        }
                                        .onChanged { value in
                                            guard editing.target == nil, activeFilter.isEmpty else { return }
                                            dragController.beginOrUpdateDrag(
                                                payload: .window(window.id),
                                                value: value,
                                                sessions: authoritativeLocalSessions,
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
                                    Button(uiState.mutedWindowIDs.contains(window.id) ? "Unmute Notifications" : "Mute Notifications") {
                                        toggleMuteWindow(window.id)
                                    }
                                    Button("Mark as Unread") {
                                        markWindowUnread(window.id)
                                    }
                                    Divider()
                                    Button("Close Window", role: .destructive) {
                                        closeWindow(window.id, sessionID)
                                    }
                                }
                                if uiState.pendingSandboxWindowSessionID == sessionID,
                                   let sessionObj = filteredLocalSessions.first(where: { $0.id == sessionID }),
                                   sessionObj.windows.last?.id == window.id
                                {
                                    PendingSandboxWindowSidebarRow(
                                        directory: uiState.pendingSandboxWindowDirectory ?? "",
                                        theme: theme
                                    )
                                }
                            }
                        }

                        // Remote host groups (each mirrors "This Mac" with a subtle
                        // 1.5 pt tinted vertical rail along its sessions and windows).
                        ForEach(visibleProminentHosts) { host in
                            let hostFolded = activeFilter.isEmpty && settings.isHostFolded(host.name)
                            let hostSessions = Self.filterSessions(
                                remoteSessionsByHost[host.name] ?? [],
                                query: activeFilter,
                                extraHostTokens: host.sshTarget
                            )

                            RemoteHostHeaderRow(
                                host: host,
                                localDaemonVersion: backend.localDaemonVersion,
                                folded: hostFolded,
                                theme: theme,
                                onToggleFold: {
                                    if let foldAnimation {
                                        withAnimation(foldAnimation) {
                                            settings.toggleHostFolded(host.name)
                                        }
                                    } else {
                                        settings.toggleHostFolded(host.name)
                                    }
                                },
                                onNewSession: {
                                    settings.setHostFolded(host.name, folded: false)
                                    newSessionOnHost(host.name)
                                },
                                onConnect: { connectRemoteHost(host.name) },
                                onDisconnect: { disconnectRemoteHost(host.name) },
                                onProbe: { probeRemoteHost(host.name) },
                                onUpgrade: { upgradeRemoteHost(host.name) },
                                onEdit: { editRemoteHost(host) },
                                onRemove: { removeRemoteHost(host.name) }
                            )
                            .padding(.top, 8)

                            if !hostFolded {
                                VStack(alignment: .leading, spacing: 2) {
                                    if hostSessions.isEmpty {
                                        RemoteHostEmptyRow(
                                            host: host,
                                            theme: theme,
                                            onConnect: { connectRemoteHost(host.name) },
                                            onNewSession: { newSessionOnHost(host.name) }
                                        )
                                    } else {
                                        ForEach(hostSessions) { session in
                                            let folded = activeFilter.isEmpty && settings.isSessionFolded(session.id)
                                            let sessionPendingCount = backend.pendingPermissions.filter {
                                                $0.sessionID == session.id
                                            }.count

                                            SessionHeaderRow(
                                                session: session,
                                                folded: folded,
                                                pendingPermissionCount: sessionPendingCount,
                                                showBusy: settings.showBusyIndicators,
                                                animationStyle: settings.animationStyle,
                                                theme: theme,
                                                launchers: [],
                                                isDropHighlighted: false,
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
                                                    settings.setSessionFolded(session.id, folded: false)
                                                    newWindowInSession(session.id)
                                                },
                                                onNewWindowWithLauncher: { launcher in
                                                    settings.setSessionFolded(session.id, folded: false)
                                                    newWindowWithLauncher(session.id, launcher)
                                                },
                                                onCommitRename: { newLabel in
                                                    renameSession(session.id, newLabel)
                                                },
                                                onFinishEditing: onFinishEditing,
                                                onDestroy: {
                                                    destroySession(Self.authoritativeSession(for: session, in: backend.sessions))
                                                }
                                            )
                                            .transition(rowTransition)

                                            if !folded {
                                                ForEach(session.windows) { window in
                                                    let selected = window.id == shown.id && uiState.pendingSandboxWindowSessionID == nil
                                                    let windowPendingCount = backend.pendingPermissions.filter {
                                                        window.blocks[$0.blockID] != nil
                                                    }.count

                                                    WindowRow(
                                                        window: window,
                                                        pendingPermissionCount: windowPendingCount,
                                                        isMuted: uiState.mutedWindowIDs.contains(window.id),
                                                        isUnread: uiState.unreadWindowIDs.contains(window.id),
                                                        showBusy: settings.showBusyIndicators,
                                                        animationStyle: settings.animationStyle,
                                                        preferredFontFamily: settings.fontFamily,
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
                                                        Divider()
                                                        Button(uiState.mutedWindowIDs.contains(window.id) ? "Unmute Notifications" : "Mute Notifications") {
                                                            toggleMuteWindow(window.id)
                                                        }
                                                        Button("Mark as Unread") {
                                                            markWindowUnread(window.id)
                                                        }
                                                        Divider()
                                                        Button("Close Window", role: .destructive) {
                                                            closeWindow(window.id, session.id)
                                                        }
                                                    }
                                                }
                                                if uiState.pendingSandboxWindowSessionID == session.id {
                                                    PendingSandboxWindowSidebarRow(
                                                        directory: uiState.pendingSandboxWindowDirectory ?? "",
                                                        theme: theme
                                                    )
                                                }
                                            }
                                        }
                                    }
                                }
                                .padding(.leading, 8)
                                .overlay(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                                        .fill(
                                            Color(nsColor: PaneHeaderView.remoteAccentColor)
                                                .opacity(host.state == .connected ? 0.44 : 0.22)
                                        )
                                        .frame(width: 1.5)
                                        .padding(.leading, 3)
                                        .padding(.vertical, 3)
                                }
                            }
                        }

                        // Quiet collapsed disclosure for discovered disconnected SSH hosts
                        // (kept reachable when all discovered hosts were hidden so users can restore them).
                        let hiddenHostCount = activeFilter.isEmpty ? backend.hiddenSSHHosts.count : 0
                        if let disclosureTitle = Self.remoteHostsDisclosureTitle(
                            availableCount: visibleAvailableHosts.count,
                            hiddenCount: hiddenHostCount
                        ) {
                            let showAvailable = availableHostsExpanded || !activeFilter.isEmpty
                            Button {
                                if let foldAnimation {
                                    withAnimation(foldAnimation) {
                                        availableHostsExpanded.toggle()
                                    }
                                } else {
                                    availableHostsExpanded.toggle()
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .rotationEffect(.degrees(showAvailable ? 90 : 0))
                                    Text(disclosureTitle)
                                        .font(.system(size: 11, weight: .medium))
                                    Spacer(minLength: 0)
                                }
                                .foregroundStyle(theme.foregroundColor.opacity(0.42))
                                .padding(.horizontal, 10)
                                .padding(.top, 10)
                                .padding(.bottom, 3)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if showAvailable {
                                ForEach(visibleAvailableHosts) { host in
                                    AvailableRemoteHostRow(
                                        host: host,
                                        theme: theme,
                                        onConnect: { connectRemoteHost(host.name) },
                                        onEdit: { editRemoteHost(host) },
                                        onRemove: { removeRemoteHost(host.name) }
                                    )
                                }

                                Button(action: presentConnectHostSheet) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "plus.circle")
                                            .font(.system(size: 11))
                                        Text("Add Remote Host…")
                                            .font(.system(size: 11.5))
                                        Spacer(minLength: 0)
                                    }
                                    .foregroundStyle(theme.foregroundColor.opacity(0.46))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if hiddenHostCount > 0 {
                                    Button(action: openRemoteHostsSettings) {
                                        HStack(spacing: 6) {
                                            Image(systemName: "eye.slash")
                                                .font(.system(size: 10.5))
                                            Text(Self.hiddenHostsButtonLabel(count: hiddenHostCount))
                                                .font(.system(size: 11.5))
                                            Spacer(minLength: 0)
                                        }
                                        .foregroundStyle(theme.foregroundColor.opacity(0.42))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 4.5)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .help("Manage hidden ~/.ssh/config hosts in Settings")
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
            .onDisappear {
                dragController.resetImmediately()
            }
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
        .onChange(of: isDragGestureActive) { _, active in
            if !active && dragController.isDragging && !dragController.isSettling {
                dragController.resetImmediately()
            }
        }
        .onChange(of: uiState.mode) { _, _ in
            if dragController.isDragging {
                dragController.resetImmediately()
            }
        }
        .onChange(of: activeFilter) { _, newFilter in
            if !newFilter.isEmpty && dragController.isDragging {
                dragController.resetImmediately()
            }
        }
    }
}

private struct SessionHeaderRow: View {
    let session: Session
    let folded: Bool
    let pendingPermissionCount: Int
    let showBusy: Bool
    let animationStyle: AimAnimationStyle
    let theme: AppTheme
    let launchers: [AimConfig.PaneLauncher]
    let isDropHighlighted: Bool
    @Bindable var editing: RailEditingState
    let onToggleFold: () -> Void
    let onNewWindow: () -> Void
    let onNewWindowWithLauncher: (AimConfig.PaneLauncher) -> Void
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
            // row height or width; click for shell, hold for agent launchers.
            Menu {
                Button {
                    onNewWindow()
                } label: {
                    Label("New Shell Window", systemImage: "terminal")
                }
                if !launchers.isEmpty {
                    Divider()
                    ForEach(launchers) { launcher in
                        Button {
                            onNewWindowWithLauncher(launcher)
                        } label: {
                            Label {
                                Text(launcher.sandboxed ? "\(launcher.name) (Sandboxed)" : launcher.name)
                            } icon: {
                                Image(nsImage: ProgramIconRenderer.image(
                                    for: launcher.icon,
                                    size: 16,
                                    darkMode: theme.isDark
                                ))
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.foregroundColor.opacity(0.62))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            } primaryAction: {
                onNewWindow()
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .opacity(showAddButton ? 1 : 0)
            .allowsHitTesting(showAddButton)
            .animation(hoverAnimation, value: showAddButton)
            .help("New Window in \(session.label) (hold for agents)")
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
            Button("New Shell Window in Session", action: onNewWindow)
            if !launchers.isEmpty {
                Menu("New Window with Agent") {
                    ForEach(launchers) { launcher in
                        Button(launcher.sandboxed ? "\(launcher.name) (Sandboxed)" : launcher.name) {
                            onNewWindowWithLauncher(launcher)
                        }
                    }
                }
            }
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
    let isMuted: Bool
    let isUnread: Bool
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
            if isMuted {
                Image(systemName: "bell.slash.fill")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(theme.foregroundColor.opacity(0.38))
                    .help("Notifications muted for this window")
            }
            // Trailing slot hosting either the pending-permission badge,
            // attention/busy glyph, or the hover close button so hovering never
            // shifts row height or width.
            ZStack(alignment: .trailing) {
                if window.blocks.values.contains(where: \.isPending) {
                    ProgressView()
                        .controlSize(.mini)
                        .opacity(showCloseButton ? 0 : 0.85)
                        .allowsHitTesting(false)
                } else if pendingPermissionCount > 0 {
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
                        } else if (attentionState == .done || isUnread) && !selected {
                            Circle()
                                .fill(Color(red: 0.14, green: 0.63, blue: 0.28))
                                .frame(width: 6, height: 6)
                                .help(isUnread ? "Unread" : "Completed")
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

private struct SidebarModePill: View {
    let title: String
    let badgeCount: Int
    let isSelected: Bool
    let theme: AppTheme
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black.opacity(0.85))
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 0.5)
                        .background(
                            Capsule()
                                .fill(Color(red: 0.96, green: 0.66, blue: 0.19))
                        )
                }
            }
            .foregroundStyle(theme.foregroundColor.opacity(isSelected ? 0.94 : 0.56))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .fill(isSelected ? theme.sidebarSelectionColor : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct SidebarFilterBar: View {
    @Bindable var uiState: SidebarUIState
    let theme: AppTheme
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.foregroundColor.opacity(0.45))

            FocusableTextField(
                text: $uiState.filterText,
                placeholder: "Filter sessions & windows…",
                font: .systemFont(ofSize: 11.5, weight: .regular),
                textColor: theme.foregroundNSColor.withAlphaComponent(0.92),
                focusToken: uiState.filterFocusToken,
                selectAllOnFocus: true,
                interceptArrows: false,
                commitOnBlur: false,
                onSubmit: {},
                onEscape: onDismiss,
                onBlur: {}
            )
            .frame(height: 17)

            if !uiState.filterText.isEmpty {
                Button {
                    uiState.filterText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.foregroundColor.opacity(0.45))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(theme.foregroundColor.opacity(theme.isDark ? 0.08 : 0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(theme.foregroundColor.opacity(0.10), lineWidth: 0.75)
                )
        )
    }
}

private struct ActivityInboxListView: View {
    let sections: ActivityInboxSections
    let shownWindowID: WindowID
    let suppressSelection: Bool
    let theme: AppTheme
    @Binding var idleExpanded: Bool
    let onSelect: (WindowID) -> Void
    let onRename: (WindowID) -> Void
    let onToggleMute: (WindowID) -> Void
    let onMarkUnread: (WindowID) -> Void
    let onSplit: (WindowID, SplitAxis) -> Void
    let onClose: (WindowID, SessionID) -> Void

    private var hasActiveEntries: Bool {
        !sections.needsYou.isEmpty || !sections.working.isEmpty || !sections.done.isEmpty
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 6) {
                if !sections.needsYou.isEmpty {
                    ActivityInboxSectionHeader(
                        title: "Needs You",
                        count: sections.needsYou.count,
                        accent: Color(red: 0.96, green: 0.66, blue: 0.19),
                        theme: theme
                    )
                    ForEach(sections.needsYou) { entry in
                        inboxRow(entry, now: nil)
                    }
                }

                if !sections.working.isEmpty {
                    ActivityInboxSectionHeader(
                        title: "Working",
                        count: sections.working.count,
                        accent: theme.cursorColor,
                        theme: theme
                    )
                    TimelineView(.periodic(from: .now, by: 1.0)) { context in
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(sections.working) { entry in
                                inboxRow(entry, now: context.date)
                            }
                        }
                    }
                }

                if !sections.done.isEmpty {
                    ActivityInboxSectionHeader(
                        title: "Done",
                        count: sections.done.count,
                        accent: Color(red: 0.14, green: 0.63, blue: 0.28),
                        theme: theme
                    )
                    ForEach(sections.done) { entry in
                        inboxRow(entry, now: nil)
                    }
                }

                if !sections.idle.isEmpty {
                    let showIdle = idleExpanded || !hasActiveEntries
                    Button {
                        idleExpanded.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .bold))
                                .rotationEffect(.degrees(showIdle ? 90 : 0))
                            Text("IDLE")
                                .font(.system(size: 10, weight: .semibold))
                                .tracking(0.5)
                            Text("\(sections.idle.count)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule()
                                        .fill(theme.foregroundColor.opacity(0.08))
                                )
                            Spacer()
                        }
                        .foregroundStyle(theme.foregroundColor.opacity(0.45))
                        .padding(.horizontal, 8)
                        .padding(.top, 6)
                        .padding(.bottom, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showIdle {
                        ForEach(sections.idle) { entry in
                            inboxRow(entry, now: nil)
                        }
                    }
                }

                if sections.totalCount == 0 {
                    VStack(spacing: 6) {
                        Image(systemName: "tray")
                            .font(.system(size: 20, weight: .light))
                            .foregroundStyle(theme.foregroundColor.opacity(0.32))
                        Text("No matching windows")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.foregroundColor.opacity(0.45))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 8)
        }
    }

    @ViewBuilder
    private func inboxRow(_ entry: ActivityInboxEntry, now: Date?) -> some View {
        ActivityInboxRow(
            entry: entry,
            selected: !suppressSelection && entry.windowID == shownWindowID,
            elapsedText: now.flatMap { current in
                entry.workingSince.map { formatElapsedDuration(current.timeIntervalSince($0)) }
            },
            theme: theme,
            onSelect: { onSelect(entry.windowID) }
        )
        .contextMenu {
            Button("Rename Window…") { onRename(entry.windowID) }
            Divider()
            Button("Split Right") { onSplit(entry.windowID, .horizontal) }
            Button("Split Down") { onSplit(entry.windowID, .vertical) }
            Divider()
            Button(entry.isMuted ? "Unmute Notifications" : "Mute Notifications") {
                onToggleMute(entry.windowID)
            }
            Button("Mark as Unread") { onMarkUnread(entry.windowID) }
            Divider()
            Button("Close Window", role: .destructive) {
                onClose(entry.windowID, entry.sessionID)
            }
        }
    }
}

private struct ActivityInboxSectionHeader: View {
    let title: String
    let count: Int
    let accent: Color
    let theme: AppTheme

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(accent)
                .frame(width: 6, height: 6)
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(theme.foregroundColor.opacity(0.55))
            Text("\(count)")
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(accent)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    Capsule()
                        .fill(accent.opacity(0.16))
                )
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .padding(.bottom, 1)
    }
}

private struct ActivityInboxRow: View {
    let entry: ActivityInboxEntry
    let selected: Bool
    let elapsedText: String?
    let theme: AppTheme
    let onSelect: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                ProgramIconView(program: entry.program, size: 18, darkMode: theme.isDark)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(entry.windowLabel)
                            .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(theme.foregroundColor.opacity(selected ? 0.96 : 0.84))
                            .lineLimit(1)
                        if entry.isMuted {
                            Image(systemName: "bell.slash.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(theme.foregroundColor.opacity(0.38))
                        }
                    }

                    HStack(spacing: 5) {
                        if let host = entry.host {
                            Text("@\(host)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(Color(nsColor: PaneHeaderView.remoteAccentColor))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule()
                                        .fill(Color(nsColor: PaneHeaderView.remoteAccentColor).opacity(0.14))
                                )
                                .layoutPriority(1)
                        }
                        Text(subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(theme.foregroundColor.opacity(0.45))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 4)

                if entry.pendingPermissionCount > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.system(size: 10, weight: .semibold))
                        if entry.pendingPermissionCount > 1 {
                            Text("\(entry.pendingPermissionCount)")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        }
                    }
                    .foregroundStyle(Color(red: 0.96, green: 0.66, blue: 0.19))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(Color(red: 0.96, green: 0.66, blue: 0.19).opacity(0.18))
                    )
                } else if entry.isBlocked {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.orange)
                } else if entry.isWorking {
                    HStack(spacing: 4) {
                        if let elapsedText {
                            Text(elapsedText)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(theme.cursorColor.opacity(0.9))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(theme.cursorColor)
                            .symbolEffect(.variableColor.iterative)
                    }
                } else if entry.isUnreadDone {
                    Circle()
                        .fill(Color(red: 0.14, green: 0.63, blue: 0.28))
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        selected
                            ? theme.sidebarSelectionColor
                            : (hovered ? theme.foregroundColor.opacity(0.055) : Color.clear)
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

    private var subtitle: String {
        if entry.directory.isEmpty {
            return entry.sessionLabel
        }
        return "\(entry.sessionLabel) · \(entry.directory)"
    }
}

// MARK: - Remote Host Sidebar Views

enum RemoteHostPrimaryAction: Equatable {
    case connect
    case newSession
    case none

    static func forState(_ state: RemoteHostConnectionState) -> Self {
        switch state {
        case .disconnected, .authFailed, .unknown:
            return .connect
        case .connected:
            return .newSession
        case .connecting, .reconnecting:
            return .none
        }
    }
}

private struct RemoteHostHeaderRow: View {
    let host: RemoteHostInfo
    let localDaemonVersion: String?
    let folded: Bool
    let theme: AppTheme
    let onToggleFold: () -> Void
    let onNewSession: () -> Void
    let onConnect: () -> Void
    let onDisconnect: () -> Void
    let onProbe: () -> Void
    let onUpgrade: () -> Void
    let onEdit: () -> Void
    let onRemove: () -> Void

    @State private var hovered = false

    private var isOutdated: Bool {
        host.isOutdated(comparedTo: localDaemonVersion)
    }

    private var statusDotColor: Color {
        switch host.state {
        case .connected:
            switch host.transport {
            case .quic:
                return Color(red: 0.20, green: 0.78, blue: 0.35)
            case .sshMux:
                return Color(nsColor: PaneHeaderView.remoteAccentColor)
            case .none, .unknown:
                return Color(red: 0.20, green: 0.78, blue: 0.35)
            }
        case .connecting, .reconnecting:
            return Color.orange
        case .authFailed:
            return Color.red
        case .disconnected, .unknown:
            return theme.foregroundColor.opacity(0.32)
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            Button(action: onToggleFold) {
                HStack(spacing: 8) {
                    ZStack(alignment: .bottomTrailing) {
                        Image(systemName: host.hostSymbolName)
                            .font(.system(size: 12.5))
                            .foregroundStyle(
                                host.state == .connected
                                    ? Color(nsColor: PaneHeaderView.remoteAccentColor).opacity(0.88)
                                    : theme.foregroundColor.opacity(0.50)
                            )
                            .frame(width: 18, height: 18)

                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 6, height: 6)
                            .overlay(
                                Circle()
                                    .stroke(theme.sidebarBackgroundColor, lineWidth: 1)
                            )
                            .offset(x: 1, y: 1)
                    }

                    Text(host.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(
                            theme.foregroundColor.opacity(host.state == .disconnected ? 0.56 : 0.88)
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if folded {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(theme.foregroundColor.opacity(0.38))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            ZStack(alignment: .trailing) {
                statusPill
                    .opacity(hovered ? 0 : 1)
                    .allowsHitTesting(!hovered)

                HStack(spacing: 2) {
                    switch RemoteHostPrimaryAction.forState(host.state) {
                    case .connect:
                        Button(action: onConnect) {
                            Image(systemName: "bolt.horizontal")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(theme.foregroundColor.opacity(0.70))
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(host.state == .authFailed ? "Retry Connect \(host.name)" : "Connect \(host.name)")
                    case .newSession:
                        Button(action: onNewSession) {
                            Image(systemName: "plus")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(theme.foregroundColor.opacity(0.70))
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("New Session on \(host.name)")
                    case .none:
                        EmptyView()
                    }

                    Menu {
                        hostMenuItems
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(theme.foregroundColor.opacity(0.65))
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
                .opacity(hovered ? 1 : 0)
                .allowsHitTesting(hovered)
            }
            .frame(minHeight: 18, maxHeight: 18, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hovered ? theme.foregroundColor.opacity(0.05) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu {
            hostMenuItems
        }
    }

    private var statusPill: some View {
        Group {
            switch host.state {
            case .connected:
                let accent = host.transport == .sshMux
                    ? Color.indigo
                    : Color(nsColor: PaneHeaderView.remoteAccentColor)
                HStack(spacing: 2.5) {
                    if isOutdated {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.orange)
                    }
                    Image(systemName: host.transportSymbolName)
                        .font(.system(size: 8.5, weight: .semibold))
                    if let rtt = host.rttMs {
                        Text("\(rtt)ms")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    }
                }
                .foregroundStyle(accent.opacity(0.92))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    Capsule()
                        .fill(accent.opacity(0.14))
                )
            case .connecting, .reconnecting:
                HStack(spacing: 4) {
                    Circle()
                        .fill(Color(red: 0.95, green: 0.68, blue: 0.24))
                        .frame(width: 5, height: 5)
                    Text(host.state == .connecting ? "Connecting" : "Reconnecting")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(theme.foregroundColor.opacity(0.62))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(theme.foregroundColor.opacity(0.06))
                        .overlay(
                            Capsule()
                                .strokeBorder(theme.foregroundColor.opacity(0.10), lineWidth: 0.5)
                        )
                )
            case .authFailed:
                Text("auth")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.red)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule()
                            .fill(Color.red.opacity(0.15))
                    )
            case .disconnected, .unknown:
                Text("offline")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(theme.foregroundColor.opacity(0.38))
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var hostMenuItems: some View {
        switch RemoteHostPrimaryAction.forState(host.state) {
        case .connect:
            Button("Connect \(host.name)") { onConnect() }
        case .newSession:
            Button("New Session on \(host.name)") { onNewSession() }
            Button("Probe / Migrate Connection") { onProbe() }
            Button("Disconnect \(host.name)") { onDisconnect() }
        case .none:
            Button("Disconnect \(host.name)") { onDisconnect() }
        }
        Divider()
        if isOutdated, let localDaemonVersion {
            Button("Update aimd to v\(localDaemonVersion)") { onUpgrade() }
        } else if host.serverVersion == nil {
            Button("Install / Update aimd…") { onUpgrade() }
        } else {
            Button("Update aimd…") { onUpgrade() }
        }
        Button("Edit Host…") { onEdit() }
        Button("Copy SSH Target (\(host.sshTarget))") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(host.sshTarget, forType: .string)
        }
        Divider()
        Button(host.adHoc ? "Hide from Sidebar" : "Remove Host", role: .destructive) {
            onRemove()
        }
    }
}

private struct RemoteHostEmptyRow: View {
    let host: RemoteHostInfo
    let theme: AppTheme
    let onConnect: () -> Void
    let onNewSession: () -> Void

    @State private var hovered = false

    var body: some View {
        Button {
            switch host.state {
            case .disconnected, .authFailed, .unknown:
                onConnect()
            case .connected:
                onNewSession()
            case .connecting, .reconnecting:
                break
            }
        } label: {
            HStack(spacing: 6) {
                switch host.state {
                case .connecting, .reconnecting:
                    ProgressView()
                        .controlSize(.mini)
                    Text(host.state == .connecting ? "Connecting…" : "Reconnecting…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.foregroundColor.opacity(0.55))
                case .disconnected, .authFailed, .unknown:
                    Image(systemName: "bolt.horizontal")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color(nsColor: PaneHeaderView.remoteAccentColor).opacity(0.85))
                    Text(host.state == .authFailed ? "Retry Connect" : "Connect")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.foregroundColor.opacity(0.62))
                case .connected:
                    Image(systemName: "plus")
                        .font(.system(size: 10.5))
                        .foregroundStyle(theme.foregroundColor.opacity(0.48))
                    Text("New session")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.foregroundColor.opacity(0.52))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hovered ? theme.foregroundColor.opacity(0.05) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct AvailableRemoteHostRow: View {
    let host: RemoteHostInfo
    let theme: AppTheme
    let onConnect: () -> Void
    let onEdit: () -> Void
    let onRemove: () -> Void

    @State private var hovered = false

    private var destructiveLabel: String {
        host.adHoc ? "Hide from Sidebar" : "Remove Host"
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onConnect) {
                HStack(spacing: 8) {
                    Image(systemName: host.hostSymbolName)
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.foregroundColor.opacity(0.42))
                        .frame(width: 16, height: 16)
                    Text(host.name)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.foregroundColor.opacity(hovered ? 0.86 : 0.58))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 2) {
                Button(action: onEdit) {
                    Image(systemName: "pencil")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.foregroundColor.opacity(0.65))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Edit Host…")

                Menu {
                    hostMenuItems
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(theme.foregroundColor.opacity(0.65))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .frame(minHeight: 18, maxHeight: 18, alignment: .trailing)
            .opacity(hovered ? 1 : 0)
            .allowsHitTesting(hovered)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4.5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hovered ? theme.foregroundColor.opacity(0.05) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu {
            hostMenuItems
        }
        .help("Connect to \(host.name) (\(host.sshTarget)) via Aim Roam")
    }

    @ViewBuilder
    private var hostMenuItems: some View {
        Button("Connect") { onConnect() }
        Button("Edit Host…") { onEdit() }
        Divider()
        Button(destructiveLabel, role: .destructive) { onRemove() }
    }
}

/// Temporary highlighted sidebar row rendered inside the target session while
/// a new sandboxed window is open in loading/agent-picker mode.
private struct PendingSandboxWindowSidebarRow: View {
    let directory: String
    let theme: AppTheme

    private static let sandboxGreen = Color(red: 0.16, green: 0.68, blue: 0.34)

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Self.sandboxGreen)
                .frame(width: 18, height: 18)

            VStack(alignment: .leading, spacing: 0.5) {
                Text("New Sandboxed Window")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(theme.foregroundColor.opacity(0.92))
                    .lineLimit(1)
                if !directory.isEmpty {
                    Text(abbreviateHomePath(directory))
                        .font(.system(size: 10.5))
                        .foregroundStyle(theme.foregroundColor.opacity(0.46))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 4)

            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.7)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.sidebarSelectionColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Self.sandboxGreen.opacity(0.35), lineWidth: 1)
        )
    }
}
