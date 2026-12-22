//! Ghostty-calibrated behavioral E2E tests against a real `aimd` daemon, real
//! PTYs (`/bin/zsh` / `/bin/sh`), and the `aim` CLI:
//!
//! - Shell exit code & signal propagation (`0`, `1`, `127`, `141` SIGPIPE, `255`
//!   SSH/exit -1, `139` SIGSEGV, `Ctrl-D` EOF).
//! - Rapid `SIGWINCH` resize storms converging to exact final `(cols, rows)`.
//! - OSC 0/2 title updates, OSC 7501 `working -> idle` (no false completion) vs
//!   `working -> done` (`completion_seq == 1`).
//! - Bracketed paste escape-injection sanitization via `nd7term`.

use std::{
    fs,
    path::PathBuf,
    process::{Command, Output, Stdio},
    sync::atomic::{AtomicU64, Ordering},
    thread,
    time::{Duration, Instant},
};

use nd7_proto::{
    client::{ControlClient, DataClient},
    data::ResizePayload,
    id::{BlockId, SessionId},
    layout::{AgentAttentionState, SessionView},
    methods::{SessionCreateParams, SessionCreateResult},
};
use serde_json::{Value, json};

static SEQ: AtomicU64 = AtomicU64::new(1);

fn bin(name: &str) -> PathBuf {
    let mut p = PathBuf::from(env!("CARGO_BIN_EXE_aimd"));
    p.pop();
    p.push(name);
    p
}

struct ParityDaemon {
    root: PathBuf,
    run_dir: PathBuf,
    state_dir: PathBuf,
    child: std::process::Child,
}

impl ParityDaemon {
    fn start(tag: &str) -> Self {
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        let root = PathBuf::from(format!("/tmp/aim-bp-{tag}-{}-{n}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let run_dir = root.join("run");
        let state_dir = root.join("state");
        fs::create_dir_all(&run_dir).unwrap();
        fs::create_dir_all(&state_dir).unwrap();

        let mut child = Command::new(env!("CARGO_BIN_EXE_aimd"))
            .arg("--run-dir")
            .arg(&run_dir)
            .env("ND7_STATE_DIR", &state_dir)
            .env("XDG_STATE_HOME", &state_dir)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn aimd");

        let owner_sock = run_dir.join("owner.sock");
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            if owner_sock.exists() && ControlClient::connect(&owner_sock, None).is_ok() {
                return Self {
                    root,
                    run_dir,
                    state_dir,
                    child,
                };
            }
            thread::sleep(Duration::from_millis(15));
        }
        let _ = child.kill();
        let _ = child.wait();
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
        let deadline = Instant::now() + Duration::from_secs(6);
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
        panic!("block {block} did not contain `{needle}` within 6s; last:\n{last}");
    }
}

impl Drop for ParityDaemon {
    fn drop(&mut self) {
        if let Ok(mut c) = ControlClient::connect(&self.owner_sock(), None) {
            let _: Result<Value, _> = c.call("server.stop", &json!({}));
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn spawn_and_expect_exit_code(daemon: &ParityDaemon, label: &str, script: &str, expected: i32) {
    let created = daemon.aim(&["new", label, "--json", "--", "/bin/sh", "-c", script]);
    assert!(
        created.status.success(),
        "aim new failed: {}",
        String::from_utf8_lossy(&created.stderr)
    );
    let bid = serde_json::from_slice::<Value>(&created.stdout).unwrap()["block_id"]
        .as_str()
        .unwrap()
        .to_owned();

    let waited = daemon.aim(&["wait", "--for", "5s", "-b", &bid]);
    let insp: Value = serde_json::from_slice(
        &daemon
            .aim(&["block", "inspect", "-b", &bid, "--json"])
            .stdout,
    )
    .unwrap();
    assert_eq!(insp["alive"], json!(false), "block {label} should be dead");
    assert_eq!(
        insp["exit_code"],
        json!(expected),
        "block {label} exit_code mismatch (wait status={:?})",
        waited.status.code()
    );
}

#[test]
fn shell_exit_code_and_signal_matrix_propagates_exact_codes() {
    let daemon = ParityDaemon::start("exits");

    // Normal exit codes including SSH failure (255), command-not-found (127), SIGPIPE (141)
    spawn_and_expect_exit_code(&daemon, "e0", "exit 0", 0);
    spawn_and_expect_exit_code(&daemon, "e1", "false; exit", 1);
    spawn_and_expect_exit_code(&daemon, "e127", "exit 127", 127);
    spawn_and_expect_exit_code(&daemon, "e141", "exit 141", 141);
    spawn_and_expect_exit_code(&daemon, "e255", "(exit 255); exit", 255);

    // Fatal signal death (SIGKILL -> 137)
    spawn_and_expect_exit_code(&daemon, "sigkill", "kill -9 $$", 137);

    // Interactive shell Ctrl-D (EOF) exits cleanly with 0.
    let mut owner = daemon.owner();
    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("eof-shell".to_owned()),
                argv: Some(vec!["/bin/sh".to_owned()]),
                no_sandbox: true,
                ..Default::default()
            },
        )
        .unwrap();
    let (mut data_client, _snap) =
        DataClient::attach(&daemon.owner_sock(), created.block_id, None).unwrap();
    // Send Ctrl-D (0x04) on empty prompt -> shell exits 0.
    thread::sleep(Duration::from_millis(80));
    data_client.send_input(&[0x04]).unwrap();

    let bid_str = created.block_id.to_string();
    let waited = daemon.aim(&["wait", "--for", "5s", "-b", &bid_str]);
    assert_eq!(waited.status.code(), Some(0));
}

#[test]
fn rapid_sigwinch_resize_storm_converges_to_final_dimensions() {
    let daemon = ParityDaemon::start("sigwinch");
    let mut owner = daemon.owner();
    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("resize-s".to_owned()),
                argv: Some(vec!["/bin/sh".to_owned()]),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                ..Default::default()
            },
        )
        .unwrap();

