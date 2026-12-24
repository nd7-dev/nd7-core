import AppKit
import Foundation
import Testing

import Nd7CoreModel
import Nd7Shell
import Nd7TerminalSurface

/// A surface that draws nothing, one per block.
@MainActor
private final class FakeSurface: TerminalSurface {
    let view = NSView()
    weak var delegate: (any TerminalSurfaceDelegate)?
    var searchQueries: [String] = []
    var clearSearchCount = 0

    func feed(_ vtBytes: Data) {}
    func resize(pixelSize: CGSize, scale: CGFloat) {}
    func setFocus(_ focused: Bool) {}
    func applyAppearance(_ appearance: TerminalAppearance) {}
    func search(query: String, caseSensitive: Bool) -> (total: Int, current: Int) {
        searchQueries.append(query)
        return query.isEmpty ? (0, 0) : (2, 1)
    }
    func clearSearch() {
        clearSearchCount += 1
    }
}

@MainActor
private final class FakeSurfaceFactory: TerminalSurfaceFactory {
    var surfacesByBlock: [String: FakeSurface] = [:]

    func makeSurface(blockID: String, workingDirectory: String) -> any TerminalSurface {
        let surface = FakeSurface()
        surfacesByBlock[blockID] = surface
        return surface
    }
}

/// The window following the workspace: which window it shows, what the panes
/// are, and what it is called.
@MainActor
struct MainWindowControllerTests {
    @MainActor
    private struct Shell {
        let backend: LocalNd7Backend
        let controller: MainWindowController
        let factory: FakeSurfaceFactory
        let settings: AppSettings

        var windows: [Window] { backend.sessions.flatMap(\.windows) }

        /// The first block of the nth window.
        func block(inWindow index: Int) -> BlockID {
            windows[index].layout.leaves[0]
        }

        /// Closes the window and the shells the panes started.
        func stop() {
            controller.close()
            for block in windows.flatMap(\.layout.leaves) {
                backend.closeBlock(block)
            }
        }
    }

