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

    private nonisolated(unsafe) var childPid: pid_t = -1
    private nonisolated(unsafe) var fdController: FDController?
    private var wasStopped = false
    private let ioQueue = DispatchQueue(label: "dev.nd7.pty.io", qos: .userInteractive)

    deinit {
        fdController?.close()
        let pid = childPid
        if pid > 0 {
            Self.reapChildAsync(pid: pid, terminate: true)
        }
    }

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

        wasStopped = false
        childPid = pid
        let controller = FDController(fd: master, queue: ioQueue)
        fdController = controller
        controller.start(
            onOutput: { [weak self] chunk in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.onOutput?(chunk) }
                }
            },
            onEOF: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.finish() }
                }
            }
        )
    }

    /// Writes bytes to the terminal asynchronously on `ioQueue` without blocking
    /// or busy-spinning the main actor.
    public func write(_ data: Data) {
        guard !data.isEmpty else { return }
        fdController?.enqueueWrite(data)
    }

    /// Tells the terminal driver how many cells it now holds, which sends the
    /// process a `SIGWINCH`.
    public func resize(to grid: GridSize) {
        fdController?.resize(windowSize(grid))
    }

    /// Hangs the process up, reaps it asynchronously off the main actor, and
    /// closes the terminal. Stopping twice does nothing the second time.
    public func stop() {
        wasStopped = true
        stopReading()
        guard childPid > 0 else { return }
        let pid = childPid
        childPid = -1
        Self.reapChildAsync(pid: pid, terminate: true)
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

    /// The far side is closed: the process has gone on its own.
    private func finish() {
        guard fdController != nil else { return }
        stopReading()
        guard childPid > 0 else { return }
        let pid = childPid
        childPid = -1
        Self.reapChildAsync(pid: pid, terminate: false) { [weak self] code in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.wasStopped else { return }
                    self.onExit?(code)
                }
            }
        }
    }

    private func stopReading() {
        fdController?.close()
        fdController = nil
    }

    /// Reaps `pid` on a background queue so `@MainActor` never blocks in `waitpid`.
    /// When `terminate` is `true`, sends `SIGHUP` first and escalates to `SIGKILL`
    /// if the child ignores hangup after a brief grace period.
    private nonisolated static func reapChildAsync(
        pid: pid_t,
        terminate: Bool,
        onReaped: (@Sendable (Int32) -> Void)? = nil
    ) {
        DispatchQueue.global(qos: .utility).async {
            if terminate {
                _ = kill(-pid, SIGHUP)
                _ = kill(pid, SIGHUP)
            }

            var status: Int32 = 0
            let pollIntervalUs: useconds_t = 5_000 // 5ms
            let maxPolls = terminate ? 60 : 40 // ~300ms grace for SIGHUP, ~200ms for natural exit
            var reaped = false

            for _ in 0..<maxPolls {
                let rc = waitpid(pid, &status, WNOHANG)
                if rc == pid {
                    reaped = true
                    break
                } else if rc < 0 {
                    if errno == EINTR { continue }
                    // ECHILD: already reaped.
                    reaped = true
                    break
                }
                usleep(pollIntervalUs)
            }

            if !reaped {
                if terminate {
                    _ = kill(-pid, SIGKILL)
                    _ = kill(pid, SIGKILL)
                }
                while true {
                    let rc = waitpid(pid, &status, 0)
                    if rc == pid || (rc < 0 && errno != EINTR) {
                        break
                    }
                }
            }

            let exitCode: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 1
            onReaped?(exitCode)
        }
    }

    /// Serializes all master-FD operations (`read`, non-blocking `write` with
    /// `DispatchSourceWrite` backpressure, `ioctl`, and final `close`) on `ioQueue`
    /// so `close(fd)` never races an active read/write or blocks `@MainActor`.
    internal final class FDController: @unchecked Sendable {
        private let fd: Int32
        private let queue: DispatchQueue
        private var closed = false
        private var activeSources = 0
        private var descriptorCloseCount = 0
        private var reader: (any DispatchSourceRead)?
        private var writer: (any DispatchSourceWrite)?
        private var writeBuffer = Data()
        private var writeOffset = 0

        init(fd: Int32, queue: DispatchQueue) {
            self.fd = fd
            self.queue = queue
            let flags = fcntl(fd, F_GETFL)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
        }

        func start(
            onOutput: @escaping @Sendable (Data) -> Void,
            onEOF: @escaping @Sendable () -> Void
        ) {
            queue.async { [self] in
                guard !closed else { return }
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                activeSources += 1
                source.setEventHandler { [weak self] in
                    guard let self, !self.closed else { return }
                    var buffer = [UInt8](repeating: 0, count: 65536)
                    while true {
                        let count = Darwin.read(self.fd, &buffer, buffer.count)
                        if count > 0 {
                            onOutput(Data(buffer[..<count]))
                        } else if count < 0, errno == EINTR {
                            continue
                        } else if count < 0, errno == EAGAIN {
                            return
                        } else {
                            if let r = self.reader {
                                self.reader = nil
                                r.cancel()
                            }
                            onEOF()
                            return
                        }
                    }
                }
                source.setCancelHandler { [self] in
                    self.releaseSourceOnQueue()
                }
                reader = source
                source.resume()
            }
        }

        func enqueueWrite(_ data: Data) {
            queue.async { [self] in
                guard !closed else { return }
                if writeOffset > 0, writeOffset >= writeBuffer.count {
                    writeBuffer.removeAll(keepingCapacity: true)
                    writeOffset = 0
                }
                writeBuffer.append(data)
                drainWriteBufferOnQueue()
            }
        }

        func resize(_ size: winsize) {
            queue.async { [self] in
                guard !closed else { return }
                var mutableSize = size
                _ = ioctl(fd, UInt(TIOCSWINSZ), &mutableSize)
            }
        }

        func close() {
            queue.async { [self] in
                guard !closed else { return }
                closed = true
                writeBuffer.removeAll(keepingCapacity: false)
                writeOffset = 0
                if let r = reader {
                    reader = nil
                    r.cancel()
                }
                if let w = writer {
                    writer = nil
                    w.cancel()
                }
                if activeSources == 0 {
                    descriptorCloseCount += 1
                    Darwin.close(fd)
                }
            }
        }

        internal func descriptorCloseCountForTesting() -> Int {
            queue.sync { descriptorCloseCount }
        }

        private func drainWriteBufferOnQueue() {
            guard !closed else { return }
            while writeOffset < writeBuffer.count {
                let remaining = writeBuffer.count - writeOffset
                let result: (written: Int, err: Int32) = writeBuffer.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return (0, 0) }
                    let n = Darwin.write(fd, base.advanced(by: writeOffset), remaining)
                    return (n, n < 0 ? errno : 0)
                }
                if result.written > 0 {
                    writeOffset += result.written
                } else if result.written < 0, result.err == EINTR {
                    continue
                } else if result.written < 0, result.err == EAGAIN || result.err == EWOULDBLOCK {
                    ensureWriteSourceOnQueue()
                    return
                } else {
                    writeBuffer.removeAll(keepingCapacity: false)
                    writeOffset = 0
                    cancelWriteSourceOnQueue()
                    return
                }
            }
            writeBuffer.removeAll(keepingCapacity: false)
            writeOffset = 0
            cancelWriteSourceOnQueue()
        }

        private func ensureWriteSourceOnQueue() {
            guard writer == nil, !closed else { return }
            let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            activeSources += 1
            source.setEventHandler { [weak self] in
                self?.drainWriteBufferOnQueue()
            }
            source.setCancelHandler { [self] in
                self.releaseSourceOnQueue()
            }
            writer = source
            source.resume()
        }

        private func cancelWriteSourceOnQueue() {
            if let w = writer {
                writer = nil
                w.cancel()
            }
        }

        private func releaseSourceOnQueue() {
            activeSources -= 1
            if closed && activeSources == 0 {
                descriptorCloseCount += 1
                Darwin.close(fd)
            }
        }
    }
}
