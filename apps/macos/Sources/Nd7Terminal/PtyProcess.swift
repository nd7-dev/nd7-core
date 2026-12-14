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
        var ws = winsize(
            ws_row: rows,
            ws_col: cols,
            ws_xpixel: pixelWidth,
            ws_ypixel: pixelHeight
        )

        guard openpty(&master, &slave, nil, nil, &ws) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        // Prevent master fd from leaking into child processes.
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)

        // Prepare C argv/envp BEFORE fork (async-signal-safe).
        let argvStrings = [executable] + arguments
        let cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]

        var envMap = ProcessInfo.processInfo.environment
        envMap["TERM"] = "xterm-256color"
        envMap["COLORTERM"] = "truecolor"
        envMap["TERM_PROGRAM"] = "nd7"
        if envMap["LANG"] == nil {
            envMap["LANG"] = "en_US.UTF-8"
        }
        let envStrings = envMap.map { "\($0.key)=\($0.value)" }
        let cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]

        let pid = fork()
        if pid < 0 {
            let err = errno
            close(master)
            close(slave)
            cArgv.forEach { if let p = $0 { free(p) } }
            cEnvp.forEach { if let p = $0 { free(p) } }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        if pid == 0 {
            // Child process: become session leader and attach slave as controlling TTY.
            close(master)
            _ = setsid()
            _ = ioctl(slave, UInt(TIOCSCTTY), 0)
            dup2(slave, STDIN_FILENO)
            dup2(slave, STDOUT_FILENO)
            dup2(slave, STDERR_FILENO)
            if slave > STDERR_FILENO {
                close(slave)
            }
            // Reset default signal handlers inherited from GUI parent.
            signal(SIGPIPE, SIG_DFL)
            signal(SIGINT, SIG_DFL)
            signal(SIGQUIT, SIG_DFL)
            signal(SIGCHLD, SIG_DFL)

            execve(executable, cArgv, cEnvp)
            _exit(127)
        }

        // Parent process.
        close(slave)
        cArgv.forEach { if let p = $0 { free(p) } }
        cEnvp.forEach { if let p = $0 { free(p) } }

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
