import AppKit
import SwiftUI

import Nd7CoreModel
import Nd7TerminalSurface

/// The app's window: a translucent frosted-glass base layer carrying the
/// session/window list directly on the back layer, with each terminal window
/// floating on the front layer as a popped-up Liquid Glass card.
@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate {
    /// The panes of every block the window has shown.
    public let registry: PaneRegistry

    /// User preferences observed live by the window, back-layer rail, panes, and
    /// Settings window.
    public let settings: AppSettings

    private let backend: any Nd7Backend
    private let host: NSWindow
    private let baseEffectView = NSVisualEffectView()
    private let baseTintView = NSView()
    private let titlebarDragStrip = TitlebarDragView()
    private let railResizeHandle = RailResizeHandleView()
    private let collapsedToggleButton = NSButton()
    private let paneLayout = PaneLayoutView()
    private let shown: ShownWindow
    private var railController: NSHostingController<SidebarView>?
    private var railWidthConstraint: NSLayoutConstraint?
    private var paneTopConstraint: NSLayoutConstraint?
    private var paneLeadingConstraint: NSLayoutConstraint?
    private var switcherView: NSView?
    private var settingsController: SettingsWindowController?
    private var railWidth: CGFloat
    private var isRailCollapsed: Bool
    private var lastAppliedKeybindings: AimConfig.Keybindings?

    private static let minRailWidth: CGFloat = 180
    private static let maxRailWidth: CGFloat = 380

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
        self.railWidth = min(
            Self.maxRailWidth,
            max(Self.minRailWidth, CGFloat(settings.config.window.sidebarWidth))
        )
        self.isRailCollapsed = !settings.config.window.sidebarVisible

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
        host.isOpaque = false
        host.backgroundColor = .clear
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

        setUpLayers()
        host.setContentSize(initialSize)
        host.center()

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

    // MARK: - Two-layer window layout

    private func setUpLayers() {
        // 1. Back layer: full-window behind-window frosted vibrancy + theme tint.
        baseEffectView.blendingMode = .behindWindow
        baseEffectView.state = .active
        baseEffectView.material = .underWindowBackground
        baseEffectView.autoresizingMask = [.width, .height]
        host.contentView = baseEffectView

        baseTintView.wantsLayer = true
        baseTintView.translatesAutoresizingMaskIntoConstraints = false
        baseEffectView.addSubview(baseTintView)

        // Invisible drag strip along the top edge of the back layer so dragging
        // moves the window and double-clicking zooms it.
        titlebarDragStrip.translatesAutoresizingMaskIntoConstraints = false
        baseEffectView.addSubview(titlebarDragStrip)

        // 2. Session & window list directly on the back layer (no sidebar box).
        let rail = NSHostingController(
            rootView: SidebarView(
                backend: backend,
                shown: shown,
                settings: settings,
                select: { [weak self] window in self?.show(window) },
                toggleRail: { [weak self] in self?.toggleSidebar(nil) },
                toggleSwitcher: { [weak self] in self?.toggleSwitcherAction(nil) },
                newWindow: { [weak self] in self?.newWindowAction(nil) },
                newSession: { [weak self] in self?.newSessionAction(nil) },
                openSettings: { [weak self] in self?.openSettingsAction(nil) }
            )
        )
        rail.sizingOptions = []
        rail.view.wantsLayer = true
        rail.view.layer?.backgroundColor = NSColor.clear.cgColor
        rail.view.translatesAutoresizingMaskIntoConstraints = false
        self.railController = rail
        baseEffectView.addSubview(rail.view)

        // Compact toggle button shown next to the traffic lights only while the
        // back-layer list is collapsed.
        collapsedToggleButton.bezelStyle = .accessoryBarAction
        collapsedToggleButton.isBordered = false
        collapsedToggleButton.imagePosition = .imageOnly
        collapsedToggleButton.image = NSImage(
            systemSymbolName: "sidebar.left",
            accessibilityDescription: "Show Sidebar"
        )?.withSymbolConfiguration(.init(pointSize: 12.5, weight: .medium))
        collapsedToggleButton.toolTip = "Toggle Sidebar (⌃⌘S)"
        collapsedToggleButton.target = self
        collapsedToggleButton.action = #selector(toggleSidebar(_:))
        collapsedToggleButton.translatesAutoresizingMaskIntoConstraints = false
        baseEffectView.addSubview(collapsedToggleButton)

        // 3. Front layer: popped-up Liquid Glass terminal windows.
        paneLayout.translatesAutoresizingMaskIntoConstraints = false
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
        baseEffectView.addSubview(paneLayout)

        // Invisible drag strip between the back-layer rail and front panes.
        railResizeHandle.translatesAutoresizingMaskIntoConstraints = false
        railResizeHandle.onDrag = { [weak self] x in
            guard let self, !self.isRailCollapsed else { return }
            let clamped = min(Self.maxRailWidth, max(Self.minRailWidth, x))
            self.railWidth = clamped
            self.railWidthConstraint?.constant = clamped
        }
        baseEffectView.addSubview(railResizeHandle)

        let railWidth = rail.view.widthAnchor.constraint(
            equalToConstant: isRailCollapsed ? 0 : self.railWidth
        )
        let paneTop = paneLayout.topAnchor.constraint(
            equalTo: baseEffectView.topAnchor,
            constant: isRailCollapsed ? 30 : 6
        )
        let paneLeading = paneLayout.leadingAnchor.constraint(
            equalTo: rail.view.trailingAnchor,
            constant: isRailCollapsed ? 6 : 2
        )
        self.railWidthConstraint = railWidth
        self.paneTopConstraint = paneTop
        self.paneLeadingConstraint = paneLeading

        NSLayoutConstraint.activate([
            baseTintView.leadingAnchor.constraint(equalTo: baseEffectView.leadingAnchor),
            baseTintView.trailingAnchor.constraint(equalTo: baseEffectView.trailingAnchor),
            baseTintView.topAnchor.constraint(equalTo: baseEffectView.topAnchor),
            baseTintView.bottomAnchor.constraint(equalTo: baseEffectView.bottomAnchor),

            titlebarDragStrip.leadingAnchor.constraint(equalTo: baseEffectView.leadingAnchor),
            titlebarDragStrip.trailingAnchor.constraint(equalTo: baseEffectView.trailingAnchor),
            titlebarDragStrip.topAnchor.constraint(equalTo: baseEffectView.topAnchor),
            titlebarDragStrip.heightAnchor.constraint(equalToConstant: 36),

            rail.view.leadingAnchor.constraint(equalTo: baseEffectView.leadingAnchor),
            rail.view.topAnchor.constraint(equalTo: baseEffectView.topAnchor),
            rail.view.bottomAnchor.constraint(equalTo: baseEffectView.bottomAnchor),
            railWidth,

            collapsedToggleButton.leadingAnchor.constraint(
                equalTo: baseEffectView.leadingAnchor, constant: 74
            ),
            collapsedToggleButton.topAnchor.constraint(
                equalTo: baseEffectView.topAnchor, constant: 2
            ),
            collapsedToggleButton.widthAnchor.constraint(equalToConstant: 24),
            collapsedToggleButton.heightAnchor.constraint(equalToConstant: 24),

            paneLeading,
            paneTop,
            paneLayout.trailingAnchor.constraint(
                equalTo: baseEffectView.trailingAnchor, constant: -6
            ),
            paneLayout.bottomAnchor.constraint(
                equalTo: baseEffectView.bottomAnchor, constant: -6
            ),

            railResizeHandle.centerXAnchor.constraint(equalTo: rail.view.trailingAnchor),
            railResizeHandle.topAnchor.constraint(equalTo: baseEffectView.topAnchor, constant: 38),
            railResizeHandle.bottomAnchor.constraint(equalTo: baseEffectView.bottomAnchor),
            railResizeHandle.widthAnchor.constraint(equalToConstant: 6),
        ])

        updateRailVisibility()
    }

    private func updateRailVisibility() {
        railWidthConstraint?.constant = isRailCollapsed ? 0 : railWidth
        railController?.view.isHidden = isRailCollapsed
        railResizeHandle.isHidden = isRailCollapsed
        collapsedToggleButton.isHidden = !isRailCollapsed
        paneTopConstraint?.constant = isRailCollapsed ? 30 : 6
        paneLeadingConstraint?.constant = isRailCollapsed ? 6 : 2
    }

    // MARK: - Window and pane actions

    /// Shows or hides the back-layer session list (⌃⌘S).
    @objc public func toggleSidebar(_ sender: Any?) {
        isRailCollapsed.toggle()
        updateRailVisibility()
    }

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
            baseTintView.layer?.backgroundColor = theme.baseLayerTintColor.cgColor
            collapsedToggleButton.contentTintColor = theme.foregroundNSColor.withAlphaComponent(0.65)
            paneLayout.applyTheme(
                theme,
                showHeaders: settings.showPaneHeaders,
                contentPadding: CGFloat(settings.padding)
            )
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
        // rail, and this method with it, for nothing.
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

/// Top-edge back-layer drag strip: dragging moves the window, double-clicking
/// zooms/maximizes it.
@MainActor
private final class TitlebarDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.performZoom(nil)
        } else {
            window?.performDrag(with: event)
        }
    }
}

/// Invisible vertical drag strip between the back-layer session list and the
/// front-layer Liquid Glass terminal windows.
@MainActor
private final class RailResizeHandleView: NSView {
    var onDrag: ((CGFloat) -> Void)?

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        report(event)
    }

    override func mouseDragged(with event: NSEvent) {
        report(event)
    }

    private func report(_ event: NSEvent) {
        guard let superview else { return }
        let point = superview.convert(event.locationInWindow, from: nil)
        onDrag?(point.x)
    }
}
