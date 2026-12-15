import AppKit
import Darwin
import SwiftUI

import Nd7CoreModel
import Nd7TerminalSurface

/// Applies a pure, tint-free behind-window Gaussian blur radius via SkyLight's
/// `CGSSetWindowBackgroundBlurRadius` (matching Ghostty, Alacritty, and Rex)
/// without macOS `NSVisualEffectView`'s opaque grey vibrancy plate.
private enum CGSWindowBlur {
    private typealias MainConnFn = @convention(c) () -> UInt32
    private typealias SetBlurFn = @convention(c) (UInt32, Int32, Int32) -> Int32

    private static let symbols: (mainConn: MainConnFn, setBlur: SetBlurFn)? = {
        let handle = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            RTLD_LAZY
        )
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard
            let mainPtr = dlsym(handle, "CGSMainConnectionID")
                ?? dlsym(rtldDefault, "CGSMainConnectionID"),
            let blurPtr = dlsym(handle, "CGSSetWindowBackgroundBlurRadius")
                ?? dlsym(rtldDefault, "CGSSetWindowBackgroundBlurRadius")
        else {
            return nil
        }
        return (
            unsafeBitCast(mainPtr, to: MainConnFn.self),
            unsafeBitCast(blurPtr, to: SetBlurFn.self)
        )
    }()

    @discardableResult
    static func apply(windowNumber: Int, radius: Int32) -> Bool {
        guard windowNumber > 0, let symbols else { return false }
        let conn = symbols.mainConn()
        return symbols.setBlur(conn, Int32(windowNumber), max(0, radius)) == 0
    }
}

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

    /// Native macOS notification & Dock badge coordinator (OSC 9/777 + agent status).
    public let notifications: AimNotificationCenter

    private let backend: any Nd7Backend
    private let factory: any TerminalSurfaceFactory
    private let host: AimWindow
    private let rootView = NSView()
    private let baseEffectView = NSVisualEffectView()
    private let baseTintView = NSView()
    private let baseTintMask = CAShapeLayer()
    private let titlebarDragStrip = TitlebarDragView()
    private let railResizeHandle = RailResizeHandleView()
    private let collapsedToggleButton = NSButton()
    private let paneLayout = PaneLayoutView()
    private let shown: ShownWindow
    private let railEditing = RailEditingState()
    private let statsMonitor = SystemStatsMonitor()
    private var railController: NSHostingController<SidebarView>?
    private var railWidthConstraint: NSLayoutConstraint?
    private var paneTopConstraint: NSLayoutConstraint?
    private var paneLeadingConstraint: NSLayoutConstraint?
    private var switcherView: NSView?
    private var quickActionsView: NSView?
    private var settingsController: SettingsWindowController?
    private var railWidth: CGFloat
    private var isRailCollapsed: Bool
    private var lastAppliedKeybindings: AimConfig.Keybindings?

    private static let minRailWidth: CGFloat = 180
    private static let maxRailWidth: CGFloat = 380

    /// Whether the floating `⌘K` switcher overlay is currently on screen.
    public var isSwitcherVisible: Bool { switcherView != nil }

    /// Whether the floating `⌃⇧P` Quick Actions palette is currently on screen.
    public var isQuickActionsVisible: Bool { quickActionsView != nil }

    /// Whether the back-layer session rail is currently collapsed.
    public var isSidebarCollapsed: Bool { isRailCollapsed }

    public init(
        backend: any Nd7Backend,
        showing window: WindowID,
        factory: any TerminalSurfaceFactory,
        settings: AppSettings = AppSettings(),
        notificationCenter: AimNotificationCenter? = nil
    ) {
        self.backend = backend
        self.factory = factory
        self.settings = settings
        self.notifications = notificationCenter ?? AimNotificationCenter(settings: settings)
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
        let host = AimWindow(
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
        host.onKeyDownIntercept = { [weak self] event in
            self?.handleWindowKeyDown(event) ?? false
        }

        setUpLayers()
        host.setContentSize(initialSize)
        host.layoutIfNeeded()
        host.center()

        wireNotifications()
        followSettings()
        follow()
    }

    private func wireNotifications() {
        notifications.requestAuthorizationIfNeeded()
        notifications.onSelectTarget = { [weak self] windowID, blockID in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.host.makeKeyAndOrderFront(nil)
            if let windowID {
                self.show(windowID)
            }
            if let blockID {
                self.backend.focusBlock(blockID)
                self.paneLayout.focus(blockID)
            }
        }
        notifications.onResolvePermission = { [weak self] requestID, approved, scope in
            self?.backend.resolvePermission(
                requestID,
                approved: approved,
                scope: scope,
                channel: .macosNotification,
                note: nil
            )
        }
        registry.onDesktopNotification = { [weak self] blockID, title, body in
            guard let self else { return }
            let isFocused = NSApp.isActive
                && self.host.isKeyWindow
                && self.currentFocusedBlock() == blockID
                && (self.currentWindow()?.blocks[blockID] != nil)
            self.notifications.handleOSCNotification(
                title: title,
                body: body,
                blockID: blockID,
                sessions: self.backend.sessions,
                isBlockActivelyFocused: isFocused
            )
        }
        registry.onBell = { [weak self] blockID in
            guard let self else { return }
            let isFocused = NSApp.isActive
                && self.host.isKeyWindow
                && self.currentFocusedBlock() == blockID
                && (self.currentWindow()?.blocks[blockID] != nil)
            let notified = self.notifications.handleBell(
                blockID: blockID,
                sessions: self.backend.sessions,
                isBlockActivelyFocused: isFocused
            )
            if !notified && isFocused {
                NSSound.beep()
            }
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("MainWindowController is created in code, never from a nib")
    }

    /// Puts a workspace window on screen, auto-unfolding its parent session in
    /// the rail if folded, with the keyboard in the pane it left the focus in.
    public func show(_ window: WindowID) {
        if let parent = backend.sessions.first(where: { $0.windows.contains { $0.id == window } }) {
            settings.setSessionFolded(parent.id, folded: false)
        }
        shown.id = window
        notifications.markWindowViewed(window, in: backend.sessions)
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
        statsMonitor.stop()
        registry.closeAll()
    }

    public func windowDidChangeOcclusionState(_ notification: Notification) {
        syncStatsMonitorPauseState()
    }

    public func windowDidMiniaturize(_ notification: Notification) {
        syncStatsMonitorPauseState()
    }

    public func windowDidDeminiaturize(_ notification: Notification) {
        syncStatsMonitorPauseState()
    }

    public func windowDidResize(_ notification: Notification) {
        updateBaseTintMask()
        applyWindowBackdrop()
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        applyWindowBackdrop()
        updateBaseTintMask()
        paneLayout.setWindowFocused(true)
        notifications.markWindowViewed(shown.id, in: backend.sessions)
    }

    public func windowDidResignKey(_ notification: Notification) {
        paneLayout.setWindowFocused(false)
    }

    public func windowWillUseStandardFrame(
        _ window: NSWindow, defaultFrame newFrame: NSRect
    ) -> NSRect {
        window.screen?.visibleFrame ?? newFrame
    }

    // MARK: - Two-layer window layout

    private func setUpLayers() {
        // 1. Root transparent host view + optional behind-window frosted blur +
        // subtle theme tint layer so translucent terminal panes show the
        // blurred desktop wallpaper smoothly through without double-darkening.
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.clear.cgColor
        rootView.autoresizingMask = [.width, .height]
        host.contentView = rootView

        baseEffectView.blendingMode = .behindWindow
        baseEffectView.state = .active
        baseEffectView.material = .underWindowBackground
        baseEffectView.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(baseEffectView)

        baseTintView.wantsLayer = true
        baseTintView.translatesAutoresizingMaskIntoConstraints = false
        baseTintMask.fillRule = .evenOdd
        rootView.addSubview(baseTintView)

        // Invisible drag strip along the top edge of the back layer so dragging
        // moves the window and double-clicking zooms it.
        titlebarDragStrip.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(titlebarDragStrip)

        // 2. Session & window list directly on the back layer (no sidebar box).
        let rail = NSHostingController(
            rootView: SidebarView(
                backend: backend,
                shown: shown,
                editing: railEditing,
                settings: settings,
                statsMonitor: statsMonitor,
                select: { [weak self] window in self?.show(window) },
                toggleRail: { [weak self] in self?.toggleSidebar(nil) },
                toggleSwitcher: { [weak self] in self?.toggleSwitcherAction(nil) },
                newWindow: { [weak self] in self?.newWindowAction(nil) },
                newWindowInSession: { [weak self] sessionID in
                    self?.newWindow(inSession: sessionID)
                },
                newSession: { [weak self] in self?.newSessionAction(nil) },
                renameSession: { [weak self] sessionID, label in
                    self?.backend.renameSession(sessionID, label: label)
                },
                renameWindow: { [weak self] windowID, label in
                    self?.backend.setLabel(label, forWindow: windowID)
                },
                moveSession: { [weak self] sessionID, index in
                    self?.backend.moveSession(sessionID, toIndex: index)
                },
                moveWindow: { [weak self] windowID, targetSessionID, index in
                    self?.backend.moveWindow(windowID, toSession: targetSessionID, atIndex: index)
                },
                splitWindow: { [weak self] windowID, axis in
                    self?.splitWindow(windowID, axis: axis)
                },
                duplicateWindow: { [weak self] sessionID, window in
                    self?.duplicateWindow(window, in: sessionID)
                },
                closeWindow: { [weak self] windowID, sessionID in
                    self?.backend.closeWindow(windowID, in: sessionID)
                },
                destroySession: { [weak self] session in
                    self?.requestDestroySession(session)
                },
                onFinishEditing: { [weak self] in
                    self?.refocusCurrentTerminal()
                },
                openSettings: { [weak self] in self?.openSettingsAction(nil) }
            )
        )
        rail.sizingOptions = []
        rail.view.wantsLayer = true
        rail.view.layer?.backgroundColor = NSColor.clear.cgColor
        rail.view.translatesAutoresizingMaskIntoConstraints = false
        self.railController = rail
        rootView.addSubview(rail.view)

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
        rootView.addSubview(collapsedToggleButton)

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
        paneLayout.onSwapBlocks = { [weak self] a, b in
            guard let self else { return }
            self.backend.swapBlocks(a, b, in: self.shown.id)
        }
        paneLayout.onResolvePermission = { [weak self] requestID, approved, scope in
            self?.backend.resolvePermission(
                requestID,
                approved: approved,
                scope: scope,
                channel: .macosApp,
                note: nil
            )
        }
        paneLayout.onLayoutChanged = { [weak self] in
            self?.updateBaseTintMask()
        }
        rootView.addSubview(paneLayout)

        // Invisible drag strip between the back-layer rail and front panes.
        railResizeHandle.translatesAutoresizingMaskIntoConstraints = false
        railResizeHandle.onDrag = { [weak self] x in
            guard let self, !self.isRailCollapsed else { return }
            let clamped = min(Self.maxRailWidth, max(Self.minRailWidth, x))
            self.railWidth = clamped
            self.railWidthConstraint?.constant = clamped
            self.rootView.layoutSubtreeIfNeeded()
            self.updateBaseTintMask()
        }
        rootView.addSubview(railResizeHandle)

        let railWidth = rail.view.widthAnchor.constraint(
            equalToConstant: isRailCollapsed ? 0 : self.railWidth
        )
        let paneTop = paneLayout.topAnchor.constraint(
            equalTo: rootView.topAnchor,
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
            baseEffectView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            baseEffectView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            baseEffectView.topAnchor.constraint(equalTo: rootView.topAnchor),
            baseEffectView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),

            baseTintView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            baseTintView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            baseTintView.topAnchor.constraint(equalTo: rootView.topAnchor),
            baseTintView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),

            titlebarDragStrip.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            titlebarDragStrip.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            titlebarDragStrip.topAnchor.constraint(equalTo: rootView.topAnchor),
            titlebarDragStrip.heightAnchor.constraint(equalToConstant: 36),

            rail.view.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            rail.view.topAnchor.constraint(equalTo: rootView.topAnchor),
            rail.view.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            railWidth,

            collapsedToggleButton.leadingAnchor.constraint(
                equalTo: rootView.leadingAnchor, constant: 74
            ),
            collapsedToggleButton.topAnchor.constraint(
                equalTo: rootView.topAnchor, constant: 2
            ),
            collapsedToggleButton.widthAnchor.constraint(equalToConstant: 24),
            collapsedToggleButton.heightAnchor.constraint(equalToConstant: 24),

            paneLeading,
            paneTop,
            paneLayout.trailingAnchor.constraint(
                equalTo: rootView.trailingAnchor, constant: -6
            ),
            paneLayout.bottomAnchor.constraint(
                equalTo: rootView.bottomAnchor, constant: -6
            ),

            railResizeHandle.centerXAnchor.constraint(equalTo: rail.view.trailingAnchor),
            railResizeHandle.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 38),
            railResizeHandle.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            railResizeHandle.widthAnchor.constraint(equalToConstant: 6),
        ])

        updateRailVisibility()
    }

    private func updateRailVisibility(animated: Bool = false) {
        let targetWidth: CGFloat = isRailCollapsed ? 0 : railWidth
        let targetPaneTop: CGFloat = isRailCollapsed ? 30 : 6
        let targetPaneLeading: CGFloat = isRailCollapsed ? 6 : 2

        if animated && settings.animationStyle.isEnabled && host.isVisible {
            let duration = 0.18 * settings.animationStyle.durationMultiplier
            let collapsing = isRailCollapsed
            if !collapsing {
                railController?.view.isHidden = false
                railController?.view.alphaValue = 0
                railResizeHandle.isHidden = false
            } else {
                collapsedToggleButton.isHidden = false
                collapsedToggleButton.alphaValue = 0
            }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                context.allowsImplicitAnimation = true
                railWidthConstraint?.animator().constant = targetWidth
                paneTopConstraint?.animator().constant = targetPaneTop
                paneLeadingConstraint?.animator().constant = targetPaneLeading
                railController?.view.animator().alphaValue = collapsing ? 0 : 1
                collapsedToggleButton.animator().alphaValue = collapsing ? 1 : 0
                rootView.layoutSubtreeIfNeeded()
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.railController?.view.isHidden = self.isRailCollapsed
                    self.railResizeHandle.isHidden = self.isRailCollapsed
                    self.collapsedToggleButton.isHidden = !self.isRailCollapsed
                    self.updateBaseTintMask()
                    self.syncStatsMonitorPauseState()
                }
            })
            updateBaseTintMask()
            syncStatsMonitorPauseState()
            return
        }

        railWidthConstraint?.constant = targetWidth
        railController?.view.isHidden = isRailCollapsed
        railController?.view.alphaValue = isRailCollapsed ? 0 : 1
        railResizeHandle.isHidden = isRailCollapsed
        collapsedToggleButton.isHidden = !isRailCollapsed
        collapsedToggleButton.alphaValue = isRailCollapsed ? 1 : 0
        paneTopConstraint?.constant = targetPaneTop
        paneLeadingConstraint?.constant = targetPaneLeading
        rootView.layoutSubtreeIfNeeded()
        updateBaseTintMask()
        syncStatsMonitorPauseState()
    }

    private func syncStatsMonitorPauseState() {
        let windowHidden = host.isMiniaturized
            || (host.isVisible && !host.occlusionState.contains(.visible))
        statsMonitor.setPaused(isRailCollapsed || windowHidden)
    }

    // MARK: - Window and pane actions

    /// Shows or hides the back-layer session list (⌃⌘S).
    @objc public func toggleSidebar(_ sender: Any?) {
        isRailCollapsed.toggle()
        updateRailVisibility(animated: true)
    }

    /// Tracks the reason for the next window-stage transition (new window, new
    /// session, or regular window switch) so `PaneLayoutView` picks the matching
    /// choreography on the upcoming `layOut()` pass.
    private var pendingPaneTransition: PaneTransitionHint = .automatic

    /// Opens a shell in a new window of the session the screen is already in (⌘T),
    /// inheriting the active pane's working directory.
    @objc public func newWindowAction(_ sender: Any?) {
        guard let session = backend.sessions.first(
            where: { $0.windows.contains { $0.id == shown.id } }
        ) else { return }
        let window = backend.newWindow(
            in: session.id,
            label: "Shell",
            workingDirectory: currentWorkingDirectory(),
            program: .shell
        )
        if let window {
            pendingPaneTransition = .newWindow
            show(window)
        }
    }

    /// Opens a shell in a session of its own (⇧⌘N), inheriting the active
    /// pane's working directory.
    @objc public func newSessionAction(_ sender: Any?) {
        let session = backend.createSession(
            label: Self.nextSessionLabel(taken: backend.sessions.map(\.label)),
            workingDirectory: currentWorkingDirectory(),
            program: .shell
        )
        if let window = backend.sessions.first(where: { $0.id == session })?.windows.first {
            pendingPaneTransition = .newSession
            show(window.id)
        }
    }

    /// Starts inline renaming for the active session (`⇧⌘E`), expanding the
    /// back-layer rail first if collapsed.
    @objc public func renameSessionAction(_ sender: Any?) {
        guard let session = currentSession() else { return }
        if isRailCollapsed {
            isRailCollapsed = false
            updateRailVisibility()
        }
        if let railView = railController?.view {
            host.makeFirstResponder(railView)
        }
        railEditing.beginRenaming(session: session)
    }

    private func refocusCurrentTerminal() {
        guard switcherView == nil, quickActionsView == nil, railEditing.target == nil,
              let focused = currentFocusedBlock()
        else { return }
        paneLayout.focus(focused)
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
            dismissQuickActions(refocusTerminal: false)
            presentSwitcher()
        }
    }

    /// Shows or hides the floating `⌃⇧P` Quick Actions command palette.
    @objc public func toggleQuickActionsAction(_ sender: Any?) {
        if quickActionsView != nil {
            dismissQuickActions()
        } else {
            dismissSwitcher(refocusTerminal: false)
            presentQuickActions()
        }
    }

    /// Opens and focuses the Settings window (`⌘,`), creating the commented
    /// default `~/.config/aim/config.toml` template if it does not yet exist.
    @objc public func openSettingsAction(_ sender: Any?) {
        openSettings(section: nil)
    }

    private func openSettings(section: SettingsSection?) {
        settings.ensureConfigFileExists()
        let controller = settingsController ?? SettingsWindowController(
            settings: settings,
            onSendTestNotification: { [weak self] in
                self?.notifications.sendTestNotification()
            }
        )
        settingsController = controller
        if let section {
            controller.selectSection(section)
        }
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
        let shortVersion =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "0.1.0-canary.4"
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: AimBrand.productName,
            .applicationVersion: shortVersion,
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
                settings: settings,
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
        host.makeFirstResponder(overlay)
        animateOverlayIn(overlay)
    }

    private func animateOverlayIn(_ overlay: NSView) {
        guard settings.animationStyle.isEnabled, host.isVisible else { return }
        overlay.wantsLayer = true
        overlay.layoutSubtreeIfNeeded()
        guard let layer = overlay.layer else { return }
        let duration = 0.15 * settings.animationStyle.durationMultiplier
        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = Float(0)
        opacityAnim.toValue = Float(1)
        opacityAnim.duration = duration
        opacityAnim.timingFunction = timing
        layer.add(opacityAnim, forKey: "aimOverlayFadeIn")

        let bounds = layer.bounds
        let cx = bounds.midX
        let cy = bounds.midY
        var start = CATransform3DIdentity
        start = CATransform3DTranslate(start, cx, cy, 0)
        start = CATransform3DScale(start, 0.97, 0.97, 1)
        start = CATransform3DTranslate(start, -cx, -cy + 6, 0)

        let scaleAnim = CABasicAnimation(keyPath: "transform")
        scaleAnim.fromValue = NSValue(caTransform3D: start)
        scaleAnim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        scaleAnim.duration = duration
        scaleAnim.timingFunction = timing
        layer.add(scaleAnim, forKey: "aimOverlayPopIn")
    }

    private func removeOverlay(_ overlay: NSView?) {
        guard let overlay else { return }
        guard settings.animationStyle.isEnabled, host.isVisible else {
            overlay.removeFromSuperview()
            return
        }
        let duration = 0.10 * settings.animationStyle.durationMultiplier
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            overlay.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                overlay.removeFromSuperview()
            }
        })
    }

    private func dismissSwitcher(refocusTerminal: Bool = true) {
        let overlay = switcherView
        switcherView = nil
        removeOverlay(overlay)
        if refocusTerminal, let focused = currentFocusedBlock() {
            paneLayout.focus(focused)
        }
    }

    private func presentQuickActions() {
        guard quickActionsView == nil, let container = host.contentView else { return }
        let overlay = NSHostingView(
            rootView: QuickActionsOverlay(
                items: quickActionItems(),
                currentWindowTitle: currentWindow()?.label ?? "Shell",
                currentSessionTitle: currentSession()?.label ?? "Session 1",
                settings: settings,
                onRun: { [weak self] actionID in
                    self?.dismissQuickActions(refocusTerminal: true)
                    self?.runQuickAction(id: actionID)
                },
                onRenameWindow: { [weak self] newTitle in
                    guard let self else { return }
                    self.backend.setLabel(newTitle, forWindow: self.shown.id)
                },
                onRenameSession: { [weak self] newTitle in
                    guard let self, let session = self.currentSession() else { return }
                    self.backend.renameSession(session.id, label: newTitle)
                },
                onDismiss: { [weak self] in
                    self?.dismissQuickActions()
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
        quickActionsView = overlay
        host.makeFirstResponder(overlay)
        animateOverlayIn(overlay)
    }

    private func dismissQuickActions(refocusTerminal: Bool = true) {
        let overlay = quickActionsView
        quickActionsView = nil
        removeOverlay(overlay)
        if refocusTerminal, let focused = currentFocusedBlock() {
            paneLayout.focus(focused)
        }
    }

    /// Intercepts non-Command Quick Actions shortcuts (`⌃⇧P` secondary alias by
    /// default, or any custom non-Command `[keybindings] quick_actions` override)
    /// before AppKit forwards `keyDown` to the terminal PTY. The primary `⇧⌘P`
    /// default is handled natively by `MainMenu`.
    private func handleWindowKeyDown(_ event: NSEvent) -> Bool {
        let spec = settings.keybindings["quick_actions"] ?? "ctrl+shift+p"
        guard let parsed = parseKeybinding(spec), !parsed.modifiers.contains(.command) else {
            return false
        }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard mods == parsed.modifiers else { return false }
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        guard chars == parsed.keyEquivalent else { return false }
        toggleQuickActionsAction(nil)
        return true
    }

    // MARK: - Quick Actions catalog & dispatch

    /// Builds the live list of Quick Actions (commands, toggles, themes, and
    /// open windows) reflecting current window state, settings, and shortcuts.
    public func quickActionItems() -> [QuickActionItem] {
        func shortcut(_ command: String, fallback: String) -> String {
            if let override = settings.keybindings[command] {
                return formatShortcutDisplay(override)
            }
            return fallback
        }

        let window = currentWindow()
        let isZoomed = window?.zoomedBlock != nil
        let cwd = abbreviateHomePath(currentWorkingDirectory())
        let fontPt = "\(Int(settings.fontSize)) pt"
        let padPt = "\(Int(settings.padding)) pt"
        let isDark = settings.theme.isDark

        var items: [QuickActionItem] = [
            // Panes & Splits
            QuickActionItem(
                id: "panes.split_right",
                title: "Split Pane Right",
                category: .panes,
                symbol: "rectangle.split.2x1",
                shortcut: shortcut("split_right", fallback: "⌘D"),
                keywords: "split horizontal vertical side right pane new"
            ),
            QuickActionItem(
                id: "panes.split_down",
                title: "Split Pane Down",
                category: .panes,
                symbol: "rectangle.split.1x2",
                shortcut: shortcut("split_down", fallback: "⇧⌘D"),
                keywords: "split bottom below down pane new"
            ),
            QuickActionItem(
                id: "panes.toggle_zoom",
                title: isZoomed ? "Unzoom Pane" : "Zoom Focused Pane",
                category: .panes,
                symbol: isZoomed
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right",
                shortcut: shortcut("zoom_pane", fallback: "⇧⌘↩"),
                badge: isZoomed ? "Zoomed" : nil,
                keywords: "zoom maximize focus fullscreen pane toggle"
            ),
            QuickActionItem(
                id: "panes.equalize",
                title: "Equalize Split Ratios",
                category: .panes,
                symbol: "rectangle.split.2x2",
                keywords: "balance reset split sizes ratios even equal"
            ),
            QuickActionItem(
                id: "panes.focus_left",
                title: "Focus Pane Left",
                category: .panes,
                symbol: "arrow.left.square",
                shortcut: "⌥⌘←",
                keywords: "navigate move focus left pane"
            ),
            QuickActionItem(
                id: "panes.focus_right",
                title: "Focus Pane Right",
                category: .panes,
                symbol: "arrow.right.square",
                shortcut: "⌥⌘→",
                keywords: "navigate move focus right pane"
            ),
            QuickActionItem(
                id: "panes.focus_up",
                title: "Focus Pane Up",
                category: .panes,
                symbol: "arrow.up.square",
                shortcut: "⌥⌘↑",
                keywords: "navigate move focus up above pane"
            ),
            QuickActionItem(
                id: "panes.focus_down",
                title: "Focus Pane Down",
                category: .panes,
                symbol: "arrow.down.square",
                shortcut: "⌥⌘↓",
                keywords: "navigate move focus down below pane"
            ),
            QuickActionItem(
                id: "panes.close",
                title: "Close Focused Pane",
                category: .panes,
                symbol: "xmark.square",
                shortcut: shortcut("close_pane", fallback: "⌘W"),
                keywords: "close kill exit pane",
                isDestructive: true
            ),

            // Windows & Sessions
            QuickActionItem(
                id: "windows.new",
                title: "New Window",
                category: .windows,
                symbol: "plus.rectangle",
                shortcut: shortcut("new_window", fallback: "⌘T"),
                keywords: "create open tab window shell"
            ),
            QuickActionItem(
                id: "windows.new_in_cwd",
                title: "New Window in Current Directory",
                subtitle: cwd,
                category: .windows,
                symbol: "folder.badge.plus",
                keywords: "new window cwd folder directory here"
            ),
            QuickActionItem(
                id: "windows.new_session",
                title: "New Session",
                category: .windows,
                symbol: "rectangle.stack.badge.plus",
                shortcut: "⇧⌘N",
                keywords: "create session workspace group"
            ),
            QuickActionItem(
                id: "windows.switcher",
                title: "Switch Window…",
                category: .windows,
                symbol: "command",
                shortcut: shortcut("switcher", fallback: "⌘K"),
                keywords: "jump goto switch window session search"
            ),
            QuickActionItem(
                id: "windows.next",
                title: "Next Window",
                category: .windows,
                symbol: "chevron.right.square",
                keywords: "cycle next window tab forward"
            ),
            QuickActionItem(
                id: "windows.previous",
                title: "Previous Window",
                category: .windows,
                symbol: "chevron.left.square",
                keywords: "cycle previous back window tab"
            ),
            QuickActionItem(
                id: "windows.rename",
                title: "Rename Current Window…",
                subtitle: window?.label,
                category: .windows,
                symbol: "pencil",
                keywords: "rename title label window tab"
            ),
            QuickActionItem(
                id: "windows.rename_session",
                title: "Rename Current Session…",
                subtitle: currentSession()?.label,
                category: .windows,
                symbol: "pencil.line",
                shortcut: "⇧⌘E",
                keywords: "rename title label session group"
            ),
            QuickActionItem(
                id: "windows.duplicate",
                title: "Duplicate Current Window",
                subtitle: cwd,
                category: .windows,
                symbol: "plus.square.on.square",
                keywords: "duplicate clone copy window tab"
            ),
            QuickActionItem(
                id: "windows.close",
                title: "Close Current Window",
                category: .windows,
                symbol: "trash",
                keywords: "close kill delete window",
                isDestructive: true
            ),
            QuickActionItem(
                id: "windows.destroy_session",
                title: "Close Current Session…",
                subtitle: currentSession()?.label,
                category: .windows,
                symbol: "xmark.bin",
                keywords: "close kill destroy delete session",
                isDestructive: true
            ),

            // Terminal
            QuickActionItem(
                id: "terminal.clear",
                title: "Clear Terminal",
                category: .terminal,
                symbol: "eraser",
                shortcut: "⌃L",
                keywords: "clear screen scrollback clean reset"
            ),
            QuickActionItem(
                id: "terminal.copy",
                title: "Copy Selection",
                category: .terminal,
                symbol: "doc.on.doc",
                shortcut: "⌘C",
                keywords: "copy clipboard yank"
            ),
            QuickActionItem(
                id: "terminal.paste",
                title: "Paste from Clipboard",
                category: .terminal,
                symbol: "doc.on.clipboard",
                shortcut: "⌘V",
                keywords: "paste clipboard insert"
            ),
            QuickActionItem(
                id: "terminal.select_all",
                title: "Select All",
                category: .terminal,
                symbol: "selection.pin.in.out",
                shortcut: "⌘A",
                keywords: "select all terminal buffer"
            ),
            QuickActionItem(
                id: "terminal.copy_cwd",
                title: "Copy Working Directory",
                subtitle: cwd,
                category: .terminal,
                symbol: "folder",
                keywords: "copy path pwd cwd directory clipboard"
            ),
            QuickActionItem(
                id: "terminal.open_finder",
                title: "Open Working Directory in Finder",
                subtitle: cwd,
                category: .terminal,
                symbol: "folder.badge.gearshape",
                keywords: "reveal open finder directory pwd folder"
            ),
            QuickActionItem(
                id: "terminal.interrupt",
                title: "Send Interrupt (Ctrl-C)",
                category: .terminal,
                symbol: "stop.circle",
                shortcut: "⌃C",
                keywords: "sigint cancel stop abort ctrl c"
            ),
            QuickActionItem(
                id: "terminal.eof",
                title: "Send End of File (Ctrl-D)",
                category: .terminal,
                symbol: "eject",
                shortcut: "⌃D",
                keywords: "eof exit logout ctrl d"
            ),

            // Typography & Cursor
            QuickActionItem(
                id: "typography.font_increase",
                title: "Increase Font Size",
                category: .typography,
                symbol: "textformat.size.larger",
                shortcut: shortcut("font_increase", fallback: "⌘+"),
                badge: fontPt,
                keywords: "font bigger zoom in larger text size"
            ),
            QuickActionItem(
                id: "typography.font_decrease",
                title: "Decrease Font Size",
                category: .typography,
                symbol: "textformat.size.smaller",
                shortcut: shortcut("font_decrease", fallback: "⌘-"),
                badge: fontPt,
                keywords: "font smaller zoom out shrink text size"
            ),
            QuickActionItem(
                id: "typography.font_reset",
                title: "Reset Font Size",
                category: .typography,
                symbol: "textformat.size",
                shortcut: shortcut("font_reset", fallback: "⌘0"),
                badge: "\(Int(AppSettings.defaultFontSize)) pt",
                keywords: "font default actual size reset"
            ),
            QuickActionItem(
                id: "typography.cursor_block",
                title: "Cursor Style: Block",
                category: .typography,
                symbol: "rectangle.fill",
                badge: settings.cursorStyle == .block ? "Active" : nil,
                keywords: "cursor shape block box"
            ),
            QuickActionItem(
                id: "typography.cursor_underline",
                title: "Cursor Style: Underline",
                category: .typography,
                symbol: "underline",
                badge: settings.cursorStyle == .underline ? "Active" : nil,
                keywords: "cursor shape underline line"
            ),
            QuickActionItem(
                id: "typography.cursor_bar",
                title: "Cursor Style: Bar",
                category: .typography,
                symbol: "character.cursor.ibeam",
                badge: settings.cursorStyle == .bar ? "Active" : nil,
                keywords: "cursor shape bar beam ibeam vertical"
            ),
            QuickActionItem(
                id: "typography.cursor_blink",
                title: "Toggle Cursor Blink",
                category: .typography,
                symbol: "sparkle",
                badge: settings.cursorBlink ? "On" : "Off",
                keywords: "cursor blink flash animate"
            ),
            QuickActionItem(
                id: "typography.copy_on_select",
                title: "Toggle Copy on Select",
                category: .typography,
                symbol: "highlighter",
                badge: settings.copyOnSelect ? "On" : "Off",
                keywords: "copy selection auto clipboard mouse"
            ),

            // Appearance & Themes
            QuickActionItem(
                id: "appearance.switch_theme",
                title: "Switch Theme…",
                subtitle: "Live preview all \(ThemeCatalog.all.count) themes",
                category: .appearance,
                symbol: "paintpalette.fill",
                badge: settings.theme.name,
                keywords: "theme color scheme palette dark light rex"
            ),
            QuickActionItem(
                id: "appearance.toggle_dark_light",
                title: isDark ? "Switch to Aim Light Theme" : "Switch to Aim Dark Theme",
                category: .appearance,
                symbol: "circle.lefthalf.filled",
                badge: isDark ? "Dark" : "Light",
                keywords: "toggle dark light mode appearance theme"
            ),
            QuickActionItem(
                id: "appearance.padding_increase",
                title: "Increase Terminal Padding",
                category: .appearance,
                symbol: "arrow.up.left.and.arrow.down.right.square",
                badge: padPt,
                keywords: "padding spacing inset margin bigger more"
            ),
            QuickActionItem(
                id: "appearance.padding_decrease",
                title: "Decrease Terminal Padding",
                category: .appearance,
                symbol: "arrow.down.right.and.arrow.up.left.square",
                badge: padPt,
                keywords: "padding spacing inset margin smaller less"
            ),
            QuickActionItem(
                id: "appearance.padding_reset",
                title: "Reset Terminal Padding",
                category: .appearance,
                symbol: "square.dashed",
                badge: "8 pt",
                keywords: "padding default reset"
            ),
            QuickActionItem(
                id: "appearance.toggle_frosted_glass",
                title: settings.opacity < 0.999
                    ? "Switch to Opaque Terminal (100%)"
                    : "Switch to Frosted Glass Terminal (80%)",
                category: .appearance,
                symbol: "drop.halffull",
                badge: "\(Int((settings.opacity * 100).rounded()))%",
                keywords: "opacity transparent frosted glass translucent blur"
            ),
            QuickActionItem(
                id: "appearance.toggle_background_blur",
                title: "Toggle Background Blur",
                category: .appearance,
                symbol: "aqi.medium",
                badge: settings.backgroundBlur ? "On" : "Off",
                keywords: "blur frosted glass vibrancy background"
            ),

            // View & Window
            QuickActionItem(
                id: "view.toggle_sidebar",
                title: isRailCollapsed ? "Show Session Rail" : "Hide Session Rail",
                category: .view,
                symbol: "sidebar.left",
                shortcut: shortcut("toggle_sidebar", fallback: "⌃⌘S"),
                badge: isRailCollapsed ? "Hidden" : "Shown",
                keywords: "toggle sidebar rail sessions list show hide"
            ),
            QuickActionItem(
                id: "view.toggle_fold_session",
                title: (currentSession().map { settings.isSessionFolded($0.id) } ?? false)
                    ? "Unfold Current Session"
                    : "Fold Current Session",
                category: .view,
                symbol: "chevron.down.square",
                keywords: "fold unfold collapse expand session rail"
            ),
            QuickActionItem(
                id: "view.collapse_all_sessions",
                title: "Collapse All Sessions",
                category: .view,
                symbol: "rectangle.compress.vertical",
                keywords: "fold collapse all sessions rail"
            ),
            QuickActionItem(
                id: "view.expand_all_sessions",
                title: "Expand All Sessions",
                category: .view,
                symbol: "rectangle.expand.vertical",
                keywords: "unfold expand all sessions rail"
            ),
            QuickActionItem(
                id: "view.toggle_headers",
                title: settings.showPaneHeaders ? "Hide Pane Headers" : "Show Pane Headers",
                category: .view,
                symbol: "menubar.rectangle",
                badge: settings.showPaneHeaders ? "Shown" : "Hidden",
                keywords: "pane header title bar chrome toggle minimal"
            ),
            QuickActionItem(
                id: "view.toggle_busy",
                title: settings.showBusyIndicators ? "Hide Busy Indicators" : "Show Busy Indicators",
                category: .view,
                symbol: "ellipsis.circle",
                badge: settings.showBusyIndicators ? "Shown" : "Hidden",
                keywords: "busy activity dots indicator sidebar"
            ),
            QuickActionItem(
                id: "view.toggle_stat_cpu",
                title: "Toggle System Stat: CPU",
                category: .view,
                symbol: "cpu",
                badge: settings.showCpuStat ? "On" : "Off",
                keywords: "stats footer htop cpu processor load sidebar"
            ),
            QuickActionItem(
                id: "view.toggle_stat_ram",
                title: "Toggle System Stat: RAM",
                category: .view,
                symbol: "memorychip",
                badge: settings.showRamStat ? "On" : "Off",
                keywords: "stats footer htop ram memory usage sidebar"
            ),
            QuickActionItem(
                id: "view.toggle_stat_heat",
                title: "Toggle System Stat: Heat",
                category: .view,
                symbol: "thermometer.medium",
                badge: settings.showHeatStat ? "On" : "Off",
                keywords: "stats footer htop heat temperature thermal celsius sidebar"
            ),
            QuickActionItem(
                id: "view.toggle_stat_disk",
                title: "Toggle System Stat: Disk",
                category: .view,
                symbol: "internaldrive",
                badge: settings.showDiskStat ? "On" : "Off",
                keywords: "stats footer htop disk storage space sidebar"
            ),
            QuickActionItem(
                id: "view.toggle_close_clean_exit",
                title: "Toggle Close Pane on Clean Exit",
                category: .view,
                symbol: "door.left.hand.open",
                badge: settings.closeOnCleanExit ? "On" : "Off",
                keywords: "close exit code 0 auto shell"
            ),
            QuickActionItem(
                id: "view.fullscreen",
                title: "Toggle Full Screen",
                category: .view,
                symbol: "arrow.up.left.and.arrow.down.right.circle",
                shortcut: "⌃⌘F",
                keywords: "fullscreen enter exit maximize screen"
            ),
            QuickActionItem(
                id: "view.zoom_window",
                title: "Maximize / Zoom Window",
                category: .view,
                symbol: "macwindow.on.rectangle",
                keywords: "zoom maximize fill screen window size"
            ),
            QuickActionItem(
                id: "view.minimize",
                title: "Minimize Window",
                category: .view,
                symbol: "minus.square",
                shortcut: "⌘M",
                keywords: "minimize dock hide window"
            ),

            // Settings & Config
            QuickActionItem(
                id: "settings.open",
                title: "Open Settings…",
                category: .settings,
                symbol: "gearshape.fill",
                shortcut: shortcut("open_config", fallback: "⌘,"),
                keywords: "preferences settings options"
            ),
            QuickActionItem(
                id: "settings.themes",
                title: "Open Settings: Themes",
                category: .settings,
                symbol: "paintpalette",
                keywords: "preferences themes colors palette"
            ),
            QuickActionItem(
                id: "settings.terminal",
                title: "Open Settings: Terminal",
                category: .settings,
                symbol: "terminal",
                keywords: "preferences font typography cursor"
            ),
            QuickActionItem(
                id: "settings.interface",
                title: "Open Settings: Interface",
                category: .settings,
                symbol: "macwindow",
                keywords: "preferences interface padding headers"
            ),
            QuickActionItem(
                id: "settings.shortcuts",
                title: "Open Settings: Shortcuts",
                category: .settings,
                symbol: "keyboard",
                keywords: "preferences shortcuts keybindings keys"
            ),
            QuickActionItem(
                id: "settings.open_config",
                title: "Open Config File (config.toml)",
                subtitle: abbreviateHomePath(settings.configURL.path),
                category: .settings,
                symbol: "doc.text",
                shortcut: "⇧⌘,",
                keywords: "edit config toml file ~/.config/aim"
            ),
            QuickActionItem(
                id: "settings.reload_config",
                title: "Reload Config (config.toml)",
                category: .settings,
                symbol: "arrow.clockwise",
                shortcut: shortcut("reload_config", fallback: "⇧⌘R"),
                keywords: "reload refresh config toml"
            ),
            QuickActionItem(
                id: "settings.reset_defaults",
                title: "Reset Preferences to Defaults",
                category: .settings,
                symbol: "arrow.counterclockwise",
                keywords: "reset factory defaults restore settings",
                isDestructive: true
            ),
            QuickActionItem(
                id: "settings.about",
                title: "About \(AimBrand.productName)",
                category: .settings,
                symbol: "info.circle",
                keywords: "about version info credits"
            ),
            QuickActionItem(
                id: "settings.quit",
                title: "Quit \(AimBrand.productName)",
                category: .settings,
                symbol: "power",
                shortcut: "⌘Q",
                keywords: "quit exit terminate close app",
                isDestructive: true
            ),
        ]

        // Inline search targets for all bundled themes (shown while typing).
        for preset in ThemeCatalog.all {
            items.append(
                QuickActionItem(
                    id: "theme:\(preset.id)",
                    title: "Theme: \(preset.name)",
                    subtitle: preset.isDark ? "Dark theme" : "Light theme",
                    category: .themes,
                    symbol: "paintpalette.fill",
                    badge: preset.id == settings.themeID ? "Active" : nil,
                    keywords: "theme color \(preset.name) \(preset.appearance.rawValue)",
                    swatchColors: [
                        preset.background,
                        preset.foreground,
                        preset.cursor,
                        preset.ansi.count > 4 ? preset.ansi[4] : preset.cursor,
                    ],
                    requiresSearch: true
                )
            )
        }

        // Inline search targets for open windows (shown while typing).
        for session in backend.sessions {
            for win in session.windows {
                items.append(
                    QuickActionItem(
                        id: "window:\(win.id.rawValue)",
                        title: "Go to Window: \(win.label)",
                        subtitle: session.label,
                        category: .windows,
                        symbol: "macwindow",
                        badge: win.id == shown.id ? "Current" : nil,
                        keywords: "switch window session \(session.label) \(win.label)",
                        requiresSearch: true
                    )
                )
            }
        }

        return items
    }

    /// Executes a Quick Action by its identifier. Returns `true` when recognized.
    @discardableResult
    public func runQuickAction(id: String) -> Bool {
        if id.hasPrefix("theme:") {
            let presetID = String(id.dropFirst("theme:".count))
            guard ThemeCatalog.all.contains(where: { $0.id == presetID }) else { return false }
            settings.themeID = presetID
            return true
        }
        if id.hasPrefix("window:") {
            let rawID = String(id.dropFirst("window:".count))
            if let win = backend.sessions.flatMap(\.windows).first(where: { $0.id.rawValue == rawID }) {
                show(win.id)
                return true
            }
            return false
        }

        switch id {
        case "panes.split_right": splitRightAction(nil)
        case "panes.split_down": splitDownAction(nil)
        case "panes.toggle_zoom": toggleZoomAction(nil)
        case "panes.equalize": equalizeSplits()
        case "panes.focus_left": focusLeftAction(nil)
        case "panes.focus_right": focusRightAction(nil)
        case "panes.focus_up": focusUpAction(nil)
        case "panes.focus_down": focusDownAction(nil)
        case "panes.close": closePaneAction(nil)

        case "windows.new": newWindowAction(nil)
        case "windows.new_in_cwd": openNewWindowInCurrentDirectory()
        case "windows.new_session": newSessionAction(nil)
        case "windows.switcher": toggleSwitcherAction(nil)
        case "windows.next": cycleWindow(delta: 1)
        case "windows.previous": cycleWindow(delta: -1)
        case "windows.duplicate":
            if let session = currentSession(), let win = currentWindow() {
                duplicateWindow(win, in: session.id)
            }
        case "windows.close": closeCurrentWindow()
        case "windows.destroy_session":
            if let session = currentSession() {
                requestDestroySession(session)
            }

        case "terminal.clear":
            if let block = currentFocusedBlock() {
                backend.sendInput(Data([0x0C]), to: block)
            }
        case "terminal.copy":
            NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
        case "terminal.paste":
            NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
        case "terminal.select_all":
            NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
        case "terminal.copy_cwd":
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(currentWorkingDirectory(), forType: .string)
        case "terminal.open_finder":
            NSWorkspace.shared.open(URL(fileURLWithPath: currentWorkingDirectory()))
        case "terminal.interrupt":
            if let block = currentFocusedBlock() {
                backend.sendInput(Data([0x03]), to: block)
            }
        case "terminal.eof":
            if let block = currentFocusedBlock() {
                backend.sendInput(Data([0x04]), to: block)
            }

        case "typography.font_increase": increaseFontSizeAction(nil)
        case "typography.font_decrease": decreaseFontSizeAction(nil)
        case "typography.font_reset": resetFontSizeAction(nil)
        case "typography.cursor_block": settings.cursorStyle = .block
        case "typography.cursor_underline": settings.cursorStyle = .underline
        case "typography.cursor_bar": settings.cursorStyle = .bar
        case "typography.cursor_blink": settings.cursorBlink.toggle()
        case "typography.copy_on_select": settings.copyOnSelect.toggle()

        case "appearance.toggle_dark_light":
            settings.themeID = settings.theme.isDark ? "aim-light" : "aim-dark"
        case "appearance.padding_increase":
            settings.padding = min(24, settings.padding + 2)
        case "appearance.padding_decrease":
            settings.padding = max(0, settings.padding - 2)
        case "appearance.padding_reset":
            settings.padding = 8
        case "appearance.toggle_frosted_glass":
            settings.opacity = settings.opacity < 0.999 ? 1.0 : 0.80
        case "appearance.toggle_background_blur":
            settings.backgroundBlur.toggle()

        case "view.toggle_sidebar": toggleSidebar(nil)
        case "view.toggle_fold_session":
            if let session = currentSession() {
                settings.toggleSessionFolded(session.id)
            }
        case "view.collapse_all_sessions":
            settings.collapseAllSessions(backend.sessions.map(\.id))
        case "view.expand_all_sessions":
            settings.expandAllSessions()
        case "view.toggle_headers": settings.showPaneHeaders.toggle()
        case "view.toggle_busy": settings.showBusyIndicators.toggle()
        case "view.toggle_stat_cpu": settings.showCpuStat.toggle()
        case "view.toggle_stat_ram": settings.showRamStat.toggle()
        case "view.toggle_stat_heat": settings.showHeatStat.toggle()
        case "view.toggle_stat_disk": settings.showDiskStat.toggle()
        case "view.toggle_close_clean_exit": settings.closeOnCleanExit.toggle()
        case "view.fullscreen": host.toggleFullScreen(nil)
        case "view.zoom_window": host.performZoom(nil)
        case "view.minimize": host.performMiniaturize(nil)

        case "settings.open": openSettings(section: nil)
        case "settings.themes": openSettings(section: .themes)
        case "settings.terminal": openSettings(section: .terminal)
        case "settings.interface": openSettings(section: .interface)
        case "settings.shortcuts": openSettings(section: .shortcuts)
        case "settings.open_config": openConfigFileAction(nil)
        case "settings.reload_config": reloadConfigAction(nil)
        case "settings.reset_defaults": settings.resetToDefaults()
        case "settings.about": showAboutAction(nil)
        case "settings.quit": NSApp.terminate(nil)

        default:
            return false
        }
        return true
    }

    private func equalizeSplits() {
        guard let window = currentWindow() else { return }
        for splitID in collectSplitIDs(from: window.layout) {
            backend.setRatio(0.5, ofSplit: splitID, in: window.id)
        }
    }

    private func collectSplitIDs(from node: SplitNode) -> [SplitID] {
        guard case let .split(id, _, _, first, second) = node else { return [] }
        return [id] + collectSplitIDs(from: first) + collectSplitIDs(from: second)
    }

    private func cycleWindow(delta: Int) {
        let windows = backend.sessions.flatMap(\.windows)
        guard windows.count > 1,
              let index = windows.firstIndex(where: { $0.id == shown.id })
        else { return }
        let next = moveSwitcherSelection(index, delta: delta, count: windows.count)
        show(windows[next].id)
    }

    private func openNewWindowInCurrentDirectory() {
        guard let session = backend.sessions.first(
            where: { $0.windows.contains { $0.id == shown.id } }
        ) else { return }
        if let id = backend.newWindow(
            in: session.id,
            label: "Shell",
            workingDirectory: currentWorkingDirectory(),
            program: .shell
        ) {
            pendingPaneTransition = .newWindow
            show(id)
        }
    }

    private func newWindow(inSession sessionID: SessionID) {
        let dir: String
        if let activeSession = currentSession(), activeSession.id == sessionID {
            dir = currentWorkingDirectory()
        } else if let session = backend.sessions.first(where: { $0.id == sessionID }),
                  let lastWin = session.windows.last,
                  let blockID = lastWin.focusedBlock ?? lastWin.layout.leaves.first,
                  let recorded = lastWin.blocks[blockID]?.workingDirectory,
                  !recorded.isEmpty
        {
            dir = recorded
        } else {
            dir = NSHomeDirectory()
        }
        if let id = backend.newWindow(
            in: sessionID,
            label: "Shell",
            workingDirectory: dir,
            program: .shell
        ) {
            pendingPaneTransition = .newWindow
            show(id)
        }
    }

    private func splitWindow(_ windowID: WindowID, axis: SplitAxis) {
        show(windowID)
        if let block = currentFocusedBlock() {
            backend.splitBlock(block, axis: axis)
        }
    }

    private func duplicateWindow(_ window: Nd7CoreModel.Window, in sessionID: SessionID) {
        let dir: String
        if window.id == shown.id {
            dir = currentWorkingDirectory()
        } else if let blockID = window.focusedBlock ?? window.layout.leaves.first,
                  let recorded = window.blocks[blockID]?.workingDirectory,
                  !recorded.isEmpty
        {
            dir = recorded
        } else {
            dir = NSHomeDirectory()
        }
        if let id = backend.newWindow(
            in: sessionID,
            label: window.label,
            workingDirectory: dir,
            program: .shell
        ) {
            pendingPaneTransition = .newWindow
            show(id)
        }
    }

    /// Returns whether destroying `session` should prompt for confirmation
    /// (more than one pane or any live running process).
    public static func sessionNeedsCloseConfirmation(_ session: Session) -> Bool {
        let allBlocks = session.windows.flatMap { Array($0.blocks.values) }
        if allBlocks.count > 1 { return true }
        return allBlocks.contains {
            if case .exited = $0.activity { return false }
            return true
        }
    }

    private func requestDestroySession(_ session: Session) {
        let paneCount = session.windows.reduce(0) { $0 + $1.layout.leaves.count }
        if Self.sessionNeedsCloseConfirmation(session) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Close session “\(session.label)”?"
            let unit = paneCount == 1 ? "pane" : "panes"
            alert.informativeText = "This will terminate \(paneCount) \(unit) in this session."
            alert.addButton(withTitle: "Close Session")
            alert.addButton(withTitle: "Cancel")
            if let destructive = alert.buttons.first {
                destructive.hasDestructiveAction = true
            }
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        backend.destroySession(session.id)
    }

    private func closeCurrentWindow() {
        guard let session = currentSession(), let window = currentWindow() else { return }
        backend.closeWindow(window.id, in: session.id)
    }

    private func currentSession() -> Session? {
        backend.sessions.first(where: { $0.windows.contains { $0.id == shown.id } })
    }

    private func currentWindow() -> Nd7CoreModel.Window? {
        backend.sessions.flatMap(\.windows).first(where: { $0.id == shown.id })
    }

    private func currentWorkingDirectory() -> String {
        guard let window = currentWindow(),
              let blockID = window.focusedBlock ?? window.layout.leaves.first
        else { return NSHomeDirectory() }
        if let local = backend as? LocalNd7Backend,
           let live = local.liveWorkingDirectory(forBlock: blockID) {
            return live
        }
        if let dir = window.blocks[blockID]?.workingDirectory, !dir.isEmpty {
            return dir
        }
        return NSHomeDirectory()
    }

    private func currentFocusedBlock() -> BlockID? {
        guard let window = currentWindow() else { return nil }
        return window.focusedBlock ?? window.layout.leaves.first
    }

    // MARK: - Following settings and workspace

    private func applyWindowBackdrop() {
        let theme = settings.theme
        let isTranslucent = settings.opacity < 0.999
        if isTranslucent {
            let radius: Int32 = settings.backgroundBlur ? Int32(settings.blurRadius.rounded()) : 0
            let appliedCGS = CGSWindowBlur.apply(windowNumber: host.windowNumber, radius: radius)
            // Use tint-free CGS behind-window blur (matching Rex/Ghostty) so
            // dark themes keep their true color and desktop wallpaper depth
            // without macOS NSVisualEffectView's milky grey vibrancy plate.
            baseEffectView.isHidden = appliedCGS || !settings.backgroundBlur
            // Theme-blended translucent back layer (sidebar + outer rim) that
            // matches Rex's `blendTheme` style; terminal cards are punched out
            // of `baseTintView` via `baseTintMask` so they never double-blend.
            let backAlpha = CGFloat(max(0.0, settings.opacity * 0.90))
            baseTintView.layer?.backgroundColor = theme.backgroundNSColor
                .withAlphaComponent(backAlpha).cgColor
        } else {
            CGSWindowBlur.apply(windowNumber: host.windowNumber, radius: 0)
            baseEffectView.material = .underWindowBackground
            baseEffectView.isHidden = !settings.backgroundBlur
            baseTintView.layer?.backgroundColor = theme.baseLayerTintColor.cgColor
        }
    }

    private func updateBaseTintMask() {
        let isTranslucent = settings.opacity < 0.999
        guard isTranslucent, baseTintView.bounds.width > 0, baseTintView.bounds.height > 0 else {
            baseTintView.layer?.mask = nil
            return
        }
        let path = CGMutablePath()
        path.addRect(baseTintView.bounds)
        for card in paneLayout.visibleCardRects(in: baseTintView) {
            path.addRoundedRect(
                in: card.rect,
                cornerWidth: card.cornerRadius,
                cornerHeight: card.cornerRadius
            )
        }
        baseTintMask.frame = baseTintView.bounds
        baseTintMask.path = path
        if baseTintView.layer?.mask !== baseTintMask {
            baseTintView.layer?.mask = baseTintMask
        }
    }

    /// Applies theme, typography, padding, cursor, keybinding, and lifecycle
    /// preferences live whenever `AppSettings` or `config.toml` changes.
    private func followSettings() {
        withObservationTracking {
            let theme = settings.theme
            let appearanceName: NSAppearance.Name = theme.isDark ? .darkAqua : .aqua
            host.appearance = NSAppearance(named: appearanceName)
            _ = settings.blurRadius
            statsMonitor.update(config: settings.statsConfig)
            syncStatsMonitorPauseState()
            applyWindowBackdrop()
            collapsedToggleButton.contentTintColor = theme.foregroundNSColor.withAlphaComponent(0.65)
            paneLayout.animationStyle = settings.animationStyle
            paneLayout.applyTheme(
                theme,
                showHeaders: settings.showPaneHeaders,
                contentPadding: CGFloat(settings.padding),
                backgroundOpacity: settings.opacity
            )
            updateBaseTintMask()
            registry.applyAppearance(settings.terminalAppearance)
            if let renderFactory = factory as? Nd7RenderSurfaceFactory {
                renderFactory.fontFamily = settings.fontFamily == "SF Mono" ? nil : settings.fontFamily
                renderFactory.fontSize = CGFloat(settings.fontSize)
                renderFactory.optionAsAlt = settings.optionAsAlt.renderCode
                renderFactory.macosEditingShortcuts = settings.macosEditingShortcuts
                renderFactory.backgroundOpacity = settings.opacity
            }
            if let local = backend as? LocalNd7Backend {
                local.closeOnCleanExit = settings.closeOnCleanExit
            } else if let daemon = backend as? Nd7dBackend {
                daemon.closeOnCleanExit = settings.closeOnCleanExit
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
        let pendingPermissions = backend.pendingPermissions
        let pendingByBlock = Dictionary(grouping: pendingPermissions, by: \.blockID)
        host.title = target.label
        let transition = pendingPaneTransition
        pendingPaneTransition = .automatic
        paneLayout.show(
            layout: target.layout,
            blocks: target.blocks,
            panes: target.layout.leaves.reduce(into: [:]) { panes, block in
                panes[block] = registry.pane(for: block)
            },
            isSandboxed: backend.isSandboxed,
            zoomedBlock: target.zoomedBlock,
            transition: transition,
            pendingPermissionsByBlock: pendingByBlock
        )
        let isKeyAndActive = NSApp.isActive && host.isKeyWindow
        paneLayout.setWindowFocused(isKeyAndActive)
        if switcherView == nil && quickActionsView == nil && railEditing.target == nil,
           let focused = target.focusedBlock
        {
            paneLayout.focus(focused)
        }
        notifications.reconcile(
            sessions: backend.sessions,
            activeWindowID: shown.id,
            isAppKeyAndActive: isKeyAndActive
        )
        notifications.reconcilePermissions(
            pendingPermissions,
            sessions: backend.sessions,
            activeWindowID: shown.id,
            isAppKeyAndActive: isKeyAndActive
        )
    }
}

/// Custom `NSWindow` subclass that intercepts configured non-Command shortcuts
/// (such as `⌃⇧P` for Quick Actions) before AppKit delivers `keyDown` to the
/// focused terminal view.
@MainActor
private final class AimWindow: NSWindow {
    var onKeyDownIntercept: ((NSEvent) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKeyDownIntercept?(event) == true {
            return
        }
        super.sendEvent(event)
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
