//! F6 interactive permission requests, immutable floor validation, anti-spam
//! limits, atomic `once` grant file management, TTL auto-revocation, and
//! scoped approve-only delegate tokens.

use std::{
    collections::{BTreeSet, HashMap, VecDeque},
    env, fs, io,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    process::Command,
    time::{SystemTime, UNIX_EPOCH},
};

use nd7_core::policy::{
    BlockCommandPolicy, OnceGrantMeta, canonical_or_join, canonicalize_write_target,
    immutable_floor_denial, profile_hash,
};
use nd7_proto::{
    control::{ErrorCode, RpcError},
    id::{BlockId, DelegateId, PermissionGrantId, PermissionRequestId, SessionId},
    methods::Capability,
    permissions::{
        ActiveBlockGrantView, ActiveWriteGrantView, DEFAULT_PERMISSION_TIMEOUT_SECS,
        MAX_PERMISSION_TIMEOUT_SECS, PermissionCancelParams, PermissionChannel, PermissionDecision,
        PermissionIssueDelegateTokenParams, PermissionIssueDelegateTokenResult, PermissionKind,
        PermissionListFilter, PermissionListParams, PermissionListResult,
        PermissionMarkConsumedParams, PermissionMarkConsumedResult, PermissionMyPermissionsParams,
        PermissionMyPermissionsResult, PermissionRequestParams, PermissionRequestView,
        PermissionResolveParams, PermissionScope, PermissionStatus, PermissionWaitParams,
        sanitize_reason,
    },
};
use serde_json::json;
use tokio::sync::watch;

use crate::state::{Principal, ServerState, generate_token};

const DEFAULT_MAX_PENDING_PER_BLOCK: usize = 4;
const DEFAULT_DENIED_COOLDOWN_MS: u64 = 30_000;
const DEFAULT_ONCE_CLAIM_WINDOW_SECS: u64 = 900; // 15 minutes
const MAX_RESOLVED_HISTORY: usize = 256;

pub(crate) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn max_pending_per_block() -> usize {
    env::var("ND7_MAX_PENDING_PER_BLOCK")
        .ok()
        .and_then(|v| v.parse().ok())
        .filter(|&n| n > 0)
        .unwrap_or(DEFAULT_MAX_PENDING_PER_BLOCK)
}

fn denied_cooldown_ms() -> u64 {
    env::var("ND7_PERMISSION_COOLDOWN_MS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(DEFAULT_DENIED_COOLDOWN_MS)
}

fn once_claim_window_ms() -> u64 {
    let secs = env::var("ND7_ONCE_CLAIM_WINDOW_SECS")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|&s| s > 0)
        .unwrap_or(DEFAULT_ONCE_CLAIM_WINDOW_SECS);
    secs.saturating_mul(1000)
}

pub(crate) struct PermissionRequestRecord {
    pub(crate) view: PermissionRequestView,
    pub(crate) watch_tx: watch::Sender<PermissionRequestView>,
    pub(crate) canonical_path: Option<PathBuf>,
    pub(crate) cooldown_key: (BlockId, String, String),
}

#[derive(Debug, Clone)]
pub(crate) struct ActiveWriteGrant {
    pub(crate) grant_id: PermissionGrantId,
    pub(crate) request_id: PermissionRequestId,
    pub(crate) path: PathBuf,
    pub(crate) canonical_target: String,
    pub(crate) scope: PermissionScope,
    pub(crate) expires_at_ms: Option<u64>,
}

#[derive(Debug, Clone)]
pub(crate) struct PendingOnceWriteGrant {
    pub(crate) request_id: PermissionRequestId,
    pub(crate) grant_id: PermissionGrantId,
    pub(crate) block_id: BlockId,
    pub(crate) session_id: SessionId,
    pub(crate) canonical_target: String,
    pub(crate) sb_path: PathBuf,
    pub(crate) json_path: PathBuf,
    pub(crate) expires_at_ms: u64,
    pub(crate) policy_hash: String,
}

#[derive(Debug, Clone)]
pub(crate) struct TimedBlockGrant {
    pub(crate) request_id: PermissionRequestId,
    pub(crate) grant_id: PermissionGrantId,
    pub(crate) target_block: BlockId,
    pub(crate) grantee_block: BlockId,
    pub(crate) session_id: SessionId,
    pub(crate) capabilities: BTreeSet<Capability>,
    pub(crate) scope: PermissionScope,
    pub(crate) expires_at_ms: u64,
}

#[derive(Debug, Clone)]
pub(crate) struct OnceBlockGrant {
    pub(crate) request_id: PermissionRequestId,
    pub(crate) grant_id: PermissionGrantId,
    pub(crate) target_block: BlockId,
    pub(crate) grantee_block: BlockId,
    pub(crate) session_id: SessionId,
    pub(crate) capabilities: BTreeSet<Capability>,
    pub(crate) expires_at_ms: u64,
}

#[derive(Debug, Clone)]
pub(crate) struct ConsumedOnceBlockGrant {
    pub(crate) request_id: PermissionRequestId,
    pub(crate) grant_id: PermissionGrantId,
    pub(crate) grantee_block: BlockId,
    pub(crate) target_block: BlockId,
    pub(crate) session_id: SessionId,
    pub(crate) capability: Capability,
}

#[derive(Debug, Clone)]
pub(crate) struct DelegateRecord {
    pub(crate) delegate_id: DelegateId,
    pub(crate) expires_at_ms: Option<u64>,
}

#[derive(Default)]
pub(crate) struct PermissionStore {
    pub(crate) requests: HashMap<PermissionRequestId, PermissionRequestRecord>,
    pub(crate) request_order: VecDeque<PermissionRequestId>,
    pub(crate) denied_cooldowns: HashMap<(BlockId, String, String), u64>,
    pub(crate) active_write_grants: HashMap<BlockId, Vec<ActiveWriteGrant>>,
    pub(crate) pending_once_write_grants: HashMap<PermissionGrantId, PendingOnceWriteGrant>,
    pub(crate) timed_block_grants: HashMap<PermissionGrantId, TimedBlockGrant>,
    pub(crate) once_block_grants: Vec<OnceBlockGrant>,
    pub(crate) delegate_tokens: HashMap<String, DelegateRecord>,
}

impl PermissionStore {
    pub(crate) fn has_timed_block_cap(
        &self,
        target: BlockId,
        grantee: BlockId,
        cap: Capability,
        now: u64,
    ) -> bool {
        self.timed_block_grants.values().any(|g| {
            g.target_block == target
                && g.grantee_block == grantee
                && g.expires_at_ms > now
                && g.capabilities.contains(&cap)
        })
    }

    pub(crate) fn has_once_block_cap(
        &self,
        target: BlockId,
        grantee: BlockId,
        cap: Capability,
        now: u64,
    ) -> bool {
        self.once_block_grants.iter().any(|g| {
            g.target_block == target
                && g.grantee_block == grantee
                && g.expires_at_ms > now
                && g.capabilities.contains(&cap)
        })
    }

