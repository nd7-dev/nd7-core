import AppKit
import Testing

import Nd7PluginKit

@MainActor
private final class FakeBlockContent: NSObject, Nd7BlockContent {
    let view = NSView()
    func setFocused(_ focused: Bool) {}
    func didResize(toPixelSize pixelSize: CGSize, scale: CGFloat) {}
    func willClose() {}
}

@MainActor
private final class FakeBlockPlugin: NSObject, Nd7BlockPlugin {
    let flavor: String
    let displayName = "Fake Block"

    init(flavor: String) {
        self.flavor = flavor
    }

    func makeContent(for context: any Nd7BlockContext) -> any Nd7BlockContent {
        FakeBlockContent()
    }
}

@MainActor
private final class FakeTerminalSurface: NSObject, Nd7TerminalSurface {
    let view = NSView()
    weak var delegate: (any Nd7TerminalSurfaceDelegate)?
    func feed(_ vtBytes: Data) {}
    func resize(pixelSize: CGSize, scale: CGFloat) {}
    func setFocus(_ focused: Bool) {}
    func applyAppearance(_ appearance: any Nd7TerminalAppearance) {}
}

@MainActor
private final class FakeTerminalEngine: NSObject, Nd7TerminalEngine {
    let engineID: String
    let displayName = "Fake Engine"

    init(engineID: String) {
        self.engineID = engineID
    }

    func makeSurface(for context: any Nd7BlockContext) -> any Nd7TerminalSurface {
        FakeTerminalSurface()
    }
}

@MainActor
struct PluginRegistryTests {
    @Test func findsABlockPluginByItsFlavor() throws {
        let registry = BlockPluginRegistry()
        let plugin = FakeBlockPlugin(flavor: "nd7.terminal")

        try registry.registerBlockPlugin(plugin)

        #expect(registry.plugin(for: "nd7.terminal") === plugin)
        #expect(registry.plugin(for: "nd7.audit") == nil)
    }

    @Test func keepsTheFirstPluginRegisteredForAFlavor() throws {
        let registry = BlockPluginRegistry()
        let first = FakeBlockPlugin(flavor: "nd7.terminal")
        try registry.registerBlockPlugin(first)

        #expect(throws: Nd7PluginRegistryError.duplicateFlavor("nd7.terminal")) {
            try registry.registerBlockPlugin(FakeBlockPlugin(flavor: "nd7.terminal"))
        }
        #expect(registry.plugin(for: "nd7.terminal") === first)
    }

    @Test func keepsTheFirstEngineRegisteredForAnID() throws {
        let registry = BlockPluginRegistry()
        let first = FakeTerminalEngine(engineID: "nd7.stub")
        try registry.registerTerminalEngine(first)

        #expect(throws: Nd7PluginRegistryError.duplicateEngineID("nd7.stub")) {
            try registry.registerTerminalEngine(FakeTerminalEngine(engineID: "nd7.stub"))
        }
        #expect(registry.activeTerminalEngine === first)
    }

    @Test func makesTheFirstEngineActive() throws {
        let registry = BlockPluginRegistry()
        #expect(registry.activeTerminalEngineID == nil)
        #expect(registry.activeTerminalEngine == nil)

        let stub = FakeTerminalEngine(engineID: "nd7.stub")
        try registry.registerTerminalEngine(stub)
        try registry.registerTerminalEngine(FakeTerminalEngine(engineID: "nd7.render"))

        #expect(registry.activeTerminalEngineID == "nd7.stub")
        #expect(registry.activeTerminalEngine === stub)
    }

    @Test func switchesTheActiveEngineAndSaysSo() throws {
        let registry = BlockPluginRegistry()
        let render = FakeTerminalEngine(engineID: "nd7.render")
        try registry.registerTerminalEngine(FakeTerminalEngine(engineID: "nd7.stub"))
        try registry.registerTerminalEngine(render)

        var changes = 0
        registry.onTerminalEngineChange = { changes += 1 }

        try registry.setActiveTerminalEngineID("nd7.render")

        #expect(registry.activeTerminalEngineID == "nd7.render")
        #expect(registry.activeTerminalEngine === render)
        #expect(changes == 1)
    }

    @Test func refusesAnUnknownEngineID() throws {
        let registry = BlockPluginRegistry()
        let stub = FakeTerminalEngine(engineID: "nd7.stub")
        try registry.registerTerminalEngine(stub)

        var changes = 0
        registry.onTerminalEngineChange = { changes += 1 }

        #expect(throws: Nd7PluginRegistryError.unknownEngineID("ghostty")) {
            try registry.setActiveTerminalEngineID("ghostty")
        }
        #expect(registry.activeTerminalEngine === stub)
        #expect(changes == 0)
    }
}
