import AppKit
import SwiftUI

import Nd7CoreModel
import Nd7TerminalSurface

/// The app's window: a sidebar of the workspace's windows beside the panes of
/// whichever one is on screen. The titlebar is transparent and carries the
/// toolbar, and the content runs the whole height behind it.
///
/// Which workspace window is on screen is the controller's to say; everything
/// else about it comes from the backend, and is read again whenever the
/// workspace changes.
@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    /// The panes of every block the window has shown.
    public let registry: PaneRegistry

    /// User preferences observed live by the window, sidebar, panes, and
    /// Settings window.
    public let settings: AppSettings

    private let backend: any Nd7Backend
    private let host: NSWindow
    private let paneLayout = PaneLayoutView()
    private let shown: ShownWindow
    private var switcherView: NSView?
    private var settingsController: SettingsWindowController?
    private var paneTopConstraint: NSLayoutConstraint?
    private var paneLeadingConstraint: NSLayoutConstraint?
    private var paneTrailingConstraint: NSLayoutConstraint?
    private var paneBottomConstraint: NSLayoutConstraint?
    private var sidebarItemRef: NSSplitViewItem?
    private var sidebarCollapseObservation: NSKeyValueObservation?
    private var lastAppliedKeybindings: AimConfig.Keybindings?

    /// Whether the floating `⌘K` switcher overlay is currently on screen.
    public var isSwitcherVisible: Bool { switcherView != nil }

    public init(
        backend: any Nd7Backend,
        showing window: WindowID,
        factory: any TerminalSurfaceFactory,
        settings: AppSettings = AppSettings()
    ) {
        self.backend = backend
        self.settings = settings
        self.registry = PaneRegistry(backend: backend, factory: factory)
        self.shown = ShownWindow(id: window)

        let initialSize = NSSize(
            width: settings.config.window.width,
            height: settings.config.window.height
        )
        let host = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        host.titleVisibility = .hidden
        host.titlebarAppearsTransparent = true
        host.appearance = NSAppearance(named: settings.theme.isDark ? .darkAqua : .aqua)
        host.collectionBehavior.insert(.fullScreenPrimary)
        host.minSize = NSSize(width: 640, height: 420)
        host.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        self.host = host

        super.init(window: host)
        host.delegate = self

        let split = NSSplitViewController()
        host.contentViewController = split
        let sidebarItem = makeSidebarItem()
        sidebarItem.isCollapsed = !settings.config.window.sidebarVisible
        self.sidebarItemRef = sidebarItem
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(makeContentItem())

        sidebarCollapseObservation = sidebarItem.observe(\.isCollapsed, options: [.initial, .new]) {
            [weak self] item, _ in
            let collapsed = item.isCollapsed
            MainActor.assumeIsolated {
                self?.updateContentEdgeInsets(sidebarCollapsed: collapsed)
            }
        }

        // Handing the window a content view controller shrinks it to that
        // controller's fitting size, so the opening size is set afterwards.
        host.setContentSize(initialSize)
        if !sidebarItem.isCollapsed {
            split.splitView.setPosition(
                CGFloat(settings.config.window.sidebarWidth),
                ofDividerAt: 0
            )
        }
        host.center()

        let toolbar = NSToolbar(identifier: "nd7.main")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        host.toolbar = toolbar
        host.toolbarStyle = .unified

        followSettings()
        follow()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("MainWindowController is created in code, never from a nib")
    }

    /// Puts a workspace window on screen, with the keyboard in the pane it
    /// left the focus in.
    public func show(_ window: WindowID) {
        shown.id = window
        layOut()
    }

    /// The name a new session gets: the lowest number no session has taken.
    public nonisolated static func nextSessionLabel(taken: [String]) -> String {
        let used = Set(taken)
        var number = 1
        while used.contains("Session \(number)") {
            number += 1
        }
        return "Session \(number)"
    }

    public func windowWillClose(_ notification: Notification) {
        registry.closeAll()
    }

    public func windowWillUseStandardFrame(
        _ window: NSWindow, defaultFrame newFrame: NSRect
    ) -> NSRect {
        window.screen?.visibleFrame ?? newFrame
    }

    // MARK: - The two halves of the window

    private func makeSidebarItem() -> NSSplitViewItem {
        let sidebar = NSHostingController(
            rootView: SidebarView(
                backend: backend,
                shown: shown,
                settings: settings,
                select: { [weak self] window in self?.show(window) },
                openSettings: { [weak self] in self?.openSettingsAction(nil) }
            )
        )
        // Prevent SwiftUI's hosting controller from pushing min/max/intrinsic
        // constraints onto the NSWindow, and do not set preferredContentSize:
        // NSSplitViewController turns preferredContentSize.height into a
        // priority-501 equality constraint that locks the window's height.
        sidebar.sizingOptions = []

        let item = NSSplitViewItem(sidebarWithViewController: sidebar)
        item.minimumThickness = 180
        item.maximumThickness = 480
        item.holdingPriority = .defaultLow + 1
        item.titlebarSeparatorStyle = .none
        return item
    }

    /// The content split item: opts into macOS 26's floating inset Liquid Glass
    /// sidebar, while pinning the pane cards to the safe leading edge so they
    /// slide smoothly when the sidebar collapses.
    private func makeContentItem() -> NSSplitViewItem {
        let item = NSSplitViewItem(viewController: makeContentViewController())
        item.automaticallyAdjustsSafeAreaInsets = true
        item.titlebarSeparatorStyle = .none
        return item
    }

    /// The panes, kept clear of the floating inset sidebar by the leading safe
    /// area while rising beside the toolbar strip at the top, as in Rex.
    private func makeContentViewController() -> NSViewController {
        let content = NSViewController()
        content.view = NSView()
        paneLayout.translatesAutoresizingMaskIntoConstraints = false
        content.view.addSubview(paneLayout)

        let safe = content.view.safeAreaLayoutGuide
        let topConstraint = paneLayout.topAnchor.constraint(
            equalTo: content.view.topAnchor, constant: 0
        )
        let leadingConstraint = paneLayout.leadingAnchor.constraint(
            equalTo: safe.leadingAnchor, constant: 0
        )
        let trailingConstraint = paneLayout.trailingAnchor.constraint(
            equalTo: content.view.trailingAnchor, constant: 0
        )
        let bottomConstraint = paneLayout.bottomAnchor.constraint(
            equalTo: content.view.bottomAnchor, constant: 0
        )
        paneTopConstraint = topConstraint
        paneLeadingConstraint = leadingConstraint
        paneTrailingConstraint = trailingConstraint
        paneBottomConstraint = bottomConstraint
        NSLayoutConstraint.activate([
            leadingConstraint,
            trailingConstraint,
            topConstraint,
            bottomConstraint,
        ])

        paneLayout.onSplit = { [weak self] block, axis in
            self?.backend.splitBlock(block, axis: axis)
        }
        paneLayout.onToggleZoom = { [weak self] block in
            guard let self else { return }
            self.backend.focusBlock(block)
            self.backend.toggleZoom(in: self.shown.id)
        }
        paneLayout.onClose = { [weak self] block in
            self?.backend.closeBlock(block)
        }
        paneLayout.onResizeSplit = { [weak self] split, ratio in
            guard let self else { return }
            self.backend.setRatio(ratio, ofSplit: split, in: self.shown.id)
        }
        return content
    }

    // MARK: - Toolbar

    private static let switcher = NSToolbarItem.Identifier("nd7.switcher")
    private static let adder = NSToolbarItem.Identifier("nd7.new")

    public func toolbarDefaultItemIdentifiers(
        _ toolbar: NSToolbar
    ) -> [NSToolbarItem.Identifier] {
        // As in Rex, everything sits over the sidebar: the toggle beside the
        // traffic lights, the switcher and the adder at the sidebar's far edge.
        [.toggleSidebar, .flexibleSpace, Self.switcher, Self.adder, .sidebarTrackingSeparator]
    }

    public func toolbarAllowedItemIdentifiers(
        _ toolbar: NSToolbar
    ) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch identifier {
        case Self.switcher:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.image = NSImage(
                systemSymbolName: "command", accessibilityDescription: "Switch window"
            )
            item.label = "Switch"
            item.toolTip = "Switch Window (⌘K)"
            item.target = self
            item.action = #selector(toggleSwitcherAction(_:))
            return item

        case Self.adder:
            let item = NSMenuToolbarItem(itemIdentifier: identifier)
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New")
            item.label = "New"
            item.showsIndicator = false
            // The item opens a menu rather than sending an action, and
            // AppKit's own validation switches off an item with no action, so
            // this one opts out of it.
            item.autovalidates = false
            let menu = NSMenu()
            menu.addItem(
                withTitle: "New Window", action: #selector(newWindowAction(_:)), keyEquivalent: ""
            )
            menu.addItem(
                withTitle: "New Session", action: #selector(newSessionAction(_:)), keyEquivalent: ""
            )
            for entry in menu.items {
                entry.target = self
            }
            item.menu = menu
            return item

        default:
            // The sidebar toggle and the tracking separator are AppKit's own.
            return nil
        }
    }

    // MARK: - Window and pane actions

    /// Opens a shell in a new window of the session the screen is already in (⌘T).
    @objc public func newWindowAction(_ sender: Any?) {
        guard let session = backend.sessions.first(
            where: { $0.windows.contains { $0.id == shown.id } }
        ) else { return }
        let window = backend.newWindow(
            in: session.id,
            label: "Shell",
            workingDirectory: NSHomeDirectory(),
            program: .shell
        )
        if let window { show(window) }
    }

    /// Opens a shell in a session of its own (⇧⌘N).
    @objc public func newSessionAction(_ sender: Any?) {
        let session = backend.createSession(
            label: Self.nextSessionLabel(taken: backend.sessions.map(\.label)),
            workingDirectory: NSHomeDirectory(),
            program: .shell
        )
        if let window = backend.sessions.first(where: { $0.id == session })?.windows.first {
            show(window.id)
        }
    }

    /// Splits the focused pane side by side (⌘D).
    @objc public func splitRightAction(_ sender: Any?) {
        guard let block = currentFocusedBlock() else { return }
        backend.splitBlock(block, axis: .horizontal)
    }

    /// Splits the focused pane top and bottom (⇧⌘D).
    @objc public func splitDownAction(_ sender: Any?) {
        guard let block = currentFocusedBlock() else { return }
        backend.splitBlock(block, axis: .vertical)
    }

    /// Closes the focused pane, and its window or session if it was the last one (⌘W).
    @objc public func closePaneAction(_ sender: Any?) {
        guard let block = currentFocusedBlock() else { return }
        backend.closeBlock(block)
    }

    /// Zooms the focused pane to fill the window, or restores the split (⇧⌘↩).
    @objc public func toggleZoomAction(_ sender: Any?) {
        backend.toggleZoom(in: shown.id)
    }

    /// Moves focus to the pane on the left (⌥⌘←).
    @objc public func focusLeftAction(_ sender: Any?) {
        backend.moveFocus(.left, in: shown.id)
    }

    /// Moves focus to the pane on the right (⌥⌘→).
    @objc public func focusRightAction(_ sender: Any?) {
        backend.moveFocus(.right, in: shown.id)
    }

    /// Moves focus to the pane above (⌥⌘↑).
    @objc public func focusUpAction(_ sender: Any?) {
        backend.moveFocus(.up, in: shown.id)
    }

    /// Moves focus to the pane below (⌥⌘↓).
    @objc public func focusDownAction(_ sender: Any?) {
        backend.moveFocus(.down, in: shown.id)
    }

    /// Shows or hides the floating `⌘K` window switcher overlay.
    @objc public func toggleSwitcherAction(_ sender: Any?) {
        if switcherView != nil {
            dismissSwitcher()
        } else {
            presentSwitcher()
        }
    }

    /// Opens and focuses the Settings window (`⌘,`), creating the commented
    /// default `~/.config/aim/config.toml` template if it does not yet exist.
    @objc public func openSettingsAction(_ sender: Any?) {
        settings.ensureConfigFileExists()
        let controller = settingsController ?? SettingsWindowController(settings: settings)
        settingsController = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// Creates `~/.config/aim/config.toml` if missing and opens it in the
    /// user's default editor (`⇧⌘,`).
    @objc public func openConfigFileAction(_ sender: Any?) {
        settings.openConfigInEditor()
    }

    /// Reloads `~/.config/aim/config.toml` immediately (`⇧⌘R`).
    @objc public func reloadConfigAction(_ sender: Any?) {
        settings.reloadConfig()
    }

    /// Shows the Aim About panel with brand mark and version details.
    @objc public func showAboutAction(_ sender: Any?) {
        let credits = NSAttributedString(
            string: "\(AimBrand.subtitle)\n\(AimBrand.tagline)\n\(AimBrand.domain) · by ND7",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: AimBrand.productName,
            .applicationVersion: "0.1.0",
            .credits: credits,
        ]
        if let icon = AimBrand.applicationIcon() {
            options[.applicationIcon] = icon
        }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    /// Increases terminal font size (`⌘+`).
    @objc public func increaseFontSizeAction(_ sender: Any?) {
        settings.increaseFontSize()
    }

    /// Decreases terminal font size (`⌘-`).
    @objc public func decreaseFontSizeAction(_ sender: Any?) {
        settings.decreaseFontSize()
    }

    /// Resets terminal font size to the default (`⌘0`).
    @objc public func resetFontSizeAction(_ sender: Any?) {
        settings.resetFontSize()
    }

    private func presentSwitcher() {
        guard switcherView == nil, let container = host.contentView else { return }
        let overlay = NSHostingView(
            rootView: WindowSwitcherOverlay(
                backend: backend,
                shown: shown,
                onSelect: { [weak self] window in
                    self?.dismissSwitcher()
                    self?.show(window)
                },
                onDismiss: { [weak self] in
                    self?.dismissSwitcher()
                }
            )
        )
        overlay.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: container.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        switcherView = overlay
    }

    private func dismissSwitcher() {
        switcherView?.removeFromSuperview()
        switcherView = nil
        if let focused = currentFocusedBlock() {
            paneLayout.focus(focused)
        }
    }

    private func currentFocusedBlock() -> BlockID? {
        guard let window = backend.sessions.flatMap(\.windows).first(where: { $0.id == shown.id })
        else { return nil }
        return window.focusedBlock ?? window.layout.leaves.first
    }

    // MARK: - Following settings and workspace

    /// Applies theme, typography, padding, cursor, keybinding, and lifecycle
    /// preferences live whenever `AppSettings` or `config.toml` changes.
    private func followSettings() {
        withObservationTracking {
            let theme = settings.theme
            let appearanceName: NSAppearance.Name = theme.isDark ? .darkAqua : .aqua
            host.appearance = NSAppearance(named: appearanceName)
            host.backgroundColor = theme.windowBackgroundNSColor
            paneLayout.applyTheme(
                theme,
                showHeaders: settings.showPaneHeaders,
                contentPadding: CGFloat(settings.padding)
            )
            updateContentEdgeInsets(sidebarCollapsed: sidebarItemRef?.isCollapsed ?? false)
            registry.applyAppearance(settings.terminalAppearance)
            if let local = backend as? LocalNd7Backend {
                local.closeOnCleanExit = settings.closeOnCleanExit
            }
            if lastAppliedKeybindings != settings.keybindings {
                lastAppliedKeybindings = settings.keybindings
                if NSApp.mainMenu != nil {
                    NSApp.mainMenu = buildMainMenu(keybindings: settings.keybindings)
                }
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.followSettings() }
        }
    }

    private func updateContentEdgeInsets(sidebarCollapsed: Bool) {
        paneTopConstraint?.constant = sidebarCollapsed ? 38 : 0
        paneLeadingConstraint?.constant = 0
        paneTrailingConstraint?.constant = 0
        paneBottomConstraint?.constant = 0
    }

    /// Lays the shown window out and waits for the next change to the
    /// workspace, which brings us back here. Every change — a split, a closed
    /// block, a rename, the focus moving — is read off the model the same way.
    private func follow() {
        withObservationTracking {
            layOut()
        } onChange: { [weak self] in
            // The change is still being made, so the model is read back on the
            // next turn of the main actor, once it is in.
            Task { @MainActor in self?.follow() }
        }
    }

    /// Shows what the model now says about the window on screen. A window that
    /// is gone leaves the first one that remains; the last one leaves nothing
    /// to show, and the window closes.
    private func layOut() {
        registry.dropClosedBlocks()
        let windows = backend.sessions.flatMap(\.windows)
        guard let target = windows.first(where: { $0.id == shown.id }) ?? windows.first else {
            host.close()
            return
        }

        // Only on a real change: writing the same id back would wake the
        // sidebar, and this method with it, for nothing.
        if shown.id != target.id {
            shown.id = target.id
        }
        host.title = target.label
        paneLayout.show(
            layout: target.layout,
            blocks: target.blocks,
            panes: target.layout.leaves.reduce(into: [:]) { panes, block in
                panes[block] = registry.pane(for: block)
            },
            isSandboxed: backend.isSandboxed,
            zoomedBlock: target.zoomedBlock
        )
        if switcherView == nil, let focused = target.focusedBlock {
            paneLayout.focus(focused)
        }
    }
}
