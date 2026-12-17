//! In-memory multiplexer state machine: sessions -> windows -> split trees ->
//! blocks, F4 capability grants, creator ownership, and audit log integration.

use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    io,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
};

use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use nd7_proto::{
    control::{ErrorCode, EventFrame, RpcError},
    id::{BlockId, DelegateId, SessionId, SplitId, WindowId, validate_label},
    layout::{
        AgentAttentionState, BlockView, FocusDirection, LayoutNode, SessionSummary, SessionView,
        WindowView,
    },
    methods::{
        BlockCaptureParams, BlockCaptureResult, BlockCloseResult, BlockInputParams,
        BlockInputResult, BlockReportStatusParams, BlockRespawnParams, BlockSetLabelParams,
        Capability, GrantEntry, GrantListParams, GrantListResult, GrantModifyParams,
        GrantRemoveResult, InputPart, PrincipalInfo, SandboxPolicySpec, SessionCloseWindowResult,
        SessionCreateParams, SessionCreateResult, SessionListResult, SessionNewSplitParams,
        SessionNewSplitResult, SessionNewWindowParams, SessionNewWindowResult,
        SessionReorderParams, SessionResizePaneParams, SessionSetLabelParams,
        SessionSwapBlocksParams, SessionZoomBlockParams, WindowMoveParams, WindowMoveResult,
        WindowSetLabelParams,
    },
};
use rand_core::{OsRng, RngCore};
use serde_json::json;
use tokio::sync::{broadcast, watch};

use crate::{
    audit::AuditLog,
    peer::ProcessIdentity,
    permissions::{
        ConsumedOnceBlockGrant, PermissionStore, now_ms, remove_pid_marker, write_pid_marker,
    },
    proc_inspect::{ForegroundSnapshot, inspect_process_launch},
    pty::{
        BlockRuntime, DEFAULT_COLS, DEFAULT_ROWS, ExitState, MAX_COLS, MAX_ROWS,
        MAX_TERMINAL_CELLS, SpawnSpec, clamp_terminal_dims,
    },
    remote::{RemoteHub, quic::QuicServerManager},
    snapshot::{
        PersistedBlock, PersistedSession, PersistedState, PersistedWindow, RestorePolicy,
        SNAPSHOT_SCHEMA_VERSION, SaveStats, SnapshotStore, agent_prints_resume_on_ctrl_c,
        agent_resume_spec, build_agent_resume_argv_with_home, build_live_agent_respawn_argv,
        extract_resume_session_id_from_output, filter_safe_env, resolve_agent_binary,
        sanitize_persisted_state,
    },
    tree,
};

/// Resource limits (F1 defaults).
pub const MAX_SESSIONS: usize = 64;
pub const MAX_WINDOWS_PER_SESSION: usize = 64;
pub const MAX_BLOCKS_PER_WINDOW: usize = 64;
/// Global live block cap across all sessions.
pub const MAX_TOTAL_BLOCKS: usize = 512;
/// Maximum byte length returned by `block.capture` (keeps JSON-RPC envelope
/// safely below `MAX_CONTROL_FRAME_BYTES`).
pub const MAX_CAPTURE_BYTES: usize = 12 * 1024 * 1024;

const EVENT_CHANNEL_CAP: usize = 1024;

/// Authenticated caller principal.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Principal {
    Owner,
    Block(BlockId),
    ApproveDelegate(DelegateId),
}

impl Principal {
    pub fn to_info(self) -> PrincipalInfo {
        match self {
            Principal::Owner => PrincipalInfo::Owner,
            Principal::Block(block_id) => PrincipalInfo::Block { block_id },
            Principal::ApproveDelegate(delegate_id) => {
                PrincipalInfo::ApproveDelegate { delegate_id }
            }
        }
    }
}

struct BlockEntry {
    id: BlockId,
    label: Option<String>,
    creator: Option<BlockId>,
    /// 256-bit cryptographically random hex token; kept in memory only, never serialized.
    token: String,
    runtime: Arc<BlockRuntime>,
    /// Original owner-supplied sandbox policy overrides (persisted for session restore).
    sandbox_policy: Option<SandboxPolicySpec>,
    /// True only when the owner explicitly created/respawned this block with `--no-sandbox`.
    explicit_no_sandbox: bool,
    /// Allowlisted non-secret launcher env vars (e.g. `CLAUDE_CONFIG_DIR`) for restore.
    safe_env: BTreeMap<String, String>,
    attention_state: AgentAttentionState,
    agent_name: Option<String>,
    agent_session_id: Option<String>,
    state_change_seq: u64,
    completion_seq: u64,
}

impl BlockEntry {
    fn view(&self) -> BlockView {
        let (cols, rows) = self.runtime.dims();
        let exit = self.runtime.exit_state();
        let fg = self.runtime.foreground_snapshot();
        BlockView {
            id: self.id,
            label: self.label.clone(),
            cwd: fg
                .foreground
                .as_ref()
                .and_then(|p| p.cwd.clone())
                .unwrap_or_else(|| self.runtime.cwd.to_string_lossy().into_owned()),
            argv: self.runtime.argv.clone(),
            pid: Some(self.runtime.pid()),
            alive: !exit.exited,
            exit_code: exit.exit_code,
            sandboxed: self.runtime.sandboxed,
            cols,
            rows,
            title: self.runtime.title(),
            creator: self.creator,
            attention_state: self.attention_state,
            agent_name: self.agent_name.clone(),
            agent_session_id: self.agent_session_id.clone(),
            state_change_seq: self.state_change_seq,
            completion_seq: self.completion_seq,
            foreground_process: fg.foreground,
            process_ancestors: fg.ancestors,
        }
    }
}

struct WindowEntry {
    id: WindowId,
    label: Option<String>,
    layout: LayoutNode,
    focused_block: BlockId,
    zoomed_block: Option<BlockId>,
    blocks: HashMap<BlockId, BlockEntry>,
}

impl WindowEntry {
    fn view(&self, index: usize) -> WindowView {
        let ordered_ids = tree::leaf_ids(&self.layout);
        let blocks: Vec<BlockView> = ordered_ids
            .into_iter()
            .filter_map(|id| self.blocks.get(&id).map(BlockEntry::view))
            .collect();
        let attention_state = AgentAttentionState::rollup(blocks.iter().map(|b| b.attention_state));
        let completion_seq = blocks.iter().map(|b| b.completion_seq).max().unwrap_or(0);
        WindowView {
            id: self.id,
            label: self.label.clone(),
            index,
            layout: self.layout.clone(),
            focused_block: self.focused_block,
            zoomed_block: self.zoomed_block,
            attention_state,
            completion_seq,
            blocks,
        }
    }
}

struct SessionEntry {
    id: SessionId,
    label: Option<String>,
    revision: u64,
    active_window: WindowId,
    windows: Vec<WindowEntry>,
}

impl SessionEntry {
    fn view(&self) -> SessionView {
        let windows: Vec<WindowView> = self
            .windows
            .iter()
            .enumerate()
            .map(|(i, w)| w.view(i))
            .collect();
        let attention_state =
            AgentAttentionState::rollup(windows.iter().map(|w| w.attention_state));
        let completion_seq = windows.iter().map(|w| w.completion_seq).max().unwrap_or(0);
        SessionView {
            id: self.id,
            label: self.label.clone(),
            revision: self.revision,
            active_window: self.active_window,
            attention_state,
            completion_seq,
            windows,
        }
    }

    fn summary(&self) -> SessionSummary {
        let block_count = self.windows.iter().map(|w| w.blocks.len()).sum();
        let attention_state = AgentAttentionState::rollup(
            self.windows
                .iter()
                .flat_map(|w| w.blocks.values().map(|b| b.attention_state)),
        );
        let completion_seq = self
            .windows
            .iter()
            .flat_map(|w| w.blocks.values().map(|b| b.completion_seq))
            .max()
            .unwrap_or(0);
        SessionSummary {
            id: self.id,
            label: self.label.clone(),
            revision: self.revision,
            window_count: self.windows.len(),
            block_count,
            attention_state,
            completion_seq,
        }
    }

    fn contains_block(&self, block_id: BlockId) -> bool {
        self.windows
            .iter()
            .any(|w| w.blocks.contains_key(&block_id))
    }

    fn all_block_ids(&self) -> Vec<BlockId> {
        let mut ids = Vec::new();
        for w in &self.windows {
            ids.extend(w.blocks.keys().copied());
        }
        ids
    }
}

/// Shared daemon state synchronized across control and data connections.
pub struct ServerState {
    pub home: PathBuf,
    pub run_dir: PathBuf,
    pub state_dir: PathBuf,
    pub owner_sock: PathBuf,
    pub block_sock: PathBuf,
    pub nd7_bin: PathBuf,
    pub nd7_exec_bin: Option<PathBuf>,
    pub audit: Arc<AuditLog>,
    pub remote_hub: Arc<RemoteHub>,
    pub quic_server: Arc<QuicServerManager>,
    snapshot_store: SnapshotStore,
    restore_policy: Mutex<RestorePolicy>,
    snapshot_dirty_gen: AtomicU64,
    discard_snapshot_on_stop: AtomicBool,
    saved_vt_seqs: Mutex<HashMap<BlockId, u64>>,
    /// Serializes all off-lock `policy.sb` / `once` / block policy directory I/O.
    /// Strict lock order: ALWAYS acquire `policy_io_lock` BEFORE `inner` (never `inner -> policy_io_lock`).
    pub(crate) policy_io_lock: Mutex<()>,
    pub(crate) inner: Mutex<InnerState>,
    next_seq: AtomicU64,
    next_runtime_gen: AtomicU64,
    event_tx: broadcast::Sender<EventFrame>,
    shutdown_tx: watch::Sender<bool>,
}

/// Summary returned by [`ServerState::restore_from_snapshot`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RestoreSummary {
    pub sessions: usize,
    pub windows: usize,
    pub blocks: usize,
    pub resumed_agents: usize,
}

#[derive(Default)]
pub(crate) struct InnerState {
    sessions: Vec<SessionEntry>,
    /// Fast token -> (BlockId, ProcessIdentity) lookup for `aimd.sock` authentication.
    tokens: HashMap<String, (BlockId, ProcessIdentity)>,
    /// Creator lineage (`child -> creator`), retained so transitive creator checks work
    /// even if an intermediate block closes.
    creators: HashMap<BlockId, Option<BlockId>>,
    /// Explicit owner-issued grants keyed by `(target_block, grantee_block)`.
    pub(crate) grants: BTreeMap<(BlockId, BlockId), BTreeSet<Capability>>,
    /// F6 interactive permission requests, TTL/once grants, and approve delegate tokens.
    pub(crate) permissions: PermissionStore,
}

impl InnerState {
    pub(crate) fn block_exists(&self, block_id: BlockId) -> bool {
        self.sessions.iter().any(|s| s.contains_block(block_id))
    }

    pub(crate) fn find_block_meta(
        &self,
        block_id: BlockId,
    ) -> Option<(SessionId, Option<String>, PathBuf)> {
        for s in &self.sessions {
            for w in &s.windows {
                if let Some(b) = w.blocks.get(&block_id) {
                    return Some((s.id, s.label.clone(), b.runtime.cwd.clone()));
                }
            }
        }
        None
    }

    fn find_block_sandbox_policy(&self, block_id: BlockId) -> Option<SandboxPolicySpec> {
        for s in &self.sessions {
            for w in &s.windows {
                if let Some(b) = w.blocks.get(&block_id) {
                    return b.sandbox_policy.clone();
                }
            }
        }
        None
    }

    fn has_capability(&self, principal: Principal, target: BlockId, cap: Capability) -> bool {
        match principal {
            Principal::Owner => true,
            Principal::ApproveDelegate(_) => false,
            Principal::Block(caller) => {
                if caller == target || is_creator_ancestor(&self.creators, caller, target) {
                    return true;
                }
                if self
                    .grants
                    .get(&(target, caller))
                    .is_some_and(|caps| caps.contains(&cap))
                {
                    return true;
                }
                self.permissions
                    .has_timed_block_cap(target, caller, cap, now_ms())
            }
        }
    }

    fn require_capability(
        &self,
        principal: Principal,
        target: BlockId,
        cap: Capability,
    ) -> Result<(), RpcError> {
        if self.has_capability(principal, target, cap) {
            Ok(())
        } else {
            Err(RpcError::new(
                ErrorCode::PermissionDenied,
                format!("principal lacks `{cap}` capability on {target}"),
            ))
        }
    }

    /// Checks capability, atomically consuming a matching unexpired `once`
    /// `block_access` grant if the caller does not already hold a permanent or
    /// TTL grant.
    fn require_and_consume_capability(
        &mut self,
        principal: Principal,
        target: BlockId,
        cap: Capability,
    ) -> Result<Option<ConsumedOnceBlockGrant>, RpcError> {
        if self.has_capability(principal, target, cap) {
            return Ok(None);
        }
        if let Principal::Block(caller) = principal
            && let Some(consumed) =
                self.permissions
                    .consume_once_block_cap(target, caller, cap, now_ms())
        {
            return Ok(Some(consumed));
        }
        Err(RpcError::new(
            ErrorCode::PermissionDenied,
            format!("principal lacks `{cap}` capability on {target}"),
        ))
    }

    /// Structural session read (`session.list`, `session.view`, `session.attach`):
    /// allowed for the owner, for a block's own session, or for any session
    /// containing a block the caller holds `Read` (including an unclaimed `once`
    /// grant, peeked without consuming so target resolution does not burn it).
    fn has_structural_read(&self, principal: Principal, session: &SessionEntry) -> bool {
        match principal {
            Principal::Owner => true,
            Principal::ApproveDelegate(_) => false,
            Principal::Block(caller) => {
                let now = now_ms();
                session.contains_block(caller)
                    || session.windows.iter().any(|w| {
                        w.blocks.keys().any(|&bid| {
                            self.has_capability(principal, bid, Capability::Read)
                                || self.permissions.has_once_block_cap(
                                    bid,
                                    caller,
                                    Capability::Read,
                                    now,
                                )
                        })
                    })
            }
        }
    }

    fn cleanup_grants_for_blocks(&mut self, removed: &[BlockId]) {
        if removed.is_empty() {
            return;
        }
        self.grants
            .retain(|(target, grantee), _| !removed.contains(target) && !removed.contains(grantee));
    }

    fn total_blocks(&self) -> usize {
        self.sessions
            .iter()
            .flat_map(|s| s.windows.iter())
            .map(|w| w.blocks.len())
            .sum()
    }

