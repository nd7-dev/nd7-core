import AppKit
import Testing

import Nd7CoreModel
import Nd7Shell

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
}
