import AppKit
import Foundation

import Nd7CoreModel

/// Replaces a leading home directory path with `~`, only on a whole path
/// segment so `/Users/ahmed2` is not mistaken for `/Users/ahmed`.
public func abbreviateHomePath(_ path: String, home: String = NSHomeDirectory()) -> String {
    guard !path.isEmpty, !home.isEmpty else { return path }
    let trimmedHome = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
    if path == trimmedHome {
        return "~"
    }
    let prefix = trimmedHome.hasSuffix("/") ? trimmedHome : trimmedHome + "/"
    guard path.hasPrefix(prefix) else { return path }
    return "~/" + path.dropFirst(prefix.count)
}

/// What the two-state ND7 sandbox badge shows in a pane header.
public struct SandboxBadgeContent: Equatable, Sendable {
    public let title: String
    public let symbol: String
    public let isWarning: Bool

    public init(title: String, symbol: String, isWarning: Bool) {
        self.title = title
        self.symbol = symbol
        self.isWarning = isWarning
    }
}

/// The two legacy sandbox badge states (kept for compatibility).
public func sandboxBadge(sandboxed: Bool) -> SandboxBadgeContent {
    if sandboxed {
        SandboxBadgeContent(
            title: "sandboxed",
            symbol: "shield.lefthalf.filled",
            isWarning: false
        )
    } else {
        SandboxBadgeContent(
            title: "unsandboxed",
            symbol: "shield.slash",
            isWarning: false
        )
    }
}

/// Computes the live pane header sandbox chip from both pane-level `nd7`
/// confinement and live foreground process confinement (`sandbox_check`),
/// respecting the user's `[sandbox] badge_mode` preference.
public func sandboxBadge(
    sandbox: SandboxState,
    badgeMode: AimConfig.Sandbox.BadgeMode = .sandboxedOnly,
    isActiveUnsandboxedAgent: Bool = false
) -> SandboxBadgeContent? {
    if badgeMode == .never {
        return nil
    }
    if sandbox.sandboxed {
        return SandboxBadgeContent(
            title: "sandboxed",
            symbol: "shield.lefthalf.filled",
            isWarning: false
        )
    }
    if sandbox.processSandboxed {
        return SandboxBadgeContent(
            title: "sandboxed (process)",
            symbol: "shield.lefthalf.filled",
            isWarning: false
        )
    }
    if isActiveUnsandboxedAgent {
        return SandboxBadgeContent(
            title: "unsandboxed",
            symbol: "shield.slash",
            isWarning: false
        )
    }
    switch badgeMode {
    case .always:
        return SandboxBadgeContent(
            title: "unsandboxed",
            symbol: "shield.slash",
            isWarning: false
        )
    case .sandboxedOnly, .never:
        return nil
    }
}

/// Text shown in the pane header when a process ends with a non-zero status.
public func exitedBadgeTitle(for activity: ActivityState) -> String? {
    if case let .exited(code) = activity {
        return "exited (\(code))"
    }
    return nil
}

/// Visual tone for the remote host Liquid Glass chip in `PaneHeaderView`.
public enum RemoteHostBadgeTone: Equatable, Sendable {
    case quic
    case sshMux
    case reconnecting
    case offline
}

/// Resolved presentation model for a remote pane's host badge chip.
public struct RemoteHostBadgeContent: Equatable, Sendable {
    public let title: String
    public let symbol: String
    public let tone: RemoteHostBadgeTone
    public let toolTip: String

    public init(title: String, symbol: String, tone: RemoteHostBadgeTone, toolTip: String) {
        self.title = title
        self.symbol = symbol
        self.tone = tone
        self.toolTip = toolTip
    }
}

/// Resolves the effective connection state of a remote host, factoring in any
/// per-block live link status update (`offline`, `disconnected`, `auth_failed`,
/// `reconnecting`, `connecting`, `connected`).
public func effectiveRemoteHostState(
    host: RemoteHostInfo,
    linkStatus: RemoteHostLinkStatus? = nil
) -> RemoteHostConnectionState {
    if let raw = linkStatus?.state.lowercased() {
        switch raw {
        case "connected": return .connected
        case "connecting": return .connecting
        case "reconnecting": return .reconnecting
        case "auth_failed", "authfailed": return .authFailed
        case "offline", "disconnected": return .disconnected
        default: break
        }
    }
    return host.state
}

/// Returns whether clicking the remote host chip should offer "Connect Host"
/// (true when disconnected, auth failed, unknown, or link status is offline).
public func remoteHostNeedsConnectAction(
    host: RemoteHostInfo,
    linkStatus: RemoteHostLinkStatus? = nil
) -> Bool {
    switch effectiveRemoteHostState(host: host, linkStatus: linkStatus) {
    case .disconnected, .authFailed, .unknown:
        return true
    case .connected, .connecting, .reconnecting:
        return false
    }
}

/// Formats the pane header's remote host chip (`⚡ gpu-1 · 57ms`, `⇄ build-1 · 148ms`,
/// `↻ gpu-1 · reconnecting…`, or compact `⚡ gpu-1` on narrow splits).
public func remoteHostBadge(
    host: RemoteHostInfo,
    linkStatus: RemoteHostLinkStatus? = nil,
    compact: Bool = false
) -> RemoteHostBadgeContent {
    let effectiveState = effectiveRemoteHostState(host: host, linkStatus: linkStatus)

    let effectiveTransport: RemoteHostTransportKind = {
        if let raw = linkStatus?.transport?.lowercased() {
            switch raw {
            case "quic": return .quic
            case "ssh_mux", "sshmux", "ssh-mux", "yamux": return .sshMux
            default: break
            }
        }
        return host.transport
    }()

    let effectiveRtt = linkStatus?.rttMs ?? host.rttMs
    let osLabel = host.isMacOS ? "macOS" : (host.os.map { $0.capitalized } ?? "Remote")

    switch effectiveState {
    case .reconnecting:
        let title = compact ? host.name : "\(host.name) · reconnecting…"
        return RemoteHostBadgeContent(
            title: title,
            symbol: "arrow.triangle.2.circlepath",
            tone: .reconnecting,
            toolTip: "Reconnecting to \(host.name) (\(host.sshTarget)). Click for connection actions."
        )
    case .connecting:
        let title = compact ? host.name : "\(host.name) · connecting…"
        return RemoteHostBadgeContent(
            title: title,
            symbol: "arrow.triangle.2.circlepath",
            tone: .reconnecting,
            toolTip: "Connecting to \(host.name) (\(host.sshTarget)). Click for connection actions."
        )
    case .authFailed:
        let title = compact ? host.name : "\(host.name) · auth failed"
        return RemoteHostBadgeContent(
            title: title,
            symbol: "exclamationmark.triangle.fill",
            tone: .reconnecting,
            toolTip: "Authentication failed for \(host.name) (\(host.sshTarget)). Click to retry."
        )
    case .disconnected, .unknown:
        let title = compact ? host.name : "\(host.name) · offline"
        return RemoteHostBadgeContent(
            title: title,
            symbol: "wifi.slash",
            tone: .offline,
            toolTip: "\(host.name) (\(host.sshTarget)) is offline. Click to reconnect."
        )
    case .connected:
        let tone: RemoteHostBadgeTone
        let symbol: String
        let transportLabel: String
        switch effectiveTransport {
        case .quic:
            tone = .quic
            symbol = "bolt.fill"
            transportLabel = "QUIC"
        case .sshMux:
            tone = .sshMux
            symbol = "arrow.left.arrow.right"
            transportLabel = "SSH-Mux"
        case .none, .unknown:
            tone = .quic
            symbol = host.hostSymbolName
            transportLabel = "Connected"
        }

        let title: String
        let rttDetail: String
        if let rtt = effectiveRtt {
            title = compact ? host.name : "\(host.name) · \(rtt)ms"
            rttDetail = " · \(rtt)ms"
        } else {
            title = host.name
            rttDetail = ""
        }
        return RemoteHostBadgeContent(
            title: title,
            symbol: symbol,
            tone: tone,
            toolTip: "\(host.name) (\(host.sshTarget)) · \(osLabel) · \(transportLabel)\(rttDetail). Click for connection actions."
        )
    }
}

