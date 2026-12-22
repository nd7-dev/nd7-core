//! End-to-end tests for Track A:
//! - Session / Window / Block CRUD CLI & `window.set_label`
//! - Agent self-rename of own session & window (and cross-session exit 5 denial + audit)
//! - 5-state agent attention (`blocked > working > done > idle > unknown`),
//!   `completion_seq`, self-only `block.report_status`, rollup, and `nd7 record` hints
//! - `nd7 capture --format unwrapped` rejoining soft-wrapped rows cleanly

use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Output},
    sync::atomic::{AtomicU64, Ordering},
    thread,
    time::{Duration, Instant},
};

use serde_json::Value;

const AIMD: &str = env!("CARGO_BIN_EXE_aimd");
static SEQ: AtomicU64 = AtomicU64::new(0);

fn aim_bin() -> PathBuf {
    let sibling = Path::new(AIMD).with_file_name("aim");
    assert!(
        sibling.is_file(),
        "expected `aim` binary next to `aimd` at {} (build with `cargo build --workspace --bins`)",
        sibling.display()
    );
    sibling
}

fn nd7_bin() -> PathBuf {
    let sibling = Path::new(AIMD).with_file_name("nd7");
    assert!(
        sibling.is_file(),
        "expected `nd7` binary next to `aimd` at {} (build with `cargo build --workspace --bins`)",
        sibling.display()
    );
    sibling
}

struct TrackAEnv {
    run_dir: PathBuf,
    state_dir: PathBuf,
}

impl TrackAEnv {
    fn new(tag: &str) -> Self {
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp_root = if cfg!(target_os = "macos") {
            "/private/tmp"
        } else {
            "/tmp"
        };
        let run_dir = PathBuf::from(format!("{tmp_root}/nd7ta-{tag}-{}-{n}", std::process::id()));
        let _ = fs::remove_dir_all(&run_dir);
        let state_dir = run_dir.join("state");
        Self { run_dir, state_dir }
    }

    fn nd7(&self, args: &[&str]) -> Command {
        let mut cmd = Command::new(aim_bin());
        cmd.args(args)
            .env("ND7_RUN_DIR", &self.run_dir)
            .env("ND7_STATE_DIR", &self.state_dir)
            .env("AIMD_BIN", AIMD)
            .env_remove("ND7_BLOCK")
            .env_remove("ND7_TOKEN")
            .env_remove("ND7_SERVER")
            .env_remove("ND7_NO_AUTOSTART");
        cmd
    }

    fn run_nd7(&self, args: &[&str]) -> Output {
        Command::new(nd7_bin())
            .args(args)
            .env("ND7_RUN_DIR", &self.run_dir)
            .env("ND7_STATE_DIR", &self.state_dir)
            .env("AIMD_BIN", AIMD)
            .env_remove("ND7_BLOCK")
            .env_remove("ND7_TOKEN")
            .env_remove("ND7_SERVER")
            .output()
            .expect("run nd7")
    }

    fn run(&self, args: &[&str]) -> Output {
        self.nd7(args).output().expect("run nd7")
    }

    fn start_server(&self) -> String {
        let out = self.run(&["server", "start", "--json"]);
        assert!(
            out.status.success(),
            "server start failed: {}",
            stderr(&out)
        );
        serde_json::from_str::<Value>(&stdout(&out)).unwrap()["audit_session_id"]
            .as_str()
            .expect("audit_session_id present")
            .to_owned()
    }

    fn wait_capture_contains(&self, block: &str, needle: &str) -> String {
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut last = String::new();
        while Instant::now() < deadline {
            let cap = self.run(&["capture", "--format", "unwrapped", "--trim", "-b", block]);
            if cap.status.success() {
                last = stdout(&cap);
                if last.contains(needle) {
                    return last;
                }
            }
            thread::sleep(Duration::from_millis(25));
        }
        panic!("timed out waiting for `{needle}` in block {block}; last capture:\n{last}");
    }
}

