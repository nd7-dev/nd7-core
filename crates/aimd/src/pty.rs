//! PTY spawning, F2 Seatbelt block confinement, `nd7term` screen/scrollback
//! state, and zero-copy `Bytes` output fan-out for a single block.

use std::{
    collections::{BTreeMap, VecDeque},
    ffi::c_int,
    fs::File,
    io::{self, Write},
    os::unix::{
        io::{AsRawFd, FromRawFd, OwnedFd, RawFd},
        process::{CommandExt, ExitStatusExt},
    },
    path::PathBuf,
    process::{Command, Stdio},
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicBool, AtomicI32, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

use bytes::Bytes;
use nd7_core::agent_config;
use nd7_core::policy::SandboxPolicyOverrides;
use nd7_proto::{
    data::compress_frame_payload, id::BlockId, layout::AgentAttentionState, methods::CaptureFormat,
};
use nd7term::{
    Config as TermConfig, Event as TermEvent, EventCollector, Mode, Rgb, ScreenPoint, Selection,
    Terminal,
    formatter::{Format, FormatterOptions, extras, format_terminal},
    grid::{ColorScheme, DeviceAttributes, ProgramStatusReport, ProgramStatusState},
    osc::ProgressState,
    size_report::Size as SizeReportSize,
};
use tokio::sync::{Notify, broadcast, watch};

use crate::peer::{ProcessIdentity, process_identity};
use crate::proc_inspect::{
    ForegroundSnapshot, ProcPollContext, inspect_foreground, inspect_foreground_with_ctx,
};

/// Default server-side scrollback cap in lines (per F1 specification).
pub const DEFAULT_SCROLLBACK_LINES: usize = 10_000;
/// Default server-side scrollback byte cap (10 MiB, matching `nd7-render`).
/// Overrides `libnd7term`'s 10 KiB default so wide panes retain thousands of
/// scrollback lines rather than pruning to ~7 lines while remaining bounded.
pub const DEFAULT_SCROLLBACK_BYTES: usize = 10 * 1024 * 1024;
/// Default initial PTY width.
pub const DEFAULT_COLS: u16 = 80;
/// Default initial PTY height.
pub const DEFAULT_ROWS: u16 = 24;
/// Maximum allowed terminal width in columns (prevents grid OOM).
pub const MAX_COLS: u16 = 1024;
/// Maximum allowed terminal height in rows (prevents grid OOM).
pub const MAX_ROWS: u16 = 512;
/// Maximum allowed total cells (`cols * rows <= 262_144`, prevents grid OOM).
pub const MAX_TERMINAL_CELLS: u32 = 262_144;

/// Clamps `(cols, rows)` into `1..=MAX_COLS`, `1..=MAX_ROWS` and ensures
/// `u32::from(cols) * u32::from(rows) <= MAX_TERMINAL_CELLS`.
pub fn clamp_terminal_dims(cols: u16, rows: u16) -> (u16, u16) {
    let cols = cols.clamp(1, MAX_COLS);
    let max_rows_for_cols = (MAX_TERMINAL_CELLS / u32::from(cols)).min(u32::from(MAX_ROWS)) as u16;
    let rows = rows.clamp(1, max_rows_for_cols.max(1));
    (cols, rows)
}
/// PTY read buffer size tuned for batched streaming with minimal syscalls.
const PTY_READ_BUF_BYTES: usize = 64 * 1024;
/// Broadcast channel capacity (number of batched chunks per attached subscriber).
const OUTPUT_CHANNEL_CAP: usize = 2048;
/// Bounded deadline for foreground PTY input writes (`write_raw`).
const PTY_WRITE_TIMEOUT: Duration = Duration::from_secs(2);
/// Tight deadline for unsolicited terminal query answerback writes from `pty_reader_loop`.
const PTY_REPLY_WRITE_TIMEOUT: Duration = Duration::from_millis(50);
/// Maximum answerback bytes buffered per PTY read flush (prevents query-flood deadlock).
const MAX_PTY_REPLY_BYTES: usize = 4096;

/// Default Aim Dark terminal colors so OSC 10/11/12 queries from TUIs
/// (Claude Code, Neovim, Codex, bat, delta) answer immediately with real RGB
/// values instead of timing out (matching Ghostty 1.4.0).
const DEFAULT_BG: Rgb = Rgb::new(0x0D, 0x0E, 0x10);
const DEFAULT_FG: Rgb = Rgb::new(0xF2, 0xF2, 0xEE);
const DEFAULT_CURSOR: Rgb = Rgb::new(0x24, 0xA1, 0x48);

/// Prefix prepended to mid-session resync `0x04` VT snapshots (`RIS` + `CSI 3 J`)
/// so attached clients reset modes/screen/cursor and clear scrollback before replaying.
pub const VT_RESYNC_RESET_PREFIX: &[u8] = b"\x1bc\x1b[3J";
/// Prefix prepended to viewport-only congestion resync (`0x07`) frames so clients
/// reset visible screen cells, volatile modes/margins, and any open OSC 8 hyperlink
/// without wiping scrollback.
///
/// Must begin with `SGR 0 + CUP + ED 2` (`\x1b[0m\x1b[H\x1b[2J`) so client-side
/// `viewportResetPrefix` detection remains backward-compatible.
pub const VT_VIEWPORT_RESET_PREFIX: &[u8] =
    b"\x1b[0m\x1b[H\x1b[2J\x1b[?2026l\x1b[?6l\x1b[?69l\x1b[r\x1b[4l\x1b[?7h\x1b]8;;\x1b\\\x1b[H";
/// Maximum total bytes retained per block in the gapless reconnect replay ring.
pub const REPLAY_RING_MAX_BYTES: usize = 64 * 1024;

struct TerminalState {
    terminal: Terminal,
    output_seq: u64,
    cell_width_px: u32,
    cell_height_px: u32,
    replay_ring: VecDeque<(u64, Bytes)>,
    replay_ring_bytes: usize,
    replay_ring_evicted: bool,
}

impl TerminalState {
    fn push_replay_chunk(&mut self, seq: u64, chunk: Bytes) {
        if chunk.len() > REPLAY_RING_MAX_BYTES {
            self.replay_ring.clear();
            self.replay_ring_bytes = 0;
            self.replay_ring_evicted = true;
            return;
        }
        while self.replay_ring_bytes + chunk.len() > REPLAY_RING_MAX_BYTES {
            if let Some((_, dropped)) = self.replay_ring.pop_front() {
                self.replay_ring_bytes = self.replay_ring_bytes.saturating_sub(dropped.len());
                self.replay_ring_evicted = true;
            } else {
                break;
            }
        }
        self.replay_ring_bytes += chunk.len();
        self.replay_ring.push_back((seq, chunk));
    }

    /// Returns exact missed chunks since `last_seq` if contiguous in the ring.
    fn replay_since(&self, last_seq: u64) -> Option<(Vec<Bytes>, u64)> {
        if last_seq == self.output_seq {
            return Some((Vec::new(), self.output_seq));
        }
        if last_seq > self.output_seq {
            return None;
        }
        let first_seq = self.replay_ring.front().map(|(s, _)| *s)?;
        // Need chunk `last_seq + 1` to still be present in the ring.
        if first_seq > last_seq.saturating_add(1) {
            return None;
        }
        let chunks: Vec<Bytes> = self
            .replay_ring
            .iter()
            .filter(|(s, _)| *s > last_seq)
            .map(|(_, b)| b.clone())
            .collect();
        Some((chunks, self.output_seq))
    }
}

/// Returns `true` when `term` has the standard 8-column default tabstops
/// (`8, 16, ... < cols - 1`), matching `libnd7term`'s `Tabstops::reset(8)`.
fn has_default_tabstops(term: &Terminal) -> bool {
    let cols = usize::from(term.cols());
    (0..cols).all(|col| {
        let expected = col > 0 && col + 1 < cols && col % 8 == 0;
        term.tabstop_at(col) == expected
    })
}

/// Generates a full `0x04` VT replay snapshot for newly attached or resyncing
/// clients.
///
/// Omits `extras::TABSTOPS` when `term` still has standard 8-column default
/// tabstops. Emitting `TBC 3` (`\x1b[3g`) + `HTS` only for `0..term.cols()`
/// permanently wipes tabstops at `>= term.cols()` on clients that are already
/// wider than the server's pre-resize width (e.g. a 160-col window attaching
/// to a newly spawned 80-col block), breaking `HT` (`\t`) and `CBT` (`CSI Z`).
pub fn format_snapshot_vt(term: &Terminal) -> Vec<u8> {
    let mut ex = extras::ALL;
    if has_default_tabstops(term) {
        ex &= !extras::TABSTOPS;
    }
    let opts = FormatterOptions {
        emit: Format::Vt,
        unwrap: false,
        trim: false,
        selection: None,
        extras: ex,
        ..FormatterOptions::default()
    };
    format_terminal(term, &opts)
}

/// Renders only the visible viewport (`rows x cols`) plus active terminal modes
/// and cursor state in O(rows) time, avoiding 10,000-line scrollback serialization
/// during active WAN congestion bursts.
pub fn format_viewport_vt(term: &Terminal) -> Vec<u8> {
    let cols = term.cols();
    let rows = term.rows();
    let total = term.total_rows();
    if cols == 0 || rows == 0 || total == 0 {
        return VT_VIEWPORT_RESET_PREFIX.to_vec();
    }
    let start_y = total.saturating_sub(usize::from(rows));
    let end_y = total.saturating_sub(1);
    let sel = Selection {
        start: ScreenPoint::new(start_y, 0),
        end: ScreenPoint::new(end_y, cols - 1),
        rectangle: false,
    };
    let opts = FormatterOptions {
        emit: Format::Vt,
        unwrap: false,
        trim: false,
        selection: Some(sel),
        extras: extras::MODES
            | extras::SCROLLING_REGION
            | extras::CURSOR
            | extras::STYLE
            | extras::HYPERLINK
            | extras::KEYBOARD
            | extras::KITTY_KEYBOARD
            | extras::CHARSETS,
        ..FormatterOptions::default()
    };
    let body = format_terminal(term, &opts);
    let mut out = Vec::with_capacity(VT_VIEWPORT_RESET_PREFIX.len() + body.len());
    out.extend_from_slice(VT_VIEWPORT_RESET_PREFIX);
    out.extend_from_slice(&body);
    out
}

fn new_daemon_terminal(cols: u16, rows: u16) -> Terminal {
    let mut term = Terminal::new(TermConfig::new(cols, rows));
    // Match Ghostty 1.4.0 and nd7-render: enable DEC mode 2027 (grapheme
    // clustering) as the reset default so ZWJ emoji and combining clusters
    // agree across aimd, nd7-render, and DECRQM `?2027$p`.
    term.set_mode_default(Mode::GraphemeCluster, true);
    term.set_scrollback_max_bytes(Some(DEFAULT_SCROLLBACK_BYTES));
    term.set_scrollback_max_lines(Some(DEFAULT_SCROLLBACK_LINES));
    term.set_default_background(Some(DEFAULT_BG));
    term.set_default_foreground(Some(DEFAULT_FG));
    term.set_default_cursor(Some(DEFAULT_CURSOR));
    term
}

/// Live exit state published to `block.wait` waiters.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ExitState {
    pub exited: bool,
    pub exit_code: Option<i32>,
}