    /// Two windows of one block each, the first of them on screen.
    private func makeShell(
        daemonFallbackReason: String? = nil,
        onReconnectDaemon: (@MainActor () async -> String?)? = nil
    ) -> Shell {
        let backend = LocalNd7Backend(shellPath: "/bin/sh")
        let session = backend.createSession(
            label: "Caffeine", workingDirectory: "/tmp", program: .shell
        )
        backend.newWindow(in: session, label: "Rayan", workingDirectory: "/tmp", program: .shell)
        let suite = "dev.nd7.tests.window.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let missingConfig = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aim-win-test-\(UUID().uuidString)/config.toml")
        let factory = FakeSurfaceFactory()
        let settings = AppSettings(defaults: defaults, configURL: missingConfig, watchConfig: false)
        let controller = MainWindowController(
            backend: backend,
            showing: backend.sessions[0].windows[0].id,
            factory: factory,
            settings: settings,
            daemonFallbackReason: daemonFallbackReason,
            onReconnectDaemon: onReconnectDaemon
        )
        return Shell(backend: backend, controller: controller, factory: factory, settings: settings)
    }

    /// Waits for the window to catch up with the model, and fails the test
    /// when it does not: a change that never arrives must not hang the suite.
    private func waitFor(_ what: String, until ready: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if ready() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out waiting for \(what)")
    }

    @Test func keepsAPaneWhileItsWindowIsAway() {
        let shell = makeShell()
        defer { shell.stop() }
        let block = shell.block(inWindow: 0)
        let pane = shell.controller.registry.panes[block]

        shell.controller.show(shell.windows[1].id)
        #expect(pane?.view.superview == nil)

        shell.controller.show(shell.windows[0].id)
        #expect(shell.controller.registry.panes[block] === pane)
        #expect(pane?.view.superview != nil)
    }

    @Test func dropsThePaneOfAClosedBlock() async throws {
        let shell = makeShell()
        defer { shell.stop() }
        let block = shell.block(inWindow: 0)
        let other = try #require(shell.backend.splitBlock(block, axis: .horizontal))
        await waitFor("the new pane") { shell.controller.registry.panes[other] != nil }

        shell.backend.closeBlock(block)

        await waitFor("the closed block's pane to go") {
            shell.controller.registry.panes[block] == nil
        }
        #expect(shell.controller.registry.panes[other] != nil)
    }

    @Test func showsTheNewPaneOfASplit() async throws {
        let shell = makeShell()
        defer { shell.stop() }

        let spawned = try #require(shell.backend.splitBlock(shell.block(inWindow: 0), axis: .vertical))

        await waitFor("the new pane") { shell.controller.registry.panes[spawned] != nil }
        #expect(shell.controller.registry.panes[spawned]?.view.superview != nil)
    }

    @Test func takesTheTitleOfTheWindowItShows() async {
        let shell = makeShell()
        defer { shell.stop() }
        #expect(shell.controller.window?.title == "Caffeine")

        shell.backend.setLabel("Deeplinking Thread #1", forWindow: shell.windows[0].id)

        await waitFor("the new title") {
            shell.controller.window?.title == "Deeplinking Thread #1"
        }
    }

    @Test func handlesSplitFocusZoomAndCloseActions() {
        let shell = makeShell()
        defer { shell.stop() }
        let original = shell.block(inWindow: 0)

        shell.controller.splitRightAction(nil)
        #expect(shell.windows[0].layout.leaves.count == 2)
        let rightBlock = shell.windows[0].focusedBlock
        #expect(rightBlock != original)

        shell.controller.focusLeftAction(nil)
        #expect(shell.windows[0].focusedBlock == original)

        shell.controller.toggleZoomAction(nil)
        #expect(shell.windows[0].zoomedBlock == original)
        shell.controller.toggleZoomAction(nil)
        #expect(shell.windows[0].zoomedBlock == nil)

        shell.controller.closePaneAction(nil)
        #expect(shell.windows[0].layout.leaves == [rightBlock])
    }

    @Test func installsExpectedMainMenuShortcuts() {
        let menu = buildMainMenu()
        let items = menu.items.compactMap(\.submenu).flatMap(\.items)
        func has(key: String, modifiers: NSEvent.ModifierFlags, action: Selector) -> Bool {
            items.contains {
                $0.keyEquivalent == key
                    && $0.keyEquivalentModifierMask == modifiers
                    && $0.action == action
            }
        }

        #expect(has(key: "t", modifiers: [.command], action: #selector(MainWindowController.newWindowAction(_:))))
        #expect(has(key: "d", modifiers: [.command], action: #selector(MainWindowController.splitRightAction(_:))))
        #expect(has(key: "d", modifiers: [.shift, .command], action: #selector(MainWindowController.splitDownAction(_:))))
        #expect(has(key: "w", modifiers: [.command], action: #selector(MainWindowController.closePaneAction(_:))))
        #expect(has(key: "p", modifiers: [.command], action: #selector(MainWindowController.toggleSwitcherAction(_:))))
        #expect(has(key: "p", modifiers: [.shift, .command], action: #selector(MainWindowController.toggleQuickActionsAction(_:))))
        #expect(has(key: "k", modifiers: [.command], action: #selector(MainWindowController.clearTerminalAction(_:))))
        #expect(has(key: "f", modifiers: [.command], action: #selector(MainWindowController.openFindAction(_:))))
        #expect(has(key: ".", modifiers: [.command], action: #selector(MainWindowController.toggleActivityInboxAction(_:))))
        #expect(has(key: ".", modifiers: [.option, .command], action: #selector(MainWindowController.jumpNextAttentionAction(_:))))
        #expect(has(key: "[", modifiers: [.option, .command], action: #selector(MainWindowController.navigateBackAction(_:))))
        #expect(has(key: "]", modifiers: [.option, .command], action: #selector(MainWindowController.navigateForwardAction(_:))))
        #expect(has(key: "1", modifiers: [.command], action: #selector(MainWindowController.selectWindow1Action(_:))))
        #expect(has(key: ",", modifiers: [.command], action: #selector(MainWindowController.openSettingsAction(_:))))
        #expect(has(key: "+", modifiers: [.command], action: #selector(MainWindowController.increaseFontSizeAction(_:))))
        #expect(has(key: "\r", modifiers: [.shift, .command], action: #selector(MainWindowController.toggleZoomAction(_:))))
        #expect(has(
            key: String(UnicodeScalar(NSEvent.SpecialKey.leftArrow.rawValue)!),
            modifiers: [.option, .command],
            action: #selector(MainWindowController.focusLeftAction(_:))
        ))
        #expect(has(key: "z", modifiers: [.command], action: Selector(("undo:"))))
        #expect(has(key: "z", modifiers: [.shift, .command], action: Selector(("redo:"))))
        #expect(has(key: "x", modifiers: [.command], action: #selector(NSText.cut(_:))))
    }

    @Test func auxiliaryWindowsRespondToClosePaneAction() {
        let suite = "aim.test.auxclose.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-auxclose-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = AppSettings(
            defaults: defaults,
            configURL: tempDir.appendingPathComponent("config.toml"),
            watchConfig: false
        )
        let settingsWC = SettingsWindowController(settings: settings)
        let onboardingWC = OnboardingWindowController(
            settings: settings,
            state: OnboardingState(homeDirectory: tempDir, bundleURL: tempDir),
            defaults: defaults
        )
        #expect(settingsWC.responds(to: #selector(MainWindowController.closePaneAction(_:))))
        #expect(onboardingWC.responds(to: #selector(MainWindowController.closePaneAction(_:))))
        settingsWC.close()
        onboardingWC.close()
    }

    @Test func navigatesBackForwardAndSelectsWindowsByNumber() {
        let shell = makeShell()
        defer { shell.stop() }
        let first = shell.windows[0].id
        let second = shell.windows[1].id
        guard let third = shell.backend.newWindow(
            in: shell.backend.sessions[0].id,
            label: "Third",
            workingDirectory: NSHomeDirectory(),
            program: .shell
        ) else {
            Issue.record("expected third window")
            return
        }

        // Start on first, navigate to second, then third.
        shell.controller.show(second)
        shell.controller.show(third)
        #expect(shell.controller.window?.title == "Third")

        // Back -> second, Back -> first.
        shell.controller.navigateBackAction(nil)
        #expect(shell.controller.window?.title == shell.windows[1].label)
        shell.controller.navigateBackAction(nil)
        #expect(shell.controller.window?.title == shell.windows[0].label)

        // Forward -> second -> third.
        shell.controller.navigateForwardAction(nil)
        #expect(shell.controller.window?.title == shell.windows[1].label)
        shell.controller.navigateForwardAction(nil)
        #expect(shell.controller.window?.title == "Third")

        // ⌘1 -> first, ⌘2 -> second, ⌘3 -> third.
        shell.controller.selectWindow1Action(nil)
        #expect(shell.controller.window?.title == shell.windows[0].label)
        shell.controller.selectWindow2Action(nil)
        #expect(shell.controller.window?.title == shell.windows[1].label)
        shell.controller.selectWindow3Action(nil)
        #expect(shell.controller.window?.title == "Third")

        // Toggle Activity Inbox via ⌘.
        #expect(shell.controller.sidebarState.mode == .sessions)
        shell.controller.toggleActivityInboxAction(nil)
        #expect(shell.controller.sidebarState.mode == .activity)
        shell.controller.toggleActivityInboxAction(nil)
        #expect(shell.controller.sidebarState.mode == .sessions)
        _ = first
    }

    @Test func togglesTheWindowSwitcherOverlay() {
        let shell = makeShell()
        defer { shell.stop() }
        #expect(!shell.controller.isSwitcherVisible)

        shell.controller.toggleSwitcherAction(nil)
        #expect(shell.controller.isSwitcherVisible)

        shell.controller.toggleSwitcherAction(nil)
        #expect(!shell.controller.isSwitcherVisible)
    }

    @Test func commandPaletteGuardsTerminalShortcutsAndDismissesOnCloseOrWindowSwitch() throws {
        let shell = makeShell()
        defer { shell.stop() }
        let initialBlockCount = shell.windows[0].layout.leaves.count
        let initialWindowCount = shell.windows.count

        shell.controller.toggleSwitcherAction(nil)
        #expect(shell.controller.isCommandPaletteVisible)

        // Pane-mutating actions are blocked while Command Palette is open.
        shell.controller.splitRightAction(nil)
        shell.controller.splitDownAction(nil)
        shell.controller.toggleZoomAction(nil)
        #expect(shell.windows[0].layout.leaves.count == initialBlockCount)
        #expect(shell.windows[0].zoomedBlock == nil)

        // ⌘W dismisses the Command Palette instead of closing the underlying pane.
        shell.controller.closePaneAction(nil)
        #expect(!shell.controller.isCommandPaletteVisible)
        #expect(shell.windows[0].layout.leaves.count == initialBlockCount)
        #expect(shell.windows.count == initialWindowCount)

        // ⇧⌘W also dismisses the Command Palette instead of closing the window.
        shell.controller.toggleQuickActionsAction(nil)
        #expect(shell.controller.isCommandPaletteVisible)
        shell.controller.closeWindowAction(nil)
        #expect(!shell.controller.isCommandPaletteVisible)
        #expect(shell.windows.count == initialWindowCount)

        // Switching windows via show(_:) dismisses the Command Palette cleanly.
        shell.controller.toggleSwitcherAction(nil)
        #expect(shell.controller.isCommandPaletteVisible)
        shell.controller.show(shell.windows[1].id)
        #expect(!shell.controller.isCommandPaletteVisible)
    }

    @Test func nonCommandSwitcherKeybindingTogglesPaletteClosed() throws {
        let shell = makeShell()
        defer { shell.stop() }
        let window = try #require(shell.controller.window)
        window.orderFront(nil)

        shell.settings.keybindings["switcher"] = "ctrl+p"
        let ctrlP = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.control],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{10}",
            charactersIgnoringModifiers: "p",
            isARepeat: false,
            keyCode: 35
        ))

        window.sendEvent(ctrlP)
        #expect(shell.controller.isSwitcherVisible)

        // Pressing the same non-Command `switcher` binding again must toggle the palette closed.
        window.sendEvent(ctrlP)
        #expect(!shell.controller.isSwitcherVisible)
    }

    @Test func closingMainWindowClosesOwnedSettingsAndOnboardingWindows() throws {
        let shell = makeShell()
        defer { shell.stop() }
        let window = try #require(shell.controller.window)

        shell.controller.openSettingsAction(nil)
        shell.controller.openOnboardingAction(nil)
        #expect(shell.controller.isSettingsWindowVisible)
        #expect(shell.controller.isOnboardingWindowVisible)

        shell.controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        #expect(!shell.controller.isSettingsWindowVisible)
        #expect(!shell.controller.isOnboardingWindowVisible)
    }

    @Test func supportsFullscreenAndResizesBothWidthAndHeightFreely() throws {
        let shell = makeShell()
        defer { shell.stop() }
        let window = try #require(shell.controller.window)

        window.orderFront(nil)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.layoutIfNeeded()

        #expect(window.collectionBehavior.contains(.fullScreenPrimary))
        let fallback = NSRect(x: 0, y: 0, width: 800, height: 600)
        let standard = shell.controller.windowWillUseStandardFrame(window, defaultFrame: fallback)
        #expect(standard.width >= 640)
        #expect(standard.height >= 420)

        // Resize larger than the default 1120x700 in both dimensions.
        window.setFrame(NSRect(x: 0, y: 0, width: 1400, height: 960), display: true)
        window.layoutIfNeeded()
        #expect(abs(window.frame.width - 1400) < 2)
        #expect(abs(window.frame.height - 960) < 2)

        // Resize smaller in both dimensions.
        window.setFrame(NSRect(x: 0, y: 0, width: 900, height: 520), display: true)
        window.layoutIfNeeded()
        #expect(abs(window.frame.width - 900) < 2)
        #expect(abs(window.frame.height - 520) < 2)

        // Zooming expands to the full visible screen frame vertically as well.
        window.zoom(nil)
        window.layoutIfNeeded()
        #expect(abs(window.frame.width - standard.width) < 4)
        #expect(abs(window.frame.height - standard.height) < 4)
    }

    @Test func splitsNewWindowsAndNewSessionsInheritWorkingDirectory() throws {
        let shell = makeShell()
        defer { shell.stop() }

        let targetDir = "/private/var/tmp"
        let firstBlock = shell.block(inWindow: 0)
        shell.backend.setWorkingDirectory(targetDir, forBlock: firstBlock)

        // Split inherits the source pane's live working directory.
        shell.controller.splitRightAction(nil)
        let splitBlock = try #require(shell.windows[0].focusedBlock)
        #expect(splitBlock != firstBlock)
        #expect(shell.windows[0].blocks[splitBlock]?.workingDirectory == targetDir)

        // New window inherits the active pane's working directory.
        let beforeWindows = shell.backend.sessions[0].windows.count
        shell.controller.newWindowAction(nil)
        #expect(shell.backend.sessions[0].windows.count == beforeWindows + 1)
        let createdWindow = try #require(shell.backend.sessions[0].windows.last)
        let createdWindowBlock = try #require(createdWindow.layout.leaves.first)
        #expect(createdWindow.blocks[createdWindowBlock]?.workingDirectory == targetDir)

        // New session inherits the active pane's working directory.
        let beforeSessions = shell.backend.sessions.count
        shell.controller.newSessionAction(nil)
        #expect(shell.backend.sessions.count == beforeSessions + 1)
        let createdSession = try #require(shell.backend.sessions.last)
        let createdSessionBlock = try #require(createdSession.windows.first?.layout.leaves.first)
        #expect(createdSession.windows.first?.blocks[createdSessionBlock]?.workingDirectory == targetDir)

        // OSC 7 file:// URI normalization.
        #expect(
            Nd7RenderSurface.normalizeWorkingDirectory("file://MacBook.local/Users/ahmed/My%20Code")
                == "/Users/ahmed/My Code"
        )
        #expect(Nd7RenderSurface.normalizeWorkingDirectory("/tmp/work") == "/tmp/work")
        #expect(Nd7RenderSurface.normalizeWorkingDirectory("relative/path") == nil)
    }

    @Test func backgroundLayoutPreservesActiveFindBarFirstResponder() async throws {
        let shell = makeShell()
        defer { shell.stop() }
        let window = try #require(shell.controller.window)
        window.orderFront(nil)
        window.layoutIfNeeded()

        shell.controller.openFindAction(nil)
        #expect(MainWindowController.isEditingTextInput(in: window))

        // Trigger a background model mutation that schedules `follow()` -> `layOut()`.
        shell.backend.setLabel("Updated Title", forWindow: shell.windows[0].id)
        await waitFor("window title update") { window.title == "Updated Title" }

        #expect(MainWindowController.isEditingTextInput(in: window))
    }

    @Test func windowDidBecomeKeyRefocusesCurrentFocusedSplitPane() async throws {
        let shell = makeShell()
        defer { shell.stop() }
        let window = try #require(shell.controller.window)
        window.orderFront(nil)
        window.layoutIfNeeded()

        let paneA = shell.block(inWindow: 0)
        shell.controller.splitRightAction(nil)
        let paneB = try #require(shell.windows[0].focusedBlock)
        #expect(paneB != paneA)
        await waitFor("split pane B mounted") {
            shell.factory.surfacesByBlock[paneB.rawValue] != nil
        }

        let surfaceA = try #require(shell.factory.surfacesByBlock[paneA.rawValue])
        let surfaceB = try #require(shell.factory.surfacesByBlock[paneB.rawValue])

        // Simulate stale firstResponder on pane A while model focus is on pane B
        // (e.g. pane B became focused while the app was inactive).
        window.makeFirstResponder(surfaceA.view)
        #expect(window.firstResponder === surfaceA.view)

        shell.controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        #expect(window.firstResponder === surfaceB.view)

        // When a text input (such as Find) IS active, windowDidBecomeKey must NOT steal focus.
        shell.controller.openFindAction(nil)
        #expect(MainWindowController.isEditingTextInput(in: window))
        shell.controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        #expect(MainWindowController.isEditingTextInput(in: window))
    }

    @Test func switchingWindowsClearsOpenFindHighlightsOnDepartingSurface() throws {
        let shell = makeShell()
        defer { shell.stop() }
        let firstBlock = shell.block(inWindow: 0)
        let surface = try #require(shell.factory.surfacesByBlock[firstBlock.rawValue])

        shell.controller.openFindAction(nil)
        #expect(surface.clearSearchCount == 0)

        shell.controller.show(shell.windows[1].id)
        #expect(surface.clearSearchCount == 1)
    }

    @Test func windowDidBecomeKeyClearsUnreadSidebarBadgeImmediately() throws {
        let shell = makeShell()
        defer { shell.stop() }
        let window = try #require(shell.controller.window)
        let activeWindowID = shell.windows[0].id
        let activeBlock = shell.block(inWindow: 0)

        // Simulate an unread notification arriving while unfocused.
        shell.controller.notifications.markWindowUnread(activeWindowID, in: shell.backend.sessions)
        shell.controller.sidebarState.unreadWindowIDs = shell.controller.notifications.unreadWindowIDs(
            in: shell.backend.sessions
        )
        #expect(shell.controller.sidebarState.unreadWindowIDs.contains(activeWindowID))

        shell.controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        #expect(!shell.controller.sidebarState.unreadWindowIDs.contains(activeWindowID))
        _ = activeBlock
    }

    @Test func sidebarOrderedWindowsAndFallbackSurviveDuplicateHostNamesAndWindowIDs() {
        let winID = WindowID()
        let block = Block(id: BlockID(), label: "zsh", workingDirectory: "/tmp", program: .shell)
        let win = Window(
            id: winID,
            label: "Remote",
            layout: .leaf(block.id),
            blocks: [block.id: block],
            focusedBlock: block.id
        )
        let remoteSession = Session(id: SessionID(), label: "Session 1", windows: [win], host: "gpu-1")
        let hostA = RemoteHostInfo(name: "gpu-1", sshTarget: "u@gpu-1", state: .connected)
        let hostDup = RemoteHostInfo(name: "gpu-1", sshTarget: "u@gpu-1", state: .connected)

        // Duplicate host entries in `remoteHosts` must not duplicate windows.
        let ordered = sidebarOrderedWindows(sessions: [remoteSession], remoteHosts: [hostA, hostDup])
        #expect(ordered.count == 1)
        #expect(ordered[0].id == winID)

        // Duplicate window IDs passed directly to `fallbackWindowAfterClose` must not trap.
        let closedID = WindowID()
        let fallback = fallbackWindowAfterClose(
            shownID: closedID,
            previousOrder: [winID, closedID],
            currentWindows: [win, win]
        )
        #expect(fallback?.id == winID)
    }

    @Test func resolveInitialWindowScansAllSessionsAndHandlesCreationFailureSafely() {
        let block = Block(id: BlockID(), label: "zsh", workingDirectory: "/tmp", program: .shell)
        let secondSessionWin = Window(
            id: WindowID(),
            label: "Work",
            layout: .leaf(block.id),
            blocks: [block.id: block],
            focusedBlock: block.id
        )
        let emptySession = Session(id: SessionID(), label: "Empty", windows: [])
        let populatedSession = Session(id: SessionID(), label: "Session 2", windows: [secondSessionWin])

        // When the first session has no windows, scans later sessions without creating a new session.
        var createCount = 0
        let foundExisting = MainWindowController.resolveInitialWindow(
            sessions: { [emptySession, populatedSession] },
            lastActiveWindowID: nil,
            createDefaultSession: {
                createCount += 1
                return SessionID()
            }
        )
        #expect(foundExisting == secondSessionWin.id)
        #expect(createCount == 0)

        // Prefers matching lastActiveWindowID across sessions.
        let foundSaved = MainWindowController.resolveInitialWindow(
            sessions: { [emptySession, populatedSession] },
            lastActiveWindowID: secondSessionWin.id.rawValue,
            createDefaultSession: {
                createCount += 1
                return SessionID()
            }
        )
        #expect(foundSaved == secondSessionWin.id)
        #expect(createCount == 0)

        // When empty and session creation succeeds, returns the newly created window.
        var dynamicSessions: [Session] = []
        let createdWinID = WindowID()
        let createdSessionID = SessionID()
        let created = MainWindowController.resolveInitialWindow(
            sessions: { dynamicSessions },
            lastActiveWindowID: nil,
            createDefaultSession: {
                let win = Window(
                    id: createdWinID,
                    label: "Shell",
                    layout: .leaf(block.id),
                    blocks: [block.id: block],
                    focusedBlock: block.id
                )
                dynamicSessions = [Session(id: createdSessionID, label: "Session 1", windows: [win])]
                return createdSessionID
            }
        )
        #expect(created == createdWinID)

        // When empty and session creation fails (sessions stays empty), returns nil without trapping.
        let failed = MainWindowController.resolveInitialWindow(
            sessions: { [] },
            lastActiveWindowID: nil,
            createDefaultSession: { SessionID() }
        )
        #expect(failed == nil)
    }

    @Test func sandboxLauncherOptionBuildsConfiguredLaunchersAndForcesSandboxedSpec() throws {
        let personalClaude = AimConfig.PaneLauncher(
            id: "claudep",
            name: "Claude Personal",
            command: "claude",
            args: ["--model", "sonnet"],
            icon: .claude,
            sandboxed: false,
            env: ["CLAUDE_CONFIG_DIR": "~/.claude-personal"]
        )
        let codex = AimConfig.PaneLauncher(
            id: "codex",
            name: "Codex",
            command: "codex",
            args: [],
            icon: .codex,
            sandboxed: true,
            env: [:]
        )

        let built = SandboxLauncherOption.buildOptions(
            launchers: [personalClaude, codex],
            detectedProgram: .codex
        )
        #expect(built.options.count == 3)
        #expect(built.initialIndex == 1)
        #expect(built.options[0].name == "Claude Personal")
        #expect(built.options[0].envBadge == "CLAUDE_CONFIG_DIR")
        #expect(built.options[2] == SandboxLauncherOption.sandboxedShell)

        // Even when a launcher config sets sandboxed = false, the sandbox
        // launcher picker must force sandboxed = true on the new window.
        let forcedSpec = built.options[0].toForcedSandboxedLaunchSpec(homeDirectory: "/Users/test")
        #expect(forcedSpec.sandboxed == true)
        #expect(forcedSpec.argv == ["claude", "--model", "sonnet"])
        #expect(forcedSpec.env["CLAUDE_CONFIG_DIR"] == "/Users/test/.claude-personal")
        #expect(forcedSpec.program == ProgramKind.claude)

        let shellSpec = SandboxLauncherOption.sandboxedShell.toForcedSandboxedLaunchSpec()
        #expect(shellSpec.sandboxed == true)
        #expect(shellSpec.argv == nil)
        #expect(shellSpec.program == ProgramKind.shell)

        // Sandboxed Codex automatically adds --no-daemon so Seatbelt doesn't
        // fail on setuid /bin/ps or attach to an unsandboxed shared daemon.
        let codexSpec = built.options[1].toForcedSandboxedLaunchSpec()
        #expect(codexSpec.sandboxed == true)
        #expect(codexSpec.argv == ["codex", "--no-daemon"])
        #expect(built.options[1].subtitle == "codex --no-daemon")

        // Unsandboxed Codex leaves argv untouched, and explicit --no-daemon is not duplicated.
        let unsandboxedCodex = AimConfig.PaneLauncher(
            id: "codex-raw",
            name: "Codex Raw",
            command: "codex",
            args: ["-m", "o3"],
            icon: .codex,
            sandboxed: false
        )
        #expect(unsandboxedCodex.toLaunchSpec().argv == ["codex", "-m", "o3"])
        #expect(unsandboxedCodex.toLaunchSpec(sandboxedOverride: true).argv == ["codex", "--no-daemon", "-m", "o3"])
        #expect(
            AimConfig.PaneLauncher.sandboxNormalizedArgv(["codex", "--no-daemon", "-m", "o3"], sandboxed: true)
                == ["codex", "--no-daemon", "-m", "o3"]
        )
    }

    @Test func sandboxLauncherOpensInSameSessionAndHonorsHandoffConfig() async throws {
        // 1. Dismissing the launcher leaves sessions/windows untouched.
        do {
            let shell = makeShell()
            defer { shell.stop() }
            let sourceBlock = shell.block(inWindow: 0)
            let initialCount = shell.windows.count

            shell.controller.presentSandboxLauncher(for: sourceBlock)
            #expect(shell.controller.isSandboxLauncherVisible)

            shell.controller.dismissSandboxLauncher()
            #expect(!shell.controller.isSandboxLauncherVisible)
            #expect(shell.windows.count == initialCount)
        }

        // 2. Handoff = .ask keeps previous unsandboxed window open and arms the banner.
        do {
            let shell = makeShell()
            defer { shell.stop() }
            shell.settings.sandboxConfig.unsandboxedHandoff = .ask
            let sessionID = shell.backend.sessions[0].id
            let sourceWindowID = shell.windows[0].id
            let sourceBlock = shell.block(inWindow: 0)
            let initialSessionCount = shell.backend.sessions.count
            let initialWindowCount = shell.backend.sessions[0].windows.count

            shell.controller.presentSandboxLauncher(for: sourceBlock)
            #expect(shell.controller.isSandboxLauncherVisible)

            shell.controller.completeSandboxLauncher(with: .sandboxedShell)
            #expect(!shell.controller.isSandboxLauncherVisible)
            #expect(shell.backend.sessions.count == initialSessionCount)
            #expect(shell.backend.sessions[0].id == sessionID)
            #expect(shell.backend.sessions[0].windows.count == initialWindowCount + 1)

            let newWindow = try #require(shell.backend.sessions[0].windows.last)
            #expect(newWindow.id != sourceWindowID)
            #expect(shell.backend.sessions[0].windows.contains { $0.id == sourceWindowID })
            #expect(shell.controller.hasPendingCloseUnsandboxedPrompt(for: newWindow.id))
        }

        // 3. Handoff = .close automatically closes the previous unsandboxed window.
        do {
            let shell = makeShell()
            defer { shell.stop() }
            shell.settings.sandboxConfig.unsandboxedHandoff = .close
            let sourceWindowID = shell.windows[0].id
            let sourceBlock = shell.block(inWindow: 0)
            let initialWindowCount = shell.backend.sessions[0].windows.count

            shell.controller.presentSandboxLauncher(for: sourceBlock)
            shell.controller.completeSandboxLauncher(with: .sandboxedShell)

            #expect(!shell.controller.isSandboxLauncherVisible)
            #expect(shell.backend.sessions[0].windows.count == initialWindowCount)
            #expect(!shell.backend.sessions[0].windows.contains { $0.id == sourceWindowID })
            let newWindow = try #require(shell.backend.sessions[0].windows.last)
            #expect(!shell.controller.hasPendingCloseUnsandboxedPrompt(for: newWindow.id))
        }

        // 4. Handoff = .keep leaves the previous window open with no prompt banner.
        do {
            let shell = makeShell()
            defer { shell.stop() }
            shell.settings.sandboxConfig.unsandboxedHandoff = .keep
            let sourceWindowID = shell.windows[0].id
            let sourceBlock = shell.block(inWindow: 0)
            let initialWindowCount = shell.backend.sessions[0].windows.count

            shell.controller.presentSandboxLauncher(for: sourceBlock)
            shell.controller.completeSandboxLauncher(with: .sandboxedShell)

            #expect(!shell.controller.isSandboxLauncherVisible)
            #expect(shell.backend.sessions[0].windows.count == initialWindowCount + 1)
            #expect(shell.backend.sessions[0].windows.contains { $0.id == sourceWindowID })
            let newWindow = try #require(shell.backend.sessions[0].windows.last)
            #expect(!shell.controller.hasPendingCloseUnsandboxedPrompt(for: newWindow.id))
        }
    }

    @Test func splitPaneSandboxHandoffClosesOnlyPromotedPaneAndPreservesSiblings() async throws {
        // 1. Auto-close (.close) on a split window closes ONLY the promoted pane.
        do {
            let shell = makeShell()
            defer { shell.stop() }
            shell.settings.sandboxConfig.unsandboxedHandoff = .close
            let sourceWindowID = shell.windows[0].id
            let paneA = shell.block(inWindow: 0)
            let paneB = try #require(shell.backend.splitBlock(paneA, axis: .horizontal))
            #expect(shell.windows[0].layout.leaves.count == 2)

            shell.controller.presentSandboxLauncher(for: paneA)
            shell.controller.completeSandboxLauncher(with: .sandboxedShell)

            // Source window must still exist with only sibling paneB intact.
            let remainingSource = try #require(
                shell.backend.sessions[0].windows.first { $0.id == sourceWindowID }
            )
            #expect(remainingSource.blocks[paneA] == nil)
            #expect(remainingSource.blocks[paneB] != nil)
            #expect(remainingSource.layout.leaves == [paneB])
        }

        // 2. Ask (.ask) on a split window closes ONLY the promoted pane when confirmed.
        do {
            let shell = makeShell()
            defer { shell.stop() }
            shell.settings.sandboxConfig.unsandboxedHandoff = .ask
            let sourceWindowID = shell.windows[0].id
            let paneA = shell.block(inWindow: 0)
            let paneB = try #require(shell.backend.splitBlock(paneA, axis: .horizontal))

            shell.controller.presentSandboxLauncher(for: paneA)
            shell.controller.completeSandboxLauncher(with: .sandboxedShell)

            let newWindow = try #require(shell.backend.sessions[0].windows.last)
            #expect(shell.controller.hasPendingCloseUnsandboxedPrompt(for: newWindow.id))

            shell.controller.closePreviousUnsandboxedBlock(paneA)
            #expect(!shell.controller.hasPendingCloseUnsandboxedPrompt(for: newWindow.id))

            let remainingSource = try #require(
                shell.backend.sessions[0].windows.first { $0.id == sourceWindowID }
            )
            #expect(remainingSource.blocks[paneA] == nil)
            #expect(remainingSource.blocks[paneB] != nil)
            #expect(remainingSource.layout.leaves == [paneB])
        }
    }

    @Test func openUnsandboxedShellOpensFreshPlainShellInSameDirWithoutAgent() throws {
        let shell = makeShell()
        defer { shell.stop() }
        let sessionID = shell.backend.sessions[0].id
        let sourceWindowID = shell.windows[0].id
        let sourceBlock = shell.block(inWindow: 0)
        let sourceDir = shell.windows[0].blocks[sourceBlock]?.workingDirectory ?? "/tmp"
        let initialWindowCount = shell.backend.sessions[0].windows.count

        let newWindowID = try #require(shell.controller.openUnsandboxedShellWindow(from: sourceBlock))
        #expect(newWindowID != sourceWindowID)
        #expect(shell.backend.sessions[0].id == sessionID)
        #expect(shell.backend.sessions[0].windows.count == initialWindowCount + 1)

        // Source window & pane remain intact.
        #expect(shell.backend.sessions[0].windows.contains { $0.id == sourceWindowID })

        // New window runs a plain unsandboxed shell in the same working directory (no agent).
        let newWindow = try #require(shell.backend.sessions[0].windows.first { $0.id == newWindowID })
        let newBlockID = try #require(newWindow.layout.leaves.first)
        let newBlock = try #require(newWindow.blocks[newBlockID])
        #expect(newBlock.program == ProgramKind.shell)
        #expect(!newBlock.sandbox.sandboxed)
        #expect(newBlock.workingDirectory == sourceDir)
    }

    @Test func closePaneAndCloseWindowDismissSandboxLauncherWithoutKillingHiddenPane() {
        let shell = makeShell()
        defer { shell.stop() }
        let sourceBlock = shell.block(inWindow: 0)
        let initialWindowCount = shell.windows.count

        // Cmd+W while SandboxLauncherStageView is open must dismiss the launcher,
        // NOT kill the hidden pane behind it.
        shell.controller.presentSandboxLauncher(for: sourceBlock)
        #expect(shell.controller.isSandboxLauncherVisible)
        shell.controller.closePaneAction(nil)
        #expect(!shell.controller.isSandboxLauncherVisible)
        #expect(shell.windows.count == initialWindowCount)
        #expect(shell.windows[0].blocks[sourceBlock] != nil)

        // Same for closeWindowAction and splitRightAction (must not mutate hidden pane).
        shell.controller.presentSandboxLauncher(for: sourceBlock)
        shell.controller.splitRightAction(nil)
        #expect(shell.windows[0].layout.leaves.count == 1)
        shell.controller.closeWindowAction(nil)
        #expect(!shell.controller.isSandboxLauncherVisible)
        #expect(shell.windows.count == initialWindowCount)
    }

    @Test func localFallbackBannerVisibilityDismissAndReconnectFlow() async {
        // Explicit --local mode (no fallback reason) keeps the warning banner hidden.
        let normalShell = makeShell()
        defer { normalShell.stop() }
        #expect(!normalShell.controller.isLocalFallbackBannerVisible)

        // Unintentional daemon fallback displays the banner and invokes reconnect.
        var attempts = 0
        let fallbackShell = makeShell(
            daemonFallbackReason: "timed out waiting for aimd",
            onReconnectDaemon: {
                attempts += 1
                return attempts == 1 ? "still offline" : nil
            }
        )
        defer { fallbackShell.stop() }
        #expect(fallbackShell.controller.isLocalFallbackBannerVisible)

        // First attempt fails -> banner stays visible for retry.
        fallbackShell.controller.reconnectToDaemonAction(nil)
        await waitFor("first reconnect attempt") { attempts == 1 }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(fallbackShell.controller.isLocalFallbackBannerVisible)

        // Second attempt succeeds -> banner hides.
        fallbackShell.controller.reconnectToDaemonAction(nil)
        await waitFor("banner to hide after reconnect") {
            attempts == 2 && !fallbackShell.controller.isLocalFallbackBannerVisible
        }

        // Manual dismissal hides the banner cleanly.
        let dismissibleShell = makeShell(daemonFallbackReason: "socket refused")
        defer { dismissibleShell.stop() }
        #expect(dismissibleShell.controller.isLocalFallbackBannerVisible)
        dismissibleShell.controller.dismissLocalFallbackBanner()
        #expect(!dismissibleShell.controller.isLocalFallbackBannerVisible)
    }

    private nonisolated static func serveMockDisconnectedDaemon(
        _ conn: Int32,
        holdEventStream: DispatchSemaphore?
    ) {
        while let reqData = try? Nd7dWire.readControlFrame(fd: conn) {
            guard let obj = try? JSONSerialization.jsonObject(with: reqData) as? [String: Any],
                  let id = obj["id"] as? Int,
                  let method = obj["method"] as? String
            else { break }
            let reply: String
            switch method {
            case "server.version":
                reply = #"{"id":\#(id),"result":{"version":"0.1.0-mock","protocol_version":1,"pid":4242}}"#
            case "session.attach":
                reply = #"{"id":\#(id),"result":{"subscribed":true,"current_seq":1}}"#
                try? Nd7dWire.writeControlFrame(fd: conn, payload: Data(reply.utf8))
                if let holdEventStream {
                    _ = holdEventStream.wait(timeout: .now() + 5)
                }
                Darwin.close(conn)
                return
            case "session.list":
                reply = #"{"id":\#(id),"result":{"sessions":[{"id":"session:mock-1","label":"Work","revision":1,"window_count":1,"block_count":1,"attention_state":"idle","completion_seq":0}]}}"#
            case "session.view":
                reply = #"{"id":\#(id),"result":{"id":"session:mock-1","label":"Work","revision":1,"active_window":"window:mock-1","windows":[{"id":"window:mock-1","label":"Shell","index":0,"focused_block":"block:mock-1","layout":{"kind":"leaf","block":"block:mock-1"},"blocks":[{"id":"block:mock-1","label":"Shell","cwd":"/tmp","argv":["/bin/sh"],"pid":100,"alive":true,"sandboxed":false,"cols":80,"rows":24}]}]}}"#
            case "permission.list":
                reply = #"{"id":\#(id),"result":{"requests":[]}}"#
            case "host.list":
                reply = #"{"id":\#(id),"result":{"hosts":[]}}"#
            default:
                reply = #"{"id":\#(id),"result":{}}"#
            }
            try? Nd7dWire.writeControlFrame(fd: conn, payload: Data(reply.utf8))
        }
        Darwin.close(conn)
    }

    @Test func liveDaemonDisconnectBannerShowsAndClearsWhenDaemonRecovers() async throws {
        let runDir = URL(
            fileURLWithPath: "/tmp/nd7-ui-disc-\(String(UUID().uuidString.prefix(8)).lowercased())",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runDir) }
        let sockPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path

        func makeListeningSocket() -> Int32 {
            unlink(sockPath)
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
                _ = sockPath.withCString { strncpy(raw, $0, sunPathSize - 1) }
            }
            _ = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            _ = Darwin.listen(fd, 16)
            return fd
        }

        let listen1 = makeListeningSocket()
        let dropEventStream = DispatchSemaphore(value: 0)
        Thread {
            while true {
                let conn = Darwin.accept(listen1, nil, nil)
                if conn < 0 { break }
                Thread.detachNewThread {
                    Self.serveMockDisconnectedDaemon(conn, holdEventStream: dropEventStream)
                }
            }
        }.start()

        let backend = try Nd7dBackend(runDir: runDir, shellPath: "/bin/sh", autostart: false)
        defer { backend.disconnect() }

        let suite = "dev.nd7.tests.window.disc.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let missingConfig = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aim-win-disc-\(UUID().uuidString)/config.toml")
        let settings = AppSettings(defaults: defaults, configURL: missingConfig, watchConfig: false)
        let windowID = try #require(backend.sessions.first?.windows.first?.id)
        let controller = MainWindowController(
            backend: backend,
            showing: windowID,
            factory: FakeSurfaceFactory(),
            settings: settings
        )
        defer { controller.close() }

        #expect(!controller.isDaemonDisconnectedBannerVisible)
        #expect(!controller.isLocalFallbackBannerVisible)

        // Drop mock aimd -> live disconnect banner appears.
        unlink(sockPath)
        Darwin.shutdown(listen1, SHUT_RDWR)
        Darwin.close(listen1)
        dropEventStream.signal()

        await waitFor("live daemon disconnect banner to appear") {
            controller.isDaemonDisconnectedBannerVisible
        }

        // Bring mock aimd back -> banner clears automatically.
        let listen2 = makeListeningSocket()
        let keepOpen = DispatchSemaphore(value: 0)
        Thread {
            while true {
                let conn = Darwin.accept(listen2, nil, nil)
                if conn < 0 { break }
                Thread.detachNewThread {
                    Self.serveMockDisconnectedDaemon(conn, holdEventStream: keepOpen)
                }
            }
        }.start()
        defer {
            keepOpen.signal()
            Darwin.shutdown(listen2, SHUT_RDWR)
            Darwin.close(listen2)
        }

        await waitFor("live daemon disconnect banner to clear on reconnect") {
            !controller.isDaemonDisconnectedBannerVisible
        }
    }
}
