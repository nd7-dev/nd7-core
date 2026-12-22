import AppKit
import CoreGraphics
import Foundation

import Nd7CoreModel

/// Live snapshot of `nd7d` state rendered by the lightweight `LSUIElement`
/// Aim Menu Bar companion.
private struct MenuBarSnapshot: Equatable {
    struct SessionEntry: Equatable {
        let id: String
        let label: String
        let windowCount: Int
        let blockCount: Int
        let attention: AgentAttentionState
        let pendingPermissions: Int
    }

    var running: Bool = false
    var version: String?
    var pid: UInt32?
    var sessions: [SessionEntry] = []
    var totalPendingPermissions: Int = 0

    var totalPanes: Int {
        sessions.reduce(0) { $0 + $1.blockCount }
    }

    var attentionCount: Int {
        sessions.filter { $0.attention == .blocked || $0.pendingPermissions > 0 }.count
    }

    var overallBadge: BadgeState {
        if !running { return .none }
        if totalPendingPermissions > 0 || sessions.contains(where: { $0.attention == .blocked }) {
            return .attention
        }
        if sessions.contains(where: { $0.attention == .working }) {
            return .working
        }
        return .none
    }

    enum BadgeState: Equatable {
        case none
        case working
        case attention
    }
}

/// Renders Aim's 18×18 Recursive A-Chevron vector mark for `NSStatusBar` with
/// an optional live status indicator dot (amber for blocked/approvals, Aim green
/// while agents are actively working).
@MainActor
private enum StatusBarIconRenderer {
    static func icon(badge: MenuBarSnapshot.BadgeState, darkMenuBar: Bool) -> NSImage {
        let size: CGFloat = 18
        let scale: CGFloat = 3.0
        let px = Int((size * scale).rounded())

        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: px,
            pixelsHigh: px,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )

        let image = NSImage(size: NSSize(width: size, height: size))
        guard let rep, let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
            return image
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        let cg = nsCtx.cgContext
        cg.setAllowsAntialiasing(true)
        cg.setShouldAntialias(true)

        // Flip to top-down 512×512 SVG coordinate space matching AimBrand.
        let s = CGFloat(px) / 512.0
        cg.translateBy(x: 0, y: CGFloat(px))
        cg.scaleBy(x: s, y: -s)

        let glyphColor: NSColor = (badge == .none)
            ? .black
            : (darkMenuBar ? NSColor.white.withAlphaComponent(0.94) : NSColor.black.withAlphaComponent(0.88))

        drawAimChevron(in: cg, color: glyphColor.cgColor)

        if badge != .none {
            let dotColor: NSColor = switch badge {
            case .attention:
                NSColor(srgbRed: 0.96, green: 0.62, blue: 0.12, alpha: 1.0)
            case .working:
                NSColor(srgbRed: 0.14, green: 0.63, blue: 0.28, alpha: 1.0)
            case .none:
                .clear
            }
            let dotRect = CGRect(x: 356, y: 344, width: 132, height: 132)
            cg.setFillColor(dotColor.cgColor)
            cg.fillEllipse(in: dotRect)
        }

        NSGraphicsContext.restoreGraphicsState()
        rep.size = NSSize(width: size, height: size)
        image.addRepresentation(rep)
        // Use true macOS template rendering when no colored dot is drawn so
        // macOS automatically tints the chevron for light/dark menu bars.
        image.isTemplate = (badge == .none)
        return image
    }

    private static func drawAimChevron(in cg: CGContext, color: CGColor) {
        cg.setFillColor(color)

        let outer = CGMutablePath()
        outer.move(to: CGPoint(x: 65.32, y: 426.00))
        outer.addLine(to: CGPoint(x: 256.00, y: 82.00))
        outer.addLine(to: CGPoint(x: 446.68, y: 426.00))
        outer.addLine(to: CGPoint(x: 412.07, y: 426.00))
        outer.addLine(to: CGPoint(x: 256.00, y: 144.44))
        outer.addLine(to: CGPoint(x: 99.93, y: 426.00))
        outer.closeSubpath()
        cg.addPath(outer)
        cg.fillPath()

        let middle = CGMutablePath()
        middle.move(to: CGPoint(x: 128.25, y: 426.00))
        middle.addLine(to: CGPoint(x: 256.00, y: 195.53))
        middle.addLine(to: CGPoint(x: 383.75, y: 426.00))
        middle.addLine(to: CGPoint(x: 349.14, y: 426.00))
        middle.addLine(to: CGPoint(x: 256.00, y: 257.97))
        middle.addLine(to: CGPoint(x: 162.86, y: 426.00))
        middle.closeSubpath()
        cg.addPath(middle)
        cg.fillPath()

        let core = CGMutablePath()
        core.move(to: CGPoint(x: 191.18, y: 426.00))
        core.addLine(to: CGPoint(x: 256.00, y: 309.06))
        core.addLine(to: CGPoint(x: 320.82, y: 426.00))
        core.closeSubpath()
        cg.addPath(core)
        cg.fillPath()
    }
}

