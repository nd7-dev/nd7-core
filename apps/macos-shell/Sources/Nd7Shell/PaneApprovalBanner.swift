import AppKit
import SwiftUI

import Nd7CoreModel

/// Prompt-injection-resistant presentation model separating server-verified
/// permission fields from untrusted agent-supplied justification text.
public struct PaneApprovalBannerDescriptor: Equatable, Sendable {
    public let requestID: RequestID
    public let actionTitle: String
    public let verifiedTarget: String
    public let requestedScopeLabel: String
    public let untrustedReason: String
    public let isOpenURL: Bool
    public let queuedCount: Int

    public init(request: PermissionRequest, queuedCount: Int = 1) {
        self.requestID = request.id
        self.queuedCount = max(1, queuedCount)
        self.untrustedReason = request.reason

        switch request.kind {
        case let .writeAccess(path):
            let target = request.canonicalTarget.isEmpty ? path : request.canonicalTarget
            self.actionTitle = "Write access"
            self.verifiedTarget = abbreviateHomePath(target)
            self.isOpenURL = false
        case let .blockAccess(target, capabilities):
            let caps = capabilities.map(\.rawValue).sorted().joined(separator: ", ")
            self.actionTitle = caps.isEmpty ? "Block access" : "Block access (\(caps))"
            self.verifiedTarget = "block:\(target.rawValue.prefix(12))"
            self.isOpenURL = false
        case let .openURL(url):
            let target = request.canonicalTarget.isEmpty ? url.absoluteString : request.canonicalTarget
            self.actionTitle = "Open URL"
            self.verifiedTarget = target
            self.isOpenURL = true
        }

        switch request.requestedScope {
        case .once:
            self.requestedScopeLabel = "once"
        case let .ttl(seconds):
            let minutes = max(1, Int((seconds / 60.0).rounded()))
            self.requestedScopeLabel = "\(minutes)m"
        case .session:
            self.requestedScopeLabel = "session"
        }
    }

    /// Minimum height guaranteed for the inline approval banner whenever the
    /// pane is tall enough to show it (`availableBelowHeader > 120`), ensuring
    /// the Allow/Deny action row is never clipped in compact vertical splits.
    public static let minimumBannerHeight: CGFloat = 82

    /// Resolves the banner height for a pane given its preferred fitting height
    /// and vertical space below the header.
    public static func resolvedBannerHeight(
        preferred: CGFloat,
        availableBelowHeader: CGFloat
    ) -> CGFloat {
        guard availableBelowHeader > 120, preferred > 0 else { return 0 }
        let cap = max(minimumBannerHeight, availableBelowHeader * 0.45)
        return min(preferred, min(cap, availableBelowHeader))
    }
}

/// Inline pane-mounted F6 approval banner with strict visual separation between
/// server-verified fields (canonical path/target/URL, capabilities, scope) and
/// untrusted agent reason text.
struct PaneApprovalBannerView: View {
    let descriptor: PaneApprovalBannerDescriptor
    let theme: AppTheme
    let onResolve: (RequestID, Bool, PermissionScope?) -> Void

    private static let amber = Color(red: 0.96, green: 0.66, blue: 0.19)
    private static let allowGreen = Color(red: 0.16, green: 0.68, blue: 0.34)
    private static let denyRed = Color(red: 0.90, green: 0.32, blue: 0.28)

    var body: some View {
        ViewThatFits(in: .vertical) {
            bannerContent(spacing: 7, verticalPadding: 9, reasonLineLimit: 2)
            bannerContent(spacing: 5, verticalPadding: 6, reasonLineLimit: 1)
            bannerContent(spacing: 5, verticalPadding: 5, reasonLineLimit: 0)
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
        reasonLineLimit: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            headerRow
            if reasonLineLimit > 0 {
                reasonRow(lineLimit: reasonLineLimit)
            }
            actionRow
        }
        .padding(.horizontal, 12)
        .padding(.vertical, verticalPadding)
    }

