//! Durable, atomic session persistence and restoration for `aimd`.
//!
//! Stores multiplexer state under `<state_dir>/snapshots/<run_dir_hash>/`:
//! - `state.json` (mode `0600`): schema v1 session/window/split-tree/block metadata
//! - `state.json.bak` (mode `0600`): previous known-good snapshot fallback
//! - `vt/<block_id>.vt.zst` (mode `0600`): zstd-compressed primary-screen styled VT
//!   scrollback per block (written only when a block's `output_seq` changes)
//!
//! Security invariants:
//! - Directories are `0700`, files are `0600`, writes use temp-file + `fsync` + atomic `rename`.
//! - Never persists secrets/tokens (`token` is regenerated on restore; only explicitly
//!   allowlisted non-secret launcher config env vars such as `CLAUDE_CONFIG_DIR` are kept).
//! - Never re-executes arbitrary shell commands: only interactive shells or validated
//!   built-in coding agent resume commands (`claude`, `codex`, `gemini`, `opencode`, `agy`),
//!   resolved strictly on absolute `PATH` entries and preserving original Seatbelt confinement.

use std::{
    collections::{BTreeMap, HashSet},
    fs::{self, File, OpenOptions},
    io::{self, Read, Write},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
};

use nd7_proto::{
    id::{BlockId, SessionId, WindowId},
    layout::LayoutNode,
    methods::SandboxPolicySpec,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

/// Current on-disk snapshot schema version.
pub const SNAPSHOT_SCHEMA_VERSION: u32 = 1;
/// Default periodic scrollback checkpoint interval in seconds.
pub const DEFAULT_CHECKPOINT_INTERVAL_SECS: u64 = 30;
/// Minimum clamped checkpoint interval in seconds.
pub const MIN_CHECKPOINT_INTERVAL_SECS: u64 = 5;
/// Maximum clamped checkpoint interval in seconds.
pub const MAX_CHECKPOINT_INTERVAL_SECS: u64 = 300;
/// Maximum uncompressed VT scrollback bytes saved or loaded per block (4 MiB).
pub const MAX_SNAPSHOT_VT_RAW_BYTES: usize = 4 * 1024 * 1024;
/// Maximum compressed `.vt.zst` file size accepted per block (512 KiB).
pub const MAX_SNAPSHOT_VT_COMPRESSED_BYTES: usize = 512 * 1024;
/// Maximum `state.json` / `state.json.bak` file size loaded on restore (16 MiB).
pub const MAX_SNAPSHOT_JSON_BYTES: u64 = 16 * 1024 * 1024;

static SNAPSHOT_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

/// Explicitly allowlisted non-secret launcher configuration environment variables
/// preserved across daemon restarts (never API keys, tokens, or `ND7_*` vars).
const SAFE_ENV_ALLOWLIST: &[&str] = &[
    "CLAUDE_CONFIG_DIR",
    "CODEX_HOME",
    "GEMINI_CONFIG_DIR",
    "OPENCODE_CONFIG_DIR",
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "XDG_STATE_HOME",
];

/// Runtime session persistence & restore policy resolved from `config.toml` and CLI flags.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RestorePolicy {
    /// Whether to restore saved sessions on daemon startup.
    pub restore: bool,
    /// Whether to persist and pre-hydrate terminal scrollback history.
    pub restore_scrollback: bool,
    /// Whether to auto-resume supported coding agents (`claude`, `codex`, `gemini`, `opencode`, `agy`).
    pub restore_agents: bool,
    /// Whether periodic & shutdown checkpointing is enabled (`--no-save` disables).
    pub save_enabled: bool,
    /// Periodic scrollback checkpoint interval in seconds (`5..=300`).
    pub checkpoint_interval_secs: u64,
}

impl Default for RestorePolicy {
    fn default() -> Self {
        Self {
            restore: true,
            restore_scrollback: true,
            restore_agents: true,
            save_enabled: true,
            checkpoint_interval_secs: DEFAULT_CHECKPOINT_INTERVAL_SECS,
        }
    }
}

impl RestorePolicy {
    /// Loads optional `[session]` preferences from `~/.config/aim/config.toml`
    /// (honoring `AIM_CONFIG` and `XDG_CONFIG_HOME`), falling back cleanly to defaults.
    pub fn load_from_config(home: &Path) -> Self {
        let mut policy = Self::default();
        let config_path = resolve_aim_config_path(home);
        let Ok(raw) = fs::read_to_string(&config_path) else {
            return policy;
        };
        let Ok(doc) = toml::from_str::<toml::Value>(&raw) else {
            return policy;
        };
        let Some(session) = doc.get("session").and_then(toml::Value::as_table) else {
            return policy;
        };
        if let Some(v) = session.get("restore").and_then(toml::Value::as_bool) {
            policy.restore = v;
        }
        if let Some(v) = session
            .get("restore_scrollback")
            .and_then(toml::Value::as_bool)
        {
            policy.restore_scrollback = v;
        }
        if let Some(v) = session.get("restore_agents").and_then(toml::Value::as_bool) {
            policy.restore_agents = v;
        }
        if let Some(secs) = session
            .get("checkpoint_interval_seconds")
            .and_then(toml::Value::as_integer)
            && secs > 0
        {
            policy.checkpoint_interval_secs =
                (secs as u64).clamp(MIN_CHECKPOINT_INTERVAL_SECS, MAX_CHECKPOINT_INTERVAL_SECS);
        }
        policy
    }
}

fn resolve_aim_config_path(home: &Path) -> PathBuf {
    if let Ok(env_path) = std::env::var("AIM_CONFIG") {
        let trimmed = env_path.trim();
        if !trimmed.is_empty() {
            return expand_tilde(trimmed, home);
        }
    }
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        let trimmed = xdg.trim();
        if !trimmed.is_empty() {
            return expand_tilde(trimmed, home).join("aim").join("config.toml");
        }
    }
    home.join(".config").join("aim").join("config.toml")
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

