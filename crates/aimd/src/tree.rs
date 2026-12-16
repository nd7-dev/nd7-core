//! Pure binary split-tree layout operations and invariants.

use std::collections::HashSet;

use nd7_proto::{
    id::{BlockId, SplitId},
    layout::{FocusDirection, LayoutNode, SplitDirection, SplitSide},
};

/// Minimum allowed split ratio for `first`.
pub const MIN_RATIO: f64 = 0.1;
/// Maximum allowed split ratio for `first`.
pub const MAX_RATIO: f64 = 0.9;
/// Default split ratio when omitted.
pub const DEFAULT_RATIO: f64 = 0.5;

/// Recursively validates and sanitizes a deserialized [`LayoutNode`]:
/// - Clamps every split ratio into `[MIN_RATIO, MAX_RATIO]` (replacing `NaN`/infinite
///   values with [`DEFAULT_RATIO`]).
/// - Deduplicates leaf [`BlockId`]s globally against `seen_blocks`, collapsing
///   any parent split whose duplicate child is pruned.
///
/// Returns `None` if all leaves in `node` were duplicates.
pub fn sanitize_layout(
    mut node: LayoutNode,
    seen_blocks: &mut HashSet<BlockId>,
) -> Option<LayoutNode> {
    match &mut node {
        LayoutNode::Leaf { block } => {
            if seen_blocks.insert(*block) {
                Some(node)
            } else {
                None
            }
        }
        LayoutNode::Split {
            ratio,
            first,
            second,
            ..
        } => {
            *ratio = clamp_ratio(*ratio).unwrap_or(DEFAULT_RATIO);
            let placeholder_id = first_leaf(first);
            let placeholder = || LayoutNode::Leaf {
                block: placeholder_id,
            };
            let f_in = std::mem::replace(first.as_mut(), placeholder());
            let s_in = std::mem::replace(second.as_mut(), placeholder());
            let f_out = sanitize_layout(f_in, seen_blocks);
            let s_out = sanitize_layout(s_in, seen_blocks);
            match (f_out, s_out) {
                (Some(f), Some(s)) => {
                    *first.as_mut() = f;
                    *second.as_mut() = s;
                    Some(node)
                }
                (Some(only), None) | (None, Some(only)) => Some(only),
                (None, None) => None,
            }
        }
    }
}

/// Validates and clamps a split ratio into `[MIN_RATIO, MAX_RATIO]`.
pub fn clamp_ratio(ratio: f64) -> Result<f64, String> {
    if !ratio.is_finite() {
        return Err("split ratio must be a finite number".to_owned());
    }
    Ok(ratio.clamp(MIN_RATIO, MAX_RATIO))
}

/// Collects all leaf [`BlockId`]s in left-to-right / top-to-bottom DFS order.
pub fn leaf_ids(node: &LayoutNode) -> Vec<BlockId> {
    let mut out = Vec::new();
    collect_leaves(node, &mut out);
    out
}

fn collect_leaves(node: &LayoutNode, out: &mut Vec<BlockId>) {
    match node {
        LayoutNode::Leaf { block } => out.push(*block),
        LayoutNode::Split { first, second, .. } => {
            collect_leaves(first, out);
            collect_leaves(second, out);
        }
    }
}

/// Returns whether `block` appears in `node`.
pub fn contains_block(node: &LayoutNode, block: BlockId) -> bool {
    match node {
        LayoutNode::Leaf { block: b } => *b == block,
        LayoutNode::Split { first, second, .. } => {
            contains_block(first, block) || contains_block(second, block)
        }
    }
}

/// Returns the first leaf in `node`.
pub fn first_leaf(node: &LayoutNode) -> BlockId {
    match node {
        LayoutNode::Leaf { block } => *block,
        LayoutNode::Split { first, .. } => first_leaf(first),
    }
}

/// Replaces leaf `target` with a `Split` node containing `target` and `new_block`
/// ordered according to `side`. Returns `true` if `target` was found and split.
pub fn split_block(
    node: &mut LayoutNode,
    target: BlockId,
    side: SplitSide,
    ratio: f64,
    split_id: SplitId,
    new_block: BlockId,
) -> bool {
    match node {
        LayoutNode::Leaf { block } if *block == target => {
            let (direction, new_is_second) = side.axis_and_after();
            let existing = Box::new(LayoutNode::Leaf { block: target });
            let fresh = Box::new(LayoutNode::Leaf { block: new_block });
            let (first, second) = if new_is_second {
                (existing, fresh)
            } else {
                (fresh, existing)
            };
            *node = LayoutNode::Split {
                id: split_id,
                direction,
                ratio,
                first,
                second,
            };
            true
        }
        LayoutNode::Leaf { .. } => false,
        LayoutNode::Split { first, second, .. } => {
            split_block(first, target, side, ratio, split_id, new_block)
                || split_block(second, target, side, ratio, split_id, new_block)
        }
    }
}

