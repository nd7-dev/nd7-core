import AppKit

/// Cursor shape rendered by a terminal surface.
public enum TerminalCursorStyle: String, CaseIterable, Codable, Sendable {
    case block
    case underline
    case bar

    /// DECSCUSR parameter for `CSI Ps SP q`.
    public func decscusrCode(blinking: Bool) -> Int {
        switch self {
        case .block: blinking ? 1 : 2
        case .underline: blinking ? 3 : 4
        case .bar: blinking ? 5 : 6
        }
    }
}

/// Smooth GPU cursor movement animation mode.
public enum TerminalCursorAnimation: String, CaseIterable, Codable, Equatable, Sendable {
    case off
    case glide
    case smear
    case comet

    public var isEnabled: Bool { self != .off }
}

/// How a terminal surface should look. The shell supplies it; the engine
/// decides how to honour it.
public struct TerminalAppearance: Equatable {
    /// The monospaced font to draw cells with.
    public var font: NSFont

    /// Optional explicit font family name passed straight to `nd7-render`
    /// (`nil` or `"SF Mono"` uses default system monospace).
    public var fontFamily: String?

    /// The default text color.
    public var foreground: NSColor

    /// The background color behind the cells.
    public var background: NSColor

    /// The cursor's color.
    public var cursorColor: NSColor

    /// The color behind selected text.
    public var selectionColor: NSColor

    /// Optional 16-color ANSI palette (indices 0...15).
    public var palette: [NSColor]

    /// Cursor shape (`block`, `underline`, or `bar`).
    public var cursorStyle: TerminalCursorStyle

    /// Whether the cursor blinks.
    public var cursorBlink: Bool

    /// Smooth GPU cursor movement animation style (`off`, `glide`, `smear`, `comet`).
    public var cursorAnimation: TerminalCursorAnimation

    /// Smooth cursor settle duration in milliseconds (`20...300`).
    public var cursorAnimationDurationMs: Double

    /// Directional trailing stretch factor (`0.0...1.0`, used by `smear` and `comet`).
    public var cursorTrailLength: Double

    /// Whether 1-cell typing moves animate smoothly (`false` = multi-cell jumps only).
    public var cursorAnimateTyping: Bool

    /// Whether completing a mouse selection copies text automatically.
    public var copyOnSelect: Bool

    /// macOS Option-as-Alt mode (`0`=none, `1`=both, `2`=left, `3`=right).
    public var optionAsAlt: Int32

    /// Whether macOS line/word editing shortcuts (`Cmd+Left/Right/Backspace/ForwardDelete`
    /// and `Opt+Left/Right/Backspace/ForwardDelete`) translate to Emacs sequences.
    public var macosEditingShortcuts: Bool

    /// Whether OpenType programming ligatures (`calt`/`liga`) are enabled.
    public var ligatures: Bool

    /// Default terminal background opacity (`0.0` = transparent .. `1.0` = opaque).
    public var backgroundOpacity: Double

    public init(
        font: NSFont,
        fontFamily: String? = nil,
        foreground: NSColor,
        background: NSColor,
        cursorColor: NSColor,
        selectionColor: NSColor,
        palette: [NSColor] = [],
        cursorStyle: TerminalCursorStyle = .block,
        cursorBlink: Bool = false,
        cursorAnimation: TerminalCursorAnimation = .off,
        cursorAnimationDurationMs: Double = 100.0,
        cursorTrailLength: Double = 0.55,
        cursorAnimateTyping: Bool = true,
        copyOnSelect: Bool = false,
        optionAsAlt: Int32 = 2,
        macosEditingShortcuts: Bool = true,
        ligatures: Bool = true,
        backgroundOpacity: Double = 1.0
    ) {
        self.font = font
        self.fontFamily = fontFamily
        self.foreground = foreground
        self.background = background
        self.cursorColor = cursorColor
        self.selectionColor = selectionColor
        self.palette = palette
        self.cursorStyle = cursorStyle
        self.cursorBlink = cursorBlink
        self.cursorAnimation = cursorAnimation
        self.cursorAnimationDurationMs = cursorAnimationDurationMs.isFinite
            ? min(300.0, max(20.0, cursorAnimationDurationMs))
            : 100.0
        self.cursorTrailLength = cursorTrailLength.isFinite
            ? min(1.0, max(0.0, cursorTrailLength))
            : 0.55
        self.cursorAnimateTyping = cursorAnimateTyping
        self.copyOnSelect = copyOnSelect
        self.optionAsAlt = optionAsAlt
        self.macosEditingShortcuts = macosEditingShortcuts
        self.ligatures = ligatures
        self.backgroundOpacity = backgroundOpacity.isFinite
            ? min(1.0, max(0.0, backgroundOpacity))
            : 1.0
    }