/// The top bar of a single terminal pane: program icon, block title,
/// home-abbreviated working directory, the two-state sandbox badge, and dim
/// split / zoom / close controls.
@MainActor
public final class PaneHeaderView: NSView {
    public static let height: CGFloat = 32

    public var onClick: (() -> Void)?
    public var onSplit: ((SplitAxis) -> Void)?
    public var onToggleZoom: (() -> Void)?
    public var onClose: (() -> Void)?
    public var onToggleSandbox: ((Bool) -> Void)?
    public var onStartSandboxedWindow: (() -> Void)?
    public var onOpenUnsandboxedWindow: (() -> Void)?
    public var onOpenSandboxSettings: (() -> Void)?
    public var onProbeRemoteHost: ((String) -> Void)?
    public var onDisconnectRemoteHost: ((String) -> Void)?
    public var onConnectRemoteHost: ((String) -> Void)?
    public var onUpgradeRemoteHost: ((String) -> Void)?
    public var onDragBegin: (() -> Void)?
    public var onDragMove: ((NSPoint) -> Void)?
    public var onDragEnd: ((NSPoint) -> Void)?
    public var onDragCancel: (() -> Void)?

    /// Enabled by `PaneLayoutView` when the window contains multiple visible
    /// split panes so dragging a pane header swaps it with a sibling pane.
    public var isDraggable: Bool = false {
        didSet {
            if !isDraggable {
                cancelActiveDragIfNeeded()
            }
        }
    }

    /// Whether a header drag-to-swap gesture is currently active.
    public var isDraggingActive: Bool { isDraggingPane }

    public var currentTitle: String { titleField.stringValue }
    public var programKind: ProgramKind { currentProgram }