/// Removes `target` from `node`, collapsing its parent `Split` into the sibling
/// subtree. Returns `(new_root, removed, next_focus_candidate)`.
pub fn remove_block(
    mut node: LayoutNode,
    target: BlockId,
) -> (Option<LayoutNode>, bool, Option<BlockId>) {
    let placeholder = || LayoutNode::Leaf { block: target };
    match &mut node {
        LayoutNode::Leaf { block } if *block == target => (None, true, None),
        LayoutNode::Leaf { .. } => (Some(node), false, None),
        LayoutNode::Split { first, second, .. } => {
            let old_first = std::mem::replace(first.as_mut(), placeholder());
            let (new_first, removed_first, next_first) = remove_block(old_first, target);
            if removed_first {
                return match new_first {
                    None => {
                        let kept = std::mem::replace(second.as_mut(), placeholder());
                        let focus = first_leaf(&kept);
                        (Some(kept), true, Some(focus))
                    }
                    Some(f) => {
                        *first.as_mut() = f;
                        (Some(node), true, next_first)
                    }
                };
            }
            *first.as_mut() = new_first.expect("unchanged subtree must remain Some");
            let old_second = std::mem::replace(second.as_mut(), placeholder());
            let (new_second, removed_second, next_second) = remove_block(old_second, target);
            if removed_second {
                return match new_second {
                    None => {
                        let kept = std::mem::replace(first.as_mut(), placeholder());
                        let focus = first_leaf(&kept);
                        (Some(kept), true, Some(focus))
                    }
                    Some(s) => {
                        *second.as_mut() = s;
                        (Some(node), true, next_second)
                    }
                };
            }
            *second.as_mut() = new_second.expect("unchanged subtree must remain Some");
            (Some(node), false, None)
        }
    }
}

/// Adjusts the ratio of `split_id` either to an explicit `ratio` or by `delta`.
/// Returns `Ok(true)` if the split was found and updated, `Ok(false)` if not found.
pub fn resize_split(
    node: &mut LayoutNode,
    split_id: SplitId,
    abs_ratio: Option<f64>,
    delta: Option<f64>,
) -> Result<bool, String> {
    if abs_ratio.is_none() && delta.is_none() {
        return Err("resize_pane requires either `ratio` or `delta`".to_owned());
    }
    if let Some(r) = abs_ratio {
        clamp_ratio(r)?;
    }
    if let Some(d) = delta
        && !d.is_finite()
    {
        return Err("resize delta must be finite".to_owned());
    }
    resize_split_inner(node, split_id, abs_ratio, delta)
}

fn resize_split_inner(
    node: &mut LayoutNode,
    split_id: SplitId,
    abs_ratio: Option<f64>,
    delta: Option<f64>,
) -> Result<bool, String> {
    match node {
        LayoutNode::Leaf { .. } => Ok(false),
        LayoutNode::Split {
            id,
            ratio,
            first,
            second,
            ..
        } => {
            if *id == split_id {
                let target = match (abs_ratio, delta) {
                    (Some(r), _) => r,
                    (None, Some(d)) => *ratio + d,
                    (None, None) => *ratio,
                };
                *ratio = clamp_ratio(target)?;
                return Ok(true);
            }
            if resize_split_inner(first, split_id, abs_ratio, delta)? {
                return Ok(true);
            }
            resize_split_inner(second, split_id, abs_ratio, delta)
        }
    }
}

/// Swaps the positions of two blocks `a` and `b` in `node` if both exist.
/// Leaves the tree untouched and returns `false` if either block is missing.
pub fn swap_blocks(node: &mut LayoutNode, a: BlockId, b: BlockId) -> bool {
    if a == b {
        return contains_block(node, a);
    }
    if !contains_block(node, a) || !contains_block(node, b) {
        return false;
    }
    swap_blocks_unchecked(node, a, b);
    true
}

fn swap_blocks_unchecked(node: &mut LayoutNode, a: BlockId, b: BlockId) {
    match node {
        LayoutNode::Leaf { block } => {
            if *block == a {
                *block = b;
            } else if *block == b {
                *block = a;
            }
        }
        LayoutNode::Split { first, second, .. } => {
            swap_blocks_unchecked(first, a, b);
            swap_blocks_unchecked(second, a, b);
        }
    }
}

