//! End-to-end tests for Chrome-style session persistence and restoration across
//! `aimd` restarts, `SIGKILL` crashes, coding agent resumption, `--no-restore`,
//! and `server.stop { discard: true }`.

use std::{
    collections::BTreeMap,
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use nd7_proto::{
    client::ControlClient,
    layout::{AgentAttentionState, LayoutNode, SessionView, SplitSide},
    methods::{
        BlockCaptureParams, BlockCaptureResult, BlockReportStatusParams, CaptureFormat,
        EmptyParams, ServerSnapshotResult, ServerStopParams, ServerStopResult, SessionCreateParams,
        SessionCreateResult, SessionListResult, SessionNewSplitParams, SessionNewSplitResult,
        SessionNewWindowParams, SessionNewWindowResult, SessionViewParams,
    },
};

struct PersistDaemon {
    root: PathBuf,
    run_dir: PathBuf,
    state_dir: PathBuf,
    extra_path: Option<PathBuf>,
    override_path: Option<String>,
    override_home: bool,
    child: Option<Child>,
}

impl PersistDaemon {
    fn new(tag: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = PathBuf::from("/tmp").join(format!(
            "aimp-{tag}-{}-{}",
            std::process::id(),
            nanos % 1_000_000_000
        ));
        let run_dir = root.join("run");
        let state_dir = root.join("state");
        fs::create_dir_all(&run_dir).unwrap();
        fs::create_dir_all(&state_dir).unwrap();
        Self {
            root,
            run_dir,
            state_dir,
            extra_path: None,
            override_path: None,
            override_home: false,
            child: None,
        }
    }

    fn owner_sock(&self) -> PathBuf {
        self.run_dir.join("owner.sock")
    }

    fn start(&mut self, extra_args: &[&str]) {
        assert!(self.child.is_none(), "daemon already running");
        let bin = env!("CARGO_BIN_EXE_aimd");
        let mut cmd = Command::new(bin);
        cmd.args([
            "--run-dir",
            self.run_dir.to_str().unwrap(),
            "--state-dir",
            self.state_dir.to_str().unwrap(),
        ])
        .args(extra_args)
        .env("AIM_CONFIG", self.root.join("missing-config.toml"))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());

        if self.override_home {
            cmd.env("HOME", &self.root);
        }
        if let Some(ref forced) = self.override_path {
            cmd.env("PATH", forced);
        } else if let Some(ref extra) = self.extra_path {
            let orig = std::env::var("PATH").unwrap_or_default();
            cmd.env("PATH", format!("{}:{orig}", extra.display()));
        }

        let child = cmd.spawn().expect("spawn aimd");
        self.child = Some(child);

        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            if self.owner_sock().exists()
                && ControlClient::connect(&self.owner_sock(), None).is_ok()
            {
                return;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        panic!(
            "aimd did not bind {} within 5s",
            self.owner_sock().display()
        );
    }

    fn owner(&self) -> ControlClient {
        ControlClient::connect(&self.owner_sock(), None).expect("connect owner.sock")
    }

    fn stop_graceful(&mut self, discard: bool) {
        let mut client = self.owner();
        let res: ServerStopResult = client
            .call("server.stop", &ServerStopParams { discard })
            .expect("server.stop");
        assert!(res.stopped);
        drop(client);
        if let Some(mut child) = self.child.take() {
            let status = child.wait().expect("wait aimd");
            assert!(status.success(), "aimd exited non-zero: {status}");
        }
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline && self.owner_sock().exists() {
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    fn kill_sigkill(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }

    fn wait_capture_contains(&self, block_id: nd7_proto::id::BlockId, needle: &str) -> String {
        let mut client = self.owner();
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut last = String::new();
        while Instant::now() < deadline {
            let cap: BlockCaptureResult = client
                .call(
                    "block.capture",
                    &BlockCaptureParams {
                        block: block_id,
                        format: CaptureFormat::Text,
                        trim: true,
                        unwrap: false,
                    },
                )
                .expect("block.capture");
            if cap.content.contains(needle) {
                return cap.content;
            }
            last = cap.content;
            std::thread::sleep(Duration::from_millis(40));
        }
        panic!("block {block_id} never captured `{needle}`; last:\n{last}");
    }
}

impl Drop for PersistDaemon {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn canonical_str(p: &Path) -> String {
    fs::canonicalize(p)
        .unwrap_or_else(|_| p.to_path_buf())
        .to_string_lossy()
        .into_owned()
}

#[test]
fn graceful_stop_and_restart_restores_ids_splits_cwds_and_silent_scrollback() {
    let mut daemon = PersistDaemon::new("graceful");
    let work_a = daemon.root.join("proj-a");
    let work_b = daemon.root.join("proj-b");
    fs::create_dir_all(&work_a).unwrap();
    fs::create_dir_all(&work_b).unwrap();
    let work_a_str = canonical_str(&work_a);
    let work_b_str = canonical_str(&work_b);

    daemon.start(&[]);
    let mut owner = daemon.owner();

    let s1: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("Backend".to_owned()),
                cwd: Some(work_a_str.clone()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "echo SCROLLBACK_MARKER_ALPHA; sleep 30".to_owned(),
                ]),
                cols: Some(90),
                rows: Some(28),
                no_sandbox: true,
                ..Default::default()
            },
        )
        .expect("session.create");

    let split: SessionNewSplitResult = owner
        .call(
            "session.new_split",
            &SessionNewSplitParams {
                block: s1.block_id,
                direction: SplitSide::Right,
                ratio: Some(0.35),
                label: Some("Logs".to_owned()),
                cwd: Some(work_b_str.clone()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "echo SCROLLBACK_MARKER_BETA; sleep 30".to_owned(),
                ]),
                cols: Some(90),
                rows: Some(28),
                no_sandbox: true,
                focus: true,
                sandbox_policy: None,
                env: BTreeMap::new(),
            },
        )
        .expect("session.new_split");

    let win2: SessionNewWindowResult = owner
        .call(
            "session.new_window",
            &SessionNewWindowParams {
                session: s1.session.id,
                label: Some("Tab Two".to_owned()),
                cwd: Some(work_a_str.clone()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "echo TAB_TWO_MARKER; sleep 30".to_owned(),
                ]),
                cols: Some(90),
                rows: Some(28),
                no_sandbox: true,
                focus: false,
                sandbox_policy: None,
                env: BTreeMap::new(),
            },
        )
        .expect("session.new_window");

    daemon.wait_capture_contains(s1.block_id, "SCROLLBACK_MARKER_ALPHA");
    daemon.wait_capture_contains(split.block_id, "SCROLLBACK_MARKER_BETA");
    daemon.wait_capture_contains(win2.block_id, "TAB_TWO_MARKER");
    drop(owner);

    // Stop cleanly (triggers synchronous final snapshot) and restart.
    daemon.stop_graceful(false);
    daemon.start(&[]);

    let mut owner = daemon.owner();
    let list: SessionListResult = owner
        .call("session.list", &EmptyParams {})
        .expect("session.list");
    assert_eq!(list.sessions.len(), 1);
    assert_eq!(list.sessions[0].id, s1.session.id);
    assert_eq!(list.sessions[0].label.as_deref(), Some("Backend"));
    assert_eq!(list.sessions[0].window_count, 2);
    assert_eq!(list.sessions[0].block_count, 3);

    let view: SessionView = owner
        .call(
            "session.view",
            &SessionViewParams {
                session: s1.session.id,
            },
        )
        .expect("session.view");
    assert_eq!(view.active_window, s1.window_id);
    assert_eq!(view.windows.len(), 2);

    let w0 = &view.windows[0];
    assert_eq!(w0.id, s1.window_id);
    assert_eq!(w0.focused_block, split.block_id);
    match &w0.layout {
        LayoutNode::Split { ratio, .. } => {
            assert!((*ratio - 0.35).abs() < 0.01, "ratio drifted: {ratio}");
        }
        other => panic!("expected split layout, got {other:?}"),
    }
    let b0 = w0.blocks.iter().find(|b| b.id == s1.block_id).unwrap();
    let b1 = w0.blocks.iter().find(|b| b.id == split.block_id).unwrap();
    assert_eq!(b0.cwd, work_a_str);
    assert_eq!(b1.cwd, work_b_str);
    assert_eq!(b1.label.as_deref(), Some("Logs"));

    let w1 = &view.windows[1];
    assert_eq!(w1.id, win2.window_id);
    assert_eq!(w1.label.as_deref(), Some("Tab Two"));

    // Silent pre-hydrated scrollback must contain previous markers and NO restore divider.
    let cap0 = daemon.wait_capture_contains(s1.block_id, "SCROLLBACK_MARKER_ALPHA");
    assert!(!cap0.contains("Session restored"));
    let cap1 = daemon.wait_capture_contains(split.block_id, "SCROLLBACK_MARKER_BETA");
    assert!(!cap1.contains("Session restored"));
    let cap2 = daemon.wait_capture_contains(win2.block_id, "TAB_TWO_MARKER");
    assert!(!cap2.contains("Session restored"));

    // Verify `--no-restore` starts empty WITHOUT deleting the saved snapshot.
    drop(owner);
    daemon.stop_graceful(false);
    daemon.start(&["--no-restore", "--no-save"]);
    let mut owner = daemon.owner();
    let empty_list: SessionListResult = owner
        .call("session.list", &EmptyParams {})
        .expect("session.list");
    assert!(empty_list.sessions.is_empty());
    drop(owner);
    daemon.stop_graceful(false);

    // Next normal start still sees the preserved snapshot!
    daemon.start(&[]);
    let mut owner = daemon.owner();
    let restored_again: SessionListResult = owner
        .call("session.list", &EmptyParams {})
        .expect("session.list");
    assert_eq!(restored_again.sessions.len(), 1);
    drop(owner);

    // `server.stop { discard: true }` removes saved state so restart is clean.
    daemon.stop_graceful(true);
    daemon.start(&[]);
    let mut owner = daemon.owner();
    let after_discard: SessionListResult = owner
        .call("session.list", &EmptyParams {})
        .expect("session.list");
    assert!(after_discard.sessions.is_empty());
}