impl Drop for TrackAEnv {
    fn drop(&mut self) {
        let _ = self.run(&["server", "stop"]);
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
fn agent_self_rename_session_window_block_and_cross_session_denied_exit_5() {
    let env = TrackAEnv::new("rename");
    let audit_id = env.start_server();
    let nd7 = aim_bin();

    // Session 1 with two panes (`pane-a` and `pane-b`).
    let s1 = env.run(&["session", "new", "orig-s1", "--json", "--", "/bin/sh"]);
    assert!(s1.status.success(), "stderr: {}", stderr(&s1));
    let s1_val: Value = serde_json::from_str(&stdout(&s1)).unwrap();
    let s1_id = s1_val["session"]["id"].as_str().unwrap().to_owned();
    let pane_a = s1_val["block_id"].as_str().unwrap().to_owned();

    let sp = env.run(&[
        "split",
        "--label",
        "pane-b",
        "-s",
        &s1_id,
        "--json",
        "--",
        "/bin/sleep",
        "30",
    ]);
    assert!(sp.status.success(), "stderr: {}", stderr(&sp));
    let pane_b = serde_json::from_str::<Value>(&stdout(&sp)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();

    // Session 2 (must stay protected from Session 1's blocks).
    let s2 = env.run(&[
        "session",
        "new",
        "other-s2",
        "--json",
        "--",
        "/bin/sleep",
        "30",
    ]);
    assert!(s2.status.success(), "stderr: {}", stderr(&s2));
    let s2_id = serde_json::from_str::<Value>(&stdout(&s2)).unwrap()["session"]["id"]
        .as_str()
        .unwrap()
        .to_owned();

    // Inside `pane-a`: rename own session, own window, own block; denied on s2 and sibling pane-b.
    let cmd = format!(
        r#"export ND7_RUN_DIR="{run_dir}"; "{nd7}" session rename "auth-refactor" >/dev/null 2>&1; echo "SELF_SESS=$?"; "{nd7}" window rename "editor-tab" >/dev/null 2>&1; echo "SELF_WIN=$?"; "{nd7}" block rename "my-pane" >/dev/null 2>&1; echo "SELF_BLK=$?"; "{nd7}" session rename "hijacked" -s "{s2_id}" >/dev/null 2>&1; echo "OTHER_SESS=$?"; "{nd7}" block rename "hijacked-sib" -b "{pane_b}" >/dev/null 2>&1; echo "OTHER_BLK=$?"; printf 'RENAME_%s\n' DONE"#,
        run_dir = env.run_dir.display(),
        nd7 = nd7.display(),
    );
    assert!(
        env.run(&["send", "--submit", "-b", &pane_a, &cmd])
            .status
            .success()
    );
    let cap = env.wait_capture_contains(&pane_a, "RENAME_DONE");
    assert!(cap.contains("SELF_SESS=0"), "cap:\n{cap}");
    assert!(cap.contains("SELF_WIN=0"), "cap:\n{cap}");
    assert!(cap.contains("SELF_BLK=0"), "cap:\n{cap}");
    assert!(cap.contains("OTHER_SESS=5"), "cap:\n{cap}");
    assert!(cap.contains("OTHER_BLK=5"), "cap:\n{cap}");

    // Verify updated labels via owner inspect subcommands.
    let s1_inspect = env.run(&["session", "inspect", "-s", "auth-refactor", "--json"]);
    assert!(
        s1_inspect.status.success(),
        "stderr: {}",
        stderr(&s1_inspect)
    );
    let s1_view: Value = serde_json::from_str(&stdout(&s1_inspect)).unwrap();
    assert_eq!(s1_view["label"], "auth-refactor");

    let w_inspect = env.run(&[
        "window",
        "inspect",
        "-s",
        "auth-refactor",
        "-w",
        "editor-tab",
        "--json",
    ]);
    assert!(w_inspect.status.success(), "stderr: {}", stderr(&w_inspect));
    assert_eq!(
        serde_json::from_str::<Value>(&stdout(&w_inspect)).unwrap()["label"],
        "editor-tab"
    );

    let b_inspect = env.run(&["block", "inspect", "-b", "my-pane", "--json"]);
    assert!(b_inspect.status.success(), "stderr: {}", stderr(&b_inspect));
    assert_eq!(
        serde_json::from_str::<Value>(&stdout(&b_inspect)).unwrap()["id"],
        pane_a
    );

    // Session 2 remained unchanged.
    let s2_inspect = env.run(&["session", "inspect", "-s", &s2_id, "--json"]);
    assert_eq!(
        serde_json::from_str::<Value>(&stdout(&s2_inspect)).unwrap()["label"],
        "other-s2"
    );

    // BLAKE3 audit log verifies cleanly and recorded the denied cross-session rename.
    // Wait briefly for the off-Tokio `aimd-audit` worker thread to flush queued frames.
    let events_path = env
        .state_dir
        .join("sessions")
        .join(&audit_id)
        .join("events.ndjson");
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut events_raw = String::new();
    while Instant::now() < deadline {
        events_raw = fs::read_to_string(&events_path).unwrap_or_default();
        if events_raw.contains("\"method\":\"session.set_label\"")
            && events_raw.contains("\"result_code\":\"permission_denied\"")
        {
            break;
        }
        thread::sleep(Duration::from_millis(25));
    }
    let verify = env.run_nd7(&["verify", &audit_id]);
    assert!(verify.status.success(), "stderr: {}", stderr(&verify));
    assert!(
        events_raw.contains("\"method\":\"session.set_label\"")
            && events_raw.contains("\"result_code\":\"permission_denied\""),
        "expected audited permission_denied session.set_label in log"
    );
}

#[test]
fn session_window_block_cli_crud_subcommands() {
    let env = TrackAEnv::new("crud");
    let _audit_id = env.start_server();

    let s = env.run(&["session", "new", "work", "--json", "--", "/bin/sleep", "30"]);
    assert!(s.status.success(), "stderr: {}", stderr(&s));
    let s_id = serde_json::from_str::<Value>(&stdout(&s)).unwrap()["session"]["id"]
        .as_str()
        .unwrap()
        .to_owned();

    // `nd7 session ls`
    let sls = env.run(&["session", "ls", "-q"]);
    assert_eq!(stdout(&sls).trim(), s_id);

    // `nd7 window new`, `ls`, `rename`, `inspect`
    let w2 = env.run(&[
        "window",
        "new",
        "logs",
        "-s",
        "work",
        "--focus=false",
        "--json",
        "--",
        "/bin/sleep",
        "30",
    ]);
    assert!(w2.status.success(), "stderr: {}", stderr(&w2));
    let w2_id = serde_json::from_str::<Value>(&stdout(&w2)).unwrap()["window_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let wls = env.run(&["window", "ls", "-s", "work", "-q"]);
    assert_eq!(stdout(&wls).lines().count(), 2);

    assert!(
        env.run(&["window", "rename", "build-logs", "-s", "work", "-w", "logs"])
            .status
            .success()
    );
    let winsp = env.run(&[
        "window",
        "inspect",
        "-s",
        "work",
        "-w",
        "build-logs",
        "--json",
    ]);
    assert!(winsp.status.success());
    assert_eq!(
        serde_json::from_str::<Value>(&stdout(&winsp)).unwrap()["id"],
        w2_id
    );

    // `nd7 block ls`, `rename`, `inspect`, `close`
    let bls = env.run(&["block", "ls", "-s", "work", "-q"]);
    assert_eq!(stdout(&bls).lines().count(), 2);

    assert!(
        env.run(&["window", "close", "-s", "work", "-w", "build-logs"])
            .status
            .success()
    );
    let wls2 = env.run(&["window", "ls", "-s", "work", "-q"]);
    assert_eq!(stdout(&wls2).lines().count(), 1);

    // `nd7 session kill`
    assert!(env.run(&["session", "kill", "work"]).status.success());
    assert!(stdout(&env.run(&["session", "ls", "-q"])).trim().is_empty());
}

#[test]
fn five_state_attention_self_only_completion_seq_rollup_and_record_hints() {
    let env = TrackAEnv::new("attn");
    let _audit_id = env.start_server();
    let nd7 = nd7_bin();
    let aim = aim_bin();

    // Create session with 2 blocks: `agent-a` (interactive shell) and `agent-b` (sleeper).
    let s = env.run(&["session", "new", "attn-s", "--json", "--", "/bin/sh"]);
    assert!(s.status.success(), "stderr: {}", stderr(&s));
    let s_val: Value = serde_json::from_str(&stdout(&s)).unwrap();
    let blk_a = s_val["block_id"].as_str().unwrap().to_owned();
    assert_eq!(s_val["session"]["attention_state"], "unknown");
    assert_eq!(s_val["session"]["completion_seq"], 0);
    assert!(
        env.run(&["block", "rename", "agent-a", "-b", &blk_a])
            .status
            .success()
    );

    let sp = env.run(&[
        "split",
        "--label",
        "agent-b",
        "-s",
        "attn-s",
        "--json",
        "--",
        "/bin/sleep",
        "30",
    ]);
    assert!(sp.status.success(), "stderr: {}", stderr(&sp));
    let blk_b = serde_json::from_str::<Value>(&stdout(&sp)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();

    // Step 1: Self-only check + non-working transitions do NOT bump completion_seq.
    let step1 = format!(
        r#"export ND7_RUN_DIR="{run_dir}" ND7_STATE_DIR="{state_dir}"; "{aim}" block status idle >/dev/null 2>&1; echo "SELF_IDLE=$?"; "{aim}" block status done >/dev/null 2>&1; echo "SELF_DONE_NO_WORK=$?"; "{aim}" block status working -b "{blk_b}" >/dev/null 2>&1; echo "SIB_STATUS=$?"; printf 'ATTN1_%s\n' OK"#,
        run_dir = env.run_dir.display(),
        state_dir = env.state_dir.display(),
        aim = aim.display(),
    );
    assert!(
        env.run(&["send", "--submit", "-b", &blk_a, &step1])
            .status
            .success()
    );
    let cap1 = env.wait_capture_contains(&blk_a, "ATTN1_OK");
    assert!(cap1.contains("SELF_IDLE=0"), "cap1:\n{cap1}");
    assert!(cap1.contains("SELF_DONE_NO_WORK=0"), "cap1:\n{cap1}");
    assert!(cap1.contains("SIB_STATUS=5"), "cap1:\n{cap1}");

    let insp1: Value = serde_json::from_str(&stdout(
        &env.run(&["block", "inspect", "-b", &blk_a, "--json"]),
    ))
    .unwrap();
    assert_eq!(insp1["attention_state"], "done");
    assert_eq!(
        insp1["completion_seq"], 0,
        "transition idle -> done without working must not bump completion_seq"
    );

    // Step 2: Drive real `nd7 record` hooks inside `agent-a` and verify live server state!
    let fire_hook = |payload: &str, marker: &str| {
        let cmd = format!(
            r#"printf '%s' '{payload}' | "{nd7}" record; printf '{marker}_%s\n' OK"#,
            nd7 = nd7.display(),
        );
        assert!(
            env.run(&["send", "--submit", "-b", &blk_a, &cmd])
                .status
                .success()
        );
        env.wait_capture_contains(&blk_a, &format!("{marker}_OK"));
    };

    fire_hook(
        r#"{"session_id":"hook-s1","cwd":"/tmp","hook_event_name":"SessionStart","source":"startup"}"#,
        "H_START",
    );
    let after_start: Value = serde_json::from_str(&stdout(
        &env.run(&["block", "inspect", "-b", &blk_a, "--json"]),
    ))
    .unwrap();
    assert_eq!(after_start["attention_state"], "idle");
    assert_eq!(after_start["agent_name"], "claude");
    assert_eq!(after_start["agent_session_id"], "hook-s1");
    assert_eq!(after_start["completion_seq"], 0);

    fire_hook(
        r#"{"session_id":"hook-s1","cwd":"/tmp","hook_event_name":"UserPromptSubmit","prompt":"refactor"}"#,
        "H_WORK",
    );
    let after_work: Value = serde_json::from_str(&stdout(
        &env.run(&["block", "inspect", "-b", &blk_a, "--json"]),
    ))
    .unwrap();
    assert_eq!(after_work["attention_state"], "working");
    assert_eq!(after_work["completion_seq"], 0);

    // Notification (permission_prompt) -> blocked; rolls up to window & session!
    fire_hook(
        r#"{"session_id":"hook-s1","cwd":"/tmp","hook_event_name":"Notification","notification_type":"permission_prompt","message":"Approve?"}"#,
        "H_BLOCK",
    );
    let sess_blocked: Value = serde_json::from_str(&stdout(
        &env.run(&["session", "inspect", "-s", "attn-s", "--json"]),
    ))
    .unwrap();
    assert_eq!(sess_blocked["attention_state"], "blocked");
    assert_eq!(sess_blocked["windows"][0]["attention_state"], "blocked");

    // PreToolUse -> working, then Stop -> done (bumps completion_seq to 1!).
    fire_hook(
        r#"{"session_id":"hook-s1","cwd":"/tmp","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls"},"tool_use_id":"t1"}"#,
        "H_TOOL",
    );
    fire_hook(
        r#"{"session_id":"hook-s1","cwd":"/tmp","hook_event_name":"Stop","stop_hook_active":false}"#,
        "H_STOP",
    );
    let sess_done: Value = serde_json::from_str(&stdout(
        &env.run(&["session", "inspect", "-s", "attn-s", "--json"]),
    ))
    .unwrap();
    assert_eq!(sess_done["attention_state"], "done");
    assert_eq!(sess_done["completion_seq"], 1);
    assert_eq!(sess_done["windows"][0]["completion_seq"], 1);

    // Step 3: Priority rollup across panes: working beats done, blocked beats working.
    assert!(
        env.run(&["block", "status", "working", "-b", &blk_b])
            .status
            .success()
    );
    let rollup_work: Value = serde_json::from_str(&stdout(
        &env.run(&["session", "inspect", "-s", "attn-s", "--json"]),
    ))
    .unwrap();
    assert_eq!(rollup_work["attention_state"], "working");

    assert!(
        env.run(&["block", "status", "blocked", "-b", &blk_b])
            .status
            .success()
    );
    let rollup_block: Value = serde_json::from_str(&stdout(
        &env.run(&["session", "inspect", "-s", "attn-s", "--json"]),
    ))
    .unwrap();
    assert_eq!(rollup_block["attention_state"], "blocked");
}

#[test]
fn capture_unwrapped_rejoins_soft_wrapped_lines() {
    let env = TrackAEnv::new("unwrap");
    let _audit_id = env.start_server();

    let long_line = format!("START_{}_END", "A".repeat(120));
    let created = env.run(&[
        "new",
        "wrap-s",
        "--json",
        "--",
        "/bin/sh",
        "-c",
        &format!("printf '%s\\n' '{long_line}'"),
    ]);
    assert!(created.status.success(), "stderr: {}", stderr(&created));
    let bid = serde_json::from_str::<Value>(&stdout(&created)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();

    assert_eq!(
        env.run(&["wait", "--for", "5s", "-b", &bid]).status.code(),
        Some(0)
    );

    // Default `text` capture preserves the 80-col hard screen wrap.
    let wrapped = stdout(&env.run(&["capture", "--format", "text", "--trim", "-b", &bid]));
    assert!(
        !wrapped.contains(&long_line),
        "default 80-col text capture should wrap 130-char line:\n{wrapped}"
    );

    // `--format unwrapped` rejoins the soft-wrapped rows into one intact line!
    let unwrapped = stdout(&env.run(&["capture", "--format", "unwrapped", "--trim", "-b", &bid]));
    assert!(
        unwrapped.contains(&long_line),
        "unwrapped capture must contain unbroken 130-char line:\n{unwrapped}"
    );
}

#[test]
fn subagent_hooks_and_non_idle_stop_do_not_spam_parent_completions() {
    let env = TrackAEnv::new("subagent");
    let _audit_id = env.start_server();
    let nd7 = nd7_bin();

    // Create a block bound to an Antigravity root session in a scratch workspace dir.
    let work_dir = env.state_dir.join("ocr-books");
    fs::create_dir_all(&work_dir).unwrap();
    let work_cwd = fs::canonicalize(&work_dir)
        .unwrap()
        .to_string_lossy()
        .into_owned();

    let s = env.run(&[
        "session", "new", "ocr-s", "--cwd", &work_cwd, "--json", "--", "/bin/sh",
    ]);
    assert!(s.status.success(), "stderr: {}", stderr(&s));
    let blk_id = serde_json::from_str::<Value>(&stdout(&s)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let run_external_hook = |payload: &str| {
        let mut child = Command::new(&nd7)
            .arg("record")
            .env("ND7_RUN_DIR", &env.run_dir)
            .env("XDG_STATE_HOME", &env.state_dir)
            .env_remove("ND7_BLOCK")
            .env_remove("ND7_TOKEN")
            .env_remove("ND7_SERVER")
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .expect("spawn nd7 record");
        use std::io::Write;
        child
            .stdin
            .as_mut()
            .unwrap()
            .write_all(payload.as_bytes())
            .unwrap();
        let out = child.wait_with_output().unwrap();
        assert!(out.status.success(), "stderr: {}", stderr(&out));
    };

    // Bind the block to Antigravity root conversation `root-ocr` via internal hook.
    let bind_cmd = format!(
        r#"printf '%s' '{{"conversationId":"root-ocr","rootConversationId":"root-ocr","cwd":"{work_cwd}","hookEventName":"PreInvocation"}}' | "{nd7}" record; printf 'BIND_%s\n' OK"#,
        nd7 = nd7.display()
    );
    assert!(
        env.run(&["send", "--submit", "-b", &blk_id, &bind_cmd])
            .status
            .success()
    );
    env.wait_capture_contains(&blk_id, "BIND_OK");

    // Root finishes turn while background tasks are still running (`fullyIdle: false`):
    // must NOT bump completion_seq or transition to Done yet.
    run_external_hook(&format!(
        r#"{{"conversationId":"root-ocr","rootConversationId":"root-ocr","cwd":"{work_cwd}","hookEventName":"Stop","fullyIdle":false}}"#
    ));
    let mid: Value = serde_json::from_str(&stdout(
        &env.run(&["block", "inspect", "-b", &blk_id, "--json"]),
    ))
    .unwrap();
    assert_eq!(mid["attention_state"], "working");
    assert_eq!(mid["completion_seq"], 0);

    // Root becomes fully idle -> completes once (`completion_seq == 1`).
    run_external_hook(&format!(
        r#"{{"conversationId":"root-ocr","rootConversationId":"root-ocr","cwd":"{work_cwd}","hookEventName":"Stop","fullyIdle":true}}"#
    ));
    let done: Value = serde_json::from_str(&stdout(
        &env.run(&["block", "inspect", "-b", &blk_id, "--json"]),
    ))
    .unwrap();
    assert_eq!(done["attention_state"], "done");
    assert_eq!(done["completion_seq"], 1);
    assert_eq!(done["agent_session_id"], "root-ocr");

    // Now 3 subagents run PreInvocation + PreToolUse + Stop in the exact same `cwd`:
    // none of them may hijack `agent_session_id`, flip state, or bump `completion_seq`!
    for sub in ["sub-1", "sub-2", "sub-3"] {
        run_external_hook(&format!(
            r#"{{"conversationId":"{sub}","rootConversationId":"root-ocr","cwd":"{work_cwd}","hookEventName":"PreInvocation"}}"#
        ));
        run_external_hook(&format!(
            r#"{{"conversationId":"{sub}","rootConversationId":"root-ocr","cwd":"{work_cwd}","hookEventName":"PreToolUse","toolCall":{{"id":"t1","name":"read_file","args":{{}}}}}}"#
        ));
        run_external_hook(&format!(
            r#"{{"conversationId":"{sub}","rootConversationId":"root-ocr","cwd":"{work_cwd}","hookEventName":"Stop","fullyIdle":true}}"#
        ));
    }

    // Also an unrelated root conversation in the same directory must NOT hijack a bound block.
    run_external_hook(&format!(
        r#"{{"conversationId":"other-conv","rootConversationId":"other-conv","cwd":"{work_cwd}","hookEventName":"PreInvocation"}}"#
    ));
    run_external_hook(&format!(
        r#"{{"conversationId":"other-conv","rootConversationId":"other-conv","cwd":"{work_cwd}","hookEventName":"Stop","fullyIdle":true}}"#
    ));

    let after: Value = serde_json::from_str(&stdout(
        &env.run(&["block", "inspect", "-b", &blk_id, "--json"]),
    ))
    .unwrap();
    assert_eq!(after["attention_state"], "done");
    assert_eq!(after["completion_seq"], 1);
    assert_eq!(after["agent_session_id"], "root-ocr");
}