    /// Distinct cyan-blue focus accent used for remote host panes so they are
    /// immediately distinguishable from local `This Mac` panes.
    public static let remoteAccentColor = NSColor(srgbRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)

    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let directoryField = NSTextField(labelWithString: "")
    private let exitedBadge = NSTextField(labelWithString: "")
    private let remoteChip = NSView()
    private let remoteDot = NSView()
    private let remoteIcon = NSImageView()
    private let remoteLabel = NSTextField(labelWithString: "")
    private let badgeGlass = NSGlassEffectView()
    private let badgeIcon = NSImageView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let splitRightButton = PaneHeaderView.makeControlButton(
        symbol: "rectangle.split.2x1",
        accessibility: "Split Right",
        toolTip: "Split Right (⌘D)"
    )
    private let splitDownButton = PaneHeaderView.makeControlButton(
        symbol: "rectangle.split.1x2",
        accessibility: "Split Down",
        toolTip: "Split Down (⇧⌘D)"
    )
    private let zoomButton = PaneHeaderView.makeControlButton(
        symbol: "arrow.up.left.and.arrow.down.right",
        accessibility: "Toggle Zoom",
        toolTip: "Toggle Zoom (⇧⌘↩)"
    )
    private let closeButton = PaneHeaderView.makeControlButton(
        symbol: "xmark",
        accessibility: "Close Pane",
        toolTip: "Close Pane (⌘W)"
    )
    private let hairline = NSView()
    private let focusBar = NSView()
    private var leftPaddingConstraint: NSLayoutConstraint?
    private var rightPaddingConstraint: NSLayoutConstraint?
    private var activeTheme: AppTheme = ThemeCatalog.defaultTheme
    private var currentProgram: ProgramKind = .shell
    private var currentSandbox: SandboxState = SandboxState(sandboxed: false, projectRoot: "")
    private var currentIsActiveUnsandboxedAgent: Bool = false
    private var currentRemoteHost: RemoteHostInfo?
    private var currentLinkStatus: RemoteHostLinkStatus?
    private var isCompactRemoteBadge = false
    private var emphasized = true
    private var showFocusBar = false
    private var dragOriginInWindow: NSPoint?
    private var isDraggingPane = false
    private var didPushDragCursor = false
    private static let dragActivationDistance: CGFloat = 6

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        setUpViews()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("PaneHeaderView is created in code, never from a nib")
    }

    /// Whether the pane-zoom ("fullsize") button is currently shown (hidden on single-pane windows).
    public var isZoomButtonVisible: Bool { !zoomButton.isHidden }

    /// Whether the remote host chip is currently visible.
    public var isRemoteBadgeVisible: Bool { !remoteChip.isHidden }

    /// Current text shown in the remote host chip.
    public var remoteBadgeTitle: String { remoteLabel.stringValue }

    /// Current foreground text color of the sandbox badge label.
    public var sandboxBadgeTextColor: NSColor? { badgeLabel.textColor }

    /// Updates the header from the block model and window state.
    public func configure(
        block: Block,
        isSandboxed: Bool,
        isZoomed: Bool,
        canZoom: Bool = true,
        badgeMode: AimConfig.Sandbox.BadgeMode = .sandboxedOnly,
        remoteHost: RemoteHostInfo? = nil,
        linkStatus: RemoteHostLinkStatus? = nil
    ) {
        currentProgram = block.program
        updateProgramIcon()

        titleField.stringValue = block.label
        directoryField.stringValue = abbreviateHomePath(block.workingDirectory)

        if let exited = exitedBadgeTitle(for: block.activity) {
            exitedBadge.stringValue = " \(exited) "
            exitedBadge.isHidden = false
        } else {
            exitedBadge.isHidden = true
        }

        currentRemoteHost = remoteHost
        currentLinkStatus = linkStatus
        updateRemoteBadgeAppearance()
        updateFocusBarColor()

        var sandbox = block.sandbox
        sandbox.sandboxed = isSandboxed
        currentSandbox = sandbox
        var effectiveBlock = block
        effectiveBlock.sandbox = sandbox
        let hostSupportsSandbox = remoteHost?.supportsSeatbeltSandbox ?? true
        currentIsActiveUnsandboxedAgent = hostSupportsSandbox && effectiveBlock.isActiveUnsandboxedAgent

        if hostSupportsSandbox,
           let badge = sandboxBadge(
               sandbox: sandbox,
               badgeMode: badgeMode,
               isActiveUnsandboxedAgent: currentIsActiveUnsandboxedAgent
           )
        {
            badgeGlass.isHidden = false
            badgeLabel.stringValue = badge.title
            badgeIcon.image = NSImage(
                systemSymbolName: badge.symbol,
                accessibilityDescription: badge.title
            )?.withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))
            updateSandboxBadgeAppearance()
            if sandbox.isEffectivelySandboxed {
                badgeGlass.toolTip = sandbox.sandboxed
                    ? "Pane is running inside the ND7 Seatbelt sandbox. Click to open an unsandboxed window or open settings."
                    : "Foreground process is running inside a macOS Seatbelt sandbox. Click to open an unsandboxed window or open settings."
            } else if currentIsActiveUnsandboxedAgent {
                badgeGlass.toolTip = "Running unsandboxed. Click to start a new sandboxed window or open settings."
            } else {
                badgeGlass.toolTip = "Pane is running unsandboxed. Click to respawn sandboxed or open settings."
            }
        } else {
            badgeGlass.isHidden = true
            badgeGlass.toolTip = nil
        }

        zoomButton.isHidden = !canZoom && !isZoomed
        let zoomSymbol = isZoomed
            ? "arrow.down.right.and.arrow.up.left"
            : "arrow.up.left.and.arrow.down.right"
        zoomButton.image = NSImage(
            systemSymbolName: zoomSymbol,
            accessibilityDescription: isZoomed ? "Unzoom Pane" : "Zoom Pane"
        )?.withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
    }

    private func isInteractiveChipHit(at locationInWindow: NSPoint) -> Bool {
        let localPoint = convert(locationInWindow, from: nil)
        if !remoteChip.isHidden {
            let chipFrame = convert(remoteChip.bounds, from: remoteChip)
            if chipFrame.contains(localPoint) {
                return true
            }
        }
        if !badgeGlass.isHidden {
            let badgeFrame = convert(badgeGlass.bounds, from: badgeGlass)
            if badgeFrame.contains(localPoint) {
                return true
            }
        }
        return false
    }

    public override func mouseDown(with event: NSEvent) {
        if isInteractiveChipHit(at: event.locationInWindow) {
            dragOriginInWindow = nil
            isDraggingPane = false
            return
        }
        onClick?()
        if event.clickCount == 2 {
            cancelActiveDragIfNeeded()
            window?.performZoom(nil)
            return
        }
        if isDraggable {
            dragOriginInWindow = event.locationInWindow
            isDraggingPane = false
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        guard isDraggable, let origin = dragOriginInWindow else {
            super.mouseDragged(with: event)
            return
        }
        let loc = event.locationInWindow
        if !isDraggingPane {
            let dist = hypot(loc.x - origin.x, loc.y - origin.y)
            guard dist >= Self.dragActivationDistance else { return }
            isDraggingPane = true
            if !didPushDragCursor {
                NSCursor.closedHand.push()
                didPushDragCursor = true
            }
            onDragBegin?()
        }
        onDragMove?(loc)
    }

    public override func mouseUp(with event: NSEvent) {
        if isDraggingPane {
            if didPushDragCursor {
                NSCursor.pop()
                didPushDragCursor = false
            }
            isDraggingPane = false
            dragOriginInWindow = nil
            onDragEnd?(event.locationInWindow)
            return
        }
        dragOriginInWindow = nil
        super.mouseUp(with: event)
    }

    public override func rightMouseDown(with event: NSEvent) {
        cancelActiveDragIfNeeded()
        super.rightMouseDown(with: event)
    }

    public override func cancelOperation(_ sender: Any?) {
        cancelActiveDragIfNeeded()
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            cancelActiveDragIfNeeded()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil {
            cancelActiveDragIfNeeded()
        }
        super.viewWillMove(toSuperview: newSuperview)
    }

    public func cancelActiveDragIfNeeded() {
        guard isDraggingPane || dragOriginInWindow != nil || didPushDragCursor else { return }
        let wasDragging = isDraggingPane
        isDraggingPane = false
        dragOriginInWindow = nil
        if didPushDragCursor {
            NSCursor.pop()
            didPushDragCursor = false
        }
        if wasDragging {
            onDragCancel?()
        }
    }

    func setEmphasized(_ emphasized: Bool, showFocusBar: Bool = false) {
        self.emphasized = emphasized
        self.showFocusBar = showFocusBar
        updateForegroundColors()
    }

    func setHorizontalPadding(_ padding: CGFloat) {
        let inset = max(8, padding)
        leftPaddingConstraint?.constant = inset
        rightPaddingConstraint?.constant = -max(6, inset - 2)
    }

    public func applyTheme(_ theme: AppTheme) {
        activeTheme = theme
        layer?.backgroundColor = theme.headerTintColor.cgColor
        hairline.layer?.backgroundColor = theme.headerDividerColor.cgColor
        updateFocusBarColor()
        updateProgramIcon()
        updateRemoteBadgeAppearance()
        updateSandboxBadgeAppearance()
        updateForegroundColors()
    }

    private func updateSandboxBadgeAppearance() {
        guard !badgeGlass.isHidden else { return }
        if currentSandbox.isEffectivelySandboxed {
            badgeIcon.contentTintColor = .systemGreen
            badgeLabel.textColor = activeTheme.foregroundNSColor.withAlphaComponent(0.78)
            badgeGlass.tintColor = NSColor.systemGreen.withAlphaComponent(0.14)
        } else {
            badgeIcon.contentTintColor = activeTheme.foregroundNSColor.withAlphaComponent(0.55)
            badgeLabel.textColor = activeTheme.foregroundNSColor.withAlphaComponent(0.55)
            badgeGlass.tintColor = activeTheme.foregroundNSColor.withAlphaComponent(0.06)
        }
    }

    public override func layout() {
        super.layout()
        let shouldCompact = bounds.width > 0 && bounds.width < 380
        if shouldCompact != isCompactRemoteBadge {
            isCompactRemoteBadge = shouldCompact
            updateRemoteBadgeAppearance()
        }
    }

    private func updateFocusBarColor() {
        let color = currentRemoteHost != nil
            ? Self.remoteAccentColor
            : activeTheme.focusRingColor
        focusBar.layer?.backgroundColor = color.cgColor
    }

    private func updateRemoteBadgeAppearance() {
        guard let host = currentRemoteHost else {
            remoteChip.isHidden = true
            remoteChip.toolTip = nil
            remoteDot.layer?.removeAnimation(forKey: "aimRemotePulse")
            return
        }
        let badge = remoteHostBadge(
            host: host,
            linkStatus: currentLinkStatus,
            compact: isCompactRemoteBadge
        )
        remoteChip.isHidden = false
        remoteChip.toolTip = badge.toolTip

        let fg = activeTheme.foregroundNSColor
        let neutralBg = fg.withAlphaComponent(activeTheme.isDark ? 0.065 : 0.055)
        let neutralBorder = fg.withAlphaComponent(activeTheme.isDark ? 0.11 : 0.10)
        remoteChip.layer?.backgroundColor = neutralBg.cgColor
        remoteChip.layer?.borderColor = neutralBorder.cgColor

        // Two-tone attributed typography: crisp host name + muted tabular suffix.
        let baseFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        let primaryColor = fg.withAlphaComponent(badge.tone == .offline ? 0.50 : 0.84)
        let secondaryColor = fg.withAlphaComponent(badge.tone == .offline ? 0.36 : 0.48)
        let attributed = NSMutableAttributedString(
            string: badge.title,
            attributes: [.font: baseFont, .foregroundColor: primaryColor]
        )
        if let dotRange = badge.title.range(of: " · ") {
            let nsRange = NSRange(dotRange.lowerBound..<badge.title.endIndex, in: badge.title)
            attributed.addAttribute(.foregroundColor, value: secondaryColor, range: nsRange)
        }
        remoteLabel.attributedStringValue = attributed

        remoteDot.layer?.removeAnimation(forKey: "aimRemotePulse")
        switch badge.tone {
        case .quic:
            remoteDot.isHidden = true
            remoteIcon.isHidden = false
            remoteIcon.image = NSImage(
                systemSymbolName: badge.symbol,
                accessibilityDescription: badge.title
            )?.withSymbolConfiguration(.init(pointSize: 9.0, weight: .semibold))
            remoteIcon.contentTintColor = Self.remoteAccentColor.withAlphaComponent(0.90)
        case .sshMux:
            remoteDot.isHidden = true
            remoteIcon.isHidden = false
            remoteIcon.image = NSImage(
                systemSymbolName: badge.symbol,
                accessibilityDescription: badge.title
            )?.withSymbolConfiguration(.init(pointSize: 9.0, weight: .semibold))
            remoteIcon.contentTintColor = NSColor.systemIndigo.withAlphaComponent(0.88)
        case .reconnecting:
            remoteIcon.isHidden = true
            remoteDot.isHidden = false
            let amber = NSColor(srgbRed: 0.95, green: 0.68, blue: 0.24, alpha: 1.0)
            remoteDot.layer?.backgroundColor = amber.cgColor
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.32
            pulse.duration = 0.95
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            remoteDot.layer?.add(pulse, forKey: "aimRemotePulse")
        case .offline:
            remoteIcon.isHidden = true
            remoteDot.isHidden = false
            remoteDot.layer?.backgroundColor = fg.withAlphaComponent(0.32).cgColor
        }
    }

    private func updateProgramIcon() {
        iconView.image = ProgramIconRenderer.image(
            for: currentProgram,
            size: 16,
            darkMode: activeTheme.isDark
        )
        iconView.contentTintColor = nil
    }

    private func updateForegroundColors() {
        let fg = activeTheme.foregroundNSColor
        titleField.textColor = fg.withAlphaComponent(emphasized ? 0.88 : 0.48)
        directoryField.textColor = fg.withAlphaComponent(emphasized ? 0.48 : 0.30)
        iconView.alphaValue = emphasized ? 1.0 : 0.55
        let controlTint = fg.withAlphaComponent(0.46)
        splitRightButton.contentTintColor = controlTint
        splitDownButton.contentTintColor = controlTint
        zoomButton.contentTintColor = controlTint
        closeButton.contentTintColor = controlTint
        focusBar.isHidden = !showFocusBar
    }

    private func setUpViews() {
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
        ])

        titleField.font = .systemFont(ofSize: 12, weight: .medium)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleField.setContentCompressionResistancePriority(.init(400), for: .horizontal)

        directoryField.font = .systemFont(ofSize: 11.5, weight: .regular)
        directoryField.textColor = .secondaryLabelColor
        directoryField.lineBreakMode = .byTruncatingMiddle
        directoryField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        directoryField.setContentCompressionResistancePriority(.init(200), for: .horizontal)

        remoteDot.wantsLayer = true
        remoteDot.layer?.cornerRadius = 2.75
        remoteDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            remoteDot.widthAnchor.constraint(equalToConstant: 5.5),
            remoteDot.heightAnchor.constraint(equalToConstant: 5.5),
        ])
        remoteDot.isHidden = true

        remoteIcon.setContentHuggingPriority(.required, for: .horizontal)
        remoteIcon.setContentCompressionResistancePriority(.required, for: .horizontal)

        remoteLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        remoteLabel.lineBreakMode = .byClipping
        remoteLabel.setContentHuggingPriority(.required, for: .horizontal)
        remoteLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let remoteStack = NSStackView(views: [remoteDot, remoteIcon, remoteLabel])
        remoteStack.orientation = .horizontal
        remoteStack.alignment = .centerY
        remoteStack.spacing = 5
        remoteStack.edgeInsets = NSEdgeInsets(top: 2.5, left: 7.5, bottom: 2.5, right: 8)
        remoteStack.translatesAutoresizingMaskIntoConstraints = false
        remoteStack.setContentHuggingPriority(.required, for: .horizontal)
        remoteStack.setContentCompressionResistancePriority(.required, for: .horizontal)

        remoteChip.wantsLayer = true
        remoteChip.layer?.cornerRadius = 9
        remoteChip.layer?.cornerCurve = .continuous
        remoteChip.layer?.borderWidth = 0.5
        remoteChip.isHidden = true
        remoteChip.translatesAutoresizingMaskIntoConstraints = false
        remoteChip.setContentHuggingPriority(.required, for: .horizontal)
        remoteChip.setContentCompressionResistancePriority(.required, for: .horizontal)
        remoteChip.addSubview(remoteStack)
        NSLayoutConstraint.activate([
            remoteStack.leadingAnchor.constraint(equalTo: remoteChip.leadingAnchor),
            remoteStack.trailingAnchor.constraint(equalTo: remoteChip.trailingAnchor),
            remoteStack.topAnchor.constraint(equalTo: remoteChip.topAnchor),
            remoteStack.bottomAnchor.constraint(equalTo: remoteChip.bottomAnchor),
        ])
        let remoteClick = NSClickGestureRecognizer(target: self, action: #selector(remoteBadgeClicked(_:)))
        remoteChip.addGestureRecognizer(remoteClick)

        badgeIcon.setContentHuggingPriority(.required, for: .horizontal)
        badgeIcon.setContentCompressionResistancePriority(.required, for: .horizontal)

        badgeLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        badgeLabel.lineBreakMode = .byClipping
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let badgeStack = NSStackView(views: [badgeIcon, badgeLabel])
        badgeStack.orientation = .horizontal
        badgeStack.alignment = .centerY
        badgeStack.spacing = 4
        badgeStack.edgeInsets = NSEdgeInsets(top: 2, left: 7, bottom: 2, right: 7)
        badgeStack.translatesAutoresizingMaskIntoConstraints = false
        badgeStack.setContentHuggingPriority(.required, for: .horizontal)
        badgeStack.setContentCompressionResistancePriority(.required, for: .horizontal)

        let badgeContainer = NSView()
        badgeContainer.addSubview(badgeStack)
        NSLayoutConstraint.activate([
            badgeStack.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor),
            badgeStack.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor),
            badgeStack.topAnchor.constraint(equalTo: badgeContainer.topAnchor),
            badgeStack.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor),
        ])

        badgeGlass.cornerRadius = 6
        badgeGlass.contentView = badgeContainer
        badgeGlass.translatesAutoresizingMaskIntoConstraints = false
        badgeGlass.setContentHuggingPriority(.required, for: .horizontal)
        badgeGlass.setContentCompressionResistancePriority(.required, for: .horizontal)
        let badgeClick = NSClickGestureRecognizer(target: self, action: #selector(badgeClicked(_:)))
        badgeGlass.addGestureRecognizer(badgeClick)

        splitRightButton.target = self
        splitRightButton.action = #selector(splitRightPressed)
        splitDownButton.target = self
        splitDownButton.action = #selector(splitDownPressed)
        zoomButton.target = self
        zoomButton.action = #selector(zoomPressed)
        closeButton.target = self
        closeButton.action = #selector(closePressed)

        let controls = NSStackView(views: [
            splitRightButton, splitDownButton, zoomButton, closeButton,
        ])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 2
        controls.setContentHuggingPriority(.required, for: .horizontal)
        controls.setContentCompressionResistancePriority(.required, for: .horizontal)

        let leftStack = NSStackView(views: [iconView, titleField, directoryField])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 6
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        exitedBadge.font = .systemFont(ofSize: 10.5, weight: .semibold)
        exitedBadge.textColor = .systemRed
        exitedBadge.wantsLayer = true
        exitedBadge.layer?.cornerRadius = 4
        exitedBadge.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.16).cgColor
        exitedBadge.isHidden = true
        exitedBadge.setContentHuggingPriority(.required, for: .horizontal)
        exitedBadge.setContentCompressionResistancePriority(.required, for: .horizontal)

        let rightStack = NSStackView(views: [exitedBadge, remoteChip, badgeGlass, controls])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 8
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        hairline.wantsLayer = true
        hairline.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
        hairline.translatesAutoresizingMaskIntoConstraints = false

        focusBar.wantsLayer = true
        focusBar.isHidden = true
        focusBar.translatesAutoresizingMaskIntoConstraints = false

        addSubview(leftStack)
        addSubview(rightStack)
        addSubview(hairline)
        addSubview(focusBar)

        let leading = leftStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12)
        let trailing = rightStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        leftPaddingConstraint = leading
        rightPaddingConstraint = trailing

        NSLayoutConstraint.activate([
            leading,
            leftStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -8),

            trailing,
            rightStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 1),

            focusBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            focusBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            focusBar.topAnchor.constraint(equalTo: topAnchor),
            focusBar.heightAnchor.constraint(equalToConstant: 2),
        ])
    }

    private static func makeControlButton(
        symbol: String, accessibility: String, toolTip: String
    ) -> NSButton {
        let button = NSButton()
        button.bezelStyle = .accessoryBarAction
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: accessibility
        )?.withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = toolTip
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 20),
            button.heightAnchor.constraint(equalToConstant: 20),
        ])
        return button
    }

    @objc private func splitRightPressed() { onSplit?(.horizontal) }
    @objc private func splitDownPressed() { onSplit?(.vertical) }
    @objc private func zoomPressed() { onToggleZoom?() }
    @objc private func closePressed() { onClose?() }

    @objc private func badgeClicked(_ recognizer: NSClickGestureRecognizer) {
        onClick?()
        let menu = NSMenu(title: "Sandbox")
        let statusText: String
        if currentSandbox.sandboxed {
            statusText = "Pane: Sandboxed (ND7 Seatbelt)"
        } else if currentSandbox.processSandboxed {
            statusText = "Process: Sandboxed (Seatbelt) · Shell: Unsandboxed"
        } else {
            statusText = "Pane: Unsandboxed"
        }
        let statusItem = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        menu.addItem(statusItem)
        menu.addItem(.separator())

        if currentIsActiveUnsandboxedAgent {
            let startSandboxedItem = NSMenuItem(
                title: "Start New Sandboxed Window…",
                action: #selector(startSandboxedWindowFromMenu),
                keyEquivalent: ""
            )
            startSandboxedItem.target = self
            menu.addItem(startSandboxedItem)
        } else if currentSandbox.isEffectivelySandboxed {
            let openUnsandboxedItem = NSMenuItem(
                title: "Open Unsandboxed Window…",
                action: #selector(openUnsandboxedWindowFromMenu),
                keyEquivalent: ""
            )
            openUnsandboxedItem.target = self
            menu.addItem(openUnsandboxedItem)
        } else if currentRemoteHost?.supportsSeatbeltSandbox ?? true {
            let toggleItem = NSMenuItem(
                title: "Respawn Pane Sandboxed",
                action: #selector(toggleSandboxFromMenu),
                keyEquivalent: ""
            )
            toggleItem.target = self
            menu.addItem(toggleItem)
        }

        let settingsItem = NSMenuItem(
            title: "Sandbox & Agent Settings…",
            action: #selector(openSandboxSettingsFromMenu),
            keyEquivalent: ""
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        let anchor = NSPoint(x: 0, y: -4)
        menu.popUp(positioning: nil, at: anchor, in: badgeGlass)
    }

    @objc private func startSandboxedWindowFromMenu() {
        onStartSandboxedWindow?()
    }

    @objc private func openUnsandboxedWindowFromMenu() {
        onOpenUnsandboxedWindow?()
    }

    @objc private func toggleSandboxFromMenu() {
        onToggleSandbox?(!currentSandbox.sandboxed)
    }

    @objc private func openSandboxSettingsFromMenu() {
        onOpenSandboxSettings?()
    }

    @objc private func remoteBadgeClicked(_ recognizer: NSClickGestureRecognizer) {
        onClick?()
        guard let host = currentRemoteHost else { return }
        let menu = NSMenu(title: "Remote Host")

        let headerItem = NSMenuItem(
            title: "\(host.name) (\(host.sshTarget))",
            action: nil,
            keyEquivalent: ""
        )
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        let osLabel = host.isMacOS ? "macOS" : (host.os.map { $0.capitalized } ?? "Remote")
        let transportLabel = host.transportDisplayName
        let rttLabel = (currentLinkStatus?.rttMs ?? host.rttMs).map { "\($0)ms" } ?? "—"
        let verSuffix = host.serverVersion.map { " · v\($0)" } ?? ""
        let statusDetail = NSMenuItem(
            title: "\(osLabel) · \(transportLabel) · RTT \(rttLabel)\(verSuffix)",
            action: nil,
            keyEquivalent: ""
        )
        statusDetail.isEnabled = false
        menu.addItem(statusDetail)
        menu.addItem(.separator())

        if remoteHostNeedsConnectAction(host: host, linkStatus: currentLinkStatus) {
            let connectItem = NSMenuItem(
                title: "Connect Host",
                action: #selector(connectRemoteHostFromMenu),
                keyEquivalent: ""
            )
            connectItem.target = self
            menu.addItem(connectItem)
        } else {
            let probeItem = NSMenuItem(
                title: "Probe / Migrate Connection",
                action: #selector(probeRemoteHostFromMenu),
                keyEquivalent: ""
            )
            probeItem.target = self
            menu.addItem(probeItem)

            let disconnectItem = NSMenuItem(
                title: "Disconnect Host",
                action: #selector(disconnectRemoteHostFromMenu),
                keyEquivalent: ""
            )
            disconnectItem.target = self
            menu.addItem(disconnectItem)
        }

        let upgradeItem = NSMenuItem(
            title: "Update Remote aimd…",
            action: #selector(upgradeRemoteHostFromMenu),
            keyEquivalent: ""
        )
        upgradeItem.target = self
        menu.addItem(upgradeItem)

        menu.addItem(.separator())
        let copyItem = NSMenuItem(
            title: "Copy SSH Target",
            action: #selector(copyRemoteTargetFromMenu),
            keyEquivalent: ""
        )
        copyItem.target = self
        menu.addItem(copyItem)

        let anchor = NSPoint(x: 0, y: -4)
        menu.popUp(positioning: nil, at: anchor, in: remoteChip)
    }

    @objc private func connectRemoteHostFromMenu() {
        if let name = currentRemoteHost?.name {
            onConnectRemoteHost?(name)
        }
    }

    @objc private func probeRemoteHostFromMenu() {
        if let name = currentRemoteHost?.name {
            onProbeRemoteHost?(name)
        }
    }

    @objc private func disconnectRemoteHostFromMenu() {
        if let name = currentRemoteHost?.name {
            onDisconnectRemoteHost?(name)
        }
    }

    @objc private func upgradeRemoteHostFromMenu() {
        if let name = currentRemoteHost?.name {
            onUpgradeRemoteHost?(name)
        }
    }

    @objc private func copyRemoteTargetFromMenu() {
        guard let target = currentRemoteHost?.sshTarget else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(target, forType: .string)
    }
}

