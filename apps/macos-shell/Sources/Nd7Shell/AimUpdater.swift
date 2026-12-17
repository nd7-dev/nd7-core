import AppKit
import Foundation
import Observation
import Sparkle

/// Coordinates Sparkle 2 automatic updates inside packaged `Aim.app` bundles
/// while safely staying inert during unpackaged `swift run` / `swift test` runs.
@Observable
@MainActor
public final class AimUpdater {
    /// Whether Sparkle is active in the current process (true in packaged `Aim.app`).
    public private(set) var isAvailable: Bool = false

    /// Whether the user can trigger a manual update check right now.
    public private(set) var canCheckForUpdates: Bool = false

    /// Whether Sparkle checks for updates automatically in the background.
    public var automaticallyChecksForUpdates: Bool {
        get {
            _ = autoCheckRevision
            if let updater = controller?.updater {
                return updater.automaticallyChecksForUpdates
            }
            return UserDefaults.standard.object(forKey: Self.autoCheckFallbackKey) as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.autoCheckFallbackKey)
            controller?.updater.automaticallyChecksForUpdates = newValue
            autoCheckRevision &+= 1
        }
    }

    /// Whether Sparkle downloads updates automatically in the background.
    public var automaticallyDownloadsUpdates: Bool {
        get {
            _ = autoCheckRevision
            return controller?.updater.automaticallyDownloadsUpdates ?? false
        }
        set {
            controller?.updater.automaticallyDownloadsUpdates = newValue
            autoCheckRevision &+= 1
        }
    }

    /// Timestamp of the last completed update check, if any.
    public var lastUpdateCheckDate: Date? {
        controller?.updater.lastUpdateCheckDate
    }

    /// Configured Sparkle appcast feed URL from `Info.plist`.
    public let feedURLString: String?

    /// Display string combining `CFBundleShortVersionString` and `CFBundleVersion`.
    public let currentVersionDisplay: String

    @ObservationIgnored
    private var controller: SPUStandardUpdaterController?
    @ObservationIgnored
    private var canCheckObservation: NSKeyValueObservation?
    private var autoCheckRevision: Int = 0

    private static let autoCheckFallbackKey = "SUEnableAutomaticChecks"

    /// Returns `true` only when running from a packaged `.app` bundle that has
    /// both `SUFeedURL` and `SUPublicEDKey` configured and is not in a test/headless run.
    public static func shouldActivateSparkle(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if environment["AIM_DISABLE_UPDATES"] == "1" {
            return false
        }
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["SWIFT_TESTING_ENABLED"] != nil
        {
            return false
        }
        guard bundle.bundleURL.pathExtension == "app" else {
            return false
        }
        guard
            let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
            !feed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let pubKey = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
            !pubKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return false
        }
        return true
    }

    /// Formats the bundle's marketing + build version for UI display.
    public static func formatVersion(bundle: Bundle = .main) -> String {
        let short =
            bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "0.1.0-canary.16"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        if let build, !build.isEmpty {
            return "\(short) (\(build))"
        }
        return short
    }

    public init(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.feedURLString = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String
        self.currentVersionDisplay = Self.formatVersion(bundle: bundle)

        guard Self.shouldActivateSparkle(bundle: bundle, environment: environment) else {
            return
        }

        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        self.controller = controller
        self.isAvailable = true
        self.canCheckForUpdates = controller.updater.canCheckForUpdates
        self.canCheckObservation = controller.updater.observe(
            \.canCheckForUpdates,
            options: [.initial, .new]
        ) { [weak self] _, change in
            let canCheck = change.newValue
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.canCheckForUpdates = canCheck ?? self.controller?.updater.canCheckForUpdates ?? false
            }
        }
    }

    /// Triggers a user-initiated Sparkle update check (or opens the GitHub
    /// Releases page if running an unpackaged development build).
    public func checkForUpdates() {
        if let controller {
            controller.checkForUpdates(nil)
            return
        }
        if let url = URL(string: "https://github.com/nd7-dev/aim/releases") {
            NSWorkspace.shared.open(url)
        }
    }
}
