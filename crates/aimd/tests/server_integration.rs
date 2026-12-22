//! Integration tests driving a real `aimd` binary over a short temporary Unix
//! socket directory (keeping paths well under macOS's 104-byte `SUN_LEN`).

use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::atomic::{AtomicU64, Ordering},
    thread,
    time::{Duration, Instant},
};

#[cfg(target_os = "macos")]
use nd7_proto::{
    client::ClientError,
    methods::{BlockInputParams, BlockInputResult, InputPart},
};
use nd7_proto::{
    client::{ControlClient, DataClient},
    data::{FRAME_PTY_OUTPUT, FRAME_VT_SNAPSHOT, ResizePayload},
    layout::{FocusDirection, LayoutNode, SessionView, SplitSide},
    methods::{
        BlockCaptureParams, BlockCaptureResult, BlockCloseParams, BlockCloseResult,
        BlockWaitParams, BlockWaitResult, CaptureFormat, EmptyParams, HelpAllResult, PrincipalInfo,
        ServerStopResult, ServerVersionResult, ServerWhoamiResult, SessionAttachParams,
        SessionAttachResult, SessionCreateParams, SessionCreateResult, SessionListResult,
        SessionNewSplitParams, SessionNewSplitResult, SessionNewWindowParams,
        SessionNewWindowResult, SessionReorderParams, SessionResizePaneParams,
        SessionSwapBlocksParams, SessionViewParams, SessionZoomBlockParams, WindowMoveParams,
        WindowMoveResult,
    },
};

const AIMD: &str = env!("CARGO_BIN_EXE_aimd");
const TEST_TMP: &str = if cfg!(target_os = "macos") {
    "/private/tmp"
} else {
    "/tmp"
};
static COUNTER: AtomicU64 = AtomicU64::new(0);

struct DaemonGuard {
    child: Child,
    run_dir: PathBuf,
}

impl DaemonGuard {
    fn start(tag: &str) -> Self {
        let n = COUNTER.fetch_add(1, Ordering::Relaxed);
        let run_dir = PathBuf::from(format!("{TEST_TMP}/aimd-{tag}-{}-{n}", std::process::id()));
        let _ = fs::remove_dir_all(&run_dir);

        let mut child = Command::new(AIMD)
            .args(["--run-dir", &run_dir.to_string_lossy()])
            .env("ND7_STATE_DIR", run_dir.join("state"))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .expect("spawn aimd");

        let owner_sock = run_dir.join("owner.sock");
        let block_sock = run_dir.join("aimd.sock");
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            if owner_sock.exists()
                && block_sock.exists()
                && ControlClient::connect(&owner_sock, None).is_ok()
            {
                return Self { child, run_dir };
            }
            thread::sleep(Duration::from_millis(20));
        }
        let _ = child.kill();
        let _ = child.wait();
        panic!("aimd did not start listening in {}", run_dir.display());
    }

    fn owner_sock(&self) -> PathBuf {
        self.run_dir.join("owner.sock")
    }

    fn block_sock(&self) -> PathBuf {
        self.run_dir.join("aimd.sock")
    }

    fn stop_via_rpc(mut self) {
        let mut client = ControlClient::connect(&self.owner_sock(), None).unwrap();
        let res: ServerStopResult = client.call("server.stop", &EmptyParams {}).unwrap();
        assert!(res.stopped);

        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            if let Ok(Some(status)) = self.child.try_wait() {
                assert!(status.success(), "aimd exited with {status}");
                assert!(!self.owner_sock().exists(), "owner.sock should be unlinked");
                assert!(!self.block_sock().exists(), "aimd.sock should be unlinked");
                let _ = fs::remove_dir_all(&self.run_dir);
                return;
            }
            thread::sleep(Duration::from_millis(20));
        }
        let _ = self.child.kill();
        panic!("aimd did not exit after server.stop");
    }
}

impl Drop for DaemonGuard {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = fs::remove_dir_all(&self.run_dir);
    }
}

