import AppKit

import Nd7CoreModel
import Nd7Shell
import Nd7TerminalSurface

let app = NSApplication.shared
app.setActivationPolicy(.regular)

// ⌘C, ⌘V and ⌘A reach the focused pane only through the menu: AppKit offers a
// key equivalent to the main menu, and nothing else sends these down the
// responder chain. Every item has a nil target, so each one finds whichever
// pane holds the focus.
let mainMenu = NSMenu()

let appItem = NSMenuItem()
let appMenu = NSMenu()
appMenu.addItem(
    withTitle: "Quit nd7", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"
)
appItem.submenu = appMenu
mainMenu.addItem(appItem)

let editItem = NSMenuItem()
let editMenu = NSMenu(title: "Edit")
editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
editMenu.addItem(
    withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a"
)
editItem.submenu = editMenu
mainMenu.addItem(editItem)

// ⌃⌘S is a menu shortcut, not something the split view controller offers on
// its own, so the View menu is what makes it work. AppKit keeps the item's
// title in step with the sidebar.
let viewItem = NSMenuItem()
let viewMenu = NSMenu(title: "View")
let sidebarItem = viewMenu.addItem(
    withTitle: "Hide Sidebar",
    action: #selector(NSSplitViewController.toggleSidebar(_:)),
    keyEquivalent: "s"
)
sidebarItem.keyEquivalentModifierMask = [.control, .command]
viewItem.submenu = viewMenu
mainMenu.addItem(viewItem)

app.mainMenu = mainMenu

let backend = LocalNd7Backend()
backend.seedSampleWorkspace()

let controller = MainWindowController(
    backend: backend,
    showing: backend.sessions[0].windows[0].id,
    factory: Nd7RenderSurfaceFactory()
)
controller.showWindow(nil)

// The executable has no bundle around it, so nothing else brings it to the
// front: without this the window opens behind whatever the user was in and
// the keyboard never reaches a terminal.
app.activate(ignoringOtherApps: true)
app.run()
