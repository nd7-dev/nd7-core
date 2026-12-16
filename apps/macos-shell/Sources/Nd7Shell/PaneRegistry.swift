import Nd7CoreModel
import Nd7TerminalSurface

/// Every pane the app has made, one per block.
///
/// A terminal surface holds its own scrollback, so a pane has to outlive the
/// window switches that take it off screen: it is made the first time its
/// block is shown and let go only when the block leaves the workspace.
@MainActor
public final class PaneRegistry {
    /// The panes alive right now.
    public private(set) var panes: [BlockID: TerminalPaneController] = [:]

    /// Fires when any pane receives an `OSC 9` / `OSC 777` desktop notification.
    public var onDesktopNotification: ((BlockID, String, String) -> Void)?

    /// Fires when any pane rings the terminal bell (`BEL`, `\x07`).
    public var onBell: ((BlockID) -> Void)?

    /// Fires when any pane emits a HUD toast (e.g. remote file upload progress/result).
    public var onToast: ((String, String) -> Void)?

    private let backend: any Nd7Backend
    private let factory: any TerminalSurfaceFactory
    private var appearance: TerminalAppearance?

    public init(backend: any Nd7Backend, factory: any TerminalSurfaceFactory) {
        self.backend = backend
        self.factory = factory
    }

    /// The block's pane: a new one the first time, the same one after that.
    public func pane(for block: BlockID) -> TerminalPaneController {
        if let pane = panes[block] { return pane }
        let pane = TerminalPaneController(backend: backend, block: block, factory: factory)
        pane.onDesktopNotification = { [weak self] blockID, title, body in
            self?.onDesktopNotification?(blockID, title, body)
        }
        pane.onBell = { [weak self] blockID in
            self?.onBell?(blockID)
        }
        pane.onToast = { [weak self] symbol, message in
            self?.onToast?(symbol, message)
        }
        if let appearance {
            pane.applyAppearance(appearance)
        }
        panes[block] = pane
        return pane
    }

    /// Updates the appearance of every live pane and remembers it for future panes.
    public func applyAppearance(_ appearance: TerminalAppearance) {
        guard self.appearance != appearance else { return }
        self.appearance = appearance
        for pane in panes.values {
            pane.applyAppearance(appearance)
        }
    }

    /// Closes the panes of the blocks the workspace no longer holds.
    public func dropClosedBlocks() {
        let live = Set(backend.sessions.flatMap(\.windows).flatMap(\.layout.leaves))
        for (block, pane) in panes where !live.contains(block) {
            pane.close()
            panes[block] = nil
        }
    }

    /// Closes every pane. The window calls this as it goes.
    public func closeAll() {
        for pane in panes.values {
            pane.close()
        }
        panes.removeAll()
    }
}
