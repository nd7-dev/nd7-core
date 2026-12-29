import Foundation

/// Connection lifecycle state of a remote host managed by local `aimd`'s Edge Hub.
public enum RemoteHostConnectionState: String, Codable, Hashable, Sendable {
    case connected
    case connecting
    case reconnecting
    case disconnected
    case authFailed = "auth_failed"
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RemoteHostConnectionState(rawValue: raw) ?? .unknown
    }
}

/// Active transport backing a remote host connection (`quic` roaming fast-path
/// or `ssh_mux` yamux fallback).
public enum RemoteHostTransportKind: String, Codable, Hashable, Sendable {
    case quic
    case sshMux = "ssh_mux"
    case none
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RemoteHostTransportKind(rawValue: raw) ?? .unknown
    }
}

/// Aggregated agent attention counts reported for a remote host.
public struct RemoteHostAttentionCounts: Codable, Hashable, Sendable {
    public var working: Int
    public var blocked: Int
    public var done: Int
    public var idle: Int

    public init(working: Int = 0, blocked: Int = 0, done: Int = 0, idle: Int = 0) {
        self.working = working
        self.blocked = blocked
        self.done = done
        self.idle = idle
    }
}

/// Live link status emitted by local `aimd`'s transparent data-stream splicer
/// via `0x08 FRAME_LINK_STATUS` without closing the pane's local stream.
public struct RemoteHostLinkStatus: Codable, Hashable, Sendable {
    public let state: String
    public let host: String?
    public let transport: String?
    public let rttMs: Int?
    public let attempt: Int
    public let message: String?

    enum CodingKeys: String, CodingKey {
        case state
        case host
        case transport
        case rttMs = "rtt_ms"
        case attempt
        case message
    }

    public init(
        state: String,
        host: String? = nil,
        transport: String? = nil,
        rttMs: Int? = nil,
        attempt: Int = 0,
        message: String? = nil
    ) {
        self.state = state
        self.host = host
        self.transport = transport
        self.rttMs = rttMs
        self.attempt = attempt
        self.message = message
    }

    public var isReconnecting: Bool {
        state == "reconnecting"
    }
}

