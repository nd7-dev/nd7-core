import AppKit

import Nd7CoreModel
import Nd7TerminalSurface

/// The app's window: dark, translucent, and filled by the panes of one of the
/// workspace's windows. The titlebar is transparent and the content runs the
/// whole height behind it, so only the traffic lights sit above the panes.
@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate {
    private let panes: PaneLayoutView

    public init(
        backend: any Nd7Backend, showing window: Window, factory: any TerminalSurfaceFactory
    ) {
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        host.title = window.label
        host.titleVisibility = .hidden
        host.titlebarAppearsTransparent = true
        host.appearance = NSAppearance(named: .darkAqua)
        host.center()

        let background = NSVisualEffectView()
        background.material = .underWindowBackground
        background.blendingMode = .behindWindow
        background.state = .active
        host.contentView = background

        // The content runs behind the titlebar, so the panes start below it
        // and keep that much room as the window grows.
        panes = PaneLayoutView(
            frame: host.contentLayoutRect, backend: backend, showing: window, factory: factory
        )
        panes.autoresizingMask = [.width, .height]
        background.addSubview(panes)

        super.init(window: host)
        host.delegate = self

        if let focused = window.focusedBlock {
            panes.focus(focused)
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("MainWindowController is created in code, never from a nib")
    }

    public func windowWillClose(_ notification: Notification) {
        panes.close()
    }
}
