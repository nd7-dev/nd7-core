import AppKit
import Foundation
import Observation
import SwiftUI

import Nd7CoreModel

/// Snapshot of one supported AI coding agent's installation and Aim/nd7 wiring.
public struct OnboardingAgentStatus: Identifiable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let program: ProgramKind
    public let isDetected: Bool
    public let binaryPath: String?
    public let hooksWired: Bool
    public let mcpWired: Bool
    public let skillWired: Bool

    public var isConnected: Bool {
        hooksWired && mcpWired && skillWired
    }

    public init(
        id: String,
        displayName: String,
        program: ProgramKind,
        isDetected: Bool,
        binaryPath: String?,
        hooksWired: Bool,
        mcpWired: Bool,
        skillWired: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.program = program
        self.isDetected = isDetected
        self.binaryPath = binaryPath
        self.hooksWired = hooksWired
        self.mcpWired = mcpWired
        self.skillWired = skillWired
    }
}

/// Snapshot of bundled `aim` / `nd7` CLI availability on the user's machine.
public struct OnboardingCLIStatus: Equatable, Sendable {
    public let aimInstalled: Bool
    public let nd7Installed: Bool
    public let bundledAimPath: String?
    public let bundledNd7Path: String?

    public var isReady: Bool {
        aimInstalled && nd7Installed
    }

    public init(
        aimInstalled: Bool,
        nd7Installed: Bool,
        bundledAimPath: String?,
        bundledNd7Path: String?
    ) {
        self.aimInstalled = aimInstalled
        self.nd7Installed = nd7Installed
        self.bundledAimPath = bundledAimPath
        self.bundledNd7Path = bundledNd7Path
    }
}

/// Pure, testable environment scanner and 1-click setup helper for Aim's
/// guided first-run onboarding wizard.
public enum OnboardingEnvironmentScanner {
    private struct AgentSpec {
        let id: String
        let displayName: String
        let program: ProgramKind
        let detectRelPath: String
        let hookRelPath: String
        let mcpRelPaths: [String]
        let skillRelPath: String
    }

    private static let agentSpecs: [AgentSpec] = [
        AgentSpec(
            id: "claude",
            displayName: "Claude Code",
            program: .claude,
            detectRelPath: ".claude",
            hookRelPath: ".claude/settings.json",
            mcpRelPaths: [".claude/settings.json"],
            skillRelPath: ".claude/skills/aim/SKILL.md"
        ),
        AgentSpec(
            id: "codex",
            displayName: "OpenAI Codex CLI",
            program: .codex,
            detectRelPath: ".codex",
            hookRelPath: ".codex/config.toml",
            mcpRelPaths: [".codex/config.toml"],
            skillRelPath: ".agents/skills/aim/SKILL.md"
        ),
        AgentSpec(
            id: "agy",
            displayName: "Antigravity (agy)",
            program: .antigravity,
            detectRelPath: ".gemini/config",
            hookRelPath: ".gemini/config/hooks.json",
            mcpRelPaths: [".gemini/config/mcp_config.json"],
            skillRelPath: ".gemini/skills/aim/SKILL.md"
        ),
        AgentSpec(
            id: "opencode",
            displayName: "OpenCode",
            program: .opencode,
            detectRelPath: ".config/opencode",
            hookRelPath: ".config/opencode/plugins/nd7.js",
            mcpRelPaths: [".config/opencode/opencode.jsonc", ".config/opencode/opencode.json"],
            skillRelPath: ".agents/skills/aim/SKILL.md"
        ),
        AgentSpec(
            id: "gemini",
            displayName: "Gemini CLI",
            program: .gemini,
            detectRelPath: ".gemini/settings.json",
            hookRelPath: ".gemini/settings.json",
            mcpRelPaths: [".gemini/settings.json"],
            skillRelPath: ".gemini/skills/aim/SKILL.md"
        ),
    ]

    /// Builds a search PATH suitable for GUI apps (which inherit a minimal PATH
    /// from launchd), combining `PATH` with common Homebrew and user bin dirs.
    public static func defaultSearchPaths(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        pathEnvironment: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        let candidates = pathEnvironment.split(separator: ":").map(String.init) + [
            homeDirectory.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            homeDirectory.appendingPathComponent(".cargo/bin").path,
            homeDirectory.appendingPathComponent(".npm-global/bin").path,
            homeDirectory.appendingPathComponent(".bun/bin").path,
            "/usr/bin",
            "/bin",
        ]
        for dir in candidates where !dir.isEmpty && seen.insert(dir).inserted {
            result.append(dir)
        }
        return result
    }

