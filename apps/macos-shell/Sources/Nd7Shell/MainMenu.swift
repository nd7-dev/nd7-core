import AppKit

/// Builds the app's main menu so keyboard shortcuts route down the responder
/// chain to the focused terminal pane or the main window controller.
@MainActor
public func buildMainMenu() -> NSMenu {
    let mainMenu = NSMenu()

    let appItem = NSMenuItem()
    let appMenu = NSMenu()
    appMenu.addItem(
        withTitle: "Settings…",
        action: #selector(MainWindowController.openSettingsAction(_:)),
        keyEquivalent: ","
    )
    appMenu.addItem(.separator())
    appMenu.addItem(
        withTitle: "Quit nd7",
        action: #selector(NSApplication.terminate(_:)),
        keyEquivalent: "q"
    )
    appItem.submenu = appMenu
    mainMenu.addItem(appItem)

    let shellItem = NSMenuItem()
    let shellMenu = NSMenu(title: "Shell")
    shellMenu.addItem(
        withTitle: "New Window",
        action: #selector(MainWindowController.newWindowAction(_:)),
        keyEquivalent: "t"
    )
    let newSessionItem = shellMenu.addItem(
        withTitle: "New Session",
        action: #selector(MainWindowController.newSessionAction(_:)),
        keyEquivalent: "n"
    )
    newSessionItem.keyEquivalentModifierMask = [.shift, .command]
    shellMenu.addItem(.separator())
    shellMenu.addItem(
        withTitle: "Split Right",
        action: #selector(MainWindowController.splitRightAction(_:)),
        keyEquivalent: "d"
    )
    let splitDownItem = shellMenu.addItem(
        withTitle: "Split Down",
        action: #selector(MainWindowController.splitDownAction(_:)),
        keyEquivalent: "d"
    )
    splitDownItem.keyEquivalentModifierMask = [.shift, .command]
    shellMenu.addItem(.separator())
    shellMenu.addItem(
        withTitle: "Close Pane",
        action: #selector(MainWindowController.closePaneAction(_:)),
        keyEquivalent: "w"
    )
    shellItem.submenu = shellMenu
    mainMenu.addItem(shellItem)

    // ⌘C, ⌘V and ⌘A reach the focused pane only through the menu: AppKit
    // offers a key equivalent to the main menu, and nothing else sends these
    // down the responder chain. Every item has a nil target, so each one finds
    // whichever pane holds the focus.
    let editItem = NSMenuItem()
    let editMenu = NSMenu(title: "Edit")
    editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(
        withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a"
    )
    editItem.submenu = editMenu
    mainMenu.addItem(editItem)

    // ⌃⌘S is a menu shortcut, not something the split view controller offers
    // on its own, so the View menu is what makes it work. AppKit keeps the
    // item's title in step with the sidebar.
    let viewItem = NSMenuItem()
    let viewMenu = NSMenu(title: "View")
    let sidebarItem = viewMenu.addItem(
        withTitle: "Hide Sidebar",
        action: #selector(NSSplitViewController.toggleSidebar(_:)),
        keyEquivalent: "s"
    )
    sidebarItem.keyEquivalentModifierMask = [.control, .command]
    viewMenu.addItem(
        withTitle: "Switch Window…",
        action: #selector(MainWindowController.toggleSwitcherAction(_:)),
        keyEquivalent: "k"
    )
    viewMenu.addItem(.separator())

    let zoomItem = viewMenu.addItem(
        withTitle: "Toggle Zoom",
        action: #selector(MainWindowController.toggleZoomAction(_:)),
        keyEquivalent: "\r"
    )
    zoomItem.keyEquivalentModifierMask = [.shift, .command]
    viewMenu.addItem(.separator())

    viewMenu.addItem(
        withTitle: "Bigger",
        action: #selector(MainWindowController.increaseFontSizeAction(_:)),
        keyEquivalent: "+"
    )
    viewMenu.addItem(
        withTitle: "Smaller",
        action: #selector(MainWindowController.decreaseFontSizeAction(_:)),
        keyEquivalent: "-"
    )
    viewMenu.addItem(
        withTitle: "Actual Size",
        action: #selector(MainWindowController.resetFontSizeAction(_:)),
        keyEquivalent: "0"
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
