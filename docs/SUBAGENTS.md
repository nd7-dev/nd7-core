# Subagent Visibility — Wire Schema & Feature Spec (Draft)

> **Status:** Planned (saved for future implementation)
> **Date:** 2026-12-15
> **Scope:** `crates/nd7-proto`, `crates/aimd`, `src/agent_config.rs`, `src/bin/nd7_cli`, `apps/macos-shell`

## 1. Problem & Product Vision

When coding agents inside Aim (**Claude Code**, **Codex**, **OpenCode**, **Antigravity (`agy`)**, **Gemini CLI**) spin up subagents, those workers execute in-process inside the parent agent's single PTY block. Today, Aim shows only a single window-level `•••` spinner with no visibility into parallel workers, what each is doing, elapsed time, or whether a specific subagent is blocked waiting for approval. Worse, subagent lifecycle hooks (such as an OpenCode child session going idle or an `agy` subagent conversation firing `Stop`) can prematurely overwrite the parent block's `attention_state`.

### Locked-in UX Decisions

| Decision | Choice |
|---|---|
| **Placement** | Nested compact tree sub-rows directly beneath the parent `WindowRow` in the Sessions sidebar (zero chrome when 0 subagents). |
| **Lifecycle** | **Turn-scoped**: keep running (`working`/`blocked`) and completed (`done`/`error`) subagents visible as a live checklist for the current parent turn; clear automatically on the next user prompt (`UserPromptSubmit` / `BeforeAgent` / `PreInvocation(invocationNum == 0)` / OpenCode parent turn start). |
| **Density & Overflow** | Auto-expand up to **4** subagents inline (prioritizing `blocked` → `working` → most recent `done`/`error` when > 4), with a **`+N more`** / **`Show less`** toggle and a compact disclosure count pill on the parent window row (e.g. `3 ▾` / `3 ▸`). |
| **Click Interaction** | Clicking a subagent row focuses the parent window + owning split block **and** opens a lightweight inspector popover (role/type, full task description, live current tool, elapsed/total duration, status, last message / transcript path). |
| **Additional Surfaces** | **Activity Inbox (`⌘.`)** (subagent breakdown inside the window's inbox row; `blocked` subagents elevate the window to **Needs You**) + **Pane Header Pill** (compact Liquid Glass chip next to the sandbox badge, visible even when the sidebar is collapsed with `⌃⌘S`). |

```text
▾ nd7-core
    [Claude] nd7-core                   3 ▾ •••
       ├─ Explore · Search auth hooks   12s •••
       ├─ Plan · Draft migration        45s  ✓
       └─ Review · Check tests              ⚠
    [Codex] api-refactor                1 ▾ •••
       └─ code-reviewer                  8s •••
    [Shell] zsh
```

---

## 2. Wire Protocol Schema (`crates/nd7-proto`)

All new wire fields use `#[serde(default, skip_serializing_if = ...)]` and `#[serde(other)]` for forward- and backward-compatibility. Updating the schema requires refreshing `crates/nd7-proto/tests/fixtures/method-shapes-v1.json` via:

```bash
UPDATE_SCHEMA_FIXTURES=1 cargo test -p nd7-proto --test schema_contract
```

### 2.1 `layout.rs` Types

```rust
/// Execution state of an in-process subagent running inside a block.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SubagentStatus {
    Working,
    Blocked,
    Done,
    Error,
    #[default]
    #[serde(other)]
    Unknown,
}

/// Read-only view of one subagent owned by a block during the current turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SubagentView {
    pub id: String,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_name: Option<String>,
    #[serde(default)]
    pub status: SubagentStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_tool: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transcript_path: Option<String>,
    pub started_at_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ended_at_ms: Option<u64>,
    pub updated_at_ms: u64,
}
```

Added to `BlockView`:
```rust
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub subagents: Vec<SubagentView>,
```

### 2.2 `methods.rs` RPC (`block.report_subagent`)

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum SubagentReportAction {
    /// Insert or merge-update a subagent by `subagent_id`.
    Upsert,
    /// Record a short-lived task description hint from parent `PreToolUse`
    /// (`Agent`/`Task`) to enrich the imminent `SubagentStart`.
    Hint,
    /// Remove a single subagent by `subagent_id`.
    Remove,
    /// Clear all subagents on the block (e.g. start of a new user turn).
    Clear,
    /// Mark all currently `working`/`blocked` subagents as `done`
    /// (e.g. parent `Stop` with `fullyIdle: true`).
    CompleteActive,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct BlockReportSubagentParams {
    pub block: BlockId,
    pub action: SubagentReportAction,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub subagent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<SubagentStatus>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_tool: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transcript_path: Option<String>,
}
```

- **RPC method name:** `"block.report_subagent"` → returns `BlockView`.
- **Event emitted:** `"block.subagent_changed"` with payload:
  ```json
  {
    "session": "sess:...",
    "window": "win:...",
    "block": "block:...",
    "active_count": 2,
    "total_count": 3
  }
  ```

---

## 3. Daemon Rules & Security (`crates/aimd`)

- **F4 Isolation (Self-Only)**: Mirrors `block.report_status`:
  - `Principal::Owner` may report for any block.
  - `Principal::Block(caller)` may **only** report when `caller == params.block`.
  - `Principal::ApproveDelegate` is denied.
- **Bounds & Sanitization**:
  - `MAX_SUBAGENTS_PER_BLOCK = 64` (evicts oldest completed entry first when full).
  - `SUBAGENT_HINT_TTL_MS = 15_000` (max 16 queued hints per block).
  - Strip ASCII control chars (keeping `\n` in `last_message`); truncate UTF-8 cleanly: `label` ≤ 128 B, `role` ≤ 64 B, `current_tool` ≤ 96 B, `last_message` ≤ 512 B, `transcript_path` ≤ 512 B.
  - `current_tool` summaries must never include raw shell arguments or secrets (matching `proc_inspect.rs` security rules).
- **Attention Rollup**: If any subagent on a block has `status == Blocked`, `BlockEntry::view()` elevates `BlockView.attention_state` to `AgentAttentionState::Blocked` without mutating the parent block's stored `attention_state` (so unblocking restores the parent's exact state).
- **Zombie Cleanup**:
  - `block.respawn` → clear `subagents` and `pending_subagent_hints`.
  - `block.exited` → clear `subagents` and `pending_subagent_hints`.
  - `poll_foreground_processes` → if foreground returns to an interactive shell prompt (`zsh`/`bash`/`fish`/`sh`/`dash`/`nu`) with no agent ancestor and `!subagents.is_empty()`, clear and emit `block.subagent_changed`.

---

## 4. Per-Agent Hook & Event Matrix

| Agent | Hook Config Updates (`nd7 init`) | Spawn / Hint | Active / Blocked Updates | Completion / Turn Reset |
|---|---|---|---|---|
| **Claude Code** | Add `SubagentStart`, `SubagentStop` to `RECORD_EVENTS` in `src/agent_config.rs` | `PreToolUse` on `Agent`/`Task` → `Hint` (`subagent_type`, `description`); `SubagentStart` → `Upsert(Working)` | Hooks with `agent_id`: `PreToolUse` → `current_tool`; `PermissionRequest` / user-input tool → `Blocked`; `PostToolUse` → `Working` | `SubagentStop` → `Upsert(Done, last_assistant_message)`; parent `UserPromptSubmit` → `Clear`; `SessionEnd` → `Clear` |
| **Codex** | Add `SubagentStart`, `SubagentStop` to `CODEX_RECORD_EVENTS` (already in `CODEX_EVENTS`, trust hashes auto-computed) | `SubagentStart` → `Upsert(Working)` (`agent_id`, `agent_type`) | Inner tool/permission hooks carrying `agent_id` | `SubagentStop` → `Upsert(Done/Error, transcript_summary)`; parent `UserPromptSubmit` → `Clear` |
| **OpenCode** | Update `render_opencode_plugin` (`plugins/nd7.js`) to track `parentID` child sessions | `session.created` with `info.parentID` → synthetic `SubagentStart` (does **not** overwrite parent `SessionStart`) | `tool.execute.before` / `permission.asked` on child `sessionID` attach `agent_id` | Child `session.idle` / `session.deleted` → `SubagentStop` (**fixes bug** where child idle marked parent `Done`); parent idle→busy → `Clear` |
| **Antigravity (`agy`)** | None required (existing `PreToolUse`, `PostToolUse`, `PreInvocation`, `Stop` hooks suffice) | `PreToolUse` on `invoke_subagent` (`Role`, `TypeName`, `Model`) or `swarm(action:"add")` → `Upsert(Working)` | Guard `owner.sock` cwd-fallback so different `conversationId` doesn't overwrite parent `agent_session_id` | `manage_subagents(kill/kill_all)` / `swarm(kill)` → `Done`/`CompleteActive`; parent `Stop(fullyIdle: true)` → `CompleteActive`; parent `PreInvocation(invocationNum == 0)` → `Clear` |
| **Gemini CLI** | None required (existing `BeforeAgent`, `AfterAgent`, `BeforeTool`, `AfterTool`) | `BeforeAgent` with `agentName` or `BeforeTool` on delegate tools → `Upsert(Working)` | `BeforeTool` / `AfterTool` updates | `AfterAgent` with `agentName` → `Upsert(Done, promptResponse)`; parent `BeforeAgent` → `Clear` |

---

## 5. macOS App Design (`apps/macos-shell`)

### `Nd7CoreModel`
- **`Block.swift`**: Add `SubagentStatus` enum, `BlockSubagent` struct, and `public var subagents: [BlockSubagent] = []` on `Block`.
- **`Workspace.swift`**: Computed helpers on `Window`: `allSubagents`, `activeSubagentCount`, `hasBlockedSubagent`.
- **`Nd7dWire.swift`**: `Nd7dSubagentView` decoding on `Nd7dBlockView.subagents`.
- **`Nd7dBackend.swift`**: Handle `"block.subagent_changed"` event via `refreshSessionAsync`.

### `Nd7Shell`
- **`SubagentInspectorView.swift` [NEW]**:
  - `SubagentStatusBadge`: Animated `•••` (`working`), orange `exclamationmark.circle.fill` (`blocked`), green `checkmark.circle.fill` (`done`), red `xmark.circle.fill` (`error`).
  - `SubagentInspectorPopover`: Role/agent badge, status pill, live elapsed duration, full description, live `current_tool`, scrollable `lastMessage`, `Focus Pane` + `Reveal Transcript` actions.
  - `PaneSubagentListPopover`: Compact pane-level list opened from the Pane Header pill.
- **`SidebarDragSupport.swift`**:
  - Extend `SidebarFlatRow` with `.subagent(...)` and `.subagentOverflow(...)`.
  - Pure `visibleSubagents(for:isCollapsed:isOverflowExpanded:maxInline:4)` helper.
  - Collapse a window's subagents while that window is being dragged; skip subagent rows during drag hit-testing.
- **`SidebarView.swift`**:
  - `SidebarUIState`: `collapsedSubagentWindowIDs`, `expandedSubagentOverflowWindowIDs`, `inspectedSubagent`.
  - `WindowRow`: Compact disclosure count pill (`3 ▾` / `3 ▸`) when `!window.allSubagents.isEmpty`.
  - `SubagentRow` (~22pt compact row with `├─`/`└─` tree connector, live timer, status glyph, click → focus parent window/block + open `.popover`).
  - Sidebar filter (`⌥⌘F`) matches subagent `role` and `label`.
  - Activity Inbox (`⌘.`): Include `subagents` on `ActivityInboxEntry`, elevate `blocked` → `Needs You` and `working` → `Working`, render compact subagent breakdown inside `ActivityInboxRow`.
- **`PaneHeaderView.swift` & `PaneLayoutView.swift`**:
  - Add `subagentGlass` (`NSGlassEffectView` pill with `arrow.triangle.branch` + count) immediately left of `badgeGlass` (sandbox badge); hidden when empty; click opens `NSPopover` with `PaneSubagentListPopover`.
- **`MainWindowController.swift`**:
  - Wire `selectBlock: (WindowID, BlockID) -> Void` into `SidebarView`.

---

## 6. Future Extensions / Ideas Parked for Later

- **PTY-backed child blocks (`Block.creator`)**: Optionally nest real child windows/panes spawned via `aim spawn` / `aim split` under their creator window (e.g. Claude Agent Teams running in pane mode).
- **Live transcript tailing drawer**: Optional side-drawer or split preview tailing `agent_transcript_path` (JSONL) in real time for long-running subagents.
- **CLI & JSON ergonomics**: `aim ls --json` automatically exposes `subagents` via `BlockView`; optionally add `aim ls --subagents` human-readable tree output.
- **Per-subagent notifications**: Optional desktop notification when an individual long-running (>60s) background subagent finishes or blocks on permission.
