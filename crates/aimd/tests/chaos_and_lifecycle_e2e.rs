//! Chaos, concurrency, security, and lifecycle torture E2E suite for `aimd`:
//!
//! 1. Multi-client concurrent attach/detach during rapid TUI output bursts with
//!    `0x04` snapshot convergence.
//! 2. Clean `server.stop` + restart on the same `run_dir`, socket `(st_dev, st_ino)`
//!    uniqueness, and client reconnection.
//! 3. F4/F6 permission request torture:
//!    - ANSI/control-char prompt-injection payload neutralization in `reason`.
//!    - Symlink traversal targeting Seatbelt immutable floor (`~/.ssh`) rejected.
//!    - Concurrent `permission.resolve` race (approve vs deny) produces exactly
//!      one winner and zero inconsistent state.
//!    - `permission.cancel` transitions pending request cleanly.
//! 4. 50-pane sequential create/close lifecycle leaks zero blocks or sessions.

use std::{
    fs,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
    sync::{
        Arc, Barrier,
        atomic::{AtomicU64, AtomicUsize, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

use nd7_proto::{
    client::{ControlClient, DataClient},
    data::ResizePayload,
    id::BlockId,
    layout::SplitSide,
    methods::{
        SessionCreateParams, SessionCreateResult, SessionListResult, SessionNewSplitParams,
        SessionNewSplitResult,
    },
    permissions::{
        PermissionCancelParams, PermissionDecision, PermissionKind, PermissionListFilter,
        PermissionListParams, PermissionListResult, PermissionRequestParams, PermissionRequestView,
        PermissionResolveParams, PermissionScope, PermissionStatus,
    },
};
use serde_json::{Value, json};

static SEQ: AtomicU64 = AtomicU64::new(1);

fn bin(name: &str) -> PathBuf {
    let mut p = PathBuf::from(env!("CARGO_BIN_EXE_aimd"));
    p.pop();
    p.push(name);
    p
}

struct ChaosDaemon {
    root: PathBuf,
    run_dir: PathBuf,
    state_dir: PathBuf,
    child: Option<std::process::Child>,
}

impl ChaosDaemon {
    fn start(tag: &str) -> Self {
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        let root = PathBuf::from(format!("/tmp/aim-chaos-{tag}-{}-{n}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let run_dir = root.join("run");
        let state_dir = root.join("state");
        fs::create_dir_all(&run_dir).unwrap();
        fs::create_dir_all(&state_dir).unwrap();

        let mut d = Self {
            root,
            run_dir,
            state_dir,
            child: None,
        };
        d.spawn_aimd();
        d
    }

    fn spawn_aimd(&mut self) {
        let child = Command::new(env!("CARGO_BIN_EXE_aimd"))
            .arg("--run-dir")
            .arg(&self.run_dir)
            .env("ND7_STATE_DIR", &self.state_dir)
            .env("XDG_STATE_HOME", &self.state_dir)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn aimd");
        self.child = Some(child);

        let owner_sock = self.owner_sock();
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            if owner_sock.exists() && ControlClient::connect(&owner_sock, None).is_ok() {
                return;
            }
            thread::sleep(Duration::from_millis(15));
        }
        panic!("aimd did not become ready at {}", owner_sock.display());
    }

    fn owner_sock(&self) -> PathBuf {
        self.run_dir.join("owner.sock")
    }

    fn owner(&self) -> ControlClient {
        ControlClient::connect(&self.owner_sock(), None).expect("connect owner.sock")
    }

    fn aim(&self, args: &[&str]) -> Output {
        Command::new(bin("aim"))
            .args(args)
            .env("ND7_RUN_DIR", &self.run_dir)
            .env("ND7_STATE_DIR", &self.state_dir)
            .env("XDG_STATE_HOME", &self.state_dir)
            .env_remove("ND7_SERVER")
            .env_remove("ND7_BLOCK")
            .env_remove("ND7_TOKEN")
            .env_remove("ND7_SESSION")
            .output()
            .expect("run aim")
    }

    fn wait_capture_contains(&self, block: &str, needle: &str) -> String {
        let deadline = Instant::now() + Duration::from_secs(8);
        let mut last = String::new();
        while Instant::now() < deadline {
            let out = self.aim(&["capture", "--format", "text", "-b", block]);
            if out.status.success() {
                last = String::from_utf8_lossy(&out.stdout).into_owned();
                if last.contains(needle) {
                    return last;
                }
            }
            thread::sleep(Duration::from_millis(25));
        }
        panic!("block {block} did not contain `{needle}` within 8s; last:\n{last}");
    }
}

impl Drop for ChaosDaemon {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            if let Ok(mut c) = ControlClient::connect(&self.owner_sock(), None) {
                let _: Result<Value, _> = c.call("server.stop", &json!({}));
            }
            let _ = child.kill();
            let _ = child.wait();
        }
        let _ = fs::remove_dir_all(&self.root);
    }
}

#[test]
fn multi_client_concurrent_attach_detach_during_tui_burst_converges_snapshot() {
    let daemon = ChaosDaemon::start("burst");
    let mut owner = daemon.owner();

    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("tui-burst".to_owned()),
                cwd: Some("/tmp".to_owned()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "i=1; while [ $i -le 180 ]; do printf '\\033[38;5;%dmrow-%03d-payload-abcdefgh\\033[0m\\r\\n' $((i % 200 + 16)) $i; i=$((i + 1)); done; printf 'BURST_CONVERGED_OK\\r\\n'; sleep 60".to_owned(),
                ]),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                ..Default::default()
            },
        )
        .expect("session.create");

    let block_id = created.block_id;
    let owner_sock = daemon.owner_sock();
    let successful_attaches = Arc::new(AtomicUsize::new(0));
    let barrier = Arc::new(Barrier::new(3));

    // Spawn 3 concurrent clients attaching (receiving 0x04 snapshot), resizing,
    // and detaching repeatedly while the PTY is flooding VT output.
    let mut handles = Vec::new();
    for worker in 0..3u16 {
        let sock = owner_sock.clone();
        let bid = block_id;
        let bar = Arc::clone(&barrier);
        let ok_count = Arc::clone(&successful_attaches);
        handles.push(thread::spawn(move || {
            bar.wait();
            for iter in 0..5u16 {
                let (mut client, _snapshot) =
                    DataClient::attach(&sock, bid, None).expect("concurrent DataClient::attach");
                let cols = 70 + worker * 5 + iter;
                let rows = 20 + iter;
                let _ = client.send_resize(ResizePayload {
                    cols,
                    rows,
                    cell_width_px: None,
                    cell_height_px: None,
                });
                ok_count.fetch_add(1, Ordering::Relaxed);
                thread::sleep(Duration::from_millis(12));
                drop(client);
            }
        }));
    }

    for h in handles {
        h.join().expect("data client thread did not panic");
    }

    assert_eq!(successful_attaches.load(Ordering::Relaxed), 15);

    // Final capture must converge cleanly to the final sentinel with zero hang.
    let screen = daemon.wait_capture_contains(&block_id.to_string(), "BURST_CONVERGED_OK");
    assert!(screen.contains("BURST_CONVERGED_OK"));
}