/// Top-level persisted multiplexer state written to `state.json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PersistedState {
    pub version: u32,
    pub saved_at_ms: u64,
    pub daemon_version: String,
    #[serde(default)]
    pub clean_shutdown: bool,
    pub sessions: Vec<PersistedSession>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PersistedSession {
    pub id: SessionId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    pub active_window: WindowId,
    pub windows: Vec<PersistedWindow>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PersistedWindow {
    pub id: WindowId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    pub layout: LayoutNode,
    pub focused_block: BlockId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub zoomed_block: Option<BlockId>,
    pub blocks: Vec<PersistedBlock>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PersistedBlock {
    pub id: BlockId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub cwd: String,
    pub cols: u16,
    pub rows: u16,
    pub sandboxed: bool,
    /// Explicitly records whether the owner intentionally created this block with
    /// `--no-sandbox`. `None` indicates a legacy snapshot written before this
    /// field existed, which falls back to `!sandboxed` so upgrades do not
    /// forcibly sandbox pre-existing unsandboxed terminals.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub explicit_no_sandbox: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sandbox_policy: Option<SandboxPolicySpec>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub safe_env: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_session_id: Option<String>,
    #[serde(default)]
    pub has_vt: bool,
}

/// Summary returned after writing a snapshot to disk.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SaveStats {
    pub path: PathBuf,
    pub sessions: usize,
    pub windows: usize,
    pub blocks: usize,
    pub vt_bytes: u64,
}

/// Manages atomic snapshot files for a single `(state_dir, run_dir)` daemon instance.
#[derive(Debug, Clone)]
pub struct SnapshotStore {
    root_dir: PathBuf,
    save_lock: Arc<Mutex<()>>,
}

impl SnapshotStore {
    /// Creates a store rooted at `<state_dir>/snapshots/<16-hex-sha256(run_dir)>`.
    pub fn for_run_dir(state_dir: &Path, run_dir: &Path) -> Self {
        let hash = run_dir_hash(run_dir);
        Self {
            root_dir: state_dir.join("snapshots").join(hash),
            save_lock: Arc::new(Mutex::new(())),
        }
    }

    pub fn root_dir(&self) -> &Path {
        &self.root_dir
    }

    pub fn state_path(&self) -> PathBuf {
        self.root_dir.join("state.json")
    }

    pub fn backup_path(&self) -> PathBuf {
        self.root_dir.join("state.json.bak")
    }

    pub fn vt_dir(&self) -> PathBuf {
        self.root_dir.join("vt")
    }

    pub fn vt_path(&self, block_id: BlockId) -> PathBuf {
        self.vt_dir().join(format!("{block_id}.vt.zst"))
    }

    /// Atomically saves `state` and any updated block VT blobs (`block_id -> raw_vt_bytes`),
    /// garbage-collecting orphaned `.vt.zst` files for closed blocks.
    pub fn save(
        &self,
        state: &PersistedState,
        vt_updates: &[(BlockId, Vec<u8>)],
    ) -> io::Result<SaveStats> {
        let _guard = self
            .save_lock
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        ensure_private_dir(&self.root_dir)?;
        let vt_dir = self.vt_dir();
        ensure_private_dir(&vt_dir)?;

        // 1. Write updated VT scrollback files atomically first so `state.json`
        //    never references a half-written VT blob.
        for (block_id, raw_vt) in vt_updates {
            let trimmed = cap_tail_utf8_safe(raw_vt, MAX_SNAPSHOT_VT_RAW_BYTES);
            if trimmed.is_empty() {
                let _ = fs::remove_file(self.vt_path(*block_id));
                continue;
            }
            let compressed = zstd::bulk::compress(trimmed, 3)
                .map_err(|e| io::Error::other(format!("zstd compress failed: {e}")))?;
            if compressed.len() <= MAX_SNAPSHOT_VT_COMPRESSED_BYTES {
                atomic_write_private(&self.vt_path(*block_id), &compressed, false)?;
            }
        }

        // 2. Garbage-collect VT files for blocks that no longer exist.
        let mut live_files: HashSet<String> = HashSet::new();
        let mut window_count = 0usize;
        let mut block_count = 0usize;
        let mut vt_bytes = 0u64;
        for s in &state.sessions {
            window_count += s.windows.len();
            for w in &s.windows {
                block_count += w.blocks.len();
                for b in &w.blocks {
                    if b.has_vt {
                        let name = format!("{}.vt.zst", b.id);
                        if let Ok(meta) = fs::metadata(vt_dir.join(&name)) {
                            vt_bytes = vt_bytes.saturating_add(meta.len());
                        }
                        live_files.insert(name);
                    }
                }
            }
        }
        if let Ok(entries) = fs::read_dir(&vt_dir) {
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().into_owned();
                if name.ends_with(".vt.zst") && !live_files.contains(&name) {
                    let _ = fs::remove_file(entry.path());
                }
            }
        }

        // 3. Rotate previous valid `state.json` to `state.json.bak` atomically (0600)
        //    and atomically write new `state.json`.
        let state_path = self.state_path();
        if let Ok(mut prev_file) = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&state_path)
            && let Ok(meta) = prev_file.metadata()
            && meta.is_file()
            && meta.len() <= MAX_SNAPSHOT_JSON_BYTES
        {
            let mut prev_bytes = Vec::new();
            if (&mut prev_file)
                .take(MAX_SNAPSHOT_JSON_BYTES + 1)
                .read_to_end(&mut prev_bytes)
                .is_ok()
                && prev_bytes.len() as u64 <= MAX_SNAPSHOT_JSON_BYTES
            {
                let _ = atomic_write_private(&self.backup_path(), &prev_bytes, false);
            }
        }
        let json_bytes = serde_json::to_vec_pretty(state)
            .map_err(|e| io::Error::other(format!("serialize snapshot failed: {e}")))?;
        atomic_write_private(&state_path, &json_bytes, true)?;

        Ok(SaveStats {
            path: state_path,
            sessions: state.sessions.len(),
            windows: window_count,
            blocks: block_count,
            vt_bytes,
        })
    }

    /// Loads `state.json`, automatically falling back to `state.json.bak` if
    /// `state.json` is missing or corrupted. Verifies via `O_NOFOLLOW` + `fstat`
    /// that the snapshot file is a regular file owned by the current UID.
    pub fn load(&self) -> Option<PersistedState> {
        let expected_uid = crate::peer::current_uid();
        for path in [self.state_path(), self.backup_path()] {
            let Ok(mut file) = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&path)
            else {
                continue;
            };
            let Ok(meta) = file.metadata() else {
                continue;
            };
            if !meta.is_file() || meta.uid() != expected_uid {
                eprintln!(
                    "aimd: refusing untrusted snapshot {} (not a regular file owned by uid {})",
                    path.display(),
                    expected_uid
                );
                continue;
            }
            if meta.len() > MAX_SNAPSHOT_JSON_BYTES {
                eprintln!(
                    "aimd: ignoring oversized snapshot {} ({} > {MAX_SNAPSHOT_JSON_BYTES} bytes)",
                    path.display(),
                    meta.len()
                );
                continue;
            }
            let mut bytes = Vec::new();
            if (&mut file)
                .take(MAX_SNAPSHOT_JSON_BYTES + 1)
                .read_to_end(&mut bytes)
                .is_err()
                || bytes.len() as u64 > MAX_SNAPSHOT_JSON_BYTES
            {
                continue;
            }
            match serde_json::from_slice::<PersistedState>(&bytes) {
                Ok(parsed) if parsed.version == SNAPSHOT_SCHEMA_VERSION => return Some(parsed),
                Ok(parsed) => {
                    eprintln!(
                        "aimd: ignoring snapshot {} with unsupported version {}",
                        path.display(),
                        parsed.version
                    );
                }
                Err(e) => {
                    eprintln!("aimd: ignoring corrupt snapshot {}: {e}", path.display());
                }
            }
        }
        None
    }

    /// Loads and decompresses a single block's saved VT scrollback history,
    /// enforcing strict size limits.
    pub fn load_vt(&self, block_id: BlockId) -> Option<Vec<u8>> {
        let path = self.vt_path(block_id);
        let meta = fs::metadata(&path).ok()?;
        if meta.len() == 0 || meta.len() > MAX_SNAPSHOT_VT_COMPRESSED_BYTES as u64 {
            return None;
        }
        let file = File::open(&path).ok()?;
        let mut decoder = zstd::stream::read::Decoder::new(file).ok()?;
        let mut out = Vec::new();
        let mut limited = (&mut decoder).take((MAX_SNAPSHOT_VT_RAW_BYTES + 1) as u64);
        limited.read_to_end(&mut out).ok()?;
        if out.len() > MAX_SNAPSHOT_VT_RAW_BYTES {
            return None;
        }
        Some(out)
    }

    /// Deletes all persisted state and VT blobs for this daemon run directory.
    pub fn discard(&self) -> io::Result<()> {
        if self.root_dir.exists() {
            fs::remove_dir_all(&self.root_dir)?;
        }
        Ok(())
    }
}

