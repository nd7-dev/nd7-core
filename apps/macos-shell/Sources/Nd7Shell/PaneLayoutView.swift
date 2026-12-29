import AppKit

import Nd7CoreModel

/// Describes why the visible pane set changed so `PaneLayoutView` can pick the
/// matching motion choreography (directional split glide, Liquid Glass lift-in
/// for newly created windows/sessions, or a crisp crossfade on window switch).
public enum PaneTransitionHint: Equatable, Sendable {
    case automatic
    case newWindow
    case newSession
    case switchWindow
}

/// A draggable divider between the two halves of a split, in AppKit view
/// coordinates (y growing upward).
public struct SplitDivider: Equatable, Sendable {
    public let splitID: SplitID
    public let axis: SplitAxis
    public let frame: CGRect
    public let parentFrame: CGRect

    public init(splitID: SplitID, axis: SplitAxis, frame: CGRect, parentFrame: CGRect) {
        self.splitID = splitID
        self.axis = axis
        self.frame = frame
        self.parentFrame = parentFrame
    }
}

/// The panes of one window, each framed as a rounded card with its own header
/// and terminal surface, separated by draggable split dividers.
///
/// The split tree says where the panes go; this view lends the terminal views
/// from the registry and never creates them, so the same surfaces come back
/// when the user returns to a window.
@MainActor
public final class PaneLayoutView: NSView {
    /// Header and pane actions routed back to the controller / backend.
    public var onSplit: ((BlockID, SplitAxis) -> Void)?
    public var onToggleZoom: ((BlockID) -> Void)?
    public var onClose: ((BlockID) -> Void)?
    public var onToggleSandbox: ((BlockID, Bool) -> Void)?
    public var onStartSandboxedWindow: ((BlockID) -> Void)?
    public var onOpenUnsandboxedWindow: ((BlockID) -> Void)?
    public var onDisableSandboxPromptGlobally: (() -> Void)?
    public var onClosePreviousUnsandboxed: ((BlockID) -> Void)?
    public var onKeepPreviousUnsandboxed: (() -> Void)?
    public var onSetUnsandboxedHandoff: ((AimConfig.Sandbox.UnsandboxedHandoff) -> Void)?
    public var onOpenSandboxSettings: (() -> Void)?
    public var onProbeRemoteHost: ((String) -> Void)?
    public var onDisconnectRemoteHost: ((String) -> Void)?
    public var onConnectRemoteHost: ((String) -> Void)?
    public var onUpgradeRemoteHost: ((String) -> Void)?
    public var onResizeSplit: ((SplitID, Double) -> Void)?
    public var onSwapBlocks: ((BlockID, BlockID) -> Void)?
    public var onResolvePermission: ((RequestID, Bool, PermissionScope?) -> Void)?
    public var onOpenLink: ((BlockID, String, Bool) -> Void)?
    public var onContextMenuRequest: ((BlockID, String?, Bool) -> NSMenu?)?
    public var onLayoutChanged: (() -> Void)?

    /// Returns the frames and corner radii of all visible pane cards converted
    /// into `targetView`'s coordinate space, used to punch translucent card
    /// areas out of the window's back-layer tint so panes never double-blend.
    func visibleCardRects(in targetView: NSView) -> [(rect: CGRect, cornerRadius: CGFloat)] {
        cards.values.compactMap { card in
            guard !card.isHidden,
                  !card.frame.isNull, !card.frame.isEmpty,
                  card.frame.width > 0, card.frame.height > 0
            else { return nil }
            let converted = convert(card.frame, to: targetView)
            guard !converted.isNull, !converted.isEmpty,
                  converted.width > 0, converted.height > 0
            else { return nil }
            return (converted, PaneCardView.cornerRadius)
        }
    }

    private var layout: SplitNode?
    private var zoomedBlock: BlockID?
    private var focusedBlock: BlockID?
    private var isWindowFocused: Bool = true
    private var theme: AppTheme = ThemeCatalog.defaultTheme
    private var showHeaders: Bool = true
    private var panes: [BlockID: TerminalPaneController] = [:]
    private var cards: [BlockID: PaneCardView] = [:]
    private var departingCards: [BlockID: PaneCardView] = [:]
    private var dividerViews: [SplitID: SplitDividerView] = [:]
    private var draggingBlock: BlockID?
    private var hoveredSwapTarget: BlockID?
    private var swapOverlayView: PaneSwapTargetOverlayView?
    private var dragGhostPill: PaneDragGhostView?

    /// Number of departing pane cards currently finishing a crossfade behind live panes.
    public var activeDepartingCardCount: Int { departingCards.count }

    /// Whether a split-pane header drag-to-swap is currently in progress.
    public var isPaneDragActive: Bool {
        draggingBlock != nil || swapOverlayView != nil || dragGhostPill != nil
    }

    /// Internal breathing room inside each pane around the terminal canvas.
    private var contentPadding: CGFloat = 8
    /// Live terminal background opacity (`0.0..=1.0`).
    private var backgroundOpacity: Double = 1.0
    /// Live visibility mode for the pane header sandbox chip (`[sandbox] badge_mode`).
    public var sandboxBadgeMode: AimConfig.Sandbox.BadgeMode = .sandboxedOnly
    /// Whether to proactively show an inline sandbox prompt banner when an
    /// unsandboxed pane starts a live coding agent (`[sandbox] prompt_on_unsandboxed_agent`).
    public var promptOnUnsandboxedAgent: Bool = true
    /// Prunes closed `BlockID`s from `dismissedSandboxPromptBlocks` so the set
    /// never grows unboundedly while still preserving dismissals across window
    /// switches for live panes.
    public func pruneDismissedSandboxPrompts(liveBlocks: Set<BlockID>) {
        dismissedSandboxPromptBlocks.formIntersection(liveBlocks)
    }