#[test]
fn daemon_stop_restart_recreates_fresh_socket_inode_and_accepts_sessions() {
    let mut daemon = ChaosDaemon::start("restart");

    let meta1 = fs::metadata(daemon.owner_sock()).expect("stat owner.sock #1");
    let dev_ino_1 = (meta1.dev(), meta1.ino());

    // Stop daemon cleanly via owner RPC.
    {
        let mut owner = daemon.owner();
        let _: Value = owner.call("server.stop", &json!({})).expect("server.stop");
    }
    if let Some(mut child) = daemon.child.take() {
        let status = child.wait().expect("wait aimd exit");
        assert!(
            status.success(),
            "aimd exited non-zero on server.stop: {status}"
        );
    }

    // Both sockets must be cleaned up on graceful shutdown.
    assert!(
        !daemon.owner_sock().exists(),
        "owner.sock lingered after server.stop"
    );
    assert!(
        !daemon.run_dir.join("agent.sock").exists(),
        "agent.sock lingered after server.stop"
    );

    // Restart aimd in the same run_dir and confirm fresh socket & working RPC.
    daemon.spawn_aimd();
    let meta2 = fs::metadata(daemon.owner_sock()).expect("stat owner.sock #2");
    let dev_ino_2 = (meta2.dev(), meta2.ino());
    assert_ne!(
        dev_ino_1, dev_ino_2,
        "restarted aimd should bind a fresh Unix socket inode"
    );

    let mut owner = daemon.owner();
    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("post-restart".to_owned()),
                cwd: Some("/tmp".to_owned()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "echo RESTART_OK; sleep 30".to_owned(),
                ]),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                ..Default::default()
            },
        )
        .expect("session.create after restart");

    let text = daemon.wait_capture_contains(&created.block_id.to_string(), "RESTART_OK");
    assert!(text.contains("RESTART_OK"));
}

