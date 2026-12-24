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

    let firstArg = args.first
    let wantsCLI = firstArg != nil && !Nd7dLocator.isKnownGUIFlag(firstArg!)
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
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let processStartSec: CFTimeInterval
    private let arguments: [String]
    private let benchMode: BenchMode?
    private var settings: AppSettings?
    private var updater: AimUpdater?
    private var backend: (any Nd7Backend)?
    private var daemonBackend: Nd7dBackend?
    private var daemonRunDir: URL?
    private var localFallbackReason: String?
    private var isSwappingBackend = false
    private var isReconnectingToDaemon = false
    private var isAutoProbingDaemon = false
    private let menuBarQueue = DispatchQueue(label: "dev.nd7.aim.menubar-reconcile", qos: .utility)
    private var controller: MainWindowController?
    private var fallbackSettingsController: SettingsWindowController?
    private var fallbackOnboardingController: OnboardingWindowController?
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
            reconcileMenuBarAsync(enabled: settings.showMenuBarIcon, runDir: runDir)
            settings.onMenuBarChanged = { [weak self] enabled in
                self?.reconcileMenuBarAsync(enabled: enabled, runDir: runDir)
            }
        }

        let backend = makeBackend(settings: settings)
        self.backend = backend

        let updater = AimUpdater()
        self.updater = updater

        openMainWindow(presentOnboardingIfNeeded: true)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard benchMode == nil,
              localFallbackReason != nil,
              !isSwappingBackend,
              !isAutoProbingDaemon,
              let runDir = daemonRunDir,
              let local = backend as? LocalNd7Backend,
              local.isUntouchedInitialSession
        else { return }

        isAutoProbingDaemon = true
        let sockPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path
        Task { @MainActor [weak self] in
            let reachable = await Task.detached(priority: .utility) {
                Nd7dLocator.probeVersion(socketPath: sockPath) != nil
            }.value
            guard let self else { return }
            defer { self.isAutoProbingDaemon = false }
            guard reachable,
                  self.localFallbackReason != nil,
                  !self.isSwappingBackend,
                  !self.isReconnectingToDaemon,
                  let currentLocal = self.backend as? LocalNd7Backend,
                  currentLocal.isUntouchedInitialSession
            else { return }
            _ = await self.reconnectToDaemon(requireUntouchedLocal: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard benchMode == nil else { return true }
        if !flag || controller == nil {
            openMainWindow(presentOnboardingIfNeeded: false)
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.willCloseNotification,
            object: nil
        )
        controller = nil
        fallbackSettingsController = nil
        fallbackOnboardingController = nil
        // Flush any debounced UI settings changes to ~/.config/aim/config.toml.
        settings?.persistConfigNow()
        // Disconnect cleanly from aimd WITHOUT killing the daemon or its panes.
        daemonBackend?.disconnect()
        daemonBackend = nil
        (backend as? LocalNd7Backend)?.stopAll()
        backend = nil
        settings?.stopWatchingConfig()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        if isSwappingBackend { return false }
        return settings?.quitOnLastWindowClose ?? true
    }

    // MARK: - App-level menu forwarding

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard benchMode == nil else { return false }
        if menuItem.action == #selector(closePaneAction(_:)) {
            guard let keyWindow = NSApp.keyWindow else { return false }
            return keyWindow.sheetParent != nil || keyWindow.styleMask.contains(.closable)
        }
        switch menuItem.action {
        case #selector(openSettingsAction(_:)),
             #selector(openOnboardingAction(_:)),
             #selector(openConfigFileAction(_:)),
             #selector(reloadConfigAction(_:)),
             #selector(newWindowAction(_:)),
             #selector(newSessionAction(_:)):
            return settings != nil
        default:
            return true
        }
    }

    @objc func showAboutAction(_ sender: Any?) {
        if let controller {
            controller.showAboutAction(sender)
        } else {
            MainWindowController.showAboutPanel()
        }
    }

    @objc func checkForUpdatesAction(_ sender: Any?) {
        if let controller {
            controller.checkForUpdatesAction(sender)
        } else if let updater {
            updater.checkForUpdates()
        } else if let url = URL(string: "https://github.com/nd7-dev/aim/releases") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func openOnboardingAction(_ sender: Any?) {
        if let controller {
            controller.openOnboardingAction(sender)
            return
        }
        guard let settings else { return }
        let onboarding = fallbackOnboardingController ?? OnboardingWindowController(
            settings: settings,
            updater: updater
        )
        fallbackOnboardingController = onboarding
        onboarding.state.refreshScan()
        onboarding.showWindow(nil)
        onboarding.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openSettingsAction(_ sender: Any?) {
        if let controller {
            controller.openSettingsAction(sender)
            return
        }
        guard let settings else { return }
        settings.ensureConfigFileExists()
        let settingsWin = fallbackSettingsController ?? SettingsWindowController(
            settings: settings,
            backend: backend,
            updater: updater,
            onOpenOnboarding: { [weak self] in
                self?.openOnboardingAction(nil)
            }
        )
        fallbackSettingsController = settingsWin
        settingsWin.showWindow(nil)
        settingsWin.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openConfigFileAction(_ sender: Any?) {
        if let controller {
            controller.openConfigFileAction(sender)
        } else {
            settings?.openConfigInEditor()
        }
    }

    @objc func reloadConfigAction(_ sender: Any?) {
        if let controller {
            controller.reloadConfigAction(sender)
        } else {
            settings?.reloadConfig()
        }
    }

    @objc func newWindowAction(_ sender: Any?) {
        if let controller {
            controller.newWindowAction(sender)
            controller.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            openMainWindow(presentOnboardingIfNeeded: false)
        }
    }

    @objc func newSessionAction(_ sender: Any?) {
        if let controller {
            controller.newSessionAction(sender)
            controller.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            openMainWindow(presentOnboardingIfNeeded: false)
            controller?.newSessionAction(sender)
        }
    }

    @objc func closePaneAction(_ sender: Any?) {
        guard let keyWindow = NSApp.keyWindow else { return }
        if let sheetParent = keyWindow.sheetParent {
            sheetParent.endSheet(keyWindow)
        } else if keyWindow.styleMask.contains(.closable) {
            keyWindow.performClose(sender)
        }
    }

    private func closeFallbackUtilityWindows() {
        fallbackSettingsController?.close()
        fallbackSettingsController = nil
        fallbackOnboardingController?.close()
        fallbackOnboardingController = nil
    }

    private func openMainWindow(
        presentOnboardingIfNeeded: Bool,
        preferredFrame: NSRect? = nil
    ) {
        guard let settings, let backend, let updater else { return }

        if let existing = controller {
            if existing.window?.isMiniaturized == true {
                existing.window?.deminiaturize(nil)
            }
            existing.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        closeFallbackUtilityWindows()

        guard let initialWindowID = MainWindowController.resolveInitialWindow(
            in: backend,
            lastActiveWindowID: settings.lastActiveWindowID
        ) else {
            fputs("aim: could not resolve or create an initial window\n", stderr)
            return
        }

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

        let reconnectHandler: (@MainActor () async -> String?)?
        if localFallbackReason != nil {
            reconnectHandler = { [weak self] in
                guard let self else { return "Application is closing" }
                return await self.reconnectToDaemon()
            }
        } else {
            reconnectHandler = nil
        }

        let controller = MainWindowController(
            backend: backend,
            showing: initialWindowID,
            factory: factory,
            settings: settings,
            updater: updater,
            daemonFallbackReason: localFallbackReason,
            onReconnectDaemon: reconnectHandler
        )
        self.controller = controller
        if let window = controller.window {
            window.setFrameAutosaveName("AimMainWindow")
            if let preferredFrame {
                window.setFrame(preferredFrame, display: true)
            }
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.willCloseNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleMainWindowWillClose(_:)),
                name: NSWindow.willCloseNotification,
                object: window
            )
        }
        controller.showWindow(nil)

        if presentOnboardingIfNeeded {
            let forceLocal = arguments.contains("--local") || arguments.contains("--seed-demo")
            if OnboardingState.shouldPresentOnLaunch(isLocalOrDemo: forceLocal) {
                controller.openOnboardingAction(nil)
            }
        }

        // When launched via `swift run` outside `Aim.app`, nothing else brings
        // the window to the front.
        NSApp.activate(ignoringOtherApps: true)
    }

    private func reconnectToDaemon(requireUntouchedLocal: Bool = false) async -> String? {
        guard !isSwappingBackend, !isReconnectingToDaemon else {
            return "Reconnect already in progress"
        }
        guard localFallbackReason != nil, daemonBackend == nil else {
            return nil
        }
        guard let settings, let runDir = daemonRunDir else {
            return "aimd is disabled in --local mode"
        }

        isReconnectingToDaemon = true
        defer { isReconnectingToDaemon = false }

        let autostartError: String? = await Task.detached(priority: .userInitiated) {
            do {
                _ = try Nd7dLocator.ensureDaemonRunning(runDir: runDir)
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        if let autostartError {
            localFallbackReason = autostartError
            return autostartError
        }

        // Re-validate state after suspension: another reconnect may have already
        // swapped backends, or the user may have started typing in the local
        // fallback shell while an automatic activation probe was in flight.
        guard localFallbackReason != nil, daemonBackend == nil else {
            return nil
        }
        if requireUntouchedLocal {
            guard let currentLocal = backend as? LocalNd7Backend,
                  currentLocal.isUntouchedInitialSession
            else {
                return nil
            }
        }

        do {
            let daemon = try Nd7dBackend(
                runDir: runDir,
                shellPath: settings.config.terminal.shell,
                autostart: false
            )
            daemon.closeOnCleanExit = settings.closeOnCleanExit
            daemon.sandboxConfig = settings.sandboxConfig

            let savedFrame = controller?.window?.frame
            let previousLocal = backend as? LocalNd7Backend
            let previousController = controller

            isSwappingBackend = true
            defer { isSwappingBackend = false }

            self.daemonBackend?.disconnect()
            self.daemonBackend = daemon
            self.backend = daemon
            self.localFallbackReason = nil
            self.controller = nil

            closeFallbackUtilityWindows()
            previousController?.close()
            previousLocal?.stopAll()

            openMainWindow(presentOnboardingIfNeeded: false, preferredFrame: savedFrame)
            reconcileMenuBarAsync(enabled: settings.showMenuBarIcon, runDir: runDir)
            return nil
        } catch {
            let message = error.localizedDescription
            localFallbackReason = message
            return message
        }
    }

    @objc private func handleMainWindowWillClose(_ notification: Notification) {
        guard let closedWindow = notification.object as? NSWindow else { return }
        if controller?.window === closedWindow {
            controller = nil
        }
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.willCloseNotification,
            object: closedWindow
        )
    }

    private func reconcileMenuBarAsync(enabled: Bool, runDir: URL) {
        menuBarQueue.async {
            AimMenuBarLauncher.reconcile(enabled: enabled, runDir: runDir)
        }
    }

    private func makeBackend(settings: AppSettings) -> any Nd7Backend {
        let forceLocal = arguments.contains("--local") || arguments.contains("--seed-demo")
        if !forceLocal {
            let runDir = Nd7dLocator.resolveRunDir(arguments: arguments)
            self.daemonRunDir = runDir
            do {
                let daemon = try Nd7dBackend(
                    runDir: runDir,
                    shellPath: settings.config.terminal.shell,
                    autostart: true
                )
                daemon.closeOnCleanExit = settings.closeOnCleanExit
                daemon.sandboxConfig = settings.sandboxConfig
                self.daemonBackend = daemon
                self.localFallbackReason = nil
                return daemon
            } catch {
                self.localFallbackReason = error.localizedDescription
                fputs(
                    "aim: could not connect to aimd (\(error.localizedDescription)); falling back to --local\n",
                    stderr
                )
            }
        } else {
            self.daemonRunDir = nil
            self.localFallbackReason = nil
        }

        let local = LocalNd7Backend(shellPath: settings.config.terminal.shell)
        local.closeOnCleanExit = settings.closeOnCleanExit
        if arguments.contains("--seed-demo") {
            local.seedSampleWorkspace()
        }
        return local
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