    /// Blocks whose unsandboxed-agent prompt was dismissed via "Keep Unsandboxed"
    /// (persists across window switches and clears only once the agent exits or
    /// the pane becomes sandboxed).
    private var dismissedSandboxPromptBlocks: Set<BlockID> = []
    /// Live motion style applied to split/zoom layout transitions and focus borders.
    public var animationStyle: AimAnimationStyle = .snappy {
        didSet {
            for card in cards.values {
                card.setAnimationStyle(animationStyle)
            }
        }
    }

    /// Applies the active theme, header visibility, internal terminal padding,
    /// and background opacity to all visible panes and split dividers.
    public func applyTheme(
        _ theme: AppTheme,
        showHeaders: Bool,
        contentPadding: CGFloat = 8,
        backgroundOpacity: Double = 1.0
    ) {
        self.theme = theme
        self.showHeaders = showHeaders
        self.contentPadding = max(0, contentPadding)
        self.backgroundOpacity = backgroundOpacity
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        for card in cards.values {
            card.applyTheme(theme, backgroundOpacity: backgroundOpacity)
            card.setHeaderVisible(showHeaders)
            card.setContentPadding(self.contentPadding)
        }
        for divider in dividerViews.values {
            divider.applyTheme(theme)
        }
    }

    /// Minimum hit width/height of a draggable divider strip.
    private static let dividerHitThickness: CGFloat = 8

    /// Shows one window: its panes, where its split tree puts them. The panes
    /// of whatever was on screen before step aside.
    public func show(
        layout: SplitNode,
        blocks: [BlockID: Block],
        panes: [BlockID: TerminalPaneController],
        isSandboxed: Bool,
        zoomedBlock: BlockID?,
        transition: PaneTransitionHint = .automatic,
        pendingPermissionsByBlock: [BlockID: [PermissionRequest]] = [:],
        remoteHost: RemoteHostInfo? = nil,
        blockLinkStatus: [BlockID: RemoteHostLinkStatus] = [:],
        closePreviousUnsandboxedBanner: PaneSandboxBannerDescriptor? = nil
    ) {
        let hadLayout = self.layout != nil
        let layoutChanged = self.layout != layout
        let previousVisible = Set(cards.compactMap { $0.value.isHidden ? nil : $0.key })
        let previousZoom = self.zoomedBlock
        let nextVisible = Set(Self.effectiveLayout(of: layout, zoomed: zoomedBlock).leaves)
        let shouldAnimate = hadLayout
            && window?.isVisible == true
            && animationStyle.isEnabled
            && (previousVisible != nextVisible || previousZoom != zoomedBlock || layoutChanged)

        let cardsBeingRemoved = cards.keys.contains { panes[$0] == nil }
        let reenteringDeparting = panes.keys.contains { departingCards[$0] != nil }
        let transitionChanged = previousVisible != nextVisible
            || previousZoom != zoomedBlock
            || layoutChanged
            || cardsBeingRemoved

        // Cancel in-flight departing animations only when starting a new layout
        // transition or re-attaching a departing block (A -> B -> A). Redundant
        // same-window refreshes (such as `follow()` running 1ms after `show()`)
        // must leave the active crossfade's departing card intact.
        if transitionChanged || reenteringDeparting {
            flushDepartingCards()
        }

        let isWindowSwitch = !previousVisible.isEmpty
            && previousVisible.isDisjoint(with: nextVisible)
        let isPendingHandoff = previousVisible.contains { $0.rawValue.hasPrefix("pending-") }
        let isCreation = transition == .newWindow || transition == .newSession
        let departingDuration: Double = isPendingHandoff
            ? 0.14 * animationStyle.durationMultiplier
            : ((isWindowSwitch && !isCreation)
                ? 0.18 * animationStyle.durationMultiplier
                : 0.16 * animationStyle.durationMultiplier)

        if isWindowSwitch {
            cancelPaneDrag()
        }

        for (block, card) in cards where panes[block] == nil {
            card.header.cancelActiveDragIfNeeded()
            if draggingBlock == block {
                cancelPaneDrag()
            }
            if !card.findBar.isHidden || !card.findBar.currentQuery.isEmpty {
                card.findBar.isHidden = true
                self.panes[block]?.clearSearch()
            }
            let wasVisible = !card.isHidden && card.frame.width > 1 && card.frame.height > 1
            cards[block] = nil
            if shouldAnimate && wasVisible {
                // Keep the departing card's live Metal pixels intact behind the
                // incoming card. For full-window switches (including remote
                // pending handoffs), keep the departing card at full alpha &
                // scale until the incoming card finishes fading in on top so
                // translucent glass never dips opacity and flashes wallpaper.
                animateDepartingCard(
                    card,
                    for: block,
                    duration: departingDuration,
                    targetScale: isWindowSwitch ? 1.0 : 0.965,
                    fadeOut: !isWindowSwitch
                )
            } else {
                card.detachTerminal()
                card.removeFromSuperview()
            }
        }
        self.layout = layout
        self.zoomedBlock = zoomedBlock
        self.panes = panes

        let bannerTargetBlock = focusedBlock.flatMap { panes[$0] != nil ? $0 : nil }
            ?? layout.leaves.first(where: { panes[$0] != nil })

        for (block, pane) in panes {
            let card = cards[block] ?? makeCard(for: block)
            pane.onClick = { [weak self] in self?.focus(block) }
            pane.onScrollOffsetChanged = { [weak card] lines in
                card?.setScrollLinesAboveBottom(lines)
            }
            pane.onOpenLink = { [weak self] target, isFilePath in
                self?.onOpenLink?(block, target, isFilePath)
            }
            pane.onContextMenuRequest = { [weak self] _, linkTarget, isFilePath in
                self?.onContextMenuRequest?(block, linkTarget, isFilePath)
            }
            card.setScrollLinesAboveBottom(pane.scrollLinesAboveBottom)
            if let model = blocks[block] {
                card.header.configure(
                    block: model,
                    isSandboxed: model.sandbox.sandboxed,
                    isZoomed: zoomedBlock == block,
                    canZoom: layout.leaves.count > 1,
                    badgeMode: sandboxBadgeMode,
                    remoteHost: remoteHost,
                    linkStatus: blockLinkStatus[block]
                )
                card.setPending(model.isPending, hostName: remoteHost?.name)
                if !model.isActiveUnsandboxedAgent {
                    dismissedSandboxPromptBlocks.remove(block)
                }
                if let closeBanner = closePreviousUnsandboxedBanner, block == bannerTargetBlock {
                    card.setSandboxBanner(closeBanner)
                } else if promptOnUnsandboxedAgent && !dismissedSandboxPromptBlocks.contains(block) {
                    card.setSandboxBanner(
                        PaneSandboxBannerDescriptor.unsandboxedAgent(block: model, remoteHost: remoteHost)
                    )
                } else {
                    card.setSandboxBanner(nil)
                }
            } else {
                card.setPending(false, hostName: nil)
                card.setSandboxBanner(nil)
            }
            card.setRemote(remoteHost != nil)
            card.setPendingPermissions(pendingPermissionsByBlock[block] ?? [])
            card.attachTerminal(pane.view)
            if card.superview !== self {
                addSubview(card)
            }
        }
        layOutPanes(
            animated: shouldAnimate,
            previousVisible: previousVisible,
            transition: transition
        )
        updateFocusAppearance()
    }

