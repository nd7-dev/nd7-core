//! End-to-end tests for Track B / F6 interactive permission requests:
//! 1. `write_access` `once` flow via `nd7-exec` + `permission_consumed` + `nd7 verify`
//! 2. Concurrent `nd7-exec` race for a single `once` grant (strictly 1 succeeds, 1 EPERM)
//! 3. Strict principal separation (`permission.resolve` / `permission.list` denied exit 5 for blocks)
//! 4. Immutable floor denials (`~/.nd7`, `~/.claude/settings.json`, symlinks -> zero events)
//! 5. `ttl` auto-revocation (`--ttl 2s` grants write access, then revokes + emits `permission.expired`)
//! 6. `wait_for_permission` resume (no duplicate `permission.requested`, unblocks on resolve)
//! 7. `approve`-only delegate token allowlist & denials (exit 5 on non-approval RPCs)
//! 8. `nd7 mcp` stdio end-to-end + `nd7 approvals` / `nd7 approve` / `nd7 deny` + `once` `block_access`
//! 9. BLAKE3 audit log verification (`permission_request`, `permission_decision`, `permission_consumed`, `nd7 verify`)

use std::{
    fs,
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    process::{Command, Output},
    sync::atomic::{AtomicU64, Ordering},
    thread,
    time::{Duration, Instant},
};

use nd7_proto::{
    client::{ClientError, ControlClient},
    control::ErrorCode,
    id::{BlockId, PermissionRequestId, SessionId},
    layout::SplitSide,
    methods::{
        BlockCaptureParams, BlockCaptureResult, BlockInputParams, BlockInputResult, EmptyParams,
        InputPart, PrincipalInfo, ServerStopResult, ServerVersionResult, ServerWhoamiResult,
        SessionAttachParams, SessionAttachResult, SessionNewSplitParams, SessionNewSplitResult,
    },
    permissions::{
        PermissionChannel, PermissionDecision, PermissionIssueDelegateTokenParams,
        PermissionIssueDelegateTokenResult, PermissionKind, PermissionListFilter,
        PermissionListParams, PermissionListResult, PermissionRequestParams, PermissionRequestView,
        PermissionResolveParams, PermissionScope, PermissionStatus, PermissionWaitParams,
    },
};
use serde_json::{Value, json};

const AIMD_BIN: &str = env!("CARGO_BIN_EXE_aimd");
static COUNTER: AtomicU64 = AtomicU64::new(0);

fn sibling_bin(name: &str) -> PathBuf {
    let p = Path::new(AIMD_BIN)
        .canonicalize()
        .expect("canonical aimd")
        .with_file_name(name);
    assert!(
        p.is_file(),
        "expected sibling binary `{name}` at {}; run `cargo build --workspace --bins`",
        p.display()
    );
    p
}

fn aim_bin() -> PathBuf {
    sibling_bin("aim")
}

fn nd7_bin() -> PathBuf {
    sibling_bin("nd7")
}

#[cfg(target_os = "macos")]
fn nd7_exec_bin() -> PathBuf {
    sibling_bin("nd7-exec")
}

struct EnvHarness {
    run_dir: PathBuf,
    state_dir: PathBuf,
    work_dir: PathBuf,
    protected_dir: PathBuf,
    audit_session_id: String,
}

impl EnvHarness {
    fn start(tag: &str) -> Self {
        let n = COUNTER.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let tmp_root = if cfg!(target_os = "macos") {
            "/private/tmp"
        } else {
            "/tmp"
        };
        let run_dir = PathBuf::from(format!("{tmp_root}/nd7f6-{tag}-{pid}-{n}"));
        let work_dir = PathBuf::from(format!("{tmp_root}/nd7f6w-{tag}-{pid}-{n}"));
        let protected_dir = PathBuf::from(format!("{tmp_root}/nd7f6p-{tag}-{pid}-{n}"));
        let state_dir = run_dir.join("state");

        for d in [&run_dir, &work_dir, &protected_dir] {
            let _ = fs::remove_dir_all(d);
            fs::create_dir_all(d).unwrap();
        }
        fs::create_dir_all(&state_dir).unwrap();

        let out = Command::new(aim_bin())
            .args(["server", "start", "--json"])
            .env("ND7_RUN_DIR", &run_dir)
            .env("ND7_STATE_DIR", &state_dir)
            .env("AIMD_BIN", AIMD_BIN)
            .env("ND7_OPEN_CMD", "/usr/bin/true")
            .env_remove("ND7_TOKEN")
            .env_remove("ND7_BLOCK")
            .env_remove("ND7_SERVER")
            .output()
            .expect("start aimd");
        assert!(
            out.status.success(),
            "server start failed: {} {}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr),
        );
        let ver: ServerVersionResult =
            serde_json::from_slice(&out.stdout).expect("server.version JSON");
        let audit_session_id = ver.audit_session_id.expect("audit_session_id present");

        Self {
            run_dir,
            state_dir,
            work_dir,
            protected_dir,
            audit_session_id,
        }
    }