/// Computes the deterministic 16-hex SHA-256 fingerprint of `run_dir`
/// (matching `Nd7dLocator.runDirHash` on macOS).
pub fn run_dir_hash(run_dir: &Path) -> String {
    let normalized = fs::canonicalize(run_dir).unwrap_or_else(|_| run_dir.to_path_buf());
    let mut s = normalized.to_string_lossy().into_owned();
    while s.len() > 1 && s.ends_with('/') {
        s.pop();
    }
    let digest = Sha256::digest(s.as_bytes());
    let mut hex = String::with_capacity(16);
    for b in &digest[..8] {
        hex.push_str(&format!("{b:02x}"));
    }
    hex
}

/// Sanitizes a deserialized [`PersistedState`] before restoration:
/// - Enforces session/window/block/global block limits.
/// - Deduplicates `SessionId`, `WindowId`, and `BlockId` globally.
/// - Clamps all split ratios in every layout tree via `tree::sanitize_layout`.
/// - Drops any ghost `PersistedBlock` not referenced by the validated layout,
///   and prunes any layout leaf missing a corresponding `PersistedBlock`.
/// - Clamps terminal dimensions, strips NUL/control chars from sandbox policy paths,
///   and filters environment variables to the safe allowlist.
pub fn sanitize_persisted_state(
    persisted: PersistedState,
    max_sessions: usize,
    max_windows_per_session: usize,
    max_blocks_per_window: usize,
    max_total_blocks: usize,
) -> PersistedState {
    let mut seen_sessions: HashSet<SessionId> = HashSet::new();
    let mut seen_windows: HashSet<WindowId> = HashSet::new();
    let mut seen_blocks: HashSet<BlockId> = HashSet::new();
    let mut total_blocks = 0usize;
    let mut clean_sessions = Vec::new();

    for ps in persisted.sessions {
        if clean_sessions.len() >= max_sessions || total_blocks >= max_total_blocks {
            break;
        }
        if !seen_sessions.insert(ps.id) {
            continue;
        }
        let mut clean_windows = Vec::new();
        for pw in ps.windows {
            if clean_windows.len() >= max_windows_per_session || total_blocks >= max_total_blocks {
                break;
            }
            if !seen_windows.insert(pw.id) {
                continue;
            }
            let Some(mut layout) = crate::tree::sanitize_layout(pw.layout, &mut seen_blocks) else {
                continue;
            };
            let referenced: HashSet<BlockId> =
                crate::tree::leaf_ids(&layout).into_iter().collect();

            // Keep only blocks referenced in the validated layout, respecting caps.
            let mut kept_blocks: Vec<PersistedBlock> = Vec::new();
            let mut kept_ids: HashSet<BlockId> = HashSet::new();
            for mut pb in pw.blocks {
                if kept_blocks.len() >= max_blocks_per_window || total_blocks >= max_total_blocks {
                    break;
                }
                if !referenced.contains(&pb.id) || !kept_ids.insert(pb.id) {
                    continue;
                }
                let (cols, rows) = crate::pty::clamp_terminal_dims(pb.cols, pb.rows);
                pb.cols = cols;
                pb.rows = rows;
                pb.safe_env = filter_safe_env(&pb.safe_env);
                pb.sandbox_policy = pb.sandbox_policy.map(|sp| SandboxPolicySpec {
                    allow_write_paths: sp
                        .allow_write_paths
                        .into_iter()
                        .filter(|p| !p.contains('\0') && !p.chars().any(|c| c.is_control()))
                        .collect(),
                    deny_write_paths: sp
                        .deny_write_paths
                        .into_iter()
                        .filter(|p| !p.contains('\0') && !p.chars().any(|c| c.is_control()))
                        .collect(),
                    allow_network: sp.allow_network,
                    allow_keychain: sp.allow_keychain,
                    allow_ssh_agent: sp.allow_ssh_agent,
                });
                kept_blocks.push(pb);
                total_blocks += 1;
            }

            // Prune any layout leaves that had no matching PersistedBlock (or hit cap).
            let leaves = crate::tree::leaf_ids(&layout);
            let mut acc = Some(layout);
            for leaf in leaves {
                if !kept_ids.contains(&leaf)
                    && let Some(cur) = acc.take()
                {
                    let (next, _, _) = crate::tree::remove_block(cur, leaf);
                    acc = next;
                }
            }
            layout = match acc {
                Some(l) if !kept_blocks.is_empty() => l,
                _ => continue,
            };

            let focused_block = if kept_ids.contains(&pw.focused_block) {
                pw.focused_block
            } else {
                crate::tree::first_leaf(&layout)
            };
            let zoomed_block = pw.zoomed_block.filter(|z| kept_ids.contains(z));

            clean_windows.push(PersistedWindow {
                id: pw.id,
                label: pw.label,
                layout,
                focused_block,
                zoomed_block,
                blocks: kept_blocks,
            });
        }

        if clean_windows.is_empty() {
            continue;
        }
        let active_window = if clean_windows.iter().any(|w| w.id == ps.active_window) {
            ps.active_window
        } else {
            clean_windows[0].id
        };
        clean_sessions.push(PersistedSession {
            id: ps.id,
            label: ps.label,
            active_window,
            windows: clean_windows,
        });
    }

    PersistedState {
        version: persisted.version,
        saved_at_ms: persisted.saved_at_ms,
        daemon_version: persisted.daemon_version,
        clean_shutdown: persisted.clean_shutdown,
        sessions: clean_sessions,
    }
}

