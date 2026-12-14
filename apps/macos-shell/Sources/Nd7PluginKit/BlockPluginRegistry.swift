import Foundation

/// What a registry refuses to do.
public enum Nd7PluginRegistryError: Error, Equatable {
    /// Another plugin already serves this block flavor.
    case duplicateFlavor(String)

    /// Another engine already uses this id.
    case duplicateEngineID(String)

    /// No engine was registered under this id.
    case unknownEngineID(String)
}

/// Everything the host can draw a block with: the block plugins by flavor and
/// the terminal engines by id.
///
/// The registry stays on the host side and never crosses the plugin boundary.
/// Built-ins are registered first, so a bundle cannot take a flavor or an
/// engine id the app already serves.
@MainActor
public final class BlockPluginRegistry: NSObject, Nd7PluginRegistrar {
    private var blockPlugins: [String: any Nd7BlockPlugin] = [:]
    private var terminalEngines: [String: any Nd7TerminalEngine] = [:]

    /// The engine new terminal surfaces come from. The first engine registered
    /// becomes the active one.
    public private(set) var activeTerminalEngineID: String?

    /// Called when the active terminal engine changes, so the shell can rebuild
    /// its terminal views.
    public var onTerminalEngineChange: (() -> Void)?

    public func registerBlockPlugin(_ plugin: any Nd7BlockPlugin) throws {
        let flavor = plugin.flavor
        guard blockPlugins[flavor] == nil else {
            throw Nd7PluginRegistryError.duplicateFlavor(flavor)
        }
        blockPlugins[flavor] = plugin
    }

    public func registerTerminalEngine(_ engine: any Nd7TerminalEngine) throws {
        let engineID = engine.engineID
        guard terminalEngines[engineID] == nil else {
            throw Nd7PluginRegistryError.duplicateEngineID(engineID)
        }
        terminalEngines[engineID] = engine
        if activeTerminalEngineID == nil {
            activeTerminalEngineID = engineID
        }
    }

    /// The plugin serving a block flavor, or nil when nothing serves it.
    public func plugin(for flavor: String) -> (any Nd7BlockPlugin)? {
        blockPlugins[flavor]
    }

    /// The engine new terminal surfaces come from.
    public var activeTerminalEngine: (any Nd7TerminalEngine)? {
        activeTerminalEngineID.flatMap { terminalEngines[$0] }
    }

    /// Switches the active terminal engine. Throws, and changes nothing, when
    /// no engine holds that id.
    public func setActiveTerminalEngineID(_ engineID: String) throws {
        guard terminalEngines[engineID] != nil else {
            throw Nd7PluginRegistryError.unknownEngineID(engineID)
        }
        guard engineID != activeTerminalEngineID else { return }
        activeTerminalEngineID = engineID
        onTerminalEngineChange?()
    }
}
