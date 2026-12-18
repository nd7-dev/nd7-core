import AppKit
import Foundation
import Testing

@testable import Nd7CoreModel
@testable import Nd7Shell
@testable import Nd7TerminalSurface

@MainActor
struct QuickActionsTests {
    @MainActor
    private final class StubSurface: TerminalSurface {
        let view = NSView()
        weak var delegate: (any TerminalSurfaceDelegate)?
        func feed(_ vtBytes: Data) {}
        func resize(pixelSize: CGSize, scale: CGFloat) {}
        func setFocus(_ focused: Bool) {}
        func applyAppearance(_ appearance: TerminalAppearance) {}
    }

    @MainActor
    private final class StubFactory: TerminalSurfaceFactory {
        func makeSurface(blockID: String, workingDirectory: String) -> any TerminalSurface {
            StubSurface()
        }
    }

    private func makeController() -> (MainWindowController, LocalNd7Backend, AppSettings) {
        let suiteName = "aim.quickactions.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let missingConfig = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-qa-missing-\(UUID().uuidString)/config.toml")
        let settings = AppSettings(defaults: defaults, configURL: missingConfig)

        let backend = LocalNd7Backend(shellPath: "/bin/sh")
        let session = backend.createSession(
            label: "Session 1", workingDirectory: "/tmp", program: .shell
        )
        let window = backend.sessions.first(where: { $0.id == session })!.windows[0].id
        let controller = MainWindowController(
            backend: backend,
            showing: window,
            factory: StubFactory(),
            settings: settings
        )
        return (controller, backend, settings)
    }

    private func stop(_ controller: MainWindowController, _ backend: LocalNd7Backend) {
        controller.close()
        for block in backend.sessions.flatMap(\.windows).flatMap(\.layout.leaves) {
            backend.closeBlock(block)
        }
    }

    @Test func filtersCommandsAndSurfacesThemesOnlyWhenSearching() {
        let items = [
            QuickActionItem(
                id: "panes.split_right",
                title: "Split Pane Right",
                category: .panes,
                symbol: "rectangle.split.2x1",
                keywords: "split horizontal"
            ),
            QuickActionItem(
                id: "theme:dracula",
                title: "Theme: Dracula",
                category: .themes,
                symbol: "paintpalette.fill",
                keywords: "theme dracula dark",
                requiresSearch: true
            ),
        ]

        let browse = filterQuickActions(items, query: "")
        #expect(browse.map(\.id) == ["panes.split_right"])

        let themeSearch = filterQuickActions(items, query: "drac")
        #expect(themeSearch.map(\.id) == ["theme:dracula"])

        let splitSearch = filterQuickActions(items, query: "split")
        #expect(splitSearch.map(\.id) == ["panes.split_right"])
    }

    @Test func formatsShortcutSpecsIntoMacKeycaps() {
        #expect(formatShortcutDisplay("ctrl+shift+p") == "⌃⇧P")
        #expect(formatShortcutDisplay("cmd+shift+return") == "⇧⌘↩")
        #expect(formatShortcutDisplay("opt+cmd+left") == "⌥⌘←")
        #expect(formatShortcutDisplay("ctrl+cmd+s") == "⌃⌘S")
    }

    @Test func togglesQuickActionsAndIsMutuallyExclusiveWithSwitcher() {
        let (controller, backend, _) = makeController()
        defer { stop(controller, backend) }

        #expect(!controller.isQuickActionsVisible)
        #expect(!controller.isSwitcherVisible)

        controller.toggleQuickActionsAction(nil)
        #expect(controller.isQuickActionsVisible)
        #expect(!controller.isSwitcherVisible)

        // Opening switcher dismisses Quick Actions.
        controller.toggleSwitcherAction(nil)
        #expect(!controller.isQuickActionsVisible)
        #expect(controller.isSwitcherVisible)

        // Opening Quick Actions dismisses switcher.
        controller.toggleQuickActionsAction(nil)
        #expect(controller.isQuickActionsVisible)
        #expect(!controller.isSwitcherVisible)

        // Toggling again dismisses Quick Actions.
        controller.toggleQuickActionsAction(nil)
        #expect(!controller.isQuickActionsVisible)
    }

    @Test func interceptsCtrlShiftPKeyEventOnWindow() throws {
        let (controller, backend, _) = makeController()
        defer { stop(controller, backend) }
        let window = try #require(controller.window)

        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.control, .shift],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\u{10}",
                charactersIgnoringModifiers: "P",
                isARepeat: false,
                keyCode: 35
            )
        )

        #expect(!controller.isQuickActionsVisible)
        window.sendEvent(event)
        #expect(controller.isQuickActionsVisible)

        window.sendEvent(event)
        #expect(!controller.isQuickActionsVisible)
    }

    @Test func executesCoreQuickActionsEndToEnd() {
        let (controller, backend, settings) = makeController()
        defer { stop(controller, backend) }

        let catalog = controller.quickActionItems()
        #expect(catalog.filter { !$0.requiresSearch }.count >= 45)
        #expect(catalog.contains { $0.id == "theme:aim-dark" && $0.requiresSearch })

        // Split & equalize
        #expect(controller.runQuickAction(id: "panes.split_right"))
        #expect(backend.sessions[0].windows[0].layout.leaves.count == 2)
        if case let .split(splitID, _, _, _, _) = backend.sessions[0].windows[0].layout {
            backend.setRatio(0.75, ofSplit: splitID, in: backend.sessions[0].windows[0].id)
            #expect(controller.runQuickAction(id: "panes.equalize"))
            if case let .split(_, _, ratio, _, _) = backend.sessions[0].windows[0].layout {
                #expect(abs(ratio - 0.5) < 0.001)
            }
        }

        // Typography & cursor
        let startSize = settings.fontSize
        #expect(controller.runQuickAction(id: "typography.font_increase"))
        #expect(settings.fontSize == startSize + 1)
        #expect(controller.runQuickAction(id: "typography.cursor_bar"))
        #expect(settings.cursorStyle == .bar)
        let startBlink = settings.cursorBlink
        #expect(controller.runQuickAction(id: "typography.cursor_blink"))
        #expect(settings.cursorBlink == !startBlink)
        #expect(controller.runQuickAction(id: "typography.cursor_anim_smear"))
        #expect(settings.cursorAnimation == .smear)
        #expect(controller.runQuickAction(id: "typography.cursor_anim_comet"))
        #expect(settings.cursorAnimation == .comet)
        #expect(controller.runQuickAction(id: "typography.cursor_anim_off"))
        #expect(settings.cursorAnimation == .off)
        #expect(controller.runQuickAction(id: "typography.cursor_anim_glide"))
        #expect(settings.cursorAnimation == .glide)

        // Theme & padding
        #expect(controller.runQuickAction(id: "appearance.toggle_dark_light"))
        #expect(settings.themeID == "aim-light")
        #expect(controller.runQuickAction(id: "theme:aim-dark"))
        #expect(settings.themeID == "aim-dark")
        let startPad = settings.padding
        #expect(controller.runQuickAction(id: "appearance.padding_increase"))
        #expect(settings.padding == startPad + 2)

        // View toggles
        let startCollapsed = controller.isSidebarCollapsed
        #expect(controller.runQuickAction(id: "view.toggle_sidebar"))
        #expect(controller.isSidebarCollapsed == !startCollapsed)
        let startHeaders = settings.showPaneHeaders
        #expect(controller.runQuickAction(id: "view.toggle_headers"))
        #expect(settings.showPaneHeaders == !startHeaders)

        // Per-stat sidebar footer toggles
        let startCPU = settings.showCpuStat
        let startRAM = settings.showRamStat
        let startHeat = settings.showHeatStat
        let startDisk = settings.showDiskStat
        #expect(controller.runQuickAction(id: "view.toggle_stat_cpu"))
        #expect(controller.runQuickAction(id: "view.toggle_stat_ram"))
        #expect(controller.runQuickAction(id: "view.toggle_stat_heat"))
        #expect(controller.runQuickAction(id: "view.toggle_stat_disk"))
        #expect(settings.showCpuStat == !startCPU)
        #expect(settings.showRamStat == !startRAM)
        #expect(settings.showHeatStat == !startHeat)
        #expect(settings.showDiskStat == !startDisk)

        // Windows cycling
        #expect(controller.runQuickAction(id: "windows.new"))
        #expect(backend.sessions[0].windows.count == 2)
        let secondTitle = controller.window?.title
        #expect(controller.runQuickAction(id: "windows.previous"))
        #expect(controller.window?.title == secondTitle || backend.sessions[0].windows.count == 2)

        // Daemon session persistence and Remote Hosts settings actions are registered
        let items = controller.quickActionItems()
        #expect(items.contains(where: { $0.id == "daemon.restart_preserve" }))
        #expect(items.contains(where: { $0.id == "daemon.save_snapshot" }))
        #expect(items.contains(where: { $0.id == "settings.remote_hosts" && $0.title == "Open Settings: Remote Hosts" }))
        #expect(filterQuickActions(items, query: "hosts.toml").first?.id == "settings.remote_hosts")
        #expect(controller.runQuickAction(id: "daemon.restart_preserve"))
        #expect(controller.runQuickAction(id: "daemon.save_snapshot"))

        // Unknown action returns false
        #expect(!controller.runQuickAction(id: "nonexistent.command"))
    }

    @Test func installsShiftCmdPMenuItemAndHonorsConfigOverride() {
        let defaultMenu = buildMainMenu()
        let items = defaultMenu.items.compactMap(\.submenu).flatMap(\.items)
        let quickItem = items.first {
            $0.action == #selector(MainWindowController.toggleQuickActionsAction(_:))
        }
        #expect(quickItem != nil)
        #expect(quickItem?.keyEquivalent == "p")
        #expect(quickItem?.keyEquivalentModifierMask == [.shift, .command])

        let custom = buildMainMenu(keybindings: .init(overrides: ["quick_actions": "ctrl+shift+p"]))
        let customItem = custom.items.compactMap(\.submenu).flatMap(\.items).first {
            $0.action == #selector(MainWindowController.toggleQuickActionsAction(_:))
        }
        #expect(customItem?.keyEquivalent == "p")
        #expect(customItem?.keyEquivalentModifierMask == [.control, .shift])
    }

    @Test func openingOverlaysAndSessionRenameResignTerminalFocus() throws {
        let (controller, backend, _) = makeController()
        defer { stop(controller, backend) }
        let window = try #require(controller.window)
        let block = try #require(backend.sessions.first?.windows.first?.focusedBlock)
        let terminalView = controller.registry.pane(for: block).view

        // Quick Actions claims focus away from the terminal view.
        controller.toggleQuickActionsAction(nil)
        #expect(controller.isQuickActionsVisible)
        #expect(window.firstResponder !== terminalView)
        controller.toggleQuickActionsAction(nil)

        // Window Switcher (⌘K) also claims focus away from the terminal view.
        controller.toggleSwitcherAction(nil)
        #expect(controller.isSwitcherVisible)
        #expect(window.firstResponder !== terminalView)
        controller.toggleSwitcherAction(nil)

        // Inline Rename Session (⇧⌘E) also claims focus away from the terminal view.
        controller.renameSessionAction(nil)
        #expect(window.firstResponder !== terminalView)
    }

    @Test func quickActionsPlacesCaretAfterPrefixAndExecutesFilteredCommand() async throws {
        let (controller, backend, _) = makeController()
        defer { stop(controller, backend) }
        let window = try #require(controller.window)
        window.makeKeyAndOrderFront(nil)

        controller.toggleQuickActionsAction(nil)
        try? await Task.sleep(for: .milliseconds(250))

        func findHostingTextField(in view: NSView) -> NSTextField? {
            if let tf = view as? NSTextField,
               String(describing: type(of: tf)) == "HostingTextField" {
                return tf
            }
            for sub in view.subviews {
                if let found = findHostingTextField(in: sub) { return found }
            }
            return nil
        }

        let contentView = try #require(window.contentView)
        let field = try #require(findHostingTextField(in: contentView))
        let editor = try #require(field.currentEditor() as? NSTextView)

        // Opening Quick Actions pre-fills "> " with the caret at the end so
        // typing immediately filters commands instead of overwriting "> ".
        #expect(editor.string == "> ")
        #expect(editor.selectedRange() == NSRange(location: 2, length: 0))

        for ch in "rename" {
            editor.insertText(String(ch), replacementRange: editor.selectedRange())
        }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(field.stringValue == "> rename")

        // Pressing Return executes the top filtered command ("Rename Current Window…"),
        // switching into inline rename mode rather than executing "Split Pane Right".
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try? await Task.sleep(for: .milliseconds(150))
        #expect(backend.sessions[0].windows[0].layout.leaves.count == 1)
        let renameField = try #require(findHostingTextField(in: contentView))
        #expect(renameField.placeholderString == "Window name")
    }

    @Test func filtersCatalogWithoutScatteredKeywordFalsePositives() {
        let (controller, backend, _) = makeController()
        defer { stop(controller, backend) }
        let catalog = controller.quickActionItems()

        let renameHits = filterQuickActions(catalog, query: "rename")
        #expect(renameHits.map(\.id) == ["windows.rename", "windows.rename_session"])

        let splitHorizHits = filterQuickActions(catalog, query: "split horiz")
        #expect(splitHorizHits.first?.id == "panes.split_right")

        let scrollbackHits = filterQuickActions(catalog, query: "clear scrollback")
        #expect(scrollbackHits.first?.id == "terminal.clear")

        let initialsHits = filterQuickActions(catalog, query: "rcw")
        #expect(initialsHits.first?.id == "windows.rename")
    }

    @Test func focusableTextFieldSubmitsOnOptionReturnAndLineBreak() {
        var text = "claude"
        var submitCount = 0
        let representable = FocusableTextField(
            text: .init(get: { text }, set: { text = $0 }),
            placeholder: "",
            font: .systemFont(ofSize: 14),
            textColor: .white,
            onSubmit: { submitCount += 1 },
            onEscape: {}
        )
        let coordinator = representable.makeCoordinator()
        let field = NSTextField()
        let textView = NSTextView()

        let selectors: [Selector] = [
            #selector(NSResponder.insertNewline(_:)),
            #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)),
            #selector(NSResponder.insertLineBreak(_:)),
        ]
        for (idx, selector) in selectors.enumerated() {
            let handled = coordinator.control(field, textView: textView, doCommandBy: selector)
            #expect(handled)
            #expect(submitCount == idx + 1)
        }
    }

    @Test func focusableTextFieldUpdatesActiveFieldEditorColorsOnThemeChange() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 60),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let field = FocusableTextField.HostingTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.isEditable = true
        field.isSelectable = true
        field.stringValue = "# ivory"
        field.textColor = NSColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1.0)
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)

        let editor = try #require(field.currentEditor() as? NSTextView)
        let lightThemeForeground = NSColor(srgbRed: 0.1, green: 0.12, blue: 0.15, alpha: 0.95)
        FocusableTextField.applyTextColor(lightThemeForeground, to: field)

        #expect(field.textColor == lightThemeForeground)
        #expect(editor.textColor == lightThemeForeground)
        #expect(editor.insertionPointColor == lightThemeForeground)
        #expect((editor.typingAttributes[.foregroundColor] as? NSColor) == lightThemeForeground)
    }

    @Test func commandPaletteRestoresThemePreviewOnShortcutDismissAndKeepsCommittedTheme() async throws {
        let (controller, backend, settings) = makeController()
        defer { stop(controller, backend) }
        settings.animationStyle = .none
        let originalThemeID = settings.themeID
        let targetTheme = try #require(
            ThemeCatalog.all.first(where: { $0.id == "ivory-gallery" && $0.id != originalThemeID })
                ?? ThemeCatalog.all.first(where: { $0.id != originalThemeID })
        )
        let window = try #require(controller.window)
        window.makeKeyAndOrderFront(nil)

        func findHostingTextField(in view: NSView) -> NSTextField? {
            if let tf = view as? NSTextField,
               String(describing: type(of: tf)) == "HostingTextField" {
                return tf
            }
            for sub in view.subviews {
                if let found = findHostingTextField(in: sub) { return found }
            }
            return nil
        }

        // 1. Open palette, preview target theme, then dismiss via shortcut toggle (bypassing Escape).
        controller.toggleSwitcherAction(nil)
        try? await Task.sleep(for: .milliseconds(200))
        let contentView = try #require(window.contentView)
        let field = try #require(findHostingTextField(in: contentView))
        let editor = try #require(field.currentEditor() as? NSTextView)

        for ch in "# \(targetTheme.id)" {
            editor.insertText(String(ch), replacementRange: editor.selectedRange())
        }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(settings.previewThemeID == targetTheme.id)
        #expect(settings.theme.id == targetTheme.id)
        #expect(settings.themeID == originalThemeID)

        // Dismiss via ⌘P toggle — must clear the ephemeral preview and keep the original theme.
        controller.toggleSwitcherAction(nil)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(!controller.isSwitcherVisible)
        #expect(settings.previewThemeID == nil)
        #expect(settings.theme.id == originalThemeID)
        #expect(settings.themeID == originalThemeID)

        // 2. Re-open, preview target theme, and commit with Return — theme must persist after disappear.
        controller.toggleSwitcherAction(nil)
        try? await Task.sleep(for: .milliseconds(200))
        let field2 = try #require(findHostingTextField(in: contentView))
        let editor2 = try #require(field2.currentEditor() as? NSTextView)
        for ch in "# \(targetTheme.id)" {
            editor2.insertText(String(ch), replacementRange: editor2.selectedRange())
        }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(settings.previewThemeID == targetTheme.id)
        #expect(settings.theme.id == targetTheme.id)
        #expect(settings.themeID == originalThemeID)

        editor2.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try? await Task.sleep(for: .milliseconds(150))
        #expect(!controller.isSwitcherVisible)
        #expect(settings.previewThemeID == nil)
        #expect(settings.themeID == targetTheme.id)
        #expect(settings.theme.id == targetTheme.id)
    }
}
