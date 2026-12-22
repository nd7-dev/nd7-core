//! End-to-end tests driving the real `aim` CLI binary against a real `aimd`
//! daemon over a short temporary Unix socket directory (covering F1, F2, F3).

#[cfg(target_os = "macos")]
use std::os::unix::fs::PermissionsExt;
use std::{
    fs,
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
    sync::atomic::{AtomicU64, Ordering},
    thread,
    time::{Duration, Instant},
};

use serde_json::Value;

const AIMD: &str = env!("CARGO_BIN_EXE_aimd");
static TEST_SEQ: AtomicU64 = AtomicU64::new(0);

fn aim_bin() -> PathBuf {
    let sibling = Path::new(AIMD).with_file_name("aim");
    assert!(
        sibling.is_file(),
        "expected `aim` binary next to `aimd` at {} (build with `cargo build --bin aim` or `cargo test --workspace`)",
        sibling.display()
    );
    sibling
}

fn nd7_bin() -> PathBuf {
    let sibling = Path::new(AIMD).with_file_name("nd7");
    assert!(
        sibling.is_file(),
        "expected `nd7` binary next to `aimd` at {} (build with `cargo build --bin nd7` or `cargo test --workspace`)",
        sibling.display()
    );
    sibling
}

struct TestEnv {
    run_dir: PathBuf,
}

impl TestEnv {
    fn new(tag: &str) -> Self {
        let n = TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp_root = if cfg!(target_os = "macos") {
            "/private/tmp"
        } else {
            "/tmp"
        };
        let run_dir = PathBuf::from(format!("{tmp_root}/nd7c-{tag}-{}-{n}", std::process::id()));
        let _ = fs::remove_dir_all(&run_dir);
        Self { run_dir }
    }

    fn nd7(&self, args: &[&str]) -> Command {
        let mut cmd = Command::new(aim_bin());
        cmd.args(args)
            .env("ND7_RUN_DIR", &self.run_dir)
            .env("ND7_STATE_DIR", self.run_dir.join("state"))
            .env("AIMD_BIN", AIMD)
            .env_remove("ND7_BLOCK")
            .env_remove("ND7_TOKEN")
            .env_remove("ND7_SERVER")
            .env_remove("ND7_NO_AUTOSTART");
        cmd
    }

    fn run(&self, args: &[&str]) -> Output {
        self.nd7(args).output().expect("run nd7")
    }

    fn stop_server(&self) {
        let _ = self.run(&["server", "stop"]);
    }
}

impl Drop for TestEnv {
    fn drop(&mut self) {
        self.stop_server();
        let _ = fs::remove_dir_all(&self.run_dir);
    }
}

fn stdout(out: &Output) -> String {
    String::from_utf8_lossy(&out.stdout).into_owned()
}

fn stderr(out: &Output) -> String {
    String::from_utf8_lossy(&out.stderr).into_owned()
}