    /// Encodes the appearance's colors and cursor shape as standard xterm OSC
    /// and DECSCUSR sequences (`OSC 10/11/12`, `OSC 4;0..15`, `CSI Ps SP q`).
    public func vtSequence() -> Data {
        var seq = ""
        if let fg = Self.hexString(foreground) {
            seq += "\u{1B}]10;\(fg)\u{1B}\\"
        }
        if let bg = Self.hexString(background) {
            seq += "\u{1B}]11;\(bg)\u{1B}\\"
        }
        if let cur = Self.hexString(cursorColor) {
            seq += "\u{1B}]12;\(cur)\u{1B}\\"
        }
        for (index, color) in palette.prefix(16).enumerated() {
            if let hex = Self.hexString(color) {
                seq += "\u{1B}]4;\(index);\(hex)\u{1B}\\"
            }
        }
        seq += "\u{1B}[\(cursorStyle.decscusrCode(blinking: cursorBlink)) q"
        return Data(seq.utf8)
    }

    private static func hexString(_ color: NSColor) -> String? {
        guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
        let r = Int((min(1, max(0, rgb.redComponent)) * 255).rounded())
        let g = Int((min(1, max(0, rgb.greenComponent)) * 255).rounded())
        let b = Int((min(1, max(0, rgb.blueComponent)) * 255).rounded())
        return String(format: "#%02x%02x%02x", r, g, b)
    }
}

/// What a terminal surface tells the shell. The shell forwards most of it to
/// the block's process.
@MainActor
public protocol TerminalSurfaceDelegate: AnyObject {
    /// Bytes the user typed or pasted, already encoded for the terminal.
    func surface(_ surface: any TerminalSurface, didProduceInput data: Data)

    /// The cell grid the surface now shows, after a resize or a font change.
    func surface(_ surface: any TerminalSurface, didResizeGridToColumns columns: Int, rows: Int)

    /// A new title, from an escape sequence the surface read.
    func surface(_ surface: any TerminalSurface, didChangeTitle title: String)

    /// A new working directory, reported by the shell via OSC 7.
    func surface(_ surface: any TerminalSurface, didChangeWorkingDirectory path: String)

    /// The surface rang the bell.
    func surfaceDidRingBell(_ surface: any TerminalSurface)

    /// The user clicked in the surface. The surface handles the click itself;
    /// it says so because only the shell can move the focus to this pane.
    func surfaceDidReceiveClick(_ surface: any TerminalSurface)

    /// The surface asks the shell to put text on the clipboard.
    func surface(_ surface: any TerminalSurface, didRequestClipboardWrite text: String)

    /// The surface asks the shell to read the clipboard, as OSC 52 allows.
    /// The shell returns nil to refuse, which is what it does by default.
    func surfaceDidRequestClipboardRead(_ surface: any TerminalSurface) -> String?

    /// The user clicked a link in the surface.
    func surface(_ surface: any TerminalSurface, didClickLink url: URL)

    /// The running program emitted a desktop notification (`OSC 9` or `OSC 777`).
    func surface(
        _ surface: any TerminalSurface,
        didReceiveDesktopNotification title: String,
        body: String
    )

    /// Viewport scroll offset above bottom changed (`0` when pinned at bottom).
    func surface(_ surface: any TerminalSurface, didChangeScrollOffset linesAboveBottom: Int)

    /// User Cmd-clicked a URL or detected file path on the surface.
    func surface(_ surface: any TerminalSurface, didRequestOpenLink target: String, isFilePath: Bool)

