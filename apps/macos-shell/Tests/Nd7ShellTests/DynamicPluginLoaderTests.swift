import Foundation
import Testing

import Nd7PluginKit

private func makeTemporaryDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "nd7-plugin-loader-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

/// Writes a `.nd7plugin` bundle that holds nothing but metadata. A nil `info`
/// leaves the Info.plist out.
@discardableResult
private func writeBundle(named name: String, in directory: URL, info: [String: Any]?) throws -> URL {
    let bundleURL = directory.appending(path: "\(name).nd7plugin")
    let contents = bundleURL.appending(path: "Contents")
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    if let info {
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appending(path: "Info.plist"))
    }
    return bundleURL
}

private func validInfo(identifier: String = "com.example.plugin") -> [String: Any] {
    [
        "CFBundleIdentifier": identifier,
        "ND7PluginIdentifier": identifier,
        "ND7PluginAPIVersion": Nd7PluginKit.apiVersion,
        "NSPrincipalClass": "ExamplePrincipal",
    ]
}

private func reason(of result: PluginLoadResult) -> PluginLoadFailure? {
    guard case let .failed(_, reason) = result else { return nil }
    return reason
}

private func bundleName(of result: PluginLoadResult) -> String {
    switch result {
    case let .loaded(_, bundleURL): bundleURL.lastPathComponent
    case let .failed(bundleURL, _): bundleURL.lastPathComponent
    }
}

@MainActor
struct DynamicPluginLoaderTests {
    @Test func reportsABundleWithoutAnInfoPlist() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeBundle(named: "NoPlist", in: root, info: nil)

        let results = DynamicPluginLoader(searchPaths: [root]).loadPlugins(into: BlockPluginRegistry())

        #expect(results.count == 1)
        #expect(reason(of: results[0]) == .missingInfoPlist)
    }

    @Test func reportsAMissingIdentifier() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var info = validInfo()
        info["ND7PluginIdentifier"] = ""
        try writeBundle(named: "NoIdentifier", in: root, info: info)

        let results = DynamicPluginLoader(searchPaths: [root]).loadPlugins(into: BlockPluginRegistry())

        #expect(results.count == 1)
        #expect(reason(of: results[0]) == .missingIdentifier)
    }

    @Test func reportsAnAPIVersionItDoesNotSpeak() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var info = validInfo()
        info["ND7PluginAPIVersion"] = Nd7PluginKit.apiVersion + 1
        try writeBundle(named: "FutureVersion", in: root, info: info)

        let results = DynamicPluginLoader(searchPaths: [root]).loadPlugins(into: BlockPluginRegistry())

        #expect(results.count == 1)
        #expect(reason(of: results[0]) == .unsupportedAPIVersion(found: Nd7PluginKit.apiVersion + 1))
    }

    @Test func reportsAMissingPrincipalClass() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var info = validInfo()
        info["NSPrincipalClass"] = nil
        try writeBundle(named: "NoPrincipal", in: root, info: info)

        let results = DynamicPluginLoader(searchPaths: [root]).loadPlugins(into: BlockPluginRegistry())

        #expect(results.count == 1)
        #expect(reason(of: results[0]) == .missingPrincipalClass)
    }

    @Test func reportsABundleWithSoundMetadataAndNoCode() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeBundle(named: "NoExecutable", in: root, info: validInfo())

        let results = DynamicPluginLoader(searchPaths: [root]).loadPlugins(into: BlockPluginRegistry())

        #expect(results.count == 1)
        #expect(reason(of: results[0]) == .loadFailed)
    }

    @Test func passesOverASearchPathThatIsNotThere() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appending(path: "no-such-directory")

        let results = DynamicPluginLoader(searchPaths: [missing]).loadPlugins(into: BlockPluginRegistry())

        #expect(results.isEmpty)
    }

    @Test func keepsScanningAfterABadBundle() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeBundle(named: "A-NoPlist", in: root, info: nil)
        try writeBundle(named: "B-Good", in: root, info: validInfo())

        let results = DynamicPluginLoader(searchPaths: [root]).loadPlugins(into: BlockPluginRegistry())

        #expect(results.count == 2)
        #expect(bundleName(of: results[0]) == "A-NoPlist.nd7plugin")
        #expect(reason(of: results[0]) == .missingInfoPlist)
        #expect(bundleName(of: results[1]) == "B-Good.nd7plugin")
        #expect(reason(of: results[1]) == .loadFailed)
    }
}