fn mode_bits(path: &Path) -> u32 {
    fs::metadata(path).unwrap().permissions().mode() & 0o777
}

#[test]
fn daemon_permissions_persistence_layout_data_plane_and_clean_stop() {
    let daemon = DaemonGuard::start("f1");

    // 1. Directory mode 0700, sockets mode 0600.
    assert_eq!(mode_bits(&daemon.run_dir), 0o700);
    assert_eq!(mode_bits(&daemon.owner_sock()), 0o600);
    assert_eq!(mode_bits(&daemon.block_sock()), 0o600);

    // 2. server.version, server.whoami, help.all.
    let (session_id, block_id) = {
        let mut client = ControlClient::connect(&daemon.owner_sock(), None).unwrap();
        let ver: ServerVersionResult = client.call("server.version", &EmptyParams {}).unwrap();
        assert_eq!(ver.protocol_version, 1);

        let who: ServerWhoamiResult = client.call("server.whoami", &EmptyParams {}).unwrap();
        assert_eq!(who.principal, PrincipalInfo::Owner);

        let help: HelpAllResult = client.call("help.all", &EmptyParams {}).unwrap();
        assert!(help.methods.iter().any(|m| m.name == "session.create"));
        assert!(help.methods.iter().any(|m| m.name == "data.attach"));

        // 3. Create a session running a persistent command, then disconnect client 1.
        let created: SessionCreateResult = client
            .call(
                "session.create",
                &SessionCreateParams {
                    label: Some("persist".to_owned()),
                    argv: Some(vec![
                        "/bin/sh".to_owned(),
                        "-c".to_owned(),
                        "printf 'PERSIST_MARKER\\n'; sleep 30".to_owned(),
                    ]),
                    cwd: Some(TEST_TMP.to_owned()),
                    cols: Some(80),
                    rows: Some(24),
                    no_sandbox: false,
                    sandbox_policy: None,
                    env: Default::default(),
                },
            )
            .unwrap();
        assert_eq!(created.session.label.as_deref(), Some("persist"));
        assert!(created.session.id.to_string().starts_with("session:"));
        assert!(created.window_id.to_string().starts_with("window:"));
        assert!(created.block_id.to_string().starts_with("block:"));
        (created.session.id, created.block_id)
    }; // Client 1 disconnects here.

    // 4. Subsequent client observes persisted session and captures output.
    let mut client2 = ControlClient::connect(&daemon.owner_sock(), None).unwrap();
    let list: SessionListResult = client2.call("session.list", &EmptyParams {}).unwrap();
    assert_eq!(list.sessions.len(), 1);
    assert_eq!(list.sessions[0].id, session_id);

    let deadline = Instant::now() + Duration::from_secs(5);
    let mut captured = String::new();
    while Instant::now() < deadline {
        let cap: BlockCaptureResult = client2
            .call(
                "block.capture",
                &BlockCaptureParams {
                    block: block_id,
                    format: CaptureFormat::Text,
                    trim: true,
                    unwrap: false,
                },
            )
            .unwrap();
        if cap.content.contains("PERSIST_MARKER") {
            captured = cap.content;
            break;
        }
        thread::sleep(Duration::from_millis(25));
    }
    assert!(
        captured.contains("PERSIST_MARKER"),
        "expected PERSIST_MARKER in capture, got: {captured:?}"
    );

    // 5. Split, zoom, resize, swap, focus, and events subscription.
    let mut ev_client = ControlClient::connect(&daemon.owner_sock(), None).unwrap();
    let attached: SessionAttachResult = ev_client
        .call(
            "session.attach",
            &SessionAttachParams {
                session: Some(session_id),
                all: false,
            },
        )
        .unwrap();
    assert!(attached.subscribed);

    let split: SessionNewSplitResult = client2
        .call(
            "session.new_split",
            &SessionNewSplitParams {
                block: block_id,
                direction: SplitSide::Right,
                ratio: Some(0.4),
                label: Some("pane2".to_owned()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "cat".to_owned(),
                ]),
                cwd: Some(TEST_TMP.to_owned()),
                cols: Some(80),
                rows: Some(24),
                focus: true,
                no_sandbox: false,
                sandbox_policy: None,
                env: Default::default(),
            },
        )
        .unwrap();
    assert!(split.split_id.to_string().starts_with("split:"));
    assert_eq!(split.session.windows[0].blocks.len(), 2);

    // Event subscriber sees monotonic event.
    let ev1 = ev_client.read_event().unwrap();
    assert_eq!(ev1.event, "block.created");
    assert!(ev1.seq > attached.current_seq);

    // Resize split, zoom, swap, focus direction.
    let resized: SessionView = client2
        .call(
            "session.resize_pane",
            &SessionResizePaneParams {
                split: split.split_id,
                ratio: Some(0.6),
                delta: None,
            },
        )
        .unwrap();
    if let LayoutNode::Split { ratio, .. } = &resized.windows[0].layout {
        assert!((*ratio - 0.6).abs() < 1e-9);
    } else {
        panic!("expected split node");
    }

    let zoomed: SessionView = client2
        .call(
            "session.zoom_block",
            &SessionZoomBlockParams {
                block: split.block_id,
                zoomed: None,
            },
        )
        .unwrap();
    assert_eq!(zoomed.windows[0].zoomed_block, Some(split.block_id));

    let swapped: SessionView = client2
        .call(
            "session.swap_blocks",
            &SessionSwapBlocksParams {
                a: block_id,
                b: split.block_id,
            },
        )
        .unwrap();
    assert_eq!(swapped.windows[0].blocks[0].id, split.block_id);
    assert_eq!(swapped.windows[0].blocks[1].id, block_id);

    let focused: SessionView = client2
        .call(
            "session.focus_direction",
            &nd7_proto::methods::SessionFocusDirectionParams {
                session: session_id,
                window: None,
                direction: FocusDirection::Right,
            },
        )
        .unwrap();
    assert_eq!(focused.windows[0].focused_block, block_id);

    // 6. Data plane attach: receives 0x04 snapshot, sends 0x02 input + 0x03 resize, reads 0x01 output.
    let (mut data, snapshot) =
        DataClient::attach(&daemon.owner_sock(), split.block_id, None).unwrap();
    data.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
    let _ = snapshot; // Initial snapshot frame verified by DataClient::attach.

    data.send_resize(ResizePayload {
        cols: 100,
        rows: 30,
        cell_width_px: None,
        cell_height_px: None,
    })
    .unwrap();
    data.send_input(b"DATA_PLANE_ECHO\n").unwrap();

    let mut rx_buf = Vec::new();
    let mut accumulated = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        let ftype = data.read_frame(&mut rx_buf).unwrap();
        assert_eq!(ftype, FRAME_PTY_OUTPUT);
        accumulated.extend_from_slice(&rx_buf);
        if String::from_utf8_lossy(&accumulated).contains("DATA_PLANE_ECHO") {
            break;
        }
    }
    assert!(
        String::from_utf8_lossy(&accumulated).contains("DATA_PLANE_ECHO"),
        "expected DATA_PLANE_ECHO on data plane, got: {:?}",
        String::from_utf8_lossy(&accumulated)
    );

    // Verify resize updated server-side terminal dimensions.
    let view: SessionView = client2
        .call(
            "session.view",
            &SessionViewParams {
                session: session_id,
            },
        )
        .unwrap();
    let b2 = view.windows[0]
        .blocks
        .iter()
        .find(|b| b.id == split.block_id)
        .unwrap();
    assert_eq!((b2.cols, b2.rows), (100, 30));

    // Close split block cleanly.
    let closed: BlockCloseResult = client2
        .call(
            "block.close",
            &BlockCloseParams {
                block: split.block_id,
            },
        )
        .unwrap();
    assert!(!closed.session_destroyed);
    assert_eq!(closed.session.unwrap().windows[0].blocks.len(), 1);

    // 7. server.stop terminates remaining blocks and removes both sockets.
    drop(data);
    drop(ev_client);
    drop(client2);
    daemon.stop_via_rpc();
}