    fn owner_sock(&self) -> PathBuf {
        self.run_dir.join("owner.sock")
    }

    fn block_sock(&self) -> PathBuf {
        self.run_dir.join("aimd.sock")
    }

    fn audit_log_path(&self) -> PathBuf {
        self.state_dir
            .join("sessions")
            .join(&self.audit_session_id)
            .join("events.ndjson")
    }

    fn owner_client(&self) -> ControlClient {
        ControlClient::connect(&self.owner_sock(), None).expect("connect owner.sock")
    }

    fn nd7(&self, args: &[&str]) -> Output {
        Command::new(aim_bin())
            .args(args)
            .env("ND7_RUN_DIR", &self.run_dir)
            .env("ND7_STATE_DIR", &self.state_dir)
            .env("AIMD_BIN", AIMD_BIN)
            .env("ND7_NO_AUTOSTART", "1")
            .env_remove("ND7_TOKEN")
            .env_remove("ND7_BLOCK")
            .env_remove("ND7_SERVER")
            .output()
            .expect("run aim")
    }

    fn run_nd7_sandbox(&self, args: &[&str]) -> Output {
        Command::new(nd7_bin())
            .args(args)
            .env("ND7_RUN_DIR", &self.run_dir)
            .env("ND7_STATE_DIR", &self.state_dir)
            .env("AIMD_BIN", AIMD_BIN)
            .env("ND7_NO_AUTOSTART", "1")
            .env_remove("ND7_TOKEN")
            .env_remove("ND7_BLOCK")
            .env_remove("ND7_SERVER")
            .output()
            .expect("run nd7")
    }

    fn nd7_json(&self, args: &[&str]) -> Value {
        let out = self.nd7(args);
        assert!(
            out.status.success(),
            "nd7 {:?} failed ({:?}):\nstdout: {}\nstderr: {}",
            args,
            out.status.code(),
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr),
        );
        serde_json::from_slice(&out.stdout).unwrap_or_else(|e| {
            panic!(
                "invalid JSON from nd7 {:?}: {e}\nstdout: {}",
                args,
                String::from_utf8_lossy(&out.stdout)
            )
        })
    }

    /// Creates a new sandboxed interactive `/bin/sh` session rooted in `work_dir`
    /// and returns `(session_id, block_id)`.
    fn create_shell_session(&self, label: &str) -> (SessionId, BlockId) {
        let val = self.nd7_json(&[
            "new",
            label,
            "-c",
            self.work_dir.to_str().unwrap(),
            "--json",
            "--",
            "/bin/sh",
        ]);
        let sid: SessionId = val["session"]["id"].as_str().unwrap().parse().unwrap();
        let bid: BlockId = val["block_id"].as_str().unwrap().parse().unwrap();
        self.send_and_wait(bid, "printf 'READY_%s\\n' 1", "READY_1");
        (sid, bid)
    }

    fn send_cmd(&self, block: BlockId, cmd: &str) {
        let out = self.nd7(&["send", "-b", &block.to_string(), "--submit", cmd]);
        assert!(
            out.status.success(),
            "send failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    fn wait_capture_contains(&self, block: BlockId, needle: &str) -> String {
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            let out = self.nd7(&["capture", "-b", &block.to_string()]);
            if out.status.success() {
                let text = String::from_utf8_lossy(&out.stdout).into_owned();
                if text.contains(needle) {
                    return text;
                }
            }
            thread::sleep(Duration::from_millis(40));
        }
        let out = self.nd7(&["capture", "-b", &block.to_string()]);
        panic!(
            "timed out waiting for `{needle}` in block {block}; capture:\n{}",
            String::from_utf8_lossy(&out.stdout)
        );
    }

    fn send_and_wait(&self, block: BlockId, cmd: &str, sentinel: &str) -> String {
        self.send_cmd(block, cmd);
        self.wait_capture_contains(block, sentinel)
    }

    fn read_audit_frames_best_effort(&self) -> Vec<Value> {
        let Ok(raw) = fs::read_to_string(self.audit_log_path()) else {
            return Vec::new();
        };
        raw.lines()
            .filter(|l| !l.trim().is_empty())
            .filter_map(|l| serde_json::from_str::<Value>(l).ok())
            .collect()
    }

    fn wait_audit_chain(&self, desc: &str, pred: impl Fn(&[Value]) -> bool) -> Vec<Value> {
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            let frames = self.read_audit_frames_best_effort();
            if pred(&frames) {
                return self.verify_audit_chain();
            }
            thread::sleep(Duration::from_millis(25));
        }
        let frames = self.verify_audit_chain();
        assert!(pred(&frames), "{desc}");
        frames
    }

    fn verify_audit_chain(&self) -> Vec<Value> {
        let out = self.run_nd7_sandbox(&["verify", &self.audit_session_id]);
        assert!(
            out.status.success(),
            "nd7 verify failed: stdout={} stderr={}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr),
        );
        let raw = fs::read_to_string(self.audit_log_path()).expect("read audit events.ndjson");
        raw.lines()
            .filter(|l| !l.trim().is_empty())
            .map(|l| serde_json::from_str::<Value>(l).expect("valid audit frame JSON"))
            .collect()
    }
}