#[test]
fn sigkill_crash_recovers_from_snapshot_and_resumes_coding_agent() {
    let mut daemon = PersistDaemon::new("crash-agent");
    let fake_bin = daemon.root.join("fake-bin");
    let work_dir = daemon.root.join("repo");
    fs::create_dir_all(&fake_bin).unwrap();
    fs::create_dir_all(&work_dir).unwrap();
    let work_dir_str = canonical_str(&work_dir);

    // Stub `claude` binary that prints its arguments & CLAUDE_CONFIG_DIR so we
    // can assert exact resume invocation after SIGKILL recovery.
    let stub = fake_bin.join("claude");
    fs::write(
        &stub,
        "#!/bin/sh\necho \"CLAUDE_RESUMED args=[$*] cfg=[$CLAUDE_CONFIG_DIR] cwd=[$(pwd)]\"\nsleep 30\n",
    )
    .unwrap();
    fs::set_permissions(&stub, fs::Permissions::from_mode(0o755)).unwrap();
    daemon.extra_path = Some(fake_bin);

    daemon.start(&[]);
    let mut owner = daemon.owner();

    let mut env = BTreeMap::new();
    env.insert(
        "CLAUDE_CONFIG_DIR".to_owned(),
        "/tmp/claude-personal".to_owned(),
    );
    env.insert(
        "ANTHROPIC_API_KEY".to_owned(),
        "must-not-persist".to_owned(),
    );

    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("Agent".to_owned()),
                cwd: Some(work_dir_str.clone()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "echo BEFORE_CRASH_OUTPUT; sleep 30".to_owned(),
                ]),
                cols: Some(100),
                rows: Some(30),
                no_sandbox: true,
                env,
                ..Default::default()
            },
        )
        .expect("session.create");
    daemon.wait_capture_contains(created.block_id, "BEFORE_CRASH_OUTPUT");

    // Report Claude agent session ID (just like Aim's agent hooks do).
    let _: nd7_proto::layout::BlockView = owner
        .call(
            "block.report_status",
            &BlockReportStatusParams {
                block: created.block_id,
                state: AgentAttentionState::Working,
                agent: Some("claude".to_owned()),
                agent_session_id: Some("sess-uuid-42".to_owned()),
            },
        )
        .expect("block.report_status");

    // Flush an immediate snapshot via RPC, then simulate sudden SIGKILL crash!
    let snap: ServerSnapshotResult = owner
        .call("server.snapshot", &EmptyParams {})
        .expect("server.snapshot");
    assert_eq!(snap.sessions, 1);
    assert_eq!(snap.blocks, 1);
    assert!(snap.vt_bytes > 0);
    drop(owner);

    daemon.kill_sigkill();
    daemon.start(&[]);

    // Verify pre-crash scrollback AND automatic `claude --resume sess-uuid-42` invocation!
    // (Note: aimd's Claude launcher also injects Aim's hooks/settings flags, which may wrap across
    // terminal columns, so check the unwrapped output.)
    let cap = daemon.wait_capture_contains(created.block_id, "cfg=[/tmp/claude-personal]");
    let flat: String = cap.lines().collect();
    assert!(cap.contains("BEFORE_CRASH_OUTPUT"), "cap:\n{cap}");
    assert!(flat.contains("CLAUDE_RESUMED"), "flat:\n{flat}");
    assert!(flat.contains("--resume sess-uuid-42"), "flat:\n{flat}");
    assert!(flat.contains("cfg=[/tmp/claude-personal]"), "flat:\n{flat}");
    assert!(
        flat.contains(&format!("cwd=[{work_dir_str}]")),
        "flat:\n{flat}"
    );
    assert!(!flat.contains("must-not-persist"), "secret leaked:\n{flat}");
}