    public static func findExecutable(named name: String, in searchPaths: [String]) -> String? {
        let fm = FileManager.default
        for dir in searchPaths {
            let candidate = (dir as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDir),
               !isDir.boolValue,
               fm.isExecutableFile(atPath: candidate)
            {
                return candidate
            }
        }
        return nil
    }

    /// Scans the host for all supported AI coding agents and their hook/MCP wiring.
    public static func scanAgents(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        searchPaths: [String]? = nil
    ) -> [OnboardingAgentStatus] {
        let paths = searchPaths ?? defaultSearchPaths(homeDirectory: homeDirectory)
        let fm = FileManager.default

        return agentSpecs.map { spec in
            let bin = findExecutable(named: spec.id, in: paths)
            let detectURL = homeDirectory.appendingPathComponent(spec.detectRelPath)
            let isDetected = bin != nil || fm.fileExists(atPath: detectURL.path)

            guard isDetected else {
                return OnboardingAgentStatus(
                    id: spec.id,
                    displayName: spec.displayName,
                    program: spec.program,
                    isDetected: false,
                    binaryPath: nil,
                    hooksWired: false,
                    mcpWired: false,
                    skillWired: false
                )
            }

            let hookURL = homeDirectory.appendingPathComponent(spec.hookRelPath)
            let hookText = (try? String(contentsOf: hookURL, encoding: .utf8)) ?? ""
            let hooksWired = checkHooksWired(agentID: spec.id, text: hookText)

            var mcpWired = false
            for rel in spec.mcpRelPaths {
                let url = homeDirectory.appendingPathComponent(rel)
                if let text = try? String(contentsOf: url, encoding: .utf8),
                   checkMCPWired(agentID: spec.id, text: text)
                {
                    mcpWired = true
                    break
                }
            }

            let skillURL = homeDirectory.appendingPathComponent(spec.skillRelPath)
            let skillText = (try? String(contentsOf: skillURL, encoding: .utf8)) ?? ""
            let skillWired = checkSkillWired(text: skillText)

            return OnboardingAgentStatus(
                id: spec.id,
                displayName: spec.displayName,
                program: spec.program,
                isDetected: true,
                binaryPath: bin,
                hooksWired: hooksWired,
                mcpWired: mcpWired,
                skillWired: skillWired
            )
        }
    }

    /// Inspects whether `aim` and `nd7` CLIs are installed and locates bundled copies.
    public static func scanCLI(
        bundleURL: URL = Bundle.main.bundleURL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        searchPaths: [String]? = nil
    ) -> OnboardingCLIStatus {
        let paths = searchPaths ?? defaultSearchPaths(homeDirectory: homeDirectory)
        let fm = FileManager.default

        let bundleAim = bundleURL.appendingPathComponent("Contents/Resources/bin/aim").path
        let bundleNd7 = bundleURL.appendingPathComponent("Contents/MacOS/nd7").path
        let fallbackAim = "/Applications/Aim.app/Contents/Resources/bin/aim"
        let fallbackNd7 = "/Applications/Aim.app/Contents/MacOS/nd7"

        let resolvedBundledAim: String? =
            fm.isExecutableFile(atPath: bundleAim) ? bundleAim
            : (fm.isExecutableFile(atPath: fallbackAim) ? fallbackAim : nil)
        let resolvedBundledNd7: String? =
            fm.isExecutableFile(atPath: bundleNd7) ? bundleNd7
            : (fm.isExecutableFile(atPath: fallbackNd7) ? fallbackNd7 : nil)

        let aimFound = findExecutable(named: "aim", in: paths) != nil
        let nd7Found = findExecutable(named: "nd7", in: paths) != nil

        return OnboardingCLIStatus(
            aimInstalled: aimFound,
            nd7Installed: nd7Found,
            bundledAimPath: resolvedBundledAim,
            bundledNd7Path: resolvedBundledNd7
        )
    }

    /// Symlinks bundled `aim` and `nd7` binaries into `~/.local/bin/`.
    @discardableResult
    public static func installCLISymlinks(
        bundledAimPath: String?,
        bundledNd7Path: String?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> [String] {
        let fm = FileManager.default
        let binDir = homeDirectory.appendingPathComponent(".local/bin", isDirectory: true)
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)

        var linked: [String] = []
        let pairs: [(String, String?)] = [("aim", bundledAimPath), ("nd7", bundledNd7Path)]
        for (name, target) in pairs {
            guard let target, fm.isExecutableFile(atPath: target) else { continue }
            let dest = binDir.appendingPathComponent(name)
            if fm.fileExists(atPath: dest.path)
                || (try? fm.attributesOfItem(atPath: dest.path)) != nil
            {
                try fm.removeItem(at: dest)
            }
            try fm.createSymbolicLink(atPath: dest.path, withDestinationPath: target)
            linked.append(name)
        }
        return linked
    }

