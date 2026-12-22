import CryptoKit
import Darwin
import Foundation

/// Resolves `aimd`'s runtime socket directory, locates the `aimd` executable,
/// and autostarts `aimd` as an independent macOS `launchd` LaunchAgent
/// (`PPID = 1`) so quitting, crashing, or upgrading `Aim.app` never kills
/// running shells or coding agents.
public enum Nd7dLocator {
    /// Resolves the socket run directory containing `owner.sock` and `aimd.sock`.
    ///
    /// Precedence:
    /// 1. `--socket-dir <path>` / `--socket-dir=<path>` CLI argument
    /// 2. `--run-dir <path>` / `--run-dir=<path>` CLI argument
    /// 3. `ND7_SOCKET_DIR` environment variable
    /// 4. `ND7_RUN_DIR` environment variable (matching `aim` CLI / `aimd`)
    /// 5. `<passwd-home>/.nd7/run`
    public static func resolveRunDir(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let cliDir = extractFlagValue("--socket-dir", from: arguments)
            ?? extractFlagValue("--run-dir", from: arguments)
        {
            return URL(fileURLWithPath: cliDir, isDirectory: true)
        }
        if let envDir = environment["ND7_SOCKET_DIR"], !envDir.isEmpty {
            return URL(fileURLWithPath: envDir, isDirectory: true)
        }
        if let envDir = environment["ND7_RUN_DIR"], !envDir.isEmpty {
            return URL(fileURLWithPath: envDir, isDirectory: true)
        }
        return defaultRunDir()
    }

    /// Returns `true` when `arg` is a GUI launch flag accepted directly by
    /// `Aim.app/Contents/MacOS/Aim` (as opposed to an `aim` CLI subcommand).
    public static func isKnownGUIFlag(_ arg: String) -> Bool {
        arg == "--config"
            || arg.hasPrefix("--config=")
            || arg == "--socket-dir"
            || arg.hasPrefix("--socket-dir=")
            || arg == "--run-dir"
            || arg.hasPrefix("--run-dir=")
            || arg == "--local"
            || arg == "--seed-demo"
            || arg.hasPrefix("--bench")
            || arg.hasPrefix("-psn_")
            || arg.hasPrefix("-Apple")
            || arg.hasPrefix("-NS")
            || arg.hasPrefix("-com.apple.")
    }