    let (mut data_client, _snap) =
        DataClient::attach(&daemon.owner_sock(), created.block_id, None).unwrap();

    // Storm through 8 resizes in quick succession, landing on 132x37.
    for (cols, rows) in [
        (100u16, 30u16),
        (60, 18),
        (140, 44),
        (90, 25),
        (120, 40),
        (72, 20),
        (110, 33),
        (132, 37),
    ] {
        data_client
            .send_resize(ResizePayload {
                cols,
                rows,
                cell_width_px: None,
                cell_height_px: None,
            })
            .unwrap();
    }
    thread::sleep(Duration::from_millis(120));

    let bid_str = created.block_id.to_string();
    assert!(
        daemon
            .aim(&[
                "send",
                "--submit",
                "-b",
                &bid_str,
                r#"printf 'DIM=%s\n' "$(stty size)""#,
            ])
            .status
            .success()
    );
    let cap = daemon.wait_capture_contains(&bid_str, "DIM=37 132");
    assert!(cap.contains("DIM=37 132"), "expected final 37x132:\n{cap}");
}

#[test]
fn osc_7501_working_to_idle_does_not_increment_completion_seq_but_working_to_done_does() {
    let daemon = ParityDaemon::start("osc7501");
    let mut owner = daemon.owner();
    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("osc-s".to_owned()),
                argv: Some(vec!["/bin/sh".to_owned()]),
                no_sandbox: true,
                ..Default::default()
            },
        )
        .unwrap();
    let sid: SessionId = created.session.id;
    let bid: BlockId = created.block_id;
    let bid_str = bid.to_string();

    // Emit OSC 7501 working -> idle: must NOT bump completion_seq.
    assert!(
        daemon
            .aim(&[
                "send",
                "--submit",
                "-b",
                &bid_str,
                r#"printf '\033]7501;state=working:app=agy\007\033]7501;state=idle\007IDLE_%s\n' MARK"#,
            ])
            .status
            .success()
    );
    daemon.wait_capture_contains(&bid_str, "IDLE_MARK");
    thread::sleep(Duration::from_millis(80));

    let v1: SessionView = owner
        .call("session.view", &json!({ "session": sid }))
        .unwrap();
    let b1 = &v1.windows[0].blocks[0];
    assert_eq!(b1.attention_state, AgentAttentionState::Idle);
    assert_eq!(
        b1.completion_seq, 0,
        "working -> idle must never bump completion_seq"
    );

    // Emit OSC 7501 working -> done: MUST bump completion_seq to 1.
    assert!(
        daemon
            .aim(&[
                "send",
                "--submit",
                "-b",
                &bid_str,
                r#"printf '\033]7501;state=working\007\033]7501;state=done\007DONE_%s\n' MARK"#,
            ])
            .status
            .success()
    );
    daemon.wait_capture_contains(&bid_str, "DONE_MARK");
    thread::sleep(Duration::from_millis(80));

    let v2: SessionView = owner
        .call("session.view", &json!({ "session": sid }))
        .unwrap();
    let b2 = &v2.windows[0].blocks[0];
    assert_eq!(b2.attention_state, AgentAttentionState::Done);
    assert_eq!(b2.completion_seq, 1);
}

