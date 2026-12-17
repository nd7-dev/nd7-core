import AppKit

/// Click-through, auto-dismissing macOS 26 Liquid Glass (`NSGlassEffectView`)
/// HUD notification card anchored bottom-center of the workspace pane area for
/// crisp feedback on uploads, sandboxing, config reload, copy path, and daemon actions.
@MainActor
final class ToastHUDView: NSView {
    private let glass = NSGlassEffectView()
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var activeTheme: AppTheme = ThemeCatalog.defaultTheme
    private var lastSymbol: String = ""
    private var lastMessage: String = ""
    private var dismissTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        alphaValue = 0
        isHidden = true

        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingMiddle

        let stack = NSStackView(views: [iconView, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6.5
        stack.edgeInsets = NSEdgeInsets(top: 6.5, left: 10, bottom: 6.5, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        // Standard macOS 26 Liquid Glass: untinted `.regular` style lets the
        // system render native refraction, specular rim, and elevation shadow.
        glass.style = .regular
        glass.tintColor = nil
        glass.cornerRadius = 7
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
        glass.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        glass.tintColor = nil
        applyAttributedMessage(lastMessage)
        applyIconTint(for: lastSymbol)
    }

    private func applyAttributedMessage(_ message: String) {
        let fg = activeTheme.foregroundNSColor
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let attributed = NSMutableAttributedString(
            string: message,
            attributes: [.font: font, .foregroundColor: fg.withAlphaComponent(0.90)]
        )
        if let arrowRange = message.range(of: " → ") {
            let nsRange = NSRange(arrowRange.lowerBound..<message.endIndex, in: message)
            attributed.addAttribute(
                .foregroundColor,
                value: fg.withAlphaComponent(0.52),
                range: nsRange
            )
        }
        label.attributedStringValue = attributed
    }

    private func applyIconTint(for symbol: String) {
        if symbol.contains("checkmark") {
            iconView.contentTintColor = NSColor(srgbRed: 0.22, green: 0.80, blue: 0.42, alpha: 1.0)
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
        lastMessage = message
        iconView.image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: message
        )?.withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        applyIconTint(for: symbol)
        applyAttributedMessage(message)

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