/// Snapshot of one remote host from `host.list` on local `aimd`.
public struct RemoteHostInfo: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let sshTarget: String
    public let state: RemoteHostConnectionState
    public let transport: RemoteHostTransportKind
    public let rttMs: Int?
    public let lastSeenMs: UInt64?
    public let reconnectCount: UInt64
    public let sessionCount: Int
    public let blockCount: Int
    public let attention: RemoteHostAttentionCounts
    public let serverVersion: String?
    public let os: String?
    public let arch: String?
    public let sandboxBackend: String?
    public let lingerEnabled: Bool?
    public let lastError: String?
    public let autoconnect: Bool
    public let adHoc: Bool
    public let tags: [String]
    public let quicPort: UInt16?
    public let quicHost: String?

    public init(
        name: String,
        sshTarget: String,
        state: RemoteHostConnectionState = .disconnected,
        transport: RemoteHostTransportKind = .none,
        rttMs: Int? = nil,
        lastSeenMs: UInt64? = nil,
        reconnectCount: UInt64 = 0,
        sessionCount: Int = 0,
        blockCount: Int = 0,
        attention: RemoteHostAttentionCounts = RemoteHostAttentionCounts(),
        serverVersion: String? = nil,
        os: String? = nil,
        arch: String? = nil,
        sandboxBackend: String? = nil,
        lingerEnabled: Bool? = nil,
        lastError: String? = nil,
        autoconnect: Bool = false,
        adHoc: Bool = false,
        tags: [String] = [],
        quicPort: UInt16? = nil,
        quicHost: String? = nil
    ) {
        self.name = name
        self.sshTarget = sshTarget
        self.state = state
        self.transport = transport
        self.rttMs = rttMs
        self.lastSeenMs = lastSeenMs
        self.reconnectCount = reconnectCount
        self.sessionCount = sessionCount
        self.blockCount = blockCount
        self.attention = attention
        self.serverVersion = serverVersion
        self.os = os
        self.arch = arch
        self.sandboxBackend = sandboxBackend
        self.lingerEnabled = lingerEnabled
        self.lastError = lastError
        self.autoconnect = autoconnect
        self.adHoc = adHoc
        self.tags = tags
        self.quicPort = quicPort
        self.quicHost = quicHost
    }

    /// True when the remote OS is macOS (`macos` / `darwin`).
    public var isMacOS: Bool {
        guard let os = os?.lowercased() else { return false }
        return os == "macos" || os == "darwin"
    }

    /// True when this host is actively connected (or connecting/reconnecting)
    /// and should appear in the sidebar. Disconnected hosts stay out of the
    /// sidebar and are connected via `⌘P >` or Settings → Remote Hosts.
    public var isProminentInSidebar: Bool {
        switch state {
        case .connected, .connecting, .reconnecting:
            return true
        case .disconnected, .authFailed, .unknown:
            return false
        }
    }

    /// Short human-readable transport description for menus and tooltips.
    public var transportDisplayName: String {
        switch transport {
        case .quic: "QUIC Roaming"
        case .sshMux: "SSH-Mux (yamux)"
        case .none: "Disconnected"
        case .unknown: "Remote"
        }
    }

    /// Compact transport glyph (`⚡` for QUIC, `⇄` for SSH-Mux).
    public var transportSymbolName: String {
        switch state {
        case .reconnecting, .connecting:
            return "arrow.triangle.2.circlepath"
        case .disconnected, .authFailed:
            return "wifi.slash"
        case .connected, .unknown:
            switch transport {
            case .quic: return "bolt.fill"
            case .sshMux: return "arrow.left.arrow.right"
            case .none, .unknown: return "network"
            }
        }
    }

    /// Compact OS icon for sidebar host headers.
    public var hostSymbolName: String {
        isMacOS ? "desktopcomputer" : "server.rack"
    }

    /// True when this remote host supports Aim's macOS Seatbelt sandbox.
    public var supportsSeatbeltSandbox: Bool {
        sandboxBackend == "seatbelt" || (sandboxBackend == nil && os == "macos")
    }

    /// True when the remote host's reported `aimd` version is older than `targetVersion`.
    public func isOutdated(comparedTo targetVersion: String?) -> Bool {
        guard let targetVersion, !targetVersion.isEmpty,
              let remoteVersion = serverVersion, !remoteVersion.isEmpty
        else {
            return false
        }
        return Nd7dLocator.isVersion(targetVersion, newerThan: remoteVersion)
    }
}

/// Typed result of `host.upgrade` RPC (`HostUpgradeResult` in `nd7-proto`).
public struct RemoteHostUpgradeResult: Equatable, Sendable {
    public let host: String
    public let sshTarget: String
    public let os: String
    public let arch: String
    public let previousVersion: String?
    public let installedVersion: String
    public let installPath: String
    public let restarted: Bool
    public let reconnected: Bool
    public let lingerEnabled: Bool?
    public let status: RemoteHostInfo?

    public init(
        host: String,
        sshTarget: String,
        os: String,
        arch: String,
        previousVersion: String? = nil,
        installedVersion: String,
        installPath: String,
        restarted: Bool,
        reconnected: Bool,
        lingerEnabled: Bool? = nil,
        status: RemoteHostInfo? = nil
    ) {
        self.host = host
        self.sshTarget = sshTarget
        self.os = os
        self.arch = arch
        self.previousVersion = previousVersion
        self.installedVersion = installedVersion
        self.installPath = installPath
        self.restarted = restarted
        self.reconnected = reconnected
        self.lingerEnabled = lingerEnabled
        self.status = status
    }
}
