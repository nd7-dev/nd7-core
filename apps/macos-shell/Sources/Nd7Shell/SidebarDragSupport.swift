import AppKit
import Foundation
import Observation
import SwiftUI

import Nd7CoreModel

/// Top or bottom half of a sidebar row for insertion-line placement.
public enum SidebarDropEdge: Equatable, Hashable, Sendable {
    case top
    case bottom
}

/// What item is currently being dragged in the sidebar rail.
public enum SidebarDragPayload: Equatable, Hashable, Sendable {
    case session(SessionID)
    case window(WindowID)

    var rowID: String {
        switch self {
        case let .session(id): "session:\(id.rawValue)"
        case let .window(id): "window:\(id.rawValue)"
        }
    }
}

/// Active drop target resolved during a sidebar drag hover.
public enum SidebarDropTarget: Equatable, Hashable, Sendable {
    case sessionEdge(sessionID: SessionID, edge: SidebarDropEdge)
    case sessionContainer(sessionID: SessionID)
    case windowEdge(sessionID: SessionID, windowID: WindowID, edge: SidebarDropEdge)
}

/// Computed destination for a sidebar window move.
public struct WindowMoveDestination: Equatable, Hashable, Sendable {
    public let targetSession: SessionID
    public let index: Int

    public init(targetSession: SessionID, index: Int) {
        self.targetSession = targetSession
        self.index = index
    }
}

/// Flattened row identity used by `SidebarView` so every `WindowRow` preserves
/// its SwiftUI view identity (and active `DragGesture`) even as it glides
/// across session boundaries in real time.
enum SidebarFlatRow: Identifiable, Equatable {
    case sessionHeader(Session)
    case window(sessionID: SessionID, window: Nd7CoreModel.Window)

    var id: String {
        switch self {
        case let .sessionHeader(session): "session:\(session.id.rawValue)"
        case let .window(_, window): "window:\(window.id.rawValue)"
        }
    }
}

/// Pure, unit-testable index math for sidebar drag-and-drop reordering.
public enum SidebarDragMath {
    /// Computes the destination 0-based index for moving `moving` relative to
    /// `target` at `edge` inside `sessionIDs`. Returns `nil` for no-op drops.
    public static func sessionTargetIndex(
        moving: SessionID,
        relativeTo target: SessionID,
        edge: SidebarDropEdge,
        in sessionIDs: [SessionID]
    ) -> Int? {
        guard let srcIdx = sessionIDs.firstIndex(of: moving),
              let targetIdx = sessionIDs.firstIndex(of: target)
        else { return nil }
        let rawSlot = edge == .top ? targetIdx : targetIdx + 1
        let adjusted = srcIdx < rawSlot ? rawSlot - 1 : rawSlot
        let clamped = min(max(0, adjusted), max(0, sessionIDs.count - 1))
        return clamped == srcIdx ? nil : clamped
    }

