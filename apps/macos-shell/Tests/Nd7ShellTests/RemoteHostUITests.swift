import Foundation
import Observation
import Testing

import Nd7CoreModel
@testable import Nd7Shell

@MainActor
@Observable
private final class LiveRemoteHostsBox {
    var remoteHosts: [RemoteHostInfo] = []
}

struct RemoteHostUITests {
    private let macLabHost = RemoteHostInfo(
        name: "mac-lab",
        sshTarget: "mac-lab",
        state: .connected,
        transport: .quic,
        rttMs: 17,
        sessionCount: 1,
        blockCount: 2,
        os: "macos",
        arch: "aarch64",
        autoconnect: true,
        adHoc: false
    )

    private let buildHost = RemoteHostInfo(
        name: "build-1",
        sshTarget: "build-1",
        state: .connected,
        transport: .sshMux,
        rttMs: 148,
        sessionCount: 1,
        blockCount: 1,
        os: "linux",
        arch: "x86_64",
        autoconnect: false,
        adHoc: true
    )

    private let offlineAdHocHost = RemoteHostInfo(
        name: "build-2",
        sshTarget: "build-2",
        state: .disconnected,
        transport: .none,
        rttMs: nil,
        sessionCount: 0,
        blockCount: 0,
        os: "linux",
        arch: "x86_64",
        autoconnect: false,
        adHoc: true
    )