#[test]
fn legacy_snapshot_without_explicit_no_sandbox_restores_unsandboxed_blocks_unsandboxed() {
    let mut daemon = PersistDaemon::new("legacy");
    let work_dir = daemon.root.join("legacy-work");
    std::fs::create_dir_all(&work_dir).unwrap();
    let work_dir_str = std::fs::canonicalize(&work_dir)
        .unwrap()
        .to_string_lossy()
        .into_owned();

    daemon.start(&[]);
    let mut owner = daemon.owner();
    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("Plain".to_owned()),
                cwd: Some(work_dir_str),
                argv: Some(vec!["/bin/sh".to_owned(), "-c".to_owned(), "sleep 30".to_owned()]),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                sandbox_policy: None,
                env: BTreeMap::new(),
            },
        )
        .expect("session.create");
    let snap: ServerSnapshotResult = owner
        .call("server.snapshot", &EmptyParams {})
        .expect("server.snapshot");
    drop(owner);
    daemon.stop_graceful(false);

    // Strip `explicit_no_sandbox` from state.json to simulate a pre-canary.13 snapshot.
    let snap_path = std::path::PathBuf::from(&snap.path);
    let mut json: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&snap_path).unwrap()).unwrap();
    let block_obj = json["sessions"][0]["windows"][0]["blocks"][0]
        .as_object_mut()
        .unwrap();
    assert_eq!(block_obj.get("sandboxed"), Some(&serde_json::json!(false)));
    assert_eq!(
        block_obj.remove("explicit_no_sandbox"),
        Some(serde_json::json!(true))
    );
    std::fs::write(&snap_path, serde_json::to_vec_pretty(&json).unwrap()).unwrap();

    daemon.start(&[]);
    let mut owner = daemon.owner();
    let view: SessionView = owner
        .call(
            "session.view",
            &SessionViewParams {
                session: created.session.id,
            },
        )
        .expect("session.view");
    let restored = view.windows[0]
        .blocks
        .iter()
        .find(|b| b.id == created.block_id)
        .unwrap();
    assert!(
        !restored.sandboxed,
        "legacy unsandboxed block must remain unsandboxed across upgrade"
    );
}