    /// Computes the directional starting offset (in AppKit coordinates, where y
    /// grows upward) for a newly inserted pane so it glides cleanly away from
    /// its parent split seam, or lifts gently upward for a new single-pane
    /// window/session.
    public static func splitEntranceOffset(for block: BlockID, in layout: SplitNode) -> CGVector {
        if let offset = deepestSplitOffset(for: block, in: layout) {
            return offset
        }
        return CGVector(dx: 0, dy: -10)
    }

    private static func deepestSplitOffset(for block: BlockID, in node: SplitNode) -> CGVector? {
        guard case let .split(_, axis, _, first, second) = node else { return nil }
        let inFirst = first.leaves.contains(block)
        let inSecond = second.leaves.contains(block)
        guard inFirst || inSecond else { return nil }

        let child = inFirst ? first : second
        if let deeper = deepestSplitOffset(for: block, in: child) {
            return deeper
        }
        let distance: CGFloat = 18
        switch axis {
        case .horizontal:
            return inSecond ? CGVector(dx: -distance, dy: 0) : CGVector(dx: distance, dy: 0)
        case .vertical:
            // In AppKit y grows upward: `first` is top, `second` is bottom.
            return inSecond ? CGVector(dx: 0, dy: distance) : CGVector(dx: 0, dy: -distance)
        }
    }

    /// The layout actually drawn: a zoomed block fills the window on its own
    /// as a single leaf, so splits and sibling panes step aside while zoomed.
    public static func effectiveLayout(of layout: SplitNode, zoomed: BlockID?) -> SplitNode {
        if let zoomed, layout.leaves.contains(zoomed) {
            return .leaf(zoomed)
        }
        return layout
    }