/// Filters a block's launch environment down to the explicit non-secret allowlist.
pub fn filter_safe_env(env: &BTreeMap<String, String>) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for (k, v) in env {
        let key = k.trim();
        if SAFE_ENV_ALLOWLIST.contains(&key)
            && !v.is_empty()
            && !v.contains('\0')
            && !v.chars().any(|c| c.is_control())
        {
            out.insert(key.to_owned(), v.clone());
        }
    }
    out
}

/// Validates an `agent_session_id` before passing it as a literal CLI argument.
/// Rejects empty strings, leading `-` (flag injection), whitespace, control chars,
/// and anything outside `[A-Za-z0-9_.:-]` (max 128 bytes).
pub fn is_valid_agent_session_id(id: &str) -> bool {
    if id.is_empty() || id.len() > 128 || id.starts_with('-') {
        return false;
    }
    id.bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'))
}

/// Resolves a bare executable name strictly against absolute directories in `path_env`,
/// ignoring `.` or relative entries so cwd-planted binaries can never hijack resume.
pub fn resolve_binary_on_absolute_path(name: &str, path_env: Option<&str>) -> Option<PathBuf> {
    if name.is_empty() || name.contains('/') || name.contains('\0') || name.starts_with('-') {
        return None;
    }
    let path_str = path_env?;
    for dir in path_str.split(':') {
        let dir_path = Path::new(dir);
        if !dir_path.is_absolute() {
            continue;
        }
        let candidate = dir_path.join(name);
        if is_executable_file(&candidate) {
            return Some(candidate);
        }
    }
    None
}

/// Maps a normalized agent name to `(cli_binary_name, resume_flag, nd7_core::agent_config::Agent)`.
pub fn agent_resume_spec(
    agent_name: &str,
) -> Option<(&'static str, &'static str, nd7_core::agent_config::Agent)> {
    match agent_name.trim().to_ascii_lowercase().as_str() {
        "claude" | "claude-code" => Some(("claude", "--resume", nd7_core::agent_config::Agent::Claude)),
        "codex" => Some(("codex", "resume", nd7_core::agent_config::Agent::Codex)),
        "gemini" => Some(("gemini", "--resume", nd7_core::agent_config::Agent::Gemini)),
        "opencode" => Some(("opencode", "--session", nd7_core::agent_config::Agent::OpenCode)),
        "antigravity" | "agy" => Some(("agy", "--resume", nd7_core::agent_config::Agent::Antigravity)),
        _ => None,
    }
}

/// Returns `true` for coding agents that print their resume command/ID on
/// Ctrl+C exit when (and only when) a resumable conversation exists.
pub fn agent_prints_resume_on_ctrl_c(agent_name: &str) -> bool {
    matches!(
        agent_name.trim().to_ascii_lowercase().as_str(),
        "claude" | "claude-code" | "codex"
    )
}

/// Strips ANSI CSI/OSC escape sequences from raw PTY output bytes into plain text
/// so printed resume hints can be parsed reliably.
pub fn strip_ansi_escapes(raw: &[u8]) -> String {
    let mut out = String::with_capacity(raw.len());
    let s = String::from_utf8_lossy(raw);
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' {
            match chars.peek().copied() {
                Some('[') => {
                    chars.next();
                    for ch in chars.by_ref() {
                        if ('@'..='~').contains(&ch) {
                            break;
                        }
                    }
                }
                Some(']') => {
                    chars.next();
                    while let Some(ch) = chars.next() {
                        if ch == '\x07' {
                            break;
                        }
                        if ch == '\x1b' && chars.peek() == Some(&'\\') {
                            chars.next();
                            break;
                        }
                    }
                }
                Some(_) => {
                    chars.next();
                }
                None => {}
            }
        } else if c != '\r' {
            out.push(c);
        }
    }
    out
}

/// Extracts `(agent_name, session_id)` from an agent's exit output (e.g.
/// `claude --resume <id>`, `codex resume <id>`, `opencode -s <id>`,
/// `gemini --resume <id>`, `agy --resume <id>`), scanning from the most recent
/// line upward.
pub fn extract_resume_session_id_from_output(text: &str) -> Option<(String, String)> {
    for line in text.lines().rev() {
        let tokens: Vec<&str> = line
            .split_whitespace()
            .map(|t| t.trim_matches(|c: char| matches!(c, '`' | '\'' | '"' | ',' | ';' | ')' | '(')))
            .filter(|t| !t.is_empty())
            .collect();
        for i in 0..tokens.len() {
            let cmd_base = Path::new(tokens[i])
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or(tokens[i])
                .to_ascii_lowercase();
            let rest = &tokens[i + 1..];
            let parsed: Option<(&str, &str)> = match cmd_base.as_str() {
                "claude" | "claude-code" => match rest {
                    ["--resume" | "-r", id, ..] => Some(("claude", *id)),
                    [arg, ..] if arg.starts_with("--resume=") => {
                        Some(("claude", arg.trim_start_matches("--resume=")))
                    }
                    _ => None,
                },
                "codex" => match rest {
                    ["resume", id, ..] => Some(("codex", *id)),
                    _ => None,
                },
                "opencode" => match rest {
                    ["--session" | "-s", id, ..] => Some(("opencode", *id)),
                    [arg, ..] if arg.starts_with("--session=") => {
                        Some(("opencode", arg.trim_start_matches("--session=")))
                    }
                    _ => None,
                },
                "gemini" => match rest {
                    ["--resume" | "-r", id, ..] => Some(("gemini", *id)),
                    [arg, ..] if arg.starts_with("--resume=") => {
                        Some(("gemini", arg.trim_start_matches("--resume=")))
                    }
                    _ => None,
                },
                "agy" | "antigravity" => match rest {
                    ["--resume" | "-r", id, ..] => Some(("antigravity", *id)),
                    [arg, ..] if arg.starts_with("--resume=") => {
                        Some(("antigravity", arg.trim_start_matches("--resume=")))
                    }
                    _ => None,
                },
                _ => None,
            };
            if let Some((agent, id)) = parsed
                && is_valid_agent_session_id(id)
            {
                return Some((agent.to_owned(), id.to_owned()));
            }
        }
    }
    None
}