    // Row 1: Server-verified action, canonical target, and scope.
    private var headerRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Self.amber)

            Text("SERVER-VERIFIED")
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

            Text(descriptor.actionTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(theme.foregroundColor.opacity(0.95))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            Text(descriptor.verifiedTarget)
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

            Spacer(minLength: 4)

            Text("requested: \(descriptor.requestedScopeLabel)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(theme.foregroundColor.opacity(0.58))
                .lineLimit(1)
                .truncationMode(.tail)

            if descriptor.queuedCount > 1 {
                Text("+\(descriptor.queuedCount - 1) more")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Self.amber)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule()
                            .fill(Self.amber.opacity(0.16))
                    )
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    // Row 2: Clearly demarcated untrusted agent reason box.
    private func reasonRow(lineLimit: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("Agent reason (untrusted):")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(theme.foregroundColor.opacity(0.50))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: true)

            Text(
                descriptor.untrustedReason.isEmpty
                    ? "No reason provided."
                    : descriptor.untrustedReason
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

    // Row 3: Action buttons (single-line, horizontally scrollable if pane is narrow, Deny pinned).
    private var actionRow: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if descriptor.isOpenURL {
                        BannerActionButton(
                            title: "Open Once",
                            symbol: "arrow.up.right.square",
                            tint: Self.allowGreen,
                            prominent: true,
                            theme: theme
                        ) {
                            onResolve(descriptor.requestID, true, .once)
                        }
                    } else {
                        BannerActionButton(
                            title: "Allow Once",
                            symbol: "checkmark.shield",
                            tint: Self.allowGreen,
                            prominent: true,
                            theme: theme
                        ) {
                            onResolve(descriptor.requestID, true, .once)
                        }
                        BannerActionButton(
                            title: "Allow 15m",
                            symbol: "clock",
                            tint: Self.amber,
                            prominent: false,
                            theme: theme
                        ) {
                            onResolve(descriptor.requestID, true, .ttl(900))
                        }
                        BannerActionButton(
                            title: "Allow Session",
                            symbol: "infinity",
                            tint: Self.amber,
                            prominent: false,
                            theme: theme
                        ) {
                            onResolve(descriptor.requestID, true, .session)
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            BannerActionButton(
                title: "Deny",
                symbol: "xmark",
                tint: Self.denyRed,
                prominent: false,
                theme: theme
            ) {
                onResolve(descriptor.requestID, false, nil)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct BannerActionButton: View {
    let title: String
    let symbol: String
    let tint: Color
    let prominent: Bool
    let theme: AppTheme
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: true)
            .foregroundStyle(prominent ? Color.white : tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        prominent
                            ? tint.opacity(hovered ? 0.98 : 0.86)
                            : tint.opacity(hovered ? 0.22 : 0.13)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(
                                tint.opacity(prominent ? 0.25 : 0.35),
                                lineWidth: 0.75
                            )
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

/// AppKit container embedding `PaneApprovalBannerView` inside `PaneCardView`.
@MainActor
final class PaneApprovalBannerHost: NSView {
    var onResolve: ((RequestID, Bool, PermissionScope?) -> Void)?

    private var hostingView: NSHostingView<PaneApprovalBannerView>?
    private var currentDescriptor: PaneApprovalBannerDescriptor?
    private var currentThemeID: String = ""

    var hasPendingRequest: Bool { currentDescriptor != nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PaneApprovalBannerHost is created in code, never from a nib")
    }

    /// Updates the banner for `requests` (oldest pending first). Returns `true`
    /// if visibility or content changed and the parent card should re-lay out.
    @discardableResult
    func configure(requests: [PermissionRequest], theme: AppTheme) -> Bool {
        let nextDescriptor = requests.first.map {
            PaneApprovalBannerDescriptor(request: $0, queuedCount: requests.count)
        }
        if nextDescriptor == currentDescriptor && currentThemeID == theme.id {
            return false
        }
        currentDescriptor = nextDescriptor
        currentThemeID = theme.id

        guard let descriptor = nextDescriptor else {
            isHidden = true
            hostingView?.removeFromSuperview()
            hostingView = nil
            return true
        }

        let view = PaneApprovalBannerView(
            descriptor: descriptor,
            theme: theme,
            onResolve: { [weak self] reqID, approved, scope in
                self?.onResolve?(reqID, approved, scope)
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
        guard hasPendingRequest, let hostingView else { return 0 }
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