    /// Builds a rounded-rect `CGPath` only when `rect` is valid and non-empty,
    /// clamping `cornerRadius` to `min(cornerRadius, width / 2, height / 2)`
    /// so CoreGraphics's `2 * r <= dim` invariant is never violated.
    public static func safeRoundedRectPath(in rect: CGRect, cornerRadius: CGFloat) -> CGPath? {
        guard !rect.isNull, !rect.isEmpty, rect.width > 0, rect.height > 0 else {
            return nil
        }
        let radius = max(0, min(cornerRadius, rect.width / 2, rect.height / 2))
        return CGPath(
            roundedRect: rect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
    }

    /// Returns the expanded bounds used when computing split pane frames and
    /// split dividers so outer pane edges stay flush with `bounds` while
    /// interior gaps and dividers align cleanly even for asymmetric ratios.
    public static func splitLayoutBounds(
        for bounds: CGRect, leafCount: Int, gap: CGFloat
    ) -> CGRect {
        guard leafCount > 1,
              !bounds.isNull, !bounds.isEmpty,
              bounds.width > 0, bounds.height > 0
        else {
            return bounds
        }
        let safeGap = max(0, gap)
        return bounds.insetBy(dx: -safeGap / 2, dy: -safeGap / 2)
    }

    /// Where each pane goes in a view of `bounds`, with `gap` points between
    /// neighbours. The split tree counts y downward and AppKit counts it up,
    /// so the frames come back flipped.
    public static func paneFrames(
        of layout: SplitNode, in bounds: CGRect, gap: CGFloat
    ) -> [BlockID: CGRect] {
        guard !bounds.isNull, !bounds.isEmpty, bounds.width > 0, bounds.height > 0 else {
            return Dictionary(layout.leaves.map { ($0, CGRect.zero) }, uniquingKeysWith: { first, _ in first })
        }
        let safeGap = max(0, gap)
        return layout.frames(in: bounds).mapValues { frame in
            let flipped = CGRect(
                x: frame.minX,
                y: bounds.minY + bounds.maxY - frame.maxY,
                width: max(0, frame.width),
                height: max(0, frame.height)
            )
            let dx = min(safeGap / 2, flipped.width / 2)
            let dy = min(safeGap / 2, flipped.height / 2)
            return flipped.insetBy(dx: dx, dy: dy)
        }
    }

    /// Every split divider in `layout`, expressed in AppKit view coordinates
    /// (y growing upward), ready to position hit-testable divider views.
    public static func dividers(
        of layout: SplitNode, in bounds: CGRect, thickness: CGFloat
    ) -> [SplitDivider] {
        var result: [SplitDivider] = []
        collectDividers(of: layout, in: bounds, totalBounds: bounds, thickness: thickness, into: &result)
        return result
    }

    /// Converts a drag point in AppKit view coordinates into a split ratio
    /// clamped to `0.1...0.9`.
    public static func ratio(
        for point: CGPoint, along axis: SplitAxis, in parentRect: CGRect
    ) -> Double {
        let raw: CGFloat
        switch axis {
        case .horizontal:
            guard parentRect.width > 0 else { return 0.5 }
            raw = (point.x - parentRect.minX) / parentRect.width
        case .vertical:
            guard parentRect.height > 0 else { return 0.5 }
            raw = (parentRect.maxY - point.y) / parentRect.height
        }
        return min(0.9, max(0.1, Double(raw)))
    }

    /// Returns the sibling block whose frame contains `point` when dragging
    /// `source`, or `nil` if `point` is over `source` itself or outside all panes.
    public static func swapTargetBlock(
        at point: CGPoint,
        dragging source: BlockID,
        frames: [BlockID: CGRect]
    ) -> BlockID? {
        for (blockID, frame) in frames where blockID != source {
            if frame.contains(point) {
                return blockID
            }
        }
        return nil
    }

    /// Updates whether the enclosing Aim window is currently key & active so
    /// DECSET 1004 focus reporting (`CSI I` / `CSI O`) accurately reflects when
    /// the user switches to another app (e.g., Chrome) and back.
    public func setWindowFocused(_ focused: Bool) {
        if !focused {
            cancelPaneDrag()
        }
        guard isWindowFocused != focused else { return }
        isWindowFocused = focused
        for (id, pane) in panes {
            pane.setSurfaceFocus(focused && id == focusedBlock)
        }
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            cancelPaneDrag()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Gives one pane the focus and takes it from the rest.
    public func focus(_ block: BlockID, makeFirstResponder: Bool = true) {
        focusedBlock = block
        for (id, pane) in panes {
            pane.setFocus(id == block, windowActive: isWindowFocused)
        }
        updateFocusAppearance()
        if makeFirstResponder, isWindowFocused, let pane = panes[block] {
            window?.makeFirstResponder(pane.view)
        }
    }

    /// Opens the floating Find bar inside `block`'s pane card.
    public func openFind(for block: BlockID, initialQuery: String? = nil) {
        guard let card = cards[block], !card.isHidden else { return }
        card.findBar.open(initialQuery: initialQuery)
    }

    /// Steps the active Find highlight forward or backward inside `block`'s pane card.
    public func stepFind(for block: BlockID, forward: Bool) {
        guard let card = cards[block], let pane = panes[block] else { return }
        if card.findBar.isHidden {
            card.findBar.open()
            return
        }
        let status = pane.stepSearch(forward: forward)
        card.findBar.updateMatchCount(total: status.total, current: status.current)
    }

    /// Dismisses the floating Find bar for `block` if it is currently visible.
    @discardableResult
    public func dismissFind(for block: BlockID) -> Bool {
        guard let card = cards[block], !card.findBar.isHidden else { return false }
        card.findBar.dismiss()
        return true
    }

    /// Returns whether the floating Find bar is currently open for `block`.
    public func isFindVisible(for block: BlockID) -> Bool {
        guard let card = cards[block] else { return false }
        return !card.findBar.isHidden
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layOutPanes()
    }

    private func makeCard(for block: BlockID) -> PaneCardView {
        let card = PaneCardView()
        card.applyTheme(theme, backgroundOpacity: backgroundOpacity)
        card.setAnimationStyle(animationStyle)
        card.setHeaderVisible(showHeaders)
        card.setContentPadding(contentPadding)
        card.header.onClick = { [weak self] in self?.focus(block) }
        card.header.onSplit = { [weak self] axis in self?.onSplit?(block, axis) }
        card.header.onToggleZoom = { [weak self] in self?.onToggleZoom?(block) }
        card.header.onClose = { [weak self] in self?.onClose?(block) }
        card.header.onToggleSandbox = { [weak self] sandboxed in
            self?.onToggleSandbox?(block, sandboxed)
        }
        card.header.onStartSandboxedWindow = { [weak self] in
            self?.onStartSandboxedWindow?(block)
        }
        card.header.onOpenUnsandboxedWindow = { [weak self] in
            self?.onOpenUnsandboxedWindow?(block)
        }
        card.header.onOpenSandboxSettings = { [weak self] in
            self?.onOpenSandboxSettings?()
        }
        card.header.onProbeRemoteHost = { [weak self] host in
            self?.onProbeRemoteHost?(host)
        }
        card.header.onDisconnectRemoteHost = { [weak self] host in
            self?.onDisconnectRemoteHost?(host)
        }
        card.header.onConnectRemoteHost = { [weak self] host in
            self?.onConnectRemoteHost?(host)
        }
        card.header.onUpgradeRemoteHost = { [weak self] host in
            self?.onUpgradeRemoteHost?(host)
        }
        card.header.onDragBegin = { [weak self] in self?.beginPaneDrag(block) }
        card.header.onDragMove = { [weak self] pt in self?.updatePaneDrag(block, pointInWindow: pt) }
        card.header.onDragEnd = { [weak self] pt in self?.finishPaneDrag(block, pointInWindow: pt) }
        card.header.onDragCancel = { [weak self] in self?.cancelPaneDrag() }
        card.approvalBanner.onResolve = { [weak self] reqID, approved, scope in
            self?.onResolvePermission?(reqID, approved, scope)
        }
        card.sandboxPromptBanner.onStartInSandbox = { [weak self] blockID in
            guard let self else { return }
            self.onStartSandboxedWindow?(blockID)
        }
        card.sandboxPromptBanner.onDismissForPane = { [weak self] blockID in
            guard let self else { return }
            self.dismissedSandboxPromptBlocks.insert(blockID)
            self.cards[blockID]?.setSandboxBanner(nil)
        }
        card.sandboxPromptBanner.onDontAskAgain = { [weak self] in
            guard let self else { return }
            self.onDisableSandboxPromptGlobally?()
        }
        card.sandboxPromptBanner.onClosePreviousUnsandboxed = { [weak self] prevBlockID in
            guard let self else { return }
            self.onClosePreviousUnsandboxed?(prevBlockID)
        }
        card.sandboxPromptBanner.onKeepPreviousUnsandboxed = { [weak self] in
            guard let self else { return }
            self.onKeepPreviousUnsandboxed?()
        }
        card.sandboxPromptBanner.onSetUnsandboxedHandoff = { [weak self] mode in
            self?.onSetUnsandboxedHandoff?(mode)
        }
        card.onJumpToBottom = { [weak self] in
            self?.panes[block]?.scrollToBottom()
            self?.focus(block)
        }
        card.findBar.onQueryChanged = { [weak self, weak card] query, caseSensitive in
            guard let self, let pane = self.panes[block] else { return }
            let status = pane.search(query: query, caseSensitive: caseSensitive)
            card?.findBar.updateMatchCount(total: status.total, current: status.current)
        }
        card.findBar.onStep = { [weak self, weak card] forward in
            guard let self, let pane = self.panes[block] else { return }
            let status = pane.stepSearch(forward: forward)
            card?.findBar.updateMatchCount(total: status.total, current: status.current)
        }
        card.findBar.onClose = { [weak self] in
            guard let self else { return }
            self.panes[block]?.clearSearch()
            if let pane = self.panes[block] {
                self.window?.makeFirstResponder(pane.view)
            }
        }
        cards[block] = card
        return card
    }

    private func layOutPanes(
        animated: Bool = false,
        previousVisible: Set<BlockID> = [],
        transition: PaneTransitionHint = .automatic
    ) {
        guard let layout else { return }
        let active = Self.effectiveLayout(of: layout, zoomed: zoomedBlock)
        // Each popped-up Liquid Glass pane sits over the translucent base
        // layer. A single pane fills `bounds` (outer margin is applied by the
        // window controller); splits separate panes by a crisp 6 pt gap while
        // keeping outer edges aligned with `bounds`.
        let splitGap: CGFloat = 6
        let layoutBounds = Self.splitLayoutBounds(
            for: bounds,
            leafCount: active.leaves.count,
            gap: splitGap
        )
        let frames = Self.paneFrames(
            of: active,
            in: layoutBounds,
            gap: active.leaves.count > 1 ? splitGap : 0
        )

        if animated {
            let nextVisible = Set(frames.keys)
            let isWindowChange = !previousVisible.isEmpty && previousVisible.isDisjoint(with: nextVisible)
            let isPendingHandoff = previousVisible.contains { $0.rawValue.hasPrefix("pending-") }
            let isCreation = transition == .newWindow || transition == .newSession
            let baseDuration: Double = isPendingHandoff
                ? 0.14
                : ((isWindowChange && !isCreation) ? 0.18 : 0.22)
            let duration = baseDuration * animationStyle.durationMultiplier
            let timing = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)

            var enteringBlocks: [BlockID] = []
            for (block, card) in cards {
                if let frame = frames[block] {
                    let isEntering = card.isHidden
                        || card.frame.width < 1
                        || card.frame.height < 1
                        || !previousVisible.contains(block)
                    card.isHidden = false
                    if isEntering {
                        card.frame = frame
                        card.alphaValue = 1
                        enteringBlocks.append(block)
                    }
                } else {
                    card.isHidden = true
                }
            }

            // Ensure every entering terminal surface has rendered its fresh
            // Metal drawable at the target size before starting the crossfade.
            for block in enteringBlocks {
                panes[block]?.prepareForDisplay()
            }

            NSAnimationContext.runAnimationGroup({ context in
                context.duration = duration
                context.timingFunction = timing
                context.allowsImplicitAnimation = true
                for (block, card) in cards {
                    if let frame = frames[block], !enteringBlocks.contains(block) {
                        card.animator().frame = frame
                        card.animator().alphaValue = 1
                    }
                }
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    self?.onLayoutChanged?()
                }
            })

            for block in enteringBlocks {
                guard let card = cards[block] else { continue }
                if isWindowChange {
                    // Full-frame window switch / creation / pending handoff:
                    // crossfade cleanly in place over the departing card at 1:1
                    // scale so translucent edges never pull away from the window
                    // backdrop mask or expose wallpaper bleed-through.
                    animateCardEntrance(
                        card,
                        offset: CGVector(dx: 0, dy: 0),
                        initialScale: 1.0,
                        initialOpacity: 0,
                        duration: duration,
                        timing: timing
                    )
                } else {
                    animateCardEntrance(
                        card,
                        offset: Self.splitEntranceOffset(for: block, in: active),
                        initialScale: 0.96,
                        initialOpacity: 0,
                        duration: duration,
                        timing: timing
                    )
                }
            }
        } else {
            for (block, card) in cards {
                if let frame = frames[block] {
                    card.isHidden = false
                    card.alphaValue = 1
                    card.frame = frame
                } else {
                    card.isHidden = true
                }
            }
        }

        let canSwapPanes = active.leaves.count > 1
        for card in cards.values {
            card.header.isDraggable = canSwapPanes
        }
        if !canSwapPanes {
            cancelPaneDrag()
        }

        let dividers = Self.dividers(
            of: active,
            in: layoutBounds,
            thickness: Self.dividerHitThickness
        )
        let liveSplits = Set(dividers.map(\.splitID))
        for (splitID, view) in dividerViews where !liveSplits.contains(splitID) {
            view.removeFromSuperview()
            dividerViews[splitID] = nil
        }
        for divider in dividers {
            let view = dividerViews[divider.splitID] ?? makeDividerView(for: divider)
            view.configure(divider)
            view.frame = divider.frame
            if view.superview !== self {
                addSubview(view)
            }
        }
        onLayoutChanged?()
    }

