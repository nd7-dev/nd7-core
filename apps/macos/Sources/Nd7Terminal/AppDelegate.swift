import AppKit
import Foundation
import QuartzCore

final class TerminalWindowController: NSWindowController, NSWindowDelegate {
    let terminalView: TerminalView

    init(
        frame: NSRect = NSRect(x: 0, y: 0, width: 960, height: 600),
        executable: String = "/bin/zsh",
        arguments: [String] = ["-l"],
        onFrameOnScreen: ((UInt64, CFTimeInterval) -> Void)? = nil
    ) {
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        let window = NSWindow(
            contentRect: frame,
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        window.title = "nd7"
        window.backgroundColor = NSColor(srgbRed: 0x11 / 255.0, green: 0x13 / 255.0, blue: 0x18 / 255.0, alpha: 1.0)
        window.center()

        let view = TerminalView(frame: window.contentLayoutRect)
        view.autoresizingMask = [.width, .height]
        view.shellExecutable = executable
        view.shellArguments = arguments
        // Installed before the view joins the window, because the surface is created and
        // the first frame presented as soon as it does.
        view.onFrameOnScreen = onFrameOnScreen
        window.contentView = view
        self.terminalView = view

        super.init(window: window)
        window.delegate = self

        view.onProcessExit = { [weak window] _ in
            window?.close()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowDidBecomeKey(_ notification: Notification) {
        terminalView.setFocused(true)
    }

    func windowDidResignKey(_ notification: Notification) {
        terminalView.setFocused(false)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let processStartSec: CFTimeInterval
    private let benchMode: BenchMode?
    private var benchRunner: BenchRunner?
    private var controllers: [TerminalWindowController] = []

    init(processStartSec: CFTimeInterval, benchMode: BenchMode?) {
        self.processStartSec = processStartSec
        self.benchMode = benchMode
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()
        if let benchMode {
            let runner = BenchRunner(mode: benchMode, processStartSec: processStartSec)
            benchRunner = runner
            runner.start()
        } else {
            openNewWindow()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    @objc func newWindowAction(_ sender: Any?) {
        openNewWindow()
    }

    private func openNewWindow() {
        let controller = TerminalWindowController()
        controllers.append(controller)
        controller.showWindow(nil)
    }

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit nd7", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // Shell menu
        let shellItem = NSMenuItem()
        let shellMenu = NSMenu(title: "Shell")
        shellMenu.addItem(withTitle: "New Window", action: #selector(newWindowAction(_:)), keyEquivalent: "n")
        shellMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        shellItem.submenu = shellMenu
        mainMenu.addItem(shellItem)

        // Edit menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(TerminalView.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(TerminalView.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // View menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(withTitle: "Bigger", action: #selector(TerminalView.increaseFontSize(_:)), keyEquivalent: "+")
        viewMenu.addItem(withTitle: "Smaller", action: #selector(TerminalView.decreaseFontSize(_:)), keyEquivalent: "-")
        viewMenu.addItem(withTitle: "Actual Size", action: #selector(TerminalView.resetFontSize(_:)), keyEquivalent: "0")
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        NSApp.mainMenu = mainMenu
    }
}
