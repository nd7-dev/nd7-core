//! F6 interactive permission request wire types, validation helpers, and RPC
//! parameter/result definitions.

use std::fmt;

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use crate::{
    id::{BlockId, DelegateId, PermissionGrantId, PermissionRequestId, SessionId},
    methods::Capability,
};

/// Default pending permission request timeout (4 hours).
pub const DEFAULT_PERMISSION_TIMEOUT_SECS: u64 = 14_400;
/// Maximum allowed pending permission request timeout (24 hours).
pub const MAX_PERMISSION_TIMEOUT_SECS: u64 = 86_400;
/// Maximum UTF-8 byte length of a sanitized permission reason.
pub const MAX_REASON_BYTES: usize = 512;

/// What kind of elevation a block is requesting.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum PermissionKind {
    /// Temporary or session-scoped filesystem write access under `path`.
    WriteAccess { path: String },
    /// Temporary or session-scoped cross-block API capability grant.
    BlockAccess {
        target_block: BlockId,
        capabilities: Vec<Capability>,
    },
    /// One-shot host URL open via the owner's browser opener.
    OpenUrl { url: String },
    /// Forward-compatibility fallback for future permission kinds.
    #[serde(other)]
    Unknown,
}

impl PermissionKind {
    /// Short stable tag used in audit records and cooldown keys.
    pub const fn tag(&self) -> &'static str {
        match self {
            PermissionKind::WriteAccess { .. } => "write_access",
            PermissionKind::BlockAccess { .. } => "block_access",
            PermissionKind::OpenUrl { .. } => "open_url",
            PermissionKind::Unknown => "unknown",
        }
    }
}

/// Lifetime of an approved permission grant.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum PermissionScope {
    /// Consumed atomically on a single command (`nd7-exec`) or single API call.
    Once,
    /// Active for `ttl_seconds` and automatically revoked on expiry.
    Ttl { ttl_seconds: u64 },
    /// Active until the requesting block exits or is closed.
    Session,
    /// Forward-compatibility fallback for future scope types.
    #[serde(other)]
    Unknown,
}

impl fmt::Display for PermissionScope {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            PermissionScope::Once => f.write_str("once"),
            PermissionScope::Ttl { ttl_seconds } => write!(f, "ttl({ttl_seconds}s)"),
            PermissionScope::Session => f.write_str("session"),
            PermissionScope::Unknown => f.write_str("unknown"),
        }
    }
}

/// Resolution outcome of a permission request.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum PermissionDecision {
    Approved,
    Denied,
    Cancelled,
    Timeout,
    #[serde(other)]
    Unknown,
}

impl PermissionDecision {
    pub const fn as_str(self) -> &'static str {
        match self {
            PermissionDecision::Approved => "approved",
            PermissionDecision::Denied => "denied",
            PermissionDecision::Cancelled => "cancelled",
            PermissionDecision::Timeout => "timeout",
            PermissionDecision::Unknown => "unknown",
        }
    }
}

impl fmt::Display for PermissionDecision {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Lifecycle state of a permission request.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum PermissionStatus {
    Pending,
    Approved,
    Denied,
    Cancelled,
    Timeout,
    #[serde(other)]
    Unknown,
}

impl PermissionStatus {
    pub const fn as_str(self) -> &'static str {
        match self {
            PermissionStatus::Pending => "pending",
            PermissionStatus::Approved => "approved",
            PermissionStatus::Denied => "denied",
            PermissionStatus::Cancelled => "cancelled",
            PermissionStatus::Timeout => "timeout",
            PermissionStatus::Unknown => "unknown",
        }
    }

    pub const fn is_terminal(self) -> bool {
        !matches!(self, PermissionStatus::Pending)
    }
}

impl fmt::Display for PermissionStatus {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Surface through which a permission request was resolved.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum PermissionChannel {
    Cli,
    MacosNotification,
    MacosApp,
    Nd7App,
    Server,
    #[serde(other)]
    Unknown,
}

impl PermissionChannel {
    pub const fn as_str(self) -> &'static str {
        match self {
            PermissionChannel::Cli => "cli",
            PermissionChannel::MacosNotification => "macos_notification",
            PermissionChannel::MacosApp => "macos_app",
            PermissionChannel::Nd7App => "nd7_app",
            PermissionChannel::Server => "server",
            PermissionChannel::Unknown => "unknown",
        }
    }
}

impl fmt::Display for PermissionChannel {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Status filter for `permission.list`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum PermissionListFilter {
    #[default]
    Pending,
    All,
    #[serde(other)]
    Unknown,
}

/// Wire representation of one permission request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionRequestView {
    pub request_id: PermissionRequestId,
    pub block_id: BlockId,
    pub session_id: SessionId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_label: Option<String>,
    pub kind: PermissionKind,
    pub canonical_target: String,
    pub requested_scope: PermissionScope,
    pub reason: String,
    pub created_at_ms: u64,
    pub deadline_ms: u64,
    pub status: PermissionStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub granted_scope: Option<PermissionScope>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub grant_id: Option<PermissionGrantId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel: Option<PermissionChannel>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approver: Option<String>,
}

