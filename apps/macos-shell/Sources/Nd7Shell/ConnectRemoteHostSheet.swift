import SwiftUI

import Nd7CoreModel

/// Post-save connection behavior triggered after saving an edited remote host.
enum RemoteHostPostSaveAction: Equatable, Sendable {
    case none
    case connect
    case reconnect
}

/// Primary/secondary button configuration for editing an existing remote host.
enum RemoteHostEditButtons: Equatable, Sendable {
    /// Non-connected host: secondary `Save` + primary `Save & Connect`.
    case saveAndConnect
    /// Connected host, metadata-only edit: primary `Save`.
    case saveOnly
    /// Connected host, target changed (same alias): secondary `Save` + primary `Save & Reconnect`.
    case saveOrReconnect
    /// Connected host, alias renamed: primary `Save & Reconnect` (old alias is removed).
    case saveAndReconnectOnly
}

/// Validated remote host fields ready to send to `Nd7Backend.addRemoteHost` /
/// `Nd7Backend.updateRemoteHost`.
struct ValidatedRemoteHostInput: Equatable, Sendable {
    let name: String
    let sshTarget: String
    let autoconnect: Bool
    let quicHost: String?
    let quicPort: UInt16?
    let tags: [String]
}

/// Editable form state for creating or updating an Aim Roam remote host.
/// Shared across `ConnectRemoteHostSheet`, `EditRemoteHostSheet`, and
/// `RemoteHostsSettingsPane` with validation matching `AimHostsConfig`.
struct RemoteHostFormDraft: Equatable, Sendable {
    var alias: String
    var sshTarget: String
    var autoconnect: Bool
    var quicHost: String
    var quicPortText: String
    var tagsText: String

    init(
        alias: String = "",
        sshTarget: String = "",
        autoconnect: Bool = false,
        quicHost: String = "",
        quicPortText: String = "",
        tagsText: String = ""
    ) {
        self.alias = alias
        self.sshTarget = sshTarget
        self.autoconnect = autoconnect
        self.quicHost = quicHost
        self.quicPortText = quicPortText
        self.tagsText = tagsText
    }

    init(host: RemoteHostInfo) {
        self.alias = host.name
        self.sshTarget = host.sshTarget
        self.autoconnect = host.autoconnect
        self.quicHost = host.quicHost ?? ""
        self.quicPortText = host.quicPort.map(String.init) ?? ""
        self.tagsText = host.tags.joined(separator: ", ")
    }

    /// True when the user has entered anything in any text field.
    var hasAnyInput: Bool {
        !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !sshTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || hasAdvancedValues
    }

