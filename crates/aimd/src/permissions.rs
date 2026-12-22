//! F6 interactive permission requests, immutable floor validation, anti-spam
//! limits, atomic `once` grant file management, TTL auto-revocation, and
//! scoped approve-only delegate tokens.

use std::{
    collections::{BTreeSet, HashMap, HashSet, VecDeque},
    env, fs, io,
    net::Ipv6Addr,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::atomic::{AtomicU64, Ordering},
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
const DEFAULT_RATE_LIMIT_MAX_REQUESTS: usize = 12;
const DEFAULT_RATE_LIMIT_WINDOW_MS: u64 = 60_000;
const MAX_RESOLVED_HISTORY: usize = 256;

static TEMP_FILE_SEQ: AtomicU64 = AtomicU64::new(1);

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

fn rate_limit_max_requests() -> usize {
    env::var("ND7_PERMISSION_RATE_LIMIT_MAX")
        .ok()
        .and_then(|v| v.parse().ok())
        .filter(|&n| n > 0)
        .unwrap_or(DEFAULT_RATE_LIMIT_MAX_REQUESTS)
}

fn rate_limit_window_ms() -> u64 {
    env::var("ND7_PERMISSION_RATE_LIMIT_WINDOW_MS")
        .ok()
        .and_then(|v| v.parse().ok())
        .filter(|&ms| ms > 0)
        .unwrap_or(DEFAULT_RATE_LIMIT_WINDOW_MS)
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
    pub(crate) target_path: PathBuf,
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
    pub(crate) request_timestamps: HashMap<BlockId, VecDeque<u64>>,
    pub(crate) resolving: HashSet<PermissionRequestId>,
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

fn validate_port(port_str: &str) -> Result<u16, String> {
    if port_str.is_empty() || !port_str.bytes().all(|b| b.is_ascii_digit()) {
        return Err("open_url port must be a valid decimal number".to_owned());
    }
    let port: u16 = port_str
        .parse()
        .map_err(|_| "open_url port out of valid 1..=65535 range".to_owned())?;
    if port == 0 {
        return Err("open_url port must not be 0".to_owned());
    }
    Ok(port)
}

/// Validates an `open_url` target (`http://` or `https://`, valid non-empty
/// host or `[ipv6]` literal, optional non-zero `u16` port, no userinfo `@`, no
/// backslashes `\`, no control chars or whitespace, <= 8 KiB).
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
    if authority.is_empty() || authority.contains('@') || authority.contains('\\') {
        return Err(
            "open_url must specify a valid host without userinfo or backslashes".to_owned(),
        );
    }
    if let Some(after_open) = authority.strip_prefix('[') {
        let Some((ipv6_str, tail)) = after_open.split_once(']') else {
            return Err("open_url has unclosed IPv6 bracket".to_owned());
        };
        if ipv6_str.parse::<Ipv6Addr>().is_err() {
            return Err("open_url specifies an invalid IPv6 host literal".to_owned());
        }
        if !tail.is_empty() {
            let Some(port_str) = tail.strip_prefix(':') else {
                return Err(
                    "open_url has unexpected trailing characters after IPv6 host".to_owned(),
                );
            };
            validate_port(port_str)?;
        }
    } else {
        if authority.contains('[') || authority.contains(']') {
            return Err("open_url contains stray IPv6 brackets".to_owned());
        }
        let host = match authority.split_once(':') {
            Some((h, port_str)) => {
                validate_port(port_str)?;
                h
            }
            None => authority,
        };
        if host.is_empty()
            || host.starts_with('.')
            || host.ends_with('.')
            || host.contains("..")
            || !host
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
        {
            return Err("open_url must specify a valid host".to_owned());
        }
    }
    Ok(url.to_owned())
}

fn ensure_private_dir(path: &Path) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.is_dir() {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    format!("refusing symlink or non-dir at {}", path.display()),
                ));
            }
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(path)?;
        }
        Err(e) => return Err(e),
    }
    fs::set_permissions(path, fs::Permissions::from_mode(0o700))
}

struct TempUnlinkGuard {
    path: PathBuf,
    armed: bool,
}

impl TempUnlinkGuard {
    fn new(path: PathBuf) -> Self {
        Self { path, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for TempUnlinkGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = fs::remove_file(&self.path);
        }
    }
}

fn write_atomic_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    write_atomic_private_opts(path, bytes, true)
}

fn write_atomic_private_opts(path: &Path, bytes: &[u8], fsync: bool) -> io::Result<()> {
    use std::io::Write;
    let parent = path.parent().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("atomic write path {} has no parent", path.display()),
        )
    })?;
    ensure_private_dir(parent)?;
    let base = path.file_name().and_then(|n| n.to_str()).unwrap_or("file");
    let seq = TEMP_FILE_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = parent.join(format!(".{base}.tmp.{}.{seq}", std::process::id()));
    let mut guard = TempUnlinkGuard::new(tmp.clone());
    let mut f = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&tmp)?;
    f.write_all(bytes)?;
    if fsync {
        f.sync_all()?;
    }
    drop(f);
    fs::rename(&tmp, path)?;
    guard.disarm();
    Ok(())
}

/// Pre-writes `<run_dir>/blocks/<block_id>/policy.sb` and `<run_dir>/once/<block_id>/.lock`
/// BEFORE the child PTY process is spawned so the child never races ahead of policy creation.
pub(crate) fn write_block_policy_before_spawn(
    run_dir: &Path,
    block_id: BlockId,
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
    write_atomic_private_opts(&block_dir.join("policy.sb"), rendered.as_bytes(), false)?;
    Ok(hash)
}

/// Atomically writes the ephemeral `<run_dir>/blocks/by-pid/<pid>` marker.
pub(crate) fn write_pid_marker(run_dir: &Path, block_id: BlockId, pid: u32) -> io::Result<()> {
    let by_pid_dir = run_dir.join("blocks").join("by-pid");
    ensure_private_dir(&by_pid_dir)?;
    write_atomic_private_opts(
        &by_pid_dir.join(pid.to_string()),
        format!("{block_id}\n").as_bytes(),
        false,
    )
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
    let default_opener = if cfg!(target_os = "macos") {
        "/usr/bin/open"
    } else {
        "xdg-open"
    };
    let opener = env::var_os("ND7_OPEN_CMD")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(default_opener));
    let url = url.to_owned();
    if let Ok(handle) = tokio::runtime::Handle::try_current() {
        handle.spawn(async move {
            if let Ok(mut child) = tokio::process::Command::new(opener)
                .arg(url)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
            {
                let _ = child.wait().await;
            }
        });
    } else {
        let _ = std::thread::Builder::new()
            .name("aimd-url-reaper".to_owned())
            .spawn(move || {
                if let Ok(mut child) = Command::new(opener)
                    .arg(url)
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn()
                {
                    let _ = child.wait();
                }
            });
    }
}

impl ServerState {
    pub(crate) fn write_block_policy_before_spawn_locked(
        &self,
        block_id: BlockId,
        policy: &BlockCommandPolicy,
    ) -> io::Result<String> {
        let _policy_io = self.policy_io_lock.lock().expect("policy_io_lock poisoned");
        write_block_policy_before_spawn(&self.run_dir, block_id, policy)
    }

    pub(crate) fn cleanup_block_policy_files_locked(&self, block_id: BlockId, pid: Option<u32>) {
        let _policy_io = self.policy_io_lock.lock().expect("policy_io_lock poisoned");
        cleanup_block_policy_files(&self.run_dir, block_id, pid);
    }

