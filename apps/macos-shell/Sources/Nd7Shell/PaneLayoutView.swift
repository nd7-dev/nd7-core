import AppKit
import Foundation

import Nd7CoreModel
import Nd7TerminalSurface

/// The panes of one window, each showing a block's terminal.
///
/// The split tree says where the panes go; this view does nothing else with
/// it. Dragging the dividers, zooming and the rest of the chrome come later,
/// and they change where the frames come from, not how they are put on screen.
@MainActor
public final class PaneLayoutView: NSView {
    private let layout: SplitNode
    private let panes: [BlockID: TerminalPaneController]

    /// The space between two panes, and half of it around the edge.
    private static let gap: CGFloat = 2

    public init(
        frame: NSRect,
        backend: any Nd7Backend,
        showing window: Window,
        factory: any TerminalSurfaceFactory
    ) {
        layout = window.layout
        panes = Dictionary(uniqueKeysWithValues: window.layout.leaves.map { block in
            (block, TerminalPaneController(backend: backend, block: block, factory: factory))
        })
        super.init(frame: frame)

        for pane in panes.values {
            addSubview(pane.view)
        }
        layOutPanes()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("PaneLayoutView is created in code, never from a nib")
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

    /// Lets go of every pane. The window calls this as it closes.
    public func close() {
        for pane in panes.values {
            pane.close()
        }
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layOutPanes()
    }

    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let frames = Self.paneFrames(of: layout, in: bounds, gap: Self.gap)
        guard let clicked = frames.first(where: { $0.value.contains(point) })?.key else { return }
        focus(clicked)
    }

    private func layOutPanes() {
        for (block, frame) in Self.paneFrames(of: layout, in: bounds, gap: Self.gap) {
            panes[block]?.view.frame = frame
        }
    }
}