    /// Prunes entries from `self.creators` that are no longer reachable as any
    /// live block or as an ancestor of any live block, keeping transitive
    /// creator ancestry intact while preventing unbounded map growth.
    fn prune_dead_creators(&mut self) {
        let mut reachable: HashSet<BlockId> = HashSet::new();
        for s in &self.sessions {
            for w in &s.windows {
                for &bid in w.blocks.keys() {
                    let mut cur = bid;
                    for _ in 0..256 {
                        if !reachable.insert(cur) {
                            break;
                        }
                        match self.creators.get(&cur) {
                            Some(Some(parent)) if *parent != cur => cur = *parent,
                            _ => break,
                        }
                    }
                }
            }
        }
        self.creators.retain(|bid, _| reachable.contains(bid));
    }

    #[cfg(test)]
    pub(crate) fn drop_sessions_for_test(&mut self) {
        self.sessions.clear();
    }
}

fn is_creator_ancestor(
    creators: &HashMap<BlockId, Option<BlockId>>,
    candidate_ancestor: BlockId,
    target: BlockId,
) -> bool {
    let mut cur = target;
    for _ in 0..256 {
        let Some(Some(parent)) = creators.get(&cur) else {
            return false;
        };
        if *parent == candidate_ancestor {
            return true;
        }
        if *parent == cur {
            return false;
        }
        cur = *parent;
    }
    false
}

struct SpawnOpts {
    block_id: BlockId,
    creator: Option<BlockId>,
    argv: Option<Vec<String>>,
    raw_argv_override: Option<Vec<String>>,
    cwd: Option<String>,
    cols: Option<u16>,
    rows: Option<u16>,
    no_sandbox: bool,
    sandbox_policy: Option<nd7_proto::methods::SandboxPolicySpec>,
    env: BTreeMap<String, String>,
    token: String,
    initial_vt: Option<Vec<u8>>,
}

fn is_plain_shell_name(name: &str) -> bool {
    let base = Path::new(name)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(name)
        .trim_start_matches('-')
        .to_ascii_lowercase();
    matches!(
        base.as_str(),
        "sh" | "bash" | "zsh" | "fish" | "csh" | "tcsh" | "ksh" | "dash" | "nu" | "nushell"
    )
}

fn detect_agent_name_from_proc(info: &nd7_proto::layout::ProcessInfo) -> Option<&'static str> {
    let candidates = [
        info.invoked_path.as_deref(),
        info.script.as_deref(),
        info.argv0.as_deref(),
        info.path.as_deref(),
        Some(info.name.as_str()),
    ];
    for raw in candidates.into_iter().flatten() {
        let lower = Path::new(raw)
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or(raw)
            .to_ascii_lowercase();
        if lower == "claude" || lower.starts_with("claude-") {
            return Some("claude");
        }
        if lower == "codex" || lower.starts_with("codex-") || lower == "codex.js" {
            return Some("codex");
        }
        if lower == "gemini" || lower == "gemini.js" {
            return Some("gemini");
        }
        if lower == "opencode" {
            return Some("opencode");
        }
        if lower == "agy" || lower == "antigravity" {
            return Some("antigravity");
        }
    }
    None
}

/// Identifies the live coding agent process `(agent_name, pid)` in a block's
/// foreground process chain — works both when `nd7 init` hooks reported
/// `prev_agent_name` and when the user started an agent (`claude`, `claudep`,
/// `codex`, `opencode`, `agy`, `gemini`) with no hooks installed.
fn detect_live_agent_process(
    prev_agent_name: Option<&str>,
    raw_argv: &[String],
    fg: &ForegroundSnapshot,
) -> Option<(String, u32)> {
    let mut chain: Vec<&nd7_proto::layout::ProcessInfo> = Vec::new();
    if let Some(ref f) = fg.foreground {
        chain.push(f);
    }
    for anc in &fg.ancestors {
        chain.push(anc);
    }

    // 1. Prefer an exact agent process match in the live foreground chain
    //    (even if a child tool like `sleep`/`grep` is momentarily at the leaf).
    for info in &chain {
        if let Some(detected) = detect_agent_name_from_proc(info) {
            return Some((detected.to_owned(), info.pid));
        }
    }

    // 2. If hooks already identified a supported coding agent and a non-shell
    //    foreground process is running (e.g. a versioned binary like `2.1.351`
    //    or `node cli.js`), pick the live foreground process (or direct ancestor).
    if let Some(agent) = prev_agent_name
        && agent_resume_spec(agent).is_some()
        && is_agent_active_for_resume(agent, raw_argv, fg)
    {
        // Prefer the topmost non-shell ancestor under the login shell (the
        // agent itself rather than a transient subprocess it spawned).
        for info in chain.iter().rev() {
            if !is_plain_shell_name(&info.name) {
                return Some((agent.to_owned(), info.pid));
            }
        }
        if let Some(ref f) = fg.foreground {
            return Some((agent.to_owned(), f.pid));
        }
    }

    None
}

fn is_agent_active_for_resume(
    agent_name: &str,
    raw_argv: &[String],
    fg: &ForegroundSnapshot,
) -> bool {
    if agent_name.trim().is_empty() {
        return false;
    }
    if raw_argv
        .first()
        .is_some_and(|bin| nd7_core::agent_config::agent_of(bin).is_some())
    {
        return true;
    }
    if let Some(ref proc_info) = fg.foreground {
        if !is_plain_shell_name(&proc_info.name) {
            return true;
        }
    }
    fg.ancestors
        .iter()
        .any(|anc| nd7_core::agent_config::agent_of(&anc.name).is_some())
}

fn expand_tilde(raw: &str, home: &Path) -> PathBuf {
    if raw == "~" {
        return home.to_path_buf();
    }
    if let Some(rest) = raw.strip_prefix("~/") {
        return home.join(rest);
    }
    PathBuf::from(raw)
}

fn is_safe_policy_path(raw: &str) -> bool {
    !raw.contains('\0') && !raw.chars().any(|c| c.is_control())
}

fn validate_sandbox_policy_paths(policy: &Option<SandboxPolicySpec>) -> Result<(), RpcError> {
    let Some(spec) = policy else {
        return Ok(());
    };
    for p in spec
        .allow_write_paths
        .iter()
        .chain(spec.deny_write_paths.iter())
    {
        if !is_safe_policy_path(p) {
            return Err(RpcError::new(
                ErrorCode::InvalidParams,
                "sandbox_policy paths must not contain NUL or control characters",
            ));
        }
    }
    Ok(())
}

fn sanitize_sandbox_policy_spec(spec: SandboxPolicySpec) -> SandboxPolicySpec {
    SandboxPolicySpec {
        allow_write_paths: spec
            .allow_write_paths
            .into_iter()
            .filter(|p| is_safe_policy_path(p))
            .collect(),
        deny_write_paths: spec
            .deny_write_paths
            .into_iter()
            .filter(|p| is_safe_policy_path(p))
            .collect(),
        allow_network: spec.allow_network,
        allow_keychain: spec.allow_keychain,
        allow_ssh_agent: spec.allow_ssh_agent,
    }
}

/// Monotonically intersects/tightens `base` with `requested` so a sandboxed
/// block spawning or respawning a child can never widen network, keychain,
/// ssh-agent, or write access beyond its own effective policy.
pub(crate) fn tighten_sandbox_policy(
    base: Option<SandboxPolicySpec>,
    requested: Option<SandboxPolicySpec>,
    home: &Path,
) -> Option<SandboxPolicySpec> {
    match (base, requested) {
        (None, None) => None,
        (Some(b), None) => Some(sanitize_sandbox_policy_spec(b)),
        (base_opt, Some(req)) => {
            let b = base_opt.map(sanitize_sandbox_policy_spec).unwrap_or_default();
            let req = sanitize_sandbox_policy_spec(req);
            let allow_network =
                Some(b.allow_network.unwrap_or(true) && req.allow_network.unwrap_or(true));
            let allow_keychain =
                Some(b.allow_keychain.unwrap_or(true) && req.allow_keychain.unwrap_or(true));
            let allow_ssh_agent =
                Some(b.allow_ssh_agent.unwrap_or(true) && req.allow_ssh_agent.unwrap_or(true));

            let mut deny_seen = BTreeSet::new();
            let mut deny_write_paths = Vec::new();
            for p in b.deny_write_paths.into_iter().chain(req.deny_write_paths) {
                let trimmed = p.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let canon = nd7_core::policy::canonical_or_join(&expand_tilde(trimmed, home));
                if deny_seen.insert(canon.clone()) {
                    deny_write_paths.push(canon.to_string_lossy().into_owned());
                }
            }

            let base_allowed: Vec<PathBuf> = b
                .allow_write_paths
                .iter()
                .map(|p| p.trim())
                .filter(|p| !p.is_empty())
                .map(|p| nd7_core::policy::canonical_or_join(&expand_tilde(p, home)))
                .collect();
            let mut allow_seen = BTreeSet::new();
            let mut allow_write_paths = Vec::new();
            for p in &req.allow_write_paths {
                let trimmed = p.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let canon = nd7_core::policy::canonical_or_join(&expand_tilde(trimmed, home));
                if base_allowed.iter().any(|allowed| canon.starts_with(allowed))
                    && allow_seen.insert(canon.clone())
                {
                    allow_write_paths.push(canon.to_string_lossy().into_owned());
                }
            }

            Some(SandboxPolicySpec {
                allow_write_paths,
                deny_write_paths,
                allow_network,
                allow_keychain,
                allow_ssh_agent,
            })
        }
    }
}

fn validate_terminal_dims(cols: Option<u16>, rows: Option<u16>) -> Result<(), RpcError> {
    if let Some(c) = cols
        && c > MAX_COLS
    {
        return Err(RpcError::new(
            ErrorCode::InvalidParams,
            format!("cols {c} exceeds maximum allowed width ({MAX_COLS})"),
        ));
    }
    if let Some(r) = rows
        && r > MAX_ROWS
    {
        return Err(RpcError::new(
            ErrorCode::InvalidParams,
            format!("rows {r} exceeds maximum allowed height ({MAX_ROWS})"),
        ));
    }
    let eff_cols = cols.unwrap_or(DEFAULT_COLS).max(1);
    let eff_rows = rows.unwrap_or(DEFAULT_ROWS).max(1);
    if u32::from(eff_cols).saturating_mul(u32::from(eff_rows)) > MAX_TERMINAL_CELLS {
        return Err(RpcError::new(
            ErrorCode::InvalidParams,
            format!(
                "terminal grid {eff_cols}x{eff_rows} exceeds maximum allowed cells ({MAX_TERMINAL_CELLS})"
            ),
        ));
    }
    Ok(())
}

fn resolve_sandbox_overrides(
    spec: Option<nd7_proto::methods::SandboxPolicySpec>,
    home: &Path,
) -> nd7_core::policy::SandboxPolicyOverrides {
    let Some(spec) = spec else {
        return nd7_core::policy::SandboxPolicyOverrides::default();
    };
    nd7_core::policy::SandboxPolicyOverrides {
        allow_write_paths: spec
            .allow_write_paths
            .iter()
            .filter(|p| is_safe_policy_path(p))
            .map(|p| p.trim())
            .filter(|p| !p.is_empty())
            .map(|p| nd7_core::policy::canonical_or_join(&expand_tilde(p, home)))
            .collect(),
        deny_write_paths: spec
            .deny_write_paths
            .iter()
            .filter(|p| is_safe_policy_path(p))
            .map(|p| p.trim())
            .filter(|p| !p.is_empty())
            .map(|p| nd7_core::policy::canonical_or_join(&expand_tilde(p, home)))
            .collect(),
        allow_network: spec.allow_network.unwrap_or(true),
        allow_keychain: spec.allow_keychain.unwrap_or(true),
        allow_ssh_agent: spec.allow_ssh_agent.unwrap_or(true),
    }
}

fn check_sandbox_policy(
    principal: Principal,
    policy: &Option<nd7_proto::methods::SandboxPolicySpec>,
) -> Result<(), RpcError> {
    if matches!(principal, Principal::ApproveDelegate(_)) {
        return Err(RpcError::new(
            ErrorCode::PermissionDenied,
            "approve delegate cannot specify sandbox_policy",
        ));
    }
    validate_sandbox_policy_paths(policy)
}