    /// Computes the destination `(targetSession, index)` for moving `moving` to
    /// `drop` across `sessions`. Returns `nil` for invalid or no-op drops.
    public static func windowMoveTarget(
        moving: WindowID,
        drop: SidebarDropTarget,
        in sessions: [Session],
        isTargetSessionFolded: Bool = false
    ) -> WindowMoveDestination? {
        guard let srcSessionIdx = sessions.firstIndex(where: { s in
            s.windows.contains { $0.id == moving }
        }),
            let srcWinIdx = sessions[srcSessionIdx].windows.firstIndex(where: { $0.id == moving })
        else { return nil }

        switch drop {
        case .sessionEdge:
            return nil

        case let .sessionContainer(targetSessionID):
            guard let dstSessionIdx = sessions.firstIndex(where: { $0.id == targetSessionID }) else {
                return nil
            }
            if srcSessionIdx == dstSessionIdx {
                guard !isTargetSessionFolded, srcWinIdx > 0 else { return nil }
                return WindowMoveDestination(targetSession: targetSessionID, index: 0)
            }
            let dstIndex = isTargetSessionFolded ? sessions[dstSessionIdx].windows.count : 0
            return WindowMoveDestination(targetSession: targetSessionID, index: dstIndex)

        case let .windowEdge(targetSessionID, targetWindowID, edge):
            guard let dstSessionIdx = sessions.firstIndex(where: { $0.id == targetSessionID }),
                  let targetWinIdx = sessions[dstSessionIdx].windows.firstIndex(where: { $0.id == targetWindowID })
            else { return nil }
            let rawSlot = edge == .top ? targetWinIdx : targetWinIdx + 1
            if srcSessionIdx == dstSessionIdx {
                let adjusted = srcWinIdx < rawSlot ? rawSlot - 1 : rawSlot
                let clamped = min(max(0, adjusted), max(0, sessions[dstSessionIdx].windows.count - 1))
                return clamped == srcWinIdx
                    ? nil
                    : WindowMoveDestination(targetSession: targetSessionID, index: clamped)
            } else {
                let clamped = min(max(0, rawSlot), sessions[dstSessionIdx].windows.count)
                return WindowMoveDestination(targetSession: targetSessionID, index: clamped)
            }
        }
    }

    /// Mutates a draft `[Session]` list in place by moving `windowID` into
    /// `targetSession` at `targetIndex`, keeping an emptied source session
    /// header visible during the active drag so the user can still drag back
    /// before releasing.
    public static func moveWindowInDraft(
        _ windowID: WindowID,
        toSession targetSession: SessionID,
        atIndex targetIndex: Int,
        in sessions: inout [Session]
    ) -> Bool {
        guard let srcS = sessions.firstIndex(where: { s in s.windows.contains { $0.id == windowID } }),
              let srcW = sessions[srcS].windows.firstIndex(where: { $0.id == windowID }),
              let dstS = sessions.firstIndex(where: { $0.id == targetSession })
        else { return false }

        if srcS == dstS {
            let clamped = min(max(0, targetIndex), max(0, sessions[dstS].windows.count - 1))
            guard clamped != srcW else { return false }
            let moved = sessions[dstS].windows.remove(at: srcW)
            sessions[dstS].windows.insert(moved, at: clamped)
            return true
        } else {
            let moved = sessions[srcS].windows.remove(at: srcW)
            let clamped = min(max(0, targetIndex), sessions[dstS].windows.count)
            sessions[dstS].windows.insert(moved, at: clamped)
            return true
        }
    }

    /// Mutates a draft `[Session]` list in place by moving `sessionID` to `targetIndex`.
    public static func moveSessionInDraft(
        _ sessionID: SessionID,
        toIndex targetIndex: Int,
        in sessions: inout [Session]
    ) -> Bool {
        guard let srcS = sessions.firstIndex(where: { $0.id == sessionID }) else { return false }
        let clamped = min(max(0, targetIndex), max(0, sessions.count - 1))
        guard clamped != srcS else { return false }
        let moved = sessions.remove(at: srcS)
        sessions.insert(moved, at: clamped)
        return true
    }
}

/// Snapshot metadata rendered inside the floating Liquid Glass lifted card.
struct LiftedDragPreviewModel: Equatable {
    let payload: SidebarDragPayload
    let label: String
    let program: ProgramKind?
    let windowCount: Int
    let isSelected: Bool
    let width: CGFloat
    let height: CGFloat
}