#[test]
fn block_respawn_sandboxes_unsandboxed_pane_and_resumes_active_claude_in_shell_wrapper() {
    let mut daemon = PersistDaemon::new("respawn-resume");
    let work_dir = daemon.root.join("project");
    let bin_dir = daemon.root.join("bin");
    fs::create_dir_all(&work_dir).unwrap();
    fs::create_dir_all(&bin_dir).unwrap();
    let work_dir_str = fs::canonicalize(&work_dir)
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let bin_dir_str = fs::canonicalize(&bin_dir)
        .unwrap()
        .to_string_lossy()
        .into_owned();

    // Fake `claude` binary that records whether it was invoked with `--resume`,
    // prints its env + args, and exits cleanly when given `--resume` so we also
    // verify the shell wrapper drops cleanly into an interactive login shell.
    let fake_claude = PathBuf::from(&bin_dir_str).join("claude");
    fs::write(
        &fake_claude,
        "#!/bin/sh\nif echo \"$*\" | grep -q -- '--resume'; then\n  echo \"RESPAWN_CLAUDE_RESUMED args=[$*] cfg=[$CLAUDE_CONFIG_DIR] cwd=[$(pwd)]\"\n  exit 0\nelse\n  echo \"INITIAL_CLAUDE_STARTED\"\n  trap 'echo OLD_CLAUDE_FLUSHED; exit 0' TERM HUP\n  while true; do sleep 1; done\nfi\n",
    )
    .unwrap();
    fs::set_permissions(&fake_claude, fs::Permissions::from_mode(0o755)).unwrap();
    daemon.extra_path = Some(PathBuf::from(&bin_dir_str));

    daemon.start(&[]);
    let mut owner = daemon.owner();

    let claude_cfg_dir = daemon.root.join("claude-respawn-cfg");
    let claude_proj_dir = claude_cfg_dir.join("projects/-test");
    fs::create_dir_all(&claude_proj_dir).unwrap();
    fs::write(claude_proj_dir.join("sess-respawn-42.jsonl"), "{}\n").unwrap();
    let claude_cfg_str = claude_cfg_dir.to_string_lossy().into_owned();

    let mut env = BTreeMap::new();
    env.insert("CLAUDE_CONFIG_DIR".to_owned(), claude_cfg_str.clone());
    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("Plain Shell".to_owned()),
                cwd: Some(work_dir_str.clone()),
                argv: None, // Plain login shell (user runs `claude` manually inside)
                cols: Some(120),
                rows: Some(30),
                no_sandbox: true,
                sandbox_policy: None,
                env,
            },
        )
        .expect("session.create");
    assert!(!created.session.windows[0].blocks[0].sandboxed);

    // Simulate the user typing `claude` inside their plain unsandboxed shell.
    let _: serde_json::Value = owner
        .call(
            "block.input",
            &nd7_proto::methods::BlockInputParams {
                block: created.block_id,
                parts: vec![
                    nd7_proto::methods::InputPart::Paste {
                        text: format!("{}/claude", bin_dir_str),
                    },
                    nd7_proto::methods::InputPart::Key {
                        key: "Enter".to_owned(),
                    },
                ],
            },
        )
        .expect("block.input");
    daemon.wait_capture_contains(created.block_id, "INITIAL_CLAUDE_STARTED");

    // Simulate Claude's Aim hook reporting agent + session ID.
    let _: serde_json::Value = owner
        .call(
            "block.report_status",
            &BlockReportStatusParams {
                block: created.block_id,
                state: AgentAttentionState::Working,
                agent: Some("claude".to_owned()),
                agent_session_id: Some("sess-respawn-42".to_owned()),
            },
        )
        .expect("block.report_status");

    // Turn the unsandboxed pane into a sandboxed pane via `block.respawn`.
    let respawned: nd7_proto::layout::BlockView = owner
        .call(
            "block.respawn",
            &nd7_proto::methods::BlockRespawnParams {
                block: created.block_id,
                argv: None,
                cwd: None,
                no_sandbox: false,
                sandboxed: Some(true),
                sandbox_policy: None,
                env: BTreeMap::new(),
            },
        )
        .expect("block.respawn");

    #[cfg(target_os = "macos")]
    assert!(respawned.sandboxed, "respawned block must now be sandboxed");
    assert_eq!(respawned.agent_name.as_deref(), Some("claude"));
    assert_eq!(respawned.agent_session_id.as_deref(), Some("sess-respawn-42"));

    // Verify scrollback preservation, `--resume sess-respawn-42`, preserved env, and cwd.
    let cap = daemon.wait_capture_contains(created.block_id, "RESPAWN_CLAUDE_RESUMED");
    let flat: String = cap.lines().collect();
    assert!(cap.contains("INITIAL_CLAUDE_STARTED"), "scrollback lost:\n{cap}");
    assert!(flat.contains("--resume sess-respawn-42"), "flat:\n{flat}");
    assert!(
        flat.contains(&format!("cfg=[{claude_cfg_str}]")),
        "safe_env lost:\n{flat}"
    );
    assert!(
        flat.contains(&format!("cwd=[{work_dir_str}]")),
        "cwd lost:\n{flat}"
    );

    // Since our fake `claude --resume` exited 0, the shell wrapper should drop
    // cleanly into an interactive login shell instead of closing the pane!
    let _: serde_json::Value = owner
        .call(
            "block.input",
            &nd7_proto::methods::BlockInputParams {
                block: created.block_id,
                parts: vec![
                    nd7_proto::methods::InputPart::Paste {
                        text: "echo SHELL_STILL_ALIVE_AFTER_CLAUDE".to_owned(),
                    },
                    nd7_proto::methods::InputPart::Key {
                        key: "Enter".to_owned(),
                    },
                ],
            },
        )
        .expect("block.input after claude exit");
    daemon.wait_capture_contains(created.block_id, "SHELL_STILL_ALIVE_AFTER_CLAUDE");
}

