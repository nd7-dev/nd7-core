import AppKit
import Testing

import Nd7CoreModel
@testable import Nd7Shell
import Nd7TerminalSurface

struct PaneHeaderTests {
    private let home = "/Users/ahmed"

    @Test func turnsTheHomeDirectoryIntoATilde() {
        #expect(abbreviateHomePath("/Users/ahmed", home: home) == "~")
        #expect(abbreviateHomePath("/Users/ahmed/code/nd7", home: home) == "~/code/nd7")
        #expect(abbreviateHomePath("/Users/ahmed/code", home: "/Users/ahmed/") == "~/code")
    }

    @Test func leavesPathsOutsideHomeAlone() {
        #expect(abbreviateHomePath("/Users/ahmed2/code", home: home) == "/Users/ahmed2/code")
        #expect(abbreviateHomePath("/tmp/work", home: home) == "/tmp/work")
        #expect(abbreviateHomePath("", home: home) == "")
    }

    @Test func describesBothSandboxStates() {
        let sandboxed = sandboxBadge(sandboxed: true)
        #expect(sandboxed.title == "sandboxed")
        #expect(!sandboxed.isWarning)

        let unsandboxed = sandboxBadge(sandboxed: false)
        #expect(unsandboxed.title == "unsandboxed")
        #expect(!unsandboxed.isWarning)
    }

    @Test func describesLiveProcessAndBadgeModes() {
        let paneSandboxed = SandboxState(sandboxed: true, projectRoot: "/tmp", processSandboxed: false)
        let procSandboxed = SandboxState(sandboxed: false, projectRoot: "/tmp", processSandboxed: true)
        let unconfined = SandboxState(sandboxed: false, projectRoot: "/tmp", processSandboxed: false)

        #expect(sandboxBadge(sandbox: paneSandboxed, badgeMode: .sandboxedOnly)?.title == "sandboxed")
        #expect(sandboxBadge(sandbox: procSandboxed, badgeMode: .sandboxedOnly)?.title == "sandboxed (process)")
        #expect(sandboxBadge(sandbox: unconfined, badgeMode: .sandboxedOnly) == nil)
        #expect(sandboxBadge(sandbox: unconfined, badgeMode: .always)?.title == "unsandboxed")
        #expect(sandboxBadge(sandbox: paneSandboxed, badgeMode: .never) == nil)
        #expect(sandboxBadge(sandbox: procSandboxed, badgeMode: .never) == nil)
    }

    @Test func formatsExitedStatusOnlyWhenExited() {
        #expect(exitedBadgeTitle(for: .idle) == nil)
        #expect(exitedBadgeTitle(for: .busy) == nil)
        #expect(exitedBadgeTitle(for: .exited(code: 7)) == "exited (7)")
    }

    @MainActor
    @Test func hidesZoomButtonOnSinglePaneWindows() {
        let header = PaneHeaderView()
        let block = Block(id: BlockID(), label: "zsh", workingDirectory: "/tmp", program: .shell)

        header.configure(block: block, isSandboxed: false, isZoomed: false, canZoom: false)
        #expect(!header.isZoomButtonVisible)

        header.configure(block: block, isSandboxed: false, isZoomed: false, canZoom: true)
        #expect(header.isZoomButtonVisible)

        // If somehow zoomed, keep the unzoom button visible so the user can always unzoom.
        header.configure(block: block, isSandboxed: false, isZoomed: true, canZoom: false)
        #expect(header.isZoomButtonVisible)
    }

    @MainActor
    @Test func cancelsActiveDragOnDetachAndEscapeWithBalancedCursor() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let header = PaneHeaderView(frame: NSRect(x: 0, y: 0, width: 420, height: PaneHeaderView.height))
        header.isDraggable = true
        window.contentView?.addSubview(header)
        header.layoutSubtreeIfNeeded()

