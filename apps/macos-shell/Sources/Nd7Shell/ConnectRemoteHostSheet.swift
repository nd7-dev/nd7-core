import SwiftUI

import Nd7CoreModel

/// Sheet for connecting to a discovered `~/.ssh/config` host or adding a new
/// Aim Roam remote host (`hosts.toml`) without leaving Aim.app.
struct ConnectRemoteHostSheet: View {
    let hosts: [RemoteHostInfo]
    let theme: AppTheme
    let onConnectExisting: (String) -> Void
    let onAddAndConnect: (String, String, Bool) -> Void
    let onCancel: () -> Void

    @State private var alias: String = ""
    @State private var sshTarget: String = ""
    @State private var autoconnect: Bool = false

    private var trimmedAlias: String {
        alias.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedTarget: String {
        let target = sshTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        return target.isEmpty ? trimmedAlias : target
    }

    private var canSubmitCustom: Bool {
        !trimmedAlias.isEmpty && !trimmedAlias.contains(" ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                Image(systemName: "network")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(nsColor: PaneHeaderView.remoteAccentColor))
                    .frame(width: 28, height: 28)
                    .background(
                        Color(nsColor: PaneHeaderView.remoteAccentColor).opacity(0.15),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                VStack(alignment: .leading, spacing: 1) {
                    Text("Connect Remote Host")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Aim Roam connects over QUIC (direct) or SSH-Mux fallback.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if !hosts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("DISCOVERED & SAVED HOSTS")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(.secondary)

                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 3) {
                            ForEach(hosts) { host in
                                ConnectHostCandidateRow(host: host) {
                                    onConnectExisting(host.name)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 165)
                }

                Divider()
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("ADD CUSTOM HOST")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Alias")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("e.g. prod-eu", text: $alias)
                            .textFieldStyle(.roundedBorder)
                    }
                    .frame(width: 130)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("SSH Target")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("user@host or ssh alias", text: $sshTarget)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                if canSubmitCustom {
                                    onAddAndConnect(trimmedAlias, trimmedTarget, autoconnect)
                                }
                            }
                    }
                }

                Toggle("Connect automatically on launch", isOn: $autoconnect)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
            }

            HStack {
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Add & Connect") {
                    onAddAndConnect(trimmedAlias, trimmedTarget, autoconnect)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmitCustom)
            }
            .padding(.top, 4)
        }
        .padding(18)
        .frame(width: 420)
        .preferredColorScheme(theme.isDark ? .dark : .light)
    }

    nonisolated static func actionLabel(for state: RemoteHostConnectionState) -> String {
        switch state {
        case .connecting, .reconnecting: "Connecting…"
        case .authFailed: "Retry"
        case .disconnected, .unknown: "Connect"
        case .connected: "Connected"
        }
    }
}

private struct ConnectHostCandidateRow: View {
    let host: RemoteHostInfo
    let onConnect: () -> Void

    @State private var hovered = false

    private var statusColor: Color {
        switch host.state {
        case .connected: Color.green
        case .connecting, .reconnecting: Color.orange
        case .authFailed: Color.red
        case .disconnected, .unknown: Color.secondary.opacity(0.45)
        }
    }

    var body: some View {
        Button(action: onConnect) {
            HStack(spacing: 9) {
                Image(systemName: host.hostSymbolName)
                    .font(.system(size: 12.5))
                    .foregroundStyle(
                        host.state == .connected
                            ? Color(nsColor: PaneHeaderView.remoteAccentColor)
                            : .secondary
                    )
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(host.name)
                            .font(.system(size: 12.5, weight: .medium))
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                    }
                    Text(host.sshTarget)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if host.state == .connected {
                    let badgeText = host.rttMs.map { "\(host.transportDisplayName) · \($0)ms" }
                        ?? host.transportDisplayName
                    Text(badgeText)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color(nsColor: PaneHeaderView.remoteAccentColor))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Color(nsColor: PaneHeaderView.remoteAccentColor).opacity(0.14),
                            in: Capsule()
                        )
                } else {
                    Text(ConnectRemoteHostSheet.actionLabel(for: host.state))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(nsColor: PaneHeaderView.remoteAccentColor))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Color(nsColor: PaneHeaderView.remoteAccentColor).opacity(hovered ? 0.22 : 0.12),
                            in: Capsule()
                        )
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hovered ? Color.primary.opacity(0.06) : Color.primary.opacity(0.025))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