    private static func extractFlagValue(_ flag: String, from arguments: [String]) -> String? {
        let prefix = "\(flag)="
        for (idx, arg) in arguments.enumerated() {
            if arg == flag, idx + 1 < arguments.count {
                let value = arguments[idx + 1]
                if !value.isEmpty {
                    return value
                }
            }
            if arg.hasPrefix(prefix) {
                let value = String(arg.dropFirst(prefix.count))
                if !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    /// Default run directory `<passwd-home>/.nd7/run`.
    public static func defaultRunDir() -> URL {
        URL(fileURLWithPath: passwdHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".nd7/run", isDirectory: true)
    }

    /// Returns `<runDir>/owner.sock`.
    public static func ownerSocketURL(runDir: URL) -> URL {
        runDir.appendingPathComponent("owner.sock", isDirectory: false)
    }

    /// Deterministic `launchd` job label for a given `runDir`:
    /// `dev.nd7.aimd.<16-hex-sha256>`.
    public static func launchdLabel(for runDir: URL) -> String {
        "dev.nd7.aimd.\(runDirHash(runDir))"
    }

    /// Short 16-hex SHA-256 fingerprint of a canonicalized `runDir` path.
    public static func runDirHash(_ runDir: URL) -> String {
        let normalized = normalizedPath(runDir)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Directory holding Aim's managed `launchd` plist files:
    /// `~/Library/Application Support/dev.nd7.aim/launchd`.
    public static func launchdPlistDirectory() -> URL {
        URL(fileURLWithPath: passwdHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support/dev.nd7.aim/launchd", isDirectory: true)
    }

    /// Computes the `PATH` exported to `aimd` (and inherited by its shells).
    ///
    /// When `aimd` lives inside `Aim.app/Contents/MacOS/aimd` and the dedicated
    /// `Aim.app/Contents/Resources/bin` directory exists, prepends
    /// `Contents/Resources/bin` and strips `Contents/MacOS` so the macOS GUI
    /// `Aim` executable is never exposed on shell `PATH` (preventing APFS
    /// case-insensitive `aim` -> `Aim` collisions).
    public static func daemonPathEnvironment(
        daemonURL: URL,
        existingPath: String?,
        fileManager: FileManager = .default
    ) -> String {
        let daemonDirURL = daemonURL.deletingLastPathComponent().standardizedFileURL
        let daemonDir = daemonDirURL.path
        let resourcesBinURL = daemonDirURL
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/bin", isDirectory: true)
        var isDir: ObjCBool = false
        let useResourcesBin = daemonDirURL.lastPathComponent == "MacOS"
            && fileManager.fileExists(atPath: resourcesBinURL.path, isDirectory: &isDir)
            && isDir.boolValue
        let preferredDir = useResourcesBin ? resourcesBinURL.path : daemonDir

        let base = existingPath
            ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        var parts = base
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty && (!useResourcesBin || $0 != daemonDir) }
        if !parts.contains(preferredDir) {
            parts.insert(preferredDir, at: 0)
        }
        // macOS GUI apps inherit a minimal `PATH` (`/usr/bin:/bin:/usr/sbin:/sbin`)
        // from launchd, omitting `~/.local/bin`, Homebrew, and user agent bins.
        // Append standard absolute tool directories when missing so `aimd` can
        // resolve user-installed CLIs (`claude`, `codex`, `gemini`, `opencode`, `agy`).
        let home = passwdHomeDirectory()
        let standardDirs = [
            "\(home)/.local/bin",
            "\(home)/.opencode/bin",
            "\(home)/.bun/bin",
            "\(home)/.cargo/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        for dir in standardDirs where !parts.contains(dir) {
            parts.append(dir)
        }
        return parts.joined(separator: ":")
    }

    /// Builds the `launchd` LaunchAgent plist dictionary for `aimd`.
    public static func makeDaemonLaunchdPlist(
        daemonURL: URL,
        runDir: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: Any] {
        let label = launchdLabel(for: runDir)
        let fullPath = daemonPathEnvironment(
            daemonURL: daemonURL,
            existingPath: environment["PATH"]
        )

        var envVars: [String: String] = [
            "PATH": fullPath,
            "ND7_RUN_DIR": runDir.path,
            "HOME": passwdHomeDirectory(),
        ]
        if let user = environment["USER"], !user.isEmpty {
            envVars["USER"] = user
        }
        let logPath = runDir.appendingPathComponent("aimd.log").path

        return [
            "Label": label,
            "ProgramArguments": [daemonURL.path, "--run-dir", runDir.path],
            "ProcessType": "Interactive",
            "AbandonProcessGroup": true,
            "RunAtLoad": true,
            "KeepAlive": false,
            "EnvironmentVariables": envVars,
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
        ]
    }

    /// Locates the `aimd` binary in priority order:
    /// 1. `AIMD_BIN` environment override
    /// 2. Bundled beside the current executable (`Aim.app/Contents/MacOS/aimd`)
    /// 3. Bundled in the enclosing `Aim.app/Contents/MacOS/aimd` (when called from Helpers)
    /// 4. Repo `target/release/aimd` or `target/debug/aimd` walking upward from cwd/executable
    /// 5. `PATH` lookup
    public static func findDaemonBinary(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executableURL: URL? = Bundle.main.executableURL,
        currentDirectoryURL: URL = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true
        )
    ) -> URL? {
        let fm = FileManager.default
        func isExecutableFile(_ url: URL) -> Bool {
            fm.isExecutableFile(atPath: url.path)
        }

        if let explicit = environment["AIMD_BIN"], !explicit.isEmpty {
            let url = URL(fileURLWithPath: explicit)
            if isExecutableFile(url) { return url }
        }

        if let exe = executableURL {
            let resolved = exe.resolvingSymlinksInPath()
            let sibling = resolved
                .deletingLastPathComponent()
                .appendingPathComponent("aimd")
            if isExecutableFile(sibling) { return sibling }

            // Check enclosing Aim.app/Contents/MacOS/aimd (e.g. from Helpers/Aim Menu Bar.app).
            if let appBundle = enclosingAimAppBundle(from: resolved) {
                let bundled = appBundle.appendingPathComponent("Contents/MacOS/aimd")
                if isExecutableFile(bundled) { return bundled }
            }
        }

        // Walk up from cwd and executable directory to find `target/{release,debug}/aimd`.
        var roots: [URL] = [currentDirectoryURL]
        if let exe = executableURL {
            roots.append(exe.resolvingSymlinksInPath().deletingLastPathComponent())
        }
        for root in roots {
            var cursor = root.standardizedFileURL
            for _ in 0..<8 {
                for rel in ["target/release/aimd", "target/debug/aimd"] {
                    let candidate = cursor.appendingPathComponent(rel)
                    if isExecutableFile(candidate) {
                        return candidate
                    }
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }

        if let pathEnv = environment["PATH"] {
            for entry in pathEnv.split(separator: ":") where !entry.isEmpty {
                let candidate = URL(fileURLWithPath: String(entry), isDirectory: true)
                    .appendingPathComponent("aimd")
                if isExecutableFile(candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    /// Ensures `aimd` is listening on `<runDir>/owner.sock`, autostarting it
    /// via `launchctl bootstrap gui/<uid>` (falling back to `posix_spawn` when
    /// `ND7_NO_LAUNCHD=1`, inside test runners, if `launchctl` fails, or if
    /// `launchd` defers the job as `pending spawn` in `on-demand-only mode`).
    @discardableResult
    public static func ensureDaemonRunning(
        runDir: URL,
        timeoutSeconds: Double = 5.0,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executableURL: URL? = Bundle.main.executableURL
    ) throws -> Nd7dServerVersionResult {
        let sockPath = ownerSocketURL(runDir: runDir).path
        let probeTimeout = min(1.5, max(0.25, timeoutSeconds))
        if let version = probeVersion(socketPath: sockPath, timeoutSeconds: probeTimeout) {
            return version
        }

        guard let daemonURL = findDaemonBinary(
            environment: environment,
            executableURL: executableURL
        ) else {
            throw Nd7dWireError.autostartFailed(
                "could not locate `aimd` binary (checked AIMD_BIN, app bundle, target/, PATH)"
            )
        }

        try? FileManager.default.createDirectory(
            at: runDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let useLaunchd = shouldUseLaunchd(environment: environment, executableURL: executableURL)
        let launchdGrace = min(1.0, max(0.25, timeoutSeconds * 0.25))
        return try ensureDaemonRunning(
            socketPath: sockPath,
            timeoutSeconds: timeoutSeconds,
            launchdGraceSeconds: launchdGrace,
            shouldUseLaunchd: useLaunchd,
            probe: { probeVersion(socketPath: sockPath, timeoutSeconds: probeTimeout) },
            bootstrapLaunchd: {
                bootstrapDaemonViaLaunchd(
                    daemonURL: daemonURL,
                    runDir: runDir,
                    environment: environment
                )
            },
            isLaunchdRunning: { isDaemonLaunchdServiceRunning(runDir: runDir) },
            bootoutLaunchd: { bootoutDaemonJob(runDir: runDir) },
            spawnDetached: {
                try spawnDetached(daemonURL: daemonURL, runDir: runDir, environment: environment)
            }
        )
    }

    static func ensureDaemonRunning(
        socketPath: String,
        timeoutSeconds: Double,
        launchdGraceSeconds: Double,
        shouldUseLaunchd: Bool,
        probe: () -> Nd7dServerVersionResult?,
        bootstrapLaunchd: () -> Bool,
        isLaunchdRunning: () -> Bool,
        bootoutLaunchd: () -> Void,
        spawnDetached: () throws -> Void,
        sleepInterval: Double = 0.025
    ) throws -> Nd7dServerVersionResult {
        if let version = probe() {
            return version
        }

        var startedViaLaunchd = false
        if shouldUseLaunchd {
            startedViaLaunchd = bootstrapLaunchd()
        }
        if !startedViaLaunchd {
            try spawnDetached()
        }

        let start = Date()
        var deadline = start.addingTimeInterval(timeoutSeconds)
        let launchdCheckAt = start.addingTimeInterval(min(launchdGraceSeconds, timeoutSeconds * 0.5))
        var checkedLaunchdSpawn = !startedViaLaunchd

        while Date() < deadline {
            if let version = probe() {
                return version
            }
            if !checkedLaunchdSpawn && Date() >= launchdCheckAt {
                checkedLaunchdSpawn = true
                if !isLaunchdRunning() {
                    // During macOS TAL pre-launch, `gui/<uid>` is in `on-demand-only mode`:
                    // `launchctl bootstrap` returns 0 but defers `RunAtLoad` jobs as
                    // `pending spawn`. Unload the deferred job so it cannot race later,
                    // then spawn `aimd` detached directly.
                    bootoutLaunchd()
                    try spawnDetached()
                    let minPostFallback = Date().addingTimeInterval(min(timeoutSeconds, 2.0))
                    if deadline < minPostFallback {
                        deadline = minPostFallback
                    }
                }
            }
            Thread.sleep(forTimeInterval: sleepInterval)
        }
        if let version = probe() {
            return version
        }
        throw Nd7dWireError.autostartFailed(
            "timed out waiting for aimd to listen at \(socketPath)"
        )
    }

    /// Parses `launchctl print gui/<uid>/<label>` output to determine whether a
    /// service currently has an active running process.
    ///
    /// Only inspects top-level job properties (brace depth 1) so nested blocks
    /// with unrelated `pid = ...` fields cannot false-positive, and treats an
    /// explicit non-running `state` (e.g. `not running`, `spawn scheduled`) as
    /// authoritative.
    public static func isLaunchctlServiceRunning(_ printOutput: String) -> Bool {
        var depth = 0
        var sawTopLevelPID = false
        for rawLine in printOutput.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let opens = trimmed.filter { $0 == "{" }.count
            let closes = trimmed.filter { $0 == "}" }.count
            let effectiveDepth = depth
            depth = max(0, depth + opens - closes)

            guard effectiveDepth == 1, opens == 0, closes == 0 else { continue }
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = trimmed[trimmed.index(after: eq)...]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            if key == "state" {
                return value == "running"
            }
            if key == "pid", let pid = Int(value), pid > 0 {
                sawTopLevelPID = true
            }
        }
        return sawTopLevelPID
    }

    static func isDaemonLaunchdServiceRunning(runDir: URL) -> Bool {
        let target = "gui/\(getuid())/\(launchdLabel(for: runDir))"
        let result = runLaunchctlCapturingOutput(["print", target])
        return result.status == 0 && isLaunchctlServiceRunning(result.stdout)
    }

    /// Best-effort cleanup of the `nd7d` launchd service entry after stopping `nd7d`.
    public static func bootoutDaemonJob(runDir: URL) {
        let label = launchdLabel(for: runDir)
        let domainTarget = "gui/\(getuid())/\(label)"
        _ = runLaunchctl(["bootout", domainTarget])
    }

    /// Probes `server.version` on `socketPath` with a bounded socket I/O timeout
    /// so a stalled or wedged listener can never block the caller indefinitely.
    public static func probeVersion(
        socketPath: String,
        timeoutSeconds: Double = 1.5
    ) -> Nd7dServerVersionResult? {
        guard let client = try? Nd7dControlClient(
            socketPath: socketPath,
            ioTimeoutSeconds: timeoutSeconds
        ) else { return nil }
        defer { client.close() }
        return try? client.call("server.version", params: Nd7dEmptyParams())
    }

    /// Returns the bundled Aim / `aimd` short version string from `Info.plist`, if present.
    public static func bundledDaemonVersion(bundle: Bundle = .main) -> String? {
        guard let raw = bundle.infoDictionary?["CFBundleShortVersionString"] as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Reads the live on-disk `CFBundleShortVersionString` from the enclosing
    /// `Aim.app/Contents/Info.plist` (so long-lived helpers like `AimMenuBar`
    /// see an updated app bundle immediately), falling back to `Bundle.main`.
    public static func liveBundledDaemonVersion(
        executableURL: URL? = Bundle.main.executableURL,
        bundle: Bundle = .main
    ) -> String? {
        if let exe = executableURL?.resolvingSymlinksInPath(),
           let appBundle = enclosingAimAppBundle(from: exe)
        {
            let infoPlist = appBundle.appendingPathComponent("Contents/Info.plist")
            if let data = try? Data(contentsOf: infoPlist),
               let dict = try? PropertyListSerialization.propertyList(
                   from: data, options: [], format: nil
               ) as? [String: Any],
               let raw = dict["CFBundleShortVersionString"] as? String
            {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return bundledDaemonVersion(bundle: bundle)
    }

    /// Returns `true` strictly when `candidate` is a newer semver (including numeric
    /// prerelease components like `0.1.0-canary.8` > `0.1.0-canary.7`, and final
    /// `0.1.0` > `0.1.0-canary.9`) than `current`. Prevents stale helpers from ever
    /// offering to downgrade a newer running `aimd`.
    public static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let a = parseSemver(candidate)
        let b = parseSemver(current)
        if a.core != b.core {
            return a.core.lexicographicallyPrecedes(b.core) == false && a.core != b.core
                ? compareIntArrays(a.core, b.core) > 0
                : false
        }
        switch (a.prerelease.isEmpty, b.prerelease.isEmpty) {
        case (true, true):
            return false
        case (true, false):
            // Stable release is newer than a prerelease of the same core version.
            return true
        case (false, true):
            return false
        case (false, false):
            let count = max(a.prerelease.count, b.prerelease.count)
            for idx in 0..<count {
                if idx >= a.prerelease.count { return false }
                if idx >= b.prerelease.count { return true }
                let lhs = a.prerelease[idx]
                let rhs = b.prerelease[idx]
                if lhs == rhs { continue }
                if let ln = Int(lhs), let rn = Int(rhs) {
                    return ln > rn
                }
                return lhs > rhs
            }
            return false
        }
    }

    private static func parseSemver(_ raw: String) -> (core: [Int], prerelease: [String]) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        // Strip build metadata (+...)
        if let plusIdx = trimmed.firstIndex(of: "+") {
            trimmed = String(trimmed[..<plusIdx])
        }
        let coreStr: String
        let preStr: String?
        if let dashIdx = trimmed.firstIndex(of: "-") {
            coreStr = String(trimmed[..<dashIdx])
            preStr = String(trimmed[trimmed.index(after: dashIdx)...])
        } else {
            coreStr = trimmed
            preStr = nil
        }
        let core = coreStr.split(separator: ".").map { Int($0) ?? 0 }
        let paddedCore = [
            core.count > 0 ? core[0] : 0,
            core.count > 1 ? core[1] : 0,
            core.count > 2 ? core[2] : 0,
        ]
        let prerelease = preStr?.split(separator: ".").map(String.init) ?? []
        return (paddedCore, prerelease)
    }

    private static func compareIntArrays(_ lhs: [Int], _ rhs: [Int]) -> Int {
        for (a, b) in zip(lhs, rhs) where a != b {
            return a > b ? 1 : -1
        }
        return 0
    }

    /// Waits briefly for `<runDir>/owner.sock` to be unlinked after `server.stop`.
    public static func waitForSocketRemoval(socketPath: String, timeoutSeconds: Double = 3.0) {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if !FileManager.default.fileExists(atPath: socketPath) {
                return
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
    }

    /// Gracefully stops the running `aimd` for `runDir` (flushing a session snapshot
    /// unless `discardSnapshot` is `true`), waits for sockets to unlink, and boots
    /// out its launchd job so the next start launches cleanly.
    public static func stopDaemon(
        runDir: URL,
        discardSnapshot: Bool = false,
        timeoutSeconds: Double = 3.0
    ) {
        let sockPath = ownerSocketURL(runDir: runDir).path
        if let client = try? Nd7dControlClient(socketPath: sockPath) {
            let _: Nd7dServerStopResult? = try? client.call(
                "server.stop",
                params: Nd7dServerStopParams(discard: discardSnapshot)
            )
            client.close()
            waitForSocketRemoval(socketPath: sockPath, timeoutSeconds: timeoutSeconds)
        }
        bootoutDaemonJob(runDir: runDir)
    }

    /// Gracefully stops any running `aimd` for `runDir` (saving sessions unless
    /// `discardSnapshot` is `true`) and starts a fresh `aimd` instance.
    @discardableResult
    public static func restartDaemon(
        runDir: URL,
        discardSnapshot: Bool = false,
        timeoutSeconds: Double = 5.0,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executableURL: URL? = Bundle.main.executableURL
    ) throws -> Nd7dServerVersionResult {
        stopDaemon(runDir: runDir, discardSnapshot: discardSnapshot)
        return try ensureDaemonRunning(
            runDir: runDir,
            timeoutSeconds: timeoutSeconds,
            environment: environment,
            executableURL: executableURL
        )
    }

    /// Resolves the enclosing `Aim.app` bundle URL from either `Aim.app` itself
    /// or its nested helper `Aim.app/Contents/Helpers/Aim Menu Bar.app`.
    public static func enclosingAimAppBundle(from url: URL) -> URL? {
        var cursor = url.standardizedFileURL
        for _ in 0..<8 {
            if cursor.lastPathComponent == "Aim.app" {
                return cursor
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        return nil
    }

    // MARK: - Private helpers

    static func shouldUseLaunchd(
        environment: [String: String],
        executableURL: URL?
    ) -> Bool {
        if environment["ND7_NO_LAUNCHD"] == "1" {
            return false
        }
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
        {
            return false
        }
        if let exeName = executableURL?.lastPathComponent.lowercased(),
           exeName.contains("xctest") || exeName.contains("testing-helper")
        {
            return false
        }
        return true
    }

    private static func bootstrapDaemonViaLaunchd(
        daemonURL: URL,
        runDir: URL,
        environment: [String: String]
    ) -> Bool {
        let label = launchdLabel(for: runDir)
        let plistDict = makeDaemonLaunchdPlist(
            daemonURL: daemonURL,
            runDir: runDir,
            environment: environment
        )
        guard let plistURL = writeLaunchdPlist(plistDict, label: label) else {
            return false
        }

        let uid = getuid()
        // Best-effort unload of any stale service entry for this runDir.
        _ = runLaunchctl(["bootout", "gui/\(uid)/\(label)"])
        let status = runLaunchctl(["bootstrap", "gui/\(uid)", plistURL.path])
        return status == 0
    }

    @discardableResult
    static func writeLaunchdPlist(_ dict: [String: Any], label: String) -> URL? {
        let dir = launchdPlistDirectory()
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: .xml,
                options: 0
            )
            let url = dir.appendingPathComponent("\(label).plist")
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    @discardableResult
    static func runLaunchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }

    static func runLaunchctlCapturingOutput(_ arguments: [String]) -> (status: Int32, stdout: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let output = String(data: data, encoding: .utf8) ?? ""
            return (process.terminationStatus, output)
        } catch {
            return (-1, "")
        }
    }

    private static func spawnDetached(
        daemonURL: URL,
        runDir: URL,
        environment: [String: String]
    ) throws {
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

        var env = environment
        env["ND7_RUN_DIR"] = runDir.path
        env["PATH"] = daemonPathEnvironment(daemonURL: daemonURL, existingPath: env["PATH"])

        let argvStrings = [daemonURL.path, "--run-dir", runDir.path]
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = -1
        let rc = posix_spawn(&pid, daemonURL.path, &fileActions, &attributes, &argv, &envp)
        guard rc == 0 else {
            throw Nd7dWireError.autostartFailed(
                "posix_spawn(\(daemonURL.path)) failed (errno \(rc): \(String(cString: strerror(rc))))"
            )
        }
    }

    public static func normalizedPath(_ url: URL) -> String {
        let p = url.standardizedFileURL.path
        if p.count > 1 && p.hasSuffix("/") {
            return String(p.dropLast())
        }
        return p
    }

    static func passwdHomeDirectory() -> String {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            let path = String(cString: dir)
            if !path.isEmpty { return path }
        }
        return NSHomeDirectory()
    }
}

/// Manages the lifecycle of Aim's lightweight `LSUIElement` menu bar companion
/// (`Aim Menu Bar.app`) as an independent `launchd` LaunchAgent.
public enum AimMenuBarLauncher {
    /// Deterministic `launchd` label for the menu bar companion. Uses the clean
    /// `dev.nd7.aim.menubar` label for the default run directory, and a hashed
    /// suffix for isolated test `ND7_RUN_DIR` instances so dev builds never
    /// collide with the user's primary menu bar companion.
    public static func launchdLabel(for runDir: URL) -> String {
        if Nd7dLocator.normalizedPath(runDir) == Nd7dLocator.normalizedPath(Nd7dLocator.defaultRunDir()) {
            return "dev.nd7.aim.menubar"
        }
        return "dev.nd7.aim.menubar.\(Nd7dLocator.runDirHash(runDir))"
    }

    /// Locates the `AimMenuBar` helper executable bundled inside `Aim.app`
    /// (`Aim.app/Contents/Helpers/Aim Menu Bar.app/Contents/MacOS/AimMenuBar`)
    /// or adjacent to the running SwiftPM binary during development.
    public static func findHelperBinary(
        executableURL: URL? = Bundle.main.executableURL
    ) -> URL? {
        let fm = FileManager.default
        guard let exe = executableURL?.resolvingSymlinksInPath() else { return nil }

        if let appBundle = Nd7dLocator.enclosingAimAppBundle(from: exe) {
            let bundled = appBundle.appendingPathComponent(
                "Contents/Helpers/Aim Menu Bar.app/Contents/MacOS/AimMenuBar"
            )
            if fm.isExecutableFile(atPath: bundled.path) {
                return bundled
            }
        }

        let sibling = exe.deletingLastPathComponent().appendingPathComponent("AimMenuBar")
        if fm.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        return nil
    }

    /// Builds the `launchd` LaunchAgent plist dictionary for `AimMenuBar`.
    public static func makeLaunchdPlist(
        helperURL: URL,
        runDir: URL,
        appBundleURL: URL?,
        bundledVersion: String? = Nd7dLocator.liveBundledDaemonVersion(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: Any] {
        let label = launchdLabel(for: runDir)
        var envVars: [String: String] = [
            "ND7_RUN_DIR": runDir.path,
            "HOME": Nd7dLocator.passwdHomeDirectory(),
        ]
        if let appBundleURL {
            envVars["AIM_APP_BUNDLE_PATH"] = appBundleURL.path
        }
        if let bundledVersion, !bundledVersion.isEmpty {
            envVars["AIM_MENUBAR_VERSION"] = bundledVersion
        }
        if let path = environment["PATH"], !path.isEmpty {
            envVars["PATH"] = path
        }
        let logPath = runDir.appendingPathComponent("aim-menubar.log").path

        return [
            "Label": label,
            "ProgramArguments": [helperURL.path],
            "ProcessType": "Interactive",
            "RunAtLoad": true,
            "KeepAlive": false,
            "EnvironmentVariables": envVars,
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
        ]
    }

    /// Returns `true` when the installed LaunchAgent plist at `plistURL` already
    /// points to `expectedHelperPath` and matches `expectedVersion` (so an upgrade
    /// to a newer `Aim.app` version always restarts a stale `AimMenuBar` process).
    public static func installedLaunchdPlistMatches(
        at plistURL: URL,
        expectedHelperPath: String,
        expectedVersion: String?
    ) -> Bool {
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil
              ) as? [String: Any]
        else {
            return false
        }
        guard let args = dict["ProgramArguments"] as? [String],
              args.first == expectedHelperPath
        else {
            return false
        }
        if let expectedVersion, !expectedVersion.isEmpty {
            let env = dict["EnvironmentVariables"] as? [String: String]
            guard env?["AIM_MENUBAR_VERSION"] == expectedVersion else {
                return false
            }
        }
        return true
    }

    /// Reconciles the menu bar companion with `enabled`.
    /// No-op inside unit test processes or when `ND7_NO_LAUNCHD=1`.
    public static func reconcile(
        enabled: Bool,
        runDir: URL,
        executableURL: URL? = Bundle.main.executableURL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard Nd7dLocator.shouldUseLaunchd(environment: environment, executableURL: executableURL) else {
            return
        }
        if enabled {
            startIfNeeded(runDir: runDir, executableURL: executableURL, environment: environment)
        } else {
            stop(runDir: runDir)
        }
    }

    /// Parses `launchctl print gui/<uid>/<label>` output to determine whether the
    /// service currently has an active running process.
    public static func isLaunchctlServiceRunning(_ printOutput: String) -> Bool {
        Nd7dLocator.isLaunchctlServiceRunning(printOutput)
    }

    /// Bootstraps `AimMenuBar` via `launchctl` if not already loaded, revives it
    /// via `launchctl kickstart` when loaded but exited, or restarts it when
    /// `Aim.app` has upgraded to a newer bundled version or different path.
    public static func startIfNeeded(
        runDir: URL,
        executableURL: URL? = Bundle.main.executableURL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard let helperURL = findHelperBinary(executableURL: executableURL) else { return }
        let label = launchdLabel(for: runDir)
        let uid = getuid()
        let target = "gui/\(uid)/\(label)"
        let currentVersion = Nd7dLocator.liveBundledDaemonVersion(executableURL: executableURL)
        let existingPlistURL = Nd7dLocator.launchdPlistDirectory()
            .appendingPathComponent("\(label).plist")

        // If already loaded under launchd AND its plist matches the current helper
        // path & version, kickstart it only if it is not currently running (e.g.
        // exited/crashed with KeepAlive=false). Otherwise bootout & relaunch so
        // upgrades never leave a stale AimMenuBar version running.
        let printResult = Nd7dLocator.runLaunchctlCapturingOutput(["print", target])
        if printResult.status == 0,
           installedLaunchdPlistMatches(
               at: existingPlistURL,
               expectedHelperPath: helperURL.path,
               expectedVersion: currentVersion
           )
        {
            if !isLaunchctlServiceRunning(printResult.stdout) {
                _ = Nd7dLocator.runLaunchctl(["kickstart", target])
            }
            return
        }

        try? FileManager.default.createDirectory(
            at: runDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let appBundle = executableURL.flatMap { Nd7dLocator.enclosingAimAppBundle(from: $0.resolvingSymlinksInPath()) }
        let plist = makeLaunchdPlist(
            helperURL: helperURL,
            runDir: runDir,
            appBundleURL: appBundle,
            bundledVersion: currentVersion,
            environment: environment
        )
        guard let plistURL = Nd7dLocator.writeLaunchdPlist(plist, label: label) else { return }
        _ = Nd7dLocator.runLaunchctl(["bootout", "gui/\(uid)/\(label)"])
        _ = Nd7dLocator.runLaunchctl(["bootstrap", "gui/\(uid)", plistURL.path])
    }

    /// Unloads and terminates the menu bar companion via `launchctl bootout`.
    public static func stop(runDir: URL) {
        let label = launchdLabel(for: runDir)
        _ = Nd7dLocator.runLaunchctl(["bootout", "gui/\(getuid())/\(label)"])
    }
}
