import AppKit
import Foundation
import os
import Testing

import Nd7CoreModel
@testable import Nd7Shell

@Suite("Onboarding & Sparkle Updater")
@MainActor
struct OnboardingAndUpdaterTests {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-onboarding-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeExecutable(at url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    @Test("Agent scanner detects installed agents and distinguishes wired vs unwired")
    func agentScannerDetectsWiredAndUnwired() throws {
        let root = try makeTempDir("scan")
        defer { try? FileManager.default.removeItem(at: root) }

        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        try makeExecutable(at: binDir.appendingPathComponent("claude"))
        try makeExecutable(at: binDir.appendingPathComponent("codex"))

        // Wire claude hooks + MCP + Aim skill.
        let claudeSettings = root.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(
            at: claudeSettings.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try #"{"hooks":{"PreToolUse":[{"command":"nd7 hook-prefix"}]},"mcpServers":{"nd7":{"command":"nd7","args":["mcp"]}}}"#
            .write(to: claudeSettings, atomically: true, encoding: .utf8)
        let claudeSkill = root.appendingPathComponent(".claude/skills/aim/SKILL.md")
        try FileManager.default.createDirectory(
            at: claudeSkill.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "<!-- aim-managed-skill:v1 -->\n# Aim\n"
            .write(to: claudeSkill, atomically: true, encoding: .utf8)

        // Leave codex unwired.
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".codex"),
            withIntermediateDirectories: true
        )

        let scanned = OnboardingEnvironmentScanner.scanAgents(
            homeDirectory: root,
            searchPaths: [binDir.path]
        )

        let claude = try #require(scanned.first { $0.id == "claude" })
        #expect(claude.isDetected)
        #expect(claude.hooksWired)
        #expect(claude.mcpWired)
        #expect(claude.skillWired)
        #expect(claude.isConnected)

        let codex = try #require(scanned.first { $0.id == "codex" })
        #expect(codex.isDetected)
        #expect(!codex.hooksWired)
        #expect(!codex.mcpWired)
        #expect(!codex.skillWired)
        #expect(!codex.isConnected)

        let gemini = try #require(scanned.first { $0.id == "gemini" })
        #expect(!gemini.isDetected)
        #expect(!gemini.isConnected)
    }

    @Test("CLI symlink installer links bundled aim and nd7 into ~/.local/bin")
    func installCLISymlinksCreatesExecutableLinks() throws {
        let root = try makeTempDir("cli")
        defer { try? FileManager.default.removeItem(at: root) }

        let fakeBundle = root.appendingPathComponent("Aim.app", isDirectory: true)
        let bundledAim = fakeBundle.appendingPathComponent("Contents/Resources/bin/aim")
        let bundledNd7 = fakeBundle.appendingPathComponent("Contents/MacOS/nd7")
        try makeExecutable(at: bundledAim)
        try makeExecutable(at: bundledNd7)

        let linked = try OnboardingEnvironmentScanner.installCLISymlinks(
            bundledAimPath: bundledAim.path,
            bundledNd7Path: bundledNd7.path,
            homeDirectory: root
        )
        #expect(linked == ["aim", "nd7"])

        let localBin = root.appendingPathComponent(".local/bin", isDirectory: true)
        let cliStatus = OnboardingEnvironmentScanner.scanCLI(
            bundleURL: fakeBundle,
            homeDirectory: root,
            searchPaths: [localBin.path]
        )
        #expect(cliStatus.aimInstalled)
        #expect(cliStatus.nd7Installed)
        #expect(cliStatus.isReady)
    }

    @Test("First-run launch predicate honors completion flag and test/skip guards")
    func shouldPresentOnLaunchGuards() {
        let suiteName = "aim-onboarding-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Clean production environment should show onboarding once.
        #expect(OnboardingState.shouldPresentOnLaunch(defaults: defaults, environment: [:], isLocalOrDemo: false))
        // Local/demo or explicit skip suppresses onboarding.
        #expect(!OnboardingState.shouldPresentOnLaunch(defaults: defaults, environment: [:], isLocalOrDemo: true))
        #expect(!OnboardingState.shouldPresentOnLaunch(defaults: defaults, environment: ["AIM_SKIP_ONBOARDING": "1"], isLocalOrDemo: false))
        #expect(!OnboardingState.shouldPresentOnLaunch(defaults: defaults, environment: ["XCTestConfigurationFilePath": "/tmp/x"], isLocalOrDemo: false))

        // Completing onboarding suppresses future launches.
        OnboardingState.markCompleted(defaults: defaults)
        #expect(!OnboardingState.shouldPresentOnLaunch(defaults: defaults, environment: [:], isLocalOrDemo: false))
    }

    @Test("Sparkle updater stays safely inert during tests and unpackaged dev runs")
    func sparkleUpdaterStaysInertInTests() {
        #expect(!AimUpdater.shouldActivateSparkle(bundle: .main, environment: ["AIM_DISABLE_UPDATES": "1"]))
        #expect(!AimUpdater.shouldActivateSparkle(bundle: .main, environment: ["XCTestConfigurationFilePath": "/tmp/x"]))

        let updater = AimUpdater(bundle: .main, environment: ["AIM_DISABLE_UPDATES": "1"])
        #expect(!updater.isAvailable)
        #expect(!updater.canCheckForUpdates)
    }

    @Test("AimUpdater computed update toggles register @Observable dependencies")
    func aimUpdaterComputedTogglesTriggerObservation() {
        let key = "SUEnableAutomaticChecks"
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let updater = AimUpdater(bundle: .main, environment: ["AIM_DISABLE_UPDATES": "1"])
        let checksChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = updater.automaticallyChecksForUpdates
        } onChange: {
            checksChanged.withLock { $0 = true }
        }
        updater.automaticallyChecksForUpdates = !updater.automaticallyChecksForUpdates
        #expect(checksChanged.withLock { $0 })

        let downloadsChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = updater.automaticallyDownloadsUpdates
        } onChange: {
            downloadsChanged.withLock { $0 = true }
        }
        updater.automaticallyDownloadsUpdates = true
        #expect(downloadsChanged.withLock { $0 })
    }

    @Test("MainMenu exposes Check for Updates and Welcome & Setup items")
    func mainMenuIncludesUpdatesAndOnboarding() {
        let menu = buildMainMenu()
        let appSubmenu = menu.items.first?.submenu
        let titles = appSubmenu?.items.map(\.title) ?? []
        #expect(titles.contains("Check for Updates…"))
        #expect(titles.contains("Welcome & Setup…"))
    }

    @Test("OnboardingWindowController loads featured themes and updates live settings")
    func onboardingControllerMutatesSettings() throws {
        let root = try makeTempDir("window")
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "aim-onboarding-settings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(
            defaults: defaults,
            configURL: root.appendingPathComponent("config.toml"),
            watchConfig: false
        )
        let state = OnboardingState(homeDirectory: root, bundleURL: root)
        let controller = OnboardingWindowController(
            settings: settings,
            updater: nil,
            state: state,
            defaults: defaults
        )

        #expect(controller.window != nil)
        #expect(state.featuredThemes.count == OnboardingState.featuredThemeIDs.count)
        #expect(state.featuredThemes.map(\.id) == OnboardingState.featuredThemeIDs)
        settings.themeID = "nightowl"
        #expect(settings.theme.id == "nightowl")
        controller.close()
    }

    @Test("Closing Onboarding window via close button marks onboarding completed once")
    func closingOnboardingWindowMarksCompletedOnce() throws {
        let root = try makeTempDir("close")
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "aim-onboarding-close-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(
            defaults: defaults,
            configURL: root.appendingPathComponent("config.toml"),
            watchConfig: false
        )
        let state = OnboardingState(homeDirectory: root, bundleURL: root)
        var finishedCount = 0
        let controller = OnboardingWindowController(
            settings: settings,
            updater: nil,
            state: state,
            defaults: defaults,
            onFinished: {
                finishedCount += 1
            }
        )

        #expect(controller.window?.delegate === controller)
        #expect(OnboardingState.shouldPresentOnLaunch(defaults: defaults, environment: [:], isLocalOrDemo: false))

        // Simulate red close button closing the window.
        controller.window?.close()
        #expect(!OnboardingState.shouldPresentOnLaunch(defaults: defaults, environment: [:], isLocalOrDemo: false))
        #expect(finishedCount == 1)

        // Calling finishOnboarding afterwards must not double-fire onFinished.
        controller.finishOnboarding()
        #expect(finishedCount == 1)
    }

    @Test("runNd7Init drains large subprocess output without deadlocking")
    func runNd7InitDrainsLargeOutputWithoutDeadlock() throws {
        let root = try makeTempDir("large-output")
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("fake-nd7")
        try """
        #!/bin/sh
        python3 -c 'print("x" * 131072)'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let result = OnboardingEnvironmentScanner.runNd7Init(
            nd7Path: script.path,
            agentIDs: ["claude"]
        )
        #expect(result.exitCode == 0)
        #expect(result.output.count == 131_072)
    }

    @Test("AimUpdater records discovered updates once per version and clears when up to date")
    func aimUpdaterDeduplicatesDiscoveredUpdates() {
        let updater = AimUpdater(bundle: .main, environment: ["AIM_DISABLE_UPDATES": "1"])
        var notified: [AimAvailableUpdate] = []
        updater.onUpdateAvailable = { notified.append($0) }

        let notes = URL(string: "https://github.com/nd7-dev/aim/releases/tag/v0.1.0-canary.20")
        let v20 = AimAvailableUpdate(version: "0.1.0-canary.20", build: "20", releaseNotesURL: notes)
        let v21 = AimAvailableUpdate(version: "0.1.0-canary.21", build: "21", releaseNotesURL: nil)

        updater.recordDiscoveredUpdate(v20)
        updater.recordDiscoveredUpdate(v20)
        #expect(updater.availableUpdate == v20)
        #expect(notified == [v20])

        updater.recordDiscoveredUpdate(v21)
        #expect(updater.availableUpdate == v21)
        #expect(notified == [v20, v21])

        updater.clearAvailableUpdate()
        #expect(updater.availableUpdate == nil)
    }

    @Test("AimNotificationCenter delivers deduplicated app update notifications and respects disabled setting")
    func notificationCenterDeliversAppUpdateNotification() throws {
        @MainActor
        final class SpySink: AimNotificationSink {
            var delivered: [AimNotificationPayload] = []
            func requestAuthorizationIfNeeded() {}
            func deliver(_ payload: AimNotificationPayload) { delivered.append(payload) }
            func setDockBadge(_ label: String?) {}
        }

        let root = try makeTempDir("update-notif")
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "aim-update-notif-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(
            defaults: defaults,
            configURL: root.appendingPathComponent("config.toml"),
            watchConfig: false
        )
        let sink = SpySink()
        let center = AimNotificationCenter(settings: settings, sink: sink)
        let notes = URL(string: "https://github.com/nd7-dev/aim/releases/tag/v0.1.0-canary.20")

        settings.notificationsEnabled = false
        #expect(!center.notifyAppUpdateAvailable(version: "0.1.0-canary.20", currentVersion: "0.1.0-canary.19", releaseNotesURL: notes))
        #expect(sink.delivered.isEmpty)

        settings.notificationsEnabled = true
        #expect(center.notifyAppUpdateAvailable(version: "0.1.0-canary.20", currentVersion: "0.1.0-canary.19", releaseNotesURL: notes))
        // Duplicate check for the same version is suppressed.
        #expect(!center.notifyAppUpdateAvailable(version: "0.1.0-canary.20", currentVersion: "0.1.0-canary.19", releaseNotesURL: notes))
        #expect(sink.delivered.count == 1)

        let payload = try #require(sink.delivered.first)
        #expect(payload.id == "app-update:0.1.0-canary.20")
        #expect(payload.kind == .appUpdate)
        #expect(payload.categoryIdentifier == AimNotificationCenter.appUpdateCategoryID)
        #expect(payload.subtitle == "v0.1.0-canary.20")
        #expect(payload.releaseNotesURL == notes)
    }

    @Test("AimAvailableUpdate prefers fullReleaseNotesURL and falls back to releaseNotesURL")
    func preferredReleaseNotesURLFallback() {
        let full = URL(string: "https://github.com/nd7-dev/aim/releases/tag/v0.1.0-canary.21")!
        let legacy = URL(string: "https://nd7.dev/aim/notes/canary-21.html")!

        #expect(AimAvailableUpdate.preferredReleaseNotesURL(fullReleaseNotesURL: full, releaseNotesURL: legacy) == full)
        #expect(AimAvailableUpdate.preferredReleaseNotesURL(fullReleaseNotesURL: full, releaseNotesURL: nil) == full)
        #expect(AimAvailableUpdate.preferredReleaseNotesURL(fullReleaseNotesURL: nil, releaseNotesURL: legacy) == legacy)
        #expect(AimAvailableUpdate.preferredReleaseNotesURL(fullReleaseNotesURL: nil, releaseNotesURL: nil) == nil)
    }
}