/// Direct-manipulation 120 fps spring reorder coordinator for `SidebarView`.
///
/// Uses `DragGesture` (zero AppKit `NSDraggingSession` lag or faded drag
/// snapshot): the lifted item floats in a macOS 26 Liquid Glass capsule
/// following the pointer 1:1 while sibling rows smoothly spring out of the way
/// in real time via a live `draftSessions` array. On release, the lifted card
/// settles smoothly into its landing slot and commits a single daemon RPC.
@Observable
@MainActor
final class SidebarLiveDragController {
    /// Active drag item (nil at rest).
    var activeItem: SidebarDragPayload?
    /// Live-reordered preview sessions shown while dragging (nil at rest).
    var draftSessions: [Session]?
    /// Floating Liquid Glass card visual model.
    var liftedPreview: LiftedDragPreviewModel?
    /// Vertical center of the floating Liquid Glass card in `"sidebarList"` space.
    var liftedCenterY: CGFloat = 0
    /// Horizontal center of the floating Liquid Glass card in `"sidebarList"` space.
    var liftedCenterX: CGFloat = 0
    /// `true` during the brief post-release settle glide into the landing slot.
    var isSettling: Bool = false
    /// Folded session currently hovered by a dragged window (glows & auto-unfolds).
    var hoveredFoldedSession: SessionID?

    /// Live measured frames of every flat row in `"sidebarList"` coordinates.
    @ObservationIgnored var rowFrames: [String: CGRect] = [:]
    /// Live height of the sidebar scroll container for clamping the floating card.
    @ObservationIgnored var containerHeight: CGFloat = 600

    @ObservationIgnored private var grabOffsetY: CGFloat = 0
    @ObservationIgnored private var initialSessionIndex: Int?
    @ObservationIgnored private var initialWindowLocation: (sessionID: SessionID, index: Int)?
    @ObservationIgnored private var unfoldTask: Task<Void, Never>?
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    @ObservationIgnored private var lastSwapTimestamp: CFTimeInterval = 0

    /// Minimum vertical crossing past a neighbor's midpoint before swapping,
    /// eliminating boundary oscillation.
    private static let hysteresisPt: CGFloat = 3.0
    /// Brief cooldown between consecutive spring reflow steps so fast drags
    /// stay silky without double-jumping frames mid-animation.
    private static let swapCooldownSec: CFTimeInterval = 0.045

    var isDragging: Bool { activeItem != nil }

    var draggedSessionID: SessionID? {
        if case let .session(id) = activeItem { return id }
        return nil
    }

    var draggedWindowID: WindowID? {
        if case let .window(id) = activeItem { return id }
        return nil
    }

    func updateRowFrame(_ id: String, frame: CGRect) {
        if frame.width > 0 && frame.height > 0 {
            rowFrames[id] = frame
        }
    }

    func beginOrUpdateDrag(
        payload: SidebarDragPayload,
        value: DragGesture.Value,
        sessions: [Session],
        shownWindowID: WindowID,
        isSessionFolded: (SessionID) -> Bool,
        unfoldSession: @escaping @MainActor (SessionID) -> Void,
        animation: Animation?
    ) {
        if activeItem == nil || isSettling {
            startDrag(
                payload: payload,
                value: value,
                sessions: sessions,
                shownWindowID: shownWindowID,
                animation: animation
            )
        }
        guard activeItem == payload, !isSettling else { return }

        let targetCenterY = clampCenterY(value.location.y - grabOffsetY)
        liftedCenterY = targetCenterY

        let now = CACurrentMediaTime()
        guard now - lastSwapTimestamp >= Self.swapCooldownSec else { return }

        switch payload {
        case let .session(sessionID):
            updateSessionReorder(
                sessionID: sessionID,
                cardMidY: targetCenterY,
                isSessionFolded: isSessionFolded,
                animation: animation
            )
        case let .window(windowID):
            updateWindowReorder(
                windowID: windowID,
                cardMidY: targetCenterY,
                isSessionFolded: isSessionFolded,
                unfoldSession: unfoldSession,
                animation: animation
            )
        }
    }