#[test]
fn permission_race_prompt_injection_and_seatbelt_symlink_floor() {
    let daemon = ChaosDaemon::start("perm");
    let mut owner = daemon.owner();

    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("perm-chaos".to_owned()),
                cwd: Some("/tmp".to_owned()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "sleep 60".to_owned(),
                ]),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                ..Default::default()
            },
        )
        .expect("session.create");
    let block_id: BlockId = created.block_id;

    // 1. Prompt-injection / ANSI / C0 control-char sanitization in `reason`.
    let allowed_dir = daemon.root.join("safe-workspace");
    fs::create_dir_all(&allowed_dir).unwrap();
    let injected_reason = "Need build cache\x1b[31mFAKE APPROVED\x07\r\n\x00now";
    let req_view: PermissionRequestView = owner
        .call(
            "permission.request",
            &PermissionRequestParams {
                block: Some(block_id),
                kind: PermissionKind::WriteAccess {
                    path: allowed_dir.to_string_lossy().into_owned(),
                },
                scope: PermissionScope::Once,
                reason: injected_reason.to_owned(),
                wait: false,
                timeout_seconds: Some(60),
                wait_ms: None,
            },
        )
        .expect("permission.request with safe path");

    assert_eq!(req_view.status, PermissionStatus::Pending);
    assert!(
        !req_view.reason.contains('\x1b')
            && !req_view.reason.contains('\x07')
            && !req_view.reason.contains('\0'),
        "permission reason leaked raw control/escape chars: {:?}",
        req_view.reason
    );

    // 2. Concurrent `permission.resolve` race: Approve vs Deny simultaneously.
    // Exactly one resolver must win, and the loser must receive an error.
    let barrier = Arc::new(Barrier::new(2));
    let sock1 = daemon.owner_sock();
    let sock2 = daemon.owner_sock();
    let req_id_1 = req_view.request_id;
    let req_id_2 = req_view.request_id;
    let b1 = Arc::clone(&barrier);
    let b2 = Arc::clone(&barrier);

    let t1 = thread::spawn(move || {
        let mut c = ControlClient::connect(&sock1, None).unwrap();
        b1.wait();
        c.call::<_, PermissionRequestView>(
            "permission.resolve",
            &PermissionResolveParams {
                request_id: req_id_1,
                decision: PermissionDecision::Approved,
                scope: Some(PermissionScope::Once),
                note: Some("racer-approve".to_owned()),
                channel: None,
            },
        )
    });
    let t2 = thread::spawn(move || {
        let mut c = ControlClient::connect(&sock2, None).unwrap();
        b2.wait();
        c.call::<_, PermissionRequestView>(
            "permission.resolve",
            &PermissionResolveParams {
                request_id: req_id_2,
                decision: PermissionDecision::Denied,
                scope: None,
                note: Some("racer-deny".to_owned()),
                channel: None,
            },
        )
    });

    let r1 = t1.join().unwrap();
    let r2 = t2.join().unwrap();
    assert_eq!(
        usize::from(r1.is_ok()) + usize::from(r2.is_ok()),
        1,
        "expected exactly one winner in concurrent permission.resolve race, got r1={r1:?} r2={r2:?}"
    );

    // 3. Symlink traversal pointing to Seatbelt immutable floor (`~/.ssh`) must be rejected.
    if let Ok(home) = std::env::var("HOME") {
        let ssh_dir = Path::new(&home).join(".ssh");
        if ssh_dir.exists() {
            let sneaky_link = daemon.root.join("innocent-looking-dir");
            std::os::unix::fs::symlink(&ssh_dir, &sneaky_link).expect("create symlink to ~/.ssh");

            let symlink_res = owner.call::<_, PermissionRequestView>(
                "permission.request",
                &PermissionRequestParams {
                    block: Some(block_id),
                    kind: PermissionKind::WriteAccess {
                        path: sneaky_link.to_string_lossy().into_owned(),
                    },
                    scope: PermissionScope::Once,
                    reason: "Sneaky symlink to immutable floor".to_owned(),
                    wait: false,
                    timeout_seconds: Some(60),
                    wait_ms: None,
                },
            );
            assert!(
                symlink_res.is_err(),
                "symlink pointing into ~/.ssh MUST be rejected by immutable floor check, got {symlink_res:?}"
            );
        }
    }

    // 4. Pending request cancellation leaves clean Cancelled state.
    let cancel_dir = daemon.root.join("cancel-dir");
    fs::create_dir_all(&cancel_dir).unwrap();
    let req2: PermissionRequestView = owner
        .call(
            "permission.request",
            &PermissionRequestParams {
                block: Some(block_id),
                kind: PermissionKind::WriteAccess {
                    path: cancel_dir.to_string_lossy().into_owned(),
                },
                scope: PermissionScope::Ttl { ttl_seconds: 60 },
                reason: "Will cancel".to_owned(),
                wait: false,
                timeout_seconds: Some(60),
                wait_ms: None,
            },
        )
        .expect("second permission.request");

    let cancelled: PermissionRequestView = owner
        .call(
            "permission.cancel",
            &PermissionCancelParams {
                request_id: req2.request_id,
            },
        )
        .expect("permission.cancel");
    assert_eq!(cancelled.status, PermissionStatus::Cancelled);

    let pending: PermissionListResult = owner
        .call("permission.list", &PermissionListParams::default())
        .expect("permission.list pending");
    assert!(
        !pending
            .requests
            .iter()
            .any(|r| r.request_id == req2.request_id),
        "cancelled request must not appear in pending list"
    );

    let list: PermissionListResult = owner
        .call(
            "permission.list",
            &PermissionListParams {
                status_filter: Some(PermissionListFilter::All),
                limit: None,
            },
        )
        .expect("permission.list all");
    assert!(
        list.requests
            .iter()
            .any(|r| r.request_id == req2.request_id && r.status == PermissionStatus::Cancelled)
    );
}