    /// Runs `nd7 init <agents...> --no-alias` to wire hooks and `nd7 mcp` idempotently.
    public static func runNd7Init(
        nd7Path: String,
        agentIDs: [String]
    ) -> (exitCode: Int32, output: String) {
        guard !agentIDs.isEmpty else { return (0, "No agents selected.") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: nd7Path)
        process.arguments = ["init"] + agentIDs + ["--no-alias"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(data: data, encoding: .utf8) ?? ""
            return (process.terminationStatus, text.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return (1, error.localizedDescription)
        }
    }

    private static func checkHooksWired(agentID: String, text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if agentID == "opencode" {
            return text.contains(#"id: "nd7""#)
                && text.contains("setup(")
                && text.contains("hook-prefix")
        }
        return text.contains("nd7-exec")
            || text.contains("nd7 record")
            || text.contains("nd7 hook-prefix")
            || text.contains("hook-prefix")
    }

    private static func checkMCPWired(agentID: String, text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if agentID == "codex" {
            return text.contains("[mcp_servers.nd7]") && text.contains("mcp")
        }
        return text.contains("\"nd7\"") && text.contains("mcp")
    }

    private static func checkSkillWired(text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.contains("<!-- aim-managed-skill:")
    }
}

/// Observable state backing Aim's 3-step guided first-run onboarding wizard.
@Observable
@MainActor
public final class OnboardingState {
    public enum Step: Int, CaseIterable, Identifiable, Sendable {
        case connect = 0
        case appearance = 1
        case ready = 2

        public var id: Int { rawValue }

        public var title: String {
            switch self {
            case .connect: "Connect Agents"
            case .appearance: "Look & Feel"
            case .ready: "Ready"
            }
        }
    }

    public static let completedDefaultsKey = "dev.nd7.aim.onboardingCompleted"

    /// Curated showcase theme IDs presented in Step 2.
    public static let featuredThemeIDs: [String] = [
        "aim-dark",
        "aim-light",
        "nightowl",
        "ink-meridian",
        "cobalt-foundry",
        "alpine-milk",
    ]

    public var step: Step = .connect
    public var agents: [OnboardingAgentStatus] = []
    public var cliStatus: OnboardingCLIStatus = OnboardingCLIStatus(
        aimInstalled: false,
        nd7Installed: false,
        bundledAimPath: nil,
        bundledNd7Path: nil
    )
    public var isApplyingSetup: Bool = false
    public var setupStatusMessage: String?
    public var setupSucceeded: Bool = false

    private let homeDirectory: URL
    private let bundleURL: URL

    public static func shouldPresentOnLaunch(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isLocalOrDemo: Bool = false
    ) -> Bool {
        if isLocalOrDemo {
            return false
        }
        if environment["AIM_SKIP_ONBOARDING"] == "1" {
            return false
        }
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["SWIFT_TESTING_ENABLED"] != nil
        {
            return false
        }
        return !defaults.bool(forKey: completedDefaultsKey)
    }

    public static func markCompleted(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: completedDefaultsKey)
    }

    public var detectedAgents: [OnboardingAgentStatus] {
        agents.filter(\.isDetected)
    }

    public var unconnectedDetectedAgents: [OnboardingAgentStatus] {
        agents.filter { $0.isDetected && !$0.isConnected }
    }

    public var allDetectedConnected: Bool {
        !detectedAgents.isEmpty && unconnectedDetectedAgents.isEmpty
    }

    public var featuredThemes: [AppTheme] {
        let lookup = Dictionary(uniqueKeysWithValues: ThemeCatalog.all.map { ($0.id, $0) })
        let picked = Self.featuredThemeIDs.compactMap { lookup[$0] }
        return picked.isEmpty ? Array(ThemeCatalog.all.prefix(6)) : picked
    }

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        bundleURL: URL = Bundle.main.bundleURL
    ) {
        self.homeDirectory = homeDirectory
        self.bundleURL = bundleURL
        refreshScan()
    }

