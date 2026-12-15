import AppKit

import Nd7CoreModel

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
    public var onResizeSplit: ((SplitID, Double) -> Void)?
    public var onResolvePermission: ((RequestID, Bool, PermissionScope?) -> Void)?
    public var onLayoutChanged: (() -> Void)?

    /// Returns the frames and corner radii of all visible pane cards converted
    /// into `targetView`'s coordinate space, used to punch translucent card
    /// areas out of the window's back-layer tint so panes never double-blend.
    func visibleCardRects(in targetView: NSView) -> [(rect: CGRect, cornerRadius: CGFloat)] {
        cards.values.compactMap { card in
            guard !card.isHidden, card.frame.width > 0, card.frame.height > 0 else { return nil }
            return (convert(card.frame, to: targetView), PaneCardView.cornerRadius)
        }
    }

    private var layout: SplitNode?
    private var zoomedBlock: BlockID?
    private var focusedBlock: BlockID?
    private var theme: AppTheme = ThemeCatalog.defaultTheme
    private var showHeaders: Bool = true
    private var panes: [BlockID: TerminalPaneController] = [:]
    private var cards: [BlockID: PaneCardView] = [:]
    private var dividerViews: [SplitID: SplitDividerView] = [:]

    /// Internal breathing room inside each pane around the terminal canvas.
    private var contentPadding: CGFloat = 8
    /// Live terminal background opacity (`0.0..=1.0`).
    private var backgroundOpacity: Double = 1.0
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
        pendingPermissionsByBlock: [BlockID: [PermissionRequest]] = [:]
    ) {
        let hadLayout = self.layout != nil
        let previousVisible = Set(cards.compactMap { $0.value.isHidden ? nil : $0.key })
        let previousZoom = self.zoomedBlock

        for (block, card) in cards where panes[block] == nil {
            card.detachTerminal()
            card.removeFromSuperview()
            cards[block] = nil
        }
        self.layout = layout
        self.zoomedBlock = zoomedBlock
        self.panes = panes

        for (block, pane) in panes {
            let card = cards[block] ?? makeCard(for: block)
            pane.onClick = { [weak self] in self?.focus(block) }
            if let model = blocks[block] {
                card.header.configure(
                    block: model,
                    isSandboxed: model.sandbox.sandboxed,
                    isZoomed: zoomedBlock == block
                )
            }
            card.setPendingPermissions(pendingPermissionsByBlock[block] ?? [])
            card.attachTerminal(pane.view)
            if card.superview !== self {
                addSubview(card)
            }
        }
        let nextVisible = Set(Self.effectiveLayout(of: layout, zoomed: zoomedBlock).leaves)
        let shouldAnimate = hadLayout
            && window != nil
            && animationStyle.isEnabled
            && (previousVisible != nextVisible || previousZoom != zoomedBlock)
        layOutPanes(animated: shouldAnimate)
        updateFocusAppearance()
    }

    /// The layout actually drawn: a zoomed block fills the window on its own
    /// as a single leaf, so splits and sibling panes step aside while zoomed.
    public static func effectiveLayout(of layout: SplitNode, zoomed: BlockID?) -> SplitNode {
        if let zoomed, layout.leaves.contains(zoomed) {
            return .leaf(zoomed)
        }
        return layout
    }

    /// Where each pane goes in a view of `bounds`, with `gap` points between
    /// neighbours. The split tree counts y downward and AppKit counts it up,
    /// so the frames come back flipped.
    public static func paneFrames(
        of layout: SplitNode, in bounds: CGRect, gap: CGFloat
    ) -> [BlockID: CGRect] {
        layout.frames(in: bounds).mapValues { frame in
            CGRect(
                x: frame.minX,
                y: bounds.minY + bounds.maxY - frame.maxY,
                width: frame.width,
                height: frame.height
            ).insetBy(dx: gap / 2, dy: gap / 2)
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

    /// Gives one pane the focus and takes it from the rest.
    public func focus(_ block: BlockID) {
        focusedBlock = block
        for (id, pane) in panes {
            pane.setFocus(id == block)
        }
        updateFocusAppearance()
        if let pane = panes[block] {
            window?.makeFirstResponder(pane.view)
        }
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
        card.approvalBanner.onResolve = { [weak self] reqID, approved, scope in
            self?.onResolvePermission?(reqID, approved, scope)
        }
        cards[block] = card
        return card
    }

    private func layOutPanes(animated: Bool = false) {
        guard let layout else { return }
        let active = Self.effectiveLayout(of: layout, zoomed: zoomedBlock)
        // Each popped-up Liquid Glass pane sits over the translucent base
        // layer. A single pane fills `bounds` (outer margin is applied by the
        // window controller); splits separate panes by a crisp 6 pt gap while
        // keeping outer edges aligned with `bounds`.
        let splitGap: CGFloat = 6
        let frames: [BlockID: CGRect]
        if active.leaves.count > 1 {
            frames = Self.paneFrames(
                of: active,
                in: bounds.insetBy(dx: -splitGap / 2, dy: -splitGap / 2),
                gap: splitGap
            )
        } else {
            frames = Self.paneFrames(of: active, in: bounds, gap: 0)
        }

        if animated {
            let duration = 0.16 * animationStyle.durationMultiplier
            for (block, card) in cards {
                if let frame = frames[block] {
                    let wasHiddenOrZero = card.isHidden || card.frame.width < 1 || card.frame.height < 1
                    card.isHidden = false
                    if wasHiddenOrZero {
                        card.frame = frame
                        card.alphaValue = 0
                    }
                } else {
                    card.isHidden = true
                }
            }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                context.allowsImplicitAnimation = true
                for (block, card) in cards {
                    if let frame = frames[block] {
                        card.animator().frame = frame
                        card.animator().alphaValue = 1
                    }
                }
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    self?.onLayoutChanged?()
                }
            })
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

        let dividers = Self.dividers(of: active, in: bounds, thickness: Self.dividerHitThickness)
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
        indicator.isHidden = true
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
        indicator.isHidden = !(hovered || dragging)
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
