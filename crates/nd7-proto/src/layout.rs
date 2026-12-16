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

/// Default maximum split-tree nesting depth accepted by [`LayoutNode::validate`].
pub const DEFAULT_MAX_LAYOUT_DEPTH: usize = 64;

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

impl LayoutNode {
    /// Iteratively validates that the split tree does not exceed `max_depth`
    /// and that every split ratio is finite and strictly within `(0.0, 1.0)`.
    pub fn validate(&self, max_depth: usize) -> Result<(), String> {
        let mut stack = vec![(self, 0usize)];
        while let Some((node, depth)) = stack.pop() {
            if depth > max_depth {
                return Err(format!("layout nesting depth exceeds maximum {max_depth}"));
            }
            if let LayoutNode::Split {
                ratio,
                first,
                second,
                ..
            } = node
            {
                if !ratio.is_finite() || *ratio <= 0.0 || *ratio >= 1.0 {
                    return Err(format!(
                        "invalid split ratio {ratio} (must be finite and within (0.0, 1.0))"
                    ));
                }
                stack.push((first, depth + 1));
                stack.push((second, depth + 1));
            }
        }
        Ok(())
    }
}

impl Drop for LayoutNode {
    fn drop(&mut self) {
        let mut stack = Vec::new();
        let placeholder = || LayoutNode::Leaf {
            block: BlockId::from_uuid(uuid::Uuid::nil()),
        };
        if let LayoutNode::Split { first, second, .. } = self {
            stack.push(std::mem::replace(first.as_mut(), placeholder()));
            stack.push(std::mem::replace(second.as_mut(), placeholder()));
        }
        while let Some(mut node) = stack.pop() {
            if let LayoutNode::Split { first, second, .. } = &mut node {
                stack.push(std::mem::replace(first.as_mut(), placeholder()));
                stack.push(std::mem::replace(second.as_mut(), placeholder()));
            }
        }
    }
}

/// 5-state server-side agent attention model (`blocked > working > done > idle > unknown`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentAttentionState {
    Idle,
    Working,
    Done,
    Blocked,
    #[default]
    #[serde(other)]
    Unknown,
}

impl AgentAttentionState {
    /// Priority rank for window/session rollup (`blocked > working > done > idle > unknown`).
    pub const fn priority(self) -> u8 {
        match self {
            AgentAttentionState::Unknown => 0,
            AgentAttentionState::Idle => 1,
            AgentAttentionState::Done => 2,
            AgentAttentionState::Working => 3,
            AgentAttentionState::Blocked => 4,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            AgentAttentionState::Unknown => "unknown",
            AgentAttentionState::Idle => "idle",
            AgentAttentionState::Working => "working",
            AgentAttentionState::Done => "done",
            AgentAttentionState::Blocked => "blocked",
        }
    }

    /// Rolls up an iterator of block/window attention states to the highest-priority state.
    pub fn rollup(states: impl IntoIterator<Item = Self>) -> Self {
        states
            .into_iter()
            .max_by_key(|s| s.priority())
            .unwrap_or(AgentAttentionState::Unknown)
    }
}

impl std::fmt::Display for AgentAttentionState {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

impl std::str::FromStr for AgentAttentionState {
    type Err = String;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.to_ascii_lowercase().as_str() {
            "unknown" => Ok(AgentAttentionState::Unknown),
            "idle" => Ok(AgentAttentionState::Idle),
            "working" => Ok(AgentAttentionState::Working),
            "done" => Ok(AgentAttentionState::Done),
            "blocked" => Ok(AgentAttentionState::Blocked),
            _ => Err(format!(
                "unknown attention state `{s}` (expected unknown, idle, working, done, or blocked)"
            )),
        }
    }
}

impl JsonSchema for AgentAttentionState {
    fn schema_name() -> String {
        "AgentAttentionState".to_owned()
    }

    fn json_schema(_gen: &mut schemars::r#gen::SchemaGenerator) -> schemars::schema::Schema {
        let mut obj = schemars::schema::SchemaObject {
            instance_type: Some(schemars::schema::InstanceType::String.into()),
            ..Default::default()
        };
        obj.enum_values = Some(vec![
            serde_json::Value::String("unknown".to_owned()),
            serde_json::Value::String("idle".to_owned()),
            serde_json::Value::String("working".to_owned()),
            serde_json::Value::String("done".to_owned()),
            serde_json::Value::String("blocked".to_owned()),
        ]);
        schemars::schema::Schema::Object(obj)
    }
}

/// Metadata about a single running process inside a block's PTY.
///
/// Matches Rex's `process_changed` security rule: never exposes arbitrary CLI
/// arguments beyond `argv0` and interpreter `script` because flags/args can
/// contain secrets or tokens.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ProcessInfo {
    pub pid: u32,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invoked_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub argv0: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub script: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    /// Live OS sandbox confinement state for this process (e.g., macOS
    /// `sandbox_check(pid, NULL, 0) != 0`), so Aim's header chip accurately
    /// reflects when an agent inside an unsandboxed shell runs under Seatbelt.
    #[serde(default)]
    pub sandboxed: bool,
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
    #[serde(default)]
    pub attention_state: AgentAttentionState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
    #[serde(default)]
    pub state_change_seq: u64,
    #[serde(default)]
    pub completion_seq: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub foreground_process: Option<ProcessInfo>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub process_ancestors: Vec<ProcessInfo>,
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
    #[serde(default)]
    pub attention_state: AgentAttentionState,
    #[serde(default)]
    pub completion_seq: u64,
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
    #[serde(default)]
    pub attention_state: AgentAttentionState,
    #[serde(default)]
    pub completion_seq: u64,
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
    #[serde(default)]
    pub attention_state: AgentAttentionState,
    #[serde(default)]
    pub completion_seq: u64,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn attention_state_rollup_follows_priority_order() {
        use AgentAttentionState::*;
        assert_eq!(AgentAttentionState::rollup([]), Unknown);
        assert_eq!(AgentAttentionState::rollup([Unknown, Idle]), Idle);
        assert_eq!(AgentAttentionState::rollup([Idle, Done]), Done);
        assert_eq!(AgentAttentionState::rollup([Done, Working]), Working);
        assert_eq!(
            AgentAttentionState::rollup([Working, Done, Blocked, Idle]),
            Blocked
        );
    }

    #[test]
    fn attention_state_unknown_string_deserializes_forward_compatibly() {
        let parsed: AgentAttentionState = serde_json::from_str(r#""future_state_v9""#).unwrap();
        assert_eq!(parsed, AgentAttentionState::Unknown);
    }
}