    /// Atomically removes and returns one matching unexpired `once` block grant.
    pub(crate) fn consume_once_block_cap(
        &mut self,
        target: BlockId,
        grantee: BlockId,
        cap: Capability,
        now: u64,
    ) -> Option<ConsumedOnceBlockGrant> {
        let pos = self.once_block_grants.iter().position(|g| {
            g.target_block == target
                && g.grantee_block == grantee
                && g.expires_at_ms > now
                && g.capabilities.contains(&cap)
        })?;
        let removed = self.once_block_grants.remove(pos);
        Some(ConsumedOnceBlockGrant {
            request_id: removed.request_id,
            grant_id: removed.grant_id,
            grantee_block: removed.grantee_block,
            target_block: removed.target_block,
            session_id: removed.session_id,
            capability: cap,
        })
    }

    pub(crate) fn active_write_paths_for(&self, block_id: BlockId, now: u64) -> Vec<PathBuf> {
        self.active_write_grants
            .get(&block_id)
            .map(|grants| {
                grants
                    .iter()
                    .filter(|g| g.expires_at_ms.is_none_or(|exp| exp > now))
                    .map(|g| g.path.clone())
                    .collect()
            })
            .unwrap_or_default()
    }

    pub(crate) fn rebind_blocks_session(&mut self, block_ids: &[BlockId], new_session: SessionId) {
        if block_ids.is_empty() {
            return;
        }
        let ids: BTreeSet<BlockId> = block_ids.iter().copied().collect();
        for rec in self.requests.values_mut() {
            if ids.contains(&rec.view.block_id) {
                rec.view.session_id = new_session;
            }
        }
        for grant in self.pending_once_write_grants.values_mut() {
            if ids.contains(&grant.block_id) {
                grant.session_id = new_session;
            }
        }
        for grant in self.timed_block_grants.values_mut() {
            if ids.contains(&grant.grantee_block) {
                grant.session_id = new_session;
            }
        }
        for grant in &mut self.once_block_grants {
            if ids.contains(&grant.grantee_block) {
                grant.session_id = new_session;
            }
        }
    }

    pub(crate) fn prune_resolved_history(&mut self) {
        let resolved_count = self
            .requests
            .values()
            .filter(|r| r.view.status.is_terminal())
            .count();
        if resolved_count <= MAX_RESOLVED_HISTORY {
            return;
        }
        let mut to_drop = resolved_count - MAX_RESOLVED_HISTORY;
        let mut kept = VecDeque::with_capacity(self.request_order.len());
        while let Some(id) = self.request_order.pop_front() {
            if to_drop > 0
                && self
                    .requests
                    .get(&id)
                    .is_some_and(|r| r.view.status.is_terminal())
            {
                self.requests.remove(&id);
                to_drop -= 1;
            } else {
                kept.push_back(id);
            }
        }
        self.request_order = kept;
    }
}

/// Validates an `open_url` target (`http://` or `https://`, non-empty host, no
/// control chars or whitespace, <= 8 KiB).
pub fn validate_open_url(raw: &str) -> Result<String, String> {
    let url = raw.trim();
    if url.is_empty() {
        return Err("open_url must not be empty".to_owned());
    }
    if url.len() > 8 * 1024 {
        return Err("open_url exceeds 8192 bytes".to_owned());
    }
    if url.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err("open_url must not contain whitespace or control characters".to_owned());
    }
    let rest = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("http://"))
        .ok_or_else(|| "open_url must use http:// or https:// scheme".to_owned())?;
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = authority
        .rsplit_once(':')
        .map_or(authority, |(h, _)| h)
        .trim();
    if host.is_empty() || host.contains('@') {
        return Err("open_url must specify a valid host".to_owned());
    }
    Ok(url.to_owned())
}

fn ensure_private_dir(path: &Path) -> io::Result<()> {
    if !path.exists() {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(path)?;
    }
    fs::set_permissions(path, fs::Permissions::from_mode(0o700))
}

fn write_atomic_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    use std::io::Write;
    if let Some(parent) = path.parent() {
        ensure_private_dir(parent)?;
    }
    let tmp = path.with_extension(format!("tmp.{}", std::process::id()));
    let mut f = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&tmp)?;
    f.write_all(bytes)?;
    f.sync_all()?;
    fs::rename(&tmp, path)
}

pub(crate) fn write_block_policy_files(
    run_dir: &Path,
    block_id: BlockId,
    pid: u32,
    policy: &BlockCommandPolicy,
) -> io::Result<String> {
    let blocks_dir = run_dir.join("blocks");
    let by_pid_dir = blocks_dir.join("by-pid");
    let block_dir = blocks_dir.join(block_id.to_string());
    let once_dir = run_dir.join("once").join(block_id.to_string());

    ensure_private_dir(&by_pid_dir)?;
    ensure_private_dir(&block_dir)?;
    ensure_private_dir(&once_dir)?;

    let lock_path = once_dir.join(".lock");
    if !lock_path.exists() {
        let _ = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(&lock_path);
    }

    let rendered = policy.render();
    let hash = profile_hash(&rendered);
    write_atomic_private(&block_dir.join("policy.sb"), rendered.as_bytes())?;
    write_atomic_private(
        &by_pid_dir.join(pid.to_string()),
        format!("{block_id}\n").as_bytes(),
    )?;
    Ok(hash)
}

pub(crate) fn update_block_policy_file(
    run_dir: &Path,
    block_id: BlockId,
    policy: &BlockCommandPolicy,
) -> io::Result<String> {
    let block_dir = run_dir.join("blocks").join(block_id.to_string());
    ensure_private_dir(&block_dir)?;
    let rendered = policy.render();
    let hash = profile_hash(&rendered);
    write_atomic_private(&block_dir.join("policy.sb"), rendered.as_bytes())?;
    Ok(hash)
}

pub(crate) fn write_once_grant_files(
    run_dir: &Path,
    block_id: BlockId,
    meta: &OnceGrantMeta,
    policy: &BlockCommandPolicy,
    extra_path: &Path,
) -> io::Result<(PathBuf, PathBuf, String)> {
    let once_dir = run_dir.join("once").join(block_id.to_string());
    ensure_private_dir(&once_dir)?;
    let lock_path = once_dir.join(".lock");
    if !lock_path.exists() {
        let _ = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(&lock_path);
    }

    let rendered = policy.render_with_extra_grants(&[extra_path.to_path_buf()]);
    let hash = profile_hash(&rendered);
    let sb_path = once_dir.join(format!("{}.sb", meta.grant_id));
    let json_path = once_dir.join(format!("{}.json", meta.grant_id));

    // Write `.sb` BEFORE `.json` so `nd7-exec` scanning `*.json` never sees a
    // metadata file without its companion `.sb` profile.
    write_atomic_private(&sb_path, rendered.as_bytes())?;
    let meta_bytes = serde_json::to_vec_pretty(meta).map_err(io::Error::other)?;
    write_atomic_private(&json_path, &meta_bytes)?;
    Ok((sb_path, json_path, hash))
}

pub(crate) fn remove_pid_marker(run_dir: &Path, pid: u32) {
    let _ = fs::remove_file(run_dir.join("blocks").join("by-pid").join(pid.to_string()));
}

pub(crate) fn cleanup_block_policy_files(run_dir: &Path, block_id: BlockId, pid: Option<u32>) {
    if let Some(p) = pid {
        remove_pid_marker(run_dir, p);
    }
    let _ = fs::remove_dir_all(run_dir.join("blocks").join(block_id.to_string()));
    let _ = fs::remove_dir_all(run_dir.join("once").join(block_id.to_string()));
}

