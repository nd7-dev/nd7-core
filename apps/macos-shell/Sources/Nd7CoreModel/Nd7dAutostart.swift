import Darwin
import Foundation

/// Resolves `nd7d`'s runtime socket directory, locates the `nd7d` executable,
/// and autostarts `nd7d` detached (in its own session via `POSIX_SPAWN_SETSID`)
/// so the daemon outlives `Aim.app` when the user quits Aim.
public enum Nd7dLocator {
    /// Resolves the socket run directory containing `owner.sock` and `nd7d.sock`.
    ///
    /// Precedence:
    /// 1. `--socket-dir <path>` CLI argument
    /// 2. `ND7_SOCKET_DIR` environment variable
    /// 3. `ND7_RUN_DIR` environment variable (matching `nd7` CLI / `nd7d`)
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
        return URL(fileURLWithPath: passwdHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".nd7/run", isDirectory: true)
    }

    /// Returns `<runDir>/owner.sock`.
    public static func ownerSocketURL(runDir: URL) -> URL {
        runDir.appendingPathComponent("owner.sock", isDirectory: false)
    }

    /// Locates the `nd7d` binary in priority order:
    /// 1. `ND7D_BIN` environment override
    /// 2. Bundled beside the current executable (`Aim.app/Contents/MacOS/nd7d`)
    /// 3. Repo `target/release/nd7d` or `target/debug/nd7d` walking upward from cwd/executable
    /// 4. `PATH` lookup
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

        if let explicit = environment["ND7D_BIN"], !explicit.isEmpty {
            let url = URL(fileURLWithPath: explicit)
            if isExecutableFile(url) { return url }
        }

        if let exe = executableURL {
            let sibling = exe.resolvingSymlinksInPath()
                .deletingLastPathComponent()
                .appendingPathComponent("nd7d")
            if isExecutableFile(sibling) { return sibling }
        }

        // Walk up from cwd and executable directory to find `target/{release,debug}/nd7d`.
        var roots: [URL] = [currentDirectoryURL]
        if let exe = executableURL {
            roots.append(exe.resolvingSymlinksInPath().deletingLastPathComponent())
        }
        for root in roots {
            var cursor = root.standardizedFileURL
            for _ in 0..<8 {
                for rel in ["target/release/nd7d", "target/debug/nd7d"] {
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
                    .appendingPathComponent("nd7d")
                if isExecutableFile(candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    /// Ensures `nd7d` is listening on `<runDir>/owner.sock`, autostarting it
    /// detached if not already running.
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
                "could not locate `nd7d` binary (checked ND7D_BIN, app bundle, target/, PATH)"
            )
        }

        try spawnDetached(daemonURL: daemonURL, runDir: runDir, environment: environment)

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let version = probeVersion(socketPath: sockPath) {
                return version
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        throw Nd7dWireError.autostartFailed(
            "timed out waiting for nd7d to listen at \(sockPath)"
        )
    }

    /// Probes `server.version` on `socketPath`; returns `nil` if unreachable.
    public static func probeVersion(socketPath: String) -> Nd7dServerVersionResult? {
        guard let client = try? Nd7dControlClient(socketPath: socketPath) else { return nil }
        defer { client.close() }
        return try? client.call("server.version", params: Nd7dEmptyParams())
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
        // Put nd7d in its own session (`setsid`) so quitting Aim.app never kills it.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

        var env = environment
        env["ND7_RUN_DIR"] = runDir.path
        // Make sure bundled `nd7` / `nd7d` directory is on PATH so shells inside
        // Aim.app can immediately invoke `nd7 ls`, `nd7 grant`, etc.
        let daemonDir = daemonURL.deletingLastPathComponent().path
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        if !existingPath.split(separator: ":").contains(Substring(daemonDir)) {
            env["PATH"] = "\(daemonDir):\(existingPath)"
        }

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

    private static func passwdHomeDirectory() -> String {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            let path = String(cString: dir)
            if !path.isEmpty { return path }
        }
        return NSHomeDirectory()
    }
}
