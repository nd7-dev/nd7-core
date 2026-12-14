import AppKit

/// What the host knows about one block, handed to a plugin when it builds the
/// block's content.
///
/// Plugin bundles are compiled on their own, so every type that crosses the
/// boundary is an `@objc` protocol or a Foundation or AppKit type.
@MainActor
@objc public protocol Nd7BlockContext: NSObjectProtocol {
    /// The block's immutable id, such as `block:<uuid>`.
    var blockID: String { get }

    /// The id of the session the block belongs to.
    var sessionID: String { get }

    /// The id of the window the block sits in.
    var windowID: String { get }

    /// The flavor the block asked for, such as `nd7.terminal`.
    var flavor: String { get }

    /// The block's current label.
    var title: String { get }

    /// The block's working directory.
    var workingDirectory: String { get }
}

/// One live block view, owned by the plugin that made it.
@MainActor
@objc public protocol Nd7BlockContent: NSObjectProtocol {
    /// The view the host puts in the block's pane.
    var view: NSView { get }

    /// Tells the content whether its pane holds the focus.
    func setFocused(_ focused: Bool)

    /// Tells the content its pane's new size, in pixels, and the screen's
    /// backing scale.
    func didResize(toPixelSize pixelSize: CGSize, scale: CGFloat)

    /// Tells the content its block is closing, so it can let go of what it owns.
    func willClose()
}

/// Builds the content for one block flavor.
@MainActor
@objc public protocol Nd7BlockPlugin: NSObjectProtocol {
    /// The flavor this plugin serves, such as `nd7.approvals`.
    var flavor: String { get }

    /// The flavor's name as people see it.
    var displayName: String { get }

    /// Makes the content for one block.
    func makeContent(for context: any Nd7BlockContext) -> any Nd7BlockContent
}