/// Parameters for spawning a block's root process inside a PTY.
pub struct SpawnSpec {
    pub block_id: BlockId,
    pub runtime_gen: u64,
    pub argv: Vec<String>,
    pub cwd: PathBuf,
    pub cols: u16,
    pub rows: u16,
    pub sandboxed: bool,
    pub sandbox_policy: SandboxPolicyOverrides,
    pub env: BTreeMap<String, String>,
    pub home: PathBuf,
    pub run_dir: PathBuf,
    pub state_dir: PathBuf,
    pub owner_sock: PathBuf,
    pub block_sock: PathBuf,
    pub token: String,
    pub nd7_bin: PathBuf,
    pub nd7_exec_bin: Option<PathBuf>,
    /// Optional pre-hydrated VT scrollback fed into the terminal before PTY output arrives.
    pub initial_vt: Option<Vec<u8>>,
}

/// Callback invoked when the block's root process exits (after PTY output has drained).
pub type OnExitCallback = Box<dyn FnOnce(BlockId, Option<i32>) + Send + 'static>;

/// Callback invoked when a block's PTY emits a semantic terminal status signal
/// (`OSC 7501` program status or `OSC 9;4` progress pause/error fallback).
pub type OnStatusCallback =
    Box<dyn Fn(BlockId, AgentAttentionState, Option<String>) + Send + 'static>;

/// `Send`-able exclusive slot for the PTY master write `File`.
///
/// Allows `write_raw_async` to hold the write lock continuously across a
/// non-blocking fast-path partial write and its `spawn_blocking` completion
/// (preventing mid-escape-sequence interleaving between concurrent writers),
/// while also allowing synchronous `write_raw` callers (including inside
/// `current_thread` tests) to wait safely without panicking.
struct PtyWriteSlot {
    state: Mutex<Option<File>>,
    condvar: Condvar,
    notify: Notify,
}

impl PtyWriteSlot {
    fn new(file: File) -> Self {
        Self {
            state: Mutex::new(Some(file)),
            condvar: Condvar::new(),
            notify: Notify::new(),
        }
    }

    fn try_lock(self: &Arc<Self>) -> Option<PtyWriteGuard> {
        let file = self.state.lock().expect("pty write lock poisoned").take()?;
        Some(PtyWriteGuard {
            slot: Arc::clone(self),
            file: Some(file),
        })
    }

    fn lock_sync(self: &Arc<Self>) -> PtyWriteGuard {
        let mut guard = self.state.lock().expect("pty write lock poisoned");
        loop {
            if let Some(file) = guard.take() {
                return PtyWriteGuard {
                    slot: Arc::clone(self),
                    file: Some(file),
                };
            }
            guard = self.condvar.wait(guard).expect("pty write lock poisoned");
        }
    }

    fn lock_sync_timeout(self: &Arc<Self>, timeout: Duration) -> Option<PtyWriteGuard> {
        let deadline = Instant::now() + timeout;
        let mut guard = self.state.lock().expect("pty write lock poisoned");
        loop {
            if let Some(file) = guard.take() {
                return Some(PtyWriteGuard {
                    slot: Arc::clone(self),
                    file: Some(file),
                });
            }
            let remaining = deadline.checked_duration_since(Instant::now())?;
            if remaining.is_zero() {
                return None;
            }
            let (next_guard, wait_res) = self
                .condvar
                .wait_timeout(guard, remaining)
                .expect("pty write lock poisoned");
            guard = next_guard;
            if wait_res.timed_out() {
                if let Some(file) = guard.take() {
                    return Some(PtyWriteGuard {
                        slot: Arc::clone(self),
                        file: Some(file),
                    });
                }
                return None;
            }
        }
    }

    async fn lock_async(self: &Arc<Self>) -> PtyWriteGuard {
        loop {
            let notified = self.notify.notified();
            tokio::pin!(notified);
            // Register as a waiter BEFORE inspecting `state` so a concurrent
            // `Drop` notification can never be missed.
            notified.as_mut().enable();
            if let Some(file) = self.state.lock().expect("pty write lock poisoned").take() {
                return PtyWriteGuard {
                    slot: Arc::clone(self),
                    file: Some(file),
                };
            }
            notified.await;
        }
    }
}

struct PtyWriteGuard {
    slot: Arc<PtyWriteSlot>,
    file: Option<File>,
}

impl std::ops::Deref for PtyWriteGuard {
    type Target = File;

    fn deref(&self) -> &Self::Target {
        self.file.as_ref().expect("pty write guard holds file")
    }
}

impl std::ops::DerefMut for PtyWriteGuard {
    fn deref_mut(&mut self) -> &mut Self::Target {
        self.file.as_mut().expect("pty write guard holds file")
    }
}

impl Drop for PtyWriteGuard {
    fn drop(&mut self) {
        if let Some(file) = self.file.take() {
            *self.slot.state.lock().expect("pty write lock poisoned") = Some(file);
            self.slot.condvar.notify_one();
            self.slot.notify.notify_one();
        }
    }
}

/// Owns a block's live PTY master, child PID, `nd7term::Terminal` screen state,
/// output broadcast channel, and exit watcher.
pub struct BlockRuntime {
    master_write: Arc<PtyWriteSlot>,
    resize_lock: Mutex<()>,
    master_fd: RawFd,
    stop_w: Mutex<Option<OwnedFd>>,
    pid: u32,
    runtime_gen: u64,
    process_id: ProcessIdentity,
    terminal: Arc<Mutex<TerminalState>>,
    title: Arc<Mutex<Option<String>>>,
    foreground: Mutex<ForegroundSnapshot>,
    output_tx: broadcast::Sender<(u64, Bytes)>,
    exit_rx: watch::Receiver<ExitState>,
    suppress_exit: Arc<AtomicBool>,
    /// Resolved argv actually launched (for `BlockView`).
    pub argv: Vec<String>,
    /// Original user-supplied argv before agent flag injection (used by `block.respawn`).
    pub raw_argv: Vec<String>,
    pub cwd: PathBuf,
    pub sandboxed: bool,
    policy_hash: String,
}