#[test]
fn block_respawn_resolves_live_claude_under_bare_launchd_path_and_launches_fresh_on_zero_token_session()
{
    let mut daemon = PersistDaemon::new("respawn-zero-token");
    let work_dir = daemon.root.join("project-zero");
    let local_bin = daemon.root.join(".local/bin");
    let empty_claude_cfg = daemon.root.join("empty-claude-cfg");
    fs::create_dir_all(&work_dir).unwrap();
    fs::create_dir_all(&local_bin).unwrap();
    fs::create_dir_all(empty_claude_cfg.join("projects")).unwrap();
    let work_dir_str = work_dir
        .canonicalize()
        .unwrap_or(work_dir)
        .to_string_lossy()
        .into_owned();

    // Place fake `claude` ONLY in `<HOME>/.local/bin/claude` and force `aimd` to run
    // with bare macOS launchd PATH (`/usr/bin:/bin:/usr/sbin:/sbin`), reproducing GUI `aimd`.
    let fake_claude = local_bin.join("claude");
    let marker = daemon.root.join("started-once");
    fs::write(
        &fake_claude,
        format!(
            "#!/bin/sh\nif [ -f '{}' ]; then\n  echo \"ZERO_TOKEN_CLAUDE_RELAUNCHED args=[$*]\"\n  exit 0\nelse\n  touch '{}'\n  echo \"INITIAL_ZERO_TOKEN_CLAUDE\"\n  trap 'exit 0' TERM HUP\n  while true; do sleep 1; done\nfi\n",
            marker.display(),
            marker.display()
        ),
    )
    .unwrap();
    fs::set_permissions(&fake_claude, fs::Permissions::from_mode(0o755)).unwrap();
    daemon.override_path = Some(format!(
        "{}:/usr/bin:/bin:/usr/sbin:/sbin",
        local_bin.display()
    ));

    daemon.start(&[]);
    let mut owner = daemon.owner();

    let mut env = BTreeMap::new();
    env.insert(
        "CLAUDE_CONFIG_DIR".to_owned(),
        empty_claude_cfg.to_string_lossy().into_owned(),
    );
    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("Zero Token".to_owned()),
                cwd: Some(work_dir_str),
                argv: None,
                cols: Some(120),
                rows: Some(30),
                no_sandbox: true,
                sandbox_policy: None,
                env,
            },
        )
        .expect("session.create");

    // Start the off-PATH `claude` inside the unsandboxed shell.
    let _: serde_json::Value = owner
        .call(
            "block.input",
            &nd7_proto::methods::BlockInputParams {
                block: created.block_id,
                parts: vec![
                    nd7_proto::methods::InputPart::Paste {
                        text: fake_claude.to_string_lossy().into_owned(),
                    },
                    nd7_proto::methods::InputPart::Key {
                        key: "Enter".to_owned(),
                    },
                ],
            },
        )
        .expect("block.input");
    daemon.wait_capture_contains(created.block_id, "INITIAL_ZERO_TOKEN_CLAUDE");

    // SessionStart hook reported a session ID, but no `.jsonl` transcript exists on disk yet (0 tokens).
    let _: serde_json::Value = owner
        .call(
            "block.report_status",
            &BlockReportStatusParams {
                block: created.block_id,
                state: AgentAttentionState::Working,
                agent: Some("claude".to_owned()),
                agent_session_id: Some("sess-zero-token-99".to_owned()),
            },
        )
        .expect("block.report_status");

    let respawned: nd7_proto::layout::BlockView = owner
        .call(
            "block.respawn",
            &nd7_proto::methods::BlockRespawnParams {
                block: created.block_id,
                argv: None,
                cwd: None,
                no_sandbox: false,
                sandboxed: Some(true),
                sandbox_policy: None,
                env: BTreeMap::new(),
            },
        )
        .expect("block.respawn");

    #[cfg(target_os = "macos")]
    assert!(respawned.sandboxed);

    // Must resolve the live foreground `claude` binary under bare launchd PATH
    // and launch fresh WITHOUT `--resume` since no `.jsonl` transcript exists yet.
    let cap = daemon.wait_capture_contains(created.block_id, "ZERO_TOKEN_CLAUDE_RELAUNCHED");
    assert!(
        !cap.contains("--resume"),
        "0-token Claude session must not pass --resume when no transcript exists:\n{cap}"
    );
}