    public func refreshScan() {
        agents = OnboardingEnvironmentScanner.scanAgents(homeDirectory: homeDirectory)
        cliStatus = OnboardingEnvironmentScanner.scanCLI(
            bundleURL: bundleURL,
            homeDirectory: homeDirectory
        )
    }

    /// 1-click action: symlinks bundled `aim` & `nd7` into `~/.local/bin` and
    /// wires hooks + `nd7 mcp` into every detected coding agent.
    public func connectAgentsAndInstallCLI() {
        guard !isApplyingSetup else { return }
        isApplyingSetup = true
        setupStatusMessage = nil

        let home = homeDirectory
        let cli = cliStatus
        let toWire = detectedAgents.map(\.id)
        let nd7Path = cli.bundledNd7Path
            ?? OnboardingEnvironmentScanner.findExecutable(
                named: "nd7",
                in: OnboardingEnvironmentScanner.defaultSearchPaths(homeDirectory: home)
            )

        Task.detached(priority: .userInitiated) {
            var notes: [String] = []
            var hadError = false

            do {
                let linked = try OnboardingEnvironmentScanner.installCLISymlinks(
                    bundledAimPath: cli.bundledAimPath,
                    bundledNd7Path: cli.bundledNd7Path,
                    homeDirectory: home
                )
                if !linked.isEmpty {
                    notes.append("Installed \(linked.joined(separator: " & ")) in ~/.local/bin")
                }
            } catch {
                hadError = true
                notes.append("CLI symlink error: \(error.localizedDescription)")
            }

            if !toWire.isEmpty {
                if let nd7Path {
                    let result = OnboardingEnvironmentScanner.runNd7Init(
                        nd7Path: nd7Path,
                        agentIDs: toWire
                    )
                    if result.exitCode == 0 {
                        notes.append("Connected \(toWire.joined(separator: ", "))")
                    } else {
                        hadError = true
                        notes.append(
                            result.output.isEmpty
                                ? "nd7 init exited with code \(result.exitCode)"
                                : result.output
                        )
                    }
                } else {
                    hadError = true
                    notes.append("Bundled nd7 binary not found — install Aim.app in /Applications first")
                }
            } else if notes.isEmpty {
                notes.append("No coding agents detected yet — you can run `nd7 init` anytime later.")
            }

            let summary = notes.joined(separator: " · ")
            let ok = !hadError

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.refreshScan()
                self.isApplyingSetup = false
                self.setupSucceeded = ok
                self.setupStatusMessage = summary
            }
        }
    }
}

/// Dedicated window controller presenting Aim's 3-step guided first-run setup.
@MainActor
public final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    private let settings: AppSettings
    private let updater: AimUpdater?
    private let defaults: UserDefaults
    public let state: OnboardingState
    private let onFinished: (@MainActor () -> Void)?
    private var didFinish = false

    public init(
        settings: AppSettings,
        updater: AimUpdater? = nil,
        state: OnboardingState? = nil,
        defaults: UserDefaults = .standard,
        onFinished: (@MainActor () -> Void)? = nil
    ) {
        self.settings = settings
        self.updater = updater
        self.defaults = defaults
        self.state = state ?? OnboardingState()
        self.onFinished = onFinished

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 660, height: 540),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Welcome to \(AimBrand.productName)"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.center()

        super.init(window: window)
        window.delegate = self

        let root = OnboardingRootView(
            state: self.state,
            settings: settings,
            updater: updater,
            onFinish: { [weak self] in
                self?.finishOnboarding()
            }
        )
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 660, height: 540))
        followAppearance()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("OnboardingWindowController is created in code, never from a nib")
    }

    public func finishOnboarding() {
        completeOnboardingIfNeeded()
        close()
    }

    public func windowWillClose(_ notification: Notification) {
        completeOnboardingIfNeeded()
    }

    private func completeOnboardingIfNeeded() {
        guard !didFinish else { return }
        didFinish = true
        OnboardingState.markCompleted(defaults: defaults)
        settings.ensureConfigFileExists()
        settings.persistConfigNow()
        onFinished?()
    }

    /// Closes the Onboarding window when the user presses `⌘W`.
    @objc public func closePaneAction(_ sender: Any?) {
        window?.performClose(sender)
    }

    private func followAppearance() {
        withObservationTracking {
            let appearanceName: NSAppearance.Name = settings.theme.isDark ? .darkAqua : .aqua
            window?.appearance = NSAppearance(named: appearanceName)
            window?.backgroundColor = settings.theme.windowBackgroundNSColor
        } onChange: { [weak self] in
            Task { @MainActor in self?.followAppearance() }
        }
    }
}