impl ServerState {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        home: PathBuf,
        run_dir: PathBuf,
        state_dir: PathBuf,
        owner_sock: PathBuf,
        block_sock: PathBuf,
        nd7_bin: PathBuf,
        nd7_exec_bin: Option<PathBuf>,
        audit: Arc<AuditLog>,
    ) -> Arc<Self> {
        let (event_tx, _) = broadcast::channel(EVENT_CHANNEL_CAP);
        let (shutdown_tx, _) = watch::channel(false);
        let remote_hub = RemoteHub::new(home.clone());
        let quic_server = Arc::new(QuicServerManager::new());
        let snapshot_store = SnapshotStore::for_run_dir(&state_dir, &run_dir);
        Arc::new(Self {
            home,
            run_dir,
            state_dir,
            owner_sock,
            block_sock,
            nd7_bin,
            nd7_exec_bin,
            audit,
            remote_hub,
            quic_server,
            snapshot_store,
            restore_policy: Mutex::new(RestorePolicy::default()),
            snapshot_dirty_gen: AtomicU64::new(0),
            discard_snapshot_on_stop: AtomicBool::new(false),
            saved_vt_seqs: Mutex::new(HashMap::new()),
            policy_io_lock: Mutex::new(()),
            inner: Mutex::new(InnerState::default()),
            next_seq: AtomicU64::new(1),
            next_runtime_gen: AtomicU64::new(1),
            event_tx,
            shutdown_tx,
        })
    }

    pub fn restore_policy(&self) -> RestorePolicy {
        *self.restore_policy.lock().expect("restore_policy poisoned")
    }

    pub fn set_restore_policy(&self, policy: RestorePolicy) {
        *self.restore_policy.lock().expect("restore_policy poisoned") = policy;
    }

    pub fn snapshot_dirty_gen(&self) -> u64 {
        self.snapshot_dirty_gen.load(Ordering::Relaxed)
    }

    pub fn mark_snapshot_dirty(&self) {
        self.snapshot_dirty_gen.fetch_add(1, Ordering::Relaxed);
    }

    pub fn set_discard_snapshot_on_stop(&self, discard: bool) {
        self.discard_snapshot_on_stop
            .store(discard, Ordering::Relaxed);
    }

    pub fn should_discard_snapshot_on_stop(&self) -> bool {
        self.discard_snapshot_on_stop.load(Ordering::Relaxed)
    }

    pub fn discard_snapshot(&self) -> io::Result<()> {
        self.saved_vt_seqs
            .lock()
            .expect("saved_vt_seqs poisoned")
            .clear();
        self.snapshot_store.discard()
    }

    /// Captures and atomically writes the current multiplexer state (and, when
    /// `include_vt` is true and enabled by policy, any dirty block VT scrollbacks).
    pub fn save_snapshot_now(
        &self,
        include_vt: bool,
        clean_shutdown: bool,
    ) -> io::Result<SaveStats> {
        let policy = self.restore_policy();
        let want_vt = include_vt && policy.restore_scrollback;

        // Collect runtime Arcs & metadata under the state lock without doing disk I/O.
        let mut sessions_out = Vec::new();
        let mut block_runtimes: Vec<(BlockId, Arc<BlockRuntime>)> = Vec::new();
        {
            let inner = self.inner.lock().expect("state lock poisoned");
            for s in &inner.sessions {
                let mut windows_out = Vec::with_capacity(s.windows.len());
                for w in &s.windows {
                    let ordered = tree::leaf_ids(&w.layout);
                    let mut blocks_out = Vec::with_capacity(ordered.len());
                    for bid in ordered {
                        let Some(b) = w.blocks.get(&bid) else {
                            continue;
                        };
                        let (cols, rows) = b.runtime.dims();
                        let fg = b.runtime.foreground_snapshot();
                        let cwd = fg
                            .foreground
                            .as_ref()
                            .and_then(|p| p.cwd.clone())
                            .filter(|c| !c.is_empty())
                            .unwrap_or_else(|| b.runtime.cwd.to_string_lossy().into_owned());
                        block_runtimes.push((b.id, Arc::clone(&b.runtime)));
                        blocks_out.push(PersistedBlock {
                            id: b.id,
                            label: b.label.clone(),
                            title: b.runtime.title(),
                            cwd,
                            cols,
                            rows,
                            sandboxed: b.runtime.sandboxed,
                            explicit_no_sandbox: Some(b.explicit_no_sandbox),
                            sandbox_policy: b.sandbox_policy.clone(),
                            safe_env: b.safe_env.clone(),
                            agent_name: b.agent_name.clone(),
                            agent_session_id: b.agent_session_id.clone(),
                            has_vt: policy.restore_scrollback,
                        });
                    }
                    windows_out.push(PersistedWindow {
                        id: w.id,
                        label: w.label.clone(),
                        layout: w.layout.clone(),
                        focused_block: w.focused_block,
                        zoomed_block: w.zoomed_block,
                        blocks: blocks_out,
                    });
                }
                sessions_out.push(PersistedSession {
                    id: s.id,
                    label: s.label.clone(),
                    active_window: s.active_window,
                    windows: windows_out,
                });
            }
        }

        // Export VT only for blocks whose output_seq advanced (or whose .vt.zst does not exist yet).
        let mut vt_updates: Vec<(BlockId, Vec<u8>)> = Vec::new();
        let mut new_seqs: Vec<(BlockId, u64)> = Vec::new();
        if want_vt {
            let prev_seqs = self
                .saved_vt_seqs
                .lock()
                .expect("saved_vt_seqs poisoned")
                .clone();
            for (bid, rt) in &block_runtimes {
                let cur_seq = rt.output_seq();
                let already_saved = prev_seqs.get(bid).copied() == Some(cur_seq)
                    && self.snapshot_store.vt_path(*bid).exists();
                if !already_saved {
                    let (raw_vt, seq) = rt.export_primary_vt_for_snapshot();
                    vt_updates.push((*bid, raw_vt));
                    new_seqs.push((*bid, seq));
                }
            }
        }

        let persisted = PersistedState {
            version: SNAPSHOT_SCHEMA_VERSION,
            saved_at_ms: now_ms(),
            daemon_version: env!("CARGO_PKG_VERSION").to_owned(),
            clean_shutdown,
            sessions: sessions_out,
        };

        let stats = self.snapshot_store.save(&persisted, &vt_updates)?;

        // Update tracked saved VT sequence watermarks & prune closed blocks.
        if want_vt {
            let live_ids: BTreeSet<BlockId> = block_runtimes.iter().map(|(id, _)| *id).collect();
            let mut guard = self.saved_vt_seqs.lock().expect("saved_vt_seqs poisoned");
            guard.retain(|id, _| live_ids.contains(id));
            for (bid, seq) in new_seqs {
                guard.insert(bid, seq);
            }
        }

        Ok(stats)
    }

    /// Returns `true` if any live block has produced PTY output since its last VT checkpoint.
    pub fn has_dirty_vt(&self) -> bool {
        if !self.restore_policy().restore_scrollback {
            return false;
        }
        let prev_seqs = self
            .saved_vt_seqs
            .lock()
            .expect("saved_vt_seqs poisoned")
            .clone();
        let inner = self.inner.lock().expect("state lock poisoned");
        for s in &inner.sessions {
            for w in &s.windows {
                for b in w.blocks.values() {
                    let cur = b.runtime.output_seq();
                    if cur > 0 && prev_seqs.get(&b.id).copied() != Some(cur) {
                        return true;
                    }
                }
            }
        }
        false
    }

    /// Restores sessions, windows, split layouts, working directories, scrollback
    /// history, Seatbelt sandboxes, and supported coding agents from the persisted
    /// snapshot for this `(state_dir, run_dir)` instance.
    pub fn restore_from_snapshot(self: &Arc<Self>) -> RestoreSummary {
        let policy = self.restore_policy();
        if !policy.restore {
            return RestoreSummary::default();
        }
        let Some(raw_persisted) = self.snapshot_store.load() else {
            return RestoreSummary::default();
        };

        // Pre-validate and sanitize structure, split ratios, global ID uniqueness,
        // terminal dimensions, ghost blocks, and global caps before spawning anything.
        let persisted = sanitize_persisted_state(
            raw_persisted,
            MAX_SESSIONS,
            MAX_WINDOWS_PER_SESSION,
            MAX_BLOCKS_PER_WINDOW,
            MAX_TOTAL_BLOCKS,
        );

        let path_env = std::env::var("PATH").ok();
        let mut summary = RestoreSummary::default();
        let mut restored_sessions: Vec<SessionEntry> = Vec::new();
        let mut restored_tokens: HashMap<String, (BlockId, ProcessIdentity)> = HashMap::new();
        let mut restored_creators: HashMap<BlockId, Option<BlockId>> = HashMap::new();

        for ps in persisted.sessions {
            let mut restored_windows: Vec<WindowEntry> = Vec::new();
            let mut sess_tokens: HashMap<String, (BlockId, ProcessIdentity)> = HashMap::new();
            let mut sess_creators: HashMap<BlockId, Option<BlockId>> = HashMap::new();
            let mut sess_blocks = 0usize;
            let mut sess_resumed = 0usize;

            for pw in ps.windows {
                let mut valid_layout = Some(pw.layout);
                let mut blocks: HashMap<BlockId, BlockEntry> = HashMap::new();
                let mut win_tokens: HashMap<String, (BlockId, ProcessIdentity)> = HashMap::new();
                let mut win_creators: HashMap<BlockId, Option<BlockId>> = HashMap::new();
                let mut win_resumed = 0usize;

                for pb in pw.blocks {
                    let cwd_path = PathBuf::from(&pb.cwd);
                    let resolved_cwd = if cwd_path.is_dir() {
                        pb.cwd.clone()
                    } else {
                        self.home.to_string_lossy().into_owned()
                    };

                    let initial_vt = if policy.restore_scrollback && pb.has_vt {
                        self.snapshot_store.load_vt(pb.id)
                    } else {
                        None
                    };

                    let resume_argv = if policy.restore_agents {
                        pb.agent_name.as_deref().and_then(|agent| {
                            pb.agent_session_id.as_deref().and_then(|asid| {
                                build_agent_resume_argv_with_home(
                                    agent,
                                    asid,
                                    path_env.as_deref(),
                                    Some(&self.home),
                                    &[],
                                )
                            })
                        })
                    } else {
                        None
                    };
                    let resumed_agent = resume_argv.is_some();

                    let token = generate_token();
                    let safe_env = filter_safe_env(&pb.safe_env);
                    let (cols, rows) = clamp_terminal_dims(pb.cols, pb.rows);
                    let sanitized_policy = pb.sandbox_policy.map(sanitize_sandbox_policy_spec);
                    // Legacy snapshots (pre-canary.13) omit `explicit_no_sandbox` (`None`);
                    // preserve their recorded `sandboxed: false` so upgrades don't forcibly
                    // sandbox plain terminal panes. Newer snapshots always write `Some(bool)`.
                    let explicit_no_sandbox =
                        !pb.sandboxed && pb.explicit_no_sandbox.unwrap_or(true);
                    let spawn_res = self.spawn_block_runtime(SpawnOpts {
                        block_id: pb.id,
                        creator: None,
                        argv: resume_argv,
                        raw_argv_override: None,
                        cwd: Some(resolved_cwd),
                        cols: Some(cols),
                        rows: Some(rows),
                        no_sandbox: explicit_no_sandbox,
                        sandbox_policy: sanitized_policy.clone(),
                        env: safe_env.clone(),
                        token: token.clone(),
                        initial_vt,
                    });

                    match spawn_res {
                        Ok(runtime) => {
                            let proc_id = runtime.process_identity();
                            win_tokens.insert(token.clone(), (pb.id, proc_id));
                            win_creators.insert(pb.id, None);
                            blocks.insert(
                                pb.id,
                                BlockEntry {
                                    id: pb.id,
                                    label: pb.label,
                                    creator: None,
                                    token,
                                    runtime,
                                    sandbox_policy: sanitized_policy,
                                    explicit_no_sandbox,
                                    safe_env,
                                    attention_state: AgentAttentionState::Unknown,
                                    agent_name: if resumed_agent { pb.agent_name } else { None },
                                    agent_session_id: if resumed_agent {
                                        pb.agent_session_id
                                    } else {
                                        None
                                    },
                                    state_change_seq: 0,
                                    completion_seq: 0,
                                },
                            );
                            if resumed_agent {
                                win_resumed += 1;
                            }
                        }
                        Err(e) => {
                            eprintln!("aimd: failed to restore block {}: {}", pb.id, e.message);
                            if let Some(cur) = valid_layout.take() {
                                let (pruned, _, _) = tree::remove_block(cur, pb.id);
                                valid_layout = pruned;
                            }
                        }
                    }
                }

                // Prune any layout leaves whose blocks weren't restored.
                if let Some(cur) = valid_layout.take() {
                    let leaves = tree::leaf_ids(&cur);
                    let mut acc = Some(cur);
                    for leaf in leaves {
                        if !blocks.contains_key(&leaf)
                            && let Some(node) = acc.take()
                        {
                            let (next, _, _) = tree::remove_block(node, leaf);
                            acc = next;
                        }
                    }
                    valid_layout = acc;
                }
                let Some(final_layout) = valid_layout else {
                    // Clean up any spawned blocks from rejected window without committing tokens/summary.
                    for (bid, entry) in blocks {
                        self.cleanup_block_policy_files_locked(bid, Some(entry.runtime.pid()));
                        entry.runtime.terminate();
                    }
                    continue;
                };
                if blocks.is_empty() {
                    continue;
                }

                let focused_block = if blocks.contains_key(&pw.focused_block) {
                    pw.focused_block
                } else {
                    tree::first_leaf(&final_layout)
                };
                let zoomed_block = pw.zoomed_block.filter(|z| blocks.contains_key(z));
                sess_blocks += blocks.len();
                sess_resumed += win_resumed;
                sess_tokens.extend(win_tokens);
                sess_creators.extend(win_creators);
                restored_windows.push(WindowEntry {
                    id: pw.id,
                    label: pw.label,
                    layout: final_layout,
                    focused_block,
                    zoomed_block,
                    blocks,
                });
            }

            if restored_windows.is_empty() {
                continue;
            }
            let active_window = if restored_windows.iter().any(|w| w.id == ps.active_window) {
                ps.active_window
            } else {
                restored_windows[0].id
            };
            summary.windows += restored_windows.len();
            summary.blocks += sess_blocks;
            summary.resumed_agents += sess_resumed;
            summary.sessions += 1;
            restored_tokens.extend(sess_tokens);
            restored_creators.extend(sess_creators);
            restored_sessions.push(SessionEntry {
                id: ps.id,
                label: ps.label,
                revision: 1,
                active_window,
                windows: restored_windows,
            });
        }

        if !restored_sessions.is_empty() {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            inner.sessions = restored_sessions;
            inner.tokens.extend(restored_tokens);
            inner.creators.extend(restored_creators);
        }

        summary
    }

    pub fn shutdown_receiver(&self) -> watch::Receiver<bool> {
        self.shutdown_tx.subscribe()
    }

    pub fn trigger_shutdown(&self) {
        let _ = self.shutdown_tx.send(true);
    }

    pub fn current_seq(&self) -> u64 {
        self.next_seq.load(Ordering::Relaxed).saturating_sub(1)
    }

    /// Polls live foreground processes for all alive blocks and emits
    /// `block.process_changed` only when a block's foreground process, cwd, or
    /// ancestor chain changed.
    pub fn poll_foreground_processes(&self) {
        let live: Vec<(SessionId, WindowId, BlockId, Arc<BlockRuntime>)> = {
            let inner = self.inner.lock().expect("state lock poisoned");
            let mut out = Vec::new();
            for s in &inner.sessions {
                for w in &s.windows {
                    for b in w.blocks.values() {
                        if !b.runtime.exit_state().exited {
                            out.push((s.id, w.id, b.id, Arc::clone(&b.runtime)));
                        }
                    }
                }
            }
            out
        };

        let ctx = crate::proc_inspect::ProcPollContext::new();
        for (session_id, window_id, block_id, runtime) in live {
            if let Some(snap) = runtime.refresh_foreground_with_ctx(&ctx) {
                self.emit_event(
                    "block.process_changed",
                    json!({
                        "session": session_id,
                        "window": window_id,
                        "block": block_id,
                        "generation": snap.generation,
                        "foreground": snap.foreground,
                        "ancestors": snap.ancestors,
                    }),
                );
            }
        }
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<EventFrame> {
        self.event_tx.subscribe()
    }

    pub fn emit_event(&self, event: &str, payload: serde_json::Value) {
        if !matches!(event, "permission.requested" | "permission.resolved") {
            self.mark_snapshot_dirty();
        }
        let seq = self.next_seq.fetch_add(1, Ordering::Relaxed);
        let frame = EventFrame {
            seq,
            event: event.to_owned(),
            payload,
        };
        let _ = self.event_tx.send(frame);
    }

    /// Validates a block token on `aimd.sock`, returning `(block_id, ProcessIdentity)`.
    pub fn lookup_token(&self, token: &str) -> Option<(BlockId, ProcessIdentity)> {
        let inner = self.inner.lock().expect("state lock poisoned");
        inner.tokens.get(token).copied()
    }

    /// Checks whether `principal` currently holds `Read` on `block_id`.
    pub fn can_read_block(&self, principal: Principal, block_id: BlockId) -> bool {
        let inner = self.inner.lock().expect("state lock poisoned");
        inner.has_capability(principal, block_id, Capability::Read)
    }

    /// Checks whether `principal` currently holds `Input` on `block_id`.
    pub fn can_input_block(&self, principal: Principal, block_id: BlockId) -> bool {
        let inner = self.inner.lock().expect("state lock poisoned");
        inner.has_capability(principal, block_id, Capability::Input)
    }

    /// Checks whether `principal` holds structural read on `session_id`.
    pub fn can_read_session(&self, principal: Principal, session_id: SessionId) -> bool {
        let inner = self.inner.lock().expect("state lock poisoned");
        inner
            .sessions
            .iter()
            .find(|s| s.id == session_id)
            .is_some_and(|s| inner.has_structural_read(principal, s))
    }

    /// Terminates every running block and clears all sessions (used on `server.stop` / signals).
    pub fn shutdown_all_blocks(&self) {
        let (runtimes, cleaned) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut rts = Vec::new();
            let mut bids = Vec::new();
            for s in inner.sessions.drain(..) {
                for w in s.windows {
                    for (bid, b) in w.blocks {
                        bids.push((bid, Some(b.runtime.pid())));
                        rts.push(b.runtime);
                    }
                }
            }
            inner.tokens.clear();
            inner.grants.clear();
            inner.creators.clear();
            (rts, bids)
        };
        self.cleanup_permissions_for_blocks(&cleaned);
        for rt in runtimes {
            rt.terminate();
        }
    }

    fn spawn_block_runtime(
        self: &Arc<Self>,
        opts: SpawnOpts,
    ) -> Result<Arc<BlockRuntime>, RpcError> {
        let cwd_path = match opts.cwd {
            Some(c) if !c.is_empty() => PathBuf::from(c),
            _ => self.home.clone(),
        };
        if !cwd_path.is_dir() {
            return Err(RpcError::new(
                ErrorCode::InvalidParams,
                format!(
                    "cwd does not exist or is not a directory: {}",
                    cwd_path.display()
                ),
            ));
        }

        let sandbox_policy = resolve_sandbox_overrides(opts.sandbox_policy, &self.home);
        let initial_grants = sandbox_policy.allow_write_paths.clone();

        let runtime_gen = self.next_runtime_gen.fetch_add(1, Ordering::Relaxed);
        let spec = SpawnSpec {
            block_id: opts.block_id,
            runtime_gen,
            argv: opts.argv.unwrap_or_default(),
            raw_argv_override: opts.raw_argv_override,
            cwd: cwd_path.clone(),
            cols: opts.cols.unwrap_or(DEFAULT_COLS),
            rows: opts.rows.unwrap_or(DEFAULT_ROWS),
            sandboxed: !opts.no_sandbox,
            sandbox_policy,
            env: opts.env,
            home: self.home.clone(),
            run_dir: self.run_dir.clone(),
            state_dir: self.state_dir.clone(),
            owner_sock: self.owner_sock.clone(),
            block_sock: self.block_sock.clone(),
            token: opts.token,
            nd7_bin: self.nd7_bin.clone(),
            nd7_exec_bin: self.nd7_exec_bin.clone(),
            initial_vt: opts.initial_vt,
        };

        let weak = Arc::downgrade(self);
        let on_exit = Box::new(move |bid: BlockId, exit_code: Option<i32>| {
            if let Some(state) = weak.upgrade() {
                // Only clean up and emit `block.exited` if this exact runtime
                // generation is still the active runtime for `bid` (prevents a
                // stale pre-respawn exit from wiping the respawned runtime's
                // PID/policy markers or emitting a spurious exit event).
                let active = {
                    let inner = state.inner.lock().expect("state lock poisoned");
                    let mut match_info = None;
                    'outer: for s in &inner.sessions {
                        for w in &s.windows {
                            if let Some(b) = w.blocks.get(&bid) {
                                if b.runtime.runtime_gen() == runtime_gen {
                                    match_info = Some((s.id, b.runtime.pid()));
                                }
                                break 'outer;
                            }
                        }
                    }
                    match_info
                };
                let Some((session_id, pid)) = active else {
                    return;
                };
                state.cleanup_permissions_for_blocks(&[(bid, Some(pid))]);
                state.emit_event(
                    "block.exited",
                    json!({
                        "session": session_id,
                        "block": bid,
                        "exit_code": exit_code,
                    }),
                );
            }
        });

        let weak_status = Arc::downgrade(self);
        let on_status = Box::new(
            move |bid: BlockId, attention_state: AgentAttentionState, agent: Option<String>| {
                if let Some(state) = weak_status.upgrade() {
                    state.apply_terminal_status(bid, attention_state, agent);
                }
            },
        );

        let will_sandbox = !opts.no_sandbox && cfg!(target_os = "macos");
        if will_sandbox {
            let cmd_policy = self.block_command_policy_for(&cwd_path, initial_grants);
            if let Err(e) =
                self.write_block_policy_before_spawn_locked(opts.block_id, &cmd_policy)
            {
                eprintln!(
                    "aimd: failed to write command policy for {}: {e}",
                    opts.block_id
                );
            }
        }

        let runtime = match BlockRuntime::spawn(spec, on_exit, on_status) {
            Ok(rt) => rt,
            Err(e) => {
                if will_sandbox {
                    self.cleanup_block_policy_files_locked(opts.block_id, None);
                }
                return Err(RpcError::new(
                    ErrorCode::Internal,
                    format!("failed to spawn block: {e}"),
                ));
            }
        };

        if runtime.sandboxed
            && let Err(e) = write_pid_marker(&self.run_dir, opts.block_id, runtime.pid())
        {
            eprintln!(
                "aimd: failed to write PID marker for {}: {e}",
                opts.block_id
            );
        }

        self.audit.record_spawn(
            opts.block_id,
            opts.creator,
            &runtime.argv,
            &runtime.cwd.to_string_lossy(),
            runtime.policy_hash(),
            runtime.sandboxed,
        );

        Ok(Arc::new(runtime))
    }

    pub fn session_create(
        self: &Arc<Self>,
        principal: Principal,
        params: SessionCreateParams,
    ) -> Result<SessionCreateResult, RpcError> {
        check_no_sandbox(principal, params.no_sandbox)?;
        check_sandbox_policy(principal, &params.sandbox_policy)?;
        validate_terminal_dims(params.cols, params.rows)?;
        let label = normalize_label(params.label)?;

        let caller_policy = {
            let inner = self.inner.lock().expect("state lock poisoned");
            if inner.sessions.len() >= MAX_SESSIONS {
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!("maximum of {MAX_SESSIONS} sessions reached"),
                ));
            }
            if inner.total_blocks() >= MAX_TOTAL_BLOCKS {
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!("maximum of {MAX_TOTAL_BLOCKS} total blocks reached"),
                ));
            }
            match principal {
                Principal::Block(caller) => inner.find_block_sandbox_policy(caller),
                _ => None,
            }
        };

        let session_id = SessionId::new_v7();
        let window_id = WindowId::new_v7();
        let block_id = BlockId::new_v7();
        let token = generate_token();
        let creator = match principal {
            Principal::Owner => None,
            Principal::Block(b) => Some(b),
            Principal::ApproveDelegate(_) => {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "approve delegate cannot create sessions",
                ));
            }
        };

        let effective_policy = match principal {
            Principal::Block(_) => {
                tighten_sandbox_policy(caller_policy, params.sandbox_policy, &self.home)
            }
            _ => params.sandbox_policy,
        };
        let saved_policy = effective_policy.clone();
        let explicit_no_sandbox = principal == Principal::Owner && params.no_sandbox;
        let safe_env = filter_safe_env(&params.env);
        let runtime = self.spawn_block_runtime(SpawnOpts {
            block_id,
            creator,
            argv: params.argv,
            raw_argv_override: None,
            cwd: params.cwd,
            cols: params.cols,
            rows: params.rows,
            no_sandbox: params.no_sandbox,
            sandbox_policy: effective_policy,
            env: params.env,
            token: token.clone(),
            initial_vt: None,
        })?;
        let proc_id = runtime.process_identity();

        let spawned_pid = runtime.pid();
        let block_entry = BlockEntry {
            id: block_id,
            label: None,
            creator,
            token: token.clone(),
            runtime,
            sandbox_policy: saved_policy,
            explicit_no_sandbox,
            safe_env,
            attention_state: AgentAttentionState::Unknown,
            agent_name: None,
            agent_session_id: None,
            state_change_seq: 0,
            completion_seq: 0,
        };

        let mut blocks = HashMap::new();
        blocks.insert(block_id, block_entry);
        let window = WindowEntry {
            id: window_id,
            label: None,
            layout: LayoutNode::Leaf { block: block_id },
            focused_block: block_id,
            zoomed_block: None,
            blocks,
        };
        let session = SessionEntry {
            id: session_id,
            label,
            revision: 1,
            active_window: window_id,
            windows: vec![window],
        };
        let view = session.view();

        let commit_err: Option<(SessionEntry, RpcError)> = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            if inner.sessions.len() >= MAX_SESSIONS {
                Some((
                    session,
                    RpcError::new(
                        ErrorCode::LimitExceeded,
                        format!("maximum of {MAX_SESSIONS} sessions reached"),
                    ),
                ))
            } else if inner.total_blocks() >= MAX_TOTAL_BLOCKS {
                Some((
                    session,
                    RpcError::new(
                        ErrorCode::LimitExceeded,
                        format!("maximum of {MAX_TOTAL_BLOCKS} total blocks reached"),
                    ),
                ))
            } else {
                inner.tokens.insert(token, (block_id, proc_id));
                inner.creators.insert(block_id, creator);
                inner.sessions.push(session);
                None
            }
        };
        if let Some((rejected_session, err)) = commit_err {
            self.cleanup_block_policy_files_locked(block_id, Some(spawned_pid));
            drop(rejected_session);
            return Err(err);
        }

        self.emit_event(
            "session.created",
            json!({
                "session": session_id,
                "window": window_id,
                "block": block_id,
                "revision": view.revision,
            }),
        );

        Ok(SessionCreateResult {
            session: view,
            window_id,
            block_id,
        })
    }

    pub fn session_list(&self, principal: Principal) -> SessionListResult {
        let inner = self.inner.lock().expect("state lock poisoned");
        SessionListResult {
            sessions: inner
                .sessions
                .iter()
                .filter(|s| inner.has_structural_read(principal, s))
                .map(SessionEntry::summary)
                .collect(),
        }
    }

    pub fn session_view(
        &self,
        principal: Principal,
        session_id: SessionId,
    ) -> Result<SessionView, RpcError> {
        let inner = self.inner.lock().expect("state lock poisoned");
        let session = inner
            .sessions
            .iter()
            .find(|s| s.id == session_id)
            .ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("session not found: {session_id}"),
                )
            })?;
        if !inner.has_structural_read(principal, session) {
            return Err(RpcError::new(
                ErrorCode::PermissionDenied,
                format!("principal lacks `read` access to session {session_id}"),
            ));
        }
        Ok(session.view())
    }

    pub fn session_destroy(
        &self,
        principal: Principal,
        session_id: SessionId,
    ) -> Result<bool, RpcError> {
        let (removed, cleaned) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let pos = inner
                .sessions
                .iter()
                .position(|s| s.id == session_id)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("session not found: {session_id}"),
                    )
                })?;
            let block_ids = inner.sessions[pos].all_block_ids();
            for bid in &block_ids {
                inner.require_capability(principal, *bid, Capability::Lifecycle)?;
            }
            let session = inner.sessions.remove(pos);
            let mut rts = Vec::new();
            let mut bids = Vec::new();
            for w in session.windows {
                for (bid, b) in w.blocks {
                    inner.tokens.remove(&b.token);
                    bids.push((bid, Some(b.runtime.pid())));
                    rts.push(b.runtime);
                }
            }
            inner.cleanup_grants_for_blocks(&block_ids);
            inner.prune_dead_creators();
            (rts, bids)
        };

        self.cleanup_permissions_for_blocks(&cleaned);
        for rt in removed {
            rt.terminate();
        }
        self.emit_event("session.destroyed", json!({ "session": session_id }));
        Ok(true)
    }

    pub fn session_set_label(
        &self,
        principal: Principal,
        params: SessionSetLabelParams,
    ) -> Result<SessionView, RpcError> {
        let label = normalize_label(params.label)?;
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let si = inner
                .sessions
                .iter()
                .position(|s| s.id == params.session)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("session not found: {}", params.session),
                    )
                })?;
            // Allow a block principal to rename its own session (even with siblings present).
            // Renaming any other session still requires Owner or Lifecycle on all of its blocks.
            let allowed = match principal {
                Principal::Owner => true,
                Principal::ApproveDelegate(_) => false,
                Principal::Block(caller) => {
                    inner.sessions[si].contains_block(caller)
                        || inner.sessions[si]
                            .all_block_ids()
                            .into_iter()
                            .all(|bid| inner.has_capability(principal, bid, Capability::Lifecycle))
                }
            };
            if !allowed {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    format!(
                        "principal lacks permission to rename session {}",
                        params.session
                    ),
                ));
            }
            let session = &mut inner.sessions[si];
            session.label = label;
            session.revision += 1;
            session.view()
        };
        self.emit_event(
            "session.updated",
            json!({ "session": view.id, "revision": view.revision }),
        );
        Ok(view)
    }

    pub fn window_set_label(
        &self,
        principal: Principal,
        params: WindowSetLabelParams,
    ) -> Result<SessionView, RpcError> {
        let label = normalize_label(params.label)?;
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let si = inner
                .sessions
                .iter()
                .position(|s| s.id == params.session)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("session not found: {}", params.session),
                    )
                })?;
            let wi = inner.sessions[si]
                .windows
                .iter()
                .position(|w| w.id == params.window)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("window not found: {}", params.window),
                    )
                })?;
            // Allow Owner, any block inside this window, or any caller holding Lifecycle
            // on a block in this window.
            let allowed = match principal {
                Principal::Owner => true,
                Principal::ApproveDelegate(_) => false,
                Principal::Block(caller) => {
                    inner.sessions[si].windows[wi].blocks.contains_key(&caller)
                        || inner.sessions[si].windows[wi]
                            .blocks
                            .keys()
                            .any(|&bid| inner.has_capability(principal, bid, Capability::Lifecycle))
                }
            };
            if !allowed {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    format!(
                        "principal lacks permission to rename window {}",
                        params.window
                    ),
                ));
            }
            let session = &mut inner.sessions[si];
            session.windows[wi].label = label;
            session.revision += 1;
            session.view()
        };
        self.emit_event(
            "session.updated",
            json!({ "session": view.id, "revision": view.revision }),
        );
        Ok(view)
    }

    pub fn session_new_window(
        self: &Arc<Self>,
        principal: Principal,
        params: SessionNewWindowParams,
    ) -> Result<SessionNewWindowResult, RpcError> {
        check_no_sandbox(principal, params.no_sandbox)?;
        check_sandbox_policy(principal, &params.sandbox_policy)?;
        validate_terminal_dims(params.cols, params.rows)?;
        let label = normalize_label(params.label)?;

        let caller_policy = {
            let inner = self.inner.lock().expect("state lock poisoned");
            let session = inner
                .sessions
                .iter()
                .find(|s| s.id == params.session)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("session not found: {}", params.session),
                    )
                })?;
            if let Principal::Block(caller) = principal {
                let allowed = session.contains_block(caller)
                    || session.windows.iter().any(|w| {
                        w.blocks
                            .keys()
                            .any(|&bid| inner.has_capability(principal, bid, Capability::Lifecycle))
                    });
                if !allowed {
                    return Err(RpcError::new(
                        ErrorCode::PermissionDenied,
                        format!(
                            "principal lacks `lifecycle` access to session {}",
                            params.session
                        ),
                    ));
                }
            }
            if session.windows.len() >= MAX_WINDOWS_PER_SESSION {
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!("maximum of {MAX_WINDOWS_PER_SESSION} windows per session reached"),
                ));
            }
            if inner.total_blocks() >= MAX_TOTAL_BLOCKS {
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!("maximum of {MAX_TOTAL_BLOCKS} total blocks reached"),
                ));
            }
            match principal {
                Principal::Block(caller) => inner.find_block_sandbox_policy(caller),
                _ => None,
            }
        };

        let window_id = WindowId::new_v7();
        let block_id = BlockId::new_v7();
        let token = generate_token();
        let creator = match principal {
            Principal::Owner => None,
            Principal::Block(b) => Some(b),
            Principal::ApproveDelegate(_) => {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "approve delegate cannot create windows",
                ));
            }
        };

        let effective_policy = match principal {
            Principal::Block(_) => {
                tighten_sandbox_policy(caller_policy, params.sandbox_policy, &self.home)
            }
            _ => params.sandbox_policy,
        };
        let saved_policy = effective_policy.clone();
        let explicit_no_sandbox = principal == Principal::Owner && params.no_sandbox;
        let safe_env = filter_safe_env(&params.env);
        let runtime = self.spawn_block_runtime(SpawnOpts {
            block_id,
            creator,
            argv: params.argv,
            raw_argv_override: None,
            cwd: params.cwd,
            cols: params.cols,
            rows: params.rows,
            no_sandbox: params.no_sandbox,
            sandbox_policy: effective_policy,
            env: params.env,
            token: token.clone(),
            initial_vt: None,
        })?;
        let proc_id = runtime.process_identity();

        let commit_res: Result<SessionView, (Arc<BlockRuntime>, RpcError)> = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            if inner.total_blocks() >= MAX_TOTAL_BLOCKS {
                Err((
                    runtime,
                    RpcError::new(
                        ErrorCode::LimitExceeded,
                        format!("maximum of {MAX_TOTAL_BLOCKS} total blocks reached"),
                    ),
                ))
            } else {
                match inner.sessions.iter_mut().find(|s| s.id == params.session) {
                    None => Err((
                        runtime,
                        RpcError::new(
                            ErrorCode::NotFound,
                            format!("session not found: {}", params.session),
                        ),
                    )),
                    Some(session) if session.windows.len() >= MAX_WINDOWS_PER_SESSION => Err((
                        runtime,
                        RpcError::new(
                            ErrorCode::LimitExceeded,
                            format!(
                                "maximum of {MAX_WINDOWS_PER_SESSION} windows per session reached"
                            ),
                        ),
                    )),
                    Some(session) => {
                        let mut blocks = HashMap::new();
                        blocks.insert(
                            block_id,
                            BlockEntry {
                                id: block_id,
                                label: None,
                                creator,
                                token: token.clone(),
                                runtime,
                                sandbox_policy: saved_policy,
                                explicit_no_sandbox,
                                safe_env,
                                attention_state: AgentAttentionState::Unknown,
                                agent_name: None,
                                agent_session_id: None,
                                state_change_seq: 0,
                                completion_seq: 0,
                            },
                        );
                        session.windows.push(WindowEntry {
                            id: window_id,
                            label,
                            layout: LayoutNode::Leaf { block: block_id },
                            focused_block: block_id,
                            zoomed_block: None,
                            blocks,
                        });
                        if params.focus {
                            session.active_window = window_id;
                        }
                        session.revision += 1;
                        let view = session.view();
                        inner.tokens.insert(token, (block_id, proc_id));
                        inner.creators.insert(block_id, creator);
                        Ok(view)
                    }
                }
            }
        };
        let view = match commit_res {
            Ok(v) => v,
            Err((rt, err)) => {
                self.cleanup_block_policy_files_locked(block_id, Some(rt.pid()));
                rt.terminate();
                return Err(err);
            }
        };

        self.emit_event(
            "window.created",
            json!({
                "session": view.id,
                "window": window_id,
                "block": block_id,
                "revision": view.revision,
            }),
        );

        Ok(SessionNewWindowResult {
            session: view,
            window_id,
            block_id,
        })
    }

    pub fn session_new_split(
        self: &Arc<Self>,
        principal: Principal,
        params: SessionNewSplitParams,
    ) -> Result<SessionNewSplitResult, RpcError> {
        check_no_sandbox(principal, params.no_sandbox)?;
        check_sandbox_policy(principal, &params.sandbox_policy)?;
        validate_terminal_dims(params.cols, params.rows)?;
        let label = normalize_label(params.label)?;
        let ratio = match params.ratio {
            Some(r) => {
                tree::clamp_ratio(r).map_err(|msg| RpcError::new(ErrorCode::InvalidParams, msg))?
            }
            None => tree::DEFAULT_RATIO,
        };

        // Verify target block exists, caller has `lifecycle` on it, and limit holds.
        let (default_cwd, consumed_grant, caller_policy) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            if inner.total_blocks() >= MAX_TOTAL_BLOCKS {
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!("maximum of {MAX_TOTAL_BLOCKS} total blocks reached"),
                ));
            }
            let mut found = None;
            for s in &inner.sessions {
                for w in &s.windows {
                    if let Some(b) = w.blocks.get(&params.block) {
                        if w.blocks.len() >= MAX_BLOCKS_PER_WINDOW {
                            return Err(RpcError::new(
                                ErrorCode::LimitExceeded,
                                format!(
                                    "maximum of {MAX_BLOCKS_PER_WINDOW} blocks per window reached"
                                ),
                            ));
                        }
                        found = Some(b.runtime.cwd.to_string_lossy().into_owned());
                        break;
                    }
                }
            }
            let cwd = found.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("block not found: {}", params.block),
                )
            })?;
            let consumed = inner.require_and_consume_capability(
                principal,
                params.block,
                Capability::Lifecycle,
            )?;
            let caller_policy = match principal {
                Principal::Block(caller) => inner.find_block_sandbox_policy(caller),
                _ => None,
            };
            (cwd, consumed, caller_policy)
        };
        if let Some(consumed) = consumed_grant {
            self.record_consumed_block_grant(consumed);
        }

        let split_id = SplitId::new_v7();
        let new_block_id = BlockId::new_v7();
        let token = generate_token();
        let creator = match principal {
            Principal::Owner => None,
            Principal::Block(b) => Some(b),
            Principal::ApproveDelegate(_) => {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "approve delegate cannot split blocks",
                ));
            }
        };
        let cwd = params.cwd.or(Some(default_cwd));

        let effective_policy = match principal {
            Principal::Block(_) => {
                tighten_sandbox_policy(caller_policy, params.sandbox_policy, &self.home)
            }
            _ => params.sandbox_policy,
        };
        let saved_policy = effective_policy.clone();
        let explicit_no_sandbox = principal == Principal::Owner && params.no_sandbox;
        let safe_env = filter_safe_env(&params.env);
        let runtime = self.spawn_block_runtime(SpawnOpts {
            block_id: new_block_id,
            creator,
            argv: params.argv,
            raw_argv_override: None,
            cwd,
            cols: params.cols,
            rows: params.rows,
            no_sandbox: params.no_sandbox,
            sandbox_policy: effective_policy,
            env: params.env,
            token: token.clone(),
            initial_vt: None,
        })?;
        let proc_id = runtime.process_identity();

        let commit_res: Result<(SessionView, WindowId), (Arc<BlockRuntime>, RpcError)> = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            if inner.total_blocks() >= MAX_TOTAL_BLOCKS {
                Err((
                    runtime,
                    RpcError::new(
                        ErrorCode::LimitExceeded,
                        format!("maximum of {MAX_TOTAL_BLOCKS} total blocks reached"),
                    ),
                ))
            } else {
                let mut target_loc = None;
                'outer: for (si, s) in inner.sessions.iter().enumerate() {
                    for (wi, w) in s.windows.iter().enumerate() {
                        if w.blocks.contains_key(&params.block) {
                            target_loc = Some((si, wi));
                            break 'outer;
                        }
                    }
                }
                match target_loc {
                    None => Err((
                        runtime,
                        RpcError::new(
                            ErrorCode::NotFound,
                            format!("block not found: {}", params.block),
                        ),
                    )),
                    Some((si, wi))
                        if inner.sessions[si].windows[wi].blocks.len() >= MAX_BLOCKS_PER_WINDOW =>
                    {
                        Err((
                            runtime,
                            RpcError::new(
                                ErrorCode::LimitExceeded,
                                format!(
                                    "maximum of {MAX_BLOCKS_PER_WINDOW} blocks per window reached"
                                ),
                            ),
                        ))
                    }
                    Some((si, wi)) => {
                        let session = &mut inner.sessions[si];
                        let window = &mut session.windows[wi];
                        let inserted = tree::split_block(
                            &mut window.layout,
                            params.block,
                            params.direction,
                            ratio,
                            split_id,
                            new_block_id,
                        );
                        if !inserted {
                            Err((
                                runtime,
                                RpcError::new(
                                    ErrorCode::Internal,
                                    "target block absent from layout tree",
                                ),
                            ))
                        } else {
                            window.blocks.insert(
                                new_block_id,
                                BlockEntry {
                                    id: new_block_id,
                                    label,
                                    creator,
                                    token: token.clone(),
                                    runtime,
                                    sandbox_policy: saved_policy,
                                    explicit_no_sandbox,
                                    safe_env,
                                    attention_state: AgentAttentionState::Unknown,
                                    agent_name: None,
                                    agent_session_id: None,
                                    state_change_seq: 0,
                                    completion_seq: 0,
                                },
                            );
                            window.zoomed_block = None;
                            if params.focus {
                                window.focused_block = new_block_id;
                                session.active_window = window.id;
                            }
                            let wid = window.id;
                            session.revision += 1;
                            let view = session.view();
                            inner.tokens.insert(token, (new_block_id, proc_id));
                            inner.creators.insert(new_block_id, creator);
                            Ok((view, wid))
                        }
                    }
                }
            }
        };
        let (view, window_id) = match commit_res {
            Ok(pair) => pair,
            Err((rt, err)) => {
                self.cleanup_block_policy_files_locked(new_block_id, Some(rt.pid()));
                rt.terminate();
                return Err(err);
            }
        };

        self.emit_event(
            "block.created",
            json!({
                "session": view.id,
                "window": window_id,
                "split": split_id,
                "block": new_block_id,
                "revision": view.revision,
            }),
        );

        Ok(SessionNewSplitResult {
            session: view,
            window_id,
            split_id,
            block_id: new_block_id,
        })
    }

    pub fn session_close_window(
        &self,
        principal: Principal,
        session_id: SessionId,
        window_id: WindowId,
    ) -> Result<SessionCloseWindowResult, RpcError> {
        let (runtimes, cleaned, result) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let si = inner
                .sessions
                .iter()
                .position(|s| s.id == session_id)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("session not found: {session_id}"),
                    )
                })?;
            let wi = inner.sessions[si]
                .windows
                .iter()
                .position(|w| w.id == window_id)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("window not found: {window_id}"),
                    )
                })?;

            let win_blocks: Vec<BlockId> = inner.sessions[si].windows[wi]
                .blocks
                .keys()
                .copied()
                .collect();
            for bid in &win_blocks {
                inner.require_capability(principal, *bid, Capability::Lifecycle)?;
            }

            let win = inner.sessions[si].windows.remove(wi);
            let mut rts = Vec::new();
            let mut bids = Vec::new();
            for (bid, b) in win.blocks {
                inner.tokens.remove(&b.token);
                bids.push((bid, Some(b.runtime.pid())));
                rts.push(b.runtime);
            }
            inner.cleanup_grants_for_blocks(&win_blocks);

            if inner.sessions[si].windows.is_empty() {
                inner.sessions.remove(si);
                inner.prune_dead_creators();
                (
                    rts,
                    bids,
                    SessionCloseWindowResult {
                        session: None,
                        session_destroyed: true,
                    },
                )
            } else {
                inner.prune_dead_creators();
                let session = &mut inner.sessions[si];
                if session.active_window == window_id {
                    let next_idx = wi.min(session.windows.len() - 1);
                    session.active_window = session.windows[next_idx].id;
                }
                session.revision += 1;
                (
                    rts,
                    bids,
                    SessionCloseWindowResult {
                        session: Some(session.view()),
                        session_destroyed: false,
                    },
                )
            }
        };

        self.cleanup_permissions_for_blocks(&cleaned);
        for rt in runtimes {
            rt.terminate();
        }

        if result.session_destroyed {
            self.emit_event("session.destroyed", json!({ "session": session_id }));
        } else if let Some(view) = &result.session {
            self.emit_event(
                "window.closed",
                json!({ "session": session_id, "window": window_id, "revision": view.revision }),
            );
        }
        Ok(result)
    }

    pub fn session_focus_block(
        &self,
        principal: Principal,
        block_id: BlockId,
    ) -> Result<SessionView, RpcError> {
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut found = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&block_id) {
                        found = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let (si, wi) = found.ok_or_else(|| {
                RpcError::new(ErrorCode::NotFound, format!("block not found: {block_id}"))
            })?;
            inner.require_capability(principal, block_id, Capability::Lifecycle)?;
            let session = &mut inner.sessions[si];
            let window = &mut session.windows[wi];
            window.focused_block = block_id;
            if window.zoomed_block.is_some() && window.zoomed_block != Some(block_id) {
                window.zoomed_block = None;
            }
            session.active_window = window.id;
            session.revision += 1;
            session.view()
        };
        self.emit_event(
            "session.updated",
            json!({ "session": view.id, "revision": view.revision }),
        );
        Ok(view)
    }

    pub fn session_focus_direction(
        &self,
        principal: Principal,
        session_id: SessionId,
        window_id: Option<WindowId>,
        direction: FocusDirection,
    ) -> Result<SessionView, RpcError> {
        let (view, changed) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let si = inner
                .sessions
                .iter()
                .position(|s| s.id == session_id)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("session not found: {session_id}"),
                    )
                })?;
            let target_wid = window_id.unwrap_or(inner.sessions[si].active_window);
            let wi = inner.sessions[si]
                .windows
                .iter()
                .position(|w| w.id == target_wid)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("window not found: {target_wid}"),
                    )
                })?;
            let focused = inner.sessions[si].windows[wi].focused_block;
            inner.require_capability(principal, focused, Capability::Lifecycle)?;
            let next = tree::focus_direction(
                &inner.sessions[si].windows[wi].layout,
                focused,
                direction,
            );
            let changed = if let Some(next_id) = next {
                inner.require_capability(principal, next_id, Capability::Lifecycle)?;
                let session = &mut inner.sessions[si];
                let window = &mut session.windows[wi];
                window.focused_block = next_id;
                window.zoomed_block = None;
                session.revision += 1;
                true
            } else {
                false
            };
            (inner.sessions[si].view(), changed)
        };
        if changed {
            self.emit_event(
                "session.updated",
                json!({ "session": view.id, "revision": view.revision }),
            );
        }
        Ok(view)
    }

    pub fn session_zoom_block(
        &self,
        principal: Principal,
        params: SessionZoomBlockParams,
    ) -> Result<SessionView, RpcError> {
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut found = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&params.block) {
                        found = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let (si, wi) = found.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("block not found: {}", params.block),
                )
            })?;
            inner.require_capability(principal, params.block, Capability::Lifecycle)?;
            let session = &mut inner.sessions[si];
            let window = &mut session.windows[wi];
            let zoom_on = match params.zoomed {
                Some(z) => z,
                None => window.zoomed_block != Some(params.block),
            };
            if zoom_on {
                window.focused_block = params.block;
                window.zoomed_block = Some(params.block);
                session.active_window = window.id;
            } else if window.zoomed_block == Some(params.block) || params.zoomed == Some(false) {
                window.zoomed_block = None;
            }
            session.revision += 1;
            session.view()
        };
        self.emit_event(
            "session.updated",
            json!({ "session": view.id, "revision": view.revision }),
        );
        Ok(view)
    }

    pub fn session_resize_pane(
        &self,
        principal: Principal,
        params: SessionResizePaneParams,
    ) -> Result<SessionView, RpcError> {
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut loc = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if layout_contains_split(&w.layout, params.split) {
                        loc = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let (si, wi) = loc.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("split not found: {}", params.split),
                )
            })?;
            let block_ids: Vec<BlockId> = inner.sessions[si].windows[wi]
                .blocks
                .keys()
                .copied()
                .collect();
            for bid in block_ids {
                inner.require_capability(principal, bid, Capability::Lifecycle)?;
            }
            let session = &mut inner.sessions[si];
            let window = &mut session.windows[wi];
            match tree::resize_split(&mut window.layout, params.split, params.ratio, params.delta) {
                Ok(true) => {
                    session.revision += 1;
                    session.view()
                }
                Ok(false) => {
                    return Err(RpcError::new(
                        ErrorCode::NotFound,
                        format!("split not found: {}", params.split),
                    ));
                }
                Err(msg) => return Err(RpcError::new(ErrorCode::InvalidParams, msg)),
            }
        };
        self.emit_event(
            "session.updated",
            json!({ "session": view.id, "revision": view.revision }),
        );
        Ok(view)
    }

    pub fn session_swap_blocks(
        &self,
        principal: Principal,
        params: SessionSwapBlocksParams,
    ) -> Result<SessionView, RpcError> {
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut loc = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&params.a) && w.blocks.contains_key(&params.b) {
                        loc = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let (si, wi) = loc.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!(
                        "blocks {} and {} not found in the same window",
                        params.a, params.b
                    ),
                )
            })?;
            inner.require_capability(principal, params.a, Capability::Lifecycle)?;
            inner.require_capability(principal, params.b, Capability::Lifecycle)?;
            let session = &mut inner.sessions[si];
            let window = &mut session.windows[wi];
            tree::swap_blocks(&mut window.layout, params.a, params.b);
            session.revision += 1;
            session.view()
        };
        self.emit_event(
            "session.updated",
            json!({ "session": view.id, "revision": view.revision }),
        );
        Ok(view)
    }

    pub fn session_reorder(
        &self,
        principal: Principal,
        params: SessionReorderParams,
    ) -> Result<SessionListResult, RpcError> {
        if principal != Principal::Owner {
            return Err(RpcError::new(
                ErrorCode::PermissionDenied,
                "session.reorder is only permitted on owner.sock",
            ));
        }
        let (result, order, changed) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let src_idx = inner
                .sessions
                .iter()
                .position(|s| s.id == params.session)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("session not found: {}", params.session),
                    )
                })?;
            let max_idx = inner.sessions.len().saturating_sub(1);
            let dst_idx = params.index.min(max_idx);
            let changed = src_idx != dst_idx;
            if changed {
                let entry = inner.sessions.remove(src_idx);
                inner.sessions.insert(dst_idx, entry);
            }
            let order: Vec<SessionId> = inner.sessions.iter().map(|s| s.id).collect();
            let sessions = inner.sessions.iter().map(SessionEntry::summary).collect();
            (SessionListResult { sessions }, order, changed)
        };
        if changed {
            self.emit_event("sessions.reordered", json!({ "order": order }));
        }
        Ok(result)
    }

    pub fn window_move(
        &self,
        principal: Principal,
        params: WindowMoveParams,
    ) -> Result<WindowMoveResult, RpcError> {
        if principal != Principal::Owner {
            return Err(RpcError::new(
                ErrorCode::PermissionDenied,
                "window.move is only permitted on owner.sock",
            ));
        }

        let (result, src_session_id, changed) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut src_loc = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.id == params.window {
                        src_loc = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let (src_si, src_wi) = src_loc.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("window not found: {}", params.window),
                )
            })?;
            let dst_si = inner
                .sessions
                .iter()
                .position(|s| s.id == params.target_session)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("target session not found: {}", params.target_session),
                    )
                })?;

            let src_sid = inner.sessions[src_si].id;

            if src_si == dst_si {
                let session = &mut inner.sessions[src_si];
                let max_idx = session.windows.len().saturating_sub(1);
                let dst_wi = params.index.unwrap_or(max_idx).min(max_idx);
                let changed = src_wi != dst_wi;
                if changed {
                    let entry = session.windows.remove(src_wi);
                    session.windows.insert(dst_wi, entry);
                    session.revision += 1;
                }
                let target_view = session.view();
                (
                    WindowMoveResult {
                        target_session: target_view,
                        source_session: None,
                        source_session_destroyed: false,
                    },
                    src_sid,
                    changed,
                )
            } else {
                if inner.sessions[dst_si].windows.len() >= MAX_WINDOWS_PER_SESSION {
                    return Err(RpcError::new(
                        ErrorCode::LimitExceeded,
                        format!("target session reached window limit ({MAX_WINDOWS_PER_SESSION})"),
                    ));
                }
                let target_sid = inner.sessions[dst_si].id;
                let window_entry = inner.sessions[src_si].windows.remove(src_wi);
                let moved_blocks: Vec<BlockId> = window_entry.blocks.keys().copied().collect();
                inner
                    .permissions
                    .rebind_blocks_session(&moved_blocks, target_sid);

                let dst_len = inner.sessions[dst_si].windows.len();
                let dst_wi = params.index.unwrap_or(dst_len).min(dst_len);
                inner.sessions[dst_si].windows.insert(dst_wi, window_entry);
                inner.sessions[dst_si].revision += 1;
                let target_view = inner.sessions[dst_si].view();

                let (source_view, source_destroyed) = if inner.sessions[src_si].windows.is_empty() {
                    inner.sessions.remove(src_si);
                    (None, true)
                } else {
                    let src_session = &mut inner.sessions[src_si];
                    if src_session.active_window == params.window {
                        let fallback = src_wi.min(src_session.windows.len() - 1);
                        src_session.active_window = src_session.windows[fallback].id;
                    }
                    src_session.revision += 1;
                    (Some(src_session.view()), false)
                };

                (
                    WindowMoveResult {
                        target_session: target_view,
                        source_session: source_view,
                        source_session_destroyed: source_destroyed,
                    },
                    src_sid,
                    true,
                )
            }
        };

        if changed {
            self.emit_event(
                "session.updated",
                json!({
                    "session": result.target_session.id,
                    "revision": result.target_session.revision,
                }),
            );
            if result.source_session_destroyed {
                self.emit_event("session.destroyed", json!({ "session": src_session_id }));
            } else if let Some(ref src_view) = result.source_session {
                self.emit_event(
                    "session.updated",
                    json!({
                        "session": src_view.id,
                        "revision": src_view.revision,
                    }),
                );
            }
        }

        Ok(result)
    }

    pub fn block_close(
        &self,
        principal: Principal,
        block_id: BlockId,
    ) -> Result<BlockCloseResult, RpcError> {
        let (runtime, session_id, consumed_grant, result) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut loc = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&block_id) {
                        loc = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let (si, wi) = loc.ok_or_else(|| {
                RpcError::new(ErrorCode::NotFound, format!("block not found: {block_id}"))
            })?;
            let consumed =
                inner.require_and_consume_capability(principal, block_id, Capability::Lifecycle)?;

            let session_id = inner.sessions[si].id;
            let entry = inner.sessions[si].windows[wi]
                .blocks
                .remove(&block_id)
                .expect("block verified present");
            inner.tokens.remove(&entry.token);
            inner.cleanup_grants_for_blocks(&[block_id]);
            inner.prune_dead_creators();

            let old_layout = std::mem::replace(
                &mut inner.sessions[si].windows[wi].layout,
                LayoutNode::Leaf { block: block_id },
            );
            let (new_layout, _, next_focus) = tree::remove_block(old_layout, block_id);

            let res = match new_layout {
                Some(layout) => {
                    let session = &mut inner.sessions[si];
                    let window = &mut session.windows[wi];
                    window.layout = layout;
                    if window.focused_block == block_id {
                        window.focused_block =
                            next_focus.unwrap_or_else(|| tree::first_leaf(&window.layout));
                    }
                    if window.zoomed_block == Some(block_id) {
                        window.zoomed_block = None;
                    }
                    session.revision += 1;
                    BlockCloseResult {
                        session: Some(session.view()),
                        session_destroyed: false,
                    }
                }
                None => {
                    let removed_wid = inner.sessions[si].windows[wi].id;
                    inner.sessions[si].windows.remove(wi);
                    if inner.sessions[si].windows.is_empty() {
                        inner.sessions.remove(si);
                        BlockCloseResult {
                            session: None,
                            session_destroyed: true,
                        }
                    } else {
                        let session = &mut inner.sessions[si];
                        if session.active_window == removed_wid {
                            let idx = wi.min(session.windows.len() - 1);
                            session.active_window = session.windows[idx].id;
                        }
                        session.revision += 1;
                        BlockCloseResult {
                            session: Some(session.view()),
                            session_destroyed: false,
                        }
                    }
                }
            };
            (entry.runtime, session_id, consumed, res)
        };

        if let Some(consumed) = consumed_grant {
            self.record_consumed_block_grant(consumed);
        }
        self.cleanup_permissions_for_blocks(&[(block_id, Some(runtime.pid()))]);
        runtime.terminate();

        if result.session_destroyed {
            self.emit_event("session.destroyed", json!({ "session": session_id }));
        } else if let Some(view) = &result.session {
            self.emit_event(
                "block.closed",
                json!({ "session": session_id, "block": block_id, "revision": view.revision }),
            );
        }
        Ok(result)
    }

    /// Looks up a block runtime for persistent `data.attach` streaming.
    /// Requires persistent or TTL `Read` capability (single-use `once` grants
    /// are NOT allowed to open indefinite live output streams).
    pub fn block_runtime_for_data_attach(
        &self,
        principal: Principal,
        block_id: BlockId,
    ) -> Result<Arc<BlockRuntime>, RpcError> {
        let inner = self.inner.lock().expect("state lock poisoned");
        let mut found = None;
        'outer: for s in &inner.sessions {
            for w in &s.windows {
                if let Some(b) = w.blocks.get(&block_id) {
                    found = Some(Arc::clone(&b.runtime));
                    break 'outer;
                }
            }
        }
        let rt = found.ok_or_else(|| {
            RpcError::new(ErrorCode::NotFound, format!("block not found: {block_id}"))
        })?;
        inner.require_capability(principal, block_id, Capability::Read)?;
        Ok(rt)
    }

    pub fn block_runtime_with_cap(
        &self,
        principal: Principal,
        block_id: BlockId,
        cap: Capability,
    ) -> Result<Arc<BlockRuntime>, RpcError> {
        let (rt, consumed) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut found = None;
            'outer: for s in &inner.sessions {
                for w in &s.windows {
                    if let Some(b) = w.blocks.get(&block_id) {
                        found = Some(Arc::clone(&b.runtime));
                        break 'outer;
                    }
                }
            }
            let rt = found.ok_or_else(|| {
                RpcError::new(ErrorCode::NotFound, format!("block not found: {block_id}"))
            })?;
            let consumed = inner.require_and_consume_capability(principal, block_id, cap)?;
            (rt, consumed)
        };
        if let Some(c) = consumed {
            self.record_consumed_block_grant(c);
        }
        Ok(rt)
    }

    pub fn block_input(
        &self,
        principal: Principal,
        params: BlockInputParams,
    ) -> Result<BlockInputResult, RpcError> {
        let rt = self.block_runtime_with_cap(principal, params.block, Capability::Input)?;
        let buf = encode_input_parts(&rt, &params.parts)?;
        let written = rt
            .write_raw(&buf)
            .map_err(|e| RpcError::new(ErrorCode::Internal, format!("PTY write failed: {e}")))?;

        // Audit API-injected input verbatim (never interactive binary data-plane keystrokes).
        self.audit
            .record_input(principal, params.block, &params.parts);

        Ok(BlockInputResult {
            bytes_written: written,
        })
    }

    pub async fn block_input_async(
        &self,
        principal: Principal,
        params: BlockInputParams,
    ) -> Result<BlockInputResult, RpcError> {
        let rt = self.block_runtime_with_cap(principal, params.block, Capability::Input)?;
        let buf = encode_input_parts(&rt, &params.parts)?;
        let written = rt
            .write_raw_async(buf)
            .await
            .map_err(|e| RpcError::new(ErrorCode::Internal, format!("PTY write failed: {e}")))?;

        // Audit API-injected input verbatim (never interactive binary data-plane keystrokes).
        self.audit
            .record_input(principal, params.block, &params.parts);

        Ok(BlockInputResult {
            bytes_written: written,
        })
    }

    pub fn block_capture(
        &self,
        principal: Principal,
        params: BlockCaptureParams,
    ) -> Result<BlockCaptureResult, RpcError> {
        let rt = self.block_runtime_with_cap(principal, params.block, Capability::Read)?;
        let (mut content, cols, rows) = rt.capture(params.format, params.trim, params.unwrap);
        if content.len() > MAX_CAPTURE_BYTES {
            let mut start = content.len() - MAX_CAPTURE_BYTES;
            while start < content.len() && !content.is_char_boundary(start) {
                start += 1;
            }
            content = content[start..].to_owned();
        }
        Ok(BlockCaptureResult {
            content,
            format: params.format,
            cols,
            rows,
        })
    }

    pub fn block_exit_watcher(
        &self,
        principal: Principal,
        block_id: BlockId,
    ) -> Result<watch::Receiver<ExitState>, RpcError> {
        let rt = self.block_runtime_with_cap(principal, block_id, Capability::Read)?;
        Ok(rt.exit_watcher())
    }

    pub fn block_set_label(
        &self,
        principal: Principal,
        params: BlockSetLabelParams,
    ) -> Result<BlockView, RpcError> {
        let label = normalize_label(params.label)?;
        let (session_id, rev, view) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut found = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&params.block) {
                        found = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let (si, wi) = found.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("block not found: {}", params.block),
                )
            })?;
            inner.require_capability(principal, params.block, Capability::Lifecycle)?;
            let session = &mut inner.sessions[si];
            let block = session.windows[wi]
                .blocks
                .get_mut(&params.block)
                .expect("block present");
            block.label = label;
            let view = block.view();
            session.revision += 1;
            (session.id, session.revision, view)
        };
        self.emit_event(
            "block.updated",
            json!({ "session": session_id, "block": view.id, "revision": rev }),
        );
        Ok(view)
    }

    pub fn block_respawn(
        self: &Arc<Self>,
        principal: Principal,
        params: BlockRespawnParams,
    ) -> Result<BlockView, RpcError> {
        let requested_no_sandbox = params.no_sandbox || params.sandboxed == Some(false);
        check_no_sandbox(principal, requested_no_sandbox)?;
        check_sandbox_policy(principal, &params.sandbox_policy)?;

        let (
            prev_runtime,
            prev_argv,
            cols,
            rows,
            prev_sandboxed,
            prev_policy,
            caller_policy,
            token,
            creator,
            prev_safe_env,
            prev_agent_name,
            prev_agent_session_id,
        ) = {
            let inner = self.inner.lock().expect("state lock poisoned");
            let mut info = None;
            'outer: for s in &inner.sessions {
                for w in &s.windows {
                    if let Some(b) = w.blocks.get(&params.block) {
                        inner.require_capability(principal, params.block, Capability::Lifecycle)?;
                        let (c, r) = b.runtime.dims();
                        let caller_pol = match principal {
                            Principal::Block(caller) => inner.find_block_sandbox_policy(caller),
                            _ => None,
                        };
                        info = Some((
                            Arc::clone(&b.runtime),
                            b.runtime.raw_argv.clone(),
                            c,
                            r,
                            b.runtime.sandboxed,
                            b.sandbox_policy.clone(),
                            caller_pol,
                            b.token.clone(),
                            b.creator,
                            b.safe_env.clone(),
                            b.agent_name.clone(),
                            b.agent_session_id.clone(),
                        ));
                        break 'outer;
                    }
                }
            }
            info.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("block not found: {}", params.block),
                )
            })?
        };

        // Refresh foreground process + live cwd off-lock so we get the latest
        // directory and active agent status right before respawning.
        let _ = prev_runtime.refresh_foreground();
        let fg_snap = prev_runtime.foreground_snapshot();
        let live_cwd = prev_runtime.effective_cwd().to_string_lossy().into_owned();
        let initial_vt = {
            let (vt, _) = prev_runtime.export_primary_vt_for_snapshot();
            (!vt.is_empty()).then_some(vt)
        };

        let effective_no_sandbox = match params.sandboxed {
            Some(want_sandbox) => !want_sandbox,
            None if params.no_sandbox => true,
            None => !prev_sandboxed && principal == Principal::Owner,
        };

        // Preserve safe environment variables (e.g. CLAUDE_CONFIG_DIR, CODEX_HOME)
        // across respawn while letting explicit `params.env` override them.
        let mut merged_env = prev_safe_env;

        // Detect an actively running coding agent in the live foreground chain
        // (works with or without `nd7 init` hooks) and capture its exact
        // kernel launch image (`exec_path`, `argv`, `envp`) BEFORE stopping it.
        let live_agent = if params.argv.is_none() {
            detect_live_agent_process(prev_agent_name.as_deref(), &prev_argv, &fg_snap)
        } else {
            None
        };
        let live_launch = live_agent
            .as_ref()
            .and_then(|(_, pid)| inspect_process_launch(*pid));

        // Carry over the live agent process's exact environment (e.g. `claudep`'s
        // `CLAUDE_CONFIG_DIR`, `PATH`, `VIRTUAL_ENV`) strictly in memory for this
        // respawn, while persisting ONLY allowlisted non-secret keys in `safe_env`.
        if let Some(ref launch) = live_launch {
            for (k, v) in &launch.env {
                merged_env.insert(k.clone(), v.clone());
            }
        }
        merged_env.extend(params.env);
        let safe_env = filter_safe_env(&merged_env);

        let mut live_exec_paths: Vec<String> = Vec::new();
        if let Some(ref fg) = fg_snap.foreground {
            if let Some(ref p) = fg.invoked_path {
                live_exec_paths.push(p.clone());
            }
            if let Some(ref p) = fg.path {
                live_exec_paths.push(p.clone());
            }
        }
        for anc in &fg_snap.ancestors {
            if let Some(ref p) = anc.invoked_path {
                live_exec_paths.push(p.clone());
            }
            if let Some(ref p) = anc.path {
                live_exec_paths.push(p.clone());
            }
        }
        let live_exec_refs: Vec<&str> = live_exec_paths.iter().map(String::as_str).collect();

        let path_env = merged_env
            .get("PATH")
            .cloned()
            .or_else(|| std::env::var("PATH").ok());

        // Resolve the executable we will relaunch (preferring the exact kernel
        // `exec_path` captured from the live process, falling back to PATH/home).
        let agent_relaunch_plan: Option<(String, u32, PathBuf, Vec<String>)> =
            if let Some((agent_name, agent_pid)) = live_agent {
                if let Some(ref launch) = live_launch {
                    let live_args = launch
                        .argv
                        .get(1..)
                        .map(|s| s.to_vec())
                        .unwrap_or_default();
                    Some((agent_name, agent_pid, launch.exec_path.clone(), live_args))
                } else {
                    resolve_agent_binary(
                        &agent_name,
                        path_env.as_deref(),
                        Some(&self.home),
                        &live_exec_refs,
                    )
                    .map(|bin| (agent_name, agent_pid, bin, Vec::new()))
                }
            } else {
                None
            };

        // Gracefully exit the running agent via Ctrl+C so it flushes its
        // transcript and prints any resume session ID (`claude --resume <id>`,
        // `codex resume <id>`, etc.), then terminate the outer shell runtime.
        let mut terminated_old_before_spawn = false;
        let mut ctrl_c_exited = false;
        let mut exit_delta_output = String::new();
        if let Some((_, agent_pid, _, _)) = &agent_relaunch_plan {
            prev_runtime.suppress_exit_notifications();
            let (exited, output) = prev_runtime.exit_foreground_agent_via_ctrl_c(
                *agent_pid,
                std::time::Duration::from_millis(1600),
            );
            ctrl_c_exited = exited;
            exit_delta_output = output;
            remove_pid_marker(&self.run_dir, prev_runtime.pid());
            prev_runtime.terminate_with_grace(std::time::Duration::from_millis(500));
            terminated_old_before_spawn = true;
        }

        let mut resumed_agent = false;
        let mut effective_agent_name: Option<String> = None;
        let mut effective_agent_session_id: Option<String> = None;
        let mut raw_argv_override: Option<Vec<String>> = None;

        let argv: Option<Vec<String>> = if let Some(explicit_argv) = params.argv {
            Some(explicit_argv)
        } else if let Some((agent_name, _, exec_path, live_args)) = agent_relaunch_plan {
            // 1. Prefer the exact resume session ID printed by the agent on Ctrl+C exit
            //    (works even without `nd7 init` hooks and proves a saved session exists).
            let printed_resume = extract_resume_session_id_from_output(&exit_delta_output);
            let resume_sid: Option<String> = if let Some((_, sid)) = printed_resume {
                Some(sid)
            } else if ctrl_c_exited && agent_prints_resume_on_ctrl_c(&agent_name) {
                // Agent exited cleanly on Ctrl+C and printed NO resume command
                // (e.g. a brand-new 0-token Claude/claudep session): launch fresh!
                None
            } else {
                prev_agent_session_id.clone()
            };

            let wrap_in_login_shell = prev_argv.is_empty();
            let candidate = build_live_agent_respawn_argv(
                &agent_name,
                &exec_path,
                &live_args,
                resume_sid.as_deref(),
                wrap_in_login_shell,
                &self.home,
                &self.nd7_bin,
            );
            if let Some(relaunch_argv) = candidate {
                resumed_agent = true;
                effective_agent_name = Some(agent_name);
                effective_agent_session_id = resume_sid;
                raw_argv_override = Some(if wrap_in_login_shell {
                    Vec::new()
                } else {
                    prev_argv.clone()
                });
                Some(relaunch_argv)
            } else {
                (!prev_argv.is_empty()).then_some(prev_argv)
            }
        } else {
            (!prev_argv.is_empty()).then_some(prev_argv)
        };

        let cwd = params.cwd.or(Some(live_cwd));

        let effective_policy = match principal {
            Principal::Block(_) => {
                let base = tighten_sandbox_policy(caller_policy, prev_policy, &self.home);
                tighten_sandbox_policy(base, params.sandbox_policy, &self.home)
            }
            Principal::Owner => params.sandbox_policy.or(prev_policy),
            Principal::ApproveDelegate(_) => {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "approve delegate cannot respawn blocks",
                ));
            }
        };
        let saved_policy = effective_policy.clone();
        let explicit_no_sandbox = principal == Principal::Owner && effective_no_sandbox;

        let new_rt = self.spawn_block_runtime(SpawnOpts {
            block_id: params.block,
            creator,
            argv,
            raw_argv_override,
            cwd,
            cols: Some(cols),
            rows: Some(rows),
            no_sandbox: effective_no_sandbox,
            sandbox_policy: effective_policy,
            env: merged_env,
            token: token.clone(),
            initial_vt,
        })?;
        let new_proc_id = new_rt.process_identity();

        let commit_res: Result<
            (Arc<BlockRuntime>, SessionId, u64, BlockView),
            (Arc<BlockRuntime>, bool, RpcError),
        > = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut found = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&params.block) {
                        found = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            match found {
                None => Err((
                    new_rt,
                    true,
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("block not found: {}", params.block),
                    ),
                )),
                Some((si, wi)) => {
                    if let Err(err) =
                        inner.require_capability(principal, params.block, Capability::Lifecycle)
                    {
                        Err((new_rt, false, err))
                    } else {
                        let session = &mut inner.sessions[si];
                        let block = session.windows[wi]
                            .blocks
                            .get_mut(&params.block)
                            .expect("block present");
                        let old = std::mem::replace(&mut block.runtime, new_rt);
                        block.sandbox_policy = saved_policy;
                        block.explicit_no_sandbox = explicit_no_sandbox;
                        block.safe_env = safe_env;
                        block.attention_state = AgentAttentionState::Unknown;
                        if resumed_agent {
                            block.agent_name = effective_agent_name;
                            block.agent_session_id = effective_agent_session_id;
                        } else {
                            block.agent_name = None;
                            block.agent_session_id = None;
                        }
                        let view = block.view();
                        session.revision += 1;
                        let sid = session.id;
                        let rev = session.revision;
                        inner.tokens.insert(token, (params.block, new_proc_id));
                        Ok((old, sid, rev, view))
                    }
                }
            }
        };
        let (old_rt, session_id, rev, view) = match commit_res {
            Ok(v) => v,
            Err((rt, block_gone, err)) => {
                if block_gone {
                    self.cleanup_block_policy_files_locked(params.block, Some(rt.pid()));
                } else {
                    remove_pid_marker(&self.run_dir, rt.pid());
                }
                rt.terminate();
                return Err(err);
            }
        };

        if !terminated_old_before_spawn || old_rt.runtime_gen() != prev_runtime.runtime_gen() {
            old_rt.suppress_exit_notifications();
            remove_pid_marker(&self.run_dir, old_rt.pid());
            old_rt.terminate();
        }
        self.emit_event(
            "block.respawned",
            json!({
                "session": session_id,
                "block": view.id,
                "revision": rev,
                "resumed_agent": resumed_agent,
            }),
        );
        Ok(view)
    }

    /// Updates a block's 5-state agent attention status.
    ///
    /// Security rule (F4): a `Principal::Block(caller)` may ONLY report status
    /// for its own `caller` block (never sibling or child blocks). `Principal::Owner`
    /// may report for any block.
    pub fn block_report_status(
        &self,
        principal: Principal,
        params: BlockReportStatusParams,
    ) -> Result<BlockView, RpcError> {
        match principal {
            Principal::Owner => {}
            Principal::Block(caller) if caller == params.block => {}
            Principal::Block(_) | Principal::ApproveDelegate(_) => {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "block.report_status is only permitted for the caller's own block",
                ));
            }
        }
        let agent = normalize_label(params.agent)?;
        let agent_session_id = normalize_label(params.agent_session_id)?;

        let (session_id, window_id, view) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut found = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&params.block) {
                        found = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let (si, wi) = found.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("block not found: {}", params.block),
                )
            })?;
            let session = &mut inner.sessions[si];
            let window_id = session.windows[wi].id;
            let block = session.windows[wi]
                .blocks
                .get_mut(&params.block)
                .expect("block present");

            let prev_state = block.attention_state;
            block.attention_state = params.state;
            if let Some(a) = agent {
                block.agent_name = Some(a);
            }
            if let Some(asid) = agent_session_id {
                block.agent_session_id = Some(asid);
            }
            if params.state != prev_state {
                block.state_change_seq += 1;
                if prev_state == AgentAttentionState::Working
                    && params.state == AgentAttentionState::Done
                {
                    block.completion_seq += 1;
                }
                session.revision += 1;
            }
            let view = block.view();
            (session.id, window_id, view)
        };

        self.emit_event(
            "block.status_changed",
            json!({
                "session": session_id,
                "window": window_id,
                "block": view.id,
                "state": view.attention_state,
                "agent": view.agent_name,
                "state_change_seq": view.state_change_seq,
                "completion_seq": view.completion_seq,
            }),
        );
        Ok(view)
    }

    /// Applies an in-band terminal status transition (`OSC 7501` program status
    /// or `OSC 9;4` progress pause fallback) observed on a block's PTY stream.
    /// Emits `block.status_changed` only when state or agent identity actually
    /// changes so repeated TUI redraws never flood subscribers.
    pub fn apply_terminal_status(
        &self,
        block_id: BlockId,
        new_state: AgentAttentionState,
        agent: Option<String>,
    ) {
        let changed = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut found = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&block_id) {
                        found = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let Some((si, wi)) = found else {
                return;
            };
            let session = &mut inner.sessions[si];
            let window_id = session.windows[wi].id;
            let block = session.windows[wi]
                .blocks
                .get_mut(&block_id)
                .expect("block present");

            let prev_state = block.attention_state;
            let state_changed = new_state != prev_state;
            let agent_changed = match agent {
                Some(ref a) if !a.is_empty() && block.agent_name.as_deref() != Some(a.as_str()) => {
                    block.agent_name = Some(a.clone());
                    true
                }
                _ => false,
            };
            if !state_changed && !agent_changed {
                None
            } else {
                if state_changed {
                    block.attention_state = new_state;
                    block.state_change_seq += 1;
                    if prev_state == AgentAttentionState::Working
                        && new_state == AgentAttentionState::Done
                    {
                        block.completion_seq += 1;
                    }
                }
                session.revision += 1;
                Some((session.id, window_id, block.view()))
            }
        };

        if let Some((session_id, window_id, view)) = changed {
            self.emit_event(
                "block.status_changed",
                json!({
                    "session": session_id,
                    "window": window_id,
                    "block": view.id,
                    "state": view.attention_state,
                    "agent": view.agent_name,
                    "state_change_seq": view.state_change_seq,
                    "completion_seq": view.completion_seq,
                }),
            );
        }
    }

    // --- Owner-only capability grants (F4) ---

    pub fn grant_add(
        &self,
        principal: Principal,
        params: GrantModifyParams,
    ) -> Result<GrantEntry, RpcError> {
        require_owner(principal, "grant.add")?;
        if params.capabilities.is_empty() {
            return Err(RpcError::new(
                ErrorCode::InvalidParams,
                "grant.add requires at least one capability",
            ));
        }

        let entry = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            if !inner.block_exists(params.target_block) {
                return Err(RpcError::new(
                    ErrorCode::NotFound,
                    format!("target block not found: {}", params.target_block),
                ));
            }
            if !inner.block_exists(params.grantee_block) {
                return Err(RpcError::new(
                    ErrorCode::NotFound,
                    format!("grantee block not found: {}", params.grantee_block),
                ));
            }
            let set = inner
                .grants
                .entry((params.target_block, params.grantee_block))
                .or_default();
            for &cap in &params.capabilities {
                set.insert(cap);
            }
            GrantEntry {
                target_block: params.target_block,
                grantee_block: params.grantee_block,
                capabilities: set.iter().copied().collect(),
            }
        };

        self.audit.record_grant_change(
            "add",
            params.target_block,
            params.grantee_block,
            &params.capabilities,
        );
        Ok(entry)
    }

    pub fn grant_remove(
        &self,
        principal: Principal,
        params: GrantModifyParams,
    ) -> Result<GrantRemoveResult, RpcError> {
        require_owner(principal, "grant.remove")?;
        if params.capabilities.is_empty() {
            return Err(RpcError::new(
                ErrorCode::InvalidParams,
                "grant.remove requires at least one capability",
            ));
        }

        let remaining = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let key = (params.target_block, params.grantee_block);
            if let Some(set) = inner.grants.get_mut(&key) {
                for &cap in &params.capabilities {
                    set.remove(&cap);
                }
                let rem: Vec<Capability> = set.iter().copied().collect();
                if rem.is_empty() {
                    inner.grants.remove(&key);
                }
                rem
            } else {
                Vec::new()
            }
        };

        self.audit.record_grant_change(
            "remove",
            params.target_block,
            params.grantee_block,
            &params.capabilities,
        );
        Ok(GrantRemoveResult {
            target_block: params.target_block,
            grantee_block: params.grantee_block,
            remaining,
        })
    }

    pub fn grant_list(
        &self,
        principal: Principal,
        params: GrantListParams,
    ) -> Result<GrantListResult, RpcError> {
        require_owner(principal, "grant.list")?;
        let inner = self.inner.lock().expect("state lock poisoned");
        let grants = inner
            .grants
            .iter()
            .filter(|((t, g), _)| {
                params.target_block.is_none_or(|want| *t == want)
                    && params.grantee_block.is_none_or(|want| *g == want)
            })
            .map(|((target_block, grantee_block), caps)| GrantEntry {
                target_block: *target_block,
                grantee_block: *grantee_block,
                capabilities: caps.iter().copied().collect(),
            })
            .collect();
        Ok(GrantListResult { grants })
    }
}

