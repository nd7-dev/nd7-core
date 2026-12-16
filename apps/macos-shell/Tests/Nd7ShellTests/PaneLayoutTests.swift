import AppKit
import CoreGraphics
import Testing

import Nd7CoreModel
import Nd7Shell
import Nd7TerminalSurface

@MainActor
private final class DummyPaneSurface: TerminalSurface {
    let view = NSView()
    weak var delegate: (any TerminalSurfaceDelegate)?
    func feed(_ vtBytes: Data) {}
    func resize(pixelSize: CGSize, scale: CGFloat) {}
    func setFocus(_ focused: Bool) {}
    func applyAppearance(_ appearance: TerminalAppearance) {}
}

@MainActor
private final class DummyPaneSurfaceFactory: TerminalSurfaceFactory {
    func makeSurface(blockID: String, workingDirectory: String) -> any TerminalSurface {
        DummyPaneSurface()
    }
}

/// Where the split tree's frames land in a view, where y grows upward.
@MainActor
struct PaneLayoutTests {
    private let left = BlockID()
    private let right = BlockID()
    private let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)

    private func split(_ axis: SplitAxis, ratio: Double = 0.5) -> SplitNode {
        .split(id: SplitID(), axis: axis, ratio: ratio, first: .leaf(left), second: .leaf(right))
    }

    @Test func givesOnePaneTheWholeView() {
        let frames = PaneLayoutView.paneFrames(of: .leaf(left), in: bounds, gap: 0)

        #expect(frames == [left: bounds])
    }

    @Test func putsTheFirstPaneOfAHorizontalSplitOnTheLeft() {
        let frames = PaneLayoutView.paneFrames(of: split(.horizontal), in: bounds, gap: 0)

        #expect(frames[left] == CGRect(x: 0, y: 0, width: 200, height: 200))
        #expect(frames[right] == CGRect(x: 200, y: 0, width: 200, height: 200))
    }

    /// The tree counts y downward, so its first child is the top pane, which
    /// in the view is the one with the higher y.
    @Test func putsTheFirstPaneOfAVerticalSplitOnTop() {
        let frames = PaneLayoutView.paneFrames(of: split(.vertical, ratio: 0.25), in: bounds, gap: 0)

        #expect(frames[left] == CGRect(x: 0, y: 150, width: 400, height: 50))
        #expect(frames[right] == CGRect(x: 0, y: 0, width: 400, height: 150))
    }

    @Test func leavesAGapBetweenPanesAndHalfOfItAtTheEdge() {
        let frames = PaneLayoutView.paneFrames(of: split(.horizontal), in: bounds, gap: 4)

        #expect(frames[left] == CGRect(x: 2, y: 2, width: 196, height: 196))
        #expect(frames[right] == CGRect(x: 202, y: 2, width: 196, height: 196))
    }

    @Test func zoomsToOneLeafWhenAZoomedBlockIsPresent() {
        let tree = split(.horizontal)

        #expect(PaneLayoutView.effectiveLayout(of: tree, zoomed: right) == .leaf(right))
        #expect(PaneLayoutView.effectiveLayout(of: tree, zoomed: nil) == tree)
        #expect(PaneLayoutView.effectiveLayout(of: tree, zoomed: BlockID()) == tree)
    }

    @Test func placesDividersAlongBothHorizontalAndVerticalSplits() {
        let bottom = BlockID()
        let innerSplit = SplitID()
        let outerSplit = SplitID()
        let tree = SplitNode.split(
            id: outerSplit,
            axis: .horizontal,
            ratio: 0.5,
            first: .leaf(left),
            second: .split(
                id: innerSplit,
                axis: .vertical,
                ratio: 0.25,
                first: .leaf(right),
                second: .leaf(bottom)
            )
        )

        let dividers = PaneLayoutView.dividers(of: tree, in: bounds, thickness: 8)
        #expect(dividers.count == 2)

        #expect(dividers[0].splitID == outerSplit)
        #expect(dividers[0].axis == .horizontal)
        #expect(dividers[0].frame == CGRect(x: 196, y: 0, width: 8, height: 200))
        #expect(dividers[0].parentFrame == bounds)

        // The vertical split sits 25% down from the top (y = 150 in AppKit coords).
        #expect(dividers[1].splitID == innerSplit)
        #expect(dividers[1].axis == .vertical)
        #expect(dividers[1].frame == CGRect(x: 200, y: 146, width: 200, height: 8))
        #expect(dividers[1].parentFrame == CGRect(x: 200, y: 0, width: 200, height: 200))
    }

    @Test func mapsDragPointsToClampedRatios() {
        let rect = CGRect(x: 100, y: 50, width: 400, height: 200)

        #expect(PaneLayoutView.ratio(for: CGPoint(x: 300, y: 100), along: .horizontal, in: rect) == 0.5)
        #expect(PaneLayoutView.ratio(for: CGPoint(x: 50, y: 100), along: .horizontal, in: rect) == 0.1)
        #expect(PaneLayoutView.ratio(for: CGPoint(x: 600, y: 100), along: .horizontal, in: rect) == 0.9)

        // AppKit y grows upward: top edge (y = 250) is ratio 0 -> clamped to 0.1,
        // quarter from top (y = 200) is ratio 0.25.
        #expect(PaneLayoutView.ratio(for: CGPoint(x: 200, y: 200), along: .vertical, in: rect) == 0.25)
        #expect(PaneLayoutView.ratio(for: CGPoint(x: 200, y: 260), along: .vertical, in: rect) == 0.1)
        #expect(PaneLayoutView.ratio(for: CGPoint(x: 200, y: 40), along: .vertical, in: rect) == 0.9)
    }

    @Test func computesDirectionalSplitEntranceOffsetsFromDeepestSeam() {
        // Single-leaf window lifts gently upward (starts below final position).
        let singleOffset = PaneLayoutView.splitEntranceOffset(for: left, in: .leaf(left))
        #expect(singleOffset.dx == 0)
        #expect(singleOffset.dy < 0)

        // Horizontal split: right pane starts slightly left (toward the vertical seam).
        let horiz = split(.horizontal)
        #expect(PaneLayoutView.splitEntranceOffset(for: right, in: horiz).dx < 0)
        #expect(PaneLayoutView.splitEntranceOffset(for: left, in: horiz).dx > 0)

        // Vertical split (AppKit y grows upward): bottom pane (`second`) starts slightly up (dy > 0).
        let vert = split(.vertical)
        #expect(PaneLayoutView.splitEntranceOffset(for: right, in: vert).dy > 0)
        #expect(PaneLayoutView.splitEntranceOffset(for: left, in: vert).dy < 0)

        // Nested split resolves the deepest parent split axis.
        let bottom = BlockID()
        let nested = SplitNode.split(
            id: SplitID(),
            axis: .horizontal,
            ratio: 0.5,
            first: .leaf(left),
            second: .split(
                id: SplitID(),
                axis: .vertical,
                ratio: 0.5,
                first: .leaf(right),
                second: .leaf(bottom)
            )
        )
        let nestedBottom = PaneLayoutView.splitEntranceOffset(for: bottom, in: nested)
        #expect(nestedBottom.dx == 0)
        #expect(nestedBottom.dy > 0)
    }

    @Test func hitTestsSiblingSwapTargetExcludingSourcePane() {
        let frames = PaneLayoutView.paneFrames(of: split(.horizontal), in: bounds, gap: 0)

        // Hovering over the dragged pane itself returns nil.
        #expect(PaneLayoutView.swapTargetBlock(at: CGPoint(x: 50, y: 100), dragging: left, frames: frames) == nil)
        // Hovering over the sibling pane returns that sibling's BlockID.
        #expect(PaneLayoutView.swapTargetBlock(at: CGPoint(x: 250, y: 100), dragging: left, frames: frames) == right)
        // Hovering outside all panes returns nil.
        #expect(PaneLayoutView.swapTargetBlock(at: CGPoint(x: 500, y: 100), dragging: left, frames: frames) == nil)
    }

    @Test func clampsNarrowSplitsAndRoundedRectPathsWithoutNullRects() {
        // A deeply narrow split where leaf width < gap must not produce CGRect.null.
        let tinyBounds = CGRect(x: 0, y: 0, width: 8, height: 4)
        let frames = PaneLayoutView.paneFrames(of: split(.horizontal, ratio: 0.25), in: tinyBounds, gap: 6)
        for frame in frames.values {
            #expect(!frame.isNull)
            #expect(frame.width >= 0)
            #expect(frame.height >= 0)
        }

        // Empty / null bounds must also return safe non-null frames.
        let zeroFrames = PaneLayoutView.paneFrames(of: split(.horizontal), in: .zero, gap: 6)
        #expect(zeroFrames[left] == .zero)
        #expect(zeroFrames[right] == .zero)

        // safeRoundedRectPath returns nil for null/empty rects and clamps 2*r <= min(w, h).
        #expect(PaneLayoutView.safeRoundedRectPath(in: .null, cornerRadius: 11) == nil)
        #expect(PaneLayoutView.safeRoundedRectPath(in: .zero, cornerRadius: 11) == nil)
        #expect(PaneLayoutView.safeRoundedRectPath(in: CGRect(x: 0, y: 0, width: 10, height: 6), cornerRadius: 11) != nil)
    }

    @Test func alignsAsymmetricSplitDividersWithExpandedSplitGap() {
        let gap: CGFloat = 6
        let tree = split(.horizontal, ratio: 0.25)
        let expanded = PaneLayoutView.splitLayoutBounds(for: bounds, leafCount: 2, gap: gap)
        let frames = PaneLayoutView.paneFrames(of: tree, in: expanded, gap: gap)
        let dividers = PaneLayoutView.dividers(of: tree, in: expanded, thickness: 8)

        guard let leftFrame = frames[left], let rightFrame = frames[right], let divider = dividers.first else {
            Issue.record("expected two split frames and one divider")
            return
        }
        // Outer edges align flush with `bounds`.
        #expect(abs(leftFrame.minX - bounds.minX) < 0.001)
        #expect(abs(rightFrame.maxX - bounds.maxX) < 0.001)
        // Divider center sits dead-center in the gap between the two panes.
        let gapMidX = (leftFrame.maxX + rightFrame.minX) / 2
        #expect(abs(divider.frame.midX - gapMidX) < 0.001)
        #expect(abs((rightFrame.minX - leftFrame.maxX) - gap) < 0.001)
    }

    @Test func redundantSameWindowLayoutDoesNotFlushActiveCrossfade() {
        let backend = LocalNd7Backend(shellPath: "/bin/sh")
        let session = backend.createSession(label: "One", workingDirectory: "/tmp", program: .shell)
        let secondWinID = backend.newWindow(in: session, label: "Two", workingDirectory: "/tmp", program: .shell)!
        let winA = backend.sessions[0].windows[0]
        let winB = backend.sessions[0].windows.first { $0.id == secondWinID }!
        let blockA = winA.layout.leaves[0]
        let blockB = winB.layout.leaves[0]
        defer {
            backend.closeBlock(blockA)
            backend.closeBlock(blockB)
        }

        let factory = DummyPaneSurfaceFactory()
        let paneA = TerminalPaneController(backend: backend, block: blockA, factory: factory)
        let paneB = TerminalPaneController(backend: backend, block: blockB, factory: factory)

        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let layoutView = PaneLayoutView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        layoutView.animationStyle = .snappy
        window.contentView = layoutView
        window.orderFront(nil)

        // Show Window A initially.
        layoutView.show(
            layout: winA.layout,
            blocks: winA.blocks,
            panes: [blockA: paneA],
            isSandboxed: false,
            zoomedBlock: nil
        )
        #expect(layoutView.activeDepartingCardCount == 0)

        // Switch to Window B -> starts crossfade with A departing behind B.
        layoutView.show(
            layout: winB.layout,
            blocks: winB.blocks,
            panes: [blockB: paneB],
            isSandboxed: false,
            zoomedBlock: nil
        )
        #expect(layoutView.activeDepartingCardCount == 1)

        // Redundant same-window refresh (like `follow()` firing 1ms after `show()`):
        // must NOT flush A's departing card mid-crossfade.
        layoutView.show(
            layout: winB.layout,
            blocks: winB.blocks,
            panes: [blockB: paneB],
            isSandboxed: false,
            zoomedBlock: nil
        )
        #expect(layoutView.activeDepartingCardCount == 1)

        // Rapid switch back to Window A flushes A's old departing card cleanly
        // before re-attaching A's terminal view, and starts B departing.
        layoutView.show(
            layout: winA.layout,
            blocks: winA.blocks,
            panes: [blockA: paneA],
            isSandboxed: false,
            zoomedBlock: nil
        )
        #expect(layoutView.activeDepartingCardCount == 1)
        #expect(paneA.view.superview != nil)
    }

    @Test func findBarFitsNarrowSplitsWithoutClippingButtons() throws {
        _ = NSApplication.shared
        let backend = LocalNd7Backend(shellPath: "/bin/sh")
        _ = backend.createSession(label: "Narrow", workingDirectory: "/tmp", program: .shell)
        let win = backend.sessions[0].windows[0]
        let block = win.layout.leaves[0]
        defer { backend.closeBlock(block) }

        let factory = DummyPaneSurfaceFactory()
        let pane = TerminalPaneController(backend: backend, block: block, factory: factory)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 250, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let layoutView = PaneLayoutView(frame: NSRect(x: 0, y: 0, width: 250, height: 300))
        window.contentView = layoutView
        layoutView.show(
            layout: win.layout,
            blocks: win.blocks,
            panes: [block: pane],
            isSandboxed: false,
            zoomedBlock: nil
        )
        layoutView.openFind(for: block, initialQuery: "needle")
        layoutView.layoutSubtreeIfNeeded()

        #expect(layoutView.isFindVisible(for: block))
        // All visible buttons inside the find bar must have full unclipped widths (20..24pt).
        let allViews = sequence(first: [layoutView as NSView], next: { layer in
            let next = layer.flatMap(\.subviews)
            return next.isEmpty ? nil : next
        }).flatMap { $0 }
        let findBarButtons = allViews.compactMap { $0 as? NSButton }.filter {
            $0.toolTip?.contains("Find") == true
                || $0.toolTip?.contains("Match") == true
        }
        #expect(findBarButtons.count == 4)
        for button in findBarButtons {
            #expect(button.frame.width >= 19.5)
            #expect(button.frame.maxX <= (button.superview?.bounds.maxX ?? 0) + 0.5)
        }
    }

    @Test func approvalBannerPreservesMinimumHeightInCompactVerticalSplits() {
        // Below 120pt available height, banner hides.
        #expect(
            PaneApprovalBannerDescriptor.resolvedBannerHeight(preferred: 108, availableBelowHeader: 120) == 0
        )

        // Compact split (140pt below header): 0.45 * 140 = 63pt would clip Allow/Deny,
        // so minimumBannerHeight (82pt) keeps the action buttons visible.
        let compact = PaneApprovalBannerDescriptor.resolvedBannerHeight(
            preferred: 108,
            availableBelowHeader: 140
        )
        #expect(compact == PaneApprovalBannerDescriptor.minimumBannerHeight)

        // Tall split (400pt below header): fits full preferred height cleanly.
        let tall = PaneApprovalBannerDescriptor.resolvedBannerHeight(
            preferred: 108,
            availableBelowHeader: 400
        )
        #expect(tall == 108)
    }
}
