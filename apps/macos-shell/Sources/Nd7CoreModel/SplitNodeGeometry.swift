import CoreGraphics

/// Where the focus goes when the user holds ⌥⌘ and presses an arrow key.
public enum FocusDirection: Hashable, Sendable {
    case left
    case right
    case up
    case down
}

extension SplitNode {
    /// Where every block sits inside `rect`.
    ///
    /// Y grows downward, so the first child of a vertical split is the top
    /// one. Dividers take no space here; the view insets the frames it draws.
    public func frames(in rect: CGRect) -> [BlockID: CGRect] {
        var frames: [BlockID: CGRect] = [:]
        addFrames(in: rect, to: &frames)
        return frames
    }

    /// The block the focus moves to from `block`, or nil when there is none
    /// that way.
    ///
    /// Only blocks wholly on that side count, and only where the two panes
    /// overlap on the other axis. The nearest edge wins; a tie goes to the
    /// larger overlap, then to the block that comes first in the layout.
    ///
    /// Edges that two subtrees work out separately can land an ulp apart, so
    /// the comparisons allow `edgeTolerance`.
    public func neighbor(of block: BlockID, direction: FocusDirection) -> BlockID? {
        let frames = frames(in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let from = frames[block] else { return nil }

        var best: (blockID: BlockID, distance: CGFloat, overlap: CGFloat)?
        for candidate in leaves where candidate != block {
            guard let rect = frames[candidate] else { continue }

            let distance: CGFloat
            let overlap: CGFloat
            switch direction {
            case .left:
                guard rect.maxX <= from.minX + edgeTolerance else { continue }
                distance = from.minX - rect.maxX
                overlap = overlapLength(from.minY, from.maxY, rect.minY, rect.maxY)
            case .right:
                guard rect.minX >= from.maxX - edgeTolerance else { continue }
                distance = rect.minX - from.maxX
                overlap = overlapLength(from.minY, from.maxY, rect.minY, rect.maxY)
            case .up:
                guard rect.maxY <= from.minY + edgeTolerance else { continue }
                distance = from.minY - rect.maxY
                overlap = overlapLength(from.minX, from.maxX, rect.minX, rect.maxX)
            case .down:
                guard rect.minY >= from.maxY - edgeTolerance else { continue }
                distance = rect.minY - from.maxY
                overlap = overlapLength(from.minX, from.maxX, rect.minX, rect.maxX)
            }
            guard overlap > edgeTolerance else { continue }

            if let current = best {
                let nearer = current.distance < distance - edgeTolerance
                let asNear = abs(current.distance - distance) <= edgeTolerance
                if nearer || (asNear && current.overlap >= overlap - edgeTolerance) {
                    continue
                }
            }
            best = (candidate, distance, overlap)
        }
        return best?.blockID
    }

    private func addFrames(in rect: CGRect, to frames: inout [BlockID: CGRect]) {
        switch self {
        case let .leaf(blockID):
            frames[blockID] = rect
        case let .split(_, axis, ratio, first, second):
            let safeRatio = ratio.isFinite ? min(max(ratio, 0), 1) : 0.5
            switch axis {
            case .horizontal:
                let width = rect.width * CGFloat(safeRatio)
                first.addFrames(
                    in: CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height),
                    to: &frames
                )
                second.addFrames(
                    in: CGRect(
                        x: rect.minX + width,
                        y: rect.minY,
                        width: rect.width - width,
                        height: rect.height
                    ),
                    to: &frames
                )
            case .vertical:
                let height = rect.height * CGFloat(safeRatio)
                first.addFrames(
                    in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: height),
                    to: &frames
                )
                second.addFrames(
                    in: CGRect(
                        x: rect.minX,
                        y: rect.minY + height,
                        width: rect.width,
                        height: rect.height - height
                    ),
                    to: &frames
                )
            }
        }
    }
}

/// How far apart two edges may be in the unit rect and still count as one
/// edge. Wide enough for rounding, far narrower than any pane.
private let edgeTolerance: CGFloat = 1e-9

/// How much two spans on one axis share.
private func overlapLength(
    _ fromStart: CGFloat,
    _ fromEnd: CGFloat,
    _ candidateStart: CGFloat,
    _ candidateEnd: CGFloat
) -> CGFloat {
    min(fromEnd, candidateEnd) - max(fromStart, candidateStart)
}
