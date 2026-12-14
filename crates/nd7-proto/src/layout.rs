//! Layout split-tree and session/window/block view wire types.

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::id::{BlockId, SessionId, SplitId, WindowId};

/// Orientation of a binary split container.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum SplitDirection {
    /// Children arranged left (`first`) and right (`second`).
    Horizontal,
    /// Children arranged top (`first`) and bottom (`second`).
    Vertical,
}

/// Which side of an existing block a new split is placed on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum SplitSide {
    Right,
    Left,
    Down,
    Up,
}

impl SplitSide {
    /// Returns the split axis and whether the new block goes second (`true`) or first (`false`).
    pub const fn axis_and_after(self) -> (SplitDirection, bool) {
        match self {
            SplitSide::Right => (SplitDirection::Horizontal, true),
            SplitSide::Left => (SplitDirection::Horizontal, false),
            SplitSide::Down => (SplitDirection::Vertical, true),
            SplitSide::Up => (SplitDirection::Vertical, false),
        }
    }
}

/// Directional focus navigation across panes in a window.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum FocusDirection {
    Left,
    Right,
    Up,
    Down,
}

/// Binary tiled split-tree node for a window's layout.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum LayoutNode {
    Leaf {
        block: BlockId,
    },
    Split {
        id: SplitId,
        direction: SplitDirection,
        /// Fraction of space allocated to `first`, in `(0.0, 1.0)`.
        ratio: f64,
        first: Box<LayoutNode>,
        second: Box<LayoutNode>,
    },
}

/// Read-only view of a single block (pane).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct BlockView {
    pub id: BlockId,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    pub cwd: String,
    pub argv: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
    pub alive: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
    pub sandboxed: bool,
    pub cols: u16,
    pub rows: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub creator: Option<BlockId>,
}

/// Read-only view of a single window (tab) and its tiled split layout.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct WindowView {
    pub id: WindowId,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    /// 0-based tab index within the session.
    pub index: usize,
    pub layout: LayoutNode,
    pub focused_block: BlockId,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub zoomed_block: Option<BlockId>,
    pub blocks: Vec<BlockView>,
}

/// Full structural view of a multiplexer session.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SessionView {
    pub id: SessionId,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    /// Monotonic structural revision counter bumped on every layout/label/lifecycle mutation.
    pub revision: u64,
    pub active_window: WindowId,
    pub windows: Vec<WindowView>,
}

/// Compact summary returned by `session.list`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionSummary {
    pub id: SessionId,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    pub revision: u64,
    pub window_count: usize,
    pub block_count: usize,
}
