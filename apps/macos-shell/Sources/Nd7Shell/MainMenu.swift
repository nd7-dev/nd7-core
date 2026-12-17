import AppKit

import Nd7CoreModel

/// A parsed menu shortcut (`keyEquivalent` + AppKit modifier mask).
public struct ParsedKeybinding: Equatable, Sendable {
    public let keyEquivalent: String
    public let modifiers: NSEvent.ModifierFlags

    public init(keyEquivalent: String, modifiers: NSEvent.ModifierFlags) {
        self.keyEquivalent = keyEquivalent
        self.modifiers = modifiers
    }
}

/// Parses a human-friendly shortcut string from `[keybindings]` in `config.toml`
/// (e.g. `"cmd+t"`, `"cmd+shift+d"`, `"ctrl+cmd+s"`, `"cmd+shift+return"`,
/// `"cmd++"`, `"opt+cmd+left"`, `"ctrl+tab"`, `"f5"`).
public func parseKeybinding(_ spec: String) -> ParsedKeybinding? {
    let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !AimConfig.Keybindings.isUnboundSpec(trimmed) else { return nil }

    // Preserve a trailing literal "+" as the key (e.g. "cmd++").
    let hasTrailingPlus = trimmed.hasSuffix("++")
    let rawParts: [String]
    if hasTrailingPlus {
        let prefix = String(trimmed.dropLast(2))
        rawParts = prefix.split(separator: "+").map(String.init) + ["+"]
    } else {
        rawParts = trimmed.split(separator: "+").map(String.init)
    }
    guard let rawKey = rawParts.last, !rawKey.isEmpty else { return nil }

    var modifiers: NSEvent.ModifierFlags = []
    for part in rawParts.dropLast() {
        switch part.lowercased() {
        case "cmd", "command", "super", "meta":
            modifiers.insert(.command)
        case "shift":
            modifiers.insert(.shift)
        case "ctrl", "control":
            modifiers.insert(.control)
        case "opt", "option", "alt":
            modifiers.insert(.option)
        default:
            return nil
        }
    }

    let key: String
    switch rawKey.lowercased() {
    case "return", "enter": key = "\r"
    case "tab": key = "\t"
    case "escape", "esc": key = "\u{1B}"
    case "space": key = " "
    case "backspace", "delete": key = "\u{08}"
    case "forwarddelete", "del": key = String(UnicodeScalar(NSEvent.SpecialKey.deleteForward.rawValue)!)
    case "left": key = String(UnicodeScalar(NSEvent.SpecialKey.leftArrow.rawValue)!)
    case "right": key = String(UnicodeScalar(NSEvent.SpecialKey.rightArrow.rawValue)!)
    case "up": key = String(UnicodeScalar(NSEvent.SpecialKey.upArrow.rawValue)!)
    case "down": key = String(UnicodeScalar(NSEvent.SpecialKey.downArrow.rawValue)!)
    case "home": key = String(UnicodeScalar(NSEvent.SpecialKey.home.rawValue)!)
    case "end": key = String(UnicodeScalar(NSEvent.SpecialKey.end.rawValue)!)
    case "pageup", "pgup": key = String(UnicodeScalar(NSEvent.SpecialKey.pageUp.rawValue)!)
    case "pagedown", "pgdn": key = String(UnicodeScalar(NSEvent.SpecialKey.pageDown.rawValue)!)
    case "f1": key = String(UnicodeScalar(NSEvent.SpecialKey.f1.rawValue)!)
    case "f2": key = String(UnicodeScalar(NSEvent.SpecialKey.f2.rawValue)!)
    case "f3": key = String(UnicodeScalar(NSEvent.SpecialKey.f3.rawValue)!)
    case "f4": key = String(UnicodeScalar(NSEvent.SpecialKey.f4.rawValue)!)
    case "f5": key = String(UnicodeScalar(NSEvent.SpecialKey.f5.rawValue)!)
    case "f6": key = String(UnicodeScalar(NSEvent.SpecialKey.f6.rawValue)!)
    case "f7": key = String(UnicodeScalar(NSEvent.SpecialKey.f7.rawValue)!)
    case "f8": key = String(UnicodeScalar(NSEvent.SpecialKey.f8.rawValue)!)
    case "f9": key = String(UnicodeScalar(NSEvent.SpecialKey.f9.rawValue)!)
    case "f10": key = String(UnicodeScalar(NSEvent.SpecialKey.f10.rawValue)!)
    case "f11": key = String(UnicodeScalar(NSEvent.SpecialKey.f11.rawValue)!)
    case "f12": key = String(UnicodeScalar(NSEvent.SpecialKey.f12.rawValue)!)
    case "plus": key = "+"
    case "minus": key = "-"
    case "equals", "equal": key = "="
    case "comma": key = ","
    case "period", "dot": key = "."
    case "slash": key = "/"
    case "backslash": key = "\\"
    case "leftbracket", "lbracket": key = "["
    case "rightbracket", "rbracket": key = "]"
    case "semicolon": key = ";"
    case "quote": key = "'"
    case "backtick", "grave": key = "`"
    default:
        guard rawKey.count == 1 else { return nil }
        key = rawKey.lowercased()
    }

    return ParsedKeybinding(keyEquivalent: key, modifiers: modifiers)
}