fn encode_input_parts(rt: &BlockRuntime, parts: &[InputPart]) -> Result<Vec<u8>, RpcError> {
    let mut buf = Vec::new();
    for part in parts {
        match part {
            InputPart::Paste { text } => {
                buf.extend_from_slice(&rt.encode_paste(text));
            }
            InputPart::Key { key } => {
                let encoded = rt
                    .encode_key(key)
                    .map_err(|msg| RpcError::new(ErrorCode::InvalidParams, msg))?;
                buf.extend_from_slice(&encoded);
            }
            InputPart::Raw { bytes_b64 } => {
                let raw = BASE64.decode(bytes_b64).map_err(|e| {
                    RpcError::new(ErrorCode::InvalidParams, format!("invalid base64: {e}"))
                })?;
                buf.extend_from_slice(&raw);
            }
        }
    }
    Ok(buf)
}

fn layout_contains_split(node: &LayoutNode, target: SplitId) -> bool {
    match node {
        LayoutNode::Leaf { .. } => false,
        LayoutNode::Split {
            id, first, second, ..
        } => {
            *id == target
                || layout_contains_split(first, target)
                || layout_contains_split(second, target)
        }
    }
}

fn require_owner(principal: Principal, action: &str) -> Result<(), RpcError> {
    if principal != Principal::Owner {
        return Err(RpcError::new(
            ErrorCode::PermissionDenied,
            format!("{action} is only permitted on owner.sock"),
        ));
    }
    Ok(())
}

