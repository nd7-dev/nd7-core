import AppKit
import SwiftUI

import Nd7CoreModel

/// Presentation model for the inline unsandboxed-agent sandbox prompt banner,
/// matching the visual structure and layout of `PaneApprovalBannerDescriptor`.
public struct PaneSandboxPromptDescriptor: Equatable, Sendable {
    public let blockID: BlockID
    public let agentName: String
    public let program: ProgramKind
    public let workingDirectory: String

    /// Returns a descriptor when `block` is an active unsandboxed coding agent
    /// running on a host that supports Seatbelt sandboxing; returns `nil` for
    /// idle shells, sandboxed panes, exited panes, pending panes, or remote
    /// hosts without a sandbox backend.
    public init?(block: Block, remoteHost: RemoteHostInfo? = nil) {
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
        self.blockID = block.id
        self.agentName = agentName
        self.program = block.program
        self.workingDirectory = abbreviateHomePath(block.workingDirectory)
    }
}

/// Inline pane-mounted prompt offering to restart & resume a newly detected
/// unsandboxed coding agent inside the Seatbelt sandbox. Uses the exact layout,
/// spacing, and pill language of `PaneApprovalBannerView`.
struct PaneSandboxPromptBannerView: View {
    let descriptor: PaneSandboxPromptDescriptor
    let theme: AppTheme
    let onSandboxAndResume: (BlockID) -> Void
    let onDismissForPane: (BlockID) -> Void
    let onDontAskAgain: () -> Void

    private static let amber = Color(red: 0.96, green: 0.66, blue: 0.19)
    private static let sandboxGreen = Color(red: 0.16, green: 0.68, blue: 0.34)

    var body: some View {
        ViewThatFits(in: .vertical) {
            bannerContent(spacing: 7, verticalPadding: 9, detailLineLimit: 2)
            bannerContent(spacing: 5, verticalPadding: 6, detailLineLimit: 1)
            bannerContent(spacing: 5, verticalPadding: 5, detailLineLimit: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            Rectangle()
                .fill(Self.amber.opacity(theme.isDark ? 0.11 : 0.09))
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Self.amber.opacity(0.22))
                .frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Self.amber.opacity(0.32))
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

    // Row 1: Unsandboxed agent badge, agent icon + label, and working directory pill.
    private var headerRow: some View {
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

            ProgramIconView(program: descriptor.program, size: 13, darkMode: theme.isDark)

            Text("\(descriptor.agentName) is running unsandboxed")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(theme.foregroundColor.opacity(0.95))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            if !descriptor.workingDirectory.isEmpty {
                Text(descriptor.workingDirectory)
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

    // Row 2: Explicit Ctrl+C restart & resume explanation matching the approval banner box.
    private func detailRow(lineLimit: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("Restart & resume:")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(theme.foregroundColor.opacity(0.50))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: true)

            Text(
                "Aim will cleanly exit \(descriptor.agentName) (Ctrl+C) and restart it inside the sandbox, resuming the same session (or starting fresh if no messages were sent yet)."
            )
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

    // Row 3: Action pills matching `PaneApprovalBannerView.actionRow`.
    private var actionRow: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    BannerActionButton(
                        title: "Sandbox & Resume",
                        symbol: "checkmark.shield.fill",
                        tint: Self.sandboxGreen,
                        prominent: true,
                        theme: theme
                    ) {
                        onSandboxAndResume(descriptor.blockID)
                    }

                    BannerActionButton(
                        title: "Keep Unsandboxed",
                        symbol: "xmark",
                        tint: theme.foregroundColor.opacity(0.76),
                        prominent: false,
                        theme: theme
                    ) {
                        onDismissForPane(descriptor.blockID)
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
    }
}

/// AppKit container embedding `PaneSandboxPromptBannerView` inside `PaneCardView`.
@MainActor
final class PaneSandboxPromptBannerHost: NSView {
    var onSandboxAndResume: ((BlockID) -> Void)?
    var onDismissForPane: ((BlockID) -> Void)?
    var onDontAskAgain: (() -> Void)?

    private var hostingView: NSHostingView<PaneSandboxPromptBannerView>?
    private var currentDescriptor: PaneSandboxPromptDescriptor?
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
    func configure(descriptor: PaneSandboxPromptDescriptor?, theme: AppTheme) -> Bool {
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
            onSandboxAndResume: { [weak self] blockID in
                self?.onSandboxAndResume?(blockID)
            },
            onDismissForPane: { [weak self] blockID in
                self?.onDismissForPane?(blockID)
            },
            onDontAskAgain: { [weak self] in
                self?.onDontAskAgain?()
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
