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
    /// Explicitly records that the owner intentionally created this block with
    /// `--no-sandbox` so restore never silently downgrades confinement when a
    /// snapshot omits or tampers with `sandboxed`.
    #[serde(default, skip_serializing_if = "is_false")]
    pub explicit_no_sandbox: bool,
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

fn is_false(b: &bool) -> bool {
    !*b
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
}

impl SnapshotStore {
    /// Creates a store rooted at `<state_dir>/snapshots/<16-hex-sha256(run_dir)>`.
    pub fn for_run_dir(state_dir: &Path, run_dir: &Path) -> Self {
        let hash = run_dir_hash(run_dir);
        Self {
            root_dir: state_dir.join("snapshots").join(hash),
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

        // 3. Rotate previous valid `state.json` to `state.json.bak` and atomically write new `state.json`.
        let state_path = self.state_path();
        if state_path.exists() {
            let _ = fs::copy(&state_path, self.backup_path());
            let _ = fs::set_permissions(self.backup_path(), fs::Permissions::from_mode(0o600));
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
            let mut bytes = Vec::new();
            if file.read_to_end(&mut bytes).is_err() {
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
    if !is_valid_agent_session_id(session_id) {
        return None;
    }
    let (bin_name, flag): (&str, &str) = match agent_name.trim().to_ascii_lowercase().as_str() {
        "claude" | "claude-code" => ("claude", "--resume"),
        "codex" => ("codex", "resume"),
        "gemini" => ("gemini", "--resume"),
        "opencode" => ("opencode", "--session"),
        "antigravity" | "agy" => ("agy", "--resume"),
        _ => return None,
    };
    let resolved = resolve_binary_on_absolute_path(bin_name, path_env)?;
    Some(vec![
        resolved.to_string_lossy().into_owned(),
        flag.to_owned(),
        session_id.to_owned(),
    ])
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

fn atomic_write_private(path: &Path, data: &[u8], fsync: bool) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::other("snapshot path missing parent"))?;
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("snapshot");
    let tmp_path = parent.join(format!(".{file_name}.tmp.{}", std::process::id()));
    let mut file = OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(&tmp_path)?;
    file.write_all(data)?;
    if fsync {
        file.sync_all()?;
    }
    drop(file);
    fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600))?;
    fs::rename(&tmp_path, path)?;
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
                        explicit_no_sandbox: false,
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
}
