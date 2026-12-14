import AppKit

import Nd7CoreModel
import Nd7Shell
import Nd7TerminalSurface

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: MainWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMainMenu()

        let backend = LocalNd7Backend()
        backend.seedSampleWorkspace()

        let controller = MainWindowController(
            backend: backend,
            showing: backend.sessions[0].windows[0].id,
            factory: Nd7RenderSurfaceFactory()
        )
        self.controller = controller
        controller.showWindow(nil)

        // The executable has no bundle around it, so nothing else brings it to
        // the front: without this the window opens behind whatever the user was
        // in and the keyboard never reaches a terminal.
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