/// Removes any existing resume/continue flag pair from captured live CLI args
/// so toggling sandbox confinement back and forth never duplicates `--resume`.
pub fn strip_existing_resume_args(agent_name: &str, args: &[String]) -> Vec<String> {
    let lower = agent_name.trim().to_ascii_lowercase();
    let mut out = Vec::with_capacity(args.len());
    let mut i = 0usize;
    while i < args.len() {
        let a = args[i].as_str();
        if matches!(a, "--resume" | "-r" | "--session" | "-s") {
            i += 2;
            continue;
        }
        if a.starts_with("--resume=") || a.starts_with("--session=") {
            i += 1;
            continue;
        }
        if matches!(a, "--continue" | "-c") && matches!(lower.as_str(), "claude" | "claude-code") {
            i += 1;
            continue;
        }
        if a == "resume" && lower == "codex" {
            i += 2;
            continue;
        }
        out.push(args[i].clone());
        i += 1;
    }
    out
}

/// Resolves a coding agent executable path, checking in priority order:
/// 1. Verified absolute paths reported by the live foreground process tree (`preferred_paths`)
///    whose binary matches the agent (so a live `~/.local/bin/claude` always resolves even when
///    `aimd` was started by `launchd` with a minimal GUI `PATH`).
/// 2. Absolute directories in `path_env` (`PATH`).
/// 3. Standard user & Homebrew bin directories under `home` and `/opt/homebrew/bin`, `/usr/local/bin`.
pub fn resolve_agent_binary(
    agent_name: &str,
    path_env: Option<&str>,
    home: Option<&Path>,
    preferred_paths: &[&str],
) -> Option<PathBuf> {
    let (bin_name, _, expected_agent) = agent_resume_spec(agent_name)?;

    for raw in preferred_paths {
        let p = Path::new(raw);
        if !p.is_absolute() || !is_executable_file(p) {
            continue;
        }
        let file_matches = p
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n == bin_name)
            || nd7_core::agent_config::agent_of(raw) == Some(expected_agent);
        if file_matches {
            return Some(p.to_path_buf());
        }
    }

    if let Some(found) = resolve_binary_on_absolute_path(bin_name, path_env) {
        return Some(found);
    }

    let mut fallback_dirs: Vec<PathBuf> = Vec::with_capacity(10);
    if let Some(h) = home {
        for rel in [
            ".local/bin",
            ".opencode/bin",
            ".bun/bin",
            ".cargo/bin",
            ".npm-global/bin",
            ".volta/bin",
            ".asdf/shims",
            ".mise/shims",
        ] {
            fallback_dirs.push(h.join(rel));
        }
    }
    fallback_dirs.push(PathBuf::from("/opt/homebrew/bin"));
    fallback_dirs.push(PathBuf::from("/usr/local/bin"));

    for dir in fallback_dirs {
        if !dir.is_absolute() {
            continue;
        }
        let candidate = dir.join(bin_name);
        if is_executable_file(&candidate) {
            return Some(candidate);
        }
    }
    None
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = fs::metadata(path) else {
        return false;
    };
    meta.is_file() && (meta.permissions().mode() & 0o111) != 0
}

/// Constructs a literal resume `argv` for supported coding agents when both
/// `agent_name` and a strictly validated `agent_session_id` are present and the
/// target binary resolves on an absolute `PATH` entry.
pub fn build_agent_resume_argv(
    agent_name: &str,
    session_id: &str,
    path_env: Option<&str>,
) -> Option<Vec<String>> {
    build_agent_resume_argv_with_home(agent_name, session_id, path_env, None, &[])
}

/// Like [`build_agent_resume_argv`], also checking verified live foreground paths
/// and standard user/Homebrew bin directories under `home`.
pub fn build_agent_resume_argv_with_home(
    agent_name: &str,
    session_id: &str,
    path_env: Option<&str>,
    home: Option<&Path>,
    preferred_paths: &[&str],
) -> Option<Vec<String>> {
    if !is_valid_agent_session_id(session_id) {
        return None;
    }
    let (_, flag, _) = agent_resume_spec(agent_name)?;
    let resolved = resolve_agent_binary(agent_name, path_env, home, preferred_paths)?;
    Some(vec![
        resolved.to_string_lossy().into_owned(),
        flag.to_owned(),
        session_id.to_owned(),
    ])
}

/// Returns `true` when `shell` is a POSIX-compatible shell that supports
/// `<shell> -l -c '<script>' <shell> <args...>` cleanly.
fn is_posix_login_shell(shell: &Path) -> bool {
    matches!(
        shell.file_name().and_then(|n| n.to_str()),
        Some("zsh" | "bash" | "sh" | "dash" | "ksh" | "mksh")
    )
}

fn is_interpreter_binary(exec_path: &Path) -> bool {
    let Some(name) = exec_path.file_name().and_then(|n| n.to_str()) else {
        return false;
    };
    let lower = name.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "node" | "nodejs" | "bun" | "deno" | "python" | "python3" | "ruby" | "perl" | "sh" | "bash" | "zsh"
    ) || lower.starts_with("python3.")
}

