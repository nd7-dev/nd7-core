//! High-throughput randomized fuzzing and regression suite for `aimd`'s state
//! machine, split tree, snapshot serializer/validator, `proc_inspect`, `keys`,
//! and live isolated Unix-socket control + data planes.
//!
//! All live daemon and filesystem tests run strictly inside fresh temporary
//! directories under `/tmp` and NEVER touch `~/.nd7/run`.

use std::{
    collections::{BTreeMap, HashSet},
    fs,
    io::{Read, Write},
    os::unix::{fs::PermissionsExt, net::UnixStream},
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

use aimd::{
    audit::AuditLog,
    keys::encode_key_name,
    proc_inspect::{extract_interpreter_script, extract_safe_argv0_and_script},
    pty::{MAX_COLS, MAX_ROWS, MAX_TERMINAL_CELLS},
    server::{SocketListeners, run_server},
    snapshot::{
        PersistedBlock, PersistedSession, PersistedState, PersistedWindow, RestorePolicy,
        SNAPSHOT_SCHEMA_VERSION, SnapshotStore, sanitize_persisted_state,
    },
    state::{
        MAX_BLOCKS_PER_WINDOW, MAX_SESSIONS, MAX_TOTAL_BLOCKS, MAX_WINDOWS_PER_SESSION, ServerState,
    },
    tree::{self, MAX_RATIO, MIN_RATIO},
};
use nd7_proto::{
    client::{ClientError, ControlClient},
    control::{ErrorCode, MAX_CONTROL_FRAME_BYTES, Request, Response},
    data::{FRAME_RESIZE, ResizePayload, encode_data_header},
    id::{BlockId, SessionId, SplitId, WindowId},
    layout::{FocusDirection, LayoutNode, SessionView, SplitDirection, SplitSide},
    methods::{
        BlockRespawnParams, EmptyParams, SandboxPolicySpec, ServerStopParams, ServerStopResult,
        ServerVersionResult, SessionAttachParams, SessionAttachResult, SessionCreateParams,
        SessionCreateResult, SessionFocusDirectionParams, SessionViewParams,
    },
};
use nd7term::{Config as TermConfig, Mode, Terminal};

/// Fast deterministic SplitMix64 PRNG (seedable via `ND7_FUZZ_SEED`).
struct Rng(u64);

impl Rng {
    fn from_env_or(default_seed: u64) -> Self {
        let seed = std::env::var("ND7_FUZZ_SEED")
            .ok()
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(default_seed);
        Self(seed)
    }

    fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    fn next_usize(&mut self, bound: usize) -> usize {
        if bound == 0 {
            0
        } else {
            (self.next_u64() as usize) % bound
        }
    }

    fn next_bool(&mut self) -> bool {
        (self.next_u64() & 1) == 1
    }

    fn next_f64_adversarial(&mut self) -> f64 {
        match self.next_usize(12) {
            0 => f64::NAN,
            1 => f64::INFINITY,
            2 => f64::NEG_INFINITY,
            3 => 0.0,
            4 => -0.0,
            5 => 1.0,
            6 => -5.0,
            7 => 5.0,
            8 => f64::MIN_POSITIVE,
            9 => 0.5,
            _ => (self.next_u64() % 2000) as f64 / 1000.0 - 0.5,
        }
    }
}

static TEMP_SEQ: AtomicU64 = AtomicU64::new(1);

/// Isolated temporary directory under `/tmp` (keeps Unix socket paths well
/// under macOS's 104-byte `SUN_LEN` limit and cleans up automatically).
struct IsolatedTempDir {
    path: PathBuf,
}

impl IsolatedTempDir {
    fn new(tag: &str) -> Self {
        let n = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let path = PathBuf::from(format!("/tmp/aimf2-{tag}-{}-{n}", std::process::id()));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).expect("create isolated temp dir");
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for IsolatedTempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn assert_layout_invariants(node: &LayoutNode, expected_leaves: &HashSet<BlockId>) {
    fn check_ratios(node: &LayoutNode) {
        if let LayoutNode::Split {
            ratio,
            first,
            second,
            ..
        } = node
        {
            assert!(
                ratio.is_finite() && *ratio >= MIN_RATIO && *ratio <= MAX_RATIO,
                "split ratio out of bounds: {ratio}"
            );
            check_ratios(first);
            check_ratios(second);
        }
    }
    check_ratios(node);
    let leaves = tree::leaf_ids(node);
    let unique: HashSet<BlockId> = leaves.iter().copied().collect();
    assert_eq!(
        leaves.len(),
        unique.len(),
        "duplicate leaf BlockId in layout tree"
    );
    assert_eq!(
        &unique, expected_leaves,
        "layout tree leaves diverged from expected block set"
    );
}

#[test]
fn fuzz_split_tree_invariants_25000_iters() {
    let mut rng = Rng::from_env_or(0xF201_A1B2_C3D4_E5F6);
    let sides = [
        SplitSide::Left,
        SplitSide::Right,
        SplitSide::Up,
        SplitSide::Down,
    ];
    let dirs = [
        FocusDirection::Left,
        FocusDirection::Right,
        FocusDirection::Up,
        FocusDirection::Down,
    ];

    let mut root_id = BlockId::new_v7();
    let mut tree_root = LayoutNode::Leaf { block: root_id };
    let mut live_blocks: Vec<BlockId> = vec![root_id];
    let mut live_splits: Vec<SplitId> = Vec::new();
    let mut expected: HashSet<BlockId> = HashSet::from([root_id]);

    for _ in 0..25_000 {
        let op = rng.next_usize(100);
        if op < 30 && live_blocks.len() < 48 {
            // Random split with valid or adversarial ratio.
            let target = live_blocks[rng.next_usize(live_blocks.len())];
            let side = sides[rng.next_usize(sides.len())];
            let raw_ratio = rng.next_f64_adversarial();
            let ratio_res = tree::clamp_ratio(raw_ratio);
            if !raw_ratio.is_finite() {
                assert!(ratio_res.is_err());
            } else {
                let ratio = ratio_res.expect("finite ratio clamps");
                let split_id = SplitId::new_v7();
                let new_block = BlockId::new_v7();
                assert!(tree::split_block(
                    &mut tree_root,
                    target,
                    side,
                    ratio,
                    split_id,
                    new_block
                ));
                live_blocks.push(new_block);
                live_splits.push(split_id);
                expected.insert(new_block);
            }
        } else if op < 55 && !live_splits.is_empty() {
            // Resize split (absolute, delta, both, or neither) with adversarial floats.
            let sp = if rng.next_usize(8) == 0 {
                SplitId::new_v7()
            } else {
                live_splits[rng.next_usize(live_splits.len())]
            };
            let abs = if rng.next_bool() {
                Some(rng.next_f64_adversarial())
            } else {
                None
            };
            let delta = if rng.next_bool() {
                Some(rng.next_f64_adversarial())
            } else {
                None
            };
            let res = tree::resize_split(&mut tree_root, sp, abs, delta);
            if abs.is_none() && delta.is_none()
                || abs.is_some_and(|v| !v.is_finite())
                || delta.is_some_and(|v| !v.is_finite())
            {
                assert!(
                    res.is_err(),
                    "expected error for abs={abs:?} delta={delta:?}"
                );
            } else {
                assert!(res.is_ok(), "unexpected error: {res:?}");
            }
        } else if op < 70 {
            // Swap blocks (valid, self, or missing).
            let a = live_blocks[rng.next_usize(live_blocks.len())];
            let b = if rng.next_usize(6) == 0 {
                BlockId::new_v7()
            } else {
                live_blocks[rng.next_usize(live_blocks.len())]
            };
            let swapped = tree::swap_blocks(&mut tree_root, a, b);
            assert_eq!(swapped, expected.contains(&a) && expected.contains(&b));
        } else if op < 85 {
            // Directional focus must always return None or a distinct live block.
            let cur = live_blocks[rng.next_usize(live_blocks.len())];
            let dir = dirs[rng.next_usize(dirs.len())];
            if let Some(next) = tree::focus_direction(&tree_root, cur, dir) {
                assert_ne!(next, cur);
                assert!(expected.contains(&next));
            }
        } else if op < 97 {
            // Remove a block (or reset when removing the last leaf).
            let idx = rng.next_usize(live_blocks.len());
            let victim = live_blocks.swap_remove(idx);
            expected.remove(&victim);
            let (next_root, removed, next_focus) = tree::remove_block(tree_root, victim);
            assert!(removed);
            match next_root {
                Some(r) => {
                    tree_root = r;
                    if let Some(f) = next_focus {
                        assert!(expected.contains(&f));
                    }
                }
                None => {
                    assert!(expected.is_empty());
                    assert!(next_focus.is_none());
                    root_id = BlockId::new_v7();
                    tree_root = LayoutNode::Leaf { block: root_id };
                    live_blocks = vec![root_id];
                    live_splits.clear();
                    expected.insert(root_id);
                }
            }
        } else {
            // Inject adversarial duplicate leaves & NaN ratio into a cloned layout
            // and verify `sanitize_layout` restores all invariants cleanly.
            let dup = live_blocks[rng.next_usize(live_blocks.len())];
            let corrupted = LayoutNode::Split {
                id: SplitId::new_v7(),
                direction: SplitDirection::Horizontal,
                ratio: rng.next_f64_adversarial(),
                first: Box::new(tree_root.clone()),
                second: Box::new(LayoutNode::Leaf { block: dup }),
            };
            let mut seen = HashSet::new();
            let clean = tree::sanitize_layout(corrupted, &mut seen).expect("non-empty sanitized");
            assert_layout_invariants(&clean, &expected);
        }

        assert_layout_invariants(&tree_root, &expected);
    }
}

fn random_corrupted_layout(rng: &mut Rng, pool: &[BlockId], depth: usize) -> LayoutNode {
    if depth == 0 || rng.next_usize(3) == 0 {
        let b = if pool.is_empty() || rng.next_usize(5) == 0 {
            BlockId::new_v7()
        } else {
            pool[rng.next_usize(pool.len())]
        };
        return LayoutNode::Leaf { block: b };
    }
    LayoutNode::Split {
        id: SplitId::new_v7(),
        direction: if rng.next_bool() {
            SplitDirection::Horizontal
        } else {
            SplitDirection::Vertical
        },
        ratio: rng.next_f64_adversarial(),
        first: Box::new(random_corrupted_layout(rng, pool, depth - 1)),
        second: Box::new(random_corrupted_layout(rng, pool, depth - 1)),
    }
}

#[test]
fn fuzz_snapshot_json_sanitize_and_concurrent_save_5000_iters() {
    let mut rng = Rng::from_env_or(0xF202_55AA_1122_3344);

    // Part A: 2,500 structured adversarial PersistedState mutations through `sanitize_persisted_state`.
    for _ in 0..2_500 {
        let pool_len = 1 + rng.next_usize(8);
        let block_pool: Vec<BlockId> = (0..pool_len).map(|_| BlockId::new_v7()).collect();
        let sess_pool: Vec<SessionId> = (0..3).map(|_| SessionId::new_v7()).collect();
        let win_pool: Vec<WindowId> = (0..4).map(|_| WindowId::new_v7()).collect();

        let num_sessions = rng.next_usize(5);
        let mut sessions = Vec::with_capacity(num_sessions);
        for _ in 0..num_sessions {
            let sid = sess_pool[rng.next_usize(sess_pool.len())];
            let num_windows = rng.next_usize(5);
            let mut windows = Vec::with_capacity(num_windows);
            for _ in 0..num_windows {
                let wid = win_pool[rng.next_usize(win_pool.len())];
                let layout = random_corrupted_layout(&mut rng, &block_pool, 3);
                let num_blocks = rng.next_usize(10);
                let mut blocks = Vec::with_capacity(num_blocks);
                for _ in 0..num_blocks {
                    // Mix referenced blocks, duplicates, and unreferenced ghost blocks.
                    let bid = if rng.next_usize(3) == 0 {
                        BlockId::new_v7()
                    } else {
                        block_pool[rng.next_usize(block_pool.len())]
                    };
                    let mut safe_env = BTreeMap::new();
                    safe_env.insert("ANTHROPIC_API_KEY".to_owned(), "sk-secret".to_owned());
                    safe_env.insert("CLAUDE_CONFIG_DIR".to_owned(), "/tmp/ok\0bad".to_owned());
                    safe_env.insert("CODEX_HOME".to_owned(), "/tmp/codex".to_owned());
                    blocks.push(PersistedBlock {
                        id: bid,
                        label: Some("fuzz".to_owned()),
                        title: None,
                        cwd: "/tmp".to_owned(),
                        sandbox_project_root: None,
                        cols: match rng.next_usize(4) {
                            0 => 0,
                            1 => u16::MAX,
                            2 => 2000,
                            _ => (rng.next_u64() % 1600) as u16,
                        },
                        rows: match rng.next_usize(4) {
                            0 => 0,
                            1 => u16::MAX,
                            2 => 1000,
                            _ => (rng.next_u64() % 800) as u16,
                        },
                        sandboxed: rng.next_bool(),
                        explicit_no_sandbox: match rng.next_usize(3) {
                            0 => None,
                            1 => Some(false),
                            _ => Some(true),
                        },
                        sandbox_policy: Some(SandboxPolicySpec {
                            allow_write_paths: vec![
                                "/tmp/a\0b".to_owned(),
                                "/tmp/clean".to_owned(),
                                "/tmp/ctrl\nline".to_owned(),
                            ],
                            deny_write_paths: vec![
                                "/tmp/deny\0nul".to_owned(),
                                "/tmp/deny_ok".to_owned(),
                            ],
                            allow_network: Some(rng.next_bool()),
                            allow_keychain: Some(rng.next_bool()),
                            allow_ssh_agent: Some(rng.next_bool()),
                        }),
                        safe_env,
                        agent_name: None,
                        agent_session_id: None,
                        has_vt: false,
                    });
                }
                windows.push(PersistedWindow {
                    id: wid,
                    label: None,
                    layout,
                    focused_block: block_pool[rng.next_usize(block_pool.len())],
                    zoomed_block: if rng.next_bool() {
                        Some(block_pool[rng.next_usize(block_pool.len())])
                    } else {
                        None
                    },
                    blocks,
                });
            }
            sessions.push(PersistedSession {
                id: sid,
                label: None,
                active_window: win_pool[rng.next_usize(win_pool.len())],
                windows,
            });
        }

        let raw = PersistedState {
            version: SNAPSHOT_SCHEMA_VERSION,
            saved_at_ms: 1,
            daemon_version: "fuzz".to_owned(),
            clean_shutdown: true,
            sessions,
        };
        let clean = sanitize_persisted_state(
            raw,
            MAX_SESSIONS,
            MAX_WINDOWS_PER_SESSION,
            MAX_BLOCKS_PER_WINDOW,
            MAX_TOTAL_BLOCKS,
        );

        let mut seen_s = HashSet::new();
        let mut seen_w = HashSet::new();
        let mut seen_b = HashSet::new();
        let mut total_blocks = 0usize;
        assert!(clean.sessions.len() <= MAX_SESSIONS);
        for s in &clean.sessions {
            assert!(seen_s.insert(s.id), "duplicate SessionId after sanitize");
            assert!(!s.windows.is_empty());
            assert!(s.windows.len() <= MAX_WINDOWS_PER_SESSION);
            assert!(s.windows.iter().any(|w| w.id == s.active_window));
            for w in &s.windows {
                assert!(seen_w.insert(w.id), "duplicate WindowId after sanitize");
                assert!(!w.blocks.is_empty());
                assert!(w.blocks.len() <= MAX_BLOCKS_PER_WINDOW);
                let block_ids: HashSet<BlockId> = w.blocks.iter().map(|b| b.id).collect();
                assert_eq!(block_ids.len(), w.blocks.len(), "duplicate block in window");
                for &bid in &block_ids {
                    assert!(
                        seen_b.insert(bid),
                        "duplicate BlockId across windows/sessions"
                    );
                }
                assert_layout_invariants(&w.layout, &block_ids);
                assert!(block_ids.contains(&w.focused_block));
                if let Some(z) = w.zoomed_block {
                    assert!(block_ids.contains(&z));
                }
                for b in &w.blocks {
                    total_blocks += 1;
                    assert!(b.cols >= 1 && b.cols <= MAX_COLS);
                    assert!(b.rows >= 1 && b.rows <= MAX_ROWS);
                    assert!(
                        u32::from(b.cols) * u32::from(b.rows) <= MAX_TERMINAL_CELLS,
                        "cell budget exceeded: {}x{}",
                        b.cols,
                        b.rows
                    );
                    assert!(!b.safe_env.contains_key("ANTHROPIC_API_KEY"));
                    assert!(!b.safe_env.contains_key("CLAUDE_CONFIG_DIR"));
                    if let Some(ref sp) = b.sandbox_policy {
                        for p in sp
                            .allow_write_paths
                            .iter()
                            .chain(sp.deny_write_paths.iter())
                        {
                            assert!(!p.contains('\0') && !p.chars().any(|c| c.is_control()));
                        }
                    }
                }
            }
        }
        assert!(total_blocks <= MAX_TOTAL_BLOCKS);
    }

    // Part B: 2,500 corrupted/mutated JSON byte payloads must never panic serde or sanitize.
    let baseline = serde_json::to_vec(&PersistedState {
        version: SNAPSHOT_SCHEMA_VERSION,
        saved_at_ms: 42,
        daemon_version: "0.1.0".to_owned(),
        clean_shutdown: true,
        sessions: vec![],
    })
    .unwrap();
    for _ in 0..2_500 {
        let mut mutated = baseline.clone();
        let edits = 1 + rng.next_usize(12);
        for _ in 0..edits {
            match rng.next_usize(4) {
                0 if !mutated.is_empty() => {
                    let idx = rng.next_usize(mutated.len());
                    mutated[idx] = (rng.next_u64() & 0xff) as u8;
                }
                1 if !mutated.is_empty() => {
                    let new_len = rng.next_usize(mutated.len());
                    mutated.truncate(new_len);
                }
                2 => {
                    mutated.push((rng.next_u64() & 0xff) as u8);
                }
                _ => {
                    let junk = b"{\"version\":1,\"sessions\":[{\"layout\":{\"type\":\"split\",\"ratio\":1e309}}]}";
                    mutated = junk.to_vec();
                }
            }
        }
        if let Ok(parsed) = serde_json::from_slice::<PersistedState>(&mutated) {
            let _ = sanitize_persisted_state(
                parsed,
                MAX_SESSIONS,
                MAX_WINDOWS_PER_SESSION,
                MAX_BLOCKS_PER_WINDOW,
                MAX_TOTAL_BLOCKS,
            );
        }
    }

    // Part C: Concurrent SnapshotStore::save stress test + symlink/mode checks (D1-10, D1-12).
    let tmp = IsolatedTempDir::new("snap");
    let state_dir = tmp.path().join("state");
    let run_dir = tmp.path().join("run");
    fs::create_dir_all(&run_dir).unwrap();
    let store = SnapshotStore::for_run_dir(&state_dir, &run_dir);

    let mut handles = Vec::new();
    for t in 0..8u64 {
        let st = store.clone();
        handles.push(thread::spawn(move || {
            for iter in 0..40u64 {
                let sid = SessionId::new_v7();
                let wid = WindowId::new_v7();
                let bid = BlockId::new_v7();
                let snap = PersistedState {
                    version: SNAPSHOT_SCHEMA_VERSION,
                    saved_at_ms: t * 1000 + iter,
                    daemon_version: "stress".to_owned(),
                    clean_shutdown: false,
                    sessions: vec![PersistedSession {
                        id: sid,
                        label: Some(format!("t{t}-{iter}")),
                        active_window: wid,
                        windows: vec![PersistedWindow {
                            id: wid,
                            label: None,
                            layout: LayoutNode::Leaf { block: bid },
                            focused_block: bid,
                            zoomed_block: None,
                            blocks: vec![PersistedBlock {
                                id: bid,
                                label: None,
                                title: None,
                                cwd: "/tmp".to_owned(),
                                sandbox_project_root: Some("/tmp".to_owned()),
                                cols: 80,
                                rows: 24,
                                sandboxed: true,
                                explicit_no_sandbox: Some(false),
                                sandbox_policy: None,
                                safe_env: BTreeMap::new(),
                                agent_name: None,
                                agent_session_id: None,
                                has_vt: true,
                            }],
                        }],
                    }],
                };
                let vt = format!("thread-{t}-iter-{iter}\r\n").into_bytes();
                st.save(&snap, &[(bid, vt)])
                    .expect("concurrent SnapshotStore::save must never fail");
            }
        }));
    }
    for h in handles {
        h.join().expect("snapshot writer thread panicked");
    }

    // Both state.json and state.json.bak must be 0600, loadable, and leave zero .tmp files.
    for path in [store.state_path(), store.backup_path()] {
        let meta = fs::symlink_metadata(&path).expect("snapshot file exists");
        assert_eq!(meta.permissions().mode() & 0o777, 0o600);
    }
    for entry in fs::read_dir(store.root_dir()).unwrap().flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        assert!(!name.contains(".tmp."), "leaked temp snapshot file: {name}");
    }
    assert!(store.load().is_some());

    // Symlink in place of state.json must be refused (falls back cleanly to valid backup).
    let decoy = tmp.path().join("decoy.json");
    fs::write(
        &decoy,
        b"{\"version\":1,\"saved_at_ms\":999,\"daemon_version\":\"evil\",\"sessions\":[]}",
    )
    .unwrap();
    fs::remove_file(store.state_path()).unwrap();
    std::os::unix::fs::symlink(&decoy, store.state_path()).unwrap();
    let loaded = store
        .load()
        .expect("should fall back to non-symlink backup");
    assert_eq!(loaded.daemon_version, "stress");
}

#[test]
fn fuzz_proc_inspect_and_keys_15000_iters() {
    let mut rng = Rng::from_env_or(0xF203_9988_7766_5544);

    // Part A: 10,000 randomized proc_inspect argv sequences (D1-17).
    let interpreters = [
        "node",
        "nodejs",
        "bun",
        "deno",
        "python",
        "python3",
        "python3.12",
        "ruby",
        "perl",
    ];
    let non_interpreters = ["curl", "sh", "zsh", "ssh", "git", "cat", "rg"];
    let inline_flags = [
        "-c",
        "-e",
        "-p",
        "-m",
        "--eval",
        "--print",
        "--eval=1+1",
        "--print=2+2",
    ];
    let preload_flags = ["-r", "-W", "-X", "--require", "--import", "--env-file"];

    for _ in 0..10_000 {
        let is_interp = rng.next_usize(4) != 0;
        let exec = if is_interp {
            interpreters[rng.next_usize(interpreters.len())]
        } else {
            non_interpreters[rng.next_usize(non_interpreters.len())]
        };
        let mut args: Vec<&str> = vec![exec];
        let mut saw_inline = false;
        let mut saw_script_before_inline = false;
        let n_tokens = rng.next_usize(8);
        for _ in 0..n_tokens {
            match rng.next_usize(6) {
                0 => {
                    args.push(inline_flags[rng.next_usize(inline_flags.len())]);
                    args.push("inline_code()");
                    args.push("SECRET_TOKEN_XYZ");
                    saw_inline = true;
                }
                1 => {
                    args.push(preload_flags[rng.next_usize(preload_flags.len())]);
                    args.push("preload_mod");
                }
                2 => {
                    args.push("--flag=value");
                }
                3 => {
                    args.push("--");
                }
                4 => {
                    if !saw_inline {
                        saw_script_before_inline = true;
                    }
                    args.push("/opt/app/server.js");
                }
                _ => {
                    args.push("API_KEY=SECRET_TOKEN_EQ");
                }
            }
        }

        let (_argv0, script) = extract_safe_argv0_and_script(exec, &args);
        if !is_interp {
            assert_eq!(script, None, "non-interpreter leaked script: {args:?}");
        }
        if let Some(ref s) = script {
            assert!(
                !s.contains("SECRET_TOKEN"),
                "secret leaked into ProcessInfo.script={s:?} for args={args:?}"
            );
            if saw_inline && !saw_script_before_inline {
                panic!("inline flag failed to suppress script={s:?} for args={args:?}");
            }
        }
        // Also fuzz `extract_interpreter_script` directly with inline flag at index 0.
        if saw_inline && !saw_script_before_inline {
            let direct = extract_interpreter_script(&args[1..]);
            assert_eq!(direct, None, "direct inline flag leaked {direct:?}");
        }
    }

    // Part B: 5,000 randomized key-name inputs into `encode_key_name`.
    let terms = [
        Terminal::new(TermConfig::new(80, 24)),
        {
            let mut t = Terminal::new(TermConfig::new(80, 24));
            t.set_mode(Mode::CursorKeys, true);
            t
        },
        {
            let mut t = Terminal::new(TermConfig::new(80, 24));
            t.feed(b"\x1b[>1u"); // Kitty keyboard protocol disambiguate mode
            t
        },
    ];
    let mod_prefixes = [
        "", "C-", "M-", "S-", "Ctrl-", "Alt+", "Meta-", "Shift-", "Super-", "C-M-S-",
    ];
    let bases = [
        "",
        "Enter",
        "Tab",
        "BTab",
        "BackTab",
        "Escape",
        "Space",
        "BSpace",
        "Up",
        "Down",
        "Left",
        "Right",
        "Home",
        "End",
        "PageUp",
        "PageDown",
        "F1",
        "F12",
        "a",
        "Z",
        "0",
        "/",
        "-",
        "é",
        "🚀",
        "\0",
        "\n",
        "UnknownKeyName",
    ];
    for _ in 0..5_000 {
        let term = &terms[rng.next_usize(terms.len())];
        let spec = if rng.next_usize(4) == 0 {
            let len = rng.next_usize(32);
            let mut s = String::with_capacity(len);
            for _ in 0..len {
                let ch = char::from_u32((rng.next_u64() % 0x100) as u32).unwrap_or('?');
                s.push(ch);
            }
            s
        } else {
            format!(
                "{}{}",
                mod_prefixes[rng.next_usize(mod_prefixes.len())],
                bases[rng.next_usize(bases.len())]
            )
        };
        if let Ok(bytes) = encode_key_name(term, &spec) {
            assert!(!bytes.is_empty(), "empty encoding for Ok key `{spec:?}`");
        }
    }
}

fn write_raw_frame(stream: &mut UnixStream, payload: &[u8]) -> std::io::Result<()> {
    let header = (payload.len() as u32).to_be_bytes();
    stream.write_all(&header)?;
    stream.write_all(payload)?;
    stream.flush()
}

fn read_control_resp(stream: &mut UnixStream) -> std::io::Result<Response> {
    let mut hdr = [0u8; 4];
    stream.read_exact(&mut hdr)?;
    let len = u32::from_be_bytes(hdr) as usize;
    assert!(len <= MAX_CONTROL_FRAME_BYTES);
    let mut buf = vec![0u8; len];
    stream.read_exact(&mut buf)?;
    serde_json::from_slice(&buf)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))
}