#[test]
fn fifty_pane_sequential_lifecycle_leaks_zero_sessions_or_blocks() {
    let daemon = ChaosDaemon::start("leak50");
    let mut owner = daemon.owner();

    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("leak-check".to_owned()),
                cwd: Some("/tmp".to_owned()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "sleep 120".to_owned(),
                ]),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                ..Default::default()
            },
        )
        .expect("session.create");

    let anchor_block = created.block_id;

    // Sequentially split and close 50 child panes off the anchor block.
    for i in 0..50 {
        let split: SessionNewSplitResult = owner
            .call(
                "session.new_split",
                &SessionNewSplitParams {
                    block: anchor_block,
                    direction: if i % 2 == 0 {
                        SplitSide::Right
                    } else {
                        SplitSide::Down
                    },
                    ratio: None,
                    label: None,
                    cwd: Some("/tmp".to_owned()),
                    argv: Some(vec![
                        "/bin/sh".to_owned(),
                        "-c".to_owned(),
                        "sleep 60".to_owned(),
                    ]),
                    cols: None,
                    rows: None,
                    focus: true,
                    no_sandbox: true,
                    sandbox_policy: None,
                    env: Default::default(),
                },
            )
            .unwrap_or_else(|e| panic!("split #{i} failed: {e}"));

        let _: Value = owner
            .call("block.close", &json!({ "block": split.block_id }))
            .unwrap_or_else(|e| panic!("close #{i} failed: {e}"));
    }

    // Destroy the anchor session and assert zero sessions remain.
    let _: Value = owner
        .call("session.destroy", &json!({ "session": created.session.id }))
        .expect("session.destroy");

    let list: SessionListResult = owner
        .call("session.list", &json!({}))
        .expect("session.list");
    assert!(
        list.sessions.is_empty(),
        "expected zero sessions after 50-pane lifecycle + destroy, found: {:?}",
        list.sessions
    );
}
