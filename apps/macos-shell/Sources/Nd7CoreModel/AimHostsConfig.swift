import Darwin
import Foundation

@_silgen_name("flock")
private func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Validation error returned by `AimHostsConfig.validateHostAlias(_:)` and
/// `AimHostsConfig.validateSSHTarget(_:)`.
public struct AimHostValidationError: Error, LocalizedError, Equatable, Sendable,
    CustomStringConvertible, ExpressibleByStringLiteral
{
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public init(stringLiteral value: String) {
        self.message = value
    }

    public var errorDescription: String? { message }
    public var description: String { message }
}

/// Helpers for reading/updating `~/.config/aim/hosts.toml` (`ignored_ssh_hosts`)
/// and validating host aliases / SSH targets identically to `crates/aimd/src/remote/ssh_config.rs`.
public enum AimHostsConfig {
    /// Returns the default `hosts.toml` path matching `aimd`:
    /// `$XDG_CONFIG_HOME/aim/hosts.toml` when set and non-empty, otherwise `~/.config/aim/hosts.toml`.
    public static func defaultURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true)
                .appendingPathComponent("aim", isDirectory: true)
                .appendingPathComponent("hosts.toml", isDirectory: false)
        }
        return home
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("aim", isDirectory: true)
            .appendingPathComponent("hosts.toml", isDirectory: false)
    }

    /// Reads and returns the sorted, deduplicated `ignored_ssh_hosts` array from `hosts.toml`.
    /// Returns `[]` if the file is missing, unreadable, or malformed.
    public static func loadIgnoredSSHHosts(from url: URL = defaultURL()) -> [String] {
        guard FileManager.default.fileExists(atPath: url.path),
              let source = try? String(contentsOf: url, encoding: .utf8)
        else {
            return []
        }
        return parseIgnoredSSHHosts(from: source)
    }

    /// Pure parser extracting sorted, deduplicated `ignored_ssh_hosts` from a `hosts.toml` string.
    public static func parseIgnoredSSHHosts(from source: String) -> [String] {
        guard let root = try? TomlParser.parse(source),
              let values = root["ignored_ssh_hosts"]?.arrayValue
        else {
            return []
        }
        let strings = values.compactMap(\.stringValue)
        return Array(Set(strings)).sorted()
    }

    /// Removes `name` from `ignored_ssh_hosts` in `hosts.toml`, preserving all `[hosts.*]`
    /// tables, comments, formatting, and `0600` permissions via atomic temp-file write + rename.
    public static func unhideSSHHost(_ name: String, at url: URL = defaultURL()) throws {
        try updateIgnoredSSHHosts(at: url) { current in
            current.filter { $0 != name }
        }
    }

    /// Clears `ignored_ssh_hosts` in `hosts.toml`, preserving all `[hosts.*]` tables,
    /// comments, formatting, and `0600` permissions via atomic temp-file write + rename.
    public static func unhideAllSSHHosts(at url: URL = defaultURL()) throws {
        try updateIgnoredSSHHosts(at: url) { _ in [] }
    }

    /// Validates a host alias name used in `hosts.toml` and `aim @<alias>`.
    /// Matches `validate_host_alias` in `crates/aimd/src/remote/ssh_config.rs`.
    public static func validateHostAlias(_ raw: String) -> Result<String, AimHostValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(trimmed.utf8)
        if bytes.isEmpty || bytes.count > 64 {
            return .failure(AimHostValidationError("host name must be 1..=64 characters"))
        }
        if trimmed == "local" || trimmed == "all" {
            return .failure(AimHostValidationError("`\(trimmed)` is a reserved host name"))
        }
        if trimmed.hasPrefix("-") {
            return .failure(AimHostValidationError("host name must not start with '-'"))
        }
        let isValid = bytes.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) // 0-9
                || (b >= 0x41 && b <= 0x5A) // A-Z
                || (b >= 0x61 && b <= 0x7A) // a-z
                || b == 0x2D // '-'
                || b == 0x5F // '_'
                || b == 0x2E // '.'
        }
        if !isValid {
            return .failure(
                AimHostValidationError(
                    "invalid host name `\(trimmed)`: allowed characters are [A-Za-z0-9._-]"
                )
            )
        }
        return .success(trimmed)
    }

    /// Validates an SSH target string (`[ssh://][user@]host[:port]`) structurally to
    /// strictly block OpenSSH option-injection (`-oProxyCommand=...`, `user@-o...`),
    /// shell/`%` metacharacters, and control chars. Preserves `ssh://` when `:port`
    /// is present so `ssh -G` and `ssh` honor the explicit port.
    /// Matches `validate_ssh_target` in `crates/aimd/src/remote/ssh_config.rs`.
    public static func validateSSHTarget(_ raw: String) -> Result<String, AimHostValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(trimmed.utf8)
        if bytes.isEmpty {
            return .failure(AimHostValidationError("SSH target must not be empty"))
        }
        if bytes.count > 256 {
            return .failure(AimHostValidationError("SSH target exceeds 256 bytes"))
        }
        if bytes.contains(where: { $0 < 0x21 || $0 == 0x7F }) {
            return .failure(
                AimHostValidationError(
                    "invalid SSH target `\(trimmed)`: contains whitespace or control characters"
                )
            )
        }

        let isSafeTokenByte: (UInt8) -> Bool = { b in
            (b >= 0x30 && b <= 0x39) // 0-9
                || (b >= 0x41 && b <= 0x5A) // A-Z
                || (b >= 0x61 && b <= 0x7A) // a-z
                || b == 0x2E // '.'
                || b == 0x5F // '_'
                || b == 0x2D // '-'
        }

        let parseNonZeroPort: (String) -> Result<UInt16, AimHostValidationError> = { portStr in
            let pBytes = Array(portStr.utf8)
            guard !pBytes.isEmpty,
                  pBytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let port = UInt16(portStr),
                  port > 0
            else {
                return .failure(
                    AimHostValidationError("invalid SSH target `\(trimmed)`: invalid port `\(portStr)`")
                )
            }
            return .success(port)
        }

        let hadScheme: Bool
        let rest: String
        if trimmed.hasPrefix("ssh://") {
            var r = String(trimmed.dropFirst("ssh://".count))
            while r.hasSuffix("/") {
                r.removeLast()
            }
            if r.isEmpty || r.contains("/") {
                return .failure(AimHostValidationError("invalid ssh:// target `\(trimmed)`"))
            }
            hadScheme = true
            rest = r
        } else {
            if trimmed.contains("://") || trimmed.contains("/") {
                return .failure(
                    AimHostValidationError("invalid SSH target `\(trimmed)`: unsupported scheme or path")
                )
            }
            hadScheme = false
            rest = trimmed
        }

        let userOpt: String?
        let hostPort: String
        if let atIdx = rest.firstIndex(of: "@") {
            let user = String(rest[..<atIdx])
            let hp = String(rest[rest.index(after: atIdx)...])
            let uBytes = Array(user.utf8)
            if uBytes.isEmpty || user.hasPrefix("-") || !uBytes.allSatisfy(isSafeTokenByte) {
                return .failure(
                    AimHostValidationError("invalid SSH target `\(trimmed)`: invalid username `\(user)`")
                )
            }
            userOpt = user
            hostPort = hp
        } else {
            userOpt = nil
            hostPort = rest
        }

        if hostPort.isEmpty {
            return .failure(AimHostValidationError("invalid SSH target `\(trimmed)`: missing host"))
        }

        let host: String
        let portOpt: UInt16?
        if hostPort.hasPrefix("[") {
            guard let closeIdx = hostPort.firstIndex(of: "]") else {
                return .failure(
                    AimHostValidationError("invalid SSH target `\(trimmed)`: unclosed IPv6 bracket")
                )
            }
            let inner = String(hostPort[hostPort.index(after: hostPort.startIndex)..<closeIdx])
            guard isValidIPv6(inner) else {
                return .failure(
                    AimHostValidationError("invalid SSH target `\(trimmed)`: invalid IPv6 address")
                )
            }
            let after = String(hostPort[hostPort.index(after: closeIdx)...])
            if after.isEmpty {
                portOpt = nil
            } else if after.hasPrefix(":") {
                switch parseNonZeroPort(String(after.dropFirst())) {
                case .success(let p): portOpt = p
                case .failure(let err): return .failure(err)
                }
            } else {
                return .failure(
                    AimHostValidationError("invalid SSH target `\(trimmed)`: invalid suffix after IPv6 address")
                )
            }
            host = String(hostPort[...closeIdx])
        } else {
            if hostPort.contains("[") || hostPort.contains("]") {
                return .failure(
                    AimHostValidationError("invalid SSH target `\(trimmed)`: misplaced IPv6 bracket")
                )
            }
            if !hadScheme && isValidIPv6(hostPort) {
                host = hostPort
                portOpt = nil
            } else {
                let hostStr: String
                if let colonIdx = hostPort.firstIndex(of: ":") {
                    hostStr = String(hostPort[..<colonIdx])
                    let portStr = String(hostPort[hostPort.index(after: colonIdx)...])
                    switch parseNonZeroPort(portStr) {
                    case .success(let p): portOpt = p
                    case .failure(let err): return .failure(err)
                    }
                } else {
                    hostStr = hostPort
                    portOpt = nil
                }
                let hBytes = Array(hostStr.utf8)
                if hBytes.isEmpty || hostStr.hasPrefix("-") || hostStr.hasPrefix(".") {
                    return .failure(
                        AimHostValidationError("invalid SSH target `\(trimmed)`: invalid host `\(hostStr)`")
                    )
                }
                if !isValidIPv4(hostStr) && !hBytes.allSatisfy(isSafeTokenByte) {
                    return .failure(
                        AimHostValidationError(
                            "invalid SSH target `\(trimmed)`: host `\(hostStr)` contains disallowed characters"
                        )
                    )
                }
                host = hostStr
            }
        }

        let userPrefix = userOpt.map { "\($0)@" } ?? ""
        let normalized: String
        if let port = portOpt {
            normalized = "ssh://\(userPrefix)\(host):\(port)"
        } else {
            let unbracketedHost: String
            if host.hasPrefix("[") && host.hasSuffix("]") {
                unbracketedHost = String(host.dropFirst().dropLast())
            } else {
                unbracketedHost = host
            }
            normalized = "\(userPrefix)\(unbracketedHost)"
        }
        if normalized.utf8.count > 256 {
            return .failure(AimHostValidationError("SSH target exceeds 256 bytes"))
        }
        return .success(normalized)
    }

    /// Validates a direct QUIC host override (IPv4, IPv6, bracketed `[IPv6]`, or DNS hostname).
    /// Rejects empty values, >256 bytes, whitespace/control chars, schemes (`://`), paths (`/`),
    /// and `host:port` strings (port belongs in `quic_port`).
    /// Matches `validate_quic_host` in `crates/aimd/src/remote/ssh_config.rs`.
    public static func validateQuicHost(_ raw: String) -> Result<String, AimHostValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(trimmed.utf8)
        if bytes.isEmpty {
            return .failure(AimHostValidationError("QUIC host must not be empty"))
        }
        if bytes.count > 256 {
            return .failure(AimHostValidationError("QUIC host exceeds 256 bytes"))
        }
        if bytes.contains(where: { $0 < 0x21 || $0 == 0x7F }) {
            return .failure(
                AimHostValidationError(
                    "invalid QUIC host `\(trimmed)`: contains whitespace or control characters"
                )
            )
        }
        if trimmed.contains("://") || trimmed.contains("/") {
            return .failure(
                AimHostValidationError(
                    "invalid QUIC host `\(trimmed)`: enter a hostname or IP address without scheme or path"
                )
            )
        }
        if trimmed.contains("[") || trimmed.contains("]") {
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let inner = String(trimmed.dropFirst().dropLast())
                if isValidIPv6(inner) {
                    return .success(trimmed)
                }
                return .failure(
                    AimHostValidationError("invalid QUIC host `\(trimmed)`: invalid IPv6 address")
                )
            }
            return .failure(
                AimHostValidationError(
                    "invalid QUIC host `\(trimmed)`: omit port (use QUIC Port) or enter a valid IPv6 address"
                )
            )
        }
        if isValidIPv4(trimmed) || isValidIPv6(trimmed) {
            return .success(trimmed)
        }
        if trimmed.contains(":") {
            return .failure(
                AimHostValidationError(
                    "invalid QUIC host `\(trimmed)`: omit port (use QUIC Port) and enter a hostname or IP address"
                )
            )
        }

        let hostNoDot = trimmed.hasSuffix(".") ? String(trimmed.dropLast()) : trimmed
        let hostBytes = Array(hostNoDot.utf8)
        if hostBytes.isEmpty || hostBytes.count > 253 || trimmed.hasPrefix(".") {
            return .failure(AimHostValidationError("invalid QUIC host `\(trimmed)`: invalid hostname"))
        }
        let labels = hostNoDot.split(separator: ".", omittingEmptySubsequences: false)
        var lastLabel: Substring = ""
        for label in labels {
            let lBytes = Array(label.utf8)
            if lBytes.isEmpty || lBytes.count > 63 {
                return .failure(AimHostValidationError("invalid QUIC host `\(trimmed)`: invalid hostname"))
            }
            let first = lBytes[0]
            let last = lBytes[lBytes.count - 1]
            let isAsciiAlnum: (UInt8) -> Bool = { b in
                (b >= 0x30 && b <= 0x39)
                    || (b >= 0x41 && b <= 0x5A)
                    || (b >= 0x61 && b <= 0x7A)
            }
            if !isAsciiAlnum(first)
                || !isAsciiAlnum(last)
                || !lBytes.allSatisfy({ isAsciiAlnum($0) || $0 == 0x2D })
            {
                return .failure(AimHostValidationError("invalid QUIC host `\(trimmed)`: invalid hostname"))
            }
            lastLabel = label
        }
        if lastLabel.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
            return .failure(
                AimHostValidationError("invalid QUIC host `\(trimmed)`: invalid IP address or hostname")
            )
        }
        return .success(trimmed)
    }

    private static func isValidIPv4(_ s: String) -> Bool {
        var addr = in_addr()
        return s.withCString { Darwin.inet_pton(AF_INET, $0, &addr) == 1 }
    }

    private static func isValidIPv6(_ s: String) -> Bool {
        var addr = in6_addr()
        return s.withCString { Darwin.inet_pton(AF_INET6, $0, &addr) == 1 }
    }

    // MARK: - Private TOML Rewriting & Atomic `0600` Persistence

    private static func withConfigLock<T>(for url: URL, _ body: () throws -> T) throws -> T {
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        let lockURL = dir.appendingPathComponent("\(url.lastPathComponent).lock")
        let lockFD = Darwin.open(lockURL.path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
        guard lockFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        _ = Darwin.fchmod(lockFD, S_IRUSR | S_IWUSR)

        while posixFlock(lockFD, LOCK_EX) != 0 {
            let err = errno
            if err == EINTR { continue }
            _ = Darwin.close(lockFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        defer {
            _ = posixFlock(lockFD, LOCK_UN)
            _ = Darwin.close(lockFD)
        }
        return try body()
    }

    private static func updateIgnoredSSHHosts(
        at url: URL,
        transform: ([String]) -> [String]
    ) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        try withConfigLock(for: url) {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return
            }
            let source = try String(contentsOf: url, encoding: .utf8)
            let root = try TomlParser.parse(source)
            let current = Array(
                Set((root["ignored_ssh_hosts"]?.arrayValue ?? []).compactMap(\.stringValue))
            ).sorted()
            let updated = Array(Set(transform(current))).sorted()
            guard updated != current else {
                return
            }

            let rewritten = rewriteIgnoredSSHHosts(in: source, newHosts: updated)
            // Sanity check that the rewritten TOML parses cleanly before touching disk.
            _ = try TomlParser.parse(rewritten)
            try writeAtomicPrivate(rewritten, to: url)
        }
    }

    /// Rewrites only the top-level `ignored_ssh_hosts = [...]` assignment while leaving
    /// all `[hosts.*]` tables, comments, and formatting untouched.
    static func rewriteIgnoredSSHHosts(in source: String, newHosts: [String]) -> String {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        let hadTrailingNewline = normalized.hasSuffix("\n")
        var lines = normalized.components(separatedBy: "\n")
        if hadTrailingNewline, lines.last == "" {
            lines.removeLast()
        }

        guard let range = findTopLevelIgnoredSSHHostsRange(in: lines) else {
            return source
        }

        if newHosts.isEmpty {
            lines.removeSubrange(range)
            // Avoid leaving leading blank lines if the removed key was at the top of the file.
            if range.lowerBound == 0 {
                while let first = lines.first,
                      first.trimmingCharacters(in: .whitespaces).isEmpty
                {
                    lines.removeFirst()
                }
            } else if range.lowerBound < lines.count,
                      lines[range.lowerBound].trimmingCharacters(in: .whitespaces).isEmpty,
                      lines[range.lowerBound - 1].trimmingCharacters(in: .whitespaces).isEmpty
            {
                lines.remove(at: range.lowerBound)
            }
        } else {
            let formatted = "ignored_ssh_hosts = ["
                + newHosts.map(tomlQuotedString).joined(separator: ", ")
                + "]"
            lines.replaceSubrange(range, with: [formatted])
        }

        if lines.isEmpty {
            return ""
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func findTopLevelIgnoredSSHHostsRange(in lines: [String]) -> Range<Int>? {
        var idx = 0
        while idx < lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                idx += 1
                continue
            }
            // Stop at the first TOML table header (`[hosts.foo]`, `[hosts]`, etc.).
            if trimmed.hasPrefix("[") {
                return nil
            }
            if let equalsIdx = ignoredSSHHostsEqualsIndex(in: lines[idx]) {
                let endIdx = findArrayEndLine(in: lines, startLine: idx, afterIndex: equalsIdx)
                return idx..<(endIdx + 1)
            }
            idx += 1
        }
        return nil
    }

    private static func ignoredSSHHostsEqualsIndex(in line: String) -> String.Index? {
        var i = line.startIndex
        while i < line.endIndex, line[i] == " " || line[i] == "\t" {
            i = line.index(after: i)
        }
        let key: String
        if i < line.endIndex, line[i] == "\"" || line[i] == "'" {
            let quote = line[i]
            i = line.index(after: i)
            let start = i
            while i < line.endIndex, line[i] != quote {
                i = line.index(after: i)
            }
            guard i < line.endIndex else { return nil }
            key = String(line[start..<i])
            i = line.index(after: i)
        } else {
            let start = i
            while i < line.endIndex {
                let ch = line[i]
                if ch.isLetter || ch.isNumber || ch == "_" || ch == "-" {
                    i = line.index(after: i)
                } else {
                    break
                }
            }
            key = String(line[start..<i])
        }
        guard key == "ignored_ssh_hosts" else { return nil }
        while i < line.endIndex, line[i] == " " || line[i] == "\t" {
            i = line.index(after: i)
        }
        guard i < line.endIndex, line[i] == "=" else { return nil }
        return i
    }

    private static func findArrayEndLine(
        in lines: [String],
        startLine: Int,
        afterIndex: String.Index
    ) -> Int {
        var depth = 0
        var seenOpen = false

        for lineIdx in startLine..<lines.count {
            let line = lines[lineIdx]
            var i = lineIdx == startLine ? line.index(after: afterIndex) : line.startIndex
            var inBasicString = false
            var inLiteralString = false
            var escaped = false

            while i < line.endIndex {
                let ch = line[i]
                if inBasicString {
                    if escaped {
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        inBasicString = false
                    }
                } else if inLiteralString {
                    if ch == "'" {
                        inLiteralString = false
                    }
                } else {
                    if ch == "#" {
                        break
                    } else if ch == "\"" {
                        inBasicString = true
                    } else if ch == "'" {
                        inLiteralString = true
                    } else if ch == "[" {
                        depth += 1
                        seenOpen = true
                    } else if ch == "]" {
                        depth -= 1
                        if seenOpen && depth <= 0 {
                            return lineIdx
                        }
                    }
                }
                i = line.index(after: i)
            }
            if seenOpen && depth <= 0 {
                return lineIdx
            }
        }
        return startLine
    }

    private static func tomlQuotedString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": out.append("\\\\")
            case "\"": out.append("\\\"")
            case "\n": out.append("\\n")
            case "\r": out.append("\\r")
            case "\t": out.append("\\t")
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out.append(String(format: "\\u%04X", scalar.value))
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out.append("\"")
        return out
    }

    private static func writeAtomicPrivate(_ contents: String, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        let tmpURL = dir.appendingPathComponent(
            ".\(url.lastPathComponent).tmp.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString)"
        )
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        let data = Data(contents.utf8)
        var writeFailed: Int32?
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(fd, base.advanced(by: offset), remaining)
                if n < 0 {
                    if errno == EINTR { continue }
                    writeFailed = errno
                    return
                }
                offset += n
                remaining -= n
            }
        }

        let chmodStatus = Darwin.fchmod(fd, S_IRUSR | S_IWUSR)
        let closeStatus = Darwin.close(fd)

        if let err = writeFailed {
            Darwin.unlink(tmpURL.path)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        if chmodStatus != 0 {
            let err = errno
            Darwin.unlink(tmpURL.path)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        if closeStatus != 0 {
            let err = errno
            Darwin.unlink(tmpURL.path)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        if Darwin.rename(tmpURL.path, url.path) != 0 {
            let err = errno
            Darwin.unlink(tmpURL.path)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }
}
