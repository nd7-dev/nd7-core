import AppKit
import SwiftUI

import Nd7CoreModel

/// Presentation model for inline pane-mounted sandbox handoff banners, sharing
/// the exact visual structure and layout constraints of `PaneApprovalBannerDescriptor`.
public enum PaneSandboxBannerDescriptor: Equatable, Sendable {
    /// Shown on an unsandboxed pane when a live coding agent is detected,
    /// offering to open a new sandboxed window in the same session with the
    /// floating agent picker.
    case unsandboxedAgent(
        blockID: BlockID,
        agentName: String,
        program: ProgramKind,
        workingDirectory: String
    )

    /// Shown on a newly launched sandboxed window when `sandbox.unsandboxed_handoff == .ask`
    /// and the previous unsandboxed pane (or single-pane window) is still open.
    case closePreviousUnsandboxed(
        previousBlockID: BlockID,
        previousWindowID: WindowID,
        sessionID: SessionID,
        previousLabel: String,
        isSplitPane: Bool
    )

    /// Builds an `.unsandboxedAgent` prompt descriptor when `block` is an active
    /// unsandboxed coding agent running on a sandbox-capable host.
    public static func unsandboxedAgent(
        block: Block,
        remoteHost: RemoteHostInfo? = nil
    ) -> PaneSandboxBannerDescriptor? {
        guard !block.isPending,
              block.isActiveUnsandboxedAgent,
              let agentName = block.agentDisplayName
        else {
            return nil
        }
        if let remoteHost {
            let supportsSandbox = remoteHost.sandboxBackend == "seatbelt"
                || (remoteHost.sandboxBackend == nil && remoteHost.os == "macos")
            guard supportsSandbox else { return nil }
        }
        return .unsandboxedAgent(
            blockID: block.id,
            agentName: agentName,
            program: block.program,
            workingDirectory: abbreviateHomePath(block.workingDirectory)
        )
    }
}

/// Inline pane-mounted sandbox banner using the exact layout, spacing, and
/// pill language of `PaneApprovalBannerView`.
struct PaneSandboxPromptBannerView: View {
    let descriptor: PaneSandboxBannerDescriptor
    let theme: AppTheme
    let onStartInSandbox: (BlockID) -> Void
    let onDismissForPane: (BlockID) -> Void
    let onDontAskAgain: () -> Void
    let onClosePreviousUnsandboxed: (BlockID) -> Void
    let onKeepPreviousUnsandboxed: () -> Void
    let onSetUnsandboxedHandoff: (AimConfig.Sandbox.UnsandboxedHandoff) -> Void

    private static let amber = Color(red: 0.96, green: 0.66, blue: 0.19)
    private static let sandboxGreen = Color(red: 0.16, green: 0.68, blue: 0.34)
    private static let closeRed = Color(red: 0.90, green: 0.32, blue: 0.28)

    private var accentColor: Color {
        switch descriptor {
        case .unsandboxedAgent:
            Self.amber
        case .closePreviousUnsandboxed:
            Self.sandboxGreen
        }
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            bannerContent(spacing: 7, verticalPadding: 9, detailLineLimit: 2)
            bannerContent(spacing: 5, verticalPadding: 6, detailLineLimit: 1)
            bannerContent(spacing: 5, verticalPadding: 5, detailLineLimit: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            Rectangle()
                .fill(accentColor.opacity(theme.isDark ? 0.11 : 0.09))
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(accentColor.opacity(0.22))
                .frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(accentColor.opacity(0.32))
                .frame(height: 1)
        }
    }