fn open_url_outside_sandbox(url: &str) {
    let opener = env::var_os("ND7_OPEN_CMD")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/usr/bin/open"));
    let _ = Command::new(opener).arg(url).spawn();
}

impl ServerState {
    pub(crate) fn block_command_policy_for(
        &self,
        cwd: &Path,
        grants: Vec<PathBuf>,
    ) -> BlockCommandPolicy {
        let tmp = canonical_or_join(&env::temp_dir());
        BlockCommandPolicy {
            project: canonical_or_join(cwd),
            home: canonical_or_join(&self.home),
            state: canonical_or_join(&self.state_dir),
            tmp,
            run_dir: canonical_or_join(&self.run_dir),
            owner_sock: canonical_or_join(&self.owner_sock),
            block_sock: canonical_or_join(&self.block_sock),
            grants,
        }
    }

    pub fn lookup_delegate_token(&self, token: &str) -> Option<DelegateId> {
        let now = now_ms();
        let inner = self.inner.lock().expect("state lock poisoned");
        inner
            .permissions
            .delegate_tokens
            .get(token)
            .filter(|rec| rec.expires_at_ms.is_none_or(|exp| exp > now))
            .map(|rec| rec.delegate_id)
    }

    pub fn permission_issue_delegate_token(
        &self,
        principal: Principal,
        params: PermissionIssueDelegateTokenParams,
    ) -> Result<PermissionIssueDelegateTokenResult, RpcError> {
        if principal != Principal::Owner {
            return Err(RpcError::new(
                ErrorCode::PermissionDenied,
                "permission.issue_delegate_token is only permitted on owner.sock",
            ));
        }
        let now = now_ms();
        let expires_at_ms = match params.ttl_seconds {
            Some(0) => {
                return Err(RpcError::new(
                    ErrorCode::InvalidParams,
                    "ttl_seconds must be >= 1",
                ));
            }
            Some(secs) => Some(now.saturating_add(secs.min(MAX_PERMISSION_TIMEOUT_SECS) * 1000)),
            None => None,
        };
        let delegate_id = DelegateId::new_v7();
        let token = generate_token();
        let mut inner = self.inner.lock().expect("state lock poisoned");
        inner.permissions.delegate_tokens.insert(
            token.clone(),
            DelegateRecord {
                delegate_id,
                expires_at_ms,
            },
        );
        Ok(PermissionIssueDelegateTokenResult {
            delegate_id,
            token,
            expires_at_ms,
        })
    }

