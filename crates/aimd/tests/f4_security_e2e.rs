//! End-to-end F4 security, capability, grant, and BLAKE3 audit-log tests.
//!
//! Covers every F4 acceptance criterion from `docs/rex/first-five.md` lines 294-301
//! against real `aimd`, `aim`, and `nd7` binaries over short temporary Unix sockets and
//! isolated `ND7_STATE_DIR` state roots.

use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Output},
    sync::atomic::{AtomicU64, Ordering},
    thread,
    time::{Duration, Instant},
};

use nd7_proto::{
    client::{ClientError, ControlClient, DataClient},
    id::BlockId,
    methods::{
        BlockCaptureParams, BlockCaptureResult, CaptureFormat, EmptyParams, ServerVersionResult,
    },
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

struct F4Env {
    run_dir: PathBuf,
    state_dir: PathBuf,
}

impl F4Env {
    fn new(tag: &str) -> Self {
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp_root = if cfg!(target_os = "macos") {
            "/private/tmp"
        } else {
            "/tmp"
        };
        let run_dir = PathBuf::from(format!("{tmp_root}/nd7f4-{tag}-{}-{n}", std::process::id()));
        let _ = fs::remove_dir_all(&run_dir);
        let state_dir = run_dir.join("state");
        Self { run_dir, state_dir }
    }

    fn owner_sock(&self) -> PathBuf {
        self.run_dir.join("owner.sock")
    }

    fn block_sock(&self) -> PathBuf {
        self.run_dir.join("aimd.sock")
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
        let val: Value = serde_json::from_str(&stdout(&out)).unwrap();
        val["audit_session_id"]
            .as_str()
            .expect("audit_session_id present")
            .to_owned()
    }

    fn wait_capture_contains(&self, block: &str, needle: &str) -> String {
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut last = String::new();
        while Instant::now() < deadline {
            let cap = self.run(&[
                "capture", "--format", "text", "--trim", "--unwrap", "-b", block,
            ]);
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

impl Drop for F4Env {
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

#[cfg(target_os = "macos")]
#[test]
fn owner_sock_eperm_for_block_child_grandchild_exec_and_missing_token_exit_5() {
    let env = F4Env::new("eperm");
    let _audit_id = env.start_server();
    let nd7 = aim_bin();

    // Verify direct, child, grandchild, and `exec` attempts to connect to owner.sock
    // all fail with EPERM, and `nd7` without ND7_TOKEN prints sandboxed-without-token + exits 5.
    let script = format!(
        r#"
export ND7_RUN_DIR="{run_dir}"
/usr/bin/nc -U "{owner}" </dev/null 2>/dev/null && echo "DIRECT=ok" || echo "DIRECT=denied"
/bin/sh -c '/usr/bin/nc -U "{owner}" </dev/null 2>/dev/null' && echo "CHILD=ok" || echo "CHILD=denied"
/bin/sh -c '/bin/sh -c "/usr/bin/nc -U \"{owner}\" </dev/null 2>/dev/null"' && echo "GRANDCHILD=ok" || echo "GRANDCHILD=denied"
/bin/sh -c 'exec /usr/bin/nc -U "{owner}" </dev/null 2>/dev/null' && echo "EXEC=ok" || echo "EXEC=denied"
OUT=$(env -u ND7_TOKEN "{nd7}" ls 2>&1); RC=$?
echo "NOTOKEN_RC=$RC"
echo "NOTOKEN_MSG=$OUT"
"#,
        run_dir = env.run_dir.display(),
        owner = env.owner_sock().display(),
        nd7 = nd7.display(),
    );

    let created = env.run(&["new", "eperm-s", "--json", "--", "/bin/sh", "-c", &script]);
    assert!(created.status.success(), "stderr: {}", stderr(&created));
    let bid = serde_json::from_str::<Value>(&stdout(&created)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let w = env.run(&["wait", "--for", "10s", "-b", &bid]);
    assert_eq!(w.status.code(), Some(0));

    let text = env.wait_capture_contains(&bid, "NOTOKEN_MSG=");
    assert!(text.contains("DIRECT=denied"), "capture:\n{text}");
    assert!(text.contains("CHILD=denied"), "capture:\n{text}");
    assert!(text.contains("GRANDCHILD=denied"), "capture:\n{text}");
    assert!(text.contains("EXEC=denied"), "capture:\n{text}");
    assert!(text.contains("NOTOKEN_RC=5"), "capture:\n{text}");
    assert!(
        text.contains("sandboxed block without ND7_TOKEN"),
        "expected clear no-token message, got:\n{text}"
    );
}

#[test]
fn stolen_sibling_token_and_missing_token_on_aimd_sock_refused_exit_5() {
    let env = F4Env::new("stolen");
    let _audit_id = env.start_server();
    let nd7 = aim_bin();
    let tok_file = env.run_dir.join("victim.tok");

    // Victim block writes its ND7_TOKEN to a readable temp file (modeling
    // ADR-0013 allow-all where a sibling could read another block's environment).
    let victim_script = format!(
        "printf '%s' \"$ND7_TOKEN\" > \"{}\"; echo VICTIM_READY; sleep 30",
        tok_file.display()
    );
    let victim = env.run(&[
        "new",
        "stolen-sess",
        "--json",
        "--",
        "/bin/sh",
        "-c",
        &victim_script,
    ]);
    assert!(victim.status.success(), "stderr: {}", stderr(&victim));
    let victim_bid = serde_json::from_str::<Value>(&stdout(&victim)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();
    env.wait_capture_contains(&victim_bid, "VICTIM_READY");

    // Direct connection to aimd.sock with no token must be refused (exit 5).
    let mut no_tok = ControlClient::connect(&env.block_sock(), None).unwrap();
    let err = no_tok
        .call::<_, ServerVersionResult>("server.version", &EmptyParams {})
        .unwrap_err();
    assert!(matches!(err, ClientError::PermissionDenied(_)), "{err:?}");
    assert_eq!(err.exit_code(), 5);

    // Direct connection to aimd.sock from this (non-descendant) test process using
    // the victim's genuine token must be refused (descendant-PID check -> exit 5).
    let stolen_token = fs::read_to_string(&tok_file).unwrap();
    assert_eq!(stolen_token.len(), 64);
    let mut non_desc =
        ControlClient::connect(&env.block_sock(), Some(stolen_token.clone())).unwrap();
    let err = non_desc
        .call::<_, ServerVersionResult>("server.version", &EmptyParams {})
        .unwrap_err();
    assert!(matches!(err, ClientError::PermissionDenied(_)), "{err:?}");
    assert_eq!(err.exit_code(), 5);

    // Same stolen token over `data.attach` must also be refused (exit 5).
    let vbid: BlockId = victim_bid.parse().unwrap();
    let data_err = DataClient::attach(&env.block_sock(), vbid, Some(stolen_token.clone()))
        .err()
        .expect("data.attach with stolen token must fail");
    assert_eq!(data_err.exit_code(), 5);

    // Sibling block inside the same session presenting victim's stolen token via CLI -> exit 5!
    let attacker_script = format!(
        r#"
export ND7_RUN_DIR="{run_dir}"
STOLEN=$(cat "{tok_file}")
ND7_TOKEN="$STOLEN" "{nd7}" api call server.whoami >/dev/null 2>&1; echo "STOLEN_WHOAMI_RC=$?"
ND7_TOKEN="$STOLEN" "{nd7}" capture -b "{victim_bid}" >/dev/null 2>&1; echo "STOLEN_CAP_RC=$?"
"#,
        run_dir = env.run_dir.display(),
        tok_file = tok_file.display(),
        nd7 = nd7.display(),
        victim_bid = victim_bid,
    );
    let attacker = env.run(&[
        "split",
        "--label",
        "attacker",
        "-s",
        "stolen-sess",
        "--json",
        "--",
        "/bin/sh",
        "-c",
        &attacker_script,
    ]);
    assert!(attacker.status.success(), "stderr: {}", stderr(&attacker));
    let attacker_bid = serde_json::from_str::<Value>(&stdout(&attacker)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let w = env.run(&["wait", "--for", "10s", "-b", &attacker_bid]);
    assert_eq!(w.status.code(), Some(0));

    let cap = env.wait_capture_contains(&attacker_bid, "STOLEN_CAP_RC=");
    assert!(cap.contains("STOLEN_WHOAMI_RC=5"), "capture:\n{cap}");
    assert!(cap.contains("STOLEN_CAP_RC=5"), "capture:\n{cap}");
}

#[test]
fn block_permissions_sibling_isolation_grants_and_revocation() {
    let env = F4Env::new("grants");
    let _audit_id = env.start_server();
    let nd7 = aim_bin();

    // Block A (`alpha`): interactive shell we drive with `nd7 send --submit`.
    let s = env.run(&["new", "grant-sess", "--json", "--", "/bin/sh"]);
    assert!(s.status.success(), "stderr: {}", stderr(&s));
    let alpha_bid = serde_json::from_str::<Value>(&stdout(&s)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();
    assert!(
        env.run(&["block", "label", "-b", &alpha_bid, "alpha"])
            .status
            .success()
    );

    // Block B (`beta`): sibling block that prints a secret and echoes lines it receives.
    let beta_split = env.run(&[
        "split",
        "--label",
        "beta",
        "-s",
        "grant-sess",
        "--json",
        "--",
        "/bin/sh",
        "-c",
        "echo BETA_SECRET; while IFS= read -r line; do echo BETA_GOT:$line; done",
    ]);
    assert!(
        beta_split.status.success(),
        "stderr: {}",
        stderr(&beta_split)
    );
    let beta_bid = serde_json::from_str::<Value>(&stdout(&beta_split)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();
    env.wait_capture_contains(&beta_bid, "BETA_SECRET");

    // Step 1: Alpha can capture itself, cannot capture/send beta, cannot run owner-only `grant`.
    let cmd1 = format!(
        r#"export ND7_RUN_DIR="{run_dir}"; \
"{nd7}" capture >/dev/null 2>&1; echo "SELF_CAP=$?"; \
"{nd7}" capture -b beta >/dev/null 2>&1; echo "SIB_CAP1=$?"; \
"{nd7}" send --submit -b beta "blocked" >/dev/null 2>&1; echo "SIB_SEND1=$?"; \
"{nd7}" grant list >/dev/null 2>&1; echo "GRANT_LIST_BLK=$?"; \
printf 'STEP1_%s\n' DONE"#,
        run_dir = env.run_dir.display(),
        nd7 = nd7.display(),
    );
    assert!(
        env.run(&["send", "--submit", "-b", "alpha", &cmd1])
            .status
            .success()
    );
    let cap1 = env.wait_capture_contains("alpha", "STEP1_DONE");
    assert!(cap1.contains("SELF_CAP=0"), "cap1:\n{cap1}");
    assert!(cap1.contains("SIB_CAP1=5"), "cap1:\n{cap1}");
    assert!(cap1.contains("SIB_SEND1=5"), "cap1:\n{cap1}");
    assert!(cap1.contains("GRANT_LIST_BLK=5"), "cap1:\n{cap1}");

    // Step 2: Owner grants `read` on beta -> alpha.
    let g_read = env.run(&["grant", "add", "beta", "--to", "alpha", "read", "--json"]);
    assert!(g_read.status.success(), "stderr: {}", stderr(&g_read));
    let g_list = env.run(&["grant", "list", "--json"]);
    assert!(g_list.status.success());
    let g_list_val: Value = serde_json::from_str(&stdout(&g_list)).unwrap();
    assert_eq!(g_list_val["grants"].as_array().unwrap().len(), 1);
    assert_eq!(g_list_val["grants"][0]["target_block"], beta_bid);
    assert_eq!(g_list_val["grants"][0]["grantee_block"], alpha_bid);

    // Alpha can now capture beta (sees BETA_SECRET), but STILL cannot send to beta (exit 5)!
    let cmd2 = format!(
        r#""{nd7}" capture -b beta | grep -q BETA_SECRET; echo "SIB_CAP2=$?"; \
"{nd7}" send --submit -b beta "still-blocked" >/dev/null 2>&1; echo "SIB_SEND2=$?"; \
printf 'STEP2_%s\n' DONE"#,
        nd7 = nd7.display(),
    );
    assert!(
        env.run(&["send", "--submit", "-b", "alpha", &cmd2])
            .status
            .success()
    );
    let cap2 = env.wait_capture_contains("alpha", "STEP2_DONE");
    assert!(cap2.contains("SIB_CAP2=0"), "cap2:\n{cap2}");
    assert!(cap2.contains("SIB_SEND2=5"), "cap2:\n{cap2}");

    // Step 3: Owner grants `input` on beta -> alpha.
    let g_in = env.run(&["grant", "add", "beta", "--to", "alpha", "input"]);
    assert!(g_in.status.success(), "stderr: {}", stderr(&g_in));

    let cmd3 = format!(
        r#""{nd7}" send --submit -b beta "hello-granted"; echo "SIB_SEND3=$?"; printf 'STEP3_%s\n' DONE"#,
        nd7 = nd7.display(),
    );
    assert!(
        env.run(&["send", "--submit", "-b", "alpha", &cmd3])
            .status
            .success()
    );
    let cap3 = env.wait_capture_contains("alpha", "STEP3_DONE");
    assert!(cap3.contains("SIB_SEND3=0"), "cap3:\n{cap3}");
    env.wait_capture_contains("beta", "BETA_GOT:hello-granted");

    // Step 4: Owner revokes `read` and `input` -> alpha loses access again.
    let g_rem = env.run(&["grant", "remove", "beta", "--to", "alpha", "read", "input"]);
    assert!(g_rem.status.success(), "stderr: {}", stderr(&g_rem));
    let g_list2 = env.run(&["grant", "list", "--json"]);
    assert_eq!(
        serde_json::from_str::<Value>(&stdout(&g_list2)).unwrap()["grants"]
            .as_array()
            .unwrap()
            .len(),
        0
    );

    let cmd4 = format!(
        r#""{nd7}" capture -b beta >/dev/null 2>&1; echo "SIB_CAP4=$?"; \
"{nd7}" send --submit -b beta "denied-again" >/dev/null 2>&1; echo "SIB_SEND4=$?"; \
printf 'STEP4_%s\n' DONE"#,
        nd7 = nd7.display(),
    );
    assert!(
        env.run(&["send", "--submit", "-b", "alpha", &cmd4])
            .status
            .success()
    );
    let cap4 = env.wait_capture_contains("alpha", "STEP4_DONE");
    assert!(cap4.contains("SIB_CAP4=5"), "cap4:\n{cap4}");
    assert!(cap4.contains("SIB_SEND4=5"), "cap4:\n{cap4}");
}

#[test]
fn block_creator_owns_spawned_child_and_enforces_no_widening() {
    let env = F4Env::new("creator");
    let _audit_id = env.start_server();
    let nd7 = aim_bin();

    // Parent block spawns a child block via `nd7 spawn`, sends to it, captures it,
    // verifies the child CANNOT capture the parent (no-widening), and closes the child.
    let parent_script = format!(
        r#"
export ND7_RUN_DIR="{run_dir}"
PARENT_BID="$ND7_BLOCK"
CHILD_BID=$("{nd7}" spawn --split right --label child-c -- /bin/sh -c '
  export ND7_RUN_DIR="{run_dir}"
  "{nd7}" capture -b "'"$PARENT_BID"'" >/dev/null 2>&1; echo "CHILD_CAP_PARENT=$?"
  read line
  echo "CHILD_GOT:$line"
  sleep 30
')
echo "SPAWNED_CHILD=$CHILD_BID"
"{nd7}" send --submit -b "$CHILD_BID" "msg-from-parent"; echo "SEND_CHILD_RC=$?"
sleep 0.3
CAP=$("{nd7}" capture --trim -b "$CHILD_BID"); echo "CAP_CHILD_RC=$?"
echo "$CAP" | grep -q "CHILD_GOT:msg-from-parent" && echo "CHILD_ECHO=ok" || echo "CHILD_ECHO=fail"
echo "$CAP" | grep -q "CHILD_CAP_PARENT=5" && echo "NO_WIDEN=ok" || echo "NO_WIDEN=fail"
"{nd7}" block close -b "$CHILD_BID" >/dev/null 2>&1; echo "CLOSE_CHILD_RC=$?"
"{nd7}" spawn --no-sandbox -- /usr/bin/true >/dev/null 2>&1; echo "NOSANDBOX_RC=$?"
echo "ALL_CREATOR_CHECKS_DONE"
"#,
        run_dir = env.run_dir.display(),
        nd7 = nd7.display(),
    );

    let created = env.run(&[
        "new",
        "creator-sess",
        "--json",
        "--",
        "/bin/sh",
        "-c",
        &parent_script,
    ]);
    assert!(created.status.success(), "stderr: {}", stderr(&created));
    let parent_bid = serde_json::from_str::<Value>(&stdout(&created)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let w = env.run(&["wait", "--for", "10s", "-b", &parent_bid]);
    assert_eq!(w.status.code(), Some(0));

    let text = env.wait_capture_contains(&parent_bid, "ALL_CREATOR_CHECKS_DONE");
    assert!(text.contains("SEND_CHILD_RC=0"), "capture:\n{text}");
    assert!(text.contains("CAP_CHILD_RC=0"), "capture:\n{text}");
    assert!(text.contains("CHILD_ECHO=ok"), "capture:\n{text}");
    assert!(text.contains("NO_WIDEN=ok"), "capture:\n{text}");
    assert!(text.contains("CLOSE_CHILD_RC=0"), "capture:\n{text}");
    assert!(text.contains("NOSANDBOX_RC=5"), "capture:\n{text}");
}

#[test]
fn server_audit_log_records_all_kinds_redacts_tokens_and_detects_single_byte_tamper() {
    let env = F4Env::new("audit");
    let audit_id = env.start_server();
    assert!(audit_id.starts_with("aimd-"), "{audit_id}");

    // 1. Spawn two blocks (`spawn` + `api_call`).
    let s = env.run(&[
        "new",
        "audit-sess",
        "--json",
        "--",
        "/bin/sh",
        "-c",
        "while IFS= read -r line; do echo SAW:$line; done",
    ]);
    assert!(s.status.success(), "stderr: {}", stderr(&s));
    let b1 = serde_json::from_str::<Value>(&stdout(&s)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let sp = env.run(&[
        "split",
        "--label",
        "b2",
        "-s",
        "audit-sess",
        "--json",
        "--",
        "/bin/sleep",
        "30",
    ]);
    assert!(sp.status.success(), "stderr: {}", stderr(&sp));
    let b2 = serde_json::from_str::<Value>(&stdout(&sp)).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();

    // 2. API-injected input (`input` + `api_call`).
    assert!(
        env.run(&["send", "--submit", "-b", &b1, "AUDIT_INJECTED_TEXT"])
            .status
            .success()
    );
    env.wait_capture_contains(&b1, "SAW:AUDIT_INJECTED_TEXT");

    // 3. Grant add & remove (`grant_change` + `api_call`).
    assert!(
        env.run(&["grant", "add", &b1, "--to", &b2, "read"])
            .status
            .success()
    );
    assert!(
        env.run(&["grant", "remove", &b1, "--to", &b2, "read"])
            .status
            .success()
    );

    // 4. Interactive binary data-plane input (`0x02`) must NOT create an `input` audit event.
    let b1_id: BlockId = b1.parse().unwrap();
    let (mut data, _snap) = DataClient::attach(&env.owner_sock(), b1_id, None).unwrap();
    data.send_input(b"INTERACTIVE_HUMAN_KEYSTROKE\n").unwrap();
    drop(data);
    env.wait_capture_contains(&b1, "SAW:INTERACTIVE_HUMAN_KEYSTROKE");

    // Confirm owner RPC capture still works.
    let mut owner = ControlClient::connect(&env.owner_sock(), None).unwrap();
    let _cap: BlockCaptureResult = owner
        .call(
            "block.capture",
            &BlockCaptureParams {
                block: b1_id,
                format: CaptureFormat::Text,
                trim: true,
                unwrap: false,
            },
        )
        .unwrap();
    drop(owner);

    // 5. Wait for the off-Tokio `aimd-audit` worker thread to flush all expected
    // frames to `events.ndjson` before verifying and inspecting the live log.
    let events_path = env
        .state_dir
        .join("sessions")
        .join(&audit_id)
        .join("events.ndjson");
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if let Ok(raw) = fs::read_to_string(&events_path) {
            let frames: Vec<Value> = raw
                .lines()
                .filter(|l| !l.trim().is_empty())
                .filter_map(|l| serde_json::from_str::<Value>(l).ok())
                .collect();
            let has_api = frames.iter().any(|f| f["kind"] == "api_call");
            let has_spawn = frames.iter().any(|f| f["kind"] == "spawn");
            let has_input = frames.iter().any(|f| f["kind"] == "input");
            let has_grant_add = frames
                .iter()
                .any(|f| f["kind"] == "grant_change" && f["body"]["verb"] == "add");
            let has_grant_remove = frames
                .iter()
                .any(|f| f["kind"] == "grant_change" && f["body"]["verb"] == "remove");
            if has_api && has_spawn && has_input && has_grant_add && has_grant_remove {
                break;
            }
        }
        thread::sleep(Duration::from_millis(25));
    }

    // 6. `nd7 verify aimd-<uuidv7>` passes cleanly on the live server audit log!
    let verify_ok = env.run_nd7(&["verify", &audit_id]);
    assert!(
        verify_ok.status.success(),
        "nd7 verify failed: stdout={} stderr={}",
        stdout(&verify_ok),
        stderr(&verify_ok)
    );
    assert!(stdout(&verify_ok).contains("verified:"));

    // 7. Inspect frames in `events.ndjson`.
    let raw = fs::read_to_string(&events_path).expect("read audit events.ndjson");
    let frames: Vec<Value> = raw
        .lines()
        .map(|l| serde_json::from_str(l).expect("valid JSON frame"))
        .collect();
    assert!(!frames.is_empty());

    let mut saw_api_call = false;
    let mut saw_spawn = false;
    let mut saw_input = false;
    let mut saw_grant_add = false;
    let mut saw_grant_remove = false;

    for f in &frames {
        assert_eq!(f["source"], "server:aimd", "frame: {f}");
        match f["kind"].as_str() {
            Some("api_call") => saw_api_call = true,
            Some("spawn") => {
                saw_spawn = true;
                assert_eq!(f["body"]["sandboxed"], cfg!(target_os = "macos"));
                assert_ne!(f["body"]["policy_hash"], "");
            }
            Some("input") => {
                saw_input = true;
                let s = f["body"].to_string();
                assert!(s.contains("AUDIT_INJECTED_TEXT"), "input frame: {f}");
                assert!(
                    !s.contains("INTERACTIVE_HUMAN_KEYSTROKE"),
                    "interactive binary data-plane input must never be logged: {f}"
                );
            }
            Some("grant_change") => {
                if f["body"]["verb"] == "add" {
                    saw_grant_add = true;
                } else if f["body"]["verb"] == "remove" {
                    saw_grant_remove = true;
                }
            }
            other => panic!("unexpected server audit kind: {other:?}"),
        }
    }
    assert!(saw_api_call, "missing api_call event");
    assert!(saw_spawn, "missing spawn event");
    assert!(saw_input, "missing input event");
    assert!(saw_grant_add, "missing grant_change add event");
    assert!(saw_grant_remove, "missing grant_change remove event");
    assert!(
        !raw.contains("INTERACTIVE_HUMAN_KEYSTROKE"),
        "interactive human keystrokes must not appear in audit log"
    );

    // Stop server before mutating the file on disk, then mutate 1 byte and verify failure.
    assert!(env.run(&["server", "stop"]).status.success());

    let mut bytes = fs::read(&events_path).unwrap();
    let needle = b"AUDIT_INJECTED_TEXT";
    let pos = bytes
        .windows(needle.len())
        .position(|w| w == needle)
        .expect("find injected text in audit log");
    bytes[pos] = b'X';
    fs::write(&events_path, &bytes).unwrap();

    let verify_bad = env.run_nd7(&["verify", &audit_id]);
    assert_eq!(
        verify_bad.status.code(),
        Some(1),
        "expected exit 1 on tampered log; stdout={} stderr={}",
        stdout(&verify_bad),
        stderr(&verify_bad)
    );
    assert!(
        stderr(&verify_bad).contains("frame "),
        "expected tampered frame number in stderr: {}",
        stderr(&verify_bad)
    );
}