    private func bannerContent(
        spacing: CGFloat,
        verticalPadding: CGFloat,
        detailLineLimit: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            headerRow
            if detailLineLimit > 0 {
                detailRow(lineLimit: detailLineLimit)
            }
            actionRow
        }
        .padding(.horizontal, 12)
        .padding(.vertical, verticalPadding)
    }

    @ViewBuilder
    private var headerRow: some View {
        switch descriptor {
        case let .unsandboxedAgent(_, agentName, program, workingDirectory):
            HStack(spacing: 6) {
                Image(systemName: "shield.slash.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Self.amber)

                Text("UNSANDBOXED AGENT")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(Self.amber)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Self.amber.opacity(0.16))
                    )

                ProgramIconView(program: program, size: 13, darkMode: theme.isDark)

                Text("Start this \(agentName) session in sandbox mode instead?")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(theme.foregroundColor.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                if !workingDirectory.isEmpty {
                    Text(workingDirectory)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.foregroundColor.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(theme.foregroundColor.opacity(0.08))
                        )
                }

                Spacer(minLength: 4)
            }
            .fixedSize(horizontal: false, vertical: true)

        case let .closePreviousUnsandboxed(_, _, _, previousLabel, isSplitPane):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Self.sandboxGreen)

                Text("SANDBOXED")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(Self.sandboxGreen)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Self.sandboxGreen.opacity(0.16))
                    )

                Text(isSplitPane ? "Close the previous unsandboxed pane?" : "Close the previous unsandboxed window?")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(theme.foregroundColor.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                if !previousLabel.isEmpty {
                    Text(previousLabel)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.foregroundColor.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(theme.foregroundColor.opacity(0.08))
                        )
                }

                Spacer(minLength: 4)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func detailRow(lineLimit: Int) -> some View {
        let leadLabel: String
        let bodyText: String
        switch descriptor {
        case .unsandboxedAgent:
            leadLabel = "New sandboxed window:"
            bodyText = "Opens a new sandboxed window in this session at the same directory where you can pick which agent to start (use /resume if continuing a conversation)."
        case let .closePreviousUnsandboxed(_, _, _, _, isSplitPane):
            leadLabel = "Handoff:"
            bodyText = isSplitPane
                ? "Your new sandboxed window is running. Close only the unsandboxed pane (keeping sibling panes open) or keep it — change this default in Settings → Sandbox."
                : "Your new sandboxed window is running. Close the previous unsandboxed window or keep it open — you can change this default in Settings → Sandbox."
        }

        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(leadLabel)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(theme.foregroundColor.opacity(0.50))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: true)

            Text(bodyText)
                .font(.system(size: 11))
                .foregroundStyle(theme.foregroundColor.opacity(0.76))
                .lineLimit(lineLimit)
                .truncationMode(.tail)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, lineLimit > 1 ? 5 : 3)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(theme.foregroundColor.opacity(theme.isDark ? 0.05 : 0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            theme.foregroundColor.opacity(0.10),
                            style: StrokeStyle(lineWidth: 0.75, dash: [3, 2])
                        )
                )
        )
    }

    @ViewBuilder
    private var actionRow: some View {
        switch descriptor {
        case let .unsandboxedAgent(blockID, _, _, _):
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        BannerActionButton(
                            title: "Start in Sandbox…",
                            symbol: "checkmark.shield.fill",
                            tint: Self.sandboxGreen,
                            prominent: true,
                            theme: theme
                        ) {
                            onStartInSandbox(blockID)
                        }

                        BannerActionButton(
                            title: "Keep Unsandboxed",
                            symbol: "xmark",
                            tint: theme.foregroundColor.opacity(0.76),
                            prominent: false,
                            theme: theme
                        ) {
                            onDismissForPane(blockID)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)

                BannerActionButton(
                    title: "Don't Ask Again",
                    symbol: "bell.slash",
                    tint: theme.foregroundColor.opacity(0.62),
                    prominent: false,
                    theme: theme
                ) {
                    onDontAskAgain()
                }
            }
            .fixedSize(horizontal: false, vertical: true)

        case let .closePreviousUnsandboxed(previousBlockID, _, _, _, isSplitPane):
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        BannerActionButton(
                            title: isSplitPane ? "Close Pane" : "Close Unsandboxed",
                            symbol: "xmark.circle.fill",
                            tint: Self.closeRed,
                            prominent: true,
                            theme: theme
                        ) {
                            onClosePreviousUnsandboxed(previousBlockID)
                        }

                        BannerActionButton(
                            title: "Keep Open",
                            symbol: "rectangle.on.rectangle",
                            tint: theme.foregroundColor.opacity(0.78),
                            prominent: false,
                            theme: theme
                        ) {
                            onKeepPreviousUnsandboxed()
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)

                BannerActionButton(
                    title: "Always Close",
                    symbol: "checkmark.circle",
                    tint: Self.amber,
                    prominent: false,
                    theme: theme
                ) {
                    onSetUnsandboxedHandoff(.close)
                    onClosePreviousUnsandboxed(previousBlockID)
                }

                BannerActionButton(
                    title: "Always Keep",
                    symbol: "bell.slash",
                    tint: theme.foregroundColor.opacity(0.62),
                    prominent: false,
                    theme: theme
                ) {
                    onSetUnsandboxedHandoff(.keep)
                    onKeepPreviousUnsandboxed()
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// AppKit container embedding `PaneSandboxPromptBannerView` inside `PaneCardView`.
@MainActor
final class PaneSandboxPromptBannerHost: NSView {
    var onStartInSandbox: ((BlockID) -> Void)?
    var onDismissForPane: ((BlockID) -> Void)?
    var onDontAskAgain: (() -> Void)?
    var onClosePreviousUnsandboxed: ((BlockID) -> Void)?
    var onKeepPreviousUnsandboxed: (() -> Void)?
    var onSetUnsandboxedHandoff: ((AimConfig.Sandbox.UnsandboxedHandoff) -> Void)?

    private var hostingView: NSHostingView<PaneSandboxPromptBannerView>?
    private var currentDescriptor: PaneSandboxBannerDescriptor?
    private var currentThemeID: String = ""

    var hasPrompt: Bool { currentDescriptor != nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PaneSandboxPromptBannerHost is created in code, never from a nib")
    }

    /// Updates the banner for `descriptor`. Returns `true` if visibility or
    /// content changed and the parent card should re-lay out.
    @discardableResult
    func configure(descriptor: PaneSandboxBannerDescriptor?, theme: AppTheme) -> Bool {
        if descriptor == currentDescriptor && currentThemeID == theme.id {
            return false
        }
        currentDescriptor = descriptor
        currentThemeID = theme.id

        guard let descriptor else {
            isHidden = true
            hostingView?.removeFromSuperview()
            hostingView = nil
            return true
        }

        let view = PaneSandboxPromptBannerView(
            descriptor: descriptor,
            theme: theme,
            onStartInSandbox: { [weak self] blockID in
                self?.onStartInSandbox?(blockID)
            },
            onDismissForPane: { [weak self] blockID in
                self?.onDismissForPane?(blockID)
            },
            onDontAskAgain: { [weak self] in
                self?.onDontAskAgain?()
            },
            onClosePreviousUnsandboxed: { [weak self] prevBlockID in
                self?.onClosePreviousUnsandboxed?(prevBlockID)
            },
            onKeepPreviousUnsandboxed: { [weak self] in
                self?.onKeepPreviousUnsandboxed?()
            },
            onSetUnsandboxedHandoff: { [weak self] mode in
                self?.onSetUnsandboxedHandoff?(mode)
            }
        )
        if let existing = hostingView {
            existing.rootView = view
        } else {
            let hosted = NSHostingView(rootView: view)
            hosted.translatesAutoresizingMaskIntoConstraints = true
            hosted.autoresizingMask = []
            hosted.sizingOptions = []
            hosted.safeAreaRegions = []
            hosted.frame = bounds
            addSubview(hosted)
            hostingView = hosted
        }
        isHidden = false
        return true
    }

    func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        guard hasPrompt, let hostingView else { return 0 }
        let safeWidth = max(240, width)
        let savedFrame = hostingView.frame
        defer { hostingView.frame = savedFrame }
        hostingView.frame = NSRect(x: 0, y: 0, width: safeWidth, height: 140)
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize.height
        return min(150, max(82, fitting.isFinite ? fitting : 96))
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        hostingView?.frame = bounds
    }

    override func layout() {
        super.layout()
        hostingView?.frame = bounds
    }
}