impl Drop for EnvHarness {
    fn drop(&mut self) {
        let _ = self.nd7(&["server", "stop"]);
        let _ = fs::remove_dir_all(&self.run_dir);
        let _ = fs::remove_dir_all(&self.work_dir);
        let _ = fs::remove_dir_all(&self.protected_dir);
    }
}

#[cfg(target_os = "macos")]
#[test]
fn write_access_once_flow_concurrent_race_and_blake3_audit_verify() {
    let h = EnvHarness::start("once");
    let (_sid, bid) = h.create_shell_session("once-agent");
    let nd7_exec = nd7_exec_bin();
    let nd7 = aim_bin();
    let target = h.protected_dir.canonicalize().unwrap();
    let f_before = target.join("before.txt");
    let f_first = target.join("first.txt");
    let f_second = target.join("second.txt");

    // Baseline: nd7-exec inside the block CANNOT write to `protected_dir` (EPERM).
    let cmd_before = format!(
        "{} -c 'echo nope > {} 2>&1'; printf 'BASE_%s_%d\\n' RC $?",
        nd7_exec.display(),
        f_before.display(),
    );
    let cap = h.send_and_wait(bid, &cmd_before, "BASE_RC_");
    assert!(
        !cap.contains("BASE_RC_0"),
        "baseline write must fail: {cap}"
    );
    assert!(!f_before.exists());

    // Agent inside block submits a `write_access` (`once`) request via `nd7 api call`.
    let req_params = json!({
        "kind": { "type": "write_access", "path": target.to_str().unwrap() },
        "scope": { "type": "once" },
        "reason": "write one build artifact",
        "wait": false
    });
    let req_cmd = format!(
        "{} api call permission.request '{}' > {}/req1.json; printf 'REQ1_DONE_%s\\n' $?",
        nd7.display(),
        req_params,
        h.work_dir.display()
    );
    let cap = h.send_and_wait(bid, &req_cmd, "REQ1_DONE_0");
    assert!(cap.contains("REQ1_DONE_0"));
    let req1: PermissionRequestView =
        serde_json::from_str(&fs::read_to_string(h.work_dir.join("req1.json")).unwrap()).unwrap();
    assert_eq!(req1.status, PermissionStatus::Pending);
    assert_eq!(req1.block_id, bid);

    // Owner lists pending approvals via `nd7 approvals --json` and approves `--once`.
    let list = h.nd7_json(&["approvals", "--json"]);
    assert_eq!(list["requests"].as_array().unwrap().len(), 1);
    let approved = h.nd7_json(&[
        "approve",
        &req1.request_id.short(),
        "--once",
        "--note",
        "one shot ok",
        "--json",
    ]);
    assert_eq!(approved["status"], "approved");
    assert_eq!(approved["granted_scope"]["type"], "once");
    assert!(approved["grant_id"].as_str().is_some());

    // First nd7-exec succeeds writing `first.txt` and consumes the `once` grant.
    let cmd_first = format!(
        "{} -c 'echo allowed > {}'; printf 'FIRST_RC_%s\\n' $?",
        nd7_exec.display(),
        f_first.display()
    );
    h.send_and_wait(bid, &cmd_first, "FIRST_RC_0");
    assert_eq!(fs::read_to_string(&f_first).unwrap().trim(), "allowed");

    // Second nd7-exec fails with EPERM because the `once` grant was atomically unlinked.
    let cmd_second = format!(
        "{} -c 'echo blocked > {}' 2>{}/err2.txt; printf 'SECOND_%s_%d\\n' RC $?",
        nd7_exec.display(),
        f_second.display(),
        h.work_dir.display(),
    );
    let cap2 = h.send_and_wait(bid, &cmd_second, "SECOND_RC_");
    assert!(
        !cap2.contains("SECOND_RC_0"),
        "second write must be denied: {cap2}"
    );
    assert!(!f_second.exists());
    let err2 = fs::read_to_string(h.work_dir.join("err2.txt")).unwrap();
    assert!(
        err2.to_ascii_lowercase()
            .contains("operation not permitted"),
        "expected EPERM on second write, got: {err2}"
    );

    // --- Concurrent race test: 2 simultaneous nd7-exec processes racing for ONE `once` grant ---
    let mut owner = h.owner_client();
    let race_req: PermissionRequestView = owner
        .call(
            "permission.request",
            &PermissionRequestParams {
                block: Some(bid),
                kind: PermissionKind::WriteAccess {
                    path: target.to_string_lossy().into_owned(),
                },
                scope: PermissionScope::Once,
                reason: "concurrent race test".to_owned(),
                wait: false,
                timeout_seconds: None,
                wait_ms: None,
            },
        )
        .unwrap();
    let _: PermissionRequestView = owner
        .call(
            "permission.resolve",
            &PermissionResolveParams {
                request_id: race_req.request_id,
                decision: PermissionDecision::Approved,
                scope: Some(PermissionScope::Once),
                note: None,
                channel: Some(PermissionChannel::Cli),
            },
        )
        .unwrap();

    let race_a = target.join("race_a.txt");
    let race_b = target.join("race_b.txt");
    let race_cmd = format!(
        "({exec} -c 'echo A > {a}' 2>{w}/ra.err; echo $? > {w}/ra.rc) & \
         ({exec} -c 'echo B > {b}' 2>{w}/rb.err; echo $? > {w}/rb.rc) & \
         wait; printf 'RACE_DONE_%s\\n' OK",
        exec = nd7_exec.display(),
        a = race_a.display(),
        b = race_b.display(),
        w = h.work_dir.display(),
    );
    h.send_and_wait(bid, &race_cmd, "RACE_DONE_OK");

    let rc_a: i32 = fs::read_to_string(h.work_dir.join("ra.rc"))
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    let rc_b: i32 = fs::read_to_string(h.work_dir.join("rb.rc"))
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    let successes = usize::from(rc_a == 0) + usize::from(rc_b == 0);
    let files_created = usize::from(race_a.exists()) + usize::from(race_b.exists());
    assert_eq!(
        successes, 1,
        "strictly ONE racing nd7-exec must succeed (rc_a={rc_a}, rc_b={rc_b})"
    );
    assert_eq!(files_created, 1, "strictly ONE file may be created");
    let loser_err = if rc_a != 0 {
        fs::read_to_string(h.work_dir.join("ra.err")).unwrap()
    } else {
        fs::read_to_string(h.work_dir.join("rb.err")).unwrap()
    };
    assert!(
        loser_err
            .to_ascii_lowercase()
            .contains("operation not permitted"),
        "loser must get EPERM, got: {loser_err}"
    );

    // --- BLAKE3 audit log verification ---
    let frames = h.verify_audit_chain();
    assert!(
        frames.iter().any(|f| f["kind"] == "permission_request"),
        "missing permission_request audit frame"
    );
    assert!(
        frames
            .iter()
            .any(|f| f["kind"] == "permission_decision" && f["body"]["decision"] == "approved"),
        "missing permission_decision audit frame"
    );
    assert!(
        frames
            .iter()
            .any(|f| f["kind"] == "policy_change" && f["body"]["verb"] == "grant"),
        "missing policy_change audit frame"
    );
    assert!(
        frames.iter().any(|f| f["kind"] == "permission_consumed"
            && f["body"]["kind"] == "write_access"
            && f["body"]["command_argv"].is_array()),
        "missing permission_consumed audit frame with command_argv"
    );
}

