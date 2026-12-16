import AppKit

/// Click-through, auto-dismissing macOS 26 Liquid Glass (`NSGlassEffectView`)
/// HUD capsule anchored bottom-center of the workspace pane area for crisp
/// feedback on uploads, config reload, copy path, mute toggle, and daemon actions.
@MainActor
final class ToastHUDView: NSView {
    private let glass = NSGlassEffectView()
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var activeTheme: AppTheme = ThemeCatalog.defaultTheme
    private var lastSymbol: String = ""
    private var dismissTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -4)
        alphaValue = 0
        isHidden = true

        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingMiddle

        let stack = NSStackView(views: [iconView, label])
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

        glass.cornerRadius = 16
        glass.contentView = container
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)

        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ToastHUDView is created in code, never from a nib")
    }

    // Never intercept clicks or steal focus from the terminal.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func applyTheme(_ theme: AppTheme) {
        activeTheme = theme
        label.textColor = theme.foregroundNSColor.withAlphaComponent(0.90)
        // Subtle neutral tint lets native macOS 26 Liquid Glass refraction and
        // specular rim stay crisp across both dark and light themes.
        glass.tintColor = theme.sidebarBackgroundNSColor.withAlphaComponent(theme.isDark ? 0.36 : 0.56)
        layer?.shadowOpacity = theme.isDark ? 0.34 : 0.14
        applyIconTint(for: lastSymbol)
    }

    private func applyIconTint(for symbol: String) {
        if symbol.contains("checkmark") {
            iconView.contentTintColor = NSColor(srgbRed: 0.20, green: 0.78, blue: 0.38, alpha: 1.0)
        } else if symbol.contains("exclamationmark") || symbol.contains("xmark") {
            iconView.contentTintColor = NSColor(srgbRed: 0.95, green: 0.68, blue: 0.24, alpha: 1.0)
        } else if symbol.contains("arrow.up") {
            iconView.contentTintColor = PaneHeaderView.remoteAccentColor
        } else {
            iconView.contentTintColor = activeTheme.foregroundNSColor.withAlphaComponent(0.76)
        }
    }

    func show(symbol: String, message: String, duration: TimeInterval = 1.8) {
        dismissTask?.cancel()
        lastSymbol = symbol
        iconView.image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: message
        )?.withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        applyIconTint(for: symbol)
        label.stringValue = message

        let wasHidden = isHidden || alphaValue < 0.05
        isHidden = false

        if wasHidden {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().alphaValue = 1.0
            }
        } else {
            alphaValue = 1.0
        }

        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled, let self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                self.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    if self?.alphaValue == 0 {
                        self?.isHidden = true
                    }
                }
            })
        }
    }
}
