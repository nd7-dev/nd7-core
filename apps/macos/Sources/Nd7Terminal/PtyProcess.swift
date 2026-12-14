import Darwin
import Foundation

/// Owns a local POSIX pseudo-terminal (`openpty` + `fork`/`exec`) running `/bin/zsh -l`
/// (or a custom argv for benchmarking) and streams output on a background dispatch queue.
final class PtyProcess {
    private var masterFd: Int32 = -1
    private var childPid: pid_t = -1
    private var readSource: DispatchSourceRead?
    private let ioQueue = DispatchQueue(label: "dev.nd7.pty.io", qos: .userInteractive)

    var onOutput: ((Data) -> Void)?
    var onExit: ((Int32) -> Void)?

    deinit {
        stop()
    }

    /// Spawn a child process attached to a fresh PTY sized to `(cols, rows)`.
    func start(
        executable: String = "/bin/zsh",
        arguments: [String] = ["-l"],
        cols: UInt16,
        rows: UInt16,
        pixelWidth: UInt16 = 0,
        pixelHeight: UInt16 = 0
    ) throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var slaveNameBuf = [CChar](repeating: 0, count: 256)
        var ws = winsize(
            ws_row: rows,
            ws_col: cols,
            ws_xpixel: pixelWidth,
            ws_ypixel: pixelHeight
        )

        guard openpty(&master, &slave, &slaveNameBuf, nil, &ws) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let slavePath = String(cString: slaveNameBuf)

        // Prevent master/slave fds from leaking across exec.
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)
        _ = fcntl(slave, F_SETFD, FD_CLOEXEC)

        let argvStrings = [executable] + arguments
        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]

        var envMap = ProcessInfo.processInfo.environment
        envMap["TERM"] = "xterm-256color"
        envMap["COLORTERM"] = "truecolor"
        envMap["TERM_PROGRAM"] = "nd7"
        if envMap["LANG"] == nil {
            envMap["LANG"] = "en_US.UTF-8"
        }
        let envStrings = envMap.map { "\($0.key)=\($0.value)" }
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]

        defer {
            cArgv.forEach { if let p = $0 { free(p) } }
            cEnvp.forEach { if let p = $0 { free(p) } }
        }

        // Configure posix_spawn: new session (setsid) + open slave TTY on fd 0/1/2
        // without O_NOCTTY so the kernel assigns it as the child's controlling TTY.
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, slavePath, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&fileActions, STDIN_FILENO, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, STDIN_FILENO, STDERR_FILENO)

        var spawnAttr: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttr)
        defer { posix_spawnattr_destroy(&spawnAttr) }
        let spawnFlags: Int16 = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF)
        posix_spawnattr_setflags(&spawnAttr, spawnFlags)
        var defaultSigs = sigset_t()
        sigemptyset(&defaultSigs)
        sigaddset(&defaultSigs, SIGPIPE)
        sigaddset(&defaultSigs, SIGINT)
        sigaddset(&defaultSigs, SIGQUIT)
        sigaddset(&defaultSigs, SIGCHLD)
        posix_spawnattr_setsigdefault(&spawnAttr, &defaultSigs)

        var pid: pid_t = -1
        let rc = posix_spawn(&pid, executable, &fileActions, &spawnAttr, &cArgv, &cEnvp)
        close(slave)
        if rc != 0 {
            close(master)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(rc))
        }

        // Put master fd in non-blocking mode for DispatchSourceRead.
        let flags = fcntl(master, F_GETFL)
        if flags >= 0 {
            _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        }

        self.masterFd = master
        self.childPid = pid

        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainReadable()
        }
        source.setCancelHandler { [weak self] in
            guard let self else { return }
            if self.masterFd >= 0 {
                close(self.masterFd)
                self.masterFd = -1
            }
        }
        self.readSource = source
        source.resume()
    }

    /// Write raw bytes to the PTY master fd.
    func write(_ data: UnsafeBufferPointer<UInt8>) {
        guard masterFd >= 0, let base = data.baseAddress, data.count > 0 else { return }
        var offset = 0
        while offset < data.count {
            let n = Darwin.write(masterFd, base.advanced(by: offset), data.count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && (errno == EINTR || errno == EAGAIN) {
                continue
            } else {
                break
            }
        }
    }

    func write(_ bytes: [UInt8]) {
        bytes.withUnsafeBufferPointer { write($0) }
    }

    /// Notify the PTY kernel driver of a grid/pixel resize (`TIOCSWINSZ` -> `SIGWINCH`).
    func resize(cols: UInt16, rows: UInt16, pixelWidth: UInt16, pixelHeight: UInt16) {
        guard masterFd >= 0 else { return }
        var ws = winsize(
            ws_row: rows,
            ws_col: cols,
            ws_xpixel: pixelWidth,
            ws_ypixel: pixelHeight
        )
        _ = ioctl(masterFd, UInt(TIOCSWINSZ), &ws)
    }

    /// Terminate the child process and close the PTY.
    func stop() {
        if let src = readSource {
            readSource = nil
            src.cancel()
        } else if masterFd >= 0 {
            close(masterFd)
            masterFd = -1
        }
        if childPid > 0 {
            let pid = childPid
            childPid = -1
            kill(pid, SIGHUP)
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
        }
    }

    private func drainReadable() {
        guard masterFd >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(masterFd, &buf, buf.count)
            if n > 0 {
                let chunk = Data(bytes: buf, count: n)
                onOutput?(chunk)
            } else if n == 0 {
                handleEof()
                return
            } else {
                let err = errno
                if err == EAGAIN || err == EINTR {
                    return
                }
                handleEof()
                return
            }
        }
    }

    private func handleEof() {
        if let src = readSource {
            readSource = nil
            src.cancel()
        }
        var status: Int32 = 0
        if childPid > 0 {
            _ = waitpid(childPid, &status, 0)
            childPid = -1
        }
        let exitCode = (status & 0x7f) == 0 ? ((status >> 8) & 0xff) : 1
        onExit?(exitCode)
    }
}