#[derive(Debug, Clone, Copy)]
struct Rect {
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,
}

fn collect_rects(node: &LayoutNode, rect: Rect, out: &mut Vec<(BlockId, Rect)>) {
    match node {
        LayoutNode::Leaf { block } => out.push((*block, rect)),
        LayoutNode::Split {
            direction,
            ratio,
            first,
            second,
            ..
        } => match direction {
            SplitDirection::Horizontal => {
                let mid_x = rect.x0 + (rect.x1 - rect.x0) * *ratio;
                collect_rects(first, Rect { x1: mid_x, ..rect }, out);
                collect_rects(second, Rect { x0: mid_x, ..rect }, out);
            }
            SplitDirection::Vertical => {
                let mid_y = rect.y0 + (rect.y1 - rect.y0) * *ratio;
                collect_rects(first, Rect { y1: mid_y, ..rect }, out);
                collect_rects(second, Rect { y0: mid_y, ..rect }, out);
            }
        },
    }
}

/// Finds the best adjacent block in `dir` starting from `current`.
pub fn focus_direction(
    node: &LayoutNode,
    current: BlockId,
    dir: FocusDirection,
) -> Option<BlockId> {
    let mut rects = Vec::new();
    collect_rects(
        node,
        Rect {
            x0: 0.0,
            y0: 0.0,
            x1: 1.0,
            y1: 1.0,
        },
        &mut rects,
    );
    let cur = rects.iter().find(|(id, _)| *id == current)?.1;
    const EPS: f64 = 1e-6;

    let mut best: Option<(BlockId, f64, f64)> = None; // (id, distance, overlap)
    for &(id, r) in &rects {
        if id == current {
            continue;
        }
        let (dist, overlap) = match dir {
            FocusDirection::Right => {
                if r.x0 + EPS < cur.x1 {
                    continue;
                }
                let overlap = (cur.y1.min(r.y1) - cur.y0.max(r.y0)).max(0.0);
                ((r.x0 - cur.x1).max(0.0), overlap)
            }
            FocusDirection::Left => {
                if r.x1 - EPS > cur.x0 {
                    continue;
                }
                let overlap = (cur.y1.min(r.y1) - cur.y0.max(r.y0)).max(0.0);
                ((cur.x0 - r.x1).max(0.0), overlap)
            }
            FocusDirection::Down => {
                if r.y0 + EPS < cur.y1 {
                    continue;
                }
                let overlap = (cur.x1.min(r.x1) - cur.x0.max(r.x0)).max(0.0);
                ((r.y0 - cur.y1).max(0.0), overlap)
            }
            FocusDirection::Up => {
                if r.y1 - EPS > cur.y0 {
                    continue;
                }
                let overlap = (cur.x1.min(r.x1) - cur.x0.max(r.x0)).max(0.0);
                ((cur.y0 - r.y1).max(0.0), overlap)
            }
        };
        if overlap <= EPS {
            continue;
        }
        let is_better = match best {
            None => true,
            Some((_, best_dist, best_overlap)) => {
                dist + EPS < best_dist
                    || ((dist - best_dist).abs() <= EPS && overlap > best_overlap)
            }
        };
        if is_better {
            best = Some((id, dist, overlap));
        }
    }
    best.map(|(id, _, _)| id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn split_insert_places_children_by_side_and_preserves_leaves() {
        let a = BlockId::new_v7();
        let b = BlockId::new_v7();
        let c = BlockId::new_v7();
        let d = BlockId::new_v7();

        let mut root = LayoutNode::Leaf { block: a };
        assert!(split_block(
            &mut root,
            a,
            SplitSide::Right,
            0.5,
            SplitId::new_v7(),
            b
        ));
        assert_eq!(leaf_ids(&root), vec![a, b]);

        assert!(split_block(
            &mut root,
            a,
            SplitSide::Left,
            0.4,
            SplitId::new_v7(),
            c
        ));
        assert_eq!(leaf_ids(&root), vec![c, a, b]);

        assert!(split_block(
            &mut root,
            b,
            SplitSide::Up,
            0.3,
            SplitId::new_v7(),
            d
        ));
        assert_eq!(leaf_ids(&root), vec![c, a, d, b]);
    }

    #[test]
    fn remove_block_collapses_parent_and_suggests_sibling_focus() {
        let a = BlockId::new_v7();
        let b = BlockId::new_v7();
        let c = BlockId::new_v7();

        let mut root = LayoutNode::Leaf { block: a };
        split_block(&mut root, a, SplitSide::Right, 0.5, SplitId::new_v7(), b);
        split_block(&mut root, b, SplitSide::Down, 0.5, SplitId::new_v7(), c);
        assert_eq!(leaf_ids(&root), vec![a, b, c]);

        // Removing b collapses the right vertical split into c.
        let (root, removed, next_focus) = remove_block(root, b);
        assert!(removed);
        assert_eq!(next_focus, Some(c));
        let root = root.unwrap();
        assert_eq!(leaf_ids(&root), vec![a, c]);

        // Removing c collapses root into Leaf(a).
        let (root, removed, next_focus) = remove_block(root, c);
        assert!(removed);
        assert_eq!(next_focus, Some(a));
        let root = root.unwrap();
        assert_eq!(root, LayoutNode::Leaf { block: a });

        // Removing the last block empties the layout.
        let (root, removed, next_focus) = remove_block(root, a);
        assert!(removed);
        assert!(root.is_none());
        assert!(next_focus.is_none());
    }

    #[test]
    fn resize_split_supports_absolute_and_delta_with_clamping() {
        let a = BlockId::new_v7();
        let b = BlockId::new_v7();
        let sp = SplitId::new_v7();

        let mut root = LayoutNode::Leaf { block: a };
        split_block(&mut root, a, SplitSide::Right, 0.5, sp, b);

        assert!(resize_split(&mut root, sp, Some(0.75), None).unwrap());
        let LayoutNode::Split { ratio, .. } = &root else {
            panic!("expected split");
        };
        assert!((*ratio - 0.75).abs() < 1e-9);

        assert!(resize_split(&mut root, sp, None, Some(0.5)).unwrap());
        let LayoutNode::Split { ratio, .. } = &root else {
            panic!("expected split");
        };
        assert!((*ratio - MAX_RATIO).abs() < 1e-9);

        assert!(resize_split(&mut root, sp, None, Some(-5.0)).unwrap());
        let LayoutNode::Split { ratio, .. } = &root else {
            panic!("expected split");
        };
        assert!((*ratio - MIN_RATIO).abs() < 1e-9);

        assert!(resize_split(&mut root, sp, Some(f64::NAN), None).is_err());
        assert!(!resize_split(&mut root, SplitId::new_v7(), Some(0.5), None).unwrap());
    }

    #[test]
    fn swap_blocks_preserves_structure_and_rejects_missing_block() {
        let a = BlockId::new_v7();
        let b = BlockId::new_v7();
        let c = BlockId::new_v7();
        let missing = BlockId::new_v7();

        let mut root = LayoutNode::Leaf { block: a };
        split_block(&mut root, a, SplitSide::Right, 0.3, SplitId::new_v7(), b);
        split_block(&mut root, b, SplitSide::Down, 0.7, SplitId::new_v7(), c);
        let before = root.clone();

        assert!(!swap_blocks(&mut root, a, missing));
        assert_eq!(root, before);

        assert!(swap_blocks(&mut root, a, c));
        assert_eq!(leaf_ids(&root), vec![c, b, a]);
    }

    #[test]
    fn focus_direction_navigates_2x2_grid() {
        // [a | b]
        // [c | d]
        let a = BlockId::new_v7();
        let b = BlockId::new_v7();
        let c = BlockId::new_v7();
        let d = BlockId::new_v7();

        let mut root = LayoutNode::Leaf { block: a };
        split_block(&mut root, a, SplitSide::Right, 0.5, SplitId::new_v7(), b);
        split_block(&mut root, a, SplitSide::Down, 0.5, SplitId::new_v7(), c);
        split_block(&mut root, b, SplitSide::Down, 0.5, SplitId::new_v7(), d);

        assert_eq!(focus_direction(&root, a, FocusDirection::Right), Some(b));
        assert_eq!(focus_direction(&root, a, FocusDirection::Down), Some(c));
        assert_eq!(focus_direction(&root, a, FocusDirection::Left), None);
        assert_eq!(focus_direction(&root, a, FocusDirection::Up), None);

        assert_eq!(focus_direction(&root, d, FocusDirection::Left), Some(c));
        assert_eq!(focus_direction(&root, d, FocusDirection::Up), Some(b));
        assert_eq!(focus_direction(&root, d, FocusDirection::Right), None);
        assert_eq!(focus_direction(&root, d, FocusDirection::Down), None);
    }
}
