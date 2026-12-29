import AppKit
import Foundation
import Observation
import Sparkle

/// Metadata for a newer Aim release discovered by Sparkle 2's appcast check.
public struct AimAvailableUpdate: Equatable, Sendable {
    public let version: String
    public let build: String?
    public let releaseNotesURL: URL?

    public init(version: String, build: String? = nil, releaseNotesURL: URL? = nil) {
        self.version = version
        self.build = build
        self.releaseNotesURL = releaseNotesURL
    }

    /// Prefers Sparkle's `<sparkle:fullReleaseNotesLink>` (the browser-facing
    /// GitHub release page) and falls back to `<sparkle:releaseNotesLink>` for
    /// older appcast items.
    public static func preferredReleaseNotesURL(
        fullReleaseNotesURL: URL?,
        releaseNotesURL: URL?
    ) -> URL? {
        fullReleaseNotesURL ?? releaseNotesURL
    }
}

/// Bridges Sparkle 2's Objective-C delegate callbacks (`SPUUpdaterDelegate` and
/// `SPUStandardUserDriverDelegate`) onto `@MainActor` `AimUpdater` without
/// interrupting active terminal typing during scheduled background checks.
private final class SparkleDelegateBridge: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    @MainActor weak var owner: AimUpdater?

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let update = AimAvailableUpdate(
            version: item.displayVersionString,
            build: item.versionString,
            releaseNotesURL: AimAvailableUpdate.preferredReleaseNotesURL(
                fullReleaseNotesURL: item.fullReleaseNotesURL,
                releaseNotesURL: item.releaseNotesURL
            )
        )
        Task { @MainActor [weak self] in
            self?.owner?.recordDiscoveredUpdate(update)
        }
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        Task { @MainActor [weak self] in
            self?.owner?.clearAvailableUpdate()
        }
    }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        // Let Aim deliver a gentle macOS notification + in-app Liquid Glass
        // banner instead of stealing focus with a modal dialog mid-session.
        // Manual "Check for Updates…" still shows Sparkle's standard sheet.
        immediateFocus
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard !handleShowingUpdate else { return }
        let discovered = AimAvailableUpdate(
            version: update.displayVersionString,
            build: update.versionString,
            releaseNotesURL: AimAvailableUpdate.preferredReleaseNotesURL(
                fullReleaseNotesURL: update.fullReleaseNotesURL,
                releaseNotesURL: update.releaseNotesURL
            )
        )
        Task { @MainActor [weak self] in
            self?.owner?.recordDiscoveredUpdate(discovered)
        }
    }
}

/// Coordinates Sparkle 2 automatic updates inside packaged `Aim.app` bundles
/// while safely staying inert during unpackaged `swift run` / `swift test` runs.
@Observable
@MainActor
public final class AimUpdater {
    /// Whether Sparkle is active in the current process (true in packaged `Aim.app`).
    public private(set) var isAvailable: Bool = false

    /// Whether the user can trigger a manual update check right now.
    public private(set) var canCheckForUpdates: Bool = false

    /// Most recently discovered newer release from Sparkle's appcast, if any.
    public private(set) var availableUpdate: AimAvailableUpdate?

    /// Fired once per newly discovered release version so Aim can deliver a
    /// macOS notification and show its in-app Liquid Glass update banner.
    @ObservationIgnored
    public var onUpdateAvailable: ((AimAvailableUpdate) -> Void)?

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

    /// Short marketing version string (e.g. `0.1.0-canary.19`).
    public let currentShortVersion: String

    @ObservationIgnored
    private var controller: SPUStandardUpdaterController?
    @ObservationIgnored
    private var delegateBridge: SparkleDelegateBridge?
    @ObservationIgnored
    private var canCheckObservation: NSKeyValueObservation?
    @ObservationIgnored
    private var notifiedVersions: Set<String> = []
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
            ?? "0.1.0-canary.20"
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
        self.currentShortVersion =
            bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "0.1.0-canary.20"
        self.currentVersionDisplay = Self.formatVersion(bundle: bundle)

        guard Self.shouldActivateSparkle(bundle: bundle, environment: environment) else {
            return
        }

        let bridge = SparkleDelegateBridge()
        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: bridge,
            userDriverDelegate: bridge
        )
        bridge.owner = self
        self.delegateBridge = bridge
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

    /// Records an available release discovered from Sparkle's appcast and
    /// notifies listeners once per distinct version.
    public func recordDiscoveredUpdate(_ update: AimAvailableUpdate) {
        availableUpdate = update
        if notifiedVersions.insert(update.version).inserted {
            onUpdateAvailable?(update)
        }
    }

    /// Clears any available-update indicator (called when Sparkle reports up-to-date).
    public func clearAvailableUpdate() {
        availableUpdate = nil
    }

    /// Triggers a user-initiated Sparkle update check / opens the Sparkle
    /// install sheet for an already-discovered release (or opens GitHub
    /// Releases in unpackaged dev builds).
    public func checkForUpdates() {
        if let controller {
            controller.checkForUpdates(nil)
            return
        }
        if let url = availableUpdate?.releaseNotesURL
            ?? URL(string: "https://github.com/nd7-dev/aim/releases")
        {
            NSWorkspace.shared.open(url)
        }
    }
}
