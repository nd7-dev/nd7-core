import AppKit
import QuartzCore

import Nd7CoreModel
import Nd7Shell
import Nd7TerminalSurface

// Every benchmark timestamp, including the presented times Core Animation
// reports for a drawable, uses the `CACurrentMediaTime` clock.
let processStartSec = CACurrentMediaTime()
let benchMode = BenchMode.parse(arguments: CommandLine.arguments)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let processStartSec: CFTimeInterval
    private let benchMode: BenchMode?
    private var controller: MainWindowController?
    private var benchRunner: BenchRunner?

    init(processStartSec: CFTimeInterval, benchMode: BenchMode?) {
        self.processStartSec = processStartSec
        self.benchMode = benchMode
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMainMenu()

        if let benchMode {
            let runner = BenchRunner(mode: benchMode, processStartSec: processStartSec)
            benchRunner = runner
            runner.start()
            return
        }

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
let delegate = AppDelegate(processStartSec: processStartSec, benchMode: benchMode)
app.delegate = delegate
app.run()