#[test]
fn principal_separation_immutable_floor_denials_and_wait_resume() {
    let h = EnvHarness::start("sec");
    let (_sid, bid) = h.create_shell_session("sec-agent");
    let nd7 = aim_bin();

    // Subscribe to owner event stream BEFORE running floor-denial and wait-resume checks.
    let mut ev_client = h.owner_client();
    let _: SessionAttachResult = ev_client
        .call(
            "session.attach",
            &SessionAttachParams {
                session: None,
                all: true,
            },
        )
        .unwrap();
    ev_client
        .set_read_timeout(Some(Duration::from_millis(250)))
        .unwrap();

    // 1. Immutable floor denials: ~/.nd7 and ~/.claude/settings.json rejected immediately
    // with exit 5 and ZERO `permission.requested` events!
    for forbidden in ["~/.nd7", "~/.nd7/run/owner.sock", "~/.claude/settings.json"] {
        let params = json!({
            "kind": { "type": "write_access", "path": forbidden },
            "scope": { "type": "once" },
            "reason": "should be rejected by immutable floor",
            "wait": false
        });
        let cmd = format!(
            "{} api call permission.request '{}' >/dev/null 2>&1; printf 'FLOOR_RC_%s\\n' $?",
            nd7.display(),
            params
        );
        let cap = h.send_and_wait(bid, &cmd, "FLOOR_RC_5");
        assert!(
            cap.contains("FLOOR_RC_5"),
            "expected exit 5 for {forbidden}"
        );
    }

    // Drain events briefly and assert ZERO `permission.requested` events arrived.
    let mut seen_events = Vec::new();
    while let Ok(ev) = ev_client.read_event() {
        seen_events.push(ev);
    }
    assert!(
        !seen_events
            .iter()
            .any(|e| e.event == "permission.requested"),
        "immutable floor denials must emit zero permission.requested events: {seen_events:?}"
    );

    // 2. Create ONE legitimate pending request, verify exactly 1 `permission.requested` event.
    let target = h.protected_dir.canonicalize().unwrap();
    let req_params = json!({
        "kind": { "type": "write_access", "path": target.to_str().unwrap() },
        "scope": { "type": "session" },
        "reason": "principal separation and wait test",
        "wait": false
    });
    let req_cmd = format!(
        "{} api call permission.request '{}' > {}/req.json; printf 'REQ_OK_%s\\n' $?",
        nd7.display(),
        req_params,
        h.work_dir.display()
    );
    h.send_and_wait(bid, &req_cmd, "REQ_OK_0");
    let req: PermissionRequestView =
        serde_json::from_str(&fs::read_to_string(h.work_dir.join("req.json")).unwrap()).unwrap();

    // 3. Principal separation: block token MUST be denied (exit 5) on permission.list & permission.resolve!
    let list_cmd = format!(
        "{} approvals >/dev/null 2>&1; printf 'BLK_LIST_RC_%s\\n' $?",
        nd7.display()
    );
    h.send_and_wait(bid, &list_cmd, "BLK_LIST_RC_5");

    let resolve_params = json!({
        "request_id": req.request_id,
        "decision": "approved"
    });
    let resolve_cmd = format!(
        "{} api call permission.resolve '{}' >/dev/null 2>&1; printf 'BLK_RES_RC_%s\\n' $?",
        nd7.display(),
        resolve_params
    );
    h.send_and_wait(bid, &resolve_cmd, "BLK_RES_RC_5");

    // 4. `wait_for_permission` resume: re-attaching via `permission.wait` does NOT emit
    // a duplicate `permission.requested` event, and unblocks when owner resolves!
    let owner_sock = h.owner_sock();
    let req_id = req.request_id;
    let waiter = thread::spawn(move || {
        let mut c = ControlClient::connect(&owner_sock, None).unwrap();
        let v: PermissionRequestView = c
            .call(
                "permission.wait",
                &PermissionWaitParams {
                    request_id: req_id,
                    wait_ms: Some(5_000),
                },
            )
            .unwrap();
        v
    });
    thread::sleep(Duration::from_millis(120));

    // Owner denies via `nd7 deny <short-id> --note ...`.
    let denied = h.nd7_json(&["deny", &req_id.short(), "--note", "not approved", "--json"]);
    assert_eq!(denied["status"], "denied");

    let waited = waiter.join().unwrap();
    assert_eq!(waited.request_id, req_id);
    assert_eq!(waited.status, PermissionStatus::Denied);
    assert_eq!(waited.note.as_deref(), Some("not approved"));

    // Verify strictly ONE `permission.requested` event was ever emitted.
    let mut perm_req_count = 0usize;
    let mut perm_res_count = 0usize;
    while let Ok(ev) = ev_client.read_event() {
        if ev.event == "permission.requested" {
            perm_req_count += 1;
        } else if ev.event == "permission.resolved" {
            perm_res_count += 1;
        }
    }
    assert_eq!(
        perm_req_count, 1,
        "permission.wait must not emit duplicate permission.requested events"
    );
    assert_eq!(perm_res_count, 1);

    // Verify block's rejected permission.resolve was recorded in BLAKE3 audit log.
    h.wait_audit_chain(
        "expected audited permission_denied for block calling permission.resolve",
        |frames| {
            frames.iter().any(|f| {
                f["kind"] == "api_call"
                    && f["body"]["method"] == "permission.resolve"
                    && f["body"]["result_code"] == "permission_denied"
            })
        },
    );
}