    pub(crate) fn block_command_policy_for(
        &self,
        project_root: &Path,
        overrides: &nd7_core::policy::SandboxPolicyOverrides,
        dynamic_grants: Vec<PathBuf>,
    ) -> BlockCommandPolicy {
        let tmp = canonical_or_join(&env::temp_dir());
        let mut grants = overrides.allow_write_paths.clone();
        for g in dynamic_grants {
            if !grants.contains(&g) {
                grants.push(g);
            }
        }
        BlockCommandPolicy {
            project: canonical_or_join(project_root),
            home: canonical_or_join(&self.home),
            state: canonical_or_join(&self.state_dir),
            tmp,
            run_dir: canonical_or_join(&self.run_dir),
            owner_sock: canonical_or_join(&self.owner_sock),
            block_sock: canonical_or_join(&self.block_sock),
            grants,
            deny_write_paths: overrides.deny_write_paths.clone(),
            allow_network: overrides.allow_network,
        }
    }

    pub(crate) fn block_command_policy_for_live_block(
        &self,
        inner: &crate::state::InnerState,
        block_id: BlockId,
        fallback_cwd: &Path,
        now: u64,
        extra_grants: &[PathBuf],
    ) -> BlockCommandPolicy {
        let (project_root, policy_spec) = inner
            .find_block_sandbox_context(block_id)
            .unwrap_or_else(|| (fallback_cwd.to_path_buf(), None));
        let overrides = crate::state::resolve_sandbox_overrides_for_policy(policy_spec, &self.home);
        let mut dynamic = inner.permissions.active_write_paths_for(block_id, now);
        for g in extra_grants {
            if !dynamic.contains(g) {
                dynamic.push(g.clone());
            }
        }
        self.block_command_policy_for(&project_root, &overrides, dynamic)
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

            // Anti-spam: cooldown on identical recently denied/cancelled/timed-out requests.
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
                    format!("identical permission request is on cooldown; retry after {rem_s}s"),
                ));
            }

            // Anti-spam: per-block sliding-window rate limit independent of cancel/timeout status.
            let rl_max = rate_limit_max_requests();
            let rl_window = rate_limit_window_ms();
            let cutoff = now.saturating_sub(rl_window);
            let timestamps = inner
                .permissions
                .request_timestamps
                .entry(block_id)
                .or_default();
            while timestamps.front().is_some_and(|&ts| ts <= cutoff) {
                timestamps.pop_front();
            }
            if timestamps.len() >= rl_max {
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!(
                        "block {block_id} exceeded permission request rate limit ({rl_max} per {}s)",
                        rl_window.div_ceil(1000)
                    ),
                ));
            }
            timestamps.push_back(now);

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
        let now = now_ms();
        let (result, timed_out_view) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let (status, deadline_ms, cooldown_key) = {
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
                (
                    rec.view.status,
                    rec.view.deadline_ms,
                    rec.cooldown_key.clone(),
                )
            };
            let is_resolving = inner.permissions.resolving.contains(&params.request_id);
            if status.is_terminal() {
                let view = inner
                    .permissions
                    .requests
                    .get(&params.request_id)
                    .expect("request present")
                    .view
                    .clone();
                ((view, None, 0), None)
            } else if deadline_ms <= now && !is_resolving {
                inner.permissions.denied_cooldowns.insert(cooldown_key, now);
                let rec = inner
                    .permissions
                    .requests
                    .get_mut(&params.request_id)
                    .expect("request present");
                rec.view.status = PermissionStatus::Timeout;
                rec.view.channel = Some(PermissionChannel::Server);
                rec.view.approver = Some("server".to_owned());
                let updated = rec.view.clone();
                let _ = rec.watch_tx.send(updated.clone());
                inner.permissions.prune_resolved_history();
                ((updated.clone(), None, 0), Some(updated))
            } else {
                let rec = inner
                    .permissions
                    .requests
                    .get(&params.request_id)
                    .expect("request present");
                let view = rec.view.clone();
                let remaining = if is_resolving {
                    view.deadline_ms.saturating_sub(now).max(1000)
                } else {
                    view.deadline_ms.saturating_sub(now).max(1)
                };
                let wait_ms = params.wait_ms.unwrap_or(remaining).min(remaining);
                ((view, Some(rec.watch_tx.subscribe()), wait_ms), None)
            }
        };

        if let Some(view) = timed_out_view {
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

        Ok(result)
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
            {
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
            }
            if inner.permissions.resolving.contains(&params.request_id) {
                return Err(RpcError::new(
                    ErrorCode::InvalidParams,
                    format!(
                        "permission request {} is currently being resolved",
                        params.request_id
                    ),
                ));
            }
            let (updated, cooldown_key) = {
                let rec = inner
                    .permissions
                    .requests
                    .get_mut(&params.request_id)
                    .expect("request verified present");
                rec.view.status = PermissionStatus::Cancelled;
                rec.view.channel = Some(PermissionChannel::Server);
                rec.view.approver = Some(match principal {
                    Principal::Owner => "owner".to_owned(),
                    Principal::Block(b) => b.to_string(),
                    Principal::ApproveDelegate(d) => d.to_string(),
                });
                let updated = rec.view.clone();
                let _ = rec.watch_tx.send(updated.clone());
                (updated, rec.cooldown_key.clone())
            };
            if matches!(principal, Principal::Block(_)) {
                inner
                    .permissions
                    .denied_cooldowns
                    .insert(cooldown_key, now_ms());
            }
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

        enum ResolvePlan {
            Immediate(PermissionRequestView, PostResolveAudit),
            WriteOnce {
                block_id: BlockId,
                session_id: SessionId,
                grant_id: PermissionGrantId,
                target_path: PathBuf,
                canonical_target: String,
                expires_at_ms: u64,
                meta: OnceGrantMeta,
            },
            WriteActive {
                block_id: BlockId,
                grant_id: PermissionGrantId,
                target_path: PathBuf,
                canonical_target: String,
                effective_scope: PermissionScope,
                expires_at_ms: Option<u64>,
            },
        }

        let plan = {
            let mut inner = self.inner.lock().expect("state lock poisoned");

            // Check request exists, is pending, not currently being resolved, and not expired.
            let (
                block_id,
                session_id,
                kind,
                canonical_target,
                canonical_path,
                requested_scope,
                cooldown_key,
            ) = {
                if inner.permissions.resolving.contains(&params.request_id) {
                    return Err(RpcError::new(
                        ErrorCode::InvalidParams,
                        format!(
                            "permission request {} is already being resolved",
                            params.request_id
                        ),
                    ));
                }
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
                if rec.view.deadline_ms <= now {
                    return Err(RpcError::new(
                        ErrorCode::Timeout,
                        format!("permission request {} has expired", rec.view.request_id),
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
                ResolvePlan::Immediate(updated, PostResolveAudit::None)
            } else {
                // Approved!
                let effective_scope = params.scope.unwrap_or(requested_scope);
                validate_scope(effective_scope)?;
                if !inner.block_exists(block_id) {
                    return Err(RpcError::new(
                        ErrorCode::NotFound,
                        format!("requesting block no longer exists: {block_id}"),
                    ));
                }
                let grant_id = PermissionGrantId::new_v7();

                match &kind {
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
                        if inner.find_block_meta(block_id).is_none() {
                            return Err(RpcError::new(
                                ErrorCode::NotFound,
                                format!("requesting block no longer exists: {block_id}"),
                            ));
                        }
                        match effective_scope {
                            PermissionScope::Once => {
                                let exp = now.saturating_add(once_claim_window_ms());
                                let meta = OnceGrantMeta {
                                    request_id: params.request_id.to_string(),
                                    grant_id: grant_id.to_string(),
                                    block_id: block_id.to_string(),
                                    canonical_target: canonical_target.clone(),
                                    created_at_ms: now,
                                    expires_at_ms: exp,
                                };
                                inner.permissions.resolving.insert(params.request_id);
                                ResolvePlan::WriteOnce {
                                    block_id,
                                    session_id,
                                    grant_id,
                                    target_path,
                                    canonical_target,
                                    expires_at_ms: exp,
                                    meta,
                                }
                            }
                            PermissionScope::Ttl { ttl_seconds } => {
                                let exp = now.saturating_add(ttl_seconds.saturating_mul(1000));
                                inner.permissions.resolving.insert(params.request_id);
                                ResolvePlan::WriteActive {
                                    block_id,
                                    grant_id,
                                    target_path,
                                    canonical_target,
                                    effective_scope,
                                    expires_at_ms: Some(exp),
                                }
                            }
                            PermissionScope::Session => {
                                inner.permissions.resolving.insert(params.request_id);
                                ResolvePlan::WriteActive {
                                    block_id,
                                    grant_id,
                                    target_path,
                                    canonical_target,
                                    effective_scope,
                                    expires_at_ms: None,
                                }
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
                        let rec = inner
                            .permissions
                            .requests
                            .get_mut(&params.request_id)
                            .expect("request present");
                        rec.view.status = PermissionStatus::Approved;
                        rec.view.granted_scope = Some(effective_scope);
                        rec.view.grant_id = Some(grant_id);
                        rec.view.expires_at_ms = exp;
                        rec.view.note = note.clone();
                        rec.view.channel = Some(channel);
                        rec.view.approver = Some(approver.clone());
                        let updated = rec.view.clone();
                        let _ = rec.watch_tx.send(updated.clone());
                        inner.permissions.prune_resolved_history();
                        ResolvePlan::Immediate(
                            updated,
                            PostResolveAudit::BlockGrantAdd {
                                target_block: *target_block,
                                grantee_block: block_id,
                                capabilities: capabilities.clone(),
                            },
                        )
                    }
                    PermissionKind::OpenUrl { url } => {
                        let url_owned = url.clone();
                        let rec = inner
                            .permissions
                            .requests
                            .get_mut(&params.request_id)
                            .expect("request present");
                        rec.view.status = PermissionStatus::Approved;
                        rec.view.granted_scope = Some(effective_scope);
                        rec.view.grant_id = Some(grant_id);
                        rec.view.expires_at_ms = None;
                        rec.view.note = note.clone();
                        rec.view.channel = Some(channel);
                        rec.view.approver = Some(approver.clone());
                        let updated = rec.view.clone();
                        let _ = rec.watch_tx.send(updated.clone());
                        inner.permissions.prune_resolved_history();
                        ResolvePlan::Immediate(updated, PostResolveAudit::OpenUrl(url_owned))
                    }
                    PermissionKind::Unknown => {
                        return Err(RpcError::new(
                            ErrorCode::InvalidParams,
                            "unsupported permission kind",
                        ));
                    }
                }
            }
        };

        // Perform any filesystem writes for WriteAccess strictly OUTSIDE `self.inner.lock()`,
        // serialized under `self.policy_io_lock` (lock order: `policy_io_lock -> inner`).
        let (view, post_audit) = match plan {
            ResolvePlan::Immediate(view, post) => (view, post),
            ResolvePlan::WriteOnce {
                block_id,
                session_id,
                grant_id,
                target_path,
                canonical_target,
                expires_at_ms,
                meta,
            } => {
                let _policy_io = self.policy_io_lock.lock().expect("policy_io_lock poisoned");
                let policy = {
                    let mut inner = self.inner.lock().expect("state lock poisoned");
                    let Some((_, _, block_cwd)) = inner.find_block_meta(block_id) else {
                        inner.permissions.resolving.remove(&params.request_id);
                        return Err(RpcError::new(
                            ErrorCode::NotFound,
                            format!("requesting block no longer exists: {block_id}"),
                        ));
                    };
                    match inner.permissions.requests.get(&params.request_id) {
                        None => {
                            inner.permissions.resolving.remove(&params.request_id);
                            return Err(RpcError::new(
                                ErrorCode::NotFound,
                                format!("permission request not found: {}", params.request_id),
                            ));
                        }
                        Some(rec) if rec.view.status.is_terminal() => {
                            let st = rec.view.status;
                            inner.permissions.resolving.remove(&params.request_id);
                            return Err(RpcError::new(
                                ErrorCode::InvalidParams,
                                format!("permission request {} is already {st}", params.request_id),
                            ));
                        }
                        Some(_) => {}
                    }
                    self.block_command_policy_for_live_block(
                        &inner,
                        block_id,
                        &block_cwd,
                        now_ms(),
                        &[],
                    )
                };
                let write_res =
                    write_once_grant_files(&self.run_dir, block_id, &meta, &policy, &target_path);
                let (sb_path, json_path, hash) = match write_res {
                    Ok(ok) => ok,
                    Err(e) => {
                        let mut inner = self.inner.lock().expect("state lock poisoned");
                        inner.permissions.resolving.remove(&params.request_id);
                        return Err(RpcError::new(
                            ErrorCode::Internal,
                            format!("failed to write once grant file: {e}"),
                        ));
                    }
                };
                let (commit_res, block_removed) = {
                    let mut inner = self.inner.lock().expect("state lock poisoned");
                    inner.permissions.resolving.remove(&params.request_id);
                    if !inner.block_exists(block_id) {
                        (
                            Err(RpcError::new(
                                ErrorCode::NotFound,
                                format!("requesting block no longer exists: {block_id}"),
                            )),
                            true,
                        )
                    } else {
                        let req_err = match inner.permissions.requests.get(&params.request_id) {
                            None => Some(RpcError::new(
                                ErrorCode::NotFound,
                                format!("permission request not found: {}", params.request_id),
                            )),
                            Some(rec) if rec.view.status.is_terminal() => Some(RpcError::new(
                                ErrorCode::InvalidParams,
                                format!(
                                    "permission request {} is already {}",
                                    rec.view.request_id, rec.view.status
                                ),
                            )),
                            Some(_) => None,
                        };
                        if let Some(err) = req_err {
                            (Err(err), false)
                        } else {
                            inner.permissions.pending_once_write_grants.insert(
                                grant_id,
                                PendingOnceWriteGrant {
                                    request_id: params.request_id,
                                    grant_id,
                                    block_id,
                                    session_id,
                                    target_path,
                                    canonical_target: canonical_target.clone(),
                                    sb_path: sb_path.clone(),
                                    json_path: json_path.clone(),
                                    expires_at_ms,
                                    policy_hash: hash.clone(),
                                },
                            );
                            let rec = inner
                                .permissions
                                .requests
                                .get_mut(&params.request_id)
                                .expect("request verified present and non-terminal");
                            rec.view.status = PermissionStatus::Approved;
                            rec.view.granted_scope = Some(PermissionScope::Once);
                            rec.view.grant_id = Some(grant_id);
                            rec.view.expires_at_ms = Some(expires_at_ms);
                            rec.view.note = note.clone();
                            rec.view.channel = Some(channel);
                            rec.view.approver = Some(approver.clone());
                            let updated = rec.view.clone();
                            let _ = rec.watch_tx.send(updated.clone());
                            inner.permissions.prune_resolved_history();
                            (Ok(updated), false)
                        }
                    }
                };
                let updated = match commit_res {
                    Ok(v) => v,
                    Err(err) => {
                        let _ = fs::remove_file(&sb_path);
                        let _ = fs::remove_file(&json_path);
                        if block_removed {
                            cleanup_block_policy_files(&self.run_dir, block_id, None);
                        }
                        return Err(err);
                    }
                };
                (
                    updated,
                    PostResolveAudit::PolicyGrant {
                        block: block_id,
                        target: canonical_target,
                        scope: PermissionScope::Once.to_string(),
                        grant_id,
                        policy_hash: hash,
                    },
                )
            }
            ResolvePlan::WriteActive {
                block_id,
                grant_id,
                target_path,
                canonical_target,
                effective_scope,
                expires_at_ms,
            } => {
                let _policy_io = self.policy_io_lock.lock().expect("policy_io_lock poisoned");
                let policy = {
                    let mut inner = self.inner.lock().expect("state lock poisoned");
                    let Some((_, _, block_cwd)) = inner.find_block_meta(block_id) else {
                        inner.permissions.resolving.remove(&params.request_id);
                        return Err(RpcError::new(
                            ErrorCode::NotFound,
                            format!("requesting block no longer exists: {block_id}"),
                        ));
                    };
                    match inner.permissions.requests.get(&params.request_id) {
                        None => {
                            inner.permissions.resolving.remove(&params.request_id);
                            return Err(RpcError::new(
                                ErrorCode::NotFound,
                                format!("permission request not found: {}", params.request_id),
                            ));
                        }
                        Some(rec) if rec.view.status.is_terminal() => {
                            let st = rec.view.status;
                            inner.permissions.resolving.remove(&params.request_id);
                            return Err(RpcError::new(
                                ErrorCode::InvalidParams,
                                format!("permission request {} is already {st}", params.request_id),
                            ));
                        }
                        Some(_) => {}
                    }
                    self.block_command_policy_for_live_block(
                        &inner,
                        block_id,
                        &block_cwd,
                        now_ms(),
                        std::slice::from_ref(&target_path),
                    )
                };
                let hash = match update_block_policy_file(&self.run_dir, block_id, &policy) {
                    Ok(h) => h,
                    Err(e) => {
                        let mut inner = self.inner.lock().expect("state lock poisoned");
                        inner.permissions.resolving.remove(&params.request_id);
                        return Err(RpcError::new(
                            ErrorCode::Internal,
                            format!("failed to update block policy: {e}"),
                        ));
                    }
                };
                enum ActiveCommit {
                    Committed {
                        updated: Box<PermissionRequestView>,
                        refresh: Option<BlockCommandPolicy>,
                    },
                    BlockRemoved(RpcError),
                    RequestInvalid {
                        err: RpcError,
                        rollback_policy: BlockCommandPolicy,
                    },
                }
                let commit = {
                    let mut inner = self.inner.lock().expect("state lock poisoned");
                    inner.permissions.resolving.remove(&params.request_id);
                    if let Some((_, _, block_cwd)) = inner.find_block_meta(block_id) {
                        let req_err = match inner.permissions.requests.get(&params.request_id) {
                            None => Some(RpcError::new(
                                ErrorCode::NotFound,
                                format!("permission request not found: {}", params.request_id),
                            )),
                            Some(rec) if rec.view.status.is_terminal() => Some(RpcError::new(
                                ErrorCode::InvalidParams,
                                format!(
                                    "permission request {} is already {}",
                                    rec.view.request_id, rec.view.status
                                ),
                            )),
                            Some(_) => None,
                        };
                        if let Some(err) = req_err {
                            ActiveCommit::RequestInvalid {
                                err,
                                rollback_policy: self.block_command_policy_for_live_block(
                                    &inner,
                                    block_id,
                                    &block_cwd,
                                    now_ms(),
                                    &[],
                                ),
                            }
                        } else {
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
                                    expires_at_ms,
                                });
                            let latest_policy = self.block_command_policy_for_live_block(
                                &inner,
                                block_id,
                                &block_cwd,
                                now_ms(),
                                &[],
                            );
                            let refresh = if latest_policy != policy {
                                Some(latest_policy)
                            } else {
                                None
                            };
                            let rec = inner
                                .permissions
                                .requests
                                .get_mut(&params.request_id)
                                .expect("request verified present and non-terminal");
                            rec.view.status = PermissionStatus::Approved;
                            rec.view.granted_scope = Some(effective_scope);
                            rec.view.grant_id = Some(grant_id);
                            rec.view.expires_at_ms = expires_at_ms;
                            rec.view.note = note.clone();
                            rec.view.channel = Some(channel);
                            rec.view.approver = Some(approver.clone());
                            let updated = rec.view.clone();
                            if refresh.is_none() {
                                let _ = rec.watch_tx.send(updated.clone());
                                inner.permissions.prune_resolved_history();
                            }
                            ActiveCommit::Committed {
                                updated: Box::new(updated),
                                refresh,
                            }
                        }
                    } else {
                        ActiveCommit::BlockRemoved(RpcError::new(
                            ErrorCode::NotFound,
                            format!("requesting block no longer exists: {block_id}"),
                        ))
                    }
                };
                let (updated, final_hash) = match commit {
                    ActiveCommit::BlockRemoved(err) => {
                        cleanup_block_policy_files(&self.run_dir, block_id, None);
                        return Err(err);
                    }
                    ActiveCommit::RequestInvalid {
                        err,
                        rollback_policy,
                    } => {
                        let _ = update_block_policy_file(&self.run_dir, block_id, &rollback_policy);
                        return Err(err);
                    }
                    ActiveCommit::Committed { updated, refresh } => {
                        let updated = *updated;
                        let h = if let Some(refresh) = refresh {
                            let still_exists = self
                                .inner
                                .lock()
                                .expect("state lock poisoned")
                                .block_exists(block_id);
                            let h = if still_exists {
                                update_block_policy_file(&self.run_dir, block_id, &refresh)
                                    .unwrap_or(hash)
                            } else {
                                cleanup_block_policy_files(&self.run_dir, block_id, None);
                                hash
                            };
                            let mut inner = self.inner.lock().expect("state lock poisoned");
                            if let Some(rec) = inner.permissions.requests.get(&params.request_id) {
                                let _ = rec.watch_tx.send(updated.clone());
                            }
                            inner.permissions.prune_resolved_history();
                            h
                        } else {
                            hash
                        };
                        (updated, h)
                    }
                };
                (
                    updated,
                    PostResolveAudit::PolicyGrant {
                        block: block_id,
                        target: canonical_target,
                        scope: effective_scope.to_string(),
                        grant_id,
                        policy_hash: final_hash,
                    },
                )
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

        // Ensure files are cleaned up defensively if still on disk, serialized
        // against concurrent `sweep_permission_expirations` rewrites.
        {
            let _policy_io = self.policy_io_lock.lock().expect("policy_io_lock poisoned");
            let _ = fs::remove_file(&removed.sb_path);
            let _ = fs::remove_file(&removed.json_path);
        }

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
        let (block_cwd, mut writable_roots, once_candidates, block_grants, pending_requests) = {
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
            let once_candidates: Vec<(PathBuf, ActiveWriteGrantView)> = inner
                .permissions
                .pending_once_write_grants
                .values()
                .filter(|g| g.block_id == block_id && g.expires_at_ms > now)
                .map(|g| {
                    (
                        g.sb_path.clone(),
                        ActiveWriteGrantView {
                            path: g.canonical_target.clone(),
                            scope: PermissionScope::Once,
                            grant_id: Some(g.grant_id),
                            expires_at_ms: Some(g.expires_at_ms),
                        },
                    )
                })
                .collect();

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
                .filter(|r| {
                    r.view.block_id == block_id && r.view.status == PermissionStatus::Pending
                })
                .map(|r| r.view.clone())
                .collect();
            (
                block_cwd,
                writable_roots,
                once_candidates,
                block_grants,
                pending_requests,
            )
        };

        for (sb_path, view) in once_candidates {
            if sb_path.is_file() {
                writable_roots.push(view);
            }
        }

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
        let mut affected_write_blocks: Vec<(BlockId, Option<SessionId>, Vec<ActiveWriteGrant>)> =
            Vec::new();
        let mut expired_timed_block_grants: Vec<TimedBlockGrant> = Vec::new();
        let mut expired_once_write_grants: Vec<PendingOnceWriteGrant> = Vec::new();
        let mut expired_once_block_grants: Vec<OnceBlockGrant> = Vec::new();
        let mut pending_file_removals: Vec<PathBuf> = Vec::new();

        {
            let mut inner = self.inner.lock().expect("state lock poisoned");

            // 1. Pending requests past deadline -> Timeout (skipping requests currently
            //    mid-resolution so off-lock policy writes are never raced by sweep).
            let mut timeout_cooldowns: Vec<(BlockId, String, String)> = Vec::new();
            {
                let perms = &mut inner.permissions;
                for (req_id, rec) in &mut perms.requests {
                    if rec.view.status == PermissionStatus::Pending
                        && rec.view.deadline_ms <= now
                        && !perms.resolving.contains(req_id)
                    {
                        rec.view.status = PermissionStatus::Timeout;
                        rec.view.channel = Some(PermissionChannel::Server);
                        rec.view.approver = Some("server".to_owned());
                        let updated = rec.view.clone();
                        let _ = rec.watch_tx.send(updated.clone());
                        timeout_cooldowns.push(rec.cooldown_key.clone());
                        timed_out_requests.push(updated);
                    }
                }
            }
            for key in timeout_cooldowns {
                inner.permissions.denied_cooldowns.insert(key, now);
            }
            if !timed_out_requests.is_empty() {
                inner.permissions.prune_resolved_history();
            }

            // 2. Expired TTL write grants -> remove from in-memory table; policy.sb and
            //    unclaimed `Once` `.sb` rewrites are rendered and written below under
            //    `policy_io_lock` after re-reading live grants and verifying `block_exists`.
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
                let sid = inner.find_block_meta(bid).map(|(s, _, _)| s);
                affected_write_blocks.push((bid, sid, expired_list));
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

            // 4. Expired unused once write_access grants (unlink outside lock).
            let expired_once_ids: Vec<PermissionGrantId> = inner
                .permissions
                .pending_once_write_grants
                .iter()
                .filter(|(_, g)| g.expires_at_ms <= now)
                .map(|(&id, _)| id)
                .collect();
            for id in expired_once_ids {
                if let Some(g) = inner.permissions.pending_once_write_grants.remove(&id) {
                    pending_file_removals.push(g.sb_path.clone());
                    pending_file_removals.push(g.json_path.clone());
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

            // 7. Prune stale denied cooldowns and sliding-window rate-limit timestamps.
            let cooldown = denied_cooldown_ms();
            inner
                .permissions
                .denied_cooldowns
                .retain(|_, &mut ts| now.saturating_sub(ts) < cooldown);
            let rl_cutoff = now.saturating_sub(rate_limit_window_ms());
            inner.permissions.request_timestamps.retain(|_, ts_queue| {
                while ts_queue.front().is_some_and(|&ts| ts <= rl_cutoff) {
                    ts_queue.pop_front();
                }
                !ts_queue.is_empty()
            });
        }

        // Execute all file writes & removals strictly OUTSIDE `self.inner.lock()`,
        // serialized under `self.policy_io_lock` (lock order: `policy_io_lock -> inner`).
        if !affected_write_blocks.is_empty() || !pending_file_removals.is_empty() {
            let _policy_io = self.policy_io_lock.lock().expect("policy_io_lock poisoned");
            for (bid, fallback_sid, expired_list) in affected_write_blocks {
                // Re-read current live `active_write_paths_for` AND verify `block_exists`
                // right before writing so sweeps can never clobber a concurrently approved
                // grant or recreate a closed block's directory.
                let fresh_now = now_ms();
                let write_plan = {
                    let mut inner = self.inner.lock().expect("state lock poisoned");
                    if let Some((live_sid, _, _, _, exited, cwd)) =
                        inner.find_block_runtime_info(bid)
                        && !exited
                    {
                        let policy = self.block_command_policy_for_live_block(
                            &inner,
                            bid,
                            &cwd,
                            fresh_now,
                            &[],
                        );
                        let rendered = policy.render();
                        let h = profile_hash(&rendered);
                        let mut once_rewrites = Vec::new();
                        for once_grant in inner.permissions.pending_once_write_grants.values_mut() {
                            if once_grant.block_id == bid && once_grant.expires_at_ms > fresh_now {
                                let once_rendered = policy.render_with_extra_grants(
                                    std::slice::from_ref(&once_grant.target_path),
                                );
                                once_grant.policy_hash = profile_hash(&once_rendered);
                                once_rewrites.push((once_grant.sb_path.clone(), once_rendered));
                            }
                        }
                        Some((live_sid, rendered, h, once_rewrites))
                    } else {
                        None
                    }
                };
                let (sid, hash) = if let Some((live_sid, rendered, h, once_rewrites)) = write_plan {
                    let block_dir = self.run_dir.join("blocks").join(bid.to_string());
                    let _ = write_atomic_private(&block_dir.join("policy.sb"), rendered.as_bytes());
                    for (sb_path, once_rendered) in once_rewrites {
                        if sb_path.is_file() {
                            let _ = write_atomic_private(&sb_path, once_rendered.as_bytes());
                        }
                    }
                    (Some(live_sid), h)
                } else {
                    (fallback_sid, "removed".to_owned())
                };
                for g in expired_list {
                    expired_write_grants.push((bid, sid, g, hash.clone()));
                }
            }
            for path in pending_file_removals {
                let _ = fs::remove_file(&path);
            }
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

    /// Atomically verifies `block_id` still owns `expected_runtime_gen` under
    /// `policy_io_lock -> inner`, cleans up its permissions & policy files, and
    /// returns `Some(session_id)` only if the runtime generation matched.
    ///
    /// Prevents a TOCTOU race where an exiting pre-respawn runtime unlinks the
    /// newly respawned runtime's `policy.sb` / PID marker or emits a stale
    /// `block.exited` event.
    pub(crate) fn cleanup_permissions_for_exited_runtime(
        &self,
        block_id: BlockId,
        expected_runtime_gen: u64,
    ) -> Option<SessionId> {
        let mut cancelled: Vec<PermissionRequestView> = Vec::new();
        let mut expired_once_write: Vec<PendingOnceWriteGrant> = Vec::new();
        let session_id: SessionId;

        {
            let _policy_io = self.policy_io_lock.lock().expect("policy_io_lock poisoned");
            let pid: u32;
            {
                let mut inner = self.inner.lock().expect("state lock poisoned");
                let (sid, live_gen, matched_pid, _, _, _) =
                    inner.find_block_runtime_info(block_id)?;
                if live_gen != expected_runtime_gen {
                    return None;
                }
                session_id = sid;
                pid = matched_pid;

                for rec in inner.permissions.requests.values_mut() {
                    if rec.view.status == PermissionStatus::Pending && rec.view.block_id == block_id
                    {
                        rec.view.status = PermissionStatus::Cancelled;
                        rec.view.channel = Some(PermissionChannel::Server);
                        rec.view.approver = Some("server".to_owned());
                        let updated = rec.view.clone();
                        let _ = rec.watch_tx.send(updated.clone());
                        cancelled.push(updated);
                    }
                }
                inner.permissions.active_write_grants.remove(&block_id);
                inner.permissions.request_timestamps.remove(&block_id);
                let drop_once: Vec<PermissionGrantId> = inner
                    .permissions
                    .pending_once_write_grants
                    .iter()
                    .filter(|(_, g)| g.block_id == block_id)
                    .map(|(&id, _)| id)
                    .collect();
                for gid in drop_once {
                    if let Some(g) = inner.permissions.pending_once_write_grants.remove(&gid) {
                        expired_once_write.push(g);
                    }
                }
                inner
                    .permissions
                    .timed_block_grants
                    .retain(|_, g| g.target_block != block_id && g.grantee_block != block_id);
                inner
                    .permissions
                    .once_block_grants
                    .retain(|g| g.target_block != block_id && g.grantee_block != block_id);
            }

            for g in &expired_once_write {
                let _ = fs::remove_file(&g.sb_path);
                let _ = fs::remove_file(&g.json_path);
            }
            cleanup_block_policy_files(&self.run_dir, block_id, Some(pid));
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

        Some(session_id)
    }

    /// Reconciles `blocks/<block_id>/policy.sb` on disk with the currently live
    /// runtime for `block_id` under `policy_io_lock -> inner`.
    ///
    /// Used on respawn spawn/commit failure (to restore the still-live old runtime's
    /// policy without deleting it) and skips writing if the live runtime has already
    /// exited or is unsandboxed.
    pub(crate) fn reconcile_policy_for_live_block(
        &self,
        block_id: BlockId,
        expected_runtime_gen: Option<u64>,
    ) {
        let _policy_io = self.policy_io_lock.lock().expect("policy_io_lock poisoned");
        let now = now_ms();
        let desired: Option<Option<BlockCommandPolicy>> = {
            let inner = self.inner.lock().expect("state lock poisoned");
            let Some((_, live_gen, _, sandboxed, exited, cwd)) =
                inner.find_block_runtime_info(block_id)
            else {
                return;
            };
            if expected_runtime_gen.is_some_and(|g| live_gen != g) || exited {
                return;
            }
            if sandboxed {
                Some(Some(self.block_command_policy_for_live_block(
                    &inner,
                    block_id,
                    &cwd,
                    now,
                    &[],
                )))
            } else {
                Some(None)
            }
        };
        match desired {
            Some(Some(cmd_policy)) => {
                if let Err(e) =
                    write_block_policy_before_spawn(&self.run_dir, block_id, &cmd_policy)
                {
                    eprintln!("aimd: failed to reconcile command policy for {block_id}: {e}");
                }
            }
            Some(None) => {
                cleanup_block_policy_files(&self.run_dir, block_id, None);
            }
            None => {}
        }
    }

    /// Drains any pre-respawn `once` write grants (whose `.sb` files bake in the
    /// old policy/network/project rules), cancels pending `WriteAccess` requests
    /// for `block_id`, and reconciles `policy.sb` for the live respawned runtime
    /// under strict `policy_io_lock -> inner` ordering.
    pub(crate) fn clear_stale_once_grants_and_reconcile_policy(
        &self,
        block_id: BlockId,
        expected_runtime_gen: Option<u64>,
    ) {
        let mut cancelled: Vec<PermissionRequestView> = Vec::new();
        let mut expired_once_write: Vec<PendingOnceWriteGrant> = Vec::new();
        {
            let _policy_io = self.policy_io_lock.lock().expect("policy_io_lock poisoned");
            let now = now_ms();
            let desired: Option<Option<BlockCommandPolicy>> = {
                let mut inner = self.inner.lock().expect("state lock poisoned");
                for rec in inner.permissions.requests.values_mut() {
                    if rec.view.status == PermissionStatus::Pending
                        && rec.view.block_id == block_id
                        && matches!(rec.view.kind, PermissionKind::WriteAccess { .. })
                    {
                        rec.view.status = PermissionStatus::Cancelled;
                        rec.view.channel = Some(PermissionChannel::Server);
                        rec.view.approver = Some("server".to_owned());
                        let updated = rec.view.clone();
                        let _ = rec.watch_tx.send(updated.clone());
                        cancelled.push(updated);
                    }
                }
                let drop_once: Vec<PermissionGrantId> = inner
                    .permissions
                    .pending_once_write_grants
                    .iter()
                    .filter(|(_, g)| g.block_id == block_id)
                    .map(|(&id, _)| id)
                    .collect();
                for gid in drop_once {
                    if let Some(g) = inner.permissions.pending_once_write_grants.remove(&gid) {
                        expired_once_write.push(g);
                    }
                }
                if let Some((_, live_gen, _, sandboxed, exited, cwd)) =
                    inner.find_block_runtime_info(block_id)
                    && expected_runtime_gen.is_none_or(|g| live_gen == g)
                    && !exited
                {
                    if sandboxed {
                        Some(Some(self.block_command_policy_for_live_block(
                            &inner,
                            block_id,
                            &cwd,
                            now,
                            &[],
                        )))
                    } else {
                        Some(None)
                    }
                } else {
                    None
                }
            };

            for g in &expired_once_write {
                let _ = fs::remove_file(&g.sb_path);
                let _ = fs::remove_file(&g.json_path);
            }
            match desired {
                Some(Some(cmd_policy)) => {
                    if let Err(e) =
                        write_block_policy_before_spawn(&self.run_dir, block_id, &cmd_policy)
                    {
                        eprintln!("aimd: failed to reconcile command policy for {block_id}: {e}");
                    }
                }
                Some(None) => {
                    cleanup_block_policy_files(&self.run_dir, block_id, None);
                }
                None => {}
            }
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
                Some("block respawned"),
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
                    "reason": "block_respawned",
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
                inner.permissions.request_timestamps.remove(bid);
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

        {
            let _policy_io = self.policy_io_lock.lock().expect("policy_io_lock poisoned");
            for g in &expired_once_write {
                let _ = fs::remove_file(&g.sb_path);
                let _ = fs::remove_file(&g.json_path);
            }
            for &(bid, pid) in blocks {
                cleanup_block_policy_files(&self.run_dir, bid, pid);
            }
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

#[cfg(test)]
mod tests {
    use std::{
        collections::BTreeMap,
        sync::Arc,
        thread,
        time::{Duration, Instant},
    };

    use nd7_proto::{id::SessionId, methods::SessionCreateParams};

    use super::*;
    use crate::audit::AuditLog;

    struct TestEnv {
        root: PathBuf,
        home: PathBuf,
        state: Arc<ServerState>,
        session_id: SessionId,
        block_id: BlockId,
    }

    impl TestEnv {
        fn new(tag: &str) -> Self {
            let seq = TEMP_FILE_SEQ.fetch_add(1, Ordering::Relaxed);
            let root =
                env::temp_dir().join(format!("aimd-perm-df4-{tag}-{}-{seq}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            let home = root.join("home");
            let run_dir = root.join("run");
            let state_dir = root.join("state");
            let cwd = root.join("project");
            fs::create_dir_all(&home).unwrap();
            fs::create_dir_all(&run_dir).unwrap();
            fs::create_dir_all(&state_dir).unwrap();
            fs::create_dir_all(&cwd).unwrap();

            let owner_sock = run_dir.join("owner.sock");
            let block_sock = run_dir.join("aimd.sock");
            let audit = Arc::new(AuditLog::open_in(&state_dir).expect("open isolated audit log"));
            let state = ServerState::new(
                home.clone(),
                run_dir,
                state_dir,
                owner_sock,
                block_sock,
                PathBuf::from("/usr/bin/true"),
                None,
                audit,
            );
            let created = state
                .session_create(
                    Principal::Owner,
                    SessionCreateParams {
                        label: Some(format!("df4-{tag}")),
                        cwd: Some(cwd.to_string_lossy().into_owned()),
                        argv: Some(vec!["/bin/sleep".to_owned(), "60".to_owned()]),
                        cols: Some(80),
                        rows: Some(24),
                        no_sandbox: true,
                        sandbox_policy: None,
                        env: BTreeMap::new(),
                    },
                )
                .expect("create isolated test session");
            Self {
                root,
                home,
                state,
                session_id: created.session.id,
                block_id: created.block_id,
            }
        }

        fn make_target_dir(&self, name: &str) -> PathBuf {
            let p = self.root.join("targets").join(name);
            fs::create_dir_all(&p).unwrap();
            canonical_or_join(&p)
        }

        fn request_write(&self, target: &Path, scope: PermissionScope) -> PermissionRequestId {
            let (view, _, _) = self
                .state
                .permission_request(
                    Principal::Block(self.block_id),
                    PermissionRequestParams {
                        block: Some(self.block_id),
                        kind: PermissionKind::WriteAccess {
                            path: target.to_string_lossy().into_owned(),
                        },
                        scope,
                        reason: format!("test grant for {}", target.display()),
                        timeout_seconds: Some(60),
                        wait: false,
                        wait_ms: None,
                    },
                )
                .expect("permission_request");
            view.request_id
        }
    }

    impl Drop for TestEnv {
        fn drop(&mut self) {
            let _ = self
                .state
                .session_destroy(Principal::Owner, self.session_id);
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    #[test]
    fn df4_1_resolving_guards_cancel_wait_and_sweep() {
        let env = TestEnv::new("resolving-guard");
        let target = env.make_target_dir("dir-a");
        let req_id = env.request_write(&target, PermissionScope::Session);

        // Simulate an in-flight off-lock resolve whose request deadline just passed.
        {
            let mut inner = env.state.inner.lock().unwrap();
            inner.permissions.resolving.insert(req_id);
            inner
                .permissions
                .requests
                .get_mut(&req_id)
                .unwrap()
                .view
                .deadline_ms = now_ms().saturating_sub(5_000);
        }

        // 1. `permission_cancel` must reject with InvalidParams while resolving.
        let cancel_err = env
            .state
            .permission_cancel(
                Principal::Owner,
                PermissionCancelParams { request_id: req_id },
            )
            .expect_err("cancel must fail while request is resolving");
        assert_eq!(cancel_err.code, ErrorCode::InvalidParams);

        // 2. `permission_wait` must skip timing out while resolving and return a waiter.
        let (wait_view, waiter, wait_ms) = env
            .state
            .permission_wait(
                Principal::Block(env.block_id),
                PermissionWaitParams {
                    request_id: req_id,
                    wait_ms: Some(50),
                },
            )
            .expect("permission_wait");
        assert_eq!(wait_view.status, PermissionStatus::Pending);
        assert!(waiter.is_some());
        assert_eq!(wait_ms, 50);

        // 3. `sweep_permission_expirations` must skip timing out while resolving.
        env.state.sweep_permission_expirations();
        {
            let inner = env.state.inner.lock().unwrap();
            assert_eq!(
                inner.permissions.requests.get(&req_id).unwrap().view.status,
                PermissionStatus::Pending
            );
        }

        // 4. Once removed from `resolving`, sweep times it out normally.
        {
            let mut inner = env.state.inner.lock().unwrap();
            inner.permissions.resolving.remove(&req_id);
        }
        env.state.sweep_permission_expirations();
        {
            let inner = env.state.inner.lock().unwrap();
            assert_eq!(
                inner.permissions.requests.get(&req_id).unwrap().view.status,
                PermissionStatus::Timeout
            );
        }
    }

    #[test]
    fn df4_1_write_once_and_write_active_abort_if_terminal_or_block_removed() {
        // Case A: Request transitions to terminal while resolve waits on policy_io_lock.
        {
            let env = TestEnv::new("terminal-race");
            let target_once = env.make_target_dir("once-dir");
            let target_active = env.make_target_dir("active-dir");
            let req_once = env.request_write(&target_once, PermissionScope::Once);
            let req_active = env.request_write(&target_active, PermissionScope::Session);

            for (req_id, scope) in [
                (req_once, PermissionScope::Once),
                (req_active, PermissionScope::Session),
            ] {
                let io_guard = env.state.policy_io_lock.lock().unwrap();
                let st = Arc::clone(&env.state);
                let worker = thread::spawn(move || {
                    st.permission_resolve(
                        Principal::Owner,
                        PermissionResolveParams {
                            request_id: req_id,
                            decision: PermissionDecision::Approved,
                            scope: Some(scope),
                            note: None,
                            channel: Some(PermissionChannel::Cli),
                        },
                    )
                });

                // Wait deterministically for worker to enter `resolving` and block on policy_io_lock.
                let deadline = Instant::now() + Duration::from_secs(2);
                while !env
                    .state
                    .inner
                    .lock()
                    .unwrap()
                    .permissions
                    .resolving
                    .contains(&req_id)
                {
                    assert!(Instant::now() < deadline, "worker never entered resolving");
                    thread::yield_now();
                }

                // Mark request terminal while holding policy_io_lock (order: policy_io_lock -> inner).
                {
                    let mut inner = env.state.inner.lock().unwrap();
                    inner
                        .permissions
                        .requests
                        .get_mut(&req_id)
                        .unwrap()
                        .view
                        .status = PermissionStatus::Cancelled;
                }
                drop(io_guard);

                let err = worker
                    .join()
                    .unwrap()
                    .expect_err("resolve must abort when request became terminal");
                assert_eq!(err.code, ErrorCode::InvalidParams);

                let inner = env.state.inner.lock().unwrap();
                assert!(!inner.permissions.resolving.contains(&req_id));
                assert!(inner.permissions.active_write_grants.is_empty());
                assert!(inner.permissions.pending_once_write_grants.is_empty());
            }
        }

        // Case B: Block disappears while WriteActive / WriteOnce resolve waits on policy_io_lock.
        {
            let env = TestEnv::new("block-removed-race");
            let target = env.make_target_dir("gone-dir");
            let req_id = env.request_write(&target, PermissionScope::Session);
            let block_dir = env
                .state
                .run_dir
                .join("blocks")
                .join(env.block_id.to_string());
            let _ = fs::remove_dir_all(&block_dir);

            let io_guard = env.state.policy_io_lock.lock().unwrap();
            let st = Arc::clone(&env.state);
            let worker = thread::spawn(move || {
                st.permission_resolve(
                    Principal::Owner,
                    PermissionResolveParams {
                        request_id: req_id,
                        decision: PermissionDecision::Approved,
                        scope: Some(PermissionScope::Session),
                        note: None,
                        channel: Some(PermissionChannel::Cli),
                    },
                )
            });

            let deadline = Instant::now() + Duration::from_secs(2);
            while !env
                .state
                .inner
                .lock()
                .unwrap()
                .permissions
                .resolving
                .contains(&req_id)
            {
                assert!(Instant::now() < deadline, "worker never entered resolving");
                thread::yield_now();
            }

            {
                let mut inner = env.state.inner.lock().unwrap();
                inner.drop_sessions_for_test();
            }
            drop(io_guard);

            let err = worker
                .join()
                .unwrap()
                .expect_err("resolve must fail when block was removed");
            assert_eq!(err.code, ErrorCode::NotFound);
            assert!(
                !block_dir.exists(),
                "removed block's policy directory must not be recreated"
            );
            let inner = env.state.inner.lock().unwrap();
            assert!(!inner.permissions.resolving.contains(&req_id));
            assert!(inner.permissions.active_write_grants.is_empty());
        }
    }

    #[test]
    fn df4_4_sweep_preserves_concurrent_approval_and_never_recreates_closed_block() {
        let env = TestEnv::new("sweep-serialize");
        let dir_expired = env.make_target_dir("expired-dir");
        let dir_keep = env.make_target_dir("keep-dir");
        let block_dir = env
            .state
            .run_dir
            .join("blocks")
            .join(env.block_id.to_string());
        let policy_path = block_dir.join("policy.sb");

        // Seed an expired TTL write grant on the live block.
        {
            let mut inner = env.state.inner.lock().unwrap();
            inner
                .permissions
                .active_write_grants
                .entry(env.block_id)
                .or_default()
                .push(ActiveWriteGrant {
                    grant_id: PermissionGrantId::new_v7(),
                    request_id: PermissionRequestId::new_v7(),
                    path: dir_expired.clone(),
                    canonical_target: dir_expired.to_string_lossy().into_owned(),
                    scope: PermissionScope::Ttl { ttl_seconds: 1 },
                    expires_at_ms: Some(now_ms().saturating_sub(1_000)),
                });
        }

        // Hold `policy_io_lock` so sweep executes phase 1 (removes expired grant under `inner`),
        // then pauses before phase 2 (`policy.sb` write).
        let io_guard = env.state.policy_io_lock.lock().unwrap();
        let st = Arc::clone(&env.state);
        let sweeper = thread::spawn(move || {
            st.sweep_permission_expirations();
        });

        let deadline = Instant::now() + Duration::from_secs(2);
        while !env
            .state
            .inner
            .lock()
            .unwrap()
            .permissions
            .active_write_grants
            .is_empty()
        {
            assert!(Instant::now() < deadline, "sweep phase 1 did not run");
            thread::yield_now();
        }

        // Simulate a concurrent approval committing `dir_keep` BEFORE sweep writes `policy.sb`.
        {
            let mut inner = env.state.inner.lock().unwrap();
            inner
                .permissions
                .active_write_grants
                .entry(env.block_id)
                .or_default()
                .push(ActiveWriteGrant {
                    grant_id: PermissionGrantId::new_v7(),
                    request_id: PermissionRequestId::new_v7(),
                    path: dir_keep.clone(),
                    canonical_target: dir_keep.to_string_lossy().into_owned(),
                    scope: PermissionScope::Session,
                    expires_at_ms: None,
                });
        }
        drop(io_guard);
        sweeper.join().unwrap();

        let rendered = fs::read_to_string(&policy_path).expect("policy.sb written");
        assert!(
            rendered.contains(&dir_keep.to_string_lossy().into_owned()),
            "sweep must re-read live grants and preserve concurrently approved dir_keep"
        );
        assert!(
            !rendered.contains(&dir_expired.to_string_lossy().into_owned()),
            "expired dir must be stripped from policy.sb"
        );

        // Now verify sweep NEVER recreates `<run_dir>/blocks/<block_id>` after block close.
        let dir_expired_2 = env.make_target_dir("expired-dir-2");
        let _ = fs::remove_dir_all(&block_dir);
        {
            let mut inner = env.state.inner.lock().unwrap();
            inner
                .permissions
                .active_write_grants
                .entry(env.block_id)
                .or_default()
                .push(ActiveWriteGrant {
                    grant_id: PermissionGrantId::new_v7(),
                    request_id: PermissionRequestId::new_v7(),
                    path: dir_expired_2.clone(),
                    canonical_target: dir_expired_2.to_string_lossy().into_owned(),
                    scope: PermissionScope::Ttl { ttl_seconds: 1 },
                    expires_at_ms: Some(now_ms().saturating_sub(1_000)),
                });
        }

        let io_guard2 = env.state.policy_io_lock.lock().unwrap();
        let st2 = Arc::clone(&env.state);
        let sweeper2 = thread::spawn(move || {
            st2.sweep_permission_expirations();
        });

        let deadline2 = Instant::now() + Duration::from_secs(2);
        while env
            .state
            .inner
            .lock()
            .unwrap()
            .permissions
            .active_write_grants
            .get(&env.block_id)
            .is_some_and(|v| v.iter().any(|g| g.path == dir_expired_2))
        {
            assert!(Instant::now() < deadline2, "sweep2 phase 1 did not run");
            thread::yield_now();
        }

        // Block closes before sweep2 acquires policy_io_lock and writes policy.sb.
        {
            let mut inner = env.state.inner.lock().unwrap();
            inner.drop_sessions_for_test();
        }
        drop(io_guard2);
        sweeper2.join().unwrap();

        assert!(
            !block_dir.exists(),
            "sweep must never recreate policy directory for a closed block"
        );
    }

    #[test]
    fn df4_1_and_4_concurrent_resolve_sweep_cancel_stress_no_deadlock_or_clobber() {
        let env = TestEnv::new("stress");
        let mut keep_targets = Vec::new();
        for i in 0..8 {
            keep_targets.push(env.make_target_dir(&format!("keep-{i}")));
        }
        let policy_path = env
            .state
            .run_dir
            .join("blocks")
            .join(env.block_id.to_string())
            .join("policy.sb");

        // Pre-seed 8 Session requests to be resolved concurrently with sweeps & cancels.
        // Submit via owner (bypassing pending cap by resolving in waves of 4).
        for wave in 0..2 {
            let mut wave_reqs = Vec::new();
            for j in 0..4 {
                let idx = wave * 4 + j;
                wave_reqs.push(env.request_write(&keep_targets[idx], PermissionScope::Session));
            }
            // Seed a few already-expired TTL grants so sweeps actively rewrite policy.sb.
            {
                let mut inner = env.state.inner.lock().unwrap();
                for k in 0..3 {
                    let exp_dir = env.make_target_dir(&format!("exp-{wave}-{k}"));
                    inner
                        .permissions
                        .active_write_grants
                        .entry(env.block_id)
                        .or_default()
                        .push(ActiveWriteGrant {
                            grant_id: PermissionGrantId::new_v7(),
                            request_id: PermissionRequestId::new_v7(),
                            path: exp_dir.clone(),
                            canonical_target: exp_dir.to_string_lossy().into_owned(),
                            scope: PermissionScope::Ttl { ttl_seconds: 1 },
                            expires_at_ms: Some(now_ms().saturating_sub(100)),
                        });
                }
            }

            let mut handles = Vec::new();
            for req_id in wave_reqs {
                let st = Arc::clone(&env.state);
                handles.push(thread::spawn(move || {
                    st.permission_resolve(
                        Principal::Owner,
                        PermissionResolveParams {
                            request_id: req_id,
                            decision: PermissionDecision::Approved,
                            scope: Some(PermissionScope::Session),
                            note: None,
                            channel: Some(PermissionChannel::Cli),
                        },
                    )
                    .expect("approve wave request");
                }));
            }
            for _ in 0..4 {
                let st = Arc::clone(&env.state);
                handles.push(thread::spawn(move || {
                    for _ in 0..10 {
                        st.sweep_permission_expirations();
                    }
                }));
            }
            for h in handles {
                h.join().unwrap();
            }
        }

        let rendered = fs::read_to_string(&policy_path).expect("policy.sb exists");
        for target in &keep_targets {
            assert!(
                rendered.contains(&target.to_string_lossy().into_owned()),
                "final policy.sb missing concurrently approved grant {}",
                target.display()
            );
        }
        assert!(
            env.state
                .inner
                .lock()
                .unwrap()
                .permissions
                .resolving
                .is_empty()
        );
        let _ = &env.home;
    }
}