/// One popped-up frosted-glass terminal window floating on top of the app's
/// behind-window vibrancy base layer: rounded corners, crisp specular rim, and
/// soft elevation shadow housing the blended pane header and padded terminal
/// surface.
///
/// Rendering directly over the window's single `.behindWindow`
/// `NSVisualEffectView` (without stacking an extra milky `NSGlassEffectView`
/// haze layer behind the Metal canvas) keeps dark themes deep, rich, and
/// saturated when translucent—matching Rex's frosted glass aesthetic.
///
/// When `backgroundOpacity < 1.0`, `surroundFillView` fills the header and
/// internal padding at the exact same `backgroundOpacity` while masking out
/// `terminalView.frame` (even-odd cutout) so the premultiplied Metal layer
/// never double-blends over an opaque backing and the blurred desktop wallpaper
/// shines cleanly through both header and terminal.
@MainActor
final class PaneCardView: NSView {
    static let cornerRadius: CGFloat = 11

    let header = PaneHeaderView()
    let approvalBanner = PaneApprovalBannerHost()
    let sandboxPromptBanner = PaneSandboxPromptBannerHost()
    let findBar = PaneFindBarView()
    var onJumpToBottom: (() -> Void)?

    private let contentContainer = NSView()
    private let surroundFillView = NSView()
    private let surroundMask = CAShapeLayer()
    private let loadingOverlay = PaneLoadingOverlayView()
    private let jumpToBottomGlass = NSGlassEffectView()
    private let jumpToBottomButton = NSButton()
    private var terminalView: NSView?
    private var pendingPermissions: [PermissionRequest] = []
    private var sandboxBanner: PaneSandboxBannerDescriptor?
    private var scrollLinesAboveBottom: Int = 0
    private var theme: AppTheme = ThemeCatalog.defaultTheme
    private var isFocusedState = false
    private var showRingState = false
    private var isRemoteState = false
    private var isPendingCardState = false
    private var headerVisible = true
    private var contentPadding: CGFloat = 8
    private var backgroundOpacity: Double = 1.0
    private var animationStyle: AimAnimationStyle = .snappy

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowRadius = 12
        layer?.shadowOffset = CGSize(width: 0, height: -3)