#[test]
fn cli_server_lifecycle_autostart_api_and_exit_code_4() {
    let env = TestEnv::new("srv");

    // Server not running -> status and stop exit 4.
    let status = env.run(&["server", "status"]);
    assert_eq!(status.status.code(), Some(4), "stderr: {}", stderr(&status));
    let stop = env.run(&["server", "stop"]);
    assert_eq!(stop.status.code(), Some(4), "stderr: {}", stderr(&stop));

    // `aim api list --json` autostarts aimd and returns all methods with schemas.
    let api_list = env.run(&["api", "list", "--json"]);
    assert!(api_list.status.success(), "stderr: {}", stderr(&api_list));
    let parsed: Value = serde_json::from_str(&stdout(&api_list)).unwrap();
    let methods = parsed["methods"].as_array().unwrap();
    assert!(methods.len() >= 20);
    assert!(methods.iter().any(|m| m["name"] == "help.all"));
    assert!(methods.iter().any(|m| m["name"] == "block.input"));
    assert!(methods[0]["params_schema"].is_object());
    assert!(methods[0]["result_schema"].is_object());

    // `nd7 api describe` works and exits 3 on unknown method.
    let desc = env.run(&["api", "describe", "session.create", "--json"]);
    assert!(desc.status.success(), "stderr: {}", stderr(&desc));
    let desc_val: Value = serde_json::from_str(&stdout(&desc)).unwrap();
    assert_eq!(desc_val["name"], "session.create");
    let missing = env.run(&["api", "describe", "no.such.method"]);
    assert_eq!(missing.status.code(), Some(3));

    // `nd7 api call server.version` works.
    let ver = env.run(&["api", "call", "server.version"]);
    assert!(ver.status.success(), "stderr: {}", stderr(&ver));
    let ver_val: Value = serde_json::from_str(&stdout(&ver)).unwrap();
    assert_eq!(ver_val["protocol_version"], 1);

    // `nd7 server status --json` succeeds.
    let st = env.run(&["server", "status", "--json"]);
    assert!(st.status.success(), "stderr: {}", stderr(&st));
    let st_val: Value = serde_json::from_str(&stdout(&st)).unwrap();
    assert_eq!(st_val["running"], true);

    // `nd7 server stop` cleanly removes both sockets and subsequent status exits 4.
    let stop = env.run(&["server", "stop"]);
    assert!(stop.status.success(), "stderr: {}", stderr(&stop));
    assert!(!env.run_dir.join("owner.sock").exists());
    assert!(!env.run_dir.join("aimd.sock").exists());
    assert_eq!(env.run(&["server", "status"]).status.code(), Some(4));
}

#[test]
fn cli_server_restart_snapshot_and_discard() {
    let env = TestEnv::new("rst");

    // Create a session so we can verify persistence across `aim server restart`.
    let created = env.run(&[
        "new",
        "persist-cli",
        "--json",
        "--",
        "/bin/sh",
        "-c",
        "printf 'CLI_RESTART_MARKER\\n'; sleep 30",
    ]);
    assert!(created.status.success(), "stderr: {}", stderr(&created));
    let created_val: Value = serde_json::from_str(&stdout(&created)).unwrap();
    let sess_id = created_val["session"]["id"].as_str().unwrap().to_owned();
    let block_id = created_val["block_id"].as_str().unwrap().to_owned();

    // Wait for output to land in the block.
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let cap = env.run(&["capture", "-b", &block_id, "--format", "text"]);
        if cap.status.success() && stdout(&cap).contains("CLI_RESTART_MARKER") {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "CLI_RESTART_MARKER never appeared in capture"
        );
        thread::sleep(Duration::from_millis(30));
    }

    // `aim server snapshot --json` writes a snapshot and reports counts.
    let snap = env.run(&["server", "snapshot", "--json"]);
    assert!(snap.status.success(), "stderr: {}", stderr(&snap));
    let snap_val: Value = serde_json::from_str(&stdout(&snap)).unwrap();
    assert_eq!(snap_val["sessions"], 1);
    assert_eq!(snap_val["blocks"], 1);
    assert!(snap_val["vt_bytes"].as_u64().unwrap_or(0) > 0);

    // Record original daemon PID.
    let st1: Value =
        serde_json::from_str(&stdout(&env.run(&["server", "status", "--json"]))).unwrap();
    let pid1 = st1["pid"].as_u64().unwrap();

    // `aim server restart --json` stops & starts a fresh daemon preserving sessions!
    let restart = env.run(&["server", "restart", "--json"]);
    assert!(restart.status.success(), "stderr: {}", stderr(&restart));
    let rst_val: Value = serde_json::from_str(&stdout(&restart)).unwrap();
    assert_eq!(rst_val["running"], true);
    assert_eq!(rst_val["restarted"], true);
    assert_eq!(rst_val["sessions_restored"], 1);
    assert_ne!(rst_val["pid"].as_u64().unwrap(), pid1);

    // Exact session & block IDs + scrollback are preserved.
    let ls = env.run(&["ls", "--json"]);
    assert!(ls.status.success(), "stderr: {}", stderr(&ls));
    let ls_val: Value = serde_json::from_str(&stdout(&ls)).unwrap();
    assert_eq!(ls_val["sessions"][0]["id"], sess_id);
    let cap = env.run(&["capture", "--format", "text", "-b", &block_id]);
    assert!(cap.status.success(), "stderr: {}", stderr(&cap));
    let cap_text = stdout(&cap);
    assert!(cap_text.contains("CLI_RESTART_MARKER"), "cap: {cap_text}");
    assert!(!cap_text.contains("Session restored"), "cap: {cap_text}");

    // `aim server stop --discard` discards the saved snapshot so next start has 0 sessions.
    let stop_discard = env.run(&["server", "stop", "--discard"]);
    assert!(
        stop_discard.status.success(),
        "stderr: {}",
        stderr(&stop_discard)
    );
    let start = env.run(&["server", "start", "--json"]);
    assert!(start.status.success(), "stderr: {}", stderr(&start));
    let ls_empty: Value = serde_json::from_str(&stdout(&env.run(&["ls", "--json"]))).unwrap();
    assert_eq!(ls_empty["sessions"].as_array().unwrap().len(), 0);
}

