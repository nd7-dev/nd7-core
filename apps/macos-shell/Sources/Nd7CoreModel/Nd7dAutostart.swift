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
    /// 1. `--socket-dir <path>` CLI argument
    /// 2. `ND7_SOCKET_DIR` environment variable
    /// 3. `ND7_RUN_DIR` environment variable (matching `aim` CLI / `aimd`)
    /// 4. `<passwd-home>/.nd7/run`
    public static func resolveRunDir(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let idx = arguments.firstIndex(of: "--socket-dir"), idx + 1 < arguments.count {
            let value = arguments[idx + 1]
            if !value.isEmpty {
                return URL(fileURLWithPath: value, isDirectory: true)
            }
        }
        if let envDir = environment["ND7_SOCKET_DIR"], !envDir.isEmpty {
            return URL(fileURLWithPath: envDir, isDirectory: true)
        }
        if let envDir = environment["ND7_RUN_DIR"], !envDir.isEmpty {
            return URL(fileURLWithPath: envDir, isDirectory: true)
        }
        return defaultRunDir()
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
    /// `ND7_NO_LAUNCHD=1`, inside test runners, or if `launchctl` fails).
    @discardableResult
    public static func ensureDaemonRunning(
        runDir: URL,
        timeoutSeconds: Double = 5.0,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executableURL: URL? = Bundle.main.executableURL
    ) throws -> Nd7dServerVersionResult {
        let sockPath = ownerSocketURL(runDir: runDir).path
        if let version = probeVersion(socketPath: sockPath) {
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

        var startedViaLaunchd = false
        if shouldUseLaunchd(environment: environment, executableURL: executableURL) {
            startedViaLaunchd = bootstrapDaemonViaLaunchd(
                daemonURL: daemonURL,
                runDir: runDir,
                environment: environment
            )
        }
        if !startedViaLaunchd {
            try spawnDetached(daemonURL: daemonURL, runDir: runDir, environment: environment)
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let version = probeVersion(socketPath: sockPath) {
                return version
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        throw Nd7dWireError.autostartFailed(
            "timed out waiting for aimd to listen at \(sockPath)"
        )
    }

    /// Best-effort cleanup of the `nd7d` launchd service entry after stopping `nd7d`.
    public static func bootoutDaemonJob(runDir: URL) {
        let label = launchdLabel(for: runDir)
        let domainTarget = "gui/\(getuid())/\(label)"
        _ = runLaunchctl(["bootout", domainTarget])
    }

    /// Probes `server.version` on `socketPath`; returns `nil` if unreachable.
    public static func probeVersion(socketPath: String) -> Nd7dServerVersionResult? {
        guard let client = try? Nd7dControlClient(socketPath: socketPath) else { return nil }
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

    /// Bootstraps `AimMenuBar` via `launchctl` if not already loaded.
    public static func startIfNeeded(
        runDir: URL,
        executableURL: URL? = Bundle.main.executableURL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard let helperURL = findHelperBinary(executableURL: executableURL) else { return }
        let label = launchdLabel(for: runDir)
        let uid = getuid()

        // If already running under launchd, avoid disturbing it.
        if Nd7dLocator.runLaunchctl(["print", "gui/\(uid)/\(label)"]) == 0 {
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