fn check_no_sandbox(principal: Principal, no_sandbox: bool) -> Result<(), RpcError> {
    if no_sandbox && principal != Principal::Owner {
        return Err(RpcError::new(
            ErrorCode::PermissionDenied,
            "--no-sandbox is only permitted on owner.sock",
        ));
    }
    Ok(())
}

fn normalize_label(label: Option<String>) -> Result<Option<String>, RpcError> {
    match label {
        None => Ok(None),
        Some(s) if s.is_empty() => Ok(None),
        Some(s) => {
            validate_label(&s)
                .map_err(|e| RpcError::new(ErrorCode::InvalidParams, e.to_string()))?;
            Ok(Some(s))
        }
    }
}

pub(crate) fn generate_token() -> String {
    let mut bytes = [0u8; 32];
    OsRng.fill_bytes(&mut bytes);
    let mut out = String::with_capacity(64);
    for b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_sandbox_is_denied_for_block_principal() {
        let block = BlockId::new_v7();
        assert!(check_no_sandbox(Principal::Owner, true).is_ok());
        assert!(check_no_sandbox(Principal::Block(block), false).is_ok());
        let err = check_no_sandbox(Principal::Block(block), true).unwrap_err();
        assert_eq!(err.code, ErrorCode::PermissionDenied);
    }

    #[test]
    fn token_is_256_bit_hex_and_unique() {
        let a = generate_token();
        let b = generate_token();
        assert_eq!(a.len(), 64);
        assert!(a.chars().all(|c| c.is_ascii_hexdigit()));
        assert_ne!(a, b);
    }

    #[test]
    fn creator_chain_and_grants_enforce_least_privilege() {
        let parent = BlockId::new_v7();
        let sibling = BlockId::new_v7();
        let child = BlockId::new_v7();
        let grandchild = BlockId::new_v7();

        let mut inner = InnerState::default();
        inner.creators.insert(parent, None);
        inner.creators.insert(sibling, None);
        inner.creators.insert(child, Some(parent));
        inner.creators.insert(grandchild, Some(child));

        // Self and transitive created descendants have full capabilities.
        for cap in [Capability::Read, Capability::Input, Capability::Lifecycle] {
            assert!(inner.has_capability(Principal::Owner, sibling, cap));
            assert!(inner.has_capability(Principal::Block(parent), parent, cap));
            assert!(inner.has_capability(Principal::Block(parent), child, cap));
            assert!(inner.has_capability(Principal::Block(parent), grandchild, cap));
            // Sibling and parent are denied to child/parent respectively without grant.
            assert!(!inner.has_capability(Principal::Block(parent), sibling, cap));
            assert!(!inner.has_capability(Principal::Block(child), parent, cap));
            assert!(!inner.has_capability(Principal::Block(child), sibling, cap));
        }

        // Explicit grant gives only the granted capability.
        inner
            .grants
            .entry((sibling, parent))
            .or_default()
            .insert(Capability::Read);
        assert!(inner.has_capability(Principal::Block(parent), sibling, Capability::Read));
        assert!(!inner.has_capability(Principal::Block(parent), sibling, Capability::Input));
        // Child does NOT inherit parent's grants (no-widening).
        assert!(!inner.has_capability(Principal::Block(child), sibling, Capability::Read));
    }

    #[test]
    fn tighten_sandbox_policy_is_strictly_monotonic() {
        let home = PathBuf::from("/Users/tester");
        let caller = SandboxPolicySpec {
            allow_write_paths: vec!["/tmp/allowed".to_owned()],
            deny_write_paths: vec!["/tmp/secret".to_owned()],
            allow_network: Some(false),
            allow_keychain: Some(true),
            allow_ssh_agent: Some(false),
        };
        // Attempting to widen network/ssh_agent or add /etc to allow_write_paths fails to widen.
        let widening_req = SandboxPolicySpec {
            allow_write_paths: vec!["/tmp/allowed/sub".to_owned(), "/etc".to_owned()],
            deny_write_paths: vec!["/tmp/extra-deny".to_owned()],
            allow_network: Some(true),
            allow_keychain: Some(false),
            allow_ssh_agent: Some(true),
        };
        let eff = tighten_sandbox_policy(Some(caller.clone()), Some(widening_req), &home).unwrap();
        assert_eq!(eff.allow_network, Some(false));
        assert_eq!(eff.allow_keychain, Some(false));
        assert_eq!(eff.allow_ssh_agent, Some(false));
        assert!(eff.deny_write_paths.iter().any(|p| p.ends_with("/secret")));
        assert!(eff.deny_write_paths.iter().any(|p| p.ends_with("/extra-deny")));
        assert!(eff.allow_write_paths.iter().any(|p| p.ends_with("/allowed/sub")));
        assert!(!eff.allow_write_paths.iter().any(|p| p.contains("/etc")));

        // `None` requested inherits caller policy verbatim.
        let inherited = tighten_sandbox_policy(Some(caller), None, &home).unwrap();
        assert_eq!(inherited.allow_network, Some(false));
        assert_eq!(inherited.allow_ssh_agent, Some(false));
    }

    #[test]
    fn validate_terminal_dims_and_policy_nul_reject_bad_inputs() {
        assert!(validate_terminal_dims(Some(80), Some(24)).is_ok());
        assert!(validate_terminal_dims(Some(MAX_COLS), Some(256)).is_ok());
        assert_eq!(
            validate_terminal_dims(Some(MAX_COLS + 1), Some(24))
                .unwrap_err()
                .code,
            ErrorCode::InvalidParams
        );
        assert_eq!(
            validate_terminal_dims(Some(80), Some(MAX_ROWS + 1))
                .unwrap_err()
                .code,
            ErrorCode::InvalidParams
        );
        assert_eq!(
            validate_terminal_dims(Some(1024), Some(512))
                .unwrap_err()
                .code,
            ErrorCode::InvalidParams
        );

        let nul_policy = Some(SandboxPolicySpec {
            deny_write_paths: vec!["/tmp/a\0b".to_owned()],
            ..Default::default()
        });
        assert_eq!(
            check_sandbox_policy(Principal::Owner, &nul_policy)
                .unwrap_err()
                .code,
            ErrorCode::InvalidParams
        );
    }

    #[test]
    fn is_agent_active_for_resume_distinguishes_live_agent_from_idle_shell() {
        let idle_zsh = ForegroundSnapshot {
            generation: 1,
            foreground: Some(nd7_proto::layout::ProcessInfo {
                pid: 100,
                name: "zsh".to_owned(),
                argv0: None,
                invoked_path: None,
                path: None,
                script: None,
                cwd: Some("/tmp".to_owned()),
                sandboxed: false,
            }),
            ancestors: Vec::new(),
        };
        assert!(!is_agent_active_for_resume("claude", &[], &idle_zsh));

        let running_node_claude = ForegroundSnapshot {
            generation: 2,
            foreground: Some(nd7_proto::layout::ProcessInfo {
                pid: 200,
                name: "node".to_owned(),
                argv0: None,
                invoked_path: None,
                path: None,
                script: Some("cli.js".to_owned()),
                cwd: Some("/tmp".to_owned()),
                sandboxed: false,
            }),
            ancestors: vec![nd7_proto::layout::ProcessInfo {
                pid: 100,
                name: "zsh".to_owned(),
                argv0: None,
                invoked_path: None,
                path: None,
                script: None,
                cwd: Some("/tmp".to_owned()),
                sandboxed: false,
            }],
        };
        assert!(is_agent_active_for_resume(
            "claude",
            &[],
            &running_node_claude
        ));

        let direct_argv = vec!["/usr/local/bin/claude".to_owned()];
        assert!(is_agent_active_for_resume("claude", &direct_argv, &idle_zsh));
    }
}