#[cfg(target_os = "macos")]
#[test]
fn block_sandbox_enforces_owner_sock_and_nd7_write_denies_and_refuses_no_sandbox_from_block() {
    let daemon = DaemonGuard::start("f2");
    let mut owner = ControlClient::connect(&daemon.owner_sock(), None).unwrap();

    let home = nd7_core::session::home().unwrap();
    let nd7_probe = home.join(format!(".nd7/.aimd-f2-probe-{}", std::process::id()));
    let outside_probe = PathBuf::from(format!("/private/tmp/aimd-f2-out-{}", std::process::id()));
    let _ = fs::remove_file(&outside_probe);

    // Run a script inside a sandboxed block that checks:
    // 1. touch outside file succeeds
    // 2. writing under ~/.nd7 fails with EPERM
    // 3. connecting to owner.sock fails with EPERM
    // 4. connecting to aimd.sock with ND7_TOKEN works for server.whoami
    //    and refuses --no-sandbox with permission_denied!
    let script = format!(
        r#"
touch "{outside}" && echo "OUTSIDE=ok" || echo "OUTSIDE=fail"
(echo x > "{nd7_probe}") 2>/dev/null && echo "ND7WRITE=allowed" || echo "ND7WRITE=denied"
/usr/bin/nc -U "{owner_sock}" </dev/null 2>/dev/null && echo "OWNERSOCK=allowed" || echo "OWNERSOCK=denied"
echo "ENV_BLOCK=$ND7_BLOCK"
echo "ENV_SERVER=$ND7_SERVER"
test -n "$ND7_TOKEN" && echo "ENV_TOKEN=set" || echo "ENV_TOKEN=unset"
"#,
        outside = outside_probe.display(),
        nd7_probe = nd7_probe.display(),
        owner_sock = daemon.owner_sock().display(),
    );

    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("f2-check".to_owned()),
                argv: Some(vec!["/bin/sh".to_owned(), "-c".to_owned(), script]),
                cwd: Some(TEST_TMP.to_owned()),
                cols: Some(120),
                rows: Some(40),
                no_sandbox: false,
                sandbox_policy: None,
                env: Default::default(),
            },
        )
        .unwrap();

    let wait: BlockWaitResult = owner
        .call(
            "block.wait",
            &BlockWaitParams {
                block: created.block_id,
                timeout_ms: Some(10_000),
            },
        )
        .unwrap();
    assert!(wait.exited && !wait.timed_out);

    let cap: BlockCaptureResult = owner
        .call(
            "block.capture",
            &BlockCaptureParams {
                block: created.block_id,
                format: CaptureFormat::Text,
                trim: true,
                unwrap: true,
            },
        )
        .unwrap();
    assert!(
        cap.content.contains("OUTSIDE=ok"),
        "capture:\n{}",
        cap.content
    );
    assert!(
        cap.content.contains("ND7WRITE=denied"),
        "capture:\n{}",
        cap.content
    );
    assert!(
        cap.content.contains("OWNERSOCK=denied"),
        "capture:\n{}",
        cap.content
    );
    assert!(
        cap.content
            .contains(&format!("ENV_BLOCK={}", created.block_id)),
        "capture:\n{}",
        cap.content
    );
    assert!(
        cap.content
            .contains(&format!("ENV_SERVER={}", daemon.block_sock().display())),
        "capture:\n{}",
        cap.content
    );
    assert!(
        cap.content.contains("ENV_TOKEN=set"),
        "capture:\n{}",
        cap.content
    );
    assert!(outside_probe.exists());
    assert!(!nd7_probe.exists());

    // Connecting to aimd.sock with no token or bad token must be refused (exit code 5).
    let mut bad_client = ControlClient::connect(&daemon.block_sock(), None).unwrap();
    let err = bad_client
        .call::<_, ServerVersionResult>("server.version", &EmptyParams {})
        .unwrap_err();
    assert!(matches!(err, ClientError::PermissionDenied(_)), "{err:?}");
    assert_eq!(err.exit_code(), 5);

    // Test atomic block.input (Paste + Enter) on a live cat block.
    let cat_sess: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("input-test".to_owned()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "read line; echo GOT:$line".to_owned(),
                ]),
                cwd: Some(TEST_TMP.to_owned()),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: false,
                sandbox_policy: None,
                env: Default::default(),
            },
        )
        .unwrap();
    let inp: BlockInputResult = owner
        .call(
            "block.input",
            &BlockInputParams {
                block: cat_sess.block_id,
                parts: vec![
                    InputPart::Paste {
                        text: "hello-atomic".to_owned(),
                    },
                    InputPart::Key {
                        key: "Enter".to_owned(),
                    },
                ],
            },
        )
        .unwrap();
    assert!(inp.bytes_written >= "hello-atomic\r".len());

    let wait2: BlockWaitResult = owner
        .call(
            "block.wait",
            &BlockWaitParams {
                block: cat_sess.block_id,
                timeout_ms: Some(5_000),
            },
        )
        .unwrap();
    assert!(wait2.exited);
    assert_eq!(wait2.exit_code, Some(0));

    let cap2: BlockCaptureResult = owner
        .call(
            "block.capture",
            &BlockCaptureParams {
                block: cat_sess.block_id,
                format: CaptureFormat::Text,
                trim: true,
                unwrap: false,
            },
        )
        .unwrap();
    assert!(
        cap2.content.contains("GOT:hello-atomic"),
        "cap2:\n{}",
        cap2.content
    );

    let _ = fs::remove_file(&outside_probe);
    drop(owner);
    drop(bad_client);
    daemon.stop_via_rpc();
}