    private func animateCardEntrance(
        _ card: PaneCardView,
        offset: CGVector,
        initialScale: CGFloat,
        initialOpacity: Float,
        duration: Double,
        timing: CAMediaTimingFunction
    ) {
        card.wantsLayer = true
        guard let layer = card.layer else { return }

        let bounds = layer.bounds
        let cx = bounds.midX
        let cy = bounds.midY
        var start = CATransform3DIdentity
        start = CATransform3DTranslate(start, cx + offset.dx, cy + offset.dy, 0)
        start = CATransform3DScale(start, initialScale, initialScale, 1)
        start = CATransform3DTranslate(start, -cx, -cy, 0)

        let transformAnim = CABasicAnimation(keyPath: "transform")
        transformAnim.fromValue = NSValue(caTransform3D: start)
        transformAnim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        transformAnim.duration = duration
        transformAnim.timingFunction = timing
        layer.add(transformAnim, forKey: "aimPaneEntranceTransform")

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = initialOpacity
        opacityAnim.toValue = Float(1)
        opacityAnim.duration = duration * 0.85
        opacityAnim.timingFunction = timing
        layer.add(opacityAnim, forKey: "aimPaneEntranceOpacity")
    }

    private func flushDepartingCards() {
        guard !departingCards.isEmpty else { return }
        let stale = departingCards
        departingCards.removeAll()
        for (_, card) in stale {
            card.layer?.removeAllAnimations()
            card.detachTerminal()
            card.removeFromSuperview()
        }
    }