    /// User right-clicked on the surface while mouse tracking was inactive (or with Shift).
    func surface(
        _ surface: any TerminalSurface,
        contextMenuAt point: NSPoint,
        linkTarget: String?,
        isFilePath: Bool
    ) -> NSMenu?

    /// Remote host alias owning this surface's block, or `nil` when local (`This Mac`).
    func surfaceRemoteHostLabel(_ surface: any TerminalSurface) -> String?

    /// Invoked when the user drops or pastes file(s)/clipboard image(s) onto a remote
    /// surface. Returns `true` when the delegate takes ownership of uploading and
    /// injecting the remote paths asynchronously; `false` falls back to local paste.
    func surface(_ surface: any TerminalSurface, didRequestFileTransfer items: [StagedDropItem]) -> Bool
}

public extension TerminalSurfaceDelegate {
    func surface(_ surface: any TerminalSurface, didChangeWorkingDirectory path: String) {}
    func surface(
        _ surface: any TerminalSurface,
        didReceiveDesktopNotification title: String,
        body: String
    ) {}
    func surface(_ surface: any TerminalSurface, didChangeScrollOffset linesAboveBottom: Int) {}
    func surface(_ surface: any TerminalSurface, didRequestOpenLink target: String, isFilePath: Bool) {}
    func surface(
        _ surface: any TerminalSurface,
        contextMenuAt point: NSPoint,
        linkTarget: String?,
        isFilePath: Bool
    ) -> NSMenu? { nil }
    func surfaceRemoteHostLabel(_ surface: any TerminalSurface) -> String? { nil }
    func surface(_ surface: any TerminalSurface, didRequestFileTransfer items: [StagedDropItem]) -> Bool {
        false
    }
}

/// One live terminal view, drawn by whichever engine the app was built with.
@MainActor
public protocol TerminalSurface: AnyObject {
    /// The view the shell puts in the block's pane.
    var view: NSView { get }

    /// Where the surface sends input, resizes and the rest. Surfaces hold it
    /// weakly: the shell owns the delegate.
    var delegate: (any TerminalSurfaceDelegate)? { get set }

    /// Hands the surface terminal output to parse and draw.
    func feed(_ vtBytes: Data)

    /// Tells the surface its new size, in pixels, and the screen's backing scale.
    func resize(pixelSize: CGSize, scale: CGFloat)

    /// Tells the surface whether its pane holds the focus.
    func setFocus(_ focused: Bool)

    /// Applies a new look to the surface.
    func applyAppearance(_ appearance: TerminalAppearance)

    /// Whether the surface currently has non-empty selected text.
    var hasActiveSelection: Bool { get }

    /// Lines currently scrolled above the bottom of primary scrollback.
    var scrollLinesAboveBottom: Int { get }

    /// Jumps the viewport back to the bottom of scrollback.
    func scrollToBottom()

    /// Searches scrollback + active screen and returns `(total, 1-based current)`.
    @discardableResult
    func search(query: String, caseSensitive: Bool) -> (total: Int, current: Int)

    /// Steps the active search match forward (`true`) or backward (`false`).
    @discardableResult
    func stepSearch(forward: Bool) -> (total: Int, current: Int)

    /// Physical cell pixel size (`(width, height)`), or `nil` for non-pixel surfaces.
    var cellPixelSize: (width: UInt16, height: UInt16)? { get }

    /// Clears active search highlights.
    func clearSearch()

    /// Tears down timers, display links, and observers when the pane closes.
    func invalidate()
}

public extension TerminalSurface {
    var hasActiveSelection: Bool { false }
    var scrollLinesAboveBottom: Int { 0 }
    var cellPixelSize: (width: UInt16, height: UInt16)? { nil }
    func scrollToBottom() {}
    @discardableResult
    func search(query: String, caseSensitive: Bool) -> (total: Int, current: Int) { (0, 0) }
    @discardableResult
    func stepSearch(forward: Bool) -> (total: Int, current: Int) { (0, 0) }
    func clearSearch() {}
    func invalidate() {}
}

/// Makes a terminal surface for a block. The app is built with one engine and
/// hands the shell its factory.
@MainActor
public protocol TerminalSurfaceFactory: AnyObject {
    /// Makes the surface for one block.
    func makeSurface(blockID: String, workingDirectory: String) -> any TerminalSurface
}
