import AppKit
import SwiftUI

/// AppKit-backed single-line `NSTextField` wrapper that reliably steals
/// `NSWindow.firstResponder` from the Metal terminal surface across every
/// trigger path (keyboard shortcuts, clicking palette rows, double-clicking
/// sidebar rows, and dismissing right-click context menus).
struct FocusableTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let font: NSFont
    let textColor: NSColor
    let focusToken: Int
    let selectAllOnFocus: Bool
    let interceptArrows: Bool
    let commitOnBlur: Bool
    let onMoveUp: (() -> Void)?
    let onMoveDown: (() -> Void)?
    let onSubmit: () -> Void
    let onEscape: () -> Void
    let onBlur: (() -> Void)?

    init(
        text: Binding<String>,
        placeholder: String,
        font: NSFont,
        textColor: NSColor,
        focusToken: Int = 0,
        selectAllOnFocus: Bool = false,
        interceptArrows: Bool = false,
        commitOnBlur: Bool = false,
        onMoveUp: (() -> Void)? = nil,
        onMoveDown: (() -> Void)? = nil,
        onSubmit: @escaping () -> Void,
        onEscape: @escaping () -> Void,
        onBlur: (() -> Void)? = nil
    ) {
        self._text = text
        self.placeholder = placeholder
        self.font = font
        self.textColor = textColor
        self.focusToken = focusToken
        self.selectAllOnFocus = selectAllOnFocus
        self.interceptArrows = interceptArrows
        self.commitOnBlur = commitOnBlur
        self.onMoveUp = onMoveUp
        self.onMoveDown = onMoveDown
        self.onSubmit = onSubmit
        self.onEscape = onEscape
        self.onBlur = onBlur
    }

    final class HostingTextField: NSTextField {
        var onAttachToWindow: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                onAttachToWindow?()
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: FocusableTextField
        var lastHandledFocusToken: Int = -1
        var hasEverFocused = false
        var didComplete = false
        var focusClaimedAt: CFAbsoluteTime = 0

        init(_ parent: FocusableTextField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            hasEverFocused = true
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            hasEverFocused = true
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard parent.commitOnBlur, hasEverFocused, !didComplete else { return }
            // During the initial 220 ms settle window, an AppKit context menu
            // or SwiftUI click dismissal can transiently steal first responder;
            // reclaim focus instead of prematurely committing the rename.
            if CFAbsoluteTimeGetCurrent() - focusClaimedAt < 0.22 {
                if let field = obj.object as? NSTextField {
                    DispatchQueue.main.async { [weak self, weak field] in
                        guard let self, let field, !self.didComplete else { return }
                        self.applyFocus(to: field, selectAll: self.parent.selectAllOnFocus)
                    }
                }
                return
            }
            didComplete = true
            parent.onBlur?()
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                guard parent.interceptArrows, let onMoveUp = parent.onMoveUp else { return false }
                onMoveUp()
                return true
            case #selector(NSResponder.moveDown(_:)):
                guard parent.interceptArrows, let onMoveDown = parent.onMoveDown else { return false }
                onMoveDown()
                return true
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)),
                 #selector(NSResponder.insertLineBreak(_:)):
                didComplete = true
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                didComplete = true
                parent.onEscape()
                return true
            default:
                return false
            }
        }

        /// Claims first responder reliably across SwiftUI layout passes, mouse
        /// clicks on SwiftUI rows, and AppKit context-menu dismissal (which can
        /// restore the previous responder on the next runloop turn).
        func claimFocus(on field: NSTextField, selectAll: Bool) {
            didComplete = false
            focusClaimedAt = CFAbsoluteTimeGetCurrent()
            applyFocus(to: field, selectAll: selectAll, forceSelection: true)
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, let field, !self.didComplete else { return }
                self.applyFocus(to: field, selectAll: selectAll, forceSelection: false)
            }
            for delayMs in [60, 160] {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
                    [weak self, weak field] in
                    guard let self, let field, !self.didComplete, let window = field.window else {
                        return
                    }
                    if window.firstResponder !== field.currentEditor() {
                        self.applyFocus(to: field, selectAll: selectAll, forceSelection: false)
                    }
                }
            }
        }

        private func applyFocus(
            to field: NSTextField,
            selectAll: Bool,
            forceSelection: Bool = false
        ) {
            guard let window = field.window else { return }
            let gainedFocus = window.firstResponder !== field.currentEditor()
            if gainedFocus {
                window.makeFirstResponder(field)
            }
            if let editor = field.currentEditor() {
                hasEverFocused = true
                FocusableTextField.applyTextColor(parent.textColor, to: field)
                if selectAll {
                    if gainedFocus || forceSelection {
                        editor.selectAll(nil)
                    }
                } else {
                    let length = (editor.string as NSString).length
                    let allSelected = length > 0
                        && editor.selectedRange.location == 0
                        && editor.selectedRange.length == length
                    if gainedFocus || forceSelection || allSelected {
                        editor.selectedRange = NSRange(location: length, length: 0)
                    }
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> HostingTextField {
        let field = HostingTextField()
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.stringValue = text
        field.placeholderString = placeholder
        field.font = font
        field.textColor = textColor
        field.onAttachToWindow = { [weak field, weak coordinator = context.coordinator] in
            guard let field, let coordinator else { return }
            coordinator.lastHandledFocusToken = coordinator.parent.focusToken
            coordinator.claimFocus(on: field, selectAll: coordinator.parent.selectAllOnFocus)
        }
        return field
    }

    func updateNSView(_ field: HostingTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text {
            field.stringValue = text
            if let editor = field.currentEditor() as? NSTextView, editor.string != text {
                editor.string = text
                let length = (text as NSString).length
                editor.selectedRange = selectAllOnFocus
                    ? NSRange(location: 0, length: length)
                    : NSRange(location: length, length: 0)
            }
        }
        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
        }
        if field.font != font {
            field.font = font
        }
        Self.applyTextColor(textColor, to: field)

        if context.coordinator.lastHandledFocusToken != focusToken {
            context.coordinator.lastHandledFocusToken = focusToken
            context.coordinator.claimFocus(on: field, selectAll: selectAllOnFocus)
        }
    }

    @MainActor
    static func applyTextColor(_ color: NSColor, to field: NSTextField) {
        field.textColor = color
        guard let editor = field.currentEditor() as? NSTextView else { return }
        if editor.textColor != color {
            editor.textColor = color
        }
        if (editor.typingAttributes[.foregroundColor] as? NSColor) != color {
            var typingAttrs = editor.typingAttributes
            typingAttrs[.foregroundColor] = color
            editor.typingAttributes = typingAttrs
        }
        if editor.insertionPointColor != color {
            editor.insertionPointColor = color
        }
    }
}
