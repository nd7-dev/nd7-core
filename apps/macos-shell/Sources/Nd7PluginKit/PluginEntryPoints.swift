import Foundation

/// The door a plugin registers through. The host passes one to every plugin,
/// whether it is built in or loaded from a bundle.
@MainActor
@objc public protocol Nd7PluginRegistrar: NSObjectProtocol {
    /// Claims one block flavor. Throws if the flavor is already taken.
    func registerBlockPlugin(_ plugin: any Nd7BlockPlugin) throws

    /// Claims one terminal engine id. Throws if the id is already taken.
    func registerTerminalEngine(_ engine: any Nd7TerminalEngine) throws
}

/// The class a `.nd7plugin` bundle names in its `NSPrincipalClass`. The host
/// makes one instance and asks it to register what the bundle offers.
@MainActor
@objc public protocol Nd7PluginPrincipal: NSObjectProtocol {
    init()

    /// Registers the bundle's block plugins and terminal engines.
    func register(with registrar: any Nd7PluginRegistrar)
}