/// Builds the respawn `argv` for a live coding agent using its exact kernel-captured
/// `exec_path` and `live_args` (preserving custom install paths, Node/Python runtimes,
/// `claudep` flags, etc.) with an optional `resume_session_id`.
///
/// When `wrap_in_login_shell` is `true`, wraps the launch inside the user's login shell
/// so exiting the agent drops cleanly into an interactive sandboxed shell. When
/// `resume_session_id` is `Some`, uses a universal fast-fail fallback (`exit != 0` in
/// `< 3s` relaunches fresh without the resume flag) — zero agent-specific filesystem
/// path checks required.
pub fn build_live_agent_respawn_argv(
    agent_name: &str,
    exec_path: &Path,
    live_args: &[String],
    resume_session_id: Option<&str>,
    wrap_in_login_shell: bool,
    home: &Path,
    nd7_bin: &Path,
) -> Option<Vec<String>> {
    if !exec_path.is_absolute() {
        return None;
    }
    let (_, resume_flag, agent_kind) = agent_resume_spec(agent_name)?;
    let valid_sid = match resume_session_id {
        Some(sid) if is_valid_agent_session_id(sid) => Some(sid),
        Some(_) => return None,
        None => None,
    };

    // If `exec_path` is an interpreter (e.g. `/opt/homebrew/bin/node` running
    // `/.../codex.js --model o3`), keep `[script]` fixed right after `exec_path`
    // and only strip/append resume flags on the script's trailing args.
    let (prefix_script, agent_user_args): (Option<String>, &[String]) =
        if is_interpreter_binary(exec_path) && !live_args.is_empty() && !live_args[0].starts_with('-')
        {
            (Some(live_args[0].clone()), &live_args[1..])
        } else {
            (None, live_args)
        };

    let cleaned_args = strip_existing_resume_args(agent_name, agent_user_args);
    let final_args =
        nd7_core::agent_config::apply_agent_args(agent_kind, home, nd7_bin, &cleaned_args);
    let exec_str = exec_path.to_string_lossy().into_owned();

    if !wrap_in_login_shell {
        let mut argv = Vec::with_capacity(4 + final_args.len());
        argv.push(exec_str);
        if let Some(script) = prefix_script {
            argv.push(script);
        }
        if let Some(sid) = valid_sid {
            argv.push(resume_flag.to_owned());
            argv.push(sid.to_owned());
        }
        argv.extend(final_args);
        return Some(argv);
    }

    let shell = nd7_core::session::login_shell().ok()?;
    let shell_str = shell.to_string_lossy().into_owned();
    let (runner, runner_flags): (String, &[&str]) = if is_posix_login_shell(&shell) {
        (shell_str.clone(), &["-l", "-c"])
    } else {
        ("/bin/sh".to_owned(), &["-c"])
    };

    if let Some(sid) = valid_sid {
        // Universal fast-fail fallback: try resuming with `<flag> <sid>`. If it
        // fails immediately (< 3s, e.g. 0-token session with nothing saved yet),
        // launch the exact same binary + args fresh; on normal exit drop into
        // the user's login shell. Zero string interpolation: all values are literal argv.
        if let Some(script) = prefix_script {
            const INTERP_RESUME_WRAPPER: &str = concat!(
                r#"_nd7_b="$1"; _nd7_sc="$2"; _nd7_f="$3"; _nd7_s="$4"; shift 4; "#,
                r#"_nd7_t0=$(date +%s 2>/dev/null || echo 0); "#,
                r#""$_nd7_b" "$_nd7_sc" "$_nd7_f" "$_nd7_s" "$@"; "#,
                r#"_nd7_rc=$?; "#,
                r#"_nd7_t1=$(date +%s 2>/dev/null || echo 999); "#,
                r#"if [ "$_nd7_rc" -ne 0 ] && [ $((_nd7_t1 - _nd7_t0)) -lt 3 ]; then "$_nd7_b" "$_nd7_sc" "$@"; fi; "#,
                r#"exec "$0" -l"#,
            );
            let mut wrapped = Vec::with_capacity(8 + final_args.len());
            wrapped.push(runner);
            for f in runner_flags {
                wrapped.push((*f).to_owned());
            }
            wrapped.push(INTERP_RESUME_WRAPPER.to_owned());
            wrapped.push(shell_str);
            wrapped.push(exec_str);
            wrapped.push(script);
            wrapped.push(resume_flag.to_owned());
            wrapped.push(sid.to_owned());
            wrapped.extend(final_args);
            return Some(wrapped);
        }

        const BIN_RESUME_WRAPPER: &str = concat!(
            r#"_nd7_b="$1"; _nd7_f="$2"; _nd7_s="$3"; shift 3; "#,
            r#"_nd7_t0=$(date +%s 2>/dev/null || echo 0); "#,
            r#""$_nd7_b" "$_nd7_f" "$_nd7_s" "$@"; "#,
            r#"_nd7_rc=$?; "#,
            r#"_nd7_t1=$(date +%s 2>/dev/null || echo 999); "#,
            r#"if [ "$_nd7_rc" -ne 0 ] && [ $((_nd7_t1 - _nd7_t0)) -lt 3 ]; then "$_nd7_b" "$@"; fi; "#,
            r#"exec "$0" -l"#,
        );
        let mut wrapped = Vec::with_capacity(7 + final_args.len());
        wrapped.push(runner);
        for f in runner_flags {
            wrapped.push((*f).to_owned());
        }
        wrapped.push(BIN_RESUME_WRAPPER.to_owned());
        wrapped.push(shell_str);
        wrapped.push(exec_str);
        wrapped.push(resume_flag.to_owned());
        wrapped.push(sid.to_owned());
        wrapped.extend(final_args);
        return Some(wrapped);
    }

    // Fresh relaunch (no resume session ID yet, e.g. 0-token session):
    // run exact `<exec_path> [script] <final_args>` and drop to login shell on exit.
    let mut wrapped = Vec::with_capacity(6 + final_args.len());
    wrapped.push(runner);
    for f in runner_flags {
        wrapped.push((*f).to_owned());
    }
    wrapped.push("\"$@\"; exec \"$0\" -l".to_owned());
    wrapped.push(shell_str);
    wrapped.push(exec_str);
    if let Some(script) = prefix_script {
        wrapped.push(script);
    }
    wrapped.extend(final_args);
    Some(wrapped)
}

/// Legacy helper wrapping a resolved agent resume command inside the user's login shell.
pub fn build_shell_wrapped_agent_resume_argv(
    agent_name: &str,
    session_id: &str,
    path_env: Option<&str>,
    home: &Path,
    nd7_bin: &Path,
    preferred_paths: &[&str],
) -> Option<Vec<String>> {
    let resolved = resolve_agent_binary(agent_name, path_env, Some(home), preferred_paths)?;
    build_live_agent_respawn_argv(
        agent_name,
        &resolved,
        &[],
        Some(session_id),
        true,
        home,
        nd7_bin,
    )
}

