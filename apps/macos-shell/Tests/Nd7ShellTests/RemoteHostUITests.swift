import Foundation
import Testing

import Nd7CoreModel
@testable import Nd7Shell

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
}
