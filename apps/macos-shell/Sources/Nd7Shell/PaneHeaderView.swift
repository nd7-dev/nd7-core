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
    badgeMode: AimConfig.Sandbox.BadgeMode = .sandboxedOnly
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
    public var onOpenSandboxSettings: (() -> Void)?
    public var onDragBegin: (() -> Void)?
    public var onDragMove: ((NSPoint) -> Void)?
    public var onDragEnd: ((NSPoint) -> Void)?
    public var onDragCancel: (() -> Void)?

    /// Enabled by `PaneLayoutView` when the window contains multiple visible
    /// split panes so dragging a pane header swaps it with a sibling pane.
    public var isDraggable: Bool = false

    public var currentTitle: String { titleField.stringValue }
    public var programKind: ProgramKind { currentProgram }

    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let directoryField = NSTextField(labelWithString: "")
    private let exitedBadge = NSTextField(labelWithString: "")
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
    private var emphasized = true
    private var showFocusBar = false
    private var dragOriginInWindow: NSPoint?
    private var isDraggingPane = false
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

    /// Updates the header from the block model and window state.
    public func configure(
        block: Block,
        isSandboxed: Bool,
        isZoomed: Bool,
        canZoom: Bool = true,
        badgeMode: AimConfig.Sandbox.BadgeMode = .sandboxedOnly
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

        var sandbox = block.sandbox
        sandbox.sandboxed = isSandboxed
        currentSandbox = sandbox

        if let badge = sandboxBadge(sandbox: sandbox, badgeMode: badgeMode) {
            badgeGlass.isHidden = false
            badgeLabel.stringValue = badge.title
            badgeIcon.image = NSImage(
                systemSymbolName: badge.symbol,
                accessibilityDescription: badge.title
            )?.withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))

            if sandbox.isEffectivelySandboxed {
                badgeIcon.contentTintColor = .systemGreen
                badgeLabel.textColor = activeTheme.foregroundNSColor.withAlphaComponent(0.78)
                badgeGlass.tintColor = NSColor.systemGreen.withAlphaComponent(0.14)
                badgeGlass.toolTip = sandbox.sandboxed
                    ? "Pane is running inside the ND7 Seatbelt sandbox. Click to change."
                    : "Foreground process is running inside a macOS Seatbelt sandbox. Click to change."
            } else {
                badgeIcon.contentTintColor = .secondaryLabelColor
                badgeLabel.textColor = .secondaryLabelColor
                badgeGlass.tintColor = NSColor.white.withAlphaComponent(0.06)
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

    public override func mouseDown(with event: NSEvent) {
        onClick?()
        if event.clickCount == 2 {
            dragOriginInWindow = nil
            isDraggingPane = false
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
            NSCursor.closedHand.push()
            onDragBegin?()
        }
        onDragMove?(loc)
    }

    public override func mouseUp(with event: NSEvent) {
        if isDraggingPane {
            NSCursor.pop()
            isDraggingPane = false
            dragOriginInWindow = nil
            onDragEnd?(event.locationInWindow)
            return
        }
        dragOriginInWindow = nil
        super.mouseUp(with: event)
    }

    public func cancelActiveDragIfNeeded() {
        guard isDraggingPane || dragOriginInWindow != nil else { return }
        if isDraggingPane {
            NSCursor.pop()
            isDraggingPane = false
            onDragCancel?()
        }
        dragOriginInWindow = nil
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

    func applyTheme(_ theme: AppTheme) {
        activeTheme = theme
        layer?.backgroundColor = theme.headerTintColor.cgColor
        hairline.layer?.backgroundColor = theme.headerDividerColor.cgColor
        focusBar.layer?.backgroundColor = theme.focusRingColor.cgColor
        updateProgramIcon()
        updateForegroundColors()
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

        let rightStack = NSStackView(views: [exitedBadge, badgeGlass, controls])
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

        let toggleTitle = currentSandbox.sandboxed
            ? "Respawn Pane Unsandboxed"
            : "Respawn Pane Sandboxed"
        let toggleItem = NSMenuItem(
            title: toggleTitle,
            action: #selector(toggleSandboxFromMenu),
            keyEquivalent: ""
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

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

    @objc private func toggleSandboxFromMenu() {
        onToggleSandbox?(!currentSandbox.sandboxed)
    }

    @objc private func openSandboxSettingsFromMenu() {
        onOpenSandboxSettings?()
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
    let findBar = PaneFindBarView()
    var onJumpToBottom: (() -> Void)?

    private let contentContainer = NSView()
    private let surroundFillView = NSView()
    private let surroundMask = CAShapeLayer()
    private let jumpToBottomGlass = NSGlassEffectView()
    private let jumpToBottomButton = NSButton()
    private var terminalView: NSView?
    private var pendingPermissions: [PermissionRequest] = []
    private var scrollLinesAboveBottom: Int = 0
    private var theme: AppTheme = ThemeCatalog.defaultTheme
    private var isFocusedState = false
    private var showRingState = false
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

        jumpToBottomGlass.cornerRadius = 13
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
        // Keep findBar and jumpToBottomGlass above the Metal surface.
        contentContainer.addSubview(view, positioned: .below, relativeTo: findBar)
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

    func setFocused(_ focused: Bool, showRing: Bool) {
        let changed = isFocusedState != focused || showRingState != showRing
        isFocusedState = focused
        showRingState = showRing
        header.setEmphasized(!showRing || focused, showFocusBar: false)
        updateBorderAppearance(animated: changed && window != nil && animationStyle.isEnabled)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layOutChildren()
    }

    private func updateBorderAppearance(animated: Bool = false) {
        let targetWidth: CGFloat = (showRingState && isFocusedState) ? 1.5 : 1.0
        let targetColor: CGColor = (showRingState && isFocusedState)
            ? theme.focusRingColor.cgColor
            : theme.cardBorderColor.cgColor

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
        let nextShadowPath = CGPath(
            roundedRect: bounds,
            cornerWidth: Self.cornerRadius,
            cornerHeight: Self.cornerRadius,
            transform: nil
        )
        if NSAnimationContext.current.allowsImplicitAnimation,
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
            bannerHeight = min(
                approvalBanner.preferredHeight(forWidth: bounds.width),
                availableBelowHeader * 0.45
            )
            approvalBanner.frame = NSRect(
                x: 0,
                y: bounds.height - headerHeight - bannerHeight,
                width: bounds.width,
                height: bannerHeight
            )
        } else {
            bannerHeight = 0
            approvalBanner.frame = .zero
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
        layOutFloatingOverlays()
        updateSurroundMask()
    }

    private func layOutFloatingOverlays() {
        let headerHeight = headerVisible ? min(PaneHeaderView.height, bounds.height) : 0
        let bannerHeight = approvalBanner.frame.height
        let topChromeHeight = headerHeight + bannerHeight

        let findWidth = min(338, max(200, bounds.width - 20))
        let findHeight: CGFloat = 32
        findBar.frame = NSRect(
            x: max(10, bounds.width - findWidth - 10),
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
        let path = CGMutablePath()
        path.addRect(bounds)
        if backgroundOpacity < 0.999, let terminalFrame = terminalView?.frame,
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