    func endDrag(
        isSessionFolded: (SessionID) -> Bool,
        unfoldSession: (SessionID) -> Void,
        commitSessionMove: (SessionID, Int) -> Void,
        commitWindowMove: (WindowID, SessionID, Int?) -> Void,
        animation: Animation?
    ) {
        cancelAutoUnfold()
        guard let item = activeItem, var draft = draftSessions, !isSettling else {
            resetImmediately()
            return
        }

        var foldedLandingCenter: CGPoint?
        var draftMutatedForFoldedDrop = false

        // Commit the single authoritative move to the backend now (optimistic
        // mutation matches `draft` 1:1 so there is zero visual jump when settling).
        switch item {
        case let .session(sid):
            if let finalIdx = draft.firstIndex(where: { $0.id == sid }),
               finalIdx != initialSessionIndex
            {
                commitSessionMove(sid, finalIdx)
            }

        case let .window(wid):
            if let foldedTarget = hoveredFoldedSession,
               let dstSession = draft.first(where: { $0.id == foldedTarget })
            {
                let appendIndex = dstSession.windows.count
                if SidebarDragMath.moveWindowInDraft(
                    wid, toSession: foldedTarget, atIndex: appendIndex, in: &draft
                ) {
                    draftMutatedForFoldedDrop = true
                    rowFrames.removeValue(forKey: item.rowID)
                }
                if let headerFrame = rowFrames["session:\(foldedTarget.rawValue)"] {
                    let rowHeight = liftedPreview?.height ?? 30
                    let targetY = clampCenterY(
                        headerFrame.maxY + 2 + CGFloat(appendIndex) * (rowHeight + 2) + rowHeight / 2
                    )
                    foldedLandingCenter = CGPoint(x: headerFrame.midX, y: targetY)
                }
                unfoldSession(foldedTarget)
                commitWindowMove(wid, foldedTarget, appendIndex)
            } else if let finalS = draft.firstIndex(where: { s in s.windows.contains { $0.id == wid } }),
                      let finalW = draft[finalS].windows.firstIndex(where: { $0.id == wid })
            {
                let targetSID = draft[finalS].id
                let changed = initialWindowLocation?.sessionID != targetSID
                    || initialWindowLocation?.index != finalW
                if changed {
                    commitWindowMove(wid, targetSID, finalW)
                }
            }
        }

        hoveredFoldedSession = nil
        let landingCenter: CGPoint? = foldedLandingCenter
            ?? rowFrames[item.rowID].map { CGPoint(x: $0.midX, y: $0.midY) }
        let settleAnim = animation ?? .spring(response: 0.20, dampingFraction: 0.86)

        withAnimation(settleAnim) {
            if draftMutatedForFoldedDrop {
                draftSessions = draft
            }
            isSettling = true
            if let landingCenter {
                liftedCenterY = landingCenter.y
                liftedCenterX = landingCenter.x
            }
        }

        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(175))
            guard !Task.isCancelled, let self else { return }
            self.resetImmediately()
        }
    }

    func resetImmediately() {
        cancelAutoUnfold()
        settleTask?.cancel()
        settleTask = nil
        activeItem = nil
        draftSessions = nil
        liftedPreview = nil
        isSettling = false
        hoveredFoldedSession = nil
        initialSessionIndex = nil
        initialWindowLocation = nil
    }

    // MARK: - Private Drag Mechanics

    private func startDrag(
        payload: SidebarDragPayload,
        value: DragGesture.Value,
        sessions: [Session],
        shownWindowID: WindowID,
        animation: Animation?
    ) {
        settleTask?.cancel()
        settleTask = nil
        isSettling = false
        hoveredFoldedSession = nil

        let rowFrame = rowFrames[payload.rowID]
            ?? CGRect(x: 6, y: value.startLocation.y - 15, width: 208, height: 30)
        grabOffsetY = value.startLocation.y - rowFrame.midY
        liftedCenterX = rowFrame.midX
        liftedCenterY = clampCenterY(value.location.y - grabOffsetY)

        let preview: LiftedDragPreviewModel
        switch payload {
        case let .session(sid):
            initialSessionIndex = sessions.firstIndex(where: { $0.id == sid })
            initialWindowLocation = nil
            let session = sessions.first(where: { $0.id == sid })
            preview = LiftedDragPreviewModel(
                payload: payload,
                label: session?.label ?? "Session",
                program: nil,
                windowCount: session?.windows.count ?? 0,
                isSelected: false,
                width: rowFrame.width,
                height: max(28, rowFrame.height)
            )
        case let .window(wid):
            initialSessionIndex = nil
            var foundWin: Nd7CoreModel.Window?
            for s in sessions {
                if let idx = s.windows.firstIndex(where: { $0.id == wid }) {
                    initialWindowLocation = (s.id, idx)
                    foundWin = s.windows[idx]
                    break
                }
            }
            let focusedBlock = foundWin?.focusedBlock ?? foundWin?.layout.leaves.first
            let program = focusedBlock.flatMap { foundWin?.blocks[$0] }?.program ?? .shell
            preview = LiftedDragPreviewModel(
                payload: payload,
                label: foundWin?.label ?? "Window",
                program: program,
                windowCount: 0,
                isSelected: wid == shownWindowID,
                width: rowFrame.width,
                height: max(30, rowFrame.height)
            )
        }

        let startAnim = animation ?? .spring(response: 0.24, dampingFraction: 0.84)
        withAnimation(startAnim) {
            activeItem = payload
            draftSessions = sessions
            liftedPreview = preview
        }
    }

    private func updateSessionReorder(
        sessionID: SessionID,
        cardMidY: CGFloat,
        isSessionFolded: (SessionID) -> Bool,
        animation: Animation?
    ) {
        guard var draft = draftSessions,
              let curIdx = draft.firstIndex(where: { $0.id == sessionID })
        else { return }

        // Moving UP across the visual midpoint of the previous session block.
        if curIdx > 0 {
            let prevSession = draft[curIdx - 1]
            if let prevSpan = visualSpan(of: prevSession, isFolded: isSessionFolded(prevSession.id)),
               cardMidY < prevSpan.midY - Self.hysteresisPt
            {
                if SidebarDragMath.moveSessionInDraft(sessionID, toIndex: curIdx - 1, in: &draft) {
                    applyDraft(draft, animation: animation)
                    return
                }
            }
        }

        // Moving DOWN across the visual midpoint of the next session block.
        if curIdx + 1 < draft.count {
            let nextSession = draft[curIdx + 1]
            if let nextSpan = visualSpan(of: nextSession, isFolded: isSessionFolded(nextSession.id)),
               cardMidY > nextSpan.midY + Self.hysteresisPt
            {
                if SidebarDragMath.moveSessionInDraft(sessionID, toIndex: curIdx + 1, in: &draft) {
                    applyDraft(draft, animation: animation)
                    return
                }
            }
        }
    }

    func updateWindowReorder(
        windowID: WindowID,
        cardMidY: CGFloat,
        isSessionFolded: (SessionID) -> Bool,
        unfoldSession: @escaping @MainActor (SessionID) -> Void,
        animation: Animation?
    ) {
        guard var draft = draftSessions else { return }

        // Check if hovering directly over a folded session header -> glow + auto-unfold.
        var matchedFolded: SessionID?
        for session in draft where isSessionFolded(session.id) {
            if let headerFrame = rowFrames["session:\(session.id.rawValue)"],
               cardMidY >= headerFrame.minY - 2 && cardMidY <= headerFrame.maxY + 2
            {
                matchedFolded = session.id
                break
            }
        }
        updateFoldedHover(matchedFolded, unfoldSession: unfoldSession)
        if matchedFolded != nil {
            return
        }

        // Build current visible flat rows to locate immediate neighbors.
        let flat = buildFlatRows(from: draft, isSessionFolded: isSessionFolded)
        guard let curRowIdx = flat.firstIndex(where: {
            if case let .window(_, w) = $0 { return w.id == windowID }
            return false
        }) else { return }

        // Moving UP across the row above.
        if curRowIdx > 0 {
            let prevRow = flat[curRowIdx - 1]
            if let prevFrame = rowFrames[prevRow.id], cardMidY < prevFrame.midY - Self.hysteresisPt {
                switch prevRow {
                case let .window(targetSID, targetWin):
                    if let dstS = draft.firstIndex(where: { $0.id == targetSID }),
                       let dstW = draft[dstS].windows.firstIndex(where: { $0.id == targetWin.id }),
                       SidebarDragMath.moveWindowInDraft(windowID, toSession: targetSID, atIndex: dstW, in: &draft)
                    {
                        applyDraft(draft, animation: animation)
                        return
                    }
                case let .sessionHeader(curSession):
                    // Crossing upward past our own session's header into the previous expanded session,
                    // skipping over any consecutive folded sessions the card has already crossed past.
                    if let curS = draft.firstIndex(where: { $0.id == curSession.id }), curS > 0 {
                        var candidateIdx = curS - 1
                        while candidateIdx >= 0 && isSessionFolded(draft[candidateIdx].id) {
                            guard let foldedFrame = rowFrames["session:\(draft[candidateIdx].id.rawValue)"],
                                  cardMidY < foldedFrame.minY - 2
                            else { break }
                            candidateIdx -= 1
                        }
                        if candidateIdx >= 0 && !isSessionFolded(draft[candidateIdx].id) {
                            let aboveSession = draft[candidateIdx]
                            let appendIdx = aboveSession.windows.count
                            if SidebarDragMath.moveWindowInDraft(
                                windowID, toSession: aboveSession.id, atIndex: appendIdx, in: &draft
                            ) {
                                applyDraft(draft, animation: animation)
                                return
                            }
                        }
                    }
                }
            }
        }

        // Moving DOWN across the row below.
        if curRowIdx + 1 < flat.count {
            let nextRow = flat[curRowIdx + 1]
            if let nextFrame = rowFrames[nextRow.id], cardMidY > nextFrame.midY + Self.hysteresisPt {
                switch nextRow {
                case let .window(targetSID, targetWin):
                    if let dstS = draft.firstIndex(where: { $0.id == targetSID }),
                       let dstW = draft[dstS].windows.firstIndex(where: { $0.id == targetWin.id })
                    {
                        let sameSession = draft[dstS].windows.contains { $0.id == windowID }
                        let targetIdx = sameSession ? dstW : dstW + 1
                        if SidebarDragMath.moveWindowInDraft(
                            windowID, toSession: targetSID, atIndex: targetIdx, in: &draft
                        ) {
                            applyDraft(draft, animation: animation)
                            return
                        }
                    }
                case let .sessionHeader(nextSession):
                    if let startS = draft.firstIndex(where: { $0.id == nextSession.id }) {
                        var candidateIdx = startS
                        while candidateIdx < draft.count && isSessionFolded(draft[candidateIdx].id) {
                            guard let foldedFrame = rowFrames["session:\(draft[candidateIdx].id.rawValue)"],
                                  cardMidY > foldedFrame.maxY + 2
                            else { break }
                            candidateIdx += 1
                        }
                        if candidateIdx < draft.count && !isSessionFolded(draft[candidateIdx].id) {
                            let belowSession = draft[candidateIdx]
                            if SidebarDragMath.moveWindowInDraft(
                                windowID, toSession: belowSession.id, atIndex: 0, in: &draft
                            ) {
                                applyDraft(draft, animation: animation)
                                return
                            }
                        }
                    }
                }
            }
        }
    }

    func buildFlatRows(
        from sessions: [Session],
        isSessionFolded: (SessionID) -> Bool
    ) -> [SidebarFlatRow] {
        var rows: [SidebarFlatRow] = []
        for session in sessions {
            rows.append(.sessionHeader(session))
            let collapsedForSessionDrag = (draggedSessionID == session.id)
            if !isSessionFolded(session.id) && !collapsedForSessionDrag {
                for window in session.windows {
                    rows.append(.window(sessionID: session.id, window: window))
                }
            }
        }
        return rows
    }

    private func visualSpan(of session: Session, isFolded: Bool) -> CGRect? {
        guard let header = rowFrames["session:\(session.id.rawValue)"] else { return nil }
        if isFolded || session.windows.isEmpty {
            return header
        }
        var minY = header.minY
        var maxY = header.maxY
        for w in session.windows {
            if let wf = rowFrames["window:\(w.id.rawValue)"] {
                minY = min(minY, wf.minY)
                maxY = max(maxY, wf.maxY)
            }
        }
        return CGRect(x: header.minX, y: minY, width: header.width, height: maxY - minY)
    }

    private func applyDraft(_ next: [Session], animation: Animation?) {
        lastSwapTimestamp = CACurrentMediaTime()
        let reflowAnim = animation ?? .spring(response: 0.26, dampingFraction: 0.84)
        withAnimation(reflowAnim) {
            draftSessions = next
        }
    }

    private func updateFoldedHover(
        _ sessionID: SessionID?,
        unfoldSession: @escaping @MainActor (SessionID) -> Void
    ) {
        guard hoveredFoldedSession != sessionID else { return }
        hoveredFoldedSession = sessionID
        cancelAutoUnfold()
        guard let sessionID else { return }
        unfoldTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, self.hoveredFoldedSession == sessionID else { return }
            self.hoveredFoldedSession = nil
            unfoldSession(sessionID)
        }
    }

    private func cancelAutoUnfold() {
        unfoldTask?.cancel()
        unfoldTask = nil
    }

    private func clampCenterY(_ y: CGFloat) -> CGFloat {
        let halfH = (liftedPreview?.height ?? 30) / 2
        let upperBound = max(halfH + 8, containerHeight - halfH - 4)
        return min(max(halfH + 4, y), upperBound)
    }
}