        var cancelCount = 0
        header.onDragCancel = { cancelCount += 1 }

        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 40, y: 16),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let drag = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 60, y: 16),
            modifierFlags: [],
            timestamp: 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))

        header.mouseDown(with: down)
        header.mouseDragged(with: drag)
        #expect(header.isDraggingActive)

        // Detaching mid-drag cancels cleanly and invokes onDragCancel once.
        header.removeFromSuperview()
        #expect(!header.isDraggingActive)
        #expect(cancelCount == 1)

        // Repeated cancel calls remain idempotent.
        header.cancelActiveDragIfNeeded()
        #expect(cancelCount == 1)

        // Re-attach and test Escape cancellation.
        window.contentView?.addSubview(header)
        header.mouseDown(with: down)
        header.mouseDragged(with: drag)
        #expect(header.isDraggingActive)

        header.cancelOperation(nil)
        #expect(!header.isDraggingActive)
        #expect(cancelCount == 2)
    }

    @MainActor
    @Test func ignoresMouseDownInsideRemoteAndSandboxChips() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let header = PaneHeaderView(frame: NSRect(x: 0, y: 0, width: 480, height: PaneHeaderView.height))
        header.isDraggable = true
        let block = Block(id: BlockID(), label: "zsh", workingDirectory: "/tmp", program: .shell)
        let host = RemoteHostInfo(
            name: "gpu-1",
            sshTarget: "user@gpu-1",
            state: .connected,
            transport: .quic,
            rttMs: 24
        )
        header.configure(
            block: block,
            isSandboxed: true,
            isZoomed: false,
            canZoom: true,
            badgeMode: .sandboxedOnly,
            remoteHost: host
        )
        window.contentView?.addSubview(header)
        header.layoutSubtreeIfNeeded()

        var clickCount = 0
        var dragStarted = false
        header.onClick = { clickCount += 1 }
        header.onDragBegin = { dragStarted = true }

        // Locate the visible NSGlassEffectView (sandbox badge) inside the header.
        let allViews = sequence(first: [header as NSView], next: { layer in
            let next = layer.flatMap(\.subviews)
            return next.isEmpty ? nil : next
        }).flatMap { $0 }
        let badgeGlass = try #require(allViews.first { $0 is NSGlassEffectView })
        let badgeCenterInWindow = badgeGlass.convert(
            NSPoint(x: badgeGlass.bounds.midX, y: badgeGlass.bounds.midY),
            to: nil
        )

        let chipDown = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: badgeCenterInWindow,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 2,
            pressure: 1
        ))
        let chipDrag = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: badgeCenterInWindow.x + 25, y: badgeCenterInWindow.y),
            modifierFlags: [],
            timestamp: 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))

        header.mouseDown(with: chipDown)
        header.mouseDragged(with: chipDrag)
        #expect(clickCount == 0)
        #expect(!dragStarted)
        #expect(!header.isDraggingActive)
    }

    @MainActor
    @Test func applyThemeUpdatesSandboxBadgeTextColorAcrossDarkAndLightThemes() throws {
        let darkTheme = try #require(ThemeCatalog.all.first { $0.isDark })
        let lightTheme = try #require(ThemeCatalog.all.first { !$0.isDark })

        let header = PaneHeaderView()
        let block = Block(id: BlockID(), label: "zsh", workingDirectory: "/tmp", program: .shell)
        header.applyTheme(darkTheme)
        header.configure(block: block, isSandboxed: true, isZoomed: false, badgeMode: .sandboxedOnly)

        let darkColor = try #require(header.sandboxBadgeTextColor?.usingColorSpace(.sRGB))

        header.applyTheme(lightTheme)
        let lightColor = try #require(header.sandboxBadgeTextColor?.usingColorSpace(.sRGB))

        // Switching from dark to light theme must update the sandbox badge text color
        // to stay legible on the light header.
        let expectedLight = try #require(lightTheme.foregroundNSColor.withAlphaComponent(0.78).usingColorSpace(.sRGB))
        #expect(abs(lightColor.redComponent - expectedLight.redComponent) < 0.01)
        #expect(abs(lightColor.greenComponent - expectedLight.greenComponent) < 0.01)
        #expect(abs(lightColor.blueComponent - expectedLight.blueComponent) < 0.01)
        #expect(abs(darkColor.redComponent - lightColor.redComponent) > 0.2)
    }

    @Test func offersConnectActionForDisconnectedAuthFailedUnknownAndOfflineLinkStatus() {
        let disconnected = RemoteHostInfo(name: "h1", sshTarget: "u@h1", state: .disconnected)
        let authFailed = RemoteHostInfo(name: "h2", sshTarget: "u@h2", state: .authFailed)
        let unknown = RemoteHostInfo(name: "h3", sshTarget: "u@h3", state: .unknown)
        let connected = RemoteHostInfo(name: "h4", sshTarget: "u@h4", state: .connected)
        let reconnecting = RemoteHostInfo(name: "h5", sshTarget: "u@h5", state: .reconnecting)

        #expect(remoteHostNeedsConnectAction(host: disconnected))
        #expect(remoteHostNeedsConnectAction(host: authFailed))
        #expect(remoteHostNeedsConnectAction(host: unknown))
        #expect(!remoteHostNeedsConnectAction(host: connected))
        #expect(!remoteHostNeedsConnectAction(host: reconnecting))

        // Even when host.state is .connected, an offline/disconnected linkStatus must offer Connect.
        let offlineLink = RemoteHostLinkStatus(state: "offline", transport: nil, rttMs: nil)
        let disconnectedLink = RemoteHostLinkStatus(state: "disconnected", transport: nil, rttMs: nil)
        let authFailedLink = RemoteHostLinkStatus(state: "auth_failed", transport: nil, rttMs: nil)
        let connectedLink = RemoteHostLinkStatus(state: "connected", transport: "quic", rttMs: 12)

        #expect(remoteHostNeedsConnectAction(host: connected, linkStatus: offlineLink))
        #expect(remoteHostNeedsConnectAction(host: connected, linkStatus: disconnectedLink))
        #expect(remoteHostNeedsConnectAction(host: connected, linkStatus: authFailedLink))
        #expect(!remoteHostNeedsConnectAction(host: disconnected, linkStatus: connectedLink))
    }
    @Test @MainActor func paneCardApprovalBannerNeverOverflowsHeader() {
        let card = PaneCardView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        let unconfined = SandboxState(sandboxed: false, projectRoot: "/tmp/proj", processSandboxed: false)
        let agentBlock = Block(
            id: BlockID(),
            label: "Claude",
            workingDirectory: "/tmp/proj",
            program: .claude,
            activity: .busy,
            foregroundName: "claude",
            isAtShellPrompt: false,
            sandbox: unconfined
        )
        card.header.configure(
            block: agentBlock,
            isSandboxed: false,
            isZoomed: false,
            canZoom: false,
            badgeMode: .sandboxedOnly
        )

        let req = PermissionRequest(
            id: RequestID(),
            blockID: agentBlock.id,
            sessionID: SessionID(),
            kind: .writeAccess(path: "/etc/hosts"),
            canonicalTarget: "/etc/hosts",
            requestedScope: .once,
            reason: "Add dev host entry",
            createdAt: Date()
        )
        card.setPendingPermissions([req])
        #expect(!card.approvalBanner.isHidden)
        #expect(card.approvalBanner.frame.height >= PaneApprovalBannerDescriptor.minimumBannerHeight)
        #expect(card.approvalBanner.frame.maxY <= card.header.frame.minY)
        #expect(card.approvalBanner.subviews.first?.frame == card.approvalBanner.bounds)

        // Repeated layout pass at the same size must keep approval hosting view pinned to bounds.
        card.setFrameSize(NSSize(width: 640, height: 400))
        #expect(card.approvalBanner.frame.maxY <= card.header.frame.minY)
        #expect(card.approvalBanner.subviews.first?.frame == card.approvalBanner.bounds)

        // Shrinking below minimum height hides the banner, and growing restores it cleanly.
        card.setFrameSize(NSSize(width: 640, height: 120))
        #expect(card.approvalBanner.isHidden)
        card.setFrameSize(NSSize(width: 640, height: 400))
        #expect(!card.approvalBanner.isHidden)
        #expect(card.approvalBanner.frame.maxY <= card.header.frame.minY)
        #expect(card.approvalBanner.subviews.first?.frame == card.approvalBanner.bounds)
    }

    @Test func sandboxBannerDescriptorTargetsUnsandboxedAgentsOnSandboxCapableHosts() {
        let unconfined = SandboxState(sandboxed: false, projectRoot: "/tmp/proj", processSandboxed: false)
        let confined = SandboxState(sandboxed: true, projectRoot: "/tmp/proj", processSandboxed: true)

        let liveAgent = Block(
            id: BlockID(),
            label: "Antigravity",
            workingDirectory: "/tmp/proj",
            program: .antigravity,
            activity: .busy,
            foregroundName: "agy",
            isAtShellPrompt: false,
            sandbox: unconfined
        )

        #expect(PaneSandboxBannerDescriptor.unsandboxedAgent(block: liveAgent) != nil)
        #expect(
            sandboxBadge(
                sandbox: unconfined,
                badgeMode: .sandboxedOnly,
                isActiveUnsandboxedAgent: liveAgent.isActiveUnsandboxedAgent
            )?.title == "unsandboxed"
        )

        let remoteMac = RemoteHostInfo(name: "jupiter", sshTarget: "jupiter", os: "macos", sandboxBackend: "seatbelt")
        #expect(PaneSandboxBannerDescriptor.unsandboxedAgent(block: liveAgent, remoteHost: remoteMac) != nil)

        let remoteLinux = RemoteHostInfo(name: "box", sshTarget: "box", os: "linux", sandboxBackend: "none")
        #expect(PaneSandboxBannerDescriptor.unsandboxedAgent(block: liveAgent, remoteHost: remoteLinux) == nil)

        var sandboxed = liveAgent
        sandboxed.sandbox = confined
        #expect(PaneSandboxBannerDescriptor.unsandboxedAgent(block: sandboxed) == nil)

        var exited = liveAgent
        exited.activity = .exited(code: 0)
        #expect(PaneSandboxBannerDescriptor.unsandboxedAgent(block: exited) == nil)
    }

    @Test @MainActor func paneCardHostsSandboxAndClosePreviousBannersBelowHeaderWithoutOverflow() {
        let card = PaneCardView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        let unconfined = SandboxState(sandboxed: false, projectRoot: "/tmp/proj", processSandboxed: false)
        let agentBlock = Block(
            id: BlockID(),
            label: "Claude",
            workingDirectory: "/tmp/proj",
            program: .claude,
            activity: .busy,
            foregroundName: "claude",
            isAtShellPrompt: false,
            sandbox: unconfined
        )
        card.header.configure(
            block: agentBlock,
            isSandboxed: false,
            isZoomed: false,
            canZoom: false,
            badgeMode: .sandboxedOnly
        )

        let prompt = PaneSandboxBannerDescriptor.unsandboxedAgent(block: agentBlock)!
        card.setSandboxBanner(prompt)
        #expect(!card.sandboxPromptBanner.isHidden)
        #expect(card.sandboxPromptBanner.frame.maxY <= card.header.frame.minY)
        #expect(card.sandboxPromptBanner.subviews.first?.frame == card.sandboxPromptBanner.bounds)

        // Switching to the post-launch close-previous banner (single-pane and split-pane) stays flush below header.
        card.setSandboxBanner(
            .closePreviousUnsandboxed(
                previousBlockID: agentBlock.id,
                previousWindowID: WindowID(),
                sessionID: SessionID(),
                previousLabel: "Claude Code",
                isSplitPane: false
            )
        )
        #expect(!card.sandboxPromptBanner.isHidden)
        #expect(card.sandboxPromptBanner.frame.maxY <= card.header.frame.minY)
        #expect(card.sandboxPromptBanner.subviews.first?.frame == card.sandboxPromptBanner.bounds)

        card.setSandboxBanner(
            .closePreviousUnsandboxed(
                previousBlockID: agentBlock.id,
                previousWindowID: WindowID(),
                sessionID: SessionID(),
                previousLabel: "Claude Code",
                isSplitPane: true
            )
        )
        #expect(!card.sandboxPromptBanner.isHidden)
        #expect(card.sandboxPromptBanner.frame.maxY <= card.header.frame.minY)
        #expect(card.sandboxPromptBanner.subviews.first?.frame == card.sandboxPromptBanner.bounds)

        // Permission approval banner always takes priority over sandbox banner.
        let req = PermissionRequest(
            id: RequestID(),
            blockID: agentBlock.id,
            sessionID: SessionID(),
            kind: .writeAccess(path: "/etc/hosts"),
            canonicalTarget: "/etc/hosts",
            requestedScope: .once,
            reason: "Add dev host entry",
            createdAt: Date()
        )
        card.setPendingPermissions([req])
        #expect(!card.approvalBanner.isHidden)
        #expect(card.sandboxPromptBanner.isHidden)

        // Clearing permissions restores the sandbox banner cleanly.
        card.setPendingPermissions([])
        #expect(card.approvalBanner.isHidden)
        #expect(!card.sandboxPromptBanner.isHidden)
        #expect(card.sandboxPromptBanner.frame.maxY <= card.header.frame.minY)
        #expect(card.sandboxPromptBanner.subviews.first?.frame == card.sandboxPromptBanner.bounds)
    }

    @Test @MainActor func keepUnsandboxedDismissalPersistsAcrossWindowSwitches() {
        @MainActor
        final class DummySurface: TerminalSurface {
            let view = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
            weak var delegate: (any TerminalSurfaceDelegate)?
            func feed(_ vtBytes: Data) {}
            func resize(pixelSize: CGSize, scale: CGFloat) {}
            func setFocus(_ focused: Bool) {}
            func applyAppearance(_ appearance: TerminalAppearance) {}
        }
        @MainActor
        final class DummyFactory: TerminalSurfaceFactory {
            func makeSurface(blockID: String, workingDirectory: String) -> any TerminalSurface {
                DummySurface()
            }
        }

        let backend = LocalNd7Backend()
        let factory = DummyFactory()
        let paneLayout = PaneLayoutView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        let unconfined = SandboxState(sandboxed: false, projectRoot: "/tmp/proj", processSandboxed: false)
        let blockA = Block(
            id: BlockID(),
            label: "Claude",
            workingDirectory: "/tmp/proj",
            program: .claude,
            activity: .busy,
            foregroundName: "claude",
            isAtShellPrompt: false,
            sandbox: unconfined
        )
        let blockB = Block(
            id: BlockID(),
            label: "zsh",
            workingDirectory: "/tmp/proj",
            program: .zsh,
            activity: .idle,
            isAtShellPrompt: true,
            sandbox: unconfined
        )
        let paneA = TerminalPaneController(backend: backend, block: blockA.id, factory: factory)
        let paneB = TerminalPaneController(backend: backend, block: blockB.id, factory: factory)

        paneLayout.show(layout: .leaf(blockA.id), blocks: [blockA.id: blockA], panes: [blockA.id: paneA], isSandboxed: false, zoomedBlock: nil)
        let cardA1 = paneLayout.subviews.compactMap { $0 as? PaneCardView }.first!
        #expect(!cardA1.sandboxPromptBanner.isHidden)

        cardA1.sandboxPromptBanner.onDismissForPane?(blockA.id)
        #expect(cardA1.sandboxPromptBanner.isHidden)

        paneLayout.show(layout: .leaf(blockB.id), blocks: [blockB.id: blockB], panes: [blockB.id: paneB], isSandboxed: false, zoomedBlock: nil)
        paneLayout.show(layout: .leaf(blockA.id), blocks: [blockA.id: blockA], panes: [blockA.id: paneA], isSandboxed: false, zoomedBlock: nil)
        let cardA2 = paneLayout.subviews.compactMap { $0 as? PaneCardView }.first!
        #expect(cardA2.sandboxPromptBanner.isHidden)
    }
}
