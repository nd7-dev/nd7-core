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
/// `"cmd++"`, `"opt+cmd+left"`).
public func parseKeybinding(_ spec: String) -> ParsedKeybinding? {
    let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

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
    case "left": key = String(UnicodeScalar(NSEvent.SpecialKey.leftArrow.rawValue)!)
    case "right": key = String(UnicodeScalar(NSEvent.SpecialKey.rightArrow.rawValue)!)
    case "up": key = String(UnicodeScalar(NSEvent.SpecialKey.upArrow.rawValue)!)
    case "down": key = String(UnicodeScalar(NSEvent.SpecialKey.downArrow.rawValue)!)
    case "plus": key = "+"
    case "minus": key = "-"
    case "comma": key = ","
    default:
        guard rawKey.count == 1 else { return nil }
        key = rawKey.lowercased()
    }

    return ParsedKeybinding(keyEquivalent: key, modifiers: modifiers)
}

/// Builds Aim's main menu so keyboard shortcuts route down the responder chain
/// to the focused terminal pane or the main window controller, honoring any
/// `[keybindings]` overrides from `config.toml`.
@MainActor
public func buildMainMenu(keybindings: AimConfig.Keybindings = .init()) -> NSMenu {
    let mainMenu = NSMenu()

    func addItem(
        to menu: NSMenu,
        title: String,
        action: Selector,
        command: String? = nil,
        defaultKey: String,
        defaultModifiers: NSEvent.ModifierFlags = [.command]
    ) {
        let resolved: ParsedKeybinding
        if let command, let override = keybindings[command], let parsed = parseKeybinding(override) {
            resolved = parsed
        } else {
            resolved = ParsedKeybinding(keyEquivalent: defaultKey, modifiers: defaultModifiers)
        }
        let item = menu.addItem(
            withTitle: title,
            action: action,
            keyEquivalent: resolved.keyEquivalent
        )
        item.keyEquivalentModifierMask = resolved.modifiers
    }

    let appItem = NSMenuItem()
    let appMenu = NSMenu(title: AimBrand.productName)
    appMenu.addItem(
        withTitle: "About \(AimBrand.productName)",
        action: #selector(MainWindowController.showAboutAction(_:)),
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
    appMenu.addItem(
        withTitle: "Hide \(AimBrand.productName)",
        action: #selector(NSApplication.hide(_:)),
        keyEquivalent: "h"
    )
    let hideOthers = appMenu.addItem(
        withTitle: "Hide Others",
        action: #selector(NSApplication.hideOtherApplications(_:)),
        keyEquivalent: "h"
    )
    hideOthers.keyEquivalentModifierMask = [.option, .command]
    appMenu.addItem(
        withTitle: "Show All",
        action: #selector(NSApplication.unhideAllApplications(_:)),
        keyEquivalent: ""
    )
    appMenu.addItem(.separator())
    appMenu.addItem(
        withTitle: "Quit \(AimBrand.productName)",
        action: #selector(NSApplication.terminate(_:)),
        keyEquivalent: "q"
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
        defaultKey: "n",
        defaultModifiers: [.shift, .command]
    )
    addItem(
        to: shellMenu,
        title: "Rename Session…",
        action: #selector(MainWindowController.renameSessionAction(_:)),
        defaultKey: "e",
        defaultModifiers: [.shift, .command]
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
    shellMenu.addItem(.separator())
    addItem(
        to: shellMenu,
        title: "Close Pane",
        action: #selector(MainWindowController.closePaneAction(_:)),
        command: "close_pane",
        defaultKey: "w"
    )
    shellItem.submenu = shellMenu
    mainMenu.addItem(shellItem)

    let editItem = NSMenuItem()
    let editMenu = NSMenu(title: "Edit")
    editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(
        withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a"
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
        title: "Switch Window…",
        action: #selector(MainWindowController.toggleSwitcherAction(_:)),
        command: "switcher",
        defaultKey: "k"
    )
    addItem(
        to: viewMenu,
        title: "Quick Actions…",
        action: #selector(MainWindowController.toggleQuickActionsAction(_:)),
        command: "quick_actions",
        defaultKey: "p",
        defaultModifiers: [.shift, .command]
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

    for (title, key, action) in [
        (
            "Focus Pane Left",
            String(UnicodeScalar(NSEvent.SpecialKey.leftArrow.rawValue)!),
            #selector(MainWindowController.focusLeftAction(_:))
        ),
        (
            "Focus Pane Right",
            String(UnicodeScalar(NSEvent.SpecialKey.rightArrow.rawValue)!),
            #selector(MainWindowController.focusRightAction(_:))
        ),
        (
            "Focus Pane Up",
            String(UnicodeScalar(NSEvent.SpecialKey.upArrow.rawValue)!),
            #selector(MainWindowController.focusUpAction(_:))
        ),
        (
            "Focus Pane Down",
            String(UnicodeScalar(NSEvent.SpecialKey.downArrow.rawValue)!),
            #selector(MainWindowController.focusDownAction(_:))
        ),
    ] {
        let item = viewMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = [.option, .command]
    }
    viewMenu.addItem(.separator())
    let fullScreenItem = viewMenu.addItem(
        withTitle: "Enter Full Screen",
        action: #selector(NSWindow.toggleFullScreen(_:)),
        keyEquivalent: "f"
    )
    fullScreenItem.keyEquivalentModifierMask = [.control, .command]
    viewItem.submenu = viewMenu
    mainMenu.addItem(viewItem)

    let windowItem = NSMenuItem()
    let windowMenu = NSMenu(title: "Window")
    windowMenu.addItem(
        withTitle: "Minimize",
        action: #selector(NSWindow.performMiniaturize(_:)),
        keyEquivalent: "m"
    )
    windowMenu.addItem(
        withTitle: "Zoom",
        action: #selector(NSWindow.performZoom(_:)),
        keyEquivalent: ""
    )
    windowItem.submenu = windowMenu
    mainMenu.addItem(windowItem)

    return mainMenu
}