    /// True when any advanced field (`quicHost`, `quicPortText`, `tagsText`) is non-empty.
    var hasAdvancedValues: Bool {
        !quicHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !quicPortText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !tagsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Determines which save / reconnect buttons should appear when editing `host`.
    func editButtons(for host: RemoteHostInfo) -> RemoteHostEditButtons {
        guard host.state == .connected else {
            return .saveAndConnect
        }
        let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAlias != host.name {
            return .saveAndReconnectOnly
        }
        let trimmedTarget = sshTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTarget = trimmedTarget.isEmpty ? trimmedAlias : trimmedTarget
        let normalizedTarget = (try? AimHostsConfig.validateSSHTarget(resolvedTarget).get()) ?? resolvedTarget
        let trimmedQuicHost = quicHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedQuicHost: String? = trimmedQuicHost.isEmpty ? nil : trimmedQuicHost
        let trimmedQuicPort = quicPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedQuicPort: UInt16? = trimmedQuicPort.isEmpty ? nil : UInt16(trimmedQuicPort)
        let targetChanged = normalizedTarget != host.sshTarget
            || normalizedQuicHost != host.quicHost
            || normalizedQuicPort != host.quicPort
        return targetChanged ? .saveOrReconnect : .saveOnly
    }

    /// Validates and normalizes all fields, returning a clear inline error message on failure.
    func validated(
        existingHostNames: Set<String> = [],
        originalAlias: String? = nil
    ) -> Result<ValidatedRemoteHostInput, AimHostValidationError> {
        let validAlias: String
        switch AimHostsConfig.validateHostAlias(alias) {
        case let .success(v):
            validAlias = v
        case let .failure(err):
            return .failure(err)
        }

        let trimmedOriginal = originalAlias?.trimmingCharacters(in: .whitespacesAndNewlines)
        if validAlias != trimmedOriginal && existingHostNames.contains(validAlias) {
            return .failure(AimHostValidationError("Host `\(validAlias)` already exists"))
        }

        let rawTarget = sshTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetCandidate = rawTarget.isEmpty ? validAlias : rawTarget
        let validTarget: String
        switch AimHostsConfig.validateSSHTarget(targetCandidate) {
        case let .success(v):
            validTarget = v
        case let .failure(err):
            return .failure(err)
        }

        let trimmedQuicHost = quicHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedQuicHost: String?
        if trimmedQuicHost.isEmpty {
            resolvedQuicHost = nil
        } else {
            switch AimHostsConfig.validateQuicHost(trimmedQuicHost) {
            case let .success(v):
                resolvedQuicHost = v
            case let .failure(err):
                return .failure(err)
            }
        }

        let trimmedPort = quicPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedQuicPort: UInt16?
        if trimmedPort.isEmpty {
            resolvedQuicPort = nil
        } else if let parsed = UInt16(trimmedPort), parsed >= 1 {
            resolvedQuicPort = parsed
        } else {
            return .failure(AimHostValidationError("QUIC port must be a whole number between 1 and 65535"))
        }

        var seenTags = Set<String>()
        var parsedTags: [String] = []
        for piece in tagsText.split(separator: ",") {
            let tag = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tag.isEmpty && seenTags.insert(tag).inserted {
                parsedTags.append(tag)
            }
        }

        return .success(
            ValidatedRemoteHostInput(
                name: validAlias,
                sshTarget: validTarget,
                autoconnect: autoconnect,
                quicHost: resolvedQuicHost,
                quicPort: resolvedQuicPort,
                tags: parsedTags
            )
        )
    }
}

/// Sheet for connecting to a discovered `~/.ssh/config` host or adding a new
/// Aim Roam remote host (`hosts.toml`) without leaving Aim.app.
struct ConnectRemoteHostSheet: View {
    private let hostsProvider: () -> [RemoteHostInfo]
    let theme: AppTheme
    let onConnectExisting: (String) -> Void
    let onEditExisting: ((RemoteHostInfo) -> Void)?
    let onSubmitCustom: (ValidatedRemoteHostInput, Bool, @escaping @MainActor (String?) -> Void) -> Void
    let onCancel: () -> Void

    @State private var draft = RemoteHostFormDraft()
    @State private var showAdvanced = false
    @State private var isSubmitting = false
    @State private var rpcError: String?

    var hosts: [RemoteHostInfo] {
        hostsProvider()
    }

    init(
        hostsProvider: @escaping () -> [RemoteHostInfo],
        theme: AppTheme,
        onConnectExisting: @escaping (String) -> Void,
        onEditExisting: ((RemoteHostInfo) -> Void)? = nil,
        onSubmitCustom: @escaping (ValidatedRemoteHostInput, Bool, @escaping @MainActor (String?) -> Void) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.hostsProvider = hostsProvider
        self.theme = theme
        self.onConnectExisting = onConnectExisting
        self.onEditExisting = onEditExisting
        self.onSubmitCustom = onSubmitCustom
        self.onCancel = onCancel
    }

    init(
        hosts: [RemoteHostInfo],
        theme: AppTheme,
        onConnectExisting: @escaping (String) -> Void,
        onEditExisting: ((RemoteHostInfo) -> Void)? = nil,
        onSubmitCustom: @escaping (ValidatedRemoteHostInput, Bool, @escaping @MainActor (String?) -> Void) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.init(
            hostsProvider: { hosts },
            theme: theme,
            onConnectExisting: onConnectExisting,
            onEditExisting: onEditExisting,
            onSubmitCustom: onSubmitCustom,
            onCancel: onCancel
        )
    }

    private var validationResult: Result<ValidatedRemoteHostInput, AimHostValidationError> {
        draft.validated(existingHostNames: Set(hosts.map(\.name)))
    }

    private var inlineError: String? {
        if let rpcError, !rpcError.isEmpty {
            return rpcError
        }
        guard draft.hasAnyInput else { return nil }
        if case let .failure(err) = validationResult {
            return err.message
        }
        return nil
    }

    private var canSubmitCustom: Bool {
        guard !isSubmitting else { return false }
        if case .success = validationResult {
            return true
        }
        return false
    }