#[cfg(target_os = "macos")]
#[test]
fn ttl_auto_revocation_grants_then_revokes_and_emits_expired() {
    let h = EnvHarness::start("ttl");
    let (_sid, bid) = h.create_shell_session("ttl-agent");
    let nd7_exec = nd7_exec_bin();
    let target = h.protected_dir.canonicalize().unwrap();
    let f_live = target.join("during_ttl.txt");
    let f_after = target.join("after_ttl.txt");

    let mut ev_client = h.owner_client();
    let _: SessionAttachResult = ev_client
        .call(
            "session.attach",
            &SessionAttachParams {
                session: None,
                all: true,
            },
        )
        .unwrap();
    ev_client
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();

    let mut owner = h.owner_client();
    let req: PermissionRequestView = owner
        .call(
            "permission.request",
            &PermissionRequestParams {
                block: Some(bid),
                kind: PermissionKind::WriteAccess {
                    path: target.to_string_lossy().into_owned(),
                },
                scope: PermissionScope::Session,
                reason: "short ttl write".to_owned(),
                wait: false,
                timeout_seconds: None,
                wait_ms: None,
            },
        )
        .unwrap();

    // Owner downgrades `session` -> `--ttl 2s` via `nd7 approve`.
    let approved = h.nd7_json(&[
        "approve",
        &req.request_id.to_string(),
        "--ttl",
        "2s",
        "--json",
    ]);
    assert_eq!(approved["status"], "approved");
    assert_eq!(approved["granted_scope"]["type"], "ttl");
    assert_eq!(approved["granted_scope"]["ttl_seconds"], 2);

    // Immediately writable via nd7-exec.
    let cmd_live = format!(
        "{} -c 'echo live > {}'; printf 'TTL_LIVE_%s\\n' $?",
        nd7_exec.display(),
        f_live.display()
    );
    h.send_and_wait(bid, &cmd_live, "TTL_LIVE_0");
    assert_eq!(fs::read_to_string(&f_live).unwrap().trim(), "live");

    // Wait for `permission.expired` event from background expiry task (~2s).
    let deadline = Instant::now() + Duration::from_secs(6);
    let mut saw_expired = false;
    while Instant::now() < deadline {
        if let Ok(ev) = ev_client.read_event()
            && ev.event == "permission.expired"
            && ev.payload["request_id"] == req.request_id.to_string()
        {
            saw_expired = true;
            break;
        }
    }
    assert!(
        saw_expired,
        "expected permission.expired event after 2s TTL"
    );

    // Subsequent write via nd7-exec MUST fail with EPERM!
    let cmd_after = format!(
        "{} -c 'echo late > {}' 2>{}/late.err; printf 'TTL_AFTER_%s_%d\\n' RC $?",
        nd7_exec.display(),
        f_after.display(),
        h.work_dir.display(),
    );
    let cap = h.send_and_wait(bid, &cmd_after, "TTL_AFTER_RC_");
    assert!(
        !cap.contains("TTL_AFTER_RC_0"),
        "write after TTL expiry must fail: {cap}"
    );
    assert!(!f_after.exists());
    let late_err = fs::read_to_string(h.work_dir.join("late.err")).unwrap();
    assert!(
        late_err
            .to_ascii_lowercase()
            .contains("operation not permitted"),
        "expected EPERM after TTL revocation, got: {late_err}"
    );

    let frames = h.verify_audit_chain();
    assert!(
        frames
            .iter()
            .any(|f| f["kind"] == "policy_change" && f["body"]["verb"] == "revoke"),
        "expected policy_change revoke audit frame on TTL expiry"
    );
}