impl BlockRuntime {
    /// Spawns a new PTY-backed block process (confined under the ADR-0013
    /// Seatbelt block profile on macOS unless `spec.sandboxed == false`).
    pub fn spawn(
        spec: SpawnSpec,
        on_exit: OnExitCallback,
        on_status: OnStatusCallback,
    ) -> io::Result<Self> {
        let (cols, rows) = clamp_terminal_dims(spec.cols, spec.rows);

        let (master_fd, slave_fd) = open_pty_pair(cols, rows)?;
        let master_raw = master_fd.as_raw_fd();
        set_nonblocking(master_raw)?;
        // Pre-allocate all daemon-side CLOEXEC FDs and self-pipes BEFORE spawning
        // the child process so FD-exhaustion errors cannot leak a spawned child.
        let master_read_fd = dup_cloexec(master_raw)?;
        let (notify_r, notify_w) = open_pipe_cloexec()?;
        let (stop_r, stop_w) = open_pipe_cloexec()?;

        // Keep child stdio duplicates CLOEXEC in the parent so concurrent block
        // spawns cannot inherit another block's slave PTY; `Command` dup2s them
        // onto FDs 0/1/2 after `fork()`, which clears CLOEXEC for the target child.
        let stdin_fd = dup_cloexec(slave_fd.as_raw_fd())?;
        let stdout_fd = dup_cloexec(slave_fd.as_raw_fd())?;
        let stderr_fd = dup_cloexec(slave_fd.as_raw_fd())?;

        let raw_argv = spec.argv.clone();
        let (program, args, display_argv) = resolve_spawn_argv(&spec)?;

        let (mut cmd, effective_sandboxed, policy_hash) = build_command(&program, &spec)?;
        let once_dir = spec.run_dir.join("once").join(spec.block_id.to_string());
        cmd.args(&args)
            .current_dir(&spec.cwd)
            .stdin(Stdio::from(stdin_fd))
            .stdout(Stdio::from(stdout_fd))
            .stderr(Stdio::from(stderr_fd))
            .env("TERM", "xterm-256color")
            .env("COLORTERM", "truecolor")
            .env("TERM_PROGRAM", "Aim")
            .env("TERM_PROGRAM_VERSION", env!("CARGO_PKG_VERSION"))
            .env_remove("REX_BLOCK")
            .env_remove("REX_SESSION")
            .env_remove("REX_WINDOW")
            .env_remove("REX_SERVER")
            .env("ND7_BLOCK", spec.block_id.to_string())
            .env("ND7_SERVER", &spec.block_sock)
            .env("ND7_RUN_DIR", &spec.run_dir)
            .env("ND7_ONCE_DIR", &once_dir)
            .env("ND7_TOKEN", &spec.token);

        // Apply per-launcher custom environment variables (e.g., `CLAUDE_CONFIG_DIR`),
        // never allowing overrides of daemon-owned `ND7_*` control variables.
        for (key, value) in &spec.env {
            let trimmed = key.trim();
            if trimmed.is_empty()
                || trimmed.starts_with("ND7_")
                || trimmed.contains('=')
                || trimmed.contains('\0')
                || value.contains('\0')
            {
                continue;
            }
            cmd.env(trimmed, value);
        }

        if spec.sandboxed {
            // macOS Seatbelt does not allow nested `sandbox-exec`; tell Homebrew
            // not to nest its own Seatbelt call if invoked inside a sandboxed pane.
            cmd.env("HOMEBREW_NO_SANDBOX", "1");
            if !spec.sandbox_policy.allow_ssh_agent {
                cmd.env_remove("SSH_AUTH_SOCK");
            }
        }

        // Strip non-interactive pager/editor overrides inherited when `Aim.app`
        // or `aimd` was launched from an agent/scripted shell so interactive
        // commands like `git log` use the user's real pager (`delta` / `less`).
        if std::env::var("PAGER").ok().as_deref() == Some("cat") {
            cmd.env_remove("PAGER");
        }
        if std::env::var("GIT_PAGER").ok().as_deref() == Some("cat") {
            cmd.env_remove("GIT_PAGER");
        }
        if std::env::var("GIT_EDITOR").ok().as_deref() == Some("false") {
            cmd.env_remove("GIT_EDITOR");
        }

        // Create a new session and acquire the slave PTY (fd 0) as the
        // controlling terminal in the child process before exec.
        unsafe {
            cmd.pre_exec(|| {
                if libc::setsid() == -1 {
                    return Err(io::Error::last_os_error());
                }
                #[allow(clippy::unnecessary_cast)]
                if libc::ioctl(0, libc::TIOCSCTTY as libc::c_ulong, 0) == -1 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }

        let child = cmd.spawn()?;
        let pid = child.id();
        let process_id = process_identity(pid);

        // Drop the parent's copy of the slave PTY so the master sees EOF when
        // all child processes close it.
        drop(slave_fd);

        let master_write = Arc::new(PtyWriteSlot::new(File::from(master_fd)));

        let mut term = new_daemon_terminal(cols, rows);
        if let Some(ref initial_vt) = spec.initial_vt
            && !initial_vt.is_empty()
        {
            term.feed(initial_vt);
        }
        let terminal = Arc::new(Mutex::new(TerminalState {
            terminal: term,
            output_seq: 0,
            cell_width_px: 0,
            cell_height_px: 0,
            replay_ring: VecDeque::new(),
            replay_ring_bytes: 0,
            replay_ring_evicted: false,
        }));
        let title = Arc::new(Mutex::new(None));

        let (output_tx, _) = broadcast::channel::<(u64, Bytes)>(OUTPUT_CHANNEL_CAP);
        let (exit_tx, exit_rx) = watch::channel(ExitState {
            exited: false,
            exit_code: None,
        });

        let exit_code_slot = Arc::new(AtomicI32::new(i32::MIN));

        // Thread 1: wait for root child process exit. Keep `child` in an
        // `Arc<Mutex<Option<_>>>` so if thread creation fails we can kill+reap it.
        let child_slot = Arc::new(Mutex::new(Some(child)));
        let child_for_waiter = Arc::clone(&child_slot);
        let exit_slot_waiter = Arc::clone(&exit_code_slot);
        if let Err(e) = thread::Builder::new()
            .name(format!("aimd-wait-{pid}"))
            .spawn(move || {
                let Some(mut child) = child_for_waiter.lock().expect("child slot").take() else {
                    return;
                };
                let code = match child.wait() {
                    Ok(status) => status
                        .code()
                        .unwrap_or_else(|| 128 + status.signal().unwrap_or(0)),
                    Err(_) => -1,
                };
                exit_slot_waiter.store(code, Ordering::Release);
                let byte = [1u8];
                let _ = unsafe { libc::write(notify_w.as_raw_fd(), byte.as_ptr().cast(), 1) };
                drop(notify_w);
            })
        {
            if let Some(mut c) = child_slot.lock().expect("child slot").take() {
                let pgid = pid as libc::pid_t;
                if pgid > 1 {
                    unsafe {
                        libc::kill(-pgid, libc::SIGKILL);
                    }
                }
                let _ = c.kill();
                let _ = c.wait();
            }
            return Err(e);
        }

        // Thread 2: batched PTY reader -> nd7term -> zero-copy Bytes broadcast.
        let term_reader = Arc::clone(&terminal);
        let title_reader = Arc::clone(&title);
        let master_write_reader = Arc::clone(&master_write);
        let output_tx_reader = output_tx.clone();
        let suppress_exit = Arc::new(AtomicBool::new(false));
        let suppress_exit_reader = Arc::clone(&suppress_exit);
        let block_id = spec.block_id;
        if let Err(e) = thread::Builder::new()
            .name(format!("aimd-pty-{pid}"))
            .spawn(move || {
                pty_reader_loop(
                    block_id,
                    master_read_fd,
                    master_write_reader,
                    notify_r,
                    stop_r,
                    exit_code_slot,
                    suppress_exit_reader,
                    term_reader,
                    title_reader,
                    output_tx_reader,
                    exit_tx,
                    on_exit,
                    on_status,
                );
            })
        {
            // Thread 1 is alive and will reap the process group once killed.
            let pgid = pid as libc::pid_t;
            if pgid > 1 {
                unsafe {
                    libc::kill(-pgid, libc::SIGKILL);
                    libc::kill(pgid, libc::SIGKILL);
                }
            }
            return Err(e);
        }

        let (initial_fg, initial_anc) = inspect_foreground(master_raw, pid);
        let initial_snapshot = ForegroundSnapshot {
            generation: if initial_fg.is_some() { 1 } else { 0 },
            foreground: initial_fg,
            ancestors: initial_anc,
        };

        Ok(Self {
            master_write,
            resize_lock: Mutex::new(()),
            master_fd: master_raw,
            stop_w: Mutex::new(Some(stop_w)),
            pid,
            runtime_gen: spec.runtime_gen,
            process_id,
            terminal,
            title,
            foreground: Mutex::new(initial_snapshot),
            output_tx,
            exit_rx,
            suppress_exit,
            argv: display_argv,
            raw_argv,
            cwd: spec.cwd,
            sandboxed: effective_sandboxed,
            policy_hash,
        })
    }

    pub fn policy_hash(&self) -> &str {
        &self.policy_hash
    }

    pub fn pid(&self) -> u32 {
        self.pid
    }

    pub fn runtime_gen(&self) -> u64 {
        self.runtime_gen
    }

    pub fn process_identity(&self) -> ProcessIdentity {
        self.process_id
    }

    pub fn exit_state(&self) -> ExitState {
        *self.exit_rx.borrow()
    }

    pub fn exit_watcher(&self) -> watch::Receiver<ExitState> {
        self.exit_rx.clone()
    }

    pub fn subscribe_output(&self) -> broadcast::Receiver<(u64, Bytes)> {
        self.output_tx.subscribe()
    }

    pub fn title(&self) -> Option<String> {
        self.title.lock().ok().and_then(|t| t.clone())
    }

    pub fn foreground_snapshot(&self) -> ForegroundSnapshot {
        self.foreground
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    /// Suppresses `on_exit` callback delivery for this runtime (used when
    /// intentionally terminating an old runtime in `block.respawn`).
    pub fn suppress_exit_notifications(&self) {
        self.suppress_exit.store(true, Ordering::Release);
    }

    /// Re-inspects the PTY's foreground process group and returns `Some(snapshot)`
    /// only when the foreground process, cwd, or ancestor chain changed.
    pub fn refresh_foreground(&self) -> Option<ForegroundSnapshot> {
        let ctx = ProcPollContext::new();
        self.refresh_foreground_with_ctx(&ctx)
    }

    /// Re-inspects the PTY's foreground process group using a shared per-tick
    /// [`ProcPollContext`] (single `/proc` scan per tick on Linux).
    pub fn refresh_foreground_with_ctx(&self, ctx: &ProcPollContext) -> Option<ForegroundSnapshot> {
        let (fg, anc) = if self.exit_state().exited {
            (None, Vec::new())
        } else {
            inspect_foreground_with_ctx(self.master_fd, self.pid, ctx)
        };
        let mut guard = self.foreground.lock().ok()?;
        let candidate = ForegroundSnapshot {
            generation: guard.generation,
            foreground: fg,
            ancestors: anc,
        };
        if !candidate.differs_from(&guard) {
            return None;
        }
        guard.generation += 1;
        guard.foreground = candidate.foreground;
        guard.ancestors = candidate.ancestors;
        Some(guard.clone())
    }

    pub fn dims(&self) -> (u16, u16) {
        let state = self.terminal.lock().expect("terminal lock poisoned");
        (state.terminal.cols(), state.terminal.rows())
    }

    /// Writes raw bytes directly to the master PTY with a bounded deadline.
    pub fn write_raw(&self, bytes: &[u8]) -> io::Result<usize> {
        if bytes.is_empty() {
            return Ok(0);
        }
        let mut file = self.master_write.lock_sync();
        write_all_nonblocking(&mut file, bytes, PTY_WRITE_TIMEOUT)?;
        Ok(bytes.len())
    }

    /// Non-blocking fast path for interactive PTY writes that offloads any
    /// contended or backpressured writes onto `spawn_blocking` while holding
    /// the write slot continuously so concurrent writers can never interleave
    /// mid-escape-sequence.
    pub async fn write_raw_async(self: &Arc<Self>, bytes: Vec<u8>) -> io::Result<usize> {
        if bytes.is_empty() {
            return Ok(0);
        }
        let total = bytes.len();
        let mut written = 0usize;
        let mut guard = match self.master_write.try_lock() {
            Some(mut file) => match file.write(&bytes) {
                Ok(n) if n == total => return Ok(total),
                Ok(0) => {
                    return Err(io::Error::new(
                        io::ErrorKind::WriteZero,
                        "short write to PTY",
                    ));
                }
                Ok(n) => {
                    written = n;
                    file
                }
                Err(e)
                    if e.kind() == io::ErrorKind::WouldBlock
                        || e.kind() == io::ErrorKind::Interrupted =>
                {
                    file
                }
                Err(e) => return Err(e),
            },
            None => self.master_write.lock_async().await,
        };
        let _rt = Arc::clone(self);
        tokio::task::spawn_blocking(move || {
            write_all_nonblocking(&mut guard, &bytes[written..], PTY_WRITE_TIMEOUT)?;
            Ok(total)
        })
        .await
        .map_err(|e| io::Error::other(format!("pty write task failed: {e}")))?
    }

    /// Encodes a paste payload honoring the terminal's bracketed-paste mode.
    pub fn encode_paste(&self, text: &str) -> Vec<u8> {
        let state = self.terminal.lock().expect("terminal lock poisoned");
        state.terminal.encode_paste(text.as_bytes())
    }

    /// Encodes a named key honoring the terminal's live keyboard modes.
    pub fn encode_key(&self, key_name: &str) -> Result<Vec<u8>, String> {
        let state = self.terminal.lock().expect("terminal lock poisoned");
        crate::keys::encode_key_name(&state.terminal, key_name)
    }

    /// Resizes both the kernel PTY (`TIOCSWINSZ`) and `nd7term::Terminal`.
    pub fn resize(&self, cols: u16, rows: u16, cell_px: Option<(u32, u32)>) -> io::Result<()> {
        let (cols, rows) = clamp_terminal_dims(cols, rows);
        let (xpixel, ypixel) = match cell_px {
            Some((cw, ch)) => (
                (u32::from(cols).saturating_mul(cw)).min(u32::from(u16::MAX)) as u16,
                (u32::from(rows).saturating_mul(ch)).min(u32::from(u16::MAX)) as u16,
            ),
            None => (0, 0),
        };
        let ws = libc::winsize {
            ws_row: rows,
            ws_col: cols,
            ws_xpixel: xpixel,
            ws_ypixel: ypixel,
        };
        let _guard = self.resize_lock.lock().expect("pty resize lock poisoned");
        // Resize `nd7term::Terminal` BEFORE delivering `TIOCSWINSZ` (`SIGWINCH`)
        // so the child's immediate post-SIGWINCH redraw is parsed at the new width
        // rather than reflowed from the old width.
        {
            let mut state = self.terminal.lock().expect("terminal lock poisoned");
            if let Some((cw, ch)) = cell_px {
                state.cell_width_px = cw;
                state.cell_height_px = ch;
            }
            let _ = state.terminal.resize(cols, rows, cell_px);
        }
        #[allow(clippy::unnecessary_cast)]
        let rc = unsafe { libc::ioctl(self.master_fd, libc::TIOCSWINSZ as libc::c_ulong, &ws) };
        if rc == -1 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    /// Captures scrollback + active screen in `text`, `vt`, or `unwrapped` format.
    pub fn capture(&self, format: CaptureFormat, trim: bool, unwrap: bool) -> (String, u16, u16) {
        let state = self.terminal.lock().expect("terminal lock poisoned");
        let term = &state.terminal;
        let cols = term.cols();
        let rows = term.rows();
        let content = match format {
            CaptureFormat::Text => term.format_text(trim, unwrap),
            CaptureFormat::Unwrapped => term.format_text(trim, true),
            CaptureFormat::Vt => {
                let opts = FormatterOptions {
                    emit: Format::Vt,
                    trim,
                    unwrap,
                    extras: extras::DEFAULT,
                    ..FormatterOptions::default()
                };
                let bytes = format_terminal(term, &opts);
                String::from_utf8(bytes)
                    .unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into())
            }
        };
        (content, cols, rows)
    }

    /// Generates a full `0x04` VT replay snapshot for newly attached clients
    /// together with the monotonic `output_seq` watermark it covers.
    pub fn snapshot_vt_with_seq(&self) -> (Vec<u8>, u64) {
        let state = self.terminal.lock().expect("terminal lock poisoned");
        (format_snapshot_vt(&state.terminal), state.output_seq)
    }

    /// Generates a mid-session resync `0x04` VT snapshot prefixed with full
    /// terminal reset (`ESC c` + `CSI 3 J`) and its matching `output_seq`.
    pub fn snapshot_resync_vt_with_seq(&self) -> (Vec<u8>, u64) {
        let (snap, seq) = self.snapshot_vt_with_seq();
        let mut payload = Vec::with_capacity(VT_RESYNC_RESET_PREFIX.len() + snap.len());
        payload.extend_from_slice(VT_RESYNC_RESET_PREFIX);
        payload.extend_from_slice(&snap);
        (payload, seq)
    }

    /// Generates a zstd-compressed full VT snapshot (`0x05`) and its `output_seq`.
    pub fn snapshot_vt_zstd_with_seq(&self, resync: bool) -> io::Result<(Bytes, u64)> {
        let (raw, seq) = if resync {
            self.snapshot_resync_vt_with_seq()
        } else {
            self.snapshot_vt_with_seq()
        };
        let compressed = compress_frame_payload(&raw)?;
        Ok((Bytes::from(compressed), seq))
    }

    /// Generates a viewport-only VT snapshot (`rows x cols`) and its `output_seq`.
    pub fn snapshot_viewport_vt_with_seq(&self) -> (Vec<u8>, u64) {
        let state = self.terminal.lock().expect("terminal lock poisoned");
        (format_viewport_vt(&state.terminal), state.output_seq)
    }

    /// Generates a zstd-compressed viewport-only VT snapshot (`0x07`) and its `output_seq`.
    pub fn snapshot_viewport_zstd_with_seq(&self) -> io::Result<(Bytes, u64)> {
        let (raw, seq) = self.snapshot_viewport_vt_with_seq();
        let compressed = compress_frame_payload(&raw)?;
        Ok((Bytes::from(compressed), seq))
    }

    /// Returns exact missed chunks since `last_seq` if still contiguous in the
    /// 64 KiB replay ring; returns `None` when a full VT snapshot is required.
    pub fn replay_since(&self, last_seq: u64) -> Option<(Vec<Bytes>, u64)> {
        let state = self.terminal.lock().expect("terminal lock poisoned");
        state.replay_since(last_seq)
    }

    /// Generates a full `0x04` VT replay snapshot for newly attached clients.
    pub fn snapshot_vt(&self) -> Vec<u8> {
        self.snapshot_vt_with_seq().0
    }

    /// Returns the monotonic PTY output sequence number (used by the session
    /// checkpointer to skip re-saving idle blocks).
    pub fn output_seq(&self) -> u64 {
        self.terminal
            .lock()
            .expect("terminal lock poisoned")
            .output_seq
    }

    /// Exports styled scrollback + visible screen as VT bytes suitable for
    /// silent pre-hydration after a daemon restart (omits volatile input/mouse/
    /// alt-screen modes so restored shells start clean).
    pub fn export_primary_vt_for_snapshot(&self) -> (Vec<u8>, u64) {
        let state = self.terminal.lock().expect("terminal lock poisoned");
        let opts = FormatterOptions {
            emit: Format::Vt,
            unwrap: false,
            trim: true,
            selection: None,
            extras: extras::STYLE | extras::HYPERLINK,
            ..FormatterOptions::default()
        };
        let mut bytes = format_terminal(&state.terminal, &opts);
        if !bytes.is_empty() {
            bytes.extend_from_slice(b"\x1b[0m\r\n");
        }
        (bytes, state.output_seq)
    }

    /// Terminates the block's process group cleanly (`SIGTERM`, then `SIGKILL` if needed).
    pub fn terminate(&self) {
        self.terminate_with_grace(Duration::from_millis(150));
    }

    /// Terminates the block's process group (and any distinct foreground job
    /// control process group on the PTY), allowing up to `grace` for a clean
    /// exit before escalating to `SIGKILL`.
    pub fn terminate_with_grace(&self, grace: Duration) {
        let pgid = self.pid as libc::pid_t;
        let root_exited = self.exit_state().exited;
        let fg_pgrp = unsafe { libc::tcgetpgrp(self.master_fd) };
        let distinct_fg = (fg_pgrp > 1 && fg_pgrp != pgid).then_some(fg_pgrp);

        if root_exited && distinct_fg.is_none() {
            return;
        }

        // Send SIGHUP + SIGTERM to the root session leader's process group and
        // any distinct foreground job-control process group on the PTY.
        if !root_exited && pgid > 1 {
            unsafe {
                libc::kill(-pgid, libc::SIGHUP);
                libc::kill(-pgid, libc::SIGTERM);
                libc::kill(pgid, libc::SIGTERM);
            }
        }
        if let Some(fg) = distinct_fg {
            unsafe {
                libc::kill(-fg, libc::SIGHUP);
                libc::kill(-fg, libc::SIGTERM);
            }
        }

        let pgrp_alive = |pg: libc::pid_t| -> bool {
            unsafe {
                if libc::kill(-pg, 0) == 0 {
                    true
                } else {
                    io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
                }
            }
        };

        let deadline = Instant::now() + grace;
        while Instant::now() < deadline {
            let root_done = self.exit_state().exited;
            let fg_done = distinct_fg.is_none_or(|fg| !pgrp_alive(fg));
            if root_done && fg_done {
                return;
            }
            thread::sleep(Duration::from_millis(15));
        }

        if !self.exit_state().exited && pgid > 1 {
            unsafe {
                libc::kill(-pgid, libc::SIGKILL);
                libc::kill(pgid, libc::SIGKILL);
            }
        }
        if let Some(fg) = distinct_fg
            && pgrp_alive(fg)
        {
            unsafe {
                libc::kill(-fg, libc::SIGKILL);
            }
        }
        // Re-check tcgetpgrp in case a child switched foreground pgrps during grace.
        let latest_fg = unsafe { libc::tcgetpgrp(self.master_fd) };
        if latest_fg > 1
            && latest_fg != pgid
            && Some(latest_fg) != distinct_fg
            && pgrp_alive(latest_fg)
        {
            unsafe {
                libc::kill(-latest_fg, libc::SIGKILL);
            }
        }
    }
}

impl Drop for BlockRuntime {
    fn drop(&mut self) {
        self.terminate();
        // Close the stop-pipe write end so `pty_reader_loop` exits immediately
        // even if a detached orphan process still holds the slave PTY open.
        if let Ok(mut w) = self.stop_w.lock() {
            w.take();
        }
    }
}

/// Builds the daemon's authoritative `EventCollector` for answering VT queries
/// (`DSR`, `DA1`/`DA2`, `XTVERSION`, `CSI ? u`, color scheme, size) once on the
/// server side so attached GUI clients never emit duplicate answerback.
fn daemon_event_collector(
    cols: u16,
    rows: u16,
    cell_width: u32,
    cell_height: u32,
) -> EventCollector {
    let mut collector = EventCollector::new();
    collector.device_attributes = Some(DeviceAttributes {
        primary_features: vec![22, 52], // ANSI color + OSC 52 clipboard (Ghostty 1.4.0 parity)
        ..DeviceAttributes::default()
    });
    collector.xtversion = Some(format!("aimd {}", env!("CARGO_PKG_VERSION")));
    collector.color_scheme = Some(ColorScheme::Dark);
    collector.size = Some(SizeReportSize {
        rows,
        columns: cols,
        cell_width,
        cell_height,
    });
    collector
}

/// Maps an `OSC 7501` [`ProgramStatusReport`] (emitted by `agy` and other
/// status-aware TUIs) into `aimd`'s 5-state [`AgentAttentionState`] and an
/// optional normalized agent name.
fn map_program_status(report: &ProgramStatusReport) -> (AgentAttentionState, Option<String>) {
    let state = match report.state {
        ProgramStatusState::Idle => AgentAttentionState::Idle,
        ProgramStatusState::Working => AgentAttentionState::Working,
        ProgramStatusState::Done => AgentAttentionState::Done,
        ProgramStatusState::Blocked | ProgramStatusState::Error => AgentAttentionState::Blocked,
        ProgramStatusState::Clear => AgentAttentionState::Unknown,
    };
    let agent = std::str::from_utf8(&report.app)
        .ok()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .and_then(|raw| {
            let lower = raw.to_ascii_lowercase();
            match lower.as_str() {
                "agy" | "antigravity" | "antigravity-cli" | "jetski" => {
                    Some("antigravity".to_owned())
                }
                "claude" | "claude-code" => Some("claude".to_owned()),
                "codex" => Some("codex".to_owned()),
                "opencode" => Some("opencode".to_owned()),
                "gemini" | "gemini-cli" => Some("gemini".to_owned()),
                _ => {
                    let clean: String = lower
                        .chars()
                        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
                        .take(64)
                        .collect();
                    (!clean.is_empty()).then_some(clean)
                }
            }
        });
    (state, agent)
}

#[allow(clippy::too_many_arguments)]
fn pty_reader_loop(
    block_id: BlockId,
    master_fd: OwnedFd,
    master_write: Arc<PtyWriteSlot>,
    notify_r: OwnedFd,
    stop_r: OwnedFd,
    exit_code_slot: Arc<AtomicI32>,
    suppress_exit: Arc<AtomicBool>,
    terminal: Arc<Mutex<TerminalState>>,
    title: Arc<Mutex<Option<String>>>,
    output_tx: broadcast::Sender<(u64, Bytes)>,
    exit_tx: watch::Sender<ExitState>,
    on_exit: OnExitCallback,
    on_status: OnStatusCallback,
) {
    let mut buf = vec![0u8; PTY_READ_BUF_BYTES];
    let mut coalesced = Vec::with_capacity(PTY_READ_BUF_BYTES);
    let mut child_exited = false;
    let mut signaled = false;
    let mut stopped = false;
    let mut on_exit = Some(on_exit);
    let mut saw_program_status = false;
    let mut progress_blocked = false;

    let mut flush_coalesced = |coalesced: &mut Vec<u8>| {
        if coalesced.is_empty() {
            return;
        }
        let chunk = Bytes::copy_from_slice(coalesced);
        coalesced.clear();
        let mut pty_replies = Vec::new();
        let mut status_updates: Vec<(AgentAttentionState, Option<String>)> = Vec::new();
        {
            let mut state = terminal.lock().expect("terminal lock poisoned");
            let mut collector = daemon_event_collector(
                state.terminal.cols(),
                state.terminal.rows(),
                state.cell_width_px,
                state.cell_height_px,
            );
            state.terminal.feed_with_effects(&chunk, &mut collector);
            for ev in collector.take_events() {
                match ev {
                    TermEvent::TitleChanged(new_title) => {
                        if let Ok(mut t) = title.lock() {
                            *t = Some(new_title);
                        }
                    }
                    TermEvent::WritePty(bytes) => {
                        let remaining = MAX_PTY_REPLY_BYTES.saturating_sub(pty_replies.len());
                        if remaining > 0 {
                            let take = bytes.len().min(remaining);
                            pty_replies.extend_from_slice(&bytes[..take]);
                        }
                    }
                    TermEvent::ProgramStatus(report) => {
                        saw_program_status = true;
                        progress_blocked = false;
                        status_updates.push(map_program_status(&report));
                    }
                    TermEvent::ProgressReport { state, .. } if !saw_program_status => match state {
                        ProgressState::Pause | ProgressState::Error => {
                            progress_blocked = true;
                            status_updates.push((AgentAttentionState::Blocked, None));
                        }
                        ProgressState::Indeterminate if progress_blocked => {
                            progress_blocked = false;
                            status_updates.push((AgentAttentionState::Working, None));
                        }
                        ProgressState::Remove if progress_blocked => {
                            progress_blocked = false;
                            status_updates.push((AgentAttentionState::Idle, None));
                        }
                        _ => {}
                    },
                    _ => {}
                }
            }
            state.output_seq = state.output_seq.wrapping_add(1);
            let seq = state.output_seq;
            state.push_replay_chunk(seq, chunk.clone());
            // Send while holding the state lock so `output_seq`, replay ring, and the
            // broadcast channel stay strictly ordered relative to snapshots.
            let _ = output_tx.send((seq, chunk));
        }
        if !pty_replies.is_empty() {
            // Serialize VT query answerbacks through `PtyWriteSlot` with a bounded
            // timeout so replies never interleave mid-escape-sequence with keystrokes
            // or focus events, and a wedged child can never stall `pty_reader_loop`.
            if let Some(mut file) = master_write.lock_sync_timeout(PTY_REPLY_WRITE_TIMEOUT) {
                let _ = write_all_nonblocking(&mut file, &pty_replies, PTY_REPLY_WRITE_TIMEOUT);
            }
        }
        for (attention_state, agent) in status_updates {
            on_status(block_id, attention_state, agent);
        }
    };

    loop {
        let mut fds = [
            libc::pollfd {
                fd: master_fd.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: if child_exited {
                    -1
                } else {
                    notify_r.as_raw_fd()
                },
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: stop_r.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
        ];

        // Once the root process has exited, use a short timeout to drain any
        // remaining bytes in the kernel PTY buffer before signaling waiters.
        let timeout_ms: c_int = if child_exited && !signaled { 20 } else { -1 };
        let rc = unsafe { libc::poll(fds.as_mut_ptr(), 3, timeout_ms) };
        if rc < 0 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            break;
        }

        if (fds[2].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR | libc::POLLNVAL)) != 0 {
            stopped = true;
            break;
        }

        if !child_exited && (fds[1].revents & (libc::POLLIN | libc::POLLHUP)) != 0 {
            let mut drain = [0u8; 8];
            let _ = read_retry_eintr(notify_r.as_raw_fd(), &mut drain);
            child_exited = true;
        }

        let mut eof = false;
        if (fds[0].revents & libc::POLLIN) != 0 {
            // Drain all immediately ready bytes in a tight loop and coalesce
            // consecutive small reads (up to PTY_READ_BUF_BYTES) into a single
            // broadcast slot to prevent channel lag under fast TUI redraws.
            loop {
                let n = unsafe {
                    libc::read(master_fd.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len())
                };
                if n > 0 {
                    coalesced.extend_from_slice(&buf[..n as usize]);
                    if coalesced.len() >= PTY_READ_BUF_BYTES {
                        flush_coalesced(&mut coalesced);
                    }
                } else if n == 0 {
                    eof = true;
                    break;
                } else {
                    let err = io::Error::last_os_error();
                    if err.kind() == io::ErrorKind::WouldBlock {
                        break;
                    }
                    if err.kind() == io::ErrorKind::Interrupted {
                        continue;
                    }
                    // EIO on Linux/macOS indicates the slave side closed.
                    eof = true;
                    break;
                }
            }
            flush_coalesced(&mut coalesced);
        } else if (fds[0].revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL)) != 0 {
            eof = true;
        }

        // Notify waiters once root child has exited and either PTY hit EOF or
        // the post-exit drain timeout expired with no more readable bytes.
        if !signaled && child_exited && (eof || rc == 0) {
            signaled = true;
            let raw = exit_code_slot.load(Ordering::Acquire);
            let code = (raw != i32::MIN).then_some(raw);
            let _ = exit_tx.send(ExitState {
                exited: true,
                exit_code: code,
            });
            if !suppress_exit.load(Ordering::Acquire)
                && let Some(cb) = on_exit.take()
            {
                cb(block_id, code);
            }
        }

        if eof {
            break;
        }
    }

    // If the PTY hit EOF before the waiter thread finished, wait for the exit code
    // while retrying `EINTR` so signals never fire a premature `block.exited`.
    if !signaled && !stopped {
        let mut drain = [0u8; 8];
        let _ = read_retry_eintr(notify_r.as_raw_fd(), &mut drain);
        let raw = exit_code_slot.load(Ordering::Acquire);
        let code = (raw != i32::MIN).then_some(raw);
        let _ = exit_tx.send(ExitState {
            exited: true,
            exit_code: code,
        });
        if !suppress_exit.load(Ordering::Acquire)
            && let Some(cb) = on_exit.take()
        {
            cb(block_id, code);
        }
    }
}

fn resolve_spawn_argv(spec: &SpawnSpec) -> io::Result<(String, Vec<String>, Vec<String>)> {
    if spec.argv.is_empty() {
        let shell = nd7_core::session::login_shell()?;
        let program = shell.to_string_lossy().into_owned();
        let args = vec!["-l".to_owned()];
        let display = vec![program.clone(), "-l".to_owned()];
        return Ok((program, args, display));
    }

    let program = spec.argv[0].clone();
    let user_args = &spec.argv[1..];
    let final_args = match agent_config::agent_of(&program) {
        Some(agent) => agent_config::apply_agent_args(agent, &spec.home, &spec.nd7_bin, user_args),
        None => user_args.to_vec(),
    };
    let mut display = Vec::with_capacity(1 + final_args.len());
    display.push(program.clone());
    display.extend(final_args.iter().cloned());
    Ok((program, final_args, display))
}

#[cfg(target_os = "macos")]
fn build_command(program: &str, spec: &SpawnSpec) -> io::Result<(Command, bool, String)> {
    if !spec.sandboxed {
        return Ok((Command::new(program), false, "none".to_owned()));
    }
    let nd7_dir = nd7_core::policy::canonical_or_join(&spec.home.join(".nd7"));
    let owner_sock = nd7_core::policy::canonical_or_join(&spec.owner_sock);
    let run_dir = nd7_core::policy::canonical_or_join(&spec.run_dir);
    let state_dir = nd7_core::policy::canonical_or_join(&spec.state_dir);
    let aim_config_dir = nd7_core::policy::canonical_or_join(&spec.home.join(".config/aim"));
    let nd7_exec = spec
        .nd7_exec_bin
        .as_deref()
        .map(nd7_core::policy::canonical_or_join);
    let profile = nd7_core::policy::render_block_profile_with_overrides(
        &nd7_dir,
        &owner_sock,
        &run_dir,
        &state_dir,
        &aim_config_dir,
        nd7_exec.as_deref(),
        &spec.sandbox_policy,
    );
    let hash = nd7_core::policy::profile_hash(&profile);
    Ok((
        nd7_core::sandbox::spawn_with_profile(&profile, program, &[])?,
        true,
        hash,
    ))
}

#[cfg(not(target_os = "macos"))]
fn build_command(program: &str, _spec: &SpawnSpec) -> io::Result<(Command, bool, String)> {
    // Non-macOS kernel sandboxing (Linux Landlock/seccomp) is not yet enforced;
    // report `sandboxed = false` and `"none"` truthfully instead of claiming confinement.
    Ok((Command::new(program), false, "none".to_owned()))
}

fn open_pty_pair(cols: u16, rows: u16) -> io::Result<(OwnedFd, OwnedFd)> {
    let mut master: c_int = -1;
    let mut slave: c_int = -1;
    let mut ws = libc::winsize {
        ws_row: rows,
        ws_col: cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    // macOS libc::openpty takes `*mut winsize`; Linux glibc takes `*const winsize`.
    #[allow(clippy::unnecessary_mut_passed)]
    let rc = unsafe {
        libc::openpty(
            &mut master,
            &mut slave,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut ws,
        )
    };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    let master_fd = unsafe { OwnedFd::from_raw_fd(master) };
    let slave_fd = unsafe { OwnedFd::from_raw_fd(slave) };
    set_cloexec(master_fd.as_raw_fd())?;
    set_cloexec(slave_fd.as_raw_fd())?;
    Ok((master_fd, slave_fd))
}

fn open_pipe_cloexec() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [-1 as c_int; 2];
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let r = unsafe { OwnedFd::from_raw_fd(fds[0]) };
    let w = unsafe { OwnedFd::from_raw_fd(fds[1]) };
    set_cloexec(r.as_raw_fd())?;
    set_cloexec(w.as_raw_fd())?;
    Ok((r, w))
}

fn set_cloexec(fd: RawFd) -> io::Result<()> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
    if flags < 0 {
        return Err(io::Error::last_os_error());
    }
    if unsafe { libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn set_nonblocking(fd: RawFd) -> io::Result<()> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 {
        return Err(io::Error::last_os_error());
    }
    if unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn dup_cloexec(fd: RawFd) -> io::Result<OwnedFd> {
    let new_fd = unsafe { libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 0) };
    if new_fd < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(unsafe { OwnedFd::from_raw_fd(new_fd) })
}

fn read_retry_eintr(fd: RawFd, buf: &mut [u8]) -> isize {
    loop {
        let n = unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) };
        if n < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
            continue;
        }
        return n;
    }
}