    var body: some View {
        let currentHosts = hosts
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

            if !currentHosts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("DISCOVERED & SAVED HOSTS")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(.secondary)

                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 3) {
                            ForEach(currentHosts) { host in
                                ConnectHostCandidateRow(
                                    host: host,
                                    onConnect: {
                                        guard !isSubmitting else { return }
                                        onConnectExisting(host.name)
                                    },
                                    onEdit: onEditExisting.map { handler in
                                        {
                                            guard !isSubmitting else { return }
                                            handler(host)
                                        }
                                    }
                                )
                                .disabled(isSubmitting)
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

                RemoteHostPrimaryFields(
                    draft: $draft,
                    onSubmit: { submitCustom(connectAfterSave: true) }
                )

                RemoteHostAdvancedDisclosure(
                    draft: $draft,
                    isExpanded: $showAdvanced,
                    onSubmit: { submitCustom(connectAfterSave: true) }
                )

                if let error = inlineError {
                    RemoteHostInlineErrorView(message: error)
                }
            }

            HStack(spacing: 8) {
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSubmitting)
                Spacer()
                if isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                }
                Button("Add") {
                    submitCustom(connectAfterSave: false)
                }
                .disabled(!canSubmitCustom)
                Button("Add & Connect") {
                    submitCustom(connectAfterSave: true)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmitCustom)
            }
            .padding(.top, 4)
        }
        .padding(18)
        .frame(width: 440)
        .onChange(of: draft) { _, _ in
            if rpcError != nil {
                rpcError = nil
            }
        }
        .preferredColorScheme(theme.isDark ? .dark : .light)
    }

    private func submitCustom(connectAfterSave: Bool) {
        guard !isSubmitting, case let .success(input) = validationResult else { return }
        rpcError = nil
        isSubmitting = true
        onSubmitCustom(input, connectAfterSave) { errorMessage in
            isSubmitting = false
            rpcError = errorMessage
        }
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

/// Sheet for editing any existing saved or `~/.ssh/config`-discovered remote host.
struct EditRemoteHostSheet: View {
    let host: RemoteHostInfo
    let existingHostNames: Set<String>
    let theme: AppTheme
    let onSave: (ValidatedRemoteHostInput, RemoteHostPostSaveAction, @escaping @MainActor (String?) -> Void) -> Void
    let onRemove: () -> Void
    let onCancel: () -> Void

    @State private var draft: RemoteHostFormDraft
    @State private var showAdvanced: Bool
    @State private var isSaving = false
    @State private var rpcError: String?

    init(
        host: RemoteHostInfo,
        existingHostNames: Set<String> = [],
        theme: AppTheme,
        onSave: @escaping (ValidatedRemoteHostInput, RemoteHostPostSaveAction, @escaping @MainActor (String?) -> Void) -> Void,
        onRemove: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.host = host
        self.existingHostNames = existingHostNames
        self.theme = theme
        self.onSave = onSave
        self.onRemove = onRemove
        self.onCancel = onCancel
        let initial = RemoteHostFormDraft(host: host)
        _draft = State(initialValue: initial)
        _showAdvanced = State(initialValue: initial.hasAdvancedValues)
    }

    private var validationResult: Result<ValidatedRemoteHostInput, AimHostValidationError> {
        draft.validated(existingHostNames: existingHostNames, originalAlias: host.name)
    }

    private var editButtons: RemoteHostEditButtons {
        draft.editButtons(for: host)
    }

    private var defaultPostSaveAction: RemoteHostPostSaveAction {
        switch editButtons {
        case .saveAndConnect: .connect
        case .saveOnly: .none
        case .saveOrReconnect, .saveAndReconnectOnly: .reconnect
        }
    }

    private var inlineError: String? {
        if let rpcError, !rpcError.isEmpty {
            return rpcError
        }
        if case let .failure(err) = validationResult {
            return err.message
        }
        return nil
    }

    private var canSave: Bool {
        guard !isSaving else { return false }
        if case .success = validationResult {
            return true
        }
        return false
    }

    private var subtitleText: String {
        if host.adHoc {
            return "Discovered from ~/.ssh/config — saving customizes this host in ~/.config/aim/hosts.toml."
        }
        return "Changes are persisted to ~/.config/aim/hosts.toml."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                Image(systemName: host.hostSymbolName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(nsColor: PaneHeaderView.remoteAccentColor))
                    .frame(width: 28, height: 28)
                    .background(
                        Color(nsColor: PaneHeaderView.remoteAccentColor).opacity(0.15),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                VStack(alignment: .leading, spacing: 1) {
                    Text("Edit Remote Host")
                        .font(.system(size: 14, weight: .semibold))
                    Text(subtitleText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 8) {
                RemoteHostPrimaryFields(
                    draft: $draft,
                    onSubmit: { submit(postSaveAction: defaultPostSaveAction) }
                )

                RemoteHostAdvancedDisclosure(
                    draft: $draft,
                    isExpanded: $showAdvanced,
                    onSubmit: { submit(postSaveAction: defaultPostSaveAction) }
                )

                if let error = inlineError {
                    RemoteHostInlineErrorView(message: error)
                }
            }

            HStack(spacing: 8) {
                Button(host.adHoc ? "Hide Host" : "Remove Host", role: .destructive, action: onRemove)
                    .disabled(isSaving)

                Spacer()

                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                }

                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)

                switch editButtons {
                case .saveOnly:
                    Button("Save") {
                        submit(postSaveAction: .none)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                case .saveAndReconnectOnly:
                    Button("Save & Reconnect") {
                        submit(postSaveAction: .reconnect)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                case .saveOrReconnect:
                    Button("Save") {
                        submit(postSaveAction: .none)
                    }
                    .disabled(!canSave)

                    Button("Save & Reconnect") {
                        submit(postSaveAction: .reconnect)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                case .saveAndConnect:
                    Button("Save") {
                        submit(postSaveAction: .none)
                    }
                    .disabled(!canSave)

                    Button("Save & Connect") {
                        submit(postSaveAction: .connect)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                }
            }
            .padding(.top, 4)
        }
        .padding(18)
        .frame(width: 440)
        .onChange(of: draft) { _, _ in
            if rpcError != nil {
                rpcError = nil
            }
        }
        .preferredColorScheme(theme.isDark ? .dark : .light)
    }

    private func submit(postSaveAction: RemoteHostPostSaveAction) {
        guard !isSaving, case let .success(input) = validationResult else { return }
        rpcError = nil
        isSaving = true
        onSave(input, postSaveAction) { errorMessage in
            isSaving = false
            rpcError = errorMessage
        }
    }
}

// MARK: - Shared Form Controls

struct RemoteHostPrimaryFields: View {
    @Binding var draft: RemoteHostFormDraft
    let onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Alias")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("e.g. prod-eu", text: $draft.alias)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(onSubmit)
                }
                .frame(width: 140)

                VStack(alignment: .leading, spacing: 3) {
                    Text("SSH Target")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("user@host or ssh alias", text: $draft.sshTarget)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(onSubmit)
                }
            }

            Toggle("Connect automatically on launch", isOn: $draft.autoconnect)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))
        }
    }
}