/// Parameters for `permission.request`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionRequestParams {
    /// Target requesting block when called by Owner. Block principals always
    /// use their own verified `caller` block ID and may omit this field.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub block: Option<BlockId>,
    pub kind: PermissionKind,
    pub scope: PermissionScope,
    pub reason: String,
    #[serde(default)]
    pub wait: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout_seconds: Option<u64>,
    /// Optional bounded wait slice in milliseconds when `wait == true`, allowing
    /// callers (such as `nd7 mcp`) to emit progress notifications and re-attach
    /// with `permission.wait`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wait_ms: Option<u64>,
}

/// Parameters for `permission.wait`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionWaitParams {
    pub request_id: PermissionRequestId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wait_ms: Option<u64>,
}

/// Parameters for `permission.cancel`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionCancelParams {
    pub request_id: PermissionRequestId,
}

/// Parameters for `permission.list`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionListParams {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status_filter: Option<PermissionListFilter>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<usize>,
}

/// Result for `permission.list`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionListResult {
    pub requests: Vec<PermissionRequestView>,
}

/// Parameters for `permission.resolve`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionResolveParams {
    pub request_id: PermissionRequestId,
    pub decision: PermissionDecision,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scope: Option<PermissionScope>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel: Option<PermissionChannel>,
}

/// Parameters for `permission.mark_consumed` (invoked by `nd7-exec` after
/// atomically claiming a `once` Seatbelt grant file).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionMarkConsumedParams {
    pub grant_id: PermissionGrantId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command_argv: Option<Vec<String>>,
}

/// Result for `permission.mark_consumed`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionMarkConsumedResult {
    pub consumed: bool,
    pub request_id: PermissionRequestId,
    pub grant_id: PermissionGrantId,
}

/// Active write grant view returned by `permission.my_permissions`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ActiveWriteGrantView {
    pub path: String,
    pub scope: PermissionScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub grant_id: Option<PermissionGrantId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
}

/// Active block capability grant view returned by `permission.my_permissions`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct ActiveBlockGrantView {
    pub target_block: BlockId,
    pub capabilities: Vec<Capability>,
    pub scope: PermissionScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub grant_id: Option<PermissionGrantId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
}

/// Parameters for `permission.my_permissions`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionMyPermissionsParams {
    /// Target block when called by Owner; omitted or equal to caller for Block principals.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub block: Option<BlockId>,
}

/// Result for `permission.my_permissions`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionMyPermissionsResult {
    pub block_id: BlockId,
    pub cwd: String,
    pub writable_roots: Vec<ActiveWriteGrantView>,
    pub block_grants: Vec<ActiveBlockGrantView>,
    pub pending_requests: Vec<PermissionRequestView>,
}

/// Parameters for `permission.issue_delegate_token` (Owner only).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionIssueDelegateTokenParams {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ttl_seconds: Option<u64>,
}

/// Result for `permission.issue_delegate_token`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PermissionIssueDelegateTokenResult {
    pub delegate_id: DelegateId,
    pub token: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at_ms: Option<u64>,
}

fn is_invisible_or_bidi(ch: char) -> bool {
    matches!(
        ch,
        '\u{061C}'
            | '\u{200B}'..='\u{200F}'
            | '\u{202A}'..='\u{202E}'
            | '\u{2066}'..='\u{2069}'
            | '\u{FEFF}'
    )
}

/// Sanitizes an untrusted permission reason or note: strips Unicode Bidi
/// override/isolate and zero-width format characters, replaces control chars
/// and whitespace runs with a single ASCII space, trims ends, and caps at
/// [`MAX_REASON_BYTES`] (512 UTF-8 bytes) on a valid UTF-8 char boundary.
pub fn sanitize_reason(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len().min(MAX_REASON_BYTES));
    let mut pending_space = false;

    for ch in raw.chars() {
        if is_invisible_or_bidi(ch) {
            continue;
        }
        if ch.is_control() || ch.is_whitespace() {
            if !out.is_empty() {
                pending_space = true;
            }
            continue;
        }
        let need = usize::from(pending_space) + ch.len_utf8();
        if out.len() + need > MAX_REASON_BYTES {
            break;
        }
        if pending_space {
            out.push(' ');
            pending_space = false;
        }
        out.push(ch);
    }

    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitize_reason_collapses_controls_whitespace_and_caps_at_512_utf8_bytes() {
        assert_eq!(
            sanitize_reason("  need\n\twrite\x1b[31m  access\r\n "),
            "need write [31m access"
        );
        assert_eq!(sanitize_reason("\n\t\x00   "), "");

        // 200 four-byte emoji = 800 bytes -> capped at 512 bytes (128 emoji).
        let emoji = "🦀".repeat(200);
        let sanitized = sanitize_reason(&emoji);
        assert_eq!(sanitized.len(), 512);
        assert_eq!(sanitized.chars().count(), 128);

        // Multi-byte boundary when 511 bytes already used: next 4-byte char must not split.
        let near_cap = format!("{}🦀", "a".repeat(511));
        let sanitized = sanitize_reason(&near_cap);
        assert_eq!(sanitized.len(), 511);
        assert!(sanitized.chars().all(|c| c == 'a'));
    }
}