/// Lightweight `LSUIElement` macOS menu bar companion for Aim.
///
/// Links only `Nd7CoreModel` + AppKit (zero Metal/GPU surface overhead) and
/// connects to `nd7d` with automatic reconnection so live background sessions
/// and approval alerts remain visible even after `Aim.app` is quit.
@MainActor
final class AimMenuBarAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let runDir: URL
    private let socketPath: String
    private let bundledVersion: String?
    private let ioQueue = DispatchQueue(label: "dev.nd7.menubar.io", qos: .utility)

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var snapshot = MenuBarSnapshot()
    private var eventStream: Nd7dEventStream?
    private var eventStreamGeneration: UInt64 = 0
    private var isConnectingEventStream = false
    private var isDaemonOperationInFlight = false
    private var isRefreshingSnapshot = false
    private var needsAnotherSnapshotRefresh = false
    private var eventRefreshTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    private var pollTimer: Timer?
    private var appearanceObservation: NSKeyValueObservation?
    private var lastRenderedIconKey: (MenuBarSnapshot.BadgeState, Bool)?
    private var shuttingDown = false

    private static let backoffSeconds: [Double] = [0.5, 1.0, 2.0, 5.0]

    override init() {
        self.runDir = Nd7dLocator.resolveRunDir()
        self.socketPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path
        self.bundledVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        statusItem.menu = menu
        if let button = statusItem.button {
            appearanceObservation = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, !self.shuttingDown else { return }
                        self.updateStatusIcon()
                    }
                }
            }
        }
        updateStatusIcon()
        rebuildMenu()

        connectEventStreamAsync()
        refreshSnapshotAsync()

        // Gentle fallback poll (every 5s) only while disconnected from nd7d so
        // the icon updates quickly if a user starts nd7d from CLI without
        // hammering the daemon while the live event stream is connected.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.eventStream == nil else { return }
                if !self.isConnectingEventStream && !self.isDaemonOperationInFlight {
                    self.connectEventStreamAsync()
                }
                self.refreshSnapshotAsync()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        shuttingDown = true
        pollTimer?.invalidate()
        pollTimer = nil
        eventRefreshTask?.cancel()
        eventRefreshTask = nil
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        teardownEventStream()
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        refreshSnapshotAsync()
        rebuildMenu()
    }

    // MARK: - Live Daemon Sync

    private func teardownEventStream() {
        eventStreamGeneration &+= 1
        isConnectingEventStream = false
        eventRefreshTask?.cancel()
        eventRefreshTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        eventStream?.stop()
        eventStream = nil
    }

    private nonisolated static func shouldRefreshForEvent(_ eventName: String) -> Bool {
        // High-frequency foreground process/cwd ticks do not affect session
        // counts, pane counts, pending approvals, or attention badges.
        eventName != "block.process_changed"
    }

    private func scheduleEventRefresh() {
        guard !shuttingDown else { return }
        if eventRefreshTask != nil { return }
        eventRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, !self.shuttingDown else { return }
            self.eventRefreshTask = nil
            self.refreshSnapshotAsync()
        }
    }

    private func connectEventStreamAsync() {
        guard !shuttingDown,
              !isDaemonOperationInFlight,
              eventStream == nil,
              !isConnectingEventStream
        else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        isConnectingEventStream = true
        eventStreamGeneration &+= 1
        let generation = eventStreamGeneration
        let sock = socketPath
        ioQueue.async { [weak self] in
            do {
                let stream = try Nd7dEventStream(
                    socketPath: sock,
                    autoStart: false,
                    onEvent: { [weak self] event in
                        guard Self.shouldRefreshForEvent(event.event) else { return }
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                guard let self, self.eventStreamGeneration == generation else { return }
                                self.scheduleEventRefresh()
                            }
                        }
                    },
                    onDisconnect: { [weak self] in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                self?.handleEventStreamDisconnect(generation: generation)
                            }
                        }
                    }
                )
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self,
                              !self.shuttingDown,
                              self.eventStreamGeneration == generation,
                              !stream.hasEnded
                        else {
                            stream.stop()
                            return
                        }
                        self.isConnectingEventStream = false
                        self.eventStream = stream
                        self.reconnectAttempt = 0
                        stream.start()
                        self.refreshSnapshotAsync()
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.eventStreamGeneration == generation else { return }
                        self.isConnectingEventStream = false
                        self.scheduleReconnect()
                    }
                }
            }
        }
    }

    private func handleEventStreamDisconnect(generation: UInt64) {
        guard !shuttingDown, eventStreamGeneration == generation else { return }
        eventStreamGeneration &+= 1
        isConnectingEventStream = false
        eventStream?.stop()
        eventStream = nil
        refreshSnapshotAsync()
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard !shuttingDown,
              !isDaemonOperationInFlight,
              reconnectTask == nil,
              eventStream == nil,
              !isConnectingEventStream
        else { return }
        let delay = Self.backoffSeconds[min(reconnectAttempt, Self.backoffSeconds.count - 1)]
        reconnectAttempt += 1
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.shuttingDown else { return }
            self.reconnectTask = nil
            self.connectEventStreamAsync()
        }
    }

    private func refreshSnapshotAsync() {
        guard !shuttingDown else { return }
        if isRefreshingSnapshot {
            needsAnotherSnapshotRefresh = true
            return
        }
        isRefreshingSnapshot = true
        needsAnotherSnapshotRefresh = false
        let sock = socketPath
        ioQueue.async { [weak self] in
            let next = Self.fetchSnapshot(socketPath: sock)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isRefreshingSnapshot = false
                    guard !self.shuttingDown else { return }
                    if self.snapshot != next {
                        self.snapshot = next
                        self.updateStatusIcon()
                        self.rebuildMenu()
                    }
                    if self.needsAnotherSnapshotRefresh {
                        self.needsAnotherSnapshotRefresh = false
                        self.refreshSnapshotAsync()
                    }
                }
            }
        }
    }

    private nonisolated static func fetchSnapshot(socketPath: String) -> MenuBarSnapshot {
        guard let client = try? Nd7dControlClient(
            socketPath: socketPath,
            ioTimeoutSeconds: 2.0
        ) else {
            return MenuBarSnapshot(running: false)
        }
        defer { client.close() }

        guard let ver: Nd7dServerVersionResult = try? client.call(
            "server.version", params: Nd7dEmptyParams()
        ) else {
            return MenuBarSnapshot(running: false)
        }

        let listResult: Nd7dSessionListResult? = try? client.call(
            "session.list", params: Nd7dEmptyParams()
        )
        let summaries = listResult?.sessions ?? []

        struct PermParams: Encodable { let status_filter: String }
        let permResult: Nd7dPermissionListResult? = try? client.call(
            "permission.list", params: PermParams(status_filter: "pending")
        )
        let pendingRequests = (permResult?.requests ?? []).filter { $0.status == "pending" }
        var pendingBySession: [String: Int] = [:]
        for req in pendingRequests {
            pendingBySession[req.sessionId, default: 0] += 1
        }

        struct ViewParams: Encodable { let session: String }
        var entries: [MenuBarSnapshot.SessionEntry] = []
        for (idx, summary) in summaries.enumerated() {
            var attention: AgentAttentionState = .unknown
            if let view: Nd7dSessionView = try? client.call(
                "session.view", params: ViewParams(session: summary.id)
            ) {
                let mapped = view.toSession(fallbackIndex: idx + 1)
                attention = AgentAttentionState.rollup(
                    mapped.windows.flatMap { $0.blocks.values.map(\.attentionState) }
                )
            }
            let label = (summary.label?.isEmpty == false) ? summary.label! : "Session \(idx + 1)"
            entries.append(
                MenuBarSnapshot.SessionEntry(
                    id: summary.id,
                    label: label,
                    windowCount: summary.windowCount,
                    blockCount: summary.blockCount,
                    attention: attention,
                    pendingPermissions: pendingBySession[summary.id] ?? 0
                )
            )
        }

        return MenuBarSnapshot(
            running: true,
            version: ver.version,
            pid: ver.pid,
            sessions: entries,
            totalPendingPermissions: pendingRequests.count
        )
    }

    // MARK: - Status Icon & Menu Construction

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        let isDark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let badge = snapshot.overallBadge
        if lastRenderedIconKey?.0 != badge || lastRenderedIconKey?.1 != isDark {
            lastRenderedIconKey = (badge, isDark)
            button.image = StatusBarIconRenderer.icon(
                badge: badge,
                darkMenuBar: isDark
            )
            button.imagePosition = .imageOnly
        }
        if snapshot.running {
            let sCount = snapshot.sessions.count
            let pCount = snapshot.totalPanes
            button.toolTip = "Aim · \(sCount) \(sCount == 1 ? "session" : "sessions"), \(pCount) \(pCount == 1 ? "pane" : "panes")"
        } else {
            button.toolTip = "Aim Daemon · Stopped"
        }
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        // 1. Daemon status header
        let headerTitle: String
        if snapshot.running, let ver = snapshot.version, let pid = snapshot.pid {
            headerTitle = "Aim Daemon · v\(ver) (PID \(pid))"
        } else if snapshot.running {
            headerTitle = "Aim Daemon · Running"
        } else {
            headerTitle = "Aim Daemon · Stopped"
        }
        let headerItem = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        // 2. Live summary line
        if snapshot.running {
            let sCount = snapshot.sessions.count
            let pCount = snapshot.totalPanes
            var summary = "\(sCount) \(sCount == 1 ? "session" : "sessions") · \(pCount) \(pCount == 1 ? "pane" : "panes")"
            if snapshot.attentionCount > 0 {
                summary += " · \(snapshot.attentionCount) waiting"
            }
            let summaryItem = NSMenuItem(title: summary, action: nil, keyEquivalent: "")
            summaryItem.isEnabled = false
            menu.addItem(summaryItem)
        }

        // Optional upgrade banner when on-disk bundled Aim version is strictly newer than aimd.
        let currentBundled = Nd7dLocator.liveBundledDaemonVersion() ?? bundledVersion
        if snapshot.running,
           let runningVer = snapshot.version,
           let bundled = currentBundled,
           Nd7dLocator.isVersion(bundled, newerThan: runningVer)
        {
            let updateItem = NSMenuItem(
                title: "Update Available: Restart aimd to v\(bundled) (Restores Sessions)…",
                action: #selector(restartDaemonAction),
                keyEquivalent: ""
            )
            updateItem.target = self
            menu.addItem(updateItem)
        }

        menu.addItem(.separator())

        // 3. Per-session live list
        if snapshot.running && !snapshot.sessions.isEmpty {
            for entry in snapshot.sessions {
                let badge: String
                if entry.pendingPermissions > 0 || entry.attention == .blocked {
                    badge = "🟠 "
                } else if entry.attention == .working {
                    badge = "🟢 "
                } else if entry.attention == .done {
                    badge = "✓ "
                } else {
                    badge = "◦ "
                }
                let paneWord = entry.blockCount == 1 ? "pane" : "panes"
                let item = NSMenuItem(
                    title: "\(badge)\(entry.label)  (\(entry.blockCount) \(paneWord))",
                    action: #selector(openAimAction),
                    keyEquivalent: ""
                )
                item.target = self
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        // 4. Primary actions
        let openItem = NSMenuItem(
            title: "Open Aim",
            action: #selector(openAimAction),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        let restartItem = NSMenuItem(
            title: snapshot.running ? "Restart aimd (Preserve Sessions)…" : "Start aimd Daemon",
            action: #selector(restartDaemonAction),
            keyEquivalent: ""
        )
        restartItem.target = self
        menu.addItem(restartItem)

        if snapshot.running {
            let stopItem = NSMenuItem(
                title: "Stop aimd…",
                action: #selector(stopDaemonAction),
                keyEquivalent: ""
            )
            stopItem.target = self
            menu.addItem(stopItem)
        }

        menu.addItem(.separator())

        let hideItem = NSMenuItem(
            title: "Hide Menu Bar Icon",
            action: #selector(hideMenuBarIconAction),
            keyEquivalent: ""
        )
        hideItem.target = self
        menu.addItem(hideItem)
    }

    // MARK: - Actions

    @objc private func openAimAction() {
        guard let appURL = resolveAimAppURL() else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        if Nd7dLocator.normalizedPath(runDir) != Nd7dLocator.normalizedPath(Nd7dLocator.defaultRunDir()) {
            config.environment = ["ND7_RUN_DIR": runDir.path]
        }
        NSWorkspace.shared.openApplication(at: appURL, configuration: config)
    }

    @objc private func restartDaemonAction() {
        if snapshot.running {
            let alert = NSAlert()
            alert.alertStyle = .informational
            let currentBundled = Nd7dLocator.liveBundledDaemonVersion() ?? bundledVersion
            if let bundled = currentBundled,
               let runningVer = snapshot.version,
               Nd7dLocator.isVersion(bundled, newerThan: runningVer)
            {
                alert.messageText = "Update aimd to v\(bundled)?"
            } else {
                alert.messageText = "Restart aimd daemon?"
            }
            let panes = snapshot.totalPanes
            alert.informativeText = panes > 0
                ? "Aim will save your \(panes) \(panes == 1 ? "pane" : "panes") (layouts, directories, scrollback, and resumable coding agents) and restore them automatically once the new daemon starts. Active in-flight shell commands will stop."
                : "This will restart the background aimd daemon."
            alert.addButton(withTitle: "Restart & Restore")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        teardownEventStream()
        isDaemonOperationInFlight = true
        let dir = runDir
        ioQueue.async { [weak self] in
            _ = try? Nd7dLocator.restartDaemon(runDir: dir, discardSnapshot: false)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isDaemonOperationInFlight = false
                    guard !self.shuttingDown else { return }
                    self.reconnectAttempt = 0
                    self.connectEventStreamAsync()
                    self.refreshSnapshotAsync()
                }
            }
        }
    }

    @objc private func stopDaemonAction() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Stop aimd daemon?"
        let panes = snapshot.totalPanes
        alert.informativeText = panes > 0
            ? "Choose \"Stop & Save Sessions\" to automatically restore your \(panes) \(panes == 1 ? "pane" : "panes") next time Aim starts, or \"Discard & Stop\" to end all sessions permanently."
            : "This will stop the background aimd daemon."
        alert.addButton(withTitle: "Stop & Save Sessions")
        alert.addButton(withTitle: "Discard & Stop")
        alert.addButton(withTitle: "Cancel")
        if alert.buttons.count > 1 {
            alert.buttons[1].hasDestructiveAction = true
        }
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else {
            return
        }
        let discard = (response == .alertSecondButtonReturn)

        teardownEventStream()
        isDaemonOperationInFlight = true
        let dir = runDir
        ioQueue.async { [weak self] in
            Nd7dLocator.stopDaemon(runDir: dir, discardSnapshot: discard)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isDaemonOperationInFlight = false
                    guard !self.shuttingDown else { return }
                    self.refreshSnapshotAsync()
                }
            }
        }
    }

    @objc private func hideMenuBarIconAction() {
        let configURL = AimConfig.resolvePath()
        var config = AimConfig.load(from: configURL).config
        config.menuBar.enabled = false
        _ = try? AimConfig.save(config, to: configURL)
        AimMenuBarLauncher.stop(runDir: runDir)
        NSApp.terminate(nil)
    }

    private func resolveAimAppURL() -> URL? {
        if let envPath = ProcessInfo.processInfo.environment["AIM_APP_BUNDLE_PATH"],
           !envPath.isEmpty,
           FileManager.default.fileExists(atPath: envPath)
        {
            return URL(fileURLWithPath: envPath)
        }
        if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath(),
           let enclosing = Nd7dLocator.enclosingAimAppBundle(from: exe)
        {
            return enclosing
        }
        let applications = URL(fileURLWithPath: "/Applications/Aim.app")
        if FileManager.default.fileExists(atPath: applications.path) {
            return applications
        }
        return nil
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AimMenuBarAppDelegate()
app.delegate = delegate
app.run()