        surroundFillView.wantsLayer = true
        surroundMask.fillRule = .evenOdd
        surroundFillView.layer?.mask = surroundMask

        contentContainer.wantsLayer = true
        contentContainer.layer?.cornerRadius = Self.cornerRadius
        contentContainer.layer?.masksToBounds = true
        contentContainer.layer?.borderWidth = 1
        contentContainer.layer?.backgroundColor = NSColor.clear.cgColor
        contentContainer.autoresizingMask = [.width, .height]
        contentContainer.addSubview(surroundFillView)
        contentContainer.addSubview(header)
        contentContainer.addSubview(approvalBanner)
        contentContainer.addSubview(sandboxPromptBanner)
        contentContainer.addSubview(loadingOverlay)
        contentContainer.addSubview(findBar)
        setUpJumpToBottomPill()
        contentContainer.addSubview(jumpToBottomGlass)
        addSubview(contentContainer)

        applyTheme(theme, backgroundOpacity: backgroundOpacity)
    }

    private func setUpJumpToBottomPill() {
        jumpToBottomButton.bezelStyle = .accessoryBarAction
        jumpToBottomButton.isBordered = false
        jumpToBottomButton.font = .systemFont(ofSize: 11, weight: .semibold)
        jumpToBottomButton.title = "↓ Jump to bottom"
        jumpToBottomButton.target = self
        jumpToBottomButton.action = #selector(jumpToBottomPressed)
        jumpToBottomButton.translatesAutoresizingMaskIntoConstraints = false

        let pillContainer = NSView()
        pillContainer.addSubview(jumpToBottomButton)
        NSLayoutConstraint.activate([
            jumpToBottomButton.leadingAnchor.constraint(equalTo: pillContainer.leadingAnchor, constant: 10),
            jumpToBottomButton.trailingAnchor.constraint(equalTo: pillContainer.trailingAnchor, constant: -10),
            jumpToBottomButton.topAnchor.constraint(equalTo: pillContainer.topAnchor, constant: 4),
            jumpToBottomButton.bottomAnchor.constraint(equalTo: pillContainer.bottomAnchor, constant: -4),
        ])

        jumpToBottomGlass.cornerRadius = 7
        jumpToBottomGlass.contentView = pillContainer
        jumpToBottomGlass.isHidden = true
    }

    @objc private func jumpToBottomPressed() {
        onJumpToBottom?()
    }

    func setScrollLinesAboveBottom(_ lines: Int) {
        let clamped = max(0, lines)
        scrollLinesAboveBottom = clamped
        let shouldShow = clamped > 3
        if shouldShow {
            updateJumpToBottomTitle()
            jumpToBottomGlass.isHidden = false
            layOutFloatingOverlays()
        } else {
            jumpToBottomGlass.isHidden = true
        }
    }

    private func updateJumpToBottomTitle() {
        let label = scrollLinesAboveBottom >= 100
            ? "↓ Bottom (\(scrollLinesAboveBottom) lines)"
            : "↓ Jump to bottom"
        jumpToBottomButton.title = label
        jumpToBottomButton.attributedTitle = NSAttributedString(
            string: label,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: theme.foregroundNSColor.withAlphaComponent(0.92),
            ]
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PaneCardView is created in code, never from a nib")
    }

    func attachTerminal(_ view: NSView) {
        guard terminalView !== view else { return }
        terminalView?.removeFromSuperview()
        terminalView = view
        view.isHidden = isPendingCardState
        // Keep loadingOverlay, findBar, and jumpToBottomGlass above the Metal surface.
        contentContainer.addSubview(view, positioned: .below, relativeTo: loadingOverlay)
        layOutChildren()
    }

    func detachTerminal() {
        terminalView?.removeFromSuperview()
        terminalView = nil
        updateSurroundMask()
    }

    func applyTheme(_ theme: AppTheme, backgroundOpacity: Double = 1.0) {
        self.theme = theme
        let clamped = backgroundOpacity.isFinite ? min(1.0, max(0.0, backgroundOpacity)) : 1.0
        self.backgroundOpacity = clamped
        let isTranslucent = clamped < 0.999

        // Core Animation fills `shadowPath` solid black *behind* the entire
        // layer—which darkens translucent terminal cards into opaque mud.
        // Drop the shadow in translucent mode and let the crisp 1 px specular
        // rim define the floating card edge cleanly (matching Rex).
        layer?.shadowOpacity = isTranslucent ? 0 : (theme.isDark ? 0.42 : 0.16)
        contentContainer.layer?.backgroundColor = NSColor.clear.cgColor
        surroundFillView.layer?.backgroundColor = theme.backgroundNSColor
            .withAlphaComponent(CGFloat(clamped)).cgColor
        header.applyTheme(theme)
        approvalBanner.configure(requests: pendingPermissions, theme: theme)
        sandboxPromptBanner.configure(descriptor: sandboxBanner, theme: theme)
        loadingOverlay.applyTheme(theme)
        findBar.applyTheme(theme)
        jumpToBottomGlass.tintColor = theme.sidebarBackgroundNSColor.withAlphaComponent(theme.isDark ? 0.72 : 0.88)
        jumpToBottomButton.contentTintColor = theme.foregroundNSColor.withAlphaComponent(0.92)
        jumpToBottomButton.attributedTitle = NSAttributedString(
            string: jumpToBottomButton.title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: theme.foregroundNSColor.withAlphaComponent(0.92),
            ]
        )
        updateBorderAppearance()
        updateSurroundMask()
    }

    func setPendingPermissions(_ requests: [PermissionRequest]) {
        pendingPermissions = requests
        let changed = approvalBanner.configure(requests: requests, theme: theme)
        if changed {
            layOutChildren()
        }
    }

    func setSandboxBanner(_ descriptor: PaneSandboxBannerDescriptor?) {
        sandboxBanner = descriptor
        let changed = sandboxPromptBanner.configure(descriptor: descriptor, theme: theme)
        if changed {
            layOutChildren()
        }
    }

    func setContentPadding(_ padding: CGFloat) {
        let clamped = max(0, padding)
        guard contentPadding != clamped else { return }
        contentPadding = clamped
        header.setHorizontalPadding(clamped + 4)
        layOutChildren()
    }

    func setHeaderVisible(_ visible: Bool) {
        guard headerVisible != visible else { return }
        headerVisible = visible
        header.isHidden = !visible
        layOutChildren()
    }

    func setAnimationStyle(_ style: AimAnimationStyle) {
        animationStyle = style
    }

    func setRemote(_ isRemote: Bool) {
        guard isRemoteState != isRemote else { return }
        isRemoteState = isRemote
        updateBorderAppearance(animated: window != nil && animationStyle.isEnabled)
    }

    func setPending(_ isPending: Bool, hostName: String?) {
        let changed = isPendingCardState != isPending
        isPendingCardState = isPending
        terminalView?.isHidden = isPending
        if changed {
            updateSurroundMask()
        }
        loadingOverlay.setPending(isPending, hostName: hostName, animated: window != nil && animationStyle.isEnabled)
    }

    func setFocused(_ focused: Bool, showRing: Bool) {
        let changed = isFocusedState != focused || showRingState != showRing
        isFocusedState = focused
        showRingState = showRing
        header.setEmphasized(!showRing || focused, showFocusBar: isRemoteState && focused && !showRing)
        updateBorderAppearance(animated: changed && window != nil && animationStyle.isEnabled)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layOutChildren()
    }

    private func updateBorderAppearance(animated: Bool = false) {
        let targetWidth: CGFloat
        let targetColor: CGColor
        if isRemoteState {
            let remoteAccent = PaneHeaderView.remoteAccentColor
            if showRingState && isFocusedState {
                targetWidth = 1.5
                targetColor = remoteAccent.withAlphaComponent(0.88).cgColor
            } else if isFocusedState {
                targetWidth = 1.25
                targetColor = remoteAccent.withAlphaComponent(0.50).cgColor
            } else {
                targetWidth = 1.0
                targetColor = remoteAccent.withAlphaComponent(0.24).cgColor
            }
        } else {
            targetWidth = (showRingState && isFocusedState) ? 1.5 : 1.0
            targetColor = (showRingState && isFocusedState)
                ? theme.focusRingColor.cgColor
                : theme.cardBorderColor.cgColor
        }

        if animated, let containerLayer = contentContainer.layer {
            let duration = 0.14 * animationStyle.durationMultiplier
            let colorAnim = CABasicAnimation(keyPath: "borderColor")
            colorAnim.fromValue = containerLayer.borderColor
            colorAnim.toValue = targetColor
            colorAnim.duration = duration
            colorAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            containerLayer.add(colorAnim, forKey: "borderColor")

            let widthAnim = CABasicAnimation(keyPath: "borderWidth")
            widthAnim.fromValue = containerLayer.borderWidth
            widthAnim.toValue = targetWidth
            widthAnim.duration = duration
            widthAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            containerLayer.add(widthAnim, forKey: "borderWidth")
        }
        contentContainer.layer?.borderWidth = targetWidth
        contentContainer.layer?.borderColor = targetColor
    }

    private func layOutChildren() {
        contentContainer.frame = bounds
        surroundFillView.frame = bounds
        let nextShadowPath = PaneLayoutView.safeRoundedRectPath(
            in: bounds,
            cornerRadius: Self.cornerRadius
        )
        if let nextShadowPath,
           NSAnimationContext.current.allowsImplicitAnimation,
           NSAnimationContext.current.duration > 0,
           let layer,
           let oldShadowPath = layer.shadowPath
        {
            let anim = CABasicAnimation(keyPath: "shadowPath")
            anim.fromValue = oldShadowPath
            anim.toValue = nextShadowPath
            anim.duration = NSAnimationContext.current.duration
            anim.timingFunction = NSAnimationContext.current.timingFunction
            layer.add(anim, forKey: "shadowPath")
        }
        layer?.shadowPath = nextShadowPath

        let headerHeight = headerVisible ? min(PaneHeaderView.height, bounds.height) : 0
        header.frame = NSRect(
            x: 0,
            y: bounds.height - headerHeight,
            width: bounds.width,
            height: headerHeight
        )
        let availableBelowHeader = max(0, bounds.height - headerHeight)
        let bannerHeight: CGFloat
        if approvalBanner.hasPendingRequest && availableBelowHeader > 120 {
            approvalBanner.isHidden = false
            bannerHeight = PaneApprovalBannerDescriptor.resolvedBannerHeight(
                preferred: approvalBanner.preferredHeight(forWidth: bounds.width),
                availableBelowHeader: availableBelowHeader
            )
            approvalBanner.frame = NSRect(
                x: 0,
                y: bounds.height - headerHeight - bannerHeight,
                width: bounds.width,
                height: bannerHeight
            )
            sandboxPromptBanner.isHidden = true
            sandboxPromptBanner.frame = .zero
        } else if sandboxPromptBanner.hasPrompt && availableBelowHeader > 120 {
            sandboxPromptBanner.isHidden = false
            bannerHeight = PaneApprovalBannerDescriptor.resolvedBannerHeight(
                preferred: sandboxPromptBanner.preferredHeight(forWidth: bounds.width),
                availableBelowHeader: availableBelowHeader
            )
            approvalBanner.isHidden = true
            approvalBanner.frame = .zero
            sandboxPromptBanner.frame = NSRect(
                x: 0,
                y: bounds.height - headerHeight - bannerHeight,
                width: bounds.width,
                height: bannerHeight
            )
        } else {
            bannerHeight = 0
            approvalBanner.isHidden = true
            approvalBanner.frame = .zero
            sandboxPromptBanner.isHidden = true
            sandboxPromptBanner.frame = .zero
        }
        let topChromeHeight = headerHeight + bannerHeight
        let padX = min(contentPadding, bounds.width / 4)
        let padBottom = min(contentPadding, max(0, bounds.height - topChromeHeight) / 4)
        let padTop: CGFloat = (headerVisible || bannerHeight > 0) ? min(4, contentPadding / 2) : padBottom
        let terminalHeight = max(0, bounds.height - topChromeHeight - padBottom - padTop)
        terminalView?.frame = NSRect(
            x: padX,
            y: padBottom,
            width: max(0, bounds.width - padX * 2),
            height: terminalHeight
        )
        loadingOverlay.frame = NSRect(
            x: 0,
            y: 0,
            width: bounds.width,
            height: max(0, bounds.height - topChromeHeight)
        )
        layOutFloatingOverlays()
        updateSurroundMask()
    }

    private func layOutFloatingOverlays() {
        let headerHeight = headerVisible ? min(PaneHeaderView.height, bounds.height) : 0
        let bannerHeight = max(approvalBanner.frame.height, sandboxPromptBanner.frame.height)
        let topChromeHeight = headerHeight + bannerHeight

        let horizontalMargin = min(10, bounds.width / 8)
        let availableFindWidth = max(0, bounds.width - horizontalMargin * 2)
        let findWidth = min(338, availableFindWidth)
        let findHeight: CGFloat = 32
        findBar.frame = NSRect(
            x: max(horizontalMargin, bounds.width - findWidth - horizontalMargin),
            y: max(10, bounds.height - topChromeHeight - findHeight - 8),
            width: findWidth,
            height: findHeight
        )

        if !jumpToBottomGlass.isHidden {
            let pillSize = jumpToBottomButton.fittingSize
            let pillWidth = pillSize.width + 20
            let pillHeight: CGFloat = 26
            jumpToBottomGlass.frame = NSRect(
                x: max(10, bounds.width - pillWidth - 12),
                y: max(10, contentPadding + 8),
                width: pillWidth,
                height: pillHeight
            )
        }
    }

    private func updateSurroundMask() {
        guard !bounds.isNull, !bounds.isEmpty, bounds.width > 0, bounds.height > 0 else {
            surroundMask.frame = .zero
            surroundMask.path = nil
            return
        }
        let path = CGMutablePath()
        path.addRect(bounds)
        if backgroundOpacity < 0.999, !isPendingCardState,
           let terminalFrame = terminalView?.frame,
           terminalFrame.width > 0, terminalFrame.height > 0
        {
            // Punch out the terminal Metal layer area so surroundFillView fills
            // only the header + padding ring at `backgroundOpacity` without
            // double-blending behind the premultiplied Metal layer.
            path.addRect(terminalFrame)
        }
        if NSAnimationContext.current.allowsImplicitAnimation,
           NSAnimationContext.current.duration > 0,
           let oldPath = surroundMask.path
        {
            let pathAnim = CABasicAnimation(keyPath: "path")
            pathAnim.fromValue = oldPath
            pathAnim.toValue = path
            pathAnim.duration = NSAnimationContext.current.duration
            pathAnim.timingFunction = NSAnimationContext.current.timingFunction
            surroundMask.add(pathAnim, forKey: "path")
        }
        surroundMask.frame = bounds
        surroundMask.path = path
    }
}

