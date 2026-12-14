import AppKit

import Nd7CoreModel
import Nd7TerminalSurface

/// The app's window: dark, translucent, and filled by the panes of one of the
/// workspace's windows. The titlebar is transparent and the content runs the
/// whole height behind it, so only the traffic lights sit above the panes.
///
/// Which workspace window is on screen is the controller's to say; everything
/// else about it comes from the backend, and is read again whenever the
/// workspace changes.
@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate {
    /// The panes of every block the window has shown.
    public let registry: PaneRegistry

    private let backend: any Nd7Backend
    private let host: NSWindow
    private let paneLayout = PaneLayoutView()
    private var shown: WindowID

    public init(
        backend: any Nd7Backend, showing window: WindowID, factory: any TerminalSurfaceFactory
    ) {
        self.backend = backend
        self.registry = PaneRegistry(backend: backend, factory: factory)
        self.shown = window

        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        host.titleVisibility = .hidden
        host.titlebarAppearsTransparent = true
        host.appearance = NSAppearance(named: .darkAqua)
        host.center()

        let background = NSVisualEffectView()
        background.material = .underWindowBackground
        background.blendingMode = .behindWindow
        background.state = .active
        host.contentView = background
        self.host = host

        super.init(window: host)
        host.delegate = self

        // The content runs behind the titlebar, so the panes start below it
        // and keep that much room as the window grows.
        paneLayout.frame = host.contentLayoutRect
        paneLayout.autoresizingMask = [.width, .height]
        background.addSubview(paneLayout)
        follow()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("MainWindowController is created in code, never from a nib")
    }

    /// Puts a workspace window on screen, with the keyboard in the pane it
    /// left the focus in.
    public func show(_ window: WindowID) {
        shown = window
        layOut()
    }

    public func windowWillClose(_ notification: Notification) {
        registry.closeAll()
    }

    /// Lays the shown window out and waits for the next change to the
    /// workspace, which brings us back here. Every change — a split, a closed
    /// block, a rename, the focus moving — is read off the model the same way.
    private func follow() {
        withObservationTracking {
            layOut()
        } onChange: { [weak self] in
            // The change is still being made, so the model is read back on the
            // next turn of the main actor, once it is in.
            Task { @MainActor in self?.follow() }
        }
    }

    /// Shows what the model now says about the window on screen. A window that
    /// is gone leaves the first one that remains; the last one leaves nothing
    /// to show, and the window closes.
    private func layOut() {
        registry.dropClosedBlocks()
        let windows = backend.sessions.flatMap(\.windows)
        guard let target = windows.first(where: { $0.id == shown }) ?? windows.first else {
            host.close()
            return
        }

        shown = target.id
        host.title = target.label
        paneLayout.show(
            layout: target.layout,
            panes: target.layout.leaves.reduce(into: [:]) { panes, block in
                panes[block] = registry.pane(for: block)
            }
        )
        if let focused = target.focusedBlock {
            paneLayout.focus(focused)
        }
    }
}
