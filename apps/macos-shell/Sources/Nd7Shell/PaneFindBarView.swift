import AppKit

/// Floating Liquid Glass Terminal Find bar (`⌘F`, `⌘G`, `⇧⌘G`, `⎋`) overlaid
/// top-right inside a `PaneCardView`.
@MainActor
final class PaneFindBarView: NSView, NSTextFieldDelegate {
    var onQueryChanged: ((String, Bool) -> Void)?
    var onStep: ((Bool) -> Void)?
    var onClose: (() -> Void)?

    private let glass = NSGlassEffectView()
    private let searchField = NSTextField(string: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let caseButton = NSButton()
    private let prevButton = NSButton()
    private let nextButton = NSButton()
    private let closeButton = NSButton()
    private var caseSensitive = false
    private var theme: AppTheme = ThemeCatalog.defaultTheme

    var currentQuery: String { searchField.stringValue }
    var isCaseSensitive: Bool { caseSensitive }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
        setUpViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PaneFindBarView is created in code, never from a nib")
    }

    func applyTheme(_ theme: AppTheme) {
        self.theme = theme
        glass.tintColor = theme.sidebarBackgroundNSColor.withAlphaComponent(theme.isDark ? 0.72 : 0.85)
        searchField.textColor = theme.foregroundNSColor
        countLabel.textColor = theme.foregroundNSColor.withAlphaComponent(0.58)
        let tint = theme.foregroundNSColor.withAlphaComponent(0.70)
        prevButton.contentTintColor = tint
        nextButton.contentTintColor = tint
        closeButton.contentTintColor = tint
        updateCaseButtonAppearance()
    }

    func open(initialQuery: String? = nil) {
        isHidden = false
        if let initialQuery {
            searchField.stringValue = initialQuery
        }
        window?.makeFirstResponder(searchField)
        searchField.currentEditor()?.selectAll(nil)
        if !searchField.stringValue.isEmpty {
            onQueryChanged?(searchField.stringValue, caseSensitive)
        }
    }

    func dismiss() {
        isHidden = true
        onClose?()
    }

    func updateMatchCount(total: Int, current: Int) {
        if searchField.stringValue.isEmpty {
            countLabel.stringValue = ""
        } else if total == 0 {
            countLabel.stringValue = "0/0"
            countLabel.textColor = .systemOrange
        } else {
            countLabel.stringValue = "\(current)/\(total)"
            countLabel.textColor = theme.foregroundNSColor.withAlphaComponent(0.65)
        }
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        onQueryChanged?(searchField.stringValue, caseSensitive)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            dismiss()
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
            onStep?(!shift)
            return true
        }
        return false
    }

    // MARK: - Layout

    private func setUpViews() {
        searchField.placeholderString = "Find in terminal…"
        searchField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.cell?.wraps = false
        searchField.cell?.isScrollable = true
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        countLabel.alignment = .right
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        caseButton.title = "Aa"
        caseButton.font = .systemFont(ofSize: 11, weight: .semibold)
        caseButton.bezelStyle = .accessoryBarAction
        caseButton.isBordered = false
        caseButton.wantsLayer = true
        caseButton.layer?.cornerRadius = 4
        caseButton.toolTip = "Match Case"
        caseButton.target = self
        caseButton.action = #selector(toggleCasePressed)
        caseButton.translatesAutoresizingMaskIntoConstraints = false
        caseButton.setContentHuggingPriority(.required, for: .horizontal)
        caseButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        configureSymbolButton(prevButton, symbol: "chevron.up", tip: "Previous Match (⇧⌘G)", action: #selector(prevPressed))
        configureSymbolButton(nextButton, symbol: "chevron.down", tip: "Next Match (⌘G)", action: #selector(nextPressed))
        configureSymbolButton(closeButton, symbol: "xmark", tip: "Close Find (⎋)", action: #selector(closePressed))

        let stack = NSStackView(views: [
            searchField, countLabel, caseButton, prevButton, nextButton, closeButton,
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let preferredSearchWidth = searchField.widthAnchor.constraint(equalToConstant: 165)
        preferredSearchWidth.priority = .init(500)
        let minSearchWidth = searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 60)
        minSearchWidth.priority = .defaultHigh
        let minCountWidth = countLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 36)
        minCountWidth.priority = .defaultHigh

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            preferredSearchWidth,
            minSearchWidth,
            minCountWidth,
            caseButton.widthAnchor.constraint(equalToConstant: 24),
            caseButton.heightAnchor.constraint(equalToConstant: 20),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        glass.cornerRadius = 9
        glass.contentView = container
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)

        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        updateCaseButtonAppearance()
    }

    private func configureSymbolButton(
        _ button: NSButton,
        symbol: String,
        tip: String,
        action: Selector
    ) {
        button.bezelStyle = .accessoryBarAction
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: tip
        )?.withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        button.toolTip = tip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 20),
            button.heightAnchor.constraint(equalToConstant: 20),
        ])
    }

    private func updateCaseButtonAppearance() {
        caseButton.contentTintColor = caseSensitive
            ? theme.focusRingColor
            : theme.foregroundNSColor.withAlphaComponent(0.55)
        caseButton.layer?.backgroundColor = caseSensitive
            ? theme.focusRingColor.withAlphaComponent(0.18).cgColor
            : NSColor.clear.cgColor
    }

    @objc private func toggleCasePressed() {
        caseSensitive.toggle()
        updateCaseButtonAppearance()
        onQueryChanged?(searchField.stringValue, caseSensitive)
    }

    @objc private func prevPressed() { onStep?(false) }
    @objc private func nextPressed() { onStep?(true) }
    @objc private func closePressed() { dismiss() }
}