#[test]
fn approve_only_delegate_token_allowlist_and_denials() {
    let h = EnvHarness::start("del");
    let (_sid, bid) = h.create_shell_session("del-agent");
    let mut owner = h.owner_client();

    let issued: PermissionIssueDelegateTokenResult = owner
        .call(
            "permission.issue_delegate_token",
            &PermissionIssueDelegateTokenParams {
                label: Some("notifier".to_owned()),
                ttl_seconds: Some(300),
            },
        )
        .unwrap();

    // Create a pending request for the delegate to list & resolve.
    let req: PermissionRequestView = owner
        .call(
            "permission.request",
            &PermissionRequestParams {
                block: Some(bid),
                kind: PermissionKind::OpenUrl {
                    url: "https://example.com/docs".to_owned(),
                },
                scope: PermissionScope::Once,
                reason: "open docs".to_owned(),
                wait: false,
                timeout_seconds: None,
                wait_ms: None,
            },
        )
        .unwrap();

    // Connect to aimd.sock using the scoped delegate token.
    let mut delegate = ControlClient::connect(&h.block_sock(), Some(issued.token.clone())).unwrap();
    let whoami: ServerWhoamiResult = delegate.call("server.whoami", &EmptyParams {}).unwrap();
    assert_eq!(
        whoami.principal,
        PrincipalInfo::ApproveDelegate {
            delegate_id: issued.delegate_id
        }
    );

    // Delegate CAN call `permission.list` and `permission.resolve`.
    let listed: PermissionListResult = delegate
        .call(
            "permission.list",
            &PermissionListParams {
                status_filter: Some(PermissionListFilter::Pending),
                limit: None,
            },
        )
        .unwrap();
    assert_eq!(listed.requests.len(), 1);
    assert_eq!(listed.requests[0].request_id, req.request_id);

    let resolved: PermissionRequestView = delegate
        .call(
            "permission.resolve",
            &PermissionResolveParams {
                request_id: req.request_id,
                decision: PermissionDecision::Approved,
                scope: None,
                note: Some("approved by delegate".to_owned()),
                channel: Some(PermissionChannel::MacosNotification),
            },
        )
        .unwrap();
    assert_eq!(resolved.status, PermissionStatus::Approved);
    assert_eq!(
        resolved.approver.as_deref(),
        Some(issued.delegate_id.to_string().as_str())
    );

    let is_perm_denied = |err: &ClientError| {
        matches!(err, ClientError::PermissionDenied(_))
            || matches!(err, ClientError::Rpc(e) if e.code == ErrorCode::PermissionDenied)
    };

    // Delegate MUST be denied (PermissionDenied) on block.input, block.capture,
    // session.new_split, and server.stop!
    let deny_input = delegate
        .call::<_, BlockInputResult>(
            "block.input",
            &BlockInputParams {
                block: bid,
                parts: vec![InputPart::Paste {
                    text: "evil".to_owned(),
                }],
            },
        )
        .unwrap_err();
    assert!(
        is_perm_denied(&deny_input),
        "expected PermissionDenied, got {deny_input:?}"
    );

    let deny_capture = delegate
        .call::<_, BlockCaptureResult>(
            "block.capture",
            &BlockCaptureParams {
                block: bid,
                format: Default::default(),
                trim: false,
                unwrap: false,
            },
        )
        .unwrap_err();
    assert!(
        is_perm_denied(&deny_capture),
        "expected PermissionDenied, got {deny_capture:?}"
    );

    let deny_split = delegate
        .call::<_, SessionNewSplitResult>(
            "session.new_split",
            &SessionNewSplitParams {
                block: bid,
                direction: SplitSide::Right,
                ratio: None,
                label: None,
                argv: None,
                cwd: None,
                cols: None,
                rows: None,
                focus: false,
                no_sandbox: false,
                sandbox_policy: None,
                env: Default::default(),
            },
        )
        .unwrap_err();
    assert!(
        is_perm_denied(&deny_split),
        "expected PermissionDenied, got {deny_split:?}"
    );

    let deny_stop = delegate
        .call::<_, ServerStopResult>("server.stop", &EmptyParams {})
        .unwrap_err();
    assert!(
        is_perm_denied(&deny_stop),
        "expected PermissionDenied, got {deny_stop:?}"
    );

    // Also verify CLI exit code 5 when using delegate token via ND7_TOKEN on `aim capture`.
    let cli_denied = Command::new(aim_bin())
        .args(["capture", "-b", &bid.to_string()])
        .env("ND7_RUN_DIR", &h.run_dir)
        .env("ND7_SERVER", h.block_sock())
        .env("ND7_TOKEN", &issued.token)
        .env("ND7_NO_AUTOSTART", "1")
        .output()
        .unwrap();
    assert_eq!(cli_denied.status.code(), Some(5));
}

