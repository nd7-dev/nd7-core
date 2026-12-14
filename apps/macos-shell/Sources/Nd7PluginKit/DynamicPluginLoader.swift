import Foundation

/// Why a `.nd7plugin` bundle was turned away.
public enum PluginLoadFailure: Error, Equatable {
    /// The bundle has no `Contents/Info.plist`.
    case missingInfoPlist

    /// `ND7PluginIdentifier` is missing or empty.
    case missingIdentifier

    /// `ND7PluginAPIVersion` is not the version this app speaks.
    case unsupportedAPIVersion(found: Int?)

    /// `NSPrincipalClass` is missing or empty.
    case missingPrincipalClass

    /// The bundle's code would not load.
    case loadFailed

    /// The principal class is not an `Nd7PluginPrincipal`.
    case principalDoesNotConform

    /// A bundle with this identifier is already loaded.
    case duplicateIdentifier(String)
}

/// What one bundle in a search path came to.
public enum PluginLoadResult: Equatable {
    case loaded(identifier: String, bundleURL: URL)
    case failed(bundleURL: URL, reason: PluginLoadFailure)
}

/// Finds `.nd7plugin` bundles on disk and lets them register what they offer.
///
/// The loader reads a bundle's metadata and checks it before loading any of
/// the bundle's code. A bundle that fails never stops the scan, and a search
/// path that does not exist is not a failure.
@MainActor
public final class DynamicPluginLoader {
    /// Where the app looks for plugins when nobody says otherwise.
    public static var defaultSearchPaths: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appending(path: "Library/Application Support/nd7/plugins"),
            home.appending(path: ".nd7/plugins"),
        ]
    }

    /// The directories this loader scans, in order.
    public let searchPaths: [URL]

    private var loadedIdentifiers: Set<String> = []

    public init(searchPaths: [URL]) {
        self.searchPaths = searchPaths
    }

    /// Scans every search path and lets each sound bundle register itself.
    /// Returns one result per bundle found, in the order they were tried.
    public func loadPlugins(into registrar: any Nd7PluginRegistrar) -> [PluginLoadResult] {
        var results: [PluginLoadResult] = []
        for directory in searchPaths {
            let entries = (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )) ?? []
            for bundleURL in entries.sorted(by: { $0.path < $1.path })
            where bundleURL.pathExtension == "nd7plugin" {
                results.append(load(at: bundleURL, into: registrar))
            }
        }
        return results
    }

    private func load(at bundleURL: URL, into registrar: any Nd7PluginRegistrar) -> PluginLoadResult {
        let infoPlist = bundleURL.appending(path: "Contents/Info.plist")
        guard FileManager.default.fileExists(atPath: infoPlist.path),
              let bundle = Bundle(url: bundleURL),
              let info = bundle.infoDictionary
        else {
            return .failed(bundleURL: bundleURL, reason: .missingInfoPlist)
        }

        guard let identifier = info["ND7PluginIdentifier"] as? String, !identifier.isEmpty else {
            return .failed(bundleURL: bundleURL, reason: .missingIdentifier)
        }

        let apiVersion = info["ND7PluginAPIVersion"] as? Int
        guard apiVersion == Nd7PluginKit.apiVersion else {
            return .failed(bundleURL: bundleURL, reason: .unsupportedAPIVersion(found: apiVersion))
        }

        guard (info["NSPrincipalClass"] as? String)?.isEmpty == false else {
            return .failed(bundleURL: bundleURL, reason: .missingPrincipalClass)
        }

        guard !loadedIdentifiers.contains(identifier) else {
            return .failed(bundleURL: bundleURL, reason: .duplicateIdentifier(identifier))
        }

        guard bundle.load() else {
            return .failed(bundleURL: bundleURL, reason: .loadFailed)
        }

        guard let principalType = bundle.principalClass as? (NSObject & Nd7PluginPrincipal).Type else {
            return .failed(bundleURL: bundleURL, reason: .principalDoesNotConform)
        }

        principalType.init().register(with: registrar)
        loadedIdentifiers.insert(identifier)
        return .loaded(identifier: identifier, bundleURL: bundleURL)
    }
}
