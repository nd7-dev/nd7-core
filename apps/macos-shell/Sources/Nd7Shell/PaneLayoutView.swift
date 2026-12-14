import AppKit

import Nd7CoreModel

/// The panes of one window, each showing a block's terminal.
///
/// The split tree says where the panes go; this view does nothing else with
/// it. Dragging the dividers, zooming and the rest of the chrome come later,
/// and they change where the frames come from, not how they are put on screen.
///
/// The panes are lent to the view, never made by it, so the same surfaces come
/// back when the user returns to a window.
@MainActor
public final class PaneLayoutView: NSView {
    private var layout: SplitNode?
    private var panes: [BlockID: TerminalPaneController] = [:]

    /// The space between two panes, and half of it around the edge.
    private static let gap: CGFloat = 2

    /// Shows one window: its panes, where its split tree puts them. The panes
    /// of whatever was on screen before step aside.
    public func show(layout: SplitNode, panes: [BlockID: TerminalPaneController]) {
        for (block, pane) in self.panes where panes[block] == nil {
            pane.view.removeFromSuperview()
        }
        self.layout = layout
        self.panes = panes

        for (block, pane) in panes {
            pane.onClick = { [weak self] in self?.focus(block) }
            if pane.view.superview !== self {
                addSubview(pane.view)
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

    private func layOutPanes() {
        guard let layout else { return }
        for (block, frame) in Self.paneFrames(of: layout, in: bounds, gap: Self.gap) {
            panes[block]?.view.frame = frame
        }
    }
}
