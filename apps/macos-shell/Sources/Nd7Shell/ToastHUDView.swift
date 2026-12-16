import AppKit

/// Click-through, auto-dismissing Liquid Glass HUD pill anchored bottom-center
/// of the main window for crisp feedback on keyboard-driven actions (config
/// reload, copy working directory, mute toggle, sandbox respawn, etc.).
@MainActor
final class ToastHUDView: NSView {
    private let glass = NSGlassEffectView()
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var dismissTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        alphaValue = 0
        isHidden = true

        iconView.setContentHuggingPriority(.required, for: .horizontal)
        label.font = .systemFont(ofSize: 12.5, weight: .medium)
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
        label.textColor = theme.foregroundNSColor.withAlphaComponent(0.92)
        iconView.contentTintColor = theme.focusRingColor
        glass.tintColor = theme.sidebarBackgroundNSColor.withAlphaComponent(theme.isDark ? 0.55 : 0.72)
    }

    func show(symbol: String, message: String, duration: TimeInterval = 1.8) {
        dismissTask?.cancel()
        iconView.image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: message
        )?.withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        label.stringValue = message
        isHidden = false

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1.0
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
