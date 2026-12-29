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

    /// Observable sidebar state (Sessions vs. Activity Inbox, filter, mute/unread badges, working timers).
    public let sidebarState = SidebarUIState()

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
    private let toastHUD = ToastHUDView()
    private let daemonUpdateBanner = DaemonUpdateBannerView()
    private let appUpdateBanner = AppUpdateBannerView()
    private let localFallbackBanner = LocalFallbackBannerView()
    private let daemonFallbackReason: String?
    private let onReconnectDaemon: (@MainActor () async -> String?)?
    private let shown: ShownWindow
    private let railEditing = RailEditingState()
    private let statsMonitor = SystemStatsMonitor()
    private var railController: NSHostingController<SidebarView>?
    private var railWidthConstraint: NSLayoutConstraint?
    private var paneTopConstraint: NSLayoutConstraint?
    private var paneLeadingConstraint: NSLayoutConstraint?
    private var commandPaletteView: NSView?
    private var commandPaletteInitialPrefix: String = ""
    private var sandboxLauncherView: NSView?
    private var sandboxLauncherKeyMonitor: SandboxLauncherKeyMonitorBox?
    private var sandboxLauncherGeneration: UInt64 = 0
    private var activeSandboxLauncher: PendingSandboxLauncherContext?
    private var pendingCloseUnsandboxedByWindow: [WindowID: PendingCloseUnsandboxedPrompt] = [:]
    /// Deferred `unsandboxed_handoff == .close` targets for optimistic remote
    /// `pending-win-...` windows: `closeBlock` only fires once the remote host
    /// confirms creation via `consumeReplacedWindowID`.
    private var pendingAutoCloseBlockByWindow: [WindowID: BlockID] = [:]
    private var lastSandboxHandoffMode: AimConfig.Sandbox.UnsandboxedHandoff?

    private struct PendingSandboxLauncherContext: Equatable {
        let sessionID: SessionID
        let sourceWindowID: WindowID
        let sourceWindowLabel: String
        let sourceBlockID: BlockID
        let workingDirectory: String
        let detectedProgram: ProgramKind
        let remoteHostName: String?
        let isRemote: Bool
    }

    private struct PendingCloseUnsandboxedPrompt: Equatable {
        let previousBlockID: BlockID
        let previousWindowID: WindowID
        let sessionID: SessionID
        let previousLabel: String
    }

    /// True while the new sandboxed loading window & floating agent picker is shown.
    public var isSandboxLauncherVisible: Bool { sandboxLauncherView != nil }

    /// Pending "Close the previous unsandboxed window?" banner metadata for `windowID`.
    public func hasPendingCloseUnsandboxedPrompt(for windowID: WindowID) -> Bool {
        pendingCloseUnsandboxedByWindow[windowID] != nil
    }
    private let updater: AimUpdater?
    private var settingsController: SettingsWindowController?
    private var onboardingController: OnboardingWindowController?
    private var railWidth: CGFloat
    private var isRailCollapsed: Bool
    private var lastAppliedKeybindings: AimConfig.Keybindings?
    private var lastNotificationsBadgeEnabled: Bool?
    private var mruWindowOrder: [WindowID] = []
    private var lastSidebarWindowOrder: [WindowID] = []
    private var navBackStack: [(WindowID, BlockID?)] = []
    private var navForwardStack: [(WindowID, BlockID?)] = []
    private var isNavigatingHistory = false
    private var workingSince: [BlockID: Date] = [:]
    private var contextMenuTargetBlock: BlockID?
    private var contextMenuLinkTarget: (target: String, isFilePath: Bool)?
    private var dismissedDaemonUpdatePair: String?
    private var dismissedAppUpdateVersion: String?
    private var dismissedLiveDaemonDisconnect = false
    private var isRestartingDaemon = false
    private var isReconnectingDaemon = false
    private var lastLaidOutWindowID: WindowID?
    private var lastLaidOutFocusedBlockID: BlockID?

    private static let minRailWidth: CGFloat = 180
    private static let maxRailWidth: CGFloat = 380
    private static let maxNavHistoryDepth = 50

    /// Whether the Unified Command Palette overlay is currently on screen.
    public var isCommandPaletteVisible: Bool { commandPaletteView != nil }

    /// Whether the floating `⌘P` palette was opened in default window-switcher mode.
    public var isSwitcherVisible: Bool {
        commandPaletteView != nil && commandPaletteInitialPrefix.isEmpty
    }

    /// Whether the floating `⇧⌘P` / `⌃⇧P` palette was opened in `> ` command mode.
    public var isQuickActionsVisible: Bool {
        commandPaletteView != nil && !commandPaletteInitialPrefix.isEmpty
    }

    /// Whether the back-layer session rail is currently collapsed.
    public var isSidebarCollapsed: Bool { isRailCollapsed }

    /// Whether the Chrome-style `aimd` update banner is currently visible.
    public var isDaemonUpdateBannerVisible: Bool { !daemonUpdateBanner.isHidden }
    public var isAppUpdateBannerVisible: Bool { !appUpdateBanner.isHidden }

    /// Whether the Settings window owned by this controller is currently open.
    public var isSettingsWindowVisible: Bool { settingsController?.window?.isVisible == true }

    /// Whether the Welcome & Agent Setup window owned by this controller is currently open.
    public var isOnboardingWindowVisible: Bool { onboardingController?.window?.isVisible == true }

    /// Whether the unintentional `--local` fallback warning banner is visible.
    public var isLocalFallbackBannerVisible: Bool {
        daemonFallbackReason != nil && !localFallbackBanner.isHidden
    }

    /// Whether the live `aimd` disconnected warning banner is currently visible.
    public var isDaemonDisconnectedBannerVisible: Bool {
        daemonFallbackReason == nil && backend.isDaemonDisconnected && !localFallbackBanner.isHidden
    }

    public init(
        backend: any Nd7Backend,
        showing window: WindowID,
        factory: any TerminalSurfaceFactory,
        settings: AppSettings = AppSettings(),
        notificationCenter: AimNotificationCenter? = nil,
        updater: AimUpdater? = nil,
        daemonFallbackReason: String? = nil,
        onReconnectDaemon: (@MainActor () async -> String?)? = nil
    ) {
        self.backend = backend
        self.factory = factory
        self.settings = settings
        self.notifications = notificationCenter ?? AimNotificationCenter(settings: settings)
        self.updater = updater
        self.daemonFallbackReason = daemonFallbackReason
        self.onReconnectDaemon = onReconnectDaemon
        self.registry = PaneRegistry(backend: backend, factory: factory)
        self.shown = ShownWindow(id: window)
        self.mruWindowOrder = [window]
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
        settings.lastActiveWindowID = window.rawValue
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
        notifications.onInstallAppUpdate = { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.host.makeKeyAndOrderFront(nil)
            self.updater?.checkForUpdates()
        }
        notifications.onOpenReleaseNotes = { url in
            NSWorkspace.shared.open(url)
        }
        updater?.onUpdateAvailable = { [weak self] update in
            self?.handleAppUpdateAvailable(update)
        }
        if let pendingUpdate = updater?.availableUpdate {
            handleAppUpdateAvailable(pendingUpdate)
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
        registry.onToast = { [weak self] symbol, message in
            self?.showToast(symbol: symbol, message: message)
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("MainWindowController is created in code, never from a nib")
    }

    /// Puts a workspace window on screen, auto-unfolding its parent session in
    /// the rail if folded, with the keyboard in the pane it left the focus in.
    public func show(_ window: WindowID) {
        if commandPaletteView != nil {
            dismissCommandPalette(refocusTerminal: false)
        }
        if sandboxLauncherView != nil {
            dismissSandboxLauncher(refocusTerminal: false)
        }
        let previousWindow = shown.id
        if !isNavigatingHistory && previousWindow != window {
            navBackStack.append((previousWindow, currentFocusedBlock()))
            if navBackStack.count > Self.maxNavHistoryDepth {
                navBackStack.removeFirst(navBackStack.count - Self.maxNavHistoryDepth)
            }
            navForwardStack.removeAll()
        }
        recordWindowMRU(window)
        if let parent = backend.sessions.first(where: { $0.windows.contains { $0.id == window } }) {
            settings.setSessionFolded(parent.id, folded: false)
        }
        shown.id = window
        settings.lastActiveWindowID = window.rawValue
        notifications.markWindowViewed(window, in: backend.sessions)
        syncSidebarBadges()
        layOut()
    }

    private func recordWindowMRU(_ windowID: WindowID) {
        mruWindowOrder.removeAll { $0 == windowID }
        mruWindowOrder.insert(windowID, at: 0)
    }

    private func syncSidebarBadges() {
        sidebarState.mutedWindowIDs = notifications.mutedWindowIDs
        sidebarState.unreadWindowIDs = notifications.unreadWindowIDs(in: backend.sessions)
        sidebarState.workingSince = workingSince
    }

    /// Shows a brief click-through Liquid Glass HUD toast at the bottom center.
    public func showToast(symbol: String, message: String) {
        toastHUD.show(symbol: symbol, message: message)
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

    /// Scopes session numbering to a single host (`nil` for local sessions, or
    /// the remote host name) so a remote host's `"Session 1"` never causes new
    /// local sessions to skip `"Session 1"`.
    public nonisolated static func nextSessionLabel(
        in sessions: [Session],
        host: String? = nil
    ) -> String {
        nextSessionLabel(taken: sessions.filter { $0.host == host }.map(\.label))
    }

    /// Resolves which workspace window should open initially, preferring
    /// `lastActiveWindowID` if still present, then the first existing window
    /// across all sessions, and finally creating a default session if none
    /// exist. Returns `nil` instead of trapping if session creation yields no
    /// windows.
    public static func resolveInitialWindow(
        in backend: any Nd7Backend,
        lastActiveWindowID: String?,
        homeDirectory: String = NSHomeDirectory()
    ) -> WindowID? {
        resolveInitialWindow(
            sessions: { backend.sessions },
            lastActiveWindowID: lastActiveWindowID,
            createDefaultSession: {
                backend.createSession(
                    label: "Session 1",
                    workingDirectory: homeDirectory,
                    program: .shell
                )
            }
        )
    }

    public static func resolveInitialWindow(
        sessions: () -> [Session],
        lastActiveWindowID: String?,
        createDefaultSession: () -> SessionID
    ) -> WindowID? {
        let currentSessions = sessions()
        if let savedRaw = lastActiveWindowID,
           !savedRaw.isEmpty,
           let savedWin = currentSessions
               .lazy
               .flatMap(\.windows)
               .first(where: { $0.id.rawValue == savedRaw })
        {
            return savedWin.id
        }
        if let existing = currentSessions.lazy.flatMap(\.windows).first {
            return existing.id
        }
        let createdSessionID = createDefaultSession()
        let updatedSessions = sessions()
        if let firstWindow = updatedSessions.first(where: { $0.id == createdSessionID })?.windows.first {
            return firstWindow.id
        }
        return updatedSessions.lazy.flatMap(\.windows).first?.id
    }

    public func windowWillClose(_ notification: Notification) {
        dismissSandboxLauncher(refocusTerminal: false)
        dismissCommandPalette(refocusTerminal: false)
        settingsController?.close()
        settingsController = nil
        onboardingController?.close()
        onboardingController = nil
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
        if commandPaletteView == nil
            && sandboxLauncherView == nil
            && railEditing.target == nil
            && host.attachedSheet == nil
            && !Self.isEditingTextInput(in: host)
        {
            refocusCurrentTerminal()
        }
        notifications.markWindowViewed(shown.id, in: backend.sessions)
        syncSidebarBadges()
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
                uiState: sidebarState,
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
                newWindowWithLauncher: { [weak self] sessionID, launcher in
                    self?.newWindow(inSession: sessionID, launcher: launcher)
                },
                newSessionWithLauncher: { [weak self] launcher in
                    self?.newSession(with: launcher)
                },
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
                toggleMuteWindow: { [weak self] windowID in
                    self?.toggleMute(windowID: windowID)
                },
                markWindowUnread: { [weak self] windowID in
                    self?.markUnread(windowID: windowID)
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
                openSettings: { [weak self] in self?.openSettingsAction(nil) },
                openSandboxSettings: { [weak self] in self?.openSettings(section: .sandbox) },
                connectRemoteHost: { [weak self] host in
                    self?.connectRemoteHost(host)
                },
                disconnectRemoteHost: { [weak self] host in
                    self?.disconnectRemoteHost(host)
                },
                probeRemoteHost: { [weak self] host in
                    self?.probeRemoteHost(host)
                },
                upgradeRemoteHost: { [weak self] host in
                    self?.upgradeRemoteHost(host)
                },
                editRemoteHost: { [weak self] host in
                    self?.presentEditRemoteHostSheet(for: host)
                },
                removeRemoteHost: { [weak self] host in
                    self?.removeRemoteHost(host)
                },
                newSessionOnHost: { [weak self] host in
                    self?.newSessionOnHost(host)
                },
                presentConnectHostSheet: { [weak self] in
                    self?.presentConnectRemoteHostSheet()
                }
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
        paneLayout.onToggleSandbox = { [weak self] block, sandboxed in
            self?.backend.respawnBlock(block, sandboxed: sandboxed)
            self?.showToast(
                symbol: sandboxed ? "shield.lefthalf.filled" : "shield.slash",
                message: sandboxed ? "Respawned sandboxed" : "Respawned unsandboxed"
            )
        }
        paneLayout.onStartSandboxedWindow = { [weak self] block in
            self?.presentSandboxLauncher(for: block)
        }
        paneLayout.onOpenUnsandboxedWindow = { [weak self] block in
            self?.requestOpenUnsandboxedWindow(for: block)
        }
        paneLayout.onDisableSandboxPromptGlobally = { [weak self] in
            self?.settings.sandboxConfig.promptOnUnsandboxedAgent = false
        }
        paneLayout.onClosePreviousUnsandboxed = { [weak self] prevBlockID in
            self?.closePreviousUnsandboxedBlock(prevBlockID)
        }
        paneLayout.onKeepPreviousUnsandboxed = { [weak self] in
            self?.dismissClosePreviousUnsandboxedBanner()
        }
        paneLayout.onSetUnsandboxedHandoff = { [weak self] mode in
            self?.settings.sandboxConfig.unsandboxedHandoff = mode
        }
        paneLayout.onOpenSandboxSettings = { [weak self] in
            self?.openSettings(section: .sandbox)
        }
        paneLayout.onProbeRemoteHost = { [weak self] host in
            self?.probeRemoteHost(host)
        }
        paneLayout.onDisconnectRemoteHost = { [weak self] host in
            self?.disconnectRemoteHost(host)
        }
        paneLayout.onConnectRemoteHost = { [weak self] host in
            self?.connectRemoteHost(host)
        }
        paneLayout.onUpgradeRemoteHost = { [weak self] host in
            self?.upgradeRemoteHost(host)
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
        paneLayout.onOpenLink = { [weak self] blockID, target, isFilePath in
            self?.openTerminalLink(target, isFilePath: isFilePath, blockID: blockID)
        }
        paneLayout.onContextMenuRequest = { [weak self] blockID, linkTarget, isFilePath in
            self?.makeTerminalContextMenu(for: blockID, linkTarget: linkTarget, isFilePath: isFilePath)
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

        toastHUD.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(toastHUD)

        daemonUpdateBanner.translatesAutoresizingMaskIntoConstraints = false
        daemonUpdateBanner.isHidden = true
        daemonUpdateBanner.onRestart = { [weak self] in
            self?.restartDaemonPreserveSessionsAction(nil)
        }
        daemonUpdateBanner.onDismiss = { [weak self] in
            self?.dismissDaemonUpdateBanner()
        }
        rootView.addSubview(daemonUpdateBanner)

        appUpdateBanner.translatesAutoresizingMaskIntoConstraints = false
        appUpdateBanner.isHidden = true
        appUpdateBanner.onInstall = { [weak self] in
            self?.updater?.checkForUpdates()
        }
        appUpdateBanner.onDismiss = { [weak self] in
            self?.dismissAppUpdateBanner()
        }
        rootView.addSubview(appUpdateBanner)

        localFallbackBanner.translatesAutoresizingMaskIntoConstraints = false
        localFallbackBanner.isHidden = true
        localFallbackBanner.onReconnect = { [weak self] in
            self?.reconnectToDaemonAction(nil)
        }
        localFallbackBanner.onDismiss = { [weak self] in
            self?.dismissLocalFallbackBanner()
        }
        if let reason = daemonFallbackReason {
            localFallbackBanner.configure(reason: reason, canReconnect: onReconnectDaemon != nil)
            localFallbackBanner.isHidden = false
        }
        rootView.addSubview(localFallbackBanner)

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

            toastHUD.centerXAnchor.constraint(equalTo: paneLayout.centerXAnchor),
            toastHUD.bottomAnchor.constraint(equalTo: paneLayout.bottomAnchor, constant: -18),
            toastHUD.widthAnchor.constraint(lessThanOrEqualToConstant: 420),

            daemonUpdateBanner.centerXAnchor.constraint(equalTo: paneLayout.centerXAnchor),
            daemonUpdateBanner.topAnchor.constraint(equalTo: paneLayout.topAnchor, constant: 12),
            daemonUpdateBanner.widthAnchor.constraint(lessThanOrEqualToConstant: 520),

            appUpdateBanner.centerXAnchor.constraint(equalTo: paneLayout.centerXAnchor),
            appUpdateBanner.topAnchor.constraint(equalTo: paneLayout.topAnchor, constant: 12),
            appUpdateBanner.widthAnchor.constraint(lessThanOrEqualToConstant: 520),

            localFallbackBanner.centerXAnchor.constraint(equalTo: paneLayout.centerXAnchor),
            localFallbackBanner.topAnchor.constraint(equalTo: paneLayout.topAnchor, constant: 12),
            localFallbackBanner.widthAnchor.constraint(lessThanOrEqualToConstant: 580),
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

    /// Opens a shell in a local session of its own (⇧⌘N), inheriting the active
    /// local pane's working directory (or `$HOME` when viewing a remote pane).
    @objc public func newSessionAction(_ sender: Any?) {
        settings.setHostFolded("__local__", folded: false)
        let session = backend.createSession(
            label: Self.nextSessionLabel(in: backend.sessions, host: nil),
            workingDirectory: currentLocalWorkingDirectory(),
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
        guard commandPaletteView == nil, railEditing.target == nil,
              let focused = currentFocusedBlock()
        else { return }
        paneLayout.focus(focused)
    }

    private var isBlockingOverlayOpen: Bool {
        sandboxLauncherView != nil || commandPaletteView != nil
    }

    /// Splits the focused pane side by side (⌘D).
    @objc public func splitRightAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen, let block = currentFocusedBlock() else { return }
        backend.splitBlock(block, axis: .horizontal)
    }

    /// Splits the focused pane top and bottom (⇧⌘D).
    @objc public func splitDownAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen, let block = currentFocusedBlock() else { return }
        backend.splitBlock(block, axis: .vertical)
    }

    /// Closes the focused pane, and its window or session if it was the last one (⌘W).
    /// When an auxiliary window (About panel, sheet, etc.) is key, closes that window
    /// instead of closing a terminal pane behind it.
    @objc public func closePaneAction(_ sender: Any?) {
        if let keyWindow = NSApp.keyWindow, keyWindow !== host {
            if let sheetParent = keyWindow.sheetParent {
                sheetParent.endSheet(keyWindow)
            } else if keyWindow.styleMask.contains(.closable) {
                keyWindow.performClose(sender)
            }
            return
        }
        if commandPaletteView != nil {
            dismissCommandPalette(refocusTerminal: true)
            return
        }
        if sandboxLauncherView != nil {
            dismissSandboxLauncher(refocusTerminal: true)
            return
        }
        guard let block = currentFocusedBlock() else { return }
        backend.closeBlock(block)
    }

    @objc public func nextWindowAction(_ sender: Any?) {
        cycleWindow(delta: 1)
    }

    @objc public func previousWindowAction(_ sender: Any?) {
        cycleWindow(delta: -1)
    }

    @objc public func duplicateWindowAction(_ sender: Any?) {
        if let session = currentSession(), let win = currentWindow() {
            duplicateWindow(win, in: session.id)
        }
    }

    @objc public func closeWindowAction(_ sender: Any?) {
        if commandPaletteView != nil {
            dismissCommandPalette(refocusTerminal: true)
            return
        }
        if sandboxLauncherView != nil {
            dismissSandboxLauncher(refocusTerminal: true)
            return
        }
        closeCurrentWindow()
    }

    @objc public func equalizeSplitsAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen else { return }
        equalizeSplits()
    }

    @objc public func clearTerminalAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen else { return }
        if let block = currentFocusedBlock() {
            backend.sendInput(Data([0x0C]), to: block)
        }
    }

    /// Zooms the focused pane to fill the window, or restores the split (⇧⌘↩).
    @objc public func toggleZoomAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen else { return }
        backend.toggleZoom(in: shown.id)
    }

    /// Moves focus to the pane on the left (⌥⌘←).
    @objc public func focusLeftAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen else { return }
        backend.moveFocus(.left, in: shown.id)
    }

    /// Moves focus to the pane on the right (⌥⌘→).
    @objc public func focusRightAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen else { return }
        backend.moveFocus(.right, in: shown.id)
    }

    /// Moves focus to the pane above (⌥⌘↑).
    @objc public func focusUpAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen else { return }
        backend.moveFocus(.up, in: shown.id)
    }

    /// Moves focus to the pane below (⌥⌘↓).
    @objc public func focusDownAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen else { return }
        backend.moveFocus(.down, in: shown.id)
    }

    /// Moves focus to the next pane in layout order (`⌘]`).
    @objc public func focusNextPaneAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen else { return }
        cycleFocusedPane(delta: 1)
    }

    /// Moves focus to the previous pane in layout order (`⌘[`).
    @objc public func focusPreviousPaneAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen else { return }
        cycleFocusedPane(delta: -1)
    }

    /// Toggles the sidebar between the `Sessions` tree and `Activity Inbox` (`⌘.`).
    @objc public func toggleActivityInboxAction(_ sender: Any?) {
        if isRailCollapsed {
            isRailCollapsed = false
            updateRailVisibility(animated: true)
        }
        sidebarState.toggleMode()
    }

    /// Jumps directly to the next waiting/blocked agent across all sessions (`⌥⌘.`).
    @objc public func jumpNextAttentionAction(_ sender: Any?) {
        let attentionWindows = windowsNeedingAttention()
        guard !attentionWindows.isEmpty else {
            showToast(symbol: "checkmark.circle", message: "No waiting agents")
            return
        }
        if let idx = attentionWindows.firstIndex(of: shown.id) {
            let next = attentionWindows[(idx + 1) % attentionWindows.count]
            show(next)
        } else {
            show(attentionWindows[0])
        }
    }

    /// Reveals and focuses the inline sidebar filter field (`⌥⌘F`).
    @objc public func focusSidebarFilterAction(_ sender: Any?) {
        if isRailCollapsed {
            isRailCollapsed = false
            updateRailVisibility(animated: true)
        }
        sidebarState.openFilter()
    }

    /// Navigates back to the previously visited window/pane (`⌥⌘[`).
    @objc public func navigateBackAction(_ sender: Any?) {
        let liveIDs = Set(backend.sessions.flatMap(\.windows).map(\.id))
        while let target = navBackStack.popLast() {
            guard liveIDs.contains(target.0), target.0 != shown.id || target.1 != currentFocusedBlock() else {
                continue
            }
            navForwardStack.append((shown.id, currentFocusedBlock()))
            if navForwardStack.count > Self.maxNavHistoryDepth {
                navForwardStack.removeFirst(navForwardStack.count - Self.maxNavHistoryDepth)
            }
            isNavigatingHistory = true
            show(target.0)
            isNavigatingHistory = false
            if let bid = target.1, currentWindow()?.blocks[bid] != nil {
                backend.focusBlock(bid)
                paneLayout.focus(bid)
            }
            return
        }
    }

    /// Navigates forward in the visited window/pane history (`⌥⌘]`).
    @objc public func navigateForwardAction(_ sender: Any?) {
        let liveIDs = Set(backend.sessions.flatMap(\.windows).map(\.id))
        while let target = navForwardStack.popLast() {
            guard liveIDs.contains(target.0), target.0 != shown.id || target.1 != currentFocusedBlock() else {
                continue
            }
            navBackStack.append((shown.id, currentFocusedBlock()))
            if navBackStack.count > Self.maxNavHistoryDepth {
                navBackStack.removeFirst(navBackStack.count - Self.maxNavHistoryDepth)
            }
            isNavigatingHistory = true
            show(target.0)
            isNavigatingHistory = false
            if let bid = target.1, currentWindow()?.blocks[bid] != nil {
                backend.focusBlock(bid)
                paneLayout.focus(bid)
            }
            return
        }
    }

    /// Opens the floating Terminal Find bar inside the focused pane (`⌘F`).
    @objc public func openFindAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen, let block = currentFocusedBlock() else { return }
        paneLayout.openFind(for: block)
    }

    /// Steps to the next Find match inside the focused pane (`⌘G`).
    @objc public func findNextAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen, let block = currentFocusedBlock() else { return }
        paneLayout.stepFind(for: block, forward: true)
    }

    /// Steps to the previous Find match inside the focused pane (`⇧⌘G`).
    @objc public func findPreviousAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen, let block = currentFocusedBlock() else { return }
        paneLayout.stepFind(for: block, forward: false)
    }

    /// Opens a native file picker and inserts shell-escaped path(s) into the focused pane (`⌃⌘I`).
    @objc public func insertPathAction(_ sender: Any?) {
        guard !isBlockingOverlayOpen, let block = currentFocusedBlock() else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Insert Path"
        panel.directoryURL = URL(fileURLWithPath: currentWorkingDirectory())
        panel.beginSheetModal(for: host) { [weak self] response in
            guard response == .OK,
                  let self,
                  let formatted = TerminalPasteResolver.formatFilePaths(panel.urls),
                  let data = formatted.data(using: .utf8)
            else { return }
            self.backend.sendInput(data, to: block)
            self.paneLayout.focus(block)
        }
    }

    /// Toggles notification mute for the current window.
    @objc public func toggleMuteWindowAction(_ sender: Any?) {
        toggleMute(windowID: shown.id)
    }

    @objc public func selectWindow1Action(_ sender: Any?) { selectWindowInCurrentSession(atOneBasedIndex: 1) }
    @objc public func selectWindow2Action(_ sender: Any?) { selectWindowInCurrentSession(atOneBasedIndex: 2) }
    @objc public func selectWindow3Action(_ sender: Any?) { selectWindowInCurrentSession(atOneBasedIndex: 3) }
    @objc public func selectWindow4Action(_ sender: Any?) { selectWindowInCurrentSession(atOneBasedIndex: 4) }
    @objc public func selectWindow5Action(_ sender: Any?) { selectWindowInCurrentSession(atOneBasedIndex: 5) }
    @objc public func selectWindow6Action(_ sender: Any?) { selectWindowInCurrentSession(atOneBasedIndex: 6) }
    @objc public func selectWindow7Action(_ sender: Any?) { selectWindowInCurrentSession(atOneBasedIndex: 7) }
    @objc public func selectWindow8Action(_ sender: Any?) { selectWindowInCurrentSession(atOneBasedIndex: 8) }
    @objc public func selectWindow9Action(_ sender: Any?) { selectWindowInCurrentSession(atOneBasedIndex: 9) }

    /// Jumps to window `1...9` in the active session (`⌘9` jumps to the last window when >= 9).
    public func selectWindowInCurrentSession(atOneBasedIndex index: Int) {
        guard index >= 1, let session = currentSession(), !session.windows.isEmpty else { return }
        if index == 9 && session.windows.count >= 9 {
            show(session.windows[session.windows.count - 1].id)
            return
        }
        guard index <= session.windows.count else { return }
        show(session.windows[index - 1].id)
    }

    /// Shows or hides the Unified Command Palette (`⌘P`, default MRU windows mode).
    @objc public func toggleSwitcherAction(_ sender: Any?) {
        if commandPaletteView != nil && commandPaletteInitialPrefix.isEmpty {
            dismissCommandPalette()
        } else {
            presentCommandPalette(initialQuery: "")
        }
    }

    /// Shows or hides the Unified Command Palette pre-filled in `> ` command mode (`⇧⌘P` / `⌃⇧P`).
    @objc public func toggleQuickActionsAction(_ sender: Any?) {
        if commandPaletteView != nil && !commandPaletteInitialPrefix.isEmpty {
            dismissCommandPalette()
        } else {
            presentCommandPalette(initialQuery: "> ")
        }
    }

    /// Opens and focuses the Settings window (`⌘,`), creating the commented
    /// default `~/.config/aim/config.toml` template if it does not yet exist.
    @objc public func openSettingsAction(_ sender: Any?) {
        openSettings(section: nil)
    }

    private func openSettings(section: SettingsSection?) {
        settings.ensureConfigFileExists()
        let restartHandler: (@MainActor () -> Void)? = (backend is Nd7dBackend)
            ? { @MainActor [weak self] () -> Void in self?.restartDaemonPreserveSessionsAction(nil) }
            : nil
        let snapshotHandler: (@MainActor () -> Void)? = (backend is Nd7dBackend)
            ? { @MainActor [weak self] () -> Void in self?.saveSessionSnapshotAction(nil) }
            : nil
        let controller = settingsController ?? SettingsWindowController(
            settings: settings,
            backend: backend,
            updater: updater,
            onSendTestNotification: { [weak self] in
                self?.notifications.sendTestNotification()
            },
            onOpenOnboarding: { [weak self] in
                self?.openOnboardingAction(nil)
            },
            onRestartDaemon: restartHandler,
            onSaveSnapshot: snapshotHandler
        )
        settingsController = controller
        if let section {
            controller.selectSection(section)
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// Triggers a Sparkle update check (or opens GitHub Releases in dev builds).
    @objc public func checkForUpdatesAction(_ sender: Any?) {
        if let updater {
            updater.checkForUpdates()
        } else if let url = URL(string: "https://github.com/nd7-dev/aim/releases") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Opens the 3-step guided Welcome & Agent Setup wizard.
    @objc public func openOnboardingAction(_ sender: Any?) {
        let controller = onboardingController ?? OnboardingWindowController(
            settings: settings,
            updater: updater
        )
        onboardingController = controller
        controller.state.refreshScan()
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
        showToast(symbol: "arrow.clockwise", message: "Config reloaded")
    }

    /// Shows the Aim About panel with brand mark and version details.
    @objc public func showAboutAction(_ sender: Any?) {
        Self.showAboutPanel()
    }

    public static func showAboutPanel() {
        let credits = NSAttributedString(
            string: "\(AimBrand.subtitle)\n\(AimBrand.tagline)\n\(AimBrand.domain) · by ND7",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        let shortVersion =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "0.1.0-canary.21"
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

    private func presentCommandPalette(initialQuery: String) {
        if sandboxLauncherView != nil {
            dismissSandboxLauncher(refocusTerminal: false)
        }
        if commandPaletteView != nil {
            dismissCommandPalette(refocusTerminal: false)
        }
        guard let container = host.contentView else { return }
        commandPaletteInitialPrefix = initialQuery
        let overlay = NSHostingView(
            rootView: CommandPaletteOverlay(
                initialQuery: initialQuery,
                windows: buildPaletteWindowEntries(),
                commands: quickActionItems(),
                currentWindowTitle: currentWindow()?.label ?? "Shell",
                currentSessionTitle: currentSession()?.label ?? "Session 1",
                settings: settings,
                onSelectWindow: { [weak self] window in
                    self?.dismissCommandPalette(refocusTerminal: false)
                    self?.show(window)
                },
                onRunCommand: { [weak self] actionID in
                    self?.dismissCommandPalette(refocusTerminal: true)
                    self?.runQuickAction(id: actionID)
                },
                onLaunchAgent: { [weak self] launcher, target in
                    self?.dismissCommandPalette(refocusTerminal: true)
                    self?.launchAgent(launcher, target: target)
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
                    self?.dismissCommandPalette()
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
        commandPaletteView = overlay
        host.makeFirstResponder(overlay)
        animateOverlayIn(overlay)
    }

    private func dismissCommandPalette(refocusTerminal: Bool = true) {
        let overlay = commandPaletteView
        commandPaletteView = nil
        commandPaletteInitialPrefix = ""
        settings.previewThemeID = nil
        removeOverlay(overlay)
        if refocusTerminal, let focused = currentFocusedBlock() {
            paneLayout.focus(focused)
        }
    }

    private func buildPaletteWindowEntries() -> [PaletteWindowEntry] {
        let now = Date()
        let pending = backend.pendingPermissions
        var entries: [PaletteWindowEntry] = []
        for session in backend.sessions {
            for window in session.windows {
                let activeBlock = window.focusedBlock.flatMap { window.blocks[$0] }
                    ?? window.layout.leaves.first.flatMap { window.blocks[$0] }
                let program = activeBlock?.program ?? .shell
                let attention = AgentAttentionState.rollup(window.blocks.values.map(\.attentionState))
                let pendingCount = pending.filter {
                    $0.status == .pending && window.blocks[$0.blockID] != nil
                }.count
                let isBusy = window.blocks.values.contains {
                    $0.attentionState == .unknown && !$0.isAtShellPrompt && $0.activity == .busy
                }
                let earliestStart = window.blocks.keys.compactMap { workingSince[$0] }.min()
                let durationText = earliestStart.map { formatElapsedDuration(now.timeIntervalSince($0)) }
                let rank = mruWindowOrder.firstIndex(of: window.id) ?? Int.max
                entries.append(
                    PaletteWindowEntry(
                        id: window.id,
                        windowLabel: window.label,
                        sessionLabel: session.label,
                        program: program,
                        attention: attention,
                        pendingPermissionCount: pendingCount,
                        isBusy: isBusy,
                        isCurrent: window.id == shown.id,
                        isMuted: notifications.isWindowMuted(window.id),
                        workingDurationText: durationText,
                        mruRank: rank,
                        host: session.host
                    )
                )
            }
        }
        return entries
    }

    private func launchAgent(_ launcher: AimConfig.PaneLauncher, target: LauncherSpawnTarget) {
        switch target {
        case .newWindow:
            newWindow(inSession: nil, launcher: launcher)
        case .splitRight:
            if let block = currentFocusedBlock() {
                let isRemote = currentSession()?.host != nil
                backend.splitBlock(
                    block,
                    axis: .horizontal,
                    launch: launcher.toLaunchSpec(expandHome: !isRemote)
                )
            } else {
                newWindow(inSession: nil, launcher: launcher)
            }
        case .newSession:
            newSession(with: launcher)
        }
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

    /// Intercepts configured non-Command shortcuts (such as `⌃⇧P` for Quick
    /// Actions or any custom non-Command `[keybindings]` entry like `ctrl+tab`
    /// for `next_window` or `opt+h` for `focus_left`) before AppKit forwards
    /// `keyDown` to the terminal PTY. Command-based shortcuts are routed natively
    /// through `MainMenu`.
    private func handleWindowKeyDown(_ event: NSEvent) -> Bool {
        guard railEditing.target == nil,
              host.attachedSheet == nil,
              sandboxLauncherView == nil
        else { return false }
        let paletteOpen = commandPaletteView != nil
        if !paletteOpen, Self.isEditingTextInput(in: host) {
            return false
        }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard !mods.contains(.command) else { return false }
        guard let rawChars = event.charactersIgnoringModifiers?.lowercased(), !rawChars.isEmpty else {
            return false
        }
        // Shift+Tab delivers BackTab (0x19) in AppKit; normalize to "\t" so
        // shortcuts like `ctrl+shift+tab` match `parseKeybinding`.
        let chars = rawChars == "\u{19}" ? "\t" : rawChars

        // Check every configured non-Command `[keybindings]` override first.
        // While the Command Palette is open, only allow palette-toggle shortcuts
        // so navigation/pane bindings (e.g. `ctrl+tab`, `opt+h`) never steal typing
        // or switch windows behind the palette.
        for spec in AimConfig.Keybindings.catalog {
            let effective = settings.keybindings.effectiveShortcut(for: spec.id)
            guard !effective.isEmpty,
                  let parsed = parseKeybinding(effective),
                  !parsed.modifiers.contains(.command),
                  mods == parsed.modifiers,
                  chars == parsed.keyEquivalent
            else { continue }
            if paletteOpen {
                let canonical = AimConfig.Keybindings.canonicalCommand(spec.id)
                guard canonical == "quick_actions" || canonical == "switcher" else {
                    return false
                }
            }
            return dispatchKeybindingCommand(spec.id)
        }

        // Preserve default secondary `⌃⇧P` alias for Quick Actions unless
        // `quick_actions` was explicitly overridden or unbound.
        if settings.keybindings["quick_actions"] == nil,
           let fallback = parseKeybinding("ctrl+shift+p"),
           mods == fallback.modifiers,
           chars == fallback.keyEquivalent
        {
            toggleQuickActionsAction(nil)
            return true
        }
        return false
    }

    private func dispatchKeybindingCommand(_ command: String) -> Bool {
        switch AimConfig.Keybindings.canonicalCommand(command) {
        case "new_window": newWindowAction(nil)
        case "new_session": newSessionAction(nil)
        case "rename_session": renameSessionAction(nil)
        case "next_window": nextWindowAction(nil)
        case "previous_window": previousWindowAction(nil)
        case "duplicate_window": duplicateWindowAction(nil)
        case "close_window": closeWindowAction(nil)
        case "split_right": splitRightAction(nil)
        case "split_down": splitDownAction(nil)
        case "close_pane": closePaneAction(nil)
        case "zoom_pane": toggleZoomAction(nil)
        case "equalize_splits": equalizeSplitsAction(nil)
        case "focus_left": focusLeftAction(nil)
        case "focus_right": focusRightAction(nil)
        case "focus_up": focusUpAction(nil)
        case "focus_down": focusDownAction(nil)
        case "focus_next_pane": focusNextPaneAction(nil)
        case "focus_previous_pane": focusPreviousPaneAction(nil)
        case "toggle_sidebar": toggleSidebar(nil)
        case "toggle_activity_inbox": toggleActivityInboxAction(nil)
        case "jump_next_attention": jumpNextAttentionAction(nil)
        case "sidebar_filter": focusSidebarFilterAction(nil)
        case "navigate_back": navigateBackAction(nil)
        case "navigate_forward": navigateForwardAction(nil)
        case "mute_window": toggleMuteWindowAction(nil)
        case "switcher": toggleSwitcherAction(nil)
        case "quick_actions": toggleQuickActionsAction(nil)
        case "find": openFindAction(nil)
        case "find_next": findNextAction(nil)
        case "find_previous": findPreviousAction(nil)
        case "insert_path": insertPathAction(nil)
        case "select_window_1": selectWindow1Action(nil)
        case "select_window_2": selectWindow2Action(nil)
        case "select_window_3": selectWindow3Action(nil)
        case "select_window_4": selectWindow4Action(nil)
        case "select_window_5": selectWindow5Action(nil)
        case "select_window_6": selectWindow6Action(nil)
        case "select_window_7": selectWindow7Action(nil)
        case "select_window_8": selectWindow8Action(nil)
        case "select_window_9": selectWindow9Action(nil)
        case "copy": NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
        case "paste": NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
        case "select_all": NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
        case "clear_terminal": clearTerminalAction(nil)
        case "font_increase": increaseFontSizeAction(nil)
        case "font_decrease": decreaseFontSizeAction(nil)
        case "font_reset": resetFontSizeAction(nil)
        case "open_config": openSettingsAction(nil)
        case "open_config_file": openConfigFileAction(nil)
        case "reload_config": reloadConfigAction(nil)
        case "toggle_fullscreen": host.toggleFullScreen(nil)
        case "minimize": host.performMiniaturize(nil)
        case "zoom_window": host.performZoom(nil)
        case "hide_app": NSApp.hide(nil)
        case "hide_others": NSApp.hideOtherApplications(nil)
        case "quit": NSApp.terminate(nil)
        default: return false
        }
        return true
    }

    // MARK: - Quick Actions catalog & dispatch

    /// Builds the live list of Quick Actions (commands, toggles, themes, and
    /// open windows) reflecting current window state, settings, and shortcuts.
    public func quickActionItems() -> [QuickActionItem] {
        func shortcut(_ command: String, fallback: String? = nil) -> String? {
            let effective = settings.keybindings.effectiveShortcut(for: command)
            if !effective.isEmpty {
                return formatShortcutDisplay(effective)
            }
            if settings.keybindings[command] != nil {
                return nil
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
                shortcut: shortcut("focus_left"),
                keywords: "navigate move focus left pane"
            ),
            QuickActionItem(
                id: "panes.focus_right",
                title: "Focus Pane Right",
                category: .panes,
                symbol: "arrow.right.square",
                shortcut: shortcut("focus_right"),
                keywords: "navigate move focus right pane"
            ),
            QuickActionItem(
                id: "panes.focus_up",
                title: "Focus Pane Up",
                category: .panes,
                symbol: "arrow.up.square",
                shortcut: shortcut("focus_up"),
                keywords: "navigate move focus up above pane"
            ),
            QuickActionItem(
                id: "panes.focus_down",
                title: "Focus Pane Down",
                category: .panes,
                symbol: "arrow.down.square",
                shortcut: shortcut("focus_down"),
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
                shortcut: shortcut("new_session"),
                keywords: "create session workspace group"
            ),
            QuickActionItem(
                id: "remote.connect",
                title: "Connect Remote Host…",
                category: .windows,
                symbol: "network",
                keywords: "ssh remote host roam quic connect server machine add"
            ),
            QuickActionItem(
                id: "remote.probe_all",
                title: "Probe / Migrate Remote Connections",
                category: .windows,
                symbol: "bolt.horizontal.circle",
                keywords: "remote host probe migrate quic rtt roam network wifi"
            ),
        ] + Self.buildRemoteHostQuickActions(
            hosts: backend.remoteHosts,
            localDaemonVersion: backend.localDaemonVersion
        ) + [
            QuickActionItem(
                id: "windows.switcher",
                title: "Command Palette (Go to Window)…",
                category: .windows,
                symbol: "command",
                shortcut: shortcut("switcher", fallback: "⌘P"),
                keywords: "jump goto switch window session search palette"
            ),
            QuickActionItem(
                id: "windows.jump_next_attention",
                title: "Jump to Next Waiting Agent",
                category: .windows,
                symbol: "exclamationmark.bubble.fill",
                shortcut: shortcut("jump_next_attention", fallback: "⌥⌘."),
                keywords: "attention blocked approval waiting agent inbox next"
            ),
            QuickActionItem(
                id: "windows.navigate_back",
                title: "Navigate Back",
                category: .windows,
                symbol: "chevron.backward.circle",
                shortcut: shortcut("navigate_back", fallback: "⌥⌘["),
                keywords: "back history previous window pane navigate"
            ),
            QuickActionItem(
                id: "windows.navigate_forward",
                title: "Navigate Forward",
                category: .windows,
                symbol: "chevron.forward.circle",
                shortcut: shortcut("navigate_forward", fallback: "⌥⌘]"),
                keywords: "forward history next window pane navigate"
            ),
            QuickActionItem(
                id: "windows.toggle_mute",
                title: notifications.isWindowMuted(shown.id)
                    ? "Unmute Notifications for Current Window"
                    : "Mute Notifications for Current Window",
                category: .windows,
                symbol: notifications.isWindowMuted(shown.id) ? "bell.fill" : "bell.slash.fill",
                badge: notifications.isWindowMuted(shown.id) ? "Muted" : nil,
                keywords: "mute unmute quiet silence notifications window"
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
                shortcut: shortcut("rename_session"),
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
                id: "terminal.find",
                title: "Find in Terminal…",
                category: .terminal,
                symbol: "magnifyingglass",
                shortcut: shortcut("find", fallback: "⌘F"),
                keywords: "find search scrollback grep terminal"
            ),
            QuickActionItem(
                id: "terminal.insert_path",
                title: "Insert File or Folder Path…",
                category: .terminal,
                symbol: "doc.badge.plus",
                shortcut: shortcut("insert_path", fallback: "⌃⌘I"),
                keywords: "insert attach file folder path finder picker"
            ),
            QuickActionItem(
                id: "terminal.clear",
                title: "Clear Terminal",
                category: .terminal,
                symbol: "eraser",
                shortcut: shortcut("clear_terminal", fallback: "⌘K"),
                keywords: "clear screen scrollback clean reset"
            ),
            QuickActionItem(
                id: "terminal.copy",
                title: "Copy Selection",
                category: .terminal,
                symbol: "doc.on.doc",
                shortcut: shortcut("copy"),
                keywords: "copy clipboard yank"
            ),
            QuickActionItem(
                id: "terminal.paste",
                title: "Paste from Clipboard",
                category: .terminal,
                symbol: "doc.on.clipboard",
                shortcut: shortcut("paste"),
                keywords: "paste clipboard insert"
            ),
            QuickActionItem(
                id: "terminal.select_all",
                title: "Select All",
                category: .terminal,
                symbol: "selection.pin.in.out",
                shortcut: shortcut("select_all"),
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
                id: "typography.cursor_anim_off",
                title: "Cursor Animation: Off",
                category: .typography,
                symbol: "cursorarrow",
                badge: settings.cursorAnimation == .off ? "Active" : nil,
                keywords: "cursor animation smooth off disable snap"
            ),
            QuickActionItem(
                id: "typography.cursor_anim_glide",
                title: "Cursor Animation: Glide",
                category: .typography,
                symbol: "wind",
                badge: settings.cursorAnimation == .glide ? "Active" : nil,
                keywords: "cursor animation smooth glide rex movement"
            ),
            QuickActionItem(
                id: "typography.cursor_anim_smear",
                title: "Cursor Animation: Smear",
                category: .typography,
                symbol: "scribble.variable",
                badge: settings.cursorAnimation == .smear ? "Active" : nil,
                keywords: "cursor animation smooth smear warp neovide stretch"
            ),
            QuickActionItem(
                id: "typography.cursor_anim_comet",
                title: "Cursor Animation: Comet",
                category: .typography,
                symbol: "sparkles",
                badge: settings.cursorAnimation == .comet ? "Active" : nil,
                keywords: "cursor animation smooth comet trail kitty ghostty"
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
                id: "view.toggle_activity_inbox",
                title: sidebarState.mode == .activity
                    ? "Switch Sidebar to Sessions Tree"
                    : "Switch Sidebar to Activity Inbox",
                category: .view,
                symbol: "tray.full",
                shortcut: shortcut("toggle_activity_inbox", fallback: "⌘."),
                badge: sidebarState.mode == .activity ? "Inbox" : "Sessions",
                keywords: "activity inbox agents waiting working done sidebar mode"
            ),
            QuickActionItem(
                id: "view.sidebar_filter",
                title: "Filter Sidebar…",
                category: .view,
                symbol: "line.3.horizontal.decrease.circle",
                shortcut: shortcut("sidebar_filter", fallback: "⌥⌘F"),
                keywords: "filter search sidebar sessions windows"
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
                shortcut: shortcut("toggle_fullscreen"),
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
                shortcut: shortcut("minimize"),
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
                id: "settings.sandbox",
                title: "Open Settings: Sandbox & Agents",
                category: .settings,
                symbol: "shield.lefthalf.filled",
                keywords: "preferences sandbox seatbelt agents launchers claude claudep agy codex opencode env policy"
            ),
            QuickActionItem(
                id: "settings.remote_hosts",
                title: "Open Settings: Remote Hosts",
                category: .settings,
                symbol: "network",
                keywords: "preferences remote hosts ssh roam quic tailscale autoconnect add edit remove hide restore hosts.toml"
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
                shortcut: shortcut("open_config_file"),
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
                id: "settings.check_updates",
                title: "Check for Updates…",
                category: .settings,
                symbol: "arrow.triangle.2.circlepath",
                keywords: "update upgrade sparkle version appcast"
            ),
            QuickActionItem(
                id: "settings.onboarding",
                title: "Welcome & Agent Setup…",
                category: .settings,
                symbol: "sparkles",
                keywords: "welcome onboarding setup wizard connect agents install cli doctor"
            ),
            QuickActionItem(
                id: "settings.about",
                title: "About \(AimBrand.productName)",
                category: .settings,
                symbol: "info.circle",
                keywords: "about version info credits"
            ),
            QuickActionItem(
                id: "daemon.restart_preserve",
                title: "Restart Aim Daemon (Preserve Sessions)",
                subtitle: "Restart or upgrade aimd and automatically restore layouts, scrollback, and agents",
                category: .settings,
                symbol: "arrow.triangle.2.circlepath",
                keywords: "daemon aimd restart upgrade update restore persist sessions"
            ),
            QuickActionItem(
                id: "daemon.save_snapshot",
                title: "Save Session Snapshot Now",
                subtitle: "Write current sessions, split layouts, directories, and scrollback to disk",
                category: .settings,
                symbol: "externaldrive.badge.checkmark",
                keywords: "daemon aimd snapshot save backup persist sessions"
            ),
            QuickActionItem(
                id: "settings.quit",
                title: "Quit \(AimBrand.productName)",
                category: .settings,
                symbol: "power",
                shortcut: shortcut("quit"),
                keywords: "quit exit terminate close app",
                isDestructive: true
            ),
        ]

        let currentSupportsSandbox: Bool = {
            guard let hostName = currentSession()?.host else { return true }
            return backend.remoteHosts
                .first(where: { $0.name == hostName })?
                .supportsSeatbeltSandbox ?? true
        }()
        if currentSupportsSandbox {
            items.append(
                QuickActionItem(
                    id: "panes.respawn_sandboxed",
                    title: "Start / Respawn Current Pane Sandboxed",
                    category: .panes,
                    symbol: "shield.lefthalf.filled",
                    keywords: "sandbox seatbelt confine respawn pane"
                )
            )
            items.append(
                QuickActionItem(
                    id: "panes.respawn_unsandboxed",
                    title: "Open Current Pane Unsandboxed",
                    category: .panes,
                    symbol: "shield.slash",
                    keywords: "unsandbox no-sandbox brew xcode respawn pane"
                )
            )
        }

        // Configured agent launchers (start a new window or session directly).
        for launcher in settings.launchers {
            let badge = launcher.sandboxed ? "Sandboxed" : nil
            items.append(
                QuickActionItem(
                    id: "launcher:window:\(launcher.id)",
                    title: "New Window: \(launcher.name)",
                    subtitle: ([launcher.command] + launcher.args).joined(separator: " "),
                    category: .windows,
                    symbol: "sparkles",
                    badge: badge,
                    keywords: "agent launcher window \(launcher.id) \(launcher.name) \(launcher.command)"
                )
            )
            items.append(
                QuickActionItem(
                    id: "launcher:session:\(launcher.id)",
                    title: "New Session: \(launcher.name)",
                    subtitle: ([launcher.command] + launcher.args).joined(separator: " "),
                    category: .windows,
                    symbol: "rectangle.stack.badge.plus",
                    badge: badge,
                    keywords: "agent launcher session \(launcher.id) \(launcher.name) \(launcher.command)",
                    requiresSearch: true
                )
            )
        }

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
        if id.hasPrefix("launcher:window:") {
            let launcherID = String(id.dropFirst("launcher:window:".count))
            if let launcher = settings.launchers.first(where: { $0.id == launcherID }) {
                newWindow(inSession: nil, launcher: launcher)
                return true
            }
            return false
        }
        if id.hasPrefix("launcher:session:") {
            let launcherID = String(id.dropFirst("launcher:session:".count))
            if let launcher = settings.launchers.first(where: { $0.id == launcherID }) {
                newSession(with: launcher)
                return true
            }
            return false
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
        case "panes.respawn_sandboxed":
            if let blockID = currentFocusedBlock(),
               let session = currentSession(),
               let window = currentWindow(),
               let block = window.blocks[blockID]
            {
                let supportsSandbox: Bool = {
                    guard let hostName = session.host else { return true }
                    return backend.remoteHosts
                        .first(where: { $0.name == hostName })?
                        .supportsSeatbeltSandbox ?? true
                }()
                guard supportsSandbox else {
                    showToast(symbol: "shield.slash", message: "Sandbox is only supported on macOS hosts")
                    break
                }
                if block.sandbox.isEffectivelySandboxed {
                    showToast(symbol: "checkmark.shield.fill", message: "Pane is already sandboxed")
                } else if block.isActiveUnsandboxedAgent {
                    presentSandboxLauncher(for: blockID)
                } else {
                    backend.respawnBlock(blockID, sandboxed: true)
                    showToast(symbol: "shield.lefthalf.filled", message: "Respawned sandboxed")
                }
            }
        case "panes.respawn_unsandboxed":
            if let blockID = currentFocusedBlock(),
               let session = currentSession(),
               let window = currentWindow(),
               let block = window.blocks[blockID]
            {
                let supportsSandbox: Bool = {
                    guard let hostName = session.host else { return true }
                    return backend.remoteHosts
                        .first(where: { $0.name == hostName })?
                        .supportsSeatbeltSandbox ?? true
                }()
                guard supportsSandbox else {
                    showToast(symbol: "shield.slash", message: "Sandbox is only supported on macOS hosts")
                    break
                }
                if block.sandbox.isEffectivelySandboxed {
                    requestOpenUnsandboxedWindow(for: blockID)
                } else {
                    showToast(symbol: "shield.slash", message: "Pane is already unsandboxed")
                }
            }

        case "windows.new": newWindowAction(nil)
        case "windows.new_in_cwd": openNewWindowInCurrentDirectory()
        case "windows.new_session": newSessionAction(nil)
        case "windows.switcher": toggleSwitcherAction(nil)
        case "windows.jump_next_attention": jumpNextAttentionAction(nil)
        case "windows.navigate_back": navigateBackAction(nil)
        case "windows.navigate_forward": navigateForwardAction(nil)
        case "windows.toggle_mute": toggleMuteWindowAction(nil)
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
        case "remote.connect":
            presentConnectRemoteHostSheet()
        case "remote.probe_all":
            probeAllRemoteHosts()
        case let id where id.hasPrefix("remote.connect_host:"):
            connectRemoteHost(String(id.dropFirst("remote.connect_host:".count)))
        case let id where id.hasPrefix("remote.disconnect_host:"):
            disconnectRemoteHost(String(id.dropFirst("remote.disconnect_host:".count)))
        case let id where id.hasPrefix("remote.upgrade_host:"):
            upgradeRemoteHost(String(id.dropFirst("remote.upgrade_host:".count)))

        case "terminal.find": openFindAction(nil)
        case "terminal.insert_path": insertPathAction(nil)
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
            let cwd = currentWorkingDirectory()
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(cwd, forType: .string)
            showToast(symbol: "doc.on.doc", message: "Copied \(abbreviateHomePath(cwd))")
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
        case "typography.cursor_anim_off": settings.cursorAnimation = .off
        case "typography.cursor_anim_glide": settings.cursorAnimation = .glide
        case "typography.cursor_anim_smear": settings.cursorAnimation = .smear
        case "typography.cursor_anim_comet": settings.cursorAnimation = .comet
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
        case "view.toggle_activity_inbox": toggleActivityInboxAction(nil)
        case "view.sidebar_filter": focusSidebarFilterAction(nil)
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
        case "settings.sandbox": openSettings(section: .sandbox)
        case "settings.remote_hosts": openSettings(section: .remoteHosts)
        case "settings.interface": openSettings(section: .interface)
        case "settings.shortcuts": openSettings(section: .shortcuts)
        case "settings.open_config": openConfigFileAction(nil)
        case "settings.reload_config": reloadConfigAction(nil)
        case "settings.reset_defaults": settings.resetToDefaults()
        case "settings.check_updates": checkForUpdatesAction(nil)
        case "settings.onboarding": openOnboardingAction(nil)
        case "settings.about": showAboutAction(nil)
        case "daemon.restart_preserve": restartDaemonPreserveSessionsAction(nil)
        case "daemon.save_snapshot": saveSessionSnapshotAction(nil)
        case "settings.quit": NSApp.terminate(nil)

        default:
            return false
        }
        return true
    }

    private func equalizeSplits() {
        guard let window = currentWindow() else { return }
        let splits = collectSplitIDs(from: window.layout)
        guard !splits.isEmpty else { return }
        for splitID in splits {
            backend.setRatio(0.5, ofSplit: splitID, in: window.id)
        }
        showToast(symbol: "rectangle.split.2x2", message: "Splits equalized")
    }

    private func cycleFocusedPane(delta: Int) {
        guard let window = currentWindow() else { return }
        let leaves = window.layout.leaves
        guard leaves.count > 1 else { return }
        let current = window.focusedBlock ?? leaves[0]
        let idx = leaves.firstIndex(of: current) ?? 0
        let next = moveSwitcherSelection(idx, delta: delta, count: leaves.count)
        let target = leaves[next]
        backend.focusBlock(target)
        paneLayout.focus(target)
    }

    private func windowsNeedingAttention() -> [WindowID] {
        let pending = backend.pendingPermissions
        var result: [WindowID] = []
        for session in backend.sessions {
            for window in session.windows {
                let hasPending = pending.contains { $0.status == .pending && window.blocks[$0.blockID] != nil }
                let attention = AgentAttentionState.rollup(window.blocks.values.map(\.attentionState))
                if hasPending || attention == .blocked {
                    result.append(window.id)
                }
            }
        }
        return result
    }

    private func toggleMute(windowID: WindowID) {
        let nowMuted = notifications.toggleMute(windowID: windowID, in: backend.sessions)
        syncSidebarBadges()
        showToast(
            symbol: nowMuted ? "bell.slash.fill" : "bell.fill",
            message: nowMuted ? "Window notifications muted" : "Window notifications unmuted"
        )
    }

    private func markUnread(windowID: WindowID) {
        notifications.markWindowUnread(windowID, in: backend.sessions)
        syncSidebarBadges()
        showToast(symbol: "circle.badge.fill", message: "Marked as unread")
    }

    // MARK: - Terminal Link Opening & Right-Click Context Menu

    private func openTerminalLink(_ target: String, isFilePath: Bool, blockID: BlockID) {
        if !isFilePath {
            guard let url = URL(string: target),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https", "mailto"].contains(scheme)
            else { return }
            NSWorkspace.shared.open(url)
            return
        }

        // Strip trailing `:line` or `:line:col` suffix when opening in macOS.
        let strippedPath = stripLineColumnSuffix(target)
        let expanded: String
        if strippedPath.hasPrefix("~/") {
            expanded = NSHomeDirectory() + String(strippedPath.dropFirst())
        } else if strippedPath.hasPrefix("/") {
            expanded = strippedPath
        } else {
            let baseDir = workingDirectory(forBlock: blockID)
            expanded = URL(fileURLWithPath: baseDir, isDirectory: true)
                .appendingPathComponent(strippedPath)
                .standardizedFileURL.path
        }

        guard FileManager.default.fileExists(atPath: expanded) else {
            showToast(symbol: "exclamationmark.triangle", message: "Not found: \(abbreviateHomePath(expanded))")
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: expanded))
    }

    private func stripLineColumnSuffix(_ raw: String) -> String {
        var path = raw
        // Strip up to two trailing `:digits` suffixes (e.g. `foo.swift:42:10`).
        for _ in 0..<2 {
            if let colon = path.lastIndex(of: ":"),
               colon > path.startIndex
            {
                let tail = path[path.index(after: colon)...]
                if !tail.isEmpty && tail.allSatisfy(\.isNumber) {
                    path = String(path[..<colon])
                    continue
                }
            }
            break
        }
        return path
    }

    private func workingDirectory(forBlock blockID: BlockID) -> String {
        if let local = backend as? LocalNd7Backend,
           let live = local.liveWorkingDirectory(forBlock: blockID),
           !live.isEmpty
        {
            return live
        }
        if let dir = backend.sessions
            .flatMap(\.windows)
            .compactMap({ $0.blocks[blockID]?.workingDirectory })
            .first,
           !dir.isEmpty
        {
            return dir
        }
        return NSHomeDirectory()
    }

    private func makeTerminalContextMenu(
        for blockID: BlockID,
        linkTarget: String?,
        isFilePath: Bool
    ) -> NSMenu {
        contextMenuTargetBlock = blockID
        contextMenuLinkTarget = linkTarget.map { ($0, isFilePath) }

        let menu = NSMenu(title: "Terminal")
        let pane = registry.pane(for: blockID)
        let blockModel = backend.sessions
            .flatMap(\.windows)
            .compactMap { $0.blocks[blockID] }
            .first
        let parentWindow = backend.sessions
            .flatMap(\.windows)
            .first { $0.blocks[blockID] != nil }

        if let linkTarget {
            let title = isFilePath ? "Open File “\(abbreviateHomePath(linkTarget))”" : "Open Link"
            let openItem = NSMenuItem(title: title, action: #selector(contextOpenLinkAction), keyEquivalent: "")
            openItem.target = self
            menu.addItem(openItem)
            menu.addItem(.separator())
        }

        let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
        copyItem.isEnabled = pane.hasActiveSelection
        menu.addItem(copyItem)
        menu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: ""))
        menu.addItem(.separator())

        let splitRight = NSMenuItem(title: "Split Right", action: #selector(contextSplitRightAction), keyEquivalent: "")
        splitRight.target = self
        menu.addItem(splitRight)

        let splitDown = NSMenuItem(title: "Split Down", action: #selector(contextSplitDownAction), keyEquivalent: "")
        splitDown.target = self
        menu.addItem(splitDown)

        if !settings.launchers.isEmpty {
            let launchSubmenu = NSMenu(title: "Launch Agent in Split")
            for launcher in settings.launchers {
                let item = NSMenuItem(
                    title: launcher.sandboxed ? "\(launcher.name) (Sandboxed)" : launcher.name,
                    action: #selector(contextLaunchAgentSplitAction(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = launcher.id
                item.image = ProgramIconRenderer.image(
                    for: launcher.icon,
                    size: 15,
                    darkMode: settings.theme.isDark
                )
                launchSubmenu.addItem(item)
            }
            let launchParent = NSMenuItem(title: "Launch Agent in Split", action: nil, keyEquivalent: "")
            launchParent.submenu = launchSubmenu
            menu.addItem(launchParent)
        }

        menu.addItem(.separator())

        let findItem = NSMenuItem(title: "Find in Terminal…", action: #selector(openFindAction(_:)), keyEquivalent: "")
        findItem.target = self
        menu.addItem(findItem)

        let insertPath = NSMenuItem(title: "Insert File Path…", action: #selector(insertPathAction(_:)), keyEquivalent: "")
        insertPath.target = self
        menu.addItem(insertPath)

        let clearItem = NSMenuItem(title: "Clear Terminal", action: #selector(contextClearTerminalAction), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        menu.addItem(.separator())

        let copyCwd = NSMenuItem(title: "Copy Working Directory", action: #selector(contextCopyCwdAction), keyEquivalent: "")
        copyCwd.target = self
        menu.addItem(copyCwd)

        let revealFinder = NSMenuItem(title: "Reveal Working Directory in Finder", action: #selector(contextRevealFinderAction), keyEquivalent: "")
        revealFinder.target = self
        menu.addItem(revealFinder)

        menu.addItem(.separator())

        if let parentWindow {
            let isMuted = notifications.isWindowMuted(parentWindow.id)
            let muteItem = NSMenuItem(
                title: isMuted ? "Unmute Window Notifications" : "Mute Window Notifications",
                action: #selector(contextToggleMuteAction),
                keyEquivalent: ""
            )
            muteItem.target = self
            muteItem.representedObject = parentWindow.id.rawValue
            menu.addItem(muteItem)
        }

        if let blockModel {
            let parentSession = backend.sessions.first { s in
                s.windows.contains { $0.blocks[blockID] != nil }
            }
            let hostSupportsSandbox = parentSession
                .flatMap { backend.hostInfo(for: $0) }?
                .supportsSeatbeltSandbox ?? true
            if hostSupportsSandbox {
                if blockModel.isActiveUnsandboxedAgent {
                    let startSandboxedItem = NSMenuItem(
                        title: "Start New Sandboxed Window…",
                        action: #selector(contextStartSandboxedWindowAction),
                        keyEquivalent: ""
                    )
                    startSandboxedItem.target = self
                    menu.addItem(startSandboxedItem)
                } else if blockModel.sandbox.isEffectivelySandboxed {
                    let openUnsandboxedItem = NSMenuItem(
                        title: "Open Unsandboxed Window…",
                        action: #selector(contextOpenUnsandboxedWindowAction),
                        keyEquivalent: ""
                    )
                    openUnsandboxedItem.target = self
                    menu.addItem(openUnsandboxedItem)
                } else {
                    let respawnItem = NSMenuItem(
                        title: "Respawn Pane Sandboxed",
                        action: #selector(contextToggleSandboxAction),
                        keyEquivalent: ""
                    )
                    respawnItem.target = self
                    respawnItem.representedObject = true
                    menu.addItem(respawnItem)
                }
            }
        }

        let closeItem = NSMenuItem(title: "Close Pane", action: #selector(contextClosePaneAction), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)

        return menu
    }

    @objc private func contextOpenLinkAction() {
        guard let block = contextMenuTargetBlock, let link = contextMenuLinkTarget else { return }
        openTerminalLink(link.target, isFilePath: link.isFilePath, blockID: block)
    }

    @objc private func contextSplitRightAction() {
        guard let block = contextMenuTargetBlock else { return }
        backend.splitBlock(block, axis: .horizontal)
    }

    @objc private func contextSplitDownAction() {
        guard let block = contextMenuTargetBlock else { return }
        backend.splitBlock(block, axis: .vertical)
    }

    @objc private func contextLaunchAgentSplitAction(_ sender: NSMenuItem) {
        guard let block = contextMenuTargetBlock,
              let launcherID = sender.representedObject as? String,
              let launcher = settings.launchers.first(where: { $0.id == launcherID })
        else { return }
        let isRemote = backend.sessions.first(where: { session in
            session.windows.contains { $0.blocks[block] != nil }
        })?.host != nil
        backend.splitBlock(
            block,
            axis: .horizontal,
            launch: launcher.toLaunchSpec(expandHome: !isRemote)
        )
    }

    @objc private func contextClearTerminalAction() {
        guard let block = contextMenuTargetBlock else { return }
        backend.sendInput(Data([0x0C]), to: block)
    }

    @objc private func contextCopyCwdAction() {
        guard let block = contextMenuTargetBlock else { return }
        let cwd = workingDirectory(forBlock: block)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(cwd, forType: .string)
        showToast(symbol: "doc.on.doc", message: "Copied \(abbreviateHomePath(cwd))")
    }

    @objc private func contextRevealFinderAction() {
        guard let block = contextMenuTargetBlock else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: workingDirectory(forBlock: block)))
    }

    @objc private func contextToggleMuteAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        toggleMute(windowID: WindowID(rawValue: raw))
    }

    @objc private func contextToggleSandboxAction(_ sender: NSMenuItem) {
        guard let block = contextMenuTargetBlock, let nextSandboxed = sender.representedObject as? Bool else { return }
        backend.respawnBlock(block, sandboxed: nextSandboxed)
        showToast(
            symbol: nextSandboxed ? "shield.lefthalf.filled" : "shield.slash",
            message: nextSandboxed ? "Respawned sandboxed" : "Respawned unsandboxed"
        )
    }

    @objc private func contextStartSandboxedWindowAction() {
        guard let block = contextMenuTargetBlock else { return }
        presentSandboxLauncher(for: block)
    }

    @objc private func contextOpenUnsandboxedWindowAction() {
        guard let block = contextMenuTargetBlock else { return }
        requestOpenUnsandboxedWindow(for: block)
    }

    /// Shows a warning before opening a fresh, normal unsandboxed shell window
    /// in the same directory and session — never automatically re-running the
    /// sandboxed agent unsandboxed.
    public func requestOpenUnsandboxedWindow(for blockID: BlockID) {
        guard let (session, _, block) = locateBlock(blockID) else { return }
        let dir = resolvedWorkingDirectory(for: block, in: session)
        let displayDir = dir.isEmpty ? "the remote home directory" : abbreviateHomePath(dir)
        let targetSessionID = session.id

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Open an unsandboxed window?"
        alert.informativeText =
            "This opens a fresh normal shell window in \(displayDir) outside Aim's sandbox with full system access.\n\nNo coding agent will be launched automatically, and the current sandboxed pane stays intact."
        alert.addButton(withTitle: "Open Unsandboxed Shell")
        alert.addButton(withTitle: "Cancel")

        if host.isVisible {
            alert.beginSheetModal(for: host) { [weak self] response in
                if response == .alertFirstButtonReturn {
                    _ = self?.openUnsandboxedShellWindow(in: targetSessionID, workingDirectory: dir)
                }
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            _ = openUnsandboxedShellWindow(in: targetSessionID, workingDirectory: dir)
        }
    }

    /// Opens a fresh, unsandboxed plain shell window (`argv: nil`, `program: .shell`,
    /// `sandboxed: false`) in the same session and working directory as `blockID`,
    /// without starting any agent or closing the sandboxed pane.
    @discardableResult
    public func openUnsandboxedShellWindow(from blockID: BlockID) -> WindowID? {
        guard let (session, _, block) = locateBlock(blockID) else { return nil }
        let dir = resolvedWorkingDirectory(for: block, in: session)
        return openUnsandboxedShellWindow(in: session.id, workingDirectory: dir)
    }

    @discardableResult
    private func openUnsandboxedShellWindow(
        in sessionID: SessionID,
        workingDirectory dir: String
    ) -> WindowID? {
        let spec = PaneLaunchSpec(
            argv: nil,
            env: [:],
            sandboxed: false,
            program: .shell
        )
        guard let newWindowID = backend.newWindow(
            in: sessionID,
            label: "Shell",
            workingDirectory: dir,
            launch: spec
        ) else {
            return nil
        }
        pendingPaneTransition = .newWindow
        show(newWindowID)
        showToast(
            symbol: "shield.slash",
            message: "Opened unsandboxed shell"
        )
        return newWindowID
    }

    private func resolvedWorkingDirectory(for block: Block, in session: Session) -> String {
        if !block.workingDirectory.isEmpty {
            return block.workingDirectory
        }
        // Never leak the local Mac's home directory onto a remote host.
        return session.isRemote ? "" : NSHomeDirectory()
    }

    private func locateBlock(_ blockID: BlockID) -> (Session, Nd7CoreModel.Window, Block)? {
        for session in backend.sessions {
            for win in session.windows {
                if let blk = win.blocks[blockID] {
                    return (session, win, blk)
                }
            }
        }
        return nil
    }

    /// Opens a loading-mode new sandboxed window in the same session with a
    /// centered floating agent picker so the user can pick which coding agent
    /// (or sandboxed shell) to start in the same working directory.
    public func presentSandboxLauncher(for blockID: BlockID) {
        if commandPaletteView != nil {
            dismissCommandPalette(refocusTerminal: false)
        }
        if sandboxLauncherView != nil {
            dismissSandboxLauncher(refocusTerminal: false)
        }
        guard let (session, sourceWindow, block) = locateBlock(blockID),
              let container = host.contentView
        else { return }
        let hostInfo = backend.hostInfo(for: session)
        if let hostInfo, !hostInfo.supportsSeatbeltSandbox {
            showToast(
                symbol: "info.circle",
                message: "Sandboxing isn't supported on \(hostInfo.name)"
            )
            return
        }

        let dir = resolvedWorkingDirectory(for: block, in: session)
        let remoteHostName = hostInfo?.name
        let ctx = PendingSandboxLauncherContext(
            sessionID: session.id,
            sourceWindowID: sourceWindow.id,
            sourceWindowLabel: sourceWindow.label,
            sourceBlockID: block.id,
            workingDirectory: dir,
            detectedProgram: block.program,
            remoteHostName: remoteHostName,
            isRemote: session.isRemote
        )
        activeSandboxLauncher = ctx
        sandboxLauncherGeneration &+= 1
        let expectedGeneration = sandboxLauncherGeneration
        settings.setHostFolded(session.host ?? "__local__", folded: false)
        settings.setSessionFolded(session.id, folded: false)
        sidebarState.pendingSandboxWindowSessionID = session.id
        sidebarState.pendingSandboxWindowDirectory = dir

        let keyMonitorBox = SandboxLauncherKeyMonitorBox()
        sandboxLauncherKeyMonitor = keyMonitorBox
        let stage = NSHostingView(
            rootView: SandboxLauncherStageView(
                workingDirectory: dir,
                detectedProgram: block.program,
                remoteHostName: remoteHostName,
                settings: settings,
                keyMonitorBox: keyMonitorBox,
                shouldHandleKeyEvent: { [weak self] event in
                    guard let self,
                          self.sandboxLauncherView != nil,
                          self.sandboxLauncherGeneration == expectedGeneration,
                          self.commandPaletteView == nil,
                          self.railEditing.target == nil,
                          self.host.attachedSheet == nil,
                          !Self.isEditingTextInput(in: self.host)
                    else { return false }
                    return event.window == nil || event.window === self.host
                },
                onSelect: { [weak self] option in
                    self?.completeSandboxLauncher(with: option)
                },
                onOpenLauncherSettings: { [weak self] in
                    self?.dismissSandboxLauncher(refocusTerminal: false)
                    self?.openSettings(section: .sandbox)
                },
                onCancel: { [weak self] in
                    self?.dismissSandboxLauncher(refocusTerminal: true)
                }
            )
        )
        stage.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stage, positioned: .above, relativeTo: paneLayout)
        NSLayoutConstraint.activate([
            stage.leadingAnchor.constraint(equalTo: paneLayout.leadingAnchor),
            stage.trailingAnchor.constraint(equalTo: paneLayout.trailingAnchor),
            stage.topAnchor.constraint(equalTo: paneLayout.topAnchor),
            stage.bottomAnchor.constraint(equalTo: paneLayout.bottomAnchor),
        ])
        sandboxLauncherView = stage
        paneLayout.isHidden = true
        host.makeFirstResponder(stage)
        animateOverlayIn(stage)
    }

    /// Launches the chosen agent (or sandboxed shell) inside a new sandboxed
    /// window in the same session, and applies `[sandbox] unsandboxed_handoff`
    /// (`ask` / `close` / `keep`) for the previous unsandboxed window.
    public func completeSandboxLauncher(with option: SandboxLauncherOption) {
        guard let ctx = activeSandboxLauncher else { return }
        dismissSandboxLauncher(refocusTerminal: false)

        let launchSpec = option.toForcedSandboxedLaunchSpec(expandHome: !ctx.isRemote)
        guard let newWindowID = backend.newWindow(
            in: ctx.sessionID,
            label: option.name,
            workingDirectory: ctx.workingDirectory,
            launch: launchSpec
        ) else {
            refocusCurrentTerminal()
            showToast(symbol: "exclamationmark.triangle", message: "Couldn't start sandboxed window")
            return
        }

        switch settings.sandboxConfig.unsandboxedHandoff {
        case .close:
            // On remote hosts, `newWindow` returns an optimistic `pending-win-...`
            // placeholder while `session.new_window` runs concurrently. Defer
            // closing the source pane until the real remote window is confirmed
            // so we never race `block.close` ahead of `session.new_window` or
            // kill the live agent if remote creation fails.
            if newWindowID.rawValue.hasPrefix("pending-") {
                pendingAutoCloseBlockByWindow[newWindowID] = ctx.sourceBlockID
            } else {
                // Close only the promoted pane (automatically closes the source
                // window if it was a single-pane window, while preserving sibling
                // panes in split windows).
                backend.closeBlock(ctx.sourceBlockID)
            }
        case .ask:
            pendingCloseUnsandboxedByWindow[newWindowID] = PendingCloseUnsandboxedPrompt(
                previousBlockID: ctx.sourceBlockID,
                previousWindowID: ctx.sourceWindowID,
                sessionID: ctx.sessionID,
                previousLabel: ctx.sourceWindowLabel
            )
        case .keep:
            break
        }

        pendingPaneTransition = .newWindow
        show(newWindowID)
        showToast(
            symbol: "checkmark.shield.fill",
            message: "Started \(option.name) sandboxed"
        )
    }

    public func dismissSandboxLauncher(refocusTerminal: Bool = true) {
        let stage = sandboxLauncherView
        sandboxLauncherGeneration &+= 1
        sandboxLauncherKeyMonitor?.remove()
        sandboxLauncherKeyMonitor = nil
        sandboxLauncherView = nil
        activeSandboxLauncher = nil
        sidebarState.pendingSandboxWindowSessionID = nil
        sidebarState.pendingSandboxWindowDirectory = nil
        paneLayout.isHidden = false
        removeOverlay(stage)
        if refocusTerminal, let focused = currentFocusedBlock() {
            paneLayout.focus(focused)
        }
    }

    /// Closes only the promoted unsandboxed pane (which also closes the window
    /// if it was single-pane, while preserving sibling panes in split windows).
    public func closePreviousUnsandboxedBlock(_ previousBlockID: BlockID) {
        pendingCloseUnsandboxedByWindow.removeValue(forKey: shown.id)
        backend.closeBlock(previousBlockID)
        layOut()
    }

    private func dismissClosePreviousUnsandboxedBanner() {
        pendingCloseUnsandboxedByWindow.removeValue(forKey: shown.id)
        layOut()
    }

    @objc private func contextClosePaneAction() {
        guard let block = contextMenuTargetBlock else { return }
        backend.closeBlock(block)
    }

    private func collectSplitIDs(from node: SplitNode) -> [SplitID] {
        guard case let .split(id, _, _, first, second) = node else { return [] }
        return [id] + collectSplitIDs(from: first) + collectSplitIDs(from: second)
    }

    private func cycleWindow(delta: Int) {
        let windows = sidebarOrderedWindows(
            sessions: backend.sessions,
            remoteHosts: backend.remoteHosts
        )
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
        let targetSession = backend.sessions.first(where: { $0.id == sessionID })
        let isRemote = targetSession?.host != nil
        let dir: String
        if let activeSession = currentSession(), activeSession.id == sessionID {
            dir = currentWorkingDirectory()
        } else if let session = targetSession,
                  let lastWin = session.windows.last,
                  let blockID = lastWin.focusedBlock ?? lastWin.layout.leaves.first,
                  let recorded = lastWin.blocks[blockID]?.workingDirectory,
                  !recorded.isEmpty
        {
            dir = recorded
        } else {
            dir = isRemote ? "" : NSHomeDirectory()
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

    /// Opens a new window running a configured agent launcher (with its custom
    /// command, arguments, environment variables, and sandbox setting).
    public func newWindow(inSession sessionID: SessionID?, launcher: AimConfig.PaneLauncher) {
        let targetSessionID: SessionID
        if let sessionID {
            targetSessionID = sessionID
        } else if let current = currentSession() {
            targetSessionID = current.id
        } else if let first = backend.sessions.first {
            targetSessionID = first.id
        } else {
            newSession(with: launcher)
            return
        }

        let targetSession = backend.sessions.first(where: { $0.id == targetSessionID })
        let isRemote = targetSession?.host != nil
        let dir: String
        if let activeSession = currentSession(), activeSession.id == targetSessionID {
            dir = currentWorkingDirectory()
        } else if let session = targetSession,
                  let lastWin = session.windows.last,
                  let blockID = lastWin.focusedBlock ?? lastWin.layout.leaves.first,
                  let recorded = lastWin.blocks[blockID]?.workingDirectory,
                  !recorded.isEmpty
        {
            dir = recorded
        } else {
            dir = isRemote ? "" : NSHomeDirectory()
        }

        if let id = backend.newWindow(
            in: targetSessionID,
            label: launcher.name,
            workingDirectory: dir,
            launch: launcher.toLaunchSpec(expandHome: !isRemote)
        ) {
            pendingPaneTransition = .newWindow
            show(id)
        }
    }

    /// Starts a new local session running a configured agent launcher.
    public func newSession(with launcher: AimConfig.PaneLauncher) {
        settings.setHostFolded("__local__", folded: false)
        let session = backend.createSession(
            label: Self.nextSessionLabel(in: backend.sessions, host: nil),
            workingDirectory: currentLocalWorkingDirectory(),
            launch: launcher.toLaunchSpec()
        )
        if let window = backend.sessions.first(where: { $0.id == session })?.windows.first {
            backend.setLabel(launcher.name, forWindow: window.id)
            pendingPaneTransition = .newSession
            show(window.id)
        }
    }

    private func splitWindow(_ windowID: WindowID, axis: SplitAxis) {
        show(windowID)
        if let block = currentFocusedBlock() {
            backend.splitBlock(block, axis: axis)
        }
    }

    private func duplicateWindow(_ window: Nd7CoreModel.Window, in sessionID: SessionID) {
        let isRemote = backend.sessions.first(where: { $0.id == sessionID })?.host != nil
        let dir: String
        if window.id == shown.id {
            dir = currentWorkingDirectory()
        } else if let blockID = window.focusedBlock ?? window.layout.leaves.first,
                  let recorded = window.blocks[blockID]?.workingDirectory,
                  !recorded.isEmpty
        {
            dir = recorded
        } else {
            dir = isRemote ? "" : NSHomeDirectory()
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

    /// Working directory safe to pass to local `aimd` (`This Mac`): never leaks
    /// a remote host's path or a deleted directory into local session creation.
    private func currentLocalWorkingDirectory() -> String {
        if currentSession()?.host != nil {
            return NSHomeDirectory()
        }
        let dir = currentWorkingDirectory()
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue {
            return dir
        }
        return NSHomeDirectory()
    }

    private func currentWorkingDirectory() -> String {
        let isRemote = currentSession()?.host != nil
        guard let window = currentWindow(),
              let blockID = window.focusedBlock ?? window.layout.leaves.first
        else { return isRemote ? "" : NSHomeDirectory() }
        if !isRemote,
           let local = backend as? LocalNd7Backend,
           let live = local.liveWorkingDirectory(forBlock: blockID) {
            return live
        }
        if let dir = window.blocks[blockID]?.workingDirectory, !dir.isEmpty {
            return dir
        }
        return isRemote ? "" : NSHomeDirectory()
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
            host.isOpaque = false
            host.backgroundColor = .clear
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
            baseEffectView.isHidden = true
            let solid = theme.sidebarBackgroundNSColor
            baseTintView.layer?.backgroundColor = solid.cgColor
            host.isOpaque = true
            host.backgroundColor = solid
        }
        host.invalidateShadow()
    }

    private func updateBaseTintMask() {
        let isTranslucent = settings.opacity < 0.999
        guard isTranslucent,
              !baseTintView.bounds.isNull,
              !baseTintView.bounds.isEmpty,
              baseTintView.bounds.width > 0,
              baseTintView.bounds.height > 0
        else {
            baseTintView.layer?.mask = nil
            return
        }
        let path = CGMutablePath()
        path.addRect(baseTintView.bounds)
        for card in paneLayout.visibleCardRects(in: baseTintView) {
            let rect = card.rect
            guard !rect.isNull, !rect.isEmpty, rect.width > 0, rect.height > 0 else { continue }
            let radius = max(0, min(card.cornerRadius, rect.width / 2, rect.height / 2))
            path.addRoundedRect(
                in: rect,
                cornerWidth: radius,
                cornerHeight: radius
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
        var shouldRefreshDockBadge = false
        withObservationTracking {
            let theme = settings.theme
            let appearanceName: NSAppearance.Name = theme.isDark ? .darkAqua : .aqua
            host.appearance = NSAppearance(named: appearanceName)
            _ = settings.blurRadius
            statsMonitor.update(config: settings.statsConfig)
            syncStatsMonitorPauseState()
            applyWindowBackdrop()
            toastHUD.applyTheme(theme)
            daemonUpdateBanner.applyTheme(theme)
            appUpdateBanner.applyTheme(theme)
            localFallbackBanner.applyTheme(theme)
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
            let badgeModeChanged = paneLayout.sandboxBadgeMode != settings.sandboxConfig.badgeMode
            let promptPrefChanged = paneLayout.promptOnUnsandboxedAgent != settings.sandboxConfig.promptOnUnsandboxedAgent
            let handoffChanged = lastSandboxHandoffMode != settings.sandboxConfig.unsandboxedHandoff
            lastSandboxHandoffMode = settings.sandboxConfig.unsandboxedHandoff
            paneLayout.sandboxBadgeMode = settings.sandboxConfig.badgeMode
            paneLayout.promptOnUnsandboxedAgent = settings.sandboxConfig.promptOnUnsandboxedAgent
            if let local = backend as? LocalNd7Backend {
                local.closeOnCleanExit = settings.closeOnCleanExit
            } else if let daemon = backend as? Nd7dBackend {
                daemon.closeOnCleanExit = settings.closeOnCleanExit
                daemon.sandboxConfig = settings.sandboxConfig
            }
            if badgeModeChanged || promptPrefChanged || handoffChanged {
                layOut()
            }
            let notifEnabled = settings.notificationsEnabled
            let dockBadgeEnabled = settings.notificationsDockBadge
            let badgeEnabled = notifEnabled && dockBadgeEnabled
            if lastNotificationsBadgeEnabled != badgeEnabled {
                lastNotificationsBadgeEnabled = badgeEnabled
                shouldRefreshDockBadge = true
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
        if shouldRefreshDockBadge {
            notifications.refreshDockBadge(sessions: backend.sessions)
        }
    }

    /// Lays the shown window out and waits for the next change to the
    /// workspace, which brings us back here. Every change — a split, a closed
    /// block, a rename, the focus moving — is read off the model the same way.
    private func follow() {
        withObservationTracking {
            layOut()
            updateDaemonUpdateBanner()
            updateDaemonDisconnectedBanner()
            updateAppUpdateBanner()
        } onChange: { [weak self] in
            // The change is still being made, so the model is read back on the
            // next turn of the main actor, once it is in.
            Task { @MainActor in self?.follow() }
        }
    }

    /// Gracefully restarts the background `aimd` daemon while preserving and
    /// restoring all sessions, split layouts, directories, scrollback, and agents.
    @objc public func restartDaemonPreserveSessionsAction(_ sender: Any?) {
        guard let daemon = backend as? Nd7dBackend else {
            showToast(symbol: "info.circle", message: "Daemon restart requires aimd (not --local)")
            return
        }
        guard !isRestartingDaemon else { return }
        isRestartingDaemon = true
        daemonUpdateBanner.setBusy(true)
        showToast(symbol: "arrow.triangle.2.circlepath", message: "Restarting aimd & restoring sessions…")
        Task { @MainActor [weak self] in
            defer {
                self?.isRestartingDaemon = false
                self?.daemonUpdateBanner.setBusy(false)
                self?.updateDaemonUpdateBanner()
            }
            do {
                let version = try await daemon.restartDaemon(discardSnapshot: false)
                self?.dismissedDaemonUpdatePair = nil
                self?.showToast(
                    symbol: "checkmark.circle",
                    message: "aimd v\(version.version) restarted — sessions restored"
                )
            } catch {
                self?.showToast(
                    symbol: "exclamationmark.triangle",
                    message: "Failed to restart aimd: \(error.localizedDescription)"
                )
            }
        }
    }

    /// Writes an immediate session snapshot to disk via `server.snapshot`.
    @objc public func saveSessionSnapshotAction(_ sender: Any?) {
        guard let daemon = backend as? Nd7dBackend else {
            showToast(symbol: "info.circle", message: "Session snapshots require aimd (not --local)")
            return
        }
        do {
            let snap = try daemon.saveSnapshotNow()
            let sessWord = snap.sessions == 1 ? "session" : "sessions"
            let paneWord = snap.blocks == 1 ? "pane" : "panes"
            showToast(
                symbol: "externaldrive.badge.checkmark",
                message: "Saved \(snap.sessions) \(sessWord), \(snap.blocks) \(paneWord)"
            )
        } catch {
            showToast(
                symbol: "exclamationmark.triangle",
                message: "Snapshot failed: \(error.localizedDescription)"
            )
        }
    }

    /// Attempts to reconnect to `aimd` when the app fell back to `LocalNd7Backend`
    /// unexpectedly at launch, or restarts/reconnects `aimd` if a live daemon
    /// connection dropped.
    @objc public func reconnectToDaemonAction(_ sender: Any?) {
        if let onReconnectDaemon {
            guard !isReconnectingDaemon else { return }
            isReconnectingDaemon = true
            localFallbackBanner.setBusy(true)
            showToast(symbol: "arrow.triangle.2.circlepath", message: "Connecting to aimd…")
            Task { @MainActor [weak self] in
                guard let self else { return }
                let errorMessage = await onReconnectDaemon()
                self.isReconnectingDaemon = false
                self.localFallbackBanner.setBusy(false)
                if let errorMessage {
                    self.localFallbackBanner.configure(reason: errorMessage, canReconnect: true)
                    self.showToast(
                        symbol: "exclamationmark.triangle",
                        message: "Could not connect to aimd: \(errorMessage)"
                    )
                } else {
                    self.localFallbackBanner.isHidden = true
                }
            }
            return
        }

        guard let daemon = backend as? Nd7dBackend else {
            showToast(symbol: "exclamationmark.triangle", message: "Reconnect unavailable in --local mode")
            return
        }
        guard !isReconnectingDaemon else { return }
        isReconnectingDaemon = true
        localFallbackBanner.setBusy(true)
        showToast(symbol: "arrow.triangle.2.circlepath", message: "Reconnecting to aimd…")
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isReconnectingDaemon = false
                self.localFallbackBanner.setBusy(false)
                self.updateDaemonDisconnectedBanner()
            }
            do {
                let version = try await daemon.reconnectOrRestartDaemon()
                self.dismissedLiveDaemonDisconnect = false
                self.showToast(
                    symbol: "checkmark.circle",
                    message: "Connected to aimd v\(version.version)"
                )
            } catch {
                self.localFallbackBanner.configureLiveDisconnect(reason: error.localizedDescription)
                self.showToast(
                    symbol: "exclamationmark.triangle",
                    message: "Could not start aimd: \(error.localizedDescription)"
                )
            }
        }
    }

    public func dismissLocalFallbackBanner() {
        if daemonFallbackReason == nil && backend.isDaemonDisconnected {
            dismissedLiveDaemonDisconnect = true
        }
        localFallbackBanner.isHidden = true
    }

    private func updateDaemonDisconnectedBanner() {
        let isDisconnected = backend.isDaemonDisconnected
        let reason = backend.daemonDisconnectReason
        guard daemonFallbackReason == nil else { return }
        guard isDisconnected else {
            dismissedLiveDaemonDisconnect = false
            localFallbackBanner.isHidden = true
            return
        }
        daemonUpdateBanner.isHidden = true
        guard !dismissedLiveDaemonDisconnect else {
            localFallbackBanner.isHidden = true
            return
        }
        localFallbackBanner.configureLiveDisconnect(reason: reason)
        localFallbackBanner.isHidden = false
    }

    private func dismissDaemonUpdateBanner() {
        if let daemon = backend as? Nd7dBackend,
           let bundled = Nd7dLocator.liveBundledDaemonVersion()
        {
            dismissedDaemonUpdatePair = "\(daemon.serverVersion.version)->\(bundled)"
        }
        daemonUpdateBanner.isHidden = true
        updateAppUpdateBanner()
    }

    private func handleAppUpdateAvailable(_ update: AimAvailableUpdate) {
        let current = updater?.currentShortVersion ?? AimUpdater.formatVersion()
        notifications.notifyAppUpdateAvailable(
            version: update.version,
            currentVersion: current,
            releaseNotesURL: update.releaseNotesURL
        )
        updateAppUpdateBanner()
    }

    public func dismissAppUpdateBanner() {
        if let version = updater?.availableUpdate?.version {
            dismissedAppUpdateVersion = version
        }
        appUpdateBanner.isHidden = true
    }

    private func updateAppUpdateBanner() {
        guard let update = updater?.availableUpdate,
              dismissedAppUpdateVersion != update.version,
              localFallbackBanner.isHidden,
              daemonUpdateBanner.isHidden
        else {
            appUpdateBanner.isHidden = true
            return
        }
        appUpdateBanner.configure(newVersion: update.version)
        appUpdateBanner.isHidden = false
    }

    private func updateDaemonUpdateBanner() {
        guard let daemon = backend as? Nd7dBackend,
              let bundled = Nd7dLocator.liveBundledDaemonVersion()
        else {
            daemonUpdateBanner.isHidden = true
            updateAppUpdateBanner()
            return
        }
        let running = daemon.serverVersion.version
        let pairKey = "\(running)->\(bundled)"
        guard Nd7dLocator.isVersion(bundled, newerThan: running),
              dismissedDaemonUpdatePair != pairKey
        else {
            daemonUpdateBanner.isHidden = true
            updateAppUpdateBanner()
            return
        }
        daemonUpdateBanner.configure(runningVersion: running, bundledVersion: bundled)
        daemonUpdateBanner.isHidden = false
        updateAppUpdateBanner()
    }

    /// Returns whether `window.firstResponder` is currently an active UI text
    /// input (such as `PaneFindBarView`, `SidebarFilterBar`, or an inline
    /// sidebar rename field) so background layout passes do not steal keyboard
    /// focus while the user is typing.
    public static func isEditingTextInput(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if let field = responder as? NSTextField {
            return field.window === window && !field.isHiddenOrHasHiddenAncestor
        }
        if let textView = responder as? NSTextView {
            if textView.isFieldEditor {
                if let hostView = textView.delegate as? NSView {
                    return hostView.window === window && !hostView.isHiddenOrHasHiddenAncestor
                }
                return textView.window === window && !textView.isHiddenOrHasHiddenAncestor
            }
            return textView.isEditable
                && textView.window === window
                && !textView.isHiddenOrHasHiddenAncestor
        }
        return false
    }

    /// Shows what the model now says about the window on screen. A window that
    /// is gone leaves the first one that remains; the last one leaves nothing
    /// to show, and the window closes.
    private func layOut() {
        registry.dropClosedBlocks()
        if let ctx = activeSandboxLauncher,
           !backend.sessions.contains(where: { $0.id == ctx.sessionID })
        {
            dismissSandboxLauncher(refocusTerminal: false)
            showToast(symbol: "exclamationmark.triangle", message: "Target session closed")
        }
        let liveBlockIDs = Set(
            backend.sessions.flatMap { $0.windows.flatMap { $0.blocks.keys } }
        )
        paneLayout.pruneDismissedSandboxPrompts(liveBlocks: liveBlockIDs)

        // Remap `shown.id` and ALL pending sandbox-handoff keys across
        // optimistic `pending-win-...` -> confirmed remote `WindowID` swaps.
        var replacedByOldID: [WindowID: WindowID] = [:]
        var candidateOldIDs: Set<WindowID> = [shown.id]
        candidateOldIDs.formUnion(pendingCloseUnsandboxedByWindow.keys)
        candidateOldIDs.formUnion(pendingAutoCloseBlockByWindow.keys)
        for oldID in candidateOldIDs {
            if let replacement = backend.consumeReplacedWindowID(for: oldID) {
                replacedByOldID[oldID] = replacement
            }
        }
        for (oldID, replacement) in replacedByOldID {
            if let pendingClose = pendingCloseUnsandboxedByWindow.removeValue(forKey: oldID) {
                pendingCloseUnsandboxedByWindow[replacement] = pendingClose
            }
            if let sourceBlockToClose = pendingAutoCloseBlockByWindow.removeValue(forKey: oldID) {
                backend.closeBlock(sourceBlockToClose)
            }
        }
        if let replacement = replacedByOldID[shown.id] {
            shown.id = replacement
            pendingPaneTransition = .automatic
        }
        let liveWindowIDs = Set(backend.sessions.flatMap { $0.windows.map(\.id) })
        pendingCloseUnsandboxedByWindow = pendingCloseUnsandboxedByWindow.filter { key, _ in
            liveWindowIDs.contains(key)
        }
        pendingAutoCloseBlockByWindow = pendingAutoCloseBlockByWindow.filter { key, _ in
            liveWindowIDs.contains(key)
        }
        let windows = sidebarOrderedWindows(
            sessions: backend.sessions,
            remoteHosts: backend.remoteHosts
        )
        guard let target = fallbackWindowAfterClose(
            shownID: shown.id,
            previousOrder: lastSidebarWindowOrder,
            currentWindows: windows
        ) else {
            lastSidebarWindowOrder = []
            host.close()
            return
        }
        lastSidebarWindowOrder = windows.map(\.id)

        // Only on a real change: writing the same id back would wake the
        // rail, and this method with it, for nothing.
        if shown.id != target.id {
            shown.id = target.id
            settings.lastActiveWindowID = target.id.rawValue
        }
        let owningSession = backend.sessions.first { session in
            session.windows.contains { $0.id == target.id }
        }
        let remoteHost = owningSession.flatMap { backend.hostInfo(for: $0) }
        let blockLinkStatus = backend.blockLinkStatus

        let pendingPermissions = backend.pendingPermissions
        let pendingByBlock = Dictionary(grouping: pendingPermissions, by: \.blockID)
        if let remoteHost {
            host.title = "@\(remoteHost.name) — \(target.label)"
        } else {
            host.title = target.label
        }
        let windowChanged = lastLaidOutWindowID != target.id
        let focusedBlockChanged = lastLaidOutFocusedBlockID != target.focusedBlock
        lastLaidOutWindowID = target.id
        lastLaidOutFocusedBlockID = target.focusedBlock

        let closePreviousBanner: PaneSandboxBannerDescriptor?
        if let pendingClose = pendingCloseUnsandboxedByWindow[target.id] {
            let sourceMatch: (Nd7CoreModel.Window, Block)? = backend.sessions
                .first(where: { $0.id == pendingClose.sessionID })?
                .windows
                .compactMap { win -> (Nd7CoreModel.Window, Block)? in
                    guard let blk = win.blocks[pendingClose.previousBlockID] else { return nil }
                    return (win, blk)
                }
                .first
            if let (sourceWin, sourceBlock) = sourceMatch,
               settings.sandboxConfig.unsandboxedHandoff == .ask
            {
                let isSplit = sourceWin.layout.leaves.count > 1
                let chipLabel = isSplit
                    ? (sourceBlock.agentDisplayName ?? sourceBlock.label)
                    : sourceWin.label
                closePreviousBanner = .closePreviousUnsandboxed(
                    previousBlockID: pendingClose.previousBlockID,
                    previousWindowID: sourceWin.id,
                    sessionID: pendingClose.sessionID,
                    previousLabel: chipLabel,
                    isSplitPane: isSplit
                )
            } else {
                pendingCloseUnsandboxedByWindow.removeValue(forKey: target.id)
                closePreviousBanner = nil
            }
        } else {
            closePreviousBanner = nil
        }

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
            pendingPermissionsByBlock: pendingByBlock,
            remoteHost: remoteHost,
            blockLinkStatus: blockLinkStatus,
            closePreviousUnsandboxedBanner: closePreviousBanner
        )
        let isKeyAndActive = NSApp.isActive && host.isKeyWindow
        paneLayout.setWindowFocused(isKeyAndActive)
        if commandPaletteView == nil && sandboxLauncherView == nil && railEditing.target == nil,
           let focused = target.focusedBlock
        {
            let preserveTextInput = !windowChanged
                && !focusedBlockChanged
                && Self.isEditingTextInput(in: host)
            paneLayout.focus(focused, makeFirstResponder: !preserveTextInput)
        }
        reconcileWorkingTimers(sessions: backend.sessions)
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
        syncSidebarBadges()
    }

    private func reconcileWorkingTimers(sessions: [Session]) {
        let now = Date()
        var activeWorkingBlocks = Set<BlockID>()
        for session in sessions {
            for window in session.windows {
                for (blockID, block) in window.blocks {
                    let isWorking = block.attentionState == .working
                        || (block.attentionState == .unknown && !block.isAtShellPrompt && block.activity == .busy)
                    if isWorking {
                        activeWorkingBlocks.insert(blockID)
                        if workingSince[blockID] == nil {
                            workingSince[blockID] = now
                        }
                    }
                }
            }
        }
        workingSince = workingSince.filter { activeWorkingBlocks.contains($0.key) }
    }

    // MARK: - Remote Host Actions

    private func connectRemoteHost(_ hostName: String) {
        showToast(symbol: "network", message: "Connecting to \(hostName)…")
        settings.setHostFolded(hostName, folded: false)
        backend.connectRemoteHost(hostName) { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(info):
                let transport = info.transportDisplayName
                let rtt = info.rttMs.map { " · \($0)ms" } ?? ""
                self.showToast(
                    symbol: info.transportSymbolName,
                    message: "Connected to \(info.name) (\(transport)\(rtt))"
                )
                // Focus an existing window on this host, or create one if empty.
                let hostSessions = self.backend.sessions.filter { $0.host == hostName }
                if let firstWindow = hostSessions.first?.windows.first {
                    self.show(firstWindow.id)
                } else {
                    self.newSessionOnHost(hostName)
                }
            case let .failure(error):
                self.showToast(
                    symbol: "exclamationmark.triangle",
                    message: "Connect \(hostName) failed: \(error.localizedDescription)"
                )
            }
        }
    }

    private func disconnectRemoteHost(_ hostName: String) {
        backend.disconnectRemoteHost(hostName)
        showToast(symbol: "wifi.slash", message: "Disconnected \(hostName)")
    }

    private func reconnectRemoteHost(_ hostName: String) {
        showToast(symbol: "arrow.triangle.2.circlepath", message: "Reconnecting to \(hostName)…")
        settings.setHostFolded(hostName, folded: false)
        backend.reconnectRemoteHost(hostName) { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(info):
                let transport = info.transportDisplayName
                let rtt = info.rttMs.map { " · \($0)ms" } ?? ""
                self.showToast(
                    symbol: info.transportSymbolName,
                    message: "Connected to \(info.name) (\(transport)\(rtt))"
                )
            case let .failure(error):
                self.showToast(
                    symbol: "exclamationmark.triangle",
                    message: "Reconnect \(hostName) failed: \(error.localizedDescription)"
                )
            }
        }
    }

    /// Builds per-host remote actions for `⌘P >` so disconnected hosts can be
    /// connected directly from the Command Palette without cluttering the sidebar.
    nonisolated static func buildRemoteHostQuickActions(
        hosts: [RemoteHostInfo],
        localDaemonVersion: String?
    ) -> [QuickActionItem] {
        let sorted = hosts.sorted { lhs, rhs in
            if lhs.adHoc != rhs.adHoc { return !lhs.adHoc }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        var items: [QuickActionItem] = []
        for host in sorted {
            let tagKeywords = host.tags.joined(separator: " ")
            let baseKeywords = "remote ssh host roam @\(host.name) \(host.name) \(host.sshTarget) \(tagKeywords)"
            if host.isProminentInSidebar {
                if host.isOutdated(comparedTo: localDaemonVersion), let target = localDaemonVersion {
                    let fromVer = host.serverVersion.map { "v\($0) → " } ?? ""
                    items.append(
                        QuickActionItem(
                            id: "remote.upgrade_host:\(host.name)",
                            title: "Update aimd on \(host.name)",
                            subtitle: "\(fromVer)v\(target) · \(host.sshTarget)",
                            category: .windows,
                            symbol: "arrow.down.circle",
                            badge: "Update",
                            keywords: "update upgrade aimd \(baseKeywords)"
                        )
                    )
                }
                items.append(
                    QuickActionItem(
                        id: "remote.disconnect_host:\(host.name)",
                        title: "Disconnect \(host.name)",
                        subtitle: host.sshTarget,
                        category: .windows,
                        symbol: "wifi.slash",
                        keywords: "disconnect offline \(baseKeywords)"
                    )
                )
            } else {
                let tagSuffix = host.tags.isEmpty
                    ? ""
                    : " · " + host.tags.map { "#\($0)" }.joined(separator: " ")
                items.append(
                    QuickActionItem(
                        id: "remote.connect_host:\(host.name)",
                        title: "Connect to \(host.name)",
                        subtitle: "\(host.sshTarget)\(tagSuffix)",
                        category: .windows,
                        symbol: host.hostSymbolName,
                        badge: host.state == .authFailed ? "Retry" : "Connect",
                        keywords: "connect open \(baseKeywords)"
                    )
                )
            }
        }
        return items
    }

    private func probeRemoteHost(_ hostName: String) {
        showToast(symbol: "arrow.triangle.2.circlepath", message: "Probing \(hostName)…")
        backend.probeRemoteHost(hostName) { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(info):
                let rtt = info.rttMs.map { " · \($0)ms" } ?? ""
                self.showToast(
                    symbol: info.transportSymbolName,
                    message: "\(info.name): \(info.transportDisplayName)\(rtt)"
                )
            case let .failure(error):
                self.showToast(
                    symbol: "exclamationmark.triangle",
                    message: "Probe \(hostName) failed: \(error.localizedDescription)"
                )
            }
        }
    }

    private func upgradeRemoteHost(_ hostName: String) {
        showToast(symbol: "arrow.down.circle", message: "Updating aimd on \(hostName)…")
        backend.upgradeRemoteHost(hostName, version: nil) { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(upgrade):
                let tail = upgrade.reconnected ? " (reconnected)" : ""
                self.showToast(
                    symbol: "checkmark.circle",
                    message: "Updated \(upgrade.host) to aimd v\(upgrade.installedVersion)\(tail)"
                )
            case let .failure(error):
                self.showToast(
                    symbol: "exclamationmark.triangle",
                    message: "Update \(hostName) failed: \(error.localizedDescription)"
                )
            }
        }
    }

    private func probeAllRemoteHosts() {
        let connected = backend.remoteHosts.filter { $0.state != .disconnected }
        guard !connected.isEmpty else {
            showToast(symbol: "network", message: "No connected remote hosts")
            return
        }
        showToast(symbol: "arrow.triangle.2.circlepath", message: "Probing \(connected.count) remote host(s)…")
        for host in connected {
            backend.probeRemoteHost(host.name, completion: nil)
        }
    }

    private func removeRemoteHost(_ hostName: String) {
        let wasAdHoc = backend.remoteHosts.first(where: { $0.name == hostName })?.adHoc ?? false
        backend.removeRemoteHost(hostName)
        showToast(
            symbol: wasAdHoc ? "eye.slash" : "trash",
            message: wasAdHoc ? "Hidden host \(hostName)" : "Removed host \(hostName)"
        )
    }

    private func newSessionOnHost(_ hostName: String) {
        let label = Self.nextSessionLabel(in: backend.sessions, host: hostName)
        pendingPaneTransition = .newSession
        let sessionID = backend.createSession(
            onHost: hostName,
            label: label,
            workingDirectory: "",
            launch: PaneLaunchSpec(program: .shell)
        )
        if let firstWindow = backend.sessions.first(where: { $0.id == sessionID })?.windows.first {
            show(firstWindow.id)
        }
    }

    private func presentConnectRemoteHostSheet() {
        backend.refreshRemoteHosts()
        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 360),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        sheetWindow.title = "Connect Remote Host"
        let appearanceName: NSAppearance.Name = settings.theme.isDark ? .darkAqua : .aqua
        sheetWindow.appearance = NSAppearance(named: appearanceName)
        var pendingEditHost: RemoteHostInfo?
        let backendRef = backend
        let controller = NSHostingController(
            rootView: ConnectRemoteHostSheet(
                hostsProvider: { backendRef.remoteHosts },
                theme: settings.theme,
                onConnectExisting: { [weak self, weak sheetWindow] hostName in
                    if let sheetWindow {
                        self?.host.endSheet(sheetWindow)
                    }
                    self?.connectRemoteHost(hostName)
                },
                onEditExisting: { [weak self, weak sheetWindow] hostInfo in
                    pendingEditHost = hostInfo
                    if let sheetWindow {
                        self?.host.endSheet(sheetWindow)
                    }
                },
                onSubmitCustom: { [weak self, weak sheetWindow] input, connectAfterSave, finish in
                    guard let self else {
                        finish("Window unavailable")
                        return
                    }
                    self.settings.setHostFolded(input.name, folded: false)
                    self.backend.addRemoteHost(
                        name: input.name,
                        sshTarget: input.sshTarget,
                        autoconnect: input.autoconnect,
                        quicHost: input.quicHost,
                        quicPort: input.quicPort,
                        tags: input.tags
                    ) { [weak self, weak sheetWindow] result in
                        guard let self else {
                            finish("Window unavailable")
                            return
                        }
                        switch result {
                        case .success:
                            finish(nil)
                            if let sheetWindow {
                                self.host.endSheet(sheetWindow)
                            }
                            if connectAfterSave {
                                self.connectRemoteHost(input.name)
                            } else {
                                self.showToast(symbol: "network", message: "Saved host \(input.name)")
                            }
                        case let .failure(error):
                            finish(error.localizedDescription)
                        }
                    }
                },
                onCancel: { [weak self, weak sheetWindow] in
                    if let sheetWindow {
                        self?.host.endSheet(sheetWindow)
                    }
                }
            )
        )
        sheetWindow.contentViewController = controller
        host.beginSheet(sheetWindow) { [weak self] _ in
            guard let self, let editHost = pendingEditHost else { return }
            pendingEditHost = nil
            self.presentEditRemoteHostSheet(for: editHost)
        }
    }

    private func presentEditRemoteHostSheet(for hostInfo: RemoteHostInfo) {
        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        sheetWindow.title = "Edit Remote Host"
        let appearanceName: NSAppearance.Name = settings.theme.isDark ? .darkAqua : .aqua
        sheetWindow.appearance = NSAppearance(named: appearanceName)
        let existingHostNames = Set(backend.remoteHosts.map(\.name))
        let controller = NSHostingController(
            rootView: EditRemoteHostSheet(
                host: hostInfo,
                existingHostNames: existingHostNames,
                theme: settings.theme,
                onSave: { [weak self, weak sheetWindow] input, postSaveAction, finish in
                    guard let self else {
                        finish("Window unavailable")
                        return
                    }
                    self.settings.setHostFolded(input.name, folded: false)
                    self.backend.updateRemoteHost(
                        originalName: hostInfo.name,
                        name: input.name,
                        sshTarget: input.sshTarget,
                        autoconnect: input.autoconnect,
                        quicHost: input.quicHost,
                        quicPort: input.quicPort,
                        tags: input.tags
                    ) { [weak self, weak sheetWindow] result in
                        guard let self else {
                            finish("Window unavailable")
                            return
                        }
                        switch result {
                        case .success:
                            finish(nil)
                            if let sheetWindow {
                                self.host.endSheet(sheetWindow)
                            }
                            switch postSaveAction {
                            case .connect:
                                self.connectRemoteHost(input.name)
                            case .reconnect:
                                self.reconnectRemoteHost(input.name)
                            case .none:
                                self.showToast(symbol: "network", message: "Updated host \(input.name)")
                            }
                        case let .failure(error):
                            finish(error.localizedDescription)
                        }
                    }
                },
                onRemove: { [weak self, weak sheetWindow] in
                    if let sheetWindow {
                        self?.host.endSheet(sheetWindow)
                    }
                    self?.removeRemoteHost(hostInfo.name)
                },
                onCancel: { [weak self, weak sheetWindow] in
                    if let sheetWindow {
                        self?.host.endSheet(sheetWindow)
                    }
                }
            )
        )
        sheetWindow.contentViewController = controller
        host.beginSheet(sheetWindow)
    }
}

/// Returns all windows across local and remote sessions in their exact sidebar
/// display order (`This Mac` first, followed by remote host groups matching
/// `SidebarView`'s ordering).
public func sidebarOrderedWindows(
    sessions: [Session],
    remoteHosts: [RemoteHostInfo]
) -> [Nd7CoreModel.Window] {
    var ordered: [Nd7CoreModel.Window] = []
    for session in sessions where !session.isRemote {
        ordered.append(contentsOf: session.windows)
    }
    let remoteByHost = Dictionary(grouping: sessions.filter(\.isRemote)) { $0.host ?? "" }
    var seenHosts = Set<String>()
    for host in remoteHosts {
        guard !seenHosts.contains(host.name),
              let hostSessions = remoteByHost[host.name],
              !hostSessions.isEmpty
        else { continue }
        seenHosts.insert(host.name)
        for session in hostSessions {
            ordered.append(contentsOf: session.windows)
        }
    }
    for hostName in remoteByHost.keys.sorted() where !hostName.isEmpty && !seenHosts.contains(hostName) {
        for session in remoteByHost[hostName] ?? [] {
            ordered.append(contentsOf: session.windows)
        }
    }
    return ordered
}

/// Resolves which window should be displayed after a layout change or close.
///
/// - If `shownID` still exists in `currentWindows`, keeps it.
/// - Otherwise walks **backward** from `shownID`'s previous sidebar position to
///   pick the previous surviving window in sidebar order.
/// - If `shownID` was the first row (no surviving window above it), walks
///   forward to the next surviving window, falling back to `currentWindows.first`.
public func fallbackWindowAfterClose(
    shownID: WindowID,
    previousOrder: [WindowID],
    currentWindows: [Nd7CoreModel.Window]
) -> Nd7CoreModel.Window? {
    if let existing = currentWindows.first(where: { $0.id == shownID }) {
        return existing
    }
    guard !currentWindows.isEmpty else { return nil }
    let byID = Dictionary(currentWindows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    if let oldIndex = previousOrder.firstIndex(of: shownID) {
        if oldIndex > 0 {
            for idx in stride(from: oldIndex - 1, through: 0, by: -1) {
                if let candidate = byID[previousOrder[idx]] {
                    return candidate
                }
            }
        }
        if oldIndex + 1 < previousOrder.count {
            for idx in (oldIndex + 1)..<previousOrder.count {
                if let candidate = byID[previousOrder[idx]] {
                    return candidate
                }
            }
        }
    }
    return currentWindows.first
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

/// Compact floating macOS 26 Liquid Glass banner shown when the bundled `aimd`
/// binary is newer than the currently running daemon, offering one-click restart & restore.
@MainActor
private final class DaemonUpdateBannerView: NSView {
    var onRestart: (() -> Void)?
    var onDismiss: (() -> Void)?

    private let glass = NSGlassEffectView()
    private let iconView = NSImageView()
    private let messageLabel = NSTextField(labelWithString: "")
    private let restartButton = NSButton(title: "Restart & Restore", target: nil, action: nil)
    private let dismissButton = NSButton(title: "", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        iconView.image = NSImage(
            systemSymbolName: "arrow.triangle.2.circlepath.circle.fill",
            accessibilityDescription: "Update available"
        )
        iconView.contentTintColor = .systemBlue
        iconView.translatesAutoresizingMaskIntoConstraints = false

        messageLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        messageLabel.lineBreakMode = .byTruncatingMiddle
        messageLabel.translatesAutoresizingMaskIntoConstraints = false

        restartButton.bezelStyle = .rounded
        restartButton.controlSize = .small
        restartButton.target = self
        restartButton.action = #selector(handleRestart)
        restartButton.translatesAutoresizingMaskIntoConstraints = false

        dismissButton.image = NSImage(
            systemSymbolName: "xmark",
            accessibilityDescription: "Dismiss"
        )
        dismissButton.isBordered = false
        dismissButton.target = self
        dismissButton.action = #selector(handleDismiss)
        dismissButton.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [iconView, messageLabel, restartButton, dismissButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 11, bottom: 6, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        glass.style = .regular
        glass.tintColor = nil
        glass.cornerRadius = 8
        glass.contentView = container
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)

        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),
            dismissButton.widthAnchor.constraint(equalToConstant: 18),
            dismissButton.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("DaemonUpdateBannerView is created in code")
    }

    func configure(runningVersion: String, bundledVersion: String) {
        messageLabel.stringValue = "aimd update available (v\(runningVersion) → v\(bundledVersion))"
    }

    func setBusy(_ busy: Bool) {
        restartButton.isEnabled = !busy
        restartButton.title = busy ? "Restarting…" : "Restart & Restore"
    }

    func applyTheme(_ theme: AppTheme) {
        glass.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        glass.tintColor = nil
        messageLabel.textColor = theme.foregroundNSColor.withAlphaComponent(0.90)
        dismissButton.contentTintColor = theme.foregroundNSColor.withAlphaComponent(0.55)
    }

    @objc private func handleRestart() {
        onRestart?()
    }

    @objc private func handleDismiss() {
        onDismiss?()
    }
}

/// Floating Liquid Glass banner shown when Sparkle discovers a newer Aim
/// release in the background, offering one-click install without stealing focus.
@MainActor
private final class AppUpdateBannerView: NSView {
    var onInstall: (() -> Void)?
    var onDismiss: (() -> Void)?

    private let glass = NSGlassEffectView()
    private let iconView = NSImageView()
    private let messageLabel = NSTextField(labelWithString: "")
    private let installButton = NSButton(title: "Install Update", target: nil, action: nil)
    private let dismissButton = NSButton(title: "", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        iconView.image = NSImage(
            systemSymbolName: "arrow.down.circle.fill",
            accessibilityDescription: "Release update available"
        )
        iconView.contentTintColor = .systemGreen
        iconView.translatesAutoresizingMaskIntoConstraints = false

        messageLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        messageLabel.lineBreakMode = .byTruncatingMiddle
        messageLabel.translatesAutoresizingMaskIntoConstraints = false

        installButton.bezelStyle = .rounded
        installButton.controlSize = .small
        installButton.target = self
        installButton.action = #selector(handleInstall)
        installButton.translatesAutoresizingMaskIntoConstraints = false

        dismissButton.image = NSImage(
            systemSymbolName: "xmark",
            accessibilityDescription: "Dismiss"
        )
        dismissButton.isBordered = false
        dismissButton.target = self
        dismissButton.action = #selector(handleDismiss)
        dismissButton.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [iconView, messageLabel, installButton, dismissButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 11, bottom: 6, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        glass.style = .regular
        glass.tintColor = nil
        glass.cornerRadius = 8
        glass.contentView = container
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)

        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),
            dismissButton.widthAnchor.constraint(equalToConstant: 18),
            dismissButton.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("AppUpdateBannerView is created in code")
    }

    func configure(newVersion: String) {
        messageLabel.stringValue = "\(AimBrand.productName) v\(newVersion) is available"
    }

    func applyTheme(_ theme: AppTheme) {
        glass.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        glass.tintColor = nil
        messageLabel.textColor = theme.foregroundNSColor.withAlphaComponent(0.90)
        dismissButton.contentTintColor = theme.foregroundNSColor.withAlphaComponent(0.55)
    }

    @objc private func handleInstall() {
        onInstall?()
    }

    @objc private func handleDismiss() {
        onDismiss?()
    }
}

/// Compact floating Liquid Glass warning banner shown when `Aim` could not
/// connect to `aimd` at launch and had to fall back to `LocalNd7Backend`
/// (where live agent detection, session persistence, and sandboxing are disabled).
@MainActor
private final class LocalFallbackBannerView: NSView {
    var onReconnect: (() -> Void)?
    var onDismiss: (() -> Void)?

    private let glass = NSGlassEffectView()
    private let iconView = NSImageView()
    private let messageLabel = NSTextField(labelWithString: "")
    private let reconnectButton = NSButton(title: "Reconnect to aimd", target: nil, action: nil)
    private let dismissButton = NSButton(title: "", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        iconView.image = NSImage(
            systemSymbolName: "exclamationmark.triangle.fill",
            accessibilityDescription: "aimd unavailable"
        )
        iconView.contentTintColor = .systemOrange
        iconView.translatesAutoresizingMaskIntoConstraints = false

        messageLabel.font = .systemFont(ofSize: 12, weight: .medium)
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.translatesAutoresizingMaskIntoConstraints = false

        reconnectButton.bezelStyle = .rounded
        reconnectButton.controlSize = .small
        reconnectButton.target = self
        reconnectButton.action = #selector(handleReconnect)
        reconnectButton.translatesAutoresizingMaskIntoConstraints = false

        dismissButton.image = NSImage(
            systemSymbolName: "xmark",
            accessibilityDescription: "Dismiss"
        )
        dismissButton.isBordered = false
        dismissButton.target = self
        dismissButton.action = #selector(handleDismiss)
        dismissButton.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [iconView, messageLabel, reconnectButton, dismissButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 11, bottom: 6, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        glass.style = .regular
        glass.tintColor = nil
        glass.cornerRadius = 8
        glass.contentView = container
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)

        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),
            dismissButton.widthAnchor.constraint(equalToConstant: 18),
            dismissButton.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("LocalFallbackBannerView is created in code")
    }

    private var idleButtonTitle = "Reconnect to aimd"

    func configure(reason: String, canReconnect: Bool) {
        idleButtonTitle = "Reconnect to aimd"
        messageLabel.stringValue = "aimd unavailable — local fallback mode (no sandbox or agent detection)"
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        toolTip = trimmed.isEmpty ? nil : "aimd startup error: \(trimmed)"
        reconnectButton.title = idleButtonTitle
        reconnectButton.isHidden = !canReconnect
    }

    func configureLiveDisconnect(reason: String?) {
        idleButtonTitle = "Restart aimd"
        messageLabel.stringValue = "aimd connection lost — panes are offline"
        let trimmed = (reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        toolTip = trimmed.isEmpty ? nil : "aimd disconnect error: \(trimmed)"
        reconnectButton.title = idleButtonTitle
        reconnectButton.isHidden = false
    }

    func setBusy(_ busy: Bool) {
        reconnectButton.isEnabled = !busy
        reconnectButton.title = busy ? "Connecting…" : idleButtonTitle
    }

    func applyTheme(_ theme: AppTheme) {
        glass.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        glass.tintColor = nil
        messageLabel.textColor = theme.foregroundNSColor.withAlphaComponent(0.92)
        dismissButton.contentTintColor = theme.foregroundNSColor.withAlphaComponent(0.55)
    }

    @objc private func handleReconnect() {
        onReconnect?()
    }

    @objc private func handleDismiss() {
        onDismiss?()
    }
}
