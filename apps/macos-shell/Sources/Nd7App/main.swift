import AppKit
import Darwin
import QuartzCore

import Nd7CoreModel
import Nd7Shell
import Nd7TerminalSurface

/// If the macOS GUI binary (`Aim.app/Contents/MacOS/Aim`) is ever invoked from a
/// shell with CLI subcommand arguments (e.g. via APFS case-insensitive `aim ls`),
/// immediately `execv` the bundled `Contents/Resources/bin/aim` CLI binary before
/// touching AppKit/WindowServer so it never spawns a nested GUI or freezes.
private func delegateToAimCLIIfNeeded(arguments: [String]) {
    let args = Array(arguments.dropFirst())
    let isKnownGUIFlag: (String) -> Bool = { arg in
        arg == "--config"
            || arg == "--run-dir"
            || arg == "--local"
            || arg == "--seed-demo"
            || arg.hasPrefix("--bench")
            || arg.hasPrefix("-psn_")
            || arg.hasPrefix("-Apple")
            || arg.hasPrefix("-NS")
            || arg.hasPrefix("-com.apple.")
    }

    let firstArg = args.first
    let wantsCLI = firstArg != nil && !isKnownGUIFlag(firstArg!)
    let insideSandboxedBlock = ProcessInfo.processInfo.environment["ND7_BLOCK"] != nil
        && !args.contains("--local")
        && !args.contains(where: { $0.hasPrefix("--bench") })

    guard wantsCLI || insideSandboxedBlock else { return }

    let exeURL = URL(fileURLWithPath: arguments[0]).resolvingSymlinksInPath()
    let candidates = [
        Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/bin/aim"),
        exeURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/bin/aim"),
        exeURL.deletingLastPathComponent().appendingPathComponent("aim"),
    ]
    for candidate in candidates where candidate.standardizedFileURL != exeURL.standardizedFileURL
        && FileManager.default.isExecutableFile(atPath: candidate.path)
    {
        let argvStrings = ["aim"] + args
        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        execv(candidate.path, &cArgs)
        cArgs.forEach { free($0) }
    }

    if insideSandboxedBlock && !wantsCLI {
        fputs(
            "aim: already running inside an Aim session; run `aim --help` for CLI commands\n",
            stderr
        )
    } else {
        fputs(
            "aim: CLI binary not found inside Aim.app (expected Contents/Resources/bin/aim)\n",
            stderr
        )
    }
    exit(2)
}

let launchArguments = CommandLine.arguments
delegateToAimCLIIfNeeded(arguments: launchArguments)

// Every benchmark timestamp, including the presented times Core Animation
// reports for a drawable, uses the `CACurrentMediaTime` clock.
let processStartSec = CACurrentMediaTime()
let benchMode = BenchMode.parse(arguments: launchArguments)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let processStartSec: CFTimeInterval
    private let arguments: [String]
    private let benchMode: BenchMode?
    private var settings: AppSettings?
    private var updater: AimUpdater?
    private var daemonBackend: Nd7dBackend?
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

        let runDir = Nd7dLocator.resolveRunDir(arguments: arguments)
        let forceLocal = arguments.contains("--local") || arguments.contains("--seed-demo")
        if !forceLocal {
            AimMenuBarLauncher.reconcile(enabled: settings.showMenuBarIcon, runDir: runDir)
            settings.onMenuBarChanged = { enabled in
                AimMenuBarLauncher.reconcile(enabled: enabled, runDir: runDir)
            }
        }

        let backend = makeBackend(settings: settings)
        let initialWindowID = resolveInitialWindow(in: backend, settings: settings)

        let scrollbackBytes = UInt(max(1024, settings.config.terminal.scrollbackLines) * 1024)
        let factory = Nd7RenderSurfaceFactory(
            fontFamily: settings.fontFamily == "SF Mono" ? nil : settings.fontFamily,
            fontSize: CGFloat(settings.fontSize),
            optionAsAlt: settings.optionAsAlt.renderCode,
            macosEditingShortcuts: settings.macosEditingShortcuts,
            backgroundOpacity: settings.opacity,
            scrollbackBytes: scrollbackBytes,
            suppressFeedAnswerback: backend is Nd7dBackend
        )

        let updater = AimUpdater()
        self.updater = updater

        let controller = MainWindowController(
            backend: backend,
            showing: initialWindowID,
            factory: factory,
            settings: settings,
            updater: updater
        )
        self.controller = controller
        controller.window?.setFrameAutosaveName("AimMainWindow")
        controller.showWindow(nil)

        if OnboardingState.shouldPresentOnLaunch(isLocalOrDemo: forceLocal) {
            controller.openOnboardingAction(nil)
        }

        // When launched via `swift run` outside `Aim.app`, nothing else brings
        // the window to the front.
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Flush any debounced UI settings changes to ~/.config/aim/config.toml.
        settings?.persistConfigNow()
        // Disconnect cleanly from aimd WITHOUT killing the daemon or its panes.
        daemonBackend?.disconnect()
        daemonBackend = nil
        settings?.stopWatchingConfig()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        settings?.quitOnLastWindowClose ?? true
    }

    private func makeBackend(settings: AppSettings) -> any Nd7Backend {
        let forceLocal = arguments.contains("--local") || arguments.contains("--seed-demo")
        if !forceLocal {
            let runDir = Nd7dLocator.resolveRunDir(arguments: arguments)
            do {
                let daemon = try Nd7dBackend(
                    runDir: runDir,
                    shellPath: settings.config.terminal.shell,
                    autostart: true
                )
                daemon.closeOnCleanExit = settings.closeOnCleanExit
                daemon.sandboxConfig = settings.sandboxConfig
                self.daemonBackend = daemon
                return daemon
            } catch {
                fputs(
                    "aim: could not connect to aimd (\(error.localizedDescription)); falling back to --local\n",
                    stderr
                )
            }
        }

        let local = LocalNd7Backend(shellPath: settings.config.terminal.shell)
        local.closeOnCleanExit = settings.closeOnCleanExit
        if arguments.contains("--seed-demo") {
            local.seedSampleWorkspace()
        }
        return local
    }

    private func resolveInitialWindow(
        in backend: any Nd7Backend,
        settings: AppSettings
    ) -> WindowID {
        if let savedRaw = settings.lastActiveWindowID,
           !savedRaw.isEmpty,
           let savedWin = backend.sessions
               .flatMap(\.windows)
               .first(where: { $0.id.rawValue == savedRaw })
        {
            return savedWin.id
        }
        if let existing = backend.sessions.first?.windows.first {
            return existing.id
        }
        let session = backend.createSession(
            label: "Session 1",
            workingDirectory: NSHomeDirectory(),
            program: .shell
        )
        if let firstWindow = backend.sessions.first(where: { $0.id == session })?.windows.first {
            return firstWindow.id
        }
        return backend.sessions[0].windows[0].id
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
