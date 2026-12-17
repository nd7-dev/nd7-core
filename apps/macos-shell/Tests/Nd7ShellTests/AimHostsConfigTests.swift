import Darwin
import Foundation
import Testing

@testable import Nd7CoreModel

struct AimHostsConfigTests {
    private func makeTempDir(prefix: String = "aim-hosts-config-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - defaultURL

    @Test func defaultURLMatchesRustXDGAndFallbackRules() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)

        let fallback = AimHostsConfig.defaultURL(home: home, environment: [:])
        #expect(fallback.path == "/Users/tester/.config/aim/hosts.toml")

        let emptyXDG = AimHostsConfig.defaultURL(home: home, environment: ["XDG_CONFIG_HOME": ""])
        #expect(emptyXDG.path == "/Users/tester/.config/aim/hosts.toml")

        let customXDG = AimHostsConfig.defaultURL(
            home: home,
            environment: ["XDG_CONFIG_HOME": "/tmp/custom-xdg"]
        )
        #expect(customXDG.path == "/tmp/custom-xdg/aim/hosts.toml")
    }

    // MARK: - loadIgnoredSSHHosts & unhideSSHHost / unhideAllSSHHosts

    @Test func loadIgnoredSSHHostsHandlesMissingLegacyMultilineAndMalformedFiles() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let missing = dir.appendingPathComponent("missing.toml")
        #expect(AimHostsConfig.loadIgnoredSSHHosts(from: missing) == [])

        let legacy = dir.appendingPathComponent("legacy.toml")
        try """
        [hosts.gpu1]
        ssh_target = "ubuntu@gpu1"
        autoconnect = true
        """.write(to: legacy, atomically: true, encoding: .utf8)
        #expect(AimHostsConfig.loadIgnoredSSHHosts(from: legacy) == [])

        let multi = dir.appendingPathComponent("multi.toml")
        try """
        ignored_ssh_hosts = [
            "staging",
            "bastion",
            "staging",
        ]

        [hosts.gpu1]
        ssh_target = "ubuntu@gpu1"
        """.write(to: multi, atomically: true, encoding: .utf8)
        #expect(AimHostsConfig.loadIgnoredSSHHosts(from: multi) == ["bastion", "staging"])

        let broken = dir.appendingPathComponent("broken.toml")
        try "ignored_ssh_hosts = [unterminated".write(to: broken, atomically: true, encoding: .utf8)
        #expect(AimHostsConfig.loadIgnoredSSHHosts(from: broken) == [])
    }

    @Test func unhideSSHHostPreservesHostsTablesFormattingAnd0600Permissions() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("hosts.toml")
        let initial = """
        # User managed hosts
        ignored_ssh_hosts = [
            "bastion",
            "staging",
        ]

        [hosts.gpu1]
        ssh_target = "ubuntu@gpu1.internal"
        autoconnect = true
        quic_port = 4433
        quic_host = "100.64.0.10"
        tags = ["gpu", "prod"]

        # Second host comment
        [hosts.mac-mini]
        ssh_target = "mac-mini"
        autoconnect = false
        """
        try initial.write(to: url, atomically: true, encoding: .utf8)

        // Unhide one alias: remaining alias stays, tables & comments preserved, permissions = 0600.
        try AimHostsConfig.unhideSSHHost("bastion", at: url)
        #expect(AimHostsConfig.loadIgnoredSSHHosts(from: url) == ["staging"])

        let afterFirst = try String(contentsOf: url, encoding: .utf8)
        #expect(afterFirst.contains("# User managed hosts"))
        #expect(afterFirst.contains("[hosts.gpu1]"))
        #expect(afterFirst.contains("quic_host = \"100.64.0.10\""))
        #expect(afterFirst.contains("# Second host comment"))
        #expect(afterFirst.contains("[hosts.mac-mini]"))

        let attrs1 = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms1 = (attrs1[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms1 == 0o600)

        // Parse whole document to confirm `[hosts.*]` tables stayed completely intact.
        let parsed1 = try TomlParser.parse(afterFirst)
        #expect(parsed1["hosts"]?.tableValue?["gpu1"]?.tableValue?["ssh_target"]?.stringValue == "ubuntu@gpu1.internal")
        #expect(parsed1["hosts"]?.tableValue?["gpu1"]?.tableValue?["quic_port"]?.intValue == 4433)
        #expect(parsed1["hosts"]?.tableValue?["mac-mini"]?.tableValue?["ssh_target"]?.stringValue == "mac-mini")

        // Unhide last alias: removes `ignored_ssh_hosts` key cleanly while keeping `[hosts.*]`.
        try AimHostsConfig.unhideSSHHost("staging", at: url)
        #expect(AimHostsConfig.loadIgnoredSSHHosts(from: url) == [])

        let afterSecond = try String(contentsOf: url, encoding: .utf8)
        #expect(!afterSecond.contains("ignored_ssh_hosts"))
        #expect(afterSecond.contains("[hosts.gpu1]"))
        #expect(afterSecond.contains("[hosts.mac-mini]"))

        let attrs2 = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms2 = (attrs2[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms2 == 0o600)
    }

    @Test func unhideAllSSHHostsClearsListAndPreservesTables() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("hosts.toml")
        try """
        ignored_ssh_hosts = ["alpha", "beta", "gamma"]

        [hosts.prod]
        ssh_target = "deploy@prod.example.com"
        autoconnect = false
        """.write(to: url, atomically: true, encoding: .utf8)

        try AimHostsConfig.unhideAllSSHHosts(at: url)
        #expect(AimHostsConfig.loadIgnoredSSHHosts(from: url) == [])

        let rewritten = try String(contentsOf: url, encoding: .utf8)
        #expect(!rewritten.contains("ignored_ssh_hosts"))
        #expect(rewritten.hasPrefix("[hosts.prod]\n"))
        let parsed = try TomlParser.parse(rewritten)
        #expect(parsed["hosts"]?.tableValue?["prod"]?.tableValue?["ssh_target"]?.stringValue == "deploy@prod.example.com")
    }

    // MARK: - Validation Parity with Rust `ssh_config.rs`

    @Test func validateHostAliasMatchesRustRules() {
        #expect(AimHostsConfig.validateHostAlias("gpu1") == .success("gpu1"))
        #expect(AimHostsConfig.validateHostAlias("  mac-mini.local_01  ") == .success("mac-mini.local_01"))
        #expect(AimHostsConfig.validateHostAlias(String(repeating: "a", count: 64)) == .success(String(repeating: "a", count: 64)))

        #expect((try? AimHostsConfig.validateHostAlias("").get()) == nil)
        #expect((try? AimHostsConfig.validateHostAlias("   ").get()) == nil)
        #expect((try? AimHostsConfig.validateHostAlias(String(repeating: "a", count: 65)).get()) == nil)
        #expect((try? AimHostsConfig.validateHostAlias("local").get()) == nil)
        #expect((try? AimHostsConfig.validateHostAlias("all").get()) == nil)
        #expect((try? AimHostsConfig.validateHostAlias("-leading").get()) == nil)
        #expect((try? AimHostsConfig.validateHostAlias("bad name").get()) == nil)
        #expect((try? AimHostsConfig.validateHostAlias("bad@name").get()) == nil)
        #expect((try? AimHostsConfig.validateHostAlias("host/1").get()) == nil)
    }

    @Test func validateSSHTargetMatchesRustRules() {
        #expect(AimHostsConfig.validateSSHTarget("gpu1") == .success("gpu1"))
        #expect(AimHostsConfig.validateSSHTarget("  alice@100.64.1.2 ") == .success("alice@100.64.1.2"))
        #expect(AimHostsConfig.validateSSHTarget("ssh://alice@gpu1.internal") == .success("alice@gpu1.internal"))
        #expect(AimHostsConfig.validateSSHTarget("ssh://alice@gpu1.internal/") == .success("alice@gpu1.internal"))
        #expect(AimHostsConfig.validateSSHTarget("ssh://alice@gpu1.internal:2222") == .success("ssh://alice@gpu1.internal:2222"))
        #expect(AimHostsConfig.validateSSHTarget("alice@gpu1.internal:2222") == .success("ssh://alice@gpu1.internal:2222"))
        #expect(AimHostsConfig.validateSSHTarget("ssh://[2001:db8::1]:2222") == .success("ssh://[2001:db8::1]:2222"))
        #expect(AimHostsConfig.validateSSHTarget("[2001:db8::1]:2222") == .success("ssh://[2001:db8::1]:2222"))
        #expect(AimHostsConfig.validateSSHTarget("alice@[2001:db8::1]:2222") == .success("ssh://alice@[2001:db8::1]:2222"))
        #expect(AimHostsConfig.validateSSHTarget("[2001:db8::1]") == .success("2001:db8::1"))
        #expect(AimHostsConfig.validateSSHTarget("ssh://[2001:db8::1]") == .success("2001:db8::1"))
        #expect(AimHostsConfig.validateSSHTarget("alice@[2001:db8::1]") == .success("alice@2001:db8::1"))
        #expect(AimHostsConfig.validateSSHTarget("ssh://alice@[2001:db8::1]") == .success("alice@2001:db8::1"))
        #expect(AimHostsConfig.validateSSHTarget("alice@2001:db8::1") == .success("alice@2001:db8::1"))

        #expect((try? AimHostsConfig.validateSSHTarget("").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget("-oProxyCommand=id").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget("user@-oProxyCommand=id").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget("-user@gpu1").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget("ssh://-oEvil").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget("ssh://user@host/extra").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget("host;rm -rf /").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget("host\nid").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget("host $(id)").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget("host|cat").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget("host%h").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget("host:0").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget("host:70000").get()) == nil)
        #expect((try? AimHostsConfig.validateSSHTarget(String(repeating: "a", count: 257)).get()) == nil)
    }

    @Test func validateQuicHostMatchesRustRules() {
        #expect(AimHostsConfig.validateQuicHost("100.64.0.10") == .success("100.64.0.10"))
        #expect(AimHostsConfig.validateQuicHost("  100.64.0.10  ") == .success("100.64.0.10"))
        #expect(AimHostsConfig.validateQuicHost("::1") == .success("::1"))
        #expect(AimHostsConfig.validateQuicHost("fd7a:115c:a1e0::1") == .success("fd7a:115c:a1e0::1"))
        #expect(AimHostsConfig.validateQuicHost("[::1]") == .success("[::1]"))
        #expect(AimHostsConfig.validateQuicHost("[2001:db8::1]") == .success("[2001:db8::1]"))
        #expect(AimHostsConfig.validateQuicHost("gpu1.tailnet.ts.net") == .success("gpu1.tailnet.ts.net"))
        #expect(AimHostsConfig.validateQuicHost("localhost") == .success("localhost"))
        #expect(AimHostsConfig.validateQuicHost("box.local.") == .success("box.local."))

        for bad in [
            "",
            "   ",
            "gpu1:4433",
            "100.64.0.10:4433",
            "[::1]:4433",
            "[not-ipv6]",
            "[::1",
            "quic://gpu1",
            "https://gpu1.example.com",
            "gpu1/path",
            "gpu 1",
            "gpu1\nid",
            "-bad.host",
            "bad-.host",
            "a..b",
            "999.999.999.999",
            "user@gpu1",
            String(repeating: "a", count: 257),
        ] {
            if case .success = AimHostsConfig.validateQuicHost(bad) {
                Issue.record("Expected invalid quicHost '\(bad)' to fail validation")
            }
        }
    }

    @Test func unhideSSHHostCreatesPrivateAdvisoryLockAndSerializesConcurrentWrites() async throws {
        let dir = try makeTempDir(prefix: "aim-hosts-flock")
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("hosts.toml")
        try """
        ignored_ssh_hosts = ["h1", "h2", "h3", "h4"]

        [hosts.prod]
        ssh_target = "prod"
        autoconnect = false
        """.write(to: url, atomically: true, encoding: .utf8)

        await withTaskGroup(of: Void.self) { group in
            for name in ["h1", "h2", "h3"] {
                group.addTask {
                    try? AimHostsConfig.unhideSSHHost(name, at: url)
                }
            }
        }

        #expect(AimHostsConfig.loadIgnoredSSHHosts(from: url) == ["h4"])
        let lockURL = dir.appendingPathComponent("hosts.toml.lock")
        #expect(FileManager.default.fileExists(atPath: lockURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: lockURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)
    }

    // MARK: - Wire Payload Serialization & Nd7dBackend CRUD

    @Test func hostAddParamsSerializesOptionalFieldsAndOmitsEmptyValues() throws {
        let full = Nd7dHostAddParams(
            name: "gpu1",
            sshTarget: "ubuntu@gpu1",
            autoconnect: true,
            quicHost: " 100.64.0.5 ",
            quicPort: 4433,
            tags: [" gpu ", "prod", "gpu", ""]
        )
        let fullData = try JSONEncoder().encode(full)
        let fullObj = try #require(JSONSerialization.jsonObject(with: fullData) as? [String: Any])
        #expect(fullObj["name"] as? String == "gpu1")
        #expect(fullObj["ssh_target"] as? String == "ubuntu@gpu1")
        #expect(fullObj["autoconnect"] as? Bool == true)
        #expect(fullObj["quic_host"] as? String == "100.64.0.5")
        #expect(fullObj["quic_port"] as? Int == 4433)
        #expect(fullObj["tags"] as? [String] == ["gpu", "prod"])

        let minimal = Nd7dHostAddParams(
            name: "box",
            sshTarget: "box",
            autoconnect: false,
            quicHost: "   ",
            quicPort: nil,
            tags: ["", "  "]
        )
        let minData = try JSONEncoder().encode(minimal)
        let minObj = try #require(JSONSerialization.jsonObject(with: minData) as? [String: Any])
        #expect(minObj["name"] as? String == "box")
        #expect(minObj["ssh_target"] as? String == "box")
        #expect(minObj["autoconnect"] as? Bool == false)
        #expect(minObj["quic_host"] == nil)
        #expect(minObj["quic_port"] == nil)
        #expect(minObj["tags"] == nil)
    }

    @Test @MainActor func nd7dBackendAddUpdateRenameAndRestoreHiddenSSHHosts() async throws {
        let runDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nd7-hcrud-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runDir) }

        let hostsTomlURL = runDir.appendingPathComponent("hosts.toml")
        try """
        ignored_ssh_hosts = ["hidden-a", "hidden-b"]

        [hosts.existing]
        ssh_target = "existing"
        autoconnect = false
        """.write(to: hostsTomlURL, atomically: true, encoding: .utf8)

        let sockPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path
        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = sockPath.withCString { cstr in
            strncpy(&addr.sun_path.0, cstr, maxLen - 1)
        }
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRes == 0)
        #expect(Darwin.listen(listenFD, 16) == 0)

        final class RpcRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var addCalls: [[String: Any]] = []
            var removeCalls: [String] = []
            var failNextAdd = false
            private var eventFDs: [Int32] = []

            func recordAdd(_ params: [String: Any]) {
                lock.withLock { addCalls.append(params) }
            }

            func recordRemove(_ name: String) {
                lock.withLock { removeCalls.append(name) }
            }

            func consumeFailNextAdd() -> Bool {
                lock.withLock {
                    let v = failNextAdd
                    failNextAdd = false
                    return v
                }
            }

            func setFailNextAdd(_ v: Bool) {
                lock.withLock { failNextAdd = v }
            }

            func snapshotAdds() -> [[String: Any]] {
                lock.withLock { addCalls }
            }

            func snapshotRemoves() -> [String] {
                lock.withLock { removeCalls }
            }

            func trackEventFD(_ fd: Int32) {
                lock.withLock { eventFDs.append(fd) }
            }

            func closeEventFDs() {
                let fds = lock.withLock {
                    let copy = eventFDs
                    eventFDs.removeAll()
                    return copy
                }
                for fd in fds {
                    Darwin.shutdown(fd, SHUT_RDWR)
                    Darwin.close(fd)
                }
            }
        }

        let recorder = RpcRecorder()
        defer {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            recorder.closeEventFDs()
        }

        let serverThread = Thread {
            while true {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 { break }
                DispatchQueue.global(qos: .userInitiated).async {
                    var keepOpen = false
                    defer {
                        if !keepOpen { Darwin.close(clientFD) }
                    }
                    while let frame = try? Nd7dWire.readControlFrame(fd: clientFD) {
                        guard let obj = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
                              let id = obj["id"] as? UInt64,
                              let method = obj["method"] as? String
                        else { break }
                        switch method {
                        case "server.version":
                            let reply = #"{"id":\#(id),"result":{"version":"0.1.0-test","protocol_version":1,"pid":123}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        case "session.attach":
                            let reply = #"{"id":\#(id),"result":{"subscribed":true,"current_seq":1}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                            keepOpen = true
                            recorder.trackEventFD(clientFD)
                            return
                        case "session.list":
                            let reply = #"{"id":\#(id),"result":{"sessions":[]}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        case "host.list":
                            let reply = #"{"id":\#(id),"result":{"hosts":[]}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        case "host.add":
                            let params = obj["params"] as? [String: Any] ?? [:]
                            recorder.recordAdd(params)
                            if recorder.consumeFailNextAdd() {
                                let reply = #"{"id":\#(id),"error":{"code":"invalid_params","message":"bad host"}}"#
                                try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                                break
                            }
                            let name = params["name"] as? String ?? ""
                            let target = params["ssh_target"] as? String ?? ""
                            let auto = params["autoconnect"] as? Bool ?? false
                            let qHost = params["quic_host"] as? String
                            let qPort = params["quic_port"] as? Int
                            let tags = params["tags"] as? [String] ?? []
                            var resultObj: [String: Any] = [
                                "name": name,
                                "ssh_target": target,
                                "state": "disconnected",
                                "transport": "none",
                                "autoconnect": auto,
                                "ad_hoc": false,
                                "tags": tags,
                            ]
                            if let qHost { resultObj["quic_host"] = qHost }
                            if let qPort { resultObj["quic_port"] = qPort }
                            let resp: [String: Any] = ["id": id, "result": resultObj]
                            if let data = try? JSONSerialization.data(withJSONObject: resp) {
                                try? Nd7dWire.writeControlFrame(fd: clientFD, payload: data)
                            }
                        case "host.remove":
                            let params = obj["params"] as? [String: Any] ?? [:]
                            let name = params["name"] as? String ?? ""
                            recorder.recordRemove(name)
                            let reply = #"{"id":\#(id),"result":{"removed":true,"name":"\#(name)"}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        default:
                            let reply = #"{"id":\#(id),"error":{"code":"method_not_found","message":"unknown"}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        }
                    }
                }
            }
        }
        serverThread.start()

        let backend = try Nd7dBackend(
            runDir: runDir,
            shellPath: "/bin/sh",
            autostart: false,
            hostsConfigURL: hostsTomlURL
        )
        defer { backend.disconnect() }

        // Wait briefly for initial refreshRemoteHosts() to load hiddenSSHHosts from hosts.toml.
        for _ in 0..<40 where backend.hiddenSSHHosts.isEmpty {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(backend.hiddenSSHHosts == ["hidden-a", "hidden-b"])

        // 1. addRemoteHost forwards quic_host, quic_port, and tags.
        let addedHost: RemoteHostInfo = try await withCheckedThrowingContinuation { cont in
            backend.addRemoteHost(
                name: "gpu1",
                sshTarget: "ubuntu@gpu1",
                autoconnect: true,
                quicHost: "100.64.0.9",
                quicPort: 4433,
                tags: ["gpu", "ml"]
            ) { result in
                cont.resume(with: result)
            }
        }
        #expect(addedHost.name == "gpu1")
        #expect(addedHost.quicHost == "100.64.0.9")
        #expect(addedHost.quicPort == 4433)
        #expect(addedHost.tags == ["gpu", "ml"])

        let firstAdd = try #require(recorder.snapshotAdds().first)
        #expect(firstAdd["quic_host"] as? String == "100.64.0.9")
        #expect(firstAdd["quic_port"] as? Int == 4433)
        #expect(firstAdd["tags"] as? [String] == ["gpu", "ml"])

        // 2. updateRemoteHost with same alias does NOT call host.remove.
        let edited: RemoteHostInfo = try await withCheckedThrowingContinuation { cont in
            backend.updateRemoteHost(
                originalName: "gpu1",
                name: "gpu1",
                sshTarget: "ubuntu@gpu1.new",
                autoconnect: false,
                quicHost: nil,
                quicPort: nil,
                tags: ["gpu"]
            ) { result in
                cont.resume(with: result)
            }
        }
        #expect(edited.sshTarget == "ubuntu@gpu1.new")
        #expect(recorder.snapshotRemoves().isEmpty)

        // 3. updateRemoteHost with renamed alias calls host.add then host.remove(originalName).
        let renamed: RemoteHostInfo = try await withCheckedThrowingContinuation { cont in
            backend.updateRemoteHost(
                originalName: "gpu1",
                name: "gpu-primary",
                sshTarget: "ubuntu@gpu1.new",
                autoconnect: true,
                quicHost: "100.64.0.10",
                quicPort: 4444,
                tags: ["prod"]
            ) { result in
                cont.resume(with: result)
            }
        }
        #expect(renamed.name == "gpu-primary")
        for _ in 0..<40 where recorder.snapshotRemoves().isEmpty {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(recorder.snapshotRemoves() == ["gpu1"])

        // 4. Failed rename does NOT remove originalName.
        recorder.setFailNextAdd(true)
        let failedRename: Result<RemoteHostInfo, Error> = await withCheckedContinuation { cont in
            backend.updateRemoteHost(
                originalName: "gpu-primary",
                name: "bad-rename",
                sshTarget: "bad",
                autoconnect: false,
                quicHost: nil,
                quicPort: nil,
                tags: []
            ) { result in
                cont.resume(returning: result)
            }
        }
        if case .success = failedRename {
            Issue.record("Expected rename to fail when host.add errors")
        }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(recorder.snapshotRemoves() == ["gpu1"])

        // 5. restoreHiddenSSHHost & restoreAllHiddenSSHHosts update hosts.toml and hiddenSSHHosts.
        backend.restoreHiddenSSHHost("hidden-a")
        for _ in 0..<40 where AimHostsConfig.loadIgnoredSSHHosts(from: hostsTomlURL) != ["hidden-b"] {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(AimHostsConfig.loadIgnoredSSHHosts(from: hostsTomlURL) == ["hidden-b"])
        #expect(backend.hiddenSSHHosts == ["hidden-b"])

        backend.restoreAllHiddenSSHHosts()
        for _ in 0..<40 where !AimHostsConfig.loadIgnoredSSHHosts(from: hostsTomlURL).isEmpty {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(AimHostsConfig.loadIgnoredSSHHosts(from: hostsTomlURL).isEmpty)
        #expect(backend.hiddenSSHHosts.isEmpty)

        // 6. Rename collision is rejected locally without sending host.add or host.remove.
        backend.setSessionsForTesting(
            [],
            remoteHosts: [
                RemoteHostInfo(name: "alpha", sshTarget: "alpha"),
                RemoteHostInfo(name: "beta", sshTarget: "beta"),
            ]
        )
        let addsBeforeCollision = recorder.snapshotAdds().count
        let removesBeforeCollision = recorder.snapshotRemoves().count
        let collisionResult: Result<RemoteHostInfo, Error> = await withCheckedContinuation { cont in
            backend.updateRemoteHost(
                originalName: "alpha",
                name: "beta",
                sshTarget: "alpha",
                autoconnect: false,
                quicHost: nil,
                quicPort: nil,
                tags: []
            ) { result in
                cont.resume(returning: result)
            }
        }
        switch collisionResult {
        case .success:
            Issue.record("Expected rename collision to fail")
        case let .failure(error):
            #expect(error.localizedDescription.contains("already exists"))
        }
        #expect(recorder.snapshotAdds().count == addsBeforeCollision)
        #expect(recorder.snapshotRemoves().count == removesBeforeCollision)

        // 7. Disconnected backend still invokes add/update completion with failure.
        backend.disconnect()
        let disconnectedAdd: Result<RemoteHostInfo, Error> = await withCheckedContinuation { cont in
            backend.addRemoteHost(
                name: "gamma",
                sshTarget: "gamma"
            ) { result in
                cont.resume(returning: result)
            }
        }
        if case .success = disconnectedAdd {
            Issue.record("Expected addRemoteHost after disconnect to fail")
        }
        let disconnectedUpdate: Result<RemoteHostInfo, Error> = await withCheckedContinuation { cont in
            backend.updateRemoteHost(
                originalName: "alpha",
                name: "alpha",
                sshTarget: "alpha"
            ) { result in
                cont.resume(returning: result)
            }
        }
        if case .success = disconnectedUpdate {
            Issue.record("Expected updateRemoteHost after disconnect to fail")
        }
    }

    @Test @MainActor func refreshRemoteHostsDropsStaleSnapshotAfterMutation() async throws {
        let runDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nd7-rseq-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runDir) }

        let hostsTomlURL = runDir.appendingPathComponent("hosts.toml")
        let sockPath = Nd7dLocator.ownerSocketURL(runDir: runDir).path
        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = sockPath.withCString { cstr in
            strncpy(&addr.sun_path.0, cstr, maxLen - 1)
        }
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRes == 0)
        #expect(Darwin.listen(listenFD, 16) == 0)

        final class StaleGate: @unchecked Sendable {
            private let lock = NSLock()
            private var listCallCount = 0
            private var firstEntered = false
            private var eventFDs: [Int32] = []
            let releaseFirstList = DispatchSemaphore(value: 0)

            func nextListIndex() -> Int {
                lock.withLock {
                    listCallCount += 1
                    return listCallCount
                }
            }

            func markFirstListEntered() {
                lock.withLock { firstEntered = true }
            }

            func hasFirstListEntered() -> Bool {
                lock.withLock { firstEntered }
            }

            func trackEventFD(_ fd: Int32) {
                lock.withLock { eventFDs.append(fd) }
            }

            func closeEventFDs() {
                let fds = lock.withLock {
                    let copy = eventFDs
                    eventFDs.removeAll()
                    return copy
                }
                for fd in fds {
                    Darwin.shutdown(fd, SHUT_RDWR)
                    Darwin.close(fd)
                }
            }
        }

        let gate = StaleGate()
        defer {
            gate.releaseFirstList.signal()
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            gate.closeEventFDs()
        }

        let serverThread = Thread {
            while true {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 { break }
                DispatchQueue.global(qos: .userInitiated).async {
                    var keepOpen = false
                    defer {
                        if !keepOpen { Darwin.close(clientFD) }
                    }
                    while let frame = try? Nd7dWire.readControlFrame(fd: clientFD) {
                        guard let obj = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
                              let id = obj["id"] as? UInt64,
                              let method = obj["method"] as? String
                        else { break }
                        switch method {
                        case "server.version":
                            let reply = #"{"id":\#(id),"result":{"version":"0.1.0-test","protocol_version":1,"pid":123}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        case "session.attach":
                            let reply = #"{"id":\#(id),"result":{"subscribed":true,"current_seq":1}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                            keepOpen = true
                            gate.trackEventFD(clientFD)
                            return
                        case "session.list":
                            let reply = #"{"id":\#(id),"result":{"sessions":[]}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        case "host.list":
                            let idx = gate.nextListIndex()
                            if idx == 1 {
                                gate.markFirstListEntered()
                                _ = gate.releaseFirstList.wait(timeout: .now() + .seconds(2))
                                let reply = #"{"id":\#(id),"result":{"hosts":[{"name":"ghost-host","ssh_target":"ghost","state":"disconnected","transport":"none","autoconnect":false,"ad_hoc":false,"tags":[]}]}}"#
                                try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                            } else {
                                let reply = #"{"id":\#(id),"result":{"hosts":[]}}"#
                                try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                            }
                        case "host.remove":
                            let reply = #"{"id":\#(id),"result":{"removed":true,"name":"ghost-host"}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        default:
                            let reply = #"{"id":\#(id),"error":{"code":"method_not_found","message":"unknown"}}"#
                            try? Nd7dWire.writeControlFrame(fd: clientFD, payload: Data(reply.utf8))
                        }
                    }
                }
            }
        }
        serverThread.start()

        let backend = try Nd7dBackend(
            runDir: runDir,
            shellPath: "/bin/sh",
            autostart: false,
            hostsConfigURL: hostsTomlURL
        )
        defer { backend.disconnect() }

        // Wait until the initial `host.list` RPC is in-flight on the server.
        for _ in 0..<80 where !gate.hasFirstListEntered() {
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(gate.hasFirstListEntered())

        // Mutate remote hosts while the stale `host.list` is still in-flight.
        backend.removeRemoteHost("ghost-host")

        // Now release the stale `host.list` containing `ghost-host`.
        gate.releaseFirstList.signal()
        try? await Task.sleep(for: .milliseconds(150))

        // The stale snapshot must NOT resurrect `ghost-host`.
        #expect(backend.remoteHosts.isEmpty)
    }
}
