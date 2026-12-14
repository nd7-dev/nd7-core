import Darwin
import Foundation

/// A pseudo-terminal with a process on the far side of it.
///
/// A background queue reads the master side; the output and the exit code
/// reach `onOutput` and `onExit` on the main actor, in the order the process
/// wrote them. Everything else happens where the owner calls it.
@MainActor
public final class PtyProcess {
    /// Handed every chunk the process writes.
    public var onOutput: ((Data) -> Void)?

    /// Handed the exit code once, when the process is gone and reaped.
    /// A process `stop()` kills never gets here.
    public var onExit: ((Int32) -> Void)?

    public init() {}

    private var masterFd: Int32 = -1
    private var childPid: pid_t = -1
    private var reader: (any DispatchSourceRead)?
    private let ioQueue = DispatchQueue(label: "dev.nd7.pty.io", qos: .userInteractive)

    /// Opens a pseudo-terminal of `grid` cells and starts `executable` in
    /// `directory` on the far side of it. When `arguments` is `nil`, the
    /// process is invoked as a login shell (`-<basename>`); otherwise it runs
    /// with the given argument vector.
    public func start(
        executable: String,
        arguments: [String]? = nil,
        directory: String,
        grid: GridSize
    ) throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var slaveName = [CChar](repeating: 0, count: 256)
        var size = windowSize(grid)
        guard openpty(&master, &slave, &slaveName, nil, &size) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let slavePath = String(
            decoding: slaveName.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self
        )

        // Neither end of the pair belongs to the child's other programs.
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(slave, F_SETFD, FD_CLOEXEC)

        var argv: [UnsafeMutablePointer<CChar>?]
        if let arguments {
            argv = [strdup(executable)] + arguments.map { strdup($0) } + [nil]
        } else {
            // The leading dash is how a shell is told that it is a login shell,
            // so it reads the profile that sets the user's PATH.
            let argv0 = "-" + URL(fileURLWithPath: executable).lastPathComponent
            argv = [strdup(argv0), nil]
        }
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "nd7"
        if environment["LANG"] == nil {
            environment["LANG"] = "en_US.UTF-8"
        }
        var envp: [UnsafeMutablePointer<CChar>?] =
            environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        // The child gets a session of its own and opens the slave as fd 0, 1
        // and 2 without O_NOCTTY, so the kernel makes it its controlling
        // terminal.
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, slavePath, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&fileActions, STDIN_FILENO, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, STDIN_FILENO, STDERR_FILENO)
        posix_spawn_file_actions_addchdir(&fileActions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF))
        var defaulted = sigset_t()
        sigemptyset(&defaulted)
        sigaddset(&defaulted, SIGPIPE)
        sigaddset(&defaulted, SIGINT)
        sigaddset(&defaulted, SIGQUIT)
        sigaddset(&defaulted, SIGCHLD)
        posix_spawnattr_setsigdefault(&attributes, &defaulted)

        var pid: pid_t = -1
        let spawned = posix_spawn(&pid, executable, &fileActions, &attributes, &argv, &envp)
        close(slave)
        guard spawned == 0 else {
            close(master)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(spawned))
        }

        masterFd = master
        childPid = pid
        startReading(master)
    }

    /// Writes bytes to the terminal, which is what the process reads.
    public func write(_ data: Data) {
        guard masterFd >= 0, !data.isEmpty else { return }
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(masterFd, base + offset, buffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR || errno == EAGAIN {
                    continue
                } else {
                    return
                }
            }
        }
    }

    /// Tells the terminal driver how many cells it now holds, which sends the
    /// process a `SIGWINCH`.
    public func resize(to grid: GridSize) {
        guard masterFd >= 0 else { return }
        var size = windowSize(grid)
        _ = ioctl(masterFd, UInt(TIOCSWINSZ), &size)
    }

    /// Hangs the process up, reaps it and closes the terminal. Stopping twice
    /// does nothing the second time.
    public func stop() {
        stopReading()
        guard childPid > 0 else { return }
        let pid = childPid
        childPid = -1
        kill(pid, SIGHUP)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
    }

    /// Queries the live working directory of the child process via macOS
    /// `proc_pidinfo(PROC_PIDVNODEPATHINFO)`. Returns `nil` when no process is
    /// running or the path cannot be read.
    public var currentWorkingDirectory: String? {
        guard childPid > 0 else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let written = proc_pidinfo(childPid, PROC_PIDVNODEPATHINFO, 0, &info, size)
        guard written == size else { return nil }
        return withUnsafePointer(to: info.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cStr in
                let path = String(cString: cStr)
                return path.isEmpty ? nil : path
            }
        }
    }

    private func windowSize(_ grid: GridSize) -> winsize {
        winsize(
            ws_row: UInt16(clamping: grid.rows),
            ws_col: UInt16(clamping: grid.columns),
            ws_xpixel: 0,
            ws_ypixel: 0
        )
    }

    /// Drains the master side on `ioQueue` and forwards what it finds. The
    /// descriptor belongs to the source from here on: only the source's
    /// cancel handler closes it, once no read of its own is left running.
    private func startReading(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        // Both handlers run on `ioQueue`, so they are marked as leaving the
        // main actor rather than inheriting it from here.
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { @Sendable [weak self] in
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count > 0 {
                    let chunk = Data(buffer[..<count])
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.onOutput?(chunk) }
                    }
                } else if count < 0, errno == EINTR {
                    continue
                } else if count < 0, errno == EAGAIN {
                    return
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.finish() }
                    }
                    return
                }
            }
        }
        source.setCancelHandler { @Sendable in close(fd) }
        reader = source
        source.resume()
    }

    /// The far side is closed: the process has gone on its own.
    private func finish() {
        guard reader != nil else { return }
        stopReading()
        var status: Int32 = 0
        waitpid(childPid, &status, 0)
        childPid = -1
        onExit?((status & 0x7f) == 0 ? (status >> 8) & 0xff : 1)
    }

    private func stopReading() {
        reader?.cancel()
        reader = nil
        masterFd = -1
    }
}