    private func animateDepartingCard(
        _ card: PaneCardView,
        for block: BlockID,
        duration: Double,
        targetScale: CGFloat,
        fadeOut: Bool = true
    ) {
        // Place the departing card behind live panes so expanding siblings or
        // incoming windows crossfade cleanly over its rendered terminal frame.
        departingCards[block] = card
        card.removeFromSuperview()
        addSubview(card, positioned: .below, relativeTo: nil)
        card.wantsLayer = true

        if targetScale != 1.0, let layer = card.layer {
            let bounds = layer.bounds
            let cx = bounds.midX
            let cy = bounds.midY
            var end = CATransform3DIdentity
            end = CATransform3DTranslate(end, cx, cy, 0)
            end = CATransform3DScale(end, targetScale, targetScale, 1)
            end = CATransform3DTranslate(end, -cx, -cy, 0)

            let scaleAnim = CABasicAnimation(keyPath: "transform")
            scaleAnim.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
            scaleAnim.toValue = NSValue(caTransform3D: end)
            scaleAnim.duration = duration
            scaleAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
            scaleAnim.fillMode = .forwards
            scaleAnim.isRemovedOnCompletion = false
            layer.add(scaleAnim, forKey: "aimPaneDepartScale")
        }

        if fadeOut {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
                card.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.departingCards[block] === card else { return }
                    self.departingCards[block] = nil
                    card.layer?.removeAllAnimations()
                    card.detachTerminal()
                    card.removeFromSuperview()
                }
            })
        } else {
            // Keep departing card solid behind the incoming fade-in, then
            // detach and remove once the incoming card reaches full opacity.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(Int((duration * 1000).rounded()) + 16))
                guard let self, self.departingCards[block] === card else { return }
                self.departingCards[block] = nil
                card.layer?.removeAllAnimations()
                card.detachTerminal()
                card.removeFromSuperview()
            }
        }
    }

    private func makeDividerView(for divider: SplitDivider) -> SplitDividerView {
        let view = SplitDividerView(divider: divider)
        view.applyTheme(theme)
        view.onDrag = { [weak self] splitID, point, axis, parentRect in
            let nextRatio = Self.ratio(for: point, along: axis, in: parentRect)
            self?.onResizeSplit?(splitID, nextRatio)
        }
        dividerViews[divider.splitID] = view
        return view
    }

    private func updateFocusAppearance() {
        let visibleCount = cards.values.filter { !$0.isHidden }.count
        let showRing = visibleCount > 1
        for (block, card) in cards {
            card.setFocused(block == focusedBlock, showRing: showRing)
        }
    }

    private static func collectDividers(
        of node: SplitNode,
        in rect: CGRect,
        totalBounds: CGRect,
        thickness: CGFloat,
        into result: inout [SplitDivider]
    ) {
        guard case let .split(id, axis, ratio, first, second) = node else { return }
        let parentFlipped = CGRect(
            x: rect.minX,
            y: totalBounds.minY + totalBounds.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )

        switch axis {
        case .horizontal:
            let firstWidth = rect.width * CGFloat(ratio)
            let splitX = rect.minX + firstWidth
            let dividerRect = CGRect(
                x: splitX - thickness / 2,
                y: parentFlipped.minY,
                width: thickness,
                height: parentFlipped.height
            )
            result.append(
                SplitDivider(splitID: id, axis: axis, frame: dividerRect, parentFrame: parentFlipped)
            )
            collectDividers(
                of: first,
                in: CGRect(x: rect.minX, y: rect.minY, width: firstWidth, height: rect.height),
                totalBounds: totalBounds,
                thickness: thickness,
                into: &result
            )
            collectDividers(
                of: second,
                in: CGRect(
                    x: splitX,
                    y: rect.minY,
                    width: rect.width - firstWidth,
                    height: rect.height
                ),
                totalBounds: totalBounds,
                thickness: thickness,
                into: &result
            )

        case .vertical:
            let firstHeight = rect.height * CGFloat(ratio)
            let splitYTopDown = rect.minY + firstHeight
            let splitYAppKit = totalBounds.minY + totalBounds.maxY - splitYTopDown
            let dividerRect = CGRect(
                x: parentFlipped.minX,
                y: splitYAppKit - thickness / 2,
                width: parentFlipped.width,
                height: thickness
            )
            result.append(
                SplitDivider(splitID: id, axis: axis, frame: dividerRect, parentFrame: parentFlipped)
            )
            collectDividers(
                of: first,
                in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: firstHeight),
                totalBounds: totalBounds,
                thickness: thickness,
                into: &result
            )
            collectDividers(
                of: second,
                in: CGRect(
                    x: rect.minX,
                    y: splitYTopDown,
                    width: rect.width,
                    height: rect.height - firstHeight
                ),
                totalBounds: totalBounds,
                thickness: thickness,
                into: &result
            )
        }
    }

    // MARK: - Split Pane Header Drag-to-Swap

    private func beginPaneDrag(_ block: BlockID) {
        cancelPaneDrag()
        guard let sourceCard = cards[block], !sourceCard.isHidden else { return }
        draggingBlock = block
        hoveredSwapTarget = nil

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            sourceCard.animator().alphaValue = 0.52
        }

        let overlay = PaneSwapTargetOverlayView()
        overlay.applyTheme(theme)
        overlay.alphaValue = 0
        overlay.isHidden = true
        addSubview(overlay)
        swapOverlayView = overlay

        let ghost = PaneDragGhostView(
            title: sourceCard.header.currentTitle.isEmpty ? "Pane" : sourceCard.header.currentTitle,
            program: sourceCard.header.programKind,
            theme: theme
        )
        ghost.alphaValue = 0
        addSubview(ghost)
        dragGhostPill = ghost

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ghost.animator().alphaValue = 1
        }
    }

    private func updatePaneDrag(_ block: BlockID, pointInWindow: NSPoint) {
        guard draggingBlock == block else { return }
        let localPoint = convert(pointInWindow, from: nil)

        if let ghost = dragGhostPill {
            let size = ghost.frame.size
            ghost.frame.origin = NSPoint(
                x: localPoint.x - size.width / 2,
                y: localPoint.y + 12
            )
        }

        let visibleFrames: [BlockID: CGRect] = cards.reduce(into: [:]) { acc, pair in
            if !pair.value.isHidden {
                acc[pair.key] = pair.value.frame
            }
        }
        let target = Self.swapTargetBlock(at: localPoint, dragging: block, frames: visibleFrames)
        let targetChanged = hoveredSwapTarget != target
        hoveredSwapTarget = target

        guard let overlay = swapOverlayView else { return }
        if let target, let targetFrame = visibleFrames[target] {
            let wasHidden = overlay.isHidden
            overlay.isHidden = false
            if wasHidden {
                overlay.frame = targetFrame
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.14
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    overlay.animator().alphaValue = 1
                }
            } else if targetChanged {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    overlay.animator().frame = targetFrame
                    overlay.animator().alphaValue = 1
                }
            } else {
                overlay.frame = targetFrame
            }
        } else if !overlay.isHidden && targetChanged {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.12
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                overlay.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    if self?.hoveredSwapTarget == nil {
                        self?.swapOverlayView?.isHidden = true
                    }
                }
            })
        }
    }

    private func finishPaneDrag(_ block: BlockID, pointInWindow: NSPoint) {
        guard draggingBlock == block else {
            cancelPaneDrag()
            return
        }
        let localPoint = convert(pointInWindow, from: nil)
        let visibleFrames: [BlockID: CGRect] = cards.reduce(into: [:]) { acc, pair in
            if !pair.value.isHidden {
                acc[pair.key] = pair.value.frame
            }
        }
        let target = Self.swapTargetBlock(at: localPoint, dragging: block, frames: visibleFrames)
        cancelPaneDrag()
        if let target, target != block {
            onSwapBlocks?(block, target)
        }
    }

    public func cancelPaneDrag() {
        let activeBlock = draggingBlock
        draggingBlock = nil
        hoveredSwapTarget = nil
        swapOverlayView?.removeFromSuperview()
        swapOverlayView = nil
        dragGhostPill?.removeFromSuperview()
        dragGhostPill = nil

        if let block = activeBlock, let card = cards[block] {
            card.header.cancelActiveDragIfNeeded()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                card.animator().alphaValue = 1.0
            }
        }
        for card in cards.values {
            card.header.cancelActiveDragIfNeeded()
        }
    }
}

