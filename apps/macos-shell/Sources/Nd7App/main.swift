import AppKit

import Nd7CoreModel
import Nd7Shell
import Nd7TerminalSurface

let app = NSApplication.shared
app.setActivationPolicy(.regular)

let backend = LocalNd7Backend()
backend.seedSampleWorkspace()

let controller = MainWindowController(
    backend: backend,
    showing: backend.sessions[0].windows[0],
    factory: Nd7RenderSurfaceFactory()
)
controller.showWindow(nil)

// The executable has no bundle around it, so nothing else brings it to the
// front: without this the window opens behind whatever the user was in and
// the keyboard never reaches a terminal.
app.activate(ignoringOtherApps: true)
app.run()