extension AppTheme {
    var focusRingSwiftUIColor: Color {
        Color(nsColor: focusRingColor)
    }
}

/// Floating macOS 26 Liquid Glass card rendered over the sidebar list while
/// dragging a session or window row.
struct LiftedSidebarCard: View {
    let model: LiftedDragPreviewModel
    let isSettling: Bool
    let theme: AppTheme

    var body: some View {
        HStack(spacing: 8) {
            if let program = model.program {
                ProgramIconView(program: program, size: 18, darkMode: theme.isDark)
                Text(model.label)
                    .font(.system(size: 12.5, weight: model.isSelected ? .semibold : .medium))
                    .foregroundStyle(theme.foregroundColor.opacity(0.96))
                    .lineLimit(1)
                Spacer(minLength: 4)
            } else {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(theme.foregroundColor.opacity(0.65))
                    .frame(width: 14, height: 16)
                Text(model.label)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(theme.foregroundColor.opacity(0.94))
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text("\(model.windowCount)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.foregroundColor.opacity(0.70))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(theme.foregroundColor.opacity(0.12)))
            }
        }
        .padding(.horizontal, 9)
        .frame(width: model.width, height: model.height)
        .glassEffect(.regular, in: .rect(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(theme.isDark ? 0.30 : 0.72),
                            Color.white.opacity(theme.isDark ? 0.08 : 0.22),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
        )
        .scaleEffect(isSettling ? 1.0 : 1.035)
        .shadow(
            color: .black.opacity(isSettling ? 0.0 : (theme.isDark ? 0.36 : 0.16)),
            radius: isSettling ? 0 : 16,
            y: isSettling ? 0 : 7
        )
        .allowsHitTesting(false)
    }
}

/// Recessed Liquid Glass landing pocket shown in the list at the live target
/// slot while the real row floats above the canvas.
struct SidebarLandingSlot: View {
    let height: CGFloat
    let cornerRadius: CGFloat
    let theme: AppTheme

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(theme.foregroundColor.opacity(theme.isDark ? 0.045 : 0.04))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        theme.focusRingSwiftUIColor.opacity(theme.isDark ? 0.38 : 0.32),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                    )
            )
            .frame(height: height)
    }
}