struct RemoteHostAdvancedDisclosure: View {
    @Binding var draft: RemoteHostFormDraft
    @Binding var isExpanded: Bool
    let onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text("Advanced (QUIC & Tags)")
                        .font(.system(size: 11, weight: .medium))
                    if !isExpanded && draft.hasAdvancedValues {
                        Circle()
                            .fill(Color(nsColor: PaneHeaderView.remoteAccentColor))
                            .frame(width: 5, height: 5)
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("QUIC Host")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            TextField("Optional direct IP / Tailscale host", text: $draft.quicHost)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit(onSubmit)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text("QUIC Port")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            TextField("Auto", text: $draft.quicPortText)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit(onSubmit)
                        }
                        .frame(width: 88)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Tags")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("Comma-separated, e.g. gpu, prod", text: $draft.tagsText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(onSubmit)
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.035))
                )
            }
        }
    }
}

struct RemoteHostInlineErrorView: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.orange.opacity(0.10))
        )
    }
}

private struct ConnectHostCandidateRow: View {
    let host: RemoteHostInfo
    let onConnect: () -> Void
    let onEdit: (() -> Void)?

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
        HStack(spacing: 6) {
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
                                .lineLimit(1)
                                .truncationMode(.tail)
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
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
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
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(Color(nsColor: PaneHeaderView.remoteAccentColor))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Color(nsColor: PaneHeaderView.remoteAccentColor).opacity(hovered ? 0.22 : 0.12),
                                in: Capsule()
                            )
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let onEdit {
                Button(action: onEdit) {
                    Image(systemName: "pencil")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.primary.opacity(hovered ? 0.08 : 0))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(hovered ? 1 : 0)
                .allowsHitTesting(hovered)
                .help("Edit \(host.name)…")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hovered ? Color.primary.opacity(0.06) : Color.primary.opacity(0.025))
        )
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}