    @Test func decodesHostListWirePayloadAndSidebarProminence() throws {
        let json = """
        {
          "hosts": [
            {
              "name": "gpu-1",
              "ssh_target": "gpu-1",
              "state": "connected",
              "transport": "quic",
              "rtt_ms": 57,
              "reconnect_count": 1,
              "session_count": 2,
              "block_count": 3,
              "attention": { "working": 1, "blocked": 0, "done": 1, "idle": 1 },
              "os": "linux",
              "arch": "x86_64",
              "autoconnect": false,
              "ad_hoc": true,
              "tags": ["gpu"]
            },
            {
              "name": "build-2",
              "ssh_target": "build-2",
              "state": "disconnected",
              "transport": "none",
              "reconnect_count": 0,
              "session_count": 0,
              "block_count": 0,
              "autoconnect": false,
              "ad_hoc": true
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(Nd7dHostListResult.self, from: Data(json.utf8))
        #expect(decoded.hosts.count == 2)

        let gpuHost = decoded.hosts[0].toModel()
        #expect(gpuHost.name == "gpu-1")
        #expect(gpuHost.state == .connected)
        #expect(gpuHost.transport == .quic)
        #expect(gpuHost.rttMs == 57)
        #expect(gpuHost.isProminentInSidebar)
        #expect(!gpuHost.isMacOS)
        #expect(gpuHost.hostSymbolName == "server.rack")
        #expect(gpuHost.transportSymbolName == "bolt.fill")

        let offlineHost = decoded.hosts[1].toModel()
        #expect(offlineHost.state == .disconnected)
        #expect(!offlineHost.isProminentInSidebar)

        // Saved / autoconnect hosts also stay out of the sidebar while disconnected.
        let savedOffline = RemoteHostInfo(
            name: "khufu",
            sshTarget: "khufu",
            state: .disconnected,
            autoconnect: true,
            adHoc: false
        )
        let reconnecting = RemoteHostInfo(
            name: "jupiter",
            sshTarget: "jupiter",
            state: .reconnecting
        )
        let authFailed = RemoteHostInfo(
            name: "manf",
            sshTarget: "manf",
            state: .authFailed,
            adHoc: false
        )
        #expect(!savedOffline.isProminentInSidebar)
        #expect(reconnecting.isProminentInSidebar)
        #expect(!authFailed.isProminentInSidebar)
    }

    @Test func rpcRequestOmitsHostForLocalAndIncludesHostForRemote() throws {
        let localReq = Nd7dRpcRequest(id: 1, method: "session.list", params: Nd7dEmptyParams())
        let localJSON = String(decoding: try JSONEncoder().encode(localReq), as: UTF8.self)
        #expect(!localJSON.contains("\"host\""))

        let remoteReq = Nd7dRpcRequest(id: 2, method: "session.list", params: Nd7dEmptyParams(), host: "gpu-1")
        let remoteJSON = String(decoding: try JSONEncoder().encode(remoteReq), as: UTF8.self)
        #expect(remoteJSON.contains("\"host\":\"gpu-1\""))
    }

    @Test func formatsRemoteHostBadgeAcrossTransportsAndLinkStates() {
        let quic = remoteHostBadge(host: macLabHost)
        #expect(quic.title == "mac-lab · 17ms")
        #expect(quic.symbol == "bolt.fill")
        #expect(quic.tone == .quic)

        let compactQuic = remoteHostBadge(host: macLabHost, compact: true)
        #expect(compactQuic.title == "mac-lab")
        #expect(compactQuic.tone == .quic)

        let mux = remoteHostBadge(host: buildHost)
        #expect(mux.title == "build-1 · 148ms")
        #expect(mux.symbol == "arrow.left.arrow.right")
        #expect(mux.tone == .sshMux)

        let reconnecting = remoteHostBadge(
            host: macLabHost,
            linkStatus: RemoteHostLinkStatus(state: "reconnecting", host: "mac-lab", attempt: 2)
        )
        #expect(reconnecting.title == "mac-lab · reconnecting…")
        #expect(reconnecting.symbol == "arrow.triangle.2.circlepath")
        #expect(reconnecting.tone == .reconnecting)

        let offline = remoteHostBadge(host: offlineAdHocHost)
        #expect(offline.title == "build-2 · offline")
        #expect(offline.symbol == "wifi.slash")
        #expect(offline.tone == .offline)
    }

    @MainActor
    @Test func paneHeaderShowsRemoteChipOnlyForRemotePanes() {
        let header = PaneHeaderView()
        let block = Block(id: BlockID(), label: "zsh", workingDirectory: "/home/dev", program: .shell)

        header.configure(block: block, isSandboxed: false, isZoomed: false)
        #expect(!header.isRemoteBadgeVisible)

        header.configure(
            block: block,
            isSandboxed: false,
            isZoomed: false,
            remoteHost: macLabHost
        )
        #expect(header.isRemoteBadgeVisible)
        #expect(header.remoteBadgeTitle == "mac-lab · 17ms")

        header.configure(
            block: block,
            isSandboxed: false,
            isZoomed: false,
            remoteHost: macLabHost,
            linkStatus: RemoteHostLinkStatus(state: "reconnecting", host: "mac-lab", attempt: 1)
        )
        #expect(header.remoteBadgeTitle == "mac-lab · reconnecting…")
    }

    @Test func activityInboxCarriesHostPillAndFiltersByHost() {
        let localBlockID = BlockID()
        let localWindow = Nd7CoreModel.Window(
            id: WindowID(),
            label: "local-shell",
            layout: .leaf(localBlockID),
            blocks: [
                localBlockID: Block(
                    id: localBlockID,
                    label: "zsh",
                    workingDirectory: "/tmp",
                    program: .zsh
                )
            ],
            focusedBlock: localBlockID
        )
        let localSession = Session(
            id: SessionID(),
            label: "Aim Dev",
            windows: [localWindow],
            host: nil
        )

        let remoteBlockID = BlockID()
        let remoteWindow = Nd7CoreModel.Window(
            id: WindowID(),
            label: "gpu-train",
            layout: .leaf(remoteBlockID),
            blocks: [
                remoteBlockID: Block(
                    id: remoteBlockID,
                    label: "python",
                    workingDirectory: "/srv/train",
                    program: .python,
                    attentionState: .working
                )
            ],
            focusedBlock: remoteBlockID
        )
        let remoteSession = Session(
            id: SessionID(),
            label: "Train",
            windows: [remoteWindow],
            host: "gpu-1"
        )

        let all = buildActivityInboxSections(
            sessions: [localSession, remoteSession],
            pendingPermissions: [],
            unreadWindowIDs: [],
            mutedWindowIDs: [],
            workingSince: [:]
        )
        #expect(all.working.count == 1)
        #expect(all.working[0].host == "gpu-1")
        #expect(all.idle.count == 1)
        #expect(all.idle[0].host == nil)

        let filtered = buildActivityInboxSections(
            sessions: [localSession, remoteSession],
            pendingPermissions: [],
            unreadWindowIDs: [],
            mutedWindowIDs: [],
            workingSince: [:],
            filter: "@gpu-1"
        )
        #expect(filtered.totalCount == 1)
        #expect(filtered.working.first?.windowLabel == "gpu-train")

        let paletteEntries = [
            PaletteWindowEntry(
                id: localWindow.id,
                windowLabel: localWindow.label,
                sessionLabel: localSession.label,
                program: .zsh,
                host: nil
            ),
            PaletteWindowEntry(
                id: remoteWindow.id,
                windowLabel: remoteWindow.label,
                sessionLabel: remoteSession.label,
                program: .python,
                host: "gpu-1"
            ),
        ]
        let paletteMatch = filterPaletteWindows(paletteEntries, query: "@gpu-1")
        #expect(paletteMatch.map(\.windowLabel) == ["gpu-train"])
    }

    @Test func closingWindowFallsBackToPreviousWindowInSidebarOrder() {
        func makeWin(_ label: String) -> Nd7CoreModel.Window {
            let bid = BlockID()
            return Nd7CoreModel.Window(
                id: WindowID(),
                label: label,
                layout: .leaf(bid),
                blocks: [bid: Block(id: bid, label: label, workingDirectory: "/tmp")],
                focusedBlock: bid
            )
        }

        let local1 = makeWin("local-1")
        let local2 = makeWin("local-2")
        let mac1 = makeWin("mac-1")
        let gpu1 = makeWin("gpu-1")
        let gpu2 = makeWin("gpu-2")

        let sessions = [
            Session(id: SessionID(), label: "Local", windows: [local1, local2], host: nil),
            Session(id: SessionID(), label: "GPU", windows: [gpu1, gpu2], host: "gpu-1"),
            Session(id: SessionID(), label: "Mac", windows: [mac1], host: "mac-lab"),
        ]
        // Sidebar orders remote hosts by `remoteHosts` order (`mac-lab` then `gpu-1`).
        let gpuHost = RemoteHostInfo(name: "gpu-1", sshTarget: "gpu-1", state: .connected, transport: .quic)
        let ordered = sidebarOrderedWindows(sessions: sessions, remoteHosts: [macLabHost, gpuHost])
        #expect(ordered.map(\.label) == ["local-1", "local-2", "mac-1", "gpu-1", "gpu-2"])

        let prevOrder = ordered.map(\.id)

        // Closing the last remote window (`gpu-2`) selects `gpu-1` (NOT `local-1`).
        let afterCloseGpu2 = fallbackWindowAfterClose(
            shownID: gpu2.id,
            previousOrder: prevOrder,
            currentWindows: ordered.filter { $0.id != gpu2.id }
        )
        #expect(afterCloseGpu2?.id == gpu1.id)

        // Closing the only window on `gpu-1` (`gpu-1` after `gpu-2` is gone) selects `mac-1` above it.
        let afterCloseAllGpu = fallbackWindowAfterClose(
            shownID: gpu1.id,
            previousOrder: prevOrder,
            currentWindows: ordered.filter { $0.id != gpu1.id && $0.id != gpu2.id }
        )
        #expect(afterCloseAllGpu?.id == mac1.id)

        // Closing the very first window (`local-1`) moves forward to `local-2`.
        let afterCloseFirst = fallbackWindowAfterClose(
            shownID: local1.id,
            previousOrder: prevOrder,
            currentWindows: ordered.filter { $0.id != local1.id }
        )
        #expect(afterCloseFirst?.id == local2.id)
    }

    @Test func remoteHostHeaderPrimaryActionMatchesConnectionState() {
        #expect(RemoteHostPrimaryAction.forState(.disconnected) == .connect)
        #expect(RemoteHostPrimaryAction.forState(.authFailed) == .connect)
        #expect(RemoteHostPrimaryAction.forState(.unknown) == .connect)
        #expect(RemoteHostPrimaryAction.forState(.connected) == .newSession)
        #expect(RemoteHostPrimaryAction.forState(.connecting) == .none)
        #expect(RemoteHostPrimaryAction.forState(.reconnecting) == .none)
    }

    @Test func connectSheetActionLabelsMatchHostStates() {
        #expect(ConnectRemoteHostSheet.actionLabel(for: .connecting) == "Connecting…")
        #expect(ConnectRemoteHostSheet.actionLabel(for: .reconnecting) == "Connecting…")
        #expect(ConnectRemoteHostSheet.actionLabel(for: .authFailed) == "Retry")
        #expect(ConnectRemoteHostSheet.actionLabel(for: .disconnected) == "Connect")
        #expect(ConnectRemoteHostSheet.actionLabel(for: .unknown) == "Connect")
    }

    @MainActor
    @Test func connectSheetObservesLiveRemoteHostUpdates() {
        let box = LiveRemoteHostsBox()
        let sheet = ConnectRemoteHostSheet(
            hostsProvider: { box.remoteHosts },
            theme: AppSettings().theme,
            onConnectExisting: { _ in },
            onSubmitCustom: { _, _, _ in },
            onCancel: {}
        )
        #expect(sheet.hosts.isEmpty)

        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.withLock { value = true } }
            var isSet: Bool { lock.withLock { value } }
        }
        let observedChange = FlagBox()
        withObservationTracking {
            _ = sheet.hosts
        } onChange: {
            observedChange.set()
        }

        box.remoteHosts = [
            RemoteHostInfo(name: "gpu-eu", sshTarget: "ubuntu@gpu-eu.internal", state: .disconnected),
        ]
        #expect(observedChange.isSet)
        #expect(sheet.hosts.map(\.name) == ["gpu-eu"])
    }

    @Test func remoteHostFormDraftValidatesNormalizesAndRejectsInvalidInput() throws {
        // Pre-populating from an existing RemoteHostInfo carries every field cleanly.
        let existing = RemoteHostInfo(
            name: "gpu-eu",
            sshTarget: "ubuntu@gpu-eu.internal",
            state: .disconnected,
            autoconnect: true,
            adHoc: false,
            tags: ["gpu", "prod"],
            quicPort: 4433,
            quicHost: "100.64.0.10"
        )
        let prefilled = RemoteHostFormDraft(host: existing)
        #expect(prefilled.alias == "gpu-eu")
        #expect(prefilled.sshTarget == "ubuntu@gpu-eu.internal")
        #expect(prefilled.autoconnect)
        #expect(prefilled.quicHost == "100.64.0.10")
        #expect(prefilled.quicPortText == "4433")
        #expect(prefilled.tagsText == "gpu, prod")
        #expect(prefilled.hasAdvancedValues)

        let validExisting = try prefilled.validated().get()
        #expect(validExisting == ValidatedRemoteHostInput(
            name: "gpu-eu",
            sshTarget: "ubuntu@gpu-eu.internal",
            autoconnect: true,
            quicHost: "100.64.0.10",
            quicPort: 4433,
            tags: ["gpu", "prod"]
        ))

        // Empty SSH target defaults to validated alias; tags trim & deduplicate preserving order.
        let minimal = RemoteHostFormDraft(
            alias: "  prod-1  ",
            sshTarget: "   ",
            autoconnect: false,
            quicHost: "  100.64.1.5 ",
            quicPortText: " 65535 ",
            tagsText: " gpu, prod, , gpu , ml "
        )
        let validMinimal = try minimal.validated().get()
        #expect(validMinimal.name == "prod-1")
        #expect(validMinimal.sshTarget == "prod-1")
        #expect(validMinimal.quicHost == "100.64.1.5")
        #expect(validMinimal.quicPort == 65535)
        #expect(validMinimal.tags == ["gpu", "prod", "ml"])

        // Boundary port 1 succeeds and empty advanced fields normalize to nil / [].
        let portOne = try RemoteHostFormDraft(alias: "box", quicPortText: "1").validated().get()
        #expect(portOne.quicPort == 1)
        #expect(portOne.quicHost == nil)
        #expect(portOne.tags.isEmpty)

        // Alias rejections match AimHostsConfig rules.
        for badAlias in ["", "   ", "local", "all", "-bad", "has space", "user@host"] {
            let result = RemoteHostFormDraft(alias: badAlias).validated()
            if case .success = result {
                Issue.record("Expected invalid alias '\(badAlias)' to fail validation")
            }
        }

        // SSH target rejections block option injection & shell metacharacters.
        for badTarget in ["-oProxyCommand=id", "host;rm -rf /", "host $(id)"] {
            let result = RemoteHostFormDraft(alias: "valid", sshTarget: badTarget).validated()
            if case .success = result {
                Issue.record("Expected invalid sshTarget '\(badTarget)' to fail validation")
            }
        }

        // QUIC port rejections block 0, >65535, negative, and non-numeric values.
        for badPort in ["0", "65536", "-1", "abc", "4433.5"] {
            let result = RemoteHostFormDraft(alias: "valid", quicPortText: badPort).validated()
            if case .success = result {
                Issue.record("Expected invalid quicPort '\(badPort)' to fail validation")
            }
        }

        // QUIC host validation accepts IPv4, IPv6, bracketed IPv6, and DNS hostnames; rejects ports/schemes/paths.
        for goodQuicHost in ["100.64.0.10", "::1", "[2001:db8::1]", "gpu1.tailnet.ts.net"] {
            let valid = try RemoteHostFormDraft(alias: "valid", quicHost: goodQuicHost).validated().get()
            #expect(valid.quicHost == goodQuicHost)
        }
        for badQuicHost in ["gpu1:4433", "100.64.0.10:4433", "[::1]:4433", "quic://gpu1", "gpu1/path", "gpu 1"] {
            let result = RemoteHostFormDraft(alias: "valid", quicHost: badQuicHost).validated()
            if case .success = result {
                Issue.record("Expected invalid quicHost '\(badQuicHost)' to fail validation")
            }
        }

        // Rename collision detection rejects another existing alias while permitting originalAlias or unused names.
        let existingNames: Set<String> = ["gpu-eu", "prod"]
        switch RemoteHostFormDraft(alias: "prod", sshTarget: "ubuntu@gpu-eu").validated(
            existingHostNames: existingNames,
            originalAlias: "gpu-eu"
        ) {
        case .success:
            Issue.record("Expected rename collision with 'prod' to fail")
        case let .failure(err):
            #expect(err.message == "Host `prod` already exists")
        }
        _ = try RemoteHostFormDraft(alias: "gpu-eu", sshTarget: "ubuntu@gpu-eu").validated(
            existingHostNames: existingNames,
            originalAlias: "gpu-eu"
        ).get()
        _ = try RemoteHostFormDraft(alias: "gpu-us", sshTarget: "ubuntu@gpu-eu").validated(
            existingHostNames: existingNames,
            originalAlias: "gpu-eu"
        ).get()
    }

    @Test func editButtonsReflectConnectionStateAndTargetChanges() {
        let connected = RemoteHostInfo(
            name: "gpu1",
            sshTarget: "ubuntu@gpu1",
            state: .connected,
            transport: .quic,
            autoconnect: false,
            adHoc: false,
            tags: ["gpu"],
            quicPort: 4433,
            quicHost: "100.64.0.10"
        )
        let disconnected = RemoteHostInfo(
            name: "gpu1",
            sshTarget: "ubuntu@gpu1",
            state: .disconnected,
            transport: .none,
            autoconnect: false,
            adHoc: false
        )

        #expect(RemoteHostFormDraft(host: disconnected).editButtons(for: disconnected) == .saveAndConnect)

        // Metadata-only edits on a connected host keep `Save` without forcing reconnect.
        var metaOnly = RemoteHostFormDraft(host: connected)
        metaOnly.autoconnect = true
        metaOnly.tagsText = "gpu, prod"
        #expect(metaOnly.editButtons(for: connected) == .saveOnly)

        // Changing sshTarget, quicHost, or quicPort offers `Save` + `Save & Reconnect`.
        var changedTarget = RemoteHostFormDraft(host: connected)
        changedTarget.sshTarget = "ubuntu@gpu1-new"
        #expect(changedTarget.editButtons(for: connected) == .saveOrReconnect)

        var changedQuicHost = RemoteHostFormDraft(host: connected)
        changedQuicHost.quicHost = "100.64.0.99"
        #expect(changedQuicHost.editButtons(for: connected) == .saveOrReconnect)

        var changedQuicPort = RemoteHostFormDraft(host: connected)
        changedQuicPort.quicPortText = "4444"
        #expect(changedQuicPort.editButtons(for: connected) == .saveOrReconnect)

        // Renaming a connected host requires `Save & Reconnect` since the old alias is removed.
        var renamed = RemoteHostFormDraft(host: connected)
        renamed.alias = "gpu-primary"
        #expect(renamed.editButtons(for: connected) == .saveAndReconnectOnly)
    }

    @Test func settingsHostsSortingMetadataAndHostsFileCreation() throws {
        let zConnected = RemoteHostInfo(name: "z-connected", sshTarget: "z", state: .connected, transport: .quic, rttMs: 12, adHoc: true)
        let aConnected = RemoteHostInfo(name: "a-connected", sshTarget: "a", state: .connecting, adHoc: false)
        let bSaved = RemoteHostInfo(name: "b-saved", sshTarget: "b", state: .disconnected, adHoc: false, tags: ["gpu"], quicPort: 4433, quicHost: "100.64.0.2")
        let aSaved = RemoteHostInfo(name: "a-saved", sshTarget: "a", state: .authFailed, adHoc: false)
        let zDiscovered = RemoteHostInfo(name: "z-ssh", sshTarget: "z-ssh", state: .disconnected, adHoc: true)
        let aDiscovered = RemoteHostInfo(name: "a-ssh", sshTarget: "a-ssh", state: .disconnected, adHoc: true)

        let sorted = RemoteHostsSettingsPane.sortedHosts([
            zDiscovered, bSaved, zConnected, aDiscovered, aSaved, aConnected,
        ])
        #expect(sorted.map(\.name) == [
            "a-connected", "z-connected", "a-saved", "b-saved", "a-ssh", "z-ssh",
        ])

        #expect(RemoteHostsSettingsPane.metadataSummary(for: bSaved) == "QUIC 100.64.0.2:4433 · #gpu")
        #expect(RemoteHostsSettingsPane.metadataSummary(for: aSaved) == nil)
        #expect(RemoteHostsSettingsPane.summaryText(connected: 0, saved: 0, discovered: 0) == "No remote hosts configured")
        #expect(RemoteHostsSettingsPane.summaryText(connected: 1, saved: 2, discovered: 3) == "1 connected · 2 saved · 3 from ~/.ssh/config")

        // ensureHostsFileExists creates missing file with 0600 permissions without clobbering existing data.
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-hosts-ensure-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let hostsURL = tmpDir.appendingPathComponent("aim/hosts.toml")

        try RemoteHostsSettingsPane.ensureHostsFileExists(at: hostsURL)
        #expect(FileManager.default.fileExists(atPath: hostsURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: hostsURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        try "[hosts.keep]\nssh_target = \"keep\"\n".write(to: hostsURL, atomically: true, encoding: .utf8)
        try RemoteHostsSettingsPane.ensureHostsFileExists(at: hostsURL)
        #expect(try String(contentsOf: hostsURL, encoding: .utf8).contains("[hosts.keep]"))
    }

    @Test func commandPaletteBuildsDirectPerHostConnectDisconnectAndUpgradeActions() {
        let jupiter = RemoteHostInfo(
            name: "Jupiter",
            sshTarget: "jupiter",
            state: .connected,
            transport: .quic,
            serverVersion: "0.1.0-canary.18",
            os: "macos",
            arch: "aarch64",
            adHoc: false
        )
        let khufu = RemoteHostInfo(
            name: "Khufu",
            sshTarget: "khufu",
            state: .disconnected,
            adHoc: false,
            tags: ["linux"]
        )
        let manf = RemoteHostInfo(
            name: "Manf",
            sshTarget: "manf",
            state: .authFailed,
            adHoc: true
        )

        let actions = MainWindowController.buildRemoteHostQuickActions(
            hosts: [manf, khufu, jupiter],
            localDaemonVersion: "0.1.0-canary.19"
        )
        #expect(actions.map(\.id) == [
            "remote.upgrade_host:Jupiter",
            "remote.disconnect_host:Jupiter",
            "remote.connect_host:Khufu",
            "remote.connect_host:Manf",
        ])
        #expect(actions[0].title == "Update aimd on Jupiter")
        #expect(actions[0].badge == "Update")
        #expect(actions[2].title == "Connect to Khufu")
        #expect(actions[2].badge == "Connect")
        #expect(actions[3].title == "Connect to Manf")
        #expect(actions[3].badge == "Retry")
    }

    @Test func remoteHostOutdatedDetectionAndUpgradeWireDecoding() throws {
        let older = RemoteHostInfo(
            name: "gpu-1",
            sshTarget: "ubuntu@gpu-1",
            state: .connected,
            transport: .quic,
            serverVersion: "0.1.0-canary.18",
            os: "linux",
            arch: "x86_64"
        )
        let matching = RemoteHostInfo(
            name: "gpu-2",
            sshTarget: "ubuntu@gpu-2",
            state: .connected,
            transport: .quic,
            serverVersion: "0.1.0-canary.19",
            os: "linux",
            arch: "aarch64"
        )
        let unknown = RemoteHostInfo(name: "gpu-3", sshTarget: "gpu-3")

        #expect(older.isOutdated(comparedTo: "0.1.0-canary.19"))
        #expect(!matching.isOutdated(comparedTo: "0.1.0-canary.19"))
        #expect(!unknown.isOutdated(comparedTo: "0.1.0-canary.19"))
        #expect(!older.isOutdated(comparedTo: nil))

        let json = """
        {
          "host": "gpu-1",
          "ssh_target": "ubuntu@gpu-1",
          "os": "linux",
          "arch": "x86_64",
          "previous_version": "0.1.0-canary.18",
          "installed_version": "0.1.0-canary.19",
          "install_path": "/home/ubuntu/.local/bin/aimd",
          "restarted": true,
          "reconnected": true,
          "linger_enabled": true
        }
        """
        let decoded = try JSONDecoder().decode(Nd7dHostUpgradeResult.self, from: Data(json.utf8)).toModel()
        #expect(decoded.host == "gpu-1")
        #expect(decoded.os == "linux")
        #expect(decoded.arch == "x86_64")
        #expect(decoded.previousVersion == "0.1.0-canary.18")
        #expect(decoded.installedVersion == "0.1.0-canary.19")
        #expect(decoded.restarted)
        #expect(decoded.reconnected)
        #expect(decoded.lingerEnabled == true)
    }
}