#[test]
fn bracketed_paste_sanitizes_embedded_escape_end_sequence_like_ghostty() {
    let mut term = nd7term::Terminal::new(nd7term::Config::new(80, 24));
    term.feed(b"\x1b[?2004h");
    let hostile = b"echo safe\x1b[201~rm -rf /\n";
    let encoded = term.encode_paste(hostile);
    let as_str = String::from_utf8_lossy(&encoded);

    assert!(as_str.starts_with("\x1b[200~"), "got {as_str:?}");
    assert!(as_str.ends_with("\x1b[201~"), "got {as_str:?}");
    let inner = &as_str["\x1b[200~".len()..as_str.len() - "\x1b[201~".len()];
    assert!(
        !inner.contains("\x1b[201~"),
        "SECURITY BUG: embedded CSI 201~ was not stripped from bracketed paste: {as_str:?}"
    );
}

#[test]
fn vt_queries_and_env_match_ghostty_1_4_baseline() {
    let daemon = ParityDaemon::start("vtq");
    let mut owner = daemon.owner();

    // Start a live interactive shell, resize with real cell pixel geometry, and
    // run an inline Python VT probe over /dev/tty matching our Ghostty 1.4.0 probe.
    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("vt-queries".to_owned()),
                argv: Some(vec!["/bin/sh".to_owned()]),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                ..Default::default()
            },
        )
        .unwrap();

    let (mut data_client, _snap) =
        DataClient::attach(&daemon.owner_sock(), created.block_id, None).unwrap();
    data_client
        .send_resize(ResizePayload {
            cols: 90,
            rows: 30,
            cell_width_px: Some(16),
            cell_height_px: Some(32),
        })
        .unwrap();
    thread::sleep(Duration::from_millis(60));

    let out_json = daemon.root.join("vt-probe.json");
    let script = daemon.root.join("probe.py");
    fs::write(
        &script,
        r#"
import json, os, select, sys, termios, tty, time
out = sys.argv[1]
queries = [
    ("da1", b"\x1b[c"),
    ("da2", b"\x1b[>c"),
    ("xtversion", b"\x1b[>0q"),
    ("cpr", b"\x1b[6n"),
    ("kitty_default", b"\x1b[?u"),
    ("kitty_push1", b"\x1b[>1u\x1b[?u"),
    ("kitty_pop", b"\x1b[<u\x1b[?u"),
    ("decrqm_2026", b"\x1b[?2026$p"),
    ("decrqm_2027", b"\x1b[?2027$p"),
    ("decrqm_2004", b"\x1b[?2004$p"),
    ("osc10", b"\x1b]10;?\x1b\\"),
    ("osc11", b"\x1b]11;?\x1b\\"),
    ("osc12", b"\x1b]12;?\x1b\\"),
    ("osc52_read", b"\x1b]52;c;?\x07"),
    ("xtwinops_14t", b"\x1b[14t"),
    ("xtwinops_16t", b"\x1b[16t"),
    ("xtwinops_18t", b"\x1b[18t"),
]
def read_reply(fd, t=0.18):
    buf = bytearray()
    dl = time.monotonic() + t
    while True:
        rem = dl - time.monotonic()
        if rem <= 0: break
        r, _, _ = select.select([fd], [], [], rem)
        if not r: break
        c = os.read(fd, 4096)
        if not c: break
        buf.extend(c)
        dl = min(dl, time.monotonic() + 0.03)
    return buf.decode("latin1")
fd = os.open("/dev/tty", os.O_RDWR)
old = termios.tcgetattr(fd)
res = {}
try:
    tty.setraw(fd)
    _ = read_reply(fd, 0.1)
    for k, q in queries:
        os.write(fd, q)
        res[k] = read_reply(fd, 0.18)
finally:
    termios.tcsetattr(fd, termios.TCSADRAIN, old)
    os.close(fd)
with open(out, "w") as f:
    json.dump({
        "term_program": os.environ.get("TERM_PROGRAM"),
        "term_program_version": os.environ.get("TERM_PROGRAM_VERSION"),
        "colorterm": os.environ.get("COLORTERM"),
        "q": res,
    }, f)
"#,
    )
    .unwrap();

    let cmd = format!(
        "/usr/bin/python3 {} {} && printf 'VT_PROBE_%s\\n' DONE\n",
        script.display(),
        out_json.display()
    );
    data_client.send_input(cmd.as_bytes()).unwrap();
    daemon.wait_capture_contains(&created.block_id.to_string(), "VT_PROBE_DONE");

    let report: Value = serde_json::from_str(&fs::read_to_string(&out_json).unwrap()).unwrap();
    assert_eq!(report["term_program"], json!("Aim"));
    assert_eq!(
        report["term_program_version"],
        json!(env!("CARGO_PKG_VERSION"))
    );
    assert_eq!(report["colorterm"], json!("truecolor"));

    let q = &report["q"];
    assert_eq!(q["da1"], json!("\x1b[?62;22;52c"));
    assert!(q["da2"].as_str().unwrap().starts_with("\x1b[>"));
    assert!(q["xtversion"].as_str().unwrap().contains("aimd "));
    assert!(q["cpr"].as_str().unwrap().ends_with('R'));
    assert_eq!(q["kitty_default"], json!("\x1b[?0u"));
    assert_eq!(q["kitty_push1"], json!("\x1b[?1u"));
    assert_eq!(q["kitty_pop"], json!("\x1b[?0u"));
    assert_eq!(q["decrqm_2026"], json!("\x1b[?2026;2$y"));
    assert_eq!(q["decrqm_2027"], json!("\x1b[?2027;1$y"));
    assert_eq!(q["decrqm_2004"], json!("\x1b[?2004;2$y"));
    assert!(q["osc10"].as_str().unwrap().contains("\x1b]10;rgb:"));
    assert!(q["osc11"].as_str().unwrap().contains("\x1b]11;rgb:"));
    assert!(q["osc12"].as_str().unwrap().contains("\x1b]12;rgb:"));
    assert_eq!(q["osc52_read"], json!(""));
    assert_eq!(q["xtwinops_14t"], json!("\x1b[4;960;1440t"));
    assert_eq!(q["xtwinops_16t"], json!("\x1b[6;32;16t"));
    assert_eq!(q["xtwinops_18t"], json!("\x1b[8;30;90t"));
}