/// Liquid Glass highlight overlay drawn over a candidate target split pane
/// during pane-header drag-to-swap.
@MainActor
private final class PaneSwapTargetOverlayView: NSView {
    private let badgeGlass = NSGlassEffectView()
    private let swapIcon = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = PaneCardView.cornerRadius
        layer?.borderWidth = 2.0

        swapIcon.image = NSImage(
            systemSymbolName: "arrow.left.arrow.right",
            accessibilityDescription: "Swap Pane"
        )?.withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
        swapIcon.imageScaling = .scaleProportionallyDown

        let badgeContent = NSView()
        badgeContent.addSubview(swapIcon)
        badgeGlass.cornerRadius = 20
        badgeGlass.contentView = badgeContent
        badgeGlass.wantsLayer = true
        badgeGlass.layer?.shadowColor = NSColor.black.cgColor
        badgeGlass.layer?.shadowOpacity = 0.25
        badgeGlass.layer?.shadowRadius = 12
        badgeGlass.layer?.shadowOffset = CGSize(width: 0, height: -4)
        addSubview(badgeGlass)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PaneSwapTargetOverlayView is created in code")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func applyTheme(_ theme: AppTheme) {
        let accent = theme.focusRingColor
        layer?.backgroundColor = accent.withAlphaComponent(theme.isDark ? 0.12 : 0.08).cgColor
        layer?.borderColor = accent.withAlphaComponent(0.85).cgColor
        badgeGlass.tintColor = accent.withAlphaComponent(theme.isDark ? 0.20 : 0.14)
        swapIcon.contentTintColor = accent
    }

    override func layout() {
        super.layout()
        let badgeSize: CGFloat = 40
        badgeGlass.frame = NSRect(
            x: (bounds.width - badgeSize) / 2,
            y: (bounds.height - badgeSize) / 2,
            width: badgeSize,
            height: badgeSize
        )
        let iconSize: CGFloat = 18
        swapIcon.frame = NSRect(
            x: (badgeSize - iconSize) / 2,
            y: (badgeSize - iconSize) / 2,
            width: iconSize,
            height: iconSize
        )
    }
}

