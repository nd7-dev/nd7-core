import AppKit

import Nd7CoreModel

/// The panes of one window, each framed as a rounded card with its own header
/// and terminal surface.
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

    private var layout: SplitNode?
    private var panes: [BlockID: TerminalPaneController] = [:]
    private var cards: [BlockID: PaneCardView] = [:]

    /// The space between two panes, and half of it around the edge.
    private static let gap: CGFloat = 6

    /// Shows one window: its panes, where its split tree puts them. The panes
    /// of whatever was on screen before step aside.
    public func show(
        layout: SplitNode,
        blocks: [BlockID: Block],
        panes: [BlockID: TerminalPaneController],
        isSandboxed: Bool,
        zoomedBlock: BlockID?
    ) {
        for (block, card) in cards where panes[block] == nil {
            card.detachTerminal()
            card.removeFromSuperview()
            cards[block] = nil
        }
        self.layout = layout
        self.panes = panes

        for (block, pane) in panes {
            let card = cards[block] ?? makeCard(for: block)
            pane.onClick = { [weak self] in self?.focus(block) }
            if let model = blocks[block] {
                card.header.configure(
                    block: model,
                    isSandboxed: isSandboxed,
                    isZoomed: zoomedBlock == block
                )
            }
            card.attachTerminal(pane.view)
            if card.superview !== self {
                addSubview(card)
            }
        }
        layOutPanes()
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

    /// Gives one pane the focus and takes it from the rest.
    public func focus(_ block: BlockID) {
        for (id, pane) in panes {
            pane.setFocus(id == block)
        }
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
        card.header.onClick = { [weak self] in self?.focus(block) }
        card.header.onSplit = { [weak self] axis in self?.onSplit?(block, axis) }
        card.header.onToggleZoom = { [weak self] in self?.onToggleZoom?(block) }
        card.header.onClose = { [weak self] in self?.onClose?(block) }
        cards[block] = card
        return card
    }

    private func layOutPanes() {
        guard let layout else { return }
        for (block, frame) in Self.paneFrames(of: layout, in: bounds, gap: Self.gap) {
            cards[block]?.frame = frame
        }
    }
}