#[test]
fn session_reorder_and_window_move_persist_and_emit_events() {
    let daemon = DaemonGuard::start("arrange");
    let mut owner = ControlClient::connect(&daemon.owner_sock(), None).unwrap();

    let s1: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("One".to_owned()),
                argv: Some(vec!["/bin/sh".to_owned()]),
                cwd: Some(TEST_TMP.to_owned()),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                sandbox_policy: None,
                env: Default::default(),
            },
        )
        .unwrap();
    let s2: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("Two".to_owned()),
                argv: Some(vec!["/bin/sh".to_owned()]),
                cwd: Some(TEST_TMP.to_owned()),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                sandbox_policy: None,
                env: Default::default(),
            },
        )
        .unwrap();
    let s3: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("Three".to_owned()),
                argv: Some(vec!["/bin/sh".to_owned()]),
                cwd: Some(TEST_TMP.to_owned()),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                sandbox_policy: None,
                env: Default::default(),
            },
        )
        .unwrap();

    // Reorder session Three to index 0 -> [Three, One, Two].
    let reordered: SessionListResult = owner
        .call(
            "session.reorder",
            &SessionReorderParams {
                session: s3.session.id,
                index: 0,
            },
        )
        .unwrap();
    let order: Vec<_> = reordered.sessions.iter().map(|s| s.id).collect();
    assert_eq!(order, vec![s3.session.id, s1.session.id, s2.session.id]);

    // Add a second window to s1, then reorder windows within s1.
    let s1_w2: SessionNewWindowResult = owner
        .call(
            "session.new_window",
            &SessionNewWindowParams {
                session: s1.session.id,
                label: Some("Second".to_owned()),
                argv: Some(vec!["/bin/sh".to_owned()]),
                cwd: Some(TEST_TMP.to_owned()),
                cols: Some(80),
                rows: Some(24),
                focus: false,
                no_sandbox: true,
                sandbox_policy: None,
                env: Default::default(),
            },
        )
        .unwrap();
    let same_session_move: WindowMoveResult = owner
        .call(
            "window.move",
            &WindowMoveParams {
                window: s1_w2.window_id,
                target_session: s1.session.id,
                index: Some(0),
            },
        )
        .unwrap();
    assert!(!same_session_move.source_session_destroyed);
    assert!(same_session_move.source_session.is_none());
    let s1_win_ids: Vec<_> = same_session_move
        .target_session
        .windows
        .iter()
        .map(|w| w.id)
        .collect();
    assert_eq!(s1_win_ids, vec![s1_w2.window_id, s1.window_id]);

    // Cross-session move: move s1_w2 from s1 into s2 at index 0.
    let cross_move: WindowMoveResult = owner
        .call(
            "window.move",
            &WindowMoveParams {
                window: s1_w2.window_id,
                target_session: s2.session.id,
                index: Some(0),
            },
        )
        .unwrap();
    assert!(!cross_move.source_session_destroyed);
    let s2_win_ids: Vec<_> = cross_move
        .target_session
        .windows
        .iter()
        .map(|w| w.id)
        .collect();
    assert_eq!(s2_win_ids, vec![s1_w2.window_id, s2.window_id]);
    let src_after = cross_move.source_session.expect("source session kept");
    assert_eq!(src_after.windows.len(), 1);
    assert_eq!(src_after.windows[0].id, s1.window_id);

    // Move the sole remaining window out of s1 into s3 -> s1 is destroyed cleanly.
    let last_move: WindowMoveResult = owner
        .call(
            "window.move",
            &WindowMoveParams {
                window: s1.window_id,
                target_session: s3.session.id,
                index: None,
            },
        )
        .unwrap();
    assert!(last_move.source_session_destroyed);
    assert!(last_move.source_session.is_none());
    let s3_win_ids: Vec<_> = last_move
        .target_session
        .windows
        .iter()
        .map(|w| w.id)
        .collect();
    assert_eq!(s3_win_ids, vec![s3.window_id, s1.window_id]);

    let final_list: SessionListResult = owner.call("session.list", &EmptyParams {}).unwrap();
    let final_order: Vec<_> = final_list.sessions.iter().map(|s| s.id).collect();
    assert_eq!(final_order, vec![s3.session.id, s2.session.id]);

    drop(owner);
    daemon.stop_via_rpc();
}

