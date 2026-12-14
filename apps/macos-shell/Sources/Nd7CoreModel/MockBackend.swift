import Foundation
import Observation

/// A backend that keeps the whole workspace in memory, so the UI can be built
/// and tested before `nd7d` is on the other end.
///
/// Only the operations that change what runs are audited. Moving the focus,
/// zooming a pane or dragging a divider is not, so a drag cannot flood the
/// timeline.
@Observable
@MainActor
public final class MockNd7Backend: Nd7Backend {
    public private(set) var sessions: [Session] = []
    public private(set) var auditEntries: [AuditEntry] = []

    private let now: () -> Date

    /// - Parameter now: the clock audit entries are stamped from. Tests hand
    ///   in a clock they control.
    public init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    @discardableResult
    public func createSession(
        label: String, workingDirectory: String, program: ProgramKind
    ) -> SessionID {
        let block = newBlock(workingDirectory: workingDirectory, program: program)
        let window = Window(
            label: label,
            layout: .leaf(block.id),
            blocks: [block.id: block],
            focusedBlock: block.id
        )
        let session = Session(label: label, windows: [window])
        sessions.append(session)

        record(.apiCall, [
            "method": "create_session", "session": session.id.rawValue, "label": label,
        ])
        recordSpawn(of: block, window: window.id, session: session.id)
        return session.id
    }

    @discardableResult
    public func newWindow(
        in session: SessionID, label: String, workingDirectory: String, program: ProgramKind
    ) -> WindowID? {
        guard let sessionIndex = sessions.firstIndex(where: { $0.id == session }) else {
            return nil
        }
        let block = newBlock(workingDirectory: workingDirectory, program: program)
        let window = Window(
            label: label,
            layout: .leaf(block.id),
            blocks: [block.id: block],
            focusedBlock: block.id
        )
        sessions[sessionIndex].windows.append(window)

        record(.apiCall, [
            "method": "new_window", "session": session.rawValue, "window": window.id.rawValue,
        ])
        recordSpawn(of: block, window: window.id, session: session)
        return window.id
    }

    @discardableResult
    public func splitBlock(_ block: BlockID, axis: SplitAxis) -> BlockID? {
        guard let place = place(ofBlock: block),
              let source = window(at: place).blocks[block]
        else { return nil }

        let spawned = newBlock(workingDirectory: source.workingDirectory, program: .shell)
        update(at: place) {
            $0.layout = $0.layout.splitting(block, with: spawned.id, axis: axis)
            $0.blocks[spawned.id] = spawned
            $0.focusedBlock = spawned.id
        }

        record(.apiCall, [
            "method": "split", "block": block.rawValue, "axis": String(describing: axis),
        ])
        recordSpawn(
            of: spawned,
            window: window(at: place).id,
            session: sessions[place.session].id
        )
        return spawned.id
    }

    public func closeBlock(_ block: BlockID) {
        guard let place = place(ofBlock: block) else { return }

        record(.apiCall, ["method": "close_block", "block": block.rawValue])

        if let remaining = window(at: place).closing(block) {
            sessions[place.session].windows[place.window] = remaining
            return
        }
        sessions[place.session].windows.remove(at: place.window)
        if sessions[place.session].windows.isEmpty {
            sessions.remove(at: place.session)
        }
    }

    public func setLabel(_ label: String, forWindow window: WindowID) {
        guard let place = place(ofWindow: window) else { return }
        update(at: place) { $0.label = label }
        record(.apiCall, [
            "method": "set_label", "window": window.rawValue, "label": label,
        ])
    }

    public func setLabel(_ label: String, forBlock block: BlockID) {
        guard let place = place(ofBlock: block) else { return }
        update(at: place) { $0.blocks[block]?.label = label }
        record(.apiCall, [
            "method": "set_label", "block": block.rawValue, "label": label,
        ])
    }

    public func focusBlock(_ block: BlockID) {
        guard let place = place(ofBlock: block) else { return }
        update(at: place) { $0.focusedBlock = block }
    }

    public func moveFocus(_ direction: FocusDirection, in window: WindowID) {
        guard let place = place(ofWindow: window),
              let focused = self.window(at: place).focusedBlock,
              let next = self.window(at: place).layout.neighbor(of: focused, direction: direction)
        else { return }
        update(at: place) { $0.focusedBlock = next }
    }

    public func toggleZoom(in window: WindowID) {
        guard let place = place(ofWindow: window) else { return }
        update(at: place) { $0.zoomedBlock = $0.zoomedBlock == nil ? $0.focusedBlock : nil }
    }

    public func setRatio(_ ratio: Double, ofSplit split: SplitID, in window: WindowID) {
        guard let place = place(ofWindow: window) else { return }
        update(at: place) { $0.layout = $0.layout.settingRatio(split, ratio) }
    }

    // MARK: - Where a window sits

    private typealias Place = (session: Int, window: Int)

    private func place(ofWindow id: WindowID) -> Place? {
        for (session, each) in sessions.enumerated() {
            if let window = each.windows.firstIndex(where: { $0.id == id }) {
                return (session, window)
            }
        }
        return nil
    }

    private func place(ofBlock id: BlockID) -> Place? {
        for (session, each) in sessions.enumerated() {
            if let window = each.windows.firstIndex(where: { $0.blocks[id] != nil }) {
                return (session, window)
            }
        }
        return nil
    }

    private func window(at place: Place) -> Window {
        sessions[place.session].windows[place.window]
    }

    private func update(at place: Place, _ change: (inout Window) -> Void) {
        change(&sessions[place.session].windows[place.window])
    }

    // MARK: - Blocks and the audit log

    private func newBlock(workingDirectory: String, program: ProgramKind) -> Block {
        Block(label: program.rawValue, workingDirectory: workingDirectory, program: program)
    }

    private func record(_ kind: AuditKind, _ fields: [String: String]) {
        auditEntries.append(
            AuditEntry(seq: auditEntries.count + 1, timestamp: now(), kind: kind, fields: fields)
        )
    }

    private func recordSpawn(of block: Block, window: WindowID, session: SessionID) {
        record(.spawn, [
            "block": block.id.rawValue,
            "window": window.rawValue,
            "session": session.rawValue,
            "program": block.program.rawValue,
            "cwd": block.workingDirectory,
        ])
    }
}
