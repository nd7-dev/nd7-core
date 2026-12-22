//! Hash-chained BLAKE3 server audit log (`source: server:aimd`) backed by
//! `nd7_core::session_log::SessionLog`.
//!
//! All blocking disk / `flock(LOCK_EX)` appends run on a dedicated background
//! OS thread fed by a bounded `sync_channel` so Tokio worker threads can never
//! be stalled or deadlocked by slow storage or a hostile sandboxed block
//! holding a shared lock on `events.ndjson`.

use std::{
    path::Path,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
        mpsc::{self, SyncSender, TrySendError},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

use nd7_core::{
    hook::{
        Invocation,
        event::{Kind, ServerBody, ServerEvent},
    },
    session_log::SessionLog,
};
use nd7_proto::{
    id::{BlockId, SessionId},
    methods::{Capability, InputPart},
};
use serde_json::{Map, Value, json};

use crate::state::Principal;

/// Bounded capacity of the off-Tokio audit event queue.
const AUDIT_QUEUE_CAPACITY: usize = 1024;
/// Maximum recursion depth when redacting nested JSON values.
const MAX_REDACT_DEPTH: usize = 64;
/// Maximum time [`AuditLog::drop`] waits for the worker thread to drain queued events.
const DROP_DRAIN_TIMEOUT: Duration = Duration::from_secs(2);

enum AuditCmd {
    Append(Box<ServerEvent>),
    Flush(SyncSender<()>),
}

struct AuditHealth {
    degraded: AtomicBool,
    dropped_events: AtomicU64,
    last_error: Mutex<Option<String>>,
}

impl AuditHealth {
    fn new() -> Self {
        Self {
            degraded: AtomicBool::new(false),
            dropped_events: AtomicU64::new(0),
            last_error: Mutex::new(None),
        }
    }

    fn record_error(&self, msg: String) {
        self.degraded.store(true, Ordering::Release);
        if let Ok(mut guard) = self.last_error.lock() {
            *guard = Some(msg);
        }
    }

    fn record_drop(&self, msg: impl Into<String>) {
        self.dropped_events.fetch_add(1, Ordering::Relaxed);
        self.record_error(msg.into());
    }
}

/// Per-daemon hash-chained audit log under session ID `aimd-<uuidv7>`.
pub struct AuditLog {
    session_id: String,
    tx: Mutex<Option<SyncSender<AuditCmd>>>,
    worker: Mutex<Option<JoinHandle<()>>>,
    health: Arc<AuditHealth>,
}

impl AuditLog {
    /// Opens a fresh server audit log under `state_root/sessions/aimd-<uuidv7>/`
    /// and spawns its dedicated off-Tokio writer thread.
    pub fn open_in(state_root: &Path) -> Result<Self, String> {
        let session_id = format!("aimd-{}", SessionId::new_v7().uuid_string());
        let log = SessionLog::open_in(state_root, &session_id)
            .map_err(|e| format!("open audit log {session_id}: {e}"))?;
        let health = Arc::new(AuditHealth::new());
        let worker_health = Arc::clone(&health);
        let (tx, rx) = mpsc::sync_channel::<AuditCmd>(AUDIT_QUEUE_CAPACITY);

        let handle = thread::Builder::new()
            .name("aimd-audit".to_owned())
            .spawn(move || {
                while let Ok(cmd) = rx.recv() {
                    match cmd {
                        AuditCmd::Append(event) => {
                            if let Err(e) = log.append_server_event(*event) {
                                let msg = format!("audit log append failed: {e}");
                                eprintln!("aimd: {msg}");
                                worker_health.record_error(msg);
                            }
                        }
                        AuditCmd::Flush(ack) => {
                            let _ = ack.try_send(());
                        }
                    }
                }
            })
            .map_err(|e| format!("spawn audit worker thread: {e}"))?;

        Ok(Self {
            session_id,
            tx: Mutex::new(Some(tx)),
            worker: Mutex::new(Some(handle)),
            health,
        })
    }

    /// Returns this server instance's audit session ID (`aimd-<uuidv7>`).
    pub fn session_id(&self) -> &str {
        &self.session_id
    }

    /// Returns `true` if any audit append failed or events were dropped.
    pub fn is_degraded(&self) -> bool {
        self.health.degraded.load(Ordering::Acquire)
    }

    /// Returns the total number of audit events dropped due to queue overflow or shutdown.
    pub fn dropped_events(&self) -> u64 {
        self.health.dropped_events.load(Ordering::Relaxed)
    }

    /// Returns the most recent audit failure or drop reason, if any.
    pub fn last_error(&self) -> Option<String> {
        self.health.last_error.lock().ok().and_then(|g| g.clone())
    }

    /// Waits up to `timeout` for all previously enqueued audit events to be
    /// written to disk. Returns `true` if flushed within `timeout`, `false`
    /// if timed out or the worker is unavailable.
    pub fn flush(&self, timeout: Duration) -> bool {
        let (ack_tx, ack_rx) = mpsc::sync_channel(1);
        let sent = {
            let guard = self.tx.lock().unwrap_or_else(|e| e.into_inner());
            guard
                .as_ref()
                .is_some_and(|tx| tx.try_send(AuditCmd::Flush(ack_tx)).is_ok())
        };
        if !sent {
            return false;
        }
        ack_rx.recv_timeout(timeout).is_ok()
    }

    fn append(&self, kind: Kind, body: ServerBody) {
        let event = ServerEvent::new(self.session_id.clone(), Invocation::now(), kind, body);
        let guard = self.tx.lock().unwrap_or_else(|e| e.into_inner());
        let Some(tx) = guard.as_ref() else {
            self.health.record_drop("audit log worker is shut down");
            return;
        };
        match tx.try_send(AuditCmd::Append(Box::new(event))) {
            Ok(()) => {}
            Err(TrySendError::Full(_)) => {
                self.health.record_drop(format!(
                    "audit queue full ({AUDIT_QUEUE_CAPACITY}); dropped event to keep daemon responsive"
                ));
            }
            Err(TrySendError::Disconnected(_)) => {
                self.health
                    .record_drop("audit log worker thread disconnected");
            }
        }
    }

    /// Records every control RPC call and `data.attach` handshake with any
    /// secret/token/env parameter fields redacted.
    pub fn record_api_call(
        &self,
        principal: Option<Principal>,
        method: &str,
        params: &Value,
        result_code: &str,
    ) {
        self.append(
            Kind::ApiCall,
            ServerBody::ApiCall {
                principal: principal_json(principal),
                method: method.to_owned(),
                params: redact_tokens(params),
                result_code: result_code.to_owned(),
            },
        );
    }

    /// Records API-injected input (`block.input`) verbatim. Interactive human
    /// keystrokes arriving over the binary data plane (`0x02`) are never logged here.
    pub fn record_input(&self, principal: Principal, block: BlockId, parts: &[InputPart]) {
        self.append(
            Kind::Input,
            ServerBody::Input {
                block: block.to_string(),
                principal: principal_json(Some(principal)),
                parts: serde_json::to_value(parts).unwrap_or(Value::Array(Vec::new())),
            },
        );
    }

    /// Records every spawned block process with redacted CLI arguments, policy
    /// hash, and sandbox flag.
    pub fn record_spawn(
        &self,
        block: BlockId,
        creator: Option<BlockId>,
        argv: &[String],
        cwd: &str,
        policy_hash: &str,
        sandboxed: bool,
    ) {
        self.append(
            Kind::Spawn,
            ServerBody::Spawn {
                block: block.to_string(),
                creator: creator.map(|c| c.to_string()),
                argv: redact_argv(argv),
                cwd: cwd.to_owned(),
                policy_hash: policy_hash.to_owned(),
                sandboxed,
            },
        );
    }

    /// Records `grant.add` / `grant.remove` capability changes.
    pub fn record_grant_change(
        &self,
        verb: &str,
        target_block: BlockId,
        grantee_block: BlockId,
        capabilities: &[Capability],
    ) {
        self.append(
            Kind::GrantChange,
            ServerBody::GrantChange {
                verb: verb.to_owned(),
                target_block: target_block.to_string(),
                grantee_block: grantee_block.to_string(),
                capabilities: capabilities.iter().map(|c| c.as_str().to_owned()).collect(),
            },
        );
    }

    /// Records a newly queued F6 interactive permission request.
    #[allow(clippy::too_many_arguments)]
    pub fn record_permission_request(
        &self,
        request_id: &str,
        block: BlockId,
        session: SessionId,
        kind: &str,
        canonical_target: &str,
        requested_scope: &str,
        reason: &str,
    ) {
        self.append(
            Kind::PermissionRequest,
            ServerBody::PermissionRequest {
                request_id: request_id.to_owned(),
                block: block.to_string(),
                session: session.to_string(),
                kind: kind.to_owned(),
                canonical_target: canonical_target.to_owned(),
                requested_scope: requested_scope.to_owned(),
                reason: reason.to_owned(),
            },
        );
    }

    /// Records a terminal F6 permission decision (`approved`, `denied`,
    /// `cancelled`, or `timeout`).
    #[allow(clippy::too_many_arguments)]
    pub fn record_permission_decision(
        &self,
        request_id: &str,
        block: BlockId,
        decision: &str,
        granted_scope: Option<&str>,
        grant_id: Option<&str>,
        channel: Option<&str>,
        approver: Option<&str>,
        note: Option<&str>,
    ) {
        self.append(
            Kind::PermissionDecision,
            ServerBody::PermissionDecision {
                request_id: request_id.to_owned(),
                block: block.to_string(),
                decision: decision.to_owned(),
                granted_scope: granted_scope.map(str::to_owned),
                grant_id: grant_id.map(str::to_owned),
                channel: channel.map(str::to_owned),
                approver: approver.map(str::to_owned),
                note: note.map(str::to_owned),
            },
        );
    }

    /// Records atomic consumption of a `once`-scoped permission grant.
    pub fn record_permission_consumed(
        &self,
        request_id: &str,
        grant_id: &str,
        block: BlockId,
        kind: &str,
        canonical_target: &str,
        command_argv: Option<Vec<String>>,
    ) {
        self.append(
            Kind::PermissionConsumed,
            ServerBody::PermissionConsumed {
                request_id: request_id.to_owned(),
                grant_id: grant_id.to_owned(),
                block: block.to_string(),
                kind: kind.to_owned(),
                canonical_target: canonical_target.to_owned(),
                command_argv: command_argv.as_deref().map(redact_argv),
            },
        );
    }

    /// Records a Seatbelt filesystem policy update, revocation, or expiry.
    pub fn record_policy_change(
        &self,
        verb: &str,
        block: BlockId,
        canonical_target: &str,
        scope: &str,
        grant_id: Option<&str>,
        policy_hash: &str,
    ) {
        self.append(
            Kind::PolicyChange,
            ServerBody::PolicyChange {
                verb: verb.to_owned(),
                block: block.to_string(),
                canonical_target: canonical_target.to_owned(),
                scope: scope.to_owned(),
                grant_id: grant_id.map(str::to_owned),
                policy_hash: policy_hash.to_owned(),
            },
        );
    }
}

impl Drop for AuditLog {
    fn drop(&mut self) {
        // Close sender first so the worker exits after draining pending events.
        if let Ok(mut tx_guard) = self.tx.lock() {
            tx_guard.take();
        }
        if let Ok(mut worker_guard) = self.worker.lock()
            && let Some(handle) = worker_guard.take()
        {
            let deadline = Instant::now() + DROP_DRAIN_TIMEOUT;
            while !handle.is_finished() && Instant::now() < deadline {
                thread::sleep(Duration::from_millis(5));
            }
            if handle.is_finished() {
                let _ = handle.join();
            }
        }
    }
}

fn principal_json(principal: Option<Principal>) -> Value {
    match principal {
        Some(p) => serde_json::to_value(p.to_info()).unwrap_or_else(|_| json!({"kind": "unknown"})),
        None => json!({"kind": "unauthenticated"}),
    }
}

fn is_sensitive_key(key: &str) -> bool {
    let norm: String = key
        .chars()
        .map(|c| {
            if c == '-' {
                '_'
            } else {
                c.to_ascii_lowercase()
            }
        })
        .collect();
    norm.contains("token")
        || norm.contains("secret")
        || norm.contains("password")
        || norm.contains("passwd")
        || norm.contains("api_key")
        || norm.contains("apikey")
        || norm.contains("authorization")
        || norm.contains("credential")
}

fn redact_all_values(value: &Value) -> Value {
    match value {
        Value::Object(map) => {
            let mut out = Map::with_capacity(map.len());
            for k in map.keys() {
                out.insert(k.clone(), Value::String("[REDACTED]".to_owned()));
            }
            Value::Object(out)
        }
        Value::Array(items) => Value::Array(
            items
                .iter()
                .map(|_| Value::String("[REDACTED]".to_owned()))
                .collect(),
        ),
        _ => Value::String("[REDACTED]".to_owned()),
    }
}

fn redact_tokens_depth(value: &Value, depth: usize) -> Value {
    if depth >= MAX_REDACT_DEPTH {
        return Value::String("[REDACTED:MAX_DEPTH]".to_owned());
    }
    match value {
        Value::Object(map) => {
            let mut out = Map::with_capacity(map.len());
            for (k, v) in map {
                if k.eq_ignore_ascii_case("env") {
                    out.insert(k.clone(), redact_all_values(v));
                } else if k.eq_ignore_ascii_case("argv") || k.eq_ignore_ascii_case("command_argv") {
                    if let Value::Array(items) = v {
                        let raw_args: Vec<String> = items
                            .iter()
                            .filter_map(|item| item.as_str().map(str::to_owned))
                            .collect();
                        if raw_args.len() == items.len() {
                            let redacted: Vec<Value> = redact_argv(&raw_args)
                                .into_iter()
                                .map(Value::String)
                                .collect();
                            out.insert(k.clone(), Value::Array(redacted));
                        } else {
                            out.insert(k.clone(), redact_all_values(v));
                        }
                    } else {
                        out.insert(k.clone(), redact_tokens_depth(v, depth + 1));
                    }
                } else if is_sensitive_key(k) {
                    out.insert(k.clone(), Value::String("[REDACTED]".to_owned()));
                } else {
                    out.insert(k.clone(), redact_tokens_depth(v, depth + 1));
                }
            }
            Value::Object(out)
        }
        Value::Array(items) => Value::Array(
            items
                .iter()
                .map(|item| redact_tokens_depth(item, depth + 1))
                .collect(),
        ),
        other => other.clone(),
    }
}

/// Recursively clones `value`, redacting all values inside `"env"` objects and
/// any object member whose name contains `"token"`, `"secret"`, `"password"`,
/// `"api_key"`, `"authorization"`, or `"credential"` (case-insensitive).
pub fn redact_tokens(value: &Value) -> Value {
    redact_tokens_depth(value, 0)
}

/// Redacts sensitive CLI flag values (`--token`, `--api-key`, `--password`, etc.)
/// and `KEY=VALUE` assignments from `argv` while preserving `argv[0]` and normal
/// command flags for auditability.
pub fn redact_argv(argv: &[String]) -> Vec<String> {
    let mut out = Vec::with_capacity(argv.len());
    let mut redact_next = false;

    for (idx, arg) in argv.iter().enumerate() {
        if idx == 0 {
            out.push(arg.clone());
            continue;
        }
        if redact_next {
            out.push("[REDACTED]".to_owned());
            redact_next = false;
            continue;
        }
        if arg.starts_with('-') {
            if let Some((flag, _val)) = arg.split_once('=') {
                if is_sensitive_key(flag) {
                    out.push(format!("{flag}=[REDACTED]"));
                } else {
                    out.push(arg.clone());
                }
            } else {
                if is_sensitive_key(arg) {
                    redact_next = true;
                }
                out.push(arg.clone());
            }
            continue;
        }
        if let Some((lhs, _rhs)) = arg.split_once('=') {
            let looks_like_env =
                !lhs.is_empty() && lhs.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_');
            if looks_like_env || is_sensitive_key(lhs) {
                out.push(format!("{lhs}=[REDACTED]"));
                continue;
            }
        }
        if let Some((hdr, _)) = arg.split_once(':')
            && is_sensitive_key(hdr.trim())
        {
            out.push(format!("{hdr}: [REDACTED]"));
            continue;
        }
        out.push(arg.clone());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, os::fd::AsRawFd, path::PathBuf};

    #[test]
    fn redacts_nested_token_fields() {
        let input = json!({
            "block": "block:123",
            "token": "secret-hex",
            "api_key": "sk-live-123",
            "api-key": "sk-live-456",
            "password": "hunter2",
            "authorization": "Bearer abc",
            "credential_blob": "cred",
            "my_secret_val": "shh",
            "env": {
                "OPENAI_API_KEY": "sk-123",
                "PATH": "/usr/bin"
            },
            "nested": { "Token": "also-secret", "keep": "ok" },
            "arr": [ { "token": "arr-secret" } ]
        });
        let redacted = redact_tokens(&input);
        assert_eq!(redacted["token"], "[REDACTED]");
        assert_eq!(redacted["api_key"], "[REDACTED]");
        assert_eq!(redacted["api-key"], "[REDACTED]");
        assert_eq!(redacted["password"], "[REDACTED]");
        assert_eq!(redacted["authorization"], "[REDACTED]");
        assert_eq!(redacted["credential_blob"], "[REDACTED]");
        assert_eq!(redacted["my_secret_val"], "[REDACTED]");
        assert_eq!(redacted["env"]["OPENAI_API_KEY"], "[REDACTED]");
        assert_eq!(redacted["env"]["PATH"], "[REDACTED]");
        assert_eq!(redacted["nested"]["Token"], "[REDACTED]");
        assert_eq!(redacted["nested"]["keep"], "ok");
        assert_eq!(redacted["arr"][0]["token"], "[REDACTED]");
        assert_eq!(redacted["block"], "block:123");
    }

    #[test]
    fn redacts_sensitive_argv_flags_and_env_assignments() {
        let argv: Vec<String> = [
            "/usr/bin/env",
            "OPENAI_API_KEY=sk-secret",
            "mycli",
            "--token",
            "tok123",
            "--api-key=sk-999",
            "--password",
            "pw",
            "Authorization: Bearer xyz",
            "--verbose",
            "file.txt",
        ]
        .into_iter()
        .map(str::to_owned)
        .collect();
        let redacted = redact_argv(&argv);
        assert_eq!(
            redacted,
            vec![
                "/usr/bin/env",
                "OPENAI_API_KEY=[REDACTED]",
                "mycli",
                "--token",
                "[REDACTED]",
                "--api-key=[REDACTED]",
                "--password",
                "[REDACTED]",
                "Authorization: [REDACTED]",
                "--verbose",
                "file.txt",
            ]
        );
    }

    #[test]
    fn audit_append_never_blocks_caller_even_when_events_file_is_flocked() {
        let tmp_root = if cfg!(target_os = "macos") {
            "/private/tmp"
        } else {
            "/tmp"
        };
        let state_root = PathBuf::from(format!(
            "{tmp_root}/aim-audit-flock-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&state_root);
        fs::create_dir_all(&state_root).unwrap();

        let audit = AuditLog::open_in(&state_root).unwrap();
        // Flush one initial event so `events.ndjson` exists on disk.
        audit.record_api_call(None, "server.version", &json!({}), "ok");
        assert!(audit.flush(Duration::from_secs(15)));
        assert!(!audit.is_degraded());
        assert_eq!(audit.dropped_events(), 0);

        let events_path = state_root
            .join("sessions")
            .join(audit.session_id())
            .join("events.ndjson");
        let lock_file = fs::OpenOptions::new()
            .read(true)
            .open(&events_path)
            .unwrap();
        let rc = unsafe { libc::flock(lock_file.as_raw_fd(), libc::LOCK_SH) };
        assert_eq!(rc, 0, "failed to acquire shared flock on events.ndjson");

        // Caller MUST NOT block even while `events.ndjson` is locked by another FD!
        let start = Instant::now();
        for i in 0..32 {
            audit.record_api_call(None, "test.call", &json!({"i": i}), "ok");
        }
        assert!(
            start.elapsed() < Duration::from_millis(200),
            "AuditLog::record_api_call blocked for {:?}",
            start.elapsed()
        );

        // Release flock and verify queued events drain cleanly.
        drop(lock_file);
        assert!(audit.flush(Duration::from_secs(15)));
        assert!(!audit.is_degraded());

        drop(audit);
        let _ = fs::remove_dir_all(&state_root);
    }
}