#[test]
fn mcp_stdio_end_to_end_and_once_block_access_grant() {
    let h = EnvHarness::start("mcp");
    let (_sid_a, block_a) = h.create_shell_session("mcp-caller");
    let (_sid_b, block_b) = h.create_shell_session("mcp-target");

    // Put a unique secret marker in block_b so we can verify block_a's one-shot capture.
    h.send_and_wait(
        block_b,
        "printf 'SECRET_TARGET_%s\\n' 777",
        "SECRET_TARGET_777",
    );

    // Baseline: block_a CANNOT capture block_b (exit 5).
    let aim = aim_bin();
    let nd7 = nd7_bin();
    let base_cap_cmd = format!(
        "{} capture -b {} >/dev/null 2>&1; printf 'BASE_CAP_RC_%s\\n' $?",
        aim.display(),
        block_b
    );
    h.send_and_wait(block_a, &base_cap_cmd, "BASE_CAP_RC_5");

    // Spawn `nd7 mcp` INSIDE block_a via a FIFO so we can interact with its real
    // stdio JSON-RPC stream while it holds block_a's verified descendant PID + ND7_TOKEN!
    let in_fifo = h.work_dir.join("mcp.in");
    let out_file = h.work_dir.join("mcp.out");
    let status = Command::new("/usr/bin/mkfifo")
        .arg(&in_fifo)
        .status()
        .unwrap();
    assert!(status.success());

    // Start `nd7 mcp` inside block_a reading from a background cat/fd kept open via tail -f.
    let start_mcp = format!(
        "ND7_MCP_POLL_MS=100 {} mcp < {} > {} & printf 'MCP_STARTED_%s\\n' OK",
        nd7.display(),
        in_fifo.display(),
        out_file.display()
    );
    h.send_cmd(block_a, &start_mcp);

    // Open FIFO writer from test process (unblocks the shell's `< mcp.in` open).
    let mut fifo_w = fs::OpenOptions::new().write(true).open(&in_fifo).unwrap();
    h.wait_capture_contains(block_a, "MCP_STARTED_OK");

    // Helper to wait for the Nth JSON line in `out_file`.
    let read_line_idx = |idx: usize| -> Value {
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            if let Ok(f) = fs::File::open(&out_file) {
                let lines: Vec<String> = BufReader::new(f)
                    .lines()
                    .map_while(Result::ok)
                    .filter(|l| !l.trim().is_empty())
                    .collect();
                if let Some(line) = lines.get(idx) {
                    return serde_json::from_str(line).expect("valid MCP JSON line");
                }
            }
            thread::sleep(Duration::from_millis(30));
        }
        let dump = fs::read_to_string(&out_file).unwrap_or_default();
        panic!("timed out waiting for MCP output line {idx}; current output:\n{dump}");
    };

    // 1. initialize + notifications/initialized + tools/list + my_permissions
    writeln!(
        fifo_w,
        "{}",
        json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}})
    )
    .unwrap();
    writeln!(
        fifo_w,
        "{}",
        json!({"jsonrpc":"2.0","method":"notifications/initialized"})
    )
    .unwrap();
    writeln!(
        fifo_w,
        "{}",
        json!({"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}})
    )
    .unwrap();
    writeln!(
        fifo_w,
        "{}",
        json!({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"my_permissions","arguments":{}}})
    )
    .unwrap();
    fifo_w.flush().unwrap();

    let r1 = read_line_idx(0);
    assert_eq!(r1["id"], 1);
    assert_eq!(r1["result"]["serverInfo"]["name"], "nd7");

    let r2 = read_line_idx(1);
    assert_eq!(r2["id"], 2);
    assert_eq!(r2["result"]["tools"].as_array().unwrap().len(), 5);

    let r3 = read_line_idx(2);
    assert_eq!(r3["id"], 3);
    assert_eq!(r3["result"]["isError"], false);
    let my_perms: Value =
        serde_json::from_str(r3["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(my_perms["block_id"], block_a.to_string());

    // 2. Call `request_block_access` (scope `once`, `["read"]`) with progressToken!
    writeln!(
        fifo_w,
        "{}",
        json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {
                "name": "request_block_access",
                "arguments": {
                    "target_block": block_b,
                    "capabilities": ["read"],
                    "reason": "inspect sibling output once",
                    "scope": "once"
                },
                "_meta": { "progressToken": "tok-4" }
            }
        })
    )
    .unwrap();
    fifo_w.flush().unwrap();

    // Poll `nd7 approvals --json` until the pending request shows up, then approve via CLI!
    let deadline = Instant::now() + Duration::from_secs(5);
    let req_id: PermissionRequestId = loop {
        let list = h.nd7_json(&["approvals", "--json"]);
        let arr = list["requests"].as_array().unwrap();
        if let Some(first) = arr.first() {
            break first["request_id"].as_str().unwrap().parse().unwrap();
        }
        assert!(
            Instant::now() < deadline,
            "MCP request never appeared in approvals"
        );
        thread::sleep(Duration::from_millis(30));
    };

    // Wait briefly so at least one MCP progress notification is emitted (poll slice is 100ms).
    thread::sleep(Duration::from_millis(160));
    let approved = h.nd7_json(&["approve", &req_id.short(), "--once", "--json"]);
    assert_eq!(approved["status"], "approved");

    // Wait for JSON-RPC response id=4 (skipping any `notifications/progress` lines before it).
    let resp4 = {
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut found = None;
        let mut saw_progress = false;
        while Instant::now() < deadline {
            if let Ok(raw) = fs::read_to_string(&out_file) {
                for line in raw.lines().filter(|l| !l.trim().is_empty()) {
                    if let Ok(v) = serde_json::from_str::<Value>(line) {
                        if v.get("method").and_then(Value::as_str) == Some("notifications/progress")
                        {
                            saw_progress = true;
                        }
                        if v.get("id") == Some(&json!(4)) {
                            found = Some(v);
                            break;
                        }
                    }
                }
            }
            if found.is_some() {
                break;
            }
            thread::sleep(Duration::from_millis(30));
        }
        assert!(
            saw_progress,
            "expected MCP notifications/progress keepalive"
        );
        found.expect("MCP tools/call id=4 response")
    };
    assert_eq!(resp4["result"]["isError"], false);
    assert!(
        resp4["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .contains("approved")
    );

    // Close MCP stdin so `nd7 mcp` exits cleanly.
    drop(fifo_w);

    // 3. First `aim capture -b block_b` from inside block_a SUCCEEDS and sees SECRET_TARGET_777!
    let cap1_cmd = format!(
        "{} capture -b {} > {}/cap1.txt; printf 'CAP1_RC_%s\\n' $?",
        aim.display(),
        block_b,
        h.work_dir.display()
    );
    h.send_and_wait(block_a, &cap1_cmd, "CAP1_RC_0");
    let cap1 = fs::read_to_string(h.work_dir.join("cap1.txt")).unwrap();
    assert!(cap1.contains("SECRET_TARGET_777"), "cap1: {cap1}");

    // 4. Second `aim capture -b block_b` from inside block_a FAILS with exit 5 (once consumed)!
    let cap2_cmd = format!(
        "{} capture -b {} >/dev/null 2>&1; printf 'CAP2_RC_%s\\n' $?",
        aim.display(),
        block_b
    );
    h.send_and_wait(block_a, &cap2_cmd, "CAP2_RC_5");

    // 5. Audit log verifies cleanly and contains `permission_consumed` for `block_access`.
    h.wait_audit_chain(
        "expected permission_consumed audit frame for once block_access",
        |frames| {
            frames
                .iter()
                .any(|f| f["kind"] == "permission_consumed" && f["body"]["kind"] == "block_access")
        },
    );
}