    /// Creates a new F6 permission request and returns `(view, optional_waiter, wait_ms)`.
    #[allow(clippy::type_complexity)]
    pub fn permission_request(
        &self,
        principal: Principal,
        params: PermissionRequestParams,
    ) -> Result<
        (
            PermissionRequestView,
            Option<watch::Receiver<PermissionRequestView>>,
            u64,
        ),
        RpcError,
    > {
        let block_id = match principal {
            Principal::ApproveDelegate(_) => {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "approve delegate cannot submit permission requests",
                ));
            }
            Principal::Block(caller) => {
                if let Some(requested) = params.block
                    && requested != caller
                {
                    return Err(RpcError::new(
                        ErrorCode::PermissionDenied,
                        "block principal may only request permissions for its own block",
                    ));
                }
                caller
            }
            Principal::Owner => params.block.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::InvalidParams,
                    "owner calls to permission.request must specify `block`",
                )
            })?,
        };

        let reason = sanitize_reason(&params.reason);
        if reason.is_empty() {
            return Err(RpcError::new(
                ErrorCode::InvalidParams,
                "permission reason must not be empty",
            ));
        }

        validate_scope(params.scope)?;

        let timeout_secs = params
            .timeout_seconds
            .unwrap_or(DEFAULT_PERMISSION_TIMEOUT_SECS)
            .clamp(1, MAX_PERMISSION_TIMEOUT_SECS);
        let now = now_ms();
        let deadline_ms = now.saturating_add(timeout_secs.saturating_mul(1000));
        let wait_ms = params
            .wait_ms
            .unwrap_or(timeout_secs.saturating_mul(1000))
            .min(deadline_ms.saturating_sub(now).max(1));

        let (view, rx) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let (session_id, session_label, block_cwd) =
                inner.find_block_meta(block_id).ok_or_else(|| {
                    RpcError::new(ErrorCode::NotFound, format!("block not found: {block_id}"))
                })?;

            // Validate kind, canonicalize target, and enforce immutable floor
            // denials BEFORE creating any request or emitting any event!
            let (normalized_kind, canonical_target, canonical_path) = match params.kind {
                PermissionKind::Unknown => {
                    return Err(RpcError::new(
                        ErrorCode::InvalidParams,
                        "unknown or unsupported permission kind",
                    ));
                }
                PermissionKind::WriteAccess { path } => {
                    let canon = canonicalize_write_target(&path, &self.home, &block_cwd)
                        .map_err(|msg| RpcError::new(ErrorCode::InvalidParams, msg))?;
                    if let Some(why) =
                        immutable_floor_denial(&canon, &self.home, &self.state_dir, &self.run_dir)
                    {
                        return Err(RpcError::new(ErrorCode::PermissionDenied, why));
                    }
                    let target_str = canon.to_string_lossy().into_owned();
                    (
                        PermissionKind::WriteAccess {
                            path: target_str.clone(),
                        },
                        target_str,
                        Some(canon),
                    )
                }
                PermissionKind::BlockAccess {
                    target_block,
                    capabilities,
                } => {
                    if capabilities.is_empty() {
                        return Err(RpcError::new(
                            ErrorCode::InvalidParams,
                            "block_access requires at least one capability",
                        ));
                    }
                    if !inner.block_exists(target_block) {
                        return Err(RpcError::new(
                            ErrorCode::NotFound,
                            format!("target block not found: {target_block}"),
                        ));
                    }
                    let dedup: Vec<Capability> = capabilities
                        .into_iter()
                        .collect::<BTreeSet<_>>()
                        .into_iter()
                        .collect();
                    let caps_str: Vec<&str> = dedup.iter().map(|c| c.as_str()).collect();
                    let target_str = format!("{target_block}[{}]", caps_str.join(","));
                    (
                        PermissionKind::BlockAccess {
                            target_block,
                            capabilities: dedup,
                        },
                        target_str,
                        None,
                    )
                }
                PermissionKind::OpenUrl { url } => {
                    let valid = validate_open_url(&url)
                        .map_err(|msg| RpcError::new(ErrorCode::InvalidParams, msg))?;
                    (PermissionKind::OpenUrl { url: valid.clone() }, valid, None)
                }
            };

            // Anti-spam: pending cap per block.
            let cap = max_pending_per_block();
            let pending_for_block = inner
                .permissions
                .requests
                .values()
                .filter(|r| {
                    r.view.block_id == block_id && r.view.status == PermissionStatus::Pending
                })
                .count();
            if pending_for_block >= cap {
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!(
                        "block {block_id} already has {pending_for_block} pending permission requests (max {cap})"
                    ),
                ));
            }

            // Anti-spam: cooldown on identical denied requests from the same block.
            let cooldown_key = (
                block_id,
                normalized_kind.tag().to_owned(),
                canonical_target.clone(),
            );
            let cooldown = denied_cooldown_ms();
            if let Some(&denied_at) = inner.permissions.denied_cooldowns.get(&cooldown_key)
                && now.saturating_sub(denied_at) < cooldown
            {
                let rem_s = (cooldown - now.saturating_sub(denied_at)).div_ceil(1000);
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!(
                        "identical permission request was recently denied; retry after {rem_s}s cooldown"
                    ),
                ));
            }

            let request_id = PermissionRequestId::new_v7();
            let view = PermissionRequestView {
                request_id,
                block_id,
                session_id,
                session_label,
                kind: normalized_kind,
                canonical_target,
                requested_scope: params.scope,
                reason,
                created_at_ms: now,
                deadline_ms,
                status: PermissionStatus::Pending,
                granted_scope: None,
                grant_id: None,
                expires_at_ms: None,
                note: None,
                channel: None,
                approver: None,
            };

            let (watch_tx, watch_rx) = watch::channel(view.clone());
            inner.permissions.requests.insert(
                request_id,
                PermissionRequestRecord {
                    view: view.clone(),
                    watch_tx,
                    canonical_path,
                    cooldown_key,
                },
            );
            inner.permissions.request_order.push_back(request_id);
            inner.permissions.prune_resolved_history();
            (view, watch_rx)
        };

        self.audit.record_permission_request(
            &view.request_id.to_string(),
            view.block_id,
            view.session_id,
            view.kind.tag(),
            &view.canonical_target,
            &view.requested_scope.to_string(),
            &view.reason,
        );
        self.emit_event(
            "permission.requested",
            json!({
                "session": view.session_id,
                "block": view.block_id,
                "request": view,
            }),
        );

        let waiter = params.wait.then_some(rx);
        Ok((view, waiter, wait_ms))
    }

    /// Re-attaches to an existing permission request without emitting any event.
    #[allow(clippy::type_complexity)]
    pub fn permission_wait(
        &self,
        principal: Principal,
        params: PermissionWaitParams,
    ) -> Result<
        (
            PermissionRequestView,
            Option<watch::Receiver<PermissionRequestView>>,
            u64,
        ),
        RpcError,
    > {
        if matches!(principal, Principal::ApproveDelegate(_)) {
            return Err(RpcError::new(
                ErrorCode::PermissionDenied,
                "approve delegate cannot wait on permission requests",
            ));
        }
        let inner = self.inner.lock().expect("state lock poisoned");
        let rec = inner
            .permissions
            .requests
            .get(&params.request_id)
            .ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("permission request not found: {}", params.request_id),
                )
            })?;
        if let Principal::Block(caller) = principal
            && rec.view.block_id != caller
        {
            return Err(RpcError::new(
                ErrorCode::PermissionDenied,
                "block principal may only wait on its own permission requests",
            ));
        }
        let view = rec.view.clone();
        if view.status.is_terminal() {
            return Ok((view, None, 0));
        }
        let now = now_ms();
        let remaining = view.deadline_ms.saturating_sub(now).max(1);
        let wait_ms = params.wait_ms.unwrap_or(remaining).min(remaining);
        Ok((view, Some(rec.watch_tx.subscribe()), wait_ms))
    }

    /// Cancels an open permission request (requesting block or owner).
    pub fn permission_cancel(
        &self,
        principal: Principal,
        params: PermissionCancelParams,
    ) -> Result<PermissionRequestView, RpcError> {
        if matches!(principal, Principal::ApproveDelegate(_)) {
            return Err(RpcError::new(
                ErrorCode::PermissionDenied,
                "approve delegate cannot cancel permission requests",
            ));
        }
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let rec = inner
                .permissions
                .requests
                .get_mut(&params.request_id)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("permission request not found: {}", params.request_id),
                    )
                })?;
            if let Principal::Block(caller) = principal
                && rec.view.block_id != caller
            {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "block principal may only cancel its own permission requests",
                ));
            }
            if rec.view.status.is_terminal() {
                return Err(RpcError::new(
                    ErrorCode::InvalidParams,
                    format!(
                        "permission request {} is already {}",
                        rec.view.request_id, rec.view.status
                    ),
                ));
            }
            rec.view.status = PermissionStatus::Cancelled;
            rec.view.channel = Some(PermissionChannel::Server);
            rec.view.approver = Some(match principal {
                Principal::Owner => "owner".to_owned(),
                Principal::Block(b) => b.to_string(),
                Principal::ApproveDelegate(d) => d.to_string(),
            });
            let updated = rec.view.clone();
            let _ = rec.watch_tx.send(updated.clone());
            inner.permissions.prune_resolved_history();
            updated
        };

        self.audit.record_permission_decision(
            &view.request_id.to_string(),
            view.block_id,
            PermissionDecision::Cancelled.as_str(),
            None,
            None,
            view.channel.map(PermissionChannel::as_str),
            view.approver.as_deref(),
            None,
        );
        self.emit_event(
            "permission.resolved",
            json!({
                "session": view.session_id,
                "block": view.block_id,
                "request": view,
            }),
        );
        Ok(view)
    }

    /// Lists pending or all permission requests (Owner or ApproveDelegate ONLY).
    pub fn permission_list(
        &self,
        principal: Principal,
        params: PermissionListParams,
    ) -> Result<PermissionListResult, RpcError> {
        if !matches!(principal, Principal::Owner | Principal::ApproveDelegate(_)) {
            return Err(RpcError::new(
                ErrorCode::PermissionDenied,
                "permission.list is only permitted for owner or approve delegate",
            ));
        }
        let filter = params
            .status_filter
            .unwrap_or(PermissionListFilter::Pending);
        let inner = self.inner.lock().expect("state lock poisoned");
        let mut requests: Vec<PermissionRequestView> = inner
            .permissions
            .request_order
            .iter()
            .filter_map(|id| inner.permissions.requests.get(id))
            .map(|rec| rec.view.clone())
            .filter(|v| match filter {
                PermissionListFilter::Pending => v.status == PermissionStatus::Pending,
                PermissionListFilter::All | PermissionListFilter::Unknown => true,
            })
            .collect();
        if let Some(limit) = params.limit
            && requests.len() > limit
        {
            let start = requests.len() - limit;
            requests.drain(..start);
        }
        Ok(PermissionListResult { requests })
    }

    /// Approves or denies a pending permission request (Owner or ApproveDelegate ONLY).
    pub fn permission_resolve(
        &self,
        principal: Principal,
        params: PermissionResolveParams,
    ) -> Result<PermissionRequestView, RpcError> {
        let approver = match principal {
            Principal::Owner => "owner".to_owned(),
            Principal::ApproveDelegate(d) => d.to_string(),
            Principal::Block(_) => {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "permission.resolve is only permitted for owner or approve delegate",
                ));
            }
        };

        if !matches!(
            params.decision,
            PermissionDecision::Approved | PermissionDecision::Denied
        ) {
            return Err(RpcError::new(
                ErrorCode::InvalidParams,
                "permission.resolve decision must be `approved` or `denied`",
            ));
        }

        let note = params
            .note
            .as_deref()
            .map(sanitize_reason)
            .filter(|s| !s.is_empty());
        let channel = params.channel.unwrap_or(PermissionChannel::Cli);
        let now = now_ms();

        enum PostResolveAudit {
            None,
            PolicyGrant {
                block: BlockId,
                target: String,
                scope: String,
                grant_id: PermissionGrantId,
                policy_hash: String,
            },
            BlockGrantAdd {
                target_block: BlockId,
                grantee_block: BlockId,
                capabilities: Vec<Capability>,
            },
            OpenUrl(String),
        }

        let (view, post_audit) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");

            // Check request exists & is pending.
            let (
                block_id,
                session_id,
                kind,
                canonical_target,
                canonical_path,
                requested_scope,
                cooldown_key,
            ) = {
                let rec = inner
                    .permissions
                    .requests
                    .get(&params.request_id)
                    .ok_or_else(|| {
                        RpcError::new(
                            ErrorCode::NotFound,
                            format!("permission request not found: {}", params.request_id),
                        )
                    })?;
                if rec.view.status.is_terminal() {
                    return Err(RpcError::new(
                        ErrorCode::InvalidParams,
                        format!(
                            "permission request {} is already {}",
                            rec.view.request_id, rec.view.status
                        ),
                    ));
                }
                (
                    rec.view.block_id,
                    rec.view.session_id,
                    rec.view.kind.clone(),
                    rec.view.canonical_target.clone(),
                    rec.canonical_path.clone(),
                    rec.view.requested_scope,
                    rec.cooldown_key.clone(),
                )
            };

            if params.decision == PermissionDecision::Denied {
                inner.permissions.denied_cooldowns.insert(cooldown_key, now);
                let rec = inner
                    .permissions
                    .requests
                    .get_mut(&params.request_id)
                    .expect("request present");
                rec.view.status = PermissionStatus::Denied;
                rec.view.note = note.clone();
                rec.view.channel = Some(channel);
                rec.view.approver = Some(approver.clone());
                let updated = rec.view.clone();
                let _ = rec.watch_tx.send(updated.clone());
                inner.permissions.prune_resolved_history();
                (updated, PostResolveAudit::None)
            } else {
                // Approved!
                let effective_scope = params.scope.unwrap_or(requested_scope);
                validate_scope(effective_scope)?;
                let grant_id = PermissionGrantId::new_v7();

                let (expires_at_ms, post) = match &kind {
                    PermissionKind::WriteAccess { .. } => {
                        let target_path = canonical_path.ok_or_else(|| {
                            RpcError::new(ErrorCode::Internal, "missing canonical path")
                        })?;
                        if let Some(why) = immutable_floor_denial(
                            &target_path,
                            &self.home,
                            &self.state_dir,
                            &self.run_dir,
                        ) {
                            return Err(RpcError::new(ErrorCode::PermissionDenied, why));
                        }
                        let (_, _, block_cwd) =
                            inner.find_block_meta(block_id).ok_or_else(|| {
                                RpcError::new(
                                    ErrorCode::NotFound,
                                    format!("requesting block no longer exists: {block_id}"),
                                )
                            })?;
                        let mut current_grants =
                            inner.permissions.active_write_paths_for(block_id, now);
                        match effective_scope {
                            PermissionScope::Once => {
                                let exp = now.saturating_add(once_claim_window_ms());
                                let policy =
                                    self.block_command_policy_for(&block_cwd, current_grants);
                                let meta = OnceGrantMeta {
                                    request_id: params.request_id.to_string(),
                                    grant_id: grant_id.to_string(),
                                    block_id: block_id.to_string(),
                                    canonical_target: canonical_target.clone(),
                                    created_at_ms: now,
                                    expires_at_ms: exp,
                                };
                                let (sb_path, json_path, hash) = write_once_grant_files(
                                    &self.run_dir,
                                    block_id,
                                    &meta,
                                    &policy,
                                    &target_path,
                                )
                                .map_err(|e| {
                                    RpcError::new(
                                        ErrorCode::Internal,
                                        format!("failed to write once grant file: {e}"),
                                    )
                                })?;
                                inner.permissions.pending_once_write_grants.insert(
                                    grant_id,
                                    PendingOnceWriteGrant {
                                        request_id: params.request_id,
                                        grant_id,
                                        block_id,
                                        session_id,
                                        canonical_target: canonical_target.clone(),
                                        sb_path,
                                        json_path,
                                        expires_at_ms: exp,
                                        policy_hash: hash.clone(),
                                    },
                                );
                                (
                                    Some(exp),
                                    PostResolveAudit::PolicyGrant {
                                        block: block_id,
                                        target: canonical_target.clone(),
                                        scope: effective_scope.to_string(),
                                        grant_id,
                                        policy_hash: hash,
                                    },
                                )
                            }
                            PermissionScope::Ttl { ttl_seconds } => {
                                let exp = now.saturating_add(ttl_seconds.saturating_mul(1000));
                                current_grants.push(target_path.clone());
                                let policy =
                                    self.block_command_policy_for(&block_cwd, current_grants);
                                let hash =
                                    update_block_policy_file(&self.run_dir, block_id, &policy)
                                        .map_err(|e| {
                                            RpcError::new(
                                                ErrorCode::Internal,
                                                format!("failed to update block policy: {e}"),
                                            )
                                        })?;
                                inner
                                    .permissions
                                    .active_write_grants
                                    .entry(block_id)
                                    .or_default()
                                    .push(ActiveWriteGrant {
                                        grant_id,
                                        request_id: params.request_id,
                                        path: target_path,
                                        canonical_target: canonical_target.clone(),
                                        scope: effective_scope,
                                        expires_at_ms: Some(exp),
                                    });
                                (
                                    Some(exp),
                                    PostResolveAudit::PolicyGrant {
                                        block: block_id,
                                        target: canonical_target.clone(),
                                        scope: effective_scope.to_string(),
                                        grant_id,
                                        policy_hash: hash,
                                    },
                                )
                            }
                            PermissionScope::Session => {
                                current_grants.push(target_path.clone());
                                let policy =
                                    self.block_command_policy_for(&block_cwd, current_grants);
                                let hash =
                                    update_block_policy_file(&self.run_dir, block_id, &policy)
                                        .map_err(|e| {
                                            RpcError::new(
                                                ErrorCode::Internal,
                                                format!("failed to update block policy: {e}"),
                                            )
                                        })?;
                                inner
                                    .permissions
                                    .active_write_grants
                                    .entry(block_id)
                                    .or_default()
                                    .push(ActiveWriteGrant {
                                        grant_id,
                                        request_id: params.request_id,
                                        path: target_path,
                                        canonical_target: canonical_target.clone(),
                                        scope: effective_scope,
                                        expires_at_ms: None,
                                    });
                                (
                                    None,
                                    PostResolveAudit::PolicyGrant {
                                        block: block_id,
                                        target: canonical_target.clone(),
                                        scope: effective_scope.to_string(),
                                        grant_id,
                                        policy_hash: hash,
                                    },
                                )
                            }
                            PermissionScope::Unknown => {
                                return Err(RpcError::new(
                                    ErrorCode::InvalidParams,
                                    "unsupported scope",
                                ));
                            }
                        }
                    }
                    PermissionKind::BlockAccess {
                        target_block,
                        capabilities,
                    } => {
                        if !inner.block_exists(*target_block) {
                            return Err(RpcError::new(
                                ErrorCode::NotFound,
                                format!("target block no longer exists: {target_block}"),
                            ));
                        }
                        let cap_set: BTreeSet<Capability> = capabilities.iter().copied().collect();
                        let exp = match effective_scope {
                            PermissionScope::Once => {
                                let exp = now.saturating_add(once_claim_window_ms());
                                inner.permissions.once_block_grants.push(OnceBlockGrant {
                                    request_id: params.request_id,
                                    grant_id,
                                    target_block: *target_block,
                                    grantee_block: block_id,
                                    session_id,
                                    capabilities: cap_set,
                                    expires_at_ms: exp,
                                });
                                Some(exp)
                            }
                            PermissionScope::Ttl { ttl_seconds } => {
                                let exp = now.saturating_add(ttl_seconds.saturating_mul(1000));
                                inner.permissions.timed_block_grants.insert(
                                    grant_id,
                                    TimedBlockGrant {
                                        request_id: params.request_id,
                                        grant_id,
                                        target_block: *target_block,
                                        grantee_block: block_id,
                                        session_id,
                                        capabilities: cap_set,
                                        scope: effective_scope,
                                        expires_at_ms: exp,
                                    },
                                );
                                Some(exp)
                            }
                            PermissionScope::Session => {
                                let entry =
                                    inner.grants.entry((*target_block, block_id)).or_default();
                                for &c in capabilities {
                                    entry.insert(c);
                                }
                                None
                            }
                            PermissionScope::Unknown => {
                                return Err(RpcError::new(
                                    ErrorCode::InvalidParams,
                                    "unsupported scope",
                                ));
                            }
                        };
                        (
                            exp,
                            PostResolveAudit::BlockGrantAdd {
                                target_block: *target_block,
                                grantee_block: block_id,
                                capabilities: capabilities.clone(),
                            },
                        )
                    }
                    PermissionKind::OpenUrl { url } => {
                        (None, PostResolveAudit::OpenUrl(url.clone()))
                    }
                    PermissionKind::Unknown => {
                        return Err(RpcError::new(
                            ErrorCode::InvalidParams,
                            "unsupported permission kind",
                        ));
                    }
                };

                let rec = inner
                    .permissions
                    .requests
                    .get_mut(&params.request_id)
                    .expect("request present");
                rec.view.status = PermissionStatus::Approved;
                rec.view.granted_scope = Some(effective_scope);
                rec.view.grant_id = Some(grant_id);
                rec.view.expires_at_ms = expires_at_ms;
                rec.view.note = note.clone();
                rec.view.channel = Some(channel);
                rec.view.approver = Some(approver.clone());
                let updated = rec.view.clone();
                let _ = rec.watch_tx.send(updated.clone());
                inner.permissions.prune_resolved_history();
                (updated, post)
            }
        };

        self.audit.record_permission_decision(
            &view.request_id.to_string(),
            view.block_id,
            params.decision.as_str(),
            view.granted_scope.map(|s| s.to_string()).as_deref(),
            view.grant_id.map(|g| g.to_string()).as_deref(),
            Some(channel.as_str()),
            Some(&approver),
            view.note.as_deref(),
        );

        match post_audit {
            PostResolveAudit::None => {}
            PostResolveAudit::PolicyGrant {
                block,
                target,
                scope,
                grant_id,
                policy_hash,
            } => {
                self.audit.record_policy_change(
                    "grant",
                    block,
                    &target,
                    &scope,
                    Some(&grant_id.to_string()),
                    &policy_hash,
                );
            }
            PostResolveAudit::BlockGrantAdd {
                target_block,
                grantee_block,
                capabilities,
            } => {
                self.audit
                    .record_grant_change("add", target_block, grantee_block, &capabilities);
            }
            PostResolveAudit::OpenUrl(url) => {
                open_url_outside_sandbox(&url);
            }
        }

        self.emit_event(
            "permission.resolved",
            json!({
                "session": view.session_id,
                "block": view.block_id,
                "request": view,
            }),
        );
        Ok(view)
    }

    /// Marks an atomic `once` write_access grant as consumed (called by `nd7-exec`).
    pub fn permission_mark_consumed(
        &self,
        principal: Principal,
        params: PermissionMarkConsumedParams,
    ) -> Result<PermissionMarkConsumedResult, RpcError> {
        if matches!(principal, Principal::ApproveDelegate(_)) {
            return Err(RpcError::new(
                ErrorCode::PermissionDenied,
                "approve delegate cannot mark grants consumed",
            ));
        }

        let removed = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let grant = inner
                .permissions
                .pending_once_write_grants
                .get(&params.grant_id)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("pending once grant not found: {}", params.grant_id),
                    )
                })?;
            if let Principal::Block(caller) = principal
                && grant.block_id != caller
            {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "block principal may only mark its own once grants consumed",
                ));
            }
            inner
                .permissions
                .pending_once_write_grants
                .remove(&params.grant_id)
                .expect("grant verified present")
        };

        // Ensure files are cleaned up defensively if still on disk.
        let _ = fs::remove_file(&removed.sb_path);
        let _ = fs::remove_file(&removed.json_path);

        self.audit.record_permission_consumed(
            &removed.request_id.to_string(),
            &removed.grant_id.to_string(),
            removed.block_id,
            "write_access",
            &removed.canonical_target,
            params.command_argv.clone(),
        );
        self.emit_event(
            "permission.consumed",
            json!({
                "session": removed.session_id,
                "block": removed.block_id,
                "request_id": removed.request_id,
                "grant_id": removed.grant_id,
                "kind": "write_access",
                "canonical_target": removed.canonical_target,
                "command_argv": params.command_argv,
            }),
        );

        Ok(PermissionMarkConsumedResult {
            consumed: true,
            request_id: removed.request_id,
            grant_id: removed.grant_id,
        })
    }

    /// Returns the caller block's active write roots, block grants, and pending requests.
    pub fn permission_my_permissions(
        &self,
        principal: Principal,
        params: PermissionMyPermissionsParams,
    ) -> Result<PermissionMyPermissionsResult, RpcError> {
        let block_id = match principal {
            Principal::ApproveDelegate(_) => {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "approve delegate cannot query block permissions",
                ));
            }
            Principal::Block(caller) => {
                if let Some(requested) = params.block
                    && requested != caller
                {
                    return Err(RpcError::new(
                        ErrorCode::PermissionDenied,
                        "block principal may only inspect its own permissions",
                    ));
                }
                caller
            }
            Principal::Owner => params.block.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::InvalidParams,
                    "owner calls to permission.my_permissions must specify `block`",
                )
            })?,
        };

        let now = now_ms();
        let inner = self.inner.lock().expect("state lock poisoned");
        let (_, _, block_cwd) = inner.find_block_meta(block_id).ok_or_else(|| {
            RpcError::new(ErrorCode::NotFound, format!("block not found: {block_id}"))
        })?;

        let mut writable_roots = vec![ActiveWriteGrantView {
            path: canonical_or_join(&block_cwd).to_string_lossy().into_owned(),
            scope: PermissionScope::Session,
            grant_id: None,
            expires_at_ms: None,
        }];
        if let Some(grants) = inner.permissions.active_write_grants.get(&block_id) {
            for g in grants {
                if g.expires_at_ms.is_none_or(|exp| exp > now) {
                    writable_roots.push(ActiveWriteGrantView {
                        path: g.canonical_target.clone(),
                        scope: g.scope,
                        grant_id: Some(g.grant_id),
                        expires_at_ms: g.expires_at_ms,
                    });
                }
            }
        }
        for g in inner.permissions.pending_once_write_grants.values() {
            if g.block_id == block_id && g.expires_at_ms > now && g.sb_path.is_file() {
                writable_roots.push(ActiveWriteGrantView {
                    path: g.canonical_target.clone(),
                    scope: PermissionScope::Once,
                    grant_id: Some(g.grant_id),
                    expires_at_ms: Some(g.expires_at_ms),
                });
            }
        }

        let mut block_grants = Vec::new();
        for ((target, grantee), caps) in &inner.grants {
            if *grantee == block_id && !caps.is_empty() {
                block_grants.push(ActiveBlockGrantView {
                    target_block: *target,
                    capabilities: caps.iter().copied().collect(),
                    scope: PermissionScope::Session,
                    grant_id: None,
                    expires_at_ms: None,
                });
            }
        }
        for g in inner.permissions.timed_block_grants.values() {
            if g.grantee_block == block_id && g.expires_at_ms > now {
                block_grants.push(ActiveBlockGrantView {
                    target_block: g.target_block,
                    capabilities: g.capabilities.iter().copied().collect(),
                    scope: g.scope,
                    grant_id: Some(g.grant_id),
                    expires_at_ms: Some(g.expires_at_ms),
                });
            }
        }
        for g in &inner.permissions.once_block_grants {
            if g.grantee_block == block_id && g.expires_at_ms > now {
                block_grants.push(ActiveBlockGrantView {
                    target_block: g.target_block,
                    capabilities: g.capabilities.iter().copied().collect(),
                    scope: PermissionScope::Once,
                    grant_id: Some(g.grant_id),
                    expires_at_ms: Some(g.expires_at_ms),
                });
            }
        }

        let pending_requests = inner
            .permissions
            .request_order
            .iter()
            .filter_map(|id| inner.permissions.requests.get(id))
            .filter(|r| r.view.block_id == block_id && r.view.status == PermissionStatus::Pending)
            .map(|r| r.view.clone())
            .collect();

        Ok(PermissionMyPermissionsResult {
            block_id,
            cwd: block_cwd.to_string_lossy().into_owned(),
            writable_roots,
            block_grants,
            pending_requests,
        })
    }

    pub(crate) fn record_consumed_block_grant(&self, consumed: ConsumedOnceBlockGrant) {
        let target_str = format!(
            "{}[{}]",
            consumed.target_block,
            consumed.capability.as_str()
        );
        self.audit.record_permission_consumed(
            &consumed.request_id.to_string(),
            &consumed.grant_id.to_string(),
            consumed.grantee_block,
            "block_access",
            &target_str,
            None,
        );
        self.emit_event(
            "permission.consumed",
            json!({
                "session": consumed.session_id,
                "block": consumed.grantee_block,
                "target_block": consumed.target_block,
                "request_id": consumed.request_id,
                "grant_id": consumed.grant_id,
                "kind": "block_access",
                "capability": consumed.capability,
                "canonical_target": target_str,
            }),
        );
    }

    /// Background expiry sweep: times out expired pending requests, revokes
    /// expired TTL grants (rewriting `policy.sb` or removing capability grants),
    /// and unlinks expired unused `once` grants.
    pub fn sweep_permission_expirations(&self) {
        let now = now_ms();

        let mut timed_out_requests: Vec<PermissionRequestView> = Vec::new();
        let mut expired_write_grants: Vec<(BlockId, Option<SessionId>, ActiveWriteGrant, String)> =
            Vec::new();
        let mut expired_timed_block_grants: Vec<TimedBlockGrant> = Vec::new();
        let mut expired_once_write_grants: Vec<PendingOnceWriteGrant> = Vec::new();
        let mut expired_once_block_grants: Vec<OnceBlockGrant> = Vec::new();

        {
            let mut inner = self.inner.lock().expect("state lock poisoned");

            // 1. Pending requests past deadline -> Timeout.
            for rec in inner.permissions.requests.values_mut() {
                if rec.view.status == PermissionStatus::Pending && rec.view.deadline_ms <= now {
                    rec.view.status = PermissionStatus::Timeout;
                    rec.view.channel = Some(PermissionChannel::Server);
                    rec.view.approver = Some("server".to_owned());
                    let updated = rec.view.clone();
                    let _ = rec.watch_tx.send(updated.clone());
                    timed_out_requests.push(updated);
                }
            }
            if !timed_out_requests.is_empty() {
                inner.permissions.prune_resolved_history();
            }

            // 2. Expired TTL write grants -> remove & rewrite policy.sb.
            let mut affected_blocks: Vec<(BlockId, Vec<ActiveWriteGrant>)> = Vec::new();
            for (&bid, grants) in &mut inner.permissions.active_write_grants {
                let mut expired = Vec::new();
                grants.retain(|g| {
                    if g.expires_at_ms.is_some_and(|exp| exp <= now) {
                        expired.push(g.clone());
                        false
                    } else {
                        true
                    }
                });
                if !expired.is_empty() {
                    affected_blocks.push((bid, expired));
                }
            }
            inner
                .permissions
                .active_write_grants
                .retain(|_, v| !v.is_empty());

            for (bid, expired_list) in affected_blocks {
                let meta = inner.find_block_meta(bid);
                let sid = meta.as_ref().map(|(s, _, _)| *s);
                let remaining = inner.permissions.active_write_paths_for(bid, now);
                let hash = if let Some((_, _, cwd)) = meta {
                    let policy = self.block_command_policy_for(&cwd, remaining);
                    update_block_policy_file(&self.run_dir, bid, &policy)
                        .unwrap_or_else(|_| "error".to_owned())
                } else {
                    "removed".to_owned()
                };
                for g in expired_list {
                    expired_write_grants.push((bid, sid, g, hash.clone()));
                }
            }

            // 3. Expired TTL block capability grants.
            let expired_ids: Vec<PermissionGrantId> = inner
                .permissions
                .timed_block_grants
                .iter()
                .filter(|(_, g)| g.expires_at_ms <= now)
                .map(|(&id, _)| id)
                .collect();
            for id in expired_ids {
                if let Some(g) = inner.permissions.timed_block_grants.remove(&id) {
                    expired_timed_block_grants.push(g);
                }
            }

            // 4. Expired unused once write_access grants.
            let expired_once_ids: Vec<PermissionGrantId> = inner
                .permissions
                .pending_once_write_grants
                .iter()
                .filter(|(_, g)| g.expires_at_ms <= now)
                .map(|(&id, _)| id)
                .collect();
            for id in expired_once_ids {
                if let Some(g) = inner.permissions.pending_once_write_grants.remove(&id) {
                    let _ = fs::remove_file(&g.sb_path);
                    let _ = fs::remove_file(&g.json_path);
                    expired_once_write_grants.push(g);
                }
            }

            // 5. Expired unused once block_access grants.
            let mut keep_once = Vec::with_capacity(inner.permissions.once_block_grants.len());
            for g in inner.permissions.once_block_grants.drain(..) {
                if g.expires_at_ms <= now {
                    expired_once_block_grants.push(g);
                } else {
                    keep_once.push(g);
                }
            }
            inner.permissions.once_block_grants = keep_once;

            // 6. Expired delegate tokens.
            inner
                .permissions
                .delegate_tokens
                .retain(|_, rec| rec.expires_at_ms.is_none_or(|exp| exp > now));

            // 7. Prune stale denied cooldowns.
            let cooldown = denied_cooldown_ms();
            inner
                .permissions
                .denied_cooldowns
                .retain(|_, &mut ts| now.saturating_sub(ts) < cooldown);
        }

        // Emit events & audit frames outside the lock.
        for view in timed_out_requests {
            self.audit.record_permission_decision(
                &view.request_id.to_string(),
                view.block_id,
                PermissionDecision::Timeout.as_str(),
                None,
                None,
                Some(PermissionChannel::Server.as_str()),
                Some("server"),
                None,
            );
            self.emit_event(
                "permission.resolved",
                json!({
                    "session": view.session_id,
                    "block": view.block_id,
                    "request": view,
                }),
            );
            self.emit_event(
                "permission.expired",
                json!({
                    "session": view.session_id,
                    "block": view.block_id,
                    "request_id": view.request_id,
                    "reason": "request_timeout",
                }),
            );
        }

        for (bid, sid, g, policy_hash) in expired_write_grants {
            self.audit.record_policy_change(
                "revoke",
                bid,
                &g.canonical_target,
                &g.scope.to_string(),
                Some(&g.grant_id.to_string()),
                &policy_hash,
            );
            self.emit_event(
                "permission.expired",
                json!({
                    "session": sid,
                    "block": bid,
                    "request_id": g.request_id,
                    "grant_id": g.grant_id,
                    "kind": "write_access",
                    "canonical_target": g.canonical_target,
                    "reason": "ttl_expired",
                }),
            );
        }

        for g in expired_timed_block_grants {
            let caps: Vec<Capability> = g.capabilities.iter().copied().collect();
            self.audit
                .record_grant_change("remove", g.target_block, g.grantee_block, &caps);
            self.emit_event(
                "permission.expired",
                json!({
                    "session": g.session_id,
                    "block": g.grantee_block,
                    "target_block": g.target_block,
                    "request_id": g.request_id,
                    "grant_id": g.grant_id,
                    "kind": "block_access",
                    "reason": "ttl_expired",
                }),
            );
        }

        for g in expired_once_write_grants {
            self.audit.record_policy_change(
                "expire",
                g.block_id,
                &g.canonical_target,
                "once",
                Some(&g.grant_id.to_string()),
                &g.policy_hash,
            );
            self.emit_event(
                "permission.expired",
                json!({
                    "session": g.session_id,
                    "block": g.block_id,
                    "request_id": g.request_id,
                    "grant_id": g.grant_id,
                    "kind": "write_access",
                    "canonical_target": g.canonical_target,
                    "reason": "once_claim_window_expired",
                }),
            );
        }

        for g in expired_once_block_grants {
            let caps: Vec<Capability> = g.capabilities.iter().copied().collect();
            self.audit
                .record_grant_change("expire", g.target_block, g.grantee_block, &caps);
            self.emit_event(
                "permission.expired",
                json!({
                    "session": g.session_id,
                    "block": g.grantee_block,
                    "target_block": g.target_block,
                    "request_id": g.request_id,
                    "grant_id": g.grant_id,
                    "kind": "block_access",
                    "reason": "once_claim_window_expired",
                }),
            );
        }
    }

    /// Cleans up pending requests, unused `once` grant files, and policy files
    /// when a block exits, closes, or is destroyed.
    pub(crate) fn cleanup_permissions_for_blocks(&self, blocks: &[(BlockId, Option<u32>)]) {
        if blocks.is_empty() {
            return;
        }
        let ids: Vec<BlockId> = blocks.iter().map(|(b, _)| *b).collect();
        let mut cancelled: Vec<PermissionRequestView> = Vec::new();
        let mut expired_once_write: Vec<PendingOnceWriteGrant> = Vec::new();

        {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            for rec in inner.permissions.requests.values_mut() {
                if rec.view.status == PermissionStatus::Pending && ids.contains(&rec.view.block_id)
                {
                    rec.view.status = PermissionStatus::Cancelled;
                    rec.view.channel = Some(PermissionChannel::Server);
                    rec.view.approver = Some("server".to_owned());
                    let updated = rec.view.clone();
                    let _ = rec.watch_tx.send(updated.clone());
                    cancelled.push(updated);
                }
            }
            for bid in &ids {
                inner.permissions.active_write_grants.remove(bid);
            }
            let drop_once: Vec<PermissionGrantId> = inner
                .permissions
                .pending_once_write_grants
                .iter()
                .filter(|(_, g)| ids.contains(&g.block_id))
                .map(|(&id, _)| id)
                .collect();
            for gid in drop_once {
                if let Some(g) = inner.permissions.pending_once_write_grants.remove(&gid) {
                    let _ = fs::remove_file(&g.sb_path);
                    let _ = fs::remove_file(&g.json_path);
                    expired_once_write.push(g);
                }
            }
            inner
                .permissions
                .timed_block_grants
                .retain(|_, g| !ids.contains(&g.target_block) && !ids.contains(&g.grantee_block));
            inner
                .permissions
                .once_block_grants
                .retain(|g| !ids.contains(&g.target_block) && !ids.contains(&g.grantee_block));
        }

        for &(bid, pid) in blocks {
            cleanup_block_policy_files(&self.run_dir, bid, pid);
        }

        for view in cancelled {
            self.audit.record_permission_decision(
                &view.request_id.to_string(),
                view.block_id,
                PermissionDecision::Cancelled.as_str(),
                None,
                None,
                Some(PermissionChannel::Server.as_str()),
                Some("server"),
                Some("block exited or closed"),
            );
            self.emit_event(
                "permission.resolved",
                json!({
                    "session": view.session_id,
                    "block": view.block_id,
                    "request": view,
                }),
            );
        }

        for g in expired_once_write {
            self.audit.record_policy_change(
                "expire",
                g.block_id,
                &g.canonical_target,
                "once",
                Some(&g.grant_id.to_string()),
                &g.policy_hash,
            );
            self.emit_event(
                "permission.expired",
                json!({
                    "session": g.session_id,
                    "block": g.block_id,
                    "request_id": g.request_id,
                    "grant_id": g.grant_id,
                    "kind": "write_access",
                    "canonical_target": g.canonical_target,
                    "reason": "block_closed",
                }),
            );
        }
    }
}

fn validate_scope(scope: PermissionScope) -> Result<(), RpcError> {
    match scope {
        PermissionScope::Once | PermissionScope::Session => Ok(()),
        PermissionScope::Ttl { ttl_seconds } => {
            if ttl_seconds == 0 || ttl_seconds > MAX_PERMISSION_TIMEOUT_SECS {
                Err(RpcError::new(
                    ErrorCode::InvalidParams,
                    format!("ttl_seconds must be between 1 and {MAX_PERMISSION_TIMEOUT_SECS}"),
                ))
            } else {
                Ok(())
            }
        }
        PermissionScope::Unknown => Err(RpcError::new(
            ErrorCode::InvalidParams,
            "unknown or unsupported permission scope",
        )),
    }
}