/// Floating Liquid Glass pill following the cursor while dragging a split pane header.
@MainActor
private final class PaneDragGhostView: NSView {
    private let glass = NSGlassEffectView()

    init(title: String, program: ProgramKind, theme: AppTheme) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = theme.isDark ? 0.42 : 0.20
        layer?.shadowRadius = 16
        layer?.shadowOffset = CGSize(width: 0, height: -6)

        let icon = NSImageView(
            image: ProgramIconRenderer.image(for: program, size: 16, darkMode: theme.isDark)
        )
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = theme.foregroundNSColor
        label.lineBreakMode = .byTruncatingTail
        label.sizeToFit()

        let clampedLabelWidth = min(180, max(40, label.frame.width))
        let width = 11 + 16 + 7 + clampedLabelWidth + 11
        let height: CGFloat = 30
        frame = NSRect(x: 0, y: 0, width: width, height: height)

        let content = NSView(frame: bounds)
        icon.frame = NSRect(x: 11, y: (height - 16) / 2, width: 16, height: 16)
        label.frame = NSRect(
            x: 34,
            y: (height - label.frame.height) / 2,
            width: clampedLabelWidth,
            height: label.frame.height
        )
        content.addSubview(icon)
        content.addSubview(label)

        glass.frame = bounds
        glass.cornerRadius = 9
        glass.tintColor = theme.backgroundNSColor.withAlphaComponent(theme.isDark ? 0.35 : 0.25)
        glass.contentView = content
        addSubview(glass)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PaneDragGhostView is created in code")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Transparent draggable handle placed in the gap between popped-up Liquid
/// Glass split panes, invisible at rest and showing a subtle accent pill while
/// hovered or dragged.
@MainActor
private final class SplitDividerView: NSView {
    var onDrag: ((SplitID, CGPoint, SplitAxis, CGRect) -> Void)?

    private var divider: SplitDivider
    private let indicator = NSView()
    private var hovered = false
    private var dragging = false

    init(divider: SplitDivider) {
        self.divider = divider
        super.init(frame: divider.frame)
        indicator.wantsLayer = true
        indicator.layer?.cornerRadius = 1.5
        indicator.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor
        indicator.alphaValue = 0
        addSubview(indicator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SplitDividerView is created in code, never from a nib")
    }

    func configure(_ divider: SplitDivider) {
        let axisChanged = self.divider.axis != divider.axis
        self.divider = divider
        if axisChanged {
            window?.invalidateCursorRects(for: self)
        }
        layOutIndicator()
    }

    func applyTheme(_ theme: AppTheme) {
        indicator.layer?.backgroundColor = theme.focusRingColor.cgColor
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layOutIndicator()
    }

    override func resetCursorRects() {
        let cursor: NSCursor = divider.axis == .horizontal ? .resizeLeftRight : .resizeUpDown
        addCursorRect(bounds, cursor: cursor)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self
            )
        )
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        updateIndicatorVisibility()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        updateIndicatorVisibility()
    }

    override func mouseDown(with event: NSEvent) {
        dragging = true
        updateIndicatorVisibility()
        reportDrag(event)
    }

    override func mouseDragged(with event: NSEvent) {
        reportDrag(event)
    }

    override func mouseUp(with event: NSEvent) {
        dragging = false
        updateIndicatorVisibility()
    }

    private func reportDrag(_ event: NSEvent) {
        guard let superview else { return }
        let point = superview.convert(event.locationInWindow, from: nil)
        onDrag?(divider.splitID, point, divider.axis, divider.parentFrame)
    }

    private func updateIndicatorVisibility() {
        let target: CGFloat = (hovered || dragging) ? 1 : 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            indicator.animator().alphaValue = target
        }
    }

    private func layOutIndicator() {
        let thickness: CGFloat = 3
        switch divider.axis {
        case .horizontal:
            let length = min(64, max(20, bounds.height - 24))
            indicator.frame = NSRect(
                x: (bounds.width - thickness) / 2,
                y: (bounds.height - length) / 2,
                width: thickness,
                height: length
            )
        case .vertical:
            let length = min(64, max(20, bounds.width - 24))
            indicator.frame = NSRect(
                x: (bounds.width - length) / 2,
                y: (bounds.height - thickness) / 2,
                width: length,
                height: thickness
            )
        }
    }
}
