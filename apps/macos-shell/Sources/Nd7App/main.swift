import AppKit
import QuartzCore

import Nd7CoreModel
import Nd7Shell
import Nd7TerminalSurface

// Every benchmark timestamp, including the presented times Core Animation
// reports for a drawable, uses the `CACurrentMediaTime` clock.
let processStartSec = CACurrentMediaTime()
let launchArguments = CommandLine.arguments
let benchMode = BenchMode.parse(arguments: launchArguments)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let processStartSec: CFTimeInterval
    private let arguments: [String]
    private let benchMode: BenchMode?
    private var settings: AppSettings?
    private var controller: MainWindowController?
    private var benchRunner: BenchRunner?

    init(processStartSec: CFTimeInterval, arguments: [String], benchMode: BenchMode?) {
        self.processStartSec = processStartSec
        self.arguments = arguments
        self.benchMode = benchMode
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icon = AimBrand.applicationIcon() {
            NSApp.applicationIconImage = icon
        }

        if let benchMode {
            NSApp.mainMenu = buildMainMenu()
            let runner = BenchRunner(mode: benchMode, processStartSec: processStartSec)
            benchRunner = runner
            runner.start()
            return
        }

        let configURL = AimConfig.resolvePath(arguments: arguments)
        let settings = AppSettings(configURL: configURL, watchConfig: true)
        self.settings = settings
        NSApp.mainMenu = buildMainMenu(keybindings: settings.keybindings)

        let backend = LocalNd7Backend(shellPath: settings.config.terminal.shell)
        backend.closeOnCleanExit = settings.closeOnCleanExit
        if arguments.contains("--seed-demo") {
            backend.seedSampleWorkspace()
        } else {
            let session = backend.createSession(
                label: "Session 1",
                workingDirectory: NSHomeDirectory(),
                program: .shell
            )
            if let firstWindow = backend.sessions.first(where: { $0.id == session })?.windows.first {
                backend.setLabel("Shell", forWindow: firstWindow.id)
            }
        }

        let scrollbackBytes = UInt(max(1024, settings.config.terminal.scrollbackLines) * 1024)
        let factory = Nd7RenderSurfaceFactory(
            fontFamily: settings.fontFamily == "SF Mono" ? nil : settings.fontFamily,
            fontSize: CGFloat(settings.fontSize),
            optionAsAlt: settings.optionAsAlt.renderCode,
            scrollbackBytes: scrollbackBytes
        )

        let controller = MainWindowController(
            backend: backend,
            showing: backend.sessions[0].windows[0].id,
            factory: factory,
            settings: settings
        )
        self.controller = controller
        controller.showWindow(nil)

        // When launched via `swift run` outside `Aim.app`, nothing else brings
        // the window to the front.
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        settings?.stopWatchingConfig()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        settings?.quitOnLastWindowClose ?? true
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate(
    processStartSec: processStartSec,
    arguments: launchArguments,
    benchMode: benchMode
)
app.delegate = delegate
app.run()
