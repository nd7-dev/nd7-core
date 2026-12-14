import AppKit

/// How a terminal surface should look. The shell supplies it; the engine
/// decides how to honour it.
public struct TerminalAppearance {
    /// The monospaced font to draw cells with.
    public var font: NSFont

    /// The default text color.
    public var foreground: NSColor

    /// The background color behind the cells.
    public var background: NSColor

    /// The cursor's color.
    public var cursorColor: NSColor

    /// The color behind selected text.
    public var selectionColor: NSColor

    public init(
        font: NSFont,
        foreground: NSColor,
        background: NSColor,
        cursorColor: NSColor,
        selectionColor: NSColor
    ) {
        self.font = font
        self.foreground = foreground
        self.background = background
        self.cursorColor = cursorColor
        self.selectionColor = selectionColor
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
}

/// Makes a terminal surface for a block. The app is built with one engine and
/// hands the shell its factory.
@MainActor
public protocol TerminalSurfaceFactory: AnyObject {
    /// Makes the surface for one block.
    func makeSurface(blockID: String, workingDirectory: String) -> any TerminalSurface
}