// MARK: - SwiftUI Views

private struct OnboardingRootView: View {
    @Bindable var state: OnboardingState
    @Bindable var settings: AppSettings
    let updater: AimUpdater?
    let onFinish: () -> Void

    private let monospaceFamilies = AppSettings.availableMonospaceFamilies()

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.2)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch state.step {
                    case .connect:
                        connectStep
                    case .appearance:
                        appearanceStep
                    case .ready:
                        readyStep
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider().opacity(0.2)
            footerBar
        }
        .background(Color(nsColor: settings.theme.windowBackgroundNSColor))
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            AimMarkView(size: 28, darkMode: settings.theme.isDark)
            VStack(alignment: .leading, spacing: 2) {
                Text("Welcome to \(AimBrand.productName)")
                    .font(.system(size: 16, weight: .semibold))
                Text(AimBrand.subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                ForEach(OnboardingState.Step.allCases) { step in
                    Button {
                        state.step = step
                    } label: {
                        HStack(spacing: 4) {
                            Text("\(step.rawValue + 1).")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            Text(step.title)
                                .font(.system(size: 11.5, weight: state.step == step ? .semibold : .regular))
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            state.step == step
                                ? Color.accentColor.opacity(0.18)
                                : Color.primary.opacity(0.05),
                            in: .capsule
                        )
                        .foregroundStyle(state.step == step ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 26)
        .padding(.bottom, 14)
    }

    private var connectStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Connect your coding agents & CLI")
                    .font(.system(size: 18, weight: .semibold))
                Text("Aim detected your local AI coding tools below. One click wires lifecycle hooks, the nd7 MCP permission server, the Aim agent skill, and installs `aim` + `nd7` into ~/.local/bin.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 8) {
                ForEach(state.agents) { agent in
                    HStack(spacing: 10) {
                        Image(nsImage: ProgramIconRenderer.image(for: agent.program, size: 22, darkMode: settings.theme.isDark))
                            .resizable()
                            .frame(width: 22, height: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(agent.displayName)
                                .font(.system(size: 13, weight: .medium))
                            Text(agentSubtitle(agent))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        statusBadge(for: agent)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 9, style: .continuous))
                }
            }

            HStack(spacing: 10) {
                Image(systemName: state.cliStatus.isReady ? "checkmark.circle.fill" : "terminal")
                    .foregroundStyle(state.cliStatus.isReady ? .green : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Bundled CLIs (`aim` + `nd7`)")
                        .font(.system(size: 12.5, weight: .medium))
                    Text(
                        state.cliStatus.isReady
                            ? "Both `aim` and `nd7` are on your PATH (also try `aim doctor` anytime)."
                            : "Symlinks `aim` and `nd7` into ~/.local/bin so you can script sessions from any shell."
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 9, style: .continuous))

            HStack(spacing: 12) {
                Button {
                    state.connectAgentsAndInstallCLI()
                } label: {
                    HStack(spacing: 6) {
                        if state.isApplyingSetup {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "bolt.fill")
                        }
                        Text(
                            state.allDetectedConnected && state.cliStatus.isReady
                                ? "Re-verify & Sync"
                                : "Connect Agents & Install CLI"
                        )
                    }
                    .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.isApplyingSetup)

                Button("Rescan") {
                    state.refreshScan()
                }
                .disabled(state.isApplyingSetup)

                Spacer()
            }

            if let message = state.setupStatusMessage {
                HStack(spacing: 6) {
                    Image(systemName: state.setupSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(state.setupSucceeded ? .green : .orange)
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var appearanceStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Make Aim feel like home")
                    .font(.system(size: 18, weight: .semibold))
                Text("Changes apply live to your workspace and save to ~/.config/aim/config.toml.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 10)], spacing: 10) {
                ForEach(state.featuredThemes) { preset in
                    let selected = settings.themeID == preset.id
                    Button {
                        settings.themeID = preset.id
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(preset.backgroundColor)
                                    .frame(width: 24, height: 16)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4)
                                            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)
                                    )
                                Circle().fill(preset.cursorColor).frame(width: 9, height: 9)
                                Circle().fill(preset.foregroundColor).frame(width: 9, height: 9)
                                Spacer()
                                if selected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 12))
                                        .foregroundStyle(preset.cursorColor)
                                }
                            }
                            Text(preset.name)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .padding(10)
                        .background(
                            selected ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.045),
                            in: .rect(cornerRadius: 9, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(
                                    selected ? preset.cursorColor.opacity(0.85) : Color.primary.opacity(0.08),
                                    lineWidth: selected ? 1.5 : 1
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            VStack(spacing: 12) {
                HStack {
                    Text("Terminal font")
                        .font(.system(size: 13))
                    Spacer()
                    Picker("Terminal font", selection: $settings.fontFamily) {
                        ForEach(monospaceFamilies, id: \.self) { family in
                            Text(family).tag(family)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 230)
                }

                Divider().opacity(0.2)

                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Programming ligatures")
                            .font(.system(size: 13))
                        Text("Render -> != === <= ligatures when supported by your font")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $settings.fontLigatures)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                Divider().opacity(0.2)

                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Window opacity")
                            .font(.system(size: 13))
                        Text("Set to 100% for a completely solid opaque workspace")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Slider(value: $settings.opacity, in: 0.70...1.0, step: 0.02)
                        .frame(width: 150)
                    Text(settings.opacity >= 0.999 ? "Solid" : "\(Int((settings.opacity * 100).rounded()))%")
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 44, alignment: .trailing)
                }
            }
            .padding(14)
            .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 10, style: .continuous))
        }
    }

    private var readyStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Keyboard-first from minute one")
                    .font(.system(size: 18, weight: .semibold))
                Text("Everything in Aim is one shortcut away — and customizable under Settings → Shortcuts (⌘,).")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 7) {
                shortcutRow("⌘P", "Unified Command Palette (Sessions · > Commands · + Agents · # Themes)")
                shortcutRow("⌘.", "Toggle Activity Inbox")
                shortcutRow("⌥⌘.", "Jump to Next Waiting / Blocked Agent")
                shortcutRow("⌘D / ⇧⌘D", "Split Pane Right / Down")
                shortcutRow("⌘F", "Find in Terminal Scrollback")
                shortcutRow("⌘,", "Open Settings (or ⇧⌘, to edit config.toml)")
            }
            .padding(12)
            .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 10, style: .continuous))

            if let updater {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Automatic updates")
                            .font(.system(size: 13, weight: .medium))
                        Text("Check for signed Aim releases automatically via Sparkle (nd7.dev/aim/appcast.xml).")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { updater.automaticallyChecksForUpdates },
                            set: { updater.automaticallyChecksForUpdates = $0 }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                .padding(12)
                .background(Color.primary.opacity(0.045), in: .rect(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private var footerBar: some View {
        HStack {
            if state.step != .connect {
                Button("Back") {
                    if let prev = OnboardingState.Step(rawValue: state.step.rawValue - 1) {
                        state.step = prev
                    }
                }
            } else {
                Button("Skip for Now") {
                    onFinish()
                }
                .foregroundStyle(.secondary)
            }

            Spacer()

            if state.step != .ready {
                Button("Continue") {
                    if let next = OnboardingState.Step(rawValue: state.step.rawValue + 1) {
                        state.step = next
                    }
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("Start Using Aim") {
                    onFinish()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    private func agentSubtitle(_ agent: OnboardingAgentStatus) -> String {
        if !agent.isDetected {
            return "Not detected"
        }
        if agent.isConnected {
            return "Hooks + nd7 MCP + Aim skill wired"
        }
        var wired: [String] = []
        var missing: [String] = []
        if agent.hooksWired { wired.append("Hooks") } else { missing.append("hooks") }
        if agent.mcpWired { wired.append("nd7 MCP") } else { missing.append("nd7 MCP") }
        if agent.skillWired { wired.append("Aim skill") } else { missing.append("Aim skill") }
        if wired.isEmpty {
            return agent.binaryPath ?? "Detected · ready to connect"
        }
        return "\(wired.joined(separator: " + ")) wired · \(missing.joined(separator: " + ")) missing"
    }

    @ViewBuilder
    private func statusBadge(for agent: OnboardingAgentStatus) -> some View {
        if !agent.isDetected {
            Text("Not installed")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        } else if agent.isConnected {
            Label("Connected", systemImage: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.green)
        } else {
            Label("Detected", systemImage: "sparkle")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.orange)
        }
    }

    private func shortcutRow(_ keys: String, _ label: String) -> some View {
        HStack(spacing: 12) {
            Text(keys)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .frame(width: 84, alignment: .leading)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.08), in: .rect(cornerRadius: 5, style: .continuous))
            Text(label)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
            Spacer()
        }
    }
}
