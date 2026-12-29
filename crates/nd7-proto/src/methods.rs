//! Typed RPC method definitions and `schemars` JSON Schema generation for `help.all`.

use std::collections::BTreeMap;

use schemars::{JsonSchema, schema_for};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{
    id::{BlockId, DelegateId, SessionId, SplitId, WindowId},
    layout::{
        AgentAttentionState, BlockView, FocusDirection, SessionSummary, SessionView, SplitSide,
    },
    permissions::{
        PermissionCancelParams, PermissionIssueDelegateTokenParams,
        PermissionIssueDelegateTokenResult, PermissionListParams, PermissionListResult,
        PermissionMarkConsumedParams, PermissionMarkConsumedResult, PermissionMyPermissionsParams,
        PermissionMyPermissionsResult, PermissionRequestParams, PermissionRequestView,
        PermissionResolveParams, PermissionWaitParams,
    },
};

/// Empty parameter object for parameterless methods.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct EmptyParams {}

// --- Server & discovery ---

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ServerVersionResult {
    pub version: String,
    pub protocol_version: u32,
    pub pid: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audit_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sandbox_backend: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quic_supported: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub linger_enabled: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PrincipalInfo {
    Owner,
    Block { block_id: BlockId },
    ApproveDelegate { delegate_id: DelegateId },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ServerWhoamiResult {
    pub principal: PrincipalInfo,
    pub uid: u32,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ServerStopParams {
    /// When `true`, delete any persisted session snapshot instead of saving on shutdown.
    #[serde(default)]
    pub discard: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ServerStopResult {
    pub stopped: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ServerSnapshotResult {
    pub path: String,
    pub sessions: usize,
    pub windows: usize,
    pub blocks: usize,
    pub vt_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct MethodDoc {
    pub name: String,
    pub description: String,
    pub params_schema: Value,
    pub result_schema: Value,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct HelpAllResult {
    pub methods: Vec<MethodDoc>,
}

// --- Sessions & windows ---

/// Optional fine-grained sandbox policy overrides supplied by the owner when
/// spawning or respawning a sandboxed block.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SandboxPolicySpec {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub allow_write_paths: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub deny_write_paths: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub allow_network: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub allow_keychain: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub allow_ssh_agent: Option<bool>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionCreateParams {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub argv: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cols: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rows: Option<u16>,
    #[serde(default)]
    pub no_sandbox: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sandbox_policy: Option<SandboxPolicySpec>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SessionCreateResult {
    pub session: SessionView,
    pub window_id: WindowId,
    pub block_id: BlockId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionListResult {
    pub sessions: Vec<SessionSummary>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionViewParams {
    pub session: SessionId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionDestroyParams {
    pub session: SessionId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionDestroyResult {
    pub destroyed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionSetLabelParams {
    pub session: SessionId,
    #[serde(default)]
    pub label: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct WindowSetLabelParams {
    pub session: SessionId,
    pub window: WindowId,
    #[serde(default)]
    pub label: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionNewWindowParams {
    pub session: SessionId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub argv: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cols: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rows: Option<u16>,
    #[serde(default = "default_true")]
    pub focus: bool,
    #[serde(default)]
    pub no_sandbox: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sandbox_policy: Option<SandboxPolicySpec>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SessionNewWindowResult {
    pub session: SessionView,
    pub window_id: WindowId,
    pub block_id: BlockId,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SessionNewSplitParams {
    pub block: BlockId,
    #[serde(default = "default_split_side")]
    pub direction: SplitSide,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ratio: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub argv: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cols: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rows: Option<u16>,
    #[serde(default = "default_true")]
    pub focus: bool,
    #[serde(default)]
    pub no_sandbox: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sandbox_policy: Option<SandboxPolicySpec>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SessionNewSplitResult {
    pub session: SessionView,
    pub window_id: WindowId,
    pub split_id: SplitId,
    pub block_id: BlockId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionCloseWindowParams {
    pub session: SessionId,
    pub window: WindowId,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SessionCloseWindowResult {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session: Option<SessionView>,
    pub session_destroyed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionFocusBlockParams {
    pub block: BlockId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionFocusDirectionParams {
    pub session: SessionId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window: Option<WindowId>,
    pub direction: FocusDirection,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionZoomBlockParams {
    pub block: BlockId,
    /// When omitted, toggles zoom on `block`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub zoomed: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct SessionResizePaneParams {
    pub split: SplitId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ratio: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delta: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionSwapBlocksParams {
    pub a: BlockId,
    pub b: BlockId,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionReorderParams {
    pub session: SessionId,
    /// 0-based destination index in the session list (clamped to valid bounds).
    pub index: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct WindowMoveParams {
    pub window: WindowId,
    pub target_session: SessionId,
    /// 0-based destination index inside `target_session.windows`.
    /// When omitted, appends to the end of `target_session`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub index: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct WindowMoveResult {
    pub target_session: SessionView,
    /// Updated source session when moving across sessions; `None` for same-session
    /// reorder or when the source session was destroyed because its last window moved.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_session: Option<SessionView>,
    pub source_session_destroyed: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionAttachParams {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session: Option<SessionId>,
    #[serde(default)]
    pub all: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct SessionAttachResult {
    pub subscribed: bool,
    pub current_seq: u64,
}

// --- Blocks ---

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct BlockCloseParams {
    pub block: BlockId,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct BlockCloseResult {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session: Option<SessionView>,
    pub session_destroyed: bool,
}

/// One atomic segment of terminal input in [`BlockInputParams`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum InputPart {
    /// Text encoded as terminal paste (honoring bracketed paste mode).
    Paste { text: String },
    /// Named key (e.g. `Enter`, `Tab`, `Escape`, `C-c`, `Up`, `F1`).
    Key { key: String },
    /// Raw bytes encoded as standard base64, written directly to the PTY.
    Raw { bytes_b64: String },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct BlockInputParams {
    pub block: BlockId,
    pub parts: Vec<InputPart>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct BlockInputResult {
    pub bytes_written: usize,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum CaptureFormat {
    #[default]
    Text,
    Vt,
    /// Plain text with soft-wrapped terminal rows rejoined using libnd7term row wrap flags.
    Unwrapped,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct BlockCaptureParams {
    pub block: BlockId,
    #[serde(default)]
    pub format: CaptureFormat,
    #[serde(default)]
    pub trim: bool,
    #[serde(default)]
    pub unwrap: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct BlockCaptureResult {
    pub content: String,
    pub format: CaptureFormat,
    pub cols: u16,
    pub rows: u16,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct BlockWaitParams {
    pub block: BlockId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_ms: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct BlockWaitResult {
    pub block: BlockId,
    pub exited: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
    pub timed_out: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct BlockSetLabelParams {
    pub block: BlockId,
    #[serde(default)]
    pub label: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct BlockRespawnParams {
    pub block: BlockId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub argv: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default)]
    pub no_sandbox: bool,
    /// Explicit sandbox override (`Some(true)` forces sandboxed, `Some(false)`
    /// forces unsandboxed, `None` preserves existing `no_sandbox` / previous behavior).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sandboxed: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sandbox_policy: Option<SandboxPolicySpec>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct BlockReportStatusParams {
    pub block: BlockId,
    pub state: AgentAttentionState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
}

// --- Capability grants (F4) ---

/// Grantable capability classes for block principals.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize, JsonSchema,
)]
#[serde(rename_all = "snake_case")]
pub enum Capability {
    /// Capture content, view/list sessions, stream events, and attach read-only data plane.
    Read,
    /// Inject input (`block.input`) and write binary `0x02`/`0x03` frames on data plane.
    Input,
    /// Split, spawn, close, respawn, and destroy blocks/windows/sessions.
    Lifecycle,
}

impl Capability {
    pub const fn as_str(self) -> &'static str {
        match self {
            Capability::Read => "read",
            Capability::Input => "input",
            Capability::Lifecycle => "lifecycle",
        }
    }
}

impl std::fmt::Display for Capability {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

impl std::str::FromStr for Capability {
    type Err = String;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.to_ascii_lowercase().as_str() {
            "read" => Ok(Capability::Read),
            "input" => Ok(Capability::Input),
            "lifecycle" => Ok(Capability::Lifecycle),
            _ => Err(format!(
                "unknown capability `{s}` (expected read, input, or lifecycle)"
            )),
        }
    }
}

/// One active capability grant from `target_block` to `grantee_block`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct GrantEntry {
    pub target_block: BlockId,
    pub grantee_block: BlockId,
    pub capabilities: Vec<Capability>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct GrantModifyParams {
    pub target_block: BlockId,
    pub grantee_block: BlockId,
    pub capabilities: Vec<Capability>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct GrantRemoveResult {
    pub target_block: BlockId,
    pub grantee_block: BlockId,
    pub remaining: Vec<Capability>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct GrantListParams {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_block: Option<BlockId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub grantee_block: Option<BlockId>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct GrantListResult {
    pub grants: Vec<GrantEntry>,
}

// --- Data plane handshake ---

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct DataAttachParams {
    pub block: BlockId,
    /// Last output sequence received before disconnect; allows gapless delta
    /// replay from the server's bounded replay ring instead of a full snapshot.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_seq: Option<u64>,
    /// Client understands `0x05` / `0x06` / `0x07` zstd-compressed data frames.
    #[serde(default)]
    pub accept_zstd: bool,
    /// Enable congestion-aware viewport snapshot-skip pacing for WAN/cellular links.
    #[serde(default)]
    pub remote_pacing: bool,
    /// Client understands `0x08` JSON link-status frames emitted by local `aimd`.
    #[serde(default)]
    pub accept_link_status: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct DataAttachResult {
    pub block: BlockId,
    pub cols: u16,
    pub rows: u16,
    #[serde(default)]
    pub snapshot_seq: u64,
    #[serde(default)]
    pub delta_resumed: bool,
}

// --- File staging / streaming upload (owner-only) ---

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct FileUploadParams {
    /// Original filename (sanitized server-side; extension preserved for agent MIME detection).
    pub filename: String,
    /// Exact uncompressed byte length of the file to be streamed.
    pub size: u64,
    /// Lowercase 64-char hex SHA-256 of the uncompressed file bytes.
    pub sha256: String,
    /// Optional target block ID (recorded in audit logs for attribution).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub block: Option<BlockId>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct FileUploadReadyResult {
    pub upload_id: String,
    pub max_chunk_bytes: usize,
    pub accepts_zstd: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct FileUploadCompleteResult {
    pub path: String,
    pub bytes: u64,
    pub sha256: String,
}

// --- Remote hosts & Edge Hub (Aim Roam, owner-only) ---

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum HostConnectionState {
    Connected,
    Connecting,
    Reconnecting,
    #[default]
    Disconnected,
    AuthFailed,
    #[serde(other)]
    Unknown,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum HostTransportKind {
    Quic,
    SshMux,
    #[default]
    None,
    #[serde(other)]
    Unknown,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct AttentionCounts {
    #[serde(default)]
    pub working: usize,
    #[serde(default)]
    pub blocked: usize,
    #[serde(default)]
    pub done: usize,
    #[serde(default)]
    pub idle: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct HostStatusView {
    pub name: String,
    pub ssh_target: String,
    pub state: HostConnectionState,
    pub transport: HostTransportKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rtt_ms: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_seen_ms: Option<u64>,
    #[serde(default)]
    pub reconnect_count: u64,
    #[serde(default)]
    pub session_count: usize,
    #[serde(default)]
    pub block_count: usize,
    #[serde(default)]
    pub attention: AttentionCounts,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sandbox_backend: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub linger_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
    #[serde(default)]
    pub autoconnect: bool,
    #[serde(default)]
    pub ad_hoc: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quic_port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quic_host: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct HostListResult {
    pub hosts: Vec<HostStatusView>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct HostAddParams {
    pub name: String,
    pub ssh_target: String,
    #[serde(default)]
    pub autoconnect: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quic_port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quic_host: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct HostRemoveParams {
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct HostRemoveResult {
    pub removed: bool,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct HostTargetParams {
    pub host: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct HostSessionsParams {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tag: Option<String>,
    #[serde(default)]
    pub include_local: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct HostSessionsEntry {
    pub host: String,
    pub is_local: bool,
    pub state: HostConnectionState,
    pub transport: HostTransportKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rtt_ms: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_seen_ms: Option<u64>,
    #[serde(default)]
    pub stale: bool,
    #[serde(default)]
    pub sessions: Vec<SessionSummary>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct HostSessionsResult {
    pub entries: Vec<HostSessionsEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct HostDoctorCheck {
    pub name: String,
    pub ok: bool,
    pub detail: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hint: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct HostDoctorResult {
    pub host: String,
    pub ssh_target: String,
    pub transport: HostTransportKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rtt_ms: Option<u32>,
    pub checks: Vec<HostDoctorCheck>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct HostUpgradeParams {
    pub host: String,
    /// Target version to install (e.g. `"0.1.0-canary.19"` or `"latest"`).
    /// Defaults to local `aimd`'s version when omitted.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    /// Optional local archive path (`aim-<ver>-linux-<arch>.tar.gz` or `Aim-<ver>-arm64.zip`)
    /// to stream directly instead of downloading from GitHub Releases.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archive_path: Option<String>,
    /// When `true`, install binaries on the remote host without restarting a running `aimd`.
    #[serde(default)]
    pub no_restart: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct HostUpgradeResult {
    pub host: String,
    pub ssh_target: String,
    pub os: String,
    pub arch: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previous_version: Option<String>,
    pub installed_version: String,
    pub install_path: String,
    pub restarted: bool,
    pub reconnected: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub linger_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<HostStatusView>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct RemoteIssueTicketParams {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quic_port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ttl_secs: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct RemoteIssueTicketResult {
    pub protocol_version: u32,
    pub server_version: String,
    pub os: String,
    pub arch: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub linger_enabled: Option<bool>,
    pub quic_port: u16,
    #[serde(default)]
    pub remote_addrs: Vec<String>,
    pub cert_spki_sha256: String,
    pub bootstrap_token: String,
    pub expires_in_secs: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct RemoteRevokeAllResult {
    pub revoked_connections: usize,
    pub revoked_credentials: usize,
}

fn default_true() -> bool {
    true
}

fn default_split_side() -> SplitSide {
    SplitSide::Right
}

fn doc<P: JsonSchema, R: JsonSchema>(name: &str, description: &str) -> MethodDoc {
    MethodDoc {
        name: name.to_owned(),
        description: description.to_owned(),
        params_schema: serde_json::to_value(schema_for!(P)).expect("params schema serializes"),
        result_schema: serde_json::to_value(schema_for!(R)).expect("result schema serializes"),
    }
}

/// Returns the complete self-describing method catalog served by `help.all`.
pub fn all_method_docs() -> Vec<MethodDoc> {
    vec![
        doc::<EmptyParams, ServerVersionResult>(
            "server.version",
            "Return server version, wire protocol version, and daemon PID.",
        ),
        doc::<EmptyParams, ServerWhoamiResult>(
            "server.whoami",
            "Return the authenticated principal (owner or block) and peer UID.",
        ),
        doc::<ServerStopParams, ServerStopResult>(
            "server.stop",
            "Stop aimd cleanly (saving a session snapshot unless discard=true), terminating all blocks and removing both Unix sockets (owner only).",
        ),
        doc::<EmptyParams, ServerSnapshotResult>(
            "server.snapshot",
            "Flush an immediate session and scrollback snapshot to disk (owner only).",
        ),
        doc::<EmptyParams, HelpAllResult>(
            "help.all",
            "List every RPC method with its description and JSON Schemas.",
        ),
        doc::<SessionCreateParams, SessionCreateResult>(
            "session.create",
            "Create a new session with an initial window and block.",
        ),
        doc::<EmptyParams, SessionListResult>(
            "session.list",
            "List all active sessions with window and block counts.",
        ),
        doc::<SessionViewParams, SessionView>(
            "session.view",
            "Return the full window, split-tree, and block hierarchy for a session.",
        ),
        doc::<SessionDestroyParams, SessionDestroyResult>(
            "session.destroy",
            "Destroy a session and terminate all of its blocks.",
        ),
        doc::<SessionSetLabelParams, SessionView>(
            "session.set_label",
            "Set or clear a session's mutable label (<= 128 chars, no control chars).",
        ),
        doc::<WindowSetLabelParams, SessionView>(
            "window.set_label",
            "Set or clear a window's mutable label (<= 128 chars, no control chars).",
        ),
        doc::<SessionNewWindowParams, SessionNewWindowResult>(
            "session.new_window",
            "Create a new window (tab) with an initial block inside a session.",
        ),
        doc::<SessionNewSplitParams, SessionNewSplitResult>(
            "session.new_split",
            "Split an existing block in the given direction and spawn a new block.",
        ),
        doc::<SessionCloseWindowParams, SessionCloseWindowResult>(
            "session.close_window",
            "Close a window and its blocks; destroys the session if it was the last window.",
        ),
        doc::<SessionFocusBlockParams, SessionView>(
            "session.focus_block",
            "Focus a specific block and make its window active.",
        ),
        doc::<SessionFocusDirectionParams, SessionView>(
            "session.focus_direction",
            "Move focus to the adjacent block in the given direction.",
        ),
        doc::<SessionZoomBlockParams, SessionView>(
            "session.zoom_block",
            "Toggle or explicitly set zoom state for a block within its window.",
        ),
        doc::<SessionResizePaneParams, SessionView>(
            "session.resize_pane",
            "Adjust a split container's ratio (absolute or relative delta).",
        ),
        doc::<SessionSwapBlocksParams, SessionView>(
            "session.swap_blocks",
            "Swap two blocks' positions in the same window's split tree.",
        ),
        doc::<SessionReorderParams, SessionListResult>(
            "session.reorder",
            "Move a session to a 0-based index in the session list (owner only).",
        ),
        doc::<WindowMoveParams, WindowMoveResult>(
            "window.move",
            "Reorder a window within its session or move it to another session at a 0-based index (owner only).",
        ),
        doc::<SessionAttachParams, SessionAttachResult>(
            "session.attach",
            "Subscribe this control connection to monotonic server event frames.",
        ),
        doc::<BlockCloseParams, BlockCloseResult>(
            "block.close",
            "Terminate and remove a block, collapsing its parent split (or closing the window/session).",
        ),
        doc::<BlockInputParams, BlockInputResult>(
            "block.input",
            "Deliver an atomic sequence of paste, key, and raw input parts to a block's PTY.",
        ),
        doc::<BlockCaptureParams, BlockCaptureResult>(
            "block.capture",
            "Capture a block's scrollback and visible screen as plain text or VT sequences.",
        ),
        doc::<BlockWaitParams, BlockWaitResult>(
            "block.wait",
            "Wait for a block's root process to exit, with optional timeout in milliseconds.",
        ),
        doc::<BlockSetLabelParams, BlockView>(
            "block.set_label",
            "Set or clear a block's mutable label (<= 128 chars, no control chars).",
        ),
        doc::<BlockRespawnParams, BlockView>(
            "block.respawn",
            "Terminate a block's process if alive and spawn a fresh process in the same block.",
        ),
        doc::<BlockReportStatusParams, BlockView>(
            "block.report_status",
            "Report a block's 5-state agent attention status (self-only for block principals, any block for owner).",
        ),
        doc::<DataAttachParams, DataAttachResult>(
            "data.attach",
            "Upgrade a fresh socket connection to the binary data plane for a block (sends 0x04 VT snapshot then streams 0x01/0x02/0x03).",
        ),
        doc::<GrantModifyParams, GrantEntry>(
            "grant.add",
            "Grant read, input, or lifecycle capabilities on target_block to grantee_block (owner only).",
        ),
        doc::<GrantModifyParams, GrantRemoveResult>(
            "grant.remove",
            "Revoke read, input, or lifecycle capabilities on target_block from grantee_block (owner only).",
        ),
        doc::<GrantListParams, GrantListResult>(
            "grant.list",
            "List active capability grants, optionally filtered by target_block or grantee_block (owner only).",
        ),
        doc::<PermissionRequestParams, PermissionRequestView>(
            "permission.request",
            "Create an interactive permission request (write_access, block_access, or open_url) and optionally long-poll for resolution.",
        ),
        doc::<PermissionWaitParams, PermissionRequestView>(
            "permission.wait",
            "Re-attach to an existing permission request without emitting a duplicate notification.",
        ),
        doc::<PermissionCancelParams, PermissionRequestView>(
            "permission.cancel",
            "Cancel an open permission request (requesting block or owner).",
        ),
        doc::<PermissionListParams, PermissionListResult>(
            "permission.list",
            "List pending and recently resolved permission requests (owner or approve delegate only).",
        ),
        doc::<PermissionResolveParams, PermissionRequestView>(
            "permission.resolve",
            "Approve or deny a pending permission request with optional scope override (owner or approve delegate only).",
        ),
        doc::<PermissionMarkConsumedParams, PermissionMarkConsumedResult>(
            "permission.mark_consumed",
            "Report atomic consumption of a once-scoped Seatbelt grant by nd7-exec.",
        ),
        doc::<PermissionMyPermissionsParams, PermissionMyPermissionsResult>(
            "permission.my_permissions",
            "Return active write roots, active block capability grants, and pending requests for the caller's block.",
        ),
        doc::<PermissionIssueDelegateTokenParams, PermissionIssueDelegateTokenResult>(
            "permission.issue_delegate_token",
            "Mint a scoped approve-only delegate token restricted to permission.list and permission.resolve (owner only).",
        ),
        doc::<EmptyParams, HostListResult>(
            "host.list",
            "List configured, discovered, and active remote hosts with live connection state and shadow-cached summaries (owner only).",
        ),
        doc::<HostAddParams, HostStatusView>(
            "host.add",
            "Persist a named remote host entry in hosts.toml (owner only).",
        ),
        doc::<HostRemoveParams, HostRemoveResult>(
            "host.remove",
            "Disconnect and remove a persisted remote host entry from hosts.toml (owner only).",
        ),
        doc::<HostTargetParams, HostStatusView>(
            "host.connect",
            "Connect or reconnect a remote host via QUIC roaming with automatic SSH-mux fallback (owner only).",
        ),
        doc::<HostTargetParams, HostStatusView>(
            "host.disconnect",
            "Disconnect a remote host cleanly without stopping its remote aimd daemon (owner only).",
        ),
        doc::<HostTargetParams, HostStatusView>(
            "host.probe",
            "Trigger an immediate path probe or QUIC socket migration for a remote host (owner only).",
        ),
        doc::<HostTargetParams, HostDoctorResult>(
            "host.doctor",
            "Diagnose SSH reachability, remote aimd version, Linux linger status, and QUIC vs SSH-mux transport (owner only).",
        ),
        doc::<HostUpgradeParams, HostUpgradeResult>(
            "host.upgrade",
            "Install or upgrade aimd and aim on a remote Linux or macOS host over SSH with SHA-256 verification and session-preserving restart (owner only).",
        ),
        doc::<HostSessionsParams, HostSessionsResult>(
            "host.sessions",
            "Return instant shadow-cached session summaries across all or tagged remote hosts, even while offline (owner only).",
        ),
        doc::<RemoteIssueTicketParams, RemoteIssueTicketResult>(
            "remote.issue_ticket",
            "Start or reuse the on-demand QUIC endpoint and mint a single-use bootstrap token for SSH remote-accept (owner only).",
        ),
        doc::<EmptyParams, RemoteRevokeAllResult>(
            "remote.revoke_all",
            "Immediately close all active remote QUIC connections and revoke all in-memory resume credentials (owner only).",
        ),
        doc::<FileUploadParams, FileUploadCompleteResult>(
            "file.upload",
            "Stream a local file over binary frames (0x09/0x0A/0x0B) into the host's private staging directory with SHA-256 verification (owner only).",
        ),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn help_all_generates_schemas_for_all_methods() {
        let docs = all_method_docs();
        assert!(docs.len() >= 20);
        for method in &docs {
            assert!(!method.name.is_empty());
            assert!(!method.description.is_empty());
            assert!(method.params_schema.is_object(), "{}", method.name);
            assert!(method.result_schema.is_object(), "{}", method.name);
        }
        assert!(docs.iter().any(|m| m.name == "help.all"));
        assert!(docs.iter().any(|m| m.name == "data.attach"));
        assert!(docs.iter().any(|m| m.name == "block.input"));
        assert!(docs.iter().any(|m| m.name == "grant.add"));
        assert!(docs.iter().any(|m| m.name == "grant.remove"));
        assert!(docs.iter().any(|m| m.name == "grant.list"));
        assert!(docs.iter().any(|m| m.name == "window.set_label"));
        assert!(docs.iter().any(|m| m.name == "session.reorder"));
        assert!(docs.iter().any(|m| m.name == "window.move"));
        assert!(docs.iter().any(|m| m.name == "block.report_status"));
        assert!(docs.iter().any(|m| m.name == "permission.request"));
        assert!(docs.iter().any(|m| m.name == "permission.wait"));
        assert!(docs.iter().any(|m| m.name == "permission.cancel"));
        assert!(docs.iter().any(|m| m.name == "permission.list"));
        assert!(docs.iter().any(|m| m.name == "permission.resolve"));
        assert!(docs.iter().any(|m| m.name == "permission.mark_consumed"));
        assert!(docs.iter().any(|m| m.name == "permission.my_permissions"));
        assert!(
            docs.iter()
                .any(|m| m.name == "permission.issue_delegate_token")
        );
        assert!(docs.iter().any(|m| m.name == "file.upload"));
    }

    #[test]
    fn capability_parses_and_formats() {
        assert_eq!("read".parse::<Capability>().unwrap(), Capability::Read);
        assert_eq!("INPUT".parse::<Capability>().unwrap(), Capability::Input);
        assert_eq!(
            "lifecycle".parse::<Capability>().unwrap(),
            Capability::Lifecycle
        );
        assert!("admin".parse::<Capability>().is_err());
    }
}
