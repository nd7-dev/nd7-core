import AppKit

/// How a terminal surface should look. The host supplies it; the engine
/// decides how to honour it.
@MainActor
@objc public protocol Nd7TerminalAppearance: NSObjectProtocol {
    /// The monospaced font to draw cells with.
    var font: NSFont { get }

    /// The default text color.
    var foreground: NSColor { get }

    /// The background color behind the cells.
    var background: NSColor { get }

    /// The cursor's color.
    var cursorColor: NSColor { get }

    /// The color behind selected text.
    var selectionColor: NSColor { get }
}

/// What a terminal surface tells the host. The host forwards most of it to the
/// block's process.
@MainActor
@objc public protocol Nd7TerminalSurfaceDelegate: NSObjectProtocol {
    /// Bytes the user typed or pasted, already encoded for the terminal.
    func surface(_ surface: any Nd7TerminalSurface, didProduceInput data: Data)

    /// The cell grid the surface now shows, after a resize or a font change.
    func surface(_ surface: any Nd7TerminalSurface, didResizeGridToColumns columns: Int, rows: Int)

    /// A new title, from an escape sequence the surface read.
    func surface(_ surface: any Nd7TerminalSurface, didChangeTitle title: String)

    /// The surface rang the bell.
    func surfaceDidRingBell(_ surface: any Nd7TerminalSurface)

    /// The surface asks the host to put text on the clipboard.
    func surface(_ surface: any Nd7TerminalSurface, didRequestClipboardWrite text: String)

    /// The surface asks the host to read the clipboard, as OSC 52 allows.
    /// The host returns nil to refuse, which is what it does by default.
    func surfaceDidRequestClipboardRead(_ surface: any Nd7TerminalSurface) -> String?

    /// The user clicked a link in the surface.
    func surface(_ surface: any Nd7TerminalSurface, didClickLink url: URL)
}

/// One live terminal view, drawn by whichever engine made it.
@MainActor
@objc public protocol Nd7TerminalSurface: NSObjectProtocol {
    /// The view the host puts in the block's pane.
    var view: NSView { get }

    /// Where the surface sends input, resizes and the rest. Held weakly: the
    /// host owns the delegate.
    weak var delegate: (any Nd7TerminalSurfaceDelegate)? { get set }

    /// Hands the surface terminal output to parse and draw.
    func feed(_ vtBytes: Data)

    /// Tells the surface its new size, in pixels, and the screen's backing scale.
    func resize(pixelSize: CGSize, scale: CGFloat)

    /// Tells the surface whether its pane holds the focus.
    func setFocus(_ focused: Bool)

    /// Applies a new look to the surface.
    func applyAppearance(_ appearance: any Nd7TerminalAppearance)
}

/// Makes terminal surfaces. Each engine is one renderer the user can pick.
@MainActor
@objc public protocol Nd7TerminalEngine: NSObjectProtocol {
    /// The engine's id, such as `nd7.stub`.
    var engineID: String { get }

    /// The engine's name as people see it.
    var displayName: String { get }

    /// Makes a surface for one block.
    func makeSurface(for context: any Nd7BlockContext) -> any Nd7TerminalSurface
}