/// Quiet centered macOS 26 Liquid Glass capsule displayed inside an optimistic
/// remote pane while the remote `aimd` spawns the PTY (~50–200 ms).
@MainActor
private final class PaneLoadingOverlayView: NSView {
    private let pillGlass = NSGlassEffectView()
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")
    private var activeTheme: AppTheme = ThemeCatalog.defaultTheme
    private var isPendingState = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
        alphaValue = 0

        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [spinner, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 13, bottom: 7, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        pillGlass.style = .regular
        pillGlass.tintColor = nil
        pillGlass.cornerRadius = 8
        pillGlass.contentView = container
        pillGlass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pillGlass)

        NSLayoutConstraint.activate([
            pillGlass.centerXAnchor.constraint(equalTo: centerXAnchor),
            pillGlass.centerYAnchor.constraint(equalTo: centerYAnchor),
            pillGlass.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
        ])

        applyTheme(activeTheme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PaneLoadingOverlayView is created in code")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func applyTheme(_ theme: AppTheme) {
        activeTheme = theme
        pillGlass.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        pillGlass.tintColor = nil
        label.textColor = theme.foregroundNSColor.withAlphaComponent(0.86)
    }

    func setPending(_ isPending: Bool, hostName: String?, animated: Bool) {
        if let hostName, !hostName.isEmpty {
            label.stringValue = "Connecting to \(hostName)…"
        } else {
            label.stringValue = "Connecting…"
        }
        guard isPendingState != isPending else { return }
        isPendingState = isPending

        if isPending {
            isHidden = false
            spinner.startAnimation(nil)
            if animated {
                alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.14
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    animator().alphaValue = 1
                }
            } else {
                alphaValue = 1
            }
        } else {
            if animated {
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.14
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self, !self.isPendingState else { return }
                        self.spinner.stopAnimation(nil)
                        self.isHidden = true
                    }
                })
            } else {
                spinner.stopAnimation(nil)
                alphaValue = 0
                isHidden = true
            }
        }
    }
}