#[test]
fn fuzz_live_isolated_aimd_unix_socket_chaos_and_regressions() {
    let tmp = IsolatedTempDir::new("live");
    let run_dir = tmp.path().join("run");
    let state_dir = tmp.path().join("state");
    let home_dir = tmp.path().join("home");
    let work_dir = tmp.path().join("work");
    for d in [&run_dir, &state_dir, &home_dir, &work_dir] {
        fs::create_dir_all(d).unwrap();
    }
    let owner_sock = run_dir.join("owner.sock");
    let block_sock = run_dir.join("aimd.sock");

    let audit = Arc::new(AuditLog::open_in(&state_dir).expect("open isolated audit log"));
    let state = ServerState::new(
        home_dir.clone(),
        run_dir.clone(),
        state_dir.clone(),
        owner_sock.clone(),
        block_sock.clone(),
        PathBuf::from("/usr/bin/true"),
        None,
        audit,
    );
    let rp = RestorePolicy {
        restore: false,
        save_enabled: false,
        ..RestorePolicy::default()
    };
    state.set_restore_policy(rp);

    let state_for_server = Arc::clone(&state);
    let run_dir_server = run_dir.clone();
    let server_thread = thread::spawn(move || {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("build tokio runtime");
        rt.block_on(async move {
            let listeners = SocketListeners::bind(&run_dir_server).expect("bind isolated sockets");
            run_server(listeners, state_for_server)
                .await
                .expect("run_server clean exit");
        });
    });

    // Wait for isolated `owner.sock` to accept connections.
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if owner_sock.exists() && ControlClient::connect(&owner_sock, None).is_ok() {
            break;
        }
        thread::sleep(Duration::from_millis(15));
    }
    let mut owner = ControlClient::connect(&owner_sock, None).expect("connect isolated owner.sock");

    // 1. Blast 120 randomized malformed frames at owner.sock and aimd.sock (D1-5).
    let mut rng = Rng::from_env_or(0xF204_CAFE_BABE_1234);
    for i in 0..120usize {
        let sock = if i % 3 == 0 { &block_sock } else { &owner_sock };
        let Ok(mut s) = UnixStream::connect(sock) else {
            continue;
        };
        let _ = s.set_write_timeout(Some(Duration::from_millis(200)));
        let _ = s.set_read_timeout(Some(Duration::from_millis(200)));
        match i % 6 {
            0 => {
                // 16 MiB length header + immediate EOF (must NOT upfront-allocate 16 MiB).
                let _ = s.write_all(&(MAX_CONTROL_FRAME_BYTES as u32).to_be_bytes());
            }
            1 => {
                // Oversized length header (> MAX_CONTROL_FRAME_BYTES) + junk.
                let _ = s.write_all(&u32::MAX.to_be_bytes());
                let _ = s.write_all(b"garbage");
            }
            2 => {
                // Truncated JSON payload.
                let _ = write_raw_frame(&mut s, b"{\"id\":1,\"method\":\"session.list\"");
            }
            3 => {
                // Random garbage bytes.
                let len = 1 + rng.next_usize(128);
                let mut junk = vec![0u8; len];
                for b in &mut junk {
                    *b = (rng.next_u64() & 0xff) as u8;
                }
                let _ = write_raw_frame(&mut s, &junk);
            }
            4 => {
                // Valid frame calling unknown method.
                let req = Request {
                    id: i as u64,
                    method: format!("fuzz.unknown_{i}"),
                    params: serde_json::json!({}),
                    token: None,
                    host: None,
                };
                let payload = serde_json::to_vec(&req).unwrap();
                let _ = write_raw_frame(&mut s, &payload);
                let _ = read_control_resp(&mut s);
            }
            _ => {
                // Immediate EOF without sending anything.
            }
        }
    }

    // 2. Verify D1-3 (`cols: 65535`) and D1-4 (NUL in `deny_write_paths`) return InvalidParams!
    let huge_dims_err = owner
        .call::<_, SessionCreateResult>(
            "session.create",
            &SessionCreateParams {
                cwd: Some(work_dir.to_string_lossy().into_owned()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "sleep 30".to_owned(),
                ]),
                cols: Some(u16::MAX),
                rows: Some(u16::MAX),
                no_sandbox: true,
                ..Default::default()
            },
        )
        .unwrap_err();
    match huge_dims_err {
        ClientError::Rpc(e) => assert_eq!(e.code, ErrorCode::InvalidParams),
        other => panic!("expected InvalidParams for 65535x65535, got {other:?}"),
    }

    let nul_policy_err = owner
        .call::<_, SessionCreateResult>(
            "session.create",
            &SessionCreateParams {
                cwd: Some(work_dir.to_string_lossy().into_owned()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "sleep 30".to_owned(),
                ]),
                no_sandbox: false,
                sandbox_policy: Some(SandboxPolicySpec {
                    deny_write_paths: vec!["/tmp/bad\0nul".to_owned()],
                    ..Default::default()
                }),
                ..Default::default()
            },
        )
        .unwrap_err();
    match nul_policy_err {
        ClientError::Rpc(e) => assert_eq!(e.code, ErrorCode::InvalidParams),
        other => panic!("expected InvalidParams for NUL in deny_write_paths, got {other:?}"),
    }

    // 3. Create a real block with a strict sandbox_policy (no_sandbox=false if unconfined, else true)
    //    and test data.attach invalid frames + FRAME_RESIZE 65535x65535 clamping (D1-3, D1-9).
    let strict_policy = SandboxPolicySpec {
        allow_write_paths: Vec::new(),
        deny_write_paths: vec![work_dir.join("locked").to_string_lossy().into_owned()],
        allow_network: Some(false),
        allow_keychain: Some(false),
        allow_ssh_agent: Some(false),
    };
    #[cfg(target_os = "macos")]
    let no_sandbox = nd7_core::sandbox::is_confined();
    #[cfg(not(target_os = "macos"))]
    let no_sandbox = true;
    let created: SessionCreateResult = owner
        .call(
            "session.create",
            &SessionCreateParams {
                label: Some("chaos".to_owned()),
                cwd: Some(work_dir.to_string_lossy().into_owned()),
                argv: Some(vec![
                    "/bin/sh".to_owned(),
                    "-c".to_owned(),
                    "sleep 30".to_owned(),
                ]),
                cols: Some(80),
                rows: Some(24),
                no_sandbox,
                sandbox_policy: Some(strict_policy.clone()),
                ..Default::default()
            },
        )
        .expect("create valid session after chaos blast");

    // 3a. Blast `data.attach` with FRAME_RESIZE(65535, 65535) and then malformed 0x00000000 frame!
    {
        let mut raw_data = UnixStream::connect(&owner_sock).expect("connect data.attach");
        raw_data
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let attach_req = Request {
            id: 1,
            method: "data.attach".to_owned(),
            params: serde_json::json!({ "block": created.block_id }),
            token: None,
            host: None,
        };
        write_raw_frame(&mut raw_data, &serde_json::to_vec(&attach_req).unwrap()).unwrap();
        let ack = read_control_resp(&mut raw_data).expect("data.attach ack");
        assert!(ack.error.is_none());

        // Send oversized FRAME_RESIZE (65535x65535) -> must clamp, never OOM!
        let resize_payload = ResizePayload {
            cols: u16::MAX,
            rows: u16::MAX,
            cell_width_px: None,
            cell_height_px: None,
        }
        .encode();
        let resize_hdr = encode_data_header(FRAME_RESIZE, resize_payload.len()).unwrap();
        raw_data.write_all(&resize_hdr).unwrap();
        raw_data.write_all(&resize_payload).unwrap();
        raw_data.flush().unwrap();

        // Now send invalid zero-length data frame `0x00000000` -> must exit cleanly without leaking out_task!
        raw_data.write_all(&0u32.to_be_bytes()).unwrap();
        raw_data.flush().unwrap();
    }
    thread::sleep(Duration::from_millis(80));

    let view_after_resize: SessionView = owner
        .call(
            "session.view",
            &SessionViewParams {
                session: created.session.id,
            },
        )
        .expect("session.view after resize");
    let blk = &view_after_resize.windows[0].blocks[0];
    assert!(blk.cols <= MAX_COLS && blk.rows <= MAX_ROWS);
    assert!(u32::from(blk.cols) * u32::from(blk.rows) <= MAX_TERMINAL_CELLS);

    // 4. Verify D1-16: `session.focus_direction` no-op does not bump revision.
    let rev_before = view_after_resize.revision;
    let view_noop: SessionView = owner
        .call(
            "session.focus_direction",
            &SessionFocusDirectionParams {
                session: created.session.id,
                window: Some(created.window_id),
                direction: FocusDirection::Right,
            },
        )
        .expect("focus_direction no-op");
    assert_eq!(view_noop.revision, rev_before);

    // 5. Verify D1-2 + D1-8: `block.respawn` preserves `sandbox_policy` when omitted
    //    and old runtime's exit does NOT wipe the respawned runtime's PID marker!
    let respawned = owner
        .call::<_, nd7_proto::layout::BlockView>(
            "block.respawn",
            &BlockRespawnParams {
                block: created.block_id,
                argv: None,
                cwd: None,
                no_sandbox: false,
                sandboxed: None,
                sandbox_policy: None,
                env: BTreeMap::new(),
            },
        )
        .expect("block.respawn");
    let new_pid = respawned.pid.expect("respawned pid");
    thread::sleep(Duration::from_millis(120));
    if respawned.sandboxed {
        let pid_marker = run_dir
            .join("blocks")
            .join("by-pid")
            .join(new_pid.to_string());
        assert!(
            pid_marker.exists(),
            "stale pre-respawn exit must NOT wipe respawned PID marker {}",
            pid_marker.display()
        );
    }
    // Verify `block.respawn(sandbox_policy: None)` preserved `strict_policy` in daemon state!
    let _ = state
        .save_snapshot_now(false, false)
        .expect("snapshot after respawn");
    let snap_store = SnapshotStore::for_run_dir(&state_dir, &run_dir);
    let saved = snap_store.load().expect("load saved snapshot");
    assert_eq!(
        saved.sessions[0].windows[0].blocks[0].sandbox_policy,
        Some(strict_policy),
        "block.respawn with sandbox_policy: None must preserve existing sandbox_policy"
    );

    // 6. Verify server is completely healthy after all chaos.
    let ver: ServerVersionResult = owner
        .call("server.version", &EmptyParams {})
        .expect("server.version still healthy");
    assert_eq!(ver.pid, std::process::id());
    drop(owner);

    // 7. Verify D1-7: `server.stop` sent on a connection with an active `session.attach`
    //    subscription MUST return promptly and shut down without deadlocking!
    let mut attached = UnixStream::connect(&owner_sock).expect("connect for session.attach + stop");
    attached
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    let attach_req = Request {
        id: 10,
        method: "session.attach".to_owned(),
        params: serde_json::to_value(SessionAttachParams {
            session: Some(created.session.id),
            all: false,
        })
        .unwrap(),
        token: None,
        host: None,
    };
    write_raw_frame(&mut attached, &serde_json::to_vec(&attach_req).unwrap()).unwrap();
    let attach_resp = read_control_resp(&mut attached).expect("session.attach response");
    let attach_res: SessionAttachResult =
        serde_json::from_value(attach_resp.result.expect("attach result")).unwrap();
    assert!(attach_res.subscribed);

    let stop_req = Request {
        id: 11,
        method: "server.stop".to_owned(),
        params: serde_json::to_value(ServerStopParams { discard: true }).unwrap(),
        token: None,
        host: None,
    };
    write_raw_frame(&mut attached, &serde_json::to_vec(&stop_req).unwrap()).unwrap();

    // Drain any interleaved event frames until we receive response id=11.
    let stop_deadline = Instant::now() + Duration::from_secs(3);
    let mut got_stop_ok = false;
    while Instant::now() < stop_deadline {
        let mut hdr = [0u8; 4];
        attached
            .read_exact(&mut hdr)
            .expect("read stop response frame");
        let len = u32::from_be_bytes(hdr) as usize;
        let mut buf = vec![0u8; len];
        attached.read_exact(&mut buf).expect("read stop payload");
        if let Ok(resp) = serde_json::from_slice::<Response>(&buf)
            && resp.id == 11
        {
            let res: ServerStopResult =
                serde_json::from_value(resp.result.expect("stop result")).unwrap();
            assert!(res.stopped);
            got_stop_ok = true;
            break;
        }
    }
    assert!(
        got_stop_ok,
        "server.stop on session.attach-subscribed connection timed out / deadlocked!"
    );
    drop(attached);

    server_thread
        .join()
        .expect("aimd server thread exited cleanly");
}