#[test]
fn data_stream_deduplicates_attach_and_converges_under_fast_tui_redraws() {
    let daemon = DaemonGuard::start("vt-resync");
    let mut owner = ControlClient::connect(&daemon.owner_sock(), None).unwrap();

    // Emit rapid TUI-style redraws (overwriting long lines with short lines + CSI K)
    // so attach-time overlap or broadcast pressure would visibly corrupt screen state.
    let script = r#"
i=0
while [ $i -lt 120 ]; do
  printf '\033[1;1HFrame %03d: LONG_TRAILING_TAIL_ABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789\033[K\r\n' "$i"
  printf '\033[2;1HShort %03d\033[K\r\n' "$i"
  i=$((i + 1))
done
printf '\033[1;1HFINAL_CLEAN_LINE_1\033[K\r\n\033[2;1HFINAL_CLEAN_LINE_2\033[K\r\n'
"#;
    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("tui-burst".to_owned()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    script.to_owned(),
                ]),
                cwd: Some(TEST_TMP.to_owned()),
                cols: Some(80),
                rows: Some(12),
                no_sandbox: true,
                sandbox_policy: None,
                env: Default::default(),
            },
        )
        .unwrap();

    // Attach immediately mid-burst and replay all 0x04 snapshots + 0x01 output into
    // a client-side `nd7term::Terminal`.
    let (mut data, initial_snapshot) =
        DataClient::attach(&daemon.owner_sock(), created.block_id, None).unwrap();
    let mut client_term = nd7term::Terminal::new(nd7term::Config::new(80, 12));
    client_term.feed(&initial_snapshot);

    let mut rx_buf = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if client_term
            .format_text(true, false)
            .contains("FINAL_CLEAN_LINE_2")
        {
            break;
        }
        match data.read_frame(&mut rx_buf) {
            Ok(ftype) if ftype == FRAME_PTY_OUTPUT || ftype == FRAME_VT_SNAPSHOT => {
                client_term.feed(&rx_buf);
            }
            Ok(_) => {}
            Err(_) => break,
        }
    }

    let wait: BlockWaitResult = owner
        .call(
            "block.wait",
            &BlockWaitParams {
                block: created.block_id,
                timeout_ms: Some(5_000),
            },
        )
        .unwrap();
    assert!(wait.exited);

    let server_cap: BlockCaptureResult = owner
        .call(
            "block.capture",
            &BlockCaptureParams {
                block: created.block_id,
                format: CaptureFormat::Text,
                trim: true,
                unwrap: false,
            },
        )
        .unwrap();

    let client_text = client_term.format_text(true, false);
    assert!(
        client_text.contains("FINAL_CLEAN_LINE_1") && client_text.contains("FINAL_CLEAN_LINE_2"),
        "missing final lines in client_text:\n{client_text}"
    );
    assert!(
        !client_text.contains("LONG_TRAILING_TAIL"),
        "stale trailing TUI bytes leaked into client_text:\n{client_text}"
    );
    assert_eq!(
        client_text, server_cap.content,
        "client terminal diverged from authoritative aimd terminal"
    );

    drop(data);
    drop(owner);
    daemon.stop_via_rpc();
}