/// Builds Aim's main menu so keyboard shortcuts route down the responder chain
/// to the focused terminal pane or the main window controller, honoring every
/// `[keybindings]` override (or `"none"` unbinding) from `config.toml`.
@MainActor
public func buildMainMenu(keybindings: AimConfig.Keybindings = .init()) -> NSMenu {
    let mainMenu = NSMenu()

    func addItem(
        to menu: NSMenu,
        title: String,
        action: Selector,
        command: String,
        defaultKey: String = "",
        defaultModifiers: NSEvent.ModifierFlags = [.command]
    ) {
        let resolved: ParsedKeybinding?
        if let override = keybindings[command] {
            if AimConfig.Keybindings.isUnboundSpec(override) {
                resolved = nil
            } else if let parsed = parseKeybinding(override) {
                resolved = parsed
            } else if !defaultKey.isEmpty {
                resolved = ParsedKeybinding(keyEquivalent: defaultKey, modifiers: defaultModifiers)
            } else {
                resolved = nil
            }
        } else if !defaultKey.isEmpty {
            resolved = ParsedKeybinding(keyEquivalent: defaultKey, modifiers: defaultModifiers)
        } else {
            resolved = nil
        }

        let item = menu.addItem(
            withTitle: title,
            action: action,
            keyEquivalent: resolved?.keyEquivalent ?? ""
        )
        item.keyEquivalentModifierMask = resolved?.modifiers ?? []
    }

    let appItem = NSMenuItem()
    let appMenu = NSMenu(title: AimBrand.productName)
    appMenu.addItem(
        withTitle: "About \(AimBrand.productName)",
        action: #selector(MainWindowController.showAboutAction(_:)),
        keyEquivalent: ""
    )
    appMenu.addItem(
        withTitle: "Check for Updates…",
        action: #selector(MainWindowController.checkForUpdatesAction(_:)),
        keyEquivalent: ""
    )
    appMenu.addItem(
        withTitle: "Welcome & Setup…",
        action: #selector(MainWindowController.openOnboardingAction(_:)),
        keyEquivalent: ""
    )
    appMenu.addItem(.separator())
    addItem(
        to: appMenu,
        title: "Settings…",
        action: #selector(MainWindowController.openSettingsAction(_:)),
        command: "open_config",
        defaultKey: ","
    )
    addItem(
        to: appMenu,
        title: "Open Config File…",
        action: #selector(MainWindowController.openConfigFileAction(_:)),
        command: "open_config_file",
        defaultKey: ",",
        defaultModifiers: [.shift, .command]
    )
    addItem(
        to: appMenu,
        title: "Reload Config",
        action: #selector(MainWindowController.reloadConfigAction(_:)),
        command: "reload_config",
        defaultKey: "r",
        defaultModifiers: [.shift, .command]
    )
    appMenu.addItem(.separator())
    addItem(
        to: appMenu,
        title: "Hide \(AimBrand.productName)",
        action: #selector(NSApplication.hide(_:)),
        command: "hide_app",
        defaultKey: "h"
    )
    addItem(
        to: appMenu,
        title: "Hide Others",
        action: #selector(NSApplication.hideOtherApplications(_:)),
        command: "hide_others",
        defaultKey: "h",
        defaultModifiers: [.option, .command]
    )
    appMenu.addItem(
        withTitle: "Show All",
        action: #selector(NSApplication.unhideAllApplications(_:)),
        keyEquivalent: ""
    )
    appMenu.addItem(.separator())
    addItem(
        to: appMenu,
        title: "Quit \(AimBrand.productName)",
        action: #selector(NSApplication.terminate(_:)),
        command: "quit",
        defaultKey: "q"
    )
    appItem.submenu = appMenu
    mainMenu.addItem(appItem)

    let shellItem = NSMenuItem()
    let shellMenu = NSMenu(title: "Shell")
    addItem(
        to: shellMenu,
        title: "New Window",
        action: #selector(MainWindowController.newWindowAction(_:)),
        command: "new_window",
        defaultKey: "t"
    )
    addItem(
        to: shellMenu,
        title: "New Session",
        action: #selector(MainWindowController.newSessionAction(_:)),
        command: "new_session",
        defaultKey: "n",
        defaultModifiers: [.shift, .command]
    )
    addItem(
        to: shellMenu,
        title: "Rename Session…",
        action: #selector(MainWindowController.renameSessionAction(_:)),
        command: "rename_session",
        defaultKey: "e",
        defaultModifiers: [.shift, .command]
    )
    addItem(
        to: shellMenu,
        title: "Duplicate Window",
        action: #selector(MainWindowController.duplicateWindowAction(_:)),
        command: "duplicate_window"
    )
    shellMenu.addItem(.separator())
    addItem(
        to: shellMenu,
        title: "Split Right",
        action: #selector(MainWindowController.splitRightAction(_:)),
        command: "split_right",
        defaultKey: "d"
    )
    addItem(
        to: shellMenu,
        title: "Split Down",
        action: #selector(MainWindowController.splitDownAction(_:)),
        command: "split_down",
        defaultKey: "d",
        defaultModifiers: [.shift, .command]
    )
    addItem(
        to: shellMenu,
        title: "Equalize Splits",
        action: #selector(MainWindowController.equalizeSplitsAction(_:)),
        command: "equalize_splits"
    )
    addItem(
        to: shellMenu,
        title: "Toggle Pane Sandbox",
        action: #selector(MainWindowController.togglePaneSandboxAction(_:)),
        command: "toggle_pane_sandbox"
    )
    shellMenu.addItem(.separator())
    addItem(
        to: shellMenu,
        title: "Close Pane",
        action: #selector(MainWindowController.closePaneAction(_:)),
        command: "close_pane",
        defaultKey: "w"
    )
    addItem(
        to: shellMenu,
        title: "Close Window",
        action: #selector(MainWindowController.closeWindowAction(_:)),
        command: "close_window"
    )
    shellItem.submenu = shellMenu
    mainMenu.addItem(shellItem)

    let editItem = NSMenuItem()
    let editMenu = NSMenu(title: "Edit")
    let undoItem = editMenu.addItem(
        withTitle: "Undo",
        action: Selector(("undo:")),
        keyEquivalent: "z"
    )
    undoItem.keyEquivalentModifierMask = [.command]
    let redoItem = editMenu.addItem(
        withTitle: "Redo",
        action: Selector(("redo:")),
        keyEquivalent: "z"
    )
    redoItem.keyEquivalentModifierMask = [.shift, .command]
    editMenu.addItem(.separator())
    let cutItem = editMenu.addItem(
        withTitle: "Cut",
        action: #selector(NSText.cut(_:)),
        keyEquivalent: "x"
    )
    cutItem.keyEquivalentModifierMask = [.command]
    addItem(
        to: editMenu,
        title: "Copy",
        action: #selector(NSText.copy(_:)),
        command: "copy",
        defaultKey: "c"
    )
    addItem(
        to: editMenu,
        title: "Paste",
        action: #selector(NSText.paste(_:)),
        command: "paste",
        defaultKey: "v"
    )
    addItem(
        to: editMenu,
        title: "Select All",
        action: #selector(NSResponder.selectAll(_:)),
        command: "select_all",
        defaultKey: "a"
    )
    editMenu.addItem(.separator())
    addItem(
        to: editMenu,
        title: "Find…",
        action: #selector(MainWindowController.openFindAction(_:)),
        command: "find",
        defaultKey: "f"
    )
    addItem(
        to: editMenu,
        title: "Find Next",
        action: #selector(MainWindowController.findNextAction(_:)),
        command: "find_next",
        defaultKey: "g"
    )
    addItem(
        to: editMenu,
        title: "Find Previous",
        action: #selector(MainWindowController.findPreviousAction(_:)),
        command: "find_previous",
        defaultKey: "g",
        defaultModifiers: [.shift, .command]
    )
    editMenu.addItem(.separator())
    addItem(
        to: editMenu,
        title: "Insert File Path…",
        action: #selector(MainWindowController.insertPathAction(_:)),
        command: "insert_path",
        defaultKey: "i",
        defaultModifiers: [.control, .command]
    )
    addItem(
        to: editMenu,
        title: "Clear Terminal",
        action: #selector(MainWindowController.clearTerminalAction(_:)),
        command: "clear_terminal",
        defaultKey: "k"
    )
    editItem.submenu = editMenu
    mainMenu.addItem(editItem)

    let viewItem = NSMenuItem()
    let viewMenu = NSMenu(title: "View")
    addItem(
        to: viewMenu,
        title: "Hide Sidebar",
        action: #selector(MainWindowController.toggleSidebar(_:)),
        command: "toggle_sidebar",
        defaultKey: "s",
        defaultModifiers: [.control, .command]
    )
    addItem(
        to: viewMenu,
        title: "Toggle Activity Inbox",
        action: #selector(MainWindowController.toggleActivityInboxAction(_:)),
        command: "toggle_activity_inbox",
        defaultKey: "."
    )
    addItem(
        to: viewMenu,
        title: "Jump to Next Waiting Agent",
        action: #selector(MainWindowController.jumpNextAttentionAction(_:)),
        command: "jump_next_attention",
        defaultKey: ".",
        defaultModifiers: [.option, .command]
    )
    addItem(
        to: viewMenu,
        title: "Filter Sidebar",
        action: #selector(MainWindowController.focusSidebarFilterAction(_:)),
        command: "sidebar_filter",
        defaultKey: "f",
        defaultModifiers: [.option, .command]
    )
    viewMenu.addItem(.separator())
    addItem(
        to: viewMenu,
        title: "Command Palette…",
        action: #selector(MainWindowController.toggleSwitcherAction(_:)),
        command: "switcher",
        defaultKey: "p"
    )
    addItem(
        to: viewMenu,
        title: "Quick Actions…",
        action: #selector(MainWindowController.toggleQuickActionsAction(_:)),
        command: "quick_actions",
        defaultKey: "p",
        defaultModifiers: [.shift, .command]
    )
    addItem(
        to: viewMenu,
        title: "Navigate Back",
        action: #selector(MainWindowController.navigateBackAction(_:)),
        command: "navigate_back",
        defaultKey: "[",
        defaultModifiers: [.option, .command]
    )
    addItem(
        to: viewMenu,
        title: "Navigate Forward",
        action: #selector(MainWindowController.navigateForwardAction(_:)),
        command: "navigate_forward",
        defaultKey: "]",
        defaultModifiers: [.option, .command]
    )
    addItem(
        to: viewMenu,
        title: "Next Window",
        action: #selector(MainWindowController.nextWindowAction(_:)),
        command: "next_window",
        defaultKey: "\t",
        defaultModifiers: [.control]
    )
    addItem(
        to: viewMenu,
        title: "Previous Window",
        action: #selector(MainWindowController.previousWindowAction(_:)),
        command: "previous_window",
        defaultKey: "\t",
        defaultModifiers: [.control, .shift]
    )
    addItem(
        to: viewMenu,
        title: "Mute Window Notifications",
        action: #selector(MainWindowController.toggleMuteWindowAction(_:)),
        command: "mute_window"
    )
    viewMenu.addItem(.separator())

    addItem(
        to: viewMenu,
        title: "Toggle Zoom",
        action: #selector(MainWindowController.toggleZoomAction(_:)),
        command: "zoom_pane",
        defaultKey: "\r",
        defaultModifiers: [.shift, .command]
    )
    viewMenu.addItem(.separator())

    addItem(
        to: viewMenu,
        title: "Bigger",
        action: #selector(MainWindowController.increaseFontSizeAction(_:)),
        command: "font_increase",
        defaultKey: "+"
    )
    addItem(
        to: viewMenu,
        title: "Smaller",
        action: #selector(MainWindowController.decreaseFontSizeAction(_:)),
        command: "font_decrease",
        defaultKey: "-"
    )
    addItem(
        to: viewMenu,
        title: "Actual Size",
        action: #selector(MainWindowController.resetFontSizeAction(_:)),
        command: "font_reset",
        defaultKey: "0"
    )
    viewMenu.addItem(.separator())

    for (title, command, key, action) in [
        (
            "Focus Pane Left",
            "focus_left",
            String(UnicodeScalar(NSEvent.SpecialKey.leftArrow.rawValue)!),
            #selector(MainWindowController.focusLeftAction(_:))
        ),
        (
            "Focus Pane Right",
            "focus_right",
            String(UnicodeScalar(NSEvent.SpecialKey.rightArrow.rawValue)!),
            #selector(MainWindowController.focusRightAction(_:))
        ),
        (
            "Focus Pane Up",
            "focus_up",
            String(UnicodeScalar(NSEvent.SpecialKey.upArrow.rawValue)!),
            #selector(MainWindowController.focusUpAction(_:))
        ),
        (
            "Focus Pane Down",
            "focus_down",
            String(UnicodeScalar(NSEvent.SpecialKey.downArrow.rawValue)!),
            #selector(MainWindowController.focusDownAction(_:))
        ),
    ] {
        addItem(
            to: viewMenu,
            title: title,
            action: action,
            command: command,
            defaultKey: key,
            defaultModifiers: [.option, .command]
        )
    }
    addItem(
        to: viewMenu,
        title: "Focus Next Pane",
        action: #selector(MainWindowController.focusNextPaneAction(_:)),
        command: "focus_next_pane",
        defaultKey: "]"
    )
    addItem(
        to: viewMenu,
        title: "Focus Previous Pane",
        action: #selector(MainWindowController.focusPreviousPaneAction(_:)),
        command: "focus_previous_pane",
        defaultKey: "["
    )
    viewMenu.addItem(.separator())
    addItem(
        to: viewMenu,
        title: "Enter Full Screen",
        action: #selector(NSWindow.toggleFullScreen(_:)),
        command: "toggle_fullscreen",
        defaultKey: "f",
        defaultModifiers: [.control, .command]
    )
    viewItem.submenu = viewMenu
    mainMenu.addItem(viewItem)

    let windowItem = NSMenuItem()
    let windowMenu = NSMenu(title: "Window")
    addItem(
        to: windowMenu,
        title: "Minimize",
        action: #selector(NSWindow.performMiniaturize(_:)),
        command: "minimize",
        defaultKey: "m"
    )
    addItem(
        to: windowMenu,
        title: "Zoom",
        action: #selector(NSWindow.performZoom(_:)),
        command: "zoom_window"
    )
    windowMenu.addItem(.separator())
    let selectWindowSelectors: [(String, String, Selector)] = [
        ("1", "select_window_1", #selector(MainWindowController.selectWindow1Action(_:))),
        ("2", "select_window_2", #selector(MainWindowController.selectWindow2Action(_:))),
        ("3", "select_window_3", #selector(MainWindowController.selectWindow3Action(_:))),
        ("4", "select_window_4", #selector(MainWindowController.selectWindow4Action(_:))),
        ("5", "select_window_5", #selector(MainWindowController.selectWindow5Action(_:))),
        ("6", "select_window_6", #selector(MainWindowController.selectWindow6Action(_:))),
        ("7", "select_window_7", #selector(MainWindowController.selectWindow7Action(_:))),
        ("8", "select_window_8", #selector(MainWindowController.selectWindow8Action(_:))),
        ("9", "select_window_9", #selector(MainWindowController.selectWindow9Action(_:))),
    ]
    for (num, cmd, sel) in selectWindowSelectors {
        addItem(
            to: windowMenu,
            title: "Select Window \(num)",
            action: sel,
            command: cmd,
            defaultKey: num
        )
    }
    windowItem.submenu = windowMenu
    mainMenu.addItem(windowItem)

    return mainMenu
}