fn write_all_nonblocking(file: &mut File, mut data: &[u8], timeout: Duration) -> io::Result<()> {
    let deadline = Instant::now() + timeout;
    while !data.is_empty() {
        match file.write(data) {
            Ok(0) => {
                return Err(io::Error::new(
                    io::ErrorKind::WriteZero,
                    "short write to PTY",
                ));
            }
            Ok(n) => data = &data[n..],
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "PTY write timed out",
                    ));
                };
                if remaining.is_zero() {
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "PTY write timed out",
                    ));
                }
                let wait_ms = remaining.as_millis().clamp(1, i32::MAX as u128) as c_int;
                let mut pfd = libc::pollfd {
                    fd: file.as_raw_fd(),
                    events: libc::POLLOUT,
                    revents: 0,
                };
                let rc = unsafe { libc::poll(&mut pfd, 1, wait_ms) };
                if rc < 0 {
                    let pe = io::Error::last_os_error();
                    if pe.kind() == io::ErrorKind::Interrupted {
                        continue;
                    }
                    return Err(pe);
                }
                if rc == 0 {
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "PTY write timed out waiting for readiness",
                    ));
                }
                if (pfd.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL)) != 0 {
                    return Err(io::Error::new(
                        io::ErrorKind::BrokenPipe,
                        "PTY closed during write",
                    ));
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_claude_argv_with_agent_flags() {
        let dir = std::env::temp_dir().join(format!("aimd-pty-agent-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let spec = SpawnSpec {
            block_id: BlockId::new_v7(),
            runtime_gen: 1,
            argv: vec![
                "/nowhere/claude".to_owned(),
                "-p".to_owned(),
                "hi".to_owned(),
            ],
            cwd: dir.clone(),
            cols: 80,
            rows: 24,
            sandboxed: true,
            sandbox_policy: SandboxPolicyOverrides::default(),
            env: BTreeMap::new(),
            home: dir.clone(),
            run_dir: dir.clone(),
            state_dir: dir.clone(),
            owner_sock: dir.join("owner.sock"),
            block_sock: dir.join("aimd.sock"),
            token: "00".repeat(32),
            nd7_bin: dir.join("nd7"),
            nd7_exec_bin: None,
            initial_vt: None,
        };
        let (prog, args, _) = resolve_spawn_argv(&spec).unwrap();
        assert_eq!(prog, "/nowhere/claude");
        assert!(args.contains(&"--settings".to_owned()));
        assert!(args.contains(&"--append-system-prompt".to_owned()));
        assert!(args.ends_with(&["-p".to_owned(), "hi".to_owned()]));

        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn daemon_event_collector_answers_dsr_da1_osc_colors_grapheme_and_xtwinops() {
        let mut term = new_daemon_terminal(80, 24);
        let mut collector = daemon_event_collector(80, 24, 16, 32);
        term.feed_with_effects(
            b"\x1b[6n\x1b[c\x1b[?2027$p\x1b]10;?\x1b\\\x1b]11;?\x1b\\\x1b]12;?\x1b\\\x1b[14t\x1b[16t\x1b[18t",
            &mut collector,
        );
        let mut replied = Vec::new();
        for ev in collector.take_events() {
            if let TermEvent::WritePty(bytes) = ev {
                replied.extend_from_slice(&bytes);
            }
        }
        let s = String::from_utf8_lossy(&replied);
        assert!(s.contains("\x1b[1;1R"), "expected DSR CPR reply, got {s:?}");
        assert!(
            s.contains("\x1b[?62;22;52c"),
            "expected Ghostty-parity DA1 with OSC 52 feature (52), got {s:?}"
        );
        assert!(
            s.contains("\x1b[?2027;1$y"),
            "expected Mode 2027 grapheme clustering enabled by default, got {s:?}"
        );
        assert!(
            s.contains("\x1b]10;rgb:") && s.contains("\x1b]11;rgb:") && s.contains("\x1b]12;rgb:"),
            "expected OSC 10/11/12 dynamic color replies, got {s:?}"
        );
        assert!(
            s.contains("\x1b[4;768;1280t")
                && s.contains("\x1b[6;32;16t")
                && s.contains("\x1b[8;24;80t"),
            "expected XTWINOPS 14t/16t/18t replies with live pixel geometry, got {s:?}"
        );
    }

    #[test]
    fn daemon_event_collector_answers_osc_7501_and_maps_program_status() {
        let mut term = new_daemon_terminal(80, 24);
        let mut collector = daemon_event_collector(80, 24, 0, 0);
        term.feed_with_effects(
            b"\x1b]7501;?\x07\x1b]7501;state=blocked:kind=permission:app=agy\x07\x1b]7501;state=done\x07\x1b]7501;state=clear\x07",
            &mut collector,
        );
        let mut replied = Vec::new();
        let mut statuses = Vec::new();
        for ev in collector.take_events() {
            match ev {
                TermEvent::WritePty(bytes) => replied.extend_from_slice(&bytes),
                TermEvent::ProgramStatus(report) => statuses.push(map_program_status(&report)),
                _ => {}
            }
        }
        let reply = String::from_utf8_lossy(&replied);
        assert!(
            reply.contains("\x1b]7501;?:states=") && reply.contains("blocked"),
            "expected OSC 7501 capability reply, got {reply:?}"
        );
        assert_eq!(
            statuses,
            vec![
                (AgentAttentionState::Blocked, Some("antigravity".to_owned())),
                (AgentAttentionState::Done, None),
                (AgentAttentionState::Unknown, None),
            ]
        );
    }

    #[test]
    fn resync_snapshot_prefix_converges_corrupted_client_terminal() {
        let mut server = Terminal::new(TermConfig::new(80, 10));
        let mut client = Terminal::new(TermConfig::new(80, 10));

        // Initial long lines written to both server and client.
        let frame1 = b"\x1b[1;1H\x1b[KLong stale previous status line with lots of trailing text 1234567890\r\n\x1b[KSecond stale line abcdefghijklmnopqrstuvwxyz";
        server.feed(frame1);
        client.feed(frame1);

        // Server receives clean TUI redraw (CSI K clearing tails + cursor home),
        // while client simulates dropped chunks leaving stale tails and stair-step.
        let frame2 = b"\x1b[1;1HShort clean status\x1b[K\r\nDone\x1b[K";
        server.feed(frame2);
        client.feed(b"\x1b[1;1HShort clean status\nDone");

        assert_ne!(
            client.format_text(true, false),
            server.format_text(true, false),
            "client should be visibly corrupted before resync"
        );

        // Mid-session resync: RIS + CSI 3 J + authoritative snapshot_vt().
        let mut resync = Vec::from(VT_RESYNC_RESET_PREFIX);
        resync.extend_from_slice(&server.snapshot_vt());
        client.feed(&resync);

        assert_eq!(
            client.format_text(true, false),
            server.format_text(true, false),
            "resync snapshot must converge client terminal identically to server"
        );
    }

    #[test]
    fn replay_ring_serves_gapless_delta_and_evicts_over_budget() {
        let mut state = TerminalState {
            terminal: new_daemon_terminal(80, 24),
            output_seq: 0,
            cell_width_px: 0,
            cell_height_px: 0,
            replay_ring: VecDeque::new(),
            replay_ring_bytes: 0,
            replay_ring_evicted: false,
        };
        for seq in 1..=5u64 {
            state.output_seq = seq;
            state.push_replay_chunk(seq, Bytes::from(format!("chunk-{seq}\n")));
        }

        // Up-to-date client gets empty delta.
        let (empty, cur) = state.replay_since(5).unwrap();
        assert!(empty.is_empty());
        assert_eq!(cur, 5);

        // Client lagging by 2 chunks gets exact gapless delta.
        let (delta, cur) = state.replay_since(3).unwrap();
        assert_eq!(cur, 5);
        assert_eq!(
            delta,
            vec![Bytes::from("chunk-4\n"), Bytes::from("chunk-5\n")]
        );

        // Overflow ring (> 64 KiB): older seqs return None (forcing snapshot).
        let big = Bytes::from(vec![b'x'; 20 * 1024]);
        for seq in 6..=10u64 {
            state.output_seq = seq;
            state.push_replay_chunk(seq, big.clone());
        }
        assert!(state.replay_ring_evicted);
        assert!(state.replay_ring_bytes <= REPLAY_RING_MAX_BYTES);
        assert!(state.replay_since(3).is_none());
        let (recent, cur) = state.replay_since(9).unwrap();
        assert_eq!(cur, 10);
        assert_eq!(recent.len(), 1);
    }

    #[test]
    fn viewport_snapshot_is_orders_of_magnitude_smaller_than_full_scrollback() {
        let mut term = new_daemon_terminal(100, 30);
        for i in 0..5000 {
            let line = format!("\x1b[32m[{i:05}]\x1b[0m compiling crate_mod_{i} elapsed=12ms\r\n");
            term.feed(line.as_bytes());
        }
        let full_raw = term.snapshot_vt();
        let full_zstd = compress_frame_payload(&full_raw).unwrap();
        let viewport_raw = format_viewport_vt(&term);
        let viewport_zstd = compress_frame_payload(&viewport_raw).unwrap();

        assert!(
            viewport_zstd.len() < full_zstd.len() / 5,
            "viewport zstd ({}) should be dramatically smaller than full 5k scrollback zstd ({})",
            viewport_zstd.len(),
            full_zstd.len()
        );
        assert!(
            viewport_zstd.len() < 4096,
            "viewport zstd should stay tiny (<4 KiB), got {} bytes",
            viewport_zstd.len()
        );

        // Feeding viewport snapshot into a fresh client converges the visible screen.
        let mut client = new_daemon_terminal(100, 30);
        client.feed(&viewport_raw);
        let client_text = client.format_text(true, false);
        assert!(client_text.contains("[04999]"));
    }

    #[test]
    fn snapshot_vt_preserves_wide_client_tabstops_for_ht_and_cbt() {
        // Server block spawns at default 80x24 before receiving the client's
        // initial resize to 160x53.
        let mut server = new_daemon_terminal(80, 24);
        let mut client = new_daemon_terminal(160, 53);

        let initial_snap = format_snapshot_vt(&server);
        assert!(
            !initial_snap.windows(4).any(|w| w == b"\x1b[3g"),
            "default-tabstop snapshot must not emit TBC 3 and wipe wider client tabstops"
        );
        client.feed(&initial_snap);

        // Server then receives the client's 160x53 resize.
        server.resize(160, 53, None).unwrap();

        // Emit HT (`\t`) past col 72 and CBT (`CSI n Z`) across cols 80..120;
        // both terminals must land on identical columns and render identically.
        let seq = b"\x1b[1;121H\tX\x1b[1;113H\x1b[4ZY\x1b[1;137H\x1b[4ZZ";
        server.feed(seq);
        client.feed(seq);

        assert_eq!(
            client.format_text(true, false),
            server.format_text(true, false),
            "wide client must keep cols 80..152 tabstops after 80-col initial snapshot"
        );
        assert_eq!(client.cursor_x(), server.cursor_x());
        assert_eq!(client.cursor_y(), server.cursor_y());
    }

    #[test]
    fn snapshot_vt_preserves_custom_tabstops() {
        let mut server = new_daemon_terminal(80, 24);
        // Clear default stops and set a custom stop at col 4 (1-based col 5).
        server.feed(b"\x1b[3g\x1b[5G\x1bH\x1b[H");
        assert!(!has_default_tabstops(&server));

        let snap = format_snapshot_vt(&server);
        assert!(
            snap.windows(4).any(|w| w == b"\x1b[3g"),
            "custom tabstops must still be serialized in snapshot_vt"
        );

        let mut client = new_daemon_terminal(80, 24);
        client.feed(&snap);
        client.feed(b"\x1b[H\tA");
        assert_eq!(client.cursor_x(), 5);
    }

    #[test]
    fn daemon_terminal_retains_full_scrollback_on_wide_pane() {
        let mut term = new_daemon_terminal(160, 53);
        for i in 0..500 {
            term.feed(format!("line-{i:04}\r\n").as_bytes());
        }
        assert!(
            term.scrollback_rows() >= 400,
            "expected wide daemon terminal to retain scrollback lines, got {}",
            term.scrollback_rows()
        );
    }

    #[test]
    fn viewport_resync_resets_stuck_modes_margins_and_hyperlinks_without_wiping_scrollback() {
        let mut server = new_daemon_terminal(80, 10);
        let mut client = new_daemon_terminal(80, 10);

        // Push scrollback lines into both server and client.
        for i in 0..20 {
            let line = format!("hist-{i:02}\r\n");
            server.feed(line.as_bytes());
            client.feed(line.as_bytes());
        }
        let sb_before = client.scrollback_rows();
        assert!(sb_before >= 10);

        // Simulate client left in dirty non-default modes/margins/hyperlink
        // right before dropped chunks during a remote congestion burst.
        client.feed(
            b"\x1b[?2026h\x1b[?69h\x1b[2;6r\x1b[5;40s\x1b[?6h\x1b[4h\x1b[?7l\x1b]8;;https://stale.example\x1b\\",
        );

        // Server received clean text after exiting those modes.
        server.feed(b"\x1b[H\x1b[2Jclean-row-0\r\nclean-row-1");

        let vp = format_viewport_vt(&server);
        assert!(
            vp.starts_with(b"\x1b[0m\x1b[H\x1b[2J"),
            "viewport reset prefix must stay backward-compatible with Swift starts(with:) check"
        );
        client.feed(&vp);

        assert!(
            !client.get_mode(Mode::SynchronizedOutput),
            "DEC 2026 hold must be cleared by viewport resync"
        );
        assert!(
            !client.get_mode(Mode::Origin),
            "Origin mode must be cleared by viewport resync"
        );
        assert!(
            !client.get_mode(Mode::EnableLeftAndRightMargin),
            "DECSLRM must be cleared by viewport resync"
        );
        assert!(
            !client.get_mode(Mode::Insert),
            "Insert mode must be cleared by viewport resync"
        );
        assert!(
            client.get_mode(Mode::Wraparound),
            "Wraparound must be restored by viewport resync"
        );
        assert!(
            client.active_hyperlink().is_none(),
            "stale OSC 8 hyperlink must be closed by viewport resync"
        );
        assert_eq!(
            client.scrollback_rows(),
            sb_before,
            "viewport resync must preserve client scrollback"
        );
        let text = client.format_text(true, false);
        assert!(text.contains("hist-00"));
        assert!(text.contains("clean-row-0\nclean-row-1"));
    }

    #[test]
    fn suppress_exit_notifications_never_invokes_on_exit_even_on_eof_before_waitpid() {
        let on_exit_calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let dir = std::env::temp_dir().join(format!("aimd-pty-suppress-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        for i in 0..10u64 {
            let calls = Arc::clone(&on_exit_calls);
            let spec = SpawnSpec {
                block_id: BlockId::new_v7(),
                runtime_gen: i + 1,
                argv: vec!["/bin/sh".into(), "-c".into(), "sleep 30".into()],
                cwd: dir.clone(),
                cols: 80,
                rows: 24,
                sandboxed: false,
                sandbox_policy: SandboxPolicyOverrides::default(),
                home: dir.clone(),
                env: BTreeMap::new(),
                token: format!("tok-{i}"),
                state_dir: dir.clone(),
                owner_sock: dir.join("owner.sock"),
                block_sock: dir.join("aimd.sock"),
                run_dir: dir.clone(),
                nd7_bin: dir.join("nd7"),
                nd7_exec_bin: None,
                initial_vt: None,
            };
            let rt = BlockRuntime::spawn(
                spec,
                Box::new(move |_bid, _code| {
                    calls.fetch_add(1, Ordering::SeqCst);
                }),
                Box::new(|_bid, _state, _agent| {}),
            )
            .expect("spawn sleep");
            rt.suppress_exit_notifications();
            rt.terminate_with_grace(Duration::from_millis(200));
        }
        std::thread::sleep(Duration::from_millis(120));
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(
            on_exit_calls.load(Ordering::SeqCst),
            0,
            "suppressed runtime termination must never emit on_exit"
        );
    }
}