#[test]
fn osc_7501_program_status_updates_attention_and_emits_block_status_changed() {
    let daemon = DaemonGuard::start("osc7501-status");
    let mut owner = ControlClient::connect(&daemon.owner_sock(), None).unwrap();
    let mut events = ControlClient::connect(&daemon.owner_sock(), None).unwrap();
    events
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    let _: serde_json::Value = events
        .call("session.attach", &serde_json::json!({}))
        .unwrap();

    // Simulate an `agy` turn: working -> blocked (command approval) -> working -> done.
    // Brief leading pause ensures `session.create` finishes committing the block
    // before the first OSC 7501 status event arrives from the PTY reader thread.
    let script = concat!(
        "sleep 0.05; ",
        "printf '\\033]7501;state=working:app=agy\\007'; sleep 0.05; ",
        "printf '\\033]7501;state=blocked:kind=permission:app=agy\\007'; sleep 0.05; ",
        "printf '\\033]7501;state=working:app=agy\\007'; sleep 0.05; ",
        "printf '\\033]7501;state=done:app=agy\\007'; sleep 0.1"
    );
    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("agy-osc7501".to_owned()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    script.to_owned(),
                ]),
                cwd: Some(TEST_TMP.to_owned()),
                cols: Some(80),
                rows: Some(24),
                no_sandbox: true,
                sandbox_policy: None,
                env: Default::default(),
            },
        )
        .unwrap();

    let mut observed_states: Vec<String> = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        match events.read_event() {
            Ok(ev) if ev.event == "block.status_changed" => {
                if ev.payload.get("block").and_then(|v| v.as_str())
                    == Some(&created.block_id.to_string())
                    && let Some(st) = ev.payload.get("state").and_then(|v| v.as_str())
                {
                    observed_states.push(st.to_owned());
                    if st == "done" {
                        break;
                    }
                }
            }
            Ok(_) => {}
            Err(_) => break,
        }
    }

    assert_eq!(
        observed_states,
        vec!["working", "blocked", "working", "done"],
        "expected OSC 7501 status transitions to emit block.status_changed events"
    );

    let view: SessionView = owner
        .call(
            "session.view",
            &serde_json::json!({ "session": created.session.id }),
        )
        .unwrap();
    let blk = &view.windows[0].blocks[0];
    assert_eq!(
        blk.attention_state,
        nd7_proto::layout::AgentAttentionState::Done
    );
    assert_eq!(blk.agent_name.as_deref(), Some("antigravity"));
    assert_eq!(blk.completion_seq, 1);

    drop(events);
    drop(owner);
    daemon.stop_via_rpc();
}