fn cap_tail_utf8_safe(bytes: &[u8], max_bytes: usize) -> &[u8] {
    if bytes.len() <= max_bytes {
        return bytes;
    }
    let mut start = bytes.len() - max_bytes;
    // Advance to the next newline if possible so we don't slice mid-escape-sequence.
    if let Some(nl) = bytes[start..].iter().position(|&b| b == b'\n') {
        start += nl + 1;
    }
    &bytes[start.min(bytes.len())..]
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

struct UnlinkOnDrop(Option<PathBuf>);

impl Drop for UnlinkOnDrop {
    fn drop(&mut self) {
        if let Some(p) = self.0.take() {
            let _ = fs::remove_file(p);
        }
    }
}

fn atomic_write_private(path: &Path, data: &[u8], fsync: bool) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::other("snapshot path missing parent"))?;
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("snapshot");
    let seq = SNAPSHOT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_path = parent.join(format!(".{file_name}.tmp.{}.{seq}", std::process::id()));
    let mut file = OpenOptions::new()
        .create_new(true)
        .write(true)
        .custom_flags(libc::O_NOFOLLOW)
        .mode(0o600)
        .open(&tmp_path)?;
    let mut cleanup = UnlinkOnDrop(Some(tmp_path.clone()));
    file.write_all(data)?;
    if fsync {
        file.sync_all()?;
    }
    drop(file);
    fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600))?;
    fs::rename(&tmp_path, path)?;
    cleanup.0 = None;
    if fsync && let Ok(dir) = File::open(parent) {
        let _ = dir.sync_all();
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir =
            std::env::temp_dir().join(format!("aimd-snap-{tag}-{}-{nanos}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn sample_state() -> (PersistedState, BlockId) {
        let sid = SessionId::new_v7();
        let wid = WindowId::new_v7();
        let bid = BlockId::new_v7();
        let state = PersistedState {
            version: SNAPSHOT_SCHEMA_VERSION,
            saved_at_ms: 1_700_000_000_000,
            daemon_version: "0.1.0-test".to_owned(),
            clean_shutdown: true,
            sessions: vec![PersistedSession {
                id: sid,
                label: Some("Work".to_owned()),
                active_window: wid,
                windows: vec![PersistedWindow {
                    id: wid,
                    label: Some("Main".to_owned()),
                    layout: LayoutNode::Leaf { block: bid },
                    focused_block: bid,
                    zoomed_block: None,
                    blocks: vec![PersistedBlock {
                        id: bid,
                        label: Some("shell".to_owned()),
                        title: Some("~/code".to_owned()),
                        cwd: "/tmp".to_owned(),
                        cols: 100,
                        rows: 32,
                        sandboxed: true,
                        explicit_no_sandbox: Some(false),
                        sandbox_policy: None,
                        safe_env: BTreeMap::from([(
                            "CLAUDE_CONFIG_DIR".to_owned(),
                            "/tmp/claude".to_owned(),
                        )]),
                        agent_name: Some("claude".to_owned()),
                        agent_session_id: Some("sess-abc-123".to_owned()),
                        has_vt: true,
                    }],
                }],
            }],
        };
        (state, bid)
    }

    #[test]
    fn save_load_backup_fallback_gc_and_discard() {
        let base = temp_dir("roundtrip");
        let state_dir = base.join("state");
        let run_dir = base.join("run");
        fs::create_dir_all(&run_dir).unwrap();

        let store = SnapshotStore::for_run_dir(&state_dir, &run_dir);
        let (state, bid) = sample_state();
        let vt_bytes = b"\x1b[32mhello persisted scrollback\x1b[0m\r\n".to_vec();

        // First save writes state.json + vt blob.
        let stats = store.save(&state, &[(bid, vt_bytes.clone())]).unwrap();
        assert_eq!(stats.sessions, 1);
        assert_eq!(stats.windows, 1);
        assert_eq!(stats.blocks, 1);
        assert!(stats.vt_bytes > 0);
        assert_eq!(store.load().as_ref(), Some(&state));
        assert_eq!(store.load_vt(bid).as_deref(), Some(vt_bytes.as_slice()));

        // Second save creates state.json.bak; corrupting state.json falls back cleanly.
        store.save(&state, &[]).unwrap();
        assert!(store.backup_path().exists());
        fs::write(store.state_path(), b"{corrupt json").unwrap();
        assert_eq!(store.load().as_ref(), Some(&state));

        // Saving empty sessions garbage-collects closed block VT files.
        let empty = PersistedState {
            sessions: Vec::new(),
            ..state.clone()
        };
        store.save(&empty, &[]).unwrap();
        assert!(!store.vt_path(bid).exists());

        // Discard removes the entire snapshot directory.
        store.discard().unwrap();
        assert!(store.load().is_none());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn safe_env_filters_secrets_and_keeps_allowlisted_config_dirs() {
        let mut raw = BTreeMap::new();
        raw.insert(
            "CLAUDE_CONFIG_DIR".to_owned(),
            "/Users/me/.claude-p".to_owned(),
        );
        raw.insert("CODEX_HOME".to_owned(), "/Users/me/.codex".to_owned());
        raw.insert("ANTHROPIC_API_KEY".to_owned(), "sk-secret".to_owned());
        raw.insert("ND7_TOKEN".to_owned(), "deadbeef".to_owned());
        raw.insert("OPENAI_API_KEY".to_owned(), "sk-123".to_owned());
        raw.insert("XDG_CONFIG_HOME".to_owned(), "bad\nvalue".to_owned());

        let filtered = filter_safe_env(&raw);
        assert_eq!(filtered.len(), 2);
        assert_eq!(
            filtered.get("CLAUDE_CONFIG_DIR").map(String::as_str),
            Some("/Users/me/.claude-p")
        );
        assert_eq!(
            filtered.get("CODEX_HOME").map(String::as_str),
            Some("/Users/me/.codex")
        );
    }

    #[test]
    fn agent_resume_validates_ids_and_resolves_only_absolute_path_entries() {
        assert!(is_valid_agent_session_id(
            "a3fee5e9-6a32-46b7-a88a-530326cea165"
        ));
        assert!(is_valid_agent_session_id("session_01:abc.2"));
        assert!(!is_valid_agent_session_id(""));
        assert!(!is_valid_agent_session_id("--dangerously-skip-permissions"));
        assert!(!is_valid_agent_session_id("id; rm -rf /"));
        assert!(!is_valid_agent_session_id("id with spaces"));

        let bin_dir = temp_dir("bins");
        for name in ["claude", "codex", "gemini", "opencode", "agy"] {
            let p = bin_dir.join(name);
            fs::write(&p, b"#!/bin/sh\nexit 0\n").unwrap();
            fs::set_permissions(&p, fs::Permissions::from_mode(0o755)).unwrap();
        }
        let path_env = format!(".:relative/dir:{}", bin_dir.display());

        let claude = build_agent_resume_argv("claude", "uuid-1", Some(&path_env)).unwrap();
        assert_eq!(claude[1], "--resume");
        assert_eq!(claude[2], "uuid-1");
        assert!(Path::new(&claude[0]).is_absolute());

        let codex = build_agent_resume_argv("codex", "uuid-2", Some(&path_env)).unwrap();
        assert_eq!(&codex[1..], ["resume", "uuid-2"]);

        let opencode = build_agent_resume_argv("opencode", "uuid-3", Some(&path_env)).unwrap();
        assert_eq!(&opencode[1..], ["--session", "uuid-3"]);

        let agy = build_agent_resume_argv("antigravity", "uuid-4", Some(&path_env)).unwrap();
        assert_eq!(&agy[1..], ["--resume", "uuid-4"]);

        // Relative-only PATH must never resolve.
        assert!(build_agent_resume_argv("claude", "uuid-1", Some(".:bin")).is_none());
        // Unknown or unsafe IDs must never resume.
        assert!(build_agent_resume_argv("bash", "uuid-1", Some(&path_env)).is_none());
        assert!(build_agent_resume_argv("claude", "-evil", Some(&path_env)).is_none());

        let _ = fs::remove_dir_all(&bin_dir);
    }

    #[test]
    fn restore_policy_parses_session_section_from_config_toml() {
        let base = temp_dir("cfg");
        let cfg_dir = base.join(".config").join("aim");
        fs::create_dir_all(&cfg_dir).unwrap();
        fs::write(
            cfg_dir.join("config.toml"),
            r#"
            [session]
            restore = true
            restore_scrollback = false
            restore_agents = false
            checkpoint_interval_seconds = 15
            "#,
        )
        .unwrap();

        let policy = RestorePolicy::load_from_config(&base);
        assert!(policy.restore);
        assert!(!policy.restore_scrollback);
        assert!(!policy.restore_agents);
        assert_eq!(policy.checkpoint_interval_secs, 15);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn shell_wrapped_agent_resume_passes_literal_argv_slots() {
        let bin_dir = temp_dir("wrap-bin");
        let claude_path = bin_dir.join("claude");
        fs::write(&claude_path, "#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(&claude_path, fs::Permissions::from_mode(0o755)).unwrap();
        let path_env = bin_dir.to_string_lossy().into_owned();
        let wrapped = build_shell_wrapped_agent_resume_argv(
            "claude",
            "sess-uuid-99",
            Some(&path_env),
            &bin_dir,
            &bin_dir.join("nd7"),
            &[],
        )
        .unwrap();
        assert!(wrapped.iter().any(|a| a == "-c"));
        assert!(wrapped.iter().any(|a| a.ends_with("/claude")));
        assert!(wrapped.iter().any(|a| a == "sess-uuid-99"));

        let codex_path = bin_dir.join("codex");
        fs::write(&codex_path, "#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(&codex_path, fs::Permissions::from_mode(0o755)).unwrap();
        let codex_wrapped = build_shell_wrapped_agent_resume_argv(
            "codex",
            "sess-codex-1",
            Some(&path_env),
            &bin_dir,
            &bin_dir.join("nd7"),
            &[],
        )
        .unwrap();
        assert!(codex_wrapped.iter().any(|a| a == "resume"));
        assert!(codex_wrapped.iter().any(|a| a == "sess-codex-1"));
        assert!(codex_wrapped.iter().any(|a| a.contains("exec \"$0\" -l")));
        let _ = fs::remove_dir_all(&bin_dir);
    }

    #[test]
    fn resolve_agent_binary_finds_home_local_bin_and_preferred_live_path_under_bare_launchd_path() {
        let fake_home = temp_dir("launchd-home");
        let local_bin = fake_home.join(".local/bin");
        fs::create_dir_all(&local_bin).unwrap();
        let claude_bin = local_bin.join("claude");
        fs::write(&claude_bin, "#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(&claude_bin, fs::Permissions::from_mode(0o755)).unwrap();

        // Bare macOS launchd PATH has no ~/.local/bin.
        let bare_path = "/usr/bin:/bin:/usr/sbin:/sbin";
        let resolved =
            resolve_agent_binary("claude", Some(bare_path), Some(&fake_home), &[]).unwrap();
        assert_eq!(resolved, claude_bin);

        // Preferred live foreground executable path takes precedence over fallback dirs.
        let custom_dir = temp_dir("live-claude");
        let live_claude = custom_dir.join("claude");
        fs::write(&live_claude, "#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(&live_claude, fs::Permissions::from_mode(0o755)).unwrap();
        let live_str = live_claude.to_string_lossy().into_owned();
        let preferred = resolve_agent_binary(
            "claude",
            Some(bare_path),
            Some(&fake_home),
            &[live_str.as_str()],
        )
        .unwrap();
        assert_eq!(preferred, live_claude);

        // Non-matching binary in preferred_paths (e.g. /bin/sh) must be ignored.
        let ignored = resolve_agent_binary(
            "claude",
            Some(bare_path),
            Some(&fake_home),
            &["/bin/sh"],
        )
        .unwrap();
        assert_eq!(ignored, claude_bin);

        let _ = fs::remove_dir_all(&fake_home);
        let _ = fs::remove_dir_all(&custom_dir);
    }

    #[test]
    fn extract_resume_session_id_parses_claude_codex_opencode_gemini_and_agy() {
        let claude_exit = "\x1b[32mctrl+c again to exit\x1b[0m\r\nResume this session with:\r\nclaude --resume e58d807f-474e-4395-be2a-f05cca653e8e\r\n";
        let clean = strip_ansi_escapes(claude_exit.as_bytes());
        assert_eq!(
            extract_resume_session_id_from_output(&clean),
            Some((
                "claude".to_owned(),
                "e58d807f-474e-4395-be2a-f05cca653e8e".to_owned()
            ))
        );

        let codex_exit = "To continue this session, run `codex resume 019a-codex-77`\n";
        assert_eq!(
            extract_resume_session_id_from_output(codex_exit),
            Some(("codex".to_owned(), "019a-codex-77".to_owned()))
        );

        let opencode_exit = "Resume: opencode -s ses_abc123\n";
        assert_eq!(
            extract_resume_session_id_from_output(opencode_exit),
            Some(("opencode".to_owned(), "ses_abc123".to_owned()))
        );

        let zero_token_exit = "ctrl+c again to exit\n➜ knowledge\n";
        assert_eq!(extract_resume_session_id_from_output(zero_token_exit), None);

        assert_eq!(
            extract_resume_session_id_from_output("claude --resume --evil"),
            None
        );
    }

    #[test]
    fn strip_existing_resume_args_removes_prior_flags_without_touching_user_flags() {
        let args: Vec<String> = vec![
            "--model",
            "opus",
            "--resume",
            "old-id-1",
            "--effort",
            "high",
            "--continue",
        ]
        .into_iter()
        .map(str::to_owned)
        .collect();
        assert_eq!(
            strip_existing_resume_args("claude", &args),
            vec!["--model", "opus", "--effort", "high"]
        );

        let codex_args: Vec<String> = vec!["resume", "old-codex", "--full-auto"]
            .into_iter()
            .map(str::to_owned)
            .collect();
        assert_eq!(
            strip_existing_resume_args("codex", &codex_args),
            vec!["--full-auto"]
        );
    }

    #[test]
    fn build_live_agent_respawn_argv_preserves_interpreter_script_and_user_flags() {
        let home = temp_dir("live-respawn-home");
        let argv = build_live_agent_respawn_argv(
            "codex",
            Path::new("/Users/me/.nvm/versions/node/v24/bin/node"),
            &[
                "/opt/custom/codex.js".to_owned(),
                "resume".to_owned(),
                "old-1".to_owned(),
                "--model".to_owned(),
                "o3".to_owned(),
            ],
            Some("new-2"),
            true,
            &home,
            &home.join("nd7"),
        )
        .unwrap();
        let script_idx = argv.iter().position(|a| a == "/opt/custom/codex.js").unwrap();
        let resume_idx = argv.iter().position(|a| a == "resume").unwrap();
        let id_idx = argv.iter().position(|a| a == "new-2").unwrap();
        assert!(script_idx < resume_idx);
        assert_eq!(id_idx, resume_idx + 1);
        assert!(argv.iter().any(|a| a == "--model"));
        assert!(argv.iter().any(|a| a == "o3"));
        assert!(!argv.iter().any(|a| a == "old-1"));
        let _ = fs::remove_dir_all(&home);
    }
}
