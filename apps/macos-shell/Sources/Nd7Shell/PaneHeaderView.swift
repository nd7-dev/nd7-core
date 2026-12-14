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

/// The two honest sandbox states while blocks run allow-all (ADR-0013).
public func sandboxBadge(sandboxed: Bool) -> SandboxBadgeContent {
    if sandboxed {
        SandboxBadgeContent(
            title: "allow-all (sandboxed)",
            symbol: "shield.lefthalf.filled",
            isWarning: false
        )
    } else {
        SandboxBadgeContent(
            title: "unsandboxed (--no-sandbox)",
            symbol: "exclamationmark.triangle.fill",
            isWarning: true
        )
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
    public static let height: CGFloat = 26

    public var onClick: (() -> Void)?
    public var onSplit: ((SplitAxis) -> Void)?
    public var onToggleZoom: (() -> Void)?
    public var onClose: (() -> Void)?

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

    private var activeTheme: AppTheme = ThemeCatalog.defaultTheme
    private var emphasized = true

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

    /// Updates the header from the block model and window state.
    public func configure(block: Block, isSandboxed: Bool, isZoomed: Bool) {
        let icon = sidebarIcon(for: block.program)
        iconView.image = NSImage(
            systemSymbolName: icon.symbol,
            accessibilityDescription: block.program.rawValue
        )?.withSymbolConfiguration(.init(pointSize: 11, weight: .medium))

        titleField.stringValue = block.label
        directoryField.stringValue = abbreviateHomePath(block.workingDirectory)

        if let exited = exitedBadgeTitle(for: block.activity) {
            exitedBadge.stringValue = " \(exited) "
            exitedBadge.isHidden = false
        } else {
            exitedBadge.isHidden = true
        }

        let badge = sandboxBadge(sandboxed: isSandboxed)
        badgeLabel.stringValue = badge.title
        badgeIcon.image = NSImage(
            systemSymbolName: badge.symbol,
            accessibilityDescription: badge.title
        )?.withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))

        let accent = badge.isWarning ? NSColor.systemOrange : NSColor.secondaryLabelColor
        badgeIcon.contentTintColor = accent
        badgeLabel.textColor = badge.isWarning ? NSColor.systemOrange : NSColor.secondaryLabelColor
        badgeGlass.tintColor = badge.isWarning
            ? NSColor.systemOrange.withAlphaComponent(0.18)
            : NSColor.white.withAlphaComponent(0.06)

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
            window?.performZoom(nil)
        }
    }

    func setEmphasized(_ emphasized: Bool) {
        self.emphasized = emphasized
        updateForegroundColors()
    }

    func applyTheme(_ theme: AppTheme) {
        activeTheme = theme
        layer?.backgroundColor = theme.headerTintColor.cgColor
        hairline.layer?.backgroundColor = theme.headerDividerColor.cgColor
        updateForegroundColors()
    }

    private func updateForegroundColors() {
        let fg = activeTheme.foregroundNSColor
        titleField.textColor = fg.withAlphaComponent(emphasized ? 0.88 : 0.52)
        directoryField.textColor = fg.withAlphaComponent(emphasized ? 0.48 : 0.34)
        iconView.contentTintColor = fg.withAlphaComponent(emphasized ? 0.62 : 0.40)
        let controlTint = fg.withAlphaComponent(0.46)
        splitRightButton.contentTintColor = controlTint
        splitDownButton.contentTintColor = controlTint
        zoomButton.contentTintColor = controlTint
        closeButton.contentTintColor = controlTint
    }

    private func setUpViews() {
        iconView.contentTintColor = .secondaryLabelColor
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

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
        hairline.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        hairline.translatesAutoresizingMaskIntoConstraints = false

        addSubview(leftStack)
        addSubview(rightStack)
        addSubview(hairline)

        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            leftStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -8),

            rightStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            rightStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 1),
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
}

/// One pane card: a rounded container with a hairline border holding the pane
/// header on top and the borrowed terminal surface underneath.
@MainActor
final class PaneCardView: NSView {
    let header = PaneHeaderView()
    private var terminalView: NSView?
    private var theme: AppTheme = ThemeCatalog.defaultTheme
    private var isFocusedState = false
    private var showRingState = false
    private var headerVisible = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        addSubview(header)
        applyTheme(theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PaneCardView is created in code, never from a nib")
    }

    func attachTerminal(_ view: NSView) {
        guard terminalView !== view else { return }
        terminalView?.removeFromSuperview()
        terminalView = view
        addSubview(view)
        layOutChildren()
    }

    func detachTerminal() {
        terminalView?.removeFromSuperview()
        terminalView = nil
    }

    func applyTheme(_ theme: AppTheme) {
        self.theme = theme
        layer?.backgroundColor = theme.backgroundNSColor.cgColor
        header.applyTheme(theme)
        updateBorder()
    }

    func setHeaderVisible(_ visible: Bool) {
        guard headerVisible != visible else { return }
        headerVisible = visible
        header.isHidden = !visible
        layOutChildren()
    }

    func setFocused(_ focused: Bool, showRing: Bool) {
        isFocusedState = focused
        showRingState = showRing
        updateBorder()
        header.setEmphasized(!showRing || focused)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layOutChildren()
    }

    private func updateBorder() {
        if showRingState && isFocusedState {
            layer?.borderWidth = 1.5
            layer?.borderColor = theme.focusRingColor.cgColor
        } else {
            layer?.borderWidth = 1
            layer?.borderColor = theme.cardBorderColor.cgColor
        }
    }

    private func layOutChildren() {
        let headerHeight = headerVisible ? min(PaneHeaderView.height, bounds.height) : 0
        header.frame = NSRect(
            x: 0,
            y: bounds.height - headerHeight,
            width: bounds.width,
            height: headerHeight
        )
        terminalView?.frame = NSRect(
            x: 0,
            y: 0,
            width: bounds.width,
            height: max(0, bounds.height - headerHeight)
        )
    }
}