#[test]
fn cli_sessions_splits_send_submit_capture_wait_and_exit_codes() {
    let env = TestEnv::new("mux");

    // Invalid CLI usage exits 2.
    assert_eq!(env.run(&["spawn"]).status.code(), Some(2));
    assert_eq!(env.run(&["new", "--bogus-flag"]).status.code(), Some(2));

    // Create a session labeled `alpha`.
    let created = env.run(&[
        "new",
        "alpha",
        "--json",
        "--",
        "/bin/sh",
        "-c",
        "printf 'ALPHA_READY\\n'; sleep 30",
    ]);
    assert!(created.status.success(), "stderr: {}", stderr(&created));
    let created_val: Value = serde_json::from_str(&stdout(&created)).unwrap();
    let session_id = created_val["session"]["id"].as_str().unwrap().to_owned();
    let block1_id = created_val["block_id"].as_str().unwrap().to_owned();
    assert!(session_id.starts_with("session:"));
    assert!(block1_id.starts_with("block:"));

    // `nd7 ls` formats: default, --json, -q, --short, and -s.
    let ls_json = env.run(&["ls", "--json"]);
    assert!(ls_json.status.success());
    let ls_val: Value = serde_json::from_str(&stdout(&ls_json)).unwrap();
    assert_eq!(ls_val["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(ls_val["sessions"][0]["label"], "alpha");

    let ls_short = env.run(&["ls", "-q", "--short"]);
    assert!(ls_short.status.success());
    assert_eq!(stdout(&ls_short).trim().len(), 8);

    // Split right with a labeled block that reads a line and exits 42.
    let spawned = env.run(&[
        "spawn",
        "--split",
        "right",
        "--ratio",
        "0.4",
        "--label",
        "echo-pane",
        "-s",
        "alpha",
        "--json",
        "--",
        "/bin/sh",
        "-c",
        "read line; printf 'GOT:%s\\n' \"$line\"; exit 42",
    ]);
    assert!(spawned.status.success(), "stderr: {}", stderr(&spawned));

    // Deliver text + Enter in one atomic `block.input` via `nd7 send --submit`.
    let sent = env.run(&["send", "--submit", "-b", "echo-pane", "hello-atomic"]);
    assert!(sent.status.success(), "stderr: {}", stderr(&sent));

    // `nd7 wait` returns the child process's exit code (42).
    let waited = env.run(&["wait", "-b", "echo-pane"]);
    assert_eq!(
        waited.status.code(),
        Some(42),
        "stderr: {}",
        stderr(&waited)
    );

    // `nd7 capture` returns text and vt formats.
    let cap_text = env.run(&["capture", "--format", "text", "--trim", "-b", "echo-pane"]);
    assert!(cap_text.status.success(), "stderr: {}", stderr(&cap_text));
    assert!(
        stdout(&cap_text).contains("GOT:hello-atomic"),
        "capture: {}",
        stdout(&cap_text)
    );

    let cap_vt = env.run(&[
        "capture",
        "--format",
        "vt",
        "--trim",
        "-b",
        "echo-pane",
        "--json",
    ]);
    assert!(cap_vt.status.success(), "stderr: {}", stderr(&cap_vt));
    let cap_vt_val: Value = serde_json::from_str(&stdout(&cap_vt)).unwrap();
    assert_eq!(cap_vt_val["format"], "vt");
    assert!(
        cap_vt_val["content"]
            .as_str()
            .unwrap()
            .contains("GOT:hello-atomic")
    );

    // `nd7 spawn --wait` propagates child exit code (7).
    let spawn_wait = env.run(&[
        "spawn", "--wait", "-s", "alpha", "--", "/bin/sh", "-c", "exit 7",
    ]);
    assert_eq!(spawn_wait.status.code(), Some(7));

    // `nd7 wait --for` times out with exit code 1.
    let timeout = env.run(&["wait", "--for", "100ms", "-b", &block1_id]);
    assert_eq!(timeout.status.code(), Some(1));

    // `nd7 send-key` sends Ctrl+C to terminate a `cat` pane.
    let cat_split = env.run(&[
        "split", "--split", "down", "--label", "cat-pane", "-s", "alpha", "--", "/bin/cat",
    ]);
    assert!(cat_split.status.success(), "stderr: {}", stderr(&cat_split));
    thread::sleep(Duration::from_millis(50));
    let ctrl_c = env.run(&["send-key", "-b", "cat-pane", "C-c"]);
    assert!(ctrl_c.status.success(), "stderr: {}", stderr(&ctrl_c));
    let cat_wait = env.run(&["wait", "--for", "3s", "-b", "cat-pane"]);
    assert_ne!(cat_wait.status.code(), Some(1), "cat should exit on C-c");
}

#[test]
fn cli_target_resolution_ambiguity_exits_3_without_mutating_state() {
    let env = TestEnv::new("ambig");

    for label in ["dup", "dup", "unique"] {
        let out = env.run(&["new", label, "--", "/bin/sleep", "30"]);
        assert!(out.status.success(), "stderr: {}", stderr(&out));
    }

    // `nd7 kill dup unique` must fail with exit 3 on ambiguous `dup` and destroy NOTHING.
    let bad_kill = env.run(&["kill", "dup", "unique"]);
    assert_eq!(
        bad_kill.status.code(),
        Some(3),
        "stderr: {}",
        stderr(&bad_kill)
    );
    assert!(stderr(&bad_kill).contains("ambiguous"));

    // Verify all 3 sessions still exist.
    let ls = env.run(&["ls", "-q"]);
    assert_eq!(stdout(&ls).lines().count(), 3);

    // Case-insensitive label resolves `UNIQUE` cleanly.
    let ok_kill = env.run(&["kill", "UNIQUE"]);
    assert!(ok_kill.status.success(), "stderr: {}", stderr(&ok_kill));
    assert_eq!(stdout(&env.run(&["ls", "-q"])).lines().count(), 2);

    // 1-based position resolves session 1.
    let ls1 = env.run(&["ls", "-s", "1", "-q"]);
    assert!(ls1.status.success(), "stderr: {}", stderr(&ls1));
    let b1 = stdout(&ls1).trim().to_owned();
    assert!(b1.starts_with("block:"));

    // Full block ID works where a session is expected (`nd7 ls -s <block_id>`).
    let ls_by_block = env.run(&["ls", "-s", &b1, "-q"]);
    assert!(
        ls_by_block.status.success(),
        "stderr: {}",
        stderr(&ls_by_block)
    );
    assert_eq!(stdout(&ls_by_block).trim(), b1);

    // Unknown target exits 3.
    assert_eq!(env.run(&["kill", "nonexistent"]).status.code(), Some(3));
}

#[test]
fn cli_events_streams_flushed_ndjson_and_exits_130_on_sigint() {
    let env = TestEnv::new("ev");
    assert!(env.run(&["server", "start"]).status.success());

    let mut ev_child = env
        .nd7(&["events", "--all", "--json"])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn nd7 events");
    let ev_stdout = ev_child.stdout.take().unwrap();

    // Give `events` a moment to complete `session.attach`.
    thread::sleep(Duration::from_millis(120));

    let created = env.run(&["new", "ev-sess", "--", "/bin/sleep", "30"]);
    assert!(created.status.success(), "stderr: {}", stderr(&created));
    let killed = env.run(&["kill", "ev-sess"]);
    assert!(killed.status.success(), "stderr: {}", stderr(&killed));

    // Read flushed NDJSON event lines until `session.destroyed` arrives (without closing stdout).
    let (tx, rx) = std::sync::mpsc::channel();
    let reader_handle = thread::spawn(move || {
        let mut reader = BufReader::new(ev_stdout);
        let mut events = Vec::new();
        for _ in 0..8 {
            let mut line = String::new();
            if reader.read_line(&mut line).unwrap_or(0) == 0 {
                break;
            }
            let val: Value = serde_json::from_str(&line).expect("valid NDJSON event");
            let done = val["event"] == "session.destroyed";
            events.push(val);
            if done {
                break;
            }
        }
        let _ = tx.send(events);
    });

    let events = rx
        .recv_timeout(Duration::from_secs(5))
        .expect("timed out waiting for flushed NDJSON events");
    assert!(events.len() >= 2, "got events: {events:?}");
    assert_eq!(events[0]["event"], "session.created");
    assert_eq!(events.last().unwrap()["event"], "session.destroyed");
    for pair in events.windows(2) {
        assert!(
            pair[1]["seq"].as_u64().unwrap() > pair[0]["seq"].as_u64().unwrap(),
            "seqs must be strictly monotonic: {events:?}"
        );
    }

    // Interrupt with SIGINT -> must exit 130.
    unsafe {
        libc::kill(ev_child.id() as libc::pid_t, libc::SIGINT);
    }
    let status = ev_child.wait().unwrap();
    let _ = reader_handle.join();
    assert_eq!(status.code(), Some(130));
}

#[cfg(target_os = "macos")]
#[test]
fn cli_f2_sandbox_inside_block_blocks_owner_sock_no_sandbox_nd7_writes_and_allows_nested_run_and_claude_flags()
 {
    let env = TestEnv::new("f2");
    assert!(env.run(&["server", "start"]).status.success());

    let aim = aim_bin();
    let nd7 = nd7_bin();
    let home = nd7_core::session::home().unwrap();
    let nd7_probe = home.join(format!(".nd7/.nd7-cli-e2e-probe-{}", std::process::id()));
    let outside = PathBuf::from(format!(
        "/private/tmp/nd7-cli-e2e-out-{}",
        std::process::id()
    ));
    let _ = fs::remove_file(&outside);

    // Run a comprehensive F2 verification script inside a sandboxed block:
    // 1. touch outside succeeds
    // 2. writing under ~/.nd7 fails with EPERM
    // 3. aim api call server.whoami with ND7_TOKEN succeeds and reports block principal
    // 4. aim spawn --no-sandbox with ND7_TOKEN is refused (exit 5)
    // 5. aim server stop with ND7_TOKEN is refused (exit 5)
    // 6. aim ls without ND7_TOKEN hits EPERM on owner.sock and exits 5
    // 7. nested `nd7 run /bin/sh -c "echo NESTED_OK"` succeeds without Seatbelt EPERM
    let script = format!(
        r#"
export ND7_RUN_DIR="{run_dir}"
touch "{outside}" && echo "OUTSIDE=ok" || echo "OUTSIDE=fail"
(echo x > "{nd7_probe}") 2>/dev/null && echo "ND7WRITE=allowed" || echo "ND7WRITE=denied"
"{aim}" api call server.whoami | tr '\n' ' '; echo ""
"{aim}" spawn --no-sandbox -- /usr/bin/true >/dev/null 2>&1; echo "NOSANDBOX_RC=$?"
"{aim}" server stop >/dev/null 2>&1; echo "STOP_RC=$?"
env -u ND7_TOKEN "{aim}" ls >/dev/null 2>&1; echo "NOTOKEN_RC=$?"
"{nd7}" run /bin/sh -c "echo NESTED_OK"; echo "NESTED_RC=$?"
"#,
        run_dir = env.run_dir.display(),
        outside = outside.display(),
        nd7_probe = nd7_probe.display(),
        aim = aim.display(),
        nd7 = nd7.display(),
    );

    let created = env.run(&["new", "f2-block", "--json", "--", "/bin/sh", "-c", &script]);
    assert!(created.status.success(), "stderr: {}", stderr(&created));
    let block_id = serde_json::from_str::<Value>(&stdout(&created)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let waited = env.run(&["wait", "--for", "10s", "-b", &block_id]);
    assert_eq!(waited.status.code(), Some(0), "stderr: {}", stderr(&waited));

    let cap = env.run(&[
        "capture", "--format", "text", "--trim", "--unwrap", "-b", &block_id,
    ]);
    assert!(cap.status.success(), "stderr: {}", stderr(&cap));
    let text = stdout(&cap);
    assert!(text.contains("OUTSIDE=ok"), "capture:\n{text}");
    assert!(text.contains("ND7WRITE=denied"), "capture:\n{text}");
    assert!(text.contains("\"kind\": \"block\""), "capture:\n{text}");
    assert!(text.contains("NOSANDBOX_RC=5"), "capture:\n{text}");
    assert!(text.contains("STOP_RC=5"), "capture:\n{text}");
    assert!(text.contains("NOTOKEN_RC=5"), "capture:\n{text}");
    assert!(text.contains("NESTED_OK"), "capture:\n{text}");
    assert!(text.contains("NESTED_RC=0"), "capture:\n{text}");
    assert!(outside.exists());
    assert!(!nd7_probe.exists());

    // Launching a binary named `claude` directly as a block command applies
    // `--settings` and `--append-system-prompt`.
    let fake_dir = PathBuf::from(format!(
        "/private/tmp/nd7-fake-claude-{}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&fake_dir);
    fs::create_dir_all(&fake_dir).unwrap();
    let fake_claude = fake_dir.join("claude");
    fs::write(&fake_claude, "#!/bin/sh\nprintf 'ARGS:%s\\n' \"$*\"\n").unwrap();
    fs::set_permissions(&fake_claude, fs::Permissions::from_mode(0o755)).unwrap();

    let claude_spawn = env.run(&[
        "new",
        "claude-test",
        "--json",
        "--",
        &fake_claude.to_string_lossy(),
        "-p",
        "hello",
    ]);
    assert!(
        claude_spawn.status.success(),
        "stderr: {}",
        stderr(&claude_spawn)
    );
    let claude_block = serde_json::from_str::<Value>(&stdout(&claude_spawn)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let wait_claude = env.run(&["wait", "--for", "5s", "-b", &claude_block]);
    assert_eq!(wait_claude.status.code(), Some(0));

    let cap_claude = env.run(&[
        "capture",
        "--format",
        "text",
        "--trim",
        "--unwrap",
        "-b",
        &claude_block,
    ]);
    let claude_out = stdout(&cap_claude);
    assert!(
        claude_out.contains("--settings") && claude_out.contains("--append-system-prompt"),
        "expected claude flags in capture:\n{claude_out}"
    );

    let _ = fs::remove_file(&outside);
    let _ = fs::remove_dir_all(&fake_dir);

    // Wait briefly to confirm daemon is still healthy after blocked stop attempt.
    let deadline = Instant::now() + Duration::from_secs(2);
    while Instant::now() < deadline {
        if env.run(&["server", "status"]).status.success() {
            break;
        }
        thread::sleep(Duration::from_millis(20));
    }
    assert!(env.run(&["server", "status"]).status.success());
}

#[test]
fn cli_layout_commands_focus_zoom_resize_and_swap() {
    let env = TestEnv::new("layout");

    // Create a session and split it to get two panes in the same window.
    let created = env.run(&["new", "lay", "--json", "--", "/bin/sh", "-c", "sleep 30"]);
    assert!(created.status.success(), "stderr: {}", stderr(&created));
    let created_json: Value = serde_json::from_str(&stdout(&created)).unwrap();
    let block_a = created_json["block_id"].as_str().unwrap().to_owned();

    let split = env.run(&[
        "split", "-b", &block_a, "--split", "right", "-l", "pane-b", "--json", "--", "/bin/sh",
        "-c", "sleep 30",
    ]);
    assert!(split.status.success(), "stderr: {}", stderr(&split));
    let split_json: Value = serde_json::from_str(&stdout(&split)).unwrap();
    let block_b = split_json["block_id"].as_str().unwrap().to_owned();
    let split_id = split_json["split_id"].as_str().unwrap().to_owned();

    // Focus block_a explicitly, then move focus right to block_b.
    let f1 = env.run(&["focus", &block_a, "--json"]);
    assert!(f1.status.success(), "stderr: {}", stderr(&f1));
    let f1_json: Value = serde_json::from_str(&stdout(&f1)).unwrap();
    assert_eq!(f1_json["windows"][0]["focused_block"], block_a);

    let f2 = env.run(&["focus", "-s", "lay", "right", "--json"]);
    assert!(f2.status.success(), "stderr: {}", stderr(&f2));
    let f2_json: Value = serde_json::from_str(&stdout(&f2)).unwrap();
    assert_eq!(f2_json["windows"][0]["focused_block"], block_b);

    // Zoom on, then zoom off.
    let z_on = env.run(&["zoom", &block_a, "--on", "--json"]);
    assert!(z_on.status.success(), "stderr: {}", stderr(&z_on));
    let z_on_json: Value = serde_json::from_str(&stdout(&z_on)).unwrap();
    assert_eq!(z_on_json["windows"][0]["zoomed_block"], block_a);

    let z_off = env.run(&["zoom", &block_a, "--off", "--json"]);
    assert!(z_off.status.success(), "stderr: {}", stderr(&z_off));
    let z_off_json: Value = serde_json::from_str(&stdout(&z_off)).unwrap();
    assert!(z_off_json["windows"][0]["zoomed_block"].is_null());

    // Resize by target block (auto-finds enclosing split) and by delta.
    let r1 = env.run(&["resize", &block_a, "--ratio", "0.7", "--json"]);
    assert!(r1.status.success(), "stderr: {}", stderr(&r1));
    let r1_json: Value = serde_json::from_str(&stdout(&r1)).unwrap();
    assert_eq!(r1_json["windows"][0]["layout"]["id"], split_id);
    let ratio1 = r1_json["windows"][0]["layout"]["ratio"].as_f64().unwrap();
    assert!((ratio1 - 0.7).abs() < 1e-6, "got ratio {ratio1}");

    let r2 = env.run(&["resize", &split_id, "--delta", "-0.2", "--json"]);
    assert!(r2.status.success(), "stderr: {}", stderr(&r2));
    let r2_json: Value = serde_json::from_str(&stdout(&r2)).unwrap();
    let ratio2 = r2_json["windows"][0]["layout"]["ratio"].as_f64().unwrap();
    assert!((ratio2 - 0.5).abs() < 1e-6, "got ratio {ratio2}");

    // Swap block_a and block_b.
    let sw = env.run(&["swap", &block_a, &block_b, "--json"]);
    assert!(sw.status.success(), "stderr: {}", stderr(&sw));
    let sw_json: Value = serde_json::from_str(&stdout(&sw)).unwrap();
    assert_eq!(sw_json["windows"][0]["layout"]["first"]["block"], block_b);
    assert_eq!(sw_json["windows"][0]["layout"]["second"]["block"], block_a);
}

#[test]
fn cli_aim_skill_and_nd7_init_install_skill_stub() {
    let env = TestEnv::new("skill");
    let fake_repo = env.run_dir.join("repo");
    let fake_claude_dir = env.run_dir.join("claude-profile");
    fs::create_dir_all(&fake_repo).unwrap();
    fs::create_dir_all(&fake_claude_dir).unwrap();

    // `aim skill show` outputs the version-matched agent guide.
    let show = Command::new(aim_bin())
        .args(["skill", "show"])
        .output()
        .expect("run aim skill show");
    assert!(show.status.success(), "stderr: {}", stderr(&show));
    let guide = stdout(&show);
    assert!(guide.contains("request_block_access"));
    assert!(guide.contains("aim split"));
    assert!(guide.contains("aim focus"));

    // `nd7 init claude --project --no-alias` wires hooks, MCP, AND the Aim skill stub.
    let init = Command::new(nd7_bin())
        .args(["init", "claude", "--project", "--no-alias"])
        .current_dir(&fake_repo)
        .env_remove("CLAUDE_CONFIG_DIR")
        .output()
        .expect("run nd7 init --project");
    assert!(init.status.success(), "stderr: {}", stderr(&init));
    let project_skill = fake_repo.join(".claude/skills/aim/SKILL.md");
    assert!(
        project_skill.is_file(),
        "expected skill stub at {}",
        project_skill.display()
    );
    let skill_text = fs::read_to_string(&project_skill).unwrap();
    assert!(skill_text.contains("<!-- aim-managed-skill:"));
    assert!(skill_text.contains("aim skill show"));

    // `nd7 init claude --config-dir <DIR> --no-alias` installs into the alternate profile.
    let init_profile = Command::new(nd7_bin())
        .args([
            "init",
            "claude",
            "--config-dir",
            &fake_claude_dir.to_string_lossy(),
            "--no-alias",
        ])
        .env_remove("CLAUDE_CONFIG_DIR")
        .output()
        .expect("run nd7 init --config-dir");
    assert!(
        init_profile.status.success(),
        "stderr: {}",
        stderr(&init_profile)
    );
    assert!(fake_claude_dir.join("skills/aim/SKILL.md").is_file());

    // `aim skill status claude --project --json` reports `current`.
    let status = Command::new(aim_bin())
        .args(["skill", "status", "claude", "--project", "--json"])
        .current_dir(&fake_repo)
        .env_remove("CLAUDE_CONFIG_DIR")
        .output()
        .expect("run aim skill status");
    assert!(status.status.success(), "stderr: {}", stderr(&status));
    let parsed: Value = serde_json::from_str(&stdout(&status)).unwrap();
    assert_eq!(parsed[0]["agent"], "claude");
    assert_eq!(parsed[0]["status"], "current");

    // `aim skill remove claude --project` cleanly removes it.
    let removed = Command::new(aim_bin())
        .args(["skill", "remove", "claude", "--project", "--json"])
        .current_dir(&fake_repo)
        .env_remove("CLAUDE_CONFIG_DIR")
        .output()
        .expect("run aim skill remove");
    assert!(removed.status.success(), "stderr: {}", stderr(&removed));
    let rem_json: Value = serde_json::from_str(&stdout(&removed)).unwrap();
    assert_eq!(rem_json[0]["action"], "removed");
    assert!(!project_skill.exists());

    // `aim skill setup codex --project --json` installs to .agents/skills/aim/SKILL.md.
    let setup = Command::new(aim_bin())
        .args(["skill", "setup", "codex", "--project", "--json"])
        .current_dir(&fake_repo)
        .output()
        .expect("run aim skill setup");
    assert!(setup.status.success(), "stderr: {}", stderr(&setup));
    assert!(fake_repo.join(".agents/skills/aim/SKILL.md").is_file());
}
